# frozen_string_literal: true

require "time"
require_relative "chips"

module Samagotchi
  module Plugin
    # ctx.panels (docs/plugins.md, Panels): the words of a bundle's view:
    # panel's chip in the web's session bar, and the poke that makes an open
    # panel ask its view again. Stored with the session (SessionChips' kind,
    # the file FILE), shown by chi web only while the session's worker is
    # live (else the manifest's label: Web::PluginPanelRows); a worker
    # removes the file as it starts. A change announces :chips_updated and an
    # open tab reads GET …/context again; the same words again write nothing.
    # A bundle sees and changes only its own.
    #
    # Stored per panel: {"label", "title", "dot" ("on", "off" or nil),
    # "dot_until" (an ISO time: on until then, off after), "state", "rev"}.
    class PanelWords
      FILE = "panels.json"
      NAME = Chips::NAME
      STATES = Chips::STATES
      # A dot's words: true or :on (the mark is on), :off (drawn, grey),
      # nil or false (no mark), or a Time (on until then, off after).
      DOTS = { true => "on", on: "on", off: "off", nil => nil, false => nil }.freeze

      # @param bundle [String]
      # @param store [#call] → the session's store (SessionChips with FILE;
      #   the test kit's SessionChips::Memory), nil with no session yet
      # @param names [#call] → the bundle's session_bar panels' names, from
      #   its manifest (Host#panel_names), nil where the manifest isn't at
      #   hand (then a name is checked by its shape alone)
      def initialize(bundle, store, names: -> {})
        @bundle = bundle.to_s
        @store = store
        @names = names
      end

      def inspect = "#<#{self.class.name} bundle=#{@bundle}>"

      # Say panel +name+'s chip words. Its rev (#refresh) is kept.
      # @param label [String] one line, at most Chips::MAX_LABEL characters (cut)
      # @param title [String, nil] the chip's tooltip (none: the manifest's title)
      # @param dot [Boolean, Symbol, Time, nil] see DOTS
      # @param state [Symbol] :ok, :warn or :error
      # @return [Boolean] whether it changed anything (false: the same words
      #   again, or no session yet)
      # @raise [ArgumentError] a bad name, label, state or dot
      def set(name, label:, title: nil, dot: nil, state: :ok)
        name = check_name(name)
        words = self.class.build(label: label, title: title, dot: dot, state: state)
        update { |mine| mine.merge(name => words.merge("rev" => mine.dig(name, "rev")).compact) }
      end

      # Make an open panel +name+ ask its view again (bumps its rev; the
      # words stay).
      # @return [Boolean] whether it was written (false with no session yet)
      def refresh(name)
        name = check_name(name)
        update { |mine| mine.merge(name => (mine[name] || {}).merge("rev" => mine.dig(name, "rev").to_i + 1)) }
      end

      # Forget panel +name+'s words (the manifest's label shows again).
      # @return [Boolean] whether there were any
      def remove(name)
        name = check_name(name)
        update { |mine| mine.except(name) }
      end

      # @return [Hash{String => Hash}] this bundle's panel words now, by name
      #   (symbol keys: label, title, dot, dot_until, state, rev, set_at)
      def list
        store = @store.call or return {}

        (store.all[@bundle] || {}).transform_values { |words| words.transform_keys(&:to_sym) }
      end

      # A panel's words as stored (string keys, without rev or stamp).
      # @raise [ArgumentError] as #set
      def self.build(label:, title:, dot:, state:)
        label = Card.one_line(label, Chips::MAX_LABEL)
        raise ArgumentError, "a panel's chip needs a label" if label.empty?

        state = state.to_s.to_sym
        raise ArgumentError, "a panel's state is one of #{STATES.join(", ")}" unless STATES.include?(state)

        title = title.nil? ? nil : Card.one_line(title, Chips::MAX_TITLE)
        dot_word, dot_until = dot_of(dot)
        { "label" => label, "title" => title.to_s.empty? ? nil : title, "dot" => dot_word, "dot_until" => dot_until,
          "state" => state.to_s }
      end

      # @return [Array(String, nil), Array(nil, String)] the dot's word, or
      #   its time
      def self.dot_of(dot)
        return [nil, dot.utc.iso8601] if dot.is_a?(Time)
        return [DOTS[dot], nil] if DOTS.key?(dot)

        raise ArgumentError, "a panel's dot: is true, :on, :off, nil or a Time, not #{dot.inspect[0, 40]}"
      end

      private

      def update(&)
        store = @store.call or return false

        store.update(@bundle, &)
      end

      def check_name(name)
        name = name.to_s
        raise ArgumentError, "a panel's name is lowercase letters, digits and -, at most 40: #{name[0, 40].inspect}" unless NAME.match?(name)

        known = @names.call
        if known && !known.include?(name)
          raise ArgumentError, "#{@bundle} declares no session_bar panel #{name.inspect} (its manifest's panels: #{known.join(", ")})"
        end

        name
      end
    end
  end
end
