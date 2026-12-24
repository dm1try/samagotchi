# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "yaml"
require "samagotchi/engine"
require "samagotchi/session"
require_relative "support/fake_provider_server"

# A turn on a llama.cpp chat host over a file that holds control tokens: the
# model sees stand-ins, and everything on chi's side of the adapter (tools,
# hooks, events, the saved session) the real text (LLM::ControlTokens).
RSpec.describe Samagotchi::Engine, "control tokens on a llama.cpp chat host" do
  let(:tmp) { File.realpath(Dir.mktmpdir("control-tokens")) }
  let(:project) { File.join(tmp, "project") }
  let(:state_dir) { File.join(tmp, "state", "samagotchi", "sessions") }
  let(:server) { FakeProviderServer.start }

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
    File.write(File.join(tmp, "config", "samagotchi", "config.yml"), YAML.dump(
      "default" => { "model" => "box:m" }, "hosts" => { "box" => { "host" => "127.0.0.1", "port" => server.port, "api" => "openai" } },
      "context" => { "candidates" => { "mode" => "off" } }, "toolkit" => { "suggest" => { "mode" => "off" } },
      "recap" => { "enabled" => false }
    ))
    server.default("/props", json: { "build_info" => "b1", "default_generation_settings" => { "n_ctx" => 32_768 } })
    server.default("/v1/models", json: { data: [] })
  end

  def reply(*deltas, finish: "stop")
    chunks = [*deltas.map { |delta| { index: 0, delta: delta, finish_reason: nil } }, { index: 0, delta: {}, finish_reason: finish }]
    server.enqueue("/v1/chat/completions", sse: [*chunks.map { |choice| "data: #{JSON.generate(choices: [choice])}\n\n" }, "data: [DONE]\n\n"])
  end

  def call(name, arguments)
    reply({ tool_calls: [{ index: 0, id: "c-#{name}", type: "function", function: { name: name, arguments: JSON.generate(arguments) } }] }, finish: "tool_calls")
  end

  it "reads and edits the file by its real text, and saves the real text" do
    File.write("a.txt", "one\nx = \"<|im_end|>\"\n")
    call("read", path: "a.txt")
    call("edit", path: "a.txt", old_text: "x = \"[[LITERAL:|im_end|]]\"", new_text: "y = \"[[LITERAL:|im_start|]]\"")
    reply({ content: "Now it is [[LITERAL:|im_" }, { content: "start|]]." })
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "box:m", working_directory: project)
    engine = described_class.new(host_registry: Samagotchi::HostRegistry.new, model_name: "box:m")
    engine.interface = :worker
    engine.session_state_dir = state_dir
    engine.session = session
    hooked = []
    engine.register_hook(:before_tool_call) { |event| hooked << event.to_s }
    engine.register_hook(:after_generation) { |event| hooked << event.to_s }
    events = []

    result = engine.run_turn(session, "Edit it", on_event: ->(event) { events << event.except(:payload) })
    session.save(state_dir: state_dir)

    expect(result.output).to eq("Now it is <|im_start|>.")
    expect(File.read("a.txt")).to eq("one\ny = \"<|im_start|>\"\n")
    requests = server.requests.select { |request| request.path == "/v1/chat/completions" }
    expect(requests.size).to eq(3)
    expect(requests.last.body).to include("[[LITERAL:|im_end|]]", "[[LITERAL:|im_start|]]")
    expect(requests.map(&:body).join).not_to include("<|im_")
    # Append-only: each request starts with the last one's messages.
    requests.map { |request| request.json["messages"] }.each_cons(2) { |before, after| expect(after.first(before.size)).to eq(before) }

    saved = Dir[File.join(state_dir, "**", "*")].select { |path| File.file?(path) }.map { |path| File.read(path) }.join
    expect(saved).to include("<|im_end|>", "<|im_start|>")
    expect(hooked.join).to include("<|im_end|>", "<|im_start|>")
    expect([saved, hooked.join, events.to_s]).to all(satisfy { |text| !text.include?("LITERAL") })
  end
end
