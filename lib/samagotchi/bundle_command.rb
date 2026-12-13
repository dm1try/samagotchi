# frozen_string_literal: true

require_relative "cli/flags"
require_relative "cli/exit"
require_relative "live_versions"
require_relative "memory_bundle"
require_relative "plugin/reload_words"

module Samagotchi
  # `chi bundle`: install, upgrade, uninstall, status, diff, list and build
  # memory bundles (bin/chi dispatches here before OptionParser; the
  # subcommands have their own flags).
  class BundleCommand
    USAGE = <<~TEXT
      Usage: chi bundle <install|upgrade|uninstall|status|diff|list|build|trash|new|test|check|try> [options]

        install <source> [--scope system|project] [--force]
          Install a memory bundle from a directory, zip, tar archive, or git URL.
          Source is the path/URL to the bundle (dir/zip/tar.gz/git).
          --force overwrites existing entries (one that differs is copied to the trash first); default skips them.
          A bundle whose requires_chi this chi doesn't meet is refused; --force installs it anyway.
          So is a memory, plugin or script whose bytes disagree with its manifest sha256; --force installs it too.

        upgrade <source|name> [--scope system|project] [--force] [--dry-run] [--agent|--no-agent]
          Upgrade a bundle (3-way: a file you didn't edit updates; one you edited takes a text
          merge, the old file in the bundle trash; a real conflict leaves it as it is).
          A bare NAME upgrades the bundle installed under that name from the source it came from.
          --dry-run shows what would change. --agent launches interactive session on conflict.
          A bundle whose requires_chi this chi doesn't meet is refused; --force installs it anyway.
          So is a file whose bytes disagree with its manifest sha256; --force installs it too.

        uninstall <bundle> [--scope system|project] [--force]
          Remove a bundle and its index entries (--force moves a locally edited file to the trash).

        status [<bundle>]
          Show provenance and each file's status for bundles. issues= counts what
          needs you: a file that stays behind, is missing or can't be read, or a rule that won't load;
          not a memory or script you edited.

        diff <bundle> [file]
          Show diffs between base/current/incoming for a bundle.

        list
          List installed bundles and the ones shipped with chi that aren't installed.

        build [--scope system|project] [--name NAME] [--version VER] [--description DESC] [--out PATH] [FILES...]
          Build local memories and an installed plugin, rules and scripts into a shareable bundle (dir or zip).
          --scope selects source dir (default: system). --out inferred from extension; default <name>.zip.
          FILES... optional allowlist of *.md basenames to include (default: all but installed bundles' ones);
          a named memory brings its model overlays (<name>.<model-key>.md).

        trash [--empty] [--dry-run] [--older-than DAYS]
          List bundle trash (moved files from uninstalls/upgrades).
          --empty deletes all trash folders. --older-than DAYS keeps only recent ones.

        new NAME [--dir DIR]
          Start a bundle in DIR/NAME (default ./NAME): manifest, plugin, a passing test, README.

        test [PATH] [-- ARGS]
          Run a bundle's test/*_test.rb (Minitest) or spec/ (RSpec) on chi's Ruby and lib.

        check [PATH] [--fix] [--set KEY=VALUE]
          Check a bundle you're writing (default: the current dir): manifest, files, sha256 lines,
          requires_chi, and an install + load in a sandbox. --fix rewrites stale sha256 lines.

        try PATH -p TEXT [options]
          Run one non-interactive model turn with a bundle installed in an isolated sandbox.
    TEXT

    # Each subcommand's --help (and only --help: -h and help are taken as
    # the source or name).
    INSTALL_HELP = <<~TEXT
      Usage: chi bundle install <source> [--scope system|project] [--force]
             chi bundle install --dev PATH

        install <source> [--scope system|project] [--force]
          Install a memory bundle from a directory, zip, tar archive, or git URL,
          or a bundle shipped with chi by name (see: chi bundle list).
          --force overwrites existing entries (one that differs is copied to the trash first); default skips them.
          It also installs a bundle whose requires_chi this chi doesn't meet and a file whose bytes disagree with
          its manifest sha256: without --force both are refused, and the bundle is not written anywhere.
        install --dev PATH
          Install the bundle in the local directory PATH as a link to it: its plugin, rules and scripts
          are PATH's own files (an edit applies at the next worker or chi web restart, with no re-install) and
          their sha256 isn't checked, for this bundle only. Its memories are copied; re-install with --force to
          pick up memory edits. Upgrade refuses it; uninstall removes the link, never PATH's files.
    TEXT
    UPGRADE_HELP = <<~TEXT
      Usage: chi bundle upgrade <source|name> [--scope system|project] [--force] [--dry-run] [--agent|--no-agent]
        --force takes the bundle's file over an edited one, installs a bundle whose requires_chi this chi
        doesn't meet, and installs a file whose bytes disagree with its manifest sha256 (without it each is
        refused, nothing written).
    TEXT
    UNINSTALL_HELP = "Usage: chi bundle uninstall <bundle> [--scope system|project] [--force]"
    BUILD_HELP = <<~TEXT
      Usage: chi bundle build [--scope system|project] [--name NAME] [--version VER] [--description DESC] [--out PATH] [FILES...]

        build [--scope system|project] [--name NAME] [--version VER] [--description DESC] [--out PATH] [FILES...]
          Build local memories and an installed plugin, rules and scripts into a shareable bundle (dir or zip).
          --scope selects source dir (default: system). --out inferred from extension; default <name>.zip.
          FILES... optional allowlist of *.md basenames to include (default: all but installed bundles' ones);
          a named memory brings its model overlays (<name>.<model-key>.md).

        Examples:
          chi bundle build --scope system
          chi bundle build --scope project --name my-bundle --version 1.0.0 --out bundle.zip
          chi bundle build --scope system --out ./my-bundle/ identity.md work.md
    TEXT
    TRASH_HELP = "Usage: chi bundle trash [--empty] [--dry-run] [--older-than DAYS]"
    STATUS_HELP = "Usage: chi bundle status [<bundle>]"
    DIFF_HELP = "Usage: chi bundle diff <bundle> [file]"
    LIST_HELP = "Usage: chi bundle list"
    # What `chi bundle status NAME` says after a plugin's state
    # (MemoryBundle::Status.plugin_status) that keeps it from loading.
    PLUGIN_NOTES = { "modified" => " (edited after install: not loaded; reinstall the bundle)",
                     "unrecorded" => " (no sha256 recorded: not loaded; reinstall the bundle)",
                     "parts missing" => " (its manifest names plugin parts the install has none of: not loaded; reinstall the bundle)" }.freeze

    # The subcommands' flags: --help only; a word not starting with -- is
    # a positional (install's source, -h included). --scope takes whatever
    # follows it; build's value flags not a --flag.
    INSTALL_FLAGS = CLI::Flags.new(help: %w[--help], flag_pattern: /\A--/) do |f|
      f.value "--scope"
      f.switch "--force"
      f.switch "--dev"
    end
    UNINSTALL_FLAGS = CLI::Flags.new(help: %w[--help], flag_pattern: /\A--/) do |f|
      f.value "--scope"
      f.switch "--force"
    end
    UPGRADE_FLAGS = CLI::Flags.new(help: %w[--help], flag_pattern: /\A--/) do |f|
      f.value "--scope"
      f.switch "--force"
      f.switch "--dry-run"
      f.switch "--agent"
      f.switch "--no-agent", key: :agent, set: false
    end
    BUILD_FLAGS = CLI::Flags.new(help: %w[--help], flag_pattern: /\A--/, dash_values: false) do |f|
      %w[--scope --name --version --description --out].each { |name| f.value name }
    end
    TRASH_FLAGS = CLI::Flags.new(help: %w[--help], flag_pattern: /\A--/) do |f|
      f.switch "--empty"
      f.switch "--dry-run"
      f.value "--older-than"
    end
    # status, diff and list take no flag: --help, else an unknown one.
    NO_FLAGS = CLI::Flags.new(help: %w[--help], flag_pattern: /\A--/)

    # @param argv [Array<String>] the arguments after "bundle"
    def initialize(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr)
      @argv = argv.dup
      @stdin = stdin
      @stdout = stdout
      @stderr = stderr
    end

    # @return [Integer] exit status
    def run
      sub = @argv[0]
      if sub.nil? || %w[-h --help help].include?(sub)
        @stdout.puts USAGE
        return 0
      end

      case sub
      when "install" then install(@argv[1..])
      when "upgrade" then upgrade(@argv[1..])
      when "uninstall" then uninstall(@argv[1..])
      when "status" then status(@argv[1..])
      when "diff" then diff(@argv[1..])
      when "list" then list(@argv[1..])
      when "build" then build(@argv[1..])
      when "trash" then trash(@argv[1..])
      when "new" then new_bundle(@argv[1..])
      when "test" then test_bundle(@argv[1..])
      when "check" then check(@argv[1..])
      when "try" then try_bundle(@argv[1..])
      else
        @stderr.puts "Unknown bundle subcommand: #{sub}. Use: install, upgrade, uninstall, status, diff, list, build, trash, new, test, check, try"
        CLI::Exit::USAGE
      end
    end

    private

    def install(rest)
      parsed = parse_flags(INSTALL_FLAGS, rest, "install", help: INSTALL_HELP)
      return parsed if parsed.is_a?(Integer)

      opts = parsed.options
      source = parsed.args.last
      scope = opts[:scope]
      force = opts.fetch(:force, false)
      dev = opts.fetch(:dev, false)
      if source.nil? || source.empty?
        @stderr.puts "Usage: chi bundle install <source> [--scope system|project] [--force]"
        return CLI::Exit::USAGE
      end
      if dev && (Samagotchi::MemoryBundle::SourceNormalizer.git_url?(source) || !File.directory?(source))
        @stderr.puts "chi bundle install --dev takes a local directory (the bundle's source), not #{source}"
        return CLI::Exit::USAGE
      end
      expanded_source = dev ? File.realpath(source) : expand_source(source)
      if dev && File.dirname(expanded_source) == File.realpath(Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR)
        @stderr.puts "chi bundle install --dev cannot be used with chi-shipped bundles or profiles; " \
                     "use chi bundle install #{File.basename(expanded_source)} instead"
        return CLI::Exit::USAGE
      end
      if Samagotchi::MemoryBundle::Profile.shipped_meta?(expanded_source)
        return install_profile(expanded_source, scope: scope, force: force, dry_run: false, word: "Install")
      end

      prepared, bundle_name = prepare_or_fail(expanded_source, "Install")
      return 1 unless prepared
      return 1 if installed_under_another_name?(expanded_source, bundle_name, prepared, "Install")

      installer = installer_for(expanded_source, bundle_name, prepared: prepared, scope: scope, force: force, dev: dev)
      run_installer(installer, bundle_name, failed: "Install") do |manifest|
        print_plugin(manifest)
        print_provenance(bundle_name, manifest)
      end
    end

    def upgrade(rest)
      parsed = parse_flags(UPGRADE_FLAGS, rest, "upgrade", help: UPGRADE_HELP)
      return parsed if parsed.is_a?(Integer)

      opts = parsed.options
      source = parsed.args.last
      scope = opts[:scope]
      force = opts.fetch(:force, false)
      dry_run = opts.fetch(:dry_run, false)
      agent = opts[:agent]
      if source.nil? || source.empty?
        @stderr.puts UPGRADE_HELP
        return CLI::Exit::USAGE
      end
      expanded_source, record = upgrade_source(source)
      return 1 if expanded_source.nil?

      # The record's source: said once, so it is clear which bundle and where
      # it comes from when the name alone was given.
      @stdout.puts "Upgrading #{record.name} from #{expanded_source}" if record

      if Samagotchi::MemoryBundle::Profile.shipped_meta?(expanded_source)
        return install_profile(expanded_source, scope: scope, force: force, dry_run: dry_run, word: "Upgrade")
      end

      prepared, bundle_name = prepare_or_fail(expanded_source, "Upgrade")
      return 1 unless prepared
      return 1 if installed_under_another_name?(expanded_source, bundle_name, prepared, "Upgrade")

      unless Samagotchi::MemoryBundle::Provenance.new(name: bundle_name).installed?
        @stderr.puts "Bundle '#{bundle_name}' not installed — falling back to install"
        # (no Plugin line here)
        installer = installer_for(expanded_source, bundle_name, prepared: prepared, scope: scope, force: force, dry_run: dry_run)
        return run_installer(installer, bundle_name, failed: "Install") do |manifest|
          next dry_run_done if dry_run

          print_provenance(bundle_name, manifest)
        end
      end
      installer = installer_for(expanded_source, bundle_name, prepared: prepared, scope: scope, force: force, upgrade: true, dry_run: dry_run)
      # The record and the manifest as they were/are, for the hint below: it
      # reads which plugin the run touched.
      before = Samagotchi::MemoryBundle::Provenance.new(name: bundle_name).record
      manifest = nil
      status = run_installer(installer, bundle_name, failed: "Upgrade") do |run_manifest|
        manifest = run_manifest
        print_plugin(manifest, plugin: !dry_run)
        next dry_run_done if dry_run

        # Its summary said so, to someone reading.
        Samagotchi::MemoryBundle::Provenance.new(name: bundle_name).clear_merge_notes([], files: installer.merged_files)
        next upgrade_conflicts(installer, bundle_name, expanded_source, agent) if installer.conflicts.any? && !force

        print_provenance(bundle_name, manifest)
      end
      restart_hint(before, manifest, installer) if !dry_run && status != 1
      status
    end

    # The source normalized once (a git clone, a zip or tar extract) and the
    # bundle's name, its manifest's name: for every kind of source, a git URL
    # too. The Installer installs from that extract and removes it. Nil
    # after "<word> failed: …" (an unknown source, or a missing or invalid
    # manifest: an install needs one anyway), the extract removed.
    # @return [Array(MemoryBundle::PreparedSource, String), nil]
    def prepare_or_fail(expanded_source, word)
      prepared = Samagotchi::MemoryBundle::PreparedSource.prepare(expanded_source)
      Samagotchi::BundleManifest::HooksRetired.refuse_source_files(prepared.dir)
      named = [prepared, Samagotchi::BundleManifest.read(dir: prepared.dir).name]
    rescue Samagotchi::MemoryBundle::SourceNormalizer::UnknownSourceError,
           Samagotchi::BundleManifest::ValidationError => e
      @stderr.puts "#{word} failed: #{e.message}"
    ensure
      # Any failure (an unexpected error too) removes the extract.
      prepared&.cleanup unless named
    end

    # A bundle installed from this source under another name: a git URL
    # bundle recorded before chi named it by its manifest (it took the
    # repo's name, chi-foo for name: foo). Installing it again would load
    # both copies' plugin and hooks, so "<word> failed: … installed as
    # chi-foo" instead (the extract removed). Only when no bundle has the
    # manifest's name; sources compare by SourceIdentity.
    # @return [Boolean] refused
    def installed_under_another_name?(expanded_source, bundle_name, prepared, word)
      return false if Samagotchi::MemoryBundle::Provenance.new(name: bundle_name).installed?

      identity = Samagotchi::MemoryBundle::SourceIdentity.of(expanded_source)
      return false unless identity

      other, = Samagotchi::InstalledBundles.each.find do |name, bundle|
        name != bundle_name && !bundle.error? && Samagotchi::MemoryBundle::SourceIdentity.of(bundle.source) == identity
      end
      return false unless other

      prepared.cleanup
      @stderr.puts "#{word} failed: #{expanded_source} is installed as #{other}: `chi bundle uninstall #{other}`, then install it again"
      true
    end

    def installer_for(source, name, scope:, force:, **)
      # A bundle the user installs: a memory, plugin or script whose bytes
      # disagree with its manifest sha is refused, not warned (--force past it).
      Samagotchi::MemoryBundle::Installer.new(source: source, name: name, scope: scope, force: force, strict: true,
                                              refuse_mismatch: true, **)
    end

    # Runs +installer+, prints the version line and its summary, then yields
    # the manifest. Ensures the extracted source dir is cleaned up even if an
    # exception occurs between installer.run and the block (e.g. summary,
    # print_plugin). The block (upgrade_conflicts) still sees
    # the files because cleanup happens after the block returns or raises.
    # @return [Integer] the block's exit status, or 1 after "<failed> failed: …"
    def run_installer(installer, bundle_name, failed:)
      # The version installed before, read before the run rewrites the record.
      old = Samagotchi::MemoryBundle::Provenance.new(name: bundle_name).record&.version.to_s
      _nd, manifest = installer.run
      version = manifest&.version.to_s
      # Current: the same version, and the run wrote nothing.
      current = !version.empty? && old == version && installer.current?
      line = version_line(bundle_name, old, version, current: current)
      @stdout.puts line if line
      summary = installer.summary(current: current)
      @stdout.puts summary unless summary.empty?
      yield manifest
    rescue Samagotchi::MemoryBundle::Installer::InstallError => e
      @stderr.puts "#{failed} failed: #{e.message}"
      1
    ensure
      installer.cleanup_source!
    end

    # The bundle and its version, first in an install's or upgrade's output
    # (a dry run's too: what would be): "mcp 0.8.0 → 0.9.0" when it changes,
    # "mcp 0.9.0" when it doesn't (or for a new install), "mcp 0.9.0 (already
    # current)" when the run wrote nothing either (the summary leaves out its
    # "Up to date" line then). Nil without a manifest version.
    # @param old [String] the installed record's version, "" for none
    # @return [String, nil]
    def version_line(bundle_name, old, version, current:)
      return if version.empty?
      return "#{bundle_name} #{old} → #{version}" unless old.empty? || old == version

      "#{bundle_name} #{version}#{" (already current)" if current}"
    end

    # What /reload NAME can't load (a reload's first scope is hooks,
    # commands, tools and peers: Plugin::ReloadCheck::OUT_OF_SCOPE).
    START_ONLY = Plugin::ReloadWords::START_ONLY

    def print_plugin(manifest, plugin: true)
      return unless plugin && manifest&.plugin

      # Installed with --force past its requires_chi: the Engine won't load it.
      failure = Samagotchi::BundleManifest.requires_chi_failure(manifest.requires_chi, Samagotchi::VERSION)
      parts = manifest.plugin_parts.size
      # A running session loads it with /reload NAME (plan J2), but a guard
      # (required: true) loads only at a start.
      loads = "loads at the next chi start"
      loads = "#{loads}, or with /reload #{manifest.name} in a running session#{START_ONLY}" unless manifest.plugin[:required]
      @stdout.puts "Plugin: #{manifest.plugin[:file]}#{" + #{parts} part#{"s" unless parts == 1}" if parts.positive?} " \
                   "(#{failure ? "won't load on this chi: #{failure}" : loads})"
    end

    # @return [Integer] 0
    def print_provenance(bundle_name, manifest)
      @stdout.puts "Provenance written to: #{Samagotchi::InstalledBundles.dir}/#{bundle_name}/" if manifest
      0
    end

    # @return [Integer] 0
    def dry_run_done
      @stdout.puts "(dry-run: no changes written)"
      0
    end

    # A run wrote or took away a file (Installer#results' words).
    CHANGED_WORDS = %i[installed updated merged removed restored].freeze

    # Only a bundle's plugin stays in a worker's memory: its rules reload by
    # their stamp (GuardrailWiring#rules_stamp), its scripts run from the files
    # the install replaced, and chi no longer loads class-file hooks. So an
    # upgrade or uninstall that changed the plugin -- or brought one in --
    # leaves the old code in every session already up: one line, after the
    # result, with how many sessions and the command for each. Nothing when the
    # plugin is unchanged or there never was one, nothing with no worker that
    # can be restarted.
    # @param before [InstalledBundles::Record, nil] the bundle's record as it was before
    #   the run (an uninstall deletes it, so take it first)
    # @param manifest [BundleManifest, nil] the manifest this run
    #   installed; nil for an uninstall
    # @param installer [Installer, nil] the run, for what it wrote to the plugin
    # @param uninstall [Boolean] an uninstall: the line names /reload NAME --out
    def restart_hint(before, manifest = nil, installer = nil, uninstall: false)
      return if before.nil? || before.error?

      plugin_files = ([before.plugin&.file, *before.plugin&.parts&.keys] + (manifest&.plugin_files || []).map(&:first)).compact.uniq
      changed = if installer
                  plugin_files.any? { |file| CHANGED_WORDS.include?(installer.results[file]&.word) }
                else
                  !before.plugin.nil?
                end
      return unless changed

      ids = Samagotchi::LiveVersions.workers.select(&:restart).map { |worker| worker.session_id.to_s[0, 8] }
      return if ids.empty?

      commands = ids.map { |id| "chi sessions restart #{id}" }
      # An uninstall: /reload NAME --out takes the plugin out of a running
      # session (plan J2), not a guard's.
      out = " (or /reload #{before.name} --out in a running session)" if uninstall && !before.manifest.plugin_required
      @stdout.puts "#{ids.size} session#{"s" unless ids.size == 1} " \
                   "#{ids.size == 1 ? "runs" : "run"} the old code: #{commands.join(", ")}#{out}"
    end

    # An upgrade that kept edited files: launch an agent to merge them
    # (--agent, or yes on a terminal), or say how to take the bundle's.
    # An upgrade that kept edited files exits 2, as a usage error does
    # (scripts already read it so): not CLI::Exit::USAGE by meaning.
    CONFLICTS_KEPT = 2

    # @return [Integer] 0 all resolved, CONFLICTS_KEPT kept some edits
    def upgrade_conflicts(installer, bundle_name, expanded_source, agent)
      standing = Samagotchi::InstalledBundles::FileStanding
      @stdout.puts "\n#{standing.stay_behind(installer.behind.size)}: #{installer.behind.map(&:file).join(", ")}"
      launch = if agent.nil? && @stdin.tty?
                 @stdout.print "Launch an interactive agent to merge them? [y/N] "
                 ans = begin; @stdin.gets; rescue StandardError => _e; nil; end
                 ans && ans.strip.downcase.start_with?("y")
               elsif agent.nil?
                 @stdout.puts "Non-interactive terminal: the rest is upgraded. #{standing::FORCE_TAKES}; --agent in a TTY merges."
                 return CONFLICTS_KEPT
               else
                 agent
               end
      unless launch
        @stdout.puts "The rest is upgraded. #{standing.diff_hint(bundle_name, "FILE")} shows the base; #{standing::FORCE_TAKES}."
        return CONFLICTS_KEPT
      end

      prompt = build_conflict_prompt(bundle_name, installer.conflicts, expanded_source)
      before = installer.conflicts.to_h { |key, info| [key, Samagotchi::MemoryBundle::Merger.digest(info[:current])] }
      @stdout.puts "Launching an interactive session to merge them… (/exit when done)"
      require "samagotchi/terminal_ui/attach_launcher"
      Samagotchi::TerminalUI::AttachLauncher.run(prompt: prompt)
      settle_conflicts(installer.conflicts, before, bundle_name)
    ensure
      # An owned source (git/zip/tar) was kept for the incoming files above;
      # the agent step is done with them now.
      installer.cleanup_source!
    end

    # After the agent step. The installer already recorded the upgrade
    # (conflicted files kept their old base); a file the step changed, with
    # no conflict markers left, now starts from the bundle's version. Any
    # other stays a conflict: moving its base would turn a visible miss into
    # a kept edit the next upgrade says nothing about.
    # @param before [Hash{String => String, nil}] each file's digest before the step
    # @return [Integer] 0 all resolved, CONFLICTS_KEPT some still behind
    def settle_conflicts(conflicts, before, bundle_name)
      merger = Samagotchi::MemoryBundle::Merger
      untouched, changed = conflicts.partition { |key, info| merger.digest(info[:current]) == before[key] }
      marked, clean = changed.partition { |_, info| merger.markers?(info[:current]) }
      settled = Samagotchi::MemoryBundle::Provenance.new(name: bundle_name).resolve_conflicts(clean.to_h)
      gone = clean.map(&:first) - settled
      standing = Samagotchi::InstalledBundles::FileStanding
      untouched.each { |key, _| @stdout.puts standing.still_behind(:untouched, key) }
      marked.each { |key, _| @stdout.puts standing.still_behind(:markers, key) }
      gone.each { |key| @stdout.puts standing.still_behind(:incoming_gone, key) }
      if untouched.empty? && marked.empty? && gone.empty?
        @stdout.puts "Provenance updated after interactive resolution."
        @stdout.puts "Upgrade resolved interactively."
        return 0
      end

      @stdout.puts "Resolved: #{settled.join(", ")}" unless settled.empty?
      CONFLICTS_KEPT
    end

    def uninstall(rest)
      parsed = parse_flags(UNINSTALL_FLAGS, rest, "uninstall", help: UNINSTALL_HELP)
      return parsed if parsed.is_a?(Integer)

      opts = parsed.options
      bundle_name = parsed.args.last
      scope = opts[:scope]
      force = opts.fetch(:force, false)
      if bundle_name.nil? || bundle_name.empty?
        @stderr.puts "Usage: chi bundle uninstall <bundle> [--scope system|project] [--force]"
        return CLI::Exit::USAGE
      end
      record = Samagotchi::MemoryBundle::Provenance.new(name: bundle_name).record
      return uninstall_profile(bundle_name, force: force) if Samagotchi::MemoryBundle::Profile.installed_meta?(bundle_name, record)

      uninstaller = Samagotchi::MemoryBundle::Uninstaller.new(name: bundle_name, scope: scope, force: force)
      begin
        uninstaller.run
        @stdout.puts "Uninstalled bundle '#{bundle_name}'"
        puts_trashed(uninstaller.trashed_files, uninstaller.trash_dir)
        @stdout.puts uninstaller.trash_copy_line if uninstaller.trash_copy_line
        @stdout.puts "Removed: #{uninstaller.removed_files.join(", ")}" unless uninstaller.removed_files.empty?
        uninstaller.warnings.each { |w| @stdout.puts w }
        restart_hint(record, uninstall: true)
        0
      rescue Samagotchi::MemoryBundle::Uninstaller::UninstallError => e
        @stderr.puts "Uninstall failed: #{e.message}"; 1
      end
    end

    # install/upgrade of a shipped profile: its new members (Profile).
    def install_profile(dir, scope:, force:, dry_run:, word:)
      name = File.basename(dir)
      if scope.to_s.strip.downcase == "project"
        @stderr.puts "#{word} failed: #{name} is a profile: its bundles install system-wide (drop --scope project)"
        return 1
      end
      result = Samagotchi::MemoryBundle::Profile.install(dir, dry_run: dry_run, force: force)
      @stdout.puts "#{result.name} v#{result.version} (profile)"
      lines = []
      lines << "#{dry_run ? "would install" : "installed"}: #{result.installed.join(", ")}" unless result.installed.empty?
      lines << "already installed: #{result.already.join(", ")}" unless result.already.empty?
      result.skipped.each { |member, why| lines << "skipped #{member}: #{why}" }
      result.failed.each { |member, why| lines << "failed #{member}: #{why}" }
      lines.concat(result.kept_own_lines)
      lines.concat(result.trash_copies)
      lines << "nothing new to install" if lines.empty?
      lines.each { |line| @stdout.puts "  #{line}" }
      @stdout.puts "(dry-run: no changes written)" if dry_run
      result.failed? ? 1 : 0
    rescue Samagotchi::BundleManifest::ValidationError => e
      @stderr.puts "#{word} failed: #{e.message}"
      1
    end

    # uninstall of a profile: its recorded members, then itself (Profile).
    def uninstall_profile(name, force:)
      result = Samagotchi::MemoryBundle::Profile.uninstall(name, force: force)
      if result.gone
        @stdout.puts "Uninstalled bundle '#{name}'"
        @stdout.puts "Removed: #{result.removed.join(", ")}" unless result.removed.empty?
        result.trash.each_value { |files, dir| puts_trashed(files, dir) }
        result.warnings.each { |w| @stdout.puts w }
        return 0
      end
      @stdout.puts "Removed from #{name}: #{result.removed.join(", ")}" unless result.removed.empty?
      result.trash.each_value { |files, dir| puts_trashed(files, dir) }
      result.warnings.each { |w| @stdout.puts w }
      result.blocked.each { |member, why| @stdout.puts "Kept #{member}: #{why}" }
      @stderr.puts "Uninstall failed: #{name} stays installed until #{result.blocked.keys.join(", ")} goes " \
                   "(chi bundle uninstall #{name} --force)"
      1
    rescue Samagotchi::MemoryBundle::Uninstaller::UninstallError => e
      @stderr.puts "Uninstall failed: #{e.message}"
      1
    end

    # Memory files an uninstall moved to the trash (MemoryBundle::Trash).
    def puts_trashed(files, dir)
      @stdout.puts "Moved to the trash: #{files.join(", ")} (#{dir})" if dir && !files.empty?
    end

    def status(rest)
      parsed = parse_flags(NO_FLAGS, rest, "status", help: STATUS_HELP, max_positionals: 1, noun: "bundle")
      return parsed if parsed.is_a?(Integer)

      name = parsed.args.first
      require "json"
      if name
        st = Samagotchi::MemoryBundle::Status.bundle_status(name)
        unless st
          @stdout.puts "Bundle '#{name}' not installed."
          return 0
        end
        @stdout.puts "Bundle: #{name} v#{st.provenance.version}#{dev_label(st.provenance)} scope=#{status_scope(st)} installed=#{st.provenance.installed_at}"
        if st.scope_error
          @stdout.puts "Target: (unknown scope: this chi can't resolve it; upgrade chi or reinstall the bundle)"
        else
          @stdout.puts "Target: #{st.target_dir}"
        end
        standing = Samagotchi::InstalledBundles::FileStanding
        st.files.each do |k, info|
          next @stdout.puts("  #{k}: unchecked") if info[:unchecked]

          mods = []
          mods << "modified" if info[:modified]
          mods << "missing" if info[:missing]
          mods << "unreadable" if info[:unreadable]
          mods << "no-index" unless info[:index_present] || info[:overlay]
          label = mods.join(",")
          label = "ok" if mods.empty? && !info[:behind]
          label += " (model overlay)" if info[:overlay]
          behind = info[:behind] && "#{info[:behind].state} (#{standing.diff_hint(name, k)})"
          label = [label, behind].reject { |part| part.nil? || part.empty? }.join("; ")
          label += "; #{info[:merge_note].line}#{" (old copy in #{info[:merge_note].trash})" if info[:merge_note].trash}" if info[:merge_note]
          @stdout.puts "  #{k}: #{label}"
        end
        @stdout.puts "  #{manifest_line(st.provenance)}"
        manifest = st.provenance.manifest
        trust = manifest.trust_level || "experimental"
        commit = st.provenance.source_commit
        @stdout.puts "  trust_level: #{trust}"
        @stdout.puts "  source_commit: #{commit}" if commit
        print_assets("Rules", st.rules, " (edited after install: not loaded; reinstall the bundle)")
        print_assets("Scripts", st.scripts, " (edited after install: the next install replaces it, a copy kept in the trash)")
        if (plugin = st.plugin)
          note = PLUGIN_NOTES.fetch(plugin[:state], "")
          @stdout.puts "  Plugin: #{plugin[:file]} [#{plugin[:state]}]#{note}"
          plugin[:parts].reject { |part| part[:state] == "ok" }.each do |part|
            @stdout.puts "    part #{part[:file]} [#{part[:state]}]#{PLUGIN_NOTES.fetch(part[:state], "")}"
          end
          @stdout.puts "    requires_chi: #{plugin[:requires_chi]}" if plugin[:requires_chi]
          @stdout.puts "    not loaded: #{plugin[:requires_failure]}" if plugin[:requires_failure]
        end
        st.needs.each { |need| @stdout.puts "  #{Samagotchi::MemoryBundle::Status.need_line(need)}" }
        (st.provenance.includes || []).each do |member|
          state = Samagotchi::MemoryBundle::Provenance.new(name: member).installed? ? "installed" : "not installed: chi bundle install #{member}"
          @stdout.puts "  includes #{member} [#{state}]"
        end
      else
        bundles = Samagotchi::InstalledBundles.each.to_a
        @stdout.puts "No installed bundles." if bundles.empty?
        bundles.each do |bname, record|
          next @stdout.puts("  #{bname} (manifest.json unreadable)") if record.error?

          st = Samagotchi::MemoryBundle::Status.bundle_status(bname)
          mods = st.files.values.count { |v| v[:behind] || v[:missing] || v[:unreadable] }
          plugin = st.plugin
          mods += 1 if plugin && (plugin[:state] != "ok" || plugin[:requires_failure] || plugin[:parts].any? { |part| part[:state] != "ok" })
          # A rule that is missing or edited doesn't load; a script runs edited.
          mods += st.rules.values.count { |state| state != "ok" } + st.scripts.values.count("missing")
          mods += 1 if st.scope_error
          plugin_info = plugin ? " plugin=#{plugin[:file]}" : ""
          includes = st.provenance.includes
          includes_info = includes ? " includes=#{includes.join(",")}" : ""
          @stdout.puts "  #{bname} v#{st.provenance.version}#{dev_label(st.provenance)} scope=#{status_scope(st)} files=#{st.files.size}#{plugin_info}#{includes_info} issues=#{mods}"
        end
      end
      0
    end

    # A bundle's rules or scripts (MemoryBundle::Status.asset_states), one
    # line each, +modified+ said after an edited one.
    def print_assets(heading, states, modified)
      return if states.empty?

      @stdout.puts "  #{heading} (#{states.size}):"
      states.each do |file, state|
        note = state == "unrecorded" ? PLUGIN_NOTES.fetch(state) : (modified if state == "modified")
        @stdout.puts "    #{file} [#{state}]#{note}"
      end
    end

    # "Manifest: [kept]", or "[from the install record]", and what its case
    # says (MemoryBundle::ManifestStanding).
    def manifest_line(record)
      require_relative "memory_bundle/manifest_standing"
      standing = Samagotchi::MemoryBundle::ManifestStanding
      ["Manifest:", standing.label(record), standing.status_line(record)].compact.join(" ")
    end

    # " dev → /path (missing)" when a dev install's source isn't there, else "".
    def dev_label(record)
      return "" unless record.dev

      " dev → #{record.source}#{" (missing)" unless File.directory?(record.source)}"
    end

    # "team (unknown)" for a scope this chi can't resolve (Status#bundle_status).
    def status_scope(st) = st.scope_error ? "#{st.scope} (unknown)" : st.scope

    def diff(rest)
      parsed = parse_flags(NO_FLAGS, rest, "diff", help: DIFF_HELP, max_positionals: 2)
      return parsed if parsed.is_a?(Integer)

      args = parsed.args
      bname = args[0]
      file_arg = args[1]
      if bname.nil? || bname.empty?
        @stderr.puts "Usage: chi bundle diff <bundle> [file]"; return CLI::Exit::USAGE
      end
      prov = Samagotchi::MemoryBundle::Provenance.new(name: bname)
      record = prov.record
      unless record
        @stderr.puts "Bundle '#{bname}' not installed"; return 1
      end
      scope = record.effective_scope
      begin
        target_dir = Samagotchi::MemoryPaths.scope_dir!(scope)
      rescue ArgumentError => e
        @stderr.puts "Bundle '#{bname}': #{e.message}"; return 1
      end
      plugin_path = prov.plugin_path(record)
      # The plugin's files, its parts first (the load order).
      plugin_files = plugin_path ? [*record.plugin.parts.keys, File.basename(plugin_path)] : []
      if file_arg
        # A memory first, then the plugin (an older chi's hook is no file of the bundle's)
        if record.owns?(file_arg)
          diff_memory(prov, target_dir, file_arg)
        elsif (plugin_file = plugin_files.find { |file| [file, "plugin/#{file}"].include?(file_arg) })
          diff_plugin(prov, record, plugin_file)
        elsif (asset = asset_states(prov, record).find { |a| a.label == file_arg })
          diff_asset(asset)
        else
          @stdout.puts "=== #{file_arg} ==="
          @stdout.puts "(not found in bundle)"
        end
        @stdout.puts ""
      else
        record.files.each_key do |key|
          diff_memory(prov, target_dir, key)
          @stdout.puts ""
        end
        plugin_files.each do |file|
          diff_plugin(prov, record, file)
          @stdout.puts ""
        end
        asset_states(prov, record).select(&:edited?).each do |a|
          diff_asset(a)
          @stdout.puts ""
        end
      end
      0
    end

    # The recorded rules and scripts (no source: an edited one is
    # MemoryBundle::AssetState#edited?), for diff.
    def asset_states(prov, record)
      state = Samagotchi::MemoryBundle::AssetState
      { rule: [prov.guardrails_dir, record.guardrails], script: [prov.scripts_dir, record.scripts] }.flat_map do |kind, (dir, recorded)|
        recorded.keys.sort.map { |name| state.of(File.join(dir, name), kind_of_file: kind, recorded: recorded[name], name: name) }
      end
    end

    # A rule or script keeps no base text: its recorded and current sha256.
    def diff_asset(asset)
      @stdout.puts "=== #{asset.label} ==="
      current = File.file?(asset.path) ? Samagotchi::InstalledBundles::Sha.of_file(asset.path) : "(missing)"
      edited = asset.edited? ? " (edited after install: the next install replaces it, a copy kept in the trash)" : ""
      @stdout.puts "--- recorded sha256=#{Samagotchi::InstalledBundles::Sha.recorded(asset.recorded)} current sha256=#{current}#{edited}"
    end

    # The base and the file; a marked one also the bundle's text it stays
    # behind (its source-less FileState says which).
    def diff_memory(prov, target_dir, key)
      state = Samagotchi::MemoryBundle::FileState.of(key, record: prov.record, provenance: prov, target_dir: target_dir, source_dir: nil)
      print_base_and_current(key, state.paths[:base], state.paths[:current])
      print_incoming(prov, key) if state.marked?
    end

    # The bundle's text a file stays behind (Provenance#incoming_path), so the
    # sections the "stays behind" line names can be read. No saved copy: nothing.
    def print_incoming(prov, key)
      path = prov.incoming_path(key)
      return unless File.exist?(path)

      text = begin
        File.read(path)
      rescue SystemCallError
        nil
      end
      if text
        @stdout.puts "--- incoming (the bundle's #{prov.record.version}, which this file stays behind) ---"
        @stdout.puts text
      else
        @stdout.puts "--- incoming: the bundle's saved copy can't be read ---"
      end
    end

    # One file of the plugin (+file+: the plugin file or a part, by name).
    def diff_plugin(prov, record, file)
      print_base_and_current("plugin/#{file}", prov.plugin_base_path(file), File.join(prov.plugin_dir, file))
      requires_chi = record.manifest.requires_chi
      @stdout.puts "--- metadata: sha256=#{record.plugin_shas[file]}#{" requires_chi=#{requires_chi}" if requires_chi}"
    end

    def print_base_and_current(heading, base, current)
      @stdout.puts "=== #{heading} ==="
      @stdout.puts "--- base (provenance) ---"
      @stdout.puts File.exist?(base) ? File.read(base) : "(no base)"
      @stdout.puts "--- current (on-disk) ---"
      @stdout.puts File.exist?(current) ? File.read(current) : "(missing)"
    end

    def list(rest)
      parsed = parse_flags(NO_FLAGS, rest, "list", help: LIST_HELP, max_positionals: 0)
      return parsed if parsed.is_a?(Integer)

      listing = Samagotchi::MemoryBundle::Listing
      shipped = listing.shipped
      installed = listing.installed(shipped: shipped)
      available = listing.available(shipped: shipped, installed: installed)

      # One column width for both sections, so the names line up.
      name_w = (installed.map { |b| b.name.length } + available.map { |s| s.source.length }).max.to_i
      ver_w = (installed.map { |b| (b.version || "?").to_s.length } + available.map { |s| s.version.length }).max.to_i + 1

      if installed.empty?
        @stdout.puts "No installed bundles."
      else
        @stdout.puts "Installed:"
        installed.each do |b|
          next @stdout.puts("  #{b.name.ljust(name_w)}  (#{b.error})") if b.error

          line = "  #{b.name.ljust(name_w)}  #{"v#{b.version || "?"}".ljust(ver_w)}  scope=#{b.scope || "?"}  " \
                 "#{b.includes ? profile_members(b.includes, installed) : "files=#{b.files}"}  installed=#{b.installed_at || "?"}"
          line += "  (shipped v#{b.upgrade.version}: chi bundle upgrade #{b.upgrade.source})" if b.upgrade
          if b.behind&.any?
            count = Samagotchi::InstalledBundles::FileStanding.behind_count(b.behind.size, unsure: b.behind.any?(&:unsure))
            line += "  (#{count}: chi bundle status #{b.name})"
          end
          @stdout.puts line
        end
        @stdout.puts "  (or all at once: chi update)" if installed.any?(&:upgrade)
      end
      unless available.empty?
        @stdout.puts ""
        @stdout.puts "Available (shipped with chi, install with: chi bundle install <name>):"
        available.each do |s|
          members = s.includes.empty? ? "" : " (#{s.includes.join(", ")})"
          @stdout.puts "  #{s.source.ljust(name_w)}  #{"v#{s.version}".ljust(ver_w)}  #{s.description}#{members}".rstrip
        end
      end
      0
    end

    # An installed profile's list cell: its recorded members still
    # installed, and the ones left out (uninstalled by the user).
    def profile_members(members, installed)
      names = installed.map(&:name)
      here, gone = members.partition { |m| names.include?(m) }
      "includes=#{here.join(",")}#{"  left out=#{gone.join(",")}" unless gone.empty?}"
    end

    def build(rest)
      parsed = parse_flags(BUILD_FLAGS, rest, "build", help: BUILD_HELP)
      return parsed if parsed.is_a?(Integer)

      scope, name, version, out = parsed.options.values_at(:scope, :name, :version, :out)
      description = parsed.options.fetch(:description, "")
      filter_files = parsed.args.empty? ? nil : parsed.args
      # Validate scope if given
      if scope && !%w[system project].include?(scope.to_s.strip.downcase)
        @stderr.puts "Invalid scope '#{scope}', expected system or project"
        return CLI::Exit::USAGE
      end
      begin
        builder = Samagotchi::MemoryBundle::Builder.new(
          scope: scope,
          name: name,
          version: version,
          description: description,
          out: out,
          files: filter_files
        )
        result = builder.run
        @stdout.puts "Built #{result[:files].size} file(s) to #{result[:out_path]}"
        @stdout.puts "Bundle: #{result[:name]} v#{result[:version]} scope=#{result[:scope]}"
        @stdout.puts "Files: #{result[:files].join(", ")}" unless result[:files].empty?
        builder.warnings.each { |w| @stdout.puts w }
        unless result[:placeholder_warnings].empty?
          @stdout.puts "Placeholders:"
          result[:placeholder_warnings].each { |w| @stdout.puts "  #{w}" }
        end
        0
      rescue Samagotchi::MemoryBundle::Builder::BuildError => e
        @stderr.puts "Build failed: #{e.message}"
        1
      end
    end

    def trash(rest)
      parsed = parse_flags(TRASH_FLAGS, rest, "trash", help: TRASH_HELP)
      return parsed if parsed.is_a?(Integer)

      opts = parsed.options
      empty = opts.fetch(:empty, false)
      dry_run = opts.fetch(:dry_run, false)
      older_than = opts[:older_than]

      # --older-than and --dry-run without --empty are a usage error
      if (older_than || dry_run) && !empty
        @stderr.puts "Usage: chi bundle trash [--empty] [--dry-run] [--older-than DAYS]"
        return CLI::Exit::USAGE
      end

      # Validate older_than if given
      if older_than
        if older_than.to_s.match?(/\A\d+\z/) && older_than.to_i > 0
          older_than = older_than.to_i
        else
          @stderr.puts "Usage: chi bundle trash [--empty] [--dry-run] [--older-than DAYS]"
          return CLI::Exit::USAGE
        end
      end

      if empty
        do_empty(older_than_days: older_than, dry_run: dry_run)
      else
        do_list
      end
    end

    def do_list
      entries = Samagotchi::MemoryBundle::Trash.entries
      if entries.empty?
        @stdout.puts "The bundle trash is empty."
        return 0
      end

      entries.each do |e|
        @stdout.puts "  #{e.name}  #{e.files} file#{"s" unless e.files == 1}  #{format_bytes(e.bytes)}  #{format_age(e.time)}"
      end
      @stdout.puts "\nEmpty it with: chi bundle trash --empty [--older-than DAYS]"
      0
    end

    def do_empty(older_than_days:, dry_run:)
      entries = Samagotchi::MemoryBundle::Trash.empty!(
        older_than_days: older_than_days,
        dry_run: dry_run
      )
      if entries.empty?
        @stdout.puts "The bundle trash is empty."
        return 0
      end

      total_files = entries.sum(&:files)
      if dry_run
        entries.each do |e|
          @stdout.puts "Would delete: #{e.name} (#{e.files} file#{"s" unless e.files == 1}, #{format_bytes(e.bytes)})"
        end
        @stdout.puts "\n(dry-run: #{entries.size} folder#{"s" unless entries.size == 1}, #{total_files} file#{"s" unless total_files == 1})"
      else
        @stdout.puts "Deleted #{entries.size} folder#{"s" unless entries.size == 1} (#{total_files} file#{"s" unless total_files == 1}) from the trash."
      end
      0
    end

    # Format bytes as human-readable (B, KB, MB with one decimal)
    def format_bytes(bytes)
      return "0 B" if bytes == 0

      if bytes < 1024
        "#{bytes} B"
      elsif bytes < 1_048_576
        "#{(bytes / 1024.0).round(1)} KB"
      else
        "#{(bytes / 1_048_576.0).round(1)} MB"
      end
    end

    # Format age as "just now", "N minutes ago", "N hours ago", "N days ago"
    def format_age(time)
      now = Time.now
      diff = now - time
      if diff < 60
        "just now"
      elsif diff < 3600
        "#{(diff / 60).to_i} minutes ago"
      elsif diff < 86_400
        "#{(diff / 3600).to_i} hours ago"
      else
        "#{(diff / 86_400).to_i} days ago"
      end
    end

    def new_bundle(rest)
      require_relative "bundle_command/scaffold"
      parsed = parse_flags(Scaffold::FLAGS, rest, "new", help: Scaffold::HELP)
      return parsed if parsed.is_a?(Integer)

      unless parsed.args.size == 1
        @stderr.puts Scaffold::HELP.lines.first
        return CLI::Exit::USAGE
      end
      scaffold = Scaffold.new(parsed.args.first, parent: parsed.options.fetch(:dir, "."))
      begin
        written = scaffold.write
      rescue ArgumentError => e
        @stderr.puts "chi bundle new: #{e.message}"
        return CLI::Exit::FAILED
      end
      shown = scaffold.dir.start_with?("#{Dir.pwd}/") ? scaffold.dir.delete_prefix("#{Dir.pwd}/") : scaffold.dir
      @stdout.puts "Created #{shown}/: #{written.join(", ")}"
      @stdout.puts <<~TEXT
        Next: cd #{shown}, edit plugin.rb and the test, then
          chi bundle test           its tests, on chi's Ruby and lib
          chi bundle check --fix    shas, requires_chi, an install and load in a sandbox
          /reload #{scaffold.name} --from #{scaffold.dir}   in a running session, tries it there as a test bundle
          chi bundle install .      then /reload #{scaffold.name} in a running session, or a new session, loads it
      TEXT
      CLI::Exit::OK
    end

    # ARGS after "--" go to the test runner untouched.
    def test_bundle(rest)
      split = rest.index("--")
      own, args = split ? [rest[0...split], rest[(split + 1)..]] : [rest, []]
      require_relative "bundle_command/test_run"
      parsed = parse_flags(TestRun::FLAGS, own, "test", help: TestRun::HELP)
      return parsed if parsed.is_a?(Integer)

      dir = parsed.args.first || "."
      unless parsed.args.size <= 1 && File.directory?(dir)
        @stderr.puts parsed.args.size > 1 ? TestRun::HELP.lines.first : "chi bundle test: #{dir} isn't a folder"
        return CLI::Exit::USAGE
      end
      TestRun.new(dir, args: args, stdout: @stdout, stderr: @stderr).run
    end

    def check(rest)
      require_relative "bundle_command/check"
      parsed = parse_flags(Check::FLAGS, rest, "check", help: Check::HELP)
      return parsed if parsed.is_a?(Integer)

      settings = check_settings(parsed.options.fetch(:set, []), label: "check") or return CLI::Exit::USAGE
      if parsed.args.size > 1
        @stderr.puts "chi bundle check takes one PATH (#{parsed.args.join(" ")})"
        return CLI::Exit::USAGE
      end
      dir = parsed.args.first || "."
      unless File.directory?(dir)
        @stderr.puts "chi bundle check: #{dir} isn't a folder"
        return CLI::Exit::USAGE
      end
      Check.new(dir, fix: parsed.options.fetch(:fix, false), settings: settings, stdout: @stdout).run
    end

    def try_bundle(rest)
      require_relative "bundle_command/try/command"
      parsed = parse_flags(Try::Command::FLAGS, rest, "try", help: Try::Command::HELP)
      return parsed if parsed.is_a?(Integer)

      Try::Command.new(stdout: @stdout, stderr: @stderr).run(parsed)
    end

    # --set KEY=VALUE values as typed (SessionConfig.typed), or nil
    # after saying what's wrong.
    def check_settings(pairs, label:)
      require_relative "session_config"
      pairs.each_with_object({}) do |pair, out|
        key, sep, value = pair.partition("=")
        unless !sep.empty? && key.match?(SessionConfig::KEY)
          @stderr.puts "chi bundle #{label}: --set takes KEY=VALUE, not #{pair}"
          return nil
        end
        out[key] = SessionConfig.typed(value)
      end
    end

    # +rest+ through +flags+, stopping at the first --help or error.
    #
    # @return [CLI::Flags::Result, Integer] the result, or the exit status
    #   after the help or an unknown flag (a value flag without its value
    #   reads as one)
    def parse_flags(flags, rest, sub, help:, max_positionals: nil, noun: "argument")
      parsed = flags.parse(rest)
      if parsed.help
        @stdout.puts help
        return 0
      end
      if parsed.error
        @stderr.puts "Unknown bundle #{sub} flag: #{parsed.error.arg}"
        return CLI::Exit::USAGE
      end
      if max_positionals && parsed.args.size > max_positionals
        extra = parsed.args[max_positionals..]
        count = if max_positionals == 1
                  "one"
                else
                  max_positionals == 2 ? "two" : max_positionals.to_s
                end
        allowed = if max_positionals.zero?
                    "no #{noun}s"
                  else
                    "at most #{count} #{max_positionals == 1 ? noun : "#{noun}s"}"
                  end
        @stderr.puts "chi bundle #{sub} takes #{allowed} (unexpected #{extra.join(", ")})"
        return CLI::Exit::USAGE
      end
      parsed
    end

    # The source as given: a git URL as is, a shipped bundle's name as its
    # dir, anything else as an expanded path.
    def expand_source(src)
      return src if Samagotchi::MemoryBundle::SourceNormalizer.git_url?(src)

      Samagotchi::MemoryBundle::SourceNormalizer.shipped_bundle_dir(src) || File.expand_path(src)
    end

    # Where an upgrade comes from: the source as given — a git URL, an
    # existing path, a shipped bundle's name, as install takes them — or,
    # for the bare name of an installed bundle, the source its record keeps.
    # A dev install is refused (it already follows its source), and a record
    # whose source is relative, empty or gone says so. nil after such a
    # refusal, written to stderr.
    # @return [Array(String, InstalledBundles::Record, nil), nil] [the source, the
    #   record that named it (nil for a source as given)]
    def upgrade_source(source)
      normalizer = Samagotchi::MemoryBundle::SourceNormalizer
      given = normalizer.git_url?(source) || normalizer.shipped_bundle_dir(source) || File.exist?(File.expand_path(source))
      return [expand_source(source), nil] if given

      record = Samagotchi::MemoryBundle::Provenance.new(name: source.to_s.strip).record
      return [expand_source(source), nil] if record.nil? || record.error?

      if record.dev
        @stderr.puts "Upgrade failed: #{Samagotchi::MemoryBundle::Installer.dev_install_line(record.name, record.source)}"
        return nil
      end

      recorded = record.source.to_s.strip
      return [recorded, record] if normalizer.git_url?(recorded) || (recorded.start_with?("/") && File.exist?(recorded))

      @stderr.puts "Upgrade failed: #{Samagotchi::MemoryBundle::Installer.source_gone_line(record.name, recorded)}"
      nil
    end

    def build_conflict_prompt(bundle_name, conflicts, expanded_source)
      lines = []
      lines << "Memory bundle upgrade has conflicts that need interactive resolution."
      lines << "Bundle: #{bundle_name}"
      lines << "Source: #{expanded_source}"
      lines << "Conflicts (#{conflicts.size} file(s)):"
      conflicts.each do |file_key, info|
        lines << "  - #{file_key}"
        lines << "    base:     #{info[:base]} (provenance snapshot)"
        lines << "    current:  #{info[:current]} (on-disk, has local edits)"
        lines << "    incoming: #{info[:incoming]} (new bundle version)"
        begin
          if File.exist?(info[:current]) && File.exist?(info[:incoming])
            _base_content = File.exist?(info[:base]) ? File.read(info[:base]) : ""
            cur = File.read(info[:current])
            inc = File.read(info[:incoming])
            lines << "    --- current vs incoming preview ---"
            # simple line diff preview (first 40 lines)
            cur_lines = cur.lines
            inc_lines = inc.lines
            max = [cur_lines.size, inc_lines.size].max
            preview = []
            max.times do |i|
              break if preview.size >= 30

              c = cur_lines[i]
              n = inc_lines[i]
              if c != n
                preview << "- #{c.chomp}" if c
                preview << "+ #{n.chomp}" if n
              end
            end
            lines.concat(preview)
            lines << "    --- end preview ---"
          end
        rescue StandardError
          # No preview for a file that can't be read: the diff lines stand alone.
        end
      end
      lines << ""
      lines << "Your task: resolve each conflict by editing the file in place using the memory_write tool."
      lines << "Use memory_read to inspect current content if needed. The correct scope for memory_write is the bundle's scope."
      lines << "When all conflicts are resolved, type /exit to finish. If you stop early, the files stay as they are (the rest of the upgrade is already applied)."
      lines.join("\n")
    end
  end
end
