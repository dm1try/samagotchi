# frozen_string_literal: true

require_relative "../pages"

module Samagotchi
  module Pages
    # A run's parameters: what the script declared with `param`, the values
    # this run was asked for, and the value each param takes. One per run,
    # owned by Runner::Collector, which defines `param` on the script's wrap
    # module and forwards to #declare. It requires nothing but pages.rb, so
    # the runner stays light.
    #
    # #declare validates one declaration (a broken rule is a Refused naming
    # the param, written once here) and answers the run's value for it —
    # always a String: the one asked for, else the first choice (the
    # default; there is no +default:+ keyword, order the list).
    # #check! runs after the load: a value asked for under a name the script
    # never declared. #data is the list as stored (Stored#params).
    #
    # Two kinds of run treat a value or name that doesn't fit differently:
    # strict (+strict+, `chi page run`) fails the run with a Refused, so the
    # last good result is kept; lenient (chi web's Refresh) drops it and the
    # param takes its default, so a choice the script or its data no longer
    # has can't fail every run. Either way only a listed value reaches the
    # script.
    class Params
      # The asked value is wrong (not a choice, or a name the script never
      # declared): its failure carries no script line, the mistake is in the
      # run's values, not in the script.
      class AskedRefused < Refused; end

      # +asked+ the values this run was asked for (String => String), +strict+
      # whether a value or name that doesn't fit fails the run.
      def initialize(asked, strict)
        @asked = asked
        @strict = strict
        @declared = {}
      end

      # The script's `param name, choices, label:`. +choices+ is a Hash
      # value => label (order kept) or a list of values (the label is the
      # value), as `ui.table`'s `columns:` reads; +label+ nil means the name.
      # @return [String] the run's value for +name+
      # @raise [Refused] a broken rule
      def declare(name, choices, label)
        check_name!(name)
        check_unique_name!(name)
        check_count!(name)
        pairs = check_choices!(name, choices)
        label = check_label!(name, label)
        value = resolve(name, pairs)
        @declared[name] = { value: value, label: label.nil? ? name : label, pairs: pairs }
        value
      end

      # After the load: a value asked for under a name no `param` declared.
      # Strict fails the run (naming the choice that was asked for); lenient
      # drops it. A no-op when every asked name was declared.
      # @raise [Refused] strict and one was asked for
      def check!
        undeclared = @asked.keys - @declared.keys
        return if undeclared.empty? || !@strict
        return raise(AskedRefused, "the script takes no params") if @declared.empty?

        raise AskedRefused, "the script has no param #{undeclared.first.inspect} (it has: #{@declared.keys.join(", ")})"
      end

      # The list as stored (Stored#params): one entry per declared param, in
      # declaration order, each with the value that made the blocks.
      # @return [Array<Hash>]
      def data
        @declared.map do |name, decl|
          { "name" => name, "label" => decl[:label], "value" => decl[:value],
            "choices" => decl[:pairs].map { |value, label| { "value" => value, "label" => label } } }
        end
      end

      private

      def check_name!(name)
        return if name.is_a?(String) && PARAM_NAME.match?(name)

        raise Refused, "param #{name.inspect} isn't a valid name (lowercase letters, digits and underscores, a " \
                       "letter first, at most 24)"
      end

      def check_unique_name!(name)
        return unless @declared.key?(name)

        raise Refused, "param #{name} is declared twice"
      end

      def check_count!(name)
        return if @declared.size < MAX_PARAMS

        raise Refused, "param #{name} is one too many (at most #{MAX_PARAMS} params)"
      end

      # The choices as [value, label] pairs, scrubbed, within every limit.
      def check_choices!(name, choices)
        pairs = case choices
                when Hash then choices.map { |value, label| [value, label] }
                when Array then choices.map { |value| [value, value] }
                else raise Refused, "param #{name} choices must be a Hash of value => label or a list of values"
                end
        raise Refused, "param #{name} has no choices (at least 1)" if pairs.empty?
        raise Refused, "param #{name} has #{pairs.size} choices (at most #{MAX_CHOICES})" if pairs.size > MAX_CHOICES

        pairs = pairs.map { |value, label| [Builder.text_of(value), Builder.text_of(label)] }
        values = pairs.map(&:first)
        duplicate = values.find { |value| values.count(value) > 1 }
        raise Refused, "param #{name} has a duplicate choice #{duplicate.inspect}" if duplicate

        pairs.each do |value, label|
          choice_length!(name, "value", value)
          choice_length!(name, "label", label)
        end
        pairs
      end

      def choice_length!(name, kind, text)
        return if text.size.between?(1, MAX_CHOICE)

        raise Refused, "param #{name} has a choice #{kind} that isn't 1 to #{MAX_CHOICE} characters"
      end

      # The +label:+ keyword: nil means the name, else at most MAX_CHOICE.
      def check_label!(name, label)
        return nil if label.nil?

        label = Builder.text_of(label)
        raise Refused, "param #{name} has a label over #{MAX_CHOICE} characters" if label.size > MAX_CHOICE

        label
      end

      # The run's value: the one asked for when it is a choice, else the
      # first. Strict fails on a value that isn't a choice; lenient takes the
      # default.
      def resolve(name, pairs)
        default = pairs.first.first
        return default unless @asked.key?(name)

        asked = @asked[name]
        return asked if pairs.any? { |value, _label| value == asked }
        return default unless @strict

        raise AskedRefused, "param #{name} is #{asked.inspect} (use #{sentence(pairs.map(&:first))})"
      end

      # "7", "7 or 14", "7, 14 or 30".
      def sentence(values)
        return values.first if values.size == 1

        "#{values[0..-2].join(", ")} or #{values.last}"
      end
    end
  end
end
