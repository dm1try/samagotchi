# frozen_string_literal: true

module Samagotchi
  module Web
    # The named privileges chi web grants, one registry: each an action a
    # person may take (a ROUTES row names the one it performs, checked by
    # Principal#permits?) and, the +page+ ones, which of the owner's
    # controls a page draws (Viewer#can). Each is +{name, implies}+:
    # holding a privilege holds every one it implies (explicit pairs, never
    # a naming rule). Who holds which is a role's (Web::Roles), never a
    # privilege: no role name is registered here. See
    # docs/internals/web-frontend.md (The viewer) and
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
      # unchanged), then the participant's own names, then the actions only
      # a route performs (+page: false+: no page control reads them).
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
        # Open a session's page, info, show and stream; trade a link's token.
        privilege("view_session", page: false),
        # chi's update and the restarts after it.
        privilege("update", page: false),
        # chi web as an MCP server (POST/GET/DELETE /api/mcp).
        privilege("mcp", page: false),
        # A thin client's ask: deliver a message and wait for its answer,
        # and the wait a token holds (POST …/ask, …/wait {token}).
        privilege("ask", page: false),
        # Read what a session did beyond its show: its responses, its live
        # metrics and a turn's saved records (a remote TUI's reads).
        privilege("inspect_session", page: false),
        # A session's peers: their mailbox, pairing and messages.
        privilege("peers", page: false)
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

      # The names of +names+ a page reads (Viewer#can): no route-only action.
      def self.page_names(names) = names.select { |name| fetch(name).page }.freeze
    end
  end
end
