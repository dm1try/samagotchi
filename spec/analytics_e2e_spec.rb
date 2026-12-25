# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require "spec_helper"
require "support/fake_provider_server"
require "support/test_backend"

# A realistic two-chunk generation, each chunk with the server's counts so far
# (as vLLM's continuous usage streams them), through the real ChatLoop ->
# Engine#run_turn -> SessionObserver -> SessionMetrics path rather than
# hand-fed events.
RSpec.describe "SessionMetrics end-to-end (real ChatLoop flow)" do
  let(:server) do
    FakeProviderServer.start.tap do |server|
      chunks = [["hello", 7], [" world", 9]].map do |text, tokens|
        { choices: [{ index: 0, delta: { content: text } }], usage: { prompt_tokens: 42, completion_tokens: tokens } }
      end
      server.default(FakeProviderServer::CHAT_PATH, sse: [*chunks.map { |chunk| FakeProviderServer.sse_event(JSON.generate(chunk)) },
                                                          FakeProviderServer.sse_event("[DONE]")])
    end
  end

  around { |example| FakeProviderServer.without_webmock { example.run } }

  after { server.stop }

  def new_engine = Samagotchi::Engine.new(host_registry: server_registry(server), model_name: "gemma4")

  around do |example|
    @xdg = Dir.mktmpdir
    original_xdg = ENV["XDG_STATE_HOME"]
    original_model = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    ENV["XDG_STATE_HOME"] = @xdg
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "gemma4"
    example.run
    ENV["XDG_STATE_HOME"] = original_xdg
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original_model
  end

  it "captures server-reported tokens through a full run_turn" do
    engine = new_engine
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: Dir.pwd)

    engine.run_turn(session, "hi")

    snap = engine.metrics.snapshot
    # Single generation: the per-generation MAX of prompt_tokens (42) and of
    # completion_tokens (9).
    expect(snap[:turns]).to eq(1)
    expect(snap[:tokens]).to include(prompt_sum: 42, completion_sum: 9, source: "server")
    expect(snap[:tool_calls_total]).to eq(0)
  end

  it "persists the analytics summary next to the session file" do
    engine = new_engine
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: Dir.pwd)

    engine.run_turn(session, "hi")

    dir = Samagotchi::Session.session_dir(session.id)
    path = File.join(dir, "analytics.json")
    expect(File.exist?(path)).to be(true)

    written = JSON.parse(File.read(path))
    expect(written["tokens"]).to include("prompt_sum" => 42, "completion_sum" => 9, "source" => "server")
    expect(written["turn_records"]).to include(hash_including("status" => "completed"))
    expect(written["active_turn"]).to be_nil
  end

  # A worker woken after an idle exit has run no turn: the attached status
  # line's ctx comes from the saved context.
  it "gives a new engine's status line the saved context before its first turn" do
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: Dir.pwd)
    new_engine.run_turn(session, "hi")

    woken = new_engine
    expect(woken.session_state_snapshot[:context_status]).to be_nil
    woken.session = session

    snap = woken.session_state_snapshot
    window = snap.dig(:metrics, :context, :window_tokens)
    expect(snap.dig(:metrics, :context, :used_tokens)).to eq(51)
    expect(snap[:context_status]).to include(est_pct: 51 * 100.0 / window)
  end

  it "persists into the engine's session state dir, not the default one" do
    engine = new_engine
    engine.session_state_dir = state_dir = File.join(@xdg, "elsewhere")
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: Dir.pwd)

    engine.run_turn(session, "hi")

    expect(File).to exist(File.join(state_dir, session.id, "analytics.json"))
    expect(File).not_to exist(File.join(Samagotchi::Session.session_dir(session.id), "analytics.json"))
  end
end
