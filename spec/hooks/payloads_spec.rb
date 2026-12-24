# frozen_string_literal: true

require "samagotchi/hooks"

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

  it "knows no keys for an event chi doesn't fire" do
    expect([described_class.keys(:made_up), described_class.required(:keys)]).to eq([nil, nil])
  end
end
