# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

require "samagotchi/objectives"
require "samagotchi/session_commands"
require "samagotchi/turn_checkpoint"
require "samagotchi/worker_inbound"
require "samagotchi/session_observer"
require "samagotchi/turn_state"
require "samagotchi/worker_wakes"
require "samagotchi/context_absorber"
require "samagotchi/context_sources"
require "samagotchi/archive_store"

# What comes into a worker's session between turns and how each kind is
# saved; the turns they start are the Worker's (worker_*_spec).
RSpec.describe Samagotchi::WorkerInbound do
  # The Engine's part: notes into the conversation, the command check, a
  # rollback, and its event log.
  let(:fake_engine) do
    Class.new do
      attr_reader :rolled_back, :announced, :event_log

      def initialize(session)
        @session = session
        @announced = []
        # The Engine's event log, as the worker hands it on; what the inbound
        # announces, as a subscriber gets it (without its seq).
        @event_log = Samagotchi::SessionObserver.new
        @event_log.subscribe(observer: ->(event) { @announced << event.except(:event_seq) })
      end

      def command_registry = self
      def command?(text) = text.start_with?("/model", "!", "/pshare", "/callback", "/edits")
      # A private command (/pshare) and one that hides its words (/callback);
      # /edits as core has it (only apply's JSON hidden).
      def private_command?(text) = text.start_with?("/pshare")
      def private_args?(text) = text.start_with?("/callback") || Samagotchi::SessionCommandCatalog.builtin_registry.private_args?(text)
      def messages_checkpoint = @session.messages.map(&:dup)
      def rollback_to(messages) = (@rolled_back = messages)

      def add_context_note(session, note)
        return if session.messages.any? { |m| m[:note_id] == note[:note_id] }

        session.messages = session.messages + [Samagotchi::ContextNote.message(**note)]
      end
    end
  end

  let(:tmpdir) { Dir.mktmpdir("worker-inbound") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir)
                       .tap { |s| s.save(state_dir: tmpdir) }
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: tmpdir) }
  let(:engine) { fake_engine.new(session) }
  # The Engine's turn state, as the worker hands it on: the enqueued-id
  # ledger a taken input claims and finishes on.
  let(:turn_state) { Samagotchi::TurnState.new(clock: -> { 0.0 }) }
  let(:absorber) { instance_double(Samagotchi::ContextAbsorber, pending: nil, commit: nil) }
  let(:wakes) { Samagotchi::WorkerWakes.new(grace: 0, max: -> { 10 }) }
  let(:stopped) { [false] }
  let(:queued) { [] }
  let(:awaiting) { [false] }
  let(:inbound) { build_inbound }

  def build_inbound(turn_state: self.turn_state)
    described_class.new(session: session, state_dir: tmpdir, session_dir: session_dir, engine: engine, event_log: engine.event_log,
                        turn_state: turn_state, context_absorber: absorber, wakes: wakes, awaiting_continue: -> { awaiting[0] },
                        stopped: -> { stopped[0] },
                        queue_command: lambda { |line, client_id, _after_file, enqueued_id, refused: false|
                          queued << [line, client_id, enqueued_id, *(:refused if refused)]
                        })
  end

  after { FileUtils.rm_rf(tmpdir) }

  def saved = Samagotchi::Session.load(session.id, state_dir: tmpdir)

  def failing_save
    allow(session).to receive(:save).and_raise(Errno::ENOSPC)
  end

  describe ".save_or_log" do
    it "logs a failed save and says whether it saved" do
      expect(described_class.save_or_log(:turn) { :ok }).to be(true)
      expect(Samagotchi::Log).to receive(:exception).with(:worker, "save_failed", kind_of(Errno::ENOSPC), at: :turn)
      expect(described_class.save_or_log(:turn) { raise Errno::ENOSPC }).to be(false)
    end
  end

  describe "#absorb_notes" do
    before { Samagotchi::SessionInbox.write_note(session.id, text: "the build is red", state_dir: tmpdir) }

    it "adds the notes, saves, then deletes their files" do
      inbound.absorb_notes

      expect(saved.messages.map { |m| m[:content] }.join).to include("the build is red")
      expect(Samagotchi::SessionInbox.find_new_note_files(session_dir)).to be_empty
    end

    describe "objectives notes" do
      let(:first_list) { Samagotchi::Objectives::List.new.add("Old aim") }
      let(:second_list) { first_list.add("New aim") }

      def queue_list(list)
        Samagotchi::SessionInbox.write_note(session.id, text: list.text, source: Samagotchi::Objectives::SOURCE,
                                                        objectives: list.to_payload, state_dir: tmpdir)
      end

      it "takes only the newest list in a batch, deletes them all and keeps the plain notes" do
        queue_list(first_list)
        queue_list(second_list)
        Samagotchi::SessionInbox.write_note(session.id, text: "fyi", state_dir: tmpdir)

        inbound.absorb_notes

        lists = session.messages.select { |m| m[:objectives] }
        expect(lists.size).to eq(1)
        expect(Samagotchi::ContextNote.text_of(lists.first)).to eq("O1 Old aim\nO2 New aim")
        expect(session.messages.map { |m| Samagotchi::ContextNote.text_of(m) }).to include("the build is red", "fyi")
        expect(Samagotchi::SessionInbox.find_new_note_files(session_dir)).to be_empty
        expect(Samagotchi::Objectives.build(saved.messages)).to eq(second_list)
      end

      it "skips a list a crashed worker's save already holds" do
        path = queue_list(first_list)
        claimed = Samagotchi::SessionInbox.claim_note_file(path)
        session.messages = [Samagotchi::ContextNote.message(**Samagotchi::SessionInbox.read_note(claimed))]

        inbound.absorb_notes

        expect(session.messages.count { |m| m[:objectives] }).to eq(1)
      end
    end

    describe "notes from plugins" do
      def plugins_note(text, now:)
        Samagotchi::SessionInbox.write_note(session.id, text: text, source: "plugins", state_dir: tmpdir, now: now)
      end

      it "drops one an earlier worker wrote (with its file and a log record), and adds one this worker wrote" do
        started = Time.now
        inbound # this worker's start
        plugins_note("spikey@aaaaaaaa, a trial; was bbbbbbbb", now: started - 5)
        Samagotchi::SessionInbox.write_note(session.id, text: "an old cli note", state_dir: tmpdir, now: started - 4)
        plugins_note("spikey@cccccccc, a trial; was bbbbbbbb", now: started + 1)
        allow(Samagotchi::Log).to receive(:info).and_call_original

        inbound.absorb_notes

        texts = session.messages.map { |m| Samagotchi::ContextNote.text_of(m) }
        expect(texts).to include("spikey@cccccccc, a trial; was bbbbbbbb", "an old cli note", "the build is red")
        expect(texts).not_to include("spikey@aaaaaaaa, a trial; was bbbbbbbb")
        expect(Samagotchi::SessionInbox.find_new_note_files(session_dir)).to be_empty
        expect(Samagotchi::Log).to have_received(:info).with(:worker, "plugin_notes_dropped", hash_including(count: 1))
      end

      it "takes only the newest switch note of a bundle in a batch, and every other note" do
        inbound
        tail = Samagotchi::Plugin::ReloadWords::SWITCH_NOTE
        now = Time.now
        plugins_note("spikey@aaaaaaaa, a trial; was bbbbbbbb.\n#{tail}", now: now + 1)
        plugins_note("other reloaded: 11111111 → 22222222, 1 command. From the next turn on.\n#{tail}", now: now + 2)
        plugins_note("spikey reloaded: aaaaaaaa → cccccccc, 1 hook. From the next turn on.\n#{tail}", now: now + 3)
        plugins_note("plugin.rb (bundle spikey) before_turn hook failed (RuntimeError: x). The user types /reload; the agent asks with plugin_reload.",
                     now: now + 4)

        inbound.absorb_notes

        texts = session.messages.map { |m| Samagotchi::ContextNote.text_of(m) }.select { |t| t.include?("reload") }
        expect(texts.map { |t| t[/\A\S+/] }).to eq(%w[other spikey plugin.rb])
        expect(texts[1]).to start_with("spikey reloaded: aaaaaaaa → cccccccc")
        expect(Samagotchi::SessionInbox.find_new_note_files(session_dir)).to be_empty
      end
    end

    it "keeps the claimed files when the save fails" do
      failing_save
      inbound.absorb_notes

      expect(Samagotchi::SessionInbox.find_new_note_files(session_dir).map { |f| File.extname(f) }).to eq([".processing"])
    end

    describe "a note left in the link this one continues" do
      let(:previous) do
        Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir, now: Time.now - 60)
                           .tap { |s| s.save(state_dir: tmpdir) }
      end
      let(:session) do
        Samagotchi::ArchiveStore.archive(previous.id, state_dir: tmpdir)
        Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir, continues: previous.id)
                           .tap { |s| s.save(state_dir: tmpdir) }
      end

      it "is adopted on the next pass, once the link exists (a straggler, an older chi's writer)" do
        inbound.absorb_notes
        Samagotchi::SessionInbox.write_note(previous.id, text: "straggler", state_dir: tmpdir)

        inbound.absorb_notes

        expect(saved.messages.map { |m| Samagotchi::ContextNote.text_of(m) }).to include("the build is red", "straggler")
        expect(Samagotchi::SessionInbox.find_new_note_files(Samagotchi::Session.session_dir(previous.id, state_dir: tmpdir))).to be_empty
      end
    end

    it "leaves the notes queued in a stopped session" do
      stopped[0] = true
      inbound.absorb_notes

      expect(session.messages).to be_empty
      expect(Samagotchi::SessionInbox.find_new_note_files(session_dir).size).to eq(1)
    end
  end

  describe "the objectives lock" do
    it "holds it from the claim to the files' delete, so an edit can't read between them" do
      list = Samagotchi::Objectives::List.new.set([{ text: "A" }])
      Samagotchi::SessionInbox.write_note(session.id, text: list.text, source: "objectives", objectives: list.to_payload, state_dir: tmpdir)
      locked = nil
      allow(engine).to receive(:add_context_note).and_wrap_original do |original, *args|
        File.open(File.join(session_dir, Samagotchi::Objectives::LOCK_FILE)) { |f| locked = !f.flock(File::LOCK_EX | File::LOCK_NB) }
        original.call(*args)
      end
      inbound.absorb_notes
      expect(locked).to be(true)
    end
  end

  describe "a participant's /objectives" do
    it "is refused like any command: no turn, nothing queued, no note file" do
      allow(engine).to receive(:command_registry).and_return(Samagotchi::SessionCommandCatalog.builtin_registry)
      allow(Samagotchi::Participants).to receive(:log)
      input = Samagotchi::SessionInbox.write_input(session_dir, prompt: "/objectives set Mine now", author: "p:abc")

      expect { |turn| inbound.take_input(input, &turn) }.not_to yield_control

      expect(queued).to be_empty
      expect(Samagotchi::SessionInbox.find_new_note_files(session_dir)).to be_empty
      expect(Samagotchi::Participants).to have_received(:log).with(session.id, :refused, hash_including(what: "command"))
    end
  end

  describe "#take_initial_prompt, #forget_initial_prompt and #initial_command?" do
    # A worker killed before the turn's first save leaves it to the next one.
    it "takes the first prompt once, and leaves it in the file" do
      session.last_prompt = "count the specs"
      session.save(state_dir: tmpdir)

      expect(inbound.take_initial_prompt).to eq("count the specs")
      expect(described_class.initial_prompt_pending?(saved)).to be(true)
      expect(inbound.take_initial_prompt).to be_nil
    end

    # #crashed queues it again until then.
    it "is over once its turn began, it was refused or there was none, not once it was taken" do
      expect(inbound.initial_prompt_over?).to be(false)
      session.last_prompt = "count the specs"
      inbound.take_initial_prompt
      expect(inbound.initial_prompt_over?).to be(false)
      inbound.forget_initial_prompt
      expect(inbound.initial_prompt_over?).to be(true)

      none = build_inbound
      session.last_prompt = ""
      none.take_initial_prompt
      expect(none.initial_prompt_over?).to be(true)
    end

    it "forgets a first prompt that ran nothing, and leaves a conversation's last prompt" do
      session.last_prompt = "refused"
      session.save(state_dir: tmpdir)
      inbound.forget_initial_prompt
      expect(saved.last_prompt).to eq("")

      session.last_prompt = "it ran"
      session.messages = [{ role: "user", content: "it ran" }]
      expect(session).not_to receive(:save)
      inbound.forget_initial_prompt
      expect(session.last_prompt).to eq("it ran")
    end

    it "takes none from a session with a conversation" do
      session.last_prompt = "an old turn"
      session.messages = [{ role: "user", content: "an old turn" }]

      expect(inbound.take_initial_prompt).to be_nil
    end

    it "queues a first prompt that is a command and saves the session idle, unless it was stopped" do
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.first_preview = session.last_prompt = "/model x"
      expect(inbound.initial_command?("/model x")).to be(true)
      expect(queued).to eq([["/model x", Samagotchi::ClientId::FIRST_PROMPT, nil]])
      expect(saved).to have_attributes(status: Samagotchi::Session::STATUS_IDLE, last_prompt: "", first_preview: "/model x")

      expect(inbound.initial_command?("hello")).to be(false)

      stopped[0] = true
      expect(session).not_to receive(:save)
      inbound.initial_command?("/model y")
    end

    # Known gap road 2, closed: spawn_session saved the first prompt as the
    # new session's preview; a refused private one leaves no words there.
    it "refuses a private first prompt and blanks the session's preview" do
      session.first_preview = "/pshare MARKER1"
      session.last_prompt = "/pshare MARKER1"
      session.save(state_dir: tmpdir)

      expect(inbound.take_initial_prompt).to eq("/pshare MARKER1")
      expect(inbound.initial_command?("/pshare MARKER1")).to be(true)
      expect(queued).to eq([["/pshare MARKER1", Samagotchi::ClientId::FIRST_PROMPT, nil, :refused]])
      expect(File.read(File.join(tmpdir, "#{session.id}.json"))).not_to include("MARKER1")
      expect([saved.first_preview, saved.last_prompt]).to eq(["", ""])
    end

    # chi send --new -m "/pshare …" creates the session idle with the line
    # as its preview, then sends it (the Bridge refuses it): the worker
    # clears that preview as it starts. Any other preview stays.
    it "clears an idle new session's private preview at the start, and no other" do
      session.first_preview = "/pshare MARKER2"
      session.save(state_dir: tmpdir)
      inbound.forget_private_preview
      expect(File.read(File.join(tmpdir, "#{session.id}.json"))).not_to include("MARKER2")

      session.first_preview = "/model x"
      expect(session).not_to receive(:save)
      inbound.forget_private_preview
      expect(session.first_preview).to eq("/model x")
    end

    # chi send --new -m "/edits apply JSON": its JSON (a replace's text,
    # the note) leaves the preview as /callback's address does; a plain
    # /edits drop line stays.
    it "clears an /edits apply preview at the start, never an /edits drop's" do
      session.first_preview = '/edits apply {"ops":[{"op":"replace","refs":["t1"],"text":"MARKER4"}],"note":"n"}'
      session.save(state_dir: tmpdir)
      inbound.forget_private_preview
      expect(File.read(File.join(tmpdir, "#{session.id}.json"))).not_to include("MARKER4")

      session.first_preview = "/edits drop t1 noise"
      expect(session).not_to receive(:save)
      inbound.forget_private_preview
      expect(session.first_preview).to eq("/edits drop t1 noise")
    end

    # The worker's own order: forget_private_preview as it starts, then the
    # first pass takes the first prompt. A pending first prompt is the
    # pass's to refuse (its outcome recorded by the Bridge's refusal) or
    # run, never cleared from under it.
    it "leaves a pending first prompt to the first pass: a private one refused there, an owner's /callback run" do
      session.first_preview = session.last_prompt = "/pshare MARKER3"
      session.save(state_dir: tmpdir)
      inbound.forget_private_preview
      expect(inbound.take_initial_prompt).to eq("/pshare MARKER3")
      expect(inbound.initial_command?("/pshare MARKER3")).to be(true)
      expect(queued.last).to eq(["/pshare MARKER3", Samagotchi::ClientId::FIRST_PROMPT, nil, :refused])
      expect(File.read(File.join(tmpdir, "#{session.id}.json"))).not_to include("MARKER3")
    end

    it "runs an owner's /callback first prompt after the start's look" do
      session.first_preview = session.last_prompt = "/callback https://example.test/cb?code=abc"
      session.save(state_dir: tmpdir)
      inbound.forget_private_preview
      expect(inbound.take_initial_prompt).to eq("/callback https://example.test/cb?code=abc")
      expect(inbound.initial_command?("/callback https://example.test/cb?code=abc")).to be(true)
      expect(queued.last).to eq(["/callback https://example.test/cb?code=abc", Samagotchi::ClientId::FIRST_PROMPT, nil])
    end
  end

  describe "#initial_origin" do
    it "is the first prompt's turn id and sender; a first command from a delegate is its, a /word its text" do
      session.first_turn_id = "first-1"
      session.first_turn_client_id = "delegate:1234abcd"

      expect(inbound.initial_origin).to eq(Samagotchi::TurnOrigin.new(client_id: "delegate:1234abcd", enqueued_id: "first-1"))
      expect(inbound.initial_command?("/model x")).to be(false)
      expect(inbound.initial_command?("!touch x")).to be(true)
      expect(queued).to eq([["!touch x", "delegate:1234abcd", "first-1"]])
    end

    it "names the owner's first prompt for a session created by a person, or before the field; its /word runs" do
      session.first_turn_id = "first-1"
      expect(inbound.initial_origin).to eq(Samagotchi::TurnOrigin.new(client_id: Samagotchi::ClientId::FIRST_PROMPT,
                                                                      enqueued_id: "first-1"))
      expect(inbound.initial_command?("/model x")).to be(true)
      expect(queued).to eq([["/model x", Samagotchi::ClientId::FIRST_PROMPT, "first-1"]])
    end

    it "names the parent for a delegate child's task without the field (an older chi spawned it)" do
      session.parent_id = "0123abcd-ffff-4fff-8fff-ffffffffffff"
      session.delegate = true
      session.first_turn_id = "first-1"

      expect(inbound.initial_origin).to eq(Samagotchi::TurnOrigin.new(client_id: "delegate:0123abcd", enqueued_id: "first-1"))
      expect(inbound.initial_command?("!touch x")).to be(true)
      expect(queued).to eq([["!touch x", "delegate:0123abcd", "first-1"]])
    end
  end

  describe "#initial_anchors" do
    it "is the first prompt's surface and claim; none for a session saved without them" do
      expect(inbound.initial_anchors).to eq(Samagotchi::TurnAnchors.new)
      session.first_turn_reply_for = Samagotchi::ReplyFor.parse("voice").to_file
      expect(inbound.initial_anchors.reply_for).to eq(Samagotchi::ReplyFor.parse("voice"))
    end
  end

  describe ".requeue_initial_prompt" do
    before do
      session.last_prompt = "first"
      session.first_turn_id = "f1"
      session.status = Samagotchi::Session::STATUS_RUNNING
    end

    def queued
      described_class.requeue_initial_prompt(session, session_dir)
      Samagotchi::SessionInbox.find_new_input_files(session_dir).map { |file| Samagotchi::SessionInbox.read_input(file) }
    end

    it "queues the prompt as its sender's, with its turn id, before a message sent since" do
      session.first_turn_client_id = "agent:codex"
      Samagotchi::SessionInbox.write_input(session_dir, prompt: "second")

      first, second = queued
      expect(first).to have_attributes(prompt: "first", delivery: "queue")
      expect(first.origin).to have_attributes(client_id: "agent:codex", enqueued_id: "f1")
      expect(second.prompt).to eq("second")
    end

    it "keeps a Verify fresh child's claim" do
      anchor = Samagotchi::VerifyAnchor.from("turn_id" => SecureRandom.uuid, "quote" => "It works.")
      session.verify_fresh = Samagotchi::VerifyFreshOrigin.new(author: nil, mode: nil, of: "t1", anchor: anchor)

      expect(queued.first.anchors.verify).to eq(anchor)
    end

    it "keeps the surface its reply is for" do
      voice = Samagotchi::ReplyFor.parse("voice")
      session.first_turn_reply_for = voice.to_file

      expect(queued.first.anchors).to eq(Samagotchi::TurnAnchors.new(reply_for: voice))
    end

    it "queues nothing for a schedule's prompt, a crash's reason, or a session with a conversation" do
      session.first_turn_client_id = Samagotchi::ClientId.schedule("s1")
      expect(queued).to be_empty
      session.first_turn_client_id = nil
      session.status = Samagotchi::Session::STATUS_ERROR
      expect(queued).to be_empty
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.messages = [{ role: "user", content: "first" }]
      expect(queued).to be_empty
    end

    it "raises nothing for a created_at that is no time" do
      session.created_at = "soon"
      expect(queued).to be_empty
    end
  end

  describe "#take_input" do
    def write(prompt, **opts) = Samagotchi::SessionInbox.write_input(session_dir, prompt: prompt, **opts)

    it "yields the file's Prompt and deletes the claimed file after the block" do
      file = write("hello", client_id: "web:1", no_interrupt: true, images: [{ file: "a.png", name: "a" }])
      seen = nil
      inbound.take_input(file) { |prompt| seen = [prompt, File.exist?("#{file}.processing")] }

      expect(seen).to eq([described_class::Prompt.new(text: "hello", origin: { client_id: "web:1" }, no_interrupt: true,
                                                      images: [{ file: "a.png", name: "a" }]), true])
      expect(File.exist?("#{file}.processing")).to be(false)
    end

    it "carries the file's delivery, nil for a step-boundary one" do
      seen = []
      inbound.take_input(write("queued up", delivery: "queue")) { |p| seen << p.delivery }
      inbound.take_input(write("goes in at the next step")) { |p| seen << p.delivery }
      inbound.take_input(write("cut it", delivery: "cut")) { |p| seen << p.delivery }

      expect(seen).to eq(["queue", nil, nil])
    end

    it "queues a command without images, and yields nothing for it or an empty line" do
      yielded = []
      inbound.take_input(write("/model x", client_id: "web:1", enqueued_id: "e1")) { |p| yielded << p }
      inbound.take_input(write("  ")) { |p| yielded << p }
      inbound.take_input(write("/model y", images: [{ file: "b.png", name: "b" }])) { |p| yielded << p.text }

      expect(queued).to eq([["/model x", "web:1", "e1"]])
      expect(yielded).to eq(["/model y"])
      expect(Samagotchi::SessionInbox.find_new_input_files(session_dir)).to be_empty
    end

    describe "a session whose first line was a command" do
      def preview_after(client_id: "web:1", preview: "/model x", messages: [])
        session.first_preview = preview
        session.messages = messages
        inbound.take_input(write("fix the login", client_id: client_id)) do |prompt|
          session.messages = session.messages + [{ role: "user", content: prompt.text }]
          session.save(state_dir: tmpdir)
        end
        saved.first_preview
      end

      it "is named by the owner's first message" do
        expect(preview_after).to eq("fix the login")
      end

      it "keeps the command after a plugin's own prompt, and any other name" do
        expect(preview_after(client_id: "plugin")).to eq("/model x")
        expect(preview_after(preview: "hey chi")).to eq("hey chi")
        expect(preview_after(messages: [{ role: "user", content: "!(ls)" }])).to eq("/model x")
      end

      it "keeps the name a continue's link or a fork came with, and the one of a first turn that failed" do
        { continues: "0" * 36, parent_id: "1" * 36, last_prompt: "Follow the coordinator skill" }.each do |field, value|
          session.public_send(:"#{field}=", value)
          expect(preview_after).to eq("/model x"), field.to_s
          session.public_send(:"#{field}=", field == :last_prompt ? "" : nil)
        end
        expect(preview_after).to eq("fix the login")
      end

      it "keeps its title" do
        session.title = "Login"
        expect(preview_after).to eq("fix the login")
        expect(saved.display_title).to eq("Login")
      end
    end

    # Only a person's (and chi answer's) line runs as a command: from a
    # delegate, a schedule or a plugin a /word is the model's text, and a
    # shell line is queued for the worker to refuse (Worker#run_command_line).
    it "yields a /word from a sender that may not send commands as a prompt, and queues its shell line to be refused" do
      yielded = []
      %w[delegate:1234abcd system:schedule:abc plugin].each do |client_id|
        inbound.take_input(write("/model x", client_id: client_id)) { |p| yielded << [p.text, p.origin.client_id] }
      end
      inbound.take_input(write("!touch x", client_id: "delegate:1234abcd", enqueued_id: "e2")) { |p| yielded << p.text }
      inbound.take_input(write("/model y", client_id: "cli:answer", enqueued_id: "e3")) { |p| yielded << p.text }

      expect(yielded).to eq([["/model x", "delegate:1234abcd"], ["/model x", "system:schedule:abc"], ["/model x", "plugin"]])
      expect(queued).to eq([["!touch x", "delegate:1234abcd", "e2"], ["/model y", "cli:answer", "e3"]])
    end

    # A private line is never a model turn, from any sender, with images or
    # not: a private command is refused for all; /callback keeps today's
    # rule (a person's runs), and one that can't run is refused (was a turn).
    it "refuses a private command from every sender and with images, and /callback where it can't run" do
      yielded = []
      %w[web:1 cli:send delegate:1234abcd system:schedule:abc plugin].each do |client_id|
        inbound.take_input(write("/pshare Alex", client_id: client_id)) { |p| yielded << p.text }
      end
      inbound.take_input(write("/pshare Alex", client_id: "web:1", images: [{ file: "a.png", name: "a" }])) { |p| yielded << p.text }
      inbound.take_input(write("/callback /cb?code=1", client_id: "web:1")) { |p| yielded << p.text }
      inbound.take_input(write("/callback /cb?code=2", client_id: "plugin")) { |p| yielded << p.text }
      inbound.take_input(write("/callback /cb?code=3", client_id: "web:1", images: [{ file: "a.png", name: "a" }])) do |p|
        yielded << p.text
      end

      expect(yielded).to be_empty
      expect(queued.map { |line, client_id, _id, refused| [line, client_id, refused] }).to eq(
        [["/pshare Alex", "web:1", :refused], ["/pshare Alex", "cli:send", :refused],
         ["/pshare Alex", "delegate:1234abcd", :refused], ["/pshare Alex", "system:schedule:abc", :refused],
         ["/pshare Alex", "plugin", :refused], ["/pshare Alex", "web:1", :refused],
         ["/callback /cb?code=1", "web:1", nil], ["/callback /cb?code=2", "plugin", :refused],
         ["/callback /cb?code=3", "web:1", :refused]]
      )
    end

    # chi send -m "/share x" on a worker without the participants bundle:
    # core's fallback is private, so the line is refused, never a turn.
    it "refuses chi send's /share and /participants with core's fallbacks" do
      allow(engine).to receive(:command_registry).and_return(Samagotchi::SessionCommandCatalog.builtin_registry)
      yielded = []
      inbound.take_input(write("/share NAMEMARK", client_id: "cli:send")) { |p| yielded << p.text }
      inbound.take_input(write("/participants revoke", client_id: "cli:send")) { |p| yielded << p.text }

      expect(yielded).to be_empty
      expect(queued.map { |line, _client_id, _id, refused| [line, refused] })
        .to eq([["/share NAMEMARK", :refused], ["/participants revoke", :refused]])
    end

    # A TERM past its grace is raised in the loop's thread.
    it "keeps the claimed file when a signal ends the worker" do
      file = write("hello")
      expect { inbound.take_input(file) { raise SignalException, "TERM" } }.to raise_error(SignalException)
      expect(File.exist?("#{file}.processing")).to be(true)
    end

    describe "when the worker crashes on it" do
      # Each time another worker, with a ledger of its own.
      def crash(file, &before)
        inbound = build_inbound(turn_state: Samagotchi::TurnState.new(clock: -> { 0.0 }))
        expect do
          inbound.take_input(file) do
            before&.call(inbound)
            raise "broken"
          end
        end.to raise_error("broken")
        expect(File.exist?("#{file}.processing")).to be(false)
        File.exist?(file)
      end

      it "puts it back once under its name, as it was sent, and drops it the next time" do
        sent = { client_id: "web:1", enqueued_id: "e1", images: [{ file: "a.png", name: "a" }], author: "p:abc", no_interrupt: true }
        file = write("hello", **sent)
        File.utime(Time.at(1000), Time.at(1000), file)
        before = Samagotchi::SessionInbox.read_input(file)

        expect(crash(file)).to be(true)
        # Queued: it runs a turn of its own, which a wait can name.
        expect(Samagotchi::SessionInbox.read_input(file)).to eq(before.with(delivery: "queue"))
        expect(File.mtime(file)).to eq(Time.at(1000))
        expect(Samagotchi::TurnCheckpoint.settled_turn(session_dir, "e1")).to be_nil
        allow(Samagotchi::Log).to receive(:info)
        expect(crash(file)).to be(false)
        expect(Samagotchi::Log).to have_received(:info).with(:worker, "crashed_input", fate: :dropped, enqueued_id: "e1")
        expect(Samagotchi::TurnCheckpoint.settled_turn(session_dir, "e1"))
          .to have_attributes(outcome: "canceled", cancel_reason: "worker_crashed", author: "p:abc")
      end

      it "puts back a delegate's follow-up and an agent's message, not a schedule's" do
        senders = ["delegate:1234abcd", "agent:codex", "session:1234abcd", "forward:1234abcd", Samagotchi::ClientId.schedule("s1")]
        expect(senders.map { |sender| crash(write("hello", client_id: sender)) }).to eq([true, true, true, true, false])
      end

      it "drops one whose turn began, and looks at each message anew" do
        expect(crash(write("ran")) { |inbound| inbound.turn_began! }).to be(false)
        expect(crash(write("next"))).to be(true)
      end

      it "puts it back after an error that is no StandardError too" do
        [NotImplementedError, SystemStackError, NoMemoryError].each do |error|
          file = write("hello")
          expect { inbound.take_input(file) { raise error } }.to raise_error(error)
          expect(File.exist?(file)).to be(true)
        end
      end

      # A TERM's grace may run out right there.
      it "keeps the claimed file when a signal cuts the move" do
        file = write("hello")
        allow(Samagotchi::AtomicFile).to receive(:write).and_raise(SignalException, "TERM")
        expect { inbound.take_input(file) { raise "broken" } }.to raise_error(SignalException)
        expect(File.exist?("#{file}.processing")).to be(true)
      end

      it "drops a command, whose own end is told" do
        allow(queued).to receive(:<<).and_raise("no Bridge")
        file = write("/model x", client_id: "web:1")
        expect { inbound.take_input(file) { nil } }.to raise_error("no Bridge")
        expect(Dir.children(File.join(session_dir, "input"))).to be_empty
      end

      it "drops a first prompt that was queued again" do
        session.last_prompt = "first"
        described_class.requeue_initial_prompt(session, session_dir)
        expect(crash(Samagotchi::SessionInbox.find_new_input_files(session_dir).first)).to be(false)
      end

      it "puts it back unmarked when the disk is full, and leaves it claimed when it can't be moved" do
        file = write("hello")
        allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::ENOSPC)
        expect(crash(file)).to be(true)

        allow(Samagotchi::SessionInbox).to receive(:put_back).and_raise(Errno::EACCES)
        expect { inbound.take_input(file) { raise "broken" } }.to raise_error("broken")
        expect(File.exist?("#{file}.processing")).to be(true)
      end
    end

    it "yields nothing for a file another reader claimed" do
      expect { |b| inbound.take_input(File.join(session_dir, "input", "gone.json"), &b) }.not_to yield_control
    end

    it "consumes a repeated enqueued id without yielding another turn" do
      id = "e1"
      first = write("first", enqueued_id: id, now: Time.at(1))
      duplicate = write("duplicate", enqueued_id: id, now: Time.at(2))
      yielded = []

      expect(Samagotchi::Log).to receive(:info).with(:worker, "duplicate_input_dropped", enqueued_id: id)
      inbound.take_input(first) { |prompt| yielded << prompt.text }
      inbound.take_input(duplicate) { |prompt| yielded << prompt.text }

      expect(yielded).to eq(["first"])
      expect(Samagotchi::SessionInbox.find_new_input_files(session_dir)).to be_empty
    end

    # Two files of one id (a retried ask_session's): × took one.
    it "drops a second copy of a message that was taken back" do
      copies = [1, 2].map { |at| write("same", enqueued_id: "e1", delivery: "queue", now: Time.at(at)) }
      expect(Samagotchi::SessionInbox.take_queued_input(session_dir, "e1").first).to eq(:removed)

      expect { |b| inbound.take_input(copies.last, &b) }.not_to yield_control
      expect(File.exist?(copies.last)).to be(false)
    end

    # A removal that loses its file to this claim takes its tombstone back.
    it "looks for a removal only once it is settled" do
      file = write("mine", enqueued_id: "e1", delivery: "queue")
      tombstone = File.join(session_dir, "input", "removed", "e1")
      FileUtils.mkdir_p(File.dirname(tombstone))
      FileUtils.touch(tombstone)
      allow(engine.event_log).to receive(:synchronize).and_wrap_original do |original, &block|
        FileUtils.rm_f(tombstone)
        original.call(&block)
      end
      expect { |b| inbound.take_input(file, &b) }.to yield_control
    end

    it "drops a fallback file already run by a previous worker" do
      id = "e1"
      session.last_turn = Samagotchi::LastTurn.new(enqueued_id: id)
      session.save(state_dir: tmpdir)
      restarted = described_class.new(
        session: Samagotchi::Session.load(session.id, state_dir: tmpdir), state_dir: tmpdir, session_dir: session_dir,
        engine: fake_engine.new(session), event_log: Samagotchi::SessionObserver.new,
        turn_state: Samagotchi::TurnState.new(clock: -> { 0.0 }), context_absorber: absorber, wakes: wakes,
        awaiting_continue: -> { awaiting[0] }, stopped: -> { stopped[0] }, queue_command: ->(*) {}
      )
      fallback = write("already ran", enqueued_id: id)
      yielded = []

      expect(Samagotchi::Log).to receive(:info).with(:worker, "duplicate_input_dropped", enqueued_id: id)
      restarted.take_input(fallback) { |prompt| yielded << prompt.text }

      expect(yielded).to be_empty
      expect(Samagotchi::SessionInbox.find_new_input_files(session_dir)).to be_empty
    end

    it "drops a fallback file whose interrupted turn was settled by the previous worker" do
      id = "e1"
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.interrupted_turn = {
        "id" => "t1", "started_at" => Time.now.iso8601(3), "iteration" => 1, "enqueued_id" => id
      }
      session.save(state_dir: tmpdir)

      restarted_session = Samagotchi::Session.load(session.id, state_dir: tmpdir)
      Samagotchi::TurnCheckpoint.settle(restarted_session, session_dir: session_dir)
      restarted_session.save(state_dir: tmpdir)
      restarted = described_class.new(
        session: restarted_session, state_dir: tmpdir, session_dir: session_dir, engine: fake_engine.new(restarted_session), event_log: Samagotchi::SessionObserver.new,
        turn_state: Samagotchi::TurnState.new(clock: -> { 0.0 }), context_absorber: absorber, wakes: wakes, awaiting_continue: -> { awaiting[0] }, stopped: -> { stopped[0] },
        queue_command: ->(*) {}
      )
      fallback = write("already interrupted", enqueued_id: id)
      yielded = []

      expect(Samagotchi::TurnCheckpoint.settled_turn(session_dir, id))
        .to have_attributes(outcome: "canceled", cancel_reason: "worker_stopped")
      expect(Samagotchi::Log).to receive(:info).with(:worker, "duplicate_input_dropped", enqueued_id: id)
      restarted.take_input(fallback) { |prompt| yielded << prompt.text }

      expect(yielded).to be_empty
      expect(Samagotchi::SessionInbox.find_new_input_files(session_dir)).to be_empty
    end
  end

  describe "#absorb_context" do
    let(:subscription) { Samagotchi::ContextSources::Subscription.blank("ci") }
    let(:note) { { note_id: "ctx-ci-1", text: "ci changed", source: "context" } }
    let(:delivery) do
      Samagotchi::ContextAbsorber::Delivery.new(name: "ci", note: note, subscription: subscription,
                                                wake_note: note.merge(text: "ci changed; wake"))
    end
    let(:batch) { Samagotchi::ContextAbsorber::Batch.new(deliveries: [delivery], signature: "sig") }

    before do
      allow(absorber).to receive(:pending).and_return(batch)
      session.messages = [{ role: "user", content: "hi" }]
    end

    it "takes nothing into a session with no turn yet, unless a turn is about to run" do
      session.messages = []
      expect(inbound.absorb_context).to be_nil
      expect(absorber).not_to have_received(:pending)

      inbound.absorb_context(before_turn: true)
      expect(session.messages.size).to eq(1)
    end

    it "adds the notes as plain ones, saves, then commits the batch" do
      expect(inbound.absorb_context).to be_nil
      expect(saved.messages.last[:note_id]).to eq("ctx-ci-1")
      expect(absorber).to have_received(:commit).with(batch)
    end

    it "commits nothing when the save fails" do
      failing_save
      expect(inbound.absorb_context).to be_nil
      expect(absorber).not_to have_received(:commit)
    end

    it "returns the ContextWake when the source may wake the session, its note the turn's start, the wake stamped" do
      wake = inbound.absorb_context(wake: true)

      expect(wake.name).to eq("ci")
      expect(wake.origin).to eq(Samagotchi::TurnOrigin.new(client_id: "context:ci"))
      expect(session.messages.last).to include(turn_start: true, turn_id: wake.turn_id)
      expect(absorber).to have_received(:commit) do |committed|
        expect(committed.deliveries.first.subscription.wakes_at).not_to be_nil
      end
    end

    it "keeps a wake batch uncommitted through start grace, then wakes it" do
      now = [0]
      grace_wakes = Samagotchi::WorkerWakes.new(grace: 2, clock: -> { now[0] }, max: -> { 10 })
      grace_inbound = described_class.new(session: session, state_dir: tmpdir, session_dir: session_dir, engine: engine, event_log: engine.event_log,
                                          turn_state: turn_state, context_absorber: absorber, wakes: grace_wakes,
                                          awaiting_continue: -> { awaiting[0] }, stopped: -> { stopped[0] },
                                          queue_command: ->(*) {})
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("context.wake").and_return(true)

      expect(grace_inbound.absorb_context(wake: true)).to be_nil
      expect(grace_inbound.context_wake_waiting?).to be(true)
      expect(session.messages.map { |message| message[:note_id] }).not_to include("ctx-ci-1")
      expect(absorber).not_to have_received(:commit)

      now[0] = 3
      expect(grace_inbound.absorb_context(wake: true)).to have_attributes(name: "ci")
      expect(grace_inbound.context_wake_waiting?).to be(false)
      expect(absorber).to have_received(:commit).once
    end

    it "does not defer a wake held by a continue offer" do
      awaiting[0] = true

      expect(inbound.context_wake_waiting?).to be(false)
      expect(inbound.absorb_context(wake: true)).to be_nil
      expect(absorber).to have_received(:commit).with(batch)
      expect(session.messages.last).not_to have_key(:turn_start)
    end

    it "wakes nothing while the wake budget is closed or the source woke lately" do
      awaiting[0] = true
      expect(inbound.absorb_context(wake: true)).to be_nil

      awaiting[0] = false
      lately = delivery.with(subscription: subscription.with(wakes_at: Time.now.iso8601))
      allow(absorber).to receive(:pending).and_return(batch.with(deliveries: [lately]))
      expect(inbound.absorb_context(wake: true)).to be_nil
    end

    it "puts a failed wake's note back as a plain one" do
      wake = inbound.absorb_context(wake: true)
      inbound.unmark_wake(wake)

      expect(engine.rolled_back.last).to eq(Samagotchi::ContextNote.message(**note))
    end

    # Today's log lines of the two wake gates (#context_wake_for, and
    # #context_wake_waiting_for? within the start grace), word for word:
    # which holds write context_wake_held, with which reason and names, and
    # which write nothing.
    describe "the wake gates' log lines" do
      let(:now) { [0] }
      let!(:wakes) { Samagotchi::WorkerWakes.new(grace: 2, clock: -> { now[0] }, max: -> { 3 }, peer_max: -> { 2 }) }
      let(:held) { [] }
      # A second source asking to wake (named like an older peer bundle's
      # outbox: an ordinary source now).
      let(:other_note) { { note_id: "ctx-codex-outbox-1", text: "Codex answered", source: "context" } }
      let(:peer) do
        Samagotchi::ContextAbsorber::Delivery.new(name: "codex-outbox", note: other_note,
                                                  subscription: Samagotchi::ContextSources::Subscription.blank("codex-outbox"),
                                                  wake_note: other_note.merge(text: "Codex answered; wake line"))
      end

      def line(reason, names) = [:worker, "context_wake_held", { reason: reason, names: names }]

      def past_grace = (now[0] = 3)

      before do
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("context.wake").and_return(true)
        allow(Samagotchi::Log).to receive(:info).and_call_original
        allow(Samagotchi::Log).to receive(:info).with(:worker, "context_wake_held", any_args) do |tag, event, **fields|
          held << [tag, event, fields]
        end
      end

      it "past the grace, a spent session.max_wakes logs every source asking, once" do
        past_grace
        3.times { wakes.count! }
        allow(absorber).to receive(:pending).and_return(batch.with(deliveries: [delivery, peer]))

        expect(inbound.absorb_context(wake: true)).to be_nil
        expect(held).to eq([line("max_wakes", "ci,codex-outbox")])
      end

      it "within the grace, a spent session.max_wakes logs the same line once, and the wake doesn't wait" do
        3.times { wakes.count! }

        expect(inbound.absorb_context(wake: true)).to be_nil
        expect(inbound.context_wake_waiting?).to be(false)
        expect(held).to eq([line("max_wakes", "ci")])
      end

      it "a continue offer or a pause logs nothing, within the grace or past it, the budgets spent" do
        3.times { wakes.count!(peer: true) }
        allow(absorber).to receive(:pending).and_return(batch.with(deliveries: [delivery, peer]))

        awaiting[0] = true
        inbound.absorb_context(wake: true)
        past_grace
        inbound.absorb_context(wake: true)
        awaiting[0] = false
        wakes.pause!
        inbound.absorb_context(wake: true)
        now[0] = 0
        inbound.absorb_context(wake: true)
        expect(held).to eq([])
      end

      it "an open gate logs nothing" do
        allow(absorber).to receive(:pending).and_return(batch.with(deliveries: [peer]))

        expect(inbound.absorb_context(wake: true)).to be_nil
        expect(inbound.context_wake_waiting?).to be(true)
        past_grace
        expect(inbound.absorb_context(wake: true)).to have_attributes(name: "codex-outbox")
        expect(held).to eq([])
      end
    end
  end
end
