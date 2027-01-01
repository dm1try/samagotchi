# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "samagotchi/archive_store"
require "samagotchi/forwarded_turn"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/tools/peers"
require "samagotchi/tools/forward"
require "samagotchi/turn_context"

# forward over a temp state dir: the delivery, the spawn and the restart are
# SessionManager's, stubbed here (spec/session_manager/ has their own specs).
RSpec.describe Samagotchi::Tools::Forward do
  let(:tmpdir) { File.realpath(Dir.mktmpdir("forward")) }
  let(:state_dir) { File.join(tmpdir, "sessions") }
  let(:hub) { make("hub") }
  let(:coffee) { make("coffee_assistant") }
  let(:counter) { described_class::Count.new }
  let(:cancelled) { [false] }
  let(:peers) { make_peers }
  let(:deliveries) { [] }
  let(:spawns) { [] }
  let(:restarts) { [] }
  let(:manager) { Samagotchi::SessionManager }
  let(:go) { "Nothing comes back here: tell your user where it went." }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  before do
    accept
    allow(manager).to receive(:spawn_session) do |**options|
      spawns << options
      coffee
    end
    allow(manager).to receive(:restart_session) { |id, **options| restarts << [id, options] }
  end

  after { FileUtils.rm_rf(tmpdir) }

  def make(name, pending_question: nil, **fields)
    root = File.join(tmpdir, name)
    FileUtils.mkdir_p(File.join(root, ".chi"))
    File.write(File.join(root, Samagotchi::MemoryPaths::MARKER), "")
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root, test_run: false, **fields).tap do |s|
      s.pending_question = pending_question
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(dir_of(s))
    end
  end

  def dir_of(session) = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
  def stop(session) = File.write(File.join(dir_of(session), Samagotchi::Session::STOPPED_FILE), "")

  def make_peers
    view = Struct.new(:session_id, :cwd, :state_dir, :forward_count, :cancel) do
      def cancelled? = cancel[0]
    end
    view.new(hub.id, hub.working_directory, state_dir, counter, cancelled)
  end

  def result(status: :accepted, ack: { "delivery" => "next_step" }, **)
    manager::DeliverResult.new(status: status, ack: ack, **)
  end

  def accept(answer = result)
    allow(manager).to receive(:deliver_turn) do |id, **options|
      deliveries << [id, options]
      answer
    end
  end

  def turn(prompt = "add 1 bag of Brazil", client_id: "web:ab12cd34", id: "t9", origin: nil, **fields)
    Samagotchi::TurnContext.none(session: hub, id: id, prompt: prompt, wall: Time.new(2027, 1, 1, 10, 33, 0),
                                 origin: origin || Samagotchi::TurnOrigin.new(client_id: client_id), **fields)
  end

  def forward(to: coffee.id, turn: self.turn, **args)
    args[:session] = to unless args.key?(:project) || to.nil?
    described_class.call(nil, peers: peers, turn: turn, **args)
  end

  def said(content, client_id: "web:ab12cd34", id: "t#{hub.messages.size}", **fields)
    hub.messages << { role: "user", turn_id: id, content: content, client_id: client_id, at: "2027-01-01T10:31:00.000+00:00", **fields }
  end

  it "sends the turn's own words, queued as a turn of their own, as forward:<this id8>, and says where they went" do
    expect(forward(to: coffee.id[0, 8])).to eq("Forwarded your user's message (\"add 1 bag of Brazil\") to session #{coffee.id[0, 8]} " \
                                               "(coffee_assistant): a turn starts there now. #{go}")
    expect(deliveries).to eq([[coffee.id, { prompt: "add 1 bag of Brazil", client_id: "forward:#{hub.id[0, 8]}",
                                            delivery: "queue", follow: true, state_dir: state_dir }]])
  end

  it "adds the model's one-line note under its own label, and refuses a longer one than the owner's words would bear" do
    forward(note: "  brazil_cerrado,\n not rwanda ")
    expect(deliveries.last.last[:prompt]).to eq("add 1 bag of Brazil\n\nNote from that session's model: brazil_cerrado, not rwanda")
    expect(forward(note: "x" * 301)).to eq("Error: the note is 301 characters; the limit is 300")
    expect(deliveries.size).to eq(1)
  end

  it "says when it waits behind a running turn, and when that turn waits on a question of the user's" do
    accept(result(ack: { "delivery" => "queue" }))
    expect(forward).to include("(coffee_assistant): it runs there after the turn that is running. #{go}")
    asks = make("asks", pending_question: { "id" => "q1", "kind" => "approval", "question" => "Run it?", "options" => %w[yes no] })
    expect(forward(to: asks.id)).to include("(asks): that session waits on a question for your user: " \
                                            "the message runs after it is answered. #{go}")
    accept(result(ack: {}))
    expect(forward(turn: turn(id: "t10"))).to include("(coffee_assistant): it waits there until that session takes it. #{go}")
  end

  it "doesn't say a step-limit question holds the message: a new message drops it" do
    accept(result(ack: { "delivery" => "queue" }))
    asks = make("asks", pending_question: { "id" => "q1", "kind" => "continue", "question" => "Go on?", "options" => %w[yes no] })
    expect(forward(to: asks.id)).to include("(asks): it runs there after the turn that is running. #{go}")
  end

  it "quotes the start of what it sent on one line, of both messages" do
    long = "add 1 bag of Brazil\n\e[31mand\u2028#{"x" * 100}"
    expect(forward(turn: turn(long))[/\(".*?"\)/]).to match(/\A\("add 1 bag of Brazil [^\e\u2028\n]{59}…"\)\z/)
    said("for the list")
    expect(forward(turn: turn("coffee"), message: "both")).to start_with("Forwarded your user's message (\"for the list\", \"coffee\") to")
  end

  describe "whose words" do
    it "takes the owner's turn from any of their screens, chi send and a first prompt" do
      %w[web:ab12cd34 web:create web:unnamed tui:42 cli:send spawn:first].each_with_index do |id, index|
        expect(forward(turn: turn(client_id: id, id: "t#{index}"))).to start_with("Forwarded"), id
      end
    end

    it "refuses a turn of anyone else, and the owner's with no words of theirs: a continue, a button's" do
      none = "Error: forward sends your user's own message, and this turn has none; use ask_session or send_note"
      said("an earlier one")
      others = %w[agent:claude session:ab12cd34 forward:ab12cd34 delegate:ab12 system:schedule:s1 system:reminder task:t1 child:a context:c
                  peer:x plugin participant:p_1 cli:answer from-the-future]
      others.product(%w[this previous both]).each do |id, message|
        expect(forward(turn: turn(client_id: id), message: message)).to eq(none), "#{id} #{message}"
      end
      expect(forward(turn: turn(nil))).to eq(none)
      expect(forward(turn: turn(client_id: "web:restart"))).to eq(none)
      expect(forward(turn: turn(client_id: "web:ab12cd34:objectives"))).to eq(none)
      expect(forward(turn: Samagotchi::TurnContext.none(prompt: "one-shot"))).to eq(none)
      expect(forward(turn: nil)).to eq(none)
      expect(deliveries).to be_empty
    end

    it "sends the message before this one for previous, also in a continued turn, past what is no turn and no line of a person's" do
      said("add 1 bag of Brazil")
      hub.messages << { role: "model", content: "which project?" }
      hub.messages << { role: "user", content: "!(ls)\nREADME.md" }
      hub.messages << { role: "user", kind: "steer", source: "loop-guard", content: "stop repeating" }
      hub.messages << { role: "user", kind: "input", source: "delegate_report", content: "session: ab12cd34\ndone" }
      hub.messages << { role: "system", kind: "note", content: "[CONTEXT NOTE from x]" }
      said("coffee", id: "t9")
      said("a line of the running turn", kind: "input")
      forward(turn: turn("coffee"), message: "previous")
      forward(turn: turn(nil), message: "previous")
      expect(deliveries.map { |_, options| options[:prompt] }).to eq(["add 1 bag of Brazil"] * 2)
    end

    it "takes the words of a forwarded message for previous and both when its turn came just before" do
      said("an older line of this project")
      said("add 1 bag of Brazil\n\nNote from that session's model: a coffee list", client_id: "forward:ffffffff", source: "forward:ffffffff")
      forward(turn: turn("yes, send it to coffee"), message: "previous")
      expect(deliveries.last.last[:prompt]).to eq("add 1 bag of Brazil\n\nNote from that session's model: a coffee list")
      forward(turn: turn("to coffee"), message: "both")
      expect(deliveries.last.last[:prompt]).to start_with("Sent ").and include("add 1 bag of Brazil", "to coffee")
    end

    it "refuses previous and both when a turn that isn't the user's message, or a line added to it, came after it" do
      { "an agent's turn" => { client_id: "agent:codex", source: "agent:codex" },
        "a participant's turn" => { client_id: "participant:g1", author: "p:g1" },
        "a schedule's turn" => { client_id: "system:schedule:s1" },
        "a child's report that woke it" => { client_id: nil, kind: "input", source: "delegate_report", turn_start: true },
        "a context note that woke it" => { client_id: nil, role: "system", kind: "note", turn_start: true },
        "a verify turn" => { verify: { turn_id: "t0" } },
        "a button's words" => { client_id: "web:ab12cd34:objectives" },
        "a declined continue's reason" => { client_id: nil, id: nil, opening_id: "o1" },
        "a line the user added" => { client_id: nil, id: nil, kind: "input" },
        "one added with chi send" => { client_id: nil, id: nil, kind: "input", source: "chi_send" },
        "a step-limit card's text" => { client_id: nil, id: nil, kind: "steer", source: "user" } }.each do |what, fields|
        hub.messages.clear
        said("add 1 bag of Brazil")
        said("something else", **fields)
        hub.messages << { role: "model", content: "ok" }
        %w[previous both].each do |message|
          expect(forward(turn: turn("yes"), message: message))
            .to eq("Error: what came just before isn't one whole message of your user's, so it isn't sure which words they mean; " \
                   "ask them to write the message again"), "#{what} #{message}"
        end
      end
      expect(deliveries).to be_empty
    end

    it "takes a message an older chi saved without its sender as the user's, as the rest of chi does" do
      said("add 1 bag of Brazil", client_id: nil)
      forward(turn: turn("yes"), message: "previous")
      expect(deliveries.last.last[:prompt]).to eq("add 1 bag of Brazil")
    end

    it "sends both with their times" do
      said("add 1 bag of Brazil", at: Time.new(2027, 1, 1, 10, 31, 0).iso8601(3))
      forward(turn: turn("it's for coffee"), message: "both")
      expect(deliveries.last.last[:prompt]).to eq("Sent 10:31:\nadd 1 bag of Brazil\n\nSent 10:33:\nit's for coffee")
    end

    it "says so when there is no earlier message, and names the choices for another word" do
      expect(forward(message: "previous")).to eq("Error: your user has no earlier message in this session")
      expect(forward(message: "all")).to eq("Error: message is this, previous or both, not \"all\"")
      expect(deliveries).to be_empty
    end

    it "says how many images stayed here, of each message it sent" do
      expect(forward(turn: turn(image_count: 1))).to end_with("#{go} 1 image was not sent: forward carries text only.")
      said("look", images: [{ file: "a.png" }, { file: "b.png" }])
      expect(forward(turn: turn(image_count: 1), message: "both")).to end_with("3 images were not sent: forward carries text only.")
      expect(forward(turn: turn("", image_count: 1, id: "t10")))
        .to eq("Error: that message has no text (1 image), and forward carries text only")
      ["[image: shot.png]", "[image 1]", " [image: a b.png] [image 2: c.png]\n"].each do |text|
        expect(forward(turn: turn(text, image_count: 1, id: "t10"))).to include("that message has no text (1 image)"), text
      end
      expect(forward(turn: turn("[image 1] is the bag", image_count: 1, id: "t10"))).to start_with("Forwarded")
    end
  end

  describe "a target it can't go to" do
    it "asks for one of the two, names an unknown session, and never goes to itself or a link continued into it" do
      expect(forward(to: nil)).to eq("Error: give the session (list_sessions shows them) or the project (list_projects shows them)")
      expect(forward(to: nil, session: coffee.id, project: "coffee_assistant")).to eq("Error: give a session or a project, not both")
      expect(forward(to: "ffffffff")).to eq("Error: no session ffffffff (list_sessions shows them)")
      expect(forward(to: hub.id)).to eq("Error: #{hub.id[0, 8]} is this session; forward is for other sessions")
      old = make("old")
      hub.continues = old.id
      hub.save(state_dir: state_dir)
      Samagotchi::ArchiveStore.archive(old.id, state_dir: state_dir)
      expect(forward(to: old.id)).to eq("Error: #{old.id[0, 8]} was continued into this session; forward is for other sessions")
      expect(deliveries).to be_empty
    end

    it "follows a continued session to its newest link" do
      newer = make("coffee_assistant", continues: coffee.id)
      Samagotchi::ArchiveStore.archive(coffee.id, state_dir: state_dir)
      expect(forward).to include("to session #{newer.id[0, 8]} (coffee_assistant)")
      expect(deliveries.last.first).to eq(newer.id)
    end

    it "asks the user about a stopped one; start: true starts it, then sends" do
      stop(coffee)
      expect(forward).to eq("Error: session #{coffee.id[0, 8]} is stopped by your user. Ask them; after their yes call forward again " \
                            "with start: true and message: \"previous\"")
      expect([deliveries, restarts]).to all(be_empty)
      said("add 1 bag of Brazil")
      expect(forward(turn: turn("yes"), message: "previous", start: true)).to start_with("Forwarded")
      expect(restarts).to eq([[coffee.id, { state_dir: state_dir, start_stopped: true }]])
      expect(deliveries.last.last[:prompt]).to eq("add 1 bag of Brazil")
    end

    it "never starts an archived one, stopped too, and start: true changes nothing for one that isn't stopped" do
      stop(coffee)
      Samagotchi::ArchiveStore.archive(coffee.id, state_dir: state_dir)
      words = "Error: session #{coffee.id[0, 8]}: refused: #{manager::DeliverResult::ARCHIVED["detail"]}"
      expect([forward, forward(start: true)]).to eq([words, words])
      expect([deliveries, restarts]).to all(be_empty)
      expect(forward(to: make("live").id, start: true)).to start_with("Forwarded")
      expect(restarts).to be_empty
    end

    it "says a start that failed, and that one started though its message was refused" do
      stop(coffee)
      allow(manager).to receive(:restart_session).and_raise(manager::RestartRefused.new(coffee.id, :still_stopping))
      expect(forward(start: true)).to match(/\AError: .*still stopping.*; nothing was sent\z/)
      allow(manager).to receive(:restart_session).and_raise(Errno::ENOENT, "ruby")
      expect(forward(start: true)).to match(/\AError: session #{coffee.id[0, 8]} could not be started: .*; nothing was sent\z/)

      allow(manager).to receive(:restart_session) { FileUtils.rm_f(File.join(dir_of(coffee), Samagotchi::Session::STOPPED_FILE)) }
      accept(result(status: :timeout, ack: { "detail" => "still starting" }))
      expect(forward(start: true)).to eq("Error: session #{coffee.id[0, 8]}: failed: still starting; it is no longer stopped")
    end

    it "says a stop that came before the message in the same words as one found first" do
      accept(result(status: :refused, ack: manager::DeliverResult::STOPPED))
      expect(forward).to start_with("Error: session #{coffee.id[0, 8]} is stopped by your user. Ask them;")
    end

    it "keeps the delivery's words: an old worker's, and how to check one nobody confirmed" do
      accept(result(status: :refused, code: 409, ack: Samagotchi::Delivery::FORWARD_UNAVAILABLE))
      expect(forward).to eq("Error: session #{coffee.id[0, 8]}: refused: #{Samagotchi::Delivery::FORWARD_UNAVAILABLE["detail"]}")
      accept(result(status: :timeout, ack: manager::Arrival.unknown_ack))
      expect(forward).to eq("Error: session #{coffee.id[0, 8]}: failed: #{manager::Arrival.unknown_words}. " \
                            "Don't forward it again before you looked in that session (#{manager::Arrival::LIST_SESSIONS})")
    end

    it "turns a one-turn run's hold, a scratch session and a file that won't load into its error" do
      allow(manager).to receive(:deliver_turn).and_raise(manager::ScratchSession.new(coffee.id))
      expect(forward).to eq("Error: #{Samagotchi::Session::SCRATCH_REFUSED}")
      allow(manager).to receive(:deliver_turn).and_raise(manager::OwnedByTUI.new(coffee.id))
      expect(forward).to eq("Error: a one-turn chi run holds that session now; it can't take a message")
      File.write(Samagotchi::Session.session_file(coffee.id, state_dir: state_dir), "{")
      expect(forward).to start_with("Error: ")
    end

    it "sends nothing once this turn is canceled" do
      cancelled[0] = true
      expect(forward).to eq("Error: the message was not sent (this turn was canceled)")
      expect(deliveries).to be_empty
    end
  end

  describe "to a project" do
    before { coffee }

    it "starts a session there on config's model, with no parent, its list name the user's words" do
      said("add 1 bag\nof Brazil")
      expect(forward(project: "coffee_assistant", message: "both", note: "which bag?"))
        .to eq("Started session #{coffee.id[0, 8]} in #{Samagotchi::Paths.tilde(coffee.working_directory)} with your user's message (\"add 1 bag of Brazil\", \"add 1 bag of Brazil\"). " \
                "That project also has session #{coffee.id[0, 8]} (used in the last 7 days). #{go}")
      expect(spawns.size).to eq(1)
      expect(spawns.first).to include(client_id: "forward:#{hub.id[0, 8]}", working_directory: coffee.working_directory,
                                      preview: "add 1 bag", without_cli_model: true, state_dir: state_dir)
      expect(spawns.first.keys & %i[parent_id delegate driver model_name setup]).to eq([])
      expect(deliveries).to be_empty
    end

    it "names the newest session that project has already, when it is of the last 7 days or stopped by the user" do
      also = -> { forward(project: "coffee_assistant", turn: turn(id: SecureRandom.uuid))[/That project.*?\)\./] }
      aged = lambda do |session, days|
        path = Samagotchi::Session.session_file(session.id, state_dir: state_dir)
        File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("updated_at" => (Time.now - (days * 86_400)).iso8601(3))))
      end
      expect(also.call).to eq("That project also has session #{coffee.id[0, 8]} (used in the last 7 days).")
      aged.call(coffee, 8)
      expect(also.call).to be_nil
      stop(coffee)
      expect(also.call).to eq("That project also has session #{coffee.id[0, 8]} (stopped by your user).")
      newer = make("coffee_assistant")
      expect(also.call).to eq("That project also has session #{newer.id[0, 8]} (used in the last 7 days).")
      expect(forward(project: "hub", turn: turn(id: "own"))).not_to include("That project")
      expect(forward(to: newer.id, turn: turn(id: "s"))).not_to include("That project")
    end

    it "refuses a project list_projects doesn't show, in its words" do
      expect(forward(project: "tea")).to start_with("Error: unknown project 'tea'; list_projects shows: ")
      expect(spawns).to be_empty
    end

    it "says a spawn that failed" do
      allow(manager).to receive(:spawn_session).and_raise(Samagotchi::ModelProfile::MissingModel, "no model configured")
      expect(forward(project: "coffee_assistant")).to eq("Error: no model configured")
      allow(manager).to receive(:spawn_session).and_raise(Errno::EACCES, "sessions")
      expect(forward(project: "coffee_assistant")).to match(/\AError: the session could not be started: Permission denied/)
    end
  end

  it "notes where it went for a thin client's last, after a delivery or a start, never after a refusal" do
    last = -> { Samagotchi::LastForward.read(state_dir: state_dir)&.to_h&.slice(:from, :to) }
    accept(result(status: :refused, ack: { "error" => "ask_unavailable", "detail" => "too old" }))
    forward
    expect(last.call).to be_nil
    accept
    forward
    expect(last.call).to eq(from: hub.id, to: coffee.id)
    started = make("other")
    allow(manager).to receive(:spawn_session).and_return(started)
    forward(project: "coffee_assistant")
    expect(last.call).to eq(from: hub.id, to: started.id)
  end

  describe "the record of the turn that forwarded (ForwardedTurn)" do
    let(:asked) { turn(origin: Samagotchi::TurnOrigin.new(client_id: "web:unnamed", enqueued_id: "ask1")) }
    let(:sent_on) { -> { Samagotchi::ForwardedTurn.entries(dir_of(hub), "ask1").map { |entry| [entry.session, entry.turn] } } }

    it "names the session and the turn the delivery's own answer gave, and the first turn of a session started" do
      accept(result(ack: { "delivery" => "next_step", "enqueued_id" => "shop1" }))
      forward(turn: asked)
      expect(sent_on.call).to eq([[coffee.id, "shop1"]])
      started = make("other")
      started.first_turn_id = "first1"
      allow(manager).to receive(:spawn_session).and_return(started)
      forward(project: "coffee_assistant", turn: asked)
      expect(sent_on.call).to eq([[coffee.id, "shop1"], [started.id, "first1"]])
    end

    it "has one that may have arrived without its turn, and none that was refused" do
      accept(result(status: :refused, ack: Samagotchi::Delivery::FORWARD_UNAVAILABLE))
      forward(turn: asked)
      expect(sent_on.call).to eq([])
      accept(result(status: :timeout, ack: { "enqueued_id" => "shop1", **manager::Arrival.unknown_ack }))
      forward(turn: asked)
      expect(sent_on.call).to eq([[coffee.id, nil]])
    end

    it "is written before the model hears where the message went, and a failed write changes nothing it hears" do
      allow(Samagotchi::AtomicFile).to receive(:write).and_call_original
      allow(Samagotchi::AtomicFile).to receive(:write).with(a_string_including("/input/forwarded/"), any_args).and_raise(Errno::ENOSPC)
      expect(forward(turn: asked)).to start_with("Forwarded your user's message")
      expect(sent_on.call).to eq([])
    end
  end

  describe "for a surface that says what it can show (reply_for)" do
    let(:voice) { Samagotchi::ReplyFor.parse("voice") }
    let(:asked) { turn(reply_for: voice, origin: Samagotchi::TurnOrigin.new(client_id: "web:unnamed", enqueued_id: "ask1")) }
    let(:hears) { "Your user hears its answer next: say in a few words only where it went." }
    let(:too_old) { result(status: :refused, code: 409, ack: Samagotchi::ReplyFor::UNAVAILABLE) }

    # Answers in turn, each accepted one under the id it was sent with.
    def answers(*list)
      allow(manager).to receive(:deliver_turn) do |id, **options|
        deliveries << [id, options]
        answer = list.size > 1 ? list.shift : list.first
        answer.accepted? ? answer.with(ack: answer.ack.merge("enqueued_id" => options[:enqueued_id])) : answer
      end
    end

    it "passes it on with the message, under an id of its own, and says the user hears the answer" do
      answers(result)
      expect(forward(turn: asked)).to end_with("a turn starts there now. #{hears}")
      expect(deliveries.size).to eq(1)
      options = deliveries.first.last
      expect(options[:anchors]).to eq(reply_for: voice)
      expect(options[:enqueued_id]).to match(/\A[0-9a-f-]{36}\z/)
      expect(Samagotchi::ForwardedTurn.followable(dir_of(hub), "ask1")).to have_attributes(session: coffee.id, turn: options[:enqueued_id])
    end

    it "sends once more without it, under the same id, when no worker there can vouch for it" do
      not_up = result(status: :timeout, ack: { "error" => "worker_timeout", "detail" => "not up yet", "unvouched" => true })
      [too_old, not_up].each_with_index do |refusal, index|
        deliveries.clear
        answers(refusal, result)
        expect(forward(turn: turn(id: "r#{index}", reply_for: voice))).to start_with("Forwarded")
        expect(deliveries.map { |_, options| options[:anchors] }).to eq([{ reply_for: voice }, nil])
        expect(deliveries.map { |_, options| options[:enqueued_id] }.uniq.size).to eq(1)
      end
    end

    it "sends it only once when it may have arrived, or was refused for anything else, or refused twice" do
      [result(status: :timeout, ack: manager::Arrival.unknown_ack), result(status: :timeout, ack: { "error" => "worker_timeout", "detail" => "x" }),
       result(status: :refused, ack: Samagotchi::Delivery::FORWARD_UNAVAILABLE), result(status: :failed)].each do |refusal|
        deliveries.clear
        answers(refusal)
        expect(forward(turn: asked)).to start_with("Error: ")
        expect(deliveries.size).to eq(1)
      end
      deliveries.clear
      answers(too_old)
      expect(forward(turn: turn(id: "t10", reply_for: voice))).to start_with("Error: ")
      expect(deliveries.size).to eq(2)
    end

    it "goes with the first prompt of a session started in a project" do
      coffee.first_turn_id = "first1"
      expect(forward(project: "coffee_assistant", turn: asked)).to end_with(hears)
      expect(spawns.last[:reply_for]).to eq(voice)
      forward(project: "coffee_assistant", turn: turn(id: "t10"))
      expect(spawns.last).not_to have_key(:reply_for)
    end

    it "promises no answer for a second message, one without a record, or a turn from a full screen" do
      answers(result)
      expect(forward(turn: asked)).to end_with(hears)
      expect(forward(turn: asked)).to end_with(go)
      expect(forward(turn: turn(id: "t10", reply_for: voice))).to end_with(go)
      expect(forward(turn: turn(id: "t11", origin: Samagotchi::TurnOrigin.new(client_id: "web:unnamed", enqueued_id: "ask2")))).to end_with(go)
    end
  end

  it "sends at most 3 in one turn, counting only what was not refused; the next turn starts anew" do
    accept(result(status: :refused, ack: Samagotchi::Delivery::FORWARD_UNAVAILABLE))
    4.times { forward }
    accept
    2.times { expect(forward).to start_with("Forwarded") }
    expect(forward(project: "coffee_assistant")).to start_with("Started")
    expect(forward).to eq("Error: 3 messages were forwarded in this turn already, the most one turn may send; ask your user")
    expect(forward(turn: turn(id: "t10"))).to start_with("Forwarded")
  end

  it "counts one that may have arrived" do
    accept(result(status: :timeout, ack: manager::Arrival.unknown_ack))
    3.times { expect(forward).to include("isn't known") }
    expect(forward).to start_with("Error: 3 messages")
  end
end
