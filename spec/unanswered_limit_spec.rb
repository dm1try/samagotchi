# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/unanswered_limit"
require "samagotchi/schedules"
require "samagotchi/session"
require "support/test_backend"

# Which turns nobody is there for (TurnContext#unattended).
RSpec.describe Samagotchi::UnansweredLimit do
  let(:root) { Dir.mktmpdir("unanswered-limit") }
  let(:state_dir) { File.join(root, "sessions") }
  let(:schedules) { Samagotchi::Schedules.new(state_dir: state_dir) }
  let(:session) { new_session }

  after { FileUtils.rm_rf(root) }

  def new_session
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: root)
                       .tap { |s| s.save(state_dir: state_dir) }
  end

  def schedule_on(id)
    schedules.add(target: id, prompt: "Check", recurrence: Samagotchi::Schedules.recurrence(every: "1h"))
  end

  describe ".unattended?" do
    def unattended?(client_id)
      described_class.unattended?(Samagotchi::TurnOrigin.new(client_id: client_id), session: session, state_dir: state_dir)
    end

    people = [nil, "web:t", "tui:1", "cli:send", "spawn:first", "card:answer", "participant:p_1"]
    others = %w[agent:claude session:ab12cd34 peer:codex task:t1 child:ab12 context:c1 delegate:ab12cd34 plugin cli:answer
                switch:btw system:reminder from-the-future]

    it "is a schedule's turn, whatever the file says" do
      expect(unattended?("system:schedule:s1")).to be(true)
    end

    it "is any other sender's that is no person, once an enabled schedule runs against the session" do
      expect(others.select { |id| unattended?(id) }).to eq([])
      schedule_on(session.id)
      expect(others.reject { |id| unattended?(id) }).to eq([])
    end

    it "is never a person's, nor one naming no sender; the schedules aren't read for them" do
      schedule_on(session.id)
      expect(Samagotchi::Schedules).not_to receive(:runs_against?)
      expect(people.select { |id| unattended?(id) }).to eq([])
    end

    it "is the turn an unattended parent gave its delegate, no other delegate's" do
      expect(unattended?("delegate:ab12cd34:unattended")).to be(true)
      expect(unattended?("delegate:ab12cd34")).to be(false)
    end

    it "is an automatic turn in a session the mark is on, but never a person's, nor one an attended parent gave" do
      session.unattended = true
      expect(others.reject { |id| unattended?(id) }).to eq(["delegate:ab12cd34"])
      expect(people.select { |id| unattended?(id) }).to eq([])
    end

    it "is never a turn the owner's own words were forwarded into: they wrote them just now" do
      schedule_on(session.id)
      session.unattended = true
      expect(Samagotchi::Schedules).not_to receive(:runs_against?)
      expect(unattended?("forward:ab12cd34")).to be(false)
    end

    it "is not an agent's turn while the schedules can't be read" do
      schedule_on(session.id)
      File.write(schedules.path, "{ not json")
      expect(unattended?("agent:claude")).to be(false)
      expect(unattended?("system:schedule:s1")).to be(true)
    end
  end

  describe ".mark" do
    def mark(client_id, saved) = described_class.mark(Samagotchi::TurnOrigin.new(client_id: client_id), saved)

    it "is set by a schedule or an unattended parent, cleared by a person, a forward or an attended parent, kept by any other" do
      expect(["system:schedule:s1", "delegate:ab12cd34:unattended"].map { |id| mark(id, nil) }).to eq([true, true])
      expect([nil, "web:t", "cli:send", "participant:p_1", "forward:ab12cd34", "delegate:ab12cd34"].map { |id| mark(id, true) }.compact).to eq([])
      kept = %w[cli:answer task:t1 context:c1 child:ab12 system:reminder agent:claude]
      expect(kept.map { |id| [mark(id, true), mark(id, nil)] }.uniq).to eq([[true, nil]])
    end
  end

  describe ".minutes" do
    around { |example| with_config_home(File.join(root, "config")) { example.run } }

    def minutes(unattended, set: nil)
      session.settings = Samagotchi::SessionConfig::Settings.new(core: { "session.unanswered_minutes" => set }.compact)
      described_class.minutes(Samagotchi::TurnContext.none(session: session, unattended: unattended))
    end

    def config(value)
      FileUtils.mkdir_p(File.dirname(Samagotchi::ConfigFile.global_path))
      File.write(Samagotchi::ConfigFile.global_path, "session: {unanswered_minutes: #{value}}\n")
      Samagotchi::ConfigFile.clear_yaml_cache!
    end

    it "is 30 in an unattended turn and none in a person's while nothing is set" do
      expect([minutes(true), minutes(false)]).to eq([30, nil])
    end

    it "is the owner's number in every turn, from config.yml, read at each question" do
      config(5)
      expect([minutes(true), minutes(false)]).to eq([5, 5])
      config(12)
      expect([minutes(true), minutes(false)]).to eq([12, 12])
    end

    it "is never for 0, and for a negative number config.yml or the environment lets through" do
      [0, -5].each do |value|
        config(value)
        expect([minutes(true), minutes(false)]).to eq([nil, nil]), value.to_s
      end
      with_env("SAMAGOTCHI_SESSION_UNANSWERED_MINUTES" => "-1") { expect(minutes(true)).to be_nil }
    end

    it "is never for a value that is no whole number, with the config warning" do
      allow(Samagotchi::Log).to receive(:warn)
      ["off", "false", "no limit", "0.5"].each do |value|
        config(value)
        expect([minutes(true), minutes(false)]).to eq([nil, nil]), value
      end
      with_env("SAMAGOTCHI_SESSION_UNANSWERED_MINUTES" => "off") { expect(minutes(true)).to be_nil }
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:config, "invalid_value", echo: a_string_ending_with('"no limit" — using 0'), key: "session.unanswered_minutes").at_least(:once)
    end

    it "is the session's own number first (chi --set)" do
      config(5)
      expect([minutes(true, set: 45), minutes(false, set: 45), minutes(true, set: 0)]).to eq([45, 45, nil])
    end

    it "is none without a turn: an anytime command's ask never gets the running turn's" do
      config(5)
      expect(described_class.minutes(nil)).to be_nil
    end
  end

  describe "Schedules.runs_against?" do
    def runs_against?(id) = Samagotchi::Schedules.runs_against?(id, state_dir: state_dir)

    it "is an enabled schedule's current link, not another session, a disabled one's or none" do
      expect(runs_against?(session.id)).to be(false)
      entry = schedule_on(session.id)
      expect(runs_against?(session.id)).to be(true)
      expect(runs_against?(new_session.id)).to be(false)
      expect(runs_against?(nil)).to be(false)
      schedules.disable(entry.id)
      expect(runs_against?(session.id)).to be(false)
    end

    it "is the session a fired date entry's turn still runs in: that entry is off by then" do
      entry = schedule_on(new_session.id)
      schedules.disable(entry.id)
      rewrite(entry.id, "pending_session_id" => session.id)
      expect(runs_against?(session.id)).to be(true)
    end

    it "lists no session" do
      schedule_on(session.id)
      expect(Samagotchi::SessionChain::Links).not_to receive(:new)
      expect(runs_against?(session.id)).to be(true)
    end

    it "is false, never an error, for a file chi can't open" do
      FileUtils.mkdir_p(schedules.path)
      expect(runs_against?(session.id)).to be(false)
    end

    def rewrite(id, fields)
      data = JSON.parse(File.read(schedules.path))
      data["schedules"].find { |record| record["id"] == id }.merge!(fields)
      File.write(schedules.path, JSON.generate(data))
    end
  end

  describe "Engine#run_turn" do
    around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

    let(:backend) { test_backend }
    let(:engine) { test_engine(backend, client: test_client, profile: "gemma4").tap { |e| e.session_state_dir = state_dir } }

    before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }

    it "sets the fact once, at the turn's start: a schedule changed meanwhile doesn't change it" do
      schedule_on(session.id)
      seen = []
      allow(backend).to receive(:complete) do |context:, **|
        FileUtils.rm_f(schedules.path)
        seen << context.unattended << Samagotchi::Engine::PeerView.new(engine).unattended?
        Samagotchi::LLM::ModelResult.new(text: "done", conversation: [{ role: "model", content: "done" }], exhausted: false,
                                         pending_tool_calls: false, tool_activity: [], canceled: false)
      end
      expect(Samagotchi::Schedules).to receive(:runs_against?).once.and_call_original

      engine.run_turn(session, "hi", origin: { client_id: "agent:claude" })
      engine.run_turn(session, "hi", origin: { client_id: "web:t" })

      expect(seen).to eq([true, true, false, false])
    end

    # A delegate's later turns have other senders, and a one-time schedule is
    # off once it fired: the session's file keeps what the last of them said.
    it "saves the mark, and the later automatic turns follow it until a person's turn" do
      seen = []
      allow(backend).to receive(:complete) do |context:, **|
        seen << context.unattended
        Samagotchi::LLM::ModelResult.new(text: "done", conversation: [{ role: "model", content: "done" }], exhausted: false,
                                         pending_tool_calls: false, tool_activity: [], canceled: false)
      end
      saved = lambda do |client_id|
        loaded = Samagotchi::Session.load(session.id, state_dir: state_dir)
        engine.run_turn(loaded, "hi", origin: { client_id: client_id })
        loaded.save(state_dir: state_dir)
        JSON.parse(File.read(Samagotchi::Session.session_file(session.id, state_dir: state_dir)))["unattended"]
      end

      marks = %w[task:t1 delegate:ab12cd34:unattended cli:answer task:t1 context:c1 web:t task:t1 system:schedule:s1 child:ab12
                 delegate:ab12cd34 task:t1].map(&saved)

      expect(seen).to eq([false, true, true, true, true, false, false, true, true, false, false])
      expect(marks).to eq([nil, true, true, true, true, nil, nil, true, true, nil, nil])
      expect(File.read(Samagotchi::Session.session_file(session.id, state_dir: state_dir))).not_to include("unattended")
    end
  end

  describe Samagotchi::UnansweredLimit::Countdown do
    let(:now) { [100.0] }

    def countdown(minutes) = described_class.new(minutes, clock: -> { now[0] })

    it "is over once the looked-at time adds up to the minutes" do
      limit = countdown(1)
      11.times { now[0] += 5; expect(limit).not_to be_over }
      now[0] += 5
      expect(limit).to be_over
      expect(limit.waited).to eq(60)
    end

    it "counts a jump of the clock (the machine slept) as 5 s" do
      limit = countdown(1)
      now[0] += 36_000
      expect(limit).not_to be_over
      expect(limit.waited).to eq(5)
    end

    it "is never over without minutes" do
      limit = countdown(nil)
      100.times { now[0] += 5; expect(limit).not_to be_over }
    end
  end
end
