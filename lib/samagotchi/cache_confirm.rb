# frozen_string_literal: true

module Samagotchi
  # The confirm step before a command that restarts the prompt cache: sent
  # without --yes by a person at a web tab or a chi TUI, it changes nothing
  # and replies with what it costs and the line that applies it. Two steps,
  # no stored state: the reply carries a Confirm (SessionCommands::Result,
  # the worker's command_ran), the TUI prefills its line, the web draws an
  # Apply button that sends it.
  module CacheConfirm
    YES_FLAGS = %w[--yes -y].freeze
    # The costs worth asking about (Thinking.cache_cost,
    # ReasoningHistory.cache_cost); :tail and nil are not.
    COSTLY = %i[full provider history].freeze
    # Thread.current key: whether the plugin command running on this
    # thread may ask (#asking).
    ASKING = :samagotchi_cache_confirm_asking

    # What a confirm asks, per kind of change: its title (%<subject>s is the
    # change's subject) and the button that applies it. A
    # plugin's (ctx.cache_confirm) is generic.
    KINDS = {
      model: { title: "Switch to %<subject>s?", button: "Switch model" },
      thinking: { title: "Switch thinking to %<subject>s?", button: "Switch thinking" },
      reasoning_history: { title: "Switch reasoning history to %<subject>s?", button: "Switch reasoning history" },
      llm_context: { title: "Change the LLM context?", button: "Change LLM context" },
      toolkit: { title: "Change the toolkit?", button: "Change toolkit" },
      reload: { title: "Reload %<subject>s?", button: "Reload" },
      out: { title: "Take %<subject>s out?", button: "Take out" },
      plugin: { title: "Apply change?", button: "Apply" }
    }.freeze
    # The body's last sentence: nothing is applied before the button.
    NOTHING_YET = "Nothing has changed yet."

    # The line that applies a change, and what the reply asks: +text+ the
    # whole question as a terminal prints it (it ends with the line to send),
    # and for a page's warning block +title+, +body+ (when the cost lands and
    # how much, then NOTHING_YET) and +button+ (what applies it).
    Confirm = Data.define(:line, :text, :title, :body, :button) do
      def initialize(line:, text:, title: nil, body: nil, button: nil) = super

      # The plain form the worker's command_ran carries.
      # @return [Hash] symbol keys
      def to_h = { line: line, text: text, title: title, body: body, button: button }.compact
    end

    module_function

    # A command's argument words with --yes / -y (anywhere) taken out.
    # @param args [String] what follows the command name
    # @param downcase [Boolean] false keeps the words' case (/toolkit: a
    #   plugin's or MCP server's tool names can be mixed case)
    # @return [Array(String, Boolean)] the rest, stripped (and downcased),
    #   and whether --yes was there
    def split(args, downcase: true)
      text = args.to_s.strip
      words = (downcase ? text.downcase : text).split
      flags, rest = words.partition { |word| YES_FLAGS.include?(word.downcase) }
      [rest.join(" "), !flags.empty?]
    end

    # Whether a change must ask first: the effective level changes, the
    # cost is one of COSTLY, and the session has a model reply (a cache to
    # restart at all). Extra model-switch notes ask even without a cache to
    # restart or a cache-cost change.
    def needed?(cost:, history:, changed:, notes: nil)
      return true if notes && !notes.empty?

      changed && history && COSTLY.include?(cost)
    end

    # Run +block+ as a plugin command whose sender can answer a confirm
    # (+flag+: SessionCommands#run's confirm, false once the line has
    # --yes): Plugin::Context#cache_confirm asks only inside it, on this
    # thread. Nests; threads the block starts don't inherit it.
    def asking(flag)
      previous = Thread.current[ASKING]
      Thread.current[ASKING] = flag ? true : false
      yield
    ensure
      Thread.current[ASKING] = previous
    end

    # Whether the plugin command on this thread may ask (#asking).
    def asking? = Thread.current[ASKING] == true

    # Whether a cache-changing command should ask, and its reply line.
    # Kept independent of any UI so commands and plugins can share it.
    # @param line [String] the full command line without --yes
    # @param cost [Symbol, nil] the change's cache cost
    # @param changed [Boolean] whether the effective setting changes
    # @param engine [Engine] supplies history, used tokens, the cached reads
    #   of the last request and the effective model's price (and, for /model,
    #   the new model's via model_price_for)
    # @param kind [Symbol] a KINDS key: the title and the button
    # @param subject [String, nil] what the title names (the model, the level)
    # @param apply [String, nil] the line that applies it when not +line+
    #   with --yes (/reload's names the hash the question is about)
    # @param notes [Array<String>, nil] model-switch setting changes, one per
    #   line; they ask even when there is no history or cache cost
    # @return [Confirm, nil]
    def ask(line:, cost:, changed:, engine:, kind: :plugin, subject: nil, apply: nil, notes: nil)
      extra_notes = Array(notes).compact.map(&:to_s)
      cache_ask = needed?(cost: cost, history: engine.history?, changed: changed)
      return nil unless cache_ask || !extra_notes.empty?

      apply_line = apply || "#{line.to_s.strip} --yes"
      words = KINDS.fetch(kind, KINDS[:plugin])
      # Not format: Ruby 3.3 warns under -w when the title names no subject.
      title = words[:title].sub("%<subject>s") { subject.to_s }
      cache_notes = []
      if cache_ask
        reader = kind == :model && subject ? subject.to_s : "the model"
        # The model that will read the conversation again pays for the size:
        # for /model the new model (the reader names it), otherwise the
        # effective model.
        price = kind == :model && subject ? engine.model_price_for(subject.to_s) : engine.cache_restart_price
        cache_notes = cost_notes(cost, engine, reader: reader, price: price)
      end
      if extra_notes.empty?
        Confirm.new(line: apply_line, text: [*cache_notes, "#{NOTHING_YET.delete_suffix(".")}: send `#{apply_line}` to apply."].join("\n"),
                    title: title, body: [*cache_notes, NOTHING_YET].join(" "),
                    button: words[:button])
      else
        Confirm.new(line: apply_line, text: [*extra_notes, *cache_notes, "#{NOTHING_YET.delete_suffix(".")}: send `#{apply_line}` to apply."].join("\n"),
                    title: title, body: [*extra_notes, *cache_notes, NOTHING_YET].join("\n"),
                    button: words[:button])
      end
    end

    # When the cost lands (the next turn: the change itself costs nothing)
    # and about how much; +reader+ is who reads the conversation again.
    # +price+ is the model that will read the conversation again's configured
    # price (nil: nothing to say); the facts of the parenthesis come from
    # +engine+ (its size, the cached reads of the last request, the price the
    # caller hands in).
    def cost_notes(cost, engine, reader:, price: nil)
      tokens = engine.cache_restart_tokens
      paren = parenthesis(tokens, cached: engine.cache_restart_cached, price: price, up_to: cost == :history)
      notes = []
      case cost
      when :full, :provider
        notes << "The next turn starts without a prompt cache: #{reader} reads the whole conversation again" \
                 "#{" #{paren}" if paren}."
        if engine.cache_restart_anthropic?
          notes << "On an `api: anthropic` host, preserved thinking in replies is dropped from then on."
        end
      when :history
        notes << "The next turn reads the conversation again from the first changed reply" \
                 "#{" #{paren}" if paren}."
      end
      notes
    end

    # The shared parenthesis of a cache restart: "(about 182k tokens, 176k of
    # them cached now, ≈$0.27)" — the tokens the next turn reads again, how
    # many of them the last request read from the cache (left out at zero),
    # and the cost of reading them uncached at the reader's input rate (left
    # out without a configured price). +size+ and +cached+ are counts, +price+
    # a ModelPrice; +up_to+ (:history) adds "up to". nil without a size.
    def parenthesis(size, cached: nil, price: nil, up_to: false)
      return nil unless size

      text = "about #{size_text(size)} tokens"
      text = "up to #{text}" if up_to
      text = "#{text}, #{size_text(cached)} of them cached now" if cached.to_i.positive?
      money = money(size, price)
      text = "#{text}, #{money}" if money
      "(#{text})"
    end

    # "≈$0.27": reading +size+ tokens uncached at +price+'s input rate (a
    # ModelPrice); nil without a size or a price, and at a price whose input
    # rate is 0 (a free local model costs nothing: the part is left out
    # rather than ", ≈)").
    def money(size, price)
      return nil unless size && price

      cost = price.cost(prompt_tokens: size, cached_tokens: 0, cache_write_tokens: 0, completion_tokens: 0)
      "≈#{cost_text(cost)}" if cost.positive?
    end

    # "104k", "8.2k", "950"; nil without a count.
    def size_text(tokens)
      return nil unless tokens

      tokens >= 1000 ? "#{format("%.1f", tokens / 1000.0).delete_suffix(".0")}k" : tokens.to_s
    end

    # "$0.42", "$0.0012" — the money a cache restart's reader pays, the
    # info bar tooltip's form (Formatting#cost_text; ~$0.12 for an estimate is
    # the tooltip's own, the /stats switch-prefill line says "≈$0.0060").
    def cost_text(value)
      value = value.to_f
      return "" unless value.positive?

      value >= 0.01 ? format("$%.2f", value) : format("$%.4f", value)
    end
  end
end
