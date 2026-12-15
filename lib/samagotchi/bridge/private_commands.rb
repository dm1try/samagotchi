# frozen_string_literal: true

require_relative "../asker_link"
require_relative "../command_intake"
require_relative "../log"
require_relative "../private_run"
require_relative "../queued_command"
require_relative "../turn_checkpoint"

module Samagotchi
  class Bridge
    # A private command's road through the Bridge (chi.command private: true,
    # docs/plugins.md; docs/internals/bridge.md, Private commands): a held
    # POST /command runs it (#run_held_command), every other way in refuses
    # it with its name alone (#private_refused, #refuse_queued). Mixed into
    # Bridge (#fetched, #command_registry, #stopped?, #expired?,
    # #deadline_passed, #session_dir, @event_log, @on_command,
    # @private_wait).
    module PrivateCommands
      # Values on a command that takes none (a public one's form is not in
      # this build).
      VALUES_REFUSED = [{}, 400, { error: "bad_values", detail: "values are for a private command's held request" }].freeze

      private

      # 400 private_command for +line+ that came any other way than a held
      # POST /command (+place+: which route, for the log line).
      def private_refused(line, place)
        name = command_registry.command_name(line)
        Log.warn(:bridge, "private_command_refused", place: place, command: name)
        CommandIntake.private_refused(name, command_registry.fallback_words(line))
      end

      # A private command's held request (chi.command private: true, POST
      # /command with held: true): it runs now on its own thread, a turn
      # running or not, and its answer is this reply's, never announced (no
      # command_queued, no command_ran). The stop and deadline checks and the
      # run's start are one step of the event log, as a queued command's; the
      # wait is outside it. 200 {status: ok|error, output, field, reply,
      # fallback (true when core's fallback of the name answered)}, 409
      # private_busy (PrivateRun::MAX run), 504 command_timeout (no answer
      # within @private_wait: the handler runs on, its answer dropped; its
      # detail is PrivateRun.timeout_words, which a terminal prints alone), 400
      # bad_values. +values+ come with the name alone; +web+ is chi web's
      # (kept whole: #web_facts).
      # A held command chi web relays with wake: false (a look, as a panel
      # opening): it doesn't count as a client's activity, so a look never
      # holds off the idle exit.
      def unwoken_look?(handler, body)
        return false unless handler == :handle_command && body.to_s.include?('"wake"')

        parsed = JSON.parse(body.to_s)
        parsed.is_a?(Hash) && parsed["held"] == true && parsed["wake"] == false
      rescue JSON::ParserError
        false
      end

      # chi web's web: hash, whole and opaque here (its keys are the link
      # builder's: AskerLink.from_wire reads them in the run); nil for none.
      def web_facts(web) = web.is_a?(Hash) ? web.transform_keys(&:to_s).freeze : nil

      def run_held_command(session_id, line, parsed, client_id:, deadline:)
        name = command_registry.command_name(line)
        values = fetched(parsed, "values")
        unless values.nil?
          return [{}, 400, { error: "bad_values", detail: "values must be an object of name => value" }] unless values.is_a?(Hash)
          return [{}, 400, { error: "bad_values", detail: "send #{name} alone with values, or its words without" }] if line != name
        end
        command = QueuedCommand.mint(line, client_id: client_id, private_args: true)
                               .with(values: values, held: true, web: web_facts(fetched(parsed, "web")))
        run = @event_log.synchronize do
          intake_open!
          next nil if expired?("command_expired", deadline, sid: session_id, client_id: client_id)

          @on_command.call(command)
        end
        return deadline_passed("command") if run.nil?
        return [{}, 409, { error: "private_busy", detail: "#{name}: #{PrivateRun::MAX} run already; try again in a moment" }] if run == :busy

        result = run.wait(@private_wait)
        unless result
          return [{}, 504, { error: "command_timeout", detail: PrivateRun.timeout_words(name, @private_wait) }]
        end

        answer = { status: result.status == :ok ? "ok" : "error", output: result.output.to_s, field: result.field,
                   reply: result.reply&.to_wire }
        # Core's fallback of the name answered (Entry#fallback): the bundle
        # that owns it was installed after this worker started, so a panel
        # says to restart the session.
        answer[:fallback] = true if command_registry.fallback_words(line)
        [{}, 200, answer]
      end

      # #queue_command's refusal: announced as the command's error, with the
      # hidden line and the name alone in its words and its log line.
      def refuse_queued(command, line, private_command)
        name = command_registry.command_name(line)
        Log.warn(:bridge, "private_command_refused", place: "queue_command", command: name)
        TurnCheckpoint.record_command_outcome(session_dir, command.enqueued_id, status: "error")
        output = if private_command
                   CommandIntake.private_refusal(name, command_registry.fallback_words(line))
                 else
                   CommandIntake.private_args_refused(name)[2][:detail]
                 end
        @event_log.announce(type: :command_ran, **command.event_fields, status: "error", output: output, changed: [],
                            error: CommandIntake::PRIVATE_COMMAND_ERROR)
        command.command_id
      end
    end
  end
end
