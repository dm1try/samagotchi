# frozen_string_literal: true

require "samagotchi/hooks"
require "samagotchi/guardrails/verdict"
require "samagotchi/session_messages"

# The hook events' builders: their keywords are the events' keys. That the
# fire sites use them is checked at real fires (HookPayloadKeys) and by
# events_drift_spec.
RSpec.describe Samagotchi::Hooks::Payloads do
  # The builders that bring an ask_user that asks nobody.
  let(:own_ask_user) { %i[generation_progress question_asked] }

  # An AnswerDisplay's and AnswerRefs' part here: a callable per event.
  def values_for(keys)
    keys.to_h { |key| [key, "a #{key}"] }.tap do |values|
      values[:present] = double(presenter: :present_call) if values.key?(:present)
      values[:refs] = double(adder: :refs_call) if values.key?(:refs)
    end
  end

  it "has one builder per hook event" do
    expect(described_class::BUILDERS).to match_array(Samagotchi::Hooks::EVENTS)
  end

  Samagotchi::Hooks::EVENTS.each do |event|
    it "builds #{event} with its keywords as keys, the optional ones only when given" do
      extra = own_ask_user.include?(event) ? %i[type ask_user] : [:type]
      values = values_for(described_class.keys(event))
      held = values.merge(values.key?(:present) ? { present: :present_call } : {}, values.key?(:refs) ? { refs: :refs_call } : {})

      full = described_class.public_send(event, **values)
      expect(full).to include(type: event, **held)
      expect(full.keys).to match_array(described_class.keys(event) + extra)

      least = described_class.public_send(event, **values.slice(*described_class.required(event)))
      expect(least.keys).to match_array(described_class.required(event) + extra)
    end
  end

  it "has an optional key for what is there only sometimes" do
    optional = Samagotchi::Hooks::EVENTS.to_h { |event| [event, described_class.keys(event) - described_class.required(event)] }
    expect(optional.reject { |_, keys| keys.empty? }).to eq(generation_progress: [:restarted], after_tool_call: [:tool_id])
  end

  it "hands present: and refs: the event they are on" do
    display = double
    refs = double
    allow(display).to receive(:presenter) { |event| -> { event } }
    allow(refs).to receive(:adder) { |event| -> { event } }

    event = described_class.after_turn(status: "completed", messages: [], answer: "a", present: display, refs: refs)

    expect(event[:present].call).to be(event)
    expect(event[:refs].call).to be(event)
  end

  describe "VALUES, what each key holds" do
    # Every key of every event, as chi sends it.
    let(:real) do
      row = { id: "p_1", name: "Alex" }
      call = { name: "read", path: "a.txt" }
      verdict = Samagotchi::Guardrails::Verdict.new(call: call)
      { session_start: { session_id: "s1" },
        before_turn: { session_id: "s1", prompt: nil, resumed: true, messages: [] },
        before_generation: { iteration: 1 },
        generation_progress: { iteration: 1, thinking: "", text: "a", thinking_chars: 0, text_chars: 1, elapsed_ms: 5, restarted: true },
        after_generation: { iteration: 1, response: "", messages: [{ role: "user", content: "q" }] },
        before_tool_call: { iteration: 1, call: call, params: nil, blocked: false, block_reason: nil, guardrail: verdict, context: {}, targets: {} },
        question_asked: { kind: "approval", text: "", question: {}, refs: -> {} },
        after_tool_call: { iteration: 1, tool: "read", output: "", status: "stopped", call: call, elapsed_ms: nil, result: "", tool_id: "t1" },
        after_turn: { status: "canceled", messages: [], answer: nil, present: -> {}, refs: -> {} },
        session_end: { session_id: "s1" },
        participants_changed: { session_id: nil, participants: [row], joined: [], left: [row] },
        peer_wait_ended: { peer: "claude", session_id: nil, minutes: 10 } }
    end

    it "has the builders' events and keys" do
      expect(described_class::VALUES.transform_values(&:keys)).to eq(described_class::BUILDERS.to_h { |event| [event, described_class.keys(event)] })
    end

    it "takes what chi sends, nil where chi sends nil" do
      expect(real.keys).to match_array(described_class::BUILDERS)
      expect(real.flat_map { |event, fields| described_class.wrong_values(event, fields) }).to eq([])
    end

    it "takes no object of another kind in any key" do
      real.each do |event, fields|
        expect(described_class.wrong_values(event, fields.transform_values { Object.new }).size).to eq(fields.size), event.to_s
      end
    end

    it "names the key, what chi sends and what it got: a class, a word, a shape" do
      expect(described_class.wrong_values(:after_generation, iteration: 1, response: { id: 1 }, messages: "hi")).to eq(
        ["after_generation's response: is String, not #{{ id: 1 }.inspect}", "after_generation's messages: is Array, not \"hi\""]
      )
      expect(described_class.wrong_values(:after_turn, status: "ok", answer: 1)).to eq(
        ['after_turn\'s status: is "completed" or "canceled", not "ok"', "after_turn's answer: is String or nil, not 1"]
      )
      expect(described_class.wrong_values(:before_tool_call, call: { path: "a" }, guardrail: nil)).to eq(
        ["before_tool_call's call: is a Hash with a String name:, not #{{ path: "a" }.inspect}", "before_tool_call's guardrail: is the call's verdict, not nil"]
      )
      expect(described_class.wrong_values(:participants_changed, joined: ["p_1"])).to eq(
        ['participants_changed\'s joined: is an Array of {id:, name:}, not ["p_1"]']
      )
    end

    context "with messages:" do
      def wrong(*messages) = described_class.wrong_values(:before_turn, messages: messages)

      it "takes what chi sends: each role, a kind, chi's own keys, a session read back from its file" do
        sent = [{ role: "system", content: "s", kind: "note" }, { role: "user", content: "q", at: "2026-01-01", images: [{ file: "a.png" }] },
                { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => "a" } }] },
                { role: "tool_response", content: "[read]", tool_call_id: "c1" }]

        expect(wrong(*sent)).to eq([])
        expect(wrong(*Samagotchi::SessionMessages.restore(JSON.parse(JSON.generate(sent))))).to eq([])
      end

      it "takes a nil kind:, which reads as none" do
        expect(wrong({ role: "user", content: "q", kind: nil })).to eq([])
      end

      it "names the first wrong entry, and what chi sends" do
        good = { role: "user", content: "q" }
        roles = '"user" or "model" or "system" or "tool_response"'

        expect(wrong(good, { role: "assistant", content: "a" }, "hi")).to eq(["before_turn's messages[1][:role]: is #{roles}, not \"assistant\""])
        expect(wrong({ role: :user, content: "q" })).to eq(["before_turn's messages[0][:role]: is #{roles}, not :user"])
        expect(wrong({ "role" => "user", "content" => "q" }))
          .to eq(["before_turn's messages[0]: has the keys \"role\", \"content\"; chi's keys are symbols, such as role: and content:"])
        expect(wrong({ role: "model", content: nil })).to eq(["before_turn's messages[0][:content]: is String, not nil"])
        expect(wrong({ role: "user", content: "q", kind: :note })).to eq(["before_turn's messages[0][:kind]: is String, not :note"])
        expect(wrong({ role: "user" })).to eq(["before_turn's messages[0]: has no content:; chi always sends role: and content:"])
        expect(wrong("hi")).to eq(["before_turn's messages[0]: is Hash, not \"hi\""])
      end

      it "looks at them in every event that has them" do
        events = described_class::VALUES.select { |_, keys| keys.key?(:messages) }.keys
        expect(events).to eq(%i[before_turn after_generation after_turn])
        expect(events.map { |event| described_class.wrong_values(event, messages: [1]) })
          .to eq(events.map { |event| ["#{event}'s messages[0]: is Hash, not 1"] })
      end
    end

    it "looks only at the keys given and the events chi fires" do
      expect(described_class.wrong_values(:after_turn, {})).to eq([])
      expect(described_class.wrong_values(:after_turn, author: 1, type: 2)).to eq([])
      expect(described_class.wrong_values(:made_up, status: 1)).to eq([])
    end

    it "takes restarted: false, which chi leaves out" do
      expect(described_class.wrong_values(:generation_progress, restarted: false)).to eq([])
    end
  end

  it "knows no keys for an event chi doesn't fire" do
    expect([described_class.keys(:made_up), described_class.required(:keys)]).to eq([nil, nil])
  end
end
