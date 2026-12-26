# frozen_string_literal: true

require_relative "../context_note"
require_relative "../degrade"
require_relative "../log"
require_relative "../memory_index/changes"
require_relative "../prompt_part"
require_relative "../working_set_part"

module Samagotchi
  class Engine
    # The memory lists in a restarted worker's prompt: with only the lists
    # changed since the session's last worker, the first prompt keeps the
    # lists as sent, so the request keeps its first bytes, and a context
    # note says what changed (docs/internals/prompt-caching.md, "The memory
    # list after a restart"). Writes @sent_prompt; reads @prompt_builder,
    # @memory_list_changes, @index_on_restart (memory.index_on_restart as
    # the Engine was built).
    module MemoryListPart
      # The prompt the session's last worker sent: its parts (PromptPart)
      # and the message that holds it (nil without one).
      SentPrompt = Data.define(:parts, :message) do
        def self.of(session)
          head = session.messages.to_a.first
          new(parts: session.prompt_parts.to_a.dup, message: ContextNote.system_head?(head) ? head : nil)
        end

        # The whole prompt's digest; nil for a new session's or an older chi's.
        def head = parts.find(&:head)&.head

        # Both lists as sent, scope => text; nil when one can't be cut out.
        def memory_lists
          lists = MemoryIndex::Changes::SCOPES.to_h do |scope|
            part = parts.find { |one| one.kind == "indexes" && one.ref == scope }
            [scope, part && WorkingSetPart.sent_text(part, parts, [message])]
          end
          lists unless lists.value?(nil)
        end
      end

      # A memory list note's id: its number, and the digest of the changes it
      # told (MemoryIndex::Changes#digest).
      NOTE_ID = /\Amemory-list-(\d+)-(\h+)\z/

      private

      # Once per Engine: a later #session= has nothing to compare with.
      def keep_sent_prompt_text(session)
        @sent_prompt = SentPrompt.of(session) if @sent_prompt.nil?
      end

      # The build whose prompt a turn sends. A worker's first: with the
      # memory lists the last worker sent when nothing else changed, else
      # with the lists as they are now. One index_restart record when a list
      # changed.
      # @param build [#call] → SystemPrompt::Built, from the sources as they are
      # @return [SystemPrompt::Built]
      def built_to_send(build)
        fresh = build.call
        sent = @sent_prompt
        @sent_prompt = false # used
        return fresh unless sent && sent.head

        Degrade.call(:prompt, "memory_lists_not_compared") { compare_memory_lists(sent, fresh, build) } || build_afresh(build)
      end

      def compare_memory_lists(sent, fresh, build)
        changed = PromptPart.changes(sent.parts, fresh.prompt_parts)
        return fresh unless changed.any? { |name| memory_list?(name) }

        lists = sent.memory_lists
        changes = lists && MemoryIndex::Changes.between(old: lists, now: memory_lists_of(fresh))
        why = why_fresh_lists(changed, changes)
        if why
          log_index_restart("no", why, changes)
          return fresh
        end

        @prompt_builder.keep_index(lists, changes)
        kept = build.call
        same = PromptPart.digest_of(kept.prompt, 16) == sent.head
        log_index_restart(same ? "yes" : "no", same ? :only_list : :digest, changes)
        same ? kept : build_afresh(build)
      end

      # Not #reset_prompt!: no reason of its own for the log.
      def build_afresh(build)
        @prompt_builder.reset!
        build.call
      end

      def memory_list?(name) = name.start_with?("indexes@")

      def memory_lists_of(built)
        built.parts.find { |section| section.kind == :indexes }.items.to_h { |item| [item.ref, item.text] }
      end

      # Why the prompt takes the lists as they are now, the first that holds;
      # nil: it keeps the sent ones.
      def why_fresh_lists(changed, changes)
        if !changed.all? { |name| memory_list?(name) } then :other_change
        elsif changes.nil? then :no_head
        elsif !changes.only_entries? then :lines
        elsif changes.count > MemoryIndex::Changes::KEEP_MAX then :cap
        elsif @index_on_restart == "fresh" then :setting
        end
      end

      def log_index_restart(kept, why, changes)
        Log.info(:model, "index_restart", kept: kept, why: why, **(changes ? changes.counts : {}))
      end

      # Tells the model what changed since the memory lists the prompt of
      # this turn holds, when the conversation's last such note says
      # something else: a note with all the changes, or, with the current
      # lists in the prompt again, one that says so.
      # @param at [String] the turn's time
      # @param turn_id [String] the turn's id: a wake's opening stays last
      # @return [Hash, nil] the note added
      def note_memory_lists(session, at:, turn_id:)
        changes = @memory_list_changes
        digest = changes ? changes.digest : PromptPart.digest_of("")
        last = session.messages.to_a.reverse_each.find { |message| NOTE_ID.match?(message[:note_id].to_s) }
        return nil if digest == (last ? last[:note_id][NOTE_ID, 2] : PromptPart.digest_of(""))

        # The highest number, not a count: a note may have been removed.
        number = session.messages.to_a.filter_map { |message| message[:note_id].to_s[NOTE_ID, 1]&.to_i }.max.to_i + 1
        add_context_note(session, { note_id: "memory-list-#{number}-#{digest}", source: MemoryIndex::Changes::NOTE_SOURCE,
                                    text: changes ? changes.note_text : MemoryIndex::Changes::CURRENT_NOTE, created_at: at },
                         before_turn: turn_id)
      end
    end
  end
end
