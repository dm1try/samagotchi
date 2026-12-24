# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bootstrap/config_writer"
require "samagotchi/host_registry"

RSpec.describe Samagotchi::Bootstrap::ConfigWriter do
  let(:dir) { Dir.mktmpdir("bootstrap-writer") }
  let(:path) { File.join(dir, "samagotchi", "config.yml") }
  let(:now) { Time.utc(2026, 9, 29, 12, 0, 0) }
  let(:env) { {} }
  let(:writer) { described_class.new(path: path, env: env, now: -> { now }) }
  let(:lan) { { "host" => "192.168.1.29", "port" => 8081 } }

  after { FileUtils.rm_rf(dir) }

  def existing(text)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, text)
  end

  def parsed = YAML.safe_load_file(path)
  def hosts = Samagotchi::HostConfig.all(env: {}, path: path)
  def backups = Dir[File.join(File.dirname(File.realpath(path)), "config.yml.bak-*")].sort

  describe ".derived_name" do
    it "names localhost local, an IP lan and a domain by its second-level label" do
      expect(%w[localhost 127.0.0.1 ::1 192.168.1.29 openrouter.ai api.openai.com gpu-box].map { |h| described_class.derived_name(h) })
        .to eq(%w[local local local lan openrouter openai gpu-box])
    end
  end

  describe "a new file" do
    it "writes a commented config with a host-qualified, quoted default.model" do
      outcome = writer.write(name: "lan", fields: lan, model: "ornith-ai/Ornith-1.5:Q4_K_M")

      expect(outcome.kind).to eq(:new)
      expect(File.read(path)).to eq(<<~YAML)
        # Written by chi bootstrap on 2026-09-29; see docs/configuration.md
        default:
          model: "lan:ornith-ai/Ornith-1.5:Q4_K_M"
        hosts:
          lan:
            host: "192.168.1.29"
            port: 8081
        # More settings: docs/configuration.md#all-settings
      YAML
      expect(parsed.dig("default", "model")).to eq("lan:ornith-ai/Ornith-1.5:Q4_K_M")
      expect(hosts["lan"]).to have_attributes(host: "192.168.1.29", port: 8081, api: nil)
    end

    it "writes nothing on a dry run" do
      outcome = writer.write(name: "lan", fields: lan, model: "m", dry_run: true)

      expect(outcome.kind).to eq(:dry_run)
      expect(outcome.text).to include("hosts:\n  lan:\n")
      expect(File.exist?(path)).to be(false)
    end

    it "loads without config warnings" do
      writer.write(name: "splash", fields: { "url" => "https://x.example/api/v1", "api" => "openai", "api_key_env" => "X_KEY" },
                   model: "m")

      expect(Samagotchi::Config.validate_yaml_sections(parsed)).to be_empty
    end
  end

  describe "an existing file" do
    it "inserts at the end of a 4-space hosts: block, keeping every other byte" do
      original = <<~YAML
        # my settings
        default:
          model: "main:qwen"   # the usual

        hosts:
            # the workstation
            main:
                host: "10.0.0.2"
                port: 8080

        # recap goes to the small box
        recap:
          host: main
      YAML
      existing(original)

      outcome = writer.write(name: "lan", fields: lan, model: "m")

      expect(outcome).to have_attributes(kind: :appended, default_model: nil, model_hint: nil)
      expect(File.read(path)).to eq(original.sub("        port: 8080\n",
                                                 "        port: 8080\n    lan:\n        host: \"192.168.1.29\"\n        port: 8081\n"))
      expect(hosts.keys).to eq(%w[main lan])
      expect(File.read(outcome.backup)).to eq(original)
      expect(outcome.backup).to end_with("config.yml.bak-20260929T120000Z")
    end

    it "keeps an entry's own trailing comments with it and the next section's comments below the insert" do
      original = "hosts:\n  main:\n    host: a\n    # port: 9000\n# --- models ---\n\nmodels: {}\n"
      existing(original)

      writer.write(name: "lan", fields: lan, model: "m")

      expect(File.read(path)).to eq("hosts:\n  main:\n    host: a\n    # port: 9000\n  lan:\n    host: \"192.168.1.29\"\n    " \
                                    "port: 8081\n# --- models ---\n\nmodels: {}\ndefault:\n  model: \"lan:m\"\n")
    end

    it "inserts into an all-commented hosts: block" do
      existing("hosts:\n  # main:\n  #   host: a\n")

      writer.write(name: "lan", fields: lan, model: "m")

      expect(parsed["hosts"]).to eq("lan" => lan)
      expect(parsed.dig("default", "model")).to eq("lan:m")
    end

    it "copies a server: route into a `default` entry first, so bare models still go there" do
      existing("server:\n  host: box.lan\n  port: 9090\ndefault:\n  model: qwen\n")

      outcome = writer.write(name: "lan", fields: lan, model: "m")

      expect(outcome.kind).to eq(:appended)
      expect(File.read(path)).to end_with("hosts:\n  default:\n    host: \"box.lan\"\n    port: 9090\n  lan:\n    " \
                                          "host: \"192.168.1.29\"\n    port: 8081\n")
      registry = Samagotchi::HostRegistry.new(hosts_config: hosts)
      expect(registry.default_entry).to have_attributes(name: "default", host: "box.lan", port: 9090)
    end

    it "says a host at the server: address is already there, and writes nothing" do
      existing("server:\n  host: 192.168.1.29\n  port: 8081\n")

      outcome = writer.write(name: "lan", fields: lan, model: "m")

      expect(outcome).to have_attributes(kind: :exists, existing: "default")
      expect(backups).to be_empty
    end

    it "keeps CRLF line endings and adds a missing final newline" do
      existing("hosts:\r\n  main:\r\n    host: a\r\ndefault:\r\n  model: main:x")

      writer.write(name: "lan", fields: lan, model: "m")

      expect(File.binread(path)).to eq("hosts:\r\n  main:\r\n    host: a\r\n  lan:\r\n    host: \"192.168.1.29\"\r\n    " \
                                       "port: 8081\r\ndefault:\r\n  model: main:x\r\n")
    end

    it "writes through a symlink, which stays a symlink" do
      real = File.join(dir, "dotfiles", "chi.yml")
      FileUtils.mkdir_p(File.dirname(real))
      File.write(real, "hosts:\n  main:\n    host: a\n")
      FileUtils.mkdir_p(File.dirname(path))
      File.symlink(real, path)

      writer.write(name: "lan", fields: lan, model: "m")

      expect(File.symlink?(path)).to be(true)
      expect(YAML.safe_load_file(real)["hosts"].keys).to eq(%w[main lan])
      expect(Dir[File.join(dir, "dotfiles", "chi.yml.bak-*")].size).to eq(1)
    end

    it "gives a flow-style hosts: or anchors a snippet to paste instead" do
      ["hosts: {main: {host: a}}\n", "base: &b\n  host: a\nhosts:\n  main: *b\n", "x: &a 1\nhosts:\n  main:\n    host: a\n"].each do |text|
        existing(text)
        outcome = described_class.new(path: path, env: env, now: -> { now }).write(name: "lan", fields: lan, model: "m")

        expect(outcome.kind).to eq(:snippet)
        expect(outcome.text).to eq("hosts:\n  lan:\n    host: \"192.168.1.29\"\n    port: 8081\n")
        expect(File.read(path)).to eq(text)
      end
    end

    it "keeps an earlier backup on a second run" do
      existing("hosts:\n  main:\n    host: a\n")
      writer.write(name: "lan", fields: lan, model: "m")
      described_class.new(path: path, env: env, now: -> { now })
                     .write(name: "cloud", fields: { "url" => "https://x.example/v1", "api" => "openai" }, model: "m")

      expect(backups.map { |b| File.basename(b) }).to eq(%w[config.yml.bak-20260929T120000Z config.yml.bak-20260929T120000Z-2])
      expect(parsed["hosts"].keys).to eq(%w[main lan cloud])
    end

    it "prints the default.model line when default: has no model" do
      existing("default:\n  input: hi\nhosts:\n  main:\n    host: a\n")

      outcome = writer.write(name: "lan", fields: lan, model: "m")

      expect(outcome.model_hint).to include('model: "lan:m"')
      expect(parsed["default"]).to eq("input" => "hi")
    end

    it "puts the backup back when the check fails" do
      original = "hosts:\n  main:\n    host: a\n"
      existing(original)
      allow(Samagotchi::HostConfig).to receive(:all).and_return({})

      outcome = writer.write(name: "lan", fields: lan, model: "m")

      expect(outcome.kind).to eq(:failed)
      expect(File.read(path)).to eq(original)
      expect(outcome.text).to start_with("hosts:\n  lan:\n")
    end
  end

  describe "#host_name" do
    it "suffixes a taken name or one that is a model id's prefix" do
      existing("hosts:\n  lan:\n    host: a\n  openai:\n    host: b\n")

      expect(writer.host_name("lan")).to eq("lan-2")
      expect(writer.host_name("qwen3", model_ids: ["qwen3:8b", "openai/gpt-x"])).to eq("qwen3-2")
      # Only ':' names a host: an org/model id leaves the name free.
      expect(writer.host_name("openrouter", model_ids: ["openrouter/auto"])).to eq("openrouter")
      expect(writer.host_name("fresh")).to eq("fresh")
    end

    it "takes --name as given, when it is free and well-formed" do
      existing("hosts:\n  lan:\n    host: a\n")

      expect(writer.host_name("x", requested: "box")).to eq("box")
      expect { writer.host_name("x", requested: "lan") }.to raise_error(described_class::Error, /already has a host named 'lan'/)
      expect { writer.host_name("x", requested: "no way") }.to raise_error(described_class::Error, /--name must match/)
    end
  end

  describe "#duplicate_of" do
    let(:anthropic) { { "url" => "https://api.anthropic.com", "api" => "anthropic", "api_key_env" => "ANTHROPIC_API_KEY" } }

    it "matches host+port entries and url entries" do
      existing("hosts:\n  main:\n    host: 192.168.1.29\n    port: 8081\n  or:\n    url: https://openrouter.ai/api/v1/\n    api: openai\n")

      expect(writer.duplicate_of(lan)).to eq("main")
      expect(writer.duplicate_of({ "url" => "https://openrouter.ai/api/v1", "api" => "openai" })).to eq("or")
      expect(writer.duplicate_of({ "host" => "192.168.1.29", "port" => 8082, "api" => "openai" })).to be_nil
    end

    it "takes an entry on the native loop for a found llama.cpp's api: openai one" do
      existing("hosts:\n  main:\n    host: 192.168.1.29\n    port: 8081\n  old:\n    host: 192.168.1.30\n    api: llama_cpp\n  " \
               "proxied:\n    url: https://llama.example\n    api_key_env: K\n")
      found = ->(fields) { { "api" => "openai", **fields } }

      expect(writer.duplicate_of(found.call({ "host" => "192.168.1.29", "port" => 8081 }), llama_cpp: true)).to eq("main")
      expect(writer.duplicate_of(found.call({ "host" => "192.168.1.30", "port" => 8080 }), llama_cpp: true)).to eq("old")
      expect(writer.duplicate_of(found.call({ "url" => "https://llama.example/v1" }), llama_cpp: true)).to eq("proxied")
      # Another server at that address: the native entry can't talk to it.
      expect(writer.duplicate_of(found.call({ "host" => "192.168.1.29", "port" => 8081 }))).to be_nil
      expect(writer.duplicate_of({ "host" => "192.168.1.29", "port" => 8081, "api" => "anthropic" }, llama_cpp: true)).to be_nil
    end

    it "takes the built-in localhost:8080 as a host only once the file sets a model or a server:" do
      local = { "host" => "localhost", "port" => 8080, "api" => "openai" }
      existing("web:\n  markdown: true\n")
      expect(writer.write(name: "local", fields: local, model: "m", llama_cpp: true)).to have_attributes(kind: :appended, default_model: "local:m")

      existing("default:\n  model: qwen\n")
      fresh = described_class.new(path: path, env: env, now: -> { now })
      expect(fresh.duplicate_of(local, llama_cpp: true)).to eq("default")
    end

    it "takes an api: anthropic entry with neither url nor host as api.anthropic.com" do
      existing("hosts:\n  claude:\n    api: anthropic\n    api_key_env: ANTHROPIC_API_KEY\n")

      expect(writer.duplicate_of(anthropic)).to eq("claude")
      expect(writer.write(name: "anthropic", fields: anthropic, model: "claude-a"))
        .to have_attributes(kind: :exists, existing: "claude")
    end

    it "takes an api: anthropic url ending in /v1 as the API root" do
      existing("hosts:\n  claude:\n    url: https://api.anthropic.com/v1/\n    api: Anthropic\n")

      expect(writer.duplicate_of(anthropic)).to eq("claude")
    end

    it "keeps an OpenAI and an Anthropic entry on one server apart" do
      existing("hosts:\n  fw:\n    url: https://api.fireworks.ai/inference/v1\n    api: openai\n  " \
               "splash:\n    host: 10.0.0.5\n    port: 8082\n  urlless-openai:\n    api: openai\n")
      fireworks = { "url" => "https://api.fireworks.ai/inference", "api" => "anthropic", "dialect" => "fireworks" }

      expect(writer.duplicate_of(fireworks)).to be_nil
      expect(writer.duplicate_of({ "host" => "10.0.0.5", "port" => 8082, "api" => "anthropic" })).to be_nil
      expect(writer.duplicate_of(anthropic)).to be_nil
      expect(writer.duplicate_of({ "host" => "10.0.0.5", "port" => 8082 })).to eq("splash")

      expect(writer.write(name: "fireworks", fields: fireworks, model: "m").kind).to eq(:appended)
      expect(hosts["fireworks"]).to have_attributes(api: :anthropic, dialect: "fireworks", url: "https://api.fireworks.ai/inference")
    end

    it "writes and reads back an entry's dialect and auth" do
      existing("hosts:\n  main:\n    host: a\n")
      gateway = { "url" => "https://gw.example.com", "api" => "anthropic", "auth" => "bearer", "api_key_env" => "GW_KEY" }

      expect(writer.write(name: "gw", fields: gateway, model: "m").kind).to eq(:appended)
      expect(hosts["gw"]).to have_attributes(api: :anthropic, auth: :bearer, api_key_env: "GW_KEY")
    end
  end
end
