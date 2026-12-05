# frozen_string_literal: true

module AffectedSpecs
  # The methods a change touches: the innermost `def` around each changed
  # line, read with Prism (a default gem; 1.0 or later, else nothing).
  module ChangedDefs
    MIN_PRISM = "1.0"

    # Whether Prism 1.0 or later loads; below it the callers tier is skipped.
    def self.available?
      return @available unless @available.nil?

      @available = begin
        require "prism"
        Gem::Version.new(Prism::VERSION) >= Gem::Version.new(MIN_PRISM)
      rescue LoadError
        false
      end
    end

    # The names of the innermost defs in +source+ whose lines cover one of
    # +lines+, in source order, each once. A source with syntax errors still
    # gives the defs Prism recovers.
    def self.names(source, lines)
      return [] if lines.empty? || !available?

      split(source, lines).names
    end

    # The innermost defs around +lines+ (names in source order, each once;
    # labels: name => "Owner#name" for messages) and whether one of the lines
    # is outside every def. Without Prism: no names, every line outside.
    Split = Data.define(:names, :outside, :labels)

    def self.split(source, lines)
      return Split.new(names: [], outside: !lines.empty?, labels: {}) if lines.empty? || !available?

      defs = Collector.collect(source)
      outside = false
      picked = lines.uniq.filter_map do |line|
        around = defs.select { |range, *| range.cover?(line) }.min_by { |range, *| range.size }
        outside = true unless around
        around
      end
      picked = picked.uniq.sort_by { |range, *| range.begin }
      labels = picked.to_h { |_, name, owner| [name, owner ? "#{owner}##{name}" : name] }
      Split.new(names: labels.keys, outside: outside, labels: labels)
    end

    # Lexer tokens that are not code: comments and line ends.
    NOT_CODE = %i[COMMENT EMBDOC_BEGIN EMBDOC_LINE EMBDOC_END NEWLINE IGNORED_NEWLINE EOF].freeze

    # The line numbers of +source+ that hold code: every line a token of
    # Prism's lexer touches, except comments and line ends. A comment line
    # and a blank line outside a string are not code; every line of a
    # heredoc is (its blank lines and lines starting with # too). Without
    # Prism: every line.
    def self.code_lines(source)
      return (1..source.lines.size).to_set unless available?

      lines = Set.new
      Prism.lex(source).value.each do |token, _|
        next if NOT_CODE.include?(token.type)

        location = token.location
        first = location.start_line
        last = location.end_line
        first == last ? lines << first : lines.merge(first..last)
      end
      lines
    end

    # [[start_line..end_line, name, owner], …] for every def in a source;
    # owner is the innermost class or module's last name, or nil.
    module Collector
      def self.collect(source)
        visitor = Class.new(Prism::Visitor) do
          attr_reader :defs

          def initialize
            super
            @defs = []
            @owners = []
          end

          def visit_class_node(node) = within(node) { super }
          def visit_module_node(node) = within(node) { super }

          def visit_def_node(node)
            @defs << [node.location.start_line..node.location.end_line, node.name.to_s, @owners.last]
            super
          end

          private

          def within(node)
            @owners << node.constant_path.slice.split("::").last
            yield
          ensure
            @owners.pop
          end
        end.new
        Prism.parse(source).value.accept(visitor)
        visitor.defs
      end
    end
  end
end
