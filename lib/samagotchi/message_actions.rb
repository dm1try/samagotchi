# frozen_string_literal: true

require_relative "version"

module Samagotchi
  # A bundle's buttons on a finished answer (the manifest's message_actions:,
  # docs/plugins.md, Message actions): what chi web's page draws in the row
  # under an answer, as data chi web serves with no plugin loaded
  # (Web::MessageActionRows). The bundle brings no page code. Experimental.
  #
  #   message_actions:
  #     - name: aside
  #       on: answer                   # the only place now
  #       label: Ask aside
  #       title: Ask a side question about this answer
  #       command: /btw about {turn}   # {turn} is its last word
  #
  # A tap arms the message box; Send runs the command with {turn} replaced by
  # the answer's turn id, a newline, then what the user typed.
  #
  # An entry of a newer chi (an on: or a key this one doesn't know) is left
  # out and said (LeftOut), the bundle's other entries stay: ignoring the
  # unknown part alone could change what the button does. A wrong value of a
  # known key is Invalid.
  module MessageActions
    Action = Data.define(:name, :on, :label, :title, :command) do
      def to_h = { "name" => name, "on" => on, "label" => label, "title" => title, "command" => command }.compact

      # The command's name, "/btw" of "/btw about {turn}".
      def command_name = command[/\A\S+/]
    end

    # An entry this chi can't draw: +entry+ as written (a build carries it),
    # +why+ for the user.
    LeftOut = Data.define(:entry, :why)

    Parsed = Data.define(:actions, :left_out)

    class Invalid < ArgumentError; end

    # A worker that takes a button's line (Bridge::FEATURES): it has
    # ctx.messages(through:), which a button's command reads. The page turns
    # the buttons off on a live worker without it.
    FEATURE = "message_actions"

    KEYS = %w[name on label title command].freeze
    PLACES = %w[answer].freeze
    # A name's rules, as a chip's and a panel's (Plugin::Chips::NAME).
    NAME = /\A[a-z0-9][a-z0-9-]{0,39}\z/
    # This bundle's command (Plugin::Api::COMMAND_NAME's rule), words, then
    # {turn} last. Braces are kept for later placeholders.
    COMMAND = %r{\A/[a-z][a-z0-9_-]{0,31}(?: [^\s{}]+)* \{turn\}\z}
    MAX_ACTIONS = 3
    MAX_LABEL = 20
    MAX_TITLE = 200
    MAX_COMMAND = 200

    EMPTY = Parsed.new(actions: [].freeze, left_out: [].freeze)

    module_function

    # @return [Parsed] EMPTY when absent
    # @raise [Invalid]
    def parse_list(raw)
      return EMPTY if raw.nil?
      raise Invalid, "message_actions: must be a list of mappings" unless raw.is_a?(Array)

      kept, left_out = raw.map { |item| parse(item) }.partition { |entry| entry.is_a?(Action) }
      raise Invalid, "message_actions: lists #{kept.size} buttons, at most #{MAX_ACTIONS}" if kept.size > MAX_ACTIONS

      twice = kept.map(&:name).tally.select { |_name, count| count > 1 }.keys
      raise Invalid, "message_actions: #{twice.join(", ")} listed more than once" unless twice.empty?

      Parsed.new(actions: kept, left_out: left_out)
    end

    # @return [Action, LeftOut]
    # @raise [Invalid]
    def parse(item)
      raise Invalid, "message_actions: each item must be a mapping, not #{item.inspect}" unless item.is_a?(Hash)

      data = item.to_h { |key, value| [key_name(key), value] }
      name = data["name"]
      unknown = data.keys - KEYS
      return left_out(data, "#{unknown.join(", ")}:") unless unknown.empty?

      on = data["on"]
      raise Invalid, "message_actions: #{name.inspect} needs on: #{PLACES.join(" or ")}" if on.nil?
      return left_out(data, "on: #{on}") unless PLACES.include?(on)
      unless name.is_a?(String) && name.match?(NAME)
        raise Invalid, "message_actions: name #{name.inspect} isn't a button's name (lowercase letters, digits and -, at most 40)"
      end

      label = line(data["label"], "#{name}: label", MAX_LABEL)
      raise Invalid, "message_actions: #{name} needs a label" if label.nil?

      Action.new(name: name, on: on, label: label, title: line(data["title"], "#{name}: title", MAX_TITLE),
                 command: command(data["command"], name))
    end

    # YAML 1.1 reads a bare `on` key as true.
    def key_name(key) = key == true ? "on" : key.to_s

    def left_out(data, what)
      LeftOut.new(entry: data, why: "this chi (#{VERSION}) doesn't know #{what} in the message_actions: entry " \
                                    "#{data["name"].inspect}, so it leaves that button out")
    end

    def command(raw, name)
      return raw if raw.is_a?(String) && raw.length <= MAX_COMMAND && raw.match?(COMMAND)

      raise Invalid, "message_actions: #{name}: command must be one line, a command of this bundle whose last word is {turn} " \
                     "(/name words {turn}), not #{raw.inspect}"
    end

    # One line of at most +max+ characters, nil when absent.
    def line(raw, what, max)
      return nil if raw.nil?

      unless raw.is_a?(String) && !raw.strip.empty? && raw.length <= max && !raw.match?(/[[:cntrl:]]/)
        raise Invalid, "message_actions: #{what} must be one line of at most #{max} characters, not #{raw.inspect}"
      end

      raw.strip
    end
    private_class_method :key_name, :left_out, :command, :line
  end
end
