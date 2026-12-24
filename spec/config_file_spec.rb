# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/config"
require "samagotchi/model_profile"
require "samagotchi/client"

RSpec.describe Samagotchi::ConfigFile do
  around do |example|
    original_env = {
      "XDG_CONFIG_HOME" => ENV["XDG_CONFIG_HOME"],
      "SAMAGOTCHI_DEFAULT_MODEL" => ENV["SAMAGOTCHI_DEFAULT_MODEL"],
      "SAMAGOTCHI_SERVER_HOST" => ENV["SAMAGOTCHI_SERVER_HOST"],
      "SAMAGOTCHI_SERVER_PORT" => ENV["SAMAGOTCHI_SERVER_PORT"]
    }

    begin
      ENV.delete("XDG_CONFIG_HOME")
      ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
      ENV.delete("SAMAGOTCHI_SERVER_HOST")
      ENV.delete("SAMAGOTCHI_SERVER_PORT")
      example.run
    ensure
      original_env.each do |key, value|
        if value.nil?
          ENV.delete(key)
        else
          ENV[key] = value
        end
      end
    end
  end

  describe ".global_path" do
    it "uses XDG_CONFIG_HOME when set" do
      ENV["XDG_CONFIG_HOME"] = "/tmp/xdg-home"

      expect(described_class.global_path).to eq("/tmp/xdg-home/samagotchi/config.yml")
    end

    describe Samagotchi::Config do
      it "defaults web Markdown rendering to disabled" do
        expect(described_class.snapshot(file_data: {}, env: {}, cli_overrides: {}).fetch("web.markdown")).to be(false)
      end

      it "has no web view setting: web.view in config.yml is an unknown key (the setting was removed)" do
        expect(described_class.find_by_key("web.view")).to be_nil
        expect(described_class.find_by_key("web.turn_view")).to be_nil
        expect(described_class.snapshot(file_data: {}, env: {}, cli_overrides: {})).not_to have_key("web.view")
      end

      it "reads an unquoted on/off as the word for an enum that has it; a bool for one without still warns" do
        # YAML 1.1 turns an unquoted on/off/yes/no into true/false, so the enum
        # branch sees a boolean before it ever sees the word.
        entry = described_class.find_by_key("guardrails.system_one.mode")
        expect(described_class.coerce!(entry, true)).to eq("on")
        expect(described_class.coerce!(entry, false)).to eq("off")
        expect(described_class.resolve("guardrails.system_one.mode",
                                       file_data: { "guardrails" => { "system_one" => { "mode" => true } } }, env: {})).to eq("on")
        expect(described_class.resolve("session.delegate_reports",
                                       file_data: { "session" => { "delegate_reports" => false } }, env: {})).to eq("off")
        expect(described_class.resolve("session.task_wakes",
                                       file_data: { "session" => { "task_wakes" => false } }, env: {})).to eq("off")
        # The same, read through Psych: `mode: on` is the boolean true there.
        expect(described_class.resolve("guardrails.system_one.mode",
                                       file_data: YAML.load("guardrails:\n  system_one:\n    mode: on\n"), env: {})).to eq("on")

        # An enum whose values are not on/off keeps refusing a boolean.
        expect do
          expect(described_class.resolve("session.task_wakes",
                                         file_data: { "session" => { "task_wakes" => true } }, env: {})).to eq("wake")
        end.to output(/invalid value for session.task_wakes: true \(allowed: wake, queue, off\) — using default/).to_stderr
        expect do
          described_class.coerce!(described_class.find_by_key("log.level"), false)
        end.to raise_error(Samagotchi::SessionConfig::Error, /log.level takes debug, info, warn or error, not "false"/)
        expect do
          expect(described_class.resolve("log.level", file_data: { "log" => { "level" => true } }, env: {})).to eq("info")
        end.to output(/invalid value for log.level: true \(allowed: debug, info, warn, error\) — using default/).to_stderr
      end

      it "defaults the web working set to on; off from the file, env or cli (--[no-]web-working-set)" do
        key = "web.working_set"
        expect(described_class.snapshot(file_data: {}, env: {}, cli_overrides: {}).fetch(key)).to be(true)
        expect(described_class.resolve(key, file_data: { "web" => { "working_set" => false } }, env: {})).to be(false)
        expect(described_class.resolve(key, file_data: {}, env: { "SAMAGOTCHI_WEB_WORKING_SET" => "false" })).to be(false)
        expect(described_class.resolve(key, file_data: {}, env: {}, cli_overrides: { key => false })).to be(false)
        entry = described_class.find_by_key(key)
        expect(entry.cli_flag).to eq("--web-working-set")
        expect(entry.lifecycle).to eq(:web_start)
      end

      it "keeps every stage unfolded by default; folded from the file, env or cli (--[no-]web-stage-collapsed)" do
        key = "web.stage_collapsed"
        expect(described_class.snapshot(file_data: {}, env: {}, cli_overrides: {}).fetch(key)).to be(false)
        expect(described_class.resolve(key, file_data: { "web" => { "stage_collapsed" => true } }, env: {})).to be(true)
        expect(described_class.resolve(key, file_data: {}, env: { "SAMAGOTCHI_WEB_STAGE_COLLAPSED" => "true" })).to be(true)
        expect(described_class.resolve(key, file_data: {}, env: {}, cli_overrides: { key => true })).to be(true)
        entry = described_class.find_by_key(key)
        expect(entry.cli_flag).to eq("--web-stage-collapsed")
        expect(entry.lifecycle).to eq(:web_start)
      end

      it "keeps the reload check off by default; on from the file, env or cli (--[no-]web-reload-check)" do
        key = "web.reload_check"
        expect(described_class.snapshot(file_data: {}, env: {}, cli_overrides: {}).fetch(key)).to be(false)
        expect(described_class.resolve(key, file_data: { "web" => { "reload_check" => true } }, env: {})).to be(true)
        expect(described_class.resolve(key, file_data: {}, env: { "SAMAGOTCHI_WEB_RELOAD_CHECK" => "true" })).to be(true)
        expect(described_class.resolve(key, file_data: {}, env: {}, cli_overrides: { key => true })).to be(true)
        entry = described_class.find_by_key(key)
        expect(entry.cli_flag).to eq("--web-reload-check")
        expect(entry.lifecycle).to eq(:web_start)
      end

      it "defaults the annotate presets to two, set from the file, env or cli; \"\" is none but not from env" do
        key = "web.annotate_presets"
        expect(described_class.snapshot(file_data: {}, env: {}, cli_overrides: {}).fetch(key)).to eq("Agreed|Could you please elaborate?")
        expect(described_class.resolve(key, file_data: { "web" => { "annotate_presets" => "Yes|No" } }, env: {})).to eq("Yes|No")
        expect(described_class.resolve(key, file_data: { "web" => { "annotate_presets" => %w[Yes Why?] } }, env: {})).to eq("Yes|Why?")
        expect(described_class.resolve(key, file_data: {}, env: { "SAMAGOTCHI_WEB_ANNOTATE_PRESETS" => "Ok" })).to eq("Ok")
        expect(described_class.resolve(key, file_data: {}, env: {}, cli_overrides: { key => "A|B" })).to eq("A|B")
        expect(described_class.find_by_key(key).cli_flag).to eq("--web-annotate-presets")
        expect(described_class.resolve(key, file_data: {}, env: {}, cli_overrides: { key => "" })).to eq("")
        expect(described_class.resolve(key, file_data: { "web" => { "annotate_presets" => "" } }, env: {})).to eq("")
        expect(described_class.resolve(key, file_data: {}, env: { "SAMAGOTCHI_WEB_ANNOTATE_PRESETS" => "" })).to eq("Agreed|Could you please elaborate?")
      end

      it "defaults a worker's idle exit to 30 minutes, overridable in fractions" do
        expect(described_class.resolve("session.idle_exit_minutes", file_data: {}, env: {})).to eq(30.0)
        expect(described_class.resolve("session.idle_exit_minutes", file_data: {},
                                       env: { "SAMAGOTCHI_SESSION_IDLE_EXIT_MINUTES" => "0.2" })).to eq(0.2)
      end

      it "caps a session's running delegates at 4, from the file or the env, with no CLI flag" do
        expect(described_class.resolve("session.max_children", file_data: {}, env: {})).to eq(4)
        expect(described_class.resolve("session.max_children", file_data: {}, env: { "SAMAGOTCHI_SESSION_MAX_CHILDREN" => "1" })).to eq(1)
        expect(described_class.resolve("session.max_children", file_data: { "session" => { "max_children" => 2 } }, env: {})).to eq(2)
        expect(described_class.cli_entries.map(&:key)).not_to include("session.max_children")
      end

      it "has no session.shared any more (chi always runs attached)" do
        expect(described_class.find_by_key("session.shared")).to be_nil
      end
    end

    it "falls back to ~/.config" do
      expect(described_class.global_path(env: {})).to eq(File.expand_path("~/.config/samagotchi/config.yml"))
    end
  end

  describe ".watch_restart_settings!" do
    it "watches only chi web's start-time config and ignores changes back to startup values" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        path = File.join(dir, "samagotchi", "config.yml")
        FileUtils.mkdir_p(File.dirname(path))
        env = { "XDG_CONFIG_HOME" => dir }
        File.write(path, "web:\n  port: 4567\nserver:\n  port: 8080\nstatus:\n  line: on\n")
        notices = []
        stop_watching = described_class.watch_restart_settings!(process: :web, env: env) do |message|
          notices << message
        end
        expect(notices).to eq([])

        File.write(path, "web:\n  port: 4568\nserver:\n  port: 8081\nstatus:\n  line: off\n")
        File.utime(Time.now + 5, Time.now + 5, path)
        described_class.clear_yaml_cache!(path)
        described_class.read_yaml(env: env)
        expect(notices).to eq(["web.port changed — applies after restarting chi web"])

        File.write(path, "web:\n  port: 4567\nserver:\n  port: 8081\nstatus:\n  line: off\n")
        File.utime(Time.now + 10, Time.now + 10, path)
        described_class.read_yaml(env: env)
        expect(notices).to eq(["web.port changed — applies after restarting chi web"])
      ensure
        stop_watching&.call
        described_class.clear_yaml_cache!(path)
      end
    end

    it "tells once per new value, not again when the file changes another key" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        path = File.join(dir, "samagotchi", "config.yml")
        FileUtils.mkdir_p(File.dirname(path))
        env = { "XDG_CONFIG_HOME" => dir }
        write = lambda do |text, at|
          File.write(path, text)
          File.utime(Time.now + at, Time.now + at, path)
          described_class.read_yaml(env: env)
        end
        File.write(path, "server:\n  port: 8080\nstatus:\n  line: on\n")
        notices = []
        stop_watching = described_class.watch_restart_settings!(process: :worker, env: env) { |message| notices << message }

        write.call("server:\n  port: 8081\nstatus:\n  line: on\n", 5)
        write.call("server:\n  port: 8081\nstatus:\n  line: off\n", 10)
        expect(notices).to eq(["server.port changed — applies after a worker restart"])

        write.call("server:\n  port: 8082\nstatus:\n  line: off\n", 15)
        expect(notices.size).to eq(2)
      ensure
        stop_watching&.call
        described_class.clear_yaml_cache!(path)
      end
    end

    it "tells nothing while config.yml doesn't parse, warns once, and compares again once it does" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        path = File.join(dir, "samagotchi", "config.yml")
        FileUtils.mkdir_p(File.dirname(path))
        env = { "XDG_CONFIG_HOME" => dir }
        write = lambda do |text, at|
          File.write(path, text)
          File.utime(Time.now + at, Time.now + at, path)
          described_class.read_yaml(env: env)
        end
        File.write(path, "server:\n  port: 8081\nworker:\n  idle_exit_minutes: 7\n")
        notices = []
        warnings = []
        allow(Samagotchi::Log).to receive(:warn) { |_tag, _event, echo:| warnings << echo }
        stop_watching = described_class.watch_restart_settings!(process: :worker, env: env) { |message| notices << message }

        write.call("server:\n  port: 8081\n  host: [oops\n", 5)
        write.call("server:\n  port: 8081\n  host: [oops\n\n", 10)
        expect(notices).to eq([])
        expect(warnings.size).to eq(1)
        expect(warnings.first).to start_with("config: #{path} doesn't parse (Psych::SyntaxError")

        write.call("- a list\n", 15)
        expect(notices).to eq([])
        expect(warnings.last).to include("its top level isn't a mapping")

        write.call("server:\n  port: 8082\nworker:\n  idle_exit_minutes: 7\n", 20)
        expect(notices).to eq(["server.port changed — applies after a worker restart"])
      ensure
        stop_watching&.call
        described_class.clear_yaml_cache!(path)
      end
    end

    it "warns about a config.yml that doesn't parse only to a process that watches it" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        path = File.join(dir, "samagotchi", "config.yml")
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "server: [oops\n")
        allow(described_class).to receive(:warn_once)

        expect(described_class.read_yaml(env: { "XDG_CONFIG_HOME" => dir })).to be_nil
        expect(described_class).not_to have_received(:warn_once)
      ensure
        described_class.clear_yaml_cache!(path)
      end
    end
  end

  describe ".load!" do
    after { Samagotchi::Config.reload!(cli_overrides: {}) }

    it "loads nested scalar values without copying them into ENV; the env still wins" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        config_dir = File.join(dir, "samagotchi")
        Dir.mkdir(config_dir)
        File.write(File.join(config_dir, "config.yml"), <<~YAML)
          default:
            model: Qwen3-14B-Instruct
          server:
            host: 192.0.2.10
            port: 8081
        YAML

        ENV["XDG_CONFIG_HOME"] = dir
        ENV["SAMAGOTCHI_SERVER_PORT"] = "9090"

        expect(described_class.load!).to be(true)
        expect(Samagotchi::ModelProfile.from_model_name(Samagotchi::ModelProfile.required_model_name).name).to eq("qwen36")
        expect(ENV.fetch("SAMAGOTCHI_DEFAULT_MODEL", nil)).to be_nil
        expect(ENV.fetch("SAMAGOTCHI_SERVER_HOST", nil)).to be_nil
        expect(Samagotchi::Config.get_with_origin("default.model")).to eq(["Qwen3-14B-Instruct", :file])
        expect(Samagotchi::Config.get_with_origin("server.port")).to eq([9090, :env])

        client = Samagotchi::Client.new
        expect(client.instance_variable_get(:@host)).to eq("192.0.2.10")
        expect(client.instance_variable_get(:@port)).to eq(9090)
      end
    end

    it "sees an edit made to config.yml after the load, with origin :file" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        FileUtils.mkdir_p(File.join(dir, "samagotchi"))
        path = File.join(dir, "samagotchi", "config.yml")
        File.write(path, "recap:\n  sentences: \"2-3\"\nsession:\n  idle_exit_minutes: 5\n")
        ENV["XDG_CONFIG_HOME"] = dir
        described_class.load!
        expect(Samagotchi::Config.get_with_origin("recap.sentences")).to eq(["2-3", :file])

        File.write(path, "recap:\n  sentences: \"4-6\"\nsession:\n  idle_exit_minutes: 7\n")
        File.utime(Time.now + 5, Time.now + 5, path) # a new mtime even on a coarse clock

        expect(Samagotchi::Config.get_with_origin("recap.sentences")).to eq(["4-6", :file])
        expect(Samagotchi::Config.get_with_origin("session.idle_exit_minutes")).to eq([7.0, :file])
        expect(ENV.fetch("SAMAGOTCHI_RECAP_SENTENCES", nil)).to be_nil
      end
    end

    it "returns false when the config file does not exist" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir

        expect(described_class.load!).to be(false)
      end
    end

    it "skips non-scalar values (e.g., nested sections) instead of raising" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        config_dir = File.join(dir, "samagotchi")
        Dir.mkdir(config_dir)
        File.write(File.join(config_dir, "config.yml"), <<~YAML)
          default:
            model: Qwen3-14B-Instruct
          hooks:
            hooks_dir: ~/.config/samagotchi/hooks/
            before_turn:
              - path: audit.rb
        YAML

        ENV["XDG_CONFIG_HOME"] = dir

        expect(described_class.load!).to be(true)
        expect(Samagotchi::Config.get("default.model")).to eq("Qwen3-14B-Instruct")
        expect(ENV.fetch("hooks", nil)).to be_nil
      end
    end

    it "ignores a flat env-named key, warning with the nested key to use" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        FileUtils.mkdir_p(File.join(dir, "samagotchi"))
        File.write(File.join(dir, "samagotchi", "config.yml"), "SAMAGOTCHI_DEFAULT_MODEL: flat-a\n")
        ENV["XDG_CONFIG_HOME"] = dir

        expect { described_class.load! }.to output(
          "Warning: config: unknown key 'SAMAGOTCHI_DEFAULT_MODEL' (did you mean 'default.model'?)\n"
        ).to_stderr
        expect(Samagotchi::Config.get("default.model")).to be_nil
      end
    end

    it "takes section-less keys at the top level without a warning" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        FileUtils.mkdir_p(File.join(dir, "samagotchi"))
        File.write(File.join(dir, "samagotchi", "config.yml"), <<~YAML)
          max_tool_output_chars: 5000
          skip_agents_md: true
        YAML
        ENV["XDG_CONFIG_HOME"] = dir

        expect { described_class.load! }.not_to output.to_stderr
        expect(Samagotchi::Config.get("max_tool_output_chars")).to eq(5000)
        expect(Samagotchi::Config.get("skip_agents_md")).to be(true)
      end
    end

    it "warns once per unknown key when it loads the file" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        FileUtils.mkdir_p(File.join(dir, "samagotchi"))
        File.write(File.join(dir, "samagotchi", "config.yml"), "default: {modle: m}\nbogus: 1\n")
        ENV["XDG_CONFIG_HOME"] = dir

        expect { described_class.load! }.to output(
          "Warning: config: unknown key 'default.modle' (did you mean 'default.model'?)\n" \
          "Warning: config: unknown key 'bogus'\n"
        ).to_stderr
      end
    end

    it "warns about a web.view (a removed setting), and reads the rest of the file" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        FileUtils.mkdir_p(File.join(dir, "samagotchi"))
        File.write(File.join(dir, "samagotchi", "config.yml"), "web: {view: turn, port: 4321}\n")
        ENV["XDG_CONFIG_HOME"] = dir

        expect { described_class.load! }.to output("Warning: config: unknown key 'web.view'\n").to_stderr
        expect(Samagotchi::Config.get("web.port")).to eq(4321)
      end
    end

    it "keeps a trailing space in default.input" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        config_dir = File.join(dir, "samagotchi")
        Dir.mkdir(config_dir)
        File.write(File.join(config_dir, "config.yml"), <<~YAML)
          default:
            input: "Please "
        YAML

        ENV["XDG_CONFIG_HOME"] = dir

        expect(described_class.load!).to be(true)
        expect(Samagotchi::Config.get("default.input")).to eq("Please ")
      end
    end
  end

  describe ".read_yaml" do
    around do |example|
      ENV.delete("XDG_CONFIG_HOME")
      example.run
    ensure
      ENV.delete("XDG_CONFIG_HOME")
    end

    it "returns nil for a missing file" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        expect(described_class.read_yaml).to be_nil
      end
    end

    it "memoises per (path, mtime, size) and refreshes on change" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        config_dir = File.join(dir, "samagotchi")
        Dir.mkdir(config_dir)
        path = File.join(config_dir, "config.yml")
        File.write(path, "default:\n  model: alpha\n")
        ENV["XDG_CONFIG_HOME"] = dir

        first = described_class.read_yaml
        second = described_class.read_yaml
        expect(second).to equal(first) # same parsed object — cache hit
        expect(first).to eq("default" => { "model" => "alpha" })

        File.write(path, "default:\n  model: beta\n")
        expect(described_class.read_yaml).to eq("default" => { "model" => "beta" })
      end
    end

    it "goes on with the last good settings while the file doesn't parse, and #problem says why" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        path = File.join(dir, "config.yml")
        read = -> { [described_class.read_yaml(path: path), described_class.problem(path: path)] }
        File.write(path, "default:\n  model: alpha\n")
        good = { "default" => { "model" => "alpha" } }
        expect(read.call).to eq([good, nil])

        { "default:\n  model: alpha\n thinking: x\n" => "doesn't parse near line 3 (did not find expected key)",
          "- a list\n" => "doesn't parse (its top level isn't a mapping of settings)",
          "day: 2026-01-31\n" => "doesn't parse (a date without quotes, like 2026-01-31; put it in quotes)" }.each do |text, why|
          File.write(path, text)
          data, problem = read.call
          expect(data).to eq(good)
          expect(problem).to have_attributes(text: why, kept: true)
        end

        expect(described_class.broken_line(path: path))
          .to eq("#{path} #{read.call.last.text}, so only its last good settings are used. Fix it in an editor")
        described_class.clear_yaml_cache!(path)
        expect(described_class.broken_line(path: path))
          .to eq("#{path} #{read.call.last.text}, so none of its settings are loaded. Fix it in an editor")
        File.write(path, "default:\n  model: alpha\n")
        expect(read.call).to eq([good, nil])
        expect(described_class.broken_line(path: path)).to be_nil

        File.write(path, "")
        expect(read.call).to eq([nil, nil])
        File.write(path, "default: [\n")
        expect(read.call.first).to eq(good)
        File.delete(path)
        expect(read.call).to eq([nil, nil])
        File.write(path, "default: {model: beta}\n")
        expect(read.call).to eq([{ "default" => { "model" => "beta" } }, nil])
      ensure
        described_class.clear_yaml_cache!(path)
      end
    end
  end

  describe ".appended_prompt_files" do
    def appended(body)
      Dir.mktmpdir("samagotchi-config") do |dir|
        path = File.join(dir, "config.yml")
        File.write(path, body)
        described_class.appended_prompt_files(path: path)
      end
    end

    it "is the append_system_prompt: list with ~ expanded and relative entries kept as written" do
      expect(appended("append_system_prompt:\n  - CLAUDE.md\n  - ~/notes/a.md\n  - /etc/b.md\n  - ''\n"))
        .to eq(["CLAUDE.md", File.join(Dir.home, "notes", "a.md"), "/etc/b.md"])
    end

    it "skips only an entry whose ~user can't be expanded, keeping the others" do
      expect(appended("append_system_prompt:\n  - ~nosuchuser_zz/x.md\n  - CLAUDE.md\n")).to eq(["CLAUDE.md"])
    end

    it "takes a single string, and is [] without the key or with a malformed one" do
      expect(appended("append_system_prompt: CLAUDE.md\n")).to eq(["CLAUDE.md"])
      expect(appended("default:\n  model: m\n")).to eq([])
      expect(appended("append_system_prompt: {a: 1}\n")).to eq([])
    end
  end

  describe ".preloaded_memories" do
    around do |example|
      ENV.delete("XDG_CONFIG_HOME")
      example.run
    ensure
      ENV.delete("XDG_CONFIG_HOME")
    end

    def write_memories_yaml(dir, body)
      config_dir = File.join(dir, "samagotchi")
      Dir.mkdir(config_dir)
      File.write(File.join(config_dir, "config.yml"), body)
      ENV["XDG_CONFIG_HOME"] = dir
    end

    it "returns [] when the file is missing" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        expect(described_class.preloaded_memories).to eq([])
      end
    end

    it "returns [] when the section is absent" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_memories_yaml(dir, "default:\n  model: Gemma-4B-it\n")
        expect(described_class.preloaded_memories).to eq([])
      end
    end

    it "returns [] when the section is false" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_memories_yaml(dir, "memories: false\n")
        expect(described_class.preloaded_memories).to eq([])
      end
    end

    it "parses a YAML list of strings, preserving order" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_memories_yaml(dir, <<~YAML)
          memories:
            - identity
            - system/user_preferences
        YAML
        expect(described_class.preloaded_memories).to eq(%w[identity system/user_preferences])
      end
    end

    it "accepts a single comma-separated string and splits commas inside list items" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_memories_yaml(dir, <<~YAML)
          memories:
            - "alpha, beta"
            - gamma
        YAML
        expect(described_class.preloaded_memories).to eq(%w[alpha beta gamma])
      end
    end

    it "accepts a bare scalar string (single entry)" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_memories_yaml(dir, "memories: solo\n")
        expect(described_class.preloaded_memories).to eq(["solo"])
      end
    end

    it "strips whitespace and drops empty items" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_memories_yaml(dir, <<~YAML)
          memories:
            - "  padded  "
            - ""
            - "a,,b"
        YAML
        expect(described_class.preloaded_memories).to eq(%w[padded a b])
      end
    end
  end

  describe "recap.sentences" do
    def resolve(**opts) = Samagotchi::Config.resolve("recap.sentences", env: {}, **opts)

    it "is unset by default and read from env, file and cli, cli first" do
      expect(resolve).to be_nil
      expect(resolve(env: { "SAMAGOTCHI_RECAP_SENTENCES" => "2-3" })).to eq("2-3")
      expect(resolve(file_data: { "recap" => { "sentences" => 3 } })).to eq("3")
      expect(resolve(env: { "SAMAGOTCHI_RECAP_SENTENCES" => "2-3" }, cli_overrides: { "recap.sentences" => "5-7" })).to eq("5-7")
      expect(Samagotchi::Config.find_by_key("recap.sentences").cli_flag).to eq("--recap-sentences")
    end
  end

  describe ".recap_config" do
    around do |example|
      recap_env_keys = %w[
        XDG_CONFIG_HOME SAMAGOTCHI_RECAP_ENABLED SAMAGOTCHI_RECAP_BASE_URL
        SAMAGOTCHI_RECAP_MODEL SAMAGOTCHI_RECAP_HOST_REF SAMAGOTCHI_RECAP_INACTIVITY
        SAMAGOTCHI_RECAP_TIMEOUT SAMAGOTCHI_RECAP_MIN_USER_TURNS SAMAGOTCHI_RECAP_SENTENCES
      ]
      original = recap_env_keys.each_with_object({}) { |k, h| h[k] = ENV[k] }
      recap_env_keys.each { |k| ENV.delete(k) }
      example.run
    ensure
      recap_env_keys.each do |k|
        value = original[k]
        value.nil? ? ENV.delete(k) : ENV[k] = value
      end
    end

    def write_recap_yaml(dir, body)
      config_dir = File.join(dir, "samagotchi")
      Dir.mkdir(config_dir)
      File.write(File.join(config_dir, "config.yml"), body)
      ENV["XDG_CONFIG_HOME"] = dir
    end

    it "returns false for a scalar `recap: false`" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_recap_yaml(dir, "recap: false\n")
        expect(described_class.recap_config).to be(false)
      end
    end

    it "returns false for `recap: {enabled: false}` even with env values" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_recap_yaml(dir, "recap:\n  enabled: false\n")
        ENV["SAMAGOTCHI_RECAP_BASE_URL"] = "http://x:1/v1"
        ENV["SAMAGOTCHI_RECAP_MODEL"] = "m"
        expect(described_class.recap_config).to be(false)
      end
    end

    it "returns nil when nothing recap-related is configured" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        expect(described_class.recap_config).to be_nil
      end
    end

    it "resolves env-only values through the registry" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        ENV["SAMAGOTCHI_RECAP_BASE_URL"] = "http://x:1/v1"
        ENV["SAMAGOTCHI_RECAP_MODEL"] = "m"
        rc = described_class.recap_config
        expect(rc).to be_a(Hash)
        expect(rc[:base_url]).to eq("http://x:1/v1")
        expect(rc[:model]).to eq("m")
      end
    end

    it "maps legacy `recap: {host:}` to host_ref from the file" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_recap_yaml(dir, "recap:\n  host: small-box\n  model: small\n")
        rc = described_class.recap_config
        expect(rc[:host_ref]).to eq("small-box")
        expect(rc[:model]).to eq("small")
      end
    end

    it "passes recap.sentences from the file along" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_recap_yaml(dir, "recap:\n  model: m\n  base_url: http://x:1/v1\n  sentences: 2-3\n")
        expect(described_class.recap_config[:sentences]).to eq("2-3")
      end
    end

    it "prefers env over file for the same key" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        write_recap_yaml(dir, "recap:\n  model: file-model\n")
        ENV["SAMAGOTCHI_RECAP_MODEL"] = "env-model"
        expect(described_class.recap_config[:model]).to eq("env-model")
      end
    end
  end
end
