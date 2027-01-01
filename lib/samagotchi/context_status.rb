# frozen_string_literal: true

require_relative "config"
require_relative "context_usage"
require_relative "context_window"
require_relative "tool_names"

module Samagotchi
  # One turn's context tracking for either loop: how full the window is
  # before each request (the server's last prompt count plus an estimate for
  # what the turn appended since, else a chars-per-token estimate), the
  # bucket that puts it in, and what comes of that:
  #
  # - the status line's value (#display), every request and again from the
  #   server's final counts after each generation;
  # - a :context_status stream event (#observe's return), on every request,
  #   so the web and the attached TUI get a fresh estimate each time;
  # - the model's own short line (#take_guidance), once per rise into a
  #   bucket whose guidance asks for a change (the second threshold up).
  #
  # The context.* settings are read once, when the tracker is built (one per
  # run, so a changed setting counts from the next turn).
  #
  # The turn's LLM context strategy (LLMContextStrategy::Resolved) may set
  # a soft budget (llm_context.budget_tokens): the buckets then count
  # against it instead of the window (the smaller of the two).
  #
  # Under the forget layer the model's lines offer forget_outputs in
  # tiers, never "forget now" (the spike: told to free context, models
  # forget nearly everything), each with a "~N/M tokens" readout:
  # - the first bucket with guidance, below the top two: the readout alone
  #   (CLM: how-to at low pressure triggers wholesale deletion);
  # - the one under the top: finish the unit of work in flight, then tidy
  #   once;
  # - the top, or over the budget: compact settled outputs now, keep what
  #   will still be edited against, don't wipe.
  # When: at a turn's first request (the turn before it answered, its
  # outputs are settled), on a rise as ever, and again when the last line
  # was the readout alone (a mid-turn rise) or the context is over the
  # budget (every turn then). Mid-turn only the top tier offers; a lower
  # rise gets the readout alone (the layout check: pushed mid-task, models
  # forget at the base rate).
  class ContextStatus
    STATUS_PREFIX = "CONTEXT_STATUS"
    # The model's own line about its context (a tail system message, kind
    # LINE_KIND).
    LINE_PREFIX = "[CONTEXT: "
    LINE_KIND = "context"
    GUIDANCE_FROM_RANK = 2

    DEFAULT_CHARS_PER_TOKEN = 4.0
    DEFAULT_THRESHOLDS = [20, 40, 60, 80].freeze

    def self.enabled?
      Config.get("context.status") != false
    end

    # Healthy to critical; the top configured bucket gets the last, the
    # ones below it the ones before, and the first bucket (and the one
    # under it) is always healthy.
    GUIDANCE = [
      "context healthy — proceed normally",
      "context moderate — prefer targeted and range reads over full-file dumps",
      "context elevated — be concise, prefer range reads, avoid re-reading large files",
      "context critical — write a short handoff note (state, next step), avoid large outputs"
    ].freeze
    # The top level's words when the buckets count against a budget
    # (llm_context.budget_tokens) and no forget layer: nothing in the
    # model's hands shrinks the context, so no "summarize".
    BUDGET_CRITICAL = "context budget critical — avoid large outputs and re-reads"
    # The top level's last words, in a turn that can call `delegate`
    # (declared, or reached through call_tool); a delegate child on `child`
    # can't, so it isn't told to.
    DELEGATE_ADVICE = ", delegate broad work to subagents"

    # @param bucket [String] "under<N>" or "<N>plus"
    # @param thresholds [Array<Integer>] the configured ones, sorted
    # @param budget [Boolean] the buckets count against a budget
    # @param delegate [Boolean] the turn can call `delegate`
    def self.guidance(bucket, thresholds = DEFAULT_THRESHOLDS, budget: false, delegate: true)
      rank = bucket_rank(bucket, thresholds)
      level = rank < GUIDANCE_FROM_RANK ? 0 : GUIDANCE.size - 1 - (thresholds.size - rank)
      level = level.clamp(0, GUIDANCE.size - 1)
      return GUIDANCE[level] if level < GUIDANCE.size - 1

      "#{budget ? BUDGET_CRITICAL : GUIDANCE.last}#{DELEGATE_ADVICE if delegate}"
    end

    # 0 for the bucket under the first threshold, then one per threshold.
    def self.bucket_rank(bucket, thresholds)
      return 0 if bucket.nil? || bucket.to_s.start_with?("under")

      (thresholds.index(bucket.to_s.delete_suffix("plus").to_i) || -1) + 1
    end

    # The bucket of the last status line +conversation+ holds: the model's
    # own line, or a legacy session's injected telemetry.
    def self.last_bucket(conversation)
      content = last_line(conversation)
      match = content&.match(/\bbucket=([a-z0-9_]+)/)
      match && match[1]
    end

    # The text of the last status line +conversation+ holds, nil for none.
    def self.last_line(conversation)
      message = conversation.reverse.find do |entry|
        content = entry[:content].to_s
        entry[:role] == "system" && content.start_with?(STATUS_PREFIX, LINE_PREFIX)
      end
      message && message[:content].to_s
    end

    # What a forget-layer line names when it offers the tool.
    OFFER_TOOL = "forget_outputs"
    # The forget layer's tiers' words (#forget_line).
    TIDY = "Finish the unit of work in flight, then tidy once with #{OFFER_TOOL}: settled outputs, with a note " \
           "that carries what they established."
    COMPACT = "Compact settled outputs now with #{OFFER_TOOL}: keep what you'll still edit against; don't wipe."

    # @param conversation [Array<Hash>] the turn's conversation so far (its
    #   last status line's bucket is where rises count from)
    # @param llm_context [LLMContextStrategy::Resolved, nil] the turn's
    #   strategy (its budget)
    # @param last_count [Hash, nil] the last turn's #last_count: the turn's
    #   estimate before its first count starts from it (#uncounted_tokens),
    #   so the value doesn't dip at a turn's start (the chat loop's chars
    #   leave out the tool schemas the server counts)
    # @param surface [Tools::ToolSurface, nil] the turn's tools, for
    #   DELEGATE_ADVICE; nil (no turn's): as if it could delegate
    def initialize(conversation: [], llm_context: nil, last_count: nil, surface: nil)
      @budget = llm_context&.budget_tokens
      @forget = llm_context&.forget? || false
      @offered = self.class.last_line(conversation).to_s.include?(OFFER_TOOL)
      @enabled = self.class.enabled?
      @delegate = surface.nil? || surface.callable?(ToolNames::Delegate::NAME)
      chars_per_token = Config.get("context.chars_per_token").to_f
      @chars_per_token = chars_per_token.positive? ? chars_per_token : DEFAULT_CHARS_PER_TOKEN
      @carried_count = last_count
      @last_count = nil
      parsed = Config.get("context.status_thresholds").to_s.split(",").map { |value| value.strip.to_i }
                     .select { |value| value.between?(1, 99) }.uniq.sort
      @thresholds = parsed.empty? ? DEFAULT_THRESHOLDS : parsed
      @last_bucket = self.class.last_bucket(conversation)
      @server_usage = nil
      @counted = nil
      @edited = false
      @display = nil
      @window_pct = nil
      @guidance = nil
      @held_logged = false
    end

    # @return [Hash, nil] the status line's value ({est_pct:, bucket:});
    #   nil with context.status off or before the first request
    attr_reader :display
    # @return [Float, nil] the same prompt's share of the window itself,
    #   whatever the budget (the display's est_pct is of the smaller of the
    #   two); nil when #display is. The apply rule reads it (LLMContextApply).
    attr_reader :window_pct
    # @return [Hash, nil] the last request the server counted ({chars:,
    #   text_tokens:}: its prompt chars and its prompt tokens, images
    #   aside), for the next turn's tracker; nil before a count
    attr_reader :last_count

    # @return [Hash, nil] the last counts the server streamed (#capture). A
    #   loop whose generation starts over puts back what it was before the
    #   request, so the next estimate doesn't start from a void one's.
    attr_accessor :server_usage

    def enabled? = @enabled

    # The estimated percentage of what the buckets count against (the
    # smaller of window and budget, as #observe counts it) for a prompt of
    # +prompt_chars+, without leaving a line or updating the status line's
    # value: the hard_edge apply rule's 95% check on the prompt about to be
    # sent, before #observe has run (a turn's first request). nil with
    # context.status off or without a window.
    # @return [Float, nil]
    def estimated_pct_for(prompt_chars, window:, image_tokens: 0)
      return nil unless estimable?(window)

      estimate(prompt_chars, server_usage: @server_usage, window: window, image_tokens: image_tokens, counted: @counted)[:estimated_pct]
    end

    # #estimated_pct_for, of the window itself (#window_pct).
    # @return [Float, nil]
    def estimated_window_pct_for(prompt_chars, window:, image_tokens: 0)
      return nil unless estimable?(window)

      window_share(prompt_chars, window: window, image_tokens: image_tokens)
    end

    # The tokens a prompt of +prompt_chars+ uses and the real window: nil
    # when none is known (chi's own default is a guess; what the server
    # reports with its counts isn't). Asked by chi's cut (LLMContextPass),
    # so whatever context.status says: that hides a display.
    # @return [Array(Integer, Integer | nil)]
    def prompt_size(prompt_chars, window:, image_tokens: 0)
      known = window unless window&.source == :default
      used_tokens, full_window, = measure(prompt_chars, window: known, server_usage: @server_usage, image_tokens: image_tokens, counted: @counted)
      [used_tokens, full_window]
    end

    # The status line's value is in the top configured bucket (the apply
    # rule's payoff applies staged edits there, under its top-bucket rule:
    # a stale batch frees at least a tenth of the tail, a forget always, at/over
    # 95% of the window everything).
    def top_bucket?
      !@display.nil? && bucket_rank(@display[:bucket]) == @thresholds.size
    end

    # Before a request: estimate the usage of a prompt of +prompt_chars+
    # against +window+ (this request's ContextWindow::Resolved) and update
    # the status line's value. A rise into a bucket that asks the model for
    # a change leaves a line for #take_guidance.
    # +image_tokens+: the images' estimate (their base64 is not in the chars).
    #
    # @return [Hash, nil] the :context_status event's fields (without
    #   :type/:iteration) for every request when enabled, else nil (the
    #   context.status off). The estimate is returned every request, so the
    #   web and the attached TUI get a fresh number on each; the model's own
    #   line is still only left on a rise into a guidance bucket (below).
    # +line+: false for a request asked again after an overflow: its line
    #   is on the tail already, so none is left (nor counted as offered).
    def observe(prompt_chars, iteration_index:, window:, image_tokens: 0, line: true)
      return nil unless @enabled

      usage = estimate(prompt_chars, server_usage: @server_usage, window: window, image_tokens: image_tokens, counted: @counted)
      bucket = bucket_for(usage[:estimated_pct])
      # The status line's value, every iteration; the event below too, so the
      # consumers get a fresh estimate on every request. Only the model's line
      # is still gated: it is left only on a rise (below).
      @display = { est_pct: usage[:estimated_pct], bucket: bucket }
      @window_pct = window_share(prompt_chars, window: window, image_tokens: image_tokens)
      previous_bucket = @last_bucket
      @last_bucket = bucket
      guidance = if !line then nil
                 elsif @forget then forget_line(usage, bucket, previous_bucket, iteration_index)
                 elsif guidance_due?(previous_bucket, bucket) then guidance_message(usage: usage, bucket: bucket)
                 end
      @guidance = guidance if guidance

      { status: status_message(usage: usage, bucket: bucket), usage: usage, bucket: bucket, source: usage[:source] }
    end

    # An LLM context edit was applied (LLMContextApply): the prompt is
    # shorter than the one the server's count was for. Until the next
    # count the estimate takes what the prompt lost off that count too,
    # instead of holding it (a shorter prompt counts as trimmed otherwise).
    # Also clears the held-log flag: an apply ends any hold, so the next
    # hold logs again.
    def edited!
      @edited = true
      @held_logged = false
    end

    # Whether a held batch's llm_context_apply record was already logged
    # for the current hold (LLMContextApply logs it once when the hold
    # starts, not on every request).
    def held_logged? = @held_logged

    # Mark that the held batch's log was emitted for the current hold.
    def mark_held_logged! = @held_logged = true

    # @return [Hash, nil] the model's line from the last #observe (once)
    def take_guidance
      line = @guidance
      @guidance = nil
      line
    end

    # A stream payload's counts, kept for the next estimate.
    # @return [Hash, nil] the payload's normalized counts, when it has any
    def capture(payload)
      normalized = ContextUsage.normalize(payload)
      @server_usage = normalized if normalized
      normalized
    end

    # After a generation: +usage+ is its own server counts ({prompt_tokens:,
    # total_tokens:, context_window_tokens:}; nil: none), for
    # +prompt_chars+/+image_tokens+ as sent. The next estimate adds only
    # what the turn appended since (answer, tool results), and the status
    # line's value counts the answer. Without counts the pre-generation
    # estimate stays.
    def generation_done(usage, prompt_chars:, image_tokens:, window:)
      return unless usage

      @counted = { chars: prompt_chars, image_tokens: image_tokens }
      @edited = false
      text_tokens = usage[:prompt_tokens].to_i - image_tokens.to_i
      @last_count = { chars: prompt_chars, text_tokens: text_tokens } if prompt_chars.positive? && text_tokens.positive?
      window_tokens = usage[:context_window_tokens] || window&.tokens
      value = display_for(used_tokens: usage[:total_tokens], window_tokens: window_tokens)
      return unless value

      @display = value
      @window_pct = percent(usage[:total_tokens], window_tokens)
    end

    # The status line's value ({est_pct:, bucket:}) for +used_tokens+ of
    # +window_tokens+; nil without both, or with context.status off.
    def display_for(used_tokens:, window_tokens:)
      return nil unless @enabled
      return nil unless ContextWindow.positive_integer?(used_tokens) && ContextWindow.positive_integer?(window_tokens)

      pct = percent(used_tokens, counted_against(window_tokens))
      { est_pct: pct, bucket: bucket_for(pct) }
    end

    # `window` is this request's ContextWindow::Resolved. A window the
    # stream payload reports itself still wins.
    # +counted+: the prompt the server's prompt_tokens counted ({chars:,
    # image_tokens:}); what the prompt has on top of it (the answer, tool
    # results since) is added as an estimate, so the value doesn't read low
    # during a long tool loop. A prompt shorter than that one (trimmed) or
    # none known: the server's count alone.
    def estimate(prompt_chars, window:, server_usage: nil, image_tokens: 0, counted: nil)
      window_source = window.source
      window_source = :server if server_usage && server_usage[:context_window_tokens]

      used_tokens, full_window, source = measure(prompt_chars, window: window, server_usage: server_usage,
                                                               image_tokens: image_tokens, counted: counted)
      window_tokens = counted_against(full_window)

      {
        window_tokens: window_tokens,
        window_source: window_source,
        estimated_used_tokens: used_tokens,
        estimated_remaining_tokens: [window_tokens - used_tokens, 0].max,
        estimated_pct: percent(used_tokens, window_tokens),
        source: source
      }
    end

    private

    # #estimate's measure: the tokens a prompt uses, the whole window (the
    # server's own when it reports one; nil with no +window+) and where the
    # count came from.
    # @return [Array(Integer, Integer | nil, String)]
    def measure(prompt_chars, window:, server_usage:, image_tokens:, counted:)
      if server_usage && server_usage[:prompt_tokens]
        used_tokens = [server_usage[:prompt_tokens] + appended_tokens(prompt_chars, image_tokens, counted), 0].max
        [used_tokens, server_usage[:context_window_tokens] || window&.tokens, "server"]
      else
        [uncounted_tokens(prompt_chars) + image_tokens, window&.tokens, "estimate"]
      end
    end

    # The text tokens of a prompt before the turn's first server count: the
    # last turn's count plus what the prompt has on top of it, by the rule
    # used inside a turn (#appended_tokens: what the count holds beside the
    # chars, the tool schemas, is there once however long the prompt is); a
    # shorter prompt's share of that count; without one, the chars alone.
    def uncounted_tokens(prompt_chars)
      return (prompt_chars / @chars_per_token).ceil unless @carried_count

      chars, tokens = @carried_count.values_at(:chars, :text_tokens)
      return (tokens * prompt_chars / chars.to_f).ceil if prompt_chars < chars

      tokens + ((prompt_chars - chars) / @chars_per_token).ceil
    end

    def window_share(prompt_chars, window:, image_tokens:)
      used_tokens, full_window, = measure(prompt_chars, window: window, server_usage: @server_usage,
                                                        image_tokens: image_tokens, counted: @counted)
      percent(used_tokens, full_window)
    end

    def percent(used_tokens, of_tokens) = (used_tokens.to_f / of_tokens) * 100.0

    def estimable?(window) = @enabled && !window.nil? && ContextWindow.positive_integer?(window.tokens)

    # What the buckets count against: the window, or the budget when one is
    # set and smaller.
    def counted_against(window_tokens)
      @budget ? [@budget, window_tokens].min : window_tokens
    end

    # The estimate for what the prompt added since the +counted+ one;
    # after an edit (#edited!) what it lost too, as a negative.
    def appended_tokens(prompt_chars, image_tokens, counted)
      return 0 unless counted

      chars = prompt_chars - counted[:chars]
      return -(-chars / @chars_per_token).ceil if @edited && chars.negative?
      return 0 unless chars.positive?

      (chars / @chars_per_token).ceil + [image_tokens - counted[:image_tokens].to_i, 0].max
    end

    def bucket_for(estimated_pct)
      bucket = "under#{@thresholds.first}"
      @thresholds.each do |threshold|
        bucket = "#{threshold}plus" if estimated_pct >= threshold
      end
      bucket
    end

    def bucket_rank(bucket) = self.class.bucket_rank(bucket, @thresholds)

    # A rise (never a fall) into a bucket whose guidance
    # asks for a change. With no previous bucket (a first turn, a resumed
    # session with no line yet), the first bucket counts as a rise from 0.
    def guidance_due?(previous, bucket)
      rank = bucket_rank(bucket)
      rank >= GUIDANCE_FROM_RANK && rank > bucket_rank(previous)
    end

    # The forget layer's line for this request, or nil (the tiers and when
    # they come: the class comment).
    def forget_line(usage, bucket, previous, iteration_index)
      over = over_budget?(usage)
      tier = over ? :compact : tier_for(bucket)
      return nil unless tier

      rise = guidance_due?(previous, bucket)
      if iteration_index.zero?
        return nil unless rise || over || (tier != :info && !@offered)
      else
        return nil unless rise

        tier = :info unless tier == :compact
      end
      @offered = tier != :info
      readout = "~#{k(usage[:estimated_used_tokens])}/#{k(usage[:window_tokens])} tokens in use"
      readout += ", over the budget" if over
      words = { info: nil, tidy: TIDY, compact: COMPACT }.fetch(tier)
      { role: "system", kind: LINE_KIND, content: "#{LINE_PREFIX}#{readout} (bucket=#{bucket}).#{" #{words}" if words}]" }
    end

    # :info, :tidy or :compact for a bucket with guidance (the top one
    # compacts, the one under it tidies, lower ones inform); nil below.
    def tier_for(bucket)
      rank = bucket_rank(bucket)
      return nil if rank < GUIDANCE_FROM_RANK
      return :compact if rank == @thresholds.size

      rank == @thresholds.size - 1 ? :tidy : :info
    end

    def over_budget?(usage) = !@budget.nil? && usage[:estimated_used_tokens] >= @budget

    def k(tokens) = tokens >= 1000 ? "#{(tokens / 1000.0).round}k" : tokens.to_s

    # The buckets count against the budget (set, and not over the window).
    def budget_counted?(usage) = !@budget.nil? && usage[:window_tokens] == @budget

    def guidance_message(usage:, bucket:)
      how = usage[:source].to_s == "server" ? "as the server reports" : "estimated"
      budget = budget_counted?(usage)
      of = budget ? "the context budget (#{k(@budget)} tokens)" : "the context window"
      { role: "system", kind: LINE_KIND,
        content: "#{LINE_PREFIX}about #{usage[:estimated_pct].to_f.round}% of #{of} is in use " \
                 "(#{how}; bucket=#{bucket}). #{self.class.guidance(bucket, @thresholds, budget: budget, delegate: @delegate)}]" }
    end

    def status_message(usage:, bucket:)
      format(
        "%<prefix>s window_tokens=%<window>d window_src=%<window_src>s est_used_tokens=%<used>d est_remaining_tokens=%<remaining>d est_pct=%<pct>.1f bucket=%<bucket>s thresholds=%<thresholds>s src=%<src>s guidance=%<guidance>s",
        prefix: STATUS_PREFIX,
        window: usage[:window_tokens],
        window_src: usage[:window_source] || "default",
        used: usage[:estimated_used_tokens],
        remaining: usage[:estimated_remaining_tokens],
        pct: usage[:estimated_pct],
        bucket: bucket,
        thresholds: @thresholds.join(","),
        src: usage[:source],
        guidance: self.class.guidance(bucket, @thresholds, budget: budget_counted?(usage), delegate: @delegate)
      )
    end
  end
end
