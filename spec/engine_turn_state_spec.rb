# frozen_string_literal: true

require "samagotchi/engine"
require "samagotchi/session"
require "support/test_backend"
require_relative "support/fake_chat_adapter"

# The turn's cross-thread state as other threads see it: the turn flag,
# the cancel controller, the turn's sink, the steers and the activity
# clock. engine_steer_spec.rb pins the steers dropped after a completed
# and a failed turn; this adds the Interrupt ending.
RSpec.describe Samagotchi::Engine, "turn state" do
  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:client) { test_client }
  let(:backend) { test_backend }
  let(:engine) { test_engine(backend, client: client) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd) }

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow(Samagotchi::Log).to receive(:info).and_call_original
  end

  def loop_result(output = "done")
    Samagotchi::LLM::ModelResult.new(text: output, conversation: [{ role: "model", content: output }], exhausted: false,
                                     pending_tool_calls: false, tool_activity: [], canceled: false)
  end

  def expect_idle
    expect(engine.turn_running?).to be(false)
    expect(engine.active_cancel_controller).to be_nil
    expect(engine.cancel_current_turn!).to be(false)
  end

  describe "the turn flag and the cancel controller" do
    it "are set while the loop runs and cleared after a completed turn" do
      seen = nil
      allow(backend).to receive(:complete) do |cancel_controller:, **|
        seen = [engine.turn_running?, engine.active_cancel_controller]
        expect(seen.last).to equal(cancel_controller)
        loop_result
      end

      engine.run_turn(session, "hi")

      expect(seen.first).to be(true)
      expect(seen.last).to be_a(Samagotchi::CancellationController)
      expect_idle
    end

    it "are cleared after a failed turn" do
      allow(backend).to receive(:complete) { raise "boom" }

      expect { engine.run_turn(session, "hi") }.to raise_error(RuntimeError, "boom")

      expect_idle
    end

    it "are cleared after an Interrupt, and a steer left is logged as dropped" do
      allow(backend).to receive(:complete) do
        engine.steer("too late", source: "check-in")
        raise Interrupt
      end

      expect { engine.run_turn(session, "hi") }.to raise_error(Interrupt)

      expect_idle
      expect(Samagotchi::Log).to have_received(:info).with(:turn, "steer_dropped", source: "check-in", why: "turn_ended", chars: 8)
    end

    it "cancel_current_turn! is false when idle" do
      expect(engine.cancel_current_turn!).to be(false)
    end
  end

  describe "#input_waiting? (run_turn's input_waiting: probe)" do
    it "asks the probe inside the turn and is false outside it and for a turn given none" do
      waiting = true
      seen = []
      allow(backend).to receive(:complete) do
        seen << Samagotchi::Engine::PeerView.new(engine).input_waiting? # what a tool sees
        waiting = false
        seen << engine.input_waiting?
        loop_result
      end

      expect(engine.input_waiting?).to be(false)
      engine.run_turn(session, "hi", input_waiting: -> { waiting })
      waiting = true

      expect(seen).to eq([true, false])
      expect(engine.input_waiting?).to be(false)
      engine.run_turn(session, "again")
      expect(seen.last(2)).to eq([false, false])
    end

    it "asks the probe for a person's message alone with person: true" do
      seen = []
      allow(backend).to receive(:complete) do
        seen << engine.input_waiting? << engine.input_waiting?(person: true)
        loop_result
      end

      engine.run_turn(session, "hi", input_waiting: ->(person: false) { !person })
      expect(seen).to eq([true, false])
    end

    it "is false when the probe raises, warned once a turn" do
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      seen = []
      allow(backend).to receive(:complete) do
        2.times { seen << engine.input_waiting? }
        loop_result
      end
      probe = -> { raise Errno::EACCES, "input" }

      2.times { engine.run_turn(session, "hi", input_waiting: probe) }

      expect(seen).to eq([false] * 4)
      expect(Samagotchi::Log).to have_received(:warn).with(:turn, "input_waiting_failed", error: "Errno::EACCES", msg: a_string_including("input")).twice
    end
  end

  it "record_activity advances activity_seq at the turn's release" do
    allow(backend).to receive(:complete) { loop_result }
    before_seq = engine.activity_seq
    before_at = engine.last_activity_at

    engine.run_turn(session, "hi")

    expect(engine.activity_seq).to be > before_seq
    expect(engine.last_activity_at).to be >= before_at
  end

  it "a card and a hook notice shown in the turn reach the turn's sink" do
    sunk = []
    allow(backend).to receive(:complete) do
      engine.show_card(source: "spec", title: "Card")
      engine.send(:hook_notify, "heads up", :info, "spec-hook")
      loop_result
    end

    engine.run_turn(session, "hi", on_event: ->(event) { sunk << event })

    card = sunk.find { |e| e[:type] == :card }
    notice = sunk.find { |e| e[:type] == :hook_notice }
    expect(card).to include(title: "Card", in_turn: true)
    expect(notice).to include(text: "heads up", hook: "spec-hook")
  end

  it "drains or logs every accepted steer exactly once under 4 steering threads" do
    accepted = Queue.new
    drained = []
    dropped = []
    allow(Samagotchi::Log).to receive(:info).and_wrap_original do |original, *args, **fields|
      dropped << fields[:source] if args == [:turn, "steer_dropped"]
      original.call(*args, **fields)
    end
    allow(backend).to receive(:complete) do |pending_input:, **|
      threads = Array.new(4) do |t|
        Thread.new do
          50.times do |i|
            source = "t#{t}-#{i}"
            accepted << source if engine.steer("s", source: source)
          end
        end
      end
      drained.concat(pending_input.call(at_answer: false)) while threads.any?(&:alive?)
      threads.each(&:join)
      # Half drained now, the rest left for the turn's end.
      drained.concat(pending_input.call(at_answer: false))
      4.times { |t| engine.steer("s", source: "late-#{t}") && (accepted << "late-#{t}") }
      loop_result
    end

    engine.run_turn(session, "hi")

    accepted_sources = []
    accepted_sources << accepted.pop until accepted.empty?
    taken = drained.map { |s| s[:source] }
    expect(accepted_sources.size).to eq(204)
    expect((taken + dropped).sort).to eq(accepted_sources.sort)
    expect(dropped).to match_array(%w[late-0 late-1 late-2 late-3])
  end

  describe "the begin window (cell A)" do
    it "during the profile probe the turn has its controller, the probe can be cut, and a Stop lands" do
      entered = Queue.new
      release = Queue.new
      probe_cancel = nil
      allow(engine).to receive(:refresh_profile!) do
        probe_cancel = Samagotchi::Client.probe_cancel
        entered << true
        release.pop
      end
      allow(backend).to receive(:complete) { loop_result }

      turn = Thread.new { engine.run_turn(session, "hi") }
      entered.pop
      controller = engine.active_cancel_controller
      observed = [engine.turn_running?, controller, engine.cancel_current_turn!(:manual)]
      release << true
      turn.value

      expect(observed).to eq([true, controller, true])
      expect(controller).to be_a(Samagotchi::CancellationController).and have_attributes(reason: :manual)
      expect(probe_cancel).to equal(controller)
    end
  end

  describe "a raise in the profile refresh (cell A2)" do
    it "ends the turn as turn_failed and clears the flag, controller and sink" do
      allow(engine).to receive(:refresh_profile!).and_raise(RuntimeError, "probe failed")
      events = []
      engine.subscribe(observer: ->(event) { events << event[:type] })

      expect { engine.run_turn(session, "hi") }.to raise_error(RuntimeError, "probe failed")

      expect(events).to include(:turn_started, :turn_failed)
      expect_idle
      expect(engine.turn_state.in_turn_sink).to eq([false, nil])
    end
  end

  # The running turn's conversation as its loop builds it (TurnCheckpoint
  # copies it at the boundaries).
  describe "#live_conversation" do
    let(:adapter) { FakeChatAdapter.new }
    let(:engine) { chat_engine(adapter, client: client) }

    it "is nil before and after a turn, though the tool host still holds the last turn's conversation" do
      adapter.enqueue(FakeChatAdapter.text("done"))
      expect(engine.live_conversation).to be_nil

      engine.run_turn(session, "hi")

      expect(engine_tool_host(engine).llm_context_turn&.conversation).to be_an(Array)
      expect(engine.live_conversation).to be_nil
    end

    it "is the loop's own array mid-turn, with the prompt" do
      seen = []
      adapter.enqueue(lambda { |**|
        seen << engine.live_conversation
        FakeChatAdapter.text("done")
      })

      engine.run_turn(session, "hi there")

      expect(seen.first).to equal(engine_tool_host(engine).llm_context_turn.conversation)
      expect(seen.first.map { |m| m[:content] }).to include("hi there")
    end

    it "is the chat loop's own array mid-turn, with the tool results so far" do
      seen = []
      adapter.enqueue(FakeChatAdapter.tools(["c1", "no_such_tool", {}]),
                      lambda { |**|
                        seen << engine.live_conversation.dup
                        FakeChatAdapter.text("done")
                      })

      engine.run_turn(session, "hi chat")

      roles = seen.first.map { |m| m[:role] }
      expect(seen.first.map { |m| m[:content] }).to include("hi chat")
      expect(roles.last).to eq("tool_response").or eq("tool")
      expect(engine.live_conversation).to be_nil
    end
  end
end
