# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "yaml"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/terminal_ui/formatting"
require "samagotchi/memory_bundle/system_bundle"
require_relative "support/fake_provider_server"

# A session on `main:served` (the one model host main's /v1/models lists
# now), end to end through a real Engine, HostRegistry and chat adapter
# against a fake OpenAI-compatible server: each turn's start lists the host,
# a change works as a /model nobody typed, the session keeps `main:served`.
RSpec.describe "Engine on a served model (main:served)" do
  let(:tmp) { File.realpath(Dir.mktmpdir("served-engine")) }
  let(:project) { File.join(tmp, "project").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:server) { FakeProviderServer.new }
  let(:registry) { Samagotchi::HostRegistry.new }
  let(:extra_config) { {} }

  around do |example|
    FakeProviderServer.without_webmock do
      with_config_home(File.join(tmp, "config")) do
        with_env("XDG_STATE_HOME" => File.join(tmp, "state"), "SAMAGOTCHI_DEFAULT_MODEL" => nil,
                 "SAMAGOTCHI_THINKING_LEVEL" => nil) do
          Dir.chdir(project) { example.run }
        end
      end
    end
  ensure
    server.stop
    FileUtils.rm_rf(tmp)
  end

  before do
    server.start
    write_config
    serve_models("inkling-q4")
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:ensure!)
  end

  def write_config
    config = {
      "default" => { "model" => "main:served" },
      "hosts" => { "main" => { "url" => server.base_url, "api" => "openai",
                               "models" => %w[inkling-q4 inkling-q8 qwen-x] } },
      "models" => { "inkling-q8" => { "sampling" => { "temperature" => 0.2 } } }
    }.merge(extra_config)
    path = File.join(tmp, "config", "samagotchi", "config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, YAML.dump(config))
  end

  def with_aliases(aliases)
    path = File.join(tmp, "config", "samagotchi", "config.yml")
    File.write(path, YAML.dump(YAML.safe_load_file(path).merge("model_aliases" => aliases)))
    yield
  end

  def serve_models(*ids) = server.default("/v1/models", json: { "object" => "list", "data" => ids.map { |id| { "id" => id } } })

  def reply = server.enqueue("/v1/chat/completions", sse: FakeProviderServer.fixture("text_stream.sse"))

  def engine = @engine ||= Samagotchi::Engine.new(host_registry: registry, model_name: "main:served")

  def session
    @session ||= Samagotchi::Session.new_session(mode: "assist", model_name: "main:served", working_directory: project).tap do |s|
      engine.store_model!(s)
      engine.session = s
    end
  end

  def turn(prompt = "say ok", events: nil)
    reply
    engine.run_turn(session, prompt, on_event: events ? ->(event) { events << event } : nil)
  end

  def chats = server.requests.select { |request| request.path == "/v1/chat/completions" }.map(&:json)

  def model_lists = server.requests.count { |request| request.path == "/v1/models" }

  def notices(events) = events.select { |e| e[:type] == :hook_notice && e[:hook] == "model" }.map { |e| e[:text] }

  it "sends the listed id, and the session keeps main:served" do
    turn

    expect(chats.last["model"]).to eq("inkling-q4")
    expect(session.model_name).to eq("main:served")
    session.save
    expect(Samagotchi::Session.load(session.id).model_name).to eq("main:served")
    expect(engine.guardrail_model_name).to eq("inkling-q4")
    expect(engine.model_key).to eq("inkling-q4")
  end

  it "sends Splash's real id verbatim (a '/' and a ':' in it), keyed and counted by it" do
    server.default("/v1/models", body: FakeProviderServer.fixture("splash_models.hand-written.json"))
    turn

    expect(chats.last["model"]).to eq("unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL")
    expect(engine.model_key).to eq(Samagotchi::ModelOverlay.key_for("unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL"))
    expect(engine.send(:generation_model_ref, engine.send(:effective_model))).to eq("main:unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL")
  end

  it "pins a served model a before_turn hook switched to, with one listing before the request" do
    on_explicit = Samagotchi::Engine.new(host_registry: registry, model_name: "main:inkling-q8")
    loaded = Samagotchi::Session.new_session(mode: "assist", model_name: "main:inkling-q8", working_directory: project)
    on_explicit.store_model!(loaded)
    on_explicit.session = loaded
    allow(on_explicit.hooks).to receive(:fire).and_wrap_original do |original, event, payload|
      on_explicit.switch_model!("main:served") if event == :before_turn
      original.call(event, payload)
    end
    reply
    on_explicit.run_turn(loaded, "hi")

    expect(chats.last["model"]).to eq("inkling-q4")
    expect(on_explicit.guardrail_model_name).to eq("inkling-q4")
    expect(model_lists).to eq(1)
  end

  it "lists a served model a before_turn hook switched to even when a week-old saved list gave it a pin" do
    Samagotchi::ModelListStore.save("main", %w[inkling-old])
    on_explicit = Samagotchi::Engine.new(host_registry: registry, model_name: "main:inkling-q8")
    loaded = Samagotchi::Session.new_session(mode: "assist", model_name: "main:inkling-q8", working_directory: project)
    on_explicit.store_model!(loaded)
    on_explicit.session = loaded
    allow(on_explicit.hooks).to receive(:fire).and_wrap_original do |original, event, payload|
      on_explicit.switch_model!("main:served") if event == :before_turn
      original.call(event, payload)
    end
    reply
    on_explicit.run_turn(loaded, "hi")

    expect(chats.last["model"]).to eq("inkling-q4")
    expect(model_lists).to eq(1)
  end

  it "builds and loads a session with no request, then lists once per turn start" do
    session
    expect(model_lists).to eq(0)

    turn
    expect(model_lists).to eq(1)
  end

  it "follows a swap at the next turn's start: the id, the settings, the key and one notice" do
    turn
    serve_models("inkling-q8")
    events = []
    turn("again", events: events)
    turn("third", events: events)

    expect(chats.map { |body| body["model"] }).to eq(%w[inkling-q4 inkling-q8 inkling-q8])
    expect(chats[1]["temperature"]).to eq(0.2)
    expect(chats[0]).not_to have_key("temperature")
    expect(notices(events)).to eq(["host main now serves inkling-q8 (was inkling-q4)"])
    expect(engine.model_key).to eq("inkling-q8")
    expect(engine.send(:generation_model_ref, engine.send(:effective_model))).to eq("main:inkling-q8")
    started = events.index { |e| e[:type] == :turn_started }
    expect(events.index { |e| e[:type] == :hook_notice }).to be > started
  end

  describe "what the UIs read (Phase 3: surfaces)" do
    def commands(default_model: "main:served")
      Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: default_model)
    end

    it "names the id it runs on in the session state, /stats, /model and each generation, following a swap" do
      session
      expect(engine.session_state_snapshot[:model_served]).to be_nil
      events = []
      turn(events: events)
      expect(engine.session_state_snapshot).to include(model_name: "main:served", model_served: "inkling-q4")
      expect(engine.served_model_id).to eq("inkling-q4")
      expect(commands.run("/model").output).to start_with("runtime model: main:served → inkling-q4")

      serve_models("inkling-q8")
      turn("again", events: events)
      expect(engine.session_state_snapshot[:model_served]).to eq("inkling-q8")
      # The UIs follow a swap through each generation's requested_model.
      expect(events.select { |e| e[:type] == :generation_completed }.map { |e| e[:requested_model] }).to eq(%w[inkling-q4 inkling-q8])
      stats = engine.stats_snapshot
      expect(stats).to include(served_ref: "main:served", model_served: "inkling-q8")
      expect(Samagotchi::TerminalUI::Formatting.format_session_metrics(stats).lines.first)
        .to eq("model:            main:served (now inkling-q8)\n")
    end

    it "names the id for an alias of main:served and keeps the alias typed" do
      with_aliases("splash" => "main:served") do
        turn
        engine.switch_model!("splash")

        expect([engine.effective_model_name, engine.typed_model_name, engine.effective_model_ref])
          .to eq(%w[main:served splash main:served])
        expect(engine.session_state_snapshot).to include(model_name: "main:served", model_alias: "splash")
        expect(engine.served_model_id).to eq("inkling-q4")
        expect(Samagotchi::ServedRef.stored?(engine.typed_model_name)).to be(false)
      end
    end

    it "names no id for an explicit model" do
      engine.switch_model!("main:inkling-q8")

      expect(engine.session_state_snapshot[:model_served]).to be_nil
      expect(engine.served_model_id).to be_nil
      expect(engine.stats_snapshot).not_to have_key(:model_served)
      expect(commands.run("/model").output).to start_with("runtime model: main:inkling-q8 (")
    end

    it "lists the served row in /models, with an alias of main:served on it and never as an orphan" do
      with_aliases("splash" => "main:served", "gone" => "main:nope") do
        lines = commands.run("/models").output.lines(chomp: true)

        expect(lines.index("  served → inkling-q4 (alias: splash)")).to eq(lines.index { |l| l.start_with?("main (") } + 1)
        expect(lines).to include("  gone -> main:nope")
        expect(lines.grep(/splash ->/)).to be_empty
      end
    end

    # A pin: the registry downcases host names, so this passed before
    # ModelsListing#served_models_line downcased its alias key too.
    context "with a host named in upper case (Main)" do
      let(:extra_config) do
        { "default" => { "model" => "Main:served" }, "model_aliases" => { "splash" => "Main:served" },
          "hosts" => { "Main" => { "url" => server.base_url, "api" => "openai", "models" => %w[inkling-q4] } } }
      end

      it "still shows an alias of Main:served on its served row" do
        @engine = Samagotchi::Engine.new(host_registry: registry, model_name: "Main:served")

        expect(commands(default_model: "Main:served").run("/models").output.lines(chomp: true))
          .to include("  served → inkling-q4 (alias: splash)")
      end
    end

    it "offers no served row in /models for a host listing several models" do
      serve_models("inkling-q4", "inkling-q8")

      expect(commands.run("/models").output).not_to include("served →")
    end
  end

  it "names the resolved model and main:served in the system prompt" do
    turn
    system = chats.last["messages"].first["content"]

    expect(system).to include("Model: this session runs on main:inkling-q4 (main:served: whatever host main serves;")
    expect(system).to include("it changes when the host's model does, or with /model")
  end

  it "fails a turn whose host lists several models, naming them" do
    serve_models("a", "b")
    events = []

    expect { turn(events: events) }.to raise_error(Samagotchi::ServedLookup::Refused)
    expect(events.map { |e| e[:type] }).to include(:turn_started, :turn_failed)
    expect(events.find { |e| e[:type] == :turn_failed }[:message])
      .to eq("host main lists 2 models (a, b); served needs exactly one: pick one with /model")
    expect(chats).to be_empty
  end

  # The ids each listing of the host gives, in order (the last one stays).
  def listings(*lists)
    queue = lists.dup
    allow(registry).to receive(:probe_models) do
      ids = queue.size > 1 ? queue.shift : queue.first
      ids.map { |id| Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {}) }
    end
  end

  it "fails a turn the host refuses mid-turn as not served, naming what it serves now" do
    # Turn 1's start and turn 2's start list q4; the swap lands mid-turn 2.
    listings(%w[inkling-q4], %w[inkling-q4], %w[inkling-q8])
    turn
    server.enqueue("/v1/chat/completions", status: 404, body: FakeProviderServer.fixture("splash_not_served.json"))
    events = []

    failed = nil
    expect { engine.run_turn(session, "again", on_event: ->(e) { events << e }) }
      .to raise_error(Samagotchi::LLM::BadRequest) { |error| failed = error }
    line = "host main no longer serves inkling-q4 (it serves inkling-q8 now): send again to continue on inkling-q8"
    expect(events.find { |e| e[:type] == :turn_failed }[:summary]).to eq(line)
    # The turn's note says it too (chi send --wait, a resumed transcript), from the same one re-list.
    expect(session.messages.last[:content].to_s).to include(line)
    # The one-shot asks for the line again: no second re-list.
    expect(registry).not_to receive(:probe_models)
    expect(engine.failure_summary(failed)).to eq(line)
    RSpec::Mocks.space.proxy_for(registry).reset
    listings(%w[inkling-q8])
    turn("once more")
    expect(chats.last["model"]).to eq("inkling-q8")
  end

  describe "an explicit id the host no longer serves" do
    def engine = @engine ||= Samagotchi::Engine.new(host_registry: registry, model_name: "main:inkling-q4")

    def session
      @session ||= Samagotchi::Session.new_session(mode: "assist", model_name: "main:inkling-q4", working_directory: project).tap do |s|
        engine.store_model!(s)
        engine.session = s
      end
    end

    def refused_turn
      server.enqueue("/v1/chat/completions", status: 404, body: FakeProviderServer.fixture("splash_not_served.json"))
      events = []
      failed = nil
      expect { engine.run_turn(session, "hi", on_event: ->(e) { events << e }) }
        .to raise_error(Samagotchi::LLM::BadRequest) { |error| failed = error }
      [events.find { |e| e[:type] == :turn_failed }[:summary], failed]
    end

    it "names the model the host serves now and how to follow it, switching nothing" do
      serve_models("inkling-q8")
      summary, failed = refused_turn

      expect(summary).to end_with("; host main serves inkling-q8 now: /model main:served follows it")
      expect(chats.map { |chat| chat["model"] }).to eq(%w[inkling-q4])
      expect(session.model_name).to eq("main:inkling-q4")
      # Asked again (the one-shot's line): the same listing.
      lists = model_lists
      expect(engine.failure_summary(failed)).to eq(summary)
      expect(model_lists).to eq(lists)
    end

    it "gives no hint when the listing fails, even with an older saved id" do
      Samagotchi::ModelListStore.save("main", %w[inkling-old])
      server.default("/v1/models", status: 500, body: "boom")
      expect(refused_turn.first).not_to include("/model main:served")
    end

    it "gives no hint when the host lists the refused id itself, or several" do
      serve_models("inkling-q4")
      expect(refused_turn.first).not_to include("/model main:served")

      @engine = @session = nil
      registry.invalidate_served!("main:served")
      serve_models("a", "b")
      expect(refused_turn.first).not_to include("/model main:served")
    end
  end

  describe "a new process with a stale saved list (model_lists.json says q4, the host serves q8)" do
    before { Samagotchi::ModelListStore.save("main", %w[inkling-q4]) }

    it "builds and loads with no request, keyed on q4, then the first turn follows q8 with a notice" do
      serve_models("inkling-q8")
      session
      expect(model_lists).to eq(0)
      expect(engine.model_key).to eq("inkling-q4")

      events = []
      turn(events: events)

      expect(chats.last["model"]).to eq("inkling-q8")
      expect(engine.model_key).to eq("inkling-q8")
      expect(notices(events)).to eq(["host main now serves inkling-q8 (was inkling-q4)"])
    end
  end

  it "builds with an empty state dir and the host down, and the turn fails with the host-down line" do
    server.stop
    built = Samagotchi::Engine.new(host_registry: registry, model_name: "main:served")
    loaded = Samagotchi::Session.new_session(mode: "assist", model_name: "main:served", working_directory: project)
    built.store_model!(loaded)
    built.session = loaded
    events = []

    expect { built.run_turn(loaded, "hi", on_event: ->(e) { events << e }) }.to raise_error(Samagotchi::LLM::ProviderError)
    expect(events.find { |e| e[:type] == :turn_failed }[:summary]).to start_with("can't reach host main")
  end

  it "keeps the turn on its pinned id when a side ask re-lists the host mid-turn" do
    # Turn 2's start lists q4; a side ask's forced listing after it (the
    # toolkit suggestion's settle waits on a System 1 ask that may re-list)
    # finds q8.
    listings(%w[inkling-q4], %w[inkling-q4], %w[inkling-q8])
    turn
    allow(engine.instance_variable_get(:@toolkit_suggestion)).to receive(:settle).and_wrap_original do |original, *args|
      registry.refresh_served!("main:served", max_age: 0)
      original.call(*args)
    end
    turn("again")

    expect(chats.last["model"]).to eq("inkling-q4")
    expect(chats.last).not_to have_key("temperature")
    expect(chats.last["messages"].first["content"]).to include("runs on main:inkling-q4")
    expect(engine.guardrail_model_name).to eq("inkling-q4")
    expect(registry.cached_served_id("main:served")).to eq("inkling-q8")

    turn("third")
    expect(chats.last["model"]).to eq("inkling-q8")
  end

  it "seeds the pin on /model main:served (no \"was\" notice on the next turn)" do
    Samagotchi::ModelListStore.save("main", %w[inkling-q4])
    session
    engine.switch_model!("main:inkling-q8")
    engine.switch_model!("main:served")
    events = []
    turn(events: events)

    expect(chats.last["model"]).to eq("inkling-q4")
    expect(notices(events)).to be_empty
  end

  it "keeps a given profile across a served change" do
    given = Samagotchi::Engine.new(host_registry: registry, model_name: "main:served", profile: "gemma4")
    given.send(:follow_served!)
    serve_models("inkling-q8")
    given.send(:follow_served!)

    expect(given.profile.name).to eq("gemma4")
  end

  describe "a served change in a session with its own thinking and budget" do
    let(:given) { Samagotchi::Engine.new(host_registry: registry, model_name: "main:served") }
    let(:own_session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "main:served", working_directory: project).tap do |made|
        made.thinking = :minimal
        made.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)
      end
    end
    let(:said) { [] }

    def serve_small(id, **fields)
      server.default("/v1/models", json: { "data" => [{ "id" => id, "reasoning" => { "supported_efforts" => %w[low high] } }
        .merge(fields.transform_keys(&:to_s))] })
    end

    def follow(*served)
      given.session = own_session
      given.subscribe(observer: ->(event) { said << event[:text] if event[:type] == :hook_notice })
      served.each do |serve|
        serve.call
        given.send(:follow_served!)
      end
    end

    it "says the smaller window once a change, and leaves the settings and the file alone" do
      allow(own_session).to receive(:save)
      q4 = -> { serve_models("inkling-q4") }
      q8 = -> { serve_small("inkling-q8", context_length: 128_000) }
      follow(q4, q8, q8, q4, q8)

      line = "inkling-q8's window is 128K: your budget 200K stays, but the window is the limit"
      expect(said).to eq([line, line])
      expect([own_session.thinking, own_session.llm_context.budget_tokens]).to eq([:minimal, 200_000])
      expect(own_session).not_to have_received(:save)
    end

    it "says nothing of a window it doesn't know, or on the first id a worker learns" do
      follow(-> { serve_small("inkling-q4", context_length: 128_000) }, -> { serve_small("inkling-q8") })

      expect(said).to be_empty
    end
  end

  it "announces when the newly served model is listed as text-only" do
    given = Samagotchi::Engine.new(host_registry: registry, model_name: "main:served")
    given.send(:follow_served!)
    loaded = Samagotchi::Session.new_session(mode: "assist", model_name: "main:served", working_directory: project)
    loaded.messages = [{ role: "user", content: "look", images: [{ name: "one.png" }] }]
    given.session = loaded
    allow(given).to receive(:announce_model_switch_effects)
    allow(loaded).to receive(:save)
    server.default("/v1/models", json: { "data" => [{ "id" => "inkling-q8", "input_modalities" => ["text"] }] })

    given.send(:follow_served!)

    expect(given).to have_received(:announce_model_switch_effects).with(
      [a_string_including("inkling-q8 can't see images", "the 1 image in this conversation")]
    )
  end

  describe "images a served model's provider refused" do
    let(:said) { [] }

    def refused_on_a
      session.messages = [{ role: "user", content: "look", images: [{ name: "one.png" }] }]
      serve_models("a")
      engine.send(:follow_served!)
      engine.instance_variable_get(:@vision_refusals).remember("main:a", at: Time.new(2026, 12, 22, 0, 58))
      engine.subscribe(observer: ->(event) { said << event[:text] if event[:type] == :hook_notice })
    end

    def follow(id, **fields)
      server.default("/v1/models", json: { "data" => [{ "id" => id }.merge(fields.transform_keys(&:to_s))] })
      engine.send(:follow_served!)
    end

    it "says nothing when the host moves on to a text-only model: they were text lines already" do
      refused_on_a
      follow("b", input_modalities: ["text"])

      expect(said).to be_empty
    end

    it "says it when the host comes back to the refused model, which is still held against it" do
      refused_on_a
      follow("c")
      expect(said).to be_empty
      follow("a")

      expect(said).to eq(["a can't see images (the provider refused images (00:58; /model main:served tries again)): " \
                          "the 1 image in this conversation will be sent as text lines saying 'not sent'."])
      expect(engine.turn_vision(session)).not_to be_sendable
    end
  end

  describe "on an api: anthropic host (Splash's /v1/messages: reasoning_history all)" do
    let(:extra_config) do
      { "hosts" => { "main" => { "url" => server.base_url, "api" => "openai" },
                     "msg" => { "url" => server.root_url, "api" => "anthropic", "remote" => false } } }
    end

    def messages_reply(name) = server.enqueue("/v1/messages", sse: FakeProviderServer.fixture(name, api: "anthropic"))

    def second_turn_messages(model)
      engine = Samagotchi::Engine.new(host_registry: Samagotchi::HostRegistry.new, model_name: model)
      session = Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: project)
      engine.store_model!(session)
      engine.session = session
      messages_reply("splash_thinking_stream.sse")
      engine.run_turn(session, "think first")
      yield engine
      messages_reply("text_stream.hand-written.sse")
      engine.run_turn(session, "again")
      server.requests.reverse.find { |request| request.path == "/v1/messages" }.json
    end

    it "replays the earlier thinking after a served change exactly as after /model" do
      serve_models("inkling-q4")
      served = second_turn_messages("msg:served") { serve_models("inkling-q8") }
      switched = second_turn_messages("msg:inkling-q4") { |engine| engine.switch_model!("msg:inkling-q8") }

      expect(served["model"]).to eq("inkling-q8")
      expect(switched["model"]).to eq("inkling-q8")
      expect(served["messages"]).to eq(switched["messages"])
      expect(JSON.generate(served["messages"])).to include("thinking")
    end
  end
end
