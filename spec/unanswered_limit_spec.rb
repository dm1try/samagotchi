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
      described_class.unattended?(Samagotchi::TurnOrigin.new(client_id: client_id), session_id: session.id, state_dir: state_dir)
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

    it "is not an agent's turn while the schedules can't be read" do
      schedule_on(session.id)
      File.write(schedules.path, "{ not json")
      expect(unattended?("agent:claude")).to be(false)
      expect(unattended?("system:schedule:s1")).to be(true)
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
        seen << context.unattended << engine.send(:turn_context).unattended
        Samagotchi::LLM::ModelResult.new(text: "done", conversation: [{ role: "model", content: "done" }], exhausted: false,
                                         pending_tool_calls: false, tool_activity: [], canceled: false)
      end
      expect(Samagotchi::Schedules).to receive(:runs_against?).once.and_call_original

      engine.run_turn(session, "hi", origin: { client_id: "agent:claude" })
      engine.run_turn(session, "hi", origin: { client_id: "web:t" })

      expect(seen).to eq([true, true, false, false])
    end
  end
end
