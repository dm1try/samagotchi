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

      # Bundle privileges: the `<bundle>.<action>` names (dotted,
      # BUNDLE_NAME) a bundle declares — chi.tool(privilege:) and a
      # manifest's visible_to: — and which non-owner roles hold. A
      # participant holds `participants.view` (the participants bundle's
      # line on their bar); the owner holds every one. Each name is a
      # shipped bundle's (spec/web/roles_bundle_spec.rb). Core privileges are
      # never listed here, and a name in no role's list grants nothing: it
      # fails closed. See docs/internals/web-frontend.md (Privileges).
      BUNDLE = { participant: %w[participants.view].freeze }.freeze

      # A bundle privilege's name: `<bundle>.<action>` — the bundle a plain
      # name (a-z, 0-9 and -, first a-z or 0-9), a dot, then the action (a
      # lowercase word, at most 32).
      BUNDLE_NAME = /\A[a-z0-9][a-z0-9-]*\.[a-z][a-z0-9_]{0,31}\z/

      # The privileges of the role named +name+ (a Symbol); none for a name
      # no role has.
      # @return [Array<String>] frozen
      def self.privileges(name) = BY_NAME.fetch(name, NONE)

      # Whether +role+ (a Symbol, as Principal#kind) holds +name+ (a String
      # or Symbol): the one check Principal#permits? goes through. A dotted
      # name (BUNDLE_NAME) is a bundle privilege: the owner holds every one,
      # another role only what BUNDLE[role] lists. Any other name is a core
      # privilege, held when the role's list has it; an unregistered name
      # raises Privileges::Unknown, as the check always did.
      def self.holds?(role, name)
        name = name.to_s
        return role == :owner || Array(BUNDLE[role]).include?(name) if name.match?(BUNDLE_NAME)

        privileges(role).include?(Privileges.fetch(name).name)
      end
    end
  end
end
