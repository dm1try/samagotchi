# frozen_string_literal: true

require "open3"
require "rbconfig"
require "socket"
require "stringio"
require "timeout"
require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/send_command"
require "samagotchi/owner_lock"
require "samagotchi/archive_store"
require "samagotchi/engine"
require "samagotchi/bridge"
require "support/bridge_parts"
require_relative "support/fake_provider_server"
require "support/test_kernel"
require_relative "support/remote_backend"

RSpec.describe Samagotchi::SendCommand do
  include BridgeParts

  let(:tmpdir) { Dir.mktmpdir("send-command") }
  let(:locks) { [] }
  let(:bridges) { [] }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  around do |example|
    original_model = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    # The Bridge serves real HTTP on 127.0.0.1.
    WebMock.allow_net_connect! if defined?(WebMock)
    example.run
  ensure
    WebMock.disable_net_connect! if defined?(WebMock)
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original_model
  end

  after do
    bridges.each(&:stop)
    locks.each(&:release)
    FileUtils.rm_rf(tmpdir)
  end

  def make(owner: nil, status: nil, id: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/work/app").tap do |s|
      s.id = id if id
      s.last_prompt = "hi"
      s.status = status if status
      s.save(state_dir: tmpdir)
      locks << Samagotchi::OwnerLock.acquire(dir_of(s), kind: owner) if owner
    end
  end

  def dir_of(session) = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)

  # A continue's new link's lock, held as the continue holds it
  # (ContinueIntent.in_flight names a successor only then, or once saved).
  def hold_successor_lock(successor)
    folder = FileUtils.mkdir_p(Samagotchi::Session.session_dir(successor, state_dir: tmpdir)).first
    File.open(File.join(folder, Samagotchi::ContinueIntent::LOCK), File::RDWR | File::CREAT, 0o600).tap do |lock| # rubocop:disable Style/FileOpen -- held open on purpose, closed after
      lock.flock(File::LOCK_EX)
    end
  end

  # A live worker's Bridge (no turn loop: it only writes input files and
  # announces), with the events its engine sent. +cut+: the outcome its
  # engine's SteerCut#cut_for_steer answers (nil: the real one, :off with no
  # turn running).
  def serve(session, on_command: nil, cut: nil)
    engine = Samagotchi::Engine.new(client: test_client,
                                    kernel: test_kernel)
    @engines ||= {}
    @engines[session.id] = engine
    allow(engine.steer_cut).to receive(:cut_for_steer).and_return(cut) if cut
    events = []
    engine.subscribe(observer: ->(e) { events << e })
    bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: tmpdir, session_id: session.id, heartbeat_interval: 5,
                                    input_format: Samagotchi::SessionInbox::INPUT_FORMAT, on_command: on_command)
    bridge.start
    bridges << bridge
    events
  end

  # The engine of the Bridge a #serve started for +session+.
  def engine_of(session) = @engines.fetch(session.id)

  # On a remote --new takes --dir (D4); without one here it is this
  # folder, as --new's default is on this machine.
  def run(*argv, stdin: StringIO.new(""))
    if backend == :remote && argv.include?("--new") && !argv.include?("--continues") && argv.none? { |a| a.start_with?("--dir") }
      argv = ["--dir", Dir.pwd, *argv]
    end
    described_class.new(argv, stdin: stdin, stdout: out, stderr: err, state_dir: tmpdir, access: backend_access(tmpdir)).run
  end

  def inputs_of(session)
    Dir.glob(File.join(dir_of(session), Samagotchi::SessionInbox::INPUT_DIR, "*.json")).map { |path| JSON.parse(File.read(path)) }
  end

  def short(session) = session.id[0, 8]

  RemoteBackend.both(self) do
    it "sends -m through the live worker's Bridge, announced as from cli:send" do
      a = make(owner: "worker")
      events = serve(a)

      expect(run("-m", "is this the same bug?", short(a))).to eq(0), err.string

      expect(out.string).to eq("#{short(a)}  sent\n")
      expect(inputs_of(a)).to contain_exactly(include("prompt" => "is this the same bug?", "client_id" => "cli:send"))
      expect(events.map { |e| e.slice(:type, :client_id, :prompt) })
        .to eq([{ type: :turn_enqueued, client_id: "cli:send", prompt: "is this the same bug?" }])
    end

    # /stats, /exit and the other UI-only commands run in the terminal and the
    # web, not in the worker: sending one used to pass it to the model as a
    # prompt, costing a whole turn. chi send refuses it instead.
    # Decision k: a private command core knows is never a message, with a
    # worker or none; refused before any input file is written.
    it "refuses -m /share (any case) to a session with no worker or a live one: no input file" do
      allow(Samagotchi::ShareTerms).to receive(:installed?).and_return(false)
      idle = make
      live = make(owner: "worker")
      events = serve(live)

      [idle, live].each do |session|
        out.truncate(0)
        out.rewind
        expect(run("-m", "/SHARE NAMEMARK a@x.example", short(session))).to eq(1)
        expect(out.string).to start_with("#{short(session)}  refused: /share: needs the participants bundle of this chi")
        expect(out.string).not_to include("NAMEMARK")
        expect(inputs_of(session)).to be_empty
      end
      expect(events).to be_empty
    end

    describe "a UI-only command" do
      it "refuses /stats with a pointer to chi sessions stats, and sends nothing" do
        a = make(owner: "worker")
        events = serve(a)

        expect(run("-m", "/stats", short(a))).to eq(1)
        expect(out.string).to eq("#{short(a)}  refused: /stats is a terminal and web command; use chi sessions stats #{short(a)}#{" on studio" if backend == :remote}\n")
        expect(inputs_of(a)).to be_empty
        expect(events).to be_empty
      end

      it "refuses the other local commands too (/exit, /recap, /archive, bare exit)" do
        a = make(owner: "worker")
        serve(a)

        %w[/recap /archive /detach].each do |line|
          expect(run("-m", line, short(a))).to eq(1), line
          expect(out.string.lines.last)
            .to eq("#{short(a)}  refused: #{line} is a terminal and web command; chi send doesn't run it\n"), line
        end
        expect(run("-m", "exit", short(a))).to eq(1)
        expect(out.string.lines.last)
          .to eq("#{short(a)}  refused: /exit is a terminal and web command; chi send doesn't run it\n")
        expect(inputs_of(a)).to be_empty
      end

      it "refuses the others even with whitespace around the line, and still sends a prompt with text after the word" do
        a = make(owner: "worker")
        serve(a)

        expect(run("-m", "  /stats  ", short(a))).to eq(1)
        expect(out.string.lines.last)
          .to eq("#{short(a)}  refused: /stats is a terminal and web command; use chi sessions stats #{short(a)}#{" on studio" if backend == :remote}\n")
        expect(inputs_of(a)).to be_empty
      end

      it "sends a prompt whose text merely starts with a local command's word" do
        a = make(owner: "worker")
        serve(a)

        expect(run("-m", "/stats please", short(a))).to eq(0), err.string
        expect(inputs_of(a)).to contain_exactly(include("prompt" => "/stats please"))
      end

      it "reports the refusal as a --format json error line with --wait" do
        a = make(owner: "worker")
        serve(a)

        # --timeout bounds the red run: without the refusal the line is sent
        # and the wait would block for the answer.
        expect(run("--wait", "--timeout", "1", "--format", "json", "-m", "/stats", a.id)).to eq(1)
        line = JSON.parse(out.string)
        expect(line).to include("status" => "error", "session_id" => a.id)
        expect(line["detail"]).to include("refused: /stats is a terminal and web command")
        expect(inputs_of(a)).to be_empty
      end

      it "with --wait, an unknown id gets the no-session line, not a refusal" do
        expect(run("--wait", "-m", "/stats", "zzzz")).to eq(1)
        expect(err.string).to include("no session zzzz")
        expect(err.string).not_to include("refused")
      end

      it "with --new refuses it before a session is created" do
        allow(Process).to receive(:spawn)

        expect(run("--new", "-m", "/stats")).to eq(1)
        expect(err.string).to include("refused: /stats is a terminal and web command; use chi sessions stats")
        expect(Samagotchi::Session.list(state_dir: tmpdir)).to be_empty
        expect(Process).not_to have_received(:spawn)
      end

      it "sends a worker-run command (/model) and an unknown /word as before" do
        a = make(owner: "worker")
        queued = []
        serve(a, on_command: ->(command) { queued << command })

        expect(run("-m", "/model qwen", short(a))).to eq(0), err.string
        expect(run("-m", "/usr/bin/env is missing", short(a))).to eq(0), err.string
        expect(queued.map(&:line)).to eq(["/model qwen"])
        expect(inputs_of(a)).to contain_exactly(include("prompt" => "/usr/bin/env is missing"))
      end
    end

    # As typed in the TUI: /model switches the model, the model never sees it.
    it "sends a session command as the command, and an unknown /word as a message" do
      a = make(owner: "worker")
      queued = []
      events = serve(a, on_command: ->(command) { queued << command })

      expect(run("-m", "/model qwen", short(a))).to eq(0), err.string
      expect(run("-m", "/usr/bin/env is missing", short(a))).to eq(0), err.string

      expect(out.string).to eq("#{short(a)}  sent as a session command\n#{short(a)}  sent\n")
      expect(queued.map { |c| c.to_h.slice(:client_id, :line) }).to eq([{ client_id: "cli:send", line: "/model qwen" }])
      expect(inputs_of(a)).to contain_exactly(include("prompt" => "/usr/bin/env is missing"))
      expect(events.map { |e| e[:type] }).to eq(%i[command_queued turn_enqueued])
    end

    # An agent's chi send (AgentCaller): its marker or --as names it.
    describe "an agent's message" do
      def run_env(env, *argv)
        described_class.new(argv, stdin: StringIO.new(""), stdout: out, stderr: err, state_dir: tmpdir,
                                  access: backend_access(tmpdir), env: env).run
      end

      it "goes as agent:claude under CLAUDECODE, agent:NAME with --as, and the owner's chi send's without" do
        a = make(owner: "worker")
        serve(a)
        expect(run_env({ "CLAUDECODE" => "1" }, "-m", "one", short(a))).to eq(0), err.string
        expect(run_env({}, "--as", "Builder", "-m", "two", short(a))).to eq(0), err.string
        expect(run_env({}, "-m", "three", short(a))).to eq(0), err.string
        expect(inputs_of(a).sort_by { |i| i["prompt"] }.map { |i| [i["prompt"], i["client_id"]] })
          .to eq([%w[one agent:claude], %w[three cli:send], %w[two agent:builder]])
      end

      it "takes chi's own marker over CLAUDECODE and --as, saying --as is ignored" do
        a = make(owner: "worker")
        serve(a)
        env = { "CLAUDECODE" => "1", "SAMAGOTCHI_PARENT_SESSION" => "0b9e1c2a-1111-4222-8333-444455556666" }
        expect(run_env(env, "--as", "bob", "-m", "hi", short(a))).to eq(0), err.string
        expect(inputs_of(a).map { |i| i["client_id"] }).to eq(["agent:chi-0b9e1c2a"])
        expect(err.string).to include("--as ignored: this runs inside a chi session")
      end

      it "names the new session's driver with --new --driver; the agent that creates one drives it" do
        dir = Dir.mktmpdir("send-driver", tmpdir)
        allow(Process).to receive(:spawn).and_return(12_345)
        expect(run_env({}, "--new", "--dir", dir, "--driver", "Claude", "-m", "hi")).to eq(0), err.string
        expect(run_env({ "CLAUDECODE" => "1" }, "--new", "--dir", dir, "-m", "hey")).to eq(0), err.string
        drivers = Samagotchi::Session.list(state_dir: tmpdir).to_h { |s| [s.first_preview, s.driver] }
        expect(drivers).to eq("hi" => "agent:claude", "hey" => "agent:claude")
        expect(run_env({}, "--new", "--dir", dir, "--driver", "a b", "-m", "x")).to eq(2)
        expect(run_env({}, "--driver", "claude", "-m", "x", "abc")).to eq(2)
      end

      # The rule stays (only the owner's message un-stops it); the line says
      # how the agent's user starts it again.
      it "is refused by a stopped session, saying how its user starts it" do
        a = make
        Samagotchi::Session.mark_stopped(a.id, state_dir: tmpdir)
        allow(Process).to receive(:spawn)

        via = backend_access(tmpdir)&.invocation || Samagotchi::ChiInvocation::HERE
        expect(run_env({ "CLAUDECODE" => "1" }, "-m", "hi", short(a))).to eq(1)
        expect(out.string).to eq("#{short(a)}  refused: #{Samagotchi::SessionManager::DeliverResult::STOPPED["detail"]}; " \
                                 "ask your user to start it: #{via.start_stopped(a.id)}\n")
        expect(via.start_stopped(a.id)).to start_with("`#{via.resume(a.id)}`, or a message from a terminal or ")
        expect(Process).not_to have_received(:spawn)
        expect(Samagotchi::Session.stopped_marker?(a.id, state_dir: tmpdir)).to be(true)
      end

      it "refuses an --as that is not a name" do
        expect(run_env({}, "--as", "two words", "-m", "hi", "abc")).to eq(2)
        expect(err.string).to include("--as takes a name")
      end

      it "sends an agent's /continue yes as chi answer's, at a terminal too (--as)" do
        a = make(owner: "worker")
        queued = []
        serve(a, on_command: ->(command) { queued << command })
        allow(Samagotchi::Guardrails::ParentApprovals).to receive(:parent_process?).and_return(false)
        expect(run_env({}, "--as", "claude", "-m", "/continue yes", short(a))).to eq(0), err.string
        expect(run_env({}, "--as", "claude", "-m", "/model qwen", short(a))).to eq(0), err.string
        expect(queued.map { |c| c.to_h.slice(:client_id, :line) })
          .to eq([{ client_id: "cli:answer", line: "/continue yes" }, { client_id: "agent:claude", line: "/model qwen" }])
      end
    end

    # A parent agent's /continue yes is an answer to the step-limit question:
    # it goes as chi answer's (cli:answer), so the worker holds it to its
    # guardrails.parent_answers, and chi send refuses it first under hard.
    describe "/continue yes from a parent agent" do
      def strategy(name)
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return(name)
      end

      it "goes as cli:answer under soft, and a person's as cli:send" do
        strategy("soft")
        a = make(owner: "worker")
        queued = []
        serve(a, on_command: ->(command) { queued << command })
        allow(Samagotchi::Guardrails::ParentApprovals).to receive(:parent_process?).and_return(true)
        expect(run("-m", "/continue yes", short(a))).to eq(0), err.string
        expect(run("-m", "/continue no", short(a))).to eq(0), err.string
        allow(Samagotchi::Guardrails::ParentApprovals).to receive(:parent_process?).and_return(false)
        expect(run("-m", "/continue yes", short(a))).to eq(0), err.string

        expect(queued.map { |c| c.to_h.slice(:client_id, :line) })
          .to eq([{ client_id: "cli:answer", line: "/continue yes" }, { client_id: "cli:send", line: "/continue no" },
                  { client_id: "cli:send", line: "/continue yes" }])
      end

      it "is refused under hard before anything is sent; a Stop still goes",
         local_only: "refused here before anything is sent, all targets; remotely each target's turn route refuses its own" do
        strategy("hard")
        a = make(owner: "worker")
        queued = []
        serve(a, on_command: ->(command) { queued << command })
        allow(Samagotchi::Guardrails::ParentApprovals).to receive(:parent_process?).and_return(true)

        expect(run("-m", "/continue yes", short(a))).to eq(1)
        expect(err.string).to include("a parent agent may only stop this turn here (guardrails.parent_answers: hard)")
        expect(run("-m", "/continue no, enough", short(a))).to eq(0), err.string
        expect(queued.map(&:line)).to eq(["/continue no, enough"])
      end

      # P3: each target's own parent_answers, tighten-only.
      it "is refused by a target session's own, stricter level; per id",
         local_only: "refused here before anything is sent, all targets; remotely each target's turn route refuses its own" do
        strategy("soft")
        a = make(owner: "worker")
        b = make(owner: "worker")
        b.parent_answers = "hard"
        b.save(state_dir: tmpdir)
        queued = []
        serve(a, on_command: ->(command) { queued << command })
        allow(Samagotchi::Guardrails::ParentApprovals).to receive(:parent_process?).and_return(true)

        expect(run("-m", "/continue yes", short(b))).to eq(1)
        expect(err.string).to include("(parent_answers: hard (this session))")
        expect(run("-m", "/continue yes", short(a), short(b))).to eq(1)
        expect(queued).to be_empty
        expect(run("-m", "/continue yes", short(a))).to eq(0), err.string
        expect(queued.map(&:line)).to eq(["/continue yes"])
      end
    end

    # P3: chi send never loosens a session's own parent_answers (only a user
    # at a UI does); it refuses before sending, per target. Tightening goes.
    describe "/parent-answers" do
      it "refuses a loosening before anything is sent, for any target; a tightening goes",
         local_only: "refused here before anything is sent, all targets; remotely each target's turn route refuses its own" do
        a = make(owner: "worker")
        b = make(owner: "worker")
        b.parent_answers = "standard"
        b.save(state_dir: tmpdir)
        queued = []
        serve(a, on_command: ->(command) { queued << command })

        expect(run("-m", "/parent-answers soft", short(b))).to eq(1)
        expect(err.string).to include("chi send: refused: loosening parent_answers is the user's")
        expect(run("-m", "/parent-answers default", short(a), short(b))).to eq(1)
        expect(queued).to be_empty

        expect(run("-m", "/parent-answers hard", short(a))).to eq(0), err.string
        expect(run("-m", "/parent-answers soft", short(a))).to eq(0), err.string
        expect(queued.map { |c| c.to_h.slice(:client_id, :line) })
          .to eq([{ client_id: "cli:send", line: "/parent-answers hard" }, { client_id: "cli:send", line: "/parent-answers soft" }])
      end
    end

    it "quotes stdin above the -m message" do
      a = make(owner: "worker")
      serve(a)

      expect(run("-m", "same bug?", a.id, stdin: StringIO.new("undefined method\r\n\n  at foo.rb:3\n\n"))).to eq(0), err.string
      expect(inputs_of(a).first["prompt"]).to eq("> undefined method\n>\n>   at foo.rb:3\n\nsame bug?")
    end

    it "sends stdin as the message itself without -m" do
      a = make(owner: "worker")
      serve(a)

      expect(run(a.id, stdin: StringIO.new("what does this do?\n"))).to eq(0), err.string
      expect(inputs_of(a).first["prompt"]).to eq("what does this do?")
    end

    # The worker queues the owner's message behind a participant's review
    # turn (never a steer into it): the line says it was queued.
    it "says a plain message was queued when a participant's review turn runs" do
      a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
      events = serve(a)
      bridges.last.instance_variable_get(:@accumulator)
             .call(type: :turn_started, prompt: "is step 3 safe?", origin: { author: "p:p_1" }, author: "p:p_1")

      expect(run("-m", "also check the tests", a.id)).to eq(0), err.string
      expect(out.string).to eq("#{short(a)}  sent (queued: runs after the current turn)\n")
      expect(inputs_of(a).map { |i| i["delivery"] }).to eq(["queue"])
      expect(events.last).to include(type: :turn_enqueued, delivery: "queue")
    end

    it "says a running turn picks the message up" do
      a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
      serve(a)

      expect(run("-m", "also check the tests", a.id)).to eq(0)
      expect(out.string).to eq("#{short(a)}  sent (goes in at the running turn's next step)\n")
    end

    describe "--cut" do
      it "posts delivery cut, and names the outcome from the worker's ack" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a, cut: :now)

        expect(run("--cut", "-m", "skip the tests", a.id)).to eq(0), err.string

        expect(out.string).to eq("#{short(a)}  sent (cut in now)\n")
        expect(inputs_of(a).map { |i| i["delivery"] }).to eq([nil])
      end

      it "names a cut that waits for the thinking, and one that is off" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a, cut: :waits)

        expect(run("--cut", "-m", "hit it", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (cuts in once the thinking passes 20 s)\n")
      end

      it "says the seconds the worker's ack gives when the model's cut wait differs from the global" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a, cut: :waits)
        allow(engine_of(a)).to receive(:steer_cut_after).and_return(60)

        expect(run("--cut", "-m", "hit it", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (cuts in once the thinking passes 60 s)\n")
      end

      it "says cutting is off when the worker's ack says so" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a, cut: :off)

        expect(run("--cut", "-m", "hit it", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (cutting is off; goes in at the next step)\n")
      end

      it "to an idle session it sends normally, without a delivery" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--cut", "-m", "hello", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent\n")
        expect(inputs_of(a).map { |i| i["delivery"] }).to eq([nil])
      end

      it "sends the delivery to the worker (Bridge body) for a running session" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a, cut: :now)

        expect(run("--cut", "-m", "go", a.id)).to eq(0), err.string
        expect(engine_of(a).steer_cut).to have_received(:cut_for_steer).once
      end

      it "says the next-step line when the ack names no cut (the Bridge went away: a file)" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a)
        allow_any_instance_of(Samagotchi::BridgeClient).to receive(:post_turn).and_raise(Errno::ECONNREFUSED)

        expect(run("--cut", "-m", "hit it", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (goes in at the running turn's next step)\n")
      end

      it "adds the applied delivery to the --format json line (an idle session: next_step, no cut)" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--cut", "--wait", "--timeout", "0.3", "--format", "json", "-m", "hello", a.id)).to eq(4), err.string
        line = JSON.parse(out.string)
        expect(line).to include("delivery" => "next_step")
        expect(line).not_to have_key("cut")
      end

      it "leaves the --format json line as it was without --cut" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--wait", "--timeout", "0.3", "--format", "json", "-m", "hello", a.id)).to eq(4), err.string
        expect(JSON.parse(out.string)).not_to have_key("delivery")
      end

      it "with --wait into a running turn keeps the busy refusal (exit 1)" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a, cut: :now)

        expect(run("--cut", "--wait", "-m", "go", a.id)).to eq(1)
        expect(err.string).to include("busy: a turn is running; --queue runs the message after it, #{backend == :remote ? "chi --remote studio" : "chi"} send --wait #{a.id} waits for it")
        expect(inputs_of(a)).to be_empty
      end
    end

    describe "--queue" do
      # The Bridge's turn running (its accumulator), so a queue acks queue.
      def running_turn!
        bridges.last.instance_variable_get(:@accumulator).call(type: :turn_started, prompt: "long one")
      end

      it "is refused beside --cut (usage, exit 2)" do
        expect(run("--cut", "--queue", "-m", "x", "abcd")).to eq(2)
        expect(err.string).to include("--cut and --queue: choose one")
      end

      it "posts delivery queue to a running turn: the file waits for the turn's end, the line says so" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        events = serve(a)
        running_turn!

        expect(run("--queue", "-m", "then the docs", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (queued: runs after the current turn)\n")
        expect(inputs_of(a).map { |i| i["delivery"] }).to eq(["queue"])
        expect(events.last).to include(type: :turn_enqueued, delivery: "queue")
      end

      it "says it runs now when the turn ended before it went in (the ack's next_step)" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a)

        expect(run("--queue", "-m", "then the docs", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (the running turn had ended: it runs now)\n")
      end

      it "to an idle session still sends a queue (the Bridge acks next_step: it runs now), and says so" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--queue", "-m", "hello", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (nothing running: it runs now)\n")
        expect(inputs_of(a).map { |i| i["delivery"] }).to eq(["queue"])
      end

      it "stays a queue when another client's turn started after chi read the session idle (the race)" do
        a = make(owner: "worker")
        serve(a)
        running_turn!

        expect(run("--queue", "-m", "hello", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (queued: runs after the current turn)\n")
        expect(inputs_of(a).map { |i| i["delivery"] }).to eq(["queue"])
      end

      it "keeps the queue in the input file when the Bridge goes away" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a)
        allow_any_instance_of(Samagotchi::BridgeClient).to receive(:post_turn).and_raise(Errno::ECONNREFUSED)

        expect(run("--queue", "-m", "later", a.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(a)}  sent (queued: runs after the current turn)\n")
        expect(inputs_of(a)).to contain_exactly(include("delivery" => "queue", "enqueued_id" => a_string_matching(/\A\h{8}-/)))
      end

      it "is refused for a worker older than queueing (it would steer): nothing sent, exit 1" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        events = serve(a)
        sidecar = Samagotchi::WorkerSidecar.read(dir_of(a))
        sidecar.with(features: sidecar.features - [Samagotchi::Delivery::QUEUE_FEATURE]).write(dir_of(a))

        expect(run("--queue", "-m", "later", a.id)).to eq(1)
        expect(out.string).to start_with("#{short(a)}  refused: this session's worker predates queueing")
        expect(inputs_of(a)).to be_empty
        expect(events).to be_empty
      end
    end

    it "falls back to the input file when the Bridge goes away mid-send" do
      a = make(owner: "worker")
      serve(a)
      allow_any_instance_of(Samagotchi::BridgeClient).to receive(:post_turn).and_raise(Errno::ECONNREFUSED)

      expect(run("-m", "hi there", a.id)).to eq(0), err.string
      expect(out.string).to eq("#{short(a)}  sent\n")
      expect(err.string).to be_empty
      expect(inputs_of(a)).to contain_exactly(include("prompt" => "hi there", "client_id" => "cli:send"))
    end

    it "wakes the worker of a session nobody runs" do
      stub_const("Samagotchi::SessionManager::TURN_BRIDGE_WAIT", 0)
      a = make(status: Samagotchi::Session::STATUS_STOPPED)
      allow(Process).to receive(:spawn).and_return(40_004)

      expect(run("-m", "wake up", a.id)).to eq(0), err.string
      expect(out.string).to eq("#{short(a)}  sent (started its worker)\n")
      expect(Process).to have_received(:spawn).at_least(:once)
      expect(inputs_of(a).first["prompt"]).to eq("wake up")
    end

    it "refuses a session open in a one-turn chi run and exits 1, still sending to the others" do
      repl = make(owner: "tui")
      live = make(owner: "worker")
      serve(live)
      allow(Process).to receive(:spawn)

      expect(run("-m", "x", repl.id, live.id)).to eq(1)
      expect(out.string.lines).to eq(["#{short(repl)}  refused: it is in use by a one-turn chi --non-interactive run or an older chi's terminal; send once it ends\n",
                                      "#{short(live)}  sent\n"])
      expect(Process).not_to have_received(:spawn)
      expect(inputs_of(repl)).to be_empty
    end

    it "refuses a live chi scratch session in its one wording, and exits 1" do
      scratch = make(owner: "worker")
      scratch.scratch = true
      scratch.save(state_dir: tmpdir)
      allow(Process).to receive(:spawn)

      expect(run("-m", "x", scratch.id)).to eq(1)
      expect(out.string).to eq("#{short(scratch)}  refused: #{Samagotchi::Session::SCRATCH_REFUSED}\n")
      expect(inputs_of(scratch)).to be_empty
    end

    it "reports a failure in one line, no backtrace" do
      a = make(owner: "worker")
      allow(Samagotchi::SessionManager).to receive(:deliver_turn).and_raise(Errno::EACCES, "input")

      expect(run("-m", "x", a.id)).to eq(1)
      expect(out.string).to eq("#{short(a)}  failed: Permission denied - input\n")
    end

    it "says a message the worker didn't answer for was not sent" do
      a = make(owner: "worker")
      allow(Samagotchi::SessionManager).to receive(:deliver_turn)
        .and_return(Samagotchi::SessionManager::DeliverResult.new(status: :timeout, via: :bridge,
                                                                  ack: { "error" => "worker_timeout",
                                                                         "detail" => "the session's worker did not answer, so the message was not sent" }))

      expect(run("-m", "x", a.id)).to eq(1)
      expect(out.string).to eq("#{short(a)}  failed: the session's worker did not answer, so the message was not sent\n")
    end

    # Another transition held the session's lock (DeliverResult#busy?): the
    # send pauses, then goes again to the same session within CONTINUING_WAIT.
    describe "to a session a transition holds" do
      def hold_lock(session)
        FileUtils.mkdir_p(dir_of(session))
        File.open(File.join(dir_of(session), Samagotchi::SessionTransition::LOCK), File::RDWR | File::CREAT, 0o600).tap do |lock| # rubocop:disable Style/FileOpen -- held open on purpose, closed by the example
          lock.flock(File::LOCK_EX)
        end
      end

      it "tries again after a pause and sends once the transition let go" do
        live = make(owner: "worker")
        serve(live)
        lock = hold_lock(live)
        pauses = 0
        allow(described_class).to receive(:pause) do
          pauses += 1
          lock.close unless lock.closed?
        end

        expect(run("-m", "after the change", live.id)).to eq(0), err.string
        expect(out.string).to eq("#{short(live)}  sent\n")
        expect(pauses).to be >= 1
        expect(inputs_of(live)).to contain_exactly(include("prompt" => "after the change"))
      ensure
        lock&.close unless lock&.closed?
      end

      it "refuses busy once the wait is over, nothing written" do
        stub_const("#{described_class}::CONTINUING_WAIT", 0.05)
        allow(described_class).to receive(:pause) { sleep 0.01 } # sleep-ok: the pause itself, so the wait runs out
        live = make(owner: "worker")
        serve(live)
        lock = hold_lock(live)

        expect(run("-m", "too soon", live.id)).to eq(1)
        expect(out.string).to eq("#{short(live)}  refused: session #{short(live)} is busy with another change; " \
                                 "try again in a moment\n")
        expect(inputs_of(live)).to be_empty
      ensure
        lock&.close
      end
    end

    it "reports an unknown or ambiguous id and exits 1" do
      live = make(owner: "worker")
      serve(live)
      make(id: "abc1-one")
      make(id: "abc1-two")

      expect(run("-m", "x", "nope", "abc1", live.id)).to eq(1)
      expect(err.string).to include("no session nope", "session id abc1 matches 2 sessions")
      expect(inputs_of(live).size).to eq(1)
    end

    # An agent keeps one id for a coordinator; once it is continued, input
    # for it goes to its chain's newest link, as chi note's does, and the
    # old link stays archived.
    describe "to a continued session" do
      def archived(session)
        Samagotchi::ArchiveStore.archive(session.id, state_dir: tmpdir)
        session
      end

      def link_after(previous, owner: nil, status: nil)
        make(owner: owner, status: status).tap do |s|
          s.continues = previous.id
          s.save(state_dir: tmpdir)
        end
      end

      def archived?(session) = Samagotchi::ArchiveStore.archived?(dir_of(session))

      def label(old, newer) = "#{short(old)} → #{short(newer)} (continued)"

      it "goes to the chain's newest link, named in chi note's wording; the old link stays archived" do
        old = archived(make)
        newer = link_after(old, owner: "worker")
        serve(newer)

        expect(run("-m", "still there?", short(old))).to eq(0), err.string
        expect(out.string).to eq("#{label(old, newer)}  sent\n")
        expect(inputs_of(newer)).to contain_exactly(include("prompt" => "still there?"))
        expect(inputs_of(old)).to be_empty
        expect(archived?(old)).to be(true)
      end

      # Its worker un-archives it when it takes the input (Worker: a human's
      # input un-archives the session); the links before it get nothing.
      it "walks a retired chain to its last link and starts only that one" do
        stub_const("Samagotchi::SessionManager::TURN_BRIDGE_WAIT", 0)
        allow(Process).to receive(:spawn).and_return(40_007)
        first = archived(make)
        second = archived(link_after(first))
        third = archived(link_after(second))

        expect(run("-m", "wake up", first.id)).to eq(0), err.string
        expect(out.string).to eq("#{label(first, third)}  sent (started its worker)\n")
        expect(inputs_of(third).first["prompt"]).to eq("wake up")
        expect(inputs_of(first) + inputs_of(second)).to be_empty
        expect([archived?(first), archived?(second)]).to eq([true, true])
      end

      # chi send resolves the head once, then delivers: a continue that ends
      # (or starts) in between leaves it holding the old link, which a send
      # would un-archive beside the new one. The delivery refuses a followed
      # send to an archived link a continue took, and chi send resolves again.
      describe "when a continue takes the link after chi send resolved it" do
        before do
          stub_const("Samagotchi::SessionManager::TURN_BRIDGE_WAIT", 0)
          allow(Process).to receive(:spawn).and_return(40_007)
          allow(described_class).to receive(:pause)
        end

        after do
          @lock&.close
          @successor_lock&.close
        end

        # Once, right after the first head look.
        def after_first_head(&)
          looked = false
          allow(Samagotchi::InboxDelivery::Head).to receive(:resolve).and_wrap_original do |original, *args, **kwargs|
            original.call(*args, **kwargs).tap do
              next if looked

              looked = true
              yield
            end
          end
        end

        it "sends to the new link once the continue ended; the old link stays archived" do
          old = archived(make)
          newer = nil
          after_first_head do
            newer = link_after(old, owner: "worker")
            serve(newer)
          end

          expect(run("-m", "still there?", old.id)).to eq(0), err.string
          expect(out.string).to eq("#{label(old, newer)}  sent\n")
          expect(inputs_of(newer)).to contain_exactly(include("prompt" => "still there?"))
          expect(inputs_of(old)).to be_empty
          expect(archived?(old)).to be(true)
        end

        # The images went into the old link's images/ before its refusal:
        # taken back from there, copied again into the new link.
        it "leaves no --image copies in the old link it was refused at",
           local_only: "chi web has no route to take an upload back (an orphan file, as a composer's removed upload)" do
          allow(Samagotchi::SendCommand::Vision).to receive(:answer).and_return(Samagotchi::SendCommand::Vision::UNKNOWN)
          png = File.expand_path("fixtures/images/tiny.png", __dir__)
          old = archived(make)
          newer = nil
          after_first_head do
            newer = link_after(old, owner: "worker")
            serve(newer)
          end

          expect(run("--image", png, "-m", "and this?", old.id)).to eq(0), err.string
          expect(out.string).to eq("#{label(old, newer)}  sent with 1 image\n")
          file = inputs_of(newer).first.fetch("images").first.fetch("file")
          expect(File.file?(File.join(dir_of(newer), file))).to be(true)
          expect(Dir.glob(File.join(dir_of(old), "images", "*"))).to be_empty
        end

        # chi send OLD NEW: both resolved up front, OLD before the continue
        # took it, NEW after; OLD's refused send follows to NEW, and NEW's
        # own turn is then the same link: sent once.
        it "sends once when an old id followed to the new link named after it" do
          old = archived(make)
          successor = "7b2d41aa-0000-4000-8000-000000000001"
          newer = nil
          after_first_head do
            newer = make(id: successor, owner: "worker").tap do |s|
              s.continues = old.id
              s.save(state_dir: tmpdir)
            end
            serve(newer)
          end

          expect(run("-m", "once", old.id, successor)).to eq(0), err.string
          expect(inputs_of(newer).size).to eq(1)
          expect(out.string).to eq("#{label(old, newer)}  sent\n")
          expect(inputs_of(old)).to be_empty
        end

        it "waits for a continue that started meanwhile, then sends to its new link" do
          old = archived(make)
          successor = "7b2d41aa-0000-4000-8000-000000000000"
          after_first_head do
            File.write(File.join(dir_of(old), Samagotchi::ContinueIntent::FILE), JSON.generate(successor_id: successor))
            @lock = File.open(File.join(dir_of(old), Samagotchi::ContinueIntent::LOCK), File::RDWR | File::CREAT, 0o600)
            @lock.flock(File::LOCK_EX)
            @successor_lock = hold_successor_lock(successor)
          end
          created = nil
          allow(described_class).to receive(:pause) do
            next if created

            created = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/work/app")
            created.id = successor
            created.continues = old.id
            created.save(state_dir: tmpdir)
            # The continue ends once its new link is saved: its locks go.
            [@lock, @successor_lock].compact.each(&:close)
            @lock = @successor_lock = nil
            locks << Samagotchi::OwnerLock.acquire(dir_of(created), kind: "worker")
            serve(created)
          end

          expect(run("--wait", "--timeout", "0.3", "--format", "json", "-m", "made it", old.id)).to eq(4), err.string
          expect(JSON.parse(out.string)).to include("session_id" => successor, "asked" => old.id)
          expect(err.string).to start_with("#{label(old, created)}  sent")
          expect(inputs_of(created)).to contain_exactly(include("prompt" => "made it"))
          expect(inputs_of(old)).to be_empty
          expect(archived?(old)).to be(true)
        end

        it "refuses once the wait is over, nothing written, the old link still archived" do
          stub_const("#{described_class}::CONTINUING_WAIT", 0.05)
          old = archived(make)
          after_first_head do
            @lock = File.open(File.join(dir_of(old), Samagotchi::ContinueIntent::LOCK), File::RDWR | File::CREAT, 0o600)
            @lock.flock(File::LOCK_EX)
          end

          expect(run("-m", "too soon", old.id)).to eq(1)
          expect(out.string).to eq("#{short(old)}  refused: session #{short(old)} is busy with another change; try again in a moment\n")
          expect(inputs_of(old)).to be_empty
          expect(archived?(old)).to be(true)
        end
      end

      it "sends once to an old id and its newest link named together" do
        old = archived(make)
        newer = link_after(old, owner: "worker")
        serve(newer)

        expect(run("-m", "once", old.id, newer.id)).to eq(0), err.string
        expect(out.string).to eq("#{label(old, newer)}  sent\n")
        expect(inputs_of(newer).size).to eq(1)
      end

      it "runs a session command in the newest link" do
        old = archived(make)
        newer = link_after(old, owner: "worker")
        queued = []
        serve(newer, on_command: ->(command) { queued << command })

        expect(run("-m", "/model qwen", old.id)).to eq(0), err.string
        expect(out.string).to eq("#{label(old, newer)}  sent as a session command\n")
        expect(queued.map(&:line)).to eq(["/model qwen"])
      end

      it "refuses a UI-only command naming the newest link" do
        old = archived(make)
        newer = link_after(old, owner: "worker")
        serve(newer)

        expect(run("-m", "/stats", old.id)).to eq(1)
        expect(out.string).to start_with("#{label(old, newer)}  refused: /stats is a terminal and web command; use chi sessions stats #{short(newer)}")
      end

      it "with --wait waits on the newest link: its JSON's session_id, and asked the id given" do
        old = archived(make)
        newer = link_after(old, owner: "worker")
        serve(newer)

        expect(run("--wait", "--timeout", "0.3", "--format", "json", "-m", "hello", old.id)).to eq(4), err.string
        expect(JSON.parse(out.string)).to include("status" => "running", "session_id" => newer.id, "asked" => old.id)
        expect(err.string).to start_with("#{label(old, newer)}  sent")
        expect(inputs_of(newer)).to contain_exactly(include("prompt" => "hello"))
        expect(archived?(old)).to be(true)
      end

      it "with --wait refuses a busy newest link in the chain's label, asked in its JSON" do
        old = archived(make)
        newer = link_after(old, owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(newer)

        expect(run("--wait", "--format", "json", "-m", "hello", old.id)).to eq(1)
        expect(err.string).to start_with("#{label(old, newer)}  busy: a turn is running")
        expect(JSON.parse(out.string)).to include("status" => "error", "session_id" => newer.id, "asked" => old.id)
        expect(inputs_of(newer)).to be_empty
      end

      it "with --wait names the chain's label for a session command, asked in its JSON" do
        old = archived(make)
        newer = link_after(old, owner: "worker")
        serve(newer, on_command: ->(_command) {})

        expect(run("--wait", "-m", "/model qwen", old.id)).to eq(0), err.string
        expect(err.string.lines.last).to start_with("#{label(old, newer)}  sent as a session command: no reply to wait for")
        out.truncate(0)
        out.rewind
        expect(run("--wait", "--format", "json", "-m", "/model qwen", old.id)).to eq(0), err.string
        expect(JSON.parse(out.string)).to include("status" => "command", "session_id" => newer.id, "asked" => old.id)
      end

      it "leaves the --format json line as it was for a link nobody continued (no asked)" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--wait", "--timeout", "0.3", "--format", "json", "-m", "hello", a.id)).to eq(4), err.string
        expect(JSON.parse(out.string)).not_to have_key("asked")
      end

      it "with --wait and no message waits on the newest link; with --turn of the old link, on it" do
        old = archived(make)
        last = Samagotchi::Session.load(old.id, state_dir: tmpdir)
        last.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: (Time.now - 2).iso8601(3), enqueued_id: "turn-old")
        last.save(state_dir: tmpdir)
        Samagotchi::SessionInbox.write_output(dir_of(old), "the old answer", enqueued_id: "turn-old")
        newer = link_after(old, owner: "worker")
        serve(newer)

        expect(run("--wait", "--timeout", "0.3", "--format", "json", old.id)).to eq(4), err.string
        expect(JSON.parse(out.string)).to include("session_id" => newer.id, "asked" => old.id)

        out.truncate(0)
        out.rewind
        expect(run("--wait", "--turn", "turn-old", "--format", "json", old.id)).to eq(0), err.string
        expect(JSON.parse(out.string)).to include("status" => "answered", "session_id" => old.id, "text" => "the old answer")
        expect(JSON.parse(out.string)).not_to have_key("asked")
      end

      it "holds a parent's /continue yes to the newest link's own parent_answers",
         local_only: "refused here before anything is sent; remotely the target's turn route refuses its own" do
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return("soft")
        allow(Samagotchi::Guardrails::ParentApprovals).to receive(:parent_process?).and_return(true)
        old = archived(make)
        newer = link_after(old, owner: "worker")
        newer.parent_answers = "hard"
        newer.save(state_dir: tmpdir)
        queued = []
        serve(newer, on_command: ->(command) { queued << command })

        expect(run("-m", "/continue yes", old.id)).to eq(1)
        expect(err.string).to include("(parent_answers: hard (this session))")
        expect(queued).to be_empty
      end

      # SessionContinue writes the old link's intent under its lock, archives
      # it, and saves the new link only after.
      describe "while a continue of it is in flight" do
        let(:successor) { "7b2d41aa-0000-4000-8000-000000000000" }

        def continuing(session)
          FileUtils.mkdir_p(dir_of(session))
          File.write(File.join(dir_of(session), Samagotchi::ContinueIntent::FILE), JSON.generate(successor_id: successor))
          @lock = File.open(File.join(dir_of(session), Samagotchi::ContinueIntent::LOCK), File::RDWR | File::CREAT, 0o600)
          @lock.flock(File::LOCK_EX)
          @successor_lock = hold_successor_lock(successor)
        end

        after do
          @lock&.close
          @successor_lock&.close
        end

        it "waits a moment, then sends to the new link once it is saved; the old link stays archived" do
          old = archived(make)
          continuing(old)
          looks = 0
          created = nil
          allow(described_class).to receive(:pause) do
            looks += 1
            next if created || looks < 2

            created = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/work/app")
            created.id = successor
            created.continues = old.id
            created.last_prompt = "hi"
            created.save(state_dir: tmpdir)
            # The continue ends once its new link is saved: its locks go.
            [@lock, @successor_lock].compact.each(&:close)
            @lock = @successor_lock = nil
            locks << Samagotchi::OwnerLock.acquire(dir_of(created), kind: "worker")
            serve(created)
          end

          expect(run("-m", "made it", old.id)).to eq(0), err.string
          expect(out.string).to eq("#{label(old, created)}  sent\n")
          expect(inputs_of(created)).to contain_exactly(include("prompt" => "made it"))
          expect(archived?(old)).to be(true)
        end

        # The continue's own spawn starts the new link's worker (its
        # starting marker): this send started nothing.
        it "doesn't say it started the worker the continue's spawn is starting" do
          old = archived(make)
          continuing(old)
          created = nil
          allow(described_class).to receive(:pause) do
            next if created

            created = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/work/app")
            created.id = successor
            created.continues = old.id
            created.save(state_dir: tmpdir)
            Samagotchi::StartingMarker.mark(created.id, state_dir: tmpdir)
            # The continue ends once its new link is saved: its locks go.
            [@lock, @successor_lock].compact.each(&:close)
            @lock = @successor_lock = nil
          end
          stub_const("Samagotchi::SessionManager::TURN_BRIDGE_WAIT", 0)
          allow(Process).to receive(:spawn).and_return(40_007)

          expect(run("-m", "made it", old.id)).to eq(0), err.string
          expect(out.string).to eq("#{label(old, created)}  sent\n")
          expect(inputs_of(created)).to contain_exactly(include("prompt" => "made it"))
        end

        it "with --wait --format json refuses after the wait with asked the id given (session_id null)" do
          stub_const("#{described_class}::CONTINUING_WAIT", 0.05)
          allow(described_class).to receive(:pause)
          old = archived(make)
          continuing(old)

          expect(run("--wait", "--format", "json", "-m", "too soon", old.id)).to eq(1)
          expect(err.string).to eq("#{short(old)}  refused: session #{short(old)} is being continued as #{successor}; send again in a moment\n")
          expect(JSON.parse(out.string)).to eq("status" => "error", "session_id" => nil, "asked" => old.id,
                                               "detail" => "#{short(old)}  refused: session #{short(old)} is being continued as #{successor}; send again in a moment")
        end

        it "refuses after the wait, nothing written, the old link still archived" do
          stub_const("#{described_class}::CONTINUING_WAIT", 0.05)
          allow(described_class).to receive(:pause)
          old = archived(make)
          continuing(old)

          expect(run("-m", "too soon", old.id)).to eq(1)
          expect(out.string).to eq("#{short(old)}  refused: session #{short(old)} is being continued as #{successor}; send again in a moment\n")
          expect(inputs_of(old)).to be_empty
          expect(archived?(old)).to be(true)
        end
      end
    end

    describe "without a locale (Finder, launchd: stdin and ARGV aren't UTF-8)" do
      it "keeps non-ASCII text from stdin and -m" do
        a = make(owner: "worker")
        serve(a)

        expect(run("-m", "café?".b, a.id, stdin: StringIO.new("h\xC3\xA9llo".dup.force_encoding("US-ASCII")))).to eq(0), err.string
        expect(inputs_of(a).first["prompt"]).to eq("> héllo\n\ncafé?")
      end
    end

    it "doesn't wait on an inherited stdin that is neither a pipe nor a file (a launcher's socket)" do
      a = make(owner: "worker")
      serve(a)
      socket, other_end = UNIXSocket.pair

      # timeout-ok: a hang guard: the send must not read the open socket
      expect(Timeout.timeout(5) { run("-m", "hi", a.id, stdin: socket) }).to eq(0), err.string
      expect(inputs_of(a).first["prompt"]).to eq("hi")
    ensure
      [socket, other_end].compact.each(&:close)
    end

    it "is a usage error with neither -m nor stdin, or both blank" do
      a = make(owner: "worker")
      tty = StringIO.new("")
      def tty.tty? = true

      expect(run(a.id, stdin: tty)).to eq(2)
      expect(run("-m", " ", a.id, stdin: StringIO.new("\n \n"))).to eq(2)
      expect(err.string).to include("Usage: chi send")
      expect(inputs_of(a)).to be_empty
    end

    it "refuses a message over 16 KiB before sending any" do
      a = make(owner: "worker")

      expect(run("-m", "x" * ((16 * 1024) + 1), a.id)).to eq(1)
      expect(err.string).to include("chi send: the message is 16385 bytes; the limit is 16 KiB")
      expect(inputs_of(a)).to be_empty
    end

    it "asks for targets, and has no --all" do
      expect(run("-m", "x")).to eq(2)
      expect(err.string).to include("give session ids")
      expect(run("-m", "x", "--all")).to eq(2)
      expect(err.string).to include("--all")
    end

    it "prints help" do
      expect(run("--help")).to eq(0)
      expect(out.string).to include("Usage: chi send", "-m TEXT", "chi sessions list --live")
      # Only the owner's message un-stops a session; the header says so.
      expect(out.string.gsub(/\s+/, " ")).to include("Yours starts a stopped session's worker (an agent's doesn't: see --as)")
    end
  end

  describe "SendCommand::Vision.answer" do
    let(:provider) { FakeProviderServer.start }
    let(:config_home) { Dir.mktmpdir("send-vision") }

    around do |example|
      FakeProviderServer.without_webmock do
        saved = ENV["XDG_CONFIG_HOME"]
        saved_model = ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
        FileUtils.mkdir_p(File.join(config_home, "samagotchi"))
        File.write(File.join(config_home, "samagotchi", "config.yml"), <<~YAML)
          default: {model: "box:txt"}
          hosts:
            box: {url: "#{provider.base_url}", api: openai}
            down: {url: "http://127.0.0.1:9/v1"}
          model_aliases: {pic: "box:vis", blind: "box:vis"}
          models:
            blind: {vision: false}
        YAML
        ENV["XDG_CONFIG_HOME"] = config_home
        Samagotchi::Config.reload!(cli_overrides: {})
        example.run
      ensure
        ENV["XDG_CONFIG_HOME"] = saved
        ENV["SAMAGOTCHI_DEFAULT_MODEL"] = saved_model
        Samagotchi::Config.reload!(cli_overrides: {})
        provider.stop
        FileUtils.rm_rf(config_home)
      end
    end

    it "asks as the worker does: the host's model list, per-model vision: under an alias, unknown for a host it can't ask" do
      provider.default("/v1/models", json: { data: [{ id: "txt", architecture: { input_modalities: %w[text] } },
                                                    { id: "vis", architecture: { input_modalities: %w[text image] } }] })
      provider.default("/props", status: 404, json: { error: { message: "no" } })

      answers = ["box:txt", "", "pic", "blind", "box:other", "down:gemma"].to_h do |model|
        answer = Samagotchi::SendCommand::Vision.answer(model)
        [model, [answer.value, answer.reason]]
      end

      expect(answers).to eq("box:txt" => [false, "host box lists txt as text-only"],
                            "" => [false, "host box lists txt as text-only"],
                            "pic" => [true, nil],
                            "blind" => [false, "models: blind sets vision: false"],
                            "box:other" => [nil, nil],
                            "down:gemma" => [nil, nil])
    end
  end

  RemoteBackend.both(self) do
    describe "--image" do
      let(:fixtures) { File.expand_path("fixtures/images", __dir__) }
      let(:png) { File.join(fixtures, "tiny.png") }
      let(:jpg) { File.join(fixtures, "tiny.jpg") }

      # No model server here: whether the model sees images is unknown, as
      # with a host chi can't ask (the examples below that refuse say no).
      before { allow(Samagotchi::SendCommand::Vision).to receive(:answer).and_return(Samagotchi::SendCommand::Vision::UNKNOWN) }

      # Each ref names a file in that session's own images/.
      def images_in(session, input)
        input.fetch("images").map do |ref|
          expect(File.file?(File.join(dir_of(session), ref["file"]))).to be(true), "#{ref["file"]} missing in #{short(session)}"
          ref["name"]
        end
      end

      it "copies the image into the session and sends it as a ref with the message" do
        a = make(owner: "worker")
        events = serve(a)

        expect(run("--image", png, "-m", "why is this red?", short(a))).to eq(0), err.string

        expect(out.string).to eq("#{short(a)}  sent with 1 image\n")
        input = inputs_of(a).first
        expect(input).to include("prompt" => "why is this red?", "client_id" => "cli:send")
        expect(images_in(a, input)).to eq(["tiny.png"])
        expect(events.first).to include(type: :turn_enqueued, images: [include(name: "tiny.png")])
      end

      it "uploads the images to a continued session's newest link, where the message goes" do
        old = make
        Samagotchi::ArchiveStore.archive(old.id, state_dir: tmpdir)
        newer = make(owner: "worker")
        newer.continues = old.id
        newer.save(state_dir: tmpdir)
        serve(newer)

        expect(run("--image", png, "-m", "and this?", short(old))).to eq(0), err.string
        expect(out.string).to eq("#{short(old)} → #{short(newer)} (continued)  sent with 1 image\n")
        expect(images_in(newer, inputs_of(newer).first)).to eq(["tiny.png"])
        expect(Dir.exist?(File.join(dir_of(old), "images"))).to be(false)
      end

      it "sends each image to each session, from its own images/, ingesting a file once",
         local_only: "ingests here once; remotely chi web stores each upload again" do
        a = make(owner: "worker")
        b = make(owner: "worker")
        serve(a)
        serve(b)
        allow(Samagotchi::ImageStore).to receive(:ingest).and_call_original

        expect(run("--image=#{png}", "--image", jpg, "-m", "look", a.id, b.id)).to eq(0), err.string

        expect(out.string.lines).to eq(["#{short(a)}  sent with 2 images\n", "#{short(b)}  sent with 2 images\n"])
        expect(images_in(a, inputs_of(a).first)).to eq(["tiny.png", "tiny.jpg"])
        expect(images_in(b, inputs_of(b).first)).to eq(["tiny.png", "tiny.jpg"])
        expect(Samagotchi::ImageStore).to have_received(:ingest).twice
      end

      it "converts an image the model can't take (bmp) to png" do
        skip "no sips or ImageMagick" unless Samagotchi::ImageResizer.detect.available?
        a = make(owner: "worker")
        serve(a)

        expect(run("--image", File.join(fixtures, "tiny.bmp"), "-m", "hm", a.id)).to eq(0), err.string
        expect(inputs_of(a).first["images"].first["file"]).to end_with(".png")
      end

      it "says a busy session runs the image message after the current turn" do
        a = make(owner: "worker", status: Samagotchi::Session::STATUS_RUNNING)
        serve(a)

        expect(run("--image", png, "-m", "and this?", a.id)).to eq(0)
        expect(out.string).to eq("#{short(a)}  sent with 1 image (runs after the current turn)\n")
      end

      it "refuses a missing file or a non-image (exit 1) and too many images (usage, 2) before sending anything" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--image", "/nope/shot.png", "-m", "x", a.id)).to eq(1)
        expect(err.string).to include("chi send: /nope/shot.png: no such file")
        # A text file named .png.
        expect(run("--image", File.join(fixtures, "text.png"), "-m", "x", a.id)).to eq(1)
        expect(err.string).to include("chi send: text.png is not an image chi can send")
        expect(run(*(["--image", png] * 21), "-m", "x", a.id)).to eq(2)
        expect(err.string).to include("at most 20 images")
        expect(inputs_of(a)).to be_empty
      end

      it "reports a missing image as a --format json error line (a run-time failure, not usage)" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--wait", "--format", "json", "--image", "/nope/shot.png", "-m", "x", a.id)).to eq(1)
        line = JSON.parse(out.string)
        expect(line).to include("status" => "error", "session_id" => nil)
        expect(line["detail"]).to include("/nope/shot.png: no such file")
        expect(inputs_of(a)).to be_empty
      end

      it "needs text with the images, also with --wait (which would otherwise only wait)" do
        a = make(owner: "worker")
        tty = StringIO.new("")
        def tty.tty? = true

        expect(run("--image", png, a.id, stdin: tty)).to eq(2)
        expect(run("--wait", "--image", png, a.id, stdin: tty)).to eq(2)
        expect(err.string.scan("chi send: --image needs a message: pass -m TEXT or pipe it in").size).to eq(2)
        expect(inputs_of(a)).to be_empty
      end

      it "takes piped context as the text" do
        a = make(owner: "worker")
        serve(a)

        expect(run("--image", png, a.id, stdin: StringIO.new("the error log\n"))).to eq(0), err.string
        expect(inputs_of(a).first).to include("prompt" => "the error log")
      end

      it "fails the one session it can't copy into and still sends to the others",
         local_only: "the copy into this machine's session folder; remotely chi web stores each upload" do
        a = make(owner: "worker")
        b = make(owner: "worker")
        serve(b)
        allow(Samagotchi::ImageStore).to receive(:copy_file).and_call_original
        allow(Samagotchi::ImageStore).to receive(:copy_file)
          .with(anything, from: anything, to: dir_of(a)).and_raise(Errno::ENOSPC, "images")

        expect(run("--image", png, "-m", "x", a.id, b.id)).to eq(1)
        expect(out.string.lines).to eq(["#{short(a)}  failed: No space left on device - images\n",
                                        "#{short(b)}  sent with 1 image\n"])
        expect(inputs_of(a)).to be_empty
      end

      it "with --new starts the session idle, waits for its worker, then sends the turn with the image (one worker)" do
        started = nil
        worker = nil
        allow(Process).to receive(:spawn) do
          # The worker coming up a moment later, as a real one does: it owns
          # the session, then serves its Bridge.
          started ||= Samagotchi::Session.list(state_dir: tmpdir).first
          worker ||= Thread.new do
            sleep(0.3) # sleep-ok: the worker comes up a moment after the send began waiting
            locks << Samagotchi::OwnerLock.acquire(dir_of(started), kind: "worker")
            serve(started)
          end
          40_005
        end

        Dir.mktmpdir("proj") do |dir|
          expect(run("--new", "--dir", dir, "--image", png, "-m", "what is this?")).to eq(0), err.string
        end

        worker.join
        expect(Process).to have_received(:spawn).once
        expect(out.string).to eq("#{started.id}  started with 1 image\n")
        session = Samagotchi::Session.load(started.id, state_dir: tmpdir)
        expect(session.last_prompt).to be_nil
        expect(session.first_preview).to eq("what is this?")
        input = inputs_of(started).first
        expect(input).to include("prompt" => "what is this?")
        expect(images_in(started, input)).to eq(["tiny.png"])
      end

      describe "to a model that can't take images" do
        let(:text_only) { Samagotchi::VisionSupport::Answer.new(value: false, reason: "host main lists gemma4 as text-only") }

        it "refuses that session up front with the reason, sends to the others, and exits 1" do
          a = make(owner: "worker")
          b = make(owner: "worker")
          b.model_name = "vis-model"
          b.save(state_dir: tmpdir)
          serve(a)
          events_b = serve(b)
          allow(Samagotchi::SendCommand::Vision).to receive(:answer) do |model|
            model == "gemma4" ? text_only : Samagotchi::VisionSupport::Answer.new(value: true, reason: nil)
          end

          expect(run("--image", png, "-m", "look", a.id, b.id)).to eq(1)
          expect(out.string.lines).to eq(["#{short(a)}  refused: gemma4 can't take images (host main lists gemma4 as text-only); " \
                                          "send text only or switch the model (/model)\n",
                                          "#{short(b)}  sent with 1 image\n"])
          expect(inputs_of(a)).to be_empty
          # Remotely the images are uploaded before the turn route refuses them.
          expect(Dir.exist?(File.join(dir_of(a), "images"))).to be(false) if backend == :local
          expect(events_b.first).to include(type: :turn_enqueued)
        end

        it "with --wait says so on stderr and exits 1 without sending" do
          a = make(owner: "worker")
          serve(a)
          allow(Samagotchi::SendCommand::Vision).to receive(:answer).and_return(text_only)

          expect(run("--wait", "--image", png, "-m", "look", a.id)).to eq(1)
          expect(err.string).to include("#{short(a)}  refused: gemma4 can't take images")
          expect(out.string).to eq("")
          expect(inputs_of(a)).to be_empty
        end

        it "with --new starts no session" do
          allow(Samagotchi::SendCommand::Vision).to receive(:answer).with("txt", typed: nil).and_return(text_only)
          allow(Process).to receive(:spawn)

          expect(run("--new", "--model", "txt", "--image", png, "-m", "hi")).to eq(1)
          expect(err.string).to include("chi send: refused: txt can't take images (host main lists gemma4 as text-only)")
          expect(Samagotchi::Session.list(state_dir: tmpdir)).to be_empty
          expect(Process).not_to have_received(:spawn)
        end

        it "sends as before when it is unknown whether the model sees images, and checks nothing without images" do
          a = make(owner: "worker")
          serve(a)
          allow(Samagotchi::SendCommand::Vision).to receive(:answer).and_return(Samagotchi::VisionSupport::Answer.new(value: nil, reason: nil))

          expect(run("--image", png, "-m", "look", a.id)).to eq(0), err.string
          expect(run("-m", "text", a.id)).to eq(0)
          expect(Samagotchi::SendCommand::Vision).to have_received(:answer).once
        end
      end

      it "with --new keeps the idle session and names it when its worker never comes up" do
        stub_const("Samagotchi::SessionManager::TURN_BRIDGE_WAIT", 0)
        allow(Process).to receive(:spawn).and_return(40_006)

        expect(run("--new", "--image", png, "-m", "hi")).to eq(1)
        started = Samagotchi::Session.list(state_dir: tmpdir).first
        expect(out.string).to eq("#{started.id}  failed: its worker did not start; the session is kept (#{via.attach(started.id)})\n")
        expect(Process).to have_received(:spawn).once
      end
    end
  end

  describe "bin/chi send" do
    let(:chi) { File.expand_path("../bin/chi", __dir__) }

    let(:xdg) { Dir.mktmpdir("chi-send") }
    let(:tmpdir) { FileUtils.mkdir_p(Samagotchi::Session.default_state_dir(env: { "XDG_STATE_HOME" => xdg })).first }

    after { FileUtils.rm_rf(xdg) }

    it "keeps the order of the ids given when stdout and stderr share a pipe" do
      repl = make(owner: "tui")
      live = make(owner: "worker")
      serve(live)

      output, _status = Open3.capture2e({ "XDG_STATE_HOME" => xdg }, RbConfig.ruby, chi, "send", "-m", "x",
                                        short(repl), "nope", short(live), stdin_data: "")

      expect(output.lines.map { |line| line[/refused|no session nope|sent/] }).to eq(["refused", "no session nope", "sent"])
    end

    it "is wired before the main option parser, and keeps non-ASCII text without a locale" do
      a = make(owner: "worker")
      # A history with non-ASCII in it, read with no locale.
      a.messages = [{ role: "user", content: "caf\u00E9 \u2615" }, { role: "model", content: "\u2014 ok" }]
      a.save(state_dir: tmpdir)
      events = serve(a)

      # No locale at all, as an app started from Finder or launchd has it.
      # GEM_HOME/GEM_PATH as Bundler set them: CI installs the gems under
      # vendor/bundle, where a bare ruby can't find nokogiri.
      bare = ENV.to_h.slice("GEM_HOME", "GEM_PATH")
                .merge("XDG_STATE_HOME" => xdg, "HOME" => Dir.home, "SAMAGOTCHI_KEYCHAIN" => "off", "PATH" => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin")
      stdout, stderr, status = Open3.capture3(bare, RbConfig.ruby, chi, "send", "-m", "caf\u00E9?", short(a),
                                              stdin_data: "h\u00E9llo", unsetenv_others: true)

      expect(status.exitstatus).to eq(0), stderr
      expect(stdout).to eq("#{short(a)}  sent\n")
      expect(stderr).not_to include("warning")
      expect(events.map { |e| e.slice(:type, :client_id, :prompt) })
        .to eq([{ type: :turn_enqueued, client_id: "cli:send", prompt: "> héllo\n\ncafé?" }])
    end
  end
end
