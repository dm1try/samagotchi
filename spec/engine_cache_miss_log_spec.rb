# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "yaml"
require "samagotchi/engine"
require "samagotchi/llm_context_command"
require "samagotchi/participants"
require "samagotchi/session"
require_relative "support/cache_log"
require_relative "support/fake_provider_server"

# What the log says when chi changed what it had sent, and whose a cache miss
# is, through a real Engine on a real HTTP server (box: the native loop, oai
# and alt: chat). The rules one by one: spec/reprefill_meter_log_spec.rb.
RSpec.describe Samagotchi::Engine, "the log's prompt_changed and cache_miss" do
  include CacheLog

  let(:tmp) { File.realpath(Dir.mktmpdir("cache-miss-log")) }
  let(:project) { File.join(tmp, "project") }
  let(:state_dir) { File.join(tmp, "state", "samagotchi", "sessions") }
  let(:server) { FakeProviderServer.start }
  let(:model) { "oai:chat-a" }
  let(:engine) { engine_on(model) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: project) }

  around do |example|
    FakeProviderServer.without_webmock do
      FileUtils.mkdir_p(project)
      with_config_home(File.join(tmp, "config")) do
        with_env("XDG_STATE_HOME" => File.join(tmp, "state")) { Dir.chdir(project) { example.run } }
      end
    end
  ensure
    server.stop
    FileUtils.rm_rf(tmp)
  end

  before do
    chat = { "host" => "127.0.0.1", "port" => server.port, "api" => "openai" }
    config = {
      "default" => { "model" => model }, "hosts" => { "box" => chat.except("api"), "oai" => chat, "alt" => chat.dup },
      "models" => { "Qwen3.6" => { "thinking" => "off" } }, "llm_context" => { "protect_steps" => 0 },
      "toolkit" => { "suggest" => { "mode" => "off" } }, "context" => { "candidates" => { "mode" => "off" } },
      "objectives" => { "system_one" => "off" }, "recap" => { "enabled" => false }, "cache" => { "warmup" => "off" },
      "retry" => { "max" => 2, "base_delay" => 0.01 }
    }
    File.write(File.join(tmp, "config", "samagotchi", "config.yml"), YAML.dump(config))
    server.default("/props", json: { "chat_template" => "<|im_start|> <function=", "default_generation_settings" => { "n_ctx" => 999_000 } })
    serve("chat-a")
    log_to(File.join(tmp, "chi.log"))
  end

  def serve(id) = server.default("/v1/models", json: { data: [{ id: id }] })

  def engine_on(name)
    described_class.new(host_registry: Samagotchi::HostRegistry.new, model_name: name).tap do |built|
      built.interface = :worker
      built.session_state_dir = state_dir
    end
  end

  def chunk(delta, finish = nil, **more)
    "data: #{JSON.generate({ id: "c", object: "chat.completion.chunk", model: "served", choices: [{ index: 0, delta: delta, finish_reason: finish }], **more })}\n\n"
  end

  def reply(text: "ok", usage: [100_000, 90_000], thinking: nil, calls: [])
    chunks = []
    chunks << chunk({ reasoning_content: thinking }) if thinking
    chunks << chunk({ content: text }) if calls.empty?
    calls.each_with_index do |(name, args), index|
      chunks << chunk({ tool_calls: [{ index: index, id: "c#{index}#{name}", type: "function", function: { name: name, arguments: JSON.generate(args) } }] })
    end
    chunks << chunk({}, calls.empty? ? "stop" : "tool_calls")
    counts = { prompt_tokens: usage[0], completion_tokens: 10, total_tokens: usage[0] + 10, prompt_tokens_details: { cached_tokens: usage[1] } }
    chunks << "data: #{JSON.generate(choices: [], usage: counts)}\n\n" << "data: [DONE]\n\n"
    server.enqueue("/v1/chat/completions", sse: chunks)
  end

  def native_reply(text: "ok", usage: [100_000, 90_000])
    last = { content: "", stop: true, tokens_evaluated: usage[0], tokens_predicted: 5, timings: { cache_n: usage[1], prompt_n: usage[0] - usage[1] } }
    server.enqueue("/completion", sse: ["data: #{JSON.generate(content: text, stop: false)}\n\n", "data: #{JSON.generate(last)}\n\n"])
  end

  def turn(prompt = "go", on: engine, with: session, **)
    on.session = with unless on.session.equal?(with)
    on.run_turn(with, prompt, **)
  end

  def forget!(on: engine) = Samagotchi::LLMContextCommand.new(engine: on, save: ->(*) {}).run("strategy forget --yes")

  def write_index(text)
    dir = Samagotchi::MemoryPaths.scope_dir("project")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "index.md"), text)
  end

  # memory.index_on_restart, for the Engines built after this.
  def lists_after_restart(value)
    path = File.join(tmp, "config", "samagotchi", "config.yml")
    File.write(path, YAML.dump(YAML.load_file(path).merge("memory" => { "index_on_restart" => value })))
  end

  # The session as a new worker finds it.
  def restarted(name = model)
    session.save(state_dir: state_dir)
    [engine_on(name), Samagotchi::Session.load(session.id, state_dir: state_dir)]
  end

  it "tells the known case in two lines: /llm-context turned forget on between two turns" do
    write_index("- **one** · project · 2026-12-01 — a note\n")
    reply(usage: [344_844, 340_000])
    turn
    write_index("- **one** · project · 2026-12-01 — a note\n- **two** · project · 2026-12-21 — another\n")
    expect(engine.stats_snapshot).not_to have_key(:cache_miss)
    forget!
    reply(usage: [346_507, 0])
    turn("and then")
    expect(engine.stats_snapshot[:cache_miss]).to include(by: :chi, at: :tools, why: %i[layers], time: match(/\A\d{4}-.*Z\z/))
    expect(JSON.generate(engine.session_state_snapshot)).not_to include("cache_miss")

    expect(cache_lines).to eq([
      "prompt_changed iteration=1 at=tools changed=tools,indexes@project why=layers kept_est=0 prev=344844",
      "cache_miss iteration=1 by=chi at=tools changed=tools,indexes@project why=layers prompt=346507 cached=0 prev=344844 kept_est=0 idle_s=0"
    ])
  end

  it "says nothing over turns that only add, and nothing of a prompt built for the warm-up" do
    reply
    turn
    engine.prompt_changed!
    engine.system_prompt(record: false)
    2.times do
      reply
      turn
    end
    expect(cache_lines).to eq([])
  end

  describe "the reason of each rebuild" do
    def change_then_turn
      write_index("- **one** · project · 2026-12-01 — a note\n")
      reply
      turn
      write_index("- **two** · project · 2026-12-02 — another\n")
      yield
      reply
      turn
      cache_lines
    end

    # Each caller of Engine#reset_prompt!, and what its line starts with.
    {
      "/model" => [->(e, _) { e.switch_model!("alt:chat-a") }, "at=model why=model kept_est=0"],
      "a toolkit change" => [->(_, s) { s.toolkit = Samagotchi::Toolkit.new(name: "lean") }, "at=tools changed=tools,"],
      "a plugin's prompt text or tools" => [->(e, _) { e.prompt_changed! }, "at=system changed=indexes@project why=plugin"],
      "/reload" => [->(e, _) { e.send(:after_plugin_switch, "none", true) }, "at=system changed=indexes@project why=reload"],
      "a profile that a probe changed" => [
        lambda { |e, _|
          binding = e.instance_variable_get(:@model_binding)
          %w[gemma4 qwen36].each do |name|
            binding.store_profile(binding.choice, Samagotchi::ModelProfile::Resolution.new(profile: Samagotchi::ModelProfile.normalize(name), source: :name, detail: nil, retry: false))
          end
        }, "at=system changed=indexes@project why=profile"
      ]
    }.each do |name, (act, line)|
      it "names #{name}" do
        lines = change_then_turn { act.call(engine, session) }
        expect(lines.size).to eq(1)
        expect(lines.first).to start_with("prompt_changed iteration=1 #{line}")
        expect(lines.first).to include("why=toolkit ") if name == "a toolkit change"
      end
    end

    it "names the first participant to join" do
      session.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))
      grants = Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir))
      lines = change_then_turn { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir) }
      expect(lines).to match([start_with("prompt_changed iteration=1 at=system changed=indexes@project,participants why=participants kept_est=")])
    end

    context "with a served model" do
      let(:model) { "oai:served" }

      it "names a change of what the host serves, not a worker's first listing" do
        lines = change_then_turn { serve("chat-b") }
        expect(lines).to eq(["prompt_changed iteration=1 at=model why=served kept_est=0 prev=100000"])
      end

      it "compares a new worker's first prompt with the saved one, though the listing empties the session's parts" do
        lists_after_restart("fresh")
        write_index("- **one** · project · 2026-12-01 — a note\n")
        reply
        turn
        write_index("- **two** · project · 2026-12-02 — another\n")
        fresh, loaded = restarted
        reply(usage: [100_100, 9_000])
        turn(on: fresh, with: loaded)
        expect(cache_lines).to eq(["prompt_changed iteration=1 at=system changed=indexes@project why=new_worker",
                                   "cache_miss iteration=1 by=chi at=system changed=indexes@project why=new_worker prompt=100100 cached=9000"])
      end

      it "keeps the memory lists a new worker's session sent, though the listing empties the session's parts" do
        write_index("- **one** · project · 2026-12-01 — a note\n")
        reply
        turn
        write_index("- **two** · project · 2026-12-02 — another\n")
        fresh, loaded = restarted
        reply(usage: [100_100, 9_000])
        turn(on: fresh, with: loaded)
        expect(cache_lines).to eq(["cache_miss iteration=1 by=unknown prompt=100100 cached=9000"])
        sent = server.requests.select { |request| request.path == "/v1/chat/completions" }.map { |request| request.json["messages"].first }
        expect(sent.last).to eq(sent.first)
      end
    end
  end

  describe "a new worker" do
    it "says nothing changed for the same prompt, and can't say whose the miss is" do
      reply
      turn
      fresh, loaded = restarted
      reply(usage: [100_100, 0])
      turn(on: fresh, with: loaded)
      expect(cache_lines).to eq(["cache_miss iteration=1 by=unknown prompt=100100 cached=0"])
    end

    it "names another chi version, and a kit's own start isn't a reason" do
      lists_after_restart("fresh")
      session.toolkit = Samagotchi::Toolkit.new(name: "lean")
      write_index("- **one** · project · 2026-12-01 — a note\n")
      reply
      turn
      write_index("- **two** · project · 2026-12-02 — another\n")
      fresh, loaded = restarted
      loaded.instance_variable_set(:@written_by, "0.0.1")
      reply
      turn(on: fresh, with: loaded)
      expect(cache_lines).to eq(["prompt_changed iteration=1 at=system changed=indexes@project why=new_worker,new_version"])
    end
  end

  it "says a new turn dropped the last one's thinking when that turn was long" do
    File.write(File.join(project, "big.txt"), "line of text\n" * 6_000)
    reply(thinking: "hmm", calls: [["read", { "path" => "big.txt" }]])
    reply(usage: [100_000, 90_000])
    turn("read it")
    reply(usage: [100_100, 99_000])
    turn("and?")
    expect(cache_lines).to match([match(/\Aprompt_changed iteration=1 at=history why=old_thinking kept_est=\d+ prev=100000\z/)])
  end

  describe "a request that is asked again" do
    before do
      reply
      turn
      engine.prompt_changed!
      write_index("- **two** · project · 2026-12-02 — another\n")
    end

    it "says the change once for a dropped stream" do
      server.enqueue("/v1/chat/completions", sse: [chunk({ content: "ha" })], drop: true)
      reply
      turn
      expect(cache_lines.size).to eq(1)
      expect(server.requests.count { |request| request.path == "/v1/chat/completions" }).to eq(3)
    end

    it "says the change once for a refused one, and keeps its reason through a Stop before sending" do
      controller = Samagotchi::CancellationController.new
      engine.register_hook(:before_generation) { controller.cancel!(:user) }
      turn(cancel_controller: controller)
      expect(cache_lines).to eq([])

      server.enqueue("/v1/chat/completions", status: 400, json: { error: { message: "no" } })
      begin
        turn
      rescue Samagotchi::LLM::ProviderError
        nil
      end
      reply
      turn
      expect(cache_lines).to match([include("at=system changed=indexes@project why=plugin")])
    end
  end

  it "doesn't take an empty answer's retry (another temperature) for a change" do
    reply
    turn
    reply(text: "")
    reply
    turn
    expect(server.requests.last.json).to have_key("temperature")
    expect(cache_lines).to eq([])
  end

  it "never puts the prompt's text, a memory's name, a path or a tool's arguments in the lines" do
    write_index("- **MARKER_memory** · project · 2026-12-01 — a note\n")
    File.write(File.join(project, "MARKER_file.txt"), "MARKER_text\n" * 6_000)
    File.write(File.join(project, "AGENTS.md"), "MARKER_rules\n")
    reply(thinking: "MARKER_thought", calls: [["read", { "path" => "MARKER_file.txt" }]])
    reply
    turn("MARKER_prompt")
    reply(usage: [100_000, 0])
    turn("MARKER_next")
    File.write(File.join(project, "AGENTS.md"), "MARKER_other\n")
    engine.prompt_changed!
    reply(usage: [100_000, 0])
    turn("MARKER_last")

    lines = cache_lines
    expect(lines.map { |line| line[/\A\w+/] }).to eq(%w[prompt_changed cache_miss prompt_changed cache_miss])
    expect(lines.join).not_to match(/MARKER|#{Regexp.escape(tmp)}|\h{12}/)
  end

  it "takes an edit late in the history with a low cache as the server's, and a turn that adds as no change" do
    reply
    turn("a" * 40_000)
    reply
    turn("b" * 30_000)
    expect(cache_lines).to eq([])
    last = session.messages.rindex { |message| message[:role] == "user" }
    session.messages[last] = session.messages[last].merge(content: "c" * 30_000)
    reply(usage: [100_000, 5_000])
    turn
    expect(cache_lines).to match([match(/\Aprompt_changed iteration=1 at=history kept_est=\d+ prev=100000\z/),
                                  match(/\Acache_miss iteration=1 by=server at=history prompt=100000 cached=5000 prev=100000 kept_est=[5-9]\d{4} idle_s=0\z/)])
  end

  describe "on the native loop" do
    let(:model) { "box:Qwen3.6" }

    it "tells the forget layer, whose tool is in the system prompt" do
      native_reply(usage: [344_844, 340_000])
      turn("a long history " * 20_000)
      forget!
      native_reply(usage: [346_507, 0])
      turn
      expect(cache_lines).to match([match(/\Aprompt_changed iteration=1 at=system changed=tools why=layers kept_est=\d+ prev=344844\z/),
                                    match(/\Acache_miss iteration=1 by=chi at=system changed=tools why=layers prompt=346507 cached=0 prev=344844 kept_est=\d+ idle_s=0\z/)])
    end

    it "says a switch to a chat host and back" do
      native_reply
      turn
      engine.switch_model!("oai:chat-a")
      reply
      turn
      engine.switch_model!("box:Qwen3.6")
      native_reply
      turn
      expect(cache_lines).to eq(["prompt_changed iteration=1 at=model why=model kept_est=0 prev=100000"] * 2)
    end

    context "with Gemma, whose broken answers are asked again without the cache" do
      let(:model) { "box:gemma-4" }

      it "takes that request's cold cache for nobody's miss" do
        server.default("/props", json: { "default_generation_settings" => { "n_ctx" => 999_000 } })
        native_reply
        turn
        native_reply(text: "<|tool_call>call:read{path:")
        native_reply(usage: [100_000, 0])
        turn
        expect(server.requests.last.json["cache_prompt"]).to be(false)
        expect(cache_lines).to eq([])
      end
    end
  end
end
