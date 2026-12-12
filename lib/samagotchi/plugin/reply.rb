# frozen_string_literal: true

require_relative "card"
require_relative "../commands/params"

module Samagotchi
  module Plugin
    # A private command's answer as a reply (ctx.reply, docs/plugins.md,
    # Commands): a card's words (title, body, rows, actions) with a row's
    # state, a warning, a value shown once (secret:) and actions that carry
    # values and ask for fields. Checked when built, in the worker: each
    # action's ask: is resolved against the named command's params: into
    # full field specs, so a screen draws its form from the reply alone.
    #
    # Only the asker's held answer carries it (#to_wire, where the Bridge
    # builds its 200): never an event, a log line, a session file or the
    # history; #inspect and #to_s name no words of it.
    #
    #   ctx.reply(rows: [{ title: "Alex", note: "here now", dot: true }],
    #             actions: [{ label: "Cap", row: 0, command: "/x", values: { who: "p_1" }, ask: ["dollars"] }],
    #             secret: { text: link, label: "Alex's link", qr: true })
    class Reply
      MAX_ROWS = 50
      ROW_ACTIONS = Card::ROW_ACTIONS
      MAX_ACTIONS = Card::MAX_ACTIONS
      TITLE_CHARS = 200
      NOTE_CHARS = 80
      GROUP_CHARS = 60
      LABEL_CHARS = 120
      SECRET_NOTE_CHARS = 500
      SECRET_CHARS = 4_096
      # The most bytes a secret with qr: true may have: a level-L QR code's
      # byte-mode capacity (Web::QR draws at level L; a spec keeps the two
      # the same against the bundled rqrcode_core).
      QR_MAX_BYTES = 2_953
      CONFIRM_CHARS = 300
      # A row's dot: true or :on is "on", :off is "off" (drawn, grey: not
      # now); false or left out, no mark (so `dot: here?` works).
      DOTS = { true => "on", on: "on", off: "off" }.freeze
      STATES = %w[ok warn error].freeze
      ROW_KEYS = %i[title note sub dot state group].freeze
      ACTION_KEYS = %i[label command url row primary confirm open values ask].freeze
      SECRET_KEYS = %i[text label note qr].freeze

      # @param commands [Commands::Registry, nil] the session's commands an
      #   action's ask: and values: are resolved against
      # @return [Reply]
      # @raise [ArgumentError] a bad key, row, action or secret; an unknown
      #   command or param; ask: or values: on a command that isn't private
      def self.build(title: nil, body: nil, warn: nil, rows: [], actions: [], secret: nil, commands: nil)
        utf8!([title, body, warn, rows, actions, secret])
        rows = build_rows(rows)
        actions = build_actions(actions, rows, commands)
        new(title: title.nil? ? nil : Card.one_line(title, TITLE_CHARS), body: text(body, "body"), warn: text(warn, "warn"),
            rows: rows, actions: actions, secret: build_secret(secret))
      end

      # Every text in it is UTF-8: a binary String would end the asker's
      # answer (JSON can't take it) and lose the secret.
      def self.utf8!(value)
        case value
        when Hash then value.each { |key, item| utf8!([key, item]) }
        when Array then value.each { |item| utf8!(item) }
        when String
          ok = value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?)
          raise ArgumentError, "a reply's texts are UTF-8 (one is not)" unless ok
        end
        nil
      end

      def self.text(value, key)
        return nil if value.nil?
        raise ArgumentError, "a reply's #{key} is a String" unless value.is_a?(String)

        value.strip.empty? ? nil : value
      end

      def self.known!(hash, keys, what)
        raise ArgumentError, "a reply's #{what} is a Hash" unless hash.is_a?(Hash)

        hash = hash.transform_keys(&:to_sym)
        unknown = hash.keys - keys
        raise ArgumentError, "a reply's #{what} has no key #{unknown.first} (#{keys.join(", ")})" unless unknown.empty?

        hash
      end

      def self.build_rows(rows)
        rows = [] if rows.nil?
        raise ArgumentError, "a reply's rows are an Array" unless rows.is_a?(Array)
        raise ArgumentError, "a reply has at most #{MAX_ROWS} rows" if rows.size > MAX_ROWS

        rows.map do |row|
          row = known!(row, ROW_KEYS, "row")
          title = Card.one_line(row[:title], Card::ROW_TITLE_CHARS)
          sub = Card.one_line(row[:sub], Card::ROW_SUB_CHARS)
          raise ArgumentError, "a reply row needs a title or a sub line" if title.empty? && sub.empty?

          { title: title, note: present(Card.one_line(row[:note], NOTE_CHARS)), sub: present(sub), dot: dot(row[:dot]),
            state: state(row[:state]), group: present(Card.one_line(row[:group], GROUP_CHARS)) }
        end
      end

      def self.present(text) = text.empty? ? nil : text

      def self.dot(value)
        return nil if value.nil? || value == false

        DOTS.fetch(value.is_a?(String) ? value.to_sym : value) do
          raise ArgumentError, "a reply row's dot is true, false, :on or :off"
        end
      end

      def self.state(value)
        return nil if value.nil?
        raise ArgumentError, "a reply row's state is one of #{STATES.join(", ")}" unless STATES.include?(value.to_s)

        value.to_s
      end

      def self.build_actions(actions, rows, commands)
        actions = [] if actions.nil?
        raise ArgumentError, "a reply's actions are an Array" unless actions.is_a?(Array)

        built = actions.map { |action| build_action(action, rows, commands) }
        own = built.count { |action| action[:row].nil? }
        raise ArgumentError, "a reply has at most #{MAX_ACTIONS} actions" if own > MAX_ACTIONS
        if built.filter_map { |action| action[:row] }.tally.values.any? { |count| count > ROW_ACTIONS }
          raise ArgumentError, "a reply has at most #{ROW_ACTIONS} actions in a row"
        end

        built
      end

      # Card's action (label, command or url, row, primary) plus a confirm,
      # open, the values it sends and the fields it asks for.
      def self.build_action(action, rows, commands)
        action = known!(action, ACTION_KEYS, "action")
        card = Card.build_action(action.slice(:label, :command, :url, :row, :primary), rows: rows)
        # A row's action draws no form: its fields open where its button is.
        raise ArgumentError, "a reply action in a row can't be open: (its fields open in place)" if card[:row] && action[:open] == true

        confirm = action[:confirm].nil? ? nil : Card.one_line(action[:confirm], CONFIRM_CHARS)
        built = { label: card[:label], row: card[:row], primary: card[:primary] == true, confirm: present(confirm.to_s),
                  open: action[:open] == true, command: card[:command], private: false, values: {}, ask: [], url: card[:url] }
        return built if card[:url]

        fields = action.key?(:values) || action.key?(:ask)
        return built.merge(private: private_line?(commands, card[:command])) unless fields

        built.merge(resolve(card[:command], action[:values], action[:ask], commands))
      end

      # Whether a plain line's command answers only its asker.
      def self.private_line?(commands, line) = commands&.lookup(line)&.private_command == true

      # An action's values: and ask: against its command's params: (a
      # private command's name alone): the values checked and coerced, and
      # each asked field's spec, starting from its value or its default.
      def self.resolve(command, values, ask, commands)
        entry = commands&.lookup(command)
        # The name only, never the line's words: a public command's error is announced.
        raise ArgumentError, "a reply action's command #{command.split.first} isn't one of this session's" unless entry
        raise ArgumentError, "a reply action with values: or ask: names its command alone (#{entry.name})" unless entry.name == command
        unless entry.private_command && entry.params
          raise ArgumentError, "a reply action's values: and ask: are for a private command with params: (#{command} isn't)"
        end

        values = {} if values.nil?
        raise ArgumentError, "a reply action's values: are a Hash" unless values.is_a?(Hash)

        ask = [] if ask.nil?
        raise ArgumentError, "a reply action's ask: is an Array of #{command}'s params" unless ask.is_a?(Array)

        # nil or a blank text is not given, as a form's blank field (a row
        # with no cap yet asks with an empty field).
        values = values.reject { |_name, value| value.nil? || (value.is_a?(String) && value.strip.empty?) }
        given = values.to_h { |name, value| [name.to_s, check_value(entry, command, name.to_s, value)] }
        asked = ask.map { |name| field_spec(param!(entry, command, name.to_s), given[name.to_s]) }
        raise ArgumentError, "a reply action asks for a param twice" if asked.uniq { |field| field[:name] }.size < asked.size

        { private: true, values: given.except(*asked.map { |field| field[:name] }), ask: asked }
      end

      def self.param!(entry, command, name)
        entry.params.fields.find { |field| field.name == name } or
          raise ArgumentError, "a reply action names #{command}'s param #{name[0, 32]}, which it doesn't have"
      end

      # A value checked as the command will check it; a text with a control
      # character is refused (a terminal prints it in the line to type).
      def self.check_value(entry, command, name, value)
        field = param!(entry, command, name)
        if value.is_a?(String) && value.match?(/[[:cntrl:]]/)
          raise ArgumentError, "a reply action's #{command} #{name}: one line, with no control characters"
        end

        Commands::Params.check_field!(field, value, "a reply action's #{command} #{name}")
      rescue Commands::Params::Invalid => e
        raise ArgumentError, e.message
      end

      # A field as a screen draws it (reply_drawer.js): choices as [value,
      # label] pairs (an enum's values when it has no choices:); description
      # behind the field's ⓘ.
      def self.field_spec(field, value)
        choices = field.choices&.map { |key, label| [key, label] } || field.enum&.map { |key| [key, key.to_s] }
        { name: field.name, type: field.type, label: field.label, placeholder: field.placeholder, help: field.help,
          description: field.description, required: field.required, max: field.max, choices: choices, input: field.input,
          value: value.nil? ? field.default : value }
      end

      # The value shown once: its text whole (no control characters: it is
      # printed raw on its own line), a label and a note, its QR code.
      def self.build_secret(secret)
        return nil if secret.nil?

        secret = known!(secret, SECRET_KEYS, "secret")
        text = secret[:text]
        raise ArgumentError, "a reply's secret needs its text: a String" unless text.is_a?(String) && !text.strip.empty?
        raise ArgumentError, "a reply's secret is one line, with no control characters" if text.match?(/[[:cntrl:]]/)
        raise ArgumentError, "a reply's secret is at most #{SECRET_CHARS} characters" if text.length > SECRET_CHARS
        if secret[:qr] == true && text.bytesize > QR_MAX_BYTES
          raise ArgumentError, "a reply's secret with qr: true is at most #{QR_MAX_BYTES} bytes (a QR code holds no more)"
        end

        { text: text, label: present(Card.one_line(secret[:label], LABEL_CHARS)),
          note: present(Card.one_line(secret[:note], SECRET_NOTE_CHARS)), qr: secret[:qr] == true }
      end
      private_class_method :utf8!, :text, :known!, :build_rows, :present, :dot, :state, :build_actions, :build_action,
                           :private_line?, :resolve, :param!, :check_value, :field_spec, :build_secret

      attr_reader :title, :body, :warn, :rows, :actions, :secret

      def initialize(title:, body:, warn:, rows:, actions:, secret:)
        @title = title
        @body = body
        @warn = warn
        @rows = deep_freeze(rows)
        @actions = deep_freeze(actions)
        @secret = deep_freeze(secret)
        freeze
      end

      # The held answer's reply (docs/internals/bridge.md, Private
      # commands): the one place its words leave the worker.
      # @return [Hash]
      def to_wire
        { title: @title, body: @body, warn: @warn, rows: @rows, secret: @secret, actions: @actions }
      end

      # Never its words: a reply may carry a one-time link.
      def inspect = "#<#{self.class.name} rows=#{@rows.size} actions=#{@actions.size}#{" secret" if @secret}>"
      alias to_s inspect

      private

      def deep_freeze(value)
        case value
        when Hash then value.each_value { |item| deep_freeze(item) }
        when Array then value.each { |item| deep_freeze(item) }
        end
        value.freeze
      end
    end
  end
end
