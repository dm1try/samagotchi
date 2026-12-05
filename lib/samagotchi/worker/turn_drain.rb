# frozen_string_literal: true

require "fileutils"

require_relative "../log"
require_relative "../session_inbox"
require_relative "../steer"

module Samagotchi
  class Worker
    # The mid-turn steering drain: #pending_input_drain — the drain
    # #run_engine_turn hands to Engine#run_turn (pending_input:), claiming
    # the input files that arrive while a turn runs and merging them at
    # each iteration boundary — with #input_waiting? (the input_waiting:
    # probe), #turn_author_fields, #merged_line, #take_child_reports and
    # #resolve_relays. Writes @pending_input_drain (memoized) and
    # @merged_this_turn (concat; #run_engine_turn resets it per turn).
    # Reads @session, @session_dir, @turn_author, @turn_enqueued_id,
    # @turn_state, @participant_gate, @event_log, @engine, @checkpoint,
    # @turn_id, @wakes and @child_reports.
    module TurnDrainPart
      private

      # Shared mid-turn steering drain: claims any input files that arrive
      # while a turn is running and hands them to the agentic loop so
      # follow-ups merge at the next iteration boundary instead of waiting
      # for the turn to end. claim_input_file is atomic (rename), so a file
      # consumed mid-turn simply fails the outer loop's later claim with
      # ENOENT → nil. No double-processing risk.
      #
      # Runs on the turn thread; it announces who sent the merged input so
      # every live UI can attribute it.
      def pending_input_drain
        @pending_input_drain ||= lambda do
          # An iteration boundary: tell whoever sent a command now that it waits.
          refuse_queued_commands(mid_turn: true)
          # A queued line or one with images runs as its own turn after this
          # one (steering merges text only): skipped here, not a barrier, so a
          # line sent after it still goes in at this boundary. Only the files
          # claimed below reach @merged_this_turn and the checkpoint.
          # A participant's turn takes only their own lines: the owner's and
          # anyone else's (the Bridge queues them, this covers a file it didn't
          # see) run as their own turns after it, never inside its boundary;
          # and the owner's turn takes no participant's (SessionInbox.turn_end_data?).
          files = SessionInbox.find_new_input_files(@session_dir).sort
                              .reject { |input_file| SessionInbox.waits_for_turn_end?(input_file, running_author: @turn_author) }
          merged = files.filter_map do |input_file|
            claimed_file = SessionInbox.claim_input_file(input_file)
            next unless claimed_file

            begin
              input = SessionInbox.read_input(claimed_file)
              enqueued_id = input.origin.enqueued_id
              if SessionInbox.input_taken?(@session_dir, @session, enqueued_id) || !@turn_state.claim_enqueued_id(enqueued_id)
                Log.info(:worker, "duplicate_input_dropped", enqueued_id: enqueued_id)
                next
              end
              begin
                # A participant's line gets the checks their queued turn gets at
                # its start (WorkerParticipantGate#refusal: the link, the cap): refused,
                # it is taken off as that turn would be, and never merged.
                if (author = input.origin.participant_author) && (reason = @participant_gate.refusal(author))
                  @participant_gate.refuse(input.origin, reason)
                  next
                end
                prompt = input.prompt.to_s.strip
                # Which turn took it, on disk before its file goes (a wait for
                # it reads this, not an inference: ReplyWait::Poll#follow_merge).
                SessionInbox.mark_merged(@session_dir, enqueued_id, into: @turn_enqueued_id) unless prompt.empty?
                prompt.empty? ? nil : [prompt, input.origin]
              ensure
                @turn_state.finish_enqueued_id(enqueued_id)
              end
            ensure
              FileUtils.rm_f(claimed_file)
            end
          end
          merged.each { |_prompt, origin| user_input(origin.client_id) }
          # Delegate children's reports: never handed back on a failure
          # (their rings stay for the next turn), so not in @merged_this_turn.
          reports, mark = take_child_reports
          unless merged.empty? && reports.empty?
            @event_log.announce(type: :input_merged, count: merged.size + reports.size,
                                origins: (merged.map(&:last) + reports.map(&:origin)).filter_map(&:wire))
            @merged_this_turn.concat(merged)
          end
          # Each line keeps its sender (Steer.source_for_client): a chi send or
          # a delegating parent's line is saved and shown to the model as theirs,
          # a participant's with its author (Engine#author_fields).
          lines = merged.map { |prompt, origin| merged_line(prompt, origin) } + reports.map(&:line)
          # A wake turn starts with its first line, whoever sent it.
          lines[0] = lines[0].with(mark: mark) if mark && lines.any?
          # The turn so far, with what this boundary merges (its input files
          # are gone now), on disk at most every TurnCheckpoint::INTERVAL;
          # its metrics so far with it, so a turn a KILL ends keeps them.
          @engine.checkpoint_metrics if @checkpoint.boundary(@engine.live_conversation, merging: lines, turn_id: @turn_id)
          lines
        end
      end

      # Whether a person's message waits that the next boundary merges
      # (SessionInbox.steer_waiting?): a running task_wait ends on it. In a
      # participant's turn only their own.
      def input_waiting?
        SessionInbox.steer_waiting?(@session_dir, running_author: @turn_author)
      end

      # A participant's author fields (Engine#author_fields), {} for the owner.
      def turn_author_fields(origin)
        origin.participant? ? @engine.author_fields(origin.author, session: @session) : {}
      end

      def merged_line(prompt, origin)
        author = turn_author_fields(origin)
        Steer::Line.new(text: prompt, source: Steer.source_for_client(origin.client_id),
                        author: author[:author], author_name: author[:author_name])
      end

      # The reports for rings that came in since the turn last looked. A
      # failure to read them must not take the turn's steering with it.
      # A wake turn's first call gets the reports it was started for (their
      # message is the turn's start: turn_start, turn_id, so a reload shows
      # the turn as its own).
      # @return [Array(Array<ChildReports::Report>, Hash|nil)] the reports
      #   and the mark of their message
      # A report whose question goes to the parent's user is relayed here
      # (ChildReports#resolve), before the boundary announces or merges
      # anything; one whose card a Stop closed is held back until a human's
      # input (no wake turn re-offers it at once; other wakes go on).
      # +resolve+ false: a wake turn's take before the turn starts.
      def take_child_reports(resolve: true)
        if (reports = @wakes.take_handed)
          return [resolve_relays(reports), { turn_start: true, turn_id: @turn_id }.compact]
        end

        taken = @child_reports.take
        [resolve ? resolve_relays(taken) : taken, nil]
      rescue StandardError => e
        Log.warn(:worker, "delegate_reports_failed", error: e.class.name, msg: e.message)
        [[], nil]
      end

      def resolve_relays(reports)
        return reports if reports.none?(&:relay)

        relay = @engine.relay_peer
        stopped = false
        reports.filter_map do |report|
          next report unless report.relay
          # The turn stopped on an earlier card: no more cards in it.
          next @child_reports.hold_back(report) if stopped

          @child_reports.resolve(report, relay: relay).tap { |resolved| stopped = resolved.nil? }
        end
      end
    end
  end
end
