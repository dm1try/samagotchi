# frozen_string_literal: true

require "time"
require_relative "degrade"
require_relative "log"
require_relative "prompt_part"
require_relative "request_prefix"
require_relative "token_usage"

module Samagotchi
  # What the server's prompt cache lost between two requests, for both loops.
  #
  # #tokens: of the prompt the last request on the same model through the
  # same client (the host) sent, what the server didn't reuse from its cache
  # this time (that prompt less the cached count), so an LLM context edit's
  # cache break shows, and so does anything else that rewrote the prompt's
  # middle or lost the cache.
  #
  # And two log lines (docs/internals/prompt-caching.md, "Reading the
  # numbers"): `prompt_changed` before a request that doesn't just add to the
  # last answered one (#sending), and `cache_miss` after an answer that read
  # under half of it from the cache, saying whose it is (chi's or the
  # server's).
  #
  # One per Engine, given to its KernelLoop and its ChatLoop, so the
  # baseline is the last request's whichever loop sent it: a switch to
  # another host and back starts over on the way back. A bare loop (a spec,
  # a bench) builds its own. Read and written on the turn's thread only
  # (each request, each loop's completed generation; the turn-end warm-up's
  # #reset!), but for #changing (any thread) and #last_miss (a frozen value).
  class ReprefillMeter
    # The last counted request: its model, its client, its prompt tokens.
    Baseline = Data.define(:model, :client, :prompt)

    # The system prompt built last: its parts (PromptPart), the LLM context
    # layers and the native thinking level (nil on chat) it was built for.
    Head = Data.define(:parts, :layers, :thinking)

    # What a new worker starts from (#saved).
    Saved = Data.define(:parts, :new_version, :cached)

    # The request on its way: what it sent, the Head it was sent under, what
    # differs from the last answered one ({at:, changed:, why:, kept_est:},
    # nil when it only adds), that one's tokens and the pause since.
    Sent = Data.define(:prefix, :model, :client, :iteration, :head, :change, :prev, :idle_s)

    # The last answered request: its Sent, its prompt tokens and when.
    Answered = Data.define(:sent, :prompt, :at)

    # A history change that loses fewer tokens than this isn't logged.
    MIN_LOST_TOKENS = 4_096
    # A miss needs a prompt of this many tokens, and under half of it cached.
    MIN_MISS_TOKENS = 8_000

    # The reasons (#changing) a new worker's first request may name: the
    # others also come from its own start (a plugin's tools, the toolkit
    # read again), where they changed nothing since the last worker.
    NEW_WORKER_WORDS = %i[model served profile reload].freeze

    # The last cache miss, as logged ({by:, at:, changed:, why:, prompt:,
    # cached:, prev:, kept_est:, idle_s:, time:}), nil before one.
    # @return [Hash, nil] frozen
    attr_reader :last_miss

    # @param clock [#call] → seconds, monotonic
    def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @clock = clock
      @queue = Thread::Queue.new
      @words = []
      @reporting = {}.compare_by_identity
    end

    # The system prompt will be built again because of +why+ (:model,
    # :toolkit…). Any thread.
    def changing(why) = @queue << why

    # A new worker's session, before its first request: the parts of the
    # prompt its last worker built, whether another chi version saved it, and
    # whether it ever had a cached count. No parts: a new session. Reasons
    # from before it (the worker's load) go.
    def saved(parts:, new_version:, cached:)
      return if @answered

      @queue.clear
      @saved = Saved.new(parts: parts, new_version: new_version, cached: cached) unless parts.empty?
    end

    # Just before a build of the prompt the session sends: the reasons so far
    # are this build's; one that comes during it is the next one's. Kept
    # until an answer completes, so a Stop before sending loses none.
    def take_words
      @words |= [@queue.pop] until @queue.empty?
    end

    # Just after that build: what it built.
    def head(parts:, layers:, thinking:)
      @head = Head.new(parts: parts, layers: layers, thinking: thinking)
    end

    # A request is about to go out: the block gives its RequestPrefix.
    # Logs prompt_changed, once for a request asked again. A failure in here
    # never touches the request.
    def sending(model, client:, iteration:)
      @sent = nil
      Degrade.call(:model, "prompt_change_unread") do
        prefix = yield
        change = @answered ? change_since_last(prefix, model, client) : change_since_saved
        @sent = Sent.new(prefix: prefix, model: model, client: client, iteration: iteration, head: @head, change: change,
                         prev: @answered&.prompt, idle_s: @answered && (@clock.call - @answered.at).round)
        log_change if change && change != @logged && worth_a_line?
      end
      nil
    end

    # The tokens the server prefilled again for this request (+prompt+ and
    # +cached+, its counts), and this request becomes the baseline. nil
    # under TokenUsage::REPREFILL_MIN_TOKENS (a cache block's rounding), for
    # a server that reports no cached count (or 0: a cold cache isn't told
    # from no cache), the first request, a model switch (another bare model,
    # or the same one on another host's +client+: SessionMetrics counts that
    # prefill as the switch's), and the first request after #reset!.
    #
    # Also logs the request's cache_miss, if it is one (#sending told of it).
    # @return [Integer, nil]
    def tokens(model, client:, prompt:, cached:)
      answered(client, prompt.to_i, cached.to_i)
      previous = @baseline
      @baseline = Baseline.new(model: model, client: client, prompt: prompt.to_i) if prompt.to_i.positive?
      return nil unless previous && previous.model == model && previous.client.equal?(client) && cached.to_i.positive?

      tokens = previous.prompt - cached.to_i
      tokens >= TokenUsage::REPREFILL_MIN_TOKENS ? tokens : nil
    end

    # A turn-end warm-up prefilled the next prompt off the clock, so the
    # next request's cache counts are against it, not the last request:
    # start over (KernelLoop#warmed_up!). Only #tokens' count: what was sent
    # last is still what the next request is compared with.
    def reset!
      @baseline = nil
    end

    private

    # -- What changed ----------------------------------------------------------

    def change_since_last(prefix, model, client)
      last = @answered.sent
      same = last.model == model && last.client.equal?(client)
      change = same ? prefix.change_from(last.prefix) : RequestPrefix::OTHER_LOOP
      return nil unless change

      prompt_part = %i[tools system].include?(change.at)
      { at: change.at, changed: (changed_parts(last.head) if prompt_part), why: why(change, last.head),
        kept_est: kept_tokens(change.kept, last.prefix) }.compact
    end

    # A new worker's first request: its prompt against the saved parts (the
    # history can't be compared). nil with none, or an older chi's.
    def change_since_saved
      return nil unless @saved && @head

      before, now = [@saved.parts, @head.parts].map { |parts| parts.find(&:head)&.head }
      return nil unless before

      changed = PromptPart.changes(@saved.parts, @head.parts)
      return nil if before == now && changed.empty?

      # A native prompt holds its tools (their part says where).
      tools = changed.include?("tools") && @head.parts.none? { |part| part.kind == "tools" && part.head }
      words = @words & NEW_WORKER_WORDS
      { at: tools ? :tools : :system, changed: changed.empty? ? nil : changed,
        why: [*words, :new_worker, *(:new_version if @saved.new_version)] }.compact
    end

    def changed_parts(before)
      changed = before && @head ? PromptPart.changes(before.parts, @head.parts) : []
      changed.empty? ? nil : changed
    end

    def why(change, before)
      case change.at
      when :thinking, :control_tokens then nil
      when :history then change.dropped && [change.dropped]
      else
        words = @words.dup
        if before && @head
          words << :layers if before.layers != @head.layers
          words << :thinking if before.thinking && @head.thinking && before.thinking != @head.thinking
        end
        words.empty? ? nil : words
      end
    end

    # About how many of the last prompt's tokens +kept+ bytes of it are.
    def kept_tokens(kept, prefix)
      kept && (@answered.prompt * kept.fdiv(prefix.bytes)).round
    end

    def worth_a_line?
      change = @sent.change
      change[:at] != :history || @sent.prev - change[:kept_est] >= MIN_LOST_TOKENS
    end

    def log_change
      @logged = @sent.change
      log("prompt_changed", iteration: @sent.iteration, **@sent.change, prev: @sent.prev)
    end

    # -- Whose miss --------------------------------------------------------------

    # The request #sending told of was answered: its miss, then it is what
    # the next one is compared with (unless the server gave no count).
    def answered(client, prompt, cached)
      sent = @sent
      @sent = nil
      return unless sent && prompt.positive?

      Degrade.call(:model, "cache_miss_unread") { judge(sent, prompt, cached) }
      @reporting[client] = true if cached.positive?
      @answered = Answered.new(sent: sent, prompt: prompt, at: @clock.call)
      @logged = nil
      @words = []
    end

    def judge(sent, prompt, cached)
      # A session's first request has nothing to miss.
      return unless @answered || @saved

      base = [sent.prev, prompt].compact.min
      return unless base >= MIN_MISS_TOKENS && cached < base / 2.0 && (cached.positive? || reports_cached?(sent))

      kept = sent.change ? sent.change[:kept_est] : sent.prev
      miss = { by: miss_by(sent, base), **sent.change.to_h.except(:kept_est), prompt: prompt, cached: cached, prev: sent.prev,
               kept_est: kept, idle_s: sent.idle_s }.compact
      @last_miss = { **miss, time: Time.now.utc.iso8601 }.freeze
      log("cache_miss", iteration: sent.iteration, **miss)
    end

    # A count of 0 may be a server that never says: it counts only once one
    # was seen, from this host, or on a first request to it in the session.
    def reports_cached?(sent)
      first = @answered.nil? || sent.change&.fetch(:at) == :model
      first ? @saved&.cached || @reporting.any? : @reporting.key?(sent.client)
    end

    def miss_by(sent, base)
      return @answered ? :server : :unknown unless sent.change

      kept = sent.change[:kept_est]
      kept.nil? || kept < base / 2.0 ? :chi : :server
    end

    def log(event, **fields)
      Log.info(:model, event, **fields.transform_values { |value| value.is_a?(Array) ? value.join(",") : value })
    end
  end
end
