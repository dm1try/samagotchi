# frozen_string_literal: true

require_relative "../session"
require_relative "../reply_wait"
require_relative "../parent_report"
require_relative "output_guardrails"
require_relative "peers"
require_relative "delegate_relay"
require_relative "delegate_cursor"
require_relative "ref_text"
require_relative "../worker_link"

module Samagotchi
  # Loaded on first use: child_reports requires this file (a circular
  # require otherwise).
  autoload :ChildRing, File.expand_path("../child_reports", __dir__)

  module Tools
    # Waiting for a delegated session's next reply, shared by delegate and
    # delegate_result: ReplyWait in the tools' words, with the status words
    # `chi send --wait` and `chi answer` use (ParentReport.status), with a
    # DelegateCursor per child: the newest reply this parent was already
    # given, and the child as it was when the parent last heard from it or
    # sent it a message (ReplyWait's baseline), so a turn that ends before
    # the wait's first look (a fast failure) still ends it. The cursors are
    # on disk (DelegateCursors), so a respawned worker doesn't repeat a reply.
    module DelegateWait
      Advance = Data.define(:cursor, :already_reported)
      TIMEOUT_DEFAULT = 600
      POLL_INTERVAL = 0.5
      # Cut like an execute result: full up to TRUNCATE_AT bytes, else a
      # head-and-tail preview of PREVIEW bytes.
      TRUNCATE_AT_BYTES = OutputGuardrails::DEFAULT_TRUNCATE_AT_BYTES
      PREVIEW_BYTES = OutputGuardrails::DEFAULT_PREVIEW_BYTES

      module_function

      # @return [Hash{Array(String, String) => Array<String>}] [parent id,
      #   child id] → outcome lines of that child's approvals relayed while
      #   the parent waited on another child, for its next result
      def relayed_outcomes
        @relayed_outcomes ||= {}
      end

      # @param child_id [String] the child's full id
      # @param peers [Peers] the parent (session_id, state_dir, cancelled?)
      # @param timeout [Integer] seconds
      # @param poll_interval [Float]
      # @param owner_grace [Numeric] seconds with no live worker before
      #   the child's worker counts as gone (ReplyWait::GONE_AFTER; a child
      #   whose worker is on its way was awaited first:
      #   Delegate.await_worker)
      # @return [String] the tool result
      #
      # A child's approval, when this session can host a relay (Peers#relay),
      # goes to this session's user as its own approval (DelegateRelay); the
      # wait goes on after it settles, with the time it was open not counted
      # against +timeout+, and the result gets one outcome line per relayed
      # approval. Without a relay, and for the model's and hooks' questions,
      # the question comes back to the model as before.
      # @param waited [Numeric] seconds of +timeout+ already spent before
      #   this wait (Delegate's boot await); the result still names +timeout+
      def call(child_id, peers:, timeout: TIMEOUT_DEFAULT, poll_interval: POLL_INTERVAL, owner_grace: ReplyWait::GONE_AFTER,
               waited: 0)
        sd = peers.state_dir || Session.default_state_dir
        key = [peers.session_id, child_id]
        cancelled = -> { peers.cancelled? }
        message_waiting = -> { !!peers.input_waiting? }
        relay = peers.relay
        reports = reports_mode(peers)
        # A turn nobody is there for shows only the card of the child it
        # waits for: another child's question stays on that child.
        others = others_for(peers.session_id, child_id, relay, sd) if relay && !peers.unattended?
        cursor = DelegateCursors.get(peers.session_id, child_id, state_dir: sd)
        report_claim = cursor.report_claim
        if report_claim
          cursor = report_claim.cursor.with(report_claim: report_claim)
        end

        target = ReplyWait::Target.from_cursor(cursor, child: Session.summary_from_file(Session.session_file(child_id, state_dir: sd)),
                                                       owner_grace: owner_grace)
        left = timeout.to_i - waited
        outcomes = relayed_outcomes.delete(key) || []
        loop do
          started = monotonic
          wait = ReplyWait.call(child_id, state_dir: sd, **target.to_h, timeout: [left, 0].max,
                                          poll_interval: poll_interval, cancelled: cancelled,
                                          interject: others && -> { others.poll }, message_waiting: message_waiting)
          left -= monotonic - started
          unless wait.status == :waiting_for_answer &&
                 DelegateRelay.relayable?(relay, wait.question, strategy: Guardrails::ParentPolicy.for_session(wait.session),
                                                                child_id: child_id)
            outcomes.concat(relayed_outcomes.delete(key) || [])
            movement = advance(peers.session_id, child_id, wait, state_dir: sd)
            if movement&.already_reported
              file = movement.cursor.report_claim&.file || wait.file
              return already_reported_result(child_id, file, state_dir: sd)
            end
            if report_claim && %i[timeout message_waiting].include?(wait.status)
              return already_reported_result(child_id, report_claim.file, state_dir: sd)
            end

            text = with_outcomes(finish(wait, child_id, timeout: timeout, reports: reports), outcomes)
            return RefText.wrap(text, reply_path(child_id, wait, state_dir: sd))
          end

          outcome = DelegateRelay.call(child_id, wait.question, relay: relay, state_dir: sd, more: others&.count.to_i)
          outcomes << outcome.line
          return with_outcomes(canceled_result(child_id, reports: reports), outcomes) if outcome.stopped
          # Nobody is there, and the child can't go on without the user. The
          # cursor didn't move, so the reply to a late answer is a report.
          return with_outcomes(left_open_result(child_id, reports: reports), outcomes) if outcome.left_open && peers.unattended?

          # Wait on from the child as it was before the relay (read when it
          # asked), the relayed question no longer reported: a turn that
          # ends with no reply during the relay's POST or after it still
          # ends the wait.
          target = target.with(baseline: ReplyWait.baseline_of(wait.session, question_id: wait.question.id))
        end
      rescue ArgumentError => e
        "Error: #{e.message}"
      end

      # The parent's other children whose approvals a wait relays too, their
      # outcomes kept for their own next result.
      def others_for(parent_id, child_id, relay, state_dir)
        DelegateRelay::Others.new(parent_id: parent_id, except: child_id, relay: relay, state_dir: state_dir,
                                  on_outcome: lambda { |other, outcome|
                                    (relayed_outcomes[[parent_id, other]] ||= []) << outcome.line
                                  })
      end

      # The child's reply file a :done wait read (its output/ file), which
      # ToolRunner's cut of a long reply names (ToolOutputCut's
      # :head_tail_ref); nil for any other outcome.
      def reply_path(child_id, wait, state_dir:)
        return nil unless wait.status == :done && wait.file

        File.join(ReplyWait.reply_dir(child_id, state_dir: state_dir), wait.file)
      end

      # The relayed approvals' outcome lines, after the status line;
      # DelegateRelay::LEAVE_IT only on the last of those that have it.
      def with_outcomes(text, outcomes)
        return text if outcomes.empty?

        last = outcomes.rindex { |line| line.end_with?(DelegateRelay::LEAVE_IT) }
        outcomes = outcomes.each_with_index.map { |line, i| i == last ? line : line.delete_suffix(DelegateRelay::LEAVE_IT) }
        text.sub(/\A(session: [^\n]*\nstatus: [^\n]*\n)/) { "#{::Regexp.last_match(1)}#{outcomes.join("\n")}\n" }
      end

      # How a child's reply reaches this parent when no wait takes it:
      # "wake" (a delegate report, a turn of its own when idle), "queue" (a
      # report at its next step or turn, no wake) or "off" (only
      # delegate_result). Only a worker's session reads its children's rings
      # (its Engine gives a relay); a -p --non-interactive run or a scratch session
      # never gets a report.
      # @param peers [Peers]
      # @return [String] "wake", "queue" or "off"
      def reports_mode(peers)
        return "off" unless peers.relay

        ChildRing.mode
      end

      def canceled_result(child_id, reports: "off")
        if reports == "off"
          return result(child_id, "running", "wait canceled; the child keeps running; delegate_result #{child_id} waits again")
        end

        result(child_id, "running", "wait canceled; the child keeps running; chi brings its reply as a delegate report")
      end

      # A person's message waits for this turn's next step (ReplyWait's
      # :message_waiting, Engine#input_waiting?): the wait ends with no reply
      # yet and the child untouched, as a cancel does. The cursor didn't
      # move, so the reply still comes (a delegate report, or the next
      # delegate_result).
      def message_waiting_result(child_id, reports: "off")
        head = "no reply yet: a message from the user is waiting; the child keeps running. Read the message first."
        if reports == "off"
          return result(child_id, "running", "#{head} delegate_result #{child_id} waits again; chi --attach #{child_id} shows it.")
        end

        result(child_id, "running",
               "#{head} chi brings its reply as a delegate report; delegate_result #{child_id} waits again only if " \
               "this turn needs it.")
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # A worker_gone wait's outcome when the child's worker never came up
      # (#boot_result).
      DID_NOT_START = "did_not_start"

      REPORT_NEXT_REPLY = "chi brings the child's next reply here by itself; don't wait for it with delegate_result."

      # Outcomes that tell the parent something about the child's state.
      REPORTED = %i[done no_reply error stopped waiting_for_answer worker_gone].freeze

      # Move the parent's cursor past what +wait+ reported: the reply it
      # gave, and the child as that same look loaded it (a fresh load could
      # swallow a turn that ended in between), so a later wait looks for a
      # later turn and a question already reported isn't reported again.
      # The follow-up's turn (DelegateCursor#turn) is done with once its end
      # was reported; a question keeps it. Nothing moves on a timeout or a
      # cancel.
      # @param wait [ReplyWait::Result]
      # @return [Advance, nil] the cursor and whether another path reported it
      def advance(parent_id, child_id, wait, state_dir:)
        return nil unless REPORTED.include?(wait.status) && wait.session

        already_reported = false
        cursor = DelegateCursors.update(parent_id, child_id, state_dir: state_dir) do |current|
          if (current.report_claim && current.report_claim.file == wait.file) ||
             (wait.status == :done && current.reply_file == wait.file)
            already_reported = true
            next current
          end

          current = current.with(reply_file: wait.file) if wait.status == :done
          current = current.with(turn: nil) unless wait.status == :waiting_for_answer
          current.with_baseline(ReplyWait.baseline_of(wait.session))
        end
        Advance.new(cursor: cursor, already_reported: already_reported)
      end

      def already_reported_result(child_id, file, state_dir:)
        path = if file.to_s.empty?
                 nil
               else
                 File.join(ReplyWait.reply_dir(child_id, state_dir: state_dir), file)
               end
        text = if path
                 "session: #{child_id}\nstatus: reported\nThe reply was already reported to this session (file: #{File.basename(file)})."
               else
                 "session: #{child_id}\nstatus: reported\nThe child's latest status was already reported to this session."
               end
        RefText.wrap(text, path)
      end

      # The tool result for how the wait ended.
      # @param wait [ReplyWait::Result]
      # @param report [Boolean] a delegate report's text (ChildReports), not
      #   the tool's: a question's last line says chi brings the next reply
      # @param reports [String] #reports_mode: what a timeout, a cancel or
      #   a question tells the model about the reply to come
      # @return [String]
      def finish(wait, child_id, timeout:, report: false, reports: "off")
        status = ParentReport.status(wait)
        # What the parent may pick on the child's question: config.yml
        # tightened by the child session's own parent_answers (the session
        # the wait read; none: config.yml's).
        strategy = Guardrails::ParentPolicy.for_session(wait.session)
        case wait.status
        when :done
          reply_result(child_id, status, wait.text)
        when :error
          result(child_id, status, "the child's worker failed: #{wait.text}; " \
                                   "#{"#{ParentReport.kept_line(child_id)}; " if wait.message_kept}its session shows what happened")
        when :stopped
          result(child_id, status, "the child was stopped (chi sessions stop); delegate with session: #{child_id} starts it again with a message")
        when :waiting_for_answer
          result(child_id, status, waiting_text(child_id, wait.question, report: report, reports: reports, strategy: strategy))
        when :canceled
          canceled_result(child_id, reports: reports)
        when :message_waiting
          message_waiting_result(child_id, reports: reports)
        when :no_reply
          result(child_id, status, "#{no_reply_text(wait, child_id, strategy: strategy)}; its session shows what happened")
        when :worker_gone
          gone = wait.outcome == DID_NOT_START ? WorkerLink.did_not_start : "the child's worker is gone (it stopped or crashed)"
          again = wait.message_kept ? ParentReport.kept_line(child_id) : "delegate with session: #{child_id} starts it again with a message"
          result(child_id, status, "#{gone}; #{again}")
        else
          timeout_result(child_id, timeout, reports: reports)
        end
      end

      # Point the cursor at the newest reply now, so only a later one counts
      # (a follow-up sent to a child that already answered), and take the
      # child's baseline before the follow-up goes in. No turn yet
      # (#mark_turn, once it went in).
      # @param child [Session] the child as loaded before sending
      def mark_seen(parent_id, child, state_dir:)
        newest = ReplyWait.newest_reply(child.id, state_dir: state_dir)
        DelegateCursors.update(parent_id, child.id, state_dir: state_dir) do |cursor|
          cursor.with(reply_file: newest, turn: nil).with_baseline(ReplyWait.baseline_of(child))
        end
      end

      # The follow-up went in: the child's turn it joins, whose reply the
      # wait takes (DelegateCursor#turn).
      # @param turn [String, nil]
      def mark_turn(parent_id, child_id, turn, state_dir:)
        DelegateCursors.update(parent_id, child_id, state_dir: state_dir) { |cursor| cursor.with(turn: turn) }
      end

      # A new child's baseline: as spawned, before its first turn ran, and
      # its first turn (Session#first_turn_id, the prompt's turn) as the
      # one waited for: queued (ReplyWait::Target.from_cursor), so the
      # window between its worker going live and that turn's mark doesn't
      # read as a merge into another turn.
      # @param child [Session] the session spawn_session returned
      def mark_started(parent_id, child, state_dir:)
        DelegateCursors.update(parent_id, child.id, state_dir: state_dir) do |cursor|
          cursor.with(turn: child.first_turn_id).with_baseline(ReplyWait.baseline_of(child, question_id: nil))
        end
      end

      # How Delegate's boot await ended when no worker came up
      # (Delegate.await_worker): :gone is worker_gone ("its worker did not
      # start"), :timeout and :canceled read as a wait's own.
      # @param boot [Symbol] :gone, :timeout or :canceled
      def boot_result(child_id, boot, timeout:, peers:)
        reports = reports_mode(peers)
        case boot
        when :canceled then canceled_result(child_id, reports: reports)
        when :timeout then timeout_result(child_id, timeout, reports: reports)
        else
          finish(ReplyWait::Result.new(status: :worker_gone, outcome: DID_NOT_START, message_kept: task_kept(child_id, peers)),
                 child_id, timeout: timeout, reports: reports)
        end
      end

      # Whether what was sent to a child with no worker still waits there
      # (ReplyWait.message_kept): its first task or the follow-up.
      def task_kept(child_id, peers)
        sd = peers.state_dir || Session.default_state_dir
        turn = DelegateCursors.get(peers.session_id, child_id, state_dir: sd).turn
        ReplyWait.message_kept(Session.load(child_id, state_dir: sd), turn, session_dir: Session.session_dir(child_id, state_dir: sd))
      end

      def reply_result(child_id, status, text)
        "session: #{child_id}\nstatus: #{status}\n---\n#{cut(text)}"
      end

      # ParentReport's line for a turn that left no reply, about the child.
      def no_reply_text(wait, child_id, strategy: nil)
        ParentReport.no_reply_line(wait, child_id, strategy: strategy).sub(/\Athe turn/, "the child's turn")
      end

      def result(child_id, status, text)
        "session: #{child_id}\nstatus: #{status}\n#{text}"
      end

      # The cursor didn't move (#advance), so the reply still comes as a
      # delegate report when this parent can get one.
      def timeout_result(child_id, timeout, reports: "off")
        head = "no reply yet after #{timeout.to_i} s; the child keeps running."
        if reports == "off"
          return result(child_id, "running",
                        "#{head} delegate_result #{child_id} waits again; chi --attach #{child_id} shows it.")
        end

        result(child_id, "running",
               "#{head} #{report_comes(reports)}, so carry on or end your turn. Only if this turn can't go on without it: " \
               "delegate_result #{child_id} waits again. chi --attach #{child_id} shows it.")
      end

      # How the reply comes as a delegate report (#reports_mode "wake" or "queue").
      def report_comes(reports)
        if reports == "queue"
          return "chi adds its reply to your turn at its next step, or to your next turn, as a delegate report " \
                 "(you are not woken while idle)"
        end

        "chi brings its reply here by itself as a delegate report when it ends its turn (also after you end yours)"
      end

      # Nobody answered the child's card here and it waits for the user
      # (DelegateRelay::Outcome#left_open).
      def left_open_result(child_id, reports: "off")
        comes = if reports == "off"
                  "delegate_result #{child_id} waits for its reply after that."
                else
                  "#{report_comes(reports)}; don't wait for it with delegate_result."
                end
        result(child_id, "question", "The child can't go on until the user answers its question there. #{comes}")
      end

      # The whole question, as `chi send --wait` prints it (ParentReport):
      # its text, options and the commands that answer it.
      # A step-limit question (kind continue) is the parent model's to
      # decide (it isn't relayed: Continue grants no permission): continue
      # it with chi answer through execute, send a follow-up instead, or
      # report back.
      # A report's last line differs (+report+): "waits again" made models
      # call delegate_result right after answering Continue.
      # The tool's last line follows #reports_mode.
      def waiting_text(child_id, pending, report: false, reports: "off", strategy: nil)
        text = "Child #{child_id} is #{ParentReport.question_text(pending, session_id: child_id, strategy: strategy)}"
        if ParentReport.continue?(pending) && ParentReport.may_continue?(pending, strategy: strategy)
          text += "The child ran out of steps before it answered. Decide: continue it (run the chi answer command " \
                  "above with execute) if it is getting somewhere; send it a narrower follow-up with delegate " \
                  "session: #{child_id} (that drops the question); or stop it and report back to your user.\n"
        elsif ParentReport.continue?(pending)
          # guardrails.parent_answers: hard: continuing is the user's.
          text += "The child ran out of steps before it answered. Decide: send it a narrower follow-up with delegate " \
                  "session: #{child_id} (that drops the question); or stop it (the chi answer Stop command above, " \
                  "with execute) and report back to your user, who may continue it.\n"
        end
        return "#{text}#{REPORT_NEXT_REPLY}" if report
        return "#{text}delegate_result #{child_id} waits again once it is answered." if reports == "off"

        "#{text}Once it is answered, chi brings the child's next reply here as a delegate report; " \
          "delegate_result #{child_id} waits for it only if this turn needs it."
      end

      def cut(text)
        text = OutputGuardrails.safe_utf8(text)
        return text if text.bytesize <= TRUNCATE_AT_BYTES

        preview = OutputGuardrails.head_tail_from_string(content: text, preview_bytes: PREVIEW_BYTES)
        [
          "truncated=true",
          "preview_strategy=head_tail",
          "reply_bytes=#{text.bytesize}",
          "returned_preview_bytes=#{preview.returned_preview_bytes}",
          "omitted_bytes=#{preview.omitted_bytes}",
          "[TRUNCATED_PREVIEW_HEAD]",
          preview.head,
          "[... omitted #{preview.omitted_bytes} bytes ...]",
          "[TRUNCATED_PREVIEW_TAIL]",
          preview.tail
        ].join("\n")
      end
    end
  end
end
