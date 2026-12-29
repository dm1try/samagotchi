# frozen_string_literal: true

require "rbconfig"
require_relative "config"
require_relative "host_address"
require_relative "host_registry"
require_relative "host_keys"
require_relative "chi_home"
require_relative "gem_update"
require_relative "helper_launch"
require_relative "installed_gem"
require_relative "bootstrap/probe"
require_relative "bootstrap/config_writer"
require_relative "bootstrap/bundles"
require_relative "cli/command"
require_relative "cli/flags"
require_relative "redacted_inspect"

module Samagotchi
  # `chi bootstrap [TARGET]`: the first setup. It names a model server, works
  # out what it is (llama.cpp, another OpenAI-compatible server or
  # Anthropic's Messages API, Bootstrap::Probe), picks the model, sends one
  # test request and writes config.yml: a fresh file, or a hosts: entry
  # added to an existing one. Then it installs the
  # system bundle and the core profile, and on a terminal asks about dev
  # and Markdown in chi web (installing commonmarker when it is missing).
  # Prompts only on a terminal; a script gets the list and exit 2 instead.
  class BootstrapCommand
    include CLI::Command
    include RedactedInspect

    USAGE = <<~TEXT
      Usage: chi bootstrap [TARGET] [--name NAME] [--model ID] [--key-env VAR] [--api API] [--dialect NAME]
                           [--no-test] [--dry-run]
        Finds the model server at TARGET and writes config.yml for it.
          chi bootstrap 192.168.1.29:8081          llama.cpp on the LAN
          chi bootstrap localhost:11434            Ollama
          chi bootstrap https://openrouter.ai/api/v1 --key-env OPENROUTER_API_KEY
          chi bootstrap https://api.anthropic.com --key-env ANTHROPIC_API_KEY
          chi bootstrap https://api.fireworks.ai/inference/v1 --key-env FIREWORKS_API_KEY --api anthropic
          chi bootstrap                            look on this machine's usual ports
        TARGET        host[:port] (port 8080 when none), or a URL; a URL's
                      path is the OpenAI API base
        --name NAME   the hosts entry's name (default: local, lan, or the
                      domain's name)
        --model ID    the model, when the server has several
        --key-env VAR the environment variable holding the API key (the
                      key itself is never written)
        --api API     openai or anthropic (Anthropic's Messages API) instead
                      of detecting it; detection takes anthropic only when
                      the OpenAI model list is refused
        --dialect NAME the Messages API's dialect: standard or fireworks
                      (implies --api anthropic; default: fireworks when the
                      host or the model ids say so)
        --no-test     skip the test request
        --dry-run     show what would be written; write nothing
        With no config.yml it writes one; an existing one gets a hosts:
        entry added (after a backup), and its other lines stay as they are.
        Then it installs the system bundle and the core bundles (loop-guard,
        guardrails, slow-commands, agents-md, cost-cap, work-cap), and on a terminal
        offers the dev bundles and Markdown in chi web.
    TEXT

    FLAGS = CLI::Flags.new(help: CLI::Command::HELP_WORDS) do |f|
      f.value "--name"
      f.value "--model"
      f.value "--key-env"
      f.value "--api"
      f.value "--dialect"
      f.switch "--no-test"
      f.switch "--dry-run"
    end

    APIS = %i[openai anthropic].freeze
    PICK_SHOWN = 20
    # A test request slower than this says it is waiting (a model loading).
    LOADING_AFTER = 3
    # The profile bootstrap installs, and the one it offers on a terminal.
    CORE = "core"
    DEV = "dev"
    # The config outcomes after which the bundles are installed.
    INSTALLS_BUNDLES = %i[new appended exists snippet].freeze
    # The optional gem chi web renders Markdown with (web.markdown).
    MARKDOWN_GEM = "commonmarker"
    MARKDOWN_HINT = "answers stay plain text — gem install #{MARKDOWN_GEM}, then chi web --web-markdown".freeze
    # RubyGems' words (Gem::Ext::Builder.build_error) when a gem had no
    # ready-made build for this Ruby and compiling it failed.
    NATIVE_BUILD_FAILED = "Failed to build gem native extension"

    # @param argv [Array<String>] the arguments after "bootstrap"
    # @param probe [Bootstrap::Probe, nil] (specs)
    # @param bundles [Bootstrap::Bundles, nil] (specs: the bundles go where
    #   the process ENV points, not +env+)
    # @param gem_runner [#run] runs `gem install commonmarker` (GemUpdate::Runner)
    # @param gem_present [#call, nil] → whether commonmarker is installed
    # @param home [#current, #record_first!] the chi home (ChiHome)
    def initialize(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, env: ENV, probe: nil, config_path: nil,
                   platform: RbConfig::CONFIG["host_os"], bundles: nil, gem_runner: GemUpdate::Runner.new, gem_present: nil,
                   gem_spec: InstalledGem.spec, home: ChiHome)
      @argv = argv.dup
      @stdin = stdin
      @stdout = stdout
      @stderr = stderr
      @env = env
      @probe = probe || Bootstrap::Probe.new(env: env)
      @config_path = config_path || ConfigFile.global_path(env: env)
      @platform = platform
      @bundles = bundles || Bootstrap::Bundles.new
      @gem_runner = gem_runner
      @gem_spec = gem_spec
      @home = home
      # Installed (in the chi home's gems when there is one: chi web runs
      # there), without loading its native extension into this process.
      @gem_present = gem_present || lambda {
        home = @home.current(gem_spec: @gem_spec)
        home ? home.gem?(MARKDOWN_GEM) : Gem::Specification.find_all_by_name(MARKDOWN_GEM).any?
      }
    end

    # @return [Integer] 0 written (or already there), 1 failed (a failed
    #   test still writes the config), 2 usage or a choice to make
    def run
      options = parse
      return options if options.is_a?(Integer)

      key_env = options[:key_env]
      if key_env && unset?(key_env)
        fail!("#{key_env} is not set; #{export_hint(key_env, "first")} (the API key; chi only writes its name)")
        return @exit
      end

      @api = options[:api]
      @dialect = options[:dialect]
      result = find(options, key_env) or return @exit
      unlocked = with_key(result, key_env) or return @exit
      result, key_env = unlocked
      describe(result)
      model = pick_model(result, options[:model]) or return @exit
      show_model(result, model, key_env)
      tested = options[:no_test] || test(result, model, key_env)
      written = write(result, model, key_env, options) or return @exit
      written.zero? && tested ? 0 : 1
    end

    private

    def command_name = "chi bootstrap"
    # A usage error's line ends with "(see chi bootstrap --help)".
    def usage_on_error = nil

    # @return [Hash, Integer] the options, or the exit status after the
    #   help or a usage error
    def parse
      parsed = parse_flags(FLAGS, @argv)
      return parsed if parsed.is_a?(Integer)

      options = parsed.options
      target, extra = parsed.args
      return usage_error("one TARGET only (got #{target} and #{extra})") if extra

      options[:target] = target if target
      if options[:key_env] && !options[:key_env].match?(ConfigFile::ENV_NAME_RE)
        return usage_error("--key-env takes the variable's name (e.g. OPENROUTER_API_KEY), not the key")
      end

      parse_api(options)
    end

    # --api as a Symbol, --dialect downcased (implying --api anthropic).
    def parse_api(options)
      if options[:api]
        api = options[:api].strip.downcase.to_sym
        return usage_error("--api must be #{APIS.join(" or ")} (got #{options[:api]})") unless APIS.include?(api)

        options[:api] = api
      end
      return options unless options[:dialect]

      dialect = options[:dialect].strip.downcase
      names = LLM::Dialect::BY_NAME.keys
      return usage_error("--dialect must be #{names.join(" or ")} (got #{options[:dialect]})") unless names.include?(dialect)
      return usage_error("--dialect is for --api anthropic, not --api openai") if options[:api] == :openai

      options.merge(dialect: dialect, api: :anthropic)
    end

    # The server's Probe::Result, or nil with @exit set.
    def find(options, key_env)
      return scan unless options[:target]

      candidates = begin
        Bootstrap::Probe.candidates(options[:target])
      rescue ArgumentError => e
        @exit = usage_error(e.message)
        return nil
      end
      result = @probe.classify_target(candidates, key_env: key_env, api: @api, dialect: @dialect)
      case result.kind
      when :unreachable
        fail!("can't reach #{result.candidate.label} (#{result.reason})")
      when :unknown
        detail = result.status ? "HTTP #{result.status}" : result.reason
        fail!("reached #{result.candidate.label} but it answers #{unknown_asked} (#{detail})")
      else result
      end
    end

    # What an :unknown server didn't answer, by what --api let the probe ask.
    def unknown_asked
      case @api
      when :anthropic then "no Anthropic /v1/models"
      when :openai then "neither llama.cpp /props nor /v1/models"
      else "neither llama.cpp /props, /v1/models nor the Anthropic /v1/models"
      end
    end

    def scan
      found = @probe.scan_local
      ports = Bootstrap::Probe::LOCAL_PORTS.keys.join(", ")
      return fail!("no model server found on localhost (#{ports}); pass one: chi bootstrap HOST[:PORT]") if found.empty?
      return found.first if found.size == 1

      labels = found.map { |r| "#{r.candidate.label} (#{Bootstrap::Probe::LOCAL_PORTS[r.candidate.port]}, #{models_count(r)})" }
      unless tty?
        @stderr.puts("chi bootstrap: model servers on this machine:")
        labels.each { |label| @stderr.puts("  #{label}") }
        @stderr.puts("pick one: chi bootstrap localhost:PORT")
        @exit = 2
        return nil
      end
      picked = pick(labels, "server") or return fail!("nothing picked")
      found[labels.index(picked)]
    end

    def models_count(result)
      n = result.models.size
      n == 1 ? "1 model" : "#{n} models"
    end

    # [result, key_env] once the server lets us in, or nil with @exit set.
    def with_key(result, key_env)
      return [result, key_env] unless result.kind == :needs_key

      host = result.candidate.label
      return fail!("#{host} refused the key in #{key_env} (HTTP #{result.status})") if key_env

      unless tty?
        @stderr.puts("chi bootstrap: #{host} wants an API key (HTTP #{result.status}); " \
                     "pass the variable that holds it: --key-env VAR")
        @exit = 2
        return nil
      end
      @stdout.print("#{host} wants an API key. API key environment variable (e.g. OPENROUTER_API_KEY): ")
      key_env = @stdin.gets.to_s.strip
      return fail!("no variable given") if key_env.empty?
      return fail!("#{key_env} isn't a variable name") unless key_env.match?(ConfigFile::ENV_NAME_RE)
      return fail!("#{key_env} is not set; #{export_hint(key_env, "and run chi bootstrap again")}") if unset?(key_env)

      result = @probe.classify(result.candidate, key_env: key_env, api: @api, dialect: @dialect)
      return fail!("#{host} refused the key in #{key_env} (HTTP #{result.status})") if result.kind == :needs_key
      return fail!("can't reach #{host} (#{result.reason || "HTTP #{result.status}"})") unless result.reached?

      [result, key_env]
    end

    def describe(result)
      if result.native?
        build = result.props["build_info"].to_s
        @stdout.puts("found: llama.cpp at #{result.candidate.root}#{" (build #{build})" unless build.empty?}")
      elsif result.anthropic?
        dialect = " (dialect: #{result.dialect})" if result.dialect
        @stdout.puts("found: an Anthropic Messages API at #{Bootstrap::Probe.api_root(result.candidate)}#{dialect}")
      else
        @stdout.puts("found: an OpenAI-compatible API at #{result.candidate.base}")
        # By the host only: a proxy listing accounts/fireworks/ ids may not serve /v1/messages.
        if @api.nil? && Bootstrap::Probe.fireworks_host?(result.candidate.host)
          @stdout.puts("Fireworks also serves the Anthropic Messages API: --api anthropic")
        end
      end
    end

    def pick_model(result, wanted)
      ids = result.models.map(&:id).reject(&:empty?)
      if wanted
        return wanted if ids.empty?

        match = ids.find { |id| id == wanted } || ids.find { |id| id.casecmp?(wanted) }
        return match if match

        @stderr.puts("chi bootstrap: #{result.candidate.label} has no model #{wanted}; it lists:")
        ids.each { |id| @stderr.puts("  #{id}") }
        @exit = 1
        return nil
      end
      return fail!("#{result.candidate.label} lists no models; pass one: --model ID") if ids.empty?
      return ids.first if ids.size == 1
      return pick(ids, "model") || fail!("nothing picked") if tty?

      @stderr.puts("chi bootstrap: #{result.candidate.label} has #{ids.size} models:")
      ids.each { |id| @stderr.puts("  #{id}") }
      @stderr.puts("pick one: --model ID")
      @exit = 2
      nil
    end

    def show_model(result, model, key_env)
      @stdout.puts("model: #{model}")
      return unless result.native?

      props = @probe.model_props(result.candidate, model, key_env: key_env) || result.props
      n_ctx = props.dig("default_generation_settings", "n_ctx")
      @stdout.puts("context: #{n_ctx} tokens") if n_ctx.is_a?(Integer) && n_ctx.positive?
    end

    def test(result, model, key_env)
      done = Queue.new
      waiting = if loading_hint?(result)
                  # thread-ok: a loading hint, ended and joined before #test returns
                  Thread.new do
                    @stdout.puts("test: waiting for an answer (loading the model?)…") if done.pop(timeout: LOADING_AFTER).nil?
                  end
                end
      seconds = @probe.test_turn(result.candidate, model, key_env: key_env, api: result.anthropic? ? :anthropic : :openai,
                                                          dialect: result.dialect, auth: result.auth,
                                                          tools: result.native?)
      @stdout.puts(format("test: answered in %.1f s", seconds))
      true
    rescue StandardError => e
      @stdout.puts("test: failed: #{e.message}#{tools_hint(result, e) || messages_hint(result, e)}")
      false
    ensure
      done&.push(true)
      waiting&.join
    end

    # A llama.cpp that refused the test's tool: its chat template engine is
    # off ("tools param requires --jinja flag").
    def tools_hint(result, error)
      return unless result.native? && error.is_a?(Bootstrap::Probe::TestFailed) && error.message.match?(/jinja|\btools?\b/i)

      " (chi can't work without tools: start llama-server with --jinja, or update llama.cpp)"
    end

    # A detected OpenAI server whose model list worked but whose
    # /chat/completions is 404: maybe a Messages-only url (a gateway's
    # Anthropic route that also lists the OpenAI way).
    def messages_hint(result, error)
      return "" unless @api.nil? && result.kind == :openai && error.is_a?(Bootstrap::Probe::TestFailed)
      return "" unless error.status == 404 && error.path.to_s.end_with?("/chat/completions")

      " (an Anthropic Messages API? try --api anthropic)"
    end

    # The "loading the model?" hint fits a local server (a llama.cpp loading
    # weights); a remote provider's slow answer is the network, not a load.
    def loading_hint?(result)
      !HostAddress.remote_address?(result.candidate.scheme, result.candidate.host)
    end

    # 0 written, 1 written but not as planned, nil with @exit on a refusal.
    def write(result, model, key_env, options)
      writer = Bootstrap::ConfigWriter.new(path: @config_path, env: @env)
      fields = host_fields(result, key_env)
      ids = result.models.map(&:id)
      base = Bootstrap::ConfigWriter.derived_name(result.candidate.host)
      name, reason = begin
        writer.host_name_with_reason(base, requested: options[:name], model_ids: ids)
      rescue Bootstrap::ConfigWriter::Error => e
        @exit = usage_error(e.message)
        return nil
      end
      outcome = writer.write(name: name, fields: fields, model: model, llama_cpp: result.native?, dry_run: options[:dry_run])
      explain_name(base, name, reason) unless outcome.kind == :exists
      code = report(outcome, model)
      return code unless INSTALLS_BUNDLES.include?(outcome.kind)

      code = [code, install_bundles].max
      next_steps if outcome.kind == :new
      code
    end

    # One line when the name wasn't free as derived: why chi picked another.
    def explain_name(base, name, reason)
      case reason
      when :taken
        @stdout.puts("a host named #{base} already exists; saved as #{name}, use --name to choose")
      when :model_prefix
        @stdout.puts("a model id starts with #{base} (chi would read it as a host); saved as #{name}, use --name to choose")
      end
    end

    # The system bundle, core, and dev when a terminal says yes: one line
    # each. Then Markdown in chi web (#offer_markdown). 1 when a bundle
    # failed; the Markdown step never changes it.
    def install_bundles(dry_run: false)
      record_home unless dry_run
      ok = system_bundle_line(@bundles.sync_system(dry_run: dry_run), dry_run)
      ok = install_profile(CORE, dry_run) && ok
      unless dry_run || !tty? || (members = dev_to_install).empty?
        @stdout.print("Also install #{DEV} (#{members.join(", ")})? [y/N] ")
        ok = install_profile(DEV, false) && ok if @stdin.gets.to_s.strip.downcase.start_with?("y")
      end
      offer_markdown(dry_run)
      ok ? 0 : 1
    end

    # On a terminal, unless config.yml has web.markdown on already: ask, and
    # on yes install commonmarker when it is missing, then write
    # web.markdown: true. A closed stdin is no, whatever the default.
    # Sets @markdown_on for #next_steps.
    def offer_markdown(dry_run)
      @markdown_on = markdown_on?
      return if @markdown_on || !tty?
      return @stdout.puts("web: would ask about Markdown in chi web") if dry_run

      @stdout.print("Render answers as Markdown in chi web? [Y/n] ")
      answer = @stdin.gets
      return if answer.nil?

      answer = answer.strip.downcase
      return unless answer.empty? || answer.start_with?("y")

      @markdown_on = install_markdown_gem && write_markdown
    end

    # Whether @config_path (not the process's Config) has web.markdown on.
    def markdown_on?
      data = ConfigFile.read_yaml(path: @config_path)
      raw = data["web"]["markdown"] if data.is_a?(Hash) && data["web"].is_a?(Hash)
      Config.coerce!(Config.find_by_key("web.markdown"), raw) == true
    rescue SessionConfig::Error
      false
    end

    # The first chi home (ChiHome.record_first!: the helper's Ruby, else
    # this one), one line; nothing when one is recorded already.
    def record_home
      recorded = @home.record_first!(gem_spec: @gem_spec, launch_path: helper_launch_path)
      @stdout.puts("chi home: #{recorded.ruby} (chi home set to change)") if recorded
    end

    def helper_launch_path
      HelperLaunch.new(env: @env).path if @platform.to_s.include?("darwin")
    end

    # true when commonmarker is there or `gem install` (the chi home's gem
    # command, else this Ruby's own) put it there; else one line with gem's
    # own error (GemUpdate.failure), or what to do about a failed build.
    def install_markdown_gem
      return true if @gem_present.call

      @stdout.puts("#{MARKDOWN_GEM}: installing…")
      home = @home.current(gem_spec: @gem_spec)
      argv = [ChiHome.gem_bin(home), "install", MARKDOWN_GEM, "--no-document"]
      env = ChiHome.install_env(home, env: @env)
      output, ok = env.empty? ? @gem_runner.run(argv) : @gem_runner.run(argv, env: env)
      return true if ok

      why = if output.to_s.scrub.include?(NATIVE_BUILD_FAILED)
              native_build_advice(home)
            else
              " (#{GemUpdate.failure(output)}); #{MARKDOWN_HINT}"
            end
      @stdout.puts("#{MARKDOWN_GEM}: install failed#{why}")
      false
    end

    # The Ruby it names is the one gem built for: the chi home's may be
    # another than this process's, and home.json has no version of it.
    def native_build_advice(home)
      here = home.nil? || ChiHome.real(home.ruby) == ChiHome.real(RbConfig.ruby)
      ": it has no ready-made build for #{here ? "Ruby #{RUBY_VERSION}" : "the chi home's Ruby (#{home.ruby})"} yet, and building it " \
        "here failed; answers stay plain text — install Rust (rustup.rs), then gem install #{MARKDOWN_GEM} and " \
        "chi web --web-markdown, or go on without Markdown for now"
    end

    def write_markdown
      ConfigFile.write_setting!("web.markdown", true, path: @config_path)
      @stdout.puts("web: markdown on (config.yml)")
      true
    rescue StandardError => e
      @stdout.puts("web: markdown not written (#{e.message.lines.first.to_s.strip}); #{MARKDOWN_HINT}")
      false
    end

    # One line for the profile; false when it (or a member) failed.
    def install_profile(name, dry_run)
      profile_line(@bundles.install(name, dry_run: dry_run), dry_run)
    rescue StandardError => e
      @stdout.puts("#{name} bundles: failed (#{e.message.lines.first.to_s.strip})")
      false
    end

    def dev_to_install
      @bundles.to_install(DEV)
    rescue StandardError
      []
    end

    def system_bundle_line(result, dry_run)
      version = "v#{result.to || result.from}"
      standing = InstalledBundles::FileStanding.clauses(MemoryBundle::SystemBundle::BUNDLE_NAME, nil, merged: Array(result.merged),
                                                                                                         behind: Array(result.behind), dry_run: dry_run).join("; ")
      text = case result.status
             when :installed then dry_run ? "would install #{version}" : "#{version} installed"
             when :updated then "#{result.from} → #{result.to} #{dry_run ? "would update" : "updated"}#{" (#{standing})" unless standing.empty?}"
             when :restored then "#{version} #{dry_run ? "would restore" : "restored"} missing files"
             when :merged then "#{version} #{standing}"
             when :up_to_date then "#{version} #{standing.empty? ? "up to date" : standing}"
             when :newer_installed then "v#{result.from} left as is (newer than this chi's v#{result.to})"
             when :skipped then "skipped (#{result.error})"
             else "failed (#{result.error})"
             end
      @stdout.puts("system bundle: #{[text, *result.warnings].join("; ")}")
      result.status != :failed
    end

    def profile_line(result, dry_run = false)
      parts = []
      parts << "#{dry_run ? "would install" : "installed"} #{result.installed.join(", ")}" unless result.installed.empty?
      parts << "already installed #{result.already.join(", ")}" unless result.already.empty?
      result.skipped.each { |member, why| parts << "skipped #{member} (#{why})" }
      result.failed.each { |member, why| parts << "#{member} failed (#{why})" }
      parts << "nothing new to install" if parts.empty?
      @stdout.puts("#{result.name} bundles: #{parts.join("; ")}")
      result.kept_own_lines.each { |line| @stdout.puts("  #{line}") }
      !result.failed?
    end

    # The hosts entry: host/port for a plain http server, url for https or a URL with its own path (an
    # Anthropic one without /v1: the API root, as the hand-written claude
    # host has it). Then api, dialect, auth (Bearer only when the dialect's
    # own header isn't), api_key_env. A llama.cpp that counts as remote isn't
    # asked who it is (LLM::LlamaServer), so its control_tokens is written.
    def host_fields(result, key_env)
      candidate = result.candidate
      fields = if candidate.url || candidate.scheme == "https"
                 { "url" => url_field(result) }
               else
                 { "host" => candidate.host, "port" => candidate.port }
               end
      if result.anthropic?
        fields["api"] = "anthropic"
        fields["dialect"] = result.dialect if result.dialect
        fields["auth"] = result.auth.to_s if result.auth && result.auth != LLM::Dialect.for(result.dialect).auth
      else
        fields["api"] = "openai"
        fields["control_tokens"] = "escape" if result.native? && HostAddress.remote_address?(candidate.scheme, candidate.host)
      end
      fields["api_key_env"] = key_env if key_env
      fields
    end

    def url_field(result)
      result.anthropic? ? Bootstrap::Probe.api_root(result.candidate) : result.candidate.base
    end

    def report(outcome, model)
      path = outcome.path
      case outcome.kind
      when :dry_run
        @stdout.puts("dry run: would write #{outcome.where} (#{path}):")
        @stdout.puts(outcome.text.gsub(/^/, "  "))
        @stdout.puts("and print: #{outcome.model_hint}") if outcome.model_hint
        install_bundles(dry_run: true)
      when :new
        @stdout.puts("config: #{path} (new)")
        0
      when :appended
        @stdout.puts("config: #{path} (hosts entry '#{outcome.name}' added; backup #{File.basename(outcome.backup)})")
        @stdout.puts("default.model: #{outcome.default_model}") if outcome.default_model
        @stdout.puts("add under default: in config.yml:\n#{outcome.model_hint}") if outcome.model_hint
        @stdout.puts("use it: chi --model #{outcome.name}:#{model}   (or /model in a session)") unless outcome.default_model
        0
      when :exists
        @stdout.puts("config: #{path} already has this server as '#{outcome.existing}'; nothing written")
        @stdout.puts("use it: chi --model #{outcome.existing}:#{model}   (or /model in a session)")
        0
      when :snippet
        @stdout.puts("config: #{path} uses YAML chi won't edit (flow style or anchors); add this yourself:")
        @stdout.puts(outcome.text.gsub(/^/, "  "))
        @stdout.puts("use it: chi --model #{outcome.name}:#{model}")
        0
      else
        @stderr.puts("chi bootstrap: the edited #{path} didn't read back as expected; " \
                     "it is back as it was (#{File.basename(outcome.backup)}). Add this yourself:")
        @stderr.puts(outcome.text.gsub(/^/, "  "))
        1
      end
    end

    def next_steps
      dev = dev_to_install
      bundles = dev.empty? ? ["chi bundle list", "the installed bundles"] : ["chi bundle install #{DEV}", "more bundles (#{dev.join(", ")})"]
      lines = [["chi", "a session"], ["chi web --open", "the web UI"]]
      lines << ["chi web --web-markdown", "Markdown answers#{" (needs gem install #{MARKDOWN_GEM})" unless @gem_present.call}"] unless @markdown_on
      lines << bundles
      if @platform.to_s.include?("darwin")
        helper = "macOS \"Send to chi\" helper"
        lines << (HelperLaunch.bundle_installed? ? ["chi desktop install", helper] : ["chi bundle install #{HelperLaunch::BUNDLE}", "#{helper}: then chi desktop install"])
      end
      width = [22, *lines.map { |command, _| command.length }].max
      lines.each_with_index do |(command, what), i|
        @stdout.puts("#{i.zero? ? "next:" : "     "}  #{command.ljust(width)} # #{what}")
      end
    end

    # A numbered list (the first PICK_SHOWN; a typed word narrows it).
    def pick(items, noun)
      shown = items
      loop do
        shown.first(PICK_SHOWN).each_with_index { |item, i| @stdout.puts(format("  %2d) %s", i + 1, item)) }
        more = shown.size - PICK_SHOWN
        @stdout.puts("  … #{more} more: type part of a name to narrow the list") if more.positive?
        @stdout.print("#{noun} (number#{" or text" if items.size > PICK_SHOWN}, empty to stop): ")
        answer = @stdin.gets.to_s.strip
        return nil if answer.empty?

        number = Integer(answer, exception: false)
        return shown[number - 1] if number && number.between?(1, [shown.size, PICK_SHOWN].min)

        narrowed = items.select { |item| item.downcase.include?(answer.downcase) }
        if narrowed.empty?
          @stdout.puts("no #{noun} matches '#{answer}'")
        else
          shown = narrowed
          return shown.first if shown.size == 1
        end
      end
    end

    def tty?
      @stdin.respond_to?(:tty?) && @stdin.tty?
    end

    # Neither the variable nor the Keychain (HostKeys) holds the key.
    def unset?(name) = HostKeys.fetch(name, env: @env).nil?

    # "export it first", or on macOS "export it or store it in the Keychain
    # (security …) first".
    def export_hint(name, tail)
      return "export it #{tail}" unless HostKeys.available?

      "export it or store it in the Keychain (#{HostKeys.store_command(name)}) #{tail}"
    end

    def fail!(message)
      @stderr.puts("chi bootstrap: #{message}")
      @exit = 1
      nil
    end
  end
end
