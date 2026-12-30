# frozen_string_literal: true

require_relative "../command_intake"
require_relative "../known_input"
require_relative "../log"
require_relative "../queued_command"
require_relative "../session_command_catalog"
require_relative "../session_inbox"
require_relative "private_commands"

module Samagotchi
  class Bridge
    # The command route: POST command (a session command for the worker loop),
    # and the queueing a command sent as a message shares. Mixed into Bridge
    # (what TurnRoutes names, its #known_input and #known_reply, and
    # #run_held_command, #private_refused).
    module CommandRoutes
      private

      # Queue a session command (/model, /models, !rollback, !cmd, /continue)
      # for the worker loop, which runs it between turns and announces
      # :command_ran (busy while a turn runs). Answers at once: the queueing
      # and its :command_queued are one step of the event log, so the
      # :command_ran always comes after. Only the syntax is checked here. A
      # past +deadline+ (see #handle_post_turn), checked with the event log
      # held: 408 deadline_passed, not run. Every command is checked, the
      # read-only ones (/models) too: its client said it didn't run.
      # Returns [headers, status, body].
      def handle_command(session_id, body)
        return [{}, 501, { error: "commands_unavailable" }] unless @on_command

        parsed = parse_json(body)
        return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }] unless parsed.is_a?(Hash)

        line = fetched(parsed, "line").to_s.strip
        # The Engine's own commands: the built-ins and its plugins' (a card's
        # action is a plugin command line).
        unless command_registry.command?(line)
          known = command_registry.entries.reject { |entry| entry.local || entry.fallback }.map { |entry| SessionCommandCatalog.display_name(entry) }.sort
          detail = "not a session command: #{line[0, 80]} (known: #{known.join(", ")}; /help lists them)"
          return [{ "Allow" => "POST" }, 400, { error: "unknown_command", detail: detail }]
        end

        client_id = fetched(parsed, "client_id")
        return UNNAMED_COMMAND_REPLY if client_id.to_s.strip.empty?

        # As for a command sent as a message (CommandIntake: refused? first, then allowed?).
        if CommandIntake.refused?(line, client_id) || !CommandIntake.allowed?(client_id)
          Log.warn(:bridge, "command_refused", client_id: client_id)
          return [{}, 403, { error: CommandIntake::REFUSED_ERROR, detail: CommandIntake.refusal(line) }]
        end

        deadline = fetched(parsed, "deadline")
        return BAD_DEADLINE unless deadline_valid?(deadline)

        if command_registry.private_command?(line)
          return run_held_command(session_id, line, parsed, client_id: client_id, deadline: deadline) if fetched(parsed, "held") == true

          return private_refused(line, "command")
        end
        return PrivateCommands::VALUES_REFUSED unless fetched(parsed, "values").nil?

        enqueued_id = fetched(parsed, "enqueued_id")
        queue_command_request(session_id, line, client_id: client_id, deadline: deadline, card: fetched(parsed, "card") == true,
                                                enqueued_id: (enqueued_id if SessionInbox.valid_enqueued_id?(enqueued_id)))
      end

      # Queues +line+ (a session command) for the worker and announces its
      # :command_queued, unless +deadline+ has passed. Returns [headers,
      # status, body]: 202 with its command_id, or 408. +author+: a POST
      # /turn's (a /word sent as a message). +enqueued_id+: the sender's id for
      # the line (nil: none); one this session had already runs nothing
      # (TurnRoutes#known_reply).
      def queue_command_request(session_id, line, client_id:, deadline: nil, card: false, author: nil, enqueued_id: nil)
        # A card's action: the UIs leave its line out (the card is the echo). Hidden args: /callback's, /edits apply's.
        command = QueuedCommand.mint(line, client_id: client_id, card: card, author: author, private_args: command_registry.private_args?(line))
                               .with(enqueued_id: enqueued_id)
        ack = { status: "accepted", command_id: command.command_id, session_id: @session_id }
        digest = KnownInput.digest(line)
        known = nil
        queued = @event_log.synchronize do
          raise IntakeClosed if stopped?
          next :known if enqueued_id && (known = known_input(enqueued_id))
          next :expired if expired?("command_expired", deadline, sid: session_id, client_id: command.client_id)

          if enqueued_id
            @turn_state.reserve_enqueued_id(enqueued_id, held: true)
            remember_enqueued_request(enqueued_id, digest, ack)
          end
          queue_command_locked(command)
          :queued
        end
        return known_reply(enqueued_id, known, digest) if queued == :known
        return deadline_passed("command") if queued == :expired

        [{}, 202, ack]
      end

      # With the event log held. +on_command+ answers what it did with the
      # line (Commands::Registry::MID_TURN).
      def queue_command_locked(command, after_file: nil)
        policy = after_file ? @on_command.call(command, after_file: after_file) : @on_command.call(command)
        # An anytime command runs now, beside a turn (D8): the UIs show its
        # line here, so the cards it shows come after it. A queued one runs
        # when the turn ends: the UIs show it waiting until it starts or its
        # command_ran. So does one sent idle while a shell command runs.
        marks = case policy
                when :anytime then { anytime: true }
                when :queue then { waits: "turn_end" }
                when :loop then @accumulator.running_command ? { waits: "command_end" } : {}
                else {}
                end
        @event_log.announce(type: :command_queued, **command.event_fields, **marks)
      end
    end
  end
end
