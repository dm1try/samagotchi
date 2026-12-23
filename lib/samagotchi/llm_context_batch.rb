# frozen_string_literal: true

require "securerandom"
require "time"
require_relative "llm_context_edit"
require_relative "llm_context_refs"
require_relative "llm_context_apply"
require_relative "llm_context_notice"
require_relative "log"
require_relative "cache_confirm"
require_relative "llm_context_view"
require_relative "shown_text"
require_relative "token_usage"
require_relative "tool_response"
require_relative "working_set_steer"
require_relative "guardrails/context"
require_relative "guardrails/targets"
require_relative "guardrails/verdict"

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

    # How many times a call draws an id before it gives up.
    ID_DRAWS = 100

    # Short id, one per call (e.g. "b7f2a": "b" + 4 hex chars), that no edit
    # of +conversation+ has: two edits with one id would list as one and be
    # restored together.
    def new_id(conversation)
      taken = LLMContextEdit.batches(conversation)
      ID_DRAWS.times do
        id = "b#{SecureRandom.hex(2)}"
        return id unless taken.include?(id)
      end
      raise "no free edit id in #{ID_DRAWS} draws (#{taken.size} taken)"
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
    # The words of the refusals and answers no older class says
    # (messages-edit design 6: one place). The ones that exist are reused
    # where they live: WorkingSetSteer::Refused (a drop or a pin of the
    # user's), LLMContextRefs::WORDS (a ref that no longer fits, the system
    # prompt, the whole step), LLMContextForget (the forget layer's own).
    class Refused
      WORDS = {
        # The agent names a message of the user's, a participant's or a
        # peer's, a note or a reminder (design 4).
        not_yours: "not yours: the user's messages and notes stay (forget your own outputs, steps and old answers)",
        # The newest answer of the conversation (design 4: never its last one).
        last_answer: "your last answer: it stays",
        # Copied from LLMContextForget's refusal and restore words.
        already: "already forgotten or stubbed",
        not_forgotten: "not forgotten",
        # A step whose read the protect_steps rule keeps (LLMContextStale.protected_ids).
        step_read: "it holds a read of a file you edited in your last %<steps>s; forget that output with keep " \
                   "(the lines you edit against) or forget the step later",
        # After a Deny of the wipe card (design 6), behind the deny text.
        nothing_forgotten: "Nothing was forgotten.",
        # A wipe where nobody can be asked (design 6: refused instead).
        wipe_not_here: "not done: it would stop sending more than half of what this turn sent at its first forget, " \
                       "and %<where>s; nothing was forgotten; forget less in one call",
        participant: "a participant's turn can't ask the owner",
        delegate: "a delegate's session has nobody to ask",
        one_turn: "a one-turn run has nobody to ask",
        # An agent's /edits change or POST …/edits (design 6: the user's
        # commands act for the user only; the agent's way in is its tool).
        agent_line: "/edits changes are the user's own (a web tab, a chi TUI, the user's script): " \
                    "an agent's line is not run; forget your own outputs, steps and old answers with forget_outputs",
        # A drop, a replace or a forget of a run the view can't cut out of
        # its batch's text (LLMContextView.stubbable?): refused, as it
        # would be saved and still sent (R2-F1).
        uncut: "chi can't cut this output out of its batch, so it would still be sent; " \
               "name its whole step instead",
        uncut_step: "chi can't cut this step's outputs out of their batch, so they would still be sent",
        # A restore of chi's stub of an outdated output (design 7).
        stale: "chi's stub of an outdated output: a newer copy is sent; nothing to restore",
        # The edits route's body (or /edits apply's JSON) that isn't one.
        bad_request: "not an edits request (%<why>s)",
        # A plugin's (messages-edit P5, ctx.conversation): its restore of an
        # edit it didn't make (design 7: its own batches only), its edit of
        # what holds another's replace, after a Deny of its card, and a card
        # where nobody can be asked (design 6: refused instead).
        not_own: "made by %<who>s: a plugin takes back its own edits only",
        edited_by: "edited by %<who>s",
        nothing_changed: "Nothing was changed.",
        plugin_not_here: "not done: it needs the user's OK, and %<where>s; nothing was changed"
      }.freeze

      # The words for +key+, formatted with +fields+.
      def self.text(key, **fields) = fields.empty? ? WORDS.fetch(key) : format(WORDS.fetch(key), **fields)
    end

    # What the call did: its batch id, the refs it saved (forget, drop,
    # replace) or took back (restore), what it couldn't do, and the chars
    # its edits free and the tail they make the server read again (weighed
    # before the save); +places+: the built edits as [entry index,
    # LLMContextEdit] pairs (a step's model entry's under SELF).
    # +taken+: the edits a restore takes off, as [entry index,
    # LLMContextEdit] pairs (whether one was sent, where the first is).
    Result = Data.define(:batch_id, :stored, :restored, :refused, :freed_chars, :tail_chars, :places, :taken) do
      def initialize(freed_chars: 0, tail_chars: 0, refused: [], restored: [], places: [], taken: [], **fields) = super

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

      work = Work.new(conversation: conversation, request: request, actor: actor, now: now, batch_id: new_id(conversation),
                      built: [], removals: [], refused: [], stored: [])
      request.ops.each do |op|
        raise ArgumentError, "unknown op #{op.kind.inspect}" unless KINDS.include?(op.kind)
        raise ArgumentError, "refs empty for #{op.kind}" if op.refs.empty?

        op.kind == :restore ? restore_op(work, op) : edit_op(work, op)
      end

      freed_chars = 0
      tail_chars = 0
      freed_chars, tail_chars = weigh.call(work.built) if weigh && work.built.any?
      # What a restore takes off, read before the save takes it.
      taken = work.removals.map { |index, key, *| [index, LLMContextEdit.on(conversation[index])[key]] }
      save(work) unless request.dry_run

      result = Result.new(batch_id: work.batch_id, stored: work.stored.uniq,
                          restored: work.removals.map(&:last).uniq, refused: work.refused,
                          freed_chars: freed_chars, tail_chars: tail_chars, places: work.built,
                          taken: taken)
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
        when LLMContextRefs::Output
          next refuse(work, target.ref, Refused.text(:uncut)) unless uncut(work.conversation, [target.index], [target.id]).empty?

          add(work, target.ref, [[target.index, build(work, op, target.id, target.index)]])
        when LLMContextRefs::Entry
          add(work, target.ref, [[target.index, build(work, op, LLMContextEdit::SELF, target.index)]])
        when LLMContextRefs::Step
          next refuse(work, target.ref, LLMContextRefs::WORDS[:whole_step]) if op.kind == :replace
          next refuse(work, target.ref, Refused.text(:uncut_step)) if uncut_step?(work, target, first_step)

          pairs = target.results.map { |index, id| [index, build(work, op, id, index)] }
          pairs << [target.model, build(work, op, LLMContextEdit::SELF, target.model)] unless target.equal?(first_step)
          add(work, target.ref, pairs)
        end
      end
    end

    # The indexes among +indexes+ of the tool results whose runs named by
    # +ids+ the view can't send as stubs (LLMContextView.stubbable?): an
    # edit there would be saved, listed and answered, and the whole output
    # still sent.
    def uncut(conversation, indexes, ids)
      indexes.uniq.reject { |index| LLMContextView.stubbable?(conversation, index, ids) }
    end

    # Whether +step+'s results would go through the view's per-run stubs,
    # not left out whole with their model entry (a forget's first step: it
    # keeps its call; a step whose result loaded tools: the safe form,
    # LLMContextView#results_sent?), and one of them can't be cut.
    def uncut_step?(work, step, first_step)
      conversation = work.conversation
      stubbed = step.equal?(first_step) || step.results.any? do |index, _id|
        loaded = conversation[index][ToolResponse::LOADED]
        loaded.is_a?(Array) && !loaded.empty?
      end
      stubbed && !uncut(conversation, step.results.map(&:first), step.results.map(&:last)).empty?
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

    # The [index, key] pairs a restore of +target+ takes off (public: the
    # Guard reads whose edits they are first). An output of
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
      event = notice_event(conversation, result, moment: :request)
      emit.call(event) if event
    rescue StandardError => e
      Log.warn(:model, "llm_context_notice_failed", error: e.class.name, message: e.message)
    end

    # The ✂ row (LLMContextNotice) of +result+'s always-on edits: the drops
    # and replaces it saved, and those a restore took off (as a "restore"
    # group: the forget_outputs row says the agent's own restores, which
    # take back forgets only). nil when it holds none.
    # @return [Hash, nil]
    def notice_event(conversation, result, moment:)
      always_on = ->(edit) { edit && LLMContextEdit::ALWAYS_ON.include?(edit.kind) }
      places = result.places.select { |_index, edit| always_on.call(edit) }
      places += result.taken.select { |_index, edit| always_on.call(edit) }
                      .map { |index, edit| [index, edit.with(kind: LLMContextNotice::RESTORE.to_sym)] }
      return nil if places.empty?

      outcome = LLMContextApply::Outcome.new(applied: places.map(&:last), staged: 0, freed_chars: result.freed_chars,
                                             tail_chars: result.tail_chars, why: nil, places: places)
      LLMContextNotice.event(conversation, outcome, moment: moment)
    end

    # The ✂ row of a batch saved on the stored messages, outside a turn's
    # stream (a plugin's command or after_turn edit or restore: Engine#announce_stored_edit):
    # #notice_event's, its line followed by the cost words with "the next
    # turn" (LLMContextBatch::Guard.cost_sentence, as ReviseDrop's row at a
    # turn's end); nil when it holds no always-on edit. +conversation+: the
    # list after the save.
    # @return [Hash, nil]
    def stored_notice(conversation, result, price: nil)
      event = notice_event(conversation, result, moment: :turn_end)
      return nil unless event

      # The line says what it frees: the sentence only the tail.
      cost = Guard.cost_sentence(nil, result.tail_chars, price: price, between_turns: true)
      event.merge(text: "#{event[:text]}. #{cost}")
    end

    # A forget and a replace carry the call's note; a drop's note comes
    # from whoever saves it.
    def require_note!(request)
      raise ArgumentError, "notes required for forget ops" if request.ops.any? do |op|
        NOTED.include?(op.kind) && request.note.to_s.strip.empty?
      end
    end

    private_class_method :new_id, :save, :edit_op, :uncut, :uncut_step?, :add, :refuse, :build, :restore_op, :step_self, :emit_always_on

    # Who may edit what (messages-edit design 4 and 6): one place asked on
    # every way in. P3 has the agent's way (forget_outputs): its refusals
    # (#refusal, #restore_refusal: words on LLMContextBatch::Refused, the
    # older ones reused where they live) and the big-wipe ask (#wipe).
    #
    # The ask: when the agent's edits in one turn would stop sending more
    # than half of what the turn sent at its first forget (.wipe?), the user gets the
    # approval card of rule llm-context-wipe (Allow once or Deny), asked
    # fresh each time as the agent's plugin_reload card is
    # (Plugin::AgentSwitch, GuardrailWiring#request_approval called
    # directly). Only the user answers it (Guardrails::Verdict::PROTECTED_RULES,
    # SystemOne::SelfProtect::NEVER_AUTO). Where nobody can be asked (a
    # participant's turn, a delegate's session, a one-turn run, no seat) the
    # wipe is refused instead. Trust model: a guard against an accident of
    # a trusted model, not a wall.
    #
    # A plugin's way (P5, ctx.conversation: LLMContextPlugin): its rules
    # (.plugin_refusal, .plugin_restore_refusal) and two asks (#plugin_ask):
    # the same wipe, and rule llm-context-edit, an edit of an entry that is
    # not the model's or a tool's (a message of the user's, a participant's
    # or a peer's, a note), each asked fresh, only the user answers.
    class Guard
      RULE = "llm-context-wipe"
      EDIT_RULE = "llm-context-edit"
      SOURCE = "chi"
      TOOL = "forget_outputs"
      # The call a plugin's card is about (no tool of that name: the card's
      # line names the plugin).
      PLUGIN_CALL = "conversation_edit"
      # The facts a wipe card says: what the batch names ("3 steps and 1
      # output"), the turns it reaches ("turns 1–6"), its note, the chars it
      # frees and the tail it makes the server read again.
      Wipe = Data.define(:what, :turns, :note, :freed_chars, :tail_chars)
      # A plugin's card: +who+ (the plugin's name), +between_turns+ (the
      # cost says "the next turn"), the rest as a Wipe's.
      PluginAsk = Data.define(:who, :what, :turns, :note, :freed_chars, :tail_chars, :between_turns)

      # Whether +stopped+ chars, of the +started+ the turn began with, is
      # more than half (a fixed bound, design 6: no setting).
      def self.wipe?(started:, stopped:) = started.to_i.positive? && stopped * 2 > started

      # Why the agent (+actor+ "model") may not forget +target+ (an
      # LLMContextRefs Entry or Step) of +conversation+, nil when it may: a
      # message that isn't its own, its newest answer, or an entry or step
      # that holds an edit already (a drop by its maker's words).
      # @return [String, nil]
      def self.refusal(conversation, target)
        case target
        when LLMContextRefs::Entry
          entry = conversation[target.index]
          return Refused.text(:not_yours) unless entry[:role].to_s == "model"
          return Refused.text(:last_answer) if target.index == newest_answer(conversation)

          held_refusal([LLMContextEdit.on(entry)[LLMContextEdit::SELF]])
        when LLMContextRefs::Step
          edits = [LLMContextEdit.on(conversation[target.model])[LLMContextEdit::SELF]]
          edits += target.results.map { |index, id| LLMContextEdit.on(conversation[index])[id] }
          held_refusal(edits)
        end
      end

      # Why the agent may not restore +target+ (a step, an entry or a
      # batch): only its own forgets come back; a drop names its maker.
      # @return [String, nil]
      def self.restore_refusal(conversation, target)
        edits = LLMContextBatch.restore_keys(conversation, target).filter_map do |index, key|
          LLMContextEdit.on(conversation[index])[key]
        end
        return Refused.text(:not_forgotten) if edits.empty?

        drop = edits.find { |edit| edit.kind == LLMContextEdit::DROP }
        return WorkingSetSteer::Refused.text(:dropped, by: drop.by) if drop
        return Refused.text(:not_forgotten) unless edits.all? { |edit| edit.kind == :forget && edit.by == "model" }

        nil
      end

      # The index of the conversation's newest answer (a model entry with
      # text and no calls), nil for none.
      def self.newest_answer(conversation)
        conversation.rindex do |entry|
          entry[:role].to_s == "model" && !LLMContextView.step?(entry) && !LLMContextRefs.text(entry).strip.empty?
        end
      end

      def self.held_refusal(edits)
        edits = edits.compact
        drop = edits.find { |edit| edit.kind == LLMContextEdit::DROP }
        return WorkingSetSteer::Refused.text(:dropped, by: drop.by) if drop

        edits.empty? ? nil : Refused.text(:already)
      end
      private_class_method :held_refusal

      # Whether a plugin (+actor+ "plugin:NAME") may edit +target+ (an
      # LLMContextRefs Output, Step or Entry) of +conversation+: nil when it
      # may, :ask for an entry that is not the model's (rule
      # llm-context-edit), else the refusal's words: what holds a drop or a
      # replace of someone else (their edits are theirs, design 4).
      # @return [nil, Symbol, String]
      def self.plugin_refusal(conversation, target, actor)
        keys = LLMContextBatch.restore_keys(conversation, target)
        held = keys.filter_map { |index, key| LLMContextEdit.on(conversation[index])[key] }
        other = held.find { |edit| LLMContextEdit::ALWAYS_ON.include?(edit.kind) && edit.by != actor }
        if other
          return WorkingSetSteer::Refused.text(:dropped, by: other.by) if other.kind == LLMContextEdit::DROP

          return Refused.text(:edited_by, who: other.who)
        end
        return nil unless target.is_a?(LLMContextRefs::Entry)

        conversation[target.index][:role].to_s == "model" ? nil : :ask
      end

      # Why a plugin (+actor+) may not restore +target+: only what it made
      # comes back (design 7); nil when it may.
      # @return [String, nil]
      def self.plugin_restore_refusal(conversation, target, actor)
        edits = LLMContextBatch.restore_keys(conversation, target).filter_map do |index, key|
          LLMContextEdit.on(conversation[index])[key]
        end
        return Refused.text(:not_forgotten) if edits.empty?

        other = edits.find { |edit| edit.by != actor }
        return nil unless other

        Refused.text(:not_own, who: other.kind == :stale ? "chi" : other.who)
      end

      # "Frees about 118k tokens. The next request reads what comes after
      # the first change again (about 74k tokens, ≈$0.37)." — the cost words
      # of an edit (design 6), the bracket CacheConfirm.parenthesis with the
      # tail's size; +between_turns+: "the next turn". +freed_chars+ nil
      # (a restore) or not above 0 leaves the first sentence out.
      def self.cost_sentence(freed_chars, tail_chars, price: nil, between_turns: false)
        tail = (tail_chars / TokenUsage::CHARS_PER_TOKEN).ceil
        paren = CacheConfirm.parenthesis(tail, price: price)
        reads = "The next #{between_turns ? "turn" : "request"} reads what comes after the first change again #{paren}."
        # A replace may send more than it held: it frees nothing to say.
        return reads if freed_chars.nil? || !freed_chars.positive?

        "Frees about #{CacheConfirm.size_text((freed_chars / TokenUsage::CHARS_PER_TOKEN).ceil)} tokens. #{reads}"
      end

      # "3 steps, 1 output and 1 answer" (+counts+: outputs:, steps:, answers:).
      def self.what(outputs: 0, steps: 0, answers: 0)
        parts = { "step" => steps, "output" => outputs, "answer" => answers }.filter_map do |noun, count|
          "#{count} #{noun}#{"s" unless count == 1}" if count.positive?
        end
        parts.size > 1 ? "#{parts[0..-2].join(", ")} and #{parts.last}" : parts.first.to_s
      end

      # @param approve [#call] (verdict, turn) → the settled verdict
      #   (GuardrailWiring#request_approval)
      # @param session [#call] → the Session (Session#delegate?)
      # @param interface [#call] → the Engine's interface (:non_interactive:
      #   a one-turn run, nobody to tap)
      # @param price [#call, nil] → the effective model's price (ModelPrice),
      #   for the card's bracket; nil: no price
      def initialize(approve:, session:, interface:, price: nil)
        @approve = approve
        @session = session
        @interface = interface
        @price = price
      end

      # Asks the user before a wipe. +turn+: the call's TurnContext.
      # @param wipe [Wipe]
      # @return [String, nil] nil when allowed; else what the tool answers
      def wipe(wipe, turn)
        where = not_here(turn)
        return Refused.text(:wipe_not_here, where: Refused.text(where)) if where

        approval = @approve.call(verdict(TOOL, RULE, "forget #{wipe.what} from #{wipe.turns}", reason(wipe)), turn)
        return nil if approval.allow?

        "#{approval.deny_text} #{Refused.text(:nothing_forgotten)}"
      end

      # Asks the user before a plugin's edit: +rule+ RULE (it would stop
      # sending more than half) or EDIT_RULE (an entry not the model's or a
      # tool's). +turn+: the running turn's TurnContext, nil between turns.
      # @param ask [PluginAsk]
      # @return [String, nil] nil when allowed; else the plugin's refusal
      def plugin_ask(rule, ask, turn)
        where = not_here(turn)
        return Refused.text(:plugin_not_here, where: Refused.text(where)) if where

        line = "#{ask.who}: #{rule == RULE ? "stop sending" : "change"} #{ask.what} from #{ask.turns}"
        approval = @approve.call(verdict(PLUGIN_CALL, rule, line, plugin_reason(rule, ask)), turn)
        return nil if approval.allow?

        "#{approval.deny_text} #{Refused.text(:nothing_changed)}"
      end

      private

      # Why nobody can be asked (a key of Refused::WORDS), nil when the
      # user can be.
      def not_here(turn)
        return :participant if turn.respond_to?(:participant?) && turn.participant?
        return :delegate if @session.call&.delegate?
        return :one_turn if @interface.call == :non_interactive

        nil
      end

      # Tool +tool+, rule +rule+, a fresh once-only ask (no stored approval,
      # no System 1); its targets carry the card's +line+, its +reason+ the
      # facts.
      def verdict(tool, rule, line, reason)
        verdict = Guardrails::Verdict.new(call: { name: tool, args: {} })
        verdict.ask!(reason, scopes: %w[once], rule: rule, source: SOURCE, decided_by: "core")
        verdict.fresh_ask = true
        cwd = @session.call&.working_directory
        verdict.context = Guardrails::Context.new(cwd: cwd || Dir.pwd)
        verdict.targets = Guardrails::Targets.new(tool: tool, command: line, paths: [], cwd: cwd,
                                                  repo_root: cwd && verdict.context.repo_root(cwd))
        verdict
      end

      # A plugin card's facts, its note escaped.
      def plugin_reason(rule, ask)
        cost = self.class.cost_sentence(ask.freed_chars, ask.tail_chars, price: @price&.call, between_turns: ask.between_turns)
        if rule == RULE
          "#{ask.who} wants to stop sending more than half of what the model is sent: #{ask.what} from #{ask.turns}. " \
            "Its note: \"#{ShownText.escape(ask.note)}\". #{cost}"
        else
          "#{ask.who} wants to change what the model is sent of messages that are not the model's: #{ask.what} " \
            "from #{ask.turns}. Its note: \"#{ShownText.escape(ask.note)}\". What was sent before stays sent. #{cost}"
        end
      end

      def reason(wipe)
        price = @price&.call
        "The agent wants to forget more than half of what this turn sent at its first forget: #{wipe.what} from " \
          "#{wipe.turns}. " \
          "Its note: \"#{ShownText.escape(wipe.note)}\". " \
          "#{self.class.cost_sentence(wipe.freed_chars, wipe.tail_chars, price: price)}"
      end
    end
  end
end

require_relative "llm_context_batch_list"
