# frozen_string_literal: true

require "time"
require_relative "kept_versions"
require_relative "loader"
require_relative "reload_check"
require_relative "reload_words"
require_relative "start_lines"
require_relative "../installed_bundles"
require_relative "../log"

module Samagotchi
  module Plugin
    # What runs in one Engine's plugins (plan C0): the load record per
    # bundle (Registries#loaded), a reload's pending load between its switch
    # and its record (Registries#pending), the versions this Engine read
    # (KeptVersions) and the start lines of a worker's start
    # (StartLines#take_left). One per Engine (Engine#plugin_runtime), made
    # where the plugins load; it holds no Proc into the Engine.
    #
    # #state is the one read of all of it, built at the ask: the running
    # half from these facts, the installed half from disk. It does not own
    # the switch (Plugin::Reload, Plugin::Swap), the registries or the
    # failure lines' texts (Guardrails::LoadFailures, HookRoutes).
    #
    # Threads: a switch (Plugin::Reload) runs its registry change and its
    # bookkeeping inside #switching, and #state takes the same mutex, so a
    # read sees the facts of before a switch or of after it. Nothing else
    # takes it: #record, #loaded, #pending, #runs?, #versions, #kept and the
    # start lines are lock-free (hooks' threads call #runs? during a switch; the
    # Bridge reads #start_text with the event log held). Their hashes are
    # replaced, never changed in place, by the one writer (the worker loop).
    # Lock order: this mutex, then KeptVersions' lock, then LoadFailures'.
    # Nothing under it announces an event or takes the Engine's event lock,
    # and #state is never called with the event lock held.
    #
    # It also keeps the agent's switches that wait for their turn's end
    # (plan D: #park, #take_waiting, #drop_waiting), changed only inside
    # #switching; each holds its hash in KeptVersions (#hold) until the
    # worker ran it or dropped it.
    class Runtime
      # What a reader ignores is safe to add; nothing is renamed (v: 1).
      VERSION = 1
      # The most characters of a load failure's reason a row carries (as
      # KeptVersions::TEXT for a hook's error).
      TEXT = KeptVersions::TEXT

      # One plugin as #state sees it, plain frozen data only (frozen
      # strings, numbers, true/false, nil, small frozen hashes and arrays
      # of those): never a
      # module, a class, a LoadRecord, a Source, a Proc or bytes, so a row
      # keeps no old load alive. +code_hash+ is the wire's "hash".
      #   bundle      the bundle's name
      #   state       "running", "failed_to_load" or "not_loaded" (installed
      #               after this worker started)
      #   code_hash   the code hash that runs, nil when none does
      #   origin      {kind:, path:}: "start", "installed", "dev", "folder"
      #   since       when this version became the running one (ISO 8601)
      #   registered  counts by kind above zero ({commands: 1, hooks: 3})
      #   names       what its running version registered at load, by name
      #               (Api#names: {commands: ["/kn"], hooks: ["before_turn"]},
      #               at most Api::NAMES_MAX a kind), nil when none runs or
      #               its record has none (plan C3)
      #   guard       whether the running version is a guard
      #   failure     nil, {kind: "load", reason:, location:} or
      #               {kind: "hook", hook:, error:} (hook: a label, maybe a
      #               prompt section's: KeptVersions::HookFailure)
      #   back        the hash --back would load, nil
      #   kept        how many versions this worker kept
      #   left        the hash of another version it ran until its worker
      #               left (the start line), nil
      #   installed   {version:, hash:, dev:, path:}, nil when not installed
      #   reload      {can: true} or {can: false, why:, detail:} (ReloadCheck)
      #   waiting     the agent's switch that waits for its turn's end
      #               ({form:, hash:, asked_by: "agent"}; hash nil for an
      #               out), nil (plan D)
      #   out         whether the bundle is out of the session (#left_out?;
      #               its state is "not_loaded" then)
      Row = Data.define(:bundle, :state, :code_hash, :origin, :since, :registered, :names, :guard, :failure, :back, :kept,
                        :left, :installed, :reload, :waiting, :out) do
        # The wire's shape (JSON keys).
        def to_wire = to_h.transform_keys { |key| key == :code_hash ? :hash : key }
      end

      # An agent's switch, approved, that waits for its turn's end (plan D):
      # +form+ the form the agent named (:installed, :from, :back, :to,
      # :out), +code_hash+ the full hash that loads (nil for an out),
      # +running+ the hash that ran at the ask, +test+ whether the name had
      # no standing on disk then, +at+ when it was parked. The turn's end
      # runs `/reload NAME --to FULLHASH --yes` (or `--out --yes`).
      Waiting = Data.define(:bundle, :form, :code_hash, :running, :test, :at) do
        def out? = form == :out

        # The line a person would type for it.
        def line = out? ? "#{ReloadWords::NAME} #{bundle} --out --yes" : "#{ReloadWords::NAME} #{bundle} --to #{code_hash} --yes"
      end

      # @return [KeptVersions] the versions this Engine read
      attr_reader :versions

      # @param failures [Guardrails::LoadFailures] the plugin failures
      # @param guard_failures [Guardrails::LoadFailures, nil] where a required
      #   plugin's start failure went
      # @param bundles [SessionBundles, nil] which bundles the session
      #   started without
      def initialize(failures:, guard_failures: nil, bundles: nil)
        @bundles = bundles
        @failures = failures
        @guard_failures = guard_failures
        @versions = KeptVersions.new
        @records = {}.freeze
        @pending = {}.freeze
        @start_lines = {}.freeze
        @out = [].freeze
        @waiting = {}.freeze
        @mutex = Mutex.new
      end

      # Park an approved switch (Plugin::AgentSwitch): it waits for the
      # turn's end. Its hash is held already (the ask's read); one that waited
      # for the same bundle is replaced and its hash released.
      # @param waiting [Waiting]
      # @return [Waiting, nil] the one it replaced
      def park(waiting)
        switching do
          old = @waiting[waiting.bundle]
          @waiting = @waiting.merge(waiting.bundle => waiting).freeze
          release(old) if old
          old
        end
      end

      # The switches that wait, in the order they were parked, taken off the
      # list; their hashes stay held until the caller #release-s each.
      # @return [Array<Waiting>]
      def take_waiting
        switching do
          taken = @waiting.values
          @waiting = {}.freeze
          taken
        end
      end

      # The switches that wait, dropped (a canceled or failed turn), their
      # hashes released.
      # @return [Array<Waiting>]
      def drop_waiting
        take_waiting.each { |waiting| release(waiting) }
      end

      # Whether a switch waits (Worker's next_turn_waiting); lock-free.
      def waiting? = !@waiting.empty?

      # The switch that waits for +bundle+, nil; lock-free.
      # @return [Waiting, nil]
      def waiting(bundle) = @waiting[bundle.to_s]

      # A taken switch is done with: its hash's hold ends.
      def release(waiting)
        @versions.release(waiting.bundle, waiting.code_hash) if waiting.code_hash
        nil
      end

      # What +bundle+'s plugin load left (LoadRecord), nil when it didn't load.
      # @return [LoadRecord, nil]
      def record(bundle) = @records[bundle.to_s]

      # A load ran (Registries#loaded: a start load, a reload's switch): its
      # record is kept and its version becomes the running one
      # (KeptVersions#ran). A raise in the keeping is logged: it runs after
      # a reload's point of no return, so it can't skip the old namespace's
      # removal or the forgotten failure lines.
      def loaded(record)
        bundle = record.bundle.to_s
        @records = @records.merge(bundle => record).freeze
        # Its next load came in: no longer out (#unloaded). After the
        # record, so no moment reads "no record and not out" (every load runs).
        @out = (@out - [bundle]).freeze if @out.include?(bundle)
        @versions.ran(record)
      rescue StandardError => e
        Log.warn(:plugins, "plugin_version_keep_failed", bundle: record.bundle, error: e.class.name, msg: e.message.to_s[0, 300])
      end

      # A test bundle taken out (/reload NAME --out, inside #switching):
      # its record goes, and the out mark is set, which only #runs? reads:
      # no load of +bundle+ runs until its next load comes in (#loaded; a
      # pending one runs before that). Without the mark a bundle with no
      # record counts as running (a plugin the test kit loaded), so a late
      # hook of the load that left would show its line and its
      # chi.replace_tools would stage tools of a plugin that is gone. The
      # mark holds the name only: no namespace, no source.
      # @return [LoadRecord, nil] the record dropped
      def unloaded(bundle)
        bundle = bundle.to_s
        record = @records[bundle]
        @out = (@out | [bundle]).freeze
        @records = @records.except(bundle).freeze
        record
      end

      # Whether +bundle+ is one the session started without (bundles on
      # demand) and that nothing brought in; not a test bundle taken out
      # (#out?).
      def left_out?(bundle) = @bundles&.out?(bundle) || false

      # Whether +bundle+ was taken out and nothing of it loaded since.
      def out?(bundle) = @out.include?(bundle.to_s)

      # A reload's new load runs from just before its switch until its
      # record is written (Registries#pending): +namespace+, or nil to clear.
      def pending(bundle, namespace)
        bundle = bundle.to_s
        @pending = (namespace ? @pending.merge(bundle => namespace) : @pending.except(bundle)).freeze
        nil
      end

      # The pending load's namespace of +bundle+, nil for none.
      def pending_load(bundle) = @pending[bundle.to_s]

      # Whether the load in +namespace+ is the one that runs now for
      # +bundle+ (Api#runs?): no record runs (a plugin the test kit loaded),
      # the record's load does, and so does the pending one; none of a
      # bundle taken out (#unloaded) but its pending load.
      # The pending load is read first: a switch writes the record, then
      # clears the pending load, so a hook thread between the two reads
      # still sees the new load in one of them.
      def runs?(bundle, namespace)
        pending = pending_load(bundle)
        return true if pending.equal?(namespace)

        record = record(bundle)
        return record.load?(namespace) if record
        return false if out?(bundle)

        true
      end

      # A worker's start: the start lines of the session's trial file (a
      # bundle that ran another version until its worker left), kept until
      # that bundle's first switch, and the file removed.
      # @return [String, nil] the lines to announce ("; "), nil for none
      def take_start_lines(session_dir)
        left = StartLines.take_left(session_dir, running: ->(name) { record(name)&.code_hash },
                                                 installed: ->(name) { InstalledBundles.standing(name)&.record&.plugin })
        @start_lines = @start_lines.merge(left).freeze
        left.each { |name, item| Log.info(:plugins, "plugin_start_line", bundle: name, line: item.line) }
        left.empty? ? nil : left.values.map(&:line).join("; ")
      end

      # A switch of +bundle+ takes its start line away.
      # @return [String, nil] the line it dropped
      def drop_start_line(bundle)
        item = @start_lines[bundle.to_s] or return nil

        @start_lines = @start_lines.except(bundle.to_s).freeze
        item.line
      end

      # The start lines that stand ("; "), nil for none
      # (Engine#plugin_warning, on Bridge threads too: no lock).
      # @return [String, nil]
      def start_text
        lines = @start_lines.values.map(&:line)
        lines.empty? ? nil : lines.join("; ")
      end

      # A switch's registry change and its bookkeeping (Plugin::Reload):
      # #state waits until it is done. Not reentrant: nothing inside may
      # call #state.
      def switching(&) = @mutex.synchronize(&)

      # Every plugin as it is now, one Row per installed bundle with a
      # plugin in InstalledBundles.standings' order, then one per plugin
      # that runs but is no longer installed with one, or that an agent's
      # switch waits to load. The disk is read
      # first, outside the mutex; the running half under it (with the
      # cached manifests ReloadCheck reads).
      # @return [Array<Row>] frozen
      def state
        standings = InstalledBundles.standings(holding: :plugin).to_a
        disk = standings.to_h { |standing| [standing.name, installed(standing)] }
        # A plugin that runs but left the disk (or its plugin): its record now, if any.
        # And a test bundle an agent's switch waits to load (plan D).
        elsewhere = ((@records.keys | @waiting.keys) - disk.keys).to_h { |name| [name, InstalledBundles.standing(name)] }
        @mutex.synchronize do
          records = @records
          rows = standings.map { |standing| row(standing.name, standing, disk[standing.name], records[standing.name]) }
          # One loaded since the read above (rare) reads its record here.
          rows += ((records.keys | @waiting.keys) - disk.keys).map do |name|
            row(name, elsewhere.fetch(name) { InstalledBundles.standing(name) }, nil, records[name])
          end
          rows.freeze
        end
      end

      # The versions of +bundle+ this worker kept (KeptVersions#list, the
      # newest run first), as plain frozen hashes in the wire's keys: the
      # facts `/reload NAME --list` words, never bytes. One read under KeptVersions'
      # lock, no runtime mutex: a read beside #state is a second moment, so a switch
      # between the two may land in only one of them.
      #   hash      the version's code hash
      #   state     "running", "loaded" (ran before) or "read" (never loaded)
      #   failure   nil or {hook:, error:}
      #   refused   nil or why a reload refused it
      #   asked     whether the open question about a tool change is about it
      #   dropped   whether its bytes went with the cap
      #   origin    {kind:, path:}
      #   ran_at    when it last became the running one (ISO 8601), nil
      # @return [Array<Hash>] frozen; [] for a bundle it kept none of
      def kept(bundle)
        list, running = @versions.list_and_running(bundle)
        list.map do |version|
          state = if version.code_hash == running then "running"
                  elsif version.loaded? then "loaded"
                  else "read"
                  end
          failure = version.failure && { hook: version.failure.hook, error: version.failure.error }
          plain(hash: version.code_hash, state: state, failure: failure, refused: version.refused,
                asked: version.asked ? true : false, dropped: version.dropped?, origin: origin(version.origin),
                ran_at: version.ran_at&.getutc&.iso8601(3))
        end.freeze
      end

      private

      def row(name, standing, installed, record)
        kept = @versions.running(name)
        # Frozen all the way down, strings too (copies: a cached text, such
        # as a Standing's refusal, stays as it was).
        Row.new(**plain(bundle: name, state: state_of(name, record), code_hash: record&.code_hash,
                        origin: record && origin(kept&.origin || record.origin), since: kept&.ran_at&.getutc&.iso8601(3),
                        registered: record ? record.counts.select { |_, count| count.to_i.positive? } : {},
                        names: record&.names,
                        guard: record&.guard ? true : false, failure: failure(name, record, kept),
                        back: @versions.last_good(name)&.code_hash, kept: @versions.list(name).size,
                        left: @start_lines[name]&.code_hash, installed: installed, reload: reload(name, record, standing),
                        waiting: waiting_of(name), out: left_out?(name)))
      end

      def waiting_of(name)
        waiting = @waiting[name] or return nil

        { form: waiting.form, hash: waiting.code_hash, asked_by: "agent" }
      end

      def state_of(name, record)
        return "running" if record

        load_failures(name).empty? ? "not_loaded" : "failed_to_load"
      end

      def load_failures(name)
        lines = ReloadCheck.failure_lines(@failures, name)
        lines.empty? ? ReloadCheck.failure_lines(@guard_failures, name) : lines
      end

      def failure(name, record, kept)
        if record
          hook = kept&.failure or return nil
          return { kind: "hook", hook: hook.hook, error: hook.error }.freeze
        end
        line = load_failures(name).first or return nil
        { kind: "load", reason: line.reason.to_s[0, TEXT], location: line.location }.freeze
      end

      def origin(origin)
        return nil unless origin

        { kind: origin.kind.to_s, path: origin.path }.freeze
      end

      # The disk half: what is installed now (a --dev link's folder is the
      # only path), with the installed plugin's code hash read now.
      def installed(standing)
        record = standing.record
        dev = record.dev ? true : false
        { version: record.version, hash: StartLines.installed_hash(standing.name), dev: dev,
          path: dev ? record.source : nil }.freeze
      end

      def reload(name, record, standing)
        verdict = ReloadCheck.call(name, running: record, standing: standing, failures: @failures,
                                         guard_failures: @guard_failures)
        return { can: true }.freeze if verdict.ok?

        why = verdict.kind == :declined ? "no_reload" : verdict.kind.to_s
        { can: false, why: why, detail: plain(verdict.detail) }.freeze
      end

      # +value+ as plain data: symbols as strings; strings, arrays and
      # hashes frozen (a string not frozen yet is copied first).
      def plain(value)
        case value
        when Symbol then value.to_s.freeze
        when String then value.frozen? ? value : value.dup.freeze
        when Array then value.map { |item| plain(item) }.freeze
        when Hash then value.to_h { |key, item| [key.to_sym, plain(item)] }.freeze
        else value
        end
      end
    end
  end
end
