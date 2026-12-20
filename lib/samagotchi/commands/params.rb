# frozen_string_literal: true

require "shellwords"

module Samagotchi
  module Commands
    # A bundle command's declared fields (chi.command's params:,
    # docs/plugins.md): the one place that checks a declaration, parses a
    # typed line into values and checks values sent by name (a form's).
    # Every front gives the handler the same frozen Hash with String keys.
    #
    #   params = Params.build("/share", name: { required: true, rest: true, max: 64 },
    #                                   expires: { default: "7d" }, cap: { type: "number" })
    #   params.values(text: "Alex Smith --cap 2")  # => {"name"=>"Alex Smith", "cap"=>2, "expires"=>"7d"}
    #   params.values(given: { "name" => "Alex" }) # a form's
    #
    # A bad value raises Invalid, whose message names the field
    # ("cap: a number"); the caller puts the command's name before it.
    class Params
      # A declaration chi won't load (a load error) or a value it won't take.
      # +field+: the field it is about, when one (a page outlines it).
      class Invalid < ArgumentError
        attr_reader :field

        def initialize(message = nil, field: nil)
          @field = field
          super(message)
        end
      end

      # A field's name, as a page's param (Pages::PARAM_NAME; a spec keeps
      # the two the same: Pages is too big a load here).
      NAME = /\A[a-z][a-z0-9_]{0,23}\z/
      MAX_FIELDS = 8
      TYPES = %w[string number boolean].freeze
      # What a property may say: the check's keys, a form's, a typed line's.
      KEYS = %i[type required enum default label placeholder help description max choices rest input].freeze
      # input: a hint for the screen alone (a phone's email keyboard, no
      # capitals, no spell check); core checks nothing by it and a terminal
      # ignores it. "email" is the one value for now.
      INPUTS = %w[email].freeze
      # The words a form's own texts may have.
      TEXT_MAX = 200
      BOOLEANS = { "true" => true, "false" => false, "yes" => true, "no" => false }.freeze

      # One declared field.
      Field = Data.define(:name, :type, :required, :enum, :default, :label, :placeholder, :help, :description, :max,
                          :choices, :rest, :input) do
        # As a listing names it (the Bridge snapshot, /help, a page's form).
        def to_h
          { name: name, type: type, required: required, enum: enum, default: default, label: label,
            placeholder: placeholder, help: help, description: description, max: max, choices: choices,
            rest: rest, input: input }.reject { |_key, value| value.nil? || value == false }
        end
      end

      # @param command [String] the command's name, for a load error's words
      # @param declaration [Hash] name => property
      # @return [Params]
      # @raise [Invalid] a declaration chi won't load
      def self.build(command, declaration)
        raise Invalid, "#{command}: params: must be a Hash of name => property" unless declaration.is_a?(Hash)
        raise Invalid, "#{command}: params: at most #{MAX_FIELDS} fields" if declaration.size > MAX_FIELDS

        fields = declaration.map { |name, property| field(command, name.to_s, property) }
        raise Invalid, "#{command}: params: at most one rest: true field" if fields.count(&:rest) > 1

        new(fields)
      end

      # The terminal's copy from a snapshot's listing (#listing), leniently:
      # a field it can't read is left out (the worker checks the values).
      # @return [Params, nil]
      def self.from_listing(items)
        return nil unless items.is_a?(Array)

        fields = items.filter_map do |item|
          next unless item.is_a?(Hash)

          item = item.transform_keys(&:to_sym)
          next unless item[:name].is_a?(String) && NAME.match?(item[:name])

          Field.new(name: item[:name], type: TYPES.include?(item[:type]) ? item[:type] : "string",
                    required: item[:required] == true, enum: item[:enum], default: item[:default],
                    label: item[:label], placeholder: item[:placeholder], help: item[:help],
                    description: item[:description], max: item[:max], choices: item[:choices], rest: item[:rest] == true,
                    input: INPUTS.include?(item[:input]) ? item[:input] : nil)
        end
        new(fields)
      end

      def self.field(command, name, property)
        where = "#{command}: params: #{name}"
        raise Invalid, "#{where}: a field's name is a-z, digits and _ (at most 24)" unless NAME.match?(name)

        property = {} if property.nil?
        raise Invalid, "#{where}: must be a Hash ({type:, required:, …})" unless property.is_a?(Hash)

        property = property.transform_keys(&:to_sym)
        unknown = property.keys - KEYS
        raise Invalid, "#{where}: unknown key #{unknown.first} (#{KEYS.join(", ")})" unless unknown.empty?

        type = (property[:type] || "string").to_s
        raise Invalid, "#{where}: type must be #{TYPES.join(", ")}" unless TYPES.include?(type)

        texts = %i[label placeholder help description].to_h do |key|
          value = property[key]
          unless value.nil? || (value.is_a?(String) && value.length <= TEXT_MAX)
            raise Invalid, "#{where}: #{key} must be a String of at most #{TEXT_MAX} characters"
          end

          [key, value]
        end
        max = property[:max]
        raise Invalid, "#{where}: max must be a positive Integer" unless max.nil? || (max.is_a?(Integer) && max.positive?)
        raise Invalid, "#{where}: max is for a text" if max && type != "string"

        rest = property[:rest] == true
        raise Invalid, "#{where}: rest: true is for a text" if rest && type != "string"

        input = property[:input]&.to_s
        raise Invalid, "#{where}: input must be #{INPUTS.join(", ")}" unless input.nil? || INPUTS.include?(input)
        raise Invalid, "#{where}: input is for a text" if input && type != "string"

        draft = Field.new(name: name, type: type, required: property[:required] == true, enum: nil, default: nil,
                          max: max, choices: nil, rest: rest, input: input, **texts)
        enum = property[:enum]
        unless enum.nil?
          raise Invalid, "#{where}: enum must be a non-empty Array" unless enum.is_a?(Array) && !enum.empty?

          enum = enum.map { |value| coerce!(draft, value, where) }.freeze
        end
        choices = property[:choices]
        unless choices.nil?
          raise Invalid, "#{where}: choices must be a Hash of value => label" unless choices.is_a?(Hash) && !choices.empty?

          choices = choices.to_h { |value, label| [coerce!(draft, value, where), label.to_s] }.freeze
        end
        draft = draft.with(enum: enum, choices: choices)
        default = property[:default]
        default = check_field!(draft, default, where) unless default.nil?
        draft.with(default: default)
      end
      private_class_method :field

      # +value+ as +field+'s type: a typed word and a JSON value alike.
      def self.coerce!(field, value, where)
        case field.type
        when "number"
          return value if value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)

          text = value.is_a?(String) ? value.strip : nil
          return Integer(text, 10) if text&.match?(/\A[+-]?\d+\z/)
          return Float(text) if text&.match?(/\A[+-]?(\d+\.\d*|\.\d+|\d+)([eE][+-]?\d+)?\z/)

          raise Invalid.new("#{where}: a number, like 2 or 2.50", field: field.name)
        when "boolean"
          return value if [true, false].include?(value)

          found = BOOLEANS[value.to_s.strip.downcase] if value.is_a?(String)
          raise Invalid.new("#{where}: true or false", field: field.name) if found.nil?

          found
        else
          raise Invalid.new("#{where}: a text", field: field.name) unless value.is_a?(String) || value.is_a?(Numeric)

          value.to_s
        end
      end

      # +value+ coerced and held to +field+'s enum and max.
      def self.check_field!(field, value, where)
        value = coerce!(field, value, where)
        raise Invalid.new("#{where}: one of #{field.enum.join(", ")}", field: field.name) if field.enum && !field.enum.include?(value)
        raise Invalid.new("#{where}: at most #{field.max} characters", field: field.name) if field.max && value.length > field.max

        value
      end

      # @return [Array<Field>] in declared order
      attr_reader :fields

      HELP_LINE_MAX = 100

      def initialize(fields)
        @fields = fields.freeze
        freeze
      end

      def names = @fields.map(&:name)

      # @param name [String] the command's name
      # @return [String] typed-line usage, in declaration order
      def usage(name)
        arguments = @fields.map do |field|
          if field.required || field.rest
            field.name.upcase
          elsif field.type == "boolean"
            "[--#{field.name}]"
          else
            value = field.default
            if value.nil? && field.placeholder
              value = field.placeholder.match?(/\s/) ? field.name.upcase : field.placeholder
            end
            value = "N" if value.nil? && field.type == "number"
            value = "TEXT" if value.nil?
            "[--#{field.name} #{value}]"
          end
        end
        [name, *arguments].join(" ")
      end

      # @return [Array<String>] readable field descriptions in declaration order
      def field_lines
        width = @fields.map { |field| field.name.length }.max || 0
        @fields.map do |field|
          prefix = "  #{field.name.ljust(width)}"
          description = [field.description, field.help, field.label].find { |text| text.is_a?(String) && !text.empty? }
          values = (Array(field.enum) + Array(field.choices&.keys)).uniq
          choices = "(#{values.join(", ")})" unless values.empty?
          content_allowance = HELP_LINE_MAX - prefix.length - 2
          if choices && choices.length > content_allowance
            choices = cut_choices(values, content_allowance)
            description = nil
          elsif choices
            allowance = content_allowance - choices.length - 1
            description = cut_description(description, allowance) if description
          elsif description
            description = cut_description(description, content_allowance)
          end
          description = nil if description && description.empty?
          content = [description, choices].compact.join(" ")
          content.empty? ? prefix.rstrip : "#{prefix}  #{content}"
        end
      end

      # @return [Array<Hash>] each field's #to_h, in declared order
      def listing = @fields.map(&:to_h)

      # The handler's values: from +given+ (sent by name: a form) or else
      # from +text+ (a typed line's words after the name), checked.
      # @param text [String] "" for none
      # @param given [Hash, nil]
      # @return [Hash{String => Object}] frozen: the given, then the defaults
      # @raise [Invalid]
      def values(text: "", given: nil)
        unless given.nil?
          raise Invalid, "send the fields by name or as words, not both" unless text.to_s.strip.empty?

          return check(given)
        end

        check(parse(text.to_s))
      end

      # A typed line's words: split as a shell splits them (quotes keep a
      # name together; a new line is white space); --name value sets that
      # field; a bare -- ends option parsing. The other words fill the fields
      # not yet set, in the declared order, one word each, and a rest: true
      # field takes all the words left. --yes is no field: an unknown option.
      # @return [Hash{String => String}]
      # @raise [Invalid]
      def parse(text)
        words = begin
          Shellwords.split(text)
        rescue ArgumentError
          raise Invalid, "a quote is not closed (put a \\ before a ' that is part of a word)"
        end
        set = {}
        loose = []
        options = true
        until words.empty?
          word = words.shift
          if word == "--" && options
            options = false
            next
          end
          unless options && word.start_with?("--") && word.length > 2
            loose << word
            next
          end

          name = word.delete_prefix("--")
          field = @fields.find { |item| item.name == name }
          raise Invalid, "unknown option --#{name} (#{options_hint})" unless field
          raise Invalid.new("#{name}: given twice", field: name) if set.key?(name)

          if field.type == "boolean" && (words.empty? || !BOOLEANS.key?(words.first.downcase))
            set[name] = "true"
            next
          end
          raise Invalid.new("--#{name}: needs a value", field: name) if words.empty?

          set[name] = words.shift
        end
        @fields.each do |field|
          break if loose.empty?
          next if set.key?(field.name)

          set[field.name] = field.rest ? loose.shift(loose.size).join(" ") : loose.shift
        end
        raise Invalid, "#{loose.size} word#{"s" unless loose.size == 1} too many" unless loose.empty?

        set
      end

      # Values sent by name, checked: an unknown name, a missing required
      # one, a wrong type, a value outside enum:, a text over max:. An empty
      # text or nil is not given (a form's blank field).
      # @return [Hash{String => Object}] frozen
      # @raise [Invalid]
      def check(given)
        raise Invalid, "the fields must be an object of name => value" unless given.is_a?(Hash)

        given = given.transform_keys(&:to_s)
        unknown = given.keys - names
        raise Invalid, "#{unknown.first[0, 32]}: no such field (#{options_hint})" unless unknown.empty?

        values = {}
        @fields.each do |field|
          value = given[field.name]
          value = nil if value.is_a?(String) && value.strip.empty?
          if value.nil?
            raise Invalid.new("#{field.name}: required", field: field.name) if field.required && field.default.nil?

            values[field.name] = field.default unless field.default.nil?
            next
          end
          value = value.strip if value.is_a?(String)
          values[field.name] = self.class.check_field!(field, value, field.name)
        end
        values.each_value { |value| value.freeze if value.is_a?(String) }
        values.freeze
      end

      private

      def options_hint = names.map { |name| "--#{name}" }.join(", ")

      def cut_description(description, allowance)
        return description if description.length <= allowance
        return "" if allowance < 4

        words = description[0, allowance - 3].rstrip
        shortened = words.sub(/\s+\S*\z/, "").rstrip
        shortened = words if shortened.empty?
        "#{shortened}..."
      end

      def cut_choices(values, allowance)
        return "(…)" if allowance < 4

        taken = []
        values.each do |value|
          candidate = "(#{(taken + [value]).join(", ")}, …)"
          break if candidate.length > allowance

          taken << value
        end
        taken.empty? ? "(…)" : "(#{taken.join(", ")}, …)"
      end
    end
  end

  module Plugin
    # ctx.reply's value (Context#reply): loaded with the first reply a
    # bundle builds.
    autoload :Reply, File.expand_path("../plugin/reply", __dir__)

    # Whether +value+ is a ctx.reply (Plugin::Reply), without loading its
    # file when no bundle built one (its autoload still pending).
    def self.reply?(value) = autoload?(:Reply).nil? && value.is_a?(Reply)

    # A bundle command's value as chi takes it (SessionCommands and the
    # test kit's Bundle#command): a reply only from a private command,
    # whose answer goes to its asker alone. A public one's would be
    # announced to every screen, a one-time link with it: its error.
    # @raise [CommandError]
    def self.command_value(entry, value)
      return value unless reply?(value) && !entry.private_command

      raise CommandError, "a reply answers only a private command (private: true); return text"
    end

    PRIVATE_KEY = :samagotchi_private_command

    # Run +block+ marked as a private command's handler when +flag+ (the
    # entry's private_command): where a bundle command's handler is called
    # (SessionCommands#run_bundle_command, the kit's Bundle#command), around
    # the call alone. What may run only there asks #in_private_command?
    # (ctx.grants' invite, set_cap and revoke).
    def self.private_command(flag)
      previous = Thread.current[PRIVATE_KEY]
      Thread.current[PRIVATE_KEY] = flag ? true : false
      yield
    ensure
      Thread.current[PRIVATE_KEY] = previous
    end

    def self.in_private_command? = Thread.current[PRIVATE_KEY] == true

    # A command's clean error (docs/plugins.md, Commands): raised in a
    # chi.command block, it is the command's error answer in its own words,
    # "/share: <message>" with no class name, and +field+ names the field
    # it is about (a page outlines it; the held answer's field:). Any other
    # raise is shown as "/share: <class>: <message>". Core's own check of a
    # params: command's values (Params::Invalid) answers the same way. Here,
    # beside Params, so the test kit loads no file more for it
    # (spec/samagotchi/testing/sandbox_spec.rb's budget).
    class CommandError < StandardError
      attr_reader :field

      # @param field [String, Symbol, nil] one of the command's params
      def initialize(message = nil, field: nil)
        @field = field&.to_s
        super(message)
      end
    end
  end
end
