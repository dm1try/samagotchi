# frozen_string_literal: true

require "securerandom"
require "time"
require_relative "llm_context_edit"
require_relative "llm_context_refs"
require_relative "llm_context_apply"
require_relative "log"

module Samagotchi
  # The one place edits are made (LLMContextBatch): the forget layer's
  # outputs and the working set's drop and undrop — the first two users
  # of what a request sends (LLMContextView, LLMContextApply).
  #
  # One call is one batch: its ops (a forget, a drop, a replace or a
  # restore) share a short id — e.g. "b7k2" — saved as `batch` on each edit.
  # An op names what it acts on by refs (LLMContextRefs): a tool result
  # ("t41"), a step ("step:t41": the usual edit on each of its results plus
  # one LLMContextEdit::SELF edit on its model entry; a forget's first step
  # keeps its call, so it gets no SELF edit), any other entry ("#57:3fa2":
  # one SELF edit); a restore also a whole batch ("b7k2").
  #
  # The edits live in this class: created here from the ops' refs (a forget
  # staged, with its kept lines and offset; a drop or a replace applied,
  # with the edit it replaced in +was+), stored on their entries, or — for
  # a restore — taken off and their +was+ put back. Callers
  # (LLMContextForget, WorkingSetSteer) decide which outputs may be touched
  # (their refusal words) and pass the passing refs with what each holds.
  # What a call did goes in one structured log record per call (the caller
  # writes it). A pure operation on a conversation: what it saves reaches a
  # session through its caller.
  #
  # Under dry_run the same result is built, stored nothing.
  module LLMContextBatch
    module_function

    # Short id, one per call (e.g. "b7k2": "b" + 4 hex chars).
    def new_id
      "b#{SecureRandom.hex(2)}"
    end

    # One op: a forget, a drop, a replace or a restore.
    # +refs+: what it acts on (LLMContextRefs: a tool result's id "t41", a
    # step "step:t41", any other entry "#57:3fa2"; a restore also a batch
    # id); +keep+/+keep_offset+: a forget's kept line ranges, by id
    # ([[first, last], …] and the offset that turns file lines into body
    # lines); +was+: a drop's, the saved Hash of the edit the output held
    # before it, by id (without one, what the target holds now: one edit per
    # target, the newer keeps the older); +text+: a replace's text.
    Op = Data.define(:kind, :refs, :keep, :keep_offset, :was, :text) do
      def initialize(keep: nil, keep_offset: nil, was: nil, text: nil, **fields) = super
    end

    KINDS = %i[forget drop replace restore].freeze
    # The kinds that need the call's note.
    NOTED = %i[forget replace].freeze

    # What one call asks: its ops, one note (required for forget and
    # replace; a restore needs none) and dry_run (answer without saving).
    Request = Data.define(:ops, :note, :dry_run) do
      def initialize(dry_run: false, **fields) = super
    end

    # One ref the call couldn't do, with its reason.
    Refused = Data.define(:id, :why)

    # What the call did: its batch id, the refs it saved (forget, drop,
    # replace) or took back (restore), what it couldn't do, and the chars
    # its edits free and the tail they make the server read again (weighed
    # before the save); +places+: the built edits as [entry index,
    # LLMContextEdit] pairs (a step's model entry's under SELF).
    Result = Data.define(:batch_id, :stored, :restored, :refused, :freed_chars, :tail_chars, :places) do
      def initialize(freed_chars: 0, tail_chars: 0, refused: [], restored: [], places: [], **fields) = super

      def stored? = !stored.empty?
      def restored? = !restored.empty?
    end

    # One call's state while its ops are read.
    Work = Struct.new(:conversation, :request, :actor, :now, :batch_id, :built, :removals, :refused, :stored,
                      keyword_init: true)
    private_constant :Work

    # Runs +request+ on +conversation+, under +actor+ ("model", "user",
    # "plugin:NAME", "chi").
    # @param weigh [#call, nil] a callable returning [freed_chars, tail_chars]
    #   for the built edits, called with the [index, LLMContextEdit] pairs
    #   (LLMContextApply.weigh, the caller's — it needs the built pairs).
    # @param emit [#call, nil] the running turn's stream: always-on edits
    #   saved in a turn (a drop or a replace: never staged) get their ✂ row
    #   (LLMContextNotice), as an applied batch does.
    # @return [Result]
    def call(conversation, request, actor:, now: Time.now.utc.iso8601(3), weigh: nil, emit: nil)
      raise ArgumentError, "ops needed" if request.ops.empty?

      require_note!(request)

      work = Work.new(conversation: conversation, request: request, actor: actor, now: now, batch_id: new_id,
                      built: [], removals: [], refused: [], stored: [])
      request.ops.each do |op|
        raise ArgumentError, "unknown op #{op.kind.inspect}" unless KINDS.include?(op.kind)
        raise ArgumentError, "refs empty for #{op.kind}" if op.refs.empty?

        op.kind == :restore ? restore_op(work, op) : edit_op(work, op)
      end

      freed_chars = 0
      tail_chars = 0
      freed_chars, tail_chars = weigh.call(work.built) if weigh && work.built.any?
      save(work) unless request.dry_run

      result = Result.new(batch_id: work.batch_id, stored: work.stored.uniq,
                          restored: work.removals.map(&:last).uniq, refused: work.refused,
                          freed_chars: freed_chars, tail_chars: tail_chars, places: work.built)
      emit_always_on(emit, conversation, result) if emit && !request.dry_run
      result
    end

    def save(work)
      work.built.each { |index, edit| LLMContextEdit.store(work.conversation[index], edit) }
      work.removals.each do |index, key, was, _ref|
        entry = work.conversation[index]
        LLMContextEdit.remove(entry, key)
        restored_edit = LLMContextEdit.from_h(key, was) if was.is_a?(Hash)
        LLMContextEdit.store(entry, restored_edit) if restored_edit
      end
    end

    # A forget, a drop or a replace: the edits it builds, per target.
    def edit_op(work, op)
      targets = op.refs.map { |ref| LLMContextRefs.resolve(work.conversation, ref) }
      # A forget's first step keeps its call (no SELF edit on its model
      # entry): the model still sees what was tried, and its stub carries
      # the note and how many of the steps are left out.
      first_step = op.kind == :forget ? targets.grep(LLMContextRefs::Step).min_by(&:model) : nil
      targets.each do |target|
        case target
        when LLMContextRefs::Refusal then refuse(work, target.ref, target.why)
        when LLMContextRefs::Batch then refuse(work, target.ref, LLMContextRefs::WORDS[:no_output])
        when LLMContextRefs::Output then add(work, target.ref, [[target.index, build(work, op, target.id, target.index)]])
        when LLMContextRefs::Entry
          add(work, target.ref, [[target.index, build(work, op, LLMContextEdit::SELF, target.index)]])
        when LLMContextRefs::Step
          next refuse(work, target.ref, LLMContextRefs::WORDS[:whole_step]) if op.kind == :replace

          pairs = target.results.map { |index, id| [index, build(work, op, id, index)] }
          pairs << [target.model, build(work, op, LLMContextEdit::SELF, target.model)] unless target.equal?(first_step)
          add(work, target.ref, pairs)
        end
      end
    end

    def add(work, ref, pairs)
      work.built.concat(pairs)
      work.stored << ref
    end

    def refuse(work, ref, why)
      work.refused << Refused.new(id: ref, why: why)
    end

    # The edit +op+ saves under +key+ on the entry at +index+: a forget
    # staged (with its kept lines and offset), a drop or a replace applied
    # (never staged), keeping what the target held before it (+was+).
    def build(work, op, key, index)
      fields = { id: key, note: work.request.note.to_s, by: work.actor, staged_at: work.now, batch: work.batch_id }
      if op.kind == :forget
        keep = op.keep ? Array(op.keep[key]) : []
        keep_offset = keep.empty? ? 0 : (op.keep_offset || {})[key].to_i
        return LLMContextEdit.new(kind: :forget, applied_at: nil, keep: keep, keep_offset: keep_offset, **fields)
      end

      held = work.conversation[index][:edits]
      was = op.was ? op.was[key] : (held[key] if held.is_a?(Hash))
      LLMContextEdit.new(kind: op.kind, applied_at: work.now, was: was, text: op.kind == :replace ? op.text.to_s : nil,
                         **fields)
    end

    # A restore: each target's edits taken off, their +was+ put back (a
    # step's every part, a batch's every edit). Restored as named: the ref.
    def restore_op(work, op)
      op.refs.each do |ref|
        target = LLMContextRefs.resolve(work.conversation, ref)
        next refuse(work, target.ref, target.why) if target.is_a?(LLMContextRefs::Refusal)

        held = restore_keys(work.conversation, target).filter_map do |index, key|
          edit = LLMContextEdit.on(work.conversation[index])[key]
          [index, key, edit.was, ref] if edit
        end
        next refuse(work, ref, "not forgotten or dropped") if held.empty?

        work.removals.concat(held)
      end
    end

    # The [index, key] pairs a restore of +target+ takes off. An output of
    # a step whose model entry holds a SELF edit of the same batch takes
    # that SELF edit off too (its was back): the step goes in the safe form
    # and a later edit of the output never makes it look left out whole.
    def restore_keys(conversation, target)
      case target
      when LLMContextRefs::Output then [[target.index, target.id], *step_self(conversation, target)]
      when LLMContextRefs::Step then [[target.model, LLMContextEdit::SELF], *target.results]
      when LLMContextRefs::Entry then [[target.index, LLMContextEdit::SELF]]
      when LLMContextRefs::Batch
        conversation.each_with_index.flat_map do |entry, index|
          LLMContextEdit.on(entry).values.select { |edit| edit.batch == target.ref }.map { |edit| [index, edit.id] }
        end
      end
    end

    # [[model index, SELF]] when +output+'s step's model entry holds a SELF
    # edit of the output's edit's batch, else none.
    def step_self(conversation, output)
      edit = LLMContextEdit.on(conversation[output.index])[output.id]
      return [] unless edit&.batch

      model = output.index - 1
      model -= 1 while model.positive? && conversation[model][:role].to_s == "tool_response"
      own = model >= 0 ? LLMContextEdit.on(conversation[model])[LLMContextEdit::SELF] : nil
      own && own.batch == edit.batch ? [[model, LLMContextEdit::SELF]] : []
    end

    # The ✂ row for the always-on edits a call saved (LLMContextNotice); a
    # row that can't be built never breaks the turn.
    def emit_always_on(emit, conversation, result)
      places = result.places.select { |_index, edit| LLMContextEdit::ALWAYS_ON.include?(edit.kind) }
      return if places.empty?

      outcome = LLMContextApply::Outcome.new(applied: places.map(&:last), staged: 0, freed_chars: result.freed_chars,
                                             tail_chars: result.tail_chars, why: nil, places: places)
      emit.call(LLMContextNotice.event(conversation, outcome, moment: :request))
    rescue StandardError => e
      Log.warn(:model, "llm_context_notice_failed", error: e.class.name, message: e.message)
    end

    # A forget and a replace carry the call's note; a drop's note comes
    # from whoever saves it.
    def require_note!(request)
      raise ArgumentError, "notes required for forget ops" if request.ops.any? do |op|
        NOTED.include?(op.kind) && request.note.to_s.strip.empty?
      end
    end

    private_class_method :save, :edit_op, :add, :refuse, :build, :restore_op, :restore_keys, :step_self, :emit_always_on
  end
end
