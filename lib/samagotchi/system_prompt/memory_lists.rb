# frozen_string_literal: true

require_relative "../bundle_needs"
require_relative "../degrade"
require_relative "../memory_index/size"
require_relative "../model_notes"
require_relative "../muted_memories"
require_relative "../tools/memory"

module Samagotchi
  class SystemPrompt
    # The two memory lists (index.md of each scope) in the prompt: read from
    # the files with the session's filters applied, or the ones an earlier
    # worker sent (SystemPrompt#keep_index). Reads @muted_memory_names.
    module MemoryLists
      # The memory lists a build holds in place of the files' own, and what
      # changed since them.
      KeptIndex = Data.define(:texts, :changes)

      private

      # { system: { tokens:, lines: }, project: { … } } of the index texts
      # the prompt holds; nil when they can't be measured.
      def measure_indexes(indexes)
        Degrade.call(:prompt, "index_size_failed") do
          chars_per_token = MemoryIndex::Size.chars_per_token
          %i[system project].to_h do |scope|
            [scope, MemoryIndex::Size.of_text(scope, indexes[scope], chars_per_token: chars_per_token).figures]
          end
        end
      end

      # Both scopes' index texts as the files have them now.
      # @return [Hash{Symbol => String}]
      def index_texts = { project: read_memory_index("project"), system: read_memory_index("system") }

      # The scope's index text without the muted memories' lines, nor the
      # model notes' (their bodies are in their own section, or not for this
      # model).
      def read_memory_index(scope)
        index = MutedMemories.filter_index(Tools::MemoryRead.call("", scope: scope), @muted_memory_names)
        BundleNeeds.annotate_index(ModelNotes.filter_index(index, scope), scope)
      end
    end
  end
end
