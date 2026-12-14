# frozen_string_literal: true

require "securerandom"
require "time"
require_relative "llm_context_edit"

module Samagotchi
  # The one place edits are made (LLMContextBatch): the forget layer's
  # outputs and the working set's drop and undrop — the first two users
  # of what a request sends (LLMContextView, LLMContextApply).
  #
  # One call is one batch: its ops (a forget, a drop or a restore, on tool
  # results) share a short id — e.g. "b7k2" — saved as `batch` on each edit.
  # In P0 it knows forget, drop and restore on tool results only.
  #
  # The edits live in this class: created here from the ops' refs (a forget
  # staged, with its kept lines and offset; a drop applied, with the edit it
  # replaced), stored on their entries, or — for a restore — taken off and
  # their +was+ put back. Callers (LLMContextForget, WorkingSetSteer) decide
  # which outputs may be touched (their refusal words) and pass the passing
  # refs with what each holds. What a call did goes in one structured log
  # record per call (the caller writes it).
  #
  # Under dry_run the same result is built, stored nothing.
  module LLMContextBatch
    module_function

    # Short id, one per call (e.g. "b7k2": "b" + 4 hex chars).
    def new_id
      "b#{SecureRandom.hex(2)}"
    end

    # One op: a forget, a drop or a restore of tool results.
    # +refs+: the tool result ids (ToolIds, as strings); +keep+/+keep_offset+:
    # a forget's kept line ranges, by id ([[first, last], …] and the offset
    # that turns file lines into body lines); +was+: a drop's, the saved
    # Hash of the edit the output held before it, by id.
    Op = Data.define(:kind, :refs, :keep, :keep_offset, :was) do
      def initialize(keep: nil, keep_offset: nil, was: nil, **fields) = super
    end

    # What one call asks: its ops, one note (required for forget; a restore
    # needs none) and dry_run (answer without saving).
    Request = Data.define(:ops, :note, :dry_run) do
      def initialize(dry_run: false, **fields) = super
    end

    # One ref the call couldn't do, with its reason.
    Refused = Data.define(:id, :why)

    # What the call did: its batch id, the ids it saved (forget/drop) or took
    # back (restore), what it couldn't do, and the chars a drop freed and the
    # tail it makes the server read again (a drop's, weighed before the save).
    Result = Data.define(:batch_id, :stored, :restored, :refused, :freed_chars, :tail_chars) do
      def initialize(freed_chars: 0, tail_chars: 0, refused: [], restored: [], **fields) = super

      def stored? = !stored.empty?
      def restored? = !restored.empty?
    end

    # Runs +request+ on +conversation+, under +actor+ ("model", "user").
    # @param weigh [#call, nil] a callable returning [freed_chars, tail_chars]
    #   for a drop, called with the built [index, LLMContextEdit] pairs
    #   (LLMContextApply.weigh, the caller's — it needs the built pairs).
    # @return [Result]
    def call(conversation, request, actor:, now: Time.now.utc.iso8601(3), weigh: nil)
      raise ArgumentError, "ops needed" if request.ops.empty?
      require_note!(request)

      batch_id = new_id
      built = []
      removals = []
      refused = []

      request.ops.each do |op|
        raise ArgumentError, "refs empty for #{op.kind}" if op.refs.empty?

        case op.kind
        when :forget
          op.refs.each do |ref|
            entry = entry_for(conversation, ref)
            if entry.nil?
              refused << Refused.new(id: ref, why: "no output with that id in context")
              next
            end
            keep = op.keep ? Array(op.keep[ref]) : []
            keep_offset = keep.empty? ? 0 : (op.keep_offset || {})[ref].to_i
            edit = LLMContextEdit.new(id: ref, kind: :forget, note: request.note, by: actor,
                                      staged_at: now, applied_at: nil, keep: keep,
                                      keep_offset: keep_offset, batch: batch_id)
            built << [entry, edit]
          end
        when :drop
          op.refs.each do |ref|
            entry = entry_for(conversation, ref)
            if entry.nil?
              refused << Refused.new(id: ref, why: "no output with that id in context")
              next
            end
            edit = LLMContextEdit.new(id: ref, kind: LLMContextEdit::DROP, note: request.note, by: actor,
                                      staged_at: now, applied_at: now,
                                      was: op.was ? op.was[ref] : nil, batch: batch_id)
            built << [entry, edit]
          end
        when :restore
          op.refs.each do |ref|
            entry = entry_for(conversation, ref)
            if entry.nil?
              refused << Refused.new(id: ref, why: "no output with that id in context")
              next
            end
            edit = LLMContextEdit.on(conversation[entry])[ref]
            if edit.nil?
              refused << Refused.new(id: ref, why: "not forgotten or dropped")
              next
            end
            removals << [entry, ref, edit.was]
          end
        else
          raise ArgumentError, "unknown op #{op.kind.inspect}"
        end
      end

      freed_chars = 0
      tail_chars = 0
      freed_chars, tail_chars = weigh.call(built) if weigh && built.any?

      stored = []
      unless request.dry_run
        built.each do |index, edit|
          LLMContextEdit.store(conversation[index], edit)
          stored << edit.id
        end
        removals.each do |index, ref, was|
          entry = conversation[index]
          LLMContextEdit.remove(entry, ref)
          restored_edit = LLMContextEdit.from_h(ref, was) if was.is_a?(Hash)
          LLMContextEdit.store(entry, restored_edit) if restored_edit
        end
      else
        stored = built.map { |_index, edit| edit.id }
      end

      Result.new(batch_id: batch_id, stored: stored,
                 restored: removals.map { |_index, ref, _was| ref }, refused: refused,
                 freed_chars: freed_chars, tail_chars: tail_chars)
    end

    # A forget carries its note; a drop's note comes from whoever saves it.
    def require_note!(request)
      raise ArgumentError, "notes required for forget ops" if request.ops.any? do |op|
        op.kind == :forget && request.note.to_s.strip.empty?
      end
    end

    # +conversation+'s index for the tool_response entry naming +ref+.
    def entry_for(conversation, ref)
      conversation.each_with_index.each do |entry, index|
        next unless entry[:role].to_s == "tool_response"
        next unless Array(entry[:tool_ids]).include?(ref)

        return index
      end
      nil
    end

    private_class_method :entry_for
  end
end