# frozen_string_literal: true

require "json"
require_relative "../client_id"
require_relative "../command_intake"
require_relative "../llm_context_batch"

module Samagotchi
  autoload :EditsCommand, File.expand_path("../edits_command", __dir__)

  class Bridge
    # The list of edits and the user's change of what the model is sent
    # (messages-edit P4a; docs/internals/llm-context-edits.md), advertised
    # as FEATURE. Mixed into Bridge (#parse_json, #fetched, #deadline_valid?,
    # #queue_command_request, @engine, @on_command).
    #
    # - GET /session/:id/edits: the list (LLMContextBatch.list's to_h) of
    #   the conversation as the model has it now: the running turn's view
    #   mid-turn (Engine#edits_list, as working_set/item reads it), so the
    #   forgets waiting for the turn's end are listed; each edit's
    #   restore_cost at the session's model's price (Engine#cache_restart_price).
    # - POST /session/:id/edits {client_id, ops, note, dry_run, deadline}:
    #   a dry run answers at once (200, Engine#edits_dry_run: the stored
    #   conversation, as the change would find it between turns); a change
    #   is answered as POST /command answers (202 accepted, a command_id):
    #   it runs as `/edits apply JSON`, its line shown as "/edits …" (the
    #   JSON in no event or echo), and its outcome comes as the command's
    #   :command_ran. The sender check comes first: a sender that may send
    #   no session command (CommandIntake.allowed?) or an agent (the user's
    #   own only, design 6) is refused 403, nothing queued.
    module EditsRoute
      FEATURE = LLMContextBatch::List::FEATURE

      # @return [Array(Hash, Integer, Hash)]
      def handle_edits(_session_id, _body = nil)
        list = @engine.edits_list
        list ? [{}, 200, list.to_h(price: @engine.cache_restart_price)] : [{}, 409, { error: "no_session" }]
      end

      # @return [Array(Hash, Integer, Hash)]
      def handle_post_edits(session_id, body)
        return [{}, 501, { error: "commands_unavailable" }] unless @on_command

        parsed = parse_json(body)
        return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }] unless parsed.is_a?(Hash)

        client_id = fetched(parsed, "client_id")
        return UNNAMED_COMMAND_REPLY if client_id.to_s.strip.empty?

        refused = edits_refusal(client_id)
        return refused if refused

        deadline = fetched(parsed, "deadline")
        return BAD_DEADLINE unless deadline_valid?(deadline)

        request = begin
          EditsCommand.request(parsed)
        rescue ArgumentError => e
          return [{ "Allow" => "POST" }, 400, { error: "invalid_request", detail: e.message }]
        end
        return edits_dry_run(request) if request.dry_run

        queue_command_request(session_id, "#{EditsCommand::NAME} apply #{EditsCommand.wire(request)}",
                              client_id: client_id, deadline: deadline)
      end

      private

      # 403 for a sender that may send no session command (as POST
      # /command answers it), and for one that may but isn't the user
      # (an agent, chi answer: ClientId.owner? is false for both).
      def edits_refusal(client_id)
        unless CommandIntake.allowed?(client_id)
          Log.warn(:bridge, "command_refused", client_id: client_id)
          return [{}, 403, { error: CommandIntake::REFUSED_ERROR, detail: CommandIntake::COMMAND_REFUSED }]
        end
        return nil if ClientId.owner?(client_id)

        Log.warn(:bridge, "edits_refused", client_id: client_id)
        [{}, 403, { error: CommandIntake::REFUSED_ERROR, detail: LLMContextBatch::Refused.text(:agent_line) }]
      end

      def edits_dry_run(request)
        answer = @engine.edits_dry_run(request)
        answer ? [{}, 200, answer] : [{}, 409, { error: "no_session" }]
      end
    end
  end
end
