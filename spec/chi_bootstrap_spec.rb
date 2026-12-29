# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "stringio"
require "samagotchi/bootstrap_command"
require_relative "support/fake_provider_server"

# `chi bootstrap` end to end against a fake model server, with a temp
# XDG_CONFIG_HOME. The examples call BootstrapCommand in this process with
# that env in ENV and as its +env+ (what bin/chi hands it); the ones marked
# "through bin/chi" run the executable for the wiring: the first a real
# process, the rest a fork (ChiCli#fork_chi).
RSpec.describe "chi bootstrap" do
  around { |example| FakeProviderServer.without_webmock { example.run } }

  let(:chi) { File.expand_path("../bin/chi", __dir__) }
  let(:home) { Dir.mktmpdir("chi-bootstrap") }
  let(:config) { File.join(home, "config", "samagotchi", "config.yml") }
  let(:env) do
    { "HOME" => home, "XDG_CONFIG_HOME" => File.join(home, "config"), "XDG_STATE_HOME" => File.join(home, "state"),
      "SAMAGOTCHI_DEFAULT_MODEL" => nil, "FAKE_KEY" => nil }
  end
  let(:server) { FakeProviderServer.start }
  let(:target) { "127.0.0.1:#{server.port}" }
  let(:chat_ok) { { choices: [{ message: { role: "assistant", content: "ok" } }] } }

  after do
    server.stop
    FileUtils.rm_rf(home)
  end

  # `chi bootstrap ARGS` in this process, stdin a non-tty.
  # @return [Array(String, String, Integer)] stdout, stderr, exit status
  def bootstrap(*args, extra_env: {})
    vars = env.merge(extra_env)
    out = StringIO.new
    err = StringIO.new
    code = with_env(vars) do
      Samagotchi::BootstrapCommand.new(args, stdin: StringIO.new(""), stdout: out, stderr: err, env: vars.compact).run
    end
    [out.string, err.string, code]
  end

  it "says what stays behind in its system bundle line, whatever the bytes" do
    out = StringIO.new
    command = Samagotchi::BootstrapCommand.new([], stdin: StringIO.new(""), stdout: out, stderr: StringIO.new, env: {})
    file = Samagotchi::InstalledBundles::FileStanding::Behind.new(file: "заметки.md".dup.force_encoding(Encoding::US_ASCII), version: "2.0.0", missed: ["## Шаги — главное".b])
    result = Samagotchi::MemoryBundle::SystemBundle::Result

    command.send(:system_bundle_line, result.new(from: "1.0.0", to: "2.0.0", status: :updated, merged: ["a.md"], behind: [file]), false)
    command.send(:system_bundle_line, result.new(from: "2.0.0", to: "2.0.0", status: :up_to_date, merged: [], behind: [file]), false)
    command.send(:system_bundle_line, result.new(from: "2.0.0", to: "2.0.0", status: :up_to_date, merged: [], behind: []), false)

    expect(out.string.lines.map(&:chomp)).to eq([
      "system bundle: 1.0.0 → 2.0.0 updated (merged into your a.md; заметки.md stays behind 2.0.0: missed ## Шаги — главное (chi bundle diff samagotchi-system заметки.md))",
      "system bundle: v2.0.0 заметки.md stays behind 2.0.0: missed ## Шаги — главное (chi bundle diff samagotchi-system заметки.md)",
      "system bundle: v2.0.0 up to date"
    ])
  end

  it "says what the system bundle's run warned of in its line" do
    out = StringIO.new
    command = Samagotchi::BootstrapCommand.new([], stdin: StringIO.new(""), stdout: out, stderr: StringIO.new, env: {})
    mismatch = "Checksum mismatch for identity.md: expected 00000000..., got 11111111..."
    result = Samagotchi::MemoryBundle::SystemBundle::Result.new(from: "1.0.0", to: "1.0.0", status: :restored, merged: [], behind: [], warnings: [mismatch])

    expect(command.send(:system_bundle_line, result, false)).to be(true)
    expect(out.string).to eq("system bundle: v1.0.0 restored missing files; #{mismatch}\n")
  end

  it "names a merge at the same version in its system bundle line, not as a failure" do
    out = StringIO.new
    command = Samagotchi::BootstrapCommand.new([], stdin: StringIO.new(""), stdout: out, stderr: StringIO.new, env: {})
    result = Samagotchi::MemoryBundle::SystemBundle::Result.new(from: "1.0.0", to: "1.0.0", status: :merged, merged: ["identity.md"])

    expect(command.send(:system_bundle_line, result, false)).to be(true)
    command.send(:system_bundle_line, result, true)
    expect(out.string).to eq("system bundle: v1.0.0 merged into your identity.md\nsystem bundle: v1.0.0 would merge into your identity.md\n")
  end

  # The same through bin/chi in a child process.
  def spawn_bootstrap(*args)
    out, err, status = Open3.capture3(env, RbConfig.ruby, chi, "bootstrap", *args, stdin_data: "")
    [out, err, status.exitstatus]
  end

  # bin/chi bootstrap in a fork: its dispatch, exit status and error
  # printing, without a Ruby boot.
  def fork_bootstrap(*args)
    out, err, status = fork_chi("bootstrap", *args, env: env)
    [out, err, status.exitstatus]
  end

  def models(*ids) = { object: "list", data: ids.map { |id| { id: id } } }
  def bundles_dir = File.join(home, "config", "samagotchi", "memories", ".bundles")
  def written = YAML.safe_load_file(config)

  it "writes a llama.cpp host as api: openai with its model and n_ctx, through bin/chi" do
    server.default("/props", json: { model_alias: "qwen-a", build_info: "b1", chat_template: "<|im_start|> <function=",
                                     default_generation_settings: { n_ctx: 32_768 } })
    server.default("/v1/models", json: models("qwen-a"))
    server.default("/v1/chat/completions", json: chat_ok)

    out, err, status = spawn_bootstrap(target)

    expect([err, status]).to eq(["", 0])
    expect(out).to include("found: llama.cpp at http://#{target} (build b1)", "model: qwen-a", "context: 32768 tokens",
                           "test: answered in", "config: #{config} (new)", "next:  chi ")
    expect(out).not_to include("profile")
    expect(written).to eq("default" => { "model" => "local:qwen-a" },
                          "hosts" => { "local" => { "host" => "127.0.0.1", "port" => server.port, "api" => "openai" } })
    expect(server.requests.map(&:path)).to include("/props")
    expect(chat_bodies.last["tools"].map { |t| t.dig("function", "name") }).to eq(["read"])
    expect(out).to include("system bundle: v#{Samagotchi::VERSION} installed\n",
                           "core bundles: installed loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap\n")
    expect(out).to match(/^ +chi bundle install dev +# more bundles \(known-names, mcp, btw, skills, source-links, github-pr, coordinator, claude-peer, codex-peer, ruby, model-notes, decision-card, inline-widgets, knowledge, desktop\)$/)
    expect(out).not_to include("optional bundles", "Also install dev")
    expect(Dir.children(bundles_dir).reject { |e| e.end_with?(".lock") }.sort)
      .to eq(%w[agents-md core cost-cap guardrails loop-guard samagotchi-system slow-commands work-cap])
  end

  # A llama.cpp with one model, answering the chat API.
  def llama_cpp
    server.default("/props", json: { model_alias: "qwen-a", build_info: "b1", default_generation_settings: { n_ctx: 32_768 } })
    server.default("/v1/models", json: models("qwen-a"))
    server.default("/v1/chat/completions", json: chat_ok)
  end

  def chat_bodies = server.requests.select { |r| r.path == "/v1/chat/completions" }.map(&:json)

  it "sends the first turn of a llama.cpp it wrote to the chat API" do
    llama_cpp
    bootstrap(target)
    text = 'data: {"choices":[{"index":0,"delta":{"content":"PONG"},"finish_reason":"stop"}]}'
    server.default("/v1/chat/completions", sse: "#{text}\n\ndata: [DONE]\n\n")

    out, err, status = fork_chi("-p", "ping", "--non-interactive", env: env)

    expect([out, status.exitstatus]).to eq(["PONG\n", 0]), err
    expect(server.requests.map(&:path)).not_to include("/completion")
    expect(err).not_to include("old way")
  end

  it "says a llama.cpp that refuses tools needs --jinja" do
    llama_cpp
    server.default("/v1/chat/completions", status: 500, json: { error: { message: "tools param requires --jinja flag" } })

    out, _err, status = bootstrap(target)

    expect(status).to eq(1)
    expect(out).to include("test: failed: HTTP 500: tools param requires --jinja flag " \
                           "(chi can't work without tools: start llama-server with --jinja, or update llama.cpp)")
  end

  it "adds nothing for a llama.cpp the config has without api:, and leaves that entry as it is" do
    FileUtils.mkdir_p(File.dirname(config))
    File.write(config, "hosts:\n  box:\n    host: 127.0.0.1\n    port: #{server.port}\n")
    before = File.read(config)
    llama_cpp

    out, _err, status = bootstrap(target)

    expect(status).to eq(0)
    expect(out).to include("already has this server as 'box'; nothing written")
    expect(File.read(config)).to eq(before)
  end

  it "writes the /v1 url and control_tokens: escape for a llama.cpp behind https" do
    candidate = Samagotchi::Bootstrap::Probe.candidates("https://llama.example").first
    result = Samagotchi::Bootstrap::Probe::Result.of(:native, candidate, props: {}, models: [])
    command = Samagotchi::BootstrapCommand.new([], stdin: StringIO.new(""), stdout: StringIO.new, stderr: StringIO.new, env: {})

    expect(command.send(:host_fields, result, "K"))
      .to eq("url" => "https://llama.example/v1", "api" => "openai", "control_tokens" => "escape", "api_key_env" => "K")
  end

  it "doesn't ask about Markdown without a terminal, and names --web-markdown in the next steps" do
    server.default("/v1/models", json: models("m"))

    out, err, status = bootstrap(target, "--no-test")

    expect([err, status]).to eq(["", 0])
    expect(out).not_to include("Markdown in chi web?")
    expect(out).to match(/^ +chi web --web-markdown +# Markdown answers/)
    expect(written).not_to have_key("web")
  end

  it "installs nothing again on a second run, with the config already there" do
    server.default("/v1/models", json: models("m"))

    bootstrap(target, "--no-test")
    installed_at = File.mtime(File.join(bundles_dir, "loop-guard", "manifest.json"))
    FileUtils.rm_rf(File.join(bundles_dir, "slow-commands"))
    out, err, status = bootstrap(target, "--no-test")

    expect([err, status]).to eq(["", 0])
    expect(out).to include("already has this server", "system bundle: v#{Samagotchi::VERSION} up to date\n",
                           "core bundles: nothing new to install\n")
    expect(File.mtime(File.join(bundles_dir, "loop-guard", "manifest.json"))).to eq(installed_at)
    expect(Dir.exist?(File.join(bundles_dir, "slow-commands"))).to be(false)
  end

  it "only says what it would install on a dry run" do
    server.default("/v1/models", json: models("m"))

    out, err, status = bootstrap(target, "--no-test", "--dry-run")

    expect([err, status]).to eq(["", 0])
    expect(out).to include("dry run: would write", "system bundle: would install v#{Samagotchi::VERSION}\n",
                           "core bundles: would install loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap\n")
    expect(File.exist?(config)).to be(false)
    expect(Dir.glob(File.join(bundles_dir, "*", "manifest.json"))).to eq([])
  end

  it "writes an OpenAI-compatible host as api: openai" do
    server.default("/v1/models", json: models("splash"))
    server.default("/v1/chat/completions", json: chat_ok)

    out, _err, status = bootstrap(target, "--name", "splash")

    expect(status).to eq(0)
    expect(out).to include("found: an OpenAI-compatible API at http://#{target}/v1")
    expect(written["hosts"]).to eq("splash" => { "host" => "127.0.0.1", "port" => server.port, "api" => "openai" })
    expect(written.dig("default", "model")).to eq("splash:splash")
  end

  it "asks for --key-env on a 401 without a terminal, and uses the key's variable when given" do
    server.enqueue("/v1/models", status: 401, json: { error: { message: "no key" } })

    _out, err, status = bootstrap(target)

    expect(status).to eq(2)
    expect(err).to include("wants an API key (HTTP 401)", "--key-env VAR")

    server.default("/v1/models", json: models("m"))
    server.default("/v1/chat/completions", json: chat_ok)
    _out, _err, status = bootstrap(target, "--key-env", "FAKE_KEY", extra_env: { "FAKE_KEY" => "sk-1" })

    expect(status).to eq(0)
    expect(written.dig("hosts", "local")).to include("api_key_env" => "FAKE_KEY")
    expect(File.read(config)).not_to include("sk-1")
    expect(server.requests.last.header("Authorization")).to eq("Bearer sk-1")
  end

  it "refuses --key-env naming an unset variable with exit 1" do
    _out, err, status = bootstrap(target, "--key-env", "FAKE_KEY")

    expect(status).to eq(1)
    expect(err).to include("FAKE_KEY is not set")
  end

  it "takes --key-env for a key only the Keychain holds, never writing the key" do
    Samagotchi::HostKeys.keychain = Struct.new(:items) { def read(name) = items[name] }.new({ "FAKE_KEY" => "sk-keychain-1" })
    server.default("/v1/models", json: models("m"))
    server.default("/v1/chat/completions", json: chat_ok)

    _out, err, status = bootstrap(target, "--key-env", "FAKE_KEY")

    expect(status).to eq(0), err
    expect(written.dig("hosts", "local")).to include("api_key_env" => "FAKE_KEY")
    expect(File.read(config)).not_to include("sk-keychain-1")
    expect(server.requests.last.header("Authorization")).to eq("Bearer sk-keychain-1")
  end

  it "names the Keychain in the unset --key-env refusal where it is read" do
    allow(Samagotchi::HostKeys).to receive(:available?).and_return(true)
    _out, err, status = bootstrap(target, "--key-env", "FAKE_KEY")

    expect(status).to eq(1)
    expect(err).to eq("chi bootstrap: FAKE_KEY is not set; export it or store it in the Keychain " \
                      "(security add-generic-password -s chi -a FAKE_KEY -w) first (the API key; chi only writes its name)\n")
  end

  it "refuses --key-env naming an unset variable through bin/chi without a backtrace" do
    _out, err, status = fork_bootstrap(target, "--key-env", "FAKE_KEY")

    expect(status).to eq(1)
    expect(err).to eq("chi bootstrap: FAKE_KEY is not set; export it first (the API key; chi only writes its name)\n")
  end

  it "lists several models and exits 2 without a terminal; --model picks one, case-insensitively" do
    server.default("/v1/models", json: models("alpha", "Beta"))
    server.default("/v1/chat/completions", json: chat_ok)

    _out, err, status = bootstrap(target)
    expect(status).to eq(2)
    expect(err).to include("has 2 models:", "  alpha", "  Beta", "--model ID")
    expect(File.exist?(config)).to be(false)

    _out, err, status = bootstrap(target, "--model", "gamma")
    expect(status).to eq(1)
    expect(err).to include("has no model gamma")

    _out, _err, status = bootstrap(target, "--model", "beta")
    expect(status).to eq(0)
    expect(written.dig("default", "model")).to eq("local:Beta")
  end

  it "writes nothing on --dry-run, and sends no test with --no-test" do
    server.default("/v1/models", json: models("m"))

    out, _err, status = bootstrap(target, "--dry-run", "--no-test")

    expect(status).to eq(0)
    expect(out).to include("dry run: would write a new file", "  hosts:\n    local:\n")
    expect(File.exist?(config)).to be(false)
    expect(server.requests.map(&:path)).not_to include("/v1/chat/completions")
  end

  it "still writes the config when the test fails, and says so with exit 1" do
    server.default("/v1/models", json: models("m"))
    server.default("/v1/chat/completions", status: 500, json: { error: { message: "out of memory" } })

    out, _err, status = bootstrap(target)

    expect(status).to eq(1)
    expect(out).to include("test: failed: HTTP 500: out of memory", "(new)")
    expect(File.exist?(config)).to be(true)
  end

  it "adds a hosts entry to an existing config, keeping its lines and default.model" do
    original = "# mine\ndefault:\n  model: main:qwen\nhosts:\n  main:\n    host: 10.0.0.2\n"
    FileUtils.mkdir_p(File.dirname(config))
    File.write(config, original)
    server.default("/v1/models", json: models("m"))

    out, _err, status = bootstrap(target, "--no-test")

    expect(status).to eq(0)
    expect(File.read(config)).to eq("#{original}  local:\n    host: \"127.0.0.1\"\n    port: #{server.port}\n    api: \"openai\"\n")
    expect(out).to include("hosts entry 'local' added; backup config.yml.bak-", "use it: chi --model local:m")
    expect(Dir["#{config}.bak-*"].map { |b| File.read(b) }).to eq([original])
  end

  it "says so when the server is configured already" do
    FileUtils.mkdir_p(File.dirname(config))
    File.write(config, "hosts:\n  box:\n    host: 127.0.0.1\n    port: #{server.port}\n    api: openai\n")
    server.default("/v1/models", json: models("m"))

    out, _err, status = bootstrap(target, "--no-test")

    expect(status).to eq(0)
    expect(out).to include("already has this server as 'box'; nothing written", "chi --model box:m")
    expect(out).not_to include("saved as")
    expect(Dir["#{config}.bak-*"]).to be_empty
  end

  it "explains the -2 suffix when the derived name is taken" do
    FileUtils.mkdir_p(File.dirname(config))
    File.write(config, "hosts:\n  local:\n    host: 10.0.0.9\n    port: 8080\n")
    server.default("/v1/models", json: models("m"))

    out, _err, status = bootstrap(target, "--no-test")

    expect(status).to eq(0)
    expect(out).to include("a host named local already exists; saved as local-2, use --name to choose")
    expect(written["hosts"]).to include("local-2")
  end

  it "reports a closed port in one line, through bin/chi" do
    port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

    _out, err, status = fork_bootstrap("127.0.0.1:#{port}")

    expect([err, status]).to eq(["chi bootstrap: can't reach 127.0.0.1:#{port} (connection refused)\n", 1])
  end

  it "prints its usage with --help" do
    out, _err, status = bootstrap("--help")

    expect(status).to eq(0)
    expect(out).to start_with("Usage: chi bootstrap [TARGET]")
  end

  it "is in chi --help, through bin/chi" do
    out, = fork_chi("--help", env: env)

    expect(out).to include("chi bootstrap [HOST[:PORT]|URL]")
  end

  describe "an Anthropic Messages server" do
    let(:anthropic_error) { { type: "error", error: { type: "invalid_request_error", message: "anthropic-version: header is required" } } }
    let(:message_ok) { { type: "message", content: [{ type: "text", text: "ok" }], stop_reason: "end_turn" } }

    # BootstrapCommand with +probe+ (an instance_double's results), else as
    # #bootstrap.
    def bootstrap_with(probe, *args)
      vars = env.merge("FAKE_KEY" => "sk-1")
      out = StringIO.new
      err = StringIO.new
      code = with_env(vars) do
        Samagotchi::BootstrapCommand.new(args, stdin: StringIO.new(""), stdout: out, stderr: err, env: vars.compact,
                                               probe: probe).run
      end
      [out.string, err.string, code]
    end

    def model_info(id) = Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {})

    # A probe that finds +kind+ at +target+ with one model.
    def probe_finding(target, kind, model: "claude-a", **fields)
      candidate = Samagotchi::Bootstrap::Probe.candidates(target).first
      result = Samagotchi::Bootstrap::Probe::Result.of(kind, candidate, models: [model_info(model)], **fields)
      probe = instance_double(Samagotchi::Bootstrap::Probe)
      allow(probe).to receive(:classify_target).and_return(result)
      allow(probe).to receive(:test_turn).and_return(0.4)
      probe
    end

    it "writes host/port, api: anthropic and the key's variable for a plain-http one, testing on /v1/messages" do
      server.enqueue("/v1/models", status: 400, json: anthropic_error)
      server.enqueue("/v1/models", json: { data: [{ id: "claude-a", type: "model" }], has_more: false })
      server.default("/v1/messages", json: message_ok)

      out, err, status = bootstrap(target, "--key-env", "FAKE_KEY", extra_env: { "FAKE_KEY" => "sk-1" })

      expect([err, status]).to eq(["", 0])
      expect(out).to include("found: an Anthropic Messages API at http://#{target}\n", "model: claude-a", "test: answered in")
      expect(written["hosts"]).to eq("local" => { "host" => "127.0.0.1", "port" => server.port, "api" => "anthropic",
                                                  "api_key_env" => "FAKE_KEY" })
      expect(server.requests.last.path).to eq("/v1/messages")
      expect(server.requests.last.header("x-api-key")).to eq("sk-1")
    end

    it "writes api.anthropic.com as its url without /v1, in the claude host's shape" do
      probe = probe_finding("https://api.anthropic.com/v1", :anthropic)

      out, err, status = bootstrap_with(probe, "https://api.anthropic.com/v1", "--key-env", "FAKE_KEY")

      expect([err, status]).to eq(["", 0])
      expect(out).to include("found: an Anthropic Messages API at https://api.anthropic.com\n")
      expect(File.read(config)).to include(<<~YAML)
        hosts:
          anthropic:
            url: "https://api.anthropic.com"
            api: "anthropic"
            api_key_env: "FAKE_KEY"
      YAML
      expect(probe).to have_received(:test_turn)
        .with(anything, "claude-a", key_env: "FAKE_KEY", api: :anthropic, dialect: nil, auth: nil, tools: false)
    end

    it "writes dialect: fireworks and no auth for Fireworks" do
      probe = probe_finding("https://api.fireworks.ai/inference/v1", :anthropic, model: "accounts/fireworks/models/glm-5",
                                                                                 dialect: "fireworks")

      out, _err, status = bootstrap_with(probe, "https://api.fireworks.ai/inference/v1", "--key-env", "FAKE_KEY")

      expect(status).to eq(0)
      expect(out).to include("found: an Anthropic Messages API at https://api.fireworks.ai/inference (dialect: fireworks)\n")
      expect(written.dig("hosts", "fireworks")).to eq("url" => "https://api.fireworks.ai/inference", "api" => "anthropic",
                                                      "dialect" => "fireworks", "api_key_env" => "FAKE_KEY")
    end

    it "writes auth: bearer when only Bearer opened the Anthropic list" do
      probe = probe_finding("https://gateway.example.com", :anthropic, auth: :bearer)

      _out, _err, status = bootstrap_with(probe, "https://gateway.example.com", "--key-env", "FAKE_KEY")

      expect(status).to eq(0)
      expect(written.dig("hosts", "example").keys).to eq(%w[url api auth api_key_env])
      expect(written.dig("hosts", "example", "auth")).to eq("bearer")
    end

    it "keeps direct Fireworks api: openai and says it serves the Messages API too, unless --api was given" do
      probe = probe_finding("https://api.fireworks.ai/inference/v1", :openai)

      out, _err, status = bootstrap_with(probe, "https://api.fireworks.ai/inference/v1", "--key-env", "FAKE_KEY", "--dry-run")

      expect(status).to eq(0)
      expect(out).to include("found: an OpenAI-compatible API at https://api.fireworks.ai/inference/v1\n" \
                             "Fireworks also serves the Anthropic Messages API: --api anthropic\n", 'api: "openai"')

      out, = bootstrap_with(probe, "https://api.fireworks.ai/inference/v1", "--key-env", "FAKE_KEY", "--dry-run", "--api", "openai")
      expect(out).not_to include("also serves")
    end

    it "shows the anthropic entry on --dry-run, writing nothing" do
      probe = probe_finding("https://api.anthropic.com", :anthropic)

      out, _err, status = bootstrap_with(probe, "https://api.anthropic.com", "--key-env", "FAKE_KEY", "--dry-run", "--no-test")

      expect(status).to eq(0)
      expect(out).to include("dry run: would write a new file", "    anthropic:\n      url: \"https://api.anthropic.com\"\n      " \
                                                                 "api: \"anthropic\"\n      api_key_env: \"FAKE_KEY\"\n")
      expect(File.exist?(config)).to be(false)
    end

    it "passes --api and --dialect to the probe; --dialect alone means --api anthropic" do
      probe = probe_finding("https://llm.example.com", :anthropic)

      bootstrap_with(probe, "https://llm.example.com", "--key-env", "FAKE_KEY", "--dialect", "Fireworks", "--dry-run")
      bootstrap_with(probe, "https://llm.example.com", "--key-env", "FAKE_KEY", "--api", "openai", "--dry-run")

      expect(probe).to have_received(:classify_target).with(anything, key_env: "FAKE_KEY", api: :anthropic, dialect: "fireworks")
      expect(probe).to have_received(:classify_target).with(anything, key_env: "FAKE_KEY", api: :openai, dialect: nil)
    end

    it "refuses a bad --api, a bad --dialect, and --dialect with --api openai, with exit 2" do
      [%w[--api gemini], %w[--dialect bedrock], %w[--dialect fireworks --api openai]].each do |flags|
        _out, err, status = bootstrap(target, *flags)

        expect(status).to eq(2), flags.join(" ")
        expect(err).to start_with("chi bootstrap: --")
      end
      expect(server.requests).to be_empty
    end

    it "names the three lists when none answered" do
      server.default("/v1/models", status: 400, json: anthropic_error)

      _out, err, status = bootstrap(target, "--key-env", "FAKE_KEY", extra_env: { "FAKE_KEY" => "sk-1" })

      expect(status).to eq(1)
      expect(err).to eq("chi bootstrap: reached #{target} but it answers neither llama.cpp /props, /v1/models " \
                        "nor the Anthropic /v1/models (HTTP 400)\n")
    end

    it "hints --api anthropic when an OpenAI-listing server has no /chat/completions" do
      server.default("/v1/models", json: models("m"))

      out, _err, status = bootstrap(target)

      expect(status).to eq(1)
      expect(out).to match(/^test: failed: HTTP 404: .* \(an Anthropic Messages API\? try --api anthropic\)$/)
    end
  end

  describe "the loading hint on a slow test" do
    def result_for(target)
      candidate = Samagotchi::Bootstrap::Probe.candidates(target).first
      Samagotchi::Bootstrap::Probe::Result.of(:openai, candidate, models: [])
    end

    # A test request slower than LOADING_AFTER: test_turn keeps running until
    # the hint is printed (up to `wait` seconds), so a slow CI runner can't
    # finish it before the hint thread wakes.
    def run_test(target, wait:)
      probe = instance_double(Samagotchi::Bootstrap::Probe)
      out = StringIO.new
      allow(probe).to receive(:test_turn) do
        # wait-ok: no hint comes for a remote provider, which runs out the wait
        wait_until(timeout: wait) { out.string.include?("loading the model?") }
        0.15
      end
      command = Samagotchi::BootstrapCommand.new([], stdout: out, stderr: StringIO.new, probe: probe)
      command.send(:test, result_for(target), "m", nil)
      out.string
    end

    before { stub_const("Samagotchi::BootstrapCommand::LOADING_AFTER", 0.05) }

    it "says it is waiting for a local server" do
      expect(run_test("127.0.0.1:8080", wait: 5)).to include("test: waiting for an answer (loading the model?)…")
    end

    it "doesn't say it for a remote provider" do
      expect(run_test("https://openrouter.ai/api/v1", wait: 0.15)).not_to include("loading the model?")
    end
  end

  context "on a terminal" do
    let(:tty) do
      Class.new(StringIO) { def tty? = true }
    end

    # In process, the bundles go where the process ENV points: a tmp dir
    # here, never the suite's shared config dir.
    around { |example| with_env("XDG_CONFIG_HOME" => File.join(home, "process-config")) { example.run } }

    # No real `gem install` here: +gem_runner+ answers [output, success]
    # and records its argv in gem_runs; commonmarker counts as installed
    # unless +gem_present+ says otherwise.
    def run_command(input, *args, extra_env: {}, bundles: nil, gem_present: true, gem_runner: nil, home: Samagotchi::ChiHome)
      out = StringIO.new
      err = StringIO.new
      command = Samagotchi::BootstrapCommand.new(args, stdin: tty.new(input), stdout: out, stderr: err,
                                                       env: extra_env, config_path: config, bundles: bundles,
                                                       gem_present: -> { gem_present }, gem_runner: gem_runner || fake_gem(["", true]),
                                                       home: home)
      [command.run, out.string, err.string]
    end

    def gem_runs = @gem_runs ||= []
    def gem_envs = @gem_envs ||= []

    def fake_gem(answer)
      runs = gem_runs
      envs = gem_envs
      Class.new do
        define_method(:run) do |argv, env: {}|
          runs << argv
          envs << env
          answer
        end
      end.new
    end

    def installed = Samagotchi::InstalledBundles.each.map { |name, _| name }

    it "asks about dev and installs it on yes, and doesn't ask again once it is in" do
      # A shipped bundle's requires_chi names the next release before the
      # version bump (coordinator, dev): run as that release would.
      major, minor, = Samagotchi::VERSION.split(".").map(&:to_i)
      stub_const("Samagotchi::VERSION", "#{major}.#{minor + 1}.0")
      server.default("/v1/models", json: models("m"))

      code, out, err = run_command("y\nn\n", target, "--no-test")

      expect([code, err]).to eq([0, ""])
      expect(out).to include("core bundles: installed loop-guard, guardrails, slow-commands, agents-md, cost-cap, work-cap\n",
                             "Also install dev (known-names, mcp, btw, skills, source-links, github-pr, coordinator, claude-peer, codex-peer, ruby, model-notes, decision-card, inline-widgets, knowledge, desktop)? [y/N] ",
                             "dev bundles: installed known-names, mcp, btw, skills, source-links, github-pr, coordinator, claude-peer, codex-peer, ruby, model-notes, decision-card, inline-widgets, knowledge, desktop\n")
      expect(out).to match(/^ +chi bundle list +# the installed bundles$/)
      expect(installed).to eq(%w[agents-md btw claude-peer codex-peer coordinator core cost-cap decision-card desktop dev github-pr guardrails inline-widgets knowledge known-names loop-guard mcp model-notes ruby samagotchi-system skills slow-commands source-links work-cap])

      _, again, = run_command("", target, "--no-test")
      expect(again).not_to include("Also install dev")
    end

    it "leaves dev out on no" do
      server.default("/v1/models", json: models("m"))

      code, out, = run_command("\nn\n", target, "--no-test")

      expect(code).to eq(0)
      expect(out).to include("Also install dev", "chi bundle install dev", "Render answers as Markdown in chi web? [Y/n] ")
      expect(written).not_to have_key("web")
      expect(installed).to eq(%w[agents-md core cost-cap guardrails loop-guard samagotchi-system slow-commands work-cap])
    end

    it "exits 1 when a member fails, and still writes the config" do
      server.default("/v1/models", json: models("m"))
      failing = Class.new do
        def sync_system(dry_run: false) = Samagotchi::MemoryBundle::SystemBundle::Result.new(status: :up_to_date, to: "0.8.0", behind: [], warnings: [])
        def to_install(_) = []

        def install(name, dry_run: false)
          Samagotchi::MemoryBundle::Profile::InstallResult.new(name: name, version: "0.1.0", installed: %w[loop-guard], already: [],
                                                               skipped: { "guardrails" => "it requires chi >= 9" },
                                                               failed: { "slow-commands" => "boom" },
                                                               kept_own: { "loop-guard" => %w[loop_guard.md] })
        end
      end

      code, out, = run_command("", target, "--no-test", bundles: failing.new)

      expect(code).to eq(1)
      expect(out).to include("core bundles: installed loop-guard; skipped guardrails (it requires chi >= 9); slow-commands failed (boom)\n  " \
                             "#{Samagotchi::MemoryBundle::Profile.kept_own_line("loop-guard", "loop_guard.md")}\n")
      expect(written.dig("default", "model")).to eq("local:m")
    end

    it "exits 1 with one line when installing the profile raises" do
      server.default("/v1/models", json: models("m"))
      raising = Class.new do
        def sync_system(dry_run: false) = Samagotchi::MemoryBundle::SystemBundle::Result.new(status: :up_to_date, to: "0.8.0", behind: [], warnings: [])
        def to_install(_) = raise(Errno::EACCES, "memories")
        def install(_name, dry_run: false) = raise(Samagotchi::BundleManifest::ValidationError, "manifest missing required field: name")
      end

      code, out, err = run_command("", target, "--no-test", bundles: raising.new)

      expect([code, err]).to eq([1, ""])
      expect(out).to include("core bundles: failed (manifest missing required field: name)\n")
      expect(out).not_to include("Also install dev")
    end

    it "offers a numbered pick, narrowed by typed text" do
      server.default("/v1/models", json: models(*(1..25).map { |i| "model-#{i}" }, "special-one"))

      code, out, = run_command("special\n", target, "--no-test")

      expect(code).to eq(0)
      expect(out).to include(" 1) model-1", "… 6 more: type part of a name")
      expect(written.dig("default", "model")).to eq("local:special-one")
    end

    it "asks for the key's variable on a 401 and probes again with it" do
      # The OpenAI list, then the Anthropic one: both want a key.
      server.enqueue("/v1/models", status: 401, json: { error: { message: "no key" } })
      server.enqueue("/v1/models", status: 401, json: { error: { message: "no key" } })
      server.default("/v1/models", json: models("m"))

      code, out, = run_command("FAKE_KEY\n", target, "--no-test", extra_env: { "FAKE_KEY" => "sk-2" })

      expect(code).to eq(0)
      expect(out).to include("API key environment variable")
      expect(written.dig("hosts", "local", "api_key_env")).to eq("FAKE_KEY")
    end

    describe "Markdown in chi web" do
      # No dev prompt: the Markdown one is the only question after the pick.
      let(:quiet_bundles) do
        Class.new do
          def sync_system(dry_run: false) = Samagotchi::MemoryBundle::SystemBundle::Result.new(status: :up_to_date, to: "0.8.0", behind: [], warnings: [])
          def to_install(_) = []

          def install(name, dry_run: false)
            Samagotchi::MemoryBundle::Profile::InstallResult.new(name: name, version: "0.1.0", installed: [], already: [], skipped: {},
                                                                 failed: {}, kept_own: {})
          end
        end.new
      end
      let(:prompt) { "Render answers as Markdown in chi web? [Y/n] " }
      let(:failed_line) do
        "commonmarker: install failed (error: cargo not found); answers stay plain text — gem install commonmarker, " \
          "then chi web --web-markdown\n"
      end

      before { server.default("/v1/models", json: models("m")) }

      def markdown(input, *args, **opts) = run_command(input, target, "--no-test", *args, bundles: quiet_bundles, **opts)

      it "writes web.markdown: true as a boolean on yes (the default), without gem install when commonmarker is there" do
        code, out, err = markdown("\n")

        expect([code, err]).to eq([0, ""])
        expect(out).to include(prompt, "web: markdown on (config.yml)\n")
        expect(written["web"]).to eq("markdown" => true)
        expect(Samagotchi::Config.resolve("web.markdown", file_data: written, env: {})).to be(true)
        expect(gem_runs).to be_empty
        expect(out).to match(/^ +chi web --open +# the web UI$/)
        expect(out).not_to include("--web-markdown")
      end

      it "installs commonmarker with this Ruby's gem command when it is missing, then writes the setting" do
        code, out, = markdown("y\n", gem_present: false)

        expect(code).to eq(0)
        expect(gem_runs).to eq([[Samagotchi::GemUpdate.gem_bin, "install", "commonmarker", "--no-document"]])
        expect(out).to include("commonmarker: installing…\nweb: markdown on (config.yml)\n")
        expect(written.dig("web", "markdown")).to be(true)
      end

      it "installs commonmarker into the chi home with its gem command, and records a first home once" do
        record = Samagotchi::ChiHome::Record.new(ruby: "/home/bin/ruby", gem_home: "/hg", gem_path: "/hg", mise: nil,
                                                 set_at: "t", set_by_version: "1")
        chi_home = double("ChiHome", current: record)
        expect(chi_home).to receive(:record_first!).once.and_return(record)

        code, out, = markdown("y\n", gem_present: false, home: chi_home)

        expect(code).to eq(0)
        expect(gem_runs).to eq([["/home/bin/gem", "install", "commonmarker", "--no-document"]])
        expect(gem_envs).to eq([{ "GEM_HOME" => "/hg", "GEM_PATH" => "/hg" }])
        expect(out).to include("chi home: /home/bin/ruby (chi home set to change)\n")
      end

      it "looks for commonmarker in the chi home's gems" do
        dir = File.join(home, "home-gems", "specifications")
        FileUtils.mkdir_p(dir)
        record = Samagotchi::ChiHome::Record.new(ruby: "/home/bin/ruby", gem_home: File.dirname(dir),
                                                 gem_path: File.dirname(dir), mise: nil, set_at: "t", set_by_version: "1")
        command = Samagotchi::BootstrapCommand.new([], home: double("ChiHome", current: record))
        present = command.instance_variable_get(:@gem_present)
        expect(present.call).to be(false)
        File.write(File.join(dir, "commonmarker-2.0.0.gemspec"), "")
        expect(present.call).to be(true)
      end

      it "writes nothing when the install fails, says why in one line and keeps the exit code" do
        failing = fake_gem(["Building native extensions. This could take a while...\nerror: cargo not found\n\n", false])

        code, out, err = markdown("y\n", gem_present: false, gem_runner: failing)

        expect([code, err]).to eq([0, ""])
        expect(out).to include(failed_line)
        expect(out).not_to include("markdown on")
        expect(written).not_to have_key("web")
        expect(out).to match(/^ +chi web --web-markdown +# Markdown answers \(needs gem install commonmarker\)$/)
      end

      it "says gem's own error, not the end of its backtrace" do
        failing = fake_gem(["ERROR:  While executing gem ... (Errno::ENOENT)\n    No such file or directory - /g\n" \
                            "\t/rb/bin/gem:19:in '<main>'\n", false])

        _, out, = markdown("y\n", gem_present: false, gem_runner: failing)

        expect(out).to include("commonmarker: install failed (ERROR:  While executing gem ... (Errno::ENOENT) " \
                               "No such file or directory - /g); ")
      end

      describe "when gem can't build the native extension" do
        # gem's own output on Ruby 4.1.0 with no cargo and no network, cut.
        let(:failing) do
          fake_gem(["Building native extensions. This could take a while...\nERROR:  Error installing commonmarker:\n" \
                    "\tERROR: Failed to build gem native extension.\n\n    current directory: /g/commonmarker-3.1.0/ext/commonmarker\n" \
                    "checking for cargo... no\nmake failed, exit code 2\n", false])
        end

        it "names the running Ruby and advises Rust or no Markdown, and writes nothing" do
          stub_const("RUBY_VERSION", "9.8.7")

          code, out, err = markdown("y\n", gem_present: false, gem_runner: failing)

          expect([code, err]).to eq([0, ""])
          expect(out).to include("commonmarker: install failed: it has no ready-made build for Ruby 9.8.7 yet, and building it here failed; " \
                                 "answers stay plain text — install Rust (rustup.rs), then gem install commonmarker and " \
                                 "chi web --web-markdown, or go on without Markdown for now\n")
          expect(written).not_to have_key("web")
        end

        it "names the chi home's Ruby when that is another one" do
          record = Samagotchi::ChiHome::Record.new(ruby: "/home/bin/ruby", gem_home: "/hg", gem_path: "/hg", mise: nil,
                                                   set_at: "t", set_by_version: "1")

          _, out, = markdown("y\n", gem_present: false, gem_runner: failing, home: double("ChiHome", current: record, record_first!: nil))

          expect(out).to include("no ready-made build for the chi home's Ruby (/home/bin/ruby) yet")
        end
      end

      it "leaves it off on no, and on a closed stdin despite the default" do
        ["n\n", ""].each do |input|
          FileUtils.rm_f(config)
          code, out, = markdown(input)

          expect(code).to eq(0)
          expect(out).to include(prompt)
          expect(written).not_to have_key("web")
          expect(out).to match(/^ +chi web --web-markdown +# Markdown answers$/)
        end
        expect(gem_runs).to be_empty
      end

      it "doesn't ask when the config has it on already, and keeps an existing file's comments when it writes" do
        FileUtils.mkdir_p(File.dirname(config))
        File.write(config, "# mine\nweb:\n  markdown: true\n")
        _, out, = markdown("y\n")
        expect(out).not_to include(prompt)

        File.write(config, "# mine\nweb:\n  # rendering\n  markdown: false\n")
        _, out, = markdown("y\n")
        expect(out).to include(prompt, "web: markdown on (config.yml)")
        expect(File.read(config)).to start_with("# mine\nweb:\n  # rendering\n  markdown: true\n")
      end

      it "only says it would ask on a dry run" do
        code, out, = markdown("y\n", "--dry-run", gem_present: false)

        expect(code).to eq(0)
        expect(out).to include("web: would ask about Markdown in chi web\n")
        expect(out).not_to include(prompt)
        expect(gem_runs).to be_empty
        expect(File.exist?(config)).to be(false)
      end
    end
  end
end
