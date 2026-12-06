# frozen_string_literal: true

require_relative "privileges"

module Samagotchi
  module Web
    # Who may do what in chi web: a role is a named set of privileges
    # (Web::Privileges, each an action), kept apart from the registry and
    # never registered in it. Principal#privileges reads its role; every
    # allow/deny is a privilege check (Principal#permits?), never "is this
    # the owner?". See docs/internals/web-frontend.md (Privileges).
    module Roles
      # The owner's: every registered privilege, explicitly.
      OWNER = Privileges.closure(Privileges::REGISTRY.map(&:name))

      # A participant's: their own actions; of the owner's, those a route
      # serves them filtered (working_set, images; Viewer has the words);
      # and viewing their grant's session (its page, info, show, stream).
      PARTICIPANT = Privileges.closure(%w[send stop_own_turn steer_own_turn revise_own_turn own_prompt_history
                                          working_set images view_session])

      NONE = [].freeze

      BY_NAME = { owner: OWNER, participant: PARTICIPANT }.freeze

      # The privileges of the role named +name+ (a Symbol); none for a name
      # no role has.
      # @return [Array<String>] frozen
      def self.privileges(name) = BY_NAME.fetch(name, NONE)
    end
  end
end
