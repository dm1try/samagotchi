# frozen_string_literal: true

require_relative "cache_confirm"
require_relative "plugin/kept_versions"
require_relative "plugin/trial_folder"

module Samagotchi
  # /reload: a bundle's plugin switched to other bytes from the next turn on
  # (Engine#reload_plugin, Plugin::Reload, whose outcome this words), or
  # what runs listed. The forms are ReloadCommand::Line's: NAME (what is
  # installed, plan A), NAME --from PATH (a trial from a bundle folder),
  # NAME --back and NAME --to HASH (a version this worker kept), NAME
  # [--to HASH] --save DIR (a version's files written out, Save), NAME
  # --list and bare /reload (Lists). When it can't, it says why and nothing
  # changed. A person's at a chi terminal or a web tab only (+user_ui+, as
  # /driver): chi send, an agent, a schedule, a plugin and a card's button
  # are refused, before any folder is read. A new version that changes a
  # declared tool restarts the prompt cache, so once the session has a
  # model reply it asks first (CacheConfirm, as /toolkit), and the bytes
  # it asked about are kept: `/reload NAME --to HASH --yes`, the one line
  # that applies after a question, loads exactly them (no folder or disk
  # is read again).
  class ReloadCommand
    # Its parts, required once the class is open (session_commands.rb
    # autoloads ReloadCommand: a part opening the class first would load
    # this file again).
    require_relative "reload_command/line"
    require_relative "reload_command/lists"
    require_relative "reload_command/save"

    NAME = "/reload"
    USAGE = Line::ERRORS[:usage]
    REFUSED = "only you reload a plugin, at a chi terminal or a web tab (not chi send, an agent or a schedule)"
    # A card's or a chi-ui block's button (a plugin's or the model's) never
    # reloads: it would skip the cache question.
    CARD_REFUSED = "a button doesn't reload a plugin: type #{NAME} NAME yourself".freeze
    # The hash's first characters an answer shows (and a question's line
    # names).
    SHOWN = 8
    # Api#counts' words, for what a reload registered and what keeps one out.
    COUNT_WORDS = { commands: "command", tools: "tool", hooks: "hook", annotations: "annotation", services: "service",
                    inits: "init task", toolkits: "toolkit", prompt_sections: "prompt section",
                    tool_sources: "tool source", peers: "peer", audiences: "audience", judgments: "judgment" }.freeze

    # The ways back from a version whose hook failed, for the first failure
    # line of that version (HookRoutes#plugin_hook_failed's also:), nil
    # when there is nowhere to go: --back's version, when this worker has
    # one, and the installed one, when the running version came from a
    # trial folder and the installed one loaded at this worker's start.
    # @param versions [Plugin::KeptVersions, nil]
    # @return [String, nil]
    def self.ways_back(versions, bundle)
      running = versions&.running(bundle) or return nil

      ways = []
      back = versions.last_good(bundle)
      ways << "`#{NAME} #{bundle} --back` loads #{back.code_hash[0, SHOWN]}" if back
      ways << "`#{NAME} #{bundle}` loads the installed one" if running.origin.kind == :folder && versions.start_version(bundle)
      return nil if ways.empty?

      "#{bundle}@#{running.code_hash[0, SHOWN]} is marked failed: #{ways.join("; ")}"
    end

    # Where a version came from, in an answer's words ("a trial from
    # /path", "the version this worker started on").
    # @param origin [Plugin::Origin, nil]
    def self.origin_words(origin)
      case origin&.kind
      when :start then "the version this worker started on"
      when :installed then "the installed one"
      when :dev then "the installed one (linked from #{origin.path})"
      when :folder then "a trial from #{origin.path}"
      else "of unknown origin"
      end
    end

    # @param engine [Engine] #reload_plugin, #plugin_versions, #session,
    #   #history? (CacheConfirm)
    def initialize(engine:)
      @engine = engine
    end

    # @param args [String] what follows /reload
    # @param confirm [Boolean] ask before a cache restart (a person at a UI;
    #   false with +user_ui+: a card's action, refused)
    # @param user_ui [Boolean] a person at a UI typed it
    # @return [Array(String, Symbol, Array<Symbol>, CacheConfirm::Confirm|nil)]
    #   the reply, :ok or :error, what changed (:commands: the session's
    #   command list; :plugin_warnings: a standing plugins line went), and
    #   the confirm it asks for (nothing changed then)
    def run(args, confirm:, user_ui:)
      line = Line.parse(args)
      return [Line::ERRORS.fetch(line.error), :error, [], nil] if line.error
      return [REFUSED, :error, [], nil] unless user_ui
      # A person's line that may not ask is a card's action (the worker's
      # confirm? is interactive and no card).
      return [CARD_REFUSED, :error, [], nil] unless confirm

      case line.form
      when :list_all then [Lists.new(engine: @engine).all, :ok, [], nil]
      when :list then Lists.new(engine: @engine).versions(line.name)
      when :save then Save.new(engine: @engine).call(line.name, line.path, line.prefix)
      else switch(line)
      end
    end

    private

    # :installed, :from, :back, :to.
    def switch(line)
      name = line.name
      from = nil
      if line.form == :from
        from, why = Line.expand(line.path, cwd: @engine.session&.working_directory)
        return [why, :error, [], nil] unless from
      end
      before = @engine.plugin_versions&.running(name)
      again = ran_before?(line)
      outcome = @engine.reload_plugin(name, ask: ask(line), from: from, back: line.form == :back,
                                            to: (line.prefix if line.form == :to))
      answer(outcome, line, before, again: again)
    end

    # Whether the version --back or --to loads ran in this worker before
    # (asked about only, it loads for the first time).
    def ran_before?(line)
      return true if line.form == :back
      return false unless line.form == :to

      found = @engine.plugin_versions&.matching(line.name, line.prefix) || []
      found.size == 1 && found.first.loaded?
    end

    # The question before a cache restart: never skipped but by `--to HASH
    # --yes` (the typed hash is the user's OK for those kept bytes).
    def ask(line)
      name = line.name
      lambda do |code_hash|
        next nil if line.form == :to && line.yes

        CacheConfirm.ask(line: "#{NAME} #{name}", cost: :full, changed: true, engine: @engine, kind: :reload, subject: name,
                         apply: "#{NAME} #{name} --to #{short(code_hash)} --yes")
      end
    end

    def answer(outcome, line, before, again:)
      case outcome.kind
      when :reloaded then [reloaded(outcome, line, before, again), :ok, changed(outcome), nil]
      when :same then [same(outcome, line), :ok, [], nil]
      when :confirm then [[tools_line(outcome, line), outcome.confirm.text].join("\n"), :ok, [], outcome.confirm]
      when :no_back then [no_back(outcome.bundle), :error, [], nil]
      when :no_match then [no_match(outcome, line), :error, [], nil]
      when :folder then [folder_refusal(outcome), :error, [], nil]
      else [refusal(outcome, line), :error, [], nil]
      end
    end

    def same(outcome, line)
      return "#{outcome.bundle}: already running what is on disk (#{short(outcome.code_hash)})" if line.form == :installed

      "#{outcome.bundle}: already running that version (#{short(outcome.code_hash)}, #{self.class.origin_words(outcome.origin)})"
    end

    def reloaded(outcome, line, before, again)
      lines = ["#{head(outcome, line, before, again)}, #{registered(outcome.counts)}. From the next turn on."]
      unless outcome.differs.empty?
        lines << "Its folder's manifest.yml also differs in #{outcome.differs.join(", ")}: not part of the trial " \
                 "(only the plugin's code is tried)."
      end
      lines << "But publishing its tools failed (#{outcome.trouble}): restart the session if a tool misbehaves." if outcome.trouble
      if outcome.tools_changed
        lines << "Its tools changed: the next turn declares them#{"; the prompt cache restarts once" if @engine.history?}."
      end
      lines.join("\n")
    end

    # A2's head for plain /reload NAME; NAME@hash, where from, and what ran
    # before for B's forms.
    def head(outcome, line, before, again)
      if line.form == :installed
        return "#{outcome.bundle} reloaded: #{short(outcome.running)} → #{short(outcome.code_hash)}" if outcome.running

        return "#{outcome.bundle} loaded (#{short(outcome.code_hash)}); its failure line goes"
      end

      words = self.class.origin_words(outcome.origin)
      now = "#{outcome.bundle}@#{short(outcome.code_hash)}"
      now = if line.form == :from then "#{now}, #{words}"
            elsif again then "#{now} again (#{words})"
            else "#{now} (#{words})"
            end
      "#{now}; was #{was(outcome, before)}"
    end

    def was(outcome, before)
      return "not loaded (its failure line goes)" unless outcome.running
      return short(outcome.running) unless before&.code_hash == outcome.running

      "#{short(outcome.running)}, #{self.class.origin_words(before.origin)}"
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
    def tools_line(outcome, line)
      change = outcome.tools
      parts = []
      parts << "declares #{change.added.join(", ")}" unless change.added.empty?
      parts << "drops #{change.removed.join(", ")}" unless change.removed.empty?
      parts << "changes #{change.changed.join(", ")}" unless change.changed.empty?
      which = case line.form
              when :installed then "version on disk"
              when :from then "version in #{outcome.origin&.path}"
              else "kept version"
              end
      "#{outcome.bundle}'s #{which} (#{short(outcome.code_hash)}) #{parts.join("; ")}."
    end

    def no_back(name)
      "this worker has no earlier good version of #{name}: `#{NAME} #{name}` loads the installed one, " \
        "`#{NAME} #{name} --from PATH` tries a folder"
    end

    # --to HASH named no one version that can load: why, with the list.
    def no_match(outcome, line)
      name = outcome.bundle
      why = case outcome.detail
            when :none then "no version of #{name} this worker kept starts with #{line.prefix}"
            when :several then "more than one version of #{name} starts with #{line.prefix}: type more of its hash"
            when :refused then "version #{short(outcome.code_hash)} of #{name} was refused, so it holds nothing to load"
            else "version #{short(outcome.code_hash)} of #{name} dropped its bytes (this worker keeps " \
                 "#{Plugin::KeptVersions::KEEP} besides the one it started on, the running one and --back's)"
            end
      [why, Lists.new(engine: @engine).versions_text(name)].compact.join("\n")
    end

    # A trial folder that isn't tried (Plugin::TrialFolder::Refusal), and
    # the version that keeps running.
    def folder_refusal(outcome)
      name = outcome.bundle
      refusal = outcome.detail
      path = refusal.path
      why = case refusal.kind
            when :no_folder then "there is no folder #{path}"
            when :no_manifest then "the folder has no manifest.yml (#{path})"
            when :manifest then "its manifest.yml doesn't read (#{path}: #{refusal.detail})"
            when :other_bundle then "that folder is bundle #{refusal.detail} (#{path})"
            when :installed_copy then "#{path} is the installed copy: `#{NAME} #{name}` loads it"
            when :no_plugin then "its manifest.yml names no plugin: (#{path})"
            when :too_new then refusal.detail
            else "#{refusal.detail} (#{path})"
            end
      "#{name} not tried: #{why}#{still(outcome)}"
    end

    def refusal(outcome, line)
      name = outcome.bundle
      case outcome.kind
      when :no_plugins then "this session loads no plugins"
      when :unknown then unknown(name, line)
      when :no_plugin then "bundle #{name} has no plugin"
      when :removed then "#{name} was uninstalled after this session started: #{restart} to drop its plugin"
      when :not_at_start then "#{name} was installed after this session started: #{restart} to load it"
      when :out_of_scope
        whose = if !outcome.built then "it has"
                elsif line.form == :installed then "its version on disk has"
                else "that version has"
                end
        "#{name} can't reload yet (#{whose} #{outcome.detail.map { |key| plural(key) }.join(", ")}): #{restart}#{still(outcome)}"
      when :guard then guard(outcome)
      when :dev_stale
        "#{name} not reloaded: its folder's manifest.yml names #{outcome.detail.join(", ")}, which the dev install " \
          "didn't link: run chi bundle install --dev PATH again, then #{NAME} #{name}#{still(outcome)}"
      when :failed
        "#{name} not reloaded: #{outcome.detail}#{" (#{outcome.location})" if outcome.location}#{still(outcome)}"
      else "#{name} not reloaded: #{outcome.detail}#{still(outcome)}"
      end
    end

    def unknown(name, line)
      return "no bundle named #{name} is installed" unless line.form == :from

      "only an installed bundle can be tried, and no bundle named #{name} is installed: " \
        "chi bundle install --dev PATH, then a new session"
    end

    def guard(outcome)
      name = outcome.bundle
      case outcome.detail
      when :failed_at_start then "#{name} is a required plugin that failed to load at this session's start: #{restart} to load it"
      when Plugin::TrialFolder::Refusal
        "#{name} not tried: its folder's manifest.yml marks the plugin required: true (a guard), which only a start " \
          "loads: install it, then #{restart}#{still(outcome)}"
      else "#{name} is a guard (required: true or a fail-closed hook): #{restart} to update it#{still(outcome)}"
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
