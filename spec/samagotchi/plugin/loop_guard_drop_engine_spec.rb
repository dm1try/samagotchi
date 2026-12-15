# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "yaml"
require "fileutils"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/memory_bundle/installer"
require_relative "../../support/fake_provider_server"

# loop-guard's drop_repeats: on (messages-edit P5) in a real Engine and its
# ChatLoop over HTTP, installed as a user would: the model reads the same
# file twice with the same result, and the request after the repeat leaves
# the repeated step out (the first read stays), through the shipped
# bundle's ctx.conversation and the after_tool_call's tool_id.
RSpec.describe "loop-guard drops a repeated call in an Engine" do
  let(:shipped) { File.expand_path("../../../lib/samagotchi/bundles/loop-guard", __dir__) }
  let(:tmpdir) { Dir.mktmpdir("loop-guard-drop-") }
  let(:drop_repeats) { "on" }
  let(:server) { FakeProviderServer.start.tap { |s| s.default("/v1/models", json: { data: [] }) } }
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: { "ant" => { url: server.root_url, api: :anthropic, remote: true } })
  end

  around do |example|
    FakeProviderServer.without_webmock do
      with_config_home(File.join(tmpdir, "config")) do
        config = File.join(tmpdir, "config", "samagotchi", "config.yml")
        data = YAML.safe_load_file(config) || {}
        File.write(config, YAML.dump(data.merge("bundles" => { "loop-guard" => { "drop_repeats" => drop_repeats } })))
        Dir.chdir(tmpdir) { example.run }
      end
    end
  end

  after do
    server.stop
    FileUtils.rm_rf(tmpdir)
  end

  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    Samagotchi::MemoryBundle::Installer.new(source: shipped, name: "loop-guard", scope: "system", strict: true).run
    File.write("a.txt", "hello\n")
    File.write("b.txt", "world\n")
  end

  def sse(*events) = events.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join

  def tool_use(id, name, input)
    sse({ type: "message_start", message: { id: "msg_#{id}", type: "message", role: "assistant", model: "m", content: [],
                                            usage: { input_tokens: 10, output_tokens: 1 } } },
        { type: "content_block_start", index: 0, content_block: { type: "tool_use", id: id, name: name, input: {} } },
        { type: "content_block_delta", index: 0, delta: { type: "input_json_delta", partial_json: JSON.generate(input) } },
        { type: "content_block_stop", index: 0 },
        { type: "message_delta", delta: { stop_reason: "tool_use" }, usage: { output_tokens: 5 } },
        { type: "message_stop" })
  end

  def tool_use_ids(body)
    body["messages"].flat_map { |m| Array(m["content"]).select { |b| b.is_a?(Hash) && b["type"] == "tool_use" }.map { |b| b["id"] } }
  end

  it "leaves the repeated read out of the next request and keeps the first" do
    engine = Samagotchi::Engine.new(host_registry: registry, model_name: "ant:claude-x")
    engine.interface = :worker
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "ant:claude-x", working_directory: tmpdir)
    engine.store_model!(session)
    engine.session = session
    server.enqueue("/v1/messages", sse: tool_use("toolu_1", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: tool_use("toolu_2", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: FakeProviderServer.fixture("text_stream.hand-written.sse", api: "anthropic"))
    events = []

    engine.run_turn(session, "read a.txt", on_event: ->(event) { events << event })

    requests = server.requests.select { |r| r.path == "/v1/messages" }
    expect(tool_use_ids(requests[1].json)).to eq(["toolu_1"])
    expect(tool_use_ids(requests[2].json)).to eq(["toolu_1"])
    step = session.messages.find { |m| Array(m[:tool_ids]).include?("t2") }
    expect(Samagotchi::LLMContextEdit.on(step)["t2"]).to have_attributes(kind: :drop, by: "plugin:loop-guard")
    expect(events.select { |event| event[:type] == :llm_context_edited }.size).to eq(1)
  end

  def anthropic_turn
    engine = Samagotchi::Engine.new(host_registry: registry, model_name: "ant:claude-x")
    engine.interface = :worker
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "ant:claude-x", working_directory: tmpdir)
    engine.store_model!(session)
    engine.session = session
    server.enqueue("/v1/messages", sse: tool_use("toolu_1", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: tool_use("toolu_2", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: FakeProviderServer.fixture("text_stream.hand-written.sse", api: "anthropic"))
    before = server.requests.size
    engine.run_turn(session, "read a.txt")
    # The session's own id (and its short form) is the one difference two
    # sessions' requests have.
    server.requests.drop(before).select { |r| r.path == "/v1/messages" }
          .map { |r| r.body.gsub(session.id, "SESSION").gsub(session.id[0, 8], "SID") }
  end

  context "with drop_repeats: log, the default" do
    let(:drop_repeats) { "log" }

    it "sends the same request bytes as off: it only logs" do
      logged = anthropic_turn
      config = File.join(tmpdir, "config", "samagotchi", "config.yml")
      File.write(config, File.read(config).sub("drop_repeats: log", "drop_repeats: 'off'"))
      off = anthropic_turn

      expect(logged.size).to eq(3)
      expect(logged).to eq(off)
    end
  end

  # The native loop (KernelLoop, a /completion host) with a step of two
  # calls: each call's after_tool_call has its tool_id from the real
  # ToolRunner, and the step that repeated both leaves the next prompt.
  context "on the native loop" do
    let(:client) { Samagotchi::Client.new(host: "127.0.0.1", port: server.port, sleeper: ->(_s) {}) }
    let(:kernel) { Samagotchi::KernelLoop.new(client: client, profile: Samagotchi::ModelProfile.normalize("gemma4")) }

    around do |example|
      original = ENV.fetch("SAMAGOTCHI_DEFAULT_MODEL", nil)
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "gemma-4-e4b"
      example.run
    ensure
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
    end

    def completion(*pieces)
      events = pieces.map { |piece| "data: #{JSON.generate(content: piece)}\n\n" }
      server.enqueue("/completion", sse: events + ["data: #{JSON.generate(content: "", stop: true)}\n\n"])
    end

    def reads = '<|tool_call>call:read{path:<|"|>a.txt<|"|>}<tool_call|><|tool_call>call:read{path:<|"|>b.txt<|"|>}<tool_call|>'

    it "drops the repeated two-call step whole and keeps the first" do
      engine = Samagotchi::Engine.new(client: client, kernel: kernel, profile: "gemma4")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma-4-e4b", working_directory: tmpdir)
      ids = []
      engine.register_hook(:after_tool_call) { |event| ids << event[:tool_id] }
      completion(reads)
      completion(reads)
      completion("Both files read.")

      engine.run_turn(session, "read both")

      prompts = server.requests.select { |r| r.path == "/completion" }.map { |r| r.json["prompt"].to_s }
      expect(ids).to eq(%w[t1 t2 t3 t4])
      expect(prompts.size).to eq(3)
      expect(prompts[1].scan("call:read").size).to eq(2)
      expect(prompts[2].scan("call:read").size).to eq(2)
      step = session.messages.find { |m| Array(m[:tool_ids]).include?("t3") }
      expect(Samagotchi::LLMContextEdit.on(step).values.map(&:by).uniq).to eq(["plugin:loop-guard"])
    end
  end
end
