# frozen_string_literal: true

require_relative "loader"
require_relative "prompt_sections"
require_relative "reload_check"
require_relative "reload_ask"
require_relative "swap"
require_relative "tool_spec"
require_relative "trial_folder"
require_relative "service"
require_relative "../background_thread"
require_relative "../bundle_manifest"
require_relative "../installed_bundles"
require_relative "../guardrails/load_failures"
require_relative "../log"

module Samagotchi
  module Plugin
    # One bundle's plugin switched to other bytes (ReloadCommand words the
    # outcome): the bytes on disk now (hot reload A2, /reload NAME), a
    # bundle folder's (B, a trial: --from PATH) or a version this worker
    # kept (B: --back, --to HASH), or a test bundle taken out (plan J1:
    # --out, #take_out). Runs on the worker loop with no turn running (the command is mid_turn: :queue), in this order, and every
    # step but the switch changes nothing:
    #
    # 1. What runs: an unknown bundle, no plugin, one installed after the
    #    start (plain /reload NAME loads it, plan J2) or removed since (only
    #    --out reaches it), the running version out of scope (its kept
    #    Api#counts), a guard mark. No new code has run yet.
    # 2. The bytes, and their verdict. Installed: InstalledBundles::Standing,
    #    Dir#plugin_refusal on the bytes read once (Source), a --dev install
    #    whose folder names a part the install didn't link. A folder:
    #    TrialFolder (its manifest's refusals before any byte is read). A
    #    kept version: KeptVersions#last_good or #matching, its kept bytes
    #    (no folder is read). Then the same bytes as running. Never into
    #    the Engine's failures: the old version keeps running. The bytes
    #    are kept (KeptVersions#keep) before they are evaluated.
    # 3. The build (Loader.build, reload: true) in a fresh namespace,
    #    against a copy of the registries whose services, tools_changed and
    #    prompt_changed are stand-ins until the switch: a build that is
    #    refused or only asked about starts no service and rebuilds no
    #    prompt. Then the prompt texts: each new section's block read once
    #    (PromptSections.strict), the running ones peeked (#peek); both
    #    write nothing. Out of scope, a fail-closed hook, a raise, a section
    #    that does not read, or a changed declared tool or prompt text the
    #    caller's +ask+ asks about: the build is thrown away (Api#abort!,
    #    its namespace removed).
    # 4. The switch (Plugin::Swap: each registry in one locked step, undone
    #    on a raise). The new load is the pending one (Registries#pending)
    #    from just before it until its record is written: it runs.
    # 5. After it: the load record updated, the old namespace removed, the
    #    bundle's load and hook failure lines and its start line
    #    (Runtime#drop_start_line) forgotten, then #after_swap (the old
    #    services stopped, the old init tasks replaced, the tools published
    #    with +after_switch+, told when a prompt text changed, the audiences
    #    swapped), each step on its own. A raise in that last part keeps the
    #    switch: the outcome is still :reloaded, its +trouble+ says what
    #    failed. A raise before it, after the swap stood, still runs
    #    #after_swap, then raises on.
    class Reload
      # What a reload came to (ReloadCommand words it). +kind+:
      #   :no_plugins (this Engine loads none), :reserved (one of chi's own
      #   names: Loader::RESERVED_NAMES), :unknown, :removed (installed
      #   at the start, gone now), :not_at_start (installed since, a form
      #   other than plain /reload NAME), :no_plugin,
      #   :out_of_scope (+detail+ the counts' keys; +built+ when the new
      #   version's), :guard (+detail+ :failed_at_start for a required
      #   plugin that failed at the start), :declined (a new version's
      #   no_reload signal), :refused (+detail+ an unreadable plugin's text),
      #   :check_refused, :check_timeout and :check_error (the running version's
      #   on_reload check),
      #   :dev_stale (+detail+ the parts the install didn't link), :same,
      #   :failed (+detail+ "Class: message", or "prompt section NAME: why"
      #   for a section that does not read; +location+ file:line),
      #   :confirm (+confirm+, +tools+ the tools' change, +prompt+ the prompt
      #   texts', nil for none), :reloaded (+prompt+ and +prompt_changed+ when
      #   a prompt text changed; +trouble+ "Class: message" of each
      #   after-step that raised after the switch, #after_swap);
      #   a trial's :folder (+detail+ the TrialFolder::Refusal); a kept
      #   version's :no_back (no good earlier version) and :no_match
      #   (+detail+ :none, :several, :dropped or :refused); an out's :out
      #   (+running+ the hash that left, +counts+ what it had registered,
      #   +prompt+ the texts it took out),
      #   and :out_installed (+detail+ :trial when a test version of it runs).
      # +running+ the hash that runs (nil: none), +code_hash+ the bytes',
      # +origin+ where they came from (Origin), +differs+ a trial folder's
      # manifest keys that differ from the installed one, +since+ the bundle
      # was installed after this session started and nothing of it ran yet
      # (plan J2: plain /reload NAME loads it). A :removed's +detail+ is :out
      # when --out takes it out (plan J2), else :guard or the counts' keys.
      Outcome = Data.define(:kind, :bundle, :running, :code_hash, :detail, :location, :built, :counts, :tools,
                            :tools_changed, :commands_changed, :warnings_changed, :confirm, :trouble, :origin, :differs,
                            :since, :prompt, :prompt_changed, :reload_check, :peers, :kit, :services, :inits, :judgments, :audiences) do
        def initialize(kind:, bundle:, running: nil, code_hash: nil, detail: nil, location: nil, built: false, counts: nil,
                       tools: nil, tools_changed: false, commands_changed: false, warnings_changed: false, confirm: nil,
                       trouble: nil, origin: nil, differs: [], since: false, prompt: nil, prompt_changed: false, reload_check: false,
                       peers: nil, kit: nil, services: nil, inits: nil, judgments: nil, audiences: nil)
          super
        end

        ServiceChange = Data.define(:started, :stopped)
        InitChange = Data.define(:started, :replaced)
      end
      Outcome::JudgmentChange = Data.define(:changed)
      Outcome::AudienceChange = Data.define(:detached, :dropped)

      PeerFacts = Data.define(:paired, :waiting) do
        def initialize(paired: false, waiting: 0) = super
      end

      PeerDrop = Data.define(:name, :paired, :waiting)

      # What a switch does to the declared peer names; facts for dropped
      # names were read before the switch.
      PeerChange = Data.define(:added, :dropped)
      KitChange = Toolkit::KitChange

      # What #after_swap did: the old init tasks it marked replaced, the
      # audiences' change (Outcome::AudienceChange, nil), and +trouble+
      # ("Class: message" of each after-step that raised, "; "-joined; nil).
      AfterSwap = Data.define(:replaced_tasks, :audiences, :trouble)

      # A declared tools change: names added, dropped, and changed in place.
      ToolChange = Data.define(:added, :removed, :changed)

      # A prompt section's size in characters before and after (nil: no
      # text, or a running block that did not read).
      SectionSize = Data.define(:name, :before, :after)

      # What a reload changes in the prompt texts: the sections added,
      # dropped and changed (SectionSize each, by name). Equal texts are no
      # change; a running block that fails now has no known text, so it
      # counts as one (asked once more than needed, never once less).
      PromptChange = Data.define(:added, :dropped, :changed) do
        # The change from +running+ (PromptSections#peek) to +staged+ (strict
        # texts), nil for none.
        # @param running [Hash{String => String, nil, PromptSections::Problem}]
        # @param staged [Hash{String => String, nil}]
        # @return [PromptChange, nil]
        def self.between(running, staged)
          added = []
          dropped = []
          changed = []
          (running.keys | staged.keys).sort.each do |name|
            was = running[name]
            now = staged[name]
            known = !was.is_a?(PromptSections::Problem)
            next if known && was == now

            size = SectionSize.new(name: name, before: known ? was&.length : nil, after: now&.length)
            if now.nil? then dropped << size
            elsif known && was.nil? then added << size
            else changed << size
            end
          end
          return nil if added.empty? && dropped.empty? && changed.empty?

          new(added: added, dropped: dropped, changed: changed)
        end
      end

      # What a reload's read kept and returned: everything #call uses after
      # the read. +standing+ the InstalledBundles::Standing (nil: not
      # installed), +running+ the LoadRecord that runs (nil: none),
      # +source+ the bytes as read (Source), +origin+ where they came from,
      # +differs+ the trial folder form's manifest keys that differ from the
      # installed one (nil: the installed form), +start_failures+ the failure
      # lines the bundle's plugin left at the start, +since+ installed after
      # this session started (plan J2).
      Read = Data.define(:standing, :running, :source, :origin, :differs, :start_failures, :since)

      # @param registries [Registries, nil] the Engine's (Engine#plugin_registries)
      # @param runtime [Runtime, nil] what runs (Engine#plugin_runtime): the
      #   load records and the kept versions (the bytes are kept before
      #   they are evaluated, and the outcome noted); the switch's facts
      #   change inside its #switching
      # @param failures [Guardrails::LoadFailures] the Engine's plugin failures
      # @param guard_failures [Guardrails::LoadFailures, nil] where a required
      #   plugin's start failure went (the Engine's guardrail failures)
      # @param hook_routes [HookRoutes] #forget_bundle_failures
      # @param settings [Hash{String => Hash}] config.yml bundles:, as read at start
      # @param after_switch [#call] (bundle, tools_changed) → publishes the
      #   tools; with prompt_changed: true when a prompt text changed (passed
      #   only then)
      # @param memory_texts [#call, nil] bundle → {name => text}, the memories
      #   its load adds to the prompt (a preload of a bundle that is out of
      #   the session): counted as prompt texts
      def initialize(registries:, runtime:, failures:, hook_routes:, settings:, after_switch:, guard_failures: nil, peer_facts: nil,
                     kit_change: nil, toolkit_check: nil, service_stop: nil, audience_swap: nil, memory_texts: nil)
        @registries = registries
        @runtime = runtime
        @versions = runtime&.versions
        @failures = failures
        @guard_failures = guard_failures
        @hook_routes = hook_routes
        @settings = settings || {}
        @after_switch = after_switch
        @peer_facts = peer_facts
        @memory_texts = memory_texts
        @kit_change = kit_change
        @toolkit_check = toolkit_check
        @service_stop = service_stop || ->(_bundle, services, reason = nil) { services.each { |service| service.stop(reason) } }
        @audience_swap = audience_swap || ->(_bundle) { 0 }
      end

      # @param ask [#call] code_hash → a CacheConfirm::Confirm to answer
      #   instead of switching (a declared tool or a prompt text changes),
      #   or nil to go on
      # @param from [String, nil] a bundle folder to try (full path)
      # @param back [Boolean] the good version that ran before this one
      # @param to [String, nil] a kept version's hash prefix (hex)
      # @param out [Boolean] take a test bundle out: +ask+ gets nil (no
      #   new hash) when it holds a tool or a prompt section with text
      # @return [Outcome]
      def call(bundle, ask:, from: nil, back: false, to: nil, out: false, by: :user)
        bundle = bundle.to_s
        return Outcome.new(kind: :no_plugins, bundle: bundle) unless @registries

        running = @runtime&.record(bundle)

        if out
          # Step 1 let only a test bundle this worker loaded from a folder,
          # or a start plugin uninstalled since (plan J2), through; no read,
          # no build.
          refused = refusal_by_what_runs(bundle, running, :out)
          return refused if refused.is_a?(Outcome)

          return take_out(bundle, running, ask, by: by)
        end

        if from || (!back && !to)
          # The installed and the from forms: steps 1 and 2, kept, no build.
          kept_before = @versions ? @versions.list(bundle).to_h { |version| [version.code_hash, true] } : {}
          read = read_version(bundle, from: from)
          return read if read.is_a?(Outcome)

          outcome = build_and_switch(bundle, read.standing&.record, read.source, read.running, read.start_failures, ask, read.origin,
                                     form: from ? :from : :installed, by: by)
          @versions&.discard(bundle, read.source.code_hash) if outcome.reload_check && !kept_before[read.source.code_hash]
          return note(outcome.with(origin: read.origin, differs: read.differs || [], since: read.since), read.source)
        end

        # back or to: a kept version, read nothing (read_kept).
        refused = refusal_by_what_runs(bundle, running, to ? :to : :back)
        return refused if refused.is_a?(Outcome)

        standing, start_failures, since = refused
        record = standing&.record
        source, origin, differs = read_kept(bundle, to, running)
        return source if source.is_a?(Outcome)
        # Installed since (plan J2): its first load is the installed bytes
        # (a question's apply line keeps them), never a version kept from
        # before this install (a test bundle's, an old start version's, an
        # earlier install's).
        return Outcome.new(kind: :not_at_start, bundle: bundle) if since && !installed_bytes?(record, source)

        # Kept before it is evaluated: what runs is what is kept.
        kept_before = @versions&.list(bundle)&.any? { |version| version.code_hash == source.code_hash } || false
        @versions&.keep(bundle, source, origin: origin, differs: differs)
        outcome = build_and_switch(bundle, record, source, running, start_failures, ask, origin, form: to ? :to : :back, by: by)
        @versions&.discard(bundle, source.code_hash) if outcome.reload_check && !kept_before
        note(outcome.with(origin: origin, differs: differs || [], since: since), source)
      end

      # Steps 1 and 2 of a reload, kept, no build: step 1 (the ReloadCheck)
      # and step 2 — the bytes read once and kept (@versions.keep) — and no
      # build. The installed form reads the installed copy (or a --dev
      # install's linked folder); +from+ reads a trial folder. Before the
      # build there are only safe YAML reads, File.binread and hashing: no
      # require, no load, no eval. Returns an Outcome (a refusal, or :same,
      # which is an answer, not a refusal) or a Read — everything #call
      # uses after the read.
      # @param from [String, nil] a bundle folder to try (full path)
      # @return [Outcome, Read]
      def read_version(bundle, from: nil)
        bundle = bundle.to_s
        return Outcome.new(kind: :no_plugins, bundle: bundle) unless @registries

        running = @runtime&.record(bundle)
        refused = refusal_by_what_runs(bundle, running, from ? :from : :installed)
        return refused if refused.is_a?(Outcome)

        standing, start_failures, since = refused
        record = standing&.record
        if from
          source, origin, differs = read_folder(bundle, from, record, running)
        else
          hash = running&.code_hash
          if (refusal = standing.refusal)
            return Outcome.new(kind: :refused, bundle: bundle, running: hash, detail: refusal.text)
          end

          unlinked = dev_unlinked(record)
          return Outcome.new(kind: :dev_stale, bundle: bundle, running: hash, detail: unlinked) unless unlinked.empty?

          installed = InstalledBundles::Dir.new(name: bundle)
          source = Source.read(installed.plugin_files(record))
          if (refusal = installed.plugin_refusal(record, read: source))
            return Outcome.new(kind: :refused, bundle: bundle, running: hash, detail: refusal.text)
          end
          return Outcome.new(kind: :same, bundle: bundle, running: hash, code_hash: hash) if hash == source.code_hash

          origin = record.dev ? Origin.new(kind: :dev, path: record.source) : Origin.new(kind: :installed)
          differs = nil
        end
        return source if source.is_a?(Outcome)

        # Kept before it is evaluated: what runs is what is kept.
        @versions&.keep(bundle, source, origin: origin, differs: differs)
        Read.new(standing: standing, running: running, source: source, origin: origin, differs: differs,
                 start_failures: start_failures, since: since)
      end

      private

      # Step 2 for a trial: [Source, its Origin, the manifest keys that
      # differ (a test bundle's: the keys it does not load)], or the Outcome
      # that refuses the folder. +record+ nil: not installed.
      def read_folder(bundle, path, record, running)
        hash = running&.code_hash
        read = TrialFolder.read(bundle, path, record)
        if read.is_a?(TrialFolder::Refusal)
          kind = read.kind == :guard ? :guard : :folder
          return Outcome.new(kind: kind, bundle: bundle, running: hash, detail: read)
        end

        origin = Origin.new(kind: :folder, path: path)
        same = same(bundle, read.source, hash, origin)
        same ? [same] : [read.source, origin, read.differs]
      end

      # Whether +source+ (a kept version's bytes) are the installed plugin's
      # now: the same code hash as its files read from disk.
      def installed_bytes?(record, source)
        Source.read(InstalledBundles::Dir.new(name: record.name).plugin_files(record)).code_hash == source.code_hash
      rescue StandardError # degrade-ok: installed files that don't read are not these bytes
        false
      end

      # Step 2 for a kept version (--back, --to HASH): [Source, its Origin, its differs],
      # or the Outcome that says there is none to load. No folder is read.
      def read_kept(bundle, prefix, running)
        hash = running&.code_hash
        return Outcome.new(kind: :no_back, bundle: bundle, running: hash) unless @versions

        version = prefix ? kept_match(bundle, prefix, hash) : @versions.last_good(bundle)
        return version if version.is_a?(Outcome)
        return Outcome.new(kind: :no_back, bundle: bundle, running: hash) unless version

        same = same(bundle, version, hash, version.origin)
        same ? [same] : [version.source, version.origin, version.differs]
      end

      # The one kept version +prefix+ names, or the Outcome that says why
      # not (none, several, its bytes dropped, refused).
      def kept_match(bundle, prefix, hash)
        found = @versions.matching(bundle, prefix)
        detail = if found.empty? then :none
                 elsif found.size > 1 then :several
                 elsif found.first.refused then :refused
                 elsif found.first.dropped? then :dropped
                 end
        return found.first unless detail

        Outcome.new(kind: :no_match, bundle: bundle, running: hash, detail: detail, code_hash: found.first&.code_hash)
      end

      # The :same Outcome when +source+ (a Source or a KeptVersion) is what
      # runs, else nil.
      def same(bundle, source, hash, origin)
        return nil unless hash && source.code_hash == hash

        Outcome.new(kind: :same, bundle: bundle, running: hash, code_hash: hash, origin: origin)
      end

      # The kept version's state after +outcome+: refused (with why), a
      # question open, or (a switch) :loaded already, by the Engine's
      # Registries#loaded.
      def note(outcome, source)
        return outcome unless @versions

        case outcome.kind
        when :failed, :out_of_scope, :guard
          why = outcome.kind == :failed ? outcome.detail : outcome.kind.to_s
          @versions.refused(outcome.bundle, source.code_hash, why)
        when :confirm then @versions.asked(outcome.bundle, source.code_hash)
        end
        outcome
      end

      # Step 1 (ReloadCheck, the question Runtime#state asks too). [standing,
      # the failure lines it left at the start, whether it was installed
      # since] when it may go on, else the Outcome.
      def refusal_by_what_runs(bundle, running, form)
        standing = InstalledBundles.standing(bundle)
        kept = !@versions.nil? && !@versions.list(bundle).empty?
        verdict = ReloadCheck.call(bundle, running: running, standing: standing, failures: @failures,
                                           guard_failures: @guard_failures, form: form, kept: kept)
        return [standing, verdict.start_failures, verdict.since] if verdict.ok?
        # Not installed: no hash to say (a removed one keeps running, unnamed).
        if %i[removed unknown reserved].include?(verdict.kind)
          return Outcome.new(kind: verdict.kind, bundle: bundle, detail: verdict.detail)
        end

        Outcome.new(kind: verdict.kind, bundle: bundle, running: running&.code_hash, detail: verdict.detail, since: verdict.since)
      end

      # A --dev install links each file of the plugin once, at install: the
      # files its folder's manifest.yml names now that the record doesn't
      # (a part added since) would not load. [] for a normal install, or a
      # folder whose manifest doesn't read (the verdict speaks of that).
      def dev_unlinked(record)
        return [] unless record.dev && record.source

        manifest, = BundleManifest.tolerant(path: File.join(record.source, "manifest.yml"))
        plugin = manifest&.plugin or return []

        named = manifest.plugin_parts.keys + [plugin[:file]].compact
        named.map(&:to_s) - (record.plugin.parts.keys + [record.plugin.file])
      rescue StandardError # degrade-ok: a folder manifest that does not read is the verdict's to speak of
        []
      end

      # Steps 3 to 5. A test bundle (no record, from a folder) may not take
      # a name core holds as a fallback (plan J1: it never stands in for a
      # bundle that isn't installed); a start version of a bundle
      # uninstalled since, back after an out (plan J2), takes its own again.
      def build_and_switch(bundle, record, source, running, start_failures, ask, origin, form:, by:)
        hash = running&.code_hash
        if running&.on_reload
          change = ReloadChange.new(to: source&.code_hash, form: form, by: by)
          if (refusal = ReloadAsk.call(running.on_reload, change))
            return Outcome.new(kind: refusal.kind, bundle: bundle, running: hash, detail: refusal.detail, reload_check: true)
          end
        end
        built = build(bundle, record, source, origin, reload_facts: running && ReloadFacts.new(from: running.code_hash, form: form, by: by))
        return Outcome.new(**built, running: hash) if built[:kind]

        api = built[:api]
        namespace = built[:namespace]
        begin
          if record.nil? && origin&.kind == :folder && (name = fallback_taken(api))
            return discard(api, namespace, kind: :failed, bundle: bundle, running: hash,
                                           detail: "command #{name} is already registered (core)")
          end
          keys = out_of_scope(api.counts)
          return discard(api, namespace, kind: :out_of_scope, bundle: bundle, running: hash, detail: keys, built: true) unless keys.empty?
          return discard(api, namespace, kind: :guard, bundle: bundle, running: hash) if api.fail_closed?
          if running && (why = api.no_reload_why)
            return discard(api, namespace, kind: :declined, bundle: bundle, running: hash, code_hash: source.code_hash,
                                      detail: { new: true, why: why })
          end

          begin
            api.check!
          rescue StandardError => e
            return discard(api, namespace, kind: :failed, bundle: bundle, running: hash,
                                           detail: "#{e.class}: #{e.message}")
          end
          begin
            @toolkit_check&.call(bundle, api.toolkit_entries)
          rescue Toolkit::KitCheckError => e
            return discard(api, namespace, kind: :failed, bundle: bundle, running: hash, detail: e.message)
          end
          texts, unread = new_prompt_texts(api)
          if unread
            mark_ran_section_failed(bundle, source.code_hash, *unread)
            return discard(api, namespace, kind: :failed, bundle: bundle, running: hash,
                                           detail: "prompt section #{unread[0]}: #{unread[1]}")
          end

          prompt = PromptChange.between(running_prompt_texts(bundle), texts.merge(@memory_texts&.call(bundle) || {}))
          peers = peer_change(bundle, api.peer_names)
          kit = kit_change(bundle, api.toolkit_entries)
          if (ToolSpec.differs?(@registries.tools, bundle, api.tool_specs) || prompt || kit) &&
             (confirm = ask.call(source.code_hash))
            return discard(api, namespace, kind: :confirm, bundle: bundle, running: hash, code_hash: source.code_hash,
                                           confirm: confirm, tools: tool_change(bundle, api.tool_specs), prompt: prompt, kit: kit)
          end
          begin
            api.start_eager!
          rescue Api::EagerServiceStartFailed => e
            name = e.service.name.split(":", 2).last
            return discard(api, namespace, kind: :failed, bundle: bundle, running: hash,
                           detail: "service #{name} didn't start: #{e.message}")
          end
        rescue Exception # rubocop:disable Lint/RescueException -- the build's namespace goes whatever raised
          api.abort!
          Loader.remove_namespace(namespace)
          raise
        end

        switch(bundle, source, running, start_failures, built, origin, prompt: prompt, peers: peers, kit: kit, seeds: texts)
      end

      def kit_change(bundle, staged)
        @kit_change&.call(bundle, staged)
      rescue Toolkit::Unresolved => e
        Log.warn(:plugins, "plugin_reload_kit_change_failed", bundle: bundle, error: e.class.name, msg: e.message)
        Toolkit::KitChange.new(before: nil, after: nil)
      end

      def peer_change(bundle, staged)
        previous = @registries.peer_registry&.bundle_names(bundle) || []
        staged = Array(staged)
        added = (staged - previous).sort
        dropped = (previous - staged).sort.map do |name|
          facts = @peer_facts&.call(bundle, name)
          PeerDrop.new(name: name, paired: facts&.paired == true, waiting: facts ? facts.waiting.to_i : 0)
        end
        return nil if added.empty? && dropped.empty?

        PeerChange.new(added: added.freeze, dropped: dropped.freeze)
      end

      # Each staged section's text, its block read once on the build's
      # context (PromptSections.strict): [{name => text or nil}, nil], or
      # [nil, [NAME, Problem]] for the first that does not read (the version
      # is refused, as "prompt section NAME: why": in a reload the one
      # experimenting hears it at once, where a start leaves such a section
      # out with a warning).
      def new_prompt_texts(api)
        texts = {}
        api.prompt_section_entries.each do |item|
          text = PromptSections.strict(item[:block], item[:context])
          return [nil, [item[:name], text]] if text.is_a?(PromptSections::Problem)

          texts[item[:name]] = text
        end
        [texts, nil]
      end

      # A kept version that ran here, refused now because its section +name+
      # does not read, is marked failed as a running section's failure marks
      # it (plan K1b: Engine#prompt_section_failed), so the next --back goes
      # to the good one before it; a version that never ran stays refused
      # only (#note). Once: KeptVersions#failed.
      def mark_ran_section_failed(bundle, code_hash, name, problem)
        version = @versions&.matching(bundle, code_hash)&.first
        return unless version&.loaded?

        @versions.failed(bundle, code_hash, hook: "prompt section #{name}", error: problem.to_s)
      end

      # The running version's texts (PromptSections#peek: writes nothing; a
      # block that gives none now counts with the text the last build kept).
      def running_prompt_texts(bundle) = @registries.prompt_sections&.peek(bundle) || {}

      # Step 3: {api:, namespace:, live:} (live: the stand-ins forward from
      # now on), or {kind: :failed, …} for a build that raised.
      def build(bundle, record, source, origin, reload_facts: nil)
        live = false
        copy = @registries.dup
        # A throwaway list: an eager service of a refused build stops with
        # Api#abort! and never reaches Engine#shutdown's.
        copy.services = Services.new
        # Api#judgment must not see the running version's names while building.
        # An ask uses the Engine's judgments through the context, not this copy.
        copy.judgments = SystemOne::Judgments.new
        real_tools_changed = @registries.tools_changed
        real_prompt_changed = @registries.prompt_changed
        copy.tools_changed = -> { real_tools_changed&.call if live }
        copy.prompt_changed = -> { real_prompt_changed&.call if live }
        copy.loaded = nil
        namespace = Loader.fresh_namespace(bundle)
        api = Loader.build(bundle, source, copy, settings: @settings[bundle] || {}, namespace: namespace, reload: true,
                           reload_facts: reload_facts)
        # Live: the stand-ins forward, and a chi.service the new version
        # calls after #register (a command's, a hook's) joins the Engine's
        # list, which Engine#shutdown stops.
        { api: api, namespace: namespace, live: lambda {
          live = true
          copy.services = @registries.services
        } }
      rescue Exception => e # rubocop:disable Lint/RescueException -- a plugin's SyntaxError or exit must not stop chi
        raise if e.is_a?(SignalException)

        Loader.remove_namespace(namespace)
        failed(bundle, record, source, e, origin, reload_facts: reload_facts)
      end

      # Steps 4 and 5. What changes the facts (the pending load, the swap,
      # the record, the old namespace, the forgotten failure lines, the
      # bundle's start line) runs
      # inside the runtime's #switching, so Runtime#state sees all of it or
      # none; #after_swap (publishing the tools among its steps) runs
      # after, outside it.
      # +prompt+ the prompt texts' change (nil: none), +seeds+ the new
      # sections' texts as read.
      def switch(bundle, source, running, start_failures, built, origin, prompt:, peers:, kit:, seeds:)
        api = built[:api]
        # Read before the swap: a raise here leaves nothing live without a record.
        counts = api.counts.freeze
        names = api.names
        listing = @registries.commands.listing
        judgment_declarations = api.judgment_declarations
        swapped = nil
        lines_gone, after = after_swap_of(bundle, -> { swapped }, prompt: prompt, judgments: judgment_declarations,
                                                                  audiences: api.audience_declarations) do
          switching do
            # The new load runs from its first swapped entry on, though its
            # record comes after the switch (a failed one changes nothing).
            @registries.pending&.call(bundle, built[:namespace])
            begin
              swapped = Swap.call(@registries, bundle: bundle, api: api, seeds: seeds)
            rescue Exception => e # rubocop:disable Lint/RescueException -- a switch that fails changes nothing
              @registries.pending&.call(bundle, nil)
              # The build's eager services stop and its namespace goes before
              # a signal raises on, too.
              begin
                api.abort!
                Loader.remove_namespace(built[:namespace])
              ensure
                raise e if e.is_a?(SignalException)
              end
              return Outcome.new(kind: :failed, bundle: bundle, running: running&.code_hash, detail: "#{e.class}: #{e.message}")
            end
            built[:live].call
            begin
              @registries.loaded&.call(LoadRecord.new(bundle: bundle, code_hash: source.code_hash, namespace: built[:namespace],
                                                      counts: counts, guard: false, source: source, origin: origin, names: names,
                                                      no_reload: api.no_reload_why, on_reload: api.on_reload_check))
            ensure
              @registries.pending&.call(bundle, nil)
            end
            Loader.remove_namespace(running.namespace) if running
            start_failures.each { |failure| @failures.forget(failure.what) }
            hooks_forgotten = @hook_routes.forget_bundle_failures(bundle)
            # Its start line goes with the switch (a state read sees both or neither).
            start_line = @runtime&.drop_start_line(bundle)
            !start_failures.empty? || hooks_forgotten || !start_line.nil?
          end
        end
        result = swapped
        result.skipped.each { |why| Log.warn(:plugins, "plugin_tool_skipped", bundle: bundle, msg: why) }
        Log.info(:plugins, "plugin_reloaded", bundle: bundle, from: running&.code_hash, code_hash: source.code_hash,
                                              tools_changed: result.tools_changed, prompt_changed: !prompt.nil?, **counts)
        Outcome.new(kind: :reloaded, bundle: bundle, running: running&.code_hash, code_hash: source.code_hash,
                    counts: counts, tools_changed: result.tools_changed, prompt: prompt, prompt_changed: !prompt.nil?,
                    commands_changed: listing != @registries.commands.listing,
                    warnings_changed: lines_gone, trouble: after.trouble, peers: peers, kit: kit,
                    services: service_change(api.services, result.services_removed),
                    inits: init_change(result.init_tasks, after.replaced_tasks),
                    judgments: judgment_change(result.judgments_removed, judgment_declarations), audiences: after.audiences)
      end

      # A test bundle taken out (step 1 let only one this worker loaded from
      # a folder through): the question before a cache restart when it
      # holds a tool or a prompt section with text (#peek, which counts the
      # last build's text; one that does not read counts), outside the switch;
      # then, inside #switching, Swap.out, the record dropped with the out
      # mark (Runtime#unloaded), the kept versions told nothing runs
      # (KeptVersions#out), its namespace removed, its hook failure lines
      # and start line forgotten; its tools published after it.
      def take_out(bundle, running, ask, by:)
        hash = running.code_hash
        if running.on_reload
          change = ReloadChange.new(to: nil, form: :out, by: by)
          if (refusal = ReloadAsk.call(running.on_reload, change))
            return Outcome.new(kind: refusal.kind, bundle: bundle, running: hash, detail: refusal.detail, reload_check: true)
          end
        end
        peers = peer_change(bundle, [])
        kit = kit_change(bundle, [])
        tools = @registries.tools.by_source(bundle).map(&:name).sort
        prompt = PromptChange.between(running_prompt_texts(bundle), {})
        if (!tools.empty? || prompt || kit) && (confirm = ask.call(nil))
          return Outcome.new(kind: :confirm, bundle: bundle, running: hash, confirm: confirm,
                             tools: ToolChange.new(added: [], removed: tools, changed: []), prompt: prompt, kit: kit)
        end

        listing = @registries.commands.listing
        swapped = nil
        lines_gone, after = after_swap_of(bundle, -> { swapped }, prompt: prompt) do
          switching do
            begin
              swapped = Swap.out(@registries, bundle: bundle)
            rescue Exception => e # rubocop:disable Lint/RescueException -- an out that fails changes nothing
              raise if e.is_a?(SignalException)

              return Outcome.new(kind: :failed, bundle: bundle, running: hash, detail: "#{e.class}: #{e.message}")
            end
            @runtime&.unloaded(bundle)
            @versions&.out(bundle)
            Loader.remove_namespace(running.namespace)
            hooks_forgotten = @hook_routes.forget_bundle_failures(bundle)
            start_line = @runtime&.drop_start_line(bundle)
            hooks_forgotten || !start_line.nil?
          end
        end
        result = swapped
        Log.info(:plugins, "plugin_unloaded", bundle: bundle, code_hash: hash, tools_changed: result.tools_changed,
                                              prompt_changed: !prompt.nil?)
        Outcome.new(kind: :out, bundle: bundle, running: hash, counts: running.counts, tools_changed: result.tools_changed,
                    prompt: prompt, prompt_changed: !prompt.nil?,
                    commands_changed: listing != @registries.commands.listing, warnings_changed: lines_gone,
                    trouble: after.trouble, origin: running.origin, peers: peers, kit: kit,
                    services: service_change([], result.services_removed),
                    inits: init_change([], after.replaced_tasks), audiences: after.audiences)
      end

      # The audiences' after-step: [Outcome::AudienceChange or nil, nil], or
      # [nil, "Class: message"] when the worker's seam raised.
      def swap_audiences(bundle, old, current)
        return [nil, nil] if old.empty? && current.empty?

        require_relative "../web/principal"
        detached = @audience_swap.call(bundle)
        participant = Web::AudienceRef::BY_ROLE.fetch("participant")
        dropped = old.any? { |declaration| declaration.name == participant } &&
                  current.none? { |declaration| declaration.name == participant }
        [Outcome::AudienceChange.new(detached: detached, dropped: dropped), nil]
      rescue StandardError => e
        Log.warn(:plugins, "plugin_reload_audience_swap_failed", bundle: bundle, error: e.class.name, msg: e.message.to_s[0, 300])
        [nil, "#{e.class}: #{e.message.to_s[0, 300]}"]
      end

      # The switch's or the out's block (+swapped+ → the Swap::Result once
      # the swap stood), then #after_swap: [the block's value, AfterSwap].
      # A raise after the swap stood (the record, a namespace, the
      # forgotten lines) still runs #after_swap, so the new sections never
      # sit with the old prompt nor the old init tasks with the new
      # version; then it raises on. A swap that failed (+swapped+ nil)
      # runs none.
      def after_swap_of(bundle, swapped, prompt:, judgments: [], audiences: [])
        begin
          value = yield
        rescue Exception # rubocop:disable Lint/RescueException -- whatever raised, a swap that stood gets its after-steps
          result = swapped.call
          after_swap(bundle, result, prompt: prompt, judgments: judgments, audiences: audiences) if result
          raise
        end
        [value, after_swap(bundle, swapped.call, prompt: prompt, judgments: judgments, audiences: audiences)]
      end

      # What follows a swap that stood (+result+ the Swap::Result), one
      # list for a switch, an out and a raise after either: the removed
      # services stopped, the old version's init tasks replaced, the tools
      # published (+after_switch+: +prompt+ the prompt texts' change, the
      # new init tasks, whether a judgment changed; +judgments+ and
      # +audiences+ the new version's declarations, [] for an out), the
      # audiences swapped. Each step on its own: a raise is logged and goes
      # into +trouble+, and the next steps still run.
      # @return [AfterSwap]
      def after_swap(bundle, result, prompt:, judgments: [], audiences: [])
        troubles = []
        after_step(bundle, :services, troubles) { stop_services(bundle, result.services_removed) }
        replaced = after_step(bundle, :init_tasks, troubles) { @registries.plugin_tasks&.replace(result.init_removed) } || []
        init_tasks = result.init_tasks unless result.init_tasks.empty?
        troubles << publish(bundle, result.tools_changed, prompt_changed: !prompt.nil?, init_tasks: init_tasks,
                                                          judgments_changed: !result.judgments_removed.empty? || !judgments.empty?)
        change, trouble = swap_audiences(bundle, result.audiences_removed, audiences)
        troubles << trouble
        trouble = troubles.compact.join("; ")
        AfterSwap.new(replaced_tasks: replaced, audiences: change, trouble: trouble.empty? ? nil : trouble)
      end

      # One after-step: its value, or nil when it raised (logged, its
      # "Class: message" into +troubles+).
      def after_step(bundle, step, troubles)
        yield
      rescue StandardError => e
        Log.warn(:plugins, "plugin_reload_after_swap_failed", bundle: bundle, step: step, error: e.class.name,
                                                              msg: e.message.to_s[0, 300])
        troubles << "#{e.class}: #{e.message.lines.first.to_s.strip}"
        nil
      end

      # The block under the runtime's mutex (Runtime#switching), or as is
      # without a runtime.
      def switching(&) = @runtime ? @runtime.switching(&) : yield

      # The switched version's tools published (+after_switch+): nil, or
      # "Class: message" when that raised (the switch stands). The prompt
      # fact goes as a keyword only when true (a two-argument +after_switch+
      # keeps working).
      def publish(bundle, tools_changed, prompt_changed: false, init_tasks: nil, judgments_changed: false)
        facts = init_tasks ? { init_tasks: init_tasks } : {}
        facts[:judgments_changed] = true if judgments_changed
        if prompt_changed
          @after_switch.call(bundle, tools_changed, prompt_changed: true, **facts)
        elsif facts.empty?
          @after_switch.call(bundle, tools_changed)
        else
          @after_switch.call(bundle, tools_changed, **facts)
        end
        nil
      rescue StandardError => e
        Log.warn(:plugins, "plugin_reload_publish_failed", bundle: bundle, error: e.class.name, msg: e.message.to_s[0, 300])
        "#{e.class}: #{e.message.lines.first.to_s.strip}"
      end

      def stop_services(bundle, services)
        @service_stop.call(bundle, services, :reload) unless services.empty?
      end

      def service_change(started, stopped)
        return nil if started.empty? && stopped.empty?

        ServiceChange.new(started: started.map(&:name), stopped: stopped.map(&:name))
      end

      def judgment_change(old, fresh)
        before = old.to_h { |declaration| [declaration.name, declaration] }
        changed = fresh.filter_map do |declaration|
          previous = before[declaration.name]
          next unless previous&.questions.is_a?(Array) && declaration.questions.is_a?(Array)
          next if SystemOne::Runs.digests(previous.questions) == SystemOne::Runs.digests(declaration.questions)

          declaration.name
        end
        Outcome::JudgmentChange.new(changed: changed.freeze) unless changed.empty?
      end

      def init_change(started, replaced)
        return nil if started.empty? && replaced.empty?

        InitChange.new(started: started.map(&:label), replaced: replaced.map(&:label))
      end

      def discard(api, namespace, **fields)
        api.abort!
        Loader.remove_namespace(namespace)
        Outcome.new(**fields)
      end

      # A build that raised: its error, and where: the installed copy's
      # file by its name, any other by its full path (the file the user
      # edits: a --dev link's target, a trial folder's file).
      def failed(bundle, record, source, error, origin, reload_facts: nil)
        dir = File.dirname(source.files.last.path)
        location = Guardrails::LoadFailures.location(error, dir)
        if location
          path, line = location.split(/:(?=\d+\z)/)
          shown = record&.dev || origin&.kind != :installed ? link_target(path) : path.delete_prefix("#{File.expand_path(dir)}/")
          location = "#{shown}:#{line}"
        end
        Log.warn(:plugins, "plugin_reload_failed", bundle: bundle, error: error.class.name, msg: error.message.to_s[0, 300])
        detail = if error.is_a?(ReloadRefused)
                   replaced = reload_facts&.from
                   "#{bundle}'s version #{source.code_hash[0, 8]} refused to replace " \
                     "#{replaced ? replaced[0, 8] : "nothing"}: #{error.message}"
                 else
                   "#{error.class}: #{error.message.lines.first.to_s.strip}"
                 end
        { kind: :failed, bundle: bundle, detail: detail, location: location }
      end

      # A --dev link's target (the file in the folder), else +path+ itself.
      def link_target(path)
        File.realpath(path)
      rescue SystemCallError
        path
      end

      def out_of_scope(counts) = ReloadCheck.out_of_scope(counts)

      # The first command name of +api+'s that core holds as a fallback
      # (Commands::Registry#fallback_names: /share and the other), nil.
      def fallback_taken(api)
        names = @registries.commands.fallback_names
        api.command_entries.map(&:name).find { |name| names.include?(name) }
      end

      # What the new version's tools change against the running ones (by
      # ToolSpec.unchanged?, the swap's rule).
      def tool_change(bundle, specs)
        old = @registries.tools.by_source(bundle).to_h { |entry| [entry.name, entry] }
        wanted = specs.to_h { |spec| [spec.name, spec] }
        ToolChange.new(added: (wanted.keys - old.keys).sort, removed: (old.keys - wanted.keys).sort,
                       changed: (old.keys & wanted.keys).reject { |name| ToolSpec.unchanged?(wanted[name], old[name]) }.sort)
      end
    end
  end
end
