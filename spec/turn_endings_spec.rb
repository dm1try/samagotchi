# frozen_string_literal: true

require "samagotchi/turn_endings"
require "samagotchi/image_store"
require "samagotchi/model_profile"
require "samagotchi/last_turn"

RSpec.describe Samagotchi::TurnEndings do
  describe ".failure_line" do
    it "says chi failed, with the message's first line, its class and where the details are" do
      error = RuntimeError.new("boom\nat line 2")

      expect(described_class.failure_line(error)).to eq("chi error: boom (RuntimeError); details in samagotchi.log")
    end

    it "reads a message holding raw bytes as UTF-8 (the bytes that failed may be in it)" do
      line = described_class.failure_line(RuntimeError.new("bad \xFF naïve".b))

      expect(line).to be_valid_encoding
      expect(line).to eq("chi error: bad ? naïve (RuntimeError); details in samagotchi.log")
    end

    it "keeps a provider error's summary and a UserError's message" do
      provider = Samagotchi::LLM::ServerError.new("HTTP 500", host: "fw", status: 500)

      expect(described_class.failure_line(provider)).to eq(provider.summary)
      expect(described_class.failure_line(Samagotchi::ImageStore::Error.new("x.png is not an image"))).to eq("x.png is not an image")
      expect(described_class.failure_line(Samagotchi::ModelProfile::UnknownHost.new("no host fw"))).to eq("no host fw")
    end
  end

  describe "#failed_event" do
    let(:endings) { described_class.new(failure_summary: ->(error) { "summary of #{error.message}" }) }

    it "gives chi's own error its kind and line; a provider error's and a UserError's stay as they were" do
      chi = endings.failed_event(IOError.new("disk"), 0.5)
      provider = endings.failed_event(Samagotchi::LLM::ServerError.new("HTTP 500", host: "fw", status: 500), 0.5)
      user = endings.failed_event(Samagotchi::ImageStore::Error.new("x.png is not an image"), 0.5)

      expect(chi).to eq(type: :turn_failed, error_class: "IOError", message: "disk", duration_ms: 500,
                        error_kind: :chi_error, summary: "chi error: disk (IOError); details in samagotchi.log")
      expect(provider).to include(error_kind: :server, retryable: false, host: "fw", summary: "summary of HTTP 500")
      expect(user).to eq(type: :turn_failed, error_class: "Samagotchi::ImageStore::Error", message: "x.png is not an image",
                         duration_ms: 500)
      expect(endings.stop_facts(chi)).to eq(error_kind: "chi_error", retryable: nil, kept_steps: nil)
    end

    # A code beside bad_request (which covers context overflows too): a
    # schedule stops at once on it (Schedules::CONFIG_FAILURES).
    it "gives a model the host doesn't serve its own code, and keeps it and the host for last_turn" do
      error = Samagotchi::LLM::BadRequest.new("main: HTTP 404: model x not found", host: "main", status: 404, model_not_served: true)
      event = endings.failed_event(error, 0.5)
      overflow = endings.failed_event(Samagotchi::LLM::BadRequest.new("too long", host: "main", status: 400, context_overflow: true), 0.5)

      expect(event).to include(error_kind: :bad_request, error_reason: :model_not_served, host: "main")
      expect(overflow).not_to have_key(:error_reason)
      expect(endings.failure_facts(event)).to eq(error_reason: "model_not_served", error_host: "main")
      expect(endings.failure_facts(overflow)).to eq(error_host: "main")
      expect(endings.failure_facts(endings.failed_event(IOError.new("disk"), 0.1))).to eq({})
      expect(endings.failure_facts({ type: :turn_canceled })).to eq({})
      expect(Samagotchi::LastTurn.new(outcome: "failed", **endings.failure_facts(event)).to_file)
        .to eq("outcome" => "failed", "error_reason" => "model_not_served", "error_host" => "main")
    end
  end

  describe "#failed_messages" do
    let(:endings) { described_class.new(failure_summary: ->(error) { error.summary }) }

    def failed_error(after, before: [])
      session = Struct.new(:messages).new(before)
      turn = Struct.new(:session, :messages, :continue).new(session, after, false)
      overflow = Samagotchi::LLM::BadRequest.new("main: HTTP 400: too long", host: "main", status: 400,
                                                  context_overflow: true)
      error = Samagotchi::LLM::FailedTurn.attach(overflow, after)
      endings.failed_messages(turn, error)
      error
    end

    def chat_step(id, name, arguments, content)
      [{ role: "model", tool_calls: [{ id: id, name: name, arguments: arguments }] },
       { role: "tool_response", tool_call_id: id, content: content }]
    end

    it "keeps only this turn's successful write and edit paths, newest first" do
      after = chat_step("c1", "write", { path: "a" }, "[write]\nWritten 1 bytes to a") +
              chat_step("c2", "edit", { path: "b" }, "[edit]\nEdited b: replaced 1 bytes with 1 bytes") +
              chat_step("c3", "execute", { command: "echo" }, "[execute]\nok")
      error = failed_error(after)

      expect(error.steps).to eq(3)
      expect(error.files).to eq(%w[b a])
      expect(error.kept_steps).to be_nil
      note = Samagotchi::TurnNote.failed(error.summary, restored: true, steps: error.steps, files: error.files)
      expect(note[:content]).to include("after 3 tool steps", "Files written or edited: b, a.")
    end

    it "uses the paired call's path rather than requiring a particular success output" do
      error = failed_error(chat_step("c1", "write", { path: "a" }, "[write]\nok"))

      expect(error.files).to eq(%w[a])
    end

    it "does not name a failed write" do
      error = failed_error(chat_step("c1", "write", { path: "a" }, "[write]\nError: disk full"))

      expect(error.files).to eq([])
      note = Samagotchi::TurnNote.failed(error.summary, restored: true, steps: error.steps, files: error.files)
      expect(note[:content]).not_to include("Files written or edited")
    end

    it "puts only this turn's still-running tasks on the error" do
      tasks = [{ id: "t1", command: "sleep 10" }]
      allow(Samagotchi::Tools::TaskRuntime).to receive(:running_created_in).and_return(tasks)
      error = failed_error(chat_step("c1", "task_create", { content: "sleep 10" }, "[task_create]\ntask_id: t1"))

      expect(error.tasks).to eq(%w[t1])
      expect(error.running_tasks).to eq(tasks)
      note = Samagotchi::TurnNote.failed(error.summary, restored: true, steps: error.steps,
                                        tasks: error.tasks, running_tasks: error.running_tasks)
      expect(note[:content]).to include("Still running: task t1 (sleep 10).")
      expect(note[:lost][:tasks]).to eq(%w[t1])
    end
  end
end
