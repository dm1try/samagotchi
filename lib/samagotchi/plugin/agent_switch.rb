# frozen_string_literal: true

require "time"
require_relative "reload"
require_relative "reload_check"
require_relative "reload_words"
require_relative "runtime"
require_relative "secrets"
require_relative "../installed_bundles"
require_relative "../log"
require_relative "../paths"
require_relative "../reload_command"
require_relative "../shown_text"
require_relative "../tool_names"
require_relative "../cache_confirm"
require_relative "../guardrails/context"
require_relative "../guardrails/targets"
require_relative "../guardrails/verdict"

module Samagotchi
  module Plugin
    # The agent's plugin_reload (plan D), on the turn's thread: every switch
    # the agent asks for is asked of the user on the usual approval card,
    # and an approved one waits in the runtime (Runtime#park) for the
    # turn's end, where the worker runs it as the line a person would type
    # (`/reload NAME --to FULLHASH --yes`, `--out --yes`). Nothing of a new
    # version is evaluated here: its bytes are read and kept
    # (Reload#read_version) and held (KeptVersions#hold) from the read on,
    # so what loads is what the card showed. There is no switch without a
    # card (r5): a new version, going back, a kept version and an out each
    # ask, for a test bundle, an installed one and a --dev one alike.
    #
    # It holds no Engine: the runtime, a reader (a fresh Plugin::Reload),
    # the approver (GuardrailWiring#request_approval, called directly: the
    # Gate's settle_ask would drop the ask with guardrails disabled), the
    # words of /reload's refusals in the agent's form, the cache facts the
    # card may say (its reader), and what the session is.
    class AgentSwitch
      TOOL = ToolNames::PluginReload::NAME
      RULE = "plugin-switch"
      SOURCE = "chi"
      SHOWN = ReloadWords::SHOWN
      NOT_HERE = "not here: %s"
      # Plan K1: one tap may also add prompt text (a section's text is not
      # shown: nothing of the version runs before the tap).
      RIGHTS = "Its code runs inside chi with your rights and may add prompt text, change this session's tools, or start its services and setup tasks; tool approvals do not apply to it."
      # RIGHTS as the agent reads it in a Deny's answer (the card is the user's).
      AGENT_RIGHTS = "Its code runs inside chi with the user's rights and may add prompt text, change this session's tools, or start its services and setup tasks; tool approvals do not apply to it."
      # The right text when the version being loaded registers an audience: the invited-people clause.
      RIGHTS_AUDIENCE = "Its code runs inside chi with your rights and may add prompt text, change this session's tools, start its services and setup tasks, or change what invited people see; tool approvals do not apply to it."
      # RIGHTS_AUDIENCE as the agent reads it in a Deny's answer.
      AGENT_RIGHTS_AUDIENCE = "Its code runs inside chi with the user's rights and may add prompt text, change this session's tools, start its services and setup tasks, or change what invited people see; tool approvals do not apply to it."
      USAGE = "#{TOOL} takes a bundle and at most one of from (a folder), back, to (a kept version's hash) or out".freeze
      # ReloadCommand::Line's errors about a path, in the agent's words (it
      # has no line: its path is from:). Any other error is USAGE.
      FROM_ERRORS = {
        control: "not done: from: holds a newline or another control character; give the folder's path alone, on one line",
        unseen: "not done: from: holds a character you can't see or that looks like a space (a line or paragraph " \
                "separator, a direction mark, a no-break space); give the folder's path with plain spaces",
        flag_after: "not done: from: holds a flag (--yes, --out…); give the folder's path alone"
      }.freeze

      # @param runtime [Runtime]
      # @param reader [#call] → a Plugin::Reload (its #read_version)
      # @param approve [#call] (verdict, turn) → the settled verdict
      # @param words [#call] (outcome, line) → /reload's answer for
      #   +outcome+ in the agent's words (ReloadCommand#words)
      # @param failures [Guardrails::LoadFailures] the plugin failures
      # @param guard_failures [Guardrails::LoadFailures, nil]
      # @param session [#call] → the Session (Session#delegate?)
      # @param interface [#call] → the Engine's interface (:non_interactive:
      #   a one-turn run, nobody to tap)
      # @param cache_reader [#call, nil] → the cache-restart facts the card
      #   may say (a Hash: history:, tokens:, cached:, price: — the size, the
      #   cached reads of the last request and the effective model's price);
      #   nil: no cache sentence (a bare AgentSwitch in a spec)
      def initialize(runtime:, reader:, approve:, words:, failures:, session:, interface:, guard_failures: nil, cache_reader: nil)
        @runtime = runtime
        @versions = runtime.versions
        @reader = reader
        @approve = approve
        @words = words
        @failures = failures
        @guard_failures = guard_failures
        @session = session
        @interface = interface
        @cache_reader = cache_reader
      end

      # @param turn [TurnContext, nil] the call's turn
      # @return [String] the tool's answer
      def call(bundle:, from: nil, back: nil, to: nil, out: nil, turn: nil)
        if (where = not_here(turn))
          return format(NOT_HERE, where)
        end

        line = line_of(bundle, from, back, to, out)
        return line if line.is_a?(String)

        ask(line, turn)
      end

      private

      # Why this session can't ask (a participant's turn, a delegate's
      # session, a one-turn run), nil when it can.
      def not_here(turn)
        return "a participant's turn can't switch a plugin" if turn.respond_to?(:participant?) && turn.participant?
        return "a delegate's session can't switch a plugin; your parent's user can" if @session.call&.delegate?
        return "a one-turn run can't switch a plugin (nobody is there to approve it)" if @interface.call == :non_interactive

        nil
      end

      # The person's line the agent's arguments mean (ReloadCommand::Line,
      # its checks: a name, a path with no control character or flag after
      # it, a hash), or the refusal's words.
      # The arguments name one form only: a bare bundle name (no space, no
      # flag), a hex prefix for to:, and the parsed line's form the one the
      # arguments named (a name or hash with words of its own could make a
      # --save, --list or --yes line, whose card would show another form).
      def line_of(bundle, from, back, to, out)
        name = bundle.to_s.strip
        flags = { from: !from.to_s.strip.empty?, back: truthy?(back), to: !to.to_s.strip.empty?, out: truthy?(out) }
        return USAGE if name.empty? || flags.values.count(true) > 1
        return USAGE if name.match?(/\s/) || name.start_with?("-")
        return USAGE if flags[:to] && !to.to_s.strip.match?(/\A\h+\z/)

        text = if flags[:from] then "#{name} --from #{from}"
               elsif flags[:back] then "#{name} --back"
               elsif flags[:to] then "#{name} --to #{to.to_s.strip}"
               elsif flags[:out] then "#{name} --out"
               else name
               end
        line = ReloadCommand::Line.parse(text)
        return FROM_ERRORS.fetch(line.error, USAGE) if line.error
        return USAGE unless line.form == (flags.key(true) || :installed) && !line.yes

        line
      end

      def truthy?(value) = value == true || value.to_s.strip.casecmp?("true")

      # Steps 1 to 5.
      def ask(line, turn)
        name = line.name
        running = @runtime.record(name)
        standing = InstalledBundles.standing(name)
        verdict = ReloadCheck.call(name, running: running, standing: standing, failures: @failures,
                                         guard_failures: @guard_failures, form: line.form,
                                         kept: !@versions.list(name).empty?)
        return refusal(verdict, line, running) unless verdict.ok?
        # A bundle installed since that has not loaded: its first load is the
        # installed bytes (J2); a person's --back or --to is refused one step
        # later, the agent's here, before a card.
        return not_at_start(name) if verdict.since && %i[back to].include?(line.form)

        held = nil
        parked = false
        begin
          version = bytes(line, running)
          return version if version.is_a?(String)

          held = version && version[:hash]
          @versions.hold(name, held) if held
          approval = @approve.call(approval_verdict(line, running, standing, version), turn)
          return denied(approval, name, version && version[:audiences]) unless approval.allow?

          waiting = Runtime::Waiting.new(bundle: name, form: line.form, code_hash: held, running: running&.code_hash,
                                         test: standing.nil?, at: Time.now)
          replaced = @runtime.park(waiting)
          parked = true
          Log.info(:plugins, "plugin_switch_parked", bundle: name, form: line.form, code_hash: held)
          approved(waiting, version, replaced)
        ensure
          # A Deny, a canceled turn while the card waited, a raise: no hash
          # stays held for the worker's life (a parked one is the runtime's).
          @versions.release(name, held) if held && !parked
        end
      end

      # Step 3: the bytes. {hash:, files:, origin:, ran: Boolean, helpers:
      # (Source#relative_requires)} of the version that would load, nil for an out (it reads nothing), or the
      # refusal's words. A new version is read and kept, never built.
      def bytes(line, running)
        name = line.name
        case line.form
        when :out then nil
        when :from, :installed
          path = nil
          if line.form == :from
            path, why = ReloadCommand::Line.expand(line.path, cwd: @session.call&.working_directory)
            return why unless path
          end
          read = @reader.call.read_version(name, from: path)
          return @words.call(read, line) if read.is_a?(Reload::Outcome)

          { hash: read.source.code_hash, files: read.source.files.map { |file| [file.name, file.raw.bytesize] },
            origin: read.origin, ran: false, helpers: read.source.relative_requires,
            audiences: registers_audience?(read.source) }
        else kept(line, running)
        end
      end

      # back and to: a kept version that ran in this worker (KeptVersion#loaded?).
      def kept(line, running)
        name = line.name
        version = if line.form == :back
                    @versions.last_good(name) or
                      return "this worker has no earlier good version of #{name} to go back to"
                  else
                    found = @versions.matching(name, line.prefix)
                    return "more than one version of #{name} starts with #{line.prefix}: give more of its hash" if found.size > 1
                    return "no version of #{name} this worker kept starts with #{line.prefix}" if found.empty?

                    found.first
                  end
        return "#{name}@#{short(version.code_hash)} never ran here: only a version that ran can be named; a new one comes from its folder" unless version.loaded?
        return "#{name}@#{short(version.code_hash)} dropped its bytes (the cap of versions kept)" if version.files.nil?
        return "#{name}: already running that version (#{short(version.code_hash)})" if version.code_hash == running&.code_hash

        { hash: version.code_hash, files: version.files.map { |file| [file.name, file.bytes.bytesize] },
          origin: version.origin, ran: true, helpers: version.source.relative_requires,
          audiences: registers_audience?(version.source) }
      end

      # Step 1's refusal, in the agent's words (ReloadCommand#words).
      def refusal(verdict, line, running)
        name = line.name
        case verdict.kind
        when :out_installed then "#{name} is installed: your user removes it with chi bundle uninstall #{name}"
        when :not_at_start then not_at_start(name)
        else
          outcome = Reload::Outcome.new(kind: verdict.kind, bundle: name, running: running&.code_hash, detail: verdict.detail,
                                        since: verdict.since)
          @words.call(outcome, line)
        end
      end

      def not_at_start(name)
        why = @runtime.left_out?(name) ? "is out of this session" : "was installed after this session started"
        "#{name} #{why}: #{TOOL}(bundle: #{name.inspect}) loads the installed version"
      end

      # Step 4's verdict: tool plugin_reload, rule plugin-switch, a fresh
      # ask (no stored approval and no System 1 answers it), once only; its
      # targets carry the card's line, its reason the facts.
      def approval_verdict(line, running, standing, version)
        verdict = Guardrails::Verdict.new(call: { name: TOOL, args: { "bundle" => line.name } })
        verdict.ask!(reason(line, running, standing, version), scopes: %w[once], rule: RULE, source: SOURCE, decided_by: "core")
        verdict.fresh_ask = true
        cwd = @session.call&.working_directory
        # The card's "in DIR (repo …, branch …)" line names the session's folder.
        verdict.context = Guardrails::Context.new(cwd: cwd || Dir.pwd)
        verdict.targets = Guardrails::Targets.new(tool: TOOL, command: card_line(line, version), paths: [], cwd: cwd,
                                                  repo_root: cwd && verdict.context.repo_root(cwd))
        verdict
      end

      # The card's line: "probe from /path", "probe back to 77aa01bc",
      # "probe to 77aa01bc", "probe out", "probe (installed)".
      def card_line(line, version)
        name = line.name
        case line.form
        when :from then "#{name} from #{shown_path(version[:origin]&.path)}"
        when :back then "#{name} back to #{short(version[:hash])}"
        when :to then "#{name} to #{short(version[:hash])}"
        when :out then "#{name} out"
        else "#{name} (the installed version)"
        end
      end

      # The reason line, from facts only.
      def reason(line, running, standing, version)
        name = line.name
        now = running ? "#{name}@#{short(running.code_hash)} runs now, #{origin_words(running.origin, standing)}" : "nothing of #{name} runs now"
        if line.form == :out
          if running.origin&.kind != :folder
            return "takes #{name} out of this session (uninstalled since it started); #{now}; nothing of it runs after, and a " \
                   "restart does not bring it back"
          end

          return "takes #{name} out of this session; #{now}; nothing of it runs after"
        end

        what = "#{name}@#{short(version[:hash])}"
        head = if version[:ran]
                 "#{line.form == :back ? "goes back to" : "loads"} #{what} (#{origin_words(version[:origin], standing)}; ran here before)"
               else
                 "loads #{what} into this session, #{new_words(version[:origin], standing)}"
               end
        files = version[:files].first(20).map { |file, size| "#{file} #{size_words(size)}" }.join(", ")
        if version[:files].size > 20
          total = size_words(version[:files].sum { |_, size| size })
          files = "#{files}, …and #{version[:files].size - 20} more (#{total} in all)"
        end
        parts = ["#{head}: the files the manifest lists: #{files}", helper_words(version[:helpers]), now]
        parts << data_words(name) if standing.nil?
        text = "#{parts.compact.join("; ")}."
        text = "#{text} It stays in this session, after a restart too." if line.form == :installed && @runtime.left_out?(name)
        # One read of the facts (a local), not a call per use: the card must
        # show one story.
        sentence = cost_sentence
        text = "#{text} #{sentence}" if sentence
        "#{text} #{rights(version[:audiences])}"
      end

      # The cache sentence: what a tools or prompt-text change would cost
      # the prompt cache, built from CacheConfirm's parenthesis, only when
      # the session has a model reply (a cache to restart at all). Nil
      # without a reader or a reply: the card says nothing about the cache.
      def cost_sentence
        facts = @cache_reader&.call
        return nil unless facts.is_a?(Hash) && facts[:history]

        paren = Samagotchi::CacheConfirm.parenthesis(facts[:tokens], cached: facts[:cached], price: facts[:price])
        "If its tools or prompt text change, the next turn reads the whole conversation again" \
          "#{" #{paren}" if paren}."
      end

      def new_words(origin, standing)
        case origin&.kind
        when :folder then "#{standing ? "a trial" : "a test bundle (not installed)"} from #{shown_path(origin.path)}"
        when :dev then "the installed version (linked from #{shown_path(origin.path)})"
        else "the installed version"
        end
      end

      def origin_words(origin, standing)
        words = ReloadWords.origin_words(origin, installed: !standing.nil?)
        origin&.kind == :folder ? words.sub(origin.path.to_s, shown_path(origin.path)) : words
      end

      # A hint (the scan sees only a literal require_relative): the files
      # its code names that way are not among those shown. The names are
      # the plugin's text, so only plain paths show (ReloadWords.helper_names).
      def helper_words(helpers)
        names = ReloadWords.helper_names(helpers) or return nil

        "its code names #{names} in a require_relative: files loaded that way are read when the code runs and are not " \
          "shown here, and a second load in this worker keeps their first copy"
      end

      # A test bundle's name picks whose data it reads (Paths.plugin_data_dir).
      def data_words(name)
        dir = Paths.plugin_data_dir(name)
        return nil unless File.directory?(dir)

        secrets = Secrets.stored?(name) ? " and the secrets stored for it" : ""
        "it reads the data#{secrets} kept for the name #{name} (#{shown_path(dir)})"
      end

      # The rights sentence for the version being loaded: the invited-people
      # clause only when the code name an audience (a static read, like the
      # require_relative hint; nothing of the version is evaluated).
      def rights(audiences) = audiences ? RIGHTS_AUDIENCE : RIGHTS

      # The rights sentence the agent reads in a Deny's answer.
      def agent_rights(audiences) = audiences ? AGENT_RIGHTS_AUDIENCE : AGENT_RIGHTS

      # A static scan of the files (a hint, never an eval): does the code
      # name an audience? A line whose first non-blank character is # is a
      # comment and skipped; the line must name .audience( with one or more
      # files holding the name.
      def registers_audience?(source)
        Array(source&.files).any? do |file|
          file.raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?").each_line.any? do |line|
            next false if line.match?(/\A\s*#/)

            line.match?(/\.audience\b(?![_?!])/)
          end
        end
      end

      # A folder's real path, its control characters and those that can't be
      # seen (ShownText: a bidi override as U+202E, zero-width ones, line
      # separators) escaped, so the card shows the path as its bytes are.
      def shown_path(path)
        return "?" if path.nil?

        real = begin
          File.realpath(path)
        rescue SystemCallError
          path
        end
        ShownText.escape(real)
      end

      def size_words(bytes) = bytes < 1024 ? "#{bytes} B" : format("%.1f KB", bytes / 1024.0)

      def approved(waiting, version, replaced)
        name = waiting.bundle
        text = case waiting.form
               when :out then "approved: #{name} goes out of this session when this turn ends"
               when :back then "approved: #{name} goes back to #{short(version[:hash])} when this turn ends"
               else "approved: #{name}@#{short(version[:hash])} loads when this turn ends"
               end
        return text unless replaced

        "#{text} (in place of the switch that waited for it)"
      end

      # A Deny's answer for the agent; an approved switch that waited for
      # the turn's end still does, and the answer says so.
      def denied(approval, name, audiences)
        text = approval.deny_text.sub(rights(audiences), agent_rights(audiences))
        earlier = @runtime.waiting(name) or return text
        what = earlier.out? ? "#{name} still goes out" : "#{name}@#{short(earlier.code_hash)} still loads"
        "#{text} The switch approved earlier stays: #{what} when this turn ends."
      end

      def short(hash) = hash.to_s[0, SHOWN]
    end
  end
end
