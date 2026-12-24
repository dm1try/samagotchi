# frozen_string_literal: true

require_relative "../participant_turn_mode"
require_relative "../guardrail_wiring"
require_relative "../hooks/payloads"
require_relative "../steer"
require_relative "../plugin/session_grants"

module Samagotchi
  class Engine
    # The session's participants: the running turn's author, a pair turn's
    # stop check, who came or went, the system prompt's participants line and
    # a participant's author fields, an agent's opening mark. Writes @participant_stop,
    # @participants_line; reads @participants, @participants_watch and the
    # turn's TurnContext.
    module ParticipantsPart
      # The running turn's author when a participant wrote it, else nil
      # (ctx.turn_author, the hooks' author, the judgments' participant:,
      # ObjectivesCheck): one read of the published TurnContext, so any
      # thread sees the running turn's author from its first moment, never
      # the last turn's.
      # @return [String, nil]
      def turn_author = turn_context&.author

      # Whether a participant's pair turn must stop, read before each of its
      # generations (#guard_participant_spend): author ("p:<id>") → why (their
      # link ended, or they passed their cap), nil while it may go on. The
      # Worker sets it (WorkerParticipantGate#turn_stop); without one (a one-shot)
      # nothing is checked mid-turn.
      attr_writer :participant_stop

      # Before each generation (KernelLoop::Services#generation_guard): a
      # participant's turn whose link ended (or is an older chi's), or whose
      # spend (Engine#metrics: their finished turns, this one's finished
      # generations, their side requests) passed their cap, stops on the
      # plugins' stop path (cost-cap's, work-cap's), with its notice. A
      # generation's own cost is known only once it ends, so a turn can pass
      # the cap by its last generation. The turn-start check is the Worker's
      # (WorkerParticipantGate#refusal).
      # @param context [TurnContext] the running turn's (the loop's)
      def guard_participant_spend(context)
        author = context&.author
        return if author.nil? || @participant_stop.nil?

        reason = @participant_stop.call(author) or return
        hook_stop_turn(reason, PARTICIPANTS_HOOK)
      end
      private :guard_participant_spend

      # The session's grants ctx.grants works on (Plugin::SessionGrants::Store:
      # core's store, a link from the asker's chi web), nil with no session.
      def session_grants
        id = @session&.id or return nil

        Plugin::SessionGrants::Store.new(id, state_dir: session_state_dir)
      end
      private :session_grants

      # A participant joined (invited) or left (revoked, expired) since the
      # last look: :participants_changed to the observers (ParticipantsWatch;
      # the worker looks on its idle tick). The first look announces nobody.
      # @return [ParticipantsWatch::Change, nil]
      #
      # The :participants_changed hook (a bundle's chi.on) fires after each
      # change, and once at the first look with nobody joined or left: a
      # bundle's chance to say its words as a worker starts. A failing hook
      # is the registry's to log (Hooks::Registry#fire). @participants_looked
      # (nil until then): the first look is done.
      def announce_participants
        change = @participants_watch.changes
        first = !@participants_looked
        @participants_looked = true
        if change
          announce(change.to_event)
          fire_participants_changed(change.participants, change.joined, change.left)
        elsif first
          fire_participants_changed(@participants_watch.active, [], [])
        end
        change
      end

      def fire_participants_changed(participants, joined, left)
        @hooks.fire(:participants_changed, Hooks::Payloads.participants_changed(
          session_id: @session&.id, participants: participants, joined: joined, left: left
        ))
      end
      private :fire_participants_changed

      # Reads the session's participants at a turn's start; the first to join,
      # the first invited to act (a pair participant: the line's words) and
      # the last to leave rebuild the system prompt (its participants line),
      # once each: a turn in between sends the same prefix.
      def refresh_participants!(session)
        line = @participants.refresh!(session).prompt_mode(session)
        return if line == @participants_line

        @participants_line = line
        reset_prompt!(:participants)
      end
      private :refresh_participants!

      # The author fields a message +author+ wrote carries (Steer.author_fields:
      # author:, and author_name: from participants.json), {} for the owner.
      # The worker's drain names a participant's merged lines with it, and
      # its running save a participant's prompt.
      # @param author [String, nil] a turn's or a line's author (TurnOrigin#author)
      # @param session [Session, nil] the session it is for (the turn's)
      def author_fields(author, session: @session)
        return {} unless Speaker.participant_author?(author)

        Steer.author_fields(author, @participants.name_for(author, session: session))
      end

      # A participant's opening message keeps the rules it was delivered under,
      # stamped before any request carries it, so its header never changes
      # afterwards: "pair" for a pair turn (GuardrailWiring::PAIR). A turn this
      # chi refuses (GuardrailWiring::REFUSED) gets no stamp: it reads as a
      # review, whose header says the turn may only read.
      # @param context [TurnContext] the turn's
      def participant_mode_fields(context)
        context.participant? && context.participant_mode == GuardrailWiring::PAIR ? { participant_mode: ParticipantTurnMode::PAIR_MODE } : {}
      end

      # An opening chi web draws closed (Speaker.closed_sender?, by its
      # client: not typed by the owner) is marked `agent: true` on
      # :turn_started, as a delegate report (MessageDisplay marks it on a
      # reload). {} for any other and a continue.
      # @param turn [Engine::Turn] the running turn (its origin, continue)
      def agent_fields(turn)
        return {} if turn.continue || !Speaker.closed_sender?(turn.origin.client_id)

        { agent: true }
      end
    end
  end
end
