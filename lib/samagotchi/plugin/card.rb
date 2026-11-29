# frozen_string_literal: true

require "securerandom"
require "samagotchi/ref"

module Samagotchi
  module Plugin
    # A card's checked event (docs/plugins.md, Cards): what Engine#show_card
    # routes and the bundle test kit records.
    module Card
      LEVELS = %i[info warn].freeze
      MAX_ACTIONS = 6
      # Rows (a list to pick from: claude-peer's Claude Code sessions): each
      # a title and a sub line, with up to ROW_ACTIONS buttons of its own,
      # the actions that name it (row: its index). They count apart from
      # the card's own MAX_ACTIONS.
      MAX_ROWS = 8
      ROW_ACTIONS = 3
      ROW_TITLE_CHARS = 200
      ROW_SUB_CHARS = 300
      # An authorize address can be longer than a ref's (RefAction::MAX_URL).
      MAX_URL = 4_096

      module_function

      # @return [Hash] {type: :card, id:, source:, title:, body:, level:,
      #   actions: [{label:, command:} | {label:, url:}], rows: (only when
      #   given) [{title:, sub:}]}; a new id when none is given. A +url+
      #   action opens that http(s) address in a new tab (the web) or prints
      #   it (the TUI); it never sends to the session. An action with
      #   +row:+ (an index into +rows+) is that row's button; +primary:+
      #   true draws it solid in the web.
      # @raise [ArgumentError] a card without a title, a bad level, action or row
      def build(source:, title:, body:, actions:, level:, id:, rows: nil)
        title = title.to_s.strip
        raise ArgumentError, "a card needs a title" if title.empty?

        level = level.to_s.to_sym
        raise ArgumentError, "card level must be one of #{LEVELS.join(", ")}" unless LEVELS.include?(level)

        rows = rows.nil? ? nil : build_rows(rows)
        actions = Array(actions).map { |action| build_action(action, rows: rows || []) }
        own = actions.count { |action| !action.key?(:row) }
        raise ArgumentError, "a card has at most #{MAX_ACTIONS} actions" if own > MAX_ACTIONS
        if actions.filter_map { |action| action[:row] }.tally.values.any? { |count| count > ROW_ACTIONS }
          raise ArgumentError, "a card has at most #{ROW_ACTIONS} actions in a row"
        end

        id = id.to_s.strip
        card = { type: :card, id: id.empty? ? SecureRandom.hex(4) : id, source: source.to_s, title: title, body: body.to_s,
                 level: level, actions: actions }
        rows ? card.merge(rows: rows) : card
      end

      # @raise [ArgumentError] not an Array of {title:, sub:} Hashes, more
      #   than MAX_ROWS, a row with neither
      def build_rows(rows)
        raise ArgumentError, "a card's rows are an Array" unless rows.is_a?(Array)
        raise ArgumentError, "a card has at most #{MAX_ROWS} rows" if rows.size > MAX_ROWS

        rows.map do |row|
          raise ArgumentError, "a card row is a Hash {title:, sub:}" unless row.is_a?(Hash)

          row = row.transform_keys(&:to_sym)
          title = one_line(row[:title], ROW_TITLE_CHARS)
          sub = one_line(row[:sub], ROW_SUB_CHARS)
          raise ArgumentError, "a row needs a title or a sub line" if title.empty? && sub.empty?

          { title: title, sub: sub }
        end
      end

      # Control characters out (a row's text may come from a file any local
      # process writes, and the TUI prints it), whitespace collapsed.
      def one_line(text, max) = text.to_s.gsub(/[[:cntrl:]]/, " ").gsub(/\s+/, " ").strip[0, max]

      # @raise [ArgumentError] not a Hash, both or neither of command / url,
      #   a bad command, a url that isn't http(s) with a host (no userinfo,
      #   at most MAX_URL characters), a url action without a label
      def build_action(action, rows: [])
        raise ArgumentError, "a card action is a Hash {label:, command:} or {label:, url:}" unless action.is_a?(Hash)

        action = action.transform_keys(&:to_sym)
        marks = action_marks(action, rows)
        plain_action(action).merge(marks)
      end

      # An action's +row+ (checked against +rows+, ROW_ACTIONS a row) and
      # +primary+, as given.
      def action_marks(action, rows)
        marks = {}
        if action.key?(:row) && !action[:row].nil?
          row = action[:row]
          raise ArgumentError, "a card action's row #{row.inspect} isn't one of the card's rows" unless row.is_a?(Integer) && row.between?(0, rows.size - 1)

          marks[:row] = row
        end
        marks[:primary] = true if action[:primary] == true
        marks
      end

      def plain_action(action)
        label = action[:label].to_s.strip
        has_command = action.key?(:command) && !action[:command].nil?
        has_url = action.key?(:url) && !action[:url].nil?
        raise ArgumentError, "a card action has a command or a url, not both" if has_command && has_url

        return url_action(label, action[:url].to_s.strip) if has_url

        command = action[:command].to_s.strip
        raise ArgumentError, "a card action needs a command" if command.empty? || command.include?("\n")

        { label: label.empty? ? command : label, command: command }
      end

      def url_action(label, url)
        unless RefAction.http_url?(url, max: MAX_URL)
          raise ArgumentError, "a card action's url must be http(s) with a host, at most #{MAX_URL} characters"
        end
        raise ArgumentError, "a card action with a url needs a label" if label.empty?

        { label: label, url: url }
      end
    end
  end
end
