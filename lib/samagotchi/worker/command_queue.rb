# frozen_string_literal: true

require_relative "../client_id"
require_relative "../command_intake"
require_relative "../known_input"
require_relative "../log"
require_relative "../message_time"
require_relative "../session_commands"
require_relative "../session_inbox"
require_relative "../session_setting"
require_relative "../task_transcript"
require_relative "../task_watch"
require_relative "../tools/task_runtime"
require_relative "../turn_checkpoint"
require_relative "../private_run"
require_relative "../asker_link"

module Samagotchi
  class Worker
    # Session commands between turns: the loop runs what #run_queued_commands
    # finds in @command_queue (/model, !rollback, !cmd, /more ...) before
    # any queued prompt, and refuses or drops what arrives mid-turn. Includes
    # the "what waits" predicates #input_pending?, #held_for_offer? and
    # #nothing_queued?. LOCK RULE: the queue is touched with the event log held
    # (@event_log.synchronize): #on_command on a Bridge thread, the pops
    # and re-pushes in #next_ready_command, #refuse_queued_commands and
    # #drop_queued_commands. The `empty?` peeks (those, #input_pending?,
    # #nothing_queued?, #start's next_turn_waiting lambda) are benign by
    # design. Writes @command_queue's contents (created in #initialize).
    # Reads @engine, @event_log, @turn_state, @session_dir, @commands (built in #start),
    # @continue_offer, @shell_stop, @task_wakes, @turn_end_seq, @turn_end_type (#start's observer),
    # @turn_flow and @waker.
    module CommandQueuePart
      # How much of a command's output goes into its :command_ran, in chars.
      # Room for a real listing (/guardrails with a bundle's rules, /models):
      # the event lives only in the Bridge's ring (256 events, in memory) and
      # on the streams, a session file doesn't hold it.
      COMMAND_OUTPUT_LIMIT = 64 * 1024
      BUSY_OUTPUT = "busy: wait for the turn to end"
      # !rollback mid-turn would mean "the turn I'm in".
      ROLLBACK_BUSY_OUTPUT = "busy: Ctrl-C the turn first, then !rollback"

      private

      # Whether a command or an input file waits to run (WorkerIdleExit's
      # :input_queued). A participant's file held for the Continue offer
      # (#held_for_offer?) doesn't count: what waits is the owner's answer,
      # the policy's :continue_offered.
      def input_pending?
        !@command_queue.empty? || SessionInbox.find_new_input_files(@session_dir).any? { |file| !held_for_offer?(file) }
      end

      # Whether +input_file+ waits for the owner's answer to the Continue
      # offer that stands (#run_input_files).
      def held_for_offer?(input_file) = @turn_flow&.awaiting_continue? && SessionInbox.participant_input?(input_file)

      # No input file or queued command waits: the loop would go idle.
      def nothing_queued? = @command_queue.empty? && SessionInbox.find_new_input_files(@session_dir).empty?

      # The queued commands that may run now, in order, up to one whose
      # after_file (D1) still waits in the inbox: it and those behind it stay
      # queued.
      # @return [Boolean] whether any command ran
      def run_queued_commands
        ran = false
        # A signalled worker runs no more (a /more would start a turn).
        while !signalled? && (command = next_ready_command)
          run_command(command)
          ran = true
        end
        ran
      end

      # Pops the first queued command if it may run now (its after_file is
      # taken), else none: one behind it waits too, in arrival order (an idle
      # /model Y that came just after the turn ended stays behind a /model X
      # still waiting for a prompt sent before it). With the event log held,
      # as the Bridge queues.
      def next_ready_command
        return nil if @command_queue.empty?

        @event_log.synchronize do
          commands = drain_commands
          first = commands.first
          ready = first && ready_command?(first) ? commands.shift : nil
          commands.each { |command| @command_queue << command }
          ready
        end
      end

      # A participant's file held for the Continue offer (#run_input_files)
      # doesn't hold a command back: that command may be the owner's answer.
      def ready_command?(command)
        return true if command.after_file.nil?

        SessionInbox.find_new_input_files(@session_dir).none? do |path|
          File.basename(path) <= command.after_file && !held_for_offer?(path)
        end
      end

      def drain_commands
        commands = []
        while (command = next_command)
          commands << command
        end
        commands
      end

      # A command a turn refuses (:refuse while it ran, S1) is answered busy:
      # at the turn's iteration boundaries (mid_turn: all of them), and when
      # it ends (the ones queued before its end event; later ones run next).
      # A queued one (:queue) stays for after the turn, but a !cmd after a
      # canceled or failed turn (D4): running it would close the rollback
      # window the turn left, so it is dropped. With the event log held, so
      # a command the Bridge queues meanwhile stays behind the ones kept, in
      # arrival order. One that comes after the empty look is the next
      # boundary's (or end's), as it would be.
      def refuse_queued_commands(mid_turn: false)
        return if @command_queue.empty?

        @event_log.synchronize do
          drain_commands.each do |command|
            during = mid_turn || command.after_seq.to_i < @turn_end_seq
            case (during ? turn_answer(command, ended: !mid_turn) : :keep)
            when :refuse then announce_command(command, status: "busy", output: busy_output(command), changed: [])
            when :drop then drop_command(waiting_for_turn_end(command), "turn #{@turn_end_type == :turn_failed ? "failed" : "canceled"}: " \
                                                                        "#{command.line} not run; send it again")
            else @command_queue << (during ? waiting_for_turn_end(command) : command)
            end
          end
        end
      end

      # What a turn does with +command+, queued while it ran: :refuse, :drop
      # (D4, once it +ended+) or :keep. One queued idle just as the turn
      # began (:loop) goes by its line's policy (a show form waits too).
      def turn_answer(command, ended:)
        policy = command.mid_turn
        policy = @engine.command_registry.mid_turn(command.line) if policy == :loop
        return :refuse if policy == :refuse
        return :drop if ended && policy == :queue && shell_command?(command) &&
                        %i[turn_canceled turn_failed].include?(@turn_end_type)

        :keep
      end

      # +command+, kept for after the turn. One queued idle just as the turn
      # began (:loop) whose line waits for a turn's end (/model X, !cmd) is
      # marked as one queued mid-turn: its command_queued (waits) tells the
      # UIs now, and its command_ran says queued.
      def waiting_for_turn_end(command)
        return command unless command.mid_turn == :loop && @engine.command_registry.mid_turn(command.line) == :queue

        @event_log.announce(type: :command_queued, **command.event_fields, waits: "turn_end")
        command.with(mid_turn: :queue)
      end

      def shell_command?(command) = @engine.command_registry.lookup(command.line)&.id == :shell

      def busy_output(command)
        @engine.command_registry.lookup(command.line)&.id == :rollback ? ROLLBACK_BUSY_OUTPUT : BUSY_OUTPUT
      end

      # +command+ won't run: its sender (a UI's queued bubble) is told.
      def drop_command(command, output)
        announce_command(command, status: "dropped", output: output, changed: [])
      end

      # The worker leaves with commands still queued (a stop, a crash): each
      # one's sender is told it won't run, so no UI shows it waiting for good.
      def drop_queued_commands
        return if @command_queue.nil? || @command_queue.empty? || @engine.nil?

        @event_log.synchronize do
          drain_commands.each { |command| drop_command(command, "dropped: the session's worker stopped before it ran") }
        end
      rescue StandardError => e
        Log.warn(:worker, "drop_commands_failed", error: e.class.name, msg: e.message)
      end

      def next_command
        @command_queue.pop(true)
      rescue ThreadError
        nil
      end

      def run_command(command)
        awaiting = @continue_offer.awaiting?
        result, shown = shell_run?(command) ? run_shell_line(command) : run_command_line(command)
        resolved = @continue_offer.resolved?(awaiting, result)
        @event_log.synchronize do
          @continue_offer.announce_resolved(result, command) if resolved
          announce_command(command, status: result.status.to_s, output: result.output, changed: Array(result.changed),
                                    confirm: result.confirm)
          shown.each { |event| @event_log.announce(event) }
        end
        save_or_log(:command) { save_session } unless Array(result.changed).empty?
        user_input(command.client_id) if resolved
        @continue_offer.after_command(result, resolved: resolved)
        @continue_offer.run_continue_turn(command) if result.resume
      end

      # Whether +command+ is a shell line (`!cmd`) that will run: not one its
      # sender may not send, nor a lone `!`, nor a card's action (its line
      # is shown nowhere).
      def shell_run?(command)
        !command.card && shell_command?(command) && !CommandIntake.refused?(command.line, command.client_id) &&
          !command.line.strip.delete_prefix(SessionCommands::SHELL_BANG_PREFIX).strip.empty?
      end

      # A shell command, from its :command_started until it ended or a UI
      # or a signal stopped it (ShellStop).
      def run_shell_line(command)
        stop = nil
        ran = @shell_stop.run(command.command_id) do |cancellation|
          stop = cancellation
          announce_started(command)
          run_command_line(command, cancellation: cancellation)
        end
        settle_shell_task(ran.first.output, stop)
        ran
      end

      # A shell command that went on as a background task at its limit. The
      # session is saved first: it owns the task by that message alone. A
      # Stop that came during the hand-over (answered 202, +stop+'s reason)
      # ends the task here; a signal's leaves it running, as a session's stop
      # leaves every task.
      def settle_shell_task(output, stop)
        id = TaskTranscript.handed_over_id(output) or return
        save_or_log(:command) { save_session }
        if stop.reason == :command_stopped
          record, error = Tools::TaskRuntime.stop_task(id, by: "user")
          return unless error || record.running?

          Log.warn(:worker, "shell_task_not_stopped", task_id: id, error: error)
        end
        @task_wakes.watch_shell(id, limit_sec: output[TaskWatch::HANDED_OVER_LIMIT, 1]&.to_i)
      end

      # A shell command may take a while: the UIs show it running until its
      # command_ran (Bridge#snapshot's running_command, for one that joins).
      def announce_started(command)
        event = { type: :command_started, **command.event_fields, at: MessageTime.iso(MessageTime.now) }
        event[:queued] = true if command.waits_for_turn_end?
        @event_log.announce(event)
      end

      # @return [Array(SessionCommands::Result, Array<Hash>)] the result, and
      #   the cards and notices it showed, held: they follow its command_ran,
      #   as its output
      # +confirm+ and +user_ui+ come from the client id; only the line the
      # worker runs for the agent's approved plugin switch (PluginSwitchesPart)
      # passes them itself, with +asked_by+ :agent.
      def run_command_line(command, confirm: confirm?(command), user_ui: user_ui?(command), asked_by: nil, cancellation: nil)
        @engine.holding_announcements do
          command_result(command) do
            @commands.run(command.run_line, confirm: confirm, as_parent: as_parent?(command), user_ui: user_ui,
                                            yours: yours?(command), older_chi: older_chi?(command), **{ asked_by: asked_by, cancellation: cancellation }.compact)
          end
        end
      end

      # A shell line from a sender that may not run one (CommandIntake: a
      # delegate's task, a schedule's prompt, a plugin's message): not run,
      # its command_ran an error with the one refusal text.
      def shell_refused(command)
        Log.warn(:worker, "shell_line_refused", client_id: command.client_id)
        SessionCommands::Result.new(status: :error, output: CommandIntake::REFUSED, changed: [])
      end

      # Whether +command+ asks before a costly /thinking or /reasoning-history
      # change (CacheConfirm): only a person at a web tab or a TUI sees the
      # question; chi send, a delegate, a plugin and a card's action apply it.
      def confirm?(command) = ClientId.interactive?(command.client_id) && !command.card

      # Whether +command+ is a parent agent's (chi answer's marker, which chi
      # send and a parent's attach give a /more yes too, or an agent's
      # id that reached the worker unmapped): held to
      # guardrails.parent_answers (SessionCommands#continue_answer).
      def as_parent?(command)
        command.client_id.to_s == ClientId::CLI_ANSWER || ClientId.agent?(command.client_id)
      end

      # Whether +command+ is a user's at a UI (a web tab, a chi TUI, a card's
      # click), not a parent agent's: only such a line loosens
      # /parent-answers. chi send, a delegate's follow-up, a plugin and an
      # input with no client never do (ParentAnswersCommand).
      def user_ui?(command) = ClientId.interactive?(command.client_id) && !as_parent?(command)

      # Whether a /continue line can only be an older chi's answer to the
      # step limit (this one's page and terminal run /continue themselves:
      # ContinueLine, and its agents' lines are /more):
      # chi answer's marker, or a page's button or a terminal's answer, which
      # carry no enqueued_id as a line typed in the page's composer does.
      # Drop it with the previous release's clients.
      def older_chi?(command)
        command.client_id.to_s == ClientId::CLI_ANSWER || (ClientId.interactive?(command.client_id) && command.enqueued_id.nil?)
      end

      # Whether +command+ is the user's own line (a web tab, a chi TUI, a
      # card's click, chi send from the user's script), not an agent's nor
      # chi answer's (#as_parent?): only such a line changes /edits
      # (messages-edit design 6; an agent's way in is forget_outputs).
      # Fails closed: an id chi doesn't know is nobody's.
      def yours?(command) = ClientId.owner?(command.client_id)

      # The block's Result for +command+; one that raised, or found no
      # command for the line, is an error Result saying so. Its id is written
      # down before it runs (KnownInput): a worker that dies in it must not
      # have the next one run it again.
      # @return [SessionCommands::Result]
      def command_result(command)
        return shell_refused(command) if CommandIntake.refused?(command.line, command.client_id)

        if command.enqueued_id
          @turn_state.note_command_id(command.enqueued_id, :running)
          # Private arguments (/callback's code) leave no trace on disk.
          digest = KnownInput.digest(command.line) unless command.private_args
          KnownInput.mark_taken(@session_dir, command.enqueued_id, kind: KnownInput::COMMAND, digest: digest)
        end
        yield || SessionCommands::Result.new(status: :error, output: "not a session command", changed: [])
      rescue StandardError => e
        SessionCommands::Result.new(status: :error, output: "#{command.line.split.first}: #{e.message}", changed: [])
      end

      # A session command from the Bridge, called with the event log held:
      # an anytime one starts now, any other is queued for the loop (and
      # refused if a turn runs: #refuse_queued_commands). While a turn runs
      # the line's policy decides (a show form like /model runs now); idle,
      # only an always-anytime command (/help) runs beside the loop, so an
      # idle /model X then /model run in order. A turn starting or ending
      # right now may see the other side: the line is only shown early or
      # run in order.
      #
      # A queued one (:queue) keeps arrival order with the prompts (D1): it
      # runs once every input file written before it is taken (after_file,
      # the newest one now; names compare, not clocks), so a prompt sent
      # before it runs first and one sent after it runs after. One that came
      # in an input file runs once that file is taken (+after_file+).
      # @return [Symbol] the policy it applied (the Bridge marks an anytime
      #   one's command_queued, and a queued one's): :anytime, :queue or
      #   :refuse while a turn runs, :loop idle
      def on_command(command, after_file: nil)
        return start_private_command(command) if command.held

        registry = @engine.command_registry
        policy = if @turn_state.running? then registry.mid_turn(command.line)
                 else registry.anytime?(command.line) ? :anytime : :loop
                 end
        if policy == :anytime
          start_anytime_command(command)
          return policy
        end

        after_file ||= newest_input_file if policy == :queue
        # The count says which turn ends came before it.
        @command_queue << command.with(after_seq: @event_log.event_count, mid_turn: policy, after_file: after_file)
        @waker.wake
        policy
      end

      # @return [String, nil] the newest input file waiting (its basename)
      def newest_input_file
        SessionInbox.find_new_input_files(@session_dir).map { |path| File.basename(path) }.max
      end

      # An anytime command (/help, a plugin's /btw; D8) runs now, on its own
      # thread, never queued behind a turn: it is never busy. The Bridge calls
      # this with the event log held, so its command_ran (announced when it
      # finishes) comes after its command_queued. The cards it shows go out at
      # once (btw's "thinking…" card), after its command_queued, which the
      # UIs draw its line at (Engine#running_anytime). Its handler reads
      # copies (ctx.messages) and shows things through ctx only. One that
      # changed the session (/title, /recap off: fields no turn writes) is
      # saved here, as a queued one is (#run_command), through Session#save,
      # which takes the session's lock and writes a running turn's checkpoint
      # (as WorkerSignals' save off the turn thread does), so the turn's own
      # saves keep it.
      def start_anytime_command(command)
        @engine.spawn_anytime(@engine.command_registry.command_name(command.line)) do
          result = command_result(command) do
            @engine.running_anytime do
              @commands.run(command.run_line, confirm: confirm?(command), as_parent: as_parent?(command), user_ui: user_ui?(command),
                                              yours: yours?(command))
            end
          end
          # Saved before its command_ran: a client that reads the file on the reply finds it.
          save_or_log(:command) { save_session } unless Array(result.changed).empty?
          announce_command(command, status: result.status.to_s, output: result.output, changed: Array(result.changed),
                                    anytime: true, confirm: result.confirm)
          # It may have left a note (/objectives): an idle loop takes it now, not
          # at the fallback tick. Harmless otherwise: one more pass.
          @waker.wake
        rescue StandardError => e
          Log.warn(:worker, "anytime_command_failed", line: command.line, error: e.class.name, msg: e.message)
        end
      end

      # A private command's held request (chi.command private: true; the
      # Bridge's held POST /command, with the event log held): it runs now,
      # on its own thread (Engine#spawn_private), a turn running or not, and
      # its result goes only to the PrivateRun the Bridge waits on. Never
      # announced: no command_queued, no command_ran, no TurnCheckpoint
      # outcome. The session is still saved when the block changed it. A
      # late or failed run logs one line naming the command only: never its
      # line, values or answer.
      # @return [PrivateRun, Symbol] the run, or :busy (PrivateRun::MAX run)
      def start_private_command(command)
        run = PrivateRun.new
        name = @engine.command_registry.command_name(command.line)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        deliver = lambda do |result|
          next if run.deliver(result)

          Log.info(:worker, "private_command_late", command: name,
                                                    seconds: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1))
        end
        thread = @engine.spawn_private(limit: private_max, deliver: deliver) do
          private_result(command, name)
        # Whatever ended the handler (a NotImplementedError, a LoadError, a
        # SystemStackError), the asker gets an answer now, not a false 504;
        # a signal or an exit is answered first, then goes on.
        rescue Exception => e # rubocop:disable Lint/RescueException -- answered, and a signal or exit re-raised
          failed = private_failed(name, e)
          next failed unless e.is_a?(SignalException) || e.is_a?(SystemExit)

          deliver.call(failed)
          raise
        end
        thread ? run : :busy
      end

      # A private command's error answer: its name and the error's class
      # only (no line, no message: they may hold its words), logged so.
      def private_failed(name, error)
        Log.warn(:worker, "private_command_failed", command: name, error: error.class.name)
        SessionCommands::Result.new(status: :error, output: "#{name}: #{error.class}", changed: [])
      end

      # How many private commands run at once (PrivateRun::MAX).
      def private_max = @private_max || PrivateRun::MAX

      # +command+'s Result, run as the asker's (AskerLink), with its values.
      # @return [SessionCommands::Result]
      def private_result(command, name)
        result = command_result(command) do
          AskerLink.as(AskerLink.from_wire(command.web)) do
            @engine.running_anytime do
              @commands.run(command.run_line, confirm: false, as_parent: false, user_ui: user_ui?(command),
                                              values: command.values)
            end
          end
        end
        save_or_log(:command) { save_session } unless Array(result.changed).empty?
        result
      rescue StandardError => e
        private_failed(name, e)
      end

      # @param anytime [Boolean] an anytime command's: its line was shown at
      #   its command_queued already
      # @param confirm [CacheConfirm::Confirm, nil] the change asks first: the
      #   line that applies it (the TUI's prefill, the web's Apply button)
      def announce_command(command, status:, output:, changed:, anytime: false, confirm: nil)
        TurnCheckpoint.record_command_outcome(@session_dir, command.enqueued_id, status: status)
        @turn_state.note_command_id(command.enqueued_id, KnownInput::NOT_RUN.include?(status) ? nil : :ended) if command.enqueued_id
        # Any bytes (a !cmd's): one that JSON can't take would end every stream
        # that reaches this event, for as long as the ring holds it.
        text = output.to_s.scrub("?")
        event = { type: :command_ran, **command.event_fields, status: status, output: command_output_shown(text),
                  changed: changed.map(&:to_s), model_name: @engine.effective_model_ref,
                  model_alias: @engine.model_alias }
        event[:anytime] = true if anytime
        # A served model's id now (the UIs' "served · <id>"); none for any other.
        served_id = @engine.served_model_id
        event[:model_served] = served_id if served_id
        # The session's title after /title (nil: cleared), for the TUIs' row.
        event[:title] = @engine.session&.title if changed.include?(:title)
        # A /reload changed the session's commands: the list every UI offers
        # now (the snapshot's own; read under the event log's lock, so no
        # stream replays an older list over a newer snapshot's).
        event[:commands] = @engine.command_registry.listing if changed.include?(:commands)
        # A /reload dropped a bundle's failure lines: the plugins' line that
        # stands now (nil: none), which the Bridge keeps for later UIs in
        # place of its kept ones (CardStore); no UI draws it.
        event[:plugin_warning] = @engine.plugin_warning if changed.include?(:plugin_warnings)
        # Its line was shown at its command_queued (waits: turn_end).
        event[:queued] = true if command.waits_for_turn_end?
        # The chips the command moved (SessionSetting#changed_by): what the next
        # turn runs under now (/llm-context, /thinking, /reasoning-history,
        # /toolkit, and /model for the model's).
        SessionSetting::ALL.each { |setting| event[setting.key] = setting.summary(@engine) if setting.changed_by?(changed) }
        event[:confirm] = confirm.to_h if confirm
        event[:output_truncated] = true if text.length > COMMAND_OUTPUT_LIMIT
        @event_log.announce(event)
      end

      # +text+ as its :command_ran carries it: over the limit, its head to a
      # line's end (one long line is cut where it must be), then a line that
      # says so: every UI prints this text as it is.
      def command_output_shown(text)
        return text if text.length <= COMMAND_OUTPUT_LIMIT

        kept = text[0, COMMAND_OUTPUT_LIMIT]
        line_end = kept.rindex("\n")
        kept = kept[0, line_end] if line_end && line_end > COMMAND_OUTPUT_LIMIT / 2
        "#{kept}\n[cut: #{kept.length} of #{text.length} chars: a command's output stops here]"
      end
    end
  end
end
