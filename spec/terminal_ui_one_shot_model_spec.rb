# frozen_string_literal: true

require "json"
require "tmpdir"
require "yaml"
require "samagotchi/terminal_ui"
require "samagotchi/memory_bundle/system_bundle"
require_relative "support/fake_provider_server"

# `chi -p … --non-interactive --model X`, a whole run against a fake host:
# what the turn runs with, what the session file keeps, what stderr says.
RSpec.describe Samagotchi::TerminalUI, "one-shot --model" do
  let(:tmp) { File.realpath(Dir.mktmpdir("one-shot-model")) }
  let(:server) { FakeProviderServer.new }
  let(:small) { { "id" => "small", "context_length" => 128_000, "reasoning" => { "supported_efforts" => %w[low high] } } }

  around do |example|
    FakeProviderServer.without_webmock do
      with_config_home(File.join(tmp, "config")) do
        with_env("XDG_STATE_HOME" => File.join(tmp, "state"), "SAMAGOTCHI_DEFAULT_MODEL" => nil, "SAMAGOTCHI_THINKING_LEVEL" => nil) do
          Dir.chdir(tmp) { example.run }
        end
      end
    end
  ensure
    server.stop
    FileUtils.rm_rf(tmp)
  end

  before do
    server.start
    server.default("/v1/models", json: { "object" => "list", "data" => [{ "id" => "big" }, small] })
    path = File.join(tmp, "config", "samagotchi", "config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, YAML.dump("default" => { "model" => "main:big" },
                               "hosts" => { "main" => { "url" => server.base_url, "api" => "openai" } }))
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:ensure!)
  end

  def saved_session(**fields)
    Samagotchi::Session.new_session(mode: "assist", model_name: "main:big", working_directory: tmp).tap do |session|
      session.thinking = :xhigh
      session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)
      fields.each { |name, value| session.public_send(:"#{name}=", value) }
      session.save
    end
  end

  def one_shot(prompt = "hi", **options)
    server.enqueue("/v1/chat/completions", sse: FakeProviderServer.fixture("text_stream.sse"))
    described_class.new(prompt: prompt, host_registry: Samagotchi::HostRegistry.new, **options)
  end

  def stderr_of
    original = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = original
  end

  def reload(session) = Samagotchi::Session.load(session.id)
  def own(session) = [session.thinking, session.llm_context&.budget_tokens]
  def cards(session) = Samagotchi::Bridge::CardStore.saved(Samagotchi::Session.session_dir(session.id))
  def chats = server.requests.select { |request| request.path == "/v1/chat/completions" }.map(&:json)

  it "fits a resumed session's settings for this run only: the turn uses them, the file and the conversation don't change" do
    session = saved_session
    ui = one_shot(session_id: session.id, model_name: "main:small")
    during = nil
    ui.engine.subscribe(observer: lambda { |event|
      next unless event[:type] == :turn_started

      during = [ui.engine.turn_thinking, ui.engine.llm_context_explained.resolved.budget_tokens,
                ui.engine.session_state_snapshot[:llm_context][:budget_tokens]]
    })

    said = stderr_of { expect(ui.run).to be_nil }

    expect(during).to eq([:high, 128_000, 128_000])
    expect(chats.last).to include("model" => "small", "reasoning_effort" => "high")
    expect(said.lines.map(&:chomp)).to include("model> xhigh isn't offered by main:small; your thinking xhigh becomes high (this run only)",
                                               "model> your budget 200K becomes 128K, main:small's window (this run only)")
    kept = reload(session)
    expect(kept.messages.size).to be > 1
    expect([kept.model_name, *own(kept)]).to eq(["main:big", :xhigh, 200_000])
    expect(cards(session).map { |entry| entry[:hook] }).not_to include("model")
  end

  it "leaves a resumed session's settings alone for a command, which saves only what it sets" do
    session = saved_session
    said = stderr_of { one_shot("/llm-context apply turn_end", session_id: session.id, model_name: "main:small").run }

    expect(said).not_to include("this run only")
    expect(own(reload(session))).to eq([:xhigh, 200_000])
    expect(reload(session).llm_context.apply).to eq(:turn_end)
  end

  ["/llm-context apply turn_end", "/thinking low", "/reasoning-history all", "/toolkit lean"].each do |line|
    it "keeps a resumed session's model when #{line} saves its own value" do
      session = saved_session(model_typed: "big-alias")
      surface = instance_double(Samagotchi::TerminalUI::PlainSurface, commit: nil)
      stderr_of { expect(one_shot(line, session_id: session.id, model_name: "main:small", surface: surface).run).to be_nil }

      kept = reload(session)
      expect([kept.model_name, kept.model_typed]).to eq(["main:big", "big-alias"])
      set = [kept.llm_context.apply, kept.thinking, kept.reasoning_history, kept.toolkit&.name]
      expect(set).not_to eq([nil, :xhigh, nil, nil])
    end
  end

  it "saves the model a /model names, over the run's own" do
    session = saved_session
    surface = instance_double(Samagotchi::TerminalUI::PlainSurface, commit: nil)
    stderr_of { one_shot("/model main:other", session_id: session.id, model_name: "main:small", surface: surface).run }

    expect(reload(session).model_name).to eq("main:other")
  end

  it "still saves and announces the fitted settings of a new session" do
    ui = one_shot(model_name: "main:small", thinking: "xhigh", llm_context: { budget_tokens: "200k" })
    said = stderr_of { ui.run }

    session = reload(ui.engine.session)
    expect(own(session)).to eq([:high, 128_000])
    expect(said).to include("your budget 200K becomes 128K")
    expect(said).not_to include("this run only")
    expect(cards(session).filter_map { |entry| entry[:text] if entry[:hook] == "model" }.size).to eq(2)
  end

  describe "a /model command" do
    let(:session) { saved_session(messages: [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]) }

    def command(line)
      out = StringIO.new
      surface = instance_double(Samagotchi::TerminalUI::PlainSurface)
      allow(surface).to receive(:commit) { |text| out.puts(text) }
      said = stderr_of { one_shot(line, session_id: session.id, surface: surface).run }
      [out.string, said.lines.map(&:chomp).grep(/\Amodel>/)]
    end

    it "says what the switch changed on stderr and in the conversation, not in the reply" do
      reply, said = command("/model main:small")

      changes = ["xhigh isn't offered by main:small; your thinking xhigh becomes high", "your budget 200K becomes 128K, main:small's window"]
      expect(reply).to eq("runtime model set to main:small; thinking: high (session)\n")
      expect(said).to match([start_with("model> main:big → main:small"), *changes.map { |line| "model> #{line}" }])
      expect(cards(session).filter_map { |entry| entry[:text] if entry[:hook] == "model" }).to include(*changes)
      expect([reload(session).model_name, *own(reload(session))]).to eq(["main:small", :high, 128_000])
    end

    it "gives a failed one's reason once, in the reply" do
      reply, said = command("/model nosuch:org/model")

      expect(reply).to include("unknown host 'nosuch'")
      expect(said).to be_empty
    end
  end

  it "warns once that a new session's named model isn't on its host's list" do
    Samagotchi::ModelListStore.save("main", %w[big small])

    expect(stderr_of { one_shot(model_name: "main:smal").run }.scan("chi: warning: host 'main' doesn't list model 'smal'").size).to eq(1)
    expect(stderr_of { one_shot.run }).not_to include("chi: warning")
    expect(stderr_of { one_shot(model_name: "main:small").run }).not_to include("chi: warning")
  end

  ["hi", "/thinking"].each do |prompt|
    it "warns once that a resumed session's --model isn't on its host's list (#{prompt})" do
      Samagotchi::ModelListStore.save("main", %w[big small])
      surface = instance_double(Samagotchi::TerminalUI::PlainSurface, commit: nil)
      run = ->(model) { stderr_of { one_shot(prompt, session_id: saved_session.id, model_name: model, surface: surface).run } }

      expect(run.call("main:smal").scan("chi: warning: host 'main' doesn't list model 'smal'").size).to eq(1)
      expect(run.call("main:small")).not_to include("chi: warning")
      expect(run.call(nil)).not_to include("chi: warning")
    end
  end
end
