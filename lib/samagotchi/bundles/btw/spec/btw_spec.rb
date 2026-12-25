# frozen_string_literal: true

require "samagotchi/testing/rspec"

# The btw plugin (lib/samagotchi/bundles/btw) through the bundle test kit:
# /btw <question> as a card, updated in place with the answer; /btw keep <id>
# forks a child session (what chi saves of a fork is core's own spec).
RSpec.describe "The btw bundle", :bundle do
  let(:settings) { {} }
  let(:bundle) do
    load_bundle(File.expand_path("..", __dir__), settings: settings,
                                                 host: { messages: [{ role: "user", content: "rename foo" }, { role: "model", content: "renamed to bar" }] })
  end
  let(:answer) { "It was renamed to bar." }

  # One /btw line, the model answering +reply+ if it is asked.
  def btw(line, reply: answer)
    bundle.model_answers.clear
    bundle.model_answers << reply
    bundle.command(line)
  end

  def cards = bundle.cards

  # What the last side request asked.
  def asked = bundle.model_requests.last.request.last[:content]

  # The command of the last card's button.
  def button = cards.last[:actions].first[:command]

  it "installs cleanly, as an anytime command" do
    installed = bundle.install

    expect([installed.warnings, installed.plugin_failures, installed.hook_failures]).to all(be_empty)
    expect(installed.registered.commands.map { |command| [command.name, command.anytime] }).to eq([["/btw", true]])
  end

  it "installs no memory, so the prompt's memory index gets no line from it" do
    bundle.install

    index = File.join(sandbox.memory_dir, "index.md")
    expect(File.exist?(File.join(sandbox.memory_dir, "btw.md"))).to be(false)
    expect(File.exist?(index) ? File.read(index) : "").not_to include("**btw**")
  end

  it "shows thinking… at once, then the answer in the same card, and changes nothing in the session" do
    expect(btw("/btw what did we rename?")).to be_nil

    expect(cards.size).to eq(2)
    thinking, done = cards
    expect(thinking).to include(title: "btw: what did we rename?", body: "thinking…", actions: [])
    expect(done[:id]).to eq(thinking[:id])
    expect(done[:body]).to eq("It was renamed to bar.")
    expect(done[:actions]).to eq([{ label: "Keep as session", command: "/btw keep #{thinking[:id].delete_prefix("btw-")}" }])
    expect(asked).to include("User: rename foo", "Assistant: renamed to bar", "what did we rename?")
    expect(bundle.ctx.messages.map { |message| message[:content] }).to eq(["rename foo", "renamed to bar"])
    expect([bundle.steers, bundle.sessions.calls]).to all(be_empty)
  end

  it "notes a one-shot's mid-turn question is about the conversation before the turn" do
    bundle.set(messages_partial: true)
    btw("/btw q")
    expect(cards.map { |card| card[:body] }).to all(end_with("(About the conversation before the running turn.)"))
  end

  context "with settings" do
    let(:settings) { { "max_tokens" => 200, "timeout" => "30" } }

    it "passes max_tokens and timeout" do
      btw("/btw q")
      expect(bundle.model_requests.last).to have_attributes(max_tokens: 200, timeout: 30.0)
    end
  end

  it "says so on the card when the model fails, with no action" do
    btw("/btw q", reply: Samagotchi::Plugin::ModelError.new("connection refused"))
    expect(cards.last).to include(level: :warn, body: "No answer: connection refused", actions: [])
  end

  it "keeps an answer as a child session: the conversation, the question and the answer" do
    btw("/btw what did we rename?")
    keep = button

    expect(btw(keep)).to be_nil

    expect(bundle.sessions.calls_to(:fork).size).to eq(1)
    fork = bundle.sessions.calls_to(:fork).first.options
    expect(fork[:messages].map { |message| [message[:role], message[:content]] }).to eq(
      [["user", "rename foo"], ["model", "renamed to bar"], ["user", "what did we rename?"], ["model", "It was renamed to bar."]]
    )
    expect(fork).to include(title: "btw: what did we rename?", prompt: nil)
    expect(cards[-2]).to include(actions: [], body: "It was renamed to bar.")
    expect(cards.last[:title]).to eq("kept as fork-1")
    expect(btw(keep)).to eq("btw keep #{keep.split.last}: already kept as session fork-1")
    expect(bundle.sessions.calls_to(:fork).size).to eq(1)
  end

  describe "about one answer (chi web's Ask aside: /btw about <turn id>, a newline, the question)" do
    let(:older) { "11111111-2222-4333-8444-555555555555" }
    let(:newer) { "21111111-2222-4333-8444-555555555555" }

    def conversation(first_answer = "<think>hm</think>\n\n## **Renamed** to `bar`.\nTwo files.")
      [{ role: "user", content: "rename foo", turn_id: older }, { role: "model", content: first_answer },
       { role: "user", content: "and baz?", turn_id: newer }, { role: "model", content: "renamed to qux" }]
    end

    before { bundle.set(messages: conversation) }

    it "asks with the conversation up to that answer, and names it in the card" do
      expect(btw("/btw about #{older}\nwhy bar?")).to be_nil

      expect(asked).to include("Two files.")
      expect(asked).not_to include("qux")
      expect(asked).to end_with("The question is about the last answer above.\n\nwhy bar?")
      expect(cards.map { |card| [card[:title], card[:body]] }).to eq([
        ["btw: why bar?", "About: “Renamed to bar.”\n\nthinking…"],
        ["btw: why bar?", "About: “Renamed to bar.”\n\nIt was renamed to bar."]
      ])
    end

    it "keeps the whole question in the card when the title cuts it, with no answer too" do
      question = "why #{"very " * 20}long?\nAnd a second line."
      btw("/btw about #{older}\n#{question}")
      expect(cards.map { |card| card[:body] }).to all(start_with("#{question}\n\nAbout: “Renamed to bar.”\n\n"))

      btw("/btw about #{older}\n#{question}", reply: Samagotchi::Plugin::ModelError.new("refused"))
      expect(cards.last[:body]).to eq("#{question}\n\nAbout: “Renamed to bar.”\n\nNo answer: refused")
    end

    it "keeps as a session up to that answer, read again then" do
      btw("/btw about #{older}\nwhy bar?")
      bundle.set(messages: conversation("Renamed (edited since)."))
      btw(button)

      expect(bundle.sessions.calls_to(:fork).first.options[:messages].map { |message| message[:content] })
        .to eq(["rename foo", "Renamed (edited since).", "why bar?", "It was renamed to bar."])
      expect(cards[-2]).to include(actions: [], body: "About: “Renamed to bar.”\n\nIt was renamed to bar.")
    end

    it "says so when the answer is gone, asking nothing" do
      expect { btw("/btw about 31111111-2222-4333-8444-555555555555\nwhy?") }
        .to raise_error(Samagotchi::Plugin::CommandError, "that answer is no longer in this conversation")
      expect([cards, bundle.model_requests]).to eq([[], []])
    end

    it "leaves a typed question that starts with about as it is" do
      ["about caching, why?", "about #{older} why?", "about #{older[0, 8]}\nwhy?"].each do |typed|
        btw("/btw #{typed}")
        expect(asked).to include("qux").and end_with("\n\n#{typed}")
      end
    end
  end

  it "says expired for an answer it no longer holds, and keeps only the last 10" do
    expect(btw("/btw keep abcd1234")).to start_with("btw keep abcd1234: expired")

    buttons = Array.new(11) do |i|
      btw("/btw q#{i}")
      button
    end
    expect(btw(buttons[0])).to include("expired")
    expect(btw(buttons[1])).to be_nil
  end

  it "shows a usage line without a question" do
    expect(btw("/btw")).to start_with("usage: /btw <question>")
  end
end
