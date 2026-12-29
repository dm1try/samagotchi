# frozen_string_literal: true

require_relative "cache_confirm"
require_relative "installed_bundles"
require_relative "paths"
require_relative "peer_mailbox"
require_relative "plugin/kept_versions"
require_relative "plugin/reload"
require_relative "plugin/reload_words"
require_relative "plugin/secrets"
require_relative "plugin/trial_folder"
require_relative "session_bundles"

module Samagotchi
  # /reload: a bundle's plugin switched to other bytes from the next turn on
  # (Engine#reload_plugin, Plugin::Reload, whose outcome this words), or
  # what runs listed. The forms are ReloadCommand::Line's: NAME (what is
  # installed, plan A), NAME --from PATH (a trial from a bundle folder),
  # NAME --back and NAME --to HASH (a version this worker kept), NAME
  # [--to HASH] --save DIR (a version's files written out, Save), NAME
  # --list and bare /reload (Lists), NAME --out (a test bundle taken out:
  # a bundle folder that is not installed, loaded with --from, plan J1). When it can't, it says why and nothing
  # changed. A person's at a chi terminal or a web tab only (+user_ui+, as
  # /driver): chi send, an agent, a schedule, a plugin and a card's button
  # are refused, before any folder is read. A new version that changes a
  # declared tool or a prompt section's text restarts the prompt cache, so
  # once the session has a model reply it asks first (CacheConfirm, as
  # /toolkit; one question for both), and the bytes
  # it asked about are kept: `/reload NAME --to HASH --yes`, the one line
  # that applies after a question, loads exactly them (no folder or disk
  # is read again). A switch also puts its answer into the session as a
  # context note from plugins, for the model (Engine#plugin_note).
  class ReloadCommand
    # Its parts, required once the class is open (session_commands.rb
    # autoloads ReloadCommand: a part opening the class first would load
    # this file again).
    require_relative "reload_command/line"
    require_relative "reload_command/lists"
    require_relative "reload_command/save"

    NAME = Plugin::ReloadWords::NAME
    USAGE = Line::ERRORS[:usage]
    REFUSED = "only you reload a plugin, at a chi terminal or a web tab (not chi send, an agent or a schedule); " \
              "an agent asks with the plugin_reload tool"
    # A card's or a chi-ui block's button (a plugin's or the model's) never
    # reloads: it would skip the cache question.
    CARD_REFUSED = "a button doesn't reload a plugin: type #{NAME} NAME yourself".freeze
    SHOWN = Plugin::ReloadWords::SHOWN
    # Api#counts' words, for what a reload registered and what keeps one out.
    COUNT_WORDS = Plugin::ReloadWords::COUNT_WORDS

    # @param engine [Engine] #reload_plugin, #plugin_runtime (what runs),
    #   #session, #history? (CacheConfirm), #plugin_note (a switch's note)
    def initialize(engine:)
      @engine = engine
    end

    # @param args [String] what follows /reload
    # @param confirm [Boolean] ask before a cache restart (a person at a UI;
    #   false with +user_ui+: a card's action, refused)
    # @param user_ui [Boolean] a person at a UI typed it
    # @param asked_by [Symbol, nil] :agent for the line the worker runs at a
    #   turn's end for the agent's approved switch (plan D): the worker
    #   writes its note, so this writes none
    # @return [Array(String, Symbol, Array<Symbol>, CacheConfirm::Confirm|nil)]
    #   the reply, :ok or :error, what changed (:commands: the session's
    #   command list; :plugin_warnings: a standing plugins line went), and
    #   the confirm it asks for (nothing changed then)
    def run(args, confirm:, user_ui:, asked_by: nil)
      @asked_by = asked_by
      line = Line.parse(args)
      return [Line::ERRORS.fetch(line.error), :error, [], nil] if line.error
      return [REFUSED, :error, [], nil] unless user_ui
      # A person's line that may not ask is a card's action (the worker's
      # confirm? is interactive and no card).
      return [CARD_REFUSED, :error, [], nil] unless confirm

      case line.form
      when :list_all then [Lists.new(runtime: runtime).all, :ok, [], nil]
      when :list then Lists.new(runtime: runtime).versions(line.name)
      when :save then Save.new(runtime: runtime, cwd: @engine.session&.working_directory).call(line.name, line.path, line.prefix)
      else switch(line)
      end
    end

    # The answer for +outcome+ (a refusal, :same) of +line+'s form in the
    # agent's words (Plugin::AgentSwitch, its plugin_reload): a form it may
    # ask for is named as its call (ReloadWords.way), a restart as the
    # user's. Only this sets @agent; a line the worker runs for the agent
    # (+asked_by+ :agent) is shown on a person's row, so it keeps a
    # person's words.
    # @return [String]
    def words(outcome, line)
      @agent = true
      answer(outcome, line, nil, again: false).first
    end

    private

    def runtime = @engine.plugin_runtime

    # Whether the session started without +name+ and nothing brought it in.
    def left_out?(name) = runtime&.left_out?(name) || false

    # Whether +name+ has no standing on disk: a test bundle's name (plan J1).
    def test_bundle?(name) = InstalledBundles.standing(name).nil?

    def origin_words(origin, name) = Plugin::ReloadWords.origin_words(origin, installed: !test_bundle?(name))

    def versions = runtime&.versions

    # A form of +name+ as the reader asks for it: a person's /reload line,
    # or the agent's plugin_reload call (#words).
    def way(name, form, **) = Plugin::ReloadWords.way(name, form, agent: @agent == true, **)

    # :installed, :from, :back, :to, :out.
    def switch(line)
      name = line.name
      from = nil
      if line.form == :from
        from, why = Line.expand(line.path, cwd: @engine.session&.working_directory)
        return [why, :error, [], nil] unless from
      end
      before = versions&.running(name)
      # Read before the build: a plugin's register may make it (ctx.data_dir).
      @was_out = left_out?(name)
      @data_there = test_bundle?(name) && File.directory?(Paths.plugin_data_dir(name))
      @secrets_there = @data_there && stored_secrets?(name)
      again = ran_before?(line)
      earlier = earlier_question?(line)
      outcome = @engine.reload_plugin(name, ask: ask(line), from: from, back: line.form == :back,
                                            to: (line.prefix if line.form == :to), out: line.form == :out,
                                            by: @asked_by == :agent ? :agent : :user)
      answer(outcome, line, before, again: again, earlier: earlier).tap do |reply|
        # The model is told what the user got (Engine#plugin_note); an out counts as a switch.
        note = { reloaded: Plugin::ReloadWords::SWITCH_NOTE, out: Plugin::ReloadWords::OUT_NOTE }[outcome.kind]
        @engine.plugin_note("#{reply.first}\n#{note}") if note && @asked_by != :agent
      end
    end

    # Whether `--to HASH --yes` applies an earlier question: one was about
    # that version once, and it isn't the open one (it applies all the
    # same: the typed hash is the OK). Nothing to say for a version no
    # question was about.
    def earlier_question?(line)
      return false unless line.form == :to && line.yes

      found = versions&.matching(line.name, line.prefix) || []
      found.size == 1 && found.first.was_asked && !found.first.asked
    end

    # Whether the version --back or --to loads ran in this worker before
    # (asked about only, it loads for the first time).
    def ran_before?(line)
      return true if line.form == :back
      return false unless line.form == :to

      found = versions&.matching(line.name, line.prefix) || []
      found.size == 1 && found.first.loaded?
    end

    # The question before a cache restart: never skipped but by `--to HASH
    # --yes` (the typed hash is the user's OK for those kept bytes) and an
    # out's `--out --yes` (its own line: an out has no hash).
    def ask(line)
      name = line.name
      lambda do |code_hash|
        next nil if %i[to out].include?(line.form) && line.yes
        if line.form == :out
          next CacheConfirm.ask(line: "#{NAME} #{name} --out", cost: :full, changed: true, engine: @engine, kind: :out,
                                subject: name, apply: "#{NAME} #{name} --out --yes")
        end

        CacheConfirm.ask(line: "#{NAME} #{name}", cost: :full, changed: true, engine: @engine, kind: :reload, subject: name,
                         apply: "#{NAME} #{name} --to #{short(code_hash)} --yes")
      end
    end

    def answer(outcome, line, before, again:, earlier: false)
      case outcome.kind
      when :reloaded then [[reloaded(outcome, line, before, again, earlier), *peer_lines(outcome)].join("\n"), :ok, changed(outcome), nil]
      when :out then [[went_out(outcome), *peer_lines(outcome)].join("\n"), :ok, changed(outcome), nil]
      when :same then [same(outcome, line), :ok, [], nil]
      when :confirm then [[change_line(outcome, line), outcome.confirm.text].join("\n"), :ok, [], outcome.confirm]
      when :no_back then [no_back(outcome.bundle), :error, [], nil]
      when :no_match then [no_match(outcome, line), :error, [], nil]
      when :folder then [folder_refusal(outcome), :error, [], nil]
      else [refusal(outcome, line), :error, [], nil]
      end
    end

    def same(outcome, line)
      return "#{outcome.bundle}: already running what is on disk (#{short(outcome.code_hash)})" if line.form == :installed

      "#{outcome.bundle}: already running that version (#{short(outcome.code_hash)}, #{origin_words(outcome.origin, outcome.bundle)})"
    end

    def reloaded(outcome, line, before, again, earlier)
      return came_in(outcome, again, earlier) if test_bundle?(outcome.bundle) && outcome.running.nil?
      return brought_in(outcome, earlier) if @was_out
      return installed_since(outcome, earlier) if outcome.since

      head = head(outcome, line, before, again)
      head = "#{head} (from an earlier question)" if earlier
      lines = ["#{head}, #{registered(outcome.counts)}. From the next turn on."]
      lines << differs_line(outcome)
      lines << only_out(outcome.bundle) if only_out?(outcome)
      lines.concat(after_switch_lines(outcome)).compact.join("\n")
    end

    # A bundle the session started without (SessionBundles) that came in: a
    # part of the session from now on, its settings those of the start.
    def brought_in(outcome, earlier)
      name = outcome.bundle
      head = "#{name}@#{short(outcome.code_hash)} is in this session from now on, the installed version"
      head = "#{head} (from an earlier question)" if earlier
      ["#{head}: #{registered(outcome.counts)}. From the next turn on.", index_line(outcome), *after_switch_lines(outcome)]
        .compact.join("\n")
    end

    # A tool or prompt text change rebuilt the prompt: its memory index
    # lists the bundle's memories then (nil), else later.
    def index_line(outcome)
      return nil if outcome.tools_changed || outcome.prompt_changed || !memories?(outcome.bundle)

      "Its memories can be read now (memory_read); the prompt's memory index lists them after a restart, or sooner " \
        "when the prompt is rebuilt."
    end

    # A bundle installed after this session started that came in (plan J2):
    # NAME@hash is in, what it registers, and what of it waits for a
    # restart: its settings (config.yml's bundles: is read once, at the
    # start) and, unless a tool change rebuilt the prompt, its memories'
    # lines in the prompt's memory index (the files read at once). Its rules
    # need nothing (GuardrailWiring#rules reads every installed bundle's
    # again when one changed), and a plugin with a toolkit is refused whole.
    def installed_since(outcome, earlier)
      name = outcome.bundle
      head = "#{name}@#{short(outcome.code_hash)} is in, the installed version (installed after this session started)"
      head = "#{head} (from an earlier question)" if earlier
      waits = "Its settings wait for a restart (this session keeps what config.yml held at its start)."
      waits = [waits, index_line(outcome)].compact.join(" ")
      ["#{head}: #{registered(outcome.counts)}. From the next turn on.", waits, *after_switch_lines(outcome)].join("\n")
    end

    # Whether +name+'s installed record lists a memory file: the record's
    # files are the memories the install copied (MemoryBundle::MemoryFiles:
    # files: lists them, else every *.md but README and the like).
    def memories?(name)
      InstalledBundles.standing(name)&.record&.files&.keys&.any? { |key| key.end_with?(".md") } || false
    end

    # A version of a bundle uninstalled since, from its start or an install,
    # runs (--back or --to after a trial): only --out reaches it now.
    def only_out?(outcome) = test_bundle?(outcome.bundle) && outcome.origin && outcome.origin.kind != :folder

    def only_out(name) = "#{name} was uninstalled after this session started: `#{way(name, :out)}` takes its plugin out"

    # A test bundle that came in (nothing of it ran): NAME@hash is in, where
    # from, what it registers and the way out; what it doesn't load, the
    # data its name already has, and (its first coming in, also through a
    # question's --to HASH --yes) the sandbox road.
    def came_in(outcome, again, earlier)
      name = outcome.bundle
      head = "#{name}@#{short(outcome.code_hash)} is in#{" again" if again}, #{origin_words(outcome.origin, name)}"
      head = "#{head} (from an earlier question)" if earlier
      lines = ["#{head}: #{registered(outcome.counts)}. #{NAME} #{name} --out takes it out", differs_line(outcome)]
      unless again
        if @data_there
          lines << "Its data folder #{Paths.plugin_data_dir(name)} is there already: it reads what a bundle named #{name} left there."
        end
        if @secrets_there
          lines << "A bundle named #{name} stored secrets there too (ctx.secrets: tokens, a sign-in's): this one can read them."
        end
        # The agent's switch (plan D): its answer becomes the agent's note,
        # which says "the user", never "you".
        whose = @asked_by == :agent ? "the user's" : "your"
        lines << "It runs in this session with #{whose} rights and config: `chi bundle try #{outcome.origin&.path}` runs a " \
                 "bundle in a sandbox with a cost cap."
      end
      lines.concat(after_switch_lines(outcome)).compact.join("\n")
    end

    # Whether +name+'s secrets folder (Plugin::Secrets::FileStore, in its
    # data folder) holds a value: its file names only, never a value.
    def stored_secrets?(name) = Plugin::Secrets.stored?(name)

    # The folder's other manifest keys (Outcome#differs), nil for none.
    def differs_line(outcome)
      return nil if outcome.differs.empty?

      keys = outcome.differs.join(", ")
      if test_bundle?(outcome.bundle)
        return "Its folder's manifest.yml also has #{keys}: a test bundle loads only the plugin's code."
      end

      "Its folder's manifest.yml also differs in #{keys}: not part of the trial (only the plugin's code is tried)."
    end

    # What the switch did beyond the swap: publishing that failed, and the
    # cache restart a changed tool or prompt text costs (said once); the
    # files its code names in a require_relative (a hint).
    def after_switch_lines(outcome)
      lines = []
      if (audiences = outcome.audiences)
        if audiences.detached == 1
          lines << "1 person following this session sees their page draw again."
        elsif audiences.detached > 1
          lines << "#{audiences.detached} people following this session see their page draw again."
        end
        if audiences.dropped
          lines << "It has no participant view now: invited people can't follow this session or send turns until a version with one runs."
        end
      end
      lines.concat(Array(outcome.judgments&.changed).map do |name|
        "Its judgment #{name} asks new questions from now on; chi judgments ls counts them as a new digest."
      end)
      if (services = outcome.services)
        names = services.started.map { |name| name.split(":", 2).last }
        stopped = services.stopped.map { |name| name.split(":", 2).last }
        if names.empty?
          lines << "Its #{service_word(stopped)} #{stopped.size == 1 ? "was" : "were"} stopped." unless stopped.empty?
        else
          fresh = "Its #{service_word(names)} start#{"s" if names.size == 1} fresh"
          old = "the old version's #{stopped.size == 1 ? "was" : "were"} stopped" unless stopped.empty?
          lines << "#{fresh}#{"; #{old}" if old}."
        end
      end
      if (inits = outcome.inits)
        unless inits.started.empty?
          lines << "Its setup runs#{" again" if outcome.running}: #{inits.started.join(", ")}."
        end
        lines << "Its setup was stopped: #{inits.replaced.join(", ")}." unless inits.replaced.empty?
      end
      lines << "But a step after the switch failed (#{outcome.trouble}): restart the session if a tool misbehaves." if outcome.trouble
      restart = ("; the prompt cache restarts once" if (outcome.tools_changed || outcome.prompt_changed || outcome.kit) && @engine.history?)
      if outcome.tools_changed
        lines << "Its tools changed: the next turn declares them#{restart unless outcome.prompt_changed}."
      end
      lines << "Its prompt text changed (#{prompt_now(outcome.prompt)}): the next turn's prompt is rebuilt#{restart}." if outcome.prompt_changed
      lines << "This session's toolkit changed: the next turn's prompt is rebuilt#{restart}." if outcome.kit
      lines << helpers_line(outcome.bundle)
      has_kits = outcome.kit || outcome.counts.to_h.fetch(:toolkits, 0).positive?
      lines << "Delegates and children keep the kits they started with." if has_kits && running_children?
      lines.compact
    end

    def running_children?
      session = @engine.session
      return false unless session

      Tools::Delegate.running_children(session.id, state_dir: @engine.session_state_dir).any?
    rescue SessionPaths::InvalidId, SystemCallError, IOError, JSON::ParserError, EncodingError
      false
    end

    # The files the version now running names in a literal require_relative
    # (Loader::Source#relative_requires; the plugin's text, so only plain
    # paths show: ReloadWords.helper_names): Ruby keeps the first copy it
    # loaded of each. Nil for none.
    def helpers_line(name)
      names = Plugin::ReloadWords.helper_names(runtime&.record(name)&.source&.relative_requires) or return nil

      "Its code names #{names} in a require_relative: a second load in this worker keeps the first copy of a file " \
        "loaded that way (a restart loads it fresh)."
    end

    # Each changed section's name and size now, for the answer the agent
    # reads too (plan D: the card shows no section's text): "teach: 412
    # characters, old: gone".
    def prompt_now(prompt)
      sizes = (prompt.added + prompt.changed + prompt.dropped).sort_by(&:name)
      sizes.map { |size| "#{size.name}: #{size.after ? "#{characters(size.after)} characters" : "gone"}" }.join(", ")
    end

    # A test bundle taken out: what went, and the way back in.
    def went_out(outcome)
      name = outcome.bundle
      gone = registered(outcome.counts)
      gone = if gone == "it registers nothing"
               "it registered nothing"
             else
               "its #{gone} #{gone.match?(/\A1 [\w ]+\z/) ? "is" : "are"} gone"
             end
      back = versions&.last_good(name)
      again = if back&.code_hash == outcome.running then "#{NAME} #{name} --back loads it again"
              else "#{NAME} #{name} --to #{short(outcome.running)} loads it again"
              end
      lines = ["#{name} is out (was #{short(outcome.running)}): #{gone}. #{again}"]
      lines << "But a step after the switch failed (#{outcome.trouble}): restart the session if a tool misbehaves." if outcome.trouble
      restart = ("; the prompt cache restarts once" if (outcome.tools_changed || outcome.prompt_changed || outcome.kit) && @engine.history?)
      if outcome.tools_changed
        lines << "Its tools are no longer declared from the next turn on#{restart unless outcome.prompt_changed}."
      end
      lines << "Its prompt text is gone: the next turn's prompt is rebuilt#{restart}." if outcome.prompt_changed
      lines << "This session's toolkit changed: the next turn's prompt is rebuilt#{restart}." if outcome.kit
      if (services = outcome.services) && services.stopped.any?
        names = services.stopped.map { |name| name.split(":", 2).last }
        lines << "Its #{service_word(names)} #{names.size == 1 ? "was" : "were"} stopped."
      end
      if (inits = outcome.inits) && inits.replaced.any?
        lines << "Its setup was stopped: #{inits.replaced.join(", ")}."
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

      words = origin_words(outcome.origin, outcome.bundle)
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

      "#{short(outcome.running)}, #{origin_words(before.origin, outcome.bundle)}"
    end

    def changed(outcome)
      [(:commands if outcome.commands_changed), (:plugin_warnings if outcome.warnings_changed)].compact
    end

    # "2 commands, 1 tool, 3 hooks, 1 toolkit" (what it registers, in
    # COUNT_WORDS order; "nothing" for none). Every key +counts+ holds that
    # has a COUNT_WORDS entry, so services, init tasks, toolkits, tool
    # sources, audiences and judgments show too.
    def registered(counts)
      words = COUNT_WORDS.keys.filter_map do |key|
        count = counts.fetch(key, 0).to_i
        "#{count} #{COUNT_WORDS[key]}#{"s" unless count == 1}" if count.positive?
      end
      words.empty? ? "it registers nothing" : words.join(", ")
    end

    def service_word(names)
      "#{names.size == 1 ? "service" : "services"} #{names.join(", ")}"
    end

    def peer_lines(outcome)
      change = outcome.peers
      return [] unless change

      dropped = change.dropped.map do |peer|
        line = "Peer #{peer.name} is no longer declared"
        line = "#{line}; this session's pairing with #{PeerMailbox.label(peer.name)} stays" if peer.paired
        if peer.waiting.positive?
          plural = peer.waiting == 1 ? "message waits" : "messages wait"
          line = "#{line}; #{peer.waiting} #{plural}"
        end
        "#{line}; its messages are refused as undeclared until a version declares #{peer.name} again."
      end
      added = change.added.map do |name|
        "Peer #{name} is declared now: its messages become notes and may wake chi (peer.turns)."
      end
      dropped + added
    end

    # What the question is about: the new version's hash, its tools' change
    # and its prompt texts' (sizes in characters), before CacheConfirm's
    # cost and apply line.
    def change_line(outcome, line)
      change = outcome.tools || Plugin::Reload::ToolChange.new(added: [], removed: [], changed: [])
      prompt = outcome.prompt
      if line.form == :out
        gone = [(change.removed.join(", ") unless change.removed.empty?),
                (sections_words("its", prompt.dropped, sizes: false) if prompt)].compact
        return "Taking #{outcome.bundle} out (#{short(outcome.running)}) drops #{gone.join(" and ")}."
      end

      parts = []
      parts << "declares #{change.added.join(", ")}" unless change.added.empty?
      parts << "drops #{change.removed.join(", ")}" unless change.removed.empty?
      parts << "changes #{change.changed.join(", ")}" unless change.changed.empty?
      if prompt
        parts << "adds #{sections_words(nil, prompt.added)}" unless prompt.added.empty?
        parts << "drops #{sections_words("its", prompt.dropped, sizes: false)}" unless prompt.dropped.empty?
        parts << "changes #{sections_words("its", prompt.changed)}" unless prompt.changed.empty?
      end
      parts << Toolkit::ChangeWords.resolved(outcome.kit&.before, outcome.kit&.after) if outcome.kit

      which = case line.form
              when :installed then "version on disk"
              when :from then "version in #{outcome.origin&.path}"
              else "kept version"
              end
      ["#{outcome.bundle}'s #{which} (#{short(outcome.code_hash)}) #{parts.join("; ")}.", differs_line(outcome)]
        .compact.join("\n")
    end

    # "its prompt section picks (1,870 → 1,902 characters)", "prompt
    # sections a (12 characters), b (40 characters)" (Plugin::Reload::SectionSize).
    def sections_words(whose, sizes_of, sizes: true)
      named = sizes_of.map { |size| sizes ? "#{size.name} (#{section_size(size)})" : size.name }
      [whose, "prompt section#{"s" if named.size > 1}", named.join(", ")].compact.join(" ")
    end

    # "1,870 → 1,902 characters"; the size now alone for an added section
    # or a running one whose text did not read.
    def section_size(size)
      now = "#{characters(size.after)} characters"
      size.before ? "#{characters(size.before)} → #{now}" : now
    end

    def characters(count) = count.to_s.reverse.scan(/\d{1,3}/).join(",").reverse

    def no_back(name)
      if test_bundle?(name)
        return "this worker has no earlier good version of #{name}: `#{way(name, :from)}` loads a folder"
      end

      "this worker has no earlier good version of #{name}: `#{way(name, :installed)}` loads the installed one, " \
        "`#{way(name, :from)}` tries a folder"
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
      [why, Lists.new(runtime: runtime).versions_text(name)].compact.join("\n")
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
            when :installed_copy then "#{path} is the installed copy: `#{way(name, :installed)}` loads it"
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
      when :reserved then "#{name} is one of chi's own names: no plugin loads under it"
      when :out_installed
        return "#{name} is installed: `#{way(name, :installed)}` loads the installed one" if outcome.detail == :trial

        "#{name} is installed: chi bundle uninstall #{name}, then #{restart}"
      when :unknown then unknown(name, line)
      when :no_plugin then "bundle #{name} has no plugin"
      when :removed then removed(outcome)
      when :not_at_start
        return "#{name} is out of this session: `#{@agent ? way(name, :installed) : "/bundle #{name}"}` loads it" if left_out?(name)

        "#{name} was installed after this session started: `#{way(name, :installed)}` loads it, or #{restart}"
      when :out_of_scope
        if left_out?(name)
          return "#{name} is out of this session and can't load on the fly (it has " \
                 "#{outcome.detail.map { |key| plural(key) }.join(", ")}): #{start_with(name)}"
        end
        if outcome.since
          return "#{name} was installed after this session started and can't load on the fly (its version on disk has " \
                 "#{outcome.detail.map { |key| plural(key) }.join(", ")}): #{restart} to load it"
        end
        if outcome.built && test_bundle?(name)
          return "#{name} can't be loaded on the fly yet (it has #{outcome.detail.map { |key| plural(key) }.join(", ")}): " \
                 "install it and start a new session#{still(outcome)}"
        end

        whose = if !outcome.built then "it has"
                elsif line.form == :installed then "its version on disk has"
                else "that version has"
                end
        "#{name} can't reload yet (#{whose} #{outcome.detail.map { |key| plural(key) }.join(", ")}): #{restart}#{still(outcome)}"
      when :guard then guard(outcome)
      when :declined
        if outcome.detail.is_a?(Hash) && outcome.detail[:new]
          source = case line.form
                   when :installed then "version on disk"
                   when :from then "version in #{outcome.origin&.path}"
                   else "kept version"
                   end
          "#{name}'s #{source} (#{short(outcome.code_hash)}) can't be loaded on the fly: " \
            "it says \"#{outcome.detail[:why]}\". " \
            "Install it and restart the session. Nothing changed."
        else
          "#{name} can't be reloaded on the fly: it says \"#{outcome.detail}\". Restart the session to load a new version. Nothing changed."
        end
      when :check_refused
        "#{name} refused the reload: #{outcome.detail}. Nothing changed."
      when :check_timeout
        "#{name} didn't answer its reload check in #{outcome.detail} s. Nothing changed."
      when :check_error
        "#{name}'s reload check failed: #{outcome.detail}. Nothing changed."
      when :refused then "#{name} not reloaded: #{outcome.detail}#{still(outcome)}"
      when :dev_stale
        "#{name} not reloaded: its folder's manifest.yml names #{outcome.detail.join(", ")}, which the dev install " \
          "didn't link: run chi bundle install --dev PATH again, then #{way(name, :installed)}#{still(outcome)}"
      when :failed
        verb = if line.form == :out then "not taken out"
               elsif (test_bundle?(name) || outcome.since) && !outcome.running then "not loaded"
               else "not reloaded"
               end
        "#{name} #{verb}: #{outcome.detail}#{" (#{outcome.location})" if outcome.location}#{still(outcome)}"
      else "#{name} not reloaded: #{outcome.detail}#{still(outcome)}"
      end
    end

    # A plugin uninstalled since this session started that runs from its
    # start or an install (plan J2): --out takes it out (+detail+ :out), or
    # why it stays until a restart (a guard, kinds out of the first scope).
    def removed(outcome)
      name = outcome.bundle
      case outcome.detail
      when :out then only_out(name)
      when :guard then "#{name} was uninstalled after this session started and is a guard: #{restart} to drop its plugin"
      when Array
        "#{name} was uninstalled after this session started and has #{outcome.detail.map { |key| plural(key) }.join(", ")}, " \
          "which don't go on the fly: #{restart} to drop its plugin"
      else "#{name} was uninstalled after this session started: #{restart} to drop its plugin"
      end
    end

    # A name with no standing that no form here can reach: nothing of it
    # runs (or, for plain /reload NAME, a test bundle of it does).
    def unknown(name, line)
      if line.form == :installed && runtime&.record(name)
        return "no bundle named #{name} is installed: #{name} runs as a test bundle (`#{way(name, :from)}` " \
               "loads a new version of it, `#{way(name, :out)}` takes it out)"
      end
      return "no bundle named #{name} is installed, and this worker kept no version of it" if %i[back to].include?(line.form)
      return "#{name} is not loaded in this worker" if line.form == :out

      "no bundle named #{name} is installed"
    end

    # How a bundle that is out comes in when nothing brings it in on the
    # fly: a restart loads one that must load by now (an upgrade made it a
    # guard); any other stays on the session's saved list.
    def start_with(name)
      SessionBundles.refusal(name) ? "#{restart} to load it" : "start a new session with --bundle #{name}"
    end

    def guard(outcome)
      name = outcome.bundle
      if left_out?(name)
        return "#{name} is out of this session and is a guard (required: true or a fail-closed hook), which only a start " \
               "loads: #{start_with(name)}"
      end
      if outcome.since
        # Installed after the start (plan J2), its manifest's required: true
        # or the version on disk's fail-closed hook: nothing of it ran.
        return "#{name} was installed after this session started and is a guard (required: true or a fail-closed hook): " \
               "#{restart} to load it"
      end

      case outcome.detail
      when :failed_at_start then "#{name} is a required plugin that failed to load at this session's start: #{restart} to load it"
      when Plugin::TrialFolder::Refusal
        "#{name} not tried: its folder's manifest.yml marks the plugin required: true (a guard), which only a start " \
          "loads: install it, then #{restart}#{still(outcome)}"
      else
        if test_bundle?(name) && !outcome.running
          return "#{name} not loaded: it has a fail-closed hook (a guard), which never comes in on the fly: install it " \
                 "and start a new session"
        end

        "#{name} is a guard (required: true or a fail-closed hook): #{restart} to update it#{still(outcome)}"
      end
    end

    # "; still running 1a2b3c4d" (the version that keeps running), or
    # "; still not loaded" for a plugin that failed at the start (nothing
    # for a test bundle of which nothing runs: the answer says "not loaded").
    def still(outcome)
      return "; still running #{short(outcome.running)}" if outcome.running

      test_bundle?(outcome.bundle) ? "" : "; still not loaded"
    end

    # A restart, the agent's words: the user's (an agent that ran it would
    # end its own turn).
    def restart
      id = @engine.session&.id
      "#{@agent ? "the user restarts" : "restart"} the session#{" (chi sessions restart #{id[0, 8]})" if id}"
    end

    def plural(key) = "#{COUNT_WORDS.fetch(key, key.to_s)}s"

    def short(hash) = hash.to_s[0, SHOWN]
  end
end
