# frozen_string_literal: true

require_relative "cache_confirm"

module Samagotchi
  # /reload NAME: the session runs bundle NAME's plugin as it is on disk now,
  # from the next turn on (Engine#reload_plugin, Plugin::Reload, whose
  # outcome this words); when it can't, it says why and nothing changed.
  # A person's at a chi terminal or a web tab only (+user_ui+, as /driver):
  # chi send, an agent, a schedule and a plugin are refused. A new version
  # that changes a declared tool restarts the prompt cache, so once the
  # session has a model reply it asks first (CacheConfirm, as /toolkit),
  # naming the hash on disk: `/reload NAME --yes HASH` applies only bytes
  # with that hash (changed since, or no hash: it asks again, so a yes
  # never applies bytes no question named).
  class ReloadCommand
    NAME = "/reload"
    USAGE = "usage: #{NAME} NAME (an installed bundle with a plugin)".freeze
    REFUSED = "only you reload a plugin, at a chi terminal or a web tab (not chi send, an agent or a schedule)"
    # A card's or a chi-ui block's button (a plugin's or the model's) never
    # reloads: it would skip the cache question.
    CARD_REFUSED = "a button doesn't reload a plugin: type #{NAME} NAME yourself".freeze
    # The hash's first characters an answer shows, and the fewest --yes takes.
    SHOWN = 8
    # Api#counts' words, for what a reload registered and what keeps one out.
    COUNT_WORDS = { commands: "command", tools: "tool", hooks: "hook", annotations: "annotation", services: "service",
                    inits: "init task", toolkits: "toolkit", prompt_sections: "prompt section",
                    tool_sources: "tool source", peers: "peer", audiences: "audience", judgments: "judgment" }.freeze

    # @param engine [Engine] #reload_plugin, #session, #history? (CacheConfirm)
    def initialize(engine:)
      @engine = engine
    end

    # @param args [String] what follows /reload
    # @param confirm [Boolean] ask before a cache restart (a person at a UI;
    #   false with +user_ui+: a card's action, refused)
    # @param user_ui [Boolean] a person at a UI typed it
    # @return [Array(String, Symbol, Array<Symbol>, CacheConfirm::Confirm|nil)]
    #   the reply, :ok or :error, what changed (:commands: the session's
    #   command list; :plugin_warnings: a failure line went), and the
    #   confirm it asks for (nothing changed then)
    def run(args, confirm:, user_ui:)
      name, yes, hash = parse(args)
      return [USAGE, :error, [], nil] unless name
      return [REFUSED, :error, [], nil] unless user_ui
      # A person's line that may not ask is a card's action (the worker's
      # confirm? is interactive and no card).
      return [CARD_REFUSED, :error, [], nil] unless confirm

      outcome = @engine.reload_plugin(name, ask: lambda { |code_hash|
        next nil if !confirm || (yes && hash && code_hash.start_with?(hash))

        CacheConfirm.ask(line: "#{NAME} #{name}", cost: :full, changed: true, engine: @engine, kind: :reload, subject: name,
                         apply: "#{NAME} #{name} --yes #{short(code_hash)}")
      })
      answer(outcome)
    end

    private

    # [name, --yes given, the hash after it (downcased), nil for none]; a
    # nil name for words that aren't one name with an optional --yes [HASH].
    def parse(args)
      words = args.to_s.split
      flag = words.index { |word| CacheConfirm::YES_FLAGS.include?(word.downcase) }
      hash = nil
      if flag
        words.delete_at(flag)
        # A hash only beside a name: `/reload --yes cafebabe` names the bundle.
        hash = words.delete_at(flag).downcase if words.size == 2 && words[flag]&.match?(/\A\h{#{SHOWN},64}\z/)
      end
      name = words.first if words.size == 1 && !words.first.match?(%r{[/\\\0]}) && !%w[. ..].include?(words.first)
      [name, !flag.nil?, hash]
    end

    def answer(outcome)
      name = outcome.bundle
      case outcome.kind
      when :reloaded then [reloaded(outcome), :ok, changed(outcome), nil]
      when :same then ["#{name}: already running what is on disk (#{short(outcome.code_hash)})", :ok, [], nil]
      when :confirm then [[tools_line(outcome), outcome.confirm.text].join("\n"), :ok, [], outcome.confirm]
      else [refusal(outcome), :error, [], nil]
      end
    end

    def reloaded(outcome)
      head = if outcome.running
               "#{outcome.bundle} reloaded: #{short(outcome.running)} → #{short(outcome.code_hash)}"
             else
               "#{outcome.bundle} loaded (#{short(outcome.code_hash)}); its failure line goes"
             end
      lines = ["#{head}, #{registered(outcome.counts)}. From the next turn on."]
      lines << "But publishing its tools failed (#{outcome.trouble}): restart the session if a tool misbehaves." if outcome.trouble
      if outcome.tools_changed
        lines << "Its tools changed: the next turn declares them#{"; the prompt cache restarts once" if @engine.history?}."
      end
      lines.join("\n")
    end

    def changed(outcome)
      [(:commands if outcome.commands_changed), (:plugin_warnings if outcome.warnings_changed)].compact
    end

    # "2 commands, 1 tool, 3 hooks" (what it registers; "nothing" for none).
    def registered(counts)
      words = %i[commands tools hooks annotations].filter_map do |key|
        count = counts.fetch(key, 0).to_i
        "#{count} #{COUNT_WORDS[key]}#{"s" unless count == 1}" if count.positive?
      end
      words.empty? ? "it registers nothing" : words.join(", ")
    end

    # What the question is about: the new version's hash and its tools'
    # change, before CacheConfirm's cost and apply line.
    def tools_line(outcome)
      change = outcome.tools
      parts = []
      parts << "declares #{change.added.join(", ")}" unless change.added.empty?
      parts << "drops #{change.removed.join(", ")}" unless change.removed.empty?
      parts << "changes #{change.changed.join(", ")}" unless change.changed.empty?
      "#{outcome.bundle}'s version on disk (#{short(outcome.code_hash)}) #{parts.join("; ")}."
    end

    def refusal(outcome)
      name = outcome.bundle
      case outcome.kind
      when :no_plugins then "this session loads no plugins"
      when :unknown then "no bundle named #{name} is installed"
      when :no_plugin then "bundle #{name} has no plugin"
      when :removed then "#{name} was uninstalled after this session started: #{restart} to drop its plugin"
      when :not_at_start then "#{name} was installed after this session started: #{restart} to load it"
      when :out_of_scope
        whose = outcome.built ? "its version on disk has" : "it has"
        "#{name} can't reload yet (#{whose} #{outcome.detail.map { |key| plural(key) }.join(", ")}): #{restart}#{still(outcome)}"
      when :guard
        if outcome.detail == :failed_at_start
          return "#{name} is a required plugin that failed to load at this session's start: #{restart} to load it"
        end

        "#{name} is a guard (required: true or a fail-closed hook): #{restart} to update it#{still(outcome)}"
      when :dev_stale
        "#{name} not reloaded: its folder's manifest.yml names #{outcome.detail.join(", ")}, which the dev install " \
          "didn't link: run chi bundle install --dev PATH again, then #{NAME} #{name}#{still(outcome)}"
      when :failed
        "#{name} not reloaded: #{outcome.detail}#{" (#{outcome.location})" if outcome.location}#{still(outcome)}"
      else "#{name} not reloaded: #{outcome.detail}#{still(outcome)}"
      end
    end

    # "; still running 1a2b3c4d" (the version that keeps running), or
    # "; still not loaded" for a plugin that failed at the start.
    def still(outcome)
      outcome.running ? "; still running #{short(outcome.running)}" : "; still not loaded"
    end

    def restart
      id = @engine.session&.id
      "restart the session#{" (chi sessions restart #{id[0, 8]})" if id}"
    end

    def plural(key) = "#{COUNT_WORDS.fetch(key, key.to_s)}s"

    def short(hash) = hash.to_s[0, SHOWN]
  end
end
