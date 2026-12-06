# frozen_string_literal: true

module Samagotchi
  module Web
    # The named privileges chi web grants, one registry: what a principal
    # may do (Principal#permits?, against App::ROUTES' permission column)
    # and which of the owner's controls a page draws (Viewer#can, the
    # +page+ ones). Each is +{name, implies}+: holding a privilege holds
    # every one it implies (explicit pairs, never a naming rule). The
    # owner's set is every registered privilege; a participant's is
    # PARTICIPANT; any other principal holds none (absence is nothing).
    # See docs/internals/web-frontend.md (The viewer) and
    # docs/internals/participants.md (The gate).
    module Privileges
      # +name+ a lower-snake-case String; +implies+ the names it brings
      # with it; +page+ whether Viewer#can lists it (false for a route's
      # privilege, which no page control reads).
      Privilege = Data.define(:name, :implies, :page)

      # A name no privilege is registered under.
      class Unknown < KeyError; end

      def self.privilege(name, implies: [], page: true) = Privilege.new(name: name, implies: implies.freeze, page: page)
      private_class_method :privilege

      # In the page's order: the owner's capabilities first (Viewer's list,
      # unchanged), then the participant's own names, then the two route
      # privileges (App::ROUTES' column: +owner+ only the owner holds,
      # +participant+ a participant holds too).
      REGISTRY = [
        privilege("sessions"), privilege("models"),
        privilege("prompt_history", implies: %w[own_prompt_history]),
        privilege("push"), privilege("context"), privilege("working_set"), privilege("working_set_items"),
        privilege("participants_admin"), privilege("rename"), privilege("images"), privilege("session_controls"),
        privilege("revise", implies: %w[revise_own_turn]),
        privilege("answer_cards"), privilege("render"), privilege("block_renderers"),
        privilege("stop_any_turn", implies: %w[stop_own_turn]),
        privilege("steer_any_turn", implies: %w[steer_own_turn]),
        privilege("pages"),
        # A composer of one's own (POST …/turn); no owner twin.
        privilege("send"),
        privilege("stop_own_turn"), privilege("steer_own_turn"), privilege("revise_own_turn"),
        privilege("own_prompt_history"),
        privilege("owner", page: false), privilege("participant", page: false)
      ].freeze

      BY_NAME = REGISTRY.to_h { |p| [p.name, p] }.freeze

      # @param name [String, Symbol]
      # @return [Privilege]
      # @raise [Unknown] for a name not registered
      def self.fetch(name)
        BY_NAME.fetch(name.to_s) { raise Unknown, "no privilege named #{name.inspect}" }
      end

      # +names+ and everything they imply, transitively: +names+ in their
      # order, each implied one appended once.
      # @return [Array<String>] frozen
      # @raise [Unknown] for a name not registered
      def self.closure(names)
        out = []
        queue = names.map { |name| fetch(name).name }
        until queue.empty?
          name = queue.shift
          next if out.include?(name)

          out << name
          queue.concat(fetch(name).implies)
        end
        out.freeze
      end

      # The names of +names+ a page reads (Viewer#can): no route privilege.
      def self.page_names(names) = names.select { |name| fetch(name).page }.freeze

      # The owner's: every registered privilege, explicitly.
      OWNER = closure(REGISTRY.map(&:name))

      # A participant's: their own and, of the owner's, those a participant
      # route serves filtered (working_set, images; Viewer has the words),
      # and the participant routes.
      PARTICIPANT = closure(%w[send stop_own_turn steer_own_turn revise_own_turn own_prompt_history working_set images
                               participant])

      NONE = [].freeze
    end
  end
end
