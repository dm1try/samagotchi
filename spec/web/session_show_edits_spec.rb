# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/bridge/turn_drawings"
require_relative "../support/worker_links"
require_relative "../support/edit_cases"

# The owner's show and tail read of a session that holds edits
# (messages-edit P4b): every item names its entry by a ref that resolves
# on the conversation (from the file and from a worker's string-keyed
# snapshot alike), an edited one carries what the model reads in its place,
# a step's rows theirs by output id, and the show the chip's numbers.
# Without an edit nothing is added (the goldens hold that).
RSpec.describe Samagotchi::Web::App, "the show's edit forms" do
  include WorkerLinks

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:state_dir) { Dir.mktmpdir }
  let(:items) { EditCases.base_history }
  let(:chat) do
    EditCases.chat_entries(items).tap do |entries|
      entries[1][:turn_id] = "turn-1"
      entries[9][:turn_id] = "turn-2"
      EditCases.edit!(entries, items, drops: [{ steps: %w[t3], note: "repeat", by: "plugin:loop-guard" }])
      answer = EditCases.entry_index(entries, items[5][1])
      op = Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: [Samagotchi::LLMContextRefs.entry_ref(entries, answer)])
      Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: "old plan"), actor: "user")
      entries.find { |entry| entry[:tool_call_id] == "t3" }[Samagotchi::ToolResponse::LOADED] = ["x"]
    end
  end

  before { Samagotchi::Bridge::TurnDrawings::Synth::MEMO.clear }
  after { FileUtils.rm_rf(state_dir) }

  def loader_for(messages)
    Class.new do
      define_singleton_method(:load) do |_id, state_dir: nil|
        Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: "/work").tap { |s| s.messages = messages }
      end
      define_singleton_method(:session_dir) { |id, state_dir: nil| File.join(state_dir.to_s, id) }
      define_singleton_method(:exist?) { |_id, state_dir: nil| true }
    end
  end

  def manager
    Class.new do
      def session_owner(_id, state_dir: nil) = nil
      def read_responses(_id, since_time: nil, state_dir: nil) = []
      def retention_sweep_if_due(state_dir: nil) = nil
    end.new
  end

  def app_for(messages, live: nil)
    app = described_class.new(manager: manager, state_dir: state_dir, session_class: loader_for(messages), bridge_wait_timeout: 0,
                              markdown: false)
    allow(app).to receive(:bridge_get_json).and_call_original
    stub_snapshot_get(app, "s1", live)
    app
  end

  def get(app, query = "")
    JSON.parse(app.call(Rack::MockRequest.env_for("/api/sessions/s1#{query}", "HTTP_HOST" => "127.0.0.1"))[2].first)
  end

  def resolves?(ref)
    !Samagotchi::LLMContextRefs.resolve(chat, ref).is_a?(Samagotchi::LLMContextRefs::Refusal)
  end

  it "names every item by a ref that resolves, gives the edited ones the model's text, and the chip its count" do
    data = get(app_for(chat))
    messages = data["messages"]

    refs = messages.filter_map { |m| m["ref"] }
    expect(refs.size).to eq(messages.size)
    expect(refs).to all(satisfy { |ref| resolves?(ref) })
    expect(refs).to include("step:t1", "step:t3")

    answer = messages.find { |m| m["content"] == items[5][1] }
    expect(answer["llm"]).to include("text" => "(dropped by the user: old plan)", "who" => "the user", "kind" => "drop")
    expect(answer["llm"]["order"]).to be_a(Integer)
    step3 = messages.find { |m| m["ref"] == "step:t3" }
    expect(step3["llm"]).to include("text" => "(dropped by loop-guard: repeat)", "kind" => "drop")
    expect(step3["marks"]["t3"]["llm"]).to include("text" => "(dropped by loop-guard: repeat)")
    step2 = messages.find { |m| m["ref"] == "step:t2" }
    expect(step2["llm"]).to be_nil
    expect(data["edits"]).to eq("count" => 2, "stubs" => 0, "waiting" => 0)
  end

  it "names them alike from a worker's snapshot (string keys)" do
    from_file = get(app_for(chat))["messages"].map { |m| m["ref"] }
    live = { "snapshot" => { "messages" => JSON.parse(JSON.generate(chat)), "event_seq" => 1, "event_id" => "1-1" },
             "session_state_snapshot" => { "event_seq" => 1, "status" => "idle" } }
    from_snapshot = get(app_for(chat, live: live))["messages"].map { |m| m["ref"] }
    expect(from_snapshot).to eq(from_file)
  end

  # messages-edit P4c: refs on every item and in the tail, edits or not (the page's pill names any entry);
  # the edit forms and the chip's numbers stay with a saved edit.
  it "gives a session without edits its refs and no edit data" do
    plain = EditCases.chat_entries(items).tap { |entries| entries[9][:turn_id] = "turn-2" }
    data = get(app_for(plain))
    refs = data["messages"].map { |m| m["ref"] }
    expect(refs).to all(be_a(String))
    step = plain.index { |entry| Samagotchi::LLMContextView.step?(entry) }
    expect(refs).to include(Samagotchi::LLMContextRefs.entry_ref(plain, 1), Samagotchi::LLMContextRefs.step_ref(plain, step))
    expect(data["messages"].map(&:keys).flatten).not_to include("llm")
    expect(data).not_to have_key("edits")
    expect(get(app_for(plain), "?tail=1&turn_id=turn-2")["refs"]).to eq(
      "opening" => Samagotchi::LLMContextRefs.entry_ref(plain, 9), "answer" => Samagotchi::LLMContextRefs.entry_ref(plain, 12)
    )
  end

  it "logs a failed pass over the items and shows them as they are" do
    app = app_for(chat)
    allow(app).to receive(:with_output_forms).and_raise(ArgumentError, "boom")
    allow(Samagotchi::Log).to receive(:debug).and_call_original
    data = get(app)
    expect(Samagotchi::Log).to have_received(:debug).with(:web, "with_forms_failed", error: "ArgumentError")
    expect(data["messages"].map(&:keys).flatten).not_to include("ref", "llm")
  end

  it "gives a tail read the refs of the turn's opening and answer" do
    tail = get(app_for(chat), "?tail=1&turn_id=turn-2")
    expect(tail["refs"]).to eq("opening" => Samagotchi::LLMContextRefs.entry_ref(chat, 9),
                               "answer" => Samagotchi::LLMContextRefs.entry_ref(chat, 12))
  end
end
