# frozen_string_literal: true

require_relative "../muted_memories"
require_relative "../prompt_part"

module Samagotchi
  module MemoryIndex
    # What changed between the memory lists a session's prompt holds (+old+)
    # and the lists as they are now (+now+), each { "project" => text,
    # "system" => text }. Pure. A worker that starts again keeps the old lists
    # in the prompt, so the server's cache holds, and one context note
    # tells the model #text (docs/internals/prompt-caching.md).
    #
    # An entry is a line that names a memory (MutedMemories::INDEX_LINE);
    # lines are compared without their line end.
    class Changes
      # With more changed memories than this the prompt takes the new lists.
      KEEP_MAX = 20
      # Who the note is from (ContextNote's label).
      NOTE_SOURCE = "memory list"
      SCOPES = %w[project system].freeze

      NOTE_LEAD = "The memory list in your system prompt is from an earlier start of this session. " \
                  "Since then these memories changed. Earlier memory list notes are out of date."
      # The note once the prompt holds the current lists again.
      CURRENT_NOTE = "The memory list in your system prompt is current again. Earlier memory list notes are out of date."

      # One scope's changes: the new text's lines of the new and the edited
      # memories, the removed ones' names.
      Scope = Data.define(:name, :added, :edited, :removed) do
        def count = added.size + edited.size + removed.size

        def empty? = count.zero?

        def text
          ["#{name.capitalize} memories:",
           *(["New:", *added.values.flatten] unless added.empty?),
           *(["Edited (the line now):", *edited.values.flatten] unless edited.empty?),
           *("Removed: #{removed.join(", ")}" unless removed.empty?)].join("\n")
        end
      end

      # @param old [Hash{String => String}] scope => the list the prompt holds
      # @param now [Hash{String => String}] scope => the list now
      # @return [Changes]
      def self.between(old:, now:)
        pairs = SCOPES.map { |scope| [scope, split(old[scope]), split(now[scope])] }
        scopes = pairs.map do |scope, (was, _), (is, _)|
          Scope.new(name: scope, added: is.except(*was.keys), removed: was.keys - is.keys,
                    edited: is.select { |name, lines| was.key?(name) && was[name] != lines })
        end
        new(scopes, only_entries: pairs.all? { |_, (_, was), (_, is)| was == is })
      end

      # A list's entries ({ name => its lines }: a hand-edited list may name
      # one twice) and its other lines, blank ones left out.
      def self.split(text)
        entries = {}
        others = []
        text.to_s.each_line do |raw|
          line = raw.chomp
          name = line[MutedMemories::INDEX_LINE, 1]
          if name then (entries[name.strip] ||= []) << line
          elsif !line.strip.empty? then others << line
          end
        end
        [entries, others]
      end
      private_class_method :split, :new

      def initialize(scopes, only_entries:)
        @scopes = scopes.freeze
        @only_entries = only_entries
        freeze
      end

      # Whether the lists differ in their memories' lines only: not in a
      # header, a hint, or a list where there was none.
      def only_entries? = @only_entries

      # @return [Integer] the changed memories, both scopes
      def count = @scopes.sum(&:count)

      # No memory changed (the texts may still differ: order, blank lines).
      def empty? = count.zero?

      # @return [Hash] { new:, edited:, removed: }, both scopes
      def counts
        { new: @scopes.sum { |scope| scope.added.size }, edited: @scopes.sum { |scope| scope.edited.size },
          removed: @scopes.sum { |scope| scope.removed.size } }
      end

      # The changes as the model reads them, "" with none.
      def text = @scopes.reject(&:empty?).map(&:text).join("\n")

      # The digest of #text; the note's id carries it.
      def digest = PromptPart.digest_of(text)

      # The whole note for #text.
      def note_text = empty? ? CURRENT_NOTE : "#{NOTE_LEAD}\n#{text}"
    end
  end
end
