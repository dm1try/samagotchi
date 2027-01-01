# frozen_string_literal: true

require_relative "client_id"
require_relative "config"
require_relative "turn_origin"

module Samagotchi
  # How long a question waits for an answer when nobody may be there: whether
  # a turn is unattended (.unattended?, decided once at its start and kept as
  # TurnContext#unattended), and the minutes its approvals and the model's
  # questions wait (.minutes). A cap, a hook's question and the step limit
  # have no limit: they wait for the owner.
  module UnansweredLimit
    SETTING = "session.unanswered_minutes"
    # The cancel reason of a question that closed because nobody answered it.
    REASON = "unanswered"
    # The minutes in an unattended turn while the setting is unset.
    UNATTENDED_MINUTES = 30

    # The time a question has waited, open or in line, against its limit. It
    # adds up the time between two looks, at most LOOK_MAX of it: a machine
    # that slept doesn't close a card as it wakes.
    class Countdown
      LOOK_MAX = 5.0

      # @return [Float] the seconds counted so far
      attr_reader :waited

      # @param minutes [Numeric, nil] nil: never over
      # @param clock [#call] → monotonic seconds
      def initialize(minutes, clock:)
        @minutes = minutes
        @clock = clock
        @waited = 0.0
        @looked_at = clock.call
      end

      # Counts the time since the last look.
      # @return [Boolean] whether the limit is reached
      def over?
        return false if @minutes.nil?

        now = @clock.call
        @waited += (now - @looked_at).clamp(0.0, LOOK_MAX)
        @looked_at = now
        @waited >= @minutes * 60
      end
    end

    module_function

    # Whether nobody is there for a turn: never a person's, one naming no
    # sender or a forward's (#here?); a schedule's and an unattended parent's always; another sender's
    # that is no person (an agent, a peer, a finished task…) where the mark
    # is on (.mark) or in a session a schedule runs against (not when the
    # schedules can't be read).
    # @param origin [TurnOrigin]
    # @param session [Session] the turn's, as its last turn left it
    # @param state_dir [String, nil] the sessions' directory
    # @return [Boolean]
    def unattended?(origin, session:, state_dir:)
      return false if here?(origin)
      return true if mark(origin, session.unattended)

      # Loaded here: most turns are a person's.
      require_relative "schedules"
      Schedules.runs_against?(session.id, state_dir: state_dir)
    end

    # The session's mark (Session#unattended) once a turn of +origin+ starts:
    # on for a schedule's and an unattended parent's, off for a person's, a
    # forward's and an attended parent's; any other sender's turn goes on with +saved+.
    # @param origin [TurnOrigin]
    # @param saved [true, nil]
    # @return [true, nil]
    def mark(origin, saved)
      id = origin.client_id
      return true if ClientId.schedule?(id) || ClientId.unattended_delegate?(id)

      saved unless here?(origin) || ClientId.delegate?(id)
    end

    # Whether the owner (or another person) just wrote the turn's words: only
    # the owner's turn can forward, so a forward's (ClientId.forward?) too.
    def here?(origin) = origin.human? || ClientId.forward?(origin.client_id)
    private_class_method :here?

    # The minutes a question of +turn+ waits, read now: the session's own
    # setting (chi --set), else config.yml's. 0 or less, and a value that is
    # no whole number (`off`: the entry's invalid:), is never.
    # @param turn [TurnContext, nil] nil: asked outside a turn
    # @return [Integer, nil] nil: it never closes by itself
    def minutes(turn)
      return nil if turn.nil?

      set = Config.get(SETTING, session: turn.session&.settings&.core)
      return (UNATTENDED_MINUTES if turn.unattended) if set.nil?

      set if set.positive?
    end
  end
end
