# frozen_string_literal: true

require "json"
require "time"
require_relative "llm_context_batch"
require_relative "messages_read"
require_relative "llm_context_edit"
require_relative "llm_context_refs"
require_relative "llm_context_apply"
require_relative "llm_context_notice"
require_relative "llm_context_stale"
require_relative "llm_context_view"
require_relative "working_set_steer"
require_relative "token_usage"
require_relative "log"
require_relative "session"

module Samagotchi
  # /edits (messages-edit P4a, design 6–8): the user's own way to see and
  # change what a session's conversation sends to the model.
  #
  # - `/edits` lists the edits in force (LLMContextBatch.list): the newest
  #   turn's edits, then one line per turn (at most TURNS_SHOWN), chi's
  #   stubs as one line, the ones waiting for the turn's end. `/edits turn N`
  #   lists one turn's.
  # - `/edits restore ID…` sends an edit again: a batch id ("b7k2"), or any
  #   ref of what it covers ("t41", "step:t41", "#57:3fa2"), restored whole
  #   (design 7: never a part of it); an edit saved before batches by its
  #   group (the view's key). chi's stale stubs have no restore.
  # - `/edits drop REF… [NOTE]` stops sending entries (the whole step for
  #   a step), with an optional note the stubs carry.
  # - `/edits apply JSON` runs a request of the edits route
  #   ({"ops": [{"op": "drop"|"replace"|"restore", "refs": […], "text":}],
  #   "note":}): chi web's and the Bridge's POST …/edits queue it so, its
  #   JSON kept out of every echo (QueuedCommand's private args).
  #
  # A change runs between turns (mid_turn :queue: one typed during a turn
  # waits for its end), as the user (by "user", always on: never staged),
  # on a copy of the session's messages that replaces them
  # (Engine#replace_messages: a hidden entry the recap covers discards
  # it), so the next turn's first request is the first with it. It asks
  # nothing first; its answer says what it frees and what the next turn
  # reads again (LLMContextBatch::Guard.cost_sentence), as /working-set drop
  # does. A change is the user's only: an agent's line (an agent: sender,
  # chi answer's marker) is refused (design 6: its way in is forget_outputs).
  class EditsCommand
    NAME = "/edits"
    ACTOR = "user"
    USAGE = "usage: #{NAME} [turn N | restore ID… | drop REF… [NOTE] | apply JSON] " \
            "(REF: t41 an output, step:t41 a step, #57:3fa2 any other entry; ID: an edit's id, b7k2)".freeze
    # The turns the list names one line each; older ones are counted.
    TURNS_SHOWN = 12
    # The ops a user's request may hold (a forget is the agent's).
    OPS = %w[drop replace restore].freeze
    # A word of a drop line that names an entry (the rest is its note).
    REF = /\A(?:t\d+|#{Regexp.escape(LLMContextRefs::STEP_PREFIX)}t\d+|#\d+:[0-9a-f]{4})\z/
    # A note longer than this is cut on the list's line (the stubs keep all of it).
    NOTE_SHOWN = 120

    # The words of what /edits answers that no older class says (the
    # refusals live on LLMContextBatch::Refused).
    WORDS = {
      none: "no edits in force · the model gets %<sent>s of %<whole>s tokens",
      head: "%<count>s in force · they free ~%<freed>s tokens · the model gets %<sent>s of %<whole>s",
      stubs: "chi stubbed %<count>s · ~%<freed>s",
      waiting: "waiting: %<count>s of the agent (applies when the running turn ends)",
      older: "… %<count>s older turn%<s>s with edits: #{NAME} turn N lists one",
      hint: "#{NAME} turn %<turn>s lists a turn · #{NAME} restore %<id>s sends an edit again\n" \
            "#{NAME} drop t57 stops sending an entry",
      no_turn: "turn %<turn>s: no edits in force",
      dropped: "dropped %<what>s (%<id>s)",
      edited: "edited %<what>s (%<id>s)",
      restored: "restored %<id>s: %<what>s %<verb>s sent again"
    }.freeze

    # What a request did, for the answer, the route's dry run and the log:
    # the batch's result, the refusals before it ([ref, why]), what the
    # restores take off (whether one was sent, where the first is) and the
    # tail a restore makes the server read again.
    Done = Data.define(:result, :refused, :restore_tail, :labels)

    # @param engine [Engine] #session, #working_set_strategy, #working_set_view, #clone_messages,
    #   #messages_read, #replace_messages, #cache_restart_price
    # @param save [#call] saves the session after a change
    def initialize(engine:, save:)
      @engine = engine
      @save = save
    end

    # @param args [String] what follows /edits
    # @param yours [Boolean] the line is the user's (Worker::CommandQueuePart#yours?): an agent's
    #   change is refused
    # @return [Array(String, Array<Symbol>, Symbol)] the reply, what changed (:messages), :ok or :error
    def run(args, yours: false)
      verb, rest = args.to_s.strip.split(/\s+/, 2)
      return [listing, [], :ok] if verb.nil?
      return turn_listing(rest) if verb == "turn"
      raise ArgumentError, USAGE unless %w[restore drop apply].include?(verb) && !rest.to_s.strip.empty?
      return [LLMContextBatch::Refused.text(:agent_line), [], :error] unless yours

      session = @engine.session or raise ArgumentError, Session::NONE_YET
      change(session, self.class.line_request(verb, rest))
    end

    # The list as /edits prints it (the session's conversation as the model
    # has it now: the running turn's view mid-turn, Engine#working_set_view).
    def listing(turn: nil)
      view = @engine.session && @engine.working_set_view
      return Session::NONE_YET unless view

      self.class.text(LLMContextBatch.list(view.conversation, strategy: view.strategy, cwd: view.cwd), turn: turn)
    end

    # The request a line names: restore, drop or apply JSON.
    # @return [LLMContextBatch::Request]
    # @raise [ArgumentError] the line's words that aren't one
    def self.line_request(verb, rest)
      case verb
      when "restore"
        op = LLMContextBatch::Op.new(kind: :restore, refs: WorkingSetSteer.words(rest))
        LLMContextBatch::Request.new(ops: [op], note: "")
      when "drop"
        words = WorkingSetSteer.words(rest)
        # A quoted word is the note's, never a ref: `/edits drop t9 "t41 was wrong"`, `/edits drop t9 "t41"`.
        refs = rest.to_s.scan(WorkingSetSteer::WORD).map(&:last).take_while { |bare| bare&.match?(REF) }
        raise ArgumentError, USAGE if refs.empty?

        note = words.drop(refs.size).join(" ")
        LLMContextBatch::Request.new(ops: [LLMContextBatch::Op.new(kind: :drop, refs: refs)], note: note)
      else
        hash = begin
          JSON.parse(rest)
        rescue JSON::ParserError
          raise ArgumentError, LLMContextBatch::Refused.text(:bad_request, why: "not JSON")
        end
        request(hash)
      end
    end

    # The edits route's body ({"ops": […], "note":, "dry_run":}) as a
    # Request: each op's "op" one of OPS, its "refs" (or one "ref") strings,
    # a replace's "text".
    # @return [LLMContextBatch::Request]
    # @raise [ArgumentError] its words (LLMContextBatch::Refused :bad_request)
    def self.request(hash)
      bad = ->(why) { raise ArgumentError, LLMContextBatch::Refused.text(:bad_request, why: why) }
      bad.call("a JSON object with ops") unless hash.is_a?(Hash) && hash["ops"].is_a?(Array) && !hash["ops"].empty?
      note = hash["note"]
      bad.call("note: a string") unless note.nil? || note.is_a?(String)
      ops = hash["ops"].map do |raw|
        bad.call("each op an object") unless raw.is_a?(Hash)
        kind = raw["op"].to_s
        bad.call("op: one of #{OPS.join(", ")}") unless OPS.include?(kind)
        refs = raw.key?("refs") ? raw["refs"] : [raw["ref"]].compact
        bad.call("refs: a list of strings") unless refs.is_a?(Array) && !refs.empty? && refs.all?(String)
        text = raw["text"]
        bad.call("a replace's text: a string") if kind == "replace" && !text.is_a?(String)
        LLMContextBatch::Op.new(kind: kind.to_sym, refs: refs, text: kind == "replace" ? text : nil)
      end
      bad.call("a note for a replace") if ops.any? { |op| op.kind == :replace } && note.to_s.strip.empty?
      LLMContextBatch::Request.new(ops: ops, note: note.to_s, dry_run: hash["dry_run"] == true)
    end

    # +request+ as one line's JSON for `/edits apply` (the route's change:
    # {"ops": [{"op", "refs", "text"}], "note"}).
    def self.wire(request)
      ops = request.ops.map do |op|
        { "op" => op.kind.to_s, "refs" => op.refs }.tap { |wire| wire["text"] = op.text if op.kind == :replace }
      end
      JSON.generate({ "ops" => ops, "note" => request.note.to_s })
    end

    # The route's dry-run answer for +done+ (#apply under dry_run): what
    # it would store and restore and what it refuses, the tokens it frees
    # and the tails, and the cost words (+price+: the model's, or nil).
    # @return [Hash]
    def self.dry_answer(done, price: nil)
      result = done.result
      refused = done.refused.map { |ref, why| { ref: ref, why: why } }
      refused += Array(result&.refused).map { |refusal| { ref: refusal.id, why: refusal.why } }
      answer = { dry_run: true, stored: result&.stored || [], restored: result&.restored || [], refused: refused,
                 freed_tokens: LLMContextBatch::List.tokens(result&.freed_chars),
                 tail_tokens: LLMContextBatch::List.tokens(result&.tail_chars),
                 restore_tail_tokens: LLMContextBatch::List.tokens(done.restore_tail) }
      return answer unless result

      cost = []
      if result.stored?
        answer[:what] = done.labels[:stored]
        cost << LLMContextBatch::Guard.cost_sentence(result.freed_chars, result.tail_chars, price: price, between_turns: true)
      end
      if result.restored?
        answer[:restores] = done.labels[:restored]
        cost << LLMContextBatch::Guard.cost_sentence(nil, done.restore_tail, price: price, between_turns: true)
      end
      answer.merge(cost: cost.join(" "))
    end

    # Runs +request+ on +conversation+ (a copy the caller owns) as the
    # user, under +strategy+: the user's rules first (a restore takes a
    # whole edit, never chi's stubs; a drop is refused on what is dropped
    # already), then LLMContextBatch. Under the request's dry_run nothing
    # is stored.
    # @return [Done]
    def self.apply(conversation, request, strategy:, now: Time.now.utc.iso8601(3))
      refused = []
      ops = request.ops.filter_map do |op|
        refs = case op.kind
               when :restore then restore_refs(conversation, op.refs, refused)
               when :drop then op.refs.reject { |ref| dropped?(conversation, ref, refused) }
               else op.refs
               end
        op.with(refs: refs) unless refs.empty?
      end
      layers = LLMContextView.new(strategy: strategy).layers
      return Done.new(result: nil, refused: refused, restore_tail: 0, labels: {}) if ops.empty?

      # A dry run is the same run on a copy (an edit replaces an entry's
      # edits Hash, never changes it: LLMContextEdit.store), so its tail
      # after a restore is read as the real one would be.
      trial = request.dry_run ? conversation.map(&:dup) : conversation
      weigh = ->(pairs) { LLMContextApply.weigh(conversation, layers: layers, edits: pairs) }
      result = LLMContextBatch.call(trial, request.with(ops: ops, dry_run: false), actor: ACTOR, now: now, weigh: weigh)
      tail = restore_tail(trial, result, layers)
      Done.new(result: result, refused: refused, restore_tail: tail, labels: labels(conversation, result))
    end

    # A restore's refs, each widened to its whole edit: the batch of what
    # it names, or (an edit saved before batches) every output of its
    # group. chi's stale stubs are refused (a newer copy is sent).
    def self.restore_refs(conversation, refs, refused)
      refs.flat_map do |ref|
        target = LLMContextRefs.resolve(conversation, ref)
        next [ref] if target.is_a?(LLMContextRefs::Batch) || target.is_a?(LLMContextRefs::Refusal)

        held = LLMContextBatch.restore_keys(conversation, target).filter_map do |index, key|
          LLMContextEdit.on(conversation[index])[key]
        end
        next [ref] if held.empty?

        if held.all? { |edit| edit.kind == :stale }
          refused << [ref, LLMContextBatch::Refused.text(:stale)]
          next []
        end
        held.reject { |edit| edit.kind == :stale }.flat_map { |edit| edit.batch ? [edit.batch] : group_ids(conversation, edit) }
      end.uniq
    end

    # The output ids of an edit saved before batches: every edit of its
    # group (LLMContextNotice.key).
    def self.group_ids(conversation, edit)
      key = LLMContextNotice.key(edit)
      conversation.flat_map do |entry|
        LLMContextEdit.on(entry).values.select { |held| held.batch.nil? && LLMContextNotice.key(held) == key }.map(&:id)
      end.reject { |id| id == LLMContextEdit::SELF }
    end

    # Whether +ref+ names what holds a drop already (refused so: a second
    # drop would hide the first in its was).
    def self.dropped?(conversation, ref, refused)
      target = LLMContextRefs.resolve(conversation, ref)
      return false if target.is_a?(LLMContextRefs::Batch) || target.is_a?(LLMContextRefs::Refusal)

      keys = LLMContextBatch.restore_keys(conversation, target)
      drop = keys.filter_map { |index, key| LLMContextEdit.on(conversation[index])[key] }
                 .find { |edit| edit.kind == LLMContextEdit::DROP }
      return false unless drop

      refused << [ref, WorkingSetSteer::Refused.text(:already_dropped)]
      true
    end

    # What the server reads again after a restore: the view's tail from the
    # first entry it took an edit off (0 for none).
    def self.restore_tail(conversation, result, layers)
      first = result.taken.map(&:first).min
      return 0 unless first

      LLMContextView.chars(LLMContextView.new(strategy: layers).messages(conversation)[first..])
    end

    # {stored: "1 answer", restored: "3 steps and 1 output"}: what the
    # result's edits cover, in the list's nouns.
    def self.labels(conversation, result)
      calls = LLMContextStale.paired_runs(conversation).to_h { |run| [run.ref.id, run.call] }
      covered = lambda do |places|
        items = LLMContextNotice.groups(conversation, places.reject { |_, edit| edit.nil? || edit.kind == :stale }, calls, Dir.pwd)
                                .flat_map { |group| group[:items] }
        counts = LLMContextBatch::List::NOUNS.to_h { |kind, noun| [noun, items.count { |item| item[:kind] == kind }] }
        LLMContextBatch::List.what(counts, joined: true)
      end
      { stored: covered.call(result.places), restored: covered.call(result.taken) }
    end

    # The list's text (+turn+: that turn's edits only).
    # @param list [LLMContextBatch::List::Result]
    def self.text(list, turn: nil)
      return turn_text(list, turn) if turn

      sent = tokens(list.sent)
      whole = tokens(list.whole)
      lines = []
      if list.edits.empty?
        lines << format(WORDS[:none], sent: sent, whole: whole)
      else
        lines << format(WORDS[:head], count: count(list.count, "edit"), freed: tokens(list.freed), sent: sent,
                                      whole: whole)
        newest, *older = list.turns
        lines << turn_line(newest)
        lines.concat(newest.edits.flat_map { |edit| edit_lines(edit) })
        shown = older.first(TURNS_SHOWN - 1)
        lines.concat(pairs(shown.map { |each| turn_line(each) }))
        left = older.size - shown.size
        lines << format(WORDS[:older], count: left, s: left == 1 ? "" : "s") if left.positive?
      end
      unless list.stubs.number.zero?
        lines << format(WORDS[:stubs], count: count(list.stubs.number, "outdated output"), freed: tokens(list.stubs.freed))
      end
      lines << format(WORDS[:waiting], count: count(list.waiting.size, "edit")) unless list.waiting.empty?
      example = list.turns.first&.edits&.first
      lines << format(WORDS[:hint], turn: list.turns[1]&.number || list.turns.first&.number || 1, id: example&.id || "b7k2")
      lines.join("\n")
    end

    def self.turn_text(list, number)
      turn = list.turns.find { |each| each.number == number }
      return format(WORDS[:no_turn], turn: number) unless turn

      [turn_line(turn), *turn.edits.flat_map { |edit| edit_lines(edit) }].join("\n")
    end

    # "turn 7 · 3 edits · ~17k"
    def self.turn_line(turn) = "turn #{turn.number} · #{count(turn.edits.size, "edit")} · ~#{tokens(turn.freed)}"

    # "  b7k2  the agent    3 steps, 1 output    ~14k" and its note under it.
    def self.edit_lines(edit)
      note = edit.note.strip
      note = "#{note[0, NOTE_SHOWN - 1]}…" if note.length > NOTE_SHOWN
      head = "  #{edit.id.ljust(5)}  #{edit.who.ljust(11)}  #{edit.what.ljust(18)}  ~#{tokens(edit.freed)}"
      note.empty? ? [head] : [head, "        \"#{note}\""]
    end

    # Turn lines two to a line, the left column padded.
    def self.pairs(lines)
      width = lines.each_slice(2).map { |pair| pair.first.length }.max.to_i
      lines.each_slice(2).map { |left, right| right ? "#{left.ljust(width)}     #{right}" : left }
    end

    def self.count(number, noun) = "#{number} #{noun}#{"s" unless number == 1}"

    def self.tokens(chars) = CacheConfirm.size_text(LLMContextBatch::List.tokens(chars))

    private_class_method :restore_refs, :group_ids, :dropped?, :restore_tail, :labels, :turn_text, :turn_line,
                         :edit_lines, :pairs, :count, :tokens

    private

    # `/edits turn N`.
    def turn_listing(rest)
      number = Integer(rest.to_s.strip, 10)
      [listing(turn: number), [], :ok]
    rescue ArgumentError
      raise ArgumentError, USAGE
    end

    # Runs +request+ on a copy of +session+'s messages, puts it in place
    # and saves when something changed; the answer names each thing done
    # and refused, then the cost.
    def change(session, request)
      read = @engine.messages_read(session)
      messages = @engine.clone_messages(read.list)
      done = self.class.apply(messages, request, strategy: @engine.working_set_strategy)
      result = done.result
      lines = done.refused.map { |ref, why| "#{verb_of(request)} #{WorkingSetSteer.quote(ref)}: #{why}" }
      lines.concat(Array(result&.refused).map { |refusal| "#{verb_of(request)} #{WorkingSetSteer.quote(refusal.id)}: #{refusal.why}" })
      changed = result && (result.stored? || result.restored?)
      return [lines.join("\n"), [], :error] unless changed

      begin
        @engine.replace_messages(messages, expected: read)
      rescue MessagesChanged => e
        return [e.message, [], :error]
      end
      @save.call(session)
      log(result, done)
      lines.unshift(*done_lines(request, result, done))
      [lines.join("\n"), [:messages], :ok]
    end

    def verb_of(request) = request.ops.map(&:kind).uniq.join("/")

    def done_lines(request, result, done)
      price = @engine.cache_restart_price
      lines = []
      if result.stored?
        kind = request.ops.find { |op| op.kind != :restore }.kind
        lines << format(WORDS[kind == :replace ? :edited : :dropped], what: done.labels[:stored], id: result.batch_id)
        lines << LLMContextBatch::Guard.cost_sentence(result.freed_chars, result.tail_chars, price: price, between_turns: true)
      end
      if result.restored?
        restored = done.labels[:restored]
        verb = restored.match?(/\A1 \w+\z/) ? "is" : "are"
        lines << format(WORDS[:restored], id: result.restored.join(", "), what: restored, verb: verb)
        lines << LLMContextBatch::Guard.cost_sentence(nil, done.restore_tail, price: price, between_turns: true)
      end
      lines
    end

    # One structured record per batch: llm_context_edit, and
    # llm_context_restore for what it took back.
    def log(result, done)
      fields = { via: "edits", by: ACTOR, batch: result.batch_id }
      if result.stored?
        Log.info(:model, "llm_context_edit", **fields, refs: result.stored.join(","), what: done.labels[:stored],
                                                       freed_tokens: LLMContextBatch::List.tokens(result.freed_chars),
                                                       tail_tokens: LLMContextBatch::List.tokens(result.tail_chars), sent: true)
      end
      return unless result.restored?

      Log.info(:model, "llm_context_restore", **fields, refs: result.restored.join(","), what: done.labels[:restored],
                                                        tail_tokens: LLMContextBatch::List.tokens(done.restore_tail))
    end
  end
end
