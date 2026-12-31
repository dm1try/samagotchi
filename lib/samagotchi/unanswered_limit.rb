# frozen_string_literal: true

require_relative "client_id"
require_relative "turn_origin"

module Samagotchi
  # How long a question waits for an answer when nobody may be there: whether
  # a turn is unattended (.unattended?, decided once at its start and kept as
  # TurnContext#unattended).
  module UnansweredLimit
    module_function

    # Whether nobody is there for a turn: a schedule started it, or another
    # sender that is no person (an agent, a peer, a finished task…) in a
    # session a schedule runs against. A person's turn, one naming no sender,
    # and one whose schedules can't be read are not.
    # @param origin [TurnOrigin]
    # @param state_dir [String, nil] the sessions' directory
    # @return [Boolean]
    def unattended?(origin, session_id:, state_dir:)
      return false if origin.human?
      return true if ClientId.schedule?(origin.client_id)

      # Loaded here: most turns are a person's, and the bundle test kit loads this file.
      require_relative "schedules"
      Schedules.runs_against?(session_id, state_dir: state_dir)
    end
  end
end
