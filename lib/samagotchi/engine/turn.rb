# frozen_string_literal: true

require_relative "../message_time"

module Samagotchi
  class Engine
    # One turn's lifecycle state, for #run_turn and its endings. Per turn
    # and single-threaded: the cross-thread turn state (the published
    # TurnContext, the cancel slot, the sink, steers) stays in TurnState.
    # +context+: the turn's TurnContext, the one source of truth for its
    # id, session, origin and controller (read through #id, #session,
    # #origin, #controller); #generate replaces it with the settings in.
    # +ended+: the end event is out (what follows is post-turn work).
    # +prepared_settings+: the LLM::TurnSettings #prepare_turn makes (before
    # the hooks); #generate completes them into the context's.
    # +limit+: the iteration limit #generate ran it with.
    # +resumed+: a step-limit Continue (run_turn's resumed:).
    # +resume_from+: where its reasoning starts, the run it resumes
    # (run_turn's resume_from:); nil for every other turn, and for a
    # Continue that starts cold (after a model change).
    # +wall+: the wall time it started (MessageTime.now, once): the
    # :turn_started event's at and its user message's (and reminders') stamp.
    # +verify+, +revises+: a Verify turn's claim, a Revise turn's draft.
    # +history_size+: turn.messages' size under the system head, before
    # the reminders and the prompt (#turn_messages): where the turn's own
    # messages start in what it keeps (the end event's kept_from).
    # +opener_source+: the sender its prompt is saved with (the opener's
    # source, Steer::OPENER_HEADERS), nil for the owner's (no source).
    # +vision_key+: the model ref whose vision settings this turn uses; a
    # served ref includes its served id, so a served-model change starts fresh.
    Turn = Struct.new(:context, :prompt, :continue, :on_event, :started_at, :messages, :ended, :prepared_settings,
                      :limit, :resumed, :resume_from, :wall, :verify, :revises, :outcome, :history_size,
                      :opener_source, :vision_key) do
      # The turn's id (:turn_started's turn_id, its metrics record's id and
      # its saved prompt's), session, origin, controller and the surface its
      # reply is for (ReplyFor, nil for full): its context's.
      def id = context.id
      def session = context.session
      def origin = context.origin
      def controller = context.controller
      def reply_for = context.reply_for

      def resumed? = resumed ? true : false

      # The turn ended as a completed one (not canceled, not failed): the
      # test the between-turns cards of it (an objectives proposal) use.
      def completed? = outcome == "completed"

      # The turn's boundary events carry the origin only when it names a
      # sender (not TurnOrigin::NONE), so payloads stay unchanged for callers
      # that don't pass one; as its wire Hash (TurnOrigin#to_h), which the
      # Bridge and the UIs read.
      def tag(event) = origin.empty? ? event : event.merge(origin: origin.to_h)

      # Seconds since the turn started (the cancel note says how long it ran).
      def elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

      # The wall time's stamp text (MessageTime::KEY).
      def at = MessageTime.iso(wall)
    end
    private_constant :Turn
  end
end
