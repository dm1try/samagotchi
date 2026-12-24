# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_commands"
require "samagotchi/session_manager"
require "samagotchi/turn_flow"
require "samagotchi/memory_bundle/installer"

# The shipped btw bundle (lib/samagotchi/bundles/btw): /btw <question> as a
# card, updated in place with the answer; /btw keep <id> forks a child.
RSpec.describe "The btw bundle" do
  let(:shipped) { File.expand_path("../../../lib/samagotchi/bundles/btw", __dir__) }
  let(:tmpdir) { Dir.mktmpdir("btw-") }
  let(:system_dir) { Samagotchi::MemoryPaths.system_dir }
  let(:state_dir) { File.join(tmpdir, "sessions") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:settings) { {} }
  let(:engine) { Samagotchi::Engine.new(client: client).tap { |e| e.session_state_dir = state_dir } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir).tap do |s|
      s.messages = [{ role: "user", content: "rename foo" }, { role: "model", content: "renamed to bar" }]
      s.save(state_dir: state_dir)
    end
  end
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                    default_model: "Gemma-4B-it", registry: engine.command_registry)
  end
  let(:cards) { [] }
  let(:asked) { [] }
  let(:answer) { "It was renamed to bar." }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    saved = ENV.to_h.slice("SAMAGOTCHI_DEFAULT_MODEL", "XDG_STATE_HOME")
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    ENV["XDG_STATE_HOME"] = File.join(tmpdir, "state")
    example.run
  ensure
    %w[SAMAGOTCHI_DEFAULT_MODEL XDG_STATE_HOME].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
  end

  before do
    FileUtils.mkdir_p(system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow_any_instance_of(Samagotchi::ExtensionLoad).to receive(:bundle_settings).and_return("btw" => settings)
    allow(Process).to receive(:spawn).and_return(12_345)
    @installer = Samagotchi::MemoryBundle::Installer.new(source: shipped, name: "btw", scope: "system", strict: true)
    @installer.run
    engine.session = session
    engine.subscribe(observer: ->(e) { cards << e if e[:type] == :card })
    allow(engine).to receive(:ask_side_model) do |request, **options|
      asked << [request, options]
      raise answer if answer.is_a?(Exception)

      answer
    end
  end

  after do
    FileUtils.rm_rf(tmpdir)
  end

  def btw(line) = engine.running_anytime { commands.run(line) }

  it "installs cleanly, as an anytime command" do
    expect(@installer.warnings).to be_empty
    entry = engine.command_registry.lookup("/btw why?")
    expect([entry.name, entry.anytime, entry.source]).to eq(["/btw", true, "btw"])
  end

  it "installs no memory, so the prompt's memory index gets no line from it" do
    expect(File.exist?(File.join(system_dir, "btw.md"))).to be(false)
    index = File.join(system_dir, "index.md")
    expect(File.exist?(index) ? File.read(index) : "").not_to include("**btw**")
  end

  it "shows thinking… at once, then the answer in the same card, and changes nothing in the session" do
    before = Marshal.load(Marshal.dump(session.messages))

    expect(btw("/btw what did we rename?").output).to be_nil

    expect(cards.size).to eq(2)
    thinking, done = cards
    expect(thinking).to include(title: "btw: what did we rename?", body: "thinking…", actions: [], anytime: true)
    expect(done[:id]).to eq(thinking[:id])
    expect(done[:body]).to eq("It was renamed to bar.")
    keep_id = thinking[:id].delete_prefix("btw-")
    expect(done[:actions]).to eq([{ label: "Keep as session", command: "/btw keep #{keep_id}" }])
    request, = asked.first
    expect(request.last[:content]).to include("User: rename foo", "Assistant: renamed to bar", "what did we rename?")
    expect(session.messages).to eq(before)
  end

  it "notes a one-shot's mid-turn question is about the conversation before the turn" do
    allow(engine).to receive(:turn_running?).and_return(true)
    btw("/btw q")
    expect(cards.map { |c| c[:body] }).to all(end_with("(About the conversation before the running turn.)"))
  end

  context "with settings" do
    let(:settings) { { "max_tokens" => 200, "timeout" => "30" } }

    it "passes max_tokens and timeout" do
      btw("/btw q")
      expect(asked.first.last).to include(max_tokens: 200, timeout: 30.0)
    end
  end

  context "when the model fails" do
    let(:answer) { Samagotchi::IdleClient::SummarizeError.new("connection refused") }

    it "says so on the card, with no action" do
      btw("/btw q")
      expect(cards.last).to include(level: :warn, body: "No answer: connection refused", actions: [])
    end
  end

  it "keeps an answer as a child session: the conversation, the question and the answer" do
    btw("/btw what did we rename?")
    keep = cards.last[:actions].first[:command]

    expect(btw(keep).output).to be_nil

    child = Samagotchi::SessionManager.children_of(session.id, state_dir: state_dir).first
    loaded = Samagotchi::Session.load(child.id, state_dir: state_dir)
    expect(loaded.messages.map { |m| [m[:role], m[:content]] }).to eq(
      [["user", "rename foo"], ["model", "renamed to bar"], ["user", "what did we rename?"], ["model", "It was renamed to bar."]]
    )
    expect(loaded).to have_attributes(parent_id: session.id, status: "idle", first_preview: "btw: what did we rename?")
    expect(cards[-2]).to include(actions: [], body: "It was renamed to bar.")
    expect(cards.last[:title]).to eq("kept as #{child.short_id}")
    expect(btw(keep).output).to eq("btw keep #{keep.split.last}: already kept as session #{child.id}")
  end

  describe "about one answer (chi web's Ask aside: /btw about <turn id>, a newline, the question)" do
    let(:older) { "11111111-2222-4333-8444-555555555555" }
    let(:newer) { "21111111-2222-4333-8444-555555555555" }

    before do
      session.messages = [
        { role: "user", content: "rename foo", turn_id: older },
        { role: "model", content: "<think>hm</think>\n\n## **Renamed** to `bar`.\nTwo files." },
        { role: "user", content: "and baz?", turn_id: newer }, { role: "model", content: "renamed to qux" }
      ]
    end

    it "asks with the conversation up to that answer, and names it in the card" do
      expect(btw("/btw about #{older}\nwhy bar?").output).to be_nil

      prompt = asked.first.first.last[:content]
      expect(prompt).to include("Two files.")
      expect(prompt).not_to include("qux")
      expect(prompt).to end_with("The question is about the last answer above.\n\nwhy bar?")
      expect(cards.map { |c| [c[:title], c[:body]] }).to eq([
        ["btw: why bar?", "About: “Renamed to bar.”\n\nthinking…"],
        ["btw: why bar?", "About: “Renamed to bar.”\n\nIt was renamed to bar."]
      ])
    end

    it "keeps the whole question in the card when the title cuts it, with no answer too" do
      question = "why #{"very " * 20}long?\nAnd a second line."
      btw("/btw about #{older}\n#{question}")
      expect(cards.map { |c| c[:body] }).to all(start_with("#{question}\n\nAbout: “Renamed to bar.”\n\n"))

      allow(engine).to receive(:ask_side_model).and_raise(Samagotchi::IdleClient::SummarizeError.new("refused"))
      btw("/btw about #{older}\n#{question}")
      expect(cards.last[:body]).to eq("#{question}\n\nAbout: “Renamed to bar.”\n\nNo answer: refused")
    end

    it "keeps as a session up to that answer, read again then" do
      btw("/btw about #{older}\nwhy bar?")
      session.messages[1][:content] = "Renamed (edited since)."
      btw(cards.last[:actions].first[:command])

      child = Samagotchi::SessionManager.children_of(session.id, state_dir: state_dir).first
      expect(Samagotchi::Session.load(child.id, state_dir: state_dir).messages.map { |m| m[:content] })
        .to eq(["rename foo", "Renamed (edited since).", "why bar?", "It was renamed to bar."])
      expect(cards[-2]).to include(actions: [], body: "About: “Renamed to bar.”\n\nIt was renamed to bar.")
    end

    it "says so when the answer is gone, asking nothing" do
      gone = btw("/btw about 31111111-2222-4333-8444-555555555555\nwhy?")
      expect(gone.output).to eq("/btw: that answer is no longer in this conversation")
      expect([cards, asked]).to eq([[], []])
    end

    it "leaves a typed question that starts with about as it is" do
      ["about caching, why?", "about #{older} why?", "about #{older[0, 8]}\nwhy?"].each do |typed|
        btw("/btw #{typed}")
        expect(asked.last.first.last[:content]).to include("qux").and end_with("\n\n#{typed}")
      end
    end
  end

  it "says expired for an answer it no longer holds, and keeps only the last 10" do
    expect(btw("/btw keep abcd1234").output).to start_with("btw keep abcd1234: expired")

    11.times { |i| btw("/btw q#{i}") }
    first = cards.find { |c| c[:title] == "btw: q0" && c[:actions].any? }[:actions].first[:command]
    second = cards.find { |c| c[:title] == "btw: q1" && c[:actions].any? }[:actions].first[:command]
    expect(btw(first).output).to include("expired")
    expect(btw(second).output).to be_nil
  end

  it "shows a usage line without a question" do
    expect(btw("/btw").output).to start_with("usage: /btw <question>")
  end
end
