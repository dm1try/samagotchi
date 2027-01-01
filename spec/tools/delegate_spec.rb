# frozen_string_literal: true

require "timeout"
require "tmpdir"
require "json"
require "spec_helper"
require_relative "../support/worker_fixtures"
require "samagotchi/tools/builtins"
require "samagotchi/tools/delegate"
require "samagotchi/tools/delegate_result"
require "samagotchi/owner_lock"
require "samagotchi/session_manager"
require "samagotchi/reply_wait"
require "support/reply_wait_looks"
require_relative "../support/test_backend"

# delegate / delegate_result: a child session as a visible peer; only its
# final reply (an output/ file) comes back to the parent.
RSpec.describe "delegate tools" do
  include WorkerFixtures

  include ReplyWaitLooks

  let(:tmpdir) { Dir.mktmpdir("delegate-tools") }
  let(:locks) { [] }
  let(:threads) { [] }
  let(:parent) { make(cwd: "/work/app", prompt: "the plan", model: "big-model") }
  let(:cancelled) { [false] }
  let(:peers) do
    Samagotchi::Tools::Peers.new(session_id: parent.id, cwd: parent.working_directory, state_dir: tmpdir,
                                 cancelled: -> { cancelled[0] })
  end
  # A worker's parent: only its Engine gives a relay, and only it gets
  # delegate reports (DelegateWait.reports_mode).
  let(:worker_peers) { peers.dup.tap { |p| p.relay = Object.new } }

  before do |example|
    stub_const("Samagotchi::Tools::DelegateWait::POLL_INTERVAL", 0.05)
    count_reply_wait_looks
    # A reply's session left running in the fixture never gets the worker's
    # save that ReplyWait.settled waits up to SETTLE_SECONDS (1 s) for: 0.1 s
    # here, but in an example about that wait (:real_settle).
    stub_const("Samagotchi::ReplyWait::SETTLE_SECONDS", 0.1) unless example.metadata[:real_settle]
    # The children here are played by the examples, with no worker to boot:
    # the wait doesn't await one (Delegate.await_worker), but in an example
    # about that await (:real_boot).
    allow(Samagotchi::Tools::Delegate).to receive(:await_worker).and_return(:up) unless example.metadata[:real_boot]
    allow(Process).to receive(:spawn).and_return(12_345)
    allow(Process).to receive(:detach)
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("session.max_children").and_return(4)
    # A child whose model id its host's saved list lacks makes
    # ModelProfile.model_warning re-list that host once. No host is up in
    # these examples: the re-list answers nothing and the warning comes from
    # the saved list, as before (spec/model_check_spec.rb covers the
    # re-list).
    allow_any_instance_of(Samagotchi::HostRegistry).to receive(:list_models).and_return(nil)
  end

  after do
    # A wait can return on the reply before its child thread's last step
    # (set_status idle); unjoined, that step's Session.load landed in a later
    # example and broke its `not_to receive(:load)`.
    threads.each { |t| t.join(5) || t.kill }
    locks.each(&:release)
    FileUtils.rm_rf(tmpdir)
  end

  def make(cwd: "/work/app", prompt: "hello", model: "gemma4", parent_id: nil, status: nil, owner: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: cwd, parent_id: parent_id,
                                    now: next_stamp).tap do |s|
      s.last_prompt = prompt
      s.status = status if status
      s.save(state_dir: tmpdir, now: next_stamp)
      own(s, kind: owner) if owner
    end
  end

  def own(session, kind: "worker")
    locks << Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), kind: kind)
  end

  def set_status(session, status, pending_question: :keep, last_turn: nil)
    s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
    s.status = status
    s.pending_question = pending_question unless pending_question == :keep
    s.last_turn = last_turn if last_turn
    s.save(state_dir: tmpdir)
  end

  # +turn+: the turn's id, as a worker names its reply (a new child's
  # first turn: its first_turn_id, the turn its parent's wait is on).
  def write_reply(session, text, turn: nil)
    Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), text,
                                          enqueued_id: turn)
  end

  # A turn that failed as its worker records it: idle, no reply, last_turn moved on.
  def fail_turn(session, at:, turn: nil)
    s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
    s.status = "idle"
    s.last_turn = { "outcome" => "failed", "ended_at" => at, "enqueued_id" => turn }.compact
    s.save(state_dir: tmpdir)
  end

  def session_files = Dir.glob(File.join(tmpdir, "*.json")).map { |p| File.basename(p, ".json") }

  # A host's saved model list, as `chi models` leaves it (ModelListStore).
  def saved_models(ids, host: "default", at: Time.now.to_i)
    require "samagotchi/model_list_store"
    Samagotchi::ModelListStore.save(host, ids, at: at)
  end

  # The child's turn as its worker plays it, on another thread, once the
  # wait has looked.
  def later(&)
    Thread.new do
      looked(1)
      yield
    end.tap { |t| threads << t }
  end

  describe Samagotchi::Tools::Delegate do
    it "needs the asking session and a task" do
      expect(described_class.call("look", peers: nil)).to eq("Error: this session's id is not known here")
      expect(described_class.call("  ", peers: peers)).to eq("Error: give the task, the child's first message")
    end

    it "starts a child in the parent's folder, on its model, with the delegated memory and the task as its first message" do
      parent.thinking = :low
      parent.reasoning_history = :all
      parent.save(state_dir: tmpdir)
      out = described_class.call("count the specs", wait: false, peers: worker_peers)

      ids = session_files - [parent.id]
      expect(ids.size).to eq(1)
      child = Samagotchi::Session.load(ids.first, state_dir: tmpdir)
      expect(child.parent_id).to eq(parent.id)
      expect(child.working_directory).to eq("/work/app")
      expect(child.model_name).to eq("big-model")
      expect(child.preloaded_memory_names).to eq(["system/delegated"])
      expect(child.delegate?).to be(true)
      # Not the parent's own thinking level: a delegate runs at its model's.
      expect(child.thinking).to be_nil
      expect(child.reasoning_history).to be_nil
      expect(child.status).to eq("running")
      expect(child.last_prompt).to eq("count the specs")
      # The task's turn is the parent's, as a follow-up is (CommandIntake).
      expect(child.first_turn_client_id).to eq("delegate:#{parent.id[0, 8]}")
      expect(out).to eq("session: #{child.id}\nstatus: running\nStarted a delegate session; chi brings its reply to you by itself " \
                        "when it ends its turn (a delegate report), starting a turn for it if you are idle. Don't wait for it " \
                        "with delegate_result, also not to collect several children's replies: tell your user what started " \
                        "and end your turn, or keep working. " \
                        "It shows in chi sessions list and the web as a child of this session; the user can attach to it.")
      expect(Process).to have_received(:spawn)
    end

    # The task arrives at the child's intake from its parent, which may
    # send no shell line (CommandIntake): refused before any child starts,
    # so the model can rewrite it. A /word task is the child's text.
    it "refuses a task or a follow-up that starts with !, and starts a /word one as text" do
      expect(described_class.call(" !touch x", wait: false, peers: worker_peers))
        .to eq("Error: #{Samagotchi::CommandIntake::REFUSED}")
      expect(described_class.call("!ls", session: "abcd", wait: false, peers: worker_peers))
        .to eq("Error: #{Samagotchi::CommandIntake::REFUSED}")
      expect(session_files).to eq([parent.id])

      described_class.call("/model x", wait: false, peers: worker_peers)
      child = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
      expect(child.last_prompt).to eq("/model x")
    end

    it "stores the child's model alias resolved, a host prefix kept, and the alias as typed" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("tiny" => "box:gemma-small")

      described_class.call("quick look", model: "tiny", wait: "false", peers: peers)

      child = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
      expect([child.model_name, child.model_typed]).to eq(%w[box:gemma-small tiny])
    end

    it "inherits the parent's alias unless a model is given" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("fast" => "big-model", "slow" => "big-model")
      parent.model_typed = "fast"
      parent.save(state_dir: tmpdir)

      described_class.call("look", wait: false, peers: peers)
      first = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
      expect([first.model_name, first.model_typed]).to eq(%w[big-model fast])

      described_class.call("look again", model: "slow", wait: false, peers: peers)
      second = Samagotchi::Session.load((session_files - [parent.id, first.id]).first, state_dir: tmpdir)
      expect([second.model_name, second.model_typed]).to eq(%w[big-model slow])
    end

    # P3: a snapshot of the parent's own parent_answers (tighten-only).
    it "starts the child with its parent's own parent_answers, none when the parent has none" do
      described_class.call("look", wait: "false", peers: peers)
      first = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
      expect(first.parent_answers).to be_nil

      s = Samagotchi::Session.load(parent.id, state_dir: tmpdir)
      s.parent_answers = "standard"
      s.save(state_dir: tmpdir)
      described_class.call("look again", wait: "false", peers: peers)
      second = Samagotchi::Session.load((session_files - [parent.id, first.id]).first, state_dir: tmpdir)
      expect(second.parent_answers).to eq("standard")
      expect(JSON.parse(File.read(File.join(tmpdir, "#{second.id}.json")))["parent_answers"]).to eq("standard")
    end

    it "starts the child without its parent's own settings (chi --set): the child's recap is config.yml's" do
      s = Samagotchi::Session.load(parent.id, state_dir: tmpdir)
      s.settings = Samagotchi::SessionConfig::Settings.new(core: { "recap.enabled" => false }, bundles: { "cost-cap" => { "cap" => 1 } })
      s.save(state_dir: tmpdir)
      described_class.call("look", wait: "false", peers: peers)
      child = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
      expect(child.settings).to be_empty
      expect(JSON.parse(File.read(File.join(tmpdir, "#{child.id}.json")))["config_settings"]).to eq({})
    end

    describe "a toolkit of its own (toolkit:)" do
      let(:kit_peers) { worker_peers.dup.tap { |p| p.toolkit_names = %w[full lean child coding] } }

      def child_of_parent = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)

      it "starts the child on the toolkit the call names, stored by name in its file" do
        out = described_class.call("build it", toolkit: " coding ", wait: false, peers: kit_peers)

        expect(out).to include("status: running")
        child = child_of_parent
        expect(child.toolkit).to eq(Samagotchi::Toolkit.new(name: "coding"))
        expect(child.toolkit_origin).to eq("chosen")
        file = JSON.parse(File.read(File.join(tmpdir, "#{child.id}.json")))
        expect(file["toolkit"]).to eq({ "name" => "coding", "add" => [], "remove" => [] })
      end

      it "gets the name from the delegate call's own toolkit argument (the built-in's dispatch)" do
        call = { content: "build it", toolkit: "coding", wait: "false" }
        Samagotchi::Tools::Builtins::HANDLERS.fetch("delegate").call(call, tool_kctx(kit_peers))
        expect(child_of_parent.toolkit).to eq(Samagotchi::Toolkit.new(name: "coding"))
      end

      it "starts it on toolkit.child without one (a blank one too)" do
        allow(Samagotchi::Config).to receive(:get).with("toolkit.child").and_return("child")
        described_class.call("look", toolkit: " ", wait: false, peers: kit_peers)
        expect(child_of_parent).to have_attributes(toolkit: Samagotchi::Toolkit.new(name: "child"), toolkit_origin: "default")
      end

      it "refuses a name the parent doesn't know, starting nothing" do
        expect(described_class.call("build it", toolkit: "nope", wait: false, peers: kit_peers))
          .to eq("Error: no toolkit named nope (toolkits: full, lean, child, coding)")
        expect(session_files).to contain_exactly(parent.id)
      end

      it "takes any name when the peers can't tell the kits (no toolkit_names): the child's worker resolves it" do
        described_class.call("build it", toolkit: "mine", wait: false, peers: worker_peers)
        expect(child_of_parent.toolkit).to eq(Samagotchi::Toolkit.new(name: "mine"))
      end

      it "refuses toolkit with session: a follow-up keeps the child's toolkit" do
        child = make(parent_id: parent.id)
        expect(described_class.call("more", session: child.id, toolkit: "coding", wait: false, peers: kit_peers))
          .to eq("Error: toolkit starts a new child; a follow-up keeps the child's toolkit")
      end
    end

    describe "bundles of its own (bundles:)" do
      it "hands the delegate call's own bundles argument to the new session (the built-in's dispatch)" do
        allow(Samagotchi::SessionBundles).to receive(:check!)
        allow(Samagotchi::SessionManager).to receive(:spawn_session).and_call_original
        call = { content: "build it", bundles: "notes, btw", wait: "false" }
        out = Samagotchi::Tools::Builtins::HANDLERS.fetch("delegate").call(call, tool_kctx(worker_peers))
        expect(out).to start_with("session: ")
        expect(Samagotchi::SessionManager).to have_received(:spawn_session).with(hash_including(bundles: %w[notes btw]))
      end

      it "refuses bundles with session, but not a blank one: a follow-up keeps the child's bundles" do
        child = make(parent_id: parent.id)
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_call_original
        expect(described_class.call("more", session: child.id, bundles: "notes", wait: false, peers: worker_peers))
          .to eq("Error: bundles starts a new child; a follow-up keeps the child's bundles")
        expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
        expect(described_class.call("more", session: child.id, bundles: " , ", wait: false, peers: worker_peers))
          .to start_with("session: #{child.id}")
      end
    end

    it "refuses a model whose host isn't configured, creating nothing" do
      out = described_class.call("quick look", model: "nosuch:org/model", wait: "false", peers: peers)

      expect(out).to match(%r{\AError: unknown host 'nosuch' in model 'nosuch:org/model'; the configured hosts are })
      expect(session_files).to contain_exactly(parent.id)
    end

    it "starts the child for an id the host's saved list doesn't have, with the hint as a warning" do
      saved_models(%w[gemma-small qwen3])

      out = described_class.call("quick look", model: "default:gemma-smal", wait: "false", peers: peers)

      expect(out).to start_with("Warning: host 'default' doesn't list model 'gemma-smal' (did you mean: gemma-small?); " \
                                "started it anyway; `chi models` lists what the hosts serve\nsession: ")
      expect(session_files.size).to eq(2)
    end

    it "keeps the reply file's path on a waited result with a warning in front" do
      saved_models(%w[gemma-small qwen3])
      allow(Samagotchi::Tools::DelegateWait).to receive(:call)
        .and_return(Samagotchi::Tools::RefText.new("session: x\nstatus: answered\n---\nhi", "/s/x/output/1.txt"))

      out = described_class.call("quick look", model: "default:gemma-smal", peers: peers)

      expect(out).to start_with("Warning: host 'default'")
      expect(out.ref_path).to eq("/s/x/output/1.txt")
    end

    it "starts the child for an id the host's saved list has" do
      saved_models(%w[gemma-small])

      out = described_class.call("quick look", model: "default:gemma-small", wait: "false", peers: peers)

      expect(out).to start_with("session: ")
      child = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
      expect(child.model_name).to eq("default:gemma-small")
    end

    it "starts the child for an unknown id when the list is stale (a week old)" do
      saved_models(%w[gemma-small], at: Time.now.to_i - Samagotchi::ModelListStore::TTL_SECONDS - 60)

      described_class.call("quick look", model: "default:nosuch", wait: "false", peers: peers)

      expect(session_files.size).to eq(2)
    end

    it "starts the child for a bare id the saved list doesn't have (routing picks the host)" do
      saved_models(%w[gemma-small])

      described_class.call("quick look", model: "nosuch", wait: "false", peers: peers)

      expect(session_files.size).to eq(2)
    end

    it "refuses in a session that is itself a delegate, creating nothing" do
      grand = make(parent_id: "root-session-1234")
      mine = Samagotchi::Tools::Peers.new(session_id: grand.id, cwd: "/work/app", state_dir: tmpdir)

      out = described_class.call("go deeper", peers: mine)

      expect(out).to eq("Error: this session is a delegate of root-session-1234; delegated sessions don't delegate further")
      expect(session_files).to contain_exactly(grand.id)
    end

    it "refuses past session.max_children running children, naming them; finished ones don't count" do
      allow(Samagotchi::Config).to receive(:get).with("session.max_children").and_return(1)
      make(parent_id: parent.id, status: "idle", owner: "worker")
      busy = make(parent_id: parent.id, status: "running", owner: "worker")
      before = session_files

      out = described_class.call("one more", peers: peers)

      expect(out).to eq("Error: 1 delegate of this session is running (the most is 1, session.max_children): #{busy.id[0, 8]}. " \
                        "delegate_result waits for one; `chi sessions stop ID` stops one.")
      expect(described_class.call("one more", peers: worker_peers))
        .to end_with("#{busy.id[0, 8]}. End your turn: a delegate report frees a slot when a child finishes; " \
                     "or stop one with `chi sessions stop ID`.")
      expect(session_files).to match_array(before)
      expect(Process).not_to have_received(:spawn)
    end

    it "counts a child whose worker is still starting (running, no owner yet), not a stale running one" do
      allow(Samagotchi::Config).to receive(:get).with("session.max_children").and_return(1)
      starting = make(parent_id: parent.id, status: "running")
      expect(described_class.call("one more", peers: peers)).to start_with("Error: 1 delegate of this session is running")
      expect(Process).not_to have_received(:spawn)

      path = File.join(tmpdir, "#{starting.id}.json")
      data = JSON.parse(File.read(path))
      File.write(path, JSON.generate(data.merge("updated_at" => (Time.now - 60).iso8601(3))))
      expect(described_class.call("one more", peers: peers, wait: false)).to include("status: running\nStarted a delegate session")
    end

    it "waits for the child's reply and returns only that" do
      parent
      later do
        child = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
        write_reply(child, "42 specs\n", turn: child.first_turn_id)
        set_status(child, "idle")
      end

      out = described_class.call("count the specs", peers: peers)

      child_id = (session_files - [parent.id]).first
      expect(out).to eq("session: #{child_id}\nstatus: answered\n---\n42 specs\n")
    end

    it "reports a turn that ended with no reply once the child was seen running and is idle again" do
      parent
      later do
        child_id = (session_files - [parent.id]).first
        # Every turn's end records last_turn as it goes idle (Engine#end_turn); no outcome: the generic line.
        child = Samagotchi::Session.load(child_id, state_dir: tmpdir)
        set_status(child, "idle", last_turn: { "ended_at" => Time.now.iso8601(3), "enqueued_id" => child.first_turn_id })
      end

      out = described_class.call("count the specs", peers: peers)

      expect(out).to end_with("status: no_answer\nthe child's turn ended without a reply (canceled, failed or empty); its session shows what happened")
    end

    # Between the child's worker going live (its sidecar names turn_ids)
    # and its first turn's mark, the child reads running with no mark: a
    # wait bound to that turn without queued would read it as merged into
    # another turn and take whichever reply came next.
    it "reports the child's first turn by that turn when it ends before its mark is saved, not by the next reply" do
      parent
      later do
        child = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
        live_sidecar_fixture(Samagotchi::Session.session_dir(child.id, state_dir: tmpdir), port: 1,
                                                                                           features: %w[delivery turn_ids])
        write_reply(child, "another turn's reply\n", turn: "wake-1")
        looked(2)
        write_reply(child, "the first turn's reply\n", turn: child.first_turn_id)
        set_status(child, "idle", last_turn: { "ended_at" => Time.now.iso8601(3), "enqueued_id" => child.first_turn_id })
      end

      out = described_class.call("count the specs", timeout: 5, peers: peers)

      expect(out).to end_with("status: answered\n---\nthe first turn's reply\n")
    end

    describe "the one dead-worker rule (ReplyWait::GONE_AFTER)" do
      def child_dir = Samagotchi::Session.session_dir((session_files - [parent.id]).first, state_dir: tmpdir)

      it "says a child whose worker is killed mid-turn is gone after GONE_AFTER, as chi send --wait does" do
        stub_const("Samagotchi::ReplyWait::GONE_AFTER", 0.2)
        parent
        later do
          lock = Samagotchi::OwnerLock.acquire(child_dir, kind: "worker")
          looked(2)
          lock.release
        end

        out = described_class.call("count the specs", timeout: 5, peers: peers)

        expect(out).to include("status: worker_gone\nthe child's worker is gone (it stopped or crashed)")
      end

      it "says at once, once the boot limit passed, that a child whose worker never started did not start", :real_boot do
        stub_const("Samagotchi::WorkerLink::START_LIMIT", 0.2)
        parent

        out = described_class.call("count the specs", timeout: 5, peers: peers)

        child_id = (session_files - [parent.id]).first
        expect(out).to eq("session: #{child_id}\nstatus: worker_gone\nits worker did not start; the message is kept and runs at the " \
                          "session's next start, so don't send it again: chi --resume #{child_id} starts it")
      end

      it "waits for a slow-booting child's worker instead of calling it gone", :real_boot do
        stub_const("Samagotchi::ReplyWait::GONE_AFTER", 0.1)
        stub_const("Samagotchi::WorkerLink::START_LIMIT", 5)
        parent
        Thread.new do
          sleep 0.5 # sleep-ok: the boot, longer than GONE_AFTER
          locks << Samagotchi::OwnerLock.acquire(child_dir, kind: "worker")
          looked(1)
          child = Samagotchi::Session.load((session_files - [parent.id]).first, state_dir: tmpdir)
          write_reply(child, "booted and done\n", turn: child.first_turn_id)
          set_status(child, "idle", last_turn: { "ended_at" => Time.now.iso8601(3), "enqueued_id" => child.first_turn_id })
        end.tap { |t| threads << t }

        out = described_class.call("count the specs", timeout: 5, peers: peers)

        expect(out).to end_with("status: answered\n---\nbooted and done\n")
      end

      # The boot await is part of the call's wait: the parent's Stop ends it
      # and its timeout bounds it, as they do the wait after it.
      it "ends the boot await on the parent's cancel, as a canceled wait", :real_boot do
        stub_const("Samagotchi::WorkerLink::START_LIMIT", 10)
        parent
        Thread.new do
          sleep 0.3 # sleep-ok: the user's Stop while the child boots
          cancelled[0] = true
        end.tap { |t| threads << t }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        out = described_class.call("count the specs", timeout: 20, peers: peers)

        child_id = (session_files - [parent.id]).first
        expect(out).to eq("session: #{child_id}\nstatus: running\nwait canceled; the child keeps running; " \
                          "delegate_result #{child_id} waits again")
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
      end

      it "bounds the boot await by the call's timeout, as a wait that timed out", :real_boot do
        parent
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        out = described_class.call("count the specs", timeout: 1, peers: peers)

        expect(out).to include("status: running\nno reply yet after 1 s; the child keeps running.")
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
      end
    end

    it "reports a first turn that failed before the wait's first look, not a timeout" do
      parent
      allow(Samagotchi::SessionManager).to receive(:spawn_session).and_wrap_original do |original, **kwargs|
        original.call(**kwargs).tap do |child|
          fail_turn(child, at: "2026-09-30T10:00:01.000+02:00", turn: child.first_turn_id)
        end
      end

      out = described_class.call("count the specs", timeout: 2, peers: peers)

      expect(out).to end_with("status: failed\nthe child's turn failed; its session shows what happened")
    end

    describe "a folder of its own (cwd:)" do
      let(:repo) { File.join(File.realpath(tmpdir), "app") }
      let(:parent) { make(cwd: repo, prompt: "the plan", model: "big-model") }

      # Kernel#system, not Open3: this file stubs Process.spawn.
      def git(*args)
        ok = system("git", "-c", "user.name=x", "-c", "user.email=x@x", "-c", "init.defaultBranch=main", *args,
                    out: File::NULL, err: File::NULL)
        raise "git #{args.join(" ")} failed" unless ok
      end

      def child_folder
        id = (session_files - [parent.id]).first
        id && Samagotchi::Session.load(id, state_dir: tmpdir).working_directory
      end

      before do
        git("init", "-q", repo)
        git("-C", repo, "commit", "-q", "--allow-empty", "-m", "init")
      end

      it "starts the child in a linked worktree of the parent's repository, given relative to the parent's folder" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        out = described_class.call("fix it", cwd: "../app-fix", wait: false, peers: worker_peers)

        expect(out).to include("status: running")
        expect(child_folder).to eq(File.join(File.dirname(repo), "app-fix"))
      end

      it "starts the child in a subfolder of the repository" do
        FileUtils.mkdir_p(File.join(repo, "lib"))
        described_class.call("look", cwd: File.join(repo, "lib"), wait: false, peers: worker_peers)

        expect(child_folder).to eq(File.join(repo, "lib"))
      end

      # A chi started from a hook or `rebase --exec`: outside GIT_WORK_TREE, git
      # says the session's own subfolder isn't in a work tree.
      it "asks about the folder given, whatever repo the environment names" do
        FileUtils.mkdir_p(File.join(repo, "lib"))
        other = File.join(File.realpath(tmpdir), "other")
        git("init", "-q", other)

        with_env("GIT_DIR" => File.join(other, ".git"), "GIT_WORK_TREE" => other) do
          described_class.call("look", cwd: File.join(repo, "lib"), wait: false, peers: worker_peers)
        end

        expect(child_folder).to eq(File.join(repo, "lib"))
      end

      it "keeps the parent's folder for a blank cwd" do
        described_class.call("look", cwd: " ", wait: false, peers: worker_peers)

        expect(child_folder).to eq(repo)
      end

      it "refuses another repository, a missing folder and cwd with session:, and starts nothing" do
        other = File.join(File.realpath(tmpdir), "other")
        git("init", "-q", other)
        child = make(parent_id: parent.id, prompt: "first", status: "idle")

        expect(described_class.call("x", cwd: other, wait: false, peers: worker_peers))
          .to eq("Error: cwd must be a folder of this session's project (a worktree or subfolder of it), not #{other}")
        expect(described_class.call("x", cwd: "../nope", wait: false, peers: worker_peers))
          .to eq("Error: cwd #{File.join(File.dirname(repo), "nope")} is not a folder (create the worktree first)")
        expect(described_class.call("x", session: child.id, cwd: repo, wait: false, peers: worker_peers))
          .to eq("Error: cwd starts a new child; a follow-up with session keeps the child's folder")
        expect(session_files).to contain_exactly(parent.id, child.id)
      end

      def not_a_work_tree(folder)
        "Error: cwd #{folder} is not in a work tree of this session's repository (a git dir, or a bare " \
          "repository's folder): give a worktree's folder or a subfolder of one"
      end

      it "refuses the repository's git dir and what is inside it, a linked worktree's own git dir too" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        [".git", ".git/objects", ".git/worktrees/app-fix"].each do |inside|
          expect(described_class.call("x", cwd: inside, wait: false, peers: worker_peers))
            .to eq(not_a_work_tree(File.join(repo, inside)))
        end
        expect(session_files).to eq([parent.id])
      end

      context "in a bare layout (a .bare repository, a .git file pointing at it, worktrees next to it)" do
        let(:container) { File.join(File.realpath(tmpdir), "proj") }
        let(:repo) { File.join(container, "main") }

        before do
          # The outer before made repo a plain repository with a commit:
          # clone it bare, then make repo a worktree of the bare one.
          git("clone", "-q", "--bare", repo, File.join(container, ".bare"))
          FileUtils.rm_rf(repo)
          File.write(File.join(container, ".git"), "gitdir: ./.bare\n")
          git("-C", container, "worktree", "add", "-q", "main", "main")
        end

        it "refuses the container and .bare, and takes another worktree" do
          git("-C", container, "worktree", "add", "-q", "-b", "fix", "fix")

          expect(described_class.call("x", cwd: "..", wait: false, peers: worker_peers)).to eq(not_a_work_tree(container))
          expect(described_class.call("x", cwd: "../.bare", wait: false, peers: worker_peers))
            .to eq(not_a_work_tree(File.join(container, ".bare")))
          expect(described_class.call("x", cwd: "../fix", wait: false, peers: worker_peers)).to include("status: running")
          expect(child_folder).to eq(File.join(container, "fix"))
        end
      end

      it "outside git allows only a subfolder of the parent's folder" do
        plain = File.join(File.realpath(tmpdir), "plain")
        FileUtils.mkdir_p(File.join(plain, "sub"))
        FileUtils.mkdir_p(File.join(File.realpath(tmpdir), "plain-sibling"))
        loose = make(cwd: plain, prompt: "plan")
        loose_peers = Samagotchi::Tools::Peers.new(session_id: loose.id, cwd: plain, state_dir: tmpdir)

        expect(described_class.call("x", cwd: "../plain-sibling", wait: false, peers: loose_peers))
          .to start_with("Error: cwd must be a folder of this session's project")
        expect(described_class.call("x", cwd: "sub", wait: false, peers: loose_peers)).to include("status: running")
      end

      it "in a marked project takes any folder of it, but not a nested repository, a nested marked project or outside" do
        marked = File.join(File.realpath(tmpdir), "notes")
        mark = lambda do |dir|
          FileUtils.mkdir_p(File.join(dir, ".chi"))
          File.write(File.join(dir, Samagotchi::MemoryPaths::MARKER), "")
        end
        mark.call(marked)
        %w[a/deep b].each { |sub| FileUtils.mkdir_p(File.join(marked, sub)) }
        git("init", "-q", File.join(marked, "repo"))
        mark.call(File.join(marked, "inner"))
        FileUtils.mkdir_p(File.join(File.realpath(tmpdir), "elsewhere"))
        session = make(cwd: File.join(marked, "a"), prompt: "plan")
        peers = Samagotchi::Tools::Peers.new(session_id: session.id, cwd: File.join(marked, "a"), state_dir: tmpdir)
        refusal = ->(folder) { "Error: cwd must be a folder of this session's project (a worktree or subfolder of it), not #{folder}" }

        expect(described_class.call("x", cwd: "../repo", wait: false, peers: peers)).to eq(refusal.call(File.join(marked, "repo")))
        expect(described_class.call("x", cwd: "../inner", wait: false, peers: peers)).to eq(refusal.call(File.join(marked, "inner")))
        expect(described_class.call("x", cwd: "../../elsewhere", wait: false, peers: peers))
          .to eq(refusal.call(File.join(File.realpath(tmpdir), "elsewhere")))
        expect(described_class.call("x", cwd: "../b", wait: false, peers: peers)).to include("status: running")
        child = (session_files - [parent.id, session.id]).first
        expect(Samagotchi::Session.load(child, state_dir: tmpdir).working_directory).to eq(File.join(marked, "b"))
      end

      it "in a marked project reached through a symlink takes a subfolder of the parent's folder" do
        marked = File.join(File.realpath(tmpdir), "notes")
        FileUtils.mkdir_p(File.join(marked, ".chi"))
        File.write(File.join(marked, Samagotchi::MemoryPaths::MARKER), "")
        FileUtils.mkdir_p(File.join(marked, "a", "sub"))
        link = File.join(File.realpath(tmpdir), "into-a")
        File.symlink(File.join(marked, "a"), link)
        session = make(cwd: link, prompt: "plan")
        peers = Samagotchi::Tools::Peers.new(session_id: session.id, cwd: link, state_dir: tmpdir)

        expect(described_class.call("x", cwd: "sub", wait: false, peers: peers)).to include("status: running")
        child = (session_files - [parent.id, session.id]).first
        expect(Samagotchi::Session.load(child, state_dir: tmpdir).working_directory).to eq(File.join(marked, "a", "sub"))
      end

      it "from a link inside a marked project out to another folder takes a subfolder of that folder" do
        marked = File.join(File.realpath(tmpdir), "mk")
        FileUtils.mkdir_p(File.join(marked, ".chi"))
        File.write(File.join(marked, Samagotchi::MemoryPaths::MARKER), "")
        target = File.join(File.realpath(tmpdir), "other", "target").tap { |dir| FileUtils.mkdir_p(File.join(dir, "sub")) }
        link = File.join(marked, "lnk").tap { |path| File.symlink(target, path) }
        session = make(cwd: link, prompt: "plan")
        peers = Samagotchi::Tools::Peers.new(session_id: session.id, cwd: link, state_dir: tmpdir)

        expect(described_class.call("x", cwd: "sub", wait: false, peers: peers)).to include("status: running")
        child = (session_files - [parent.id, session.id]).first
        expect(Samagotchi::Session.load(child, state_dir: tmpdir).working_directory).to eq(File.join(target, "sub"))
      end
    end

    describe "a task that names another checkout while the child has no cwd:" do
      let(:repo) { File.join(File.realpath(tmpdir), "app") }
      let(:fix) { File.join(File.dirname(repo), "app-fix") }
      let(:parent) { make(cwd: repo, prompt: "the plan", model: "big-model") }

      def git(*args)
        ok = system("git", "-c", "user.name=x", "-c", "user.email=x@x", "-c", "init.defaultBranch=main", *args,
                    out: File::NULL, err: File::NULL)
        raise "git #{args.join(" ")} failed" unless ok

        ok
      end

      def line(checkout, child_id)
        "Warning: this child runs in #{repo}, but its task names #{checkout}. If it should work there, stop it " \
          "(chi sessions stop #{child_id}) and call delegate again without session, with cwd: #{checkout}."
      end

      # The child's id, as the tool result gives it.
      def child_id(out) = out[/session: ([0-9a-f-]+)/, 1]

      def child_folder
        id = (session_files - [parent.id]).first
        id && Samagotchi::Session.load(id, state_dir: tmpdir).working_directory
      end

      before do
        git("init", "-q", repo)
        git("-C", repo, "commit", "-q", "--allow-empty", "-m", "init")
      end

      it "warns, and still starts the child in the parent's folder" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        out = described_class.call("fix it in ../app-fix", wait: false, peers: worker_peers)

        expect(out).to include(line(fix, child_id(out)))
        expect(out.scan(/^Warning: /).size).to eq(1)
        expect(child_folder).to eq(repo)
      end

      it "warns for a path under the other checkout" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        FileUtils.mkdir_p(File.join(fix, "lib"))

        out = described_class.call("edit #{File.join(fix, "lib", "a.rb")}", wait: false, peers: worker_peers)

        expect(out).to include(line(fix, child_id(out)))
        expect(child_folder).to eq(repo)
      end

      it "says nothing for a folder that only looks like one (app-fix-2)" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        FileUtils.mkdir_p(File.join(File.dirname(repo), "app-fix-2"))

        out = described_class.call("look at #{File.join(File.dirname(repo), "app-fix-2")}",
                                   wait: false, peers: worker_peers)

        expect(out).to start_with("session: ")
        expect(out).not_to include("Warning")
      end

      it "warns for ../name with no clause of its own" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        out = described_class.call("../app-fix has the failing spec", wait: false, peers: worker_peers)

        expect(out).to include(line(fix, child_id(out)))
      end

      it "says nothing from a worktree parent whose task names the main checkout" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        worktree_parent = make(cwd: fix, prompt: "the plan", model: "big-model")
        fix_peers = Samagotchi::Tools::Peers.new(session_id: worktree_parent.id, cwd: fix, state_dir: tmpdir)

        out = described_class.call("check #{repo} too", wait: false, peers: fix_peers)

        expect(out).to start_with("session: ")
        expect(out).not_to include("Warning")
        expect(Samagotchi::Session.load(out[/session: ([0-9a-f-]+)/, 1], state_dir: tmpdir).working_directory).to eq(fix)
      end

      it "warns from a worktree parent that names a sibling worktree" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        git("-C", repo, "worktree", "add", "-q", "../app-other", "-b", "other/thing")
        other = File.join(File.dirname(repo), "app-other")
        worktree_parent = make(cwd: fix, prompt: "the plan", model: "big-model")
        fix_peers = Samagotchi::Tools::Peers.new(session_id: worktree_parent.id, cwd: fix, state_dir: tmpdir)

        out = described_class.call("copy #{File.join(other, "lib", "a.rb")}", wait: false, peers: fix_peers)

        expect(out).to include("this child runs in #{fix}, but its task names #{other}. If it should work there")
        expect(Samagotchi::Session.load(child_id(out), state_dir: tmpdir).working_directory).to eq(fix)
      end

      it "attributes a nested worktree's path to that worktree, not to main" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        nested = File.join(fix, "nested")
        git("-C", fix, "worktree", "add", "-q", "nested", "-b", "nested/thing")

        out = described_class.call("work in #{nested}", wait: false, peers: worker_peers)

        expect(out).to include(line(nested, child_id(out)))
        expect(out.scan(/^Warning: /).size).to eq(1)
      end

      it "says nothing for a child whose folder is a subfolder of the checkout its task names" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        nested = File.join(fix, "nested")
        git("-C", fix, "worktree", "add", "-q", "nested", "-b", "nested/thing")
        FileUtils.mkdir_p(File.join(nested, "lib"))
        holder = make(cwd: nested, prompt: "the plan", model: "big-model")
        holder_peers = Samagotchi::Tools::Peers.new(session_id: holder.id, cwd: nested, state_dir: tmpdir)

        out = described_class.call("edit #{File.join(nested, "lib", "a.rb")}", wait: false, peers: holder_peers)

        expect(out).not_to include("Warning")
        expect(Samagotchi::Session.load(child_id(out), state_dir: tmpdir).working_directory).to eq(nested)
      end

      it "follows a symlinked path to its checkout" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        link = File.join(File.dirname(repo), "linkfix")
        File.symlink(fix, link)

        out = described_class.call("see #{link}", wait: false, peers: worker_peers)

        expect(out).to include(line(fix, child_id(out)))
      end

      it "reads ~/ as the home folder" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        original = ENV["HOME"]
        ENV["HOME"] = File.dirname(repo)

        out = described_class.call("work in ~/app-fix", wait: false, peers: worker_peers)

        expect(out).to include(line(fix, child_id(out)))
      ensure
        ENV["HOME"] = original
      end

      it "warns with trailing punctuation and backticks around the path" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        [
          ["work in ../app-fix.", "#{fix}."],
          ["run `../app-fix` there", "`#{fix}`"],
          ["cd ../app-fix/ and build", "#{fix}/"]
        ].each do |task, named|
          out = described_class.call(task, wait: false, peers: worker_peers)
          expect(out).to include(line(fix, child_id(out))), "no warning for #{named}"
        end
      end

      it "says nothing for a URL or a path of no checkout" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        out = described_class.call("open https://example.com/app-fix and http://127.0.0.1:8080/api/sessions",
                                   wait: false, peers: worker_peers)

        expect(out).not_to include("Warning")
        expect(described_class.call("see /no/such/dir", wait: false, peers: worker_peers)).not_to include("Warning")
      end

      it "says nothing for the checkout holding the child's folder, or a subfolder of it" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        FileUtils.mkdir_p(File.join(repo, "lib"))

        expect(described_class.call("stay in #{repo}", wait: false, peers: worker_peers)).not_to include("Warning")
        sub_peers = Samagotchi::Tools::Peers.new(session_id: parent.id, cwd: File.join(repo, "lib"), state_dir: tmpdir)
        expect(described_class.call("in #{File.join(repo, "lib")}", wait: false, peers: sub_peers)).not_to include("Warning")
      end

      it "says nothing for a worktree that was deleted" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        FileUtils.rm_rf(fix)

        expect(described_class.call("work in #{fix}", wait: false, peers: worker_peers)).not_to include("Warning")
      end

      it "says nothing when the task has no path at all" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        expect(described_class.call("count the specs", wait: false, peers: worker_peers)).not_to include("Warning")
      end

      it "says nothing when cwd: is given, even the parent's own folder" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        expect(described_class.call("work in ../app-fix, cwd later", cwd: repo, wait: false, peers: worker_peers))
          .not_to include("Warning")
        expect(described_class.call("fix it", cwd: "../app-fix", wait: false, peers: worker_peers)).not_to include("Warning")
      end

      it "says nothing outside a repository" do
        plain = File.join(File.realpath(tmpdir), "plain")
        FileUtils.mkdir_p(File.join(File.realpath(tmpdir), "plain-sibling"))
        loose = make(cwd: plain, prompt: "plan")
        loose_peers = Samagotchi::Tools::Peers.new(session_id: loose.id, cwd: plain, state_dir: tmpdir)

        out = described_class.call("see ../plain-sibling", wait: false, peers: loose_peers)

        expect(out).not_to include("Warning")
        expect(out).to include("status: running")
      end

      context "in a bare layout (a .bare repository, worktrees next to it)" do
        let(:container) { File.join(File.realpath(tmpdir), "proj") }
        let(:repo) { File.join(container, "main") }

        before do
          git("clone", "-q", "--bare", repo, File.join(container, ".bare"))
          FileUtils.rm_rf(repo)
          File.write(File.join(container, ".git"), "gitdir: ./.bare\n")
          git("-C", container, "worktree", "add", "-q", "main", "main")
          git("-C", container, "worktree", "add", "-q", "-b", "fix", "fix")
        end

        it "warns for another worktree of the bare repository" do
          out = described_class.call("work in ../fix", wait: false, peers: worker_peers)

          expect(out).to include("its task names #{File.join(container, "fix")}")
        end
      end

      it "says nothing on a follow-up: it keeps the child's folder" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        child = make(parent_id: parent.id, cwd: repo, prompt: "first task", status: "idle")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
          Samagotchi::SessionManager::DeliverResult.new(status: :refused, via: :bridge, code: 409,
                                                        ack: { "error" => "not_running" })
        )

        out = described_class.call("now in ../app-fix", session: child.id, wait: false, peers: worker_peers)

        expect(out).not_to include("Warning")
        expect(out).to start_with("Error:")
      end

      it "puts the model warning first, then this one" do
        saved_models(%w[gemma-small])
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")

        out = described_class.call("fix it in ../app-fix", model: "default:gemma-smal", wait: false, peers: worker_peers)

        expect(out).to start_with("Warning: host 'default' doesn't list model 'gemma-smal' (did you mean: gemma-small?); " \
                                  "started it anyway; `chi models` lists what the hosts serve\n")
        expect(out.lines[1]).to eq("#{line(fix, child_id(out))}\n")
      end

      it "still starts the child when the check itself raises" do
        git("-C", repo, "worktree", "add", "-q", "../app-fix", "-b", "fix/thing")
        allow(Samagotchi::MemoryPaths).to receive(:common_git_dir).and_raise(StandardError, "boom")

        out = described_class.call("fix it in ../app-fix", wait: false, peers: worker_peers)

        expect(out).to start_with("session: ")
        expect(out).not_to include("Warning")
        expect(child_folder).to eq(repo)
      end
    end

    describe "a follow-up (session:)" do
      let(:child) { make(parent_id: parent.id, prompt: "first task", status: "idle") }

      it "only reaches this session's children" do
        stranger = make(prompt: "someone else's")
        expect(described_class.call("and?", session: stranger.id[0, 8], peers: peers))
          .to eq("Error: #{stranger.id[0, 8]} is not a delegate of this session; send_note reaches any session")
        expect(described_class.call("and?", session: "nope", peers: peers))
          .to eq("Error: no session nope (list_sessions shows them)")
      end

      # A child whose worker idle-exited: deliver_turn wakes one and, with no
      # Bridge up in time, leaves the message as a file; the wait awaits the
      # woken worker before its gone rule runs.
      it "awaits the worker a follow-up woke before it calls the child gone", :real_boot do
        stub_const("Samagotchi::SessionManager::TURN_BRIDGE_WAIT", 0.2)
        stub_const("Samagotchi::ReplyWait::GONE_AFTER", 0.1)
        stub_const("Samagotchi::WorkerLink::START_LIMIT", 5)
        child
        dir = Samagotchi::Session.session_dir(child.id, state_dir: tmpdir)
        Thread.new do
          sleep 0.5 # sleep-ok: the woken worker's boot, longer than GONE_AFTER
          locks << Samagotchi::OwnerLock.acquire(dir, kind: "worker")
          looked(1)
          write_reply(child, "the follow-up's answer")
          set_status(child, "idle")
        end.tap { |t| threads << t }

        out = described_class.call("and the second?", session: child.id[0, 8], timeout: 5, peers: peers)

        expect(out).to eq("session: #{child.id}\nstatus: answered\n---\nthe follow-up's answer")
      end

      # Pick 1 (R3): a follow-up doesn't restart a child its owner stopped.
      it "says a stopped child stays stopped, and starts no worker" do
        allow(Samagotchi::SessionManager).to receive(:resume_session)
        Samagotchi::Session.mark_stopped(child.id, state_dir: tmpdir)

        expect(described_class.call("and?", session: child.id[0, 8], peers: peers))
          .to eq("Error: session #{child.id[0, 8]} refused: #{Samagotchi::SessionManager::DeliverResult::STOPPED["detail"]}")
        expect(Samagotchi::Session.stopped_marker?(child.id, state_dir: tmpdir)).to be(true)
        expect(Samagotchi::SessionManager).not_to have_received(:resume_session)
      end

      it "tells the child when nobody is there for the parent's turn: a new child, waited for or not, and a follow-up" do
        senders = []
        allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |_id, client_id:, **|
          senders << client_id
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge)
        end
        allow(Samagotchi::Tools::DelegateWait).to receive(:call).and_return("session: x")
        new_sender = lambda do |wait|
          before = session_files
          described_class.call("look", wait: wait, peers: worker_peers)
          Samagotchi::Session.load((session_files - before).first, state_dir: tmpdir).first_turn_client_id
        end

        described_class.call("and?", session: child.id, wait: false, peers: worker_peers)
        attended = [new_sender.call(false), new_sender.call(true)]
        allow(worker_peers).to receive(:unattended?).and_return(true)
        described_class.call("and?", session: child.id, wait: false, peers: worker_peers)
        unattended = [new_sender.call(false), new_sender.call(true)]

        plain = "delegate:#{parent.id[0, 8]}"
        expect(senders).to eq([plain, "#{plain}:unattended"])
        expect(attended).to eq([plain, plain])
        expect(unattended).to eq(["#{plain}:unattended"] * 2)
      end

      it "delivers the message as delegate:<parent> and returns the reply after it, not the earlier one" do
        write_reply(child, "the first answer")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |id, prompt:, client_id:, state_dir:|
          expect([id, prompt, client_id, state_dir]).to eq([child.id, "and the second?", "delegate:#{parent.id[0, 8]}", tmpdir])
          later do
            set_status(child, "running")
            looked(2)
            write_reply(child, "the second answer")
            set_status(child, "idle")
          end
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge)
        end

        out = described_class.call("and the second?", session: child.id[0, 8], peers: peers)

        expect(out).to eq("session: #{child.id}\nstatus: answered\n---\nthe second answer")
      end

      # The child's turn the follow-up joins (DelegateCursor#turn): its own
      # reply comes back, not a newer one of a turn queued behind it.
      describe "the follow-up's turn (turn_ids)" do
        let(:child_dir) { Samagotchi::Session.session_dir(child.id, state_dir: tmpdir) }

        def sidecar(features) = live_sidecar_fixture(child_dir, port: 1, features: features)

        def run_turn(id)
          s = Samagotchi::Session.load(child.id, state_dir: tmpdir)
          s.status = "running"
          s.interrupted_turn = { "iteration" => 1, "enqueued_id" => id }.compact
          s.save(state_dir: tmpdir)
        end

        def end_turn(id)
          s = Samagotchi::Session.load(child.id, state_dir: tmpdir)
          s.status = "idle"
          s.interrupted_turn = nil
          s.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: Time.now.iso8601(3), enqueued_id: id)
          s.save(state_dir: tmpdir)
        end

        def turn_reply(text, id)
          Samagotchi::SessionInbox.write_output(child_dir, text, enqueued_id: id)
        end

        def cursor = Samagotchi::Tools::DelegateCursors.get(parent.id, child.id, state_dir: tmpdir)

        def deliver_acking(id)
          allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge, ack: { "enqueued_id" => id }))
        end

        it "is its own id while a turn runs; merged into it (its record), the wait takes that turn's reply over a queued turn's newer one" do
          sidecar(%w[delivery turn_ids])
          run_turn("x1")
          deliver_acking("f1")

          expect(described_class.call("and this", session: child.id, wait: false, peers: peers)).to include("status: running")
          expect(cursor.turn).to eq("f1")

          Samagotchi::SessionInbox.mark_merged(child_dir, "f1", into: "x1")
          turn_reply("x1 with the follow-up", "x1")
          end_turn("x1")
          turn_reply("queued answer", "q1")
          out = Samagotchi::Tools::DelegateResult.call(session: child.id, timeout: 2, peers: peers)
          expect(out).to end_with("---\nx1 with the follow-up")
          # Reported: the next wait looks for a later turn, the reply not repeated.
          expect(cursor.turn).to be_nil
        end

        # The running turn ended before its drain took the follow-up: it
        # runs as a turn of its own, whose reply is the answer.
        it "gets its own turn's reply when the running turn ended without taking it, not the ended turn's" do
          sidecar(%w[delivery turn_ids])
          run_turn("x1")
          deliver_acking("f1")
          Samagotchi::SessionInbox.write_input(child_dir, prompt: "and this", enqueued_id: "f1")
          described_class.call("and this", session: child.id, wait: false, peers: peers)

          turn_reply("x1 answer", "x1")
          end_turn("x1")
          later do
            file = Samagotchi::SessionInbox.find_new_input_files(child_dir).first
            processing = Samagotchi::SessionInbox.claim_input_file(file)
            run_turn("f1")
            turn_reply("f1 answer", "f1")
            end_turn("f1")
            FileUtils.rm_f(processing)
          end
          expect(Samagotchi::Tools::DelegateResult.call(session: child.id, timeout: 5, peers: peers)).to end_with("---\nf1 answer")
        end

        it "is the ack's id when the child is idle (the follow-up runs as its own turn)" do
          sidecar(%w[delivery turn_ids])
          deliver_acking("f1")

          described_class.call("and this", session: child.id, wait: false, peers: peers)

          expect(cursor.turn).to eq("f1")
        end

        it "is none from a worker without turn_ids; its own id beside a running turn with no id" do
          sidecar(%w[delivery])
          deliver_acking("f1")
          described_class.call("and this", session: child.id, wait: false, peers: peers)
          expect(cursor.turn).to be_nil

          sidecar(%w[delivery turn_ids])
          run_turn(nil)
          described_class.call("and that", session: child.id, wait: false, peers: peers)
          expect(cursor.turn).to eq("f1")
        end

        it "is kept through a question the turn asks, and cleared once its end is reported" do
          sidecar(%w[delivery turn_ids])
          run_turn("x1")
          deliver_acking("f1")
          described_class.call("and this", session: child.id, wait: false, peers: peers)
          Samagotchi::SessionInbox.mark_merged(child_dir, "f1", into: "x1")
          set_status(child, "running", pending_question: { id: "q9", question: "Which one?", options: %w[A B] })

          expect(Samagotchi::Tools::DelegateResult.call(session: child.id, timeout: 2, peers: peers)).to include("status: question")
          expect(cursor.turn).to eq("f1")

          set_status(child, "running", pending_question: nil)
          later do
            turn_reply("x1 done", "x1")
            end_turn("x1")
          end
          expect(Samagotchi::Tools::DelegateResult.call(session: child.id, timeout: 2, peers: peers)).to end_with("---\nx1 done")
          expect(cursor.turn).to be_nil
        end
      end

      it "reports a follow-up that failed fast after an earlier failure, not a timeout" do
        fail_turn(child, at: "2026-09-30T10:00:01.000+02:00")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn) do
          fail_turn(child, at: "2026-09-30T10:00:05.000+02:00")
          Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge)
        end

        out = described_class.call("try again", session: child.id, timeout: 2, peers: peers)

        expect(out).to end_with("status: failed\nthe child's turn failed; its session shows what happened")
        # Handed over once: the next wait looks for a later turn.
        expect(Samagotchi::Tools::DelegateResult.call(session: child.id, timeout: 1, peers: peers)).to include("status: running")
      end

      it "says why a refused follow-up was refused, in chi send's words" do
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(
          Samagotchi::SessionManager::DeliverResult.new(status: :refused, via: :bridge, code: 409,
                                                        ack: Samagotchi::Delivery::QUEUE_UNAVAILABLE)
        )

        expect(described_class.call("more", session: child.id, peers: peers))
          .to eq("Error: session #{child.id[0, 8]} refused: #{Samagotchi::Delivery::QUEUE_UNAVAILABLE["detail"]}")
      end

      it "names a delivery that did not go through" do
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :refused, via: :bridge, ack: { "error" => "bad_images" }))
        expect(described_class.call("x", session: child.id, peers: peers)).to eq("Error: session #{child.id[0, 8]} failed: could not queue it")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :timeout, via: :bridge, ack: { "detail" => Samagotchi::SessionManager::Arrival::NOT_SENT }))
        expect(described_class.call("x", session: child.id, peers: peers))
          .to eq("Error: session #{child.id[0, 8]} failed: the session's worker did not answer, so the message was not sent")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :timeout, via: :bridge, ack: Samagotchi::SessionManager::Arrival.unknown_ack))
        expect(described_class.call("x", session: child.id, peers: peers))
          .to eq("Error: session #{child.id[0, 8]} failed: the session's worker did not confirm the message, so it isn't known whether it arrived; " \
                 "check the session before you send it again (list_sessions shows whether it runs, the messages that wait there and its last prompt)")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :failed))
        expect(described_class.call("x", session: child.id, peers: peers)).to eq("Error: the message to session #{child.id[0, 8]} could not be written")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_raise(Samagotchi::SessionManager::OwnedByTUI.new(child.id))
        expect(described_class.call("x", session: child.id, peers: peers))
          .to eq("Error: session #{child.id[0, 8]} is in use by a one-turn chi --non-interactive run or an older chi's terminal, which can't take a delegated message")
      end

      it "returns at once without waiting" do
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge))
        out = described_class.call("more", session: child.id, wait: false, peers: worker_peers)
        expect(out).to start_with("session: #{child.id}\nstatus: running\nSent the follow-up to delegate #{child.id[0, 8]}; chi brings its reply")
      end

      it "says delegate_result waits for the reply when delegate reports are off" do
        allow(Samagotchi::Config).to receive(:get).with("session.delegate_reports").and_return("off")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge))
        out = described_class.call("more", session: child.id, wait: false, peers: worker_peers)
        expect(out).to include("Sent the follow-up to delegate #{child.id[0, 8]}; delegate_result waits for its reply.")
      end

      it "says the reply joins the next turn, not a wake, when delegate reports queue" do
        allow(Samagotchi::Config).to receive(:get).with("session.delegate_reports").and_return("queue")
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge))
        out = described_class.call("more", session: child.id, wait: false, peers: worker_peers)
        expect(out).to include("; chi adds its reply to your next turn by itself (a delegate report; you aren't woken while idle); " \
                               "don't poll with delegate_result.")
      end

      it "promises no report to a parent that can't get one (a -p one-shot: no relay)" do
        allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_return(Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge))
        out = described_class.call("more", session: child.id, wait: false, peers: peers)
        expect(out).to include("Sent the follow-up to delegate #{child.id[0, 8]}; delegate_result waits for its reply.")
        expect(out).not_to include("delegate report")
      end
    end
  end

  describe Samagotchi::Tools::DelegateWait do
    let(:child) { make(parent_id: parent.id, prompt: "task", status: "running", owner: "worker") }

    def wait(timeout: 5) = described_class.call(child.id, peers: peers, timeout: timeout)

    it "returns a reply already on disk at once, also from a child whose worker is gone" do
      idle = make(parent_id: parent.id, prompt: "done long ago", status: "idle")
      write_reply(idle, "saved reply")

      out = described_class.call(idle.id, peers: peers, timeout: 5)
      expect(out).to eq("session: #{idle.id}\nstatus: answered\n---\nsaved reply")
      # The reply's file: ToolRunner's cut of a long reply names it.
      reply_dir = File.join(Samagotchi::Session.session_dir(idle.id, state_dir: tmpdir), "output")
      expect(out.ref_path).to eq(File.join(reply_dir, Dir.children(reply_dir).first))
      expect(File.read(out.ref_path)).to eq("saved reply")
      # Given once: the next wait does not repeat it.
      expect(described_class.call(idle.id, peers: peers, timeout: 0)).to include("status: running\nno reply yet after 0 s")
    end

    it "returns early while the child waits for an approval or a question, with the whole question" do
      set_status(child, "running", pending_question: { id: "q1", kind: "approval", question: "Run rm?" })
      expect(wait).to eq("session: #{child.id}\nstatus: question\nChild #{child.id} is waiting for an answer (approval): Run rm?\n  " \
                         "allowing it is up to your user: deny it, and tell your user\n  " \
                         "deny: chi answer #{child.id} --question q1 --option Deny --text WHY\n  " \
                         "or leave it open: tell your user it waits in chi web (session #{child.id[0, 8]}); " \
                         "chi send --wait --format json #{child.id} waits until they answer\n" \
                         "delegate_result #{child.id} waits again once it is answered.")

      set_status(child, "running", pending_question: { id: "q2", question: "Which one?", options: %w[A B] })
      expect(wait).to include("status: question\nChild #{child.id} is waiting for an answer (question): Which one?\n    " \
                              "1. A\n    2. B\n  answer: chi answer #{child.id} --question q2 --option N\n")
    end

    it "hands a child's step-limit question back to the parent model (not relayed): continue, follow up or report" do
      set_status(child, "idle", pending_question: { id: "c1", kind: "continue", header: "Step limit",
                                                    question: "The turn ran out of iterations (100 steps) before it answered. Continue it?",
                                                    options: %w[Continue Stop], allow_freeform: true, limit: 100 })
      out = wait
      expect(out).to start_with("session: #{child.id}\nstatus: question\nChild #{child.id} is waiting for an answer (continue): Step limit\n")
      expect(out).to include("  continue: chi answer #{child.id} --question c1 --option Continue\n")
      expect(out).to include("  stop: chi answer #{child.id} --question c1 --option Stop --text WHY")
      expect(out).to include("send it a narrower follow-up with delegate session: #{child.id} (that drops the question)")
      expect(out).to end_with("delegate_result #{child.id} waits again once it is answered.")

      # A delegate report of it (ChildReports) says chi brings the next reply instead.
      report = described_class.finish(Samagotchi::ReplyWait.call(child.id, state_dir: tmpdir, cursor: nil, timeout: 0),
                                      child.id, timeout: 0, report: true)
      expect(report).to include("  continue: chi answer #{child.id} --question c1 --option Continue\n")
      expect(report).to end_with("chi brings the child's next reply here by itself; don't wait for it with delegate_result.")
      expect(report).not_to include("waits again")
    end

    # P3: the guidance follows the child session's own, stricter parent_answers.
    it "offers only Stop on a child's step-limit question when the child's own level is hard" do
      allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return("soft")
      s = Samagotchi::Session.load(child.id, state_dir: tmpdir)
      s.parent_answers = "hard"
      s.save(state_dir: tmpdir)
      set_status(child, "idle", pending_question: { id: "c1", kind: "continue", header: "Step limit",
                                                    question: "The turn ran out of iterations (100 steps). Continue it?",
                                                    options: %w[Continue Stop], allow_freeform: true, limit: 100 })
      out = wait
      expect(out).to include("continuing it is up to your user (parent_answers: hard (this session))")
      expect(out).not_to include("--option Continue")
      expect(out).to include("or stop it (the chi answer Stop command above")
    end

    it "says the child's worker is gone, not that its question waits, when the worker died asking" do
      dead = make(parent_id: parent.id, prompt: "task", status: "running")
      set_status(dead, "running", pending_question: { id: "q1", question: "Which one?" })

      out = described_class.call(dead.id, peers: peers, timeout: 5, owner_grace: 0.1)
      expect(out).to eq("session: #{dead.id}\nstatus: worker_gone\nthe child's worker is gone (it stopped or crashed); " \
                        "delegate with session: #{dead.id} starts it again with a message")
    end

    it "returns when the parent's turn is canceled; the child keeps running" do
      child
      later { cancelled[0] = true }

      expect(wait).to eq("session: #{child.id}\nstatus: running\nwait canceled; the child keeps running; delegate_result #{child.id} waits again")
      expect(Samagotchi::Session.load(child.id, state_dir: tmpdir).status).to eq("running")
    end

    describe "a message from the user waiting for this turn (Peers#input_waiting?)" do
      let(:message) { [false] }
      let(:asking) do
        peers.dup.tap do |p|
          p.define_singleton_method(:input_waiting?) { message_flag[0] }
          flag = message
          p.define_singleton_method(:message_flag) { flag }
        end
      end

      def waited(timeout: 5) = described_class.call(child.id, peers: asking, timeout: timeout)

      it "ends the wait with no reply yet, the child untouched, within a poll" do
        child
        later { message[0] = true }

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect(waited(timeout: 30)).to eq("session: #{child.id}\nstatus: running\nno reply yet: a message from the user is waiting; " \
                                          "the child keeps running. Read the message first. delegate_result #{child.id} waits " \
                                          "again; chi --attach #{child.id} shows it.")
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(5, below: 30)
        expect(Samagotchi::Session.load(child.id, state_dir: tmpdir).status).to eq("running")
        expect(Samagotchi::Tools::DelegateCursors.get(parent.id, child.id, state_dir: tmpdir).baseline).to be_nil
      end

      it "says a delegate report brings the reply to a parent that gets them" do
        allow(Samagotchi::Config).to receive(:get).with("session.delegate_reports").and_return("wake")
        asking.relay = Object.new
        message[0] = true

        expect(waited).to eq("session: #{child.id}\nstatus: running\nno reply yet: a message from the user is waiting; the child " \
                             "keeps running. Read the message first. chi brings its reply as a delegate report; delegate_result " \
                             "#{child.id} waits again only if this turn needs it.")
      end

      it "lets an arrived reply, a question and a cancel win, and a crashed child too" do
        message[0] = true
        write_reply(child, "the reply")
        expect(waited).to end_with("status: answered\n---\nthe reply")

        set_status(child, "running", pending_question: { id: "q1", kind: "approval", question: "Run rm?" })
        expect(waited).to include("status: question")

        cancelled[0] = true
        set_status(child, "running", pending_question: nil)
        expect(waited).to include("wait canceled; the child keeps running")
        cancelled[0] = false

        set_status(child, "error")
        expect(waited).to include("status: error")
      end

      it "doesn't move the cursor: the reply it didn't wait for still comes" do
        message[0] = true
        expect(waited).to include("a message from the user is waiting")
        message[0] = false
        write_reply(child, "late reply")
        expect(waited).to end_with("status: answered\n---\nlate reply")
      end

      it "returns what a reserved report (report_claim) says, as a timeout does" do
        claim = Samagotchi::Tools::ReportClaim.new(id: "c1", file: nil, cursor: Samagotchi::Tools::DelegateCursor.empty)
        Samagotchi::Tools::DelegateCursors.update(parent.id, child.id, state_dir: tmpdir) { |c| c.with(report_claim: claim) }
        expect(described_class.call(child.id, peers: peers, timeout: 0))
          .to eq("session: #{child.id}\nstatus: reported\nThe child's latest status was already reported to this session.")

        message[0] = true
        expect(waited).to eq("session: #{child.id}\nstatus: reported\nThe child's latest status was already reported to this session.")
      end
    end

    it "returns a crashed or stopped child at once" do
      set_status(child, "error")
      s = Samagotchi::Session.load(child.id, state_dir: tmpdir)
      s.last_prompt = "boom"
      s.save(state_dir: tmpdir)
      expect(wait).to eq("session: #{child.id}\nstatus: error\nthe child's worker failed: boom; its session shows what happened")

      set_status(child, "stopped")
      expect(wait).to include("status: stopped\nthe child was stopped (chi sessions stop)")
    end

    it "says that a crashed child's task is kept for its next start" do
      result = Samagotchi::ReplyWait::Result.new(status: :error, text: "boom", message_kept: true)
      expect(described_class.finish(result, child.id, timeout: 5)).to eq(
        "session: #{child.id}\nstatus: error\nthe child's worker failed: boom; the message is kept and runs at the session's " \
        "next start, so don't send it again: chi --resume #{child.id} starts it; its session shows what happened"
      )
    end

    it "times out with the attach hint while the child still runs" do
      child
      expect(wait(timeout: 0)).to eq("session: #{child.id}\nstatus: running\nno reply yet after 0 s; the child keeps running. " \
                                     "delegate_result #{child.id} waits again; chi --attach #{child.id} shows it.")
    end

    it "keeps waiting on an idle child it never saw running (a follow-up not picked up yet)", :real_settle do
      set_status(child, "idle")
      later do
        set_status(child, "running")
        looked(2)
        write_reply(child, "late reply")
        set_status(child, "idle")
      end

      expect(wait).to end_with("status: answered\n---\nlate reply")
    end

    it "cuts a long reply head and tail, like an execute result" do
      write_reply(child, ("a" * 40_000) + "MIDDLE" + ("z" * 40_000))

      out = wait
      expect(out).to include("status: answered\n---\ntruncated=true\npreview_strategy=head_tail\nreply_bytes=80006")
      expect(out).to include("[TRUNCATED_PREVIEW_HEAD]\n" + ("a" * 100))
      expect(out).to include("[TRUNCATED_PREVIEW_TAIL]")
      expect(out).not_to include("MIDDLE")
      expect(out.bytesize).to be < 14_000
    end

    it "says so when the child's session is gone" do
      expect(described_class.call("no-such-id", peers: peers, timeout: 1)).to eq("Error: no session no-such-id")
    end

    # A timeout or a cancel leaves the cursor where it was, so the reply
    # still comes as a delegate report to a parent that gets them.
    describe "what a timeout, a cancel or an open question says about the reply to come" do
      let(:mode) { ["wake"] }

      before { allow(Samagotchi::Config).to receive(:get).with("session.delegate_reports") { mode[0] } }

      def timed_out(p) = described_class.call(child.id, peers: p, timeout: 0)

      def canceled(p)
        child
        cancelled[0] = true
        described_class.call(child.id, peers: p, timeout: 5)
      end

      # A new question each time: one reported already isn't reported again.
      def asked(p)
        @asked = @asked.to_i + 1
        set_status(child, "running", pending_question: { id: "q#{@asked}", question: "Which one?", options: %w[A B] })
        described_class.call(child.id, peers: p, timeout: 5)
      end

      it "wake: the reply comes as a delegate report, also after the turn ends; waiting again only if this turn needs it" do
        expect(timed_out(worker_peers)).to eq("session: #{child.id}\nstatus: running\nno reply yet after 0 s; the child keeps running. " \
                                              "chi brings its reply here by itself as a delegate report when it ends its turn " \
                                              "(also after you end yours), so carry on or end your turn. Only if this turn can't go " \
                                              "on without it: delegate_result #{child.id} waits again. chi --attach #{child.id} shows it.")
        expect(asked(worker_peers)).to end_with("Once it is answered, chi brings the child's next reply here as a delegate report; " \
                                                "delegate_result #{child.id} waits for it only if this turn needs it.")
        expect(canceled(worker_peers)).to eq("session: #{child.id}\nstatus: running\n" \
                                             "wait canceled; the child keeps running; chi brings its reply as a delegate report")
      end

      it "queue: the reply joins this turn's next step or the next turn; no wake" do
        mode[0] = "queue"
        expect(timed_out(worker_peers)).to include("no reply yet after 0 s; the child keeps running. chi adds its reply to your " \
                                                   "turn at its next step, or to your next turn, as a delegate report (you are not " \
                                                   "woken while idle), so carry on or end your turn.")
        expect(asked(worker_peers)).to end_with("chi brings the child's next reply here as a delegate report; " \
                                                "delegate_result #{child.id} waits for it only if this turn needs it.")
        expect(canceled(worker_peers)).to end_with("chi brings its reply as a delegate report")
      end

      it "off, or a parent with no relay (a -p one-shot): delegate_result waits again, as before reports" do
        mode[0] = "off"
        off = [timed_out(worker_peers), asked(worker_peers)]
        mode[0] = "wake"
        expect([timed_out(peers), asked(peers).sub("--question q2", "--question q1")]).to eq(off)
        expect(off[0]).to eq("session: #{child.id}\nstatus: running\nno reply yet after 0 s; the child keeps running. " \
                             "delegate_result #{child.id} waits again; chi --attach #{child.id} shows it.")
        expect(off[1]).to end_with("delegate_result #{child.id} waits again once it is answered.")
        expect(canceled(peers)).to eq("session: #{child.id}\nstatus: running\n" \
                                      "wait canceled; the child keeps running; delegate_result #{child.id} waits again")
      end
    end

    describe "the cursor on disk (DelegateCursors)" do
      let(:idle) { make(parent_id: parent.id, prompt: "task", status: "idle") }

      it "keeps it in the parent's delegates.json, so a respawned parent doesn't repeat a reply" do
        write_reply(idle, "the reply")
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to end_with("---\nthe reply")

        data = JSON.parse(File.read(File.join(Samagotchi::Session.session_dir(parent.id, state_dir: tmpdir), "delegates.json")))
        expect(data[idle.id]).to include("reply_file" => end_with(".txt"), "messages" => 0)

        # Nothing is kept in memory: a new worker reads the same file.
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to include("status: running\nno reply yet")
      end

      it "re-baselines after a reply, so a later turn that fails reports no_reply, not the old reply" do
        write_reply(idle, "first")
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to end_with("---\nfirst")

        fail_turn(idle, at: "2026-10-05T10:00:00.000Z")
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to include("status: failed")
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to include("status: running\nno reply yet")
      end

      it "reports a question once; the next wait waits for its answer" do
        set_status(idle, "idle", pending_question: { id: "q9", question: "Which one?", options: %w[A B] })
        own(idle)
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to include("status: question")
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to include("status: running\nno reply yet")
      end

      it "reads a delegates.json from before turns (no turn) as none, and leaves it out when there is none" do
        FileUtils.mkdir_p(Samagotchi::Session.session_dir(parent.id, state_dir: tmpdir))
        File.write(File.join(Samagotchi::Session.session_dir(parent.id, state_dir: tmpdir), "delegates.json"),
                   JSON.generate(idle.id => { "reply_file" => "a.txt", "messages" => 1 }))
        expect(Samagotchi::Tools::DelegateCursors.get(parent.id, idle.id, state_dir: tmpdir))
          .to have_attributes(reply_file: "a.txt", turn: nil)
        expect(Samagotchi::Tools::DelegateCursor.empty.with(turn: "x1").to_json_hash).to include("turn" => "x1")
        expect(Samagotchi::Tools::DelegateCursor.empty.to_json_hash).not_to have_key("turn")
      end

      it "reads a reserved report (report_claim) as a ReportClaim and writes it back byte for byte" do
        stored = { "reply_file" => "a.txt", "messages" => 1,
                   "report_claim" => { "id" => "c1", "file" => nil,
                                       "cursor" => { "reply_file" => "b.txt", "last_turn" => "t2", "messages" => 3 } } }
        cursor = Samagotchi::Tools::DelegateCursor.from_json_hash(JSON.parse(JSON.generate(stored)))
        expect(cursor.report_claim).to have_attributes(id: "c1", file: nil)
        expect(cursor.report_claim.cursor).to have_attributes(reply_file: "b.txt", last_turn: "t2", messages: 3)
        expect(cursor.without_claim).to eq(Samagotchi::Tools::DelegateCursor.new(reply_file: "a.txt", messages: 1))
        expect(JSON.generate(cursor.to_json_hash)).to eq(JSON.generate(stored))
      end

      it "moves nothing on a timeout" do
        idle
        expect(described_class.call(idle.id, peers: peers, timeout: 0)).to include("no reply yet")
        expect(Samagotchi::Tools::DelegateCursors.get(parent.id, idle.id, state_dir: tmpdir).baseline).to be_nil
      end
    end
  end

  describe Samagotchi::Tools::DelegateResult do
    it "waits for the newest running child when none is named" do
      make(parent_id: parent.id, prompt: "older", status: "running", owner: "worker")
      newest = make(parent_id: parent.id, prompt: "newest", status: "running", owner: "worker")
      write_reply(newest, "newest reply")

      expect(described_class.call(peers: peers, timeout: 1)).to eq("session: #{newest.id}\nstatus: answered\n---\nnewest reply")
    end

    it "says when no child runs" do
      make(parent_id: parent.id, prompt: "finished", status: "idle")
      expect(described_class.call(peers: peers)).to eq("No running delegate; list_sessions shows finished ones.")
      expect(described_class.call(peers: nil)).to eq("Error: this session's id is not known here")
    end

    it "takes a child's id or prefix, and only a child's" do
      child = make(parent_id: parent.id, prompt: "task", status: "idle")
      write_reply(child, "its reply")
      stranger = make(prompt: "other")

      expect(described_class.call(session: child.id[0, 8], peers: peers, timeout: 1)).to eq("session: #{child.id}\nstatus: answered\n---\nits reply")
      expect(described_class.call(session: stranger.id, peers: peers))
        .to eq("Error: #{stranger.id[0, 8]} is not a delegate of this session (list_sessions marks them child)")
      expect(described_class.call(session: "zzz", peers: peers)).to eq("Error: no session zzz (list_sessions shows them)")
    end

    it "checks once and returns at once with timeout 0 or less, not after the 600 s default" do
      child = make(parent_id: parent.id, prompt: "task", status: "running", owner: "worker")

      [0, "0", -5].each do |timeout|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        out = Timeout.timeout(3) { described_class.call(session: child.id, peers: peers, timeout: timeout) } # timeout-ok: a hang guard: a zero timeout returns at once
        expect(out).to include("status: running\nno reply yet after 0 s")
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(1)
      end
      write_reply(child, "its reply")
      expect(described_class.call(session: child.id, peers: peers, timeout: 0)).to eq("session: #{child.id}\nstatus: answered\n---\nits reply")
    end
  end

  describe ".parse_timeout" do
    it "keeps 0 (check now) and makes a negative 0; only a missing or unreadable value takes the default" do
      parse = ->(v) { Samagotchi::Tools::Delegate.parse_timeout(v) }
      expect([parse.call(0), parse.call("0"), parse.call(-3), parse.call(" 12 ")]).to eq([0, 0, 0, 12])
      default = Samagotchi::Tools::DelegateWait::TIMEOUT_DEFAULT
      expect([parse.call(nil), parse.call(""), parse.call("soon")]).to eq([default, default, default])
    end
  end
end
