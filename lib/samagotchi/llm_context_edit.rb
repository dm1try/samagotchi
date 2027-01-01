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
  # (the model forgot it, its note keeping the finding), :drop (the user
  # dropped it from the working set: WorkingSetSteer; sent whatever the
  # strategy, LLMContextView#sends?) or :cut (chi shortened an old output to
  # make room: LLMContextCut; sent whatever the strategy, but it hides
  # nothing: a side request reads the whole text); note: what the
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
  # batch together (LLMContextBatch); saved only when there is one;
  # text: a :replace's text, what the model reads after its first line
  # or a :cut's pointer, all the model reads of it (saved only for those).
  #
  # Any entry may hold edits (messages-edit P2): a tool result keeps its
  # run's id as the key ("t41"); a whole entry (a user message, an answer,
  # a step's model entry) uses the fixed key SELF. A step is saved as the
  # usual edit on each of its results plus one SELF edit on its model
  # entry, in one batch (LLMContextView leaves it out only when every part
  # holds a sent edit). by: also "plugin:NAME" (a plugin's edit) and "chi".
  LLMContextEdit = Data.define(:id, :kind, :note, :by, :staged_at, :applied_at, :keep, :keep_offset, :was, :batch,
                               :text) do
    def initialize(keep: [], keep_offset: 0, was: nil, batch: nil, text: nil, **fields) = super

    def applied? = !applied_at.nil?

    def keep? = !keep.empty?

    # What the model reads instead of the output, after the output's
    # "[name]" lead, or instead of a whole entry (+whole+: a SELF edit).
    # A drop of an output keeps DROP_STUB (a drop counted as the user's by
    # its kind alone before plugins could drop) unless a plugin made it;
    # any other drop names who made it, with its note; a replace is its
    # first line, then its text.
    def stub(whole: false)
      case kind
      when :forget then "(forgotten) #{note}"
      when :drop then whole || plugin? ? LLMContextEdit.marked(:dropped, by, note) : LLMContextEdit::DROP_STUB
      when :replace then "#{LLMContextEdit.marked(:edited, by, note)}\n#{text}"
      when :cut then text.to_s
      else note.to_s
      end
    end

    # Whether a plugin made it ("plugin:NAME"); a drop of no plugin's is
    # taken for the user's, as before plugins could drop.
    def plugin? = LLMContextEdit.plugin?(by)

    # Who made it, as the words name them ("the user", "loop-guard").
    def who = LLMContextEdit.who(by)

    # The saved form, without the id (it is the key).
    def to_h
      saved = { "kind" => kind.to_s, "note" => note, "by" => by, "staged_at" => staged_at, "applied_at" => applied_at }
      saved = saved.merge("keep" => keep) if keep?
      saved = saved.merge("keep_offset" => keep_offset) unless keep_offset.zero?
      saved = saved.merge("was" => was) if was
      saved = saved.merge("batch" => batch) if batch
      saved = saved.merge("text" => text) if text
      saved
    end
  end

  class LLMContextEdit
    KINDS = %i[stale forget drop replace cut].freeze
    # A user's drop is sent whatever the strategy (no layer names it).
    DROP = :drop
    # "Send this instead": the entry or output is sent as its +text+, under
    # a first line that says who edited it and why.
    REPLACE = :replace
    # chi's own cut (LLMContextCut): an old output sent as its +text+, a
    # pointer to where the whole text is.
    CUT = :cut
    # The kinds that hide or mask (the always-on kinds), sent whatever the
    # strategy says (no layer names them) and never staged (a drop and a
    # replace are saved as sent): every later request to a model goes
    # without what they cover, a side request too (LLMContextView.side).
    ALWAYS_ON = [DROP, REPLACE].freeze
    # Every kind sent whatever the strategy (LLMContextView#sends?): those,
    # and chi's cut, which only saves space.
    ALWAYS_SENT = [*ALWAYS_ON, CUT].freeze
    # The key of an edit of a whole entry (a tool result keeps its id).
    SELF = "self"
    USER = "user"
    PLUGIN_PREFIX = "plugin:"
    DROP_STUB = "(dropped by the user) — read it again if the task needs it"
    # The words of what the model reads in place of an edited entry (one
    # place: a change of the words is one line here). %<who>s: who made the
    # edit (#who); %<note>s: its note; %<steps>s: "1 step", "2 steps" (in
    # more_steps: "step" or "steps", after %<count>d).
    WORDS = {
      dropped: "(dropped by %<who>s: %<note>s)",
      dropped_bare: "(dropped by %<who>s)",
      edited: "(edited by %<who>s: %<note>s)",
      edited_bare: "(edited by %<who>s)",
      # A dropped step's note: one more line on the sent result before it
      # (the owner's words, 2026-12-15: "after this result", so the model
      # does not read the note as about the result it sits on).
      steps_dropped: "(dropped by %<who>s: %<note>s · %<steps>s after this result left out)",
      steps_dropped_bare: "(dropped by %<who>s · %<steps>s after this result left out)",
      # After a forget's stub, the batch's other steps left out.
      more_steps: " · %<count>d more %<steps>s left out"
    }.freeze

    # "(dropped by loop-guard: the note)"; without a note, "(dropped by
    # loop-guard)". +form+: :dropped or :edited.
    def self.marked(form, by, note)
      note = note.to_s.strip
      format(WORDS.fetch(note.empty? ? :"#{form}_bare" : form), who: who(by), note: note)
    end

    # The line a dropped step's note rides on (+count+ steps left out).
    def self.steps_line(by, note, count)
      note = note.to_s.strip
      format(WORDS.fetch(note.empty? ? :steps_dropped_bare : :steps_dropped), who: who(by), note: note,
                                                                               steps: steps(count))
    end

    # After a forget's stub: " · 2 more steps left out".
    def self.more_steps(count) = format(WORDS.fetch(:more_steps), count: count, steps: count == 1 ? "step" : "steps")

    def self.steps(count) = "#{count} step#{"s" unless count == 1}"

    # Who +by+ names, in the words' form: "the user", a plugin by its name,
    # "chi", "the model".
    def self.who(by)
      by = by.to_s
      return "the user" if user?(by)
      return by.delete_prefix(PLUGIN_PREFIX) if by.start_with?(PLUGIN_PREFIX)
      return "the model" if by == "model"

      by.empty? ? "the user" : by
    end

    # A drop with no author was the user's (before plugins could drop).
    def self.user?(by) = by.nil? || by.to_s == USER || by.to_s.empty?

    def self.plugin?(by) = by.to_s.start_with?(PLUGIN_PREFIX)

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
          batch: field.call(:batch).is_a?(String) && !field.call(:batch).empty? ? field.call(:batch) : nil,
          text: [REPLACE, CUT].include?(kind) ? field.call(:text).to_s : nil)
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

    # Whether one entry of +conversation+ holds a saved edit, of any kind,
    # applied or not: the page's edit forms and
    # refs ride only then (messages-edit P4b).
    def self.saved_in?(conversation)
      Array(conversation).any? do |entry|
        entry.is_a?(Hash) && (saved = entry[:edits]).is_a?(Hash) && !saved.empty?
      end
    end

    # Whether +entry+ holds a saved edit that hides or masks (ALWAYS_ON;
    # applied or not).
    def self.drop_on?(entry) = holds?(entry, ALWAYS_ON)

    # Whether +entry+ holds a saved edit that is sent under every strategy
    # (ALWAYS_SENT): the cheap check LLMContextView#messages makes under none.
    def self.always_sent_on?(entry) = holds?(entry, ALWAYS_SENT)

    def self.holds?(entry, kinds)
      saved = entry[:edits]
      saved.is_a?(Hash) && saved.each_value.any? do |hash|
        # both-keys: a nested hash, symbols when made and strings after a reload
        hash.is_a?(Hash) && kinds.include?((hash["kind"] || hash[:kind]).to_s.to_sym)
      end
    end
    private_class_method :holds?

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

    # The batch ids the edits of +conversation+ hold, those under a newer
    # edit too (its +was+, which a restore puts back).
    # @return [Set<String>]
    def self.batches(conversation)
      conversation.each_with_object(Set.new) do |entry, ids|
        on(entry).each_value do |edit|
          while edit
            ids << edit.batch if edit.batch
            edit = from_h(edit.id, edit.was)
          end
        end
      end
    end
  end
end
