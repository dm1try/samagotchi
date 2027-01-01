# frozen_string_literal: true

require "time"
require_relative "cache_confirm"
require_relative "llm_context_edit"
require_relative "llm_context_listing"
require_relative "llm_context_notice"
require_relative "llm_context_stale"
require_relative "llm_context_view"
require_relative "message_time"
require_relative "token_usage"

module Samagotchi
  module LLMContextBatch
    # The list of edits (messages-edit design 8, P4a): what /edits prints,
    # what the Bridge's and chi web's GET …/edits answer and what the page's
    # panel draws. A pure read of a conversation under a strategy: no Engine,
    # no save, so chi web builds it from a session file with no worker.
    #
    # - One edit is one call's batch with something in force (sent now:
    #   LLMContextView#sends?). An edit saved before batches had ids is
    #   grouped by the view's key (kind, note, by, staged_at), as the ✂ row
    #   groups it (LLMContextNotice.key); its +id+ is then its first
    #   output's, which /edits restore takes for the whole group.
    # - Each is listed under the turn it was made in: the last turn whose
    #   opening's time (MessageTime) is not after the edit's staged_at;
    #   without those times, the turn that holds its first part
    #   (LLMContextListing.turn_numbers). Its order number is its place
    #   among the edits in force, by applied_at, then staged_at, then the
    #   batch id (the view's own order).
    # - chi's stale stubs are one count (Stubs); the forgets that wait for
    #   the turn's end (staged) are +waiting+, never numbered.
    # - Sizes are chars, from one pass over the view: an entry's own size
    #   less what the view sends of it, split evenly between the edits in
    #   force on it. A restore's tail is what is sent from the edit's first
    #   entry on, plus what it frees.
    module List
      VERSION = 1
      # The worker's feature name for the edits routes (Bridge::EditsRoute):
      # here, so chi web reads it without loading the Bridge.
      FEATURE = "llm_context_edits"

      # One edit: +id+ (the batch, else its first output's id), +by+ (as
      # saved: "model", "user", "plugin:NAME", "chi"), +kind+ ("forget",
      # "drop", "replace", "cut"), +turn+ and +order+ (nil while waiting), +note+,
      # +items+ (LLMContextNotice's: outputs, steps, answers, messages),
      # +counts+ (by noun), +freed+ and +restore_tail+ in chars, +at+ (its
      # staged_at), +waiting+ (a staged forget), +indexes+ (the entries it
      # covers).
      Edit = Data.define(:id, :by, :kind, :turn, :order, :note, :items, :counts, :freed, :restore_tail, :at, :waiting,
                         :indexes) do
        # "3 steps, 1 output" (+joined+: "3 steps and 1 output").
        def what(joined: false) = List.what(counts, joined: joined)

        # Who made it, in the list's words: the agent, the user, a plugin by its name, chi.
        def who = List.who(by)

        # +price+ (the model's ModelPrice, or nil) adds +restore_cost+: what
        # reading the restore's tail again costs ("≈$0.39"; none without a
        # price or at 0).
        def to_h(price: nil)
          tail = List.tokens(restore_tail)
          { id: id, by: by, who: who, kind: kind, turn: turn, order: order, note: note, what: what, items: items,
            freed_tokens: List.tokens(freed), restore_tail_tokens: tail, at: at, waiting: waiting,
            restore_cost: CacheConfirm.money(tail, price) }.compact
        end
      end

      # One turn with edits: its number, its opening's time (nil when it
      # has none) and its edits, in order.
      Turn = Data.define(:number, :at, :edits) do
        def freed = edits.sum(&:freed)

        # {"the agent" => 2, "loop-guard" => 1}, in the order they first edited.
        def makers = edits.each_with_object(Hash.new(0)) { |edit, counts| counts[edit.who] += 1 }

        def to_h(price: nil)
          { turn: number, at: at, count: edits.size, freed_tokens: List.tokens(freed), makers: makers,
            edits: edits.map { |edit| edit.to_h(price: price) } }
        end
      end

      # chi's stubs of outdated outputs: how many, what they free.
      Stubs = Data.define(:number, :freed)

      # The whole list: +turns+ newest first, +waiting+ (staged forgets),
      # +stubs+, the strategy's layers, and what the view sends of the
      # conversation (+sent+) out of its whole size (+whole+), in chars.
      Result = Data.define(:turns, :waiting, :stubs, :layers, :sent, :whole) do
        def edits = turns.flat_map(&:edits)
        def count = edits.size
        def freed = edits.sum(&:freed)
        def empty? = edits.empty? && waiting.empty? && stubs.number.zero?

        # The edit +id+ names (a batch id, or an older edit's first output id), nil for none.
        def find(id) = (edits + waiting).find { |edit| edit.id == id.to_s }

        # The JSON the routes answer; +price+: the model's (the worker's
        # answer: Engine#cache_restart_price), for each edit's restore_cost.
        def to_h(price: nil)
          { v: VERSION, strategy: layers.empty? ? "none" : layers.join(","), count: count,
            freed_tokens: List.tokens(freed), sent_tokens: List.tokens(sent), whole_tokens: List.tokens(whole),
            turns: turns.map { |turn| turn.to_h(price: price) }, waiting: waiting.map(&:to_h),
            stubs: { count: stubs.number, freed_tokens: List.tokens(stubs.freed) } }
        end
      end

      # What one edit is made of while the list is built.
      Group = Struct.new(:key, :edits, :places, :freed, keyword_init: true)
      private_constant :Group

      NOUNS = [%w[step step], [nil, "output"], %w[answer answer], %w[message message]].freeze

      module_function

      # @param conversation [Array<Hash>] symbol keys at the top (a
      #   snapshot's entries symbolized, as the working set's route does)
      # @param strategy [Symbol, Array<Symbol>] the view's (the next turn's)
      # @param cwd [String] where the items' titles name paths from
      # @return [Result]
      def build(conversation, strategy:, cwd: Dir.pwd)
        view = LLMContextView.new(strategy: strategy)
        sent = view.messages(conversation)
        own = conversation.map { |entry| LLMContextView.chars([entry]) }
        sends = sent.map { |entry| LLMContextView.chars([entry]) }
        tails = suffix_sums(sends)
        groups, waiting, stubs = gather(conversation, view, own, sends)
        calls = LLMContextStale.paired_runs(conversation).to_h { |run| [run.ref.id, run.call] }
        numbers = LLMContextListing.turn_numbers(conversation)
        openings = openings(conversation, numbers)
        ordered = groups.sort_by { |group| order_key(group.edits.first) }
        edits = ordered.each_with_index.map do |group, at|
          edit(conversation, group, calls, cwd, tails, numbers, openings, order: at + 1)
        end
        waits = waiting.map { |group| edit(conversation, group, calls, cwd, tails, numbers, openings, order: nil) }
        turns = edits.group_by(&:turn).sort_by { |number, _| -number }.map do |number, made|
          Turn.new(number: number, at: openings[number]&.last, edits: made)
        end
        Result.new(turns: turns, waiting: waits, stubs: stubs, layers: view.layers, sent: sends.sum, whole: own.sum)
      end

      # The groups in force, the waiting ones and chi's stubs, with what
      # each frees (an entry's own size less what is sent of it, split
      # between the edits in force on it).
      def gather(conversation, view, own, sends)
        groups = {}
        waiting = {}
        stub_count = 0
        stub_freed = 0
        conversation.each_with_index do |entry, index|
          edits = LLMContextEdit.on(entry).values
          next if edits.empty?

          forced = edits.select { |edit| view.sends?(edit) }
          share = forced.empty? ? 0 : (own[index] - sends[index]).fdiv(forced.size)
          edits.each do |edit|
            if forced.include?(edit)
              if edit.kind == :stale
                stub_count += 1
                stub_freed += share
              else
                add(groups, edit, index, share)
              end
            elsif edit.kind == :forget && !edit.applied? && view.layers.include?(:forget)
              add(waiting, edit, index, 0)
            end
          end
        end
        [groups.values, waiting.values, Stubs.new(number: stub_count, freed: [stub_freed.round, 0].max)]
      end

      def add(groups, edit, index, share)
        key = LLMContextNotice.key(edit)
        group = groups[key] ||= Group.new(key: key, edits: [], places: [], freed: 0)
        group.edits << edit
        group.places << [index, edit]
        group.freed += share
      end

      def edit(conversation, group, calls, cwd, tails, numbers, openings, order:)
        first = group.edits.first
        indexes = group.places.map(&:first).uniq.sort
        items = LLMContextNotice.groups(conversation, group.places, calls, cwd).flat_map { |made| made[:items] }
        counts = NOUNS.to_h { |kind, noun| [noun, items.count { |item| item[:kind] == kind }] }
        freed = [group.freed.round, 0].max
        Edit.new(id: first.batch || group.places.map { |_, edit| edit.id }.find { |id| id != LLMContextEdit::SELF },
                 by: first.by.to_s, kind: first.kind.to_s, turn: turn_of(first, indexes.first, numbers, openings),
                 order: order, note: first.note.to_s, items: items, counts: counts, freed: freed,
                 restore_tail: tails[indexes.first].to_i + freed, at: first.staged_at, waiting: order.nil?,
                 indexes: indexes)
      end

      # The turn an edit was made in: the last opening not after its
      # staged_at (both read as Times: an opening's stamp is local, an
      # edit's UTC); with no times to compare, the turn of its first entry.
      def turn_of(edit, index, numbers, openings)
        made = time(edit.staged_at)
        timed = openings.select { |_, (_, at)| at }
        if made && !timed.empty?
          before = timed.select { |_, (_, at)| time(at) && time(at) <= made }.keys.max
          return before if before
        end
        numbers[index].to_i
      end

      # {turn number => [index, its time or nil]}, per opening.
      def openings(conversation, numbers)
        found = {}
        numbers.each_with_index do |number, index|
          next if number.zero? || found.key?(number)

          found[number] = [index, MessageTime.of(conversation[index])]
        end
        found
      end

      def time(text)
        text && Time.iso8601(text.to_s)
      rescue ArgumentError
        nil
      end

      def order_key(edit) = [edit.applied_at.to_s, edit.staged_at.to_s, edit.batch.to_s]

      def suffix_sums(sizes)
        total = 0
        sizes.reverse.map { |size| total += size }.reverse
      end

      # "3 steps, 1 output" (+joined+: "3 steps and 1 output").
      def what(counts, joined: false)
        parts = NOUNS.filter_map do |_, noun|
          count = counts[noun].to_i
          "#{count} #{noun}#{"s" unless count == 1}" if count.positive?
        end
        return parts.join(", ") unless joined && parts.size > 1

        "#{parts[0..-2].join(", ")} and #{parts.last}"
      end

      # The list's words for who made an edit: the agent (the model's
      # forgets; the stubs it reads say "the model"), else as the stubs name them.
      def who(by) = by.to_s == "model" ? "the agent" : LLMContextEdit.who(by)

      def tokens(chars) = (chars.to_i / TokenUsage::CHARS_PER_TOKEN).ceil

      private_class_method :gather, :add, :edit, :turn_of, :openings, :time, :order_key, :suffix_sums
    end

    module_function

    # The list of edits of +conversation+ under +strategy+ (List.build).
    # @return [List::Result]
    def list(conversation, strategy:, cwd: Dir.pwd) = List.build(conversation, strategy: strategy, cwd: cwd)
  end
end
