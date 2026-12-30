# frozen_string_literal: true

require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "../memory_bundle"
require_relative "../memory_bundle/shas"
require_relative "../memory_bundle/memory_files"
require_relative "../plugin/api"
require_relative "../plugin/loader"
require_relative "../version"
require_relative "../cli/flags"
require_relative "api_calls"
require_relative "page_calls"
require_relative "page_text"

module Samagotchi
  class BundleCommand
    # `chi bundle check [PATH] [--fix] [--set KEY=VALUE]`: what keeps the
    # bundle at PATH from installing and loading cleanly, one finding per
    # line (docs/cli.md):
    #
    #   error|warn|info CODE file[:line]: message (fix: hint)
    #
    # It installs and loads the bundle in a Testing::Sandbox (temp HOME and
    # XDG dirs), not in the user's config or state, but in this process: the
    # plugin's own code runs as written; --fix rewrites stale
    # sha256 lines (MemoryBundle::Shas). #run returns 0 without errors, 1
    # with any.
    #
    # installed: true is `chi update`'s look at a bundle someone else wrote
    # (InstalledCheck, on a MemoryBundle::InstalledCopy): what this chi breaks
    # of it, and none of what only its author can act on in a source tree.
    class Check
      HELP = <<~TEXT
        Usage: chi bundle check [PATH] [--fix] [--set KEY=VALUE]

          Check the bundle at PATH (default: .) as an install would take it, one finding per line:
            error|warn|info CODE file[:line]: message (fix: hint)
          It installs and loads the bundle in a sandbox (temp HOME, config and state), not in yours, but its plugin
          runs in this process as written: run it on code you'd install.
          --fix            rewrite stale and placeholder sha256 lines in manifest.yml
          --set KEY=VALUE  a setting for the load (config.yml bundles: <name>: KEY), repeatable
          Exit status: 0 no errors, 1 errors, 2 usage.
      TEXT
      FLAGS = CLI::Flags.new(help: %w[-h --help], flag_pattern: /\A--/) do |f|
        f.switch "--fix"
        f.value "--set", key: :set, repeat: true
      end

      Finding = Data.define(:level, :code, :file, :line, :message, :fix) do
        def error? = level == :error

        def to_s
          where = line ? "#{file}:#{line}" : file
          "#{level} #{code} #{where}: #{message}#{" (fix: #{fix})" if fix}"
        end
      end

      LIB_DIR = File.expand_path("../..", __dir__)
      TRUSTED = %w[reviewed trusted].freeze
      # A call of the plugin API (with one member after it: ctx.sessions.children),
      # or a name SINCE lists, in the source.
      API_CALL = /\b(?:chi|ctx)\.[a-z_]+(?:\.[a-z_]+)?\b|\bfallback_for:|\bSamagotchi::AtomicFile\b/
      # A requirement's lower bound: >= X, > X, ~> X or = X.
      LOWER_BOUND = /\A(?:>=|>|~>|=)?\s*(\d+(?:\.\d+)*)\z/

      # @param dir [String] the bundle's folder
      # @param fix [Boolean] rewrite stale sha lines
      # @param settings [Hash] config.yml `bundles: <name>:` for the load
      # @param installed [Boolean] +dir+ is a bundle's installed copy
      def initialize(dir, fix: false, settings: {}, installed: false, stdout: $stdout)
        @dir = File.expand_path(dir)
        @fix = fix
        @settings = settings
        @installed = installed
        @stdout = stdout
        @findings = []
      end

      # @return [Array<Finding>] what #run found
      attr_reader :findings

      # @return [Integer] exit status
      def run
        manifest = read_manifest
        manifest = nil if manifest && hooks_retired?
        if manifest
          missing = check_files(manifest)
          check_source_tree(manifest, missing) unless @installed
          check_keys(manifest)
          check_panels(manifest)
          check_command(manifest)
          check_pages(manifest)
          check_requires_chi(manifest)
          check_trust(manifest) unless @installed
          check_clash(manifest)
          check_settings(manifest) unless @installed
          check_install(manifest) unless missing || placeholders? || manifest.session_settings_clash
          check_api(manifest)
          check_relative_requires(manifest)
          check_fail_closed(manifest) unless @installed
          check_boundary(manifest)
          check_tests unless @installed
        end
        errors = @findings.count(&:error?)
        warnings = @findings.count { |f| f.level == :warn }
        @stdout.puts "#{errors.zero? ? "ok" : "failed"}: #{errors} error#{"s" unless errors == 1}, " \
                     "#{warnings} warning#{"s" unless warnings == 1} (#{display(@dir)})"
        errors.zero? ? CLI::Exit::OK : CLI::Exit::FAILED
      end

      private

      def check_source_tree(manifest, missing)
        check_unlisted(manifest)
        check_shas unless missing
      end

      def add(level, code, file, message, line: nil, fix: nil)
        finding = Finding.new(level: level, code: code, file: file, line: line, message: message, fix: fix)
        @findings << finding
        @stdout.puts finding
      end

      def path(rel) = File.join(@dir, rel)

      def display(dir) = dir.start_with?("#{Dir.pwd}/") ? dir.delete_prefix("#{Dir.pwd}/") : dir

      # Through symlinks on both sides: a linked path to chi's own bundle is it.
      def shipped? = File.dirname(File.realpath(@dir)) == File.realpath(MemoryBundle::SourceNormalizer::SHIPPED_DIR)

      # ── manifest ──────────────────────────────────────────────────────

      # The manifest, parsed with its placeholder shas taken (a stale sha is
      # check_shas' finding, not a parse error); nil after a `manifest` error.
      def read_manifest
        unless File.file?(path("manifest.yml"))
          add(:error, :manifest, "manifest.yml", "no manifest.yml in #{display(@dir)}", fix: "chi bundle new NAME")
          return nil
        end

        @text = File.read(path("manifest.yml"))
        Dir.mktmpdir("chi-bundle-check-") do |tmp|
          File.write(File.join(tmp, "manifest.yml"), MemoryBundle::Shas.parseable(@text))
          BundleManifest.read(dir: tmp)
        rescue BundleManifest::HooksRetired => e
          add(:error, :"hooks-retired", "manifest.yml", e.message, line: manifest_line("hooks"), fix: hooks_fix)
          nil
        rescue BundleManifest::ValidationError => e
          add(:error, :manifest, "manifest.yml", e.message.gsub(tmp, display(@dir)))
          nil
        end
      end

      # A source with hooks/*.rb (listed or not) can't be installed: the run
      # stops there, as after a manifest error (Manifest::HooksRetired.refuse_source_files).
      def hooks_retired?
        files = BundleManifest::HooksRetired.files_in(@dir)
        return false if files.empty?

        add(:error, :"hooks-retired", "hooks/", BundleManifest::HooksRetired.for_files(files).message, fix: hooks_fix)
        true
      end

      def hooks_fix = "hook the events from plugin.rb with chi.on, then remove hooks/ and the manifest's hooks:"

      # The line of manifest.yml naming +file+ (its entry), or nil.
      def manifest_line(file)
        base = File.basename(file)
        index = @text.lines.index { |l| l.match?(/\A\s*(?:file: )?["']?#{Regexp.escape(base)}["']?:?(?:\s|\z)/) }
        index && (index + 1)
      end

      # ── the manifest's own keys ───────────────────────────────────────

      # A key this chi's parser never reads is one it ignores, and a key whose
      # floor is above what requires_chi admits is one an older chi would
      # ignore too. The floor is the author's fix, so an installed bundle gets
      # only the unknown-key line, as check_floor's call floor does today.
      def check_keys(manifest)
        manifest.unknown_keys.each do |key|
          add(:warn, :"unknown-key", "manifest.yml", BundleManifest.unknown_key_line(key), line: manifest_line(key.to_s.delete_prefix("command.")),
              fix: "update chi, or remove #{key}: if it's a typo")
        end
        check_key_floor(manifest) unless @installed
      end

      # The manifest uses a key the oldest chi requires_chi admits never read.
      # No plugin needed: the key is the bundle's own claim.
      def check_key_floor(manifest)
        key, version = manifest.floor_keys.max_by { |_, floor| Gem::Version.new(floor) }
        return if key.nil?

        bound = lower_bound(manifest.requires_chi)
        return if bound && Gem::Version.new(version) <= bound

        add(:warn, :"requires-chi-floor", "manifest.yml",
            "#{manifest.requires_chi ? "requires_chi #{manifest.requires_chi.inspect} admits chi #{bound}," : "no requires_chi,"} " \
            "but the manifest uses #{key_label(key)}, which needs chi #{version}",
            line: manifest_line(key.split(".").first), fix: "requires_chi: \">= #{version}\"")
      end

      # What the manifest's panels: declare (Panels): who sees each panel
      # and who holds each privilege it names, as chi web decides it
      # (Panels.visible over Web::Roles.holds?, per role). Info only: the
      # parse already refused a bad one.
      def check_panels(manifest)
        return if manifest.panels.empty?

        require_relative "../web/roles"
        roles = Web::Roles::BY_NAME.keys
        line = manifest_line("panels")
        manifest.panels.each do |panel|
          seen = roles.reject { |role| Panels.visible([panel], holds: ->(name) { Web::Roles.holds?(role, name) }).empty? }
          add(:info, :panel, "manifest.yml", "panel #{panel.name} (#{panel.slot}; seen by: #{seen.join(", ")})", line: line)
        end
        manifest.panels.filter_map(&:visible_to).uniq.each do |name|
          held = roles.select { |role| Web::Roles.holds?(role, name) }
          add(:info, :privilege, "manifest.yml", "privilege #{name} (held by: #{held.join(", ")})", line: line)
        end
      end

      # The terminal command the bundle brings; info only (the parse refused a
      # command: that names no script), but for one Ruby can't read.
      def check_command(manifest)
        return unless manifest.command

        rel = "scripts/#{manifest.command}"
        add(:info, :command, "manifest.yml", "chi bundle run #{manifest.name} runs #{rel}", line: manifest_line("command"))
        check_syntax(:command, rel, File.read(path(rel))) if File.file?(path(rel))
      end

      # A page's script Ruby can't read: every run of the page would fail.
      # And which pages ask for text of the user's sessions, as an install says.
      def check_pages(manifest)
        page_sources(manifest).each do |rel, source|
          check_syntax(:page, rel, source)
          add(:info, :text, rel, PageText.line([File.basename(rel, ".rb")])) if PageCalls.new(source).reads_text?
        end
      end

      def check_syntax(code, rel, source)
        RubyVM::InstructionSequence.compile(source, rel)
      rescue SyntaxError => e
        add(:error, code, rel, "isn't Ruby this chi can read: #{e.message.lines.first.to_s.strip}")
      end

      # How to name a SINCE key in a message: a shape is not a key on its own.
      def key_label(key)
        case key
        when "files.description" then "a files: entry given as a mapping"
        when "session_settings.types", "settings.types" then "#{key.split(".").first}: as a mapping of keys to types"
        when "plugin.parts" then "plugin: parts:"
        else "#{key}:"
        end
      end

      # ── files ─────────────────────────────────────────────────────────

      # @return [Boolean] whether a listed file is missing
      def check_files(manifest)
        listed = listed_files(manifest)
        missing = listed.reject { |rel| File.file?(path(rel)) }
        missing.each do |rel|
          add(:error, :"missing-file", "manifest.yml", "lists #{rel}, which isn't in the bundle", line: manifest_line(rel),
                                                                                                fix: "add the file or drop the entry")
        end
        !missing.empty?
      end

      def listed_files(manifest)
        manifest.files.keys + manifest.plugin_files.map(&:first) +
          manifest.scripts.keys.map { |s| File.join("scripts", s) }
      end

      # What an install leaves out: a memory files: doesn't list (by
      # MemoryFiles' rules), a plugin or script the manifest doesn't name.
      def check_unlisted(manifest)
        memories = MemoryBundle::MemoryFiles.select(@dir, manifest)
        loose = Dir.glob(path("*.md")).map { |f| File.basename(f) }.sort.reject do |name|
          memories.include?(name) || MemoryBundle::MemoryFiles.repo_meta?(name)
        end
        loose.each { |name| unlisted(name, "files:") }
        if manifest.plugin
          plugin_files = manifest.plugin_files.map(&:first)
          Dir.glob(path("*.rb")).map { |f| File.basename(f) }.sort.each do |name|
            unlisted(name, "plugin: parts:") unless plugin_files.include?(name)
          end
          listed = listed_files(manifest)
          Dir.glob(path("**/*.rb")).sort.each do |file|
            rel = file.delete_prefix("#{@dir}/")
            next unless rel.include?("/")
            next if rel.start_with?("spec/", "test/") || listed.include?(rel)

            unlisted_nested_plugin_part(rel, manifest.plugin[:file])
          end
        elsif File.file?(path("plugin.rb"))
          unlisted("plugin.rb", "plugin:")
        end
        Dir.glob(path("scripts/*")).sort.each do |file|
          unlisted("scripts/#{File.basename(file)}", "scripts:") unless manifest.scripts.key?(File.basename(file))
        end
      end

      def unlisted_nested_plugin_part(rel, plugin_file)
        add(:warn, :unlisted, rel,
            "manifest.yml's plugin: parts: doesn't list it, so an install leaves it out; parts sit next to #{plugin_file}",
            fix: "move it up as #{File.basename(rel)} and list it under plugin: parts:, then chi bundle check --fix")
      end

      def unlisted(rel, key)
        add(:warn, :unlisted, rel, "manifest.yml's #{key} doesn't list it, so an install leaves it out",
            fix: "list it under #{key}, then chi bundle check --fix")
      end

      # ── sha256 lines ──────────────────────────────────────────────────

      def check_shas
        if @fix
          text, changes = MemoryBundle::Shas.refresh(@dir, @text)
          unless changes.empty?
            File.write(path("manifest.yml"), text)
            @text = text
            changes.each { |file, _old, new| @stdout.puts "fixed sha #{file} → sha256:#{new[0, 12]}…" }
          end
        end
        MemoryBundle::Shas.stale(@dir, @text).each do |stale|
          line = manifest_line(stale.file)
          if stale.old.nil?
            add(:error, :sha, "manifest.yml", "#{stale.file} has no sha256 line, so it installs unchecked", line: line,
                                                                                                          fix: "add `sha256: sha256:` under its entry, then chi bundle check --fix")
          else
            what = stale.old.empty? ? "a placeholder sha256" : "a stale sha256"
            add(:error, :sha, "manifest.yml", "#{what} for #{stale.file}", line: line, fix: "chi bundle check --fix")
          end
        end
      rescue MemoryBundle::Shas::Error => e
        add(:error, :sha, "manifest.yml", e.message.sub(%r{\A[^/]+/manifest\.yml:? ?}, ""))
      end

      # ── requires_chi ──────────────────────────────────────────────────

      def code?(manifest) = manifest.plugin || manifest.scripts.any?

      def check_requires_chi(manifest)
        line = manifest_line("requires_chi")
        if (failure = BundleManifest.requires_chi_failure(manifest.requires_chi, VERSION))
          @too_new = true
          add(:error, :"requires-chi", "manifest.yml", "this chi can't load it: #{failure}", line: line,
                                                                                            fix: "chi update, or lower requires_chi")
        elsif manifest.requires_chi.nil? && code?(manifest) && !@installed
          add(:warn, :"requires-chi", "manifest.yml", "no requires_chi for a bundle with code", fix: "add requires_chi: \">= #{VERSION}\"")
        end
        check_floor(manifest, line) if manifest.requires_chi && !@too_new && !@installed
      end

      # The plugin or a page calls an API newer than the oldest chi
      # requires_chi admits: the newest call across all of their files.
      def check_floor(manifest, line)
        floor = lower_bound(manifest.requires_chi)
        return unless floor

        found = (plugin_calls(manifest) + page_calls(manifest)).select { |_, call| Plugin::Api::SINCE.key?(call) }
        return if found.empty?

        file, call = found.max_by { |_, c| Gem::Version.new(Plugin::Api::SINCE[c]) }
        version = Plugin::Api::SINCE[call]
        return unless Gem::Version.new(version) > floor

        add(:warn, :"requires-chi-floor", "manifest.yml",
            "requires_chi #{manifest.requires_chi.inspect} admits chi #{floor}, but #{file} uses " \
            "#{call.delete_prefix("page.")}, which needs chi #{version}", line: line,
                                                                                      fix: "requires_chi: \">= #{version}\"")
      end

      # [[file, call]] of the plugin's files, a call as Plugin::Api::SINCE names it.
      def plugin_calls(manifest)
        plugin_sources(manifest).flat_map do |file, source|
          calls = source.scan(API_CALL).flat_map { |call| [call, call.split(".").first(2).join(".")] }
          (calls + ApiCalls.new(source).keywords).uniq.map { |call| [file, call] }
        end
      end

      # The same of the page scripts.
      def page_calls(manifest)
        page_sources(manifest).flat_map { |file, source| PageCalls.new(source).names.map { |call| [file, call] } }
      end

      def lower_bound(requirement)
        requirement.to_s.split(",").filter_map do |part|
          version = part.strip[LOWER_BOUND, 1]
          Gem::Version.new(version) if version
        end.max
      end

      def check_trust(manifest)
        return if shipped? || !TRUSTED.include?(manifest.trust_level)

        add(:warn, :trust, "manifest.yml", "trust_level: #{manifest.trust_level} is set by the bundle's author",
            line: manifest_line("trust_level"), fix: "leave it out unless someone reviewed the bundle")
      end

      # ── install and load ──────────────────────────────────────────────

      # Before the sandbox: the user's installed bundles and chi's shipped ones.
      def check_clash(manifest)
        name = manifest.name
        # A session setting --set would read as chi's own: the install refuses it.
        if (clash = manifest.session_settings_clash)
          add(:error, :clash, "manifest.yml", clash, line: manifest_line("session_settings"))
        end
        shipped = MemoryBundle::Listing.shipped.map(&:name) + [MemoryBundle::SystemBundle::BUNDLE_NAME]
        if shipped.include?(name) && !shipped?
          add(:warn, :clash, "manifest.yml", "chi ships a bundle named #{name}; installing this one replaces chi's",
              line: manifest_line("name"), fix: "rename the bundle")
        end
        # A shipped bundle installed from any chi's copy is that bundle; an
        # installed copy is the installed bundle.
        return if shipped? || @installed

        record = installed_record(name)
        return unless record
        return unreadable_clash(name, record.error) if record.error
        return if File.expand_path(record.source.to_s) == @dir

        add(:warn, :clash, "manifest.yml", "a bundle named #{name} is installed from #{record.source}",
            line: manifest_line("name"), fix: "rename the bundle, or chi bundle upgrade #{display(@dir)} to replace it")
      end

      # The installed same-named bundle's record; an unreadable one as
      # InstalledBundles::Record.unreadable.
      def installed_record(name)
        MemoryBundle::Provenance.new(name: name).record
      rescue JSON::ParserError, SystemCallError => e
        InstalledBundles::Record.unreadable(name, "#{e.class}: #{e.message.lines.first&.strip}")
      end

      def unreadable_clash(name, error)
        add(:warn, :clash, "manifest.yml", "a bundle named #{name} is installed, but its record can't be read (#{error})",
            line: manifest_line("name"), fix: "rename the bundle, or chi bundle install --force #{display(@dir)} to replace it")
      end

      # An unfilled `sha256: sha256:` isn't YAML: the Installer can't read
      # the manifest until --fix fills it.
      def placeholders?
        return false unless @findings.any? { |f| f.code == :sha && f.message.start_with?("a placeholder") }

        add(:info, :install, "manifest.yml", "skipped until the placeholder shas are filled", fix: "chi bundle check --fix")
        true
      end

      def check_install(manifest)
        require_relative "../testing"
        result = nil
        # The log's echoes (the "experimental" line every external bundle
        # gets) are left out: what failed is in the result.
        quietly do
          Testing::Sandbox.with do |sandbox|
            result = Testing::Install.run(@dir, settings: @settings, sandbox: sandbox, force: true)
          end
        end
        install_warnings(manifest, result.warnings)
        # The loaders refuse a bundle requires_chi rules out: that's the requires-chi error.
        result.failures.each { |failure| install_failure(failure) unless @too_new && failure.reason.include?("it requires chi") }
        report_registered(manifest, result.registered)
      rescue MemoryBundle::Installer::InstallError, BundleManifest::ValidationError => e
        add(:error, :install, "manifest.yml", e.message)
      rescue StandardError => e
        # Whatever else the install or the load raised: one finding, not a trace.
        add(:error, :install, "manifest.yml", "the sandboxed install failed: #{e.class}: #{e.message}")
      end

      def quietly
        saved = $stderr
        $stderr = StringIO.new
        yield
      ensure
        $stderr = saved
      end

      # --set KEY=VALUE against the manifest's settings:, as config.yml's are.
      def check_settings(manifest)
        return if manifest.settings.nil? || @settings.empty?

        require_relative "../bundle_settings_check"
        BundleSettingsCheck.record_warnings(manifest, @settings).each { |line| add(:warn, :settings, "manifest.yml", line, line: manifest_line("settings")) }
      end

      def install_warnings(manifest, warnings)
        stale_reported = @findings.any? { |f| f.code == :sha }
        warnings.each do |warning|
          next if stale_reported && warning.start_with?("Checksum mismatch")
          # An unknown manifest key is check_keys' row, with the fix the install
          # can't offer; the same condition twice would be two rows.
          next if warning.include?("doesn't know the manifest key")
          # check_message_actions' row.
          next if manifest.message_actions_left_out.any? { |left| left.why == warning }
          next if @too_new && warning.include?("won't load:")
          # This machine's PATH, said at install; nothing a chi update changed.
          next if @installed && warning.start_with?("needs ")

          if warning.start_with?("needs ")
            add(:warn, :install, "manifest.yml", warning)
          else
            add(:error, :install, "manifest.yml", warning)
          end
        end
      end

      def install_failure(failure)
        file, line = failure.location&.match(/\A(.+):(\d+)\z/)&.captures
        file = file ? file.delete_prefix("#{@dir}/") : "manifest.yml"
        add(:error, :install, file, "#{failure.what} failed to load: #{failure.reason}", line: line&.to_i)
      end

      def report_registered(manifest, registered)
        plugin = manifest.plugin ? manifest.plugin[:file] : "manifest.yml"
        registered.commands.each { |command| add(:info, :registered, plugin, "command #{command.name}") }
        check_views(manifest, registered.commands)
        check_message_actions(manifest, registered.commands)
        check_start_commands(manifest, registered.commands)
        registered.tools.each { |name| add(:info, :registered, plugin, "tool #{name}") }
        registered.hooks.each do |event, hooks|
          hooks.each do |hook|
            file = plugin
            next add(:info, :registered, file, "hook #{event} (priority #{hook.priority})") if Hooks::EVENTS.include?(event)

            add(:warn, :"hook-event", file, "hook on #{event.inspect}, which chi never fires",
                fix: "one of #{Hooks::EVENTS.join(", ")}")
          end
        end
        { "init" => registered.inits, "toolkit" => registered.toolkits, "tool source" => registered.tool_sources,
          "peer" => registered.peers, "prompt section" => registered.prompt_sections,
          "audience" => registered.audiences }.each do |what, names|
          names.each { |name| add(:info, :registered, plugin, "#{what} #{name}") }
        end
      end

      # A button's command gets one text (the turn id, a newline, the user's
      # words) while a turn may run, and shows its answer itself: this
      # bundle's own, public, anytime, without params:. An entry this chi
      # leaves out is an error too: the author sees no button.
      def check_message_actions(manifest, commands)
        line = manifest_line("message_actions")
        manifest.message_actions_left_out.each do |left|
          add(@installed ? :warn : :error, :"message-action", "manifest.yml", left.why, line: line, fix: "chi update, or correct the entry")
        end
        manifest.message_actions.each do |action|
          name = action.command_name
          command = commands.find { |c| c.name == name }
          problem = if command.nil? then "names #{name}, which this bundle doesn't register"
                    elsif command.private_command then "names #{name}, which is private (a button's command is public)"
                    elsif !command.anytime then "names #{name}, which isn't anytime: true (a button works while a turn runs)"
                    elsif command.params then "names #{name}, which has params: (a button's command takes the text)"
                    end
          next add(:info, :"message-action", "manifest.yml", "button #{action.name} (on: #{action.on}): #{action.label}", line: line) unless problem

          add(:error, :"message-action", "manifest.yml", "button #{action.name}: command #{problem}", line: line,
                                                                                                  fix: "chi.command \"#{name}\", …, anytime: true, with no params:")
        end
      end

      # A command the start page offers is sent as a session's first line:
      # this bundle's own, and public.
      def check_start_commands(manifest, commands)
        line = manifest_line("start_commands")
        manifest.start_commands.each do |name, words|
          command = commands.find { |c| c.name == name }
          problem = if command.nil? then "this bundle doesn't register it"
                    elsif command.private_command then "it is private (a session's first line is public)"
                    end
          next add(:info, :"start-command", "manifest.yml", "#{name}: #{words}", line: line) unless problem

          add(:error, :"start-command", "manifest.yml", "start_commands: #{name}: #{problem}", line: line, fix: "chi.command \"#{name}\", …, not private")
        end
      end

      # A view: panel asks its command with no values as it opens: the
      # command must be this bundle's, private, and need no field.
      def check_views(manifest, commands)
        manifest.panels.select(&:view).each do |panel|
          command = commands.find { |c| c.name == panel.view }
          problem = if command.nil? then "names #{panel.view}, which this bundle doesn't register"
                    elsif !command.private_command then "names #{panel.view}, which isn't private (only its asker gets a panel's answer)"
                    elsif command.needs.any? then "names #{panel.view}, which needs #{command.needs.join(", ")} (a view is asked with no values)"
                    end
          next unless problem

          add(:error, :panel, "manifest.yml", "panel #{panel.name}: view #{problem}", line: manifest_line("panels"),
                                                                                       fix: "chi.command \"#{panel.view}\", …, private: true, with every field optional or defaulted")
        end
      end

      # ── what it reaches of chi ────────────────────────────────────────

      # A warning, as a name past the boundary is: the script may be written
      # for a newer chi, and a call on a path that never runs breaks nothing.
      def check_api(manifest)
        sources = plugin_sources(manifest).map { |file, source| [file, ApiCalls.new(source)] } +
                  page_sources(manifest).map { |file, source| [file, PageCalls.new(source)] }
        sources.each do |file, calls|
          calls.findings.each { |finding| add(:warn, :api, file, finding.message, line: finding.line, fix: finding.fix) }
        end
      end

      # A plugin file that loads another with require_relative: that file is
      # not hashed at install, not shown on plugin_reload's card, and a
      # second load in one worker (a /reload) keeps Ruby's first copy.
      # parts: is the way (each one hashed, kept and evaluated again).
      def check_relative_requires(manifest)
        plugin_sources(manifest).each do |file, source|
          found = Plugin::Source.relative_requires_in(source).first or next
          line = found.first

          add(:warn, :"require-relative", file, "loads a file with require_relative: an install doesn't hash it, " \
                                                "plugin_reload's card doesn't show it, and a /reload keeps its first copy",
              line: line,
              fix: "list the file under plugin: parts:, which chi loads in order before the plugin file")
        end
      end

      # [[file, text]] for each of the plugin's files on disk, parts first
      # (BundleManifest#plugin_files' order); [] without a plugin.
      def plugin_sources(manifest)
        manifest.plugin_files.filter_map { |file, _| [file, File.read(path(file))] if File.file?(path(file)) }
      end

      # [[file, text]] for each page script (pages:) on disk. Not the scripts
      # they load: `page` and `runtime` are a page's own script's only.
      def page_sources(manifest)
        manifest.pages.map { |file| File.join("scripts", file) }.select { |rel| File.file?(path(rel)) }
                .map { |rel| [rel, File.read(path(rel))] }
      end

      # A chi.on(..., on_error: :fail_closed) guard denies the call it raises
      # on; only the manifest's plugin: required: true makes its failing to
      # load deny every call (chi knows it before the plugin registers).
      FAIL_CLOSED = /on_error:\s*(?::fail_closed\b|["']fail_closed["'])/

      def check_fail_closed(manifest)
        return if manifest.plugin.nil? || manifest.plugin[:required]

        file, source = plugin_sources(manifest).find { |_, text| text.match?(FAIL_CLOSED) }
        return unless source

        index = source =~ FAIL_CLOSED

        add(:warn, :"fail-closed", file, "a fail-closed chi.on hook, but the manifest's plugin: has no required: true: " \
                                         "if the plugin fails to load, tool calls still run",
            line: source[0, index].count("\n") + 1, fix: "add required: true under plugin: in manifest.yml")
      end

      def check_boundary(manifest)
        require_relative "../testing/boundary"
        known = shipped? ? Testing::Boundary::EXCEPTIONS.fetch(manifest.name, {}) : {}
        Testing::Boundary.scan(@dir).reject { |f| known.key?(f.reference) }.each do |finding|
          if @installed
            # `chi update` asks one question of a bundle it didn't write: what
            # does this chi break of it. A name that still resolves is not a
            # warning, so the table stays clear of rows that repeat while
            # nothing is wrong.
            next unless Testing::Boundary.gone?(finding.reference)

            add(:warn, :boundary, finding.file, "#{finding.reference} is gone from this chi, so this bundle may fail",
                fix: "use chi.* / ctx, or the names docs/plugins.md lists as stable")
          else
            add(:warn, :boundary, finding.file, "#{finding.reference} is internal to chi and may break on a chi upgrade",
                fix: "use chi.* / ctx, or the names docs/plugins.md lists as stable")
          end
        end
      end

      # ── tests ─────────────────────────────────────────────────────────

      def check_tests
        tests = Dir.glob(path("test/**/*_test.rb")).sort.map { |f| f.delete_prefix("#{@dir}/") }
        if tests.any?
          add(:info, :tests, "test/", "#{tests.size} file#{"s" unless tests.size == 1}: run chi bundle test " \
                                      "(Minitest on #{RbConfig.ruby}, -I #{LIB_DIR})")
        elsif File.directory?(path("spec"))
          add(:info, :tests, "spec/", "chi bundle test (runs rspec with the kit)")
        else
          add(:info, :tests, display(@dir), "no tests", fix: "chi bundle new NAME writes one to copy")
        end
      end
    end
  end
end
