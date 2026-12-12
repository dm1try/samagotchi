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

    # What a confirm asks, per kind of change: its title (a format with the
    # change's subject, %<subject>s) and the button that applies it. A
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
    # restart at all).
    def needed?(cost:, history:, changed:)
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
    # @param engine [Engine] supplies history, used tokens and model host
    # @param kind [Symbol] a KINDS key: the title and the button
    # @param subject [String, nil] what the title names (the model, the level)
    # @param apply [String, nil] the line that applies it when not +line+
    #   with --yes (/reload's names the hash the question is about)
    # @return [Confirm, nil]
    def ask(line:, cost:, changed:, engine:, kind: :plugin, subject: nil, apply: nil)
      return nil unless needed?(cost: cost, history: engine.history?, changed: changed)

      apply_line = apply || "#{line.to_s.strip} --yes"
      words = KINDS.fetch(kind, KINDS[:plugin])
      notes = cost_notes(cost, engine, reader: kind == :model && subject ? subject.to_s : "the model")
      Confirm.new(line: apply_line, text: [*notes, "#{NOTHING_YET.delete_suffix(".")}: send `#{apply_line}` to apply."].join("\n"),
                  title: format(words[:title], subject: subject.to_s), body: [*notes, NOTHING_YET].join(" "),
                  button: words[:button])
    end

    # When the cost lands (the next turn: the change itself costs nothing)
    # and about how much; +reader+ is who reads the conversation again.
    def cost_notes(cost, engine, reader:)
      size = size_text(engine.cache_restart_tokens)
      notes = []
      case cost
      when :full, :provider
        notes << "The next turn starts without a prompt cache: #{reader} reads the whole conversation again" \
                 "#{" (about #{size} tokens)" if size}."
        if engine.cache_restart_anthropic?
          notes << "On an `api: anthropic` host, preserved thinking in replies is dropped from then on."
        end
      when :history
        notes << "The next turn reads the conversation again from the first changed reply" \
                 "#{" (up to about #{size} tokens)" if size}."
      end
      notes
    end

    # "104k", "8.2k", "950"; nil without a count.
    def size_text(tokens)
      return nil unless tokens

      tokens >= 1000 ? "#{format("%.1f", tokens / 1000.0).delete_suffix(".0")}k" : tokens.to_s
    end
  end
end
