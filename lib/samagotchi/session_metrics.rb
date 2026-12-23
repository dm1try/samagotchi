# frozen_string_literal: true

require "json"
require "monitor"
require "time"
require "fileutils"
require "securerandom"
require_relative "analytics_file"
require_relative "client_id"
require_relative "atomic_file"
require_relative "llm_context_overflow"
require_relative "log"
require_relative "token_usage"
require_relative "model_price"
require_relative "session"
require_relative "session_metrics/totals"
require_relative "session_metrics/model_segment"
require_relative "session_metrics/cost"
require_relative "session_metrics/usage"
require_relative "session_metrics/side_totals"
require_relative "side_usage"
require_relative "speaker"
require_relative "turn_origin"
require_relative "version"

module Samagotchi
  # SessionMetrics is a persistent, error-isolated collector of per-session
  # analytics. It implements the same #call(event) sink contract as
  # SessionObserver subscribers, so Engine#run_turn feeds it (it forwards every
  # event to its SessionObserver): a --non-interactive one-shot and the
  # session workers.
  #
  # Each finished turn leaves a record (status, timings, model, prompt and
  # completion tokens, tool calls, iterations, retries, cuts); session totals are
  # sums over the records, kept as running counters as records are added, so
  # a worker that stops and wakes again (a new collector) keeps counting:
  # #session_id= loads the records already saved.
  # Prompt and completion counts come from every backend. Cached and reasoning
  # tokens, cost (OpenRouter's usage.cost) and the server's speeds (llama.cpp's
  # timings) are kept when the server reports them; a generation without a
  # server speed gets an estimated decode speed (see #close_generation).
  #
  # A snapshot is surfaced via Engine#session_state_snapshot (the Bridge's
  # /state, /snapshot, /stats and SSE frames) and persisted to a sibling
  # analytics.json next to the session file. The live snapshot carries the
  # totals and only the recent records (the newest finished turn's, plus any
  # not yet saved, at most LIVE_RECORDS_CAP turns), so it stays the same size
  # however long the session runs; analytics.json holds every record. The
  # event trail itself goes to the debug log (LogSubscriber).
  class SessionMetrics
    # The most turns (with their tool calls) a live snapshot carries: the
    # unsaved ones of a collector whose saves keep failing stay bounded.
    LIVE_RECORDS_CAP = 20
    # The most characters of a failed turn's error message its record keeps.
    FAILURE_MESSAGE_CHARS = 2000

    # A generation shorter than this gets no decode speed of its own: one
    # tiny generation would skew the session's average.
    SPEED_MIN_TOKENS = 8
    SPEED_MIN_MS = 100

    # The tools whose time is a wait on the user, not work (#usage).
    USER_WAIT_TOOLS = %w[ask_user_question].freeze
    private_constant :USER_WAIT_TOOLS

    # The session's token totals as a saved analytics.json has them (zeros
    # where an older file lacks a count), with how full the context was.
    # A generation's decode speed (tokens per second) and where it came
    # from: "server" (llama.cpp's timings) or "estimate".
    GenerationSpeed = Data.define(:decode_tps, :source)

    # What #finish_generation reports: the generation's speed (nil when it
    # had none), the session's tokens block and its per-model rows
    # (model_segments) as the snapshot has them.
    GenerationReport = Data.define(:speed, :tokens, :model_segments)

    # memory_index: the memory indexes the session's prompt held
    # ({ system: { tokens:, lines: }, project: … }, string keys as saved),
    # nil when an older file has none.
    # cost_estimate_sum: the estimated cost (hosts.<name>.models prices), 0
    # in an older file.
    # side: the side requests' block (SideTotals#to_h as saved, string
    # keys), nil when the session made none (or an older file).
    SavedSummary = Data.define(:ctx_pct, :prompt_sum, :completion_sum, :cached_sum, :reasoning_sum, :cost_sum,
                               :cost_estimate_sum, :memory_index, :side) do
      def initialize(memory_index: nil, cost_estimate_sum: 0, side: nil, **) = super

      # The turns' token totals (the side requests' are #side, apart).
      def tokens = to_h.except(:ctx_pct, :memory_index, :side)
    end

    # Per-turn transient state, reset on each turn_started.
    TurnState = Struct.new(
      :session_id,
      :iteration_count,
      :gen_started_at,
      :gen_latency_accum,
      :tool_calls,
      :tool_errors,
      # Per-generation completion-token tracking. A turn may contain several
      # generations (one per tool-call iteration); each generation's predicted_n
      # is cumulative within that generation and resets afterwards, so totals
      # must be summed per-generation (not taken as a global max).
      :gen_completion_max,
      :gen_had_server,
      # Buffered chars/4 estimate for the current generation; committed to the
      # turn total only if the generation ends with no server token data.
      :gen_estimate_sum,
      # This generation's prompt (the server's count; the largest seen, as it
      # comes cumulative per request) and whether it is still streaming.
      :gen_prompt_max,
      :gen_open,
      # The rest of this generation's server report: the largest cached and
      # reasoning counts (and cache writes), the last cost, and the server's speeds and decode
      # time (llama.cpp's timings); and when its first content, reasoning or
      # tool call chunk came (an estimated speed runs from there).
      :gen_cached_max,
      :gen_cache_write_max,
      :gen_reasoning_max,
      :gen_cost,
      # The generation's configured price (ModelPrice, from
      # :generation_started), what a generation without a reported cost
      # (or a reported 0) is estimated from.
      :gen_price,
      :gen_decode_tps,
      :gen_prefill_tps,
      :gen_decode_ms,
      :gen_first_chunk_at,
      # The turn's generations, folded as each one ends: the count, the last
      # one's prompt and completion, the sums, and which kinds of counts
      # (server / estimate) they came from; prompt_max is the largest
      # prompt (an LLM context edit can make a later one smaller).
      :generations,
      :prompt_last,
      # The last server-backed generation's cached reads (the cached twin of
      # prompt_last: an estimated generation has no count, so the turn's last
      # known one stands in, as prompt_last does).
      :cached_last,
      :prompt_max,
      :prompt_sum,
      :completion_last,
      :completion_sum,
      :token_sources,
      # Summed over the turn's generations: cached and reasoning tokens, the
      # cost (nil until one reports it), and the decode time and completion
      # tokens of the generations with a speed. The last speeds and where the
      # decode one came from (server / estimate).
      :cached_sum,
      :cache_write_sum,
      # What the server prefilled again of the previous request's prompt
      # (ReprefillMeter#tokens; an LLM context edit's cache break).
      :reprefill_sum,
      :reasoning_sum,
      :cost_sum,
      # The estimated cost of the generations priced from config (0 when none).
      :cost_estimate_sum,
      :decode_ms_sum,
      :decode_tokens_sum,
      :last_decode_tps,
      :last_prefill_tps,
      :tps_source,
      :retries,
      # Generations a plugin cut (stop_generation: loop-guard's thinking
      # watch), not a steer's cut; and ones that ended at the output cap
      # (finish_reason length). `retries` counts the network's only.
      :cuts,
      :capped,
      # Replayed thinking blocks a preserved-thinking recovery dropped
      # (:generation_completed's thinking_dropped, ChatLoop).
      :thinking_dropped,
      :model,
      # The model the turn ran on (asked host:model, :generation_started's
      # model_ref; the first generation's), and whether its open generation
      # is the first after a /model switch (its prefill is recorded).
      :model_ref,
      :gen_switch,
      :switch_prefill_tokens,
      :switch_prefill_cost_estimate,
      # A turn with no prompt of its own (:turn_started's +continue+): a
      # step-limit Continue, a reminder's or a wake's turn; its record
      # carries it.
      :continue,
      # The turn the user started by answering the step-limit question with
      # Continue (:turn_started's +resumed+): it resumed the run before it.
      :resumed,
      # Who wrote the turn when it wasn't the owner (:turn_started's
      # origin author, "p:<id>"); its record carries it, the owner's none.
      :author,
      # A turn no person sent (its origin's client isn't a human's,
      # ClientId.human?: a task's or a context's wake, a plugin's send);
      # its record carries it (a participant's page hides its prompt).
      :automatic,
      :id,
      :started_at,
      :started_monotonic,
      :tool_calls_by_id,
      # The record's thinking, llm_context and toolkit (#note_turn_settings).
      :settings,
      keyword_init: true
    )

    # How full the context was after the session's last counted turn, from
    # its saved analytics.json: a percentage, or nil when the file, the count
    # or the window is missing (the session lists read it per row).
    # @param session_dir [String]
    # @param budget_tokens [Integer, Proc, nil] the session's LLM context
    #   budget; a positive one smaller than the window is what the fill is
    #   counted against (the live meter counts the same way,
    #   ContextStatus#counted_against). nil or 0: the window. A callable is
    #   resolved only when there is a context to count, so a caller can build
    #   a registry lazily.
    # @return [Float, nil]
    def self.saved_context_pct(session_dir, budget_tokens: nil)
      saved_summary(session_dir, budget_tokens: budget_tokens)&.ctx_pct
    end

    # The context's fill and the token totals from the session's saved
    # analytics.json, read once; nil without a readable file.
    # @param session_dir [String]
    # @param budget_tokens [Integer, Proc, nil] see .saved_context_pct
    # @return [SavedSummary, nil]
    def self.saved_summary(session_dir, budget_tokens: nil)
      data = AnalyticsFile.read(session_dir)
      return nil unless data

      tokens = data["tokens"].is_a?(Hash) ? data["tokens"] : {}
      count = ->(key) { tokens[key].is_a?(Numeric) ? tokens[key] : 0 }
      SavedSummary.new(ctx_pct: saved_pct(data["context"], budget_tokens), prompt_sum: count.call("prompt_sum"),
                       completion_sum: count.call("completion_sum"), cached_sum: count.call("cached_sum"),
                       reasoning_sum: count.call("reasoning_sum"), cost_sum: count.call("cost_sum"),
                       cost_estimate_sum: count.call("cost_estimate_sum"),
                       memory_index: data["memory_index"].is_a?(Hash) ? data["memory_index"] : nil,
                       side: data["side"].is_a?(Hash) ? data["side"] : nil)
    rescue TypeError
      nil
    end

    def self.saved_pct(context, budget_tokens)
      return nil unless context.is_a?(Hash)

      used = context["used_tokens"]
      window = context["window_tokens"]
      return nil unless used.is_a?(Numeric) && window.is_a?(Numeric) && window.positive?

      used * 100.0 / counted_against(budget_tokens, window)
    end

    # What the saved fill counts against: the window, or the budget when one
    # is set and smaller (ContextStatus#counted_against, the live meter's
    # rule). The budget is resolved here, not by the caller, so a caller
    # that builds one lazily doesn't build it for a row with no context.
    def self.counted_against(budget_tokens, window_tokens)
      budget = budget_tokens.respond_to?(:call) ? budget_tokens.call : budget_tokens
      budget.is_a?(Numeric) && budget.positive? ? [budget, window_tokens].min : window_tokens
    end
    private_class_method :counted_against
    private_class_method :saved_pct

    # One turn's tool records from the session's saved analytics.json, in
    # call order (iteration, then call_index), string-keyed as saved: what a
    # join replays the turn's tool rows' durations from. Empty without a turn
    # id (an older session's prompt), the file, or records.
    # @param session_dir [String]
    # @param turn_id [String, nil]
    # @return [Array<Hash>]
    def self.saved_tool_records(session_dir, turn_id)
      return [] if turn_id.to_s.empty?

      records = AnalyticsFile.read(session_dir)&.dig("tool_records")
      Array(records).select { |r| r.is_a?(Hash) && r["turn_id"] == turn_id }
                    .sort_by { |r| [r["iteration"].to_i, r["call_index"].to_i] }
    rescue TypeError
      []
    end

    # One turn's saved record from the session's analytics.json, string-keyed
    # as saved: what a join replays the turn's failure (or cancel) line from.
    # nil without a turn id (an older session's prompt), the file, records,
    # or a record for the turn.
    # @param session_dir [String]
    # @param turn_id [String, nil]
    # @return [Hash, nil]
    def self.saved_turn_record(session_dir, turn_id)
      return nil if turn_id.to_s.empty?

      records = AnalyticsFile.read(session_dir)&.dig("turn_records")
      Array(records).find { |r| r.is_a?(Hash) && r["id"] == turn_id }
    rescue TypeError
      nil
    end

    # /stats' snapshot of a session no worker answers for (chi sessions
    # stats, chi web's /stats), from its saved analytics.json, with the
    # session's own settings (chi --set) as a live worker's snapshot has them.
    # @param session [Session] (its messages aren't read)
    # @param state_dir [String, nil] the sessions dir (nil: the default)
    # @return [Hash, nil] #saved_snapshot; nil without the file
    def self.saved_stats(session, state_dir: nil)
      dir = Session.session_dir(session.id, state_dir: state_dir || Session.default_state_dir)
      return nil unless File.file?(AnalyticsFile.path(dir))

      collector = new
      collector.state_dir = state_dir
      collector.session_id = session.id
      settings = session.settings.flat
      settings.empty? ? collector.saved_snapshot : collector.saved_snapshot.merge(settings: settings)
    end

    # "ctx 12%" for the session lists, "" when unknown.
    # @param pct [Float, nil]
    # @return [String]
    def self.context_label(pct)
      pct ? "ctx #{pct.round}%" : ""
    end

    def initialize(clock: nil, wall_clock: nil)
      @mutex = Monitor.new
      # Serializes #persist (snapshot and write), so two threads' saves land
      # in snapshot order. Taken before @mutex, never under it: the write's
      # IO doesn't hold up the events.
      @persist_mutex = Mutex.new
      # The error classes #persist has logged (under @persist_mutex).
      @persist_failures = Set.new
      @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @wall_clock = wall_clock || -> { Time.now }
      @session_id = nil
      @state_dir = nil
      @memory_index = nil
      @started_at = nil
      @last_activity_at = nil
      @turn = nil
      @turn_records = []
      @tool_records = []
      # How many turn records the last successful save (or the load) holds,
      # and how many were loaded (a woken collector's live records start empty).
      @persisted_turns = 0
      @loaded_turns = 0
      # The side requests' sums: not in reset_totals, which a load's recount
      # of the turn records calls (side requests have no records).
      @side = SideTotals.zero
      reset_totals
    end

    # /model: the window and prompt profile a turn reported were the old
    # model's; /stats resolves the new one's until its first turn reports.
    def forget_model_reports!
      @mutex.synchronize do
        @context_window_tokens = @context_window_source = nil
        @profile = @profile_source = nil
      end
    end

    # The model ref the last turn that named one ran on (a loaded session's
    # too), nil before any: Engine#session= compares it with the effective
    # model's.
    # @return [String, nil]
    def last_model_ref = @mutex.synchronize { @last_model_ref }

    # /model's new window (Engine#announce_switched_context!), until the
    # new model's first generation reports one: what the snapshot's context
    # (a page's ctx % on load) counts against.
    def note_context_window(tokens, source)
      @mutex.synchronize do
        @context_window_tokens = tokens
        @context_window_source = source
      end
    end

    # What the running turn runs with, for its record (and a checkpoint's):
    # Engine#generate's, once the turn's settings are frozen. A turn that
    # ends before has none of them. Nothing without a running turn.
    # @param thinking [Symbol] the turn's level (LLM::TurnSettings#thinking),
    #   which a host may be sent another effort for, or ignore
    # @param llm_context [Array<Symbol>, nil] the active layers; nil when the
    #   strategy couldn't be resolved (the record then has no llm_context)
    # @param toolkit [String] ToolkitBinding#applied_label
    def note_turn_settings(thinking:, llm_context:, toolkit:)
      layers = llm_context && (llm_context.empty? ? "none" : llm_context.join("|"))
      settings = { thinking: thinking.to_s, llm_context: layers, toolkit: toolkit }.compact
      @mutex.synchronize { @turn&.settings = settings }
    end

    # The memory indexes the session's prompt holds (SystemPrompt#memory_index:
    # { system: { tokens:, lines: }, project: … }), set by the Engine when
    # it builds the prompt it sends; the snapshot and analytics.json carry it.
    # @param block [Hash, nil]
    def memory_index=(block)
      @mutex.synchronize { @memory_index = block if block }
    end

    # The sessions dir analytics.json is read from and saved to (nil: the
    # XDG default). Set it before #session_id=.
    attr_writer :state_dir

    # Set the session id the collector is aggregating for. Safe to call multiple
    # times; the first non-empty id wins so later turns don't clobber it. The
    # first one loads the records a earlier process saved for it, once
    # (#snapshot, on hot paths, never reads the disk).
    # @param id [String, nil]
    # @return [void]
    def session_id=(id)
      return if id.nil? || id.to_s.empty?

      @mutex.synchronize do
        next if @session_id

        @session_id = id.to_s
        load_persisted
      end
    end

    # @return [String, nil] the session id #persist writes under
    def session_id = @mutex.synchronize { @session_id }

    # Count one side request (a recap, a plugin's ctx.ask_model) in the
    # side block, apart from the turns' totals. Safe from any thread.
    # @param usage [SideUsage]
    # @return [Hash] the side block now (SideTotals#to_h)
    # What a finished turn's record cost: reported and estimated dollars.
    def self.record_cost(record) = record[:cost].to_f + record[:cost_estimate].to_f

    # What +author+ ("p:<id>") has cost the session from its saved
    # analytics.json: their turns' records and the side requests they
    # caused. 0.0 without a file. chi web's cap check (a running turn's
    # spend is saved at its end).
    # @return [Float]
    def self.saved_spend(session_dir, author)
      saved_by_author(session_dir).dig(author, :cost) || 0.0
    end

    # Every participant's turns and cost from the saved analytics.json
    # (#saved_spend's reading): author => {turns:, cost:}; {} without a
    # file. The owner's turns (no author) aren't counted. The web's
    # participants panel.
    # @return [Hash{String => Hash}]
    def self.saved_by_author(session_dir)
      data = AnalyticsFile.read(session_dir) or return {}
      rows = Hash.new { |hash, author| hash[author] = { turns: 0, cost: 0.0 } }
      Array(data["turn_records"]).each do |record|
        next unless record.is_a?(Hash) && record["author"].is_a?(String)

        row = rows[record["author"]]
        row[:turns] += 1
        row[:cost] += record_cost(record.transform_keys(&:to_sym))
      end
      side = SideTotals.from_saved(data["side"])
      side.by_author.each_key { |author| rows[author][:cost] += side.spent_by(author) }
      rows.to_h
    rescue TypeError
      {}
    end

    # What +author+ has cost so far: their finished turns, their running
    # one's finished generations, and the side requests they caused.
    # @return [Float]
    def spend(author)
      @mutex.synchronize { spend_rows[author]&.dig(:cost) || 0.0 }
    end

    # Caller holds the mutex. author => {turns:, cost:, side_cost:}, the
    # running turn and the side requests in; {} for a session no
    # participant spent in.
    def spend_rows
      rows = @author_turns.transform_values(&:dup)
      if (turn = @turn) && turn.author
        row = rows[turn.author] ||= { turns: 0, cost: 0.0 }
        row[:cost] += turn.cost_sum.to_f + turn.cost_estimate_sum.to_f
      end
      @side.by_author.each_key do |author|
        side = @side.spent_by(author)
        row = rows[author] ||= { turns: 0, cost: 0.0 }
        row[:cost] += side
        row[:side_cost] = side
      end
      rows
    end

    def add_side(usage)
      @mutex.synchronize do
        @side = @side.add(usage)
        @side.to_h
      end
    end

    # The session's spend now (ctx.cost): its turns' sums with the running
    # turn's finished generations folded in, and its side requests.
    # Safe from any thread.
    # @return [Cost]
    def cost
      @mutex.synchronize { Cost.of(@totals.with_running(@turn), @side) }
    end

    # The session's work now (ctx.usage): turns, tool calls (by tool), steps
    # and active (work) time, earlier workers' loaded records and the
    # running turn included. Safe from any thread.
    # @return [Usage]
    def usage
      @mutex.synchronize do
        turn = @turn
        totals = @totals.with_running(turn)
        calls, by_tool = tool_call_counts(turn)
        tool_ms = @tool_tallies[:ms]
        # Finished calls only: a running call's approval wait isn't known
        # until it completes (waited_ms), so its time counts then.
        Usage.new(turns: turn_count(turn), tool_calls: calls, tool_calls_by_tool: by_tool, steps: totals.iterations,
                  active_ms: (totals.gen_ms + tool_ms.values.sum).round, tool_ms_by_tool: tool_ms.transform_values(&:round))
      end
    end

    # Event sink. Safe to call from any thread; errors are isolated by the
    # caller (SessionObserver / TerminalUI) but we still guard internally.
    # @param event [Hash]
    # @return [void]
    def call(event)
      return unless event.is_a?(Hash)

      type = event[:type]
      case type
      when :turn_started
        begin_turn(event)
      when :generation_chunk
        accumulate_tokens(event)
      when :tool_dispatch_started
        @mutex.synchronize { @turn&.iteration_count += 1 }
      when :tool_call_started
        record_tool_call_start(event)
      when :tool_call_completed
        record_tool_call_completed(event)
      when :generation_started
        @mutex.synchronize do
          if event[:context_window_tokens]
            @context_window_tokens = event[:context_window_tokens]
            @context_window_source = event[:context_window_source]
          end
          if event[:profile]
            @profile = event[:profile]
            @profile_source = event[:profile_source]
          end
          if @turn
            @turn.gen_started_at = monotonic_time
            @turn.generations += 1
            reset_generation_tokens
            @turn.gen_price = generation_price(event[:price])
            @turn.gen_open = true
            note_model_ref(event[:model_ref])
          end
        end
      when :generation_completed, :generation_cancelled
        record_served_model(event)
        count_cut(event)
        count_reprefill(event)
        record_generation_completed
      when :generation_retrying
        # The retry streams from the start: its counts replace the ones so far.
        @mutex.synchronize do
          if @turn
            # A too long request asked again, trimmed, is no network retry,
            # nor is a reply that was only a tool call (+shape+, ChatLoop).
            @turn.retries += 1 unless event[:reason] == LLMContextOverflow::REASON || event[:shape]
            reset_generation_tokens
          end
        end
      when :turn_completed
        end_turn(status: "completed")
      when :turn_canceled
        end_turn(status: "canceled", reason: event[:cancellation_reason], by: event[:cancelled_by])
      when :turn_failed
        end_turn(status: "failed", failure: failure_fields(event))
      end

      @mutex.synchronize { @last_activity_at = now.iso8601(3) }
    rescue StandardError
      nil
    end

    # The session totals are sums over the turn records (the ones loaded from
    # disk and this process's), with the running turn's calls, iterations and
    # finished generations counted at once, so /stats agrees mid-turn.
    # :turn_records / :tool_records are the recent ones only: the newest
    # finished turn's and any not yet saved (at most LIVE_RECORDS_CAP turns),
    # with the running turn's finished calls; the full history is the
    # session's analytics.json.
    # @return [Hash] the current summary snapshot
    def snapshot
      @mutex.synchronize { build_snapshot(:recent) }
    end

    # The snapshot of a session no worker runs, read from disk (`chi
    # sessions stats`): #snapshot's, but its records are the newest saved
    # turn's (and its tool calls), as a live worker's snapshot carries its
    # newest finished turn; #snapshot would list none, this collector having
    # finished no turn of its own.
    # @return [Hash]
    def saved_snapshot
      @mutex.synchronize { build_snapshot(:last) }
    end

    # Close the open generation now, ahead of its :generation_completed
    # (which then finds it closed), and report its speed with the session's
    # running token totals: what the event carries to the UIs.
    # @return [GenerationReport]
    def finish_generation
      @mutex.synchronize do
        speed = close_generation if @turn&.gen_open
        GenerationReport.new(speed: speed, tokens: @totals.with_running(@turn).tokens_block,
                             model_segments: ModelSegment.rows(segments_with_running(@turn)))
      end
    end

    # The served model a generation last reported and the name asked for
    # then, without building a snapshot (Engine#served_model).
    # @return [Hash] :served_model, :served_model_for
    def served_report
      @mutex.synchronize { { served_model: @served_model, served_model_for: @served_model_for } }
    end

    # Persist the summary snapshot, with every record, to a sibling
    # analytics.json in the session directory. Atomic write; failures are
    # swallowed (analytics must never break the running session), each
    # error class logged once (WARN turn analytics_persist_failed).
    # @param state_dir [String, nil]
    # @param running_turn [Boolean] also save the running turn's record so
    #   far (a worker's turn checkpoint): as the turn a worker killed now
    #   would leave, canceled with reason worker_stopped (TurnNote's), up to
    #   its completed_at. The next collector loads it with the others; the
    #   turn's own end writes over it. Only the file has it.
    # @return [Boolean] true on success
    def persist(state_dir: nil, running_turn: false)
      @persist_mutex.synchronize do
        persist_now(state_dir, running_turn)
      rescue StandardError => e
        note_persist_failure(e)
        false
      end
    rescue StandardError # a ThreadError from the mutex, a log that raised: still never raises
      false
    end

    private

    # Logs a #persist failure the first time its error class is seen (under
    # the persist mutex): side requests and checkpoints persist too, so a
    # lasting failure (a full disk, a read-only dir) would log on every one.
    def note_persist_failure(error)
      return if @persist_failures.include?(error.class)

      @persist_failures << error.class
      Log.warn(:turn, "analytics_persist_failed", error: error.class.name, msg: error.message.to_s[0, 300])
    end

    # #persist's work, under the persist mutex.
    def persist_now(state_dir, running_turn)
      sid, data, turn_count = @mutex.synchronize do
        data = build_snapshot(:all).merge(active_turn: nil, active_tools: [])
        if running_turn && @turn
          data[:turn_records] << running_turn_record
          data[:cancellations] += 1
        end
        [@session_id, data, @turn_records.size]
      end
      return false if sid.nil? || sid.to_s.empty?

      # Omitting state_dir lets Session.session_dir fall back to the default
      # (XDG) location; passing an explicit nil would override it and break
      # File.join.
      FileUtils.mkdir_p(dir = session_dir(sid, state_dir || @state_dir))
      AtomicFile.write(AnalyticsFile.path(dir), JSON.pretty_generate(data) + "\n")
      @mutex.synchronize { @persisted_turns = [@persisted_turns, turn_count].max }
      true
    end

    # Caller holds the mutex. +records+: :recent (the live snapshot) or :all
    # (analytics.json).
    def build_snapshot(records_mode)
      turn = @turn
      totals = @totals.with_running(turn)
      calls, by_tool = tool_call_counts(turn)
      {
        session_id: @session_id,
        turns: turn_count(turn),
        cancellations: totals.cancellations,
        tokens: totals.tokens_block,
        # The tokens, cost and speeds per model, in order (ModelSegment.rows:
        # none with one model); they add up to +tokens+.
        model_segments: ModelSegment.rows(segments_with_running(turn)),
        context: context_block(@turn_records),
        memory_index: @memory_index,
        profile: @profile,
        profile_source: @profile_source,
        served_model: @served_model,
        served_model_for: @served_model_for,
        tool_calls_total: calls,
        tool_calls_by_tool: by_tool,
        # The calls the model made under an alias's name (bash run as
        # execute), by its own spelling; only when there are any.
        **(@tool_tallies[:aliased].empty? ? {} : { tool_calls_aliased: @tool_tallies[:aliased].dup }),
        # The side requests (recap, ctx.ask_model), apart from +tokens+;
        # only when there were any.
        **(@side.empty? ? {} : { side: @side.to_h }),
        # What each participant's turns and side requests cost; only when
        # one spent any.
        **((spend = spend_rows).empty? ? {} : { spend_by_author: spend }),
        tool_errors: @tool_tallies[:errors],
        iterations_total: totals.iterations,
        gen_latency_ms: totals.gen_ms.round,
        retries: totals.retries,
        cuts: totals.cuts,
        capped: totals.capped,
        thinking_dropped: totals.thinking_dropped,
        started_at: @started_at,
        last_activity_at: @last_activity_at,
        # From the session's first start (an earlier process's too), to now.
        session_duration_ms: ms_since(@started_at),
        **records_view(records_mode),
        active_turn: active_turn_snapshot,
        active_tools: active_tool_snapshots
      }
    end

    # The finished turns and the running one. Caller holds the mutex.
    def turn_count(turn) = @turn_records.size + (turn ? 1 : 0)

    # Every tool call (loaded records, this process's, the running ones)
    # and the calls by tool, a copy. Caller holds the mutex.
    # @return [Array(Integer, Hash)]
    def tool_call_counts(turn)
      in_flight = turn ? turn.tool_calls_by_id.values : []
      [@tool_records.size + in_flight.size, tally_into(@tool_tallies[:by_tool].dup, in_flight)]
    end

    # The model segments with the running turn in: the last one's when it
    # runs on that model or names none yet, else a new one. Caller holds
    # the mutex.
    def segments_with_running(turn)
      return @segments unless turn

      last = @segments.last
      ref = turn.model_ref
      if last.nil? || (ref && last.model_ref != ref)
        return @segments + [ModelSegment.empty(ref, turn.started_at).with_running(turn)]
      end

      @segments[0...-1] + [last.with_running(turn)]
    end

    # The records a snapshot carries, copied. :all is every record; :recent
    # the newest turn this collector finished (live before its save lands)
    # and the unsaved ones (capped); :last the newest turn, loaded or not;
    # and the tool records of those turns and of the running one. Records
    # are appended in turn order, so both come from the tails. Caller holds
    # the mutex.
    def records_view(mode)
      return { turn_records: @turn_records.map(&:dup), tool_records: @tool_records.map(&:dup) } if mode == :all

      unsaved = @turn_records.size - @persisted_turns
      fresh = @turn_records.size > @loaded_turns ? 1 : 0
      count = mode == :last ? 1 : unsaved.clamp(fresh, LIVE_RECORDS_CAP)
      turns = @turn_records.last(count)
      ids = turns.to_set { |record| record[:id] }
      ids << @turn.id if @turn
      tools = @tool_records.reverse_each.take_while { |tool| ids.include?(tool[:turn_id]) }.reverse
      { turn_records: turns.map(&:dup), tool_records: tools.map(&:dup) }
    end

    def begin_turn(event)
      @mutex.synchronize do
        unless @session_id || event[:session_id].to_s.empty?
          @session_id = event[:session_id].to_s
          load_persisted
        end
        @started_at ||= now.iso8601(3)
        origin = TurnOrigin.from(event[:origin])
        @turn = TurnState.new(
          session_id: @session_id,
          iteration_count: 0,
          gen_started_at: nil,
          gen_latency_accum: 0,
          tool_calls: 0,
          tool_errors: 0,
          gen_completion_max: 0,
          gen_had_server: false,
          gen_estimate_sum: 0,
          gen_prompt_max: 0,
          gen_open: false,
          gen_cached_max: 0,
          gen_cache_write_max: 0,
          gen_reasoning_max: 0,
          generations: 0,
          prompt_last: nil,
          cached_last: nil,
          prompt_max: nil,
          prompt_sum: 0,
          completion_last: 0,
          completion_sum: 0,
          token_sources: [],
          cached_sum: 0,
          cache_write_sum: 0,
          reprefill_sum: 0,
          reasoning_sum: 0,
          cost_sum: nil,
          cost_estimate_sum: 0,
          decode_ms_sum: 0,
          decode_tokens_sum: 0,
          retries: 0,
          cuts: 0,
          capped: 0,
          thinking_dropped: 0,
          model: nil,
          model_ref: nil,
          gen_switch: false,
          continue: event[:continue] ? true : false,
          resumed: event[:resumed] ? true : false,
          author: origin&.participant_author,
          automatic: automatic_origin?(origin),
          id: event[:turn_id] || SecureRandom.uuid,
          started_at: now.iso8601(3),
          started_monotonic: monotonic_time,
          tool_calls_by_id: {}
        )
      end
    end

    # A canceled turn's record keeps why (+reason+: "user", "ctrl_c", ...)
    # and who stopped it (+by+: a hook's bundle), a failed one what its line
    # says (+failure+, #failure_fields), so a reloaded web history can show
    # the cancel or failure line the live one did.
    def end_turn(status: "completed", reason: nil, by: nil, failure: nil)
      @mutex.synchronize do
        if @turn
          # A turn that failed mid-stream never saw its generation end:
          # what it got to still counts.
          close_generation if @turn.gen_open
          # A call still running when the turn ends never completes: its
          # record says so, as the count already has it. A cancel stopped it
          # ("stopped", as ToolActivity names a call the Stop cut); a
          # failure left it "canceled".
          cut = status == "canceled" ? "stopped" : "canceled"
          @turn.tool_calls_by_id.each_value { |active| finish_tool_record(active, cut) }
          @turn.tool_calls_by_id.clear
          finished_at = now
          record = {
            id: @turn.id,
            status: status,
            started_at: @turn.started_at,
            completed_at: finished_at.iso8601(3),
            duration_ms: elapsed_ms(@turn.started_monotonic)
          }
          record[:cancellation_reason] = reason.to_s unless reason.nil? || reason.to_s.empty?
          record[:cancelled_by] = by.to_s unless by.nil? || by.to_s.empty?
          record[:failure] = failure if failure
          # Every record says, so the report can tell a file with no Continue
          # from one written before the mark.
          record[:continue] = @turn.continue
          record[:resumed] = @turn.resumed
          record[:author] = @turn.author if @turn.author
          record[:automatic] = true if @turn.automatic
          record.merge!(turn_token_fields(@turn))
          @turn_records << record
          count_turn(record)
        end
        @turn = nil
      end
    end

    # Whether a turn's +origin+ (a TurnOrigin) names a client that is no
    # person's: false without one (an in-process turn is the owner's).
    def automatic_origin?(origin)
      !origin&.client_id.nil? && !origin.human?
    end

    # The running turn's record so far, as end_turn would make it for a
    # turn a worker died in (#persist's running_turn). Its open generation
    # (none at an iteration boundary) and running tool calls are left out.
    # Caller holds the mutex.
    def running_turn_record
      {
        id: @turn.id, status: "canceled", started_at: @turn.started_at, completed_at: now.iso8601(3),
        duration_ms: elapsed_ms(@turn.started_monotonic), cancellation_reason: "worker_stopped",
        continue: @turn.continue, resumed: @turn.resumed, **{ author: @turn.author, automatic: @turn.automatic || nil }.compact
      }.merge(turn_token_fields(@turn))
    end

    # What turn_failed's line is made of (format.js failedTurnText): a
    # provider error's summary, else the message (capped: a server's error
    # page can be long) and class, and the steps that stayed (kept_steps).
    # Its error_kind (the event's code, TurnEndings#failed_event) rides
    # beside the words, so SessionStats classifies by it before any regex.
    def failure_fields(event)
      kind = event[:error_kind]&.to_s
      summary = event[:summary].to_s
      return { summary: summary, error_kind: kind, kept_steps: event[:kept_steps] }.compact unless summary.empty?

      message = event[:message].to_s
      message = "#{message[0, FAILURE_MESSAGE_CHARS - 1]}…" if message.length > FAILURE_MESSAGE_CHARS
      { message: message.empty? ? nil : message, error_class: event[:error_class]&.to_s, error_kind: kind,
        kept_steps: event[:kept_steps] }.compact
    end

    # The model the server says answered, and the name asked for then (a
    # /model switch makes it stale until the next generation reports).
    def record_served_model(event)
      return unless event[:served_model]

      @mutex.synchronize do
        @served_model = event[:served_model]
        @served_model_for = event[:requested_model]
        @turn.model = event[:served_model] if @turn
      end
    end

    # A generation's cut, output cap and dropped thinking blocks, into the turn.
    def count_cut(event)
      @mutex.synchronize do
        next unless @turn

        @turn.cuts += 1 if event[:stopped_by] && event[:stopped_by].to_s != "steer"
        @turn.capped += 1 if event[:finish_reason].to_s == "length"
        dropped = event[:thinking_dropped]
        @turn.thinking_dropped += dropped if dropped.is_a?(Integer) && dropped.positive?
      end
    end

    # A generation's re-prefilled tokens (its :generation_completed's), into the turn.
    def count_reprefill(event)
      tokens = event[:reprefill_tokens]
      return unless tokens.is_a?(Integer) && tokens >= TokenUsage::REPREFILL_MIN_TOKENS

      @mutex.synchronize { @turn.reprefill_sum += tokens if @turn }
    end

    def record_generation_completed
      @mutex.synchronize { close_generation if @turn&.gen_open }
    end

    # Finalize the open generation's tokens into the turn. Server counts are
    # cumulative per generation, so its max is its count. If the generation
    # reported no server tokens we commit the buffered chars/4 estimate
    # instead (there is no prompt count then). The two paths are mutually
    # exclusive per generation, so a final chunk carrying timings while
    # earlier chunks did not will not double count. Caller holds the mutex.
    # @return [GenerationSpeed, nil] the generation's speed, if it had one
    def close_generation
      turn = @turn
      turn.gen_open = false
      note_switch_prefill(turn)
      speed = nil
      if turn.gen_had_server
        completion = turn.gen_completion_max
        turn.prompt_last = turn.gen_prompt_max
        turn.cached_last = turn.gen_cached_max
        turn.prompt_max = [turn.prompt_max.to_i, turn.gen_prompt_max].max
        turn.prompt_sum += turn.gen_prompt_max
        turn.token_sources |= ["server"]
        speed = close_server_report(turn, completion)
      else
        completion = turn.gen_estimate_sum
        turn.token_sources |= ["estimate"] if completion.positive?
      end
      turn.completion_last = completion
      turn.completion_sum += completion
      started = turn.gen_started_at
      return speed unless started

      elapsed_ms = (monotonic_time - started) * 1000.0
      turn.gen_latency_accum += elapsed_ms if elapsed_ms > 0
      turn.gen_started_at = nil
      speed
    end

    # The turn's model, from its first generation that names one; that
    # generation is a switch's when the last turn that named a model ran on
    # another (a turn with none, stopped before it asked, never counts; nor
    # does a legacy session's first named one). Caller holds the mutex.
    def note_model_ref(ref)
      return if @turn.model_ref || ref.to_s.empty?

      @turn.model_ref = ref.to_s
      @turn.gen_switch = !@last_model_ref.nil? && @last_model_ref != @turn.model_ref
      @last_model_ref = @turn.model_ref
    end

    # The first generation after a switch prefilled the history on the new
    # model: its uncached prompt (the whole prompt less the cached reads;
    # llama.cpp's native tokens_evaluated is the whole prompt too), with its
    # cost estimated from the configured price, never a completion's. None
    # for a generation with estimated tokens only or a prefill too small to
    # be one (REPREFILL_MIN_TOKENS). Caller holds the mutex.
    def note_switch_prefill(turn)
      return unless turn.gen_switch

      turn.gen_switch = false
      return unless turn.gen_had_server

      tokens = [turn.gen_prompt_max - turn.gen_cached_max, 0].max
      return if tokens < TokenUsage::REPREFILL_MIN_TOKENS

      turn.switch_prefill_tokens = tokens
      return unless turn.gen_price

      turn.switch_prefill_cost_estimate = turn.gen_price.cost(prompt_tokens: turn.gen_prompt_max,
                                                              cached_tokens: turn.gen_cached_max,
                                                              cache_write_tokens: turn.gen_cache_write_max,
                                                              completion_tokens: 0)
    end

    # The generation's cached/reasoning counts, cost and decode speed, into
    # the turn. The speed is the server's (llama.cpp's predicted_per_second
    # over its predicted_ms) or, without one, an estimate: the completion
    # over the time from the first streamed chunk to now (that leaves out
    # queueing and the prefill). An estimated chars/4 generation never gets
    # here: it has no speed. Caller holds the mutex.
    def close_server_report(turn, completion)
      turn.cached_sum += turn.gen_cached_max
      turn.cache_write_sum += turn.gen_cache_write_max
      turn.reasoning_sum += turn.gen_reasoning_max
      turn.cost_sum = turn.cost_sum.to_f + turn.gen_cost if turn.gen_cost
      # A reported cost wins; a reported 0 with a price is taken as no report
      # (a gateway that doesn't bill per call); the 0 stays in cost.
      estimate = ModelPrice.estimate(turn.gen_price, reported_cost: turn.gen_cost, prompt_tokens: turn.gen_prompt_max,
                                                     cached_tokens: turn.gen_cached_max,
                                                     cache_write_tokens: turn.gen_cache_write_max, completion_tokens: completion)
      turn.cost_estimate_sum += estimate if estimate
      turn.last_prefill_tps = turn.gen_prefill_tps.round(1) if turn.gen_prefill_tps
      speed = generation_speed(turn, completion)
      return unless speed

      tps, decode_ms, source = speed
      turn.decode_ms_sum += decode_ms
      turn.decode_tokens_sum += completion
      turn.last_decode_tps = tps.round(1)
      turn.tps_source = source
      GenerationSpeed.new(decode_tps: turn.last_decode_tps, source: source)
    end

    # [tokens per second, decode ms, "server" | "estimate"], or nil for a
    # generation too short (or without a first chunk) to time.
    def generation_speed(turn, completion)
      if turn.gen_decode_tps && turn.gen_decode_ms
        decode_ms = turn.gen_decode_ms
        tps = turn.gen_decode_tps
        source = "server"
      elsif turn.gen_first_chunk_at
        decode_ms = (monotonic_time - turn.gen_first_chunk_at) * 1000.0
        tps = decode_ms.positive? ? completion * 1000.0 / decode_ms : 0
        source = "estimate"
      end
      return nil unless decode_ms && completion >= SPEED_MIN_TOKENS && decode_ms >= SPEED_MIN_MS

      [tps, decode_ms, source]
    end

    # The open generation's counts start over (a new generation, or a retry
    # that streams from the start). Its price stays: generation_started sets
    # it, and a retry sends none. Caller holds the mutex.
    def reset_generation_tokens
      @turn.gen_completion_max = 0
      @turn.gen_prompt_max = 0
      @turn.gen_had_server = false
      @turn.gen_estimate_sum = 0
      @turn.gen_cached_max = 0
      @turn.gen_cache_write_max = 0
      @turn.gen_reasoning_max = 0
      @turn.gen_cost = nil
      @turn.gen_decode_tps = @turn.gen_prefill_tps = @turn.gen_decode_ms = nil
      @turn.gen_first_chunk_at = nil
    end

    # The turn record's chi version, settings (#note_turn_settings), model
    # and token fields. The context used at the end
    # is the last prompt plus the last answer (an estimated last generation
    # has no prompt count, so the turn's last known prompt stands in).
    def turn_token_fields(turn)
      sources = turn.token_sources
      {
        chi_version: VERSION,
        **turn.settings.to_h,
        model: turn.model,
        model_ref: turn.model_ref,
        generations: turn.generations,
        prompt_tokens: turn.prompt_last,
        cached_tokens_last: turn.cached_last,
        prompt_tokens_max: turn.prompt_max,
        prompt_tokens_sum: turn.prompt_sum,
        completion_tokens: turn.completion_sum,
        context_used_tokens: turn.prompt_last && (turn.prompt_last + turn.completion_last),
        token_source: sources.size > 1 ? "mixed" : sources.first,
        gen_ms: turn.gen_latency_accum.round,
        tool_calls: turn.tool_calls,
        tool_errors: turn.tool_errors,
        iterations: turn.iteration_count,
        retries: turn.retries,
        cuts: turn.cuts,
        capped: turn.capped
      }.merge(turn_usage_fields(turn))
    end

    # The rest of the server's report: cached and reasoning tokens, the cost,
    # and the speeds (decode_tps is the turn's last generation's, decode_ms
    # and decode_tokens what the session's average is weighted by).
    def turn_usage_fields(turn)
      fields = {
        cached_tokens_sum: turn.cached_sum,
        reasoning_tokens: turn.reasoning_sum,
        decode_ms: turn.decode_ms_sum.round,
        decode_tokens: turn.decode_tokens_sum,
        decode_tps: turn.last_decode_tps,
        prefill_tps: turn.last_prefill_tps,
        tps_source: turn.tps_source
      }
      fields[:cache_write_tokens_sum] = turn.cache_write_sum if turn.cache_write_sum.positive?
      fields[:reprefill_tokens_sum] = turn.reprefill_sum if turn.reprefill_sum.positive?
      fields[:thinking_dropped] = turn.thinking_dropped if turn.thinking_dropped.positive?
      fields.merge!(cost: turn.cost_sum, cost_source: "reported") if turn.cost_sum
      fields[:cost_estimate] = turn.cost_estimate_sum if turn.cost_estimate_sum.positive?
      fields[:switch_prefill_tokens] = turn.switch_prefill_tokens if turn.switch_prefill_tokens
      fields[:switch_prefill_cost_estimate] = turn.switch_prefill_cost_estimate if turn.switch_prefill_cost_estimate
      fields
    end

    def record_tool_call_start(event)
      @mutex.synchronize do
        return unless @turn

        @turn.tool_calls += 1
        tool = event[:tool].to_s
        iteration = event[:iteration].to_i
        call_index = event[:call_index].to_i
        key = tool_key(iteration, call_index)
        @turn.tool_calls_by_id[key] = {
          id: "#{@turn.id}:#{key}",
          turn_id: @turn.id,
          iteration: iteration,
          call_index: call_index,
          tool: tool,
          started_at: now.iso8601(3),
          started_monotonic: monotonic_time
        }
      end
    end

    def record_tool_call_completed(event)
      @mutex.synchronize do
        return unless @turn

        status = event.dig(:activity, :status).to_s
        status = event[:status].to_s if status.empty?
        @turn.tool_errors += 1 if status == "error"
        key = tool_key(event[:iteration].to_i, event[:call_index].to_i)
        active = @turn.tool_calls_by_id.delete(key)
        return unless active

        called_as = event.dig(:activity, :called_as)
        active[:called_as] = called_as.to_s if called_as
        # Reached through call_tool: the reloaded row says so (not an alias).
        via = event.dig(:activity, :via)
        active[:via] = via.to_s if via
        # A grep that found nothing (ok): the reloaded web row says "no match".
        active[:no_match] = true if event.dig(:activity, :no_match)
        # Allowed once by System 1 instead of the user: the reloaded web row
        # says so and can flag the judgment it came from.
        guardrail = event.dig(:activity, :guardrail)
        if guardrail.is_a?(Hash) && guardrail[:decided_by] == "system one"
          active[:guardrail] = { rule: guardrail[:rule], p: guardrail[:p], judgment_id: guardrail[:judgment_id] }.compact
        end
        finish_tool_record(active, status.empty? ? "ok" : status, waited_ms: event[:waited_ms].to_i,
                                                                  duration_ms: event[:duration_ms])
      end
    end

    # Caller holds the mutex. +duration_ms+: the event's (ToolRunner's,
    # the figure every UI shows live); without one (a test kernel's
    # events), timed here.
    def finish_tool_record(active, status, waited_ms: 0, duration_ms: nil)
      record = active.slice(
        :id, :turn_id, :iteration, :call_index, :tool, :called_as, :via, :no_match, :guardrail, :started_at
      ).merge(
        status: status,
        completed_at: now.iso8601(3),
        # Less a guardrail approval wait (ToolRunner's waited_ms).
        duration_ms: duration_ms.is_a?(Integer) ? duration_ms : [elapsed_ms(active[:started_monotonic]) - waited_ms, 0].max
      )
      @tool_records << record
      count_tool(record)
    end

    # Accumulate token counts from a streamed generation_chunk payload.
    # Server-first: prefer real timings/usage. Prompt and completion tokens
    # are tracked as a per-generation MAX (the server's counts are cumulative
    # per request) and folded into the turn when the generation ends. When a generation reports
    # no server tokens at all we fall back to the chars/4 estimate summed across
    # its chunks (mutually exclusive with server counting to avoid double
    # counting a final chunk that carries timings while earlier chunks do not).
    def accumulate_tokens(event)
      payload = event[:payload]
      payload = {} unless payload.is_a?(Hash)

      @mutex.synchronize { note_first_chunk(event) }
      usage = TokenUsage.from_payload(payload)
      if usage
        @mutex.synchronize { note_server_usage(usage) if @turn }
      else
        @mutex.synchronize do
          chars = event_content_chars(payload, event)
          return unless chars && chars.positive?
          return if @turn && @turn.gen_had_server

          @turn.gen_estimate_sum += TokenUsage.estimate(payload_content(payload, event)) if @turn
        end
      end
    end

    # Caller holds the mutex.
    def note_server_usage(usage)
      turn = @turn
      turn.gen_prompt_max = [turn.gen_prompt_max, usage.prompt_tokens.to_i].max
      turn.gen_completion_max = [turn.gen_completion_max, usage.completion_tokens.to_i].max
      turn.gen_cached_max = [turn.gen_cached_max, usage.cached_tokens.to_i].max
      turn.gen_cache_write_max = [turn.gen_cache_write_max, usage.cache_write_tokens.to_i].max
      turn.gen_reasoning_max = [turn.gen_reasoning_max, usage.reasoning_tokens.to_i].max
      turn.gen_cost = usage.cost if usage.cost
      if usage.predicted_per_second && usage.predicted_ms
        turn.gen_decode_tps = usage.predicted_per_second
        turn.gen_decode_ms = usage.predicted_ms
      end
      turn.gen_prefill_tps = usage.prompt_per_second if usage.prompt_per_second
      turn.gen_had_server = true
    end

    # The first chunk with content, reasoning or a tool call (the loop marks
    # its event tool_call: true, whatever the wire) starts the generation's
    # decode clock (an estimated speed runs from it). Caller holds the mutex.
    def note_first_chunk(event)
      return unless @turn && @turn.gen_open && @turn.gen_first_chunk_at.nil?
      return unless !event[:content].to_s.empty? || event[:tool_call]

      @turn.gen_first_chunk_at = monotonic_time
    end

    def event_content_chars(payload, event)
      len = payload_content(payload, event).length
      len.positive? ? len : nil
    end

    def payload_content(payload, event = nil)
      content = payload["content"]
      return content if content.is_a?(String)

      event_content = event && event[:content]
      event_content.is_a?(String) ? event_content : ""
    end

    # The :generation_started event's price (ModelPrice#to_h), nil for none.
    def generation_price(hash)
      hash.is_a?(Hash) ? ModelPrice.new(**hash.transform_keys(&:to_sym)) : nil
    rescue ArgumentError
      nil
    end

    def monotonic_time
      @clock.call
    end

    def now
      @wall_clock.call
    end

    def elapsed_ms(started)
      return 0 unless started

      [((monotonic_time - started) * 1000.0).round, 0].max
    end

    # Wall-clock ms from an ISO 8601 stamp to now (0 without one).
    def ms_since(timestamp)
      return 0 unless timestamp

      [((now - Time.iso8601(timestamp.to_s)) * 1000.0).round, 0].max
    rescue ArgumentError
      0
    end

    def tool_key(iteration, call_index)
      "#{iteration}:#{call_index}"
    end

    def active_turn_snapshot
      return nil unless @turn

      {
        id: @turn.id,
        started_at: @turn.started_at,
        duration_ms: elapsed_ms(@turn.started_monotonic)
      }
    end

    def active_tool_snapshots
      return [] unless @turn

      @turn.tool_calls_by_id.values.map do |tool|
        tool.slice(:id, :turn_id, :iteration, :call_index, :tool, :started_at).merge(
          duration_ms: elapsed_ms(tool[:started_monotonic])
        )
      end
    end

    def session_dir(sid, state_dir)
      # Omitting state_dir lets Session.session_dir fall back to the default
      # (XDG) location; passing an explicit nil would override it.
      state_dir ? Session.session_dir(sid, state_dir: state_dir) : Session.session_dir(sid)
    end

    # The records an earlier process saved for this session (a missing or
    # broken file, or an older shape: nothing, or zeros where keys are
    # missing). Caller holds the mutex.
    def load_persisted
      prior = AnalyticsFile.read(session_dir(@session_id, @state_dir))
      return unless prior

      loaded_turns = loaded_records(prior["turn_records"])
      @turn_records = loaded_turns + @turn_records
      @tool_records = loaded_records(prior["tool_records"]) + @tool_records
      @persisted_turns = @loaded_turns = loaded_turns.size
      # Once per collector: recount in record order (the tally's key order
      # stays first-seen).
      reset_totals
      @turn_records.each { |record| count_turn(record) }
      @tool_records.each { |record| count_tool(record) }
      @last_model_ref = @turn.model_ref if @turn&.model_ref
      @started_at = earliest_timestamp(prior["started_at"], @started_at)
      @last_activity_at ||= prior["last_activity_at"]
      # The served model last reported, with the name asked for then (the
      # Engine shows it only while that name is still the one asked for).
      if @served_model.nil? && prior["served_model"]
        @served_model = prior["served_model"]
        @served_model_for = prior["served_model_for"]
      end
      # The indexes the prompt last held, until this process builds its own.
      @memory_index ||= symbolized(prior["memory_index"]) if prior["memory_index"].is_a?(Hash)
      # The saved side block, with any counted before the load after it.
      @side = SideTotals.from_saved(prior["side"]).merge(@side)
      # The window last seen, until this process's first generation reports.
      window = prior["context"].is_a?(Hash) ? prior["context"] : {}
      return unless window["window_tokens"] && @context_window_tokens.nil?

      @context_window_tokens = window["window_tokens"]
      @context_window_source = window["window_source"]
    end

    def symbolized(hash)
      hash.to_h { |key, value| [key.to_sym, value.is_a?(Hash) ? symbolized(value) : value] }
    end

    def loaded_records(records)
      Array(records).filter_map { |record| record.transform_keys(&:to_sym) if record.is_a?(Hash) && record["id"] }
    end

    # The context as the newest turn with a count left it, and the window
    # now; readers compute the percentage.
    def context_block(records)
      last = records.reverse_each.find { |record| record[:context_used_tokens].is_a?(Numeric) }
      {
        used_tokens: last&.dig(:context_used_tokens),
        window_tokens: @context_window_tokens,
        window_source: @context_window_source&.to_s,
        source: last&.dig(:token_source),
        at: last&.dig(:completed_at)
      }
    end

    # The session totals over the finished records, as running counters
    # (#snapshot adds the running turn), and the tool tallies over the tool
    # records. Caller holds the mutex.
    def reset_totals
      @totals = Totals.zero
      @segments = []
      # A participant's finished turns: author => {turns:, cost:} (dollars,
      # reported and estimated), the owner's not kept.
      @author_turns = {}
      @last_model_ref = nil
      # ms: the finished calls' time by tool (#usage's active_ms).
      @tool_tallies = { by_tool: {}, aliased: {}, errors: 0, ms: {} }
    end

    def count_turn(record)
      @totals = @totals.add(record)
      count_author(record)
      if ModelSegment.splits?(@segments.last, record)
        @segments << ModelSegment.open(record)
      else
        @segments[-1] = @segments.last.add(record)
      end
      # The model the last turn that named one ran on: what a switch is
      # told by (#note_model_ref).
      @last_model_ref = record[:model_ref].to_s unless record[:model_ref].to_s.empty?
    end

    def count_author(record)
      author = Speaker.sender_author(record[:author]) or return

      row = @author_turns[author] || { turns: 0, cost: 0.0 }
      @author_turns[author] = { turns: row[:turns] + 1, cost: row[:cost] + SessionMetrics.record_cost(record) }
    end

    def count_tool(record)
      @tool_tallies[:errors] += 1 if record[:status] == "error"
      tally_into(@tool_tallies[:by_tool], [record])
      called_as = record[:called_as].to_s
      @tool_tallies[:aliased][called_as] = @tool_tallies[:aliased].fetch(called_as, 0) + 1 unless called_as.empty?
      count_tool_ms(record)
    end

    def count_tool_ms(record)
      name = record[:tool].to_s
      ms = record[:duration_ms]
      return if name.empty? || !ms.is_a?(Numeric) || USER_WAIT_TOOLS.include?(name)

      @tool_tallies[:ms][name] = @tool_tallies[:ms].fetch(name, 0) + ms
    end

    def tally_into(counts, tools)
      tools.each do |tool|
        name = tool[:tool].to_s
        counts[name] = counts.fetch(name, 0) + 1 unless name.empty?
      end
      counts
    end

    def earliest_timestamp(*timestamps)
      timestamps.compact.min_by { |value| Time.iso8601(value.to_s) }
    rescue ArgumentError
      timestamps.compact.first
    end
  end
end
