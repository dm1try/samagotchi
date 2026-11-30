# frozen_string_literal: true

require "time"
require_relative "card"

module Samagotchi
  module Plugin
    # ctx.chips (docs/plugins.md, Chips): a bundle's own chips in the web's
    # session bar, after the peer chips and the sources. A chip is a label
    # (with an age when it has a time), one of core's three looks, an
    # optional dot, and a small card a tap opens: a markdown body and up to
    # MAX_ACTIONS buttons, as a card's. Stored with the session
    # (SessionChips), so chi web shows them with no worker running; a change
    # announces :chips_updated and an open tab reads them again. The same
    # chip again writes nothing. A bundle sees and changes only its own.
    class Chips
      # A source name's rules (ContextSources::NAME_RE): the strip's key is
      # chip:<bundle>/<name>.
      NAME = /\A[a-z0-9][a-z0-9-]{0,39}\z/
      STATES = %i[ok warn error].freeze
      MAX_LABEL = 40
      MAX_TITLE = 200
      MAX_BODY = 4_000
      MAX_ACTIONS = 4
      MAX_CHIPS = 3

      # @param bundle [String]
      # @param store [#call] → the session's store (SessionChips; the test
      #   kit's SessionChips::Memory), nil with no session yet
      def initialize(bundle, store)
        @bundle = bundle.to_s
        @store = store
      end

      def inspect = "#<#{self.class.name} bundle=#{@bundle}>"

      # Set chip +name+ (a new one, or a change to it).
      # @param label [String] one line, at most MAX_LABEL characters (cut)
      # @param state [Symbol] :ok, :warn or :error
      # @param dot [Boolean] a dot on the chip
      # @param title [String, nil] its tooltip
      # @param at [Time, String, nil] a time the web shows as an age that
      #   ticks (" · 3m")
      # @param body [String] the card's text, markdown as a card's
      # @param actions [Array<Hash>] a card's actions (Card.build_action),
      #   at most MAX_ACTIONS
      # @return [Boolean] whether it changed anything (false: the same chip
      #   again, or no session yet)
      # @raise [ArgumentError] a bad name, label, state, time or action; more
      #   than MAX_ACTIONS actions; a chip past MAX_CHIPS for the bundle
      def set(name, label:, state: :ok, dot: false, title: nil, at: nil, body: "", actions: [])
        name = check_name(name)
        chip = self.class.build(label: label, state: state, dot: dot, title: title, at: at, body: body, actions: actions)
        store = @store.call or return false

        store.update(@bundle) do |mine|
          if !mine.key?(name) && mine.size >= MAX_CHIPS
            raise ArgumentError, "a bundle has at most #{MAX_CHIPS} chips (#{@bundle}: #{mine.keys.join(", ")})"
          end

          mine.merge(name => chip)
        end
      end

      # @return [Boolean] whether there was one
      def remove(name)
        name = check_name(name)
        store = @store.call or return false

        store.update(@bundle) { |mine| mine.except(name) }
      end

      # @return [Hash{String => Hash}] this bundle's chips now, by name
      #   (symbol keys: label, state, dot, title, at, body, actions, set_at)
      def list
        store = @store.call or return {}

        (store.all[@bundle] || {}).transform_values { |chip| chip.transform_keys(&:to_sym) }
      end

      # A chip as stored (string keys, without its stamp).
      # @raise [ArgumentError] as #set
      def self.build(label:, state:, dot:, title:, at:, body:, actions:)
        label = Card.one_line(label, MAX_LABEL)
        raise ArgumentError, "a chip needs a label" if label.empty?

        state = state.to_s.to_sym
        raise ArgumentError, "a chip's state is one of #{STATES.join(", ")}" unless STATES.include?(state)
        raise ArgumentError, "a chip's dot: is true or false" unless [true, false].include?(dot)

        body = body.to_s
        raise ArgumentError, "a chip's body is at most #{MAX_BODY} characters" if body.length > MAX_BODY

        actions = Array(actions)
        raise ArgumentError, "a chip has at most #{MAX_ACTIONS} actions" if actions.size > MAX_ACTIONS

        title = title.nil? ? nil : Card.one_line(title, MAX_TITLE)
        { "label" => label, "state" => state.to_s, "dot" => dot, "title" => title.to_s.empty? ? nil : title,
          "at" => time(at), "body" => body,
          "actions" => actions.map { |action| Card.build_action(action).transform_keys(&:to_s) } }
      end

      # @return [String, nil] +at+ as UTC ISO 8601
      def self.time(at)
        case at
        when nil then nil
        when Time then at.utc.iso8601
        when String then Time.iso8601(at).utc.iso8601
        else raise ArgumentError, "a chip's at: is a Time or an ISO 8601 string"
        end
      rescue ArgumentError
        raise ArgumentError, "a chip's at: is a Time or an ISO 8601 string, not #{at.to_s[0, 40].inspect}"
      end

      private

      def check_name(name)
        name = name.to_s
        raise ArgumentError, "a chip's name is lowercase letters, digits and -, at most 40: #{name[0, 40].inspect}" unless NAME.match?(name)

        name
      end
    end
  end
end
