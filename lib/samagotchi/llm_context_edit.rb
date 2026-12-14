# frozen_string_literal: true

module Samagotchi
  # One edit of what the model is sent (LLMContextView): a tool output,
  # named by its id (ToolIds), sent as a stub instead of its text. Saved
  # on the tool_response entry it changes, under +edits+ (plan D3), keyed
  # by the id, as plain JSON: {"t42" => {"kind" => "stale", "note" => …,
  # "by" => …, "staged_at" => …, "applied_at" => …}}, so it goes wherever
  # the entry goes and a save and load keeps it as written.
  #
  # Copies of an entry share its edits Hash: a rollback checkpoint
  # (Engine#clone_messages), the kernel's duplicate_conversation and a
  # plugin's sessions.fork copy each entry's top level only. So the edits
  # are replaced, never changed in place (.store), or an edit would reach
  # a checkpoint it was rolled back from.
  #
  # kind: :stale (chi saw a later read or edit supersede it), :forget
  # (the model forgot it, its note keeping the finding) or :drop (the user
  # dropped it from the working set: WorkingSetSteer; sent whatever the
  # strategy, LLMContextView#sends?); note: what the
  # stub says; by: who made it ("chi", the model, "user"); staged_at/applied_at:
  # ISO 8601 times, applied_at nil while it waits to reach the prompt;
  # keep: the output's lines a forget keeps ([[first, last], …], as the
  # model named them; saved only when there are some), sent under the
  # stub; keep_offset: what those numbers are past the output's own lines
  # (a ranged read's start_line - 1: a read's keep names file lines; saved
  # only when not 0); was: a drop's, the edit the output held before it
  # (its saved Hash: an applied forget sent whole under none, a staged
  # one, a stale stub), which an undrop puts back (one edit per id);
  # batch: the one call's short id (e.g. "b7k2") tying the entries of one
  # batch together (LLMContextBatch); saved only when there is one.
  LLMContextEdit = Data.define(:id, :kind, :note, :by, :staged_at, :applied_at, :keep, :keep_offset, :was, :batch) do
    def initialize(keep: [], keep_offset: 0, was: nil, batch: nil, **fields) = super

    def applied? = !applied_at.nil?

    def keep? = !keep.empty?

    # What the model reads instead of the output, after the output's
    # "[name]" lead.
    def stub
      case kind
      when :forget then "(forgotten) #{note}"
      when :drop then LLMContextEdit::DROP_STUB
      else note.to_s
      end
    end

    # The saved form, without the id (it is the key).
    def to_h
      saved = { "kind" => kind.to_s, "note" => note, "by" => by, "staged_at" => staged_at, "applied_at" => applied_at }
      saved = saved.merge("keep" => keep) if keep?
      saved = saved.merge("keep_offset" => keep_offset) unless keep_offset.zero?
      saved = saved.merge("was" => was) if was
      saved = saved.merge("batch" => batch) if batch
      saved
    end
  end

  class LLMContextEdit
    KINDS = %i[stale forget drop].freeze
    # A user's drop is sent whatever the strategy (no layer names it).
    DROP = :drop
    # Kinds sent whatever the strategy says (no layer names them): the
    # always-on kinds. Today only a drop; read by LLMContextView#sends?
    # and by LLMContextEdit.drop_on?.
    ALWAYS_ON = [DROP].freeze
    DROP_STUB = "(dropped by the user) — read it again if the task needs it"

    # +hash+ as saved (string or symbol keys), or nil for one of no known
    # kind.
    def self.from_h(id, hash)
      return nil unless hash.is_a?(Hash)

      field = ->(key) { hash.key?(key.to_s) ? hash[key.to_s] : hash[key] }
      kind = field.call(:kind).to_s.to_sym
      return nil unless KINDS.include?(kind)

      new(id: id.to_s, kind: kind, note: field.call(:note).to_s, by: field.call(:by), staged_at: field.call(:staged_at),
          applied_at: field.call(:applied_at), keep: ranges(field.call(:keep)),
          keep_offset: field.call(:keep_offset).is_a?(Integer) ? [field.call(:keep_offset), 0].max : 0,
          was: field.call(:was).is_a?(Hash) ? field.call(:was) : nil,
          batch: field.call(:batch).is_a?(String) && !field.call(:batch).empty? ? field.call(:batch) : nil)
    end

    # Saved keep ranges as [[first, last], …]: pairs of positive Integers,
    # first <= last; anything else is dropped.
    def self.ranges(raw)
      Array(raw).filter_map do |pair|
        first, last = pair if pair.is_a?(Array) && pair.size == 2
        [first, last] if first.is_a?(Integer) && last.is_a?(Integer) && first.positive? && first <= last
      end
    end

    # +entry+ without the edit +id+ (a restore): a new edits Hash, as
    # .store; no edits key when none is left.
    def self.remove(entry, id)
      return entry unless entry[:edits].is_a?(Hash) && entry[:edits].key?(id)

      left = entry[:edits].except(id)
      left.empty? ? entry.delete(:edits) : entry[:edits] = left
      entry
    end

    # +entry+ with +edit+ saved on it: a new edits Hash, never the old one
    # changed (copies of the entry share that one).
    def self.store(entry, edit)
      entry[:edits] = (entry[:edits].is_a?(Hash) ? entry[:edits] : {}).merge(edit.id => edit.to_h)
      entry
    end

    # Whether +entry+ holds a saved always-on edit (applied or not): the
    # cheap check LLMContextView#messages makes under none.
    def self.drop_on?(entry)
      saved = entry[:edits]
      saved.is_a?(Hash) && saved.each_value.any? do |hash|
        hash.is_a?(Hash) && ALWAYS_ON.include?((hash["kind"] || hash[:kind]).to_s.to_sym)
      end
    end

    # The edits saved on +entry+, by id.
    # @return [Hash{String => LLMContextEdit}]
    def self.on(entry)
      saved = entry[:edits]
      return {} unless saved.is_a?(Hash)

      saved.each_with_object({}) do |(id, hash), edits|
        edit = from_h(id, hash)
        edits[edit.id] = edit if edit
      end
    end
  end
end
