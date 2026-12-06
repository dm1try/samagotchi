# frozen_string_literal: true

module Samagotchi
  # Whether a participant's turn runs here, and why not: the one decision
  # the worker (WorkerParticipantGate#refusal, before the turn starts and
  # before each of its generations) and the guardrails
  # (GuardrailWiring#participant_turn_mode, the turn's mode) both take.
  #   :pair        — it runs, under the owner's guardrails (PairBoundary);
  #   :revoked     — no invite at +now+: none, revoked, expired, an older
  #                  chi's (Participants::Entry#active?: not Grants::ROLE),
  #                  or anything that isn't a participants.json entry;
  #   :not_invited — invited, but not to this: no session, the owner's own
  #                  Verify fresh child (its parent's participants are the
  #                  parent's; only a participant's own child runs their
  #                  turns), or a child not saved for pair turns (an older
  #                  chi's read-only one, a field that doesn't read).
  # Fail closed: only :pair runs. See docs/guardrails.md ("A participant's
  # turn without a current invite").
  module ParticipantTurnMode
    # The mode a participant's turns run in: a participant's Verify fresh
    # child is saved with it and a pair turn's opening message keeps it
    # (participant_mode). The web's participant_names.js PAIR reads the
    # same stamp.
    PAIR_MODE = "pair"
    MODES = %i[pair revoked not_invited].freeze

    module_function

    # @param entry [Participants::Entry, nil] the participant's entry
    #   (participants.json of Session#participants_source_id)
    # @param session [Session, nil] the session the turn would run in
    # @param now [Time]
    # @return [Symbol] one of MODES
    def of(entry:, session:, now:)
      return :revoked unless entry?(entry) && entry.active?(now)
      return :not_invited if session.nil?

      fresh = session.respond_to?(:verify_fresh) ? session.verify_fresh : nil
      return :pair unless fresh

      fresh.participant? && fresh.pair? ? :pair : :not_invited
    end

    # Only a participants.json entry (Participants::Entry: its removed_at
    # and active?) is an invite; no require here, which would load the
    # grants store into every guardrail.
    def entry?(entry) = entry.respond_to?(:removed_at) && entry.respond_to?(:active?)
    private_class_method :entry?
  end
end
