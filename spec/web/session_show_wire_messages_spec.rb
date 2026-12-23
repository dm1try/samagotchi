# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/session"
require_relative "../support/worker_links"

# A live worker's messages come to chi web as JSON (string keys) and are given
# a session's symbol keys where they enter (SessionShow#restored_messages,
# #live_tail). So a session shows the same with a worker (this chi's or the
# last release's, whose JSON is the same) as from its file: every kind of
# message, once literally and once against the wire.
RSpec.describe Samagotchi::Web::App, "a live worker's messages, converted as they enter" do
  include WorkerLinks

  TURN = "0f8b6d3e-1c2a-4b5d-8e9f-000000000001"

  let(:state_dir) { File.realpath(Dir.mktmpdir("wire-messages")) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: state_dir, test_run: true).tap do |s|
      s.messages = messages
      s.save(state_dir: state_dir)
    end
  end
  let(:messages) do
    [
      { role: "system", content: "PROMPT" },
      { role: "user", content: "fix it", turn_id: TURN, client_id: "web:tab-1", at: "2026-12-01T10:00:00Z",
        images: [{ file: "images/0123456789abcdef.png", name: "a.png", mime: "image/png", width: 3, height: 2 }] },
      { role: "model", content: "", thinking: "let me look", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => "a.rb" } }] },
      { role: "tool_response", content: "[read]\nbody", tool_call_id: "c1", tool_ids: ["t41"] },
      { role: "user", kind: "steer", source: "check-in", content: "how is it going?" },
      { role: "user", kind: "input", source: "delegate_report", content: "session: s2\nchild done" },
      { role: "user", kind: "recovery", content: "finish the tool call" },
      { role: "assistant", content: "Fixed in a.rb.", display: "Fixed.",
        display_refs: [{ match: "JIRA-1", kind: "issue", target: { id: "JIRA-1" } }] },
      { role: "system", kind: "note", source: "calendar", context_source: "ctx-1", turn_start: true, turn_id: "t2",
        content: "[CONTEXT NOTE from calendar]\nmeeting moved\n[END NOTE]" },
      { role: "assistant", content: "Noted." },
      { role: "system", kind: "note", source: "peer", peer: { name: "claude", inline: true }, content: "[CONTEXT NOTE from peer]\nhi\n[END NOTE]" },
      { role: "user", content: "and mine", turn_id: "t3", author: "p:p_1", author_name: "Ann", participant_mode: "pair",
        client_id: "participant:p_1", revises: { turn_id: TURN } },
      { role: "system", kind: "turn_note", content: "[SYSTEM: the previous turn ended with no visible answer (thinking only, or nothing). " \
                                                     "The user's last message is still unanswered.]",
        empty_answer: { retries: 2, steps: [{ role: "assistant", content: "", thinking: "hmm" }], refusal: { category: "bio" } } },
      { role: "user", content: "by an agent", turn_id: "t4", client_id: "agent:bot", verify: { turn_id: TURN, quote: "Fixed" } },
      { role: "user", content: "I chose not to continue because: enough", opening_id: "o-1" },
      { role: "user", content: "!(ls)\nREADME" }
    ]
  end
  # As the Bridge sends them.
  let(:wire) { JSON.parse(JSON.generate(messages)) }
  let(:snapshot) do
    { "snapshot" => { "messages" => wire, "current_turn" => nil, "queued" => [], "cards" => [], "event_seq" => 4, "event_id" => "4-1" },
      "session_state_snapshot" => { "event_seq" => 4, "status" => "idle", "prompt_parts" => [] }, "working_directory" => state_dir }
  end

  after { FileUtils.rm_rf(state_dir) }

  def manager
    Class.new do
      def session_owner(_id, state_dir: nil) = nil
      def read_responses(_id, since_time: nil, state_dir: nil) = []
      def retention_sweep_if_due(state_dir: nil) = nil
    end.new
  end

  # The app, with a live worker whose Bridge answers +bridge+ ({path => [status, body]}), or none.
  def app(bridge = nil)
    app = described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0, markdown: false)
    link = if bridge
             live_link({ port: 4321, version: Samagotchi::VERSION, protocol: Samagotchi::WorkerLink::PROTOCOL })
           else
             Samagotchi::WorkerLink::None.new
           end
    allow(app).to receive_messages(worker_link: link, bridge_event_seq: nil)
    allow(app).to receive(:bridge_get) { |_id, path| (bridge || {}).fetch(path, [nil, nil]) }
    app
  end

  def get(app, path = "")
    env = Rack::MockRequest.env_for("/api/sessions/#{session.id}#{path}", "HTTP_HOST" => "127.0.0.1", "REMOTE_ADDR" => "127.0.0.1")
    status, _headers, body = app.call(env)
    expect(status).to eq(200)
    JSON.parse(body.first)
  end

  def shown(data) = data["messages"].map { |m| m.except("ref", "drawn", "marks") }

  it "shows every kind of message with its labels" do
    ref = { "match" => "JIRA-1", "kind" => "issue", "target" => { "id" => "JIRA-1" }, "actions" => [] }
    image = { "file" => "images/0123456789abcdef.png", "name" => "a.png", "width" => 3, "height" => 2 }
    expect(shown(get(app("snapshot" => [200, snapshot])))).to eq(
      [{ "role" => "user", "content" => "fix it", "at" => "2026-12-01T10:00:00Z", "client_id" => "web:tab-1", "turn_id" => TURN,
         "images" => [image] },
       { "role" => "assistant", "content" => "" },
       { "role" => "steer", "content" => "how is it going?", "source" => "check-in", "step" => 2 },
       { "role" => "user", "content" => "session: s2\nchild done", "merged" => true, "step" => 2, "source" => "delegate_report" },
       { "role" => "assistant", "content" => "Fixed in a.rb.", "display" => "Fixed.", "display_refs" => [ref] },
       { "role" => "note", "content" => "meeting moved", "label" => "calendar", "context_source" => "ctx-1", "turn_start" => true,
         "turn_id" => "t2" },
       { "role" => "assistant", "content" => "Noted." },
       { "role" => "note", "content" => "hi", "label" => "peer", "peer" => { "name" => "claude", "inline" => true } },
       { "role" => "user", "content" => "and mine", "client_id" => "participant:p_1", "turn_id" => "t3", "revises" => { "turn_id" => TURN },
         "author" => "p:p_1", "author_name" => "Ann", "participant_mode" => "pair" },
       { "role" => "assistant", "content" => "" },
       { "role" => "empty_answer", "content" => "", "retries" => 2, "refusal" => { "category" => "bio" } },
       { "role" => "user", "content" => "by an agent", "client_id" => "agent:bot", "turn_id" => "t4", "agent" => true, "verify" => true },
       { "role" => "user", "content" => "I chose not to continue because: enough", "opening_id" => "o-1" },
       { "role" => "user", "content" => "!(ls)\nREADME" }]
    )
  end

  it "shows a live session as its file does" do
    live = get(app("snapshot" => [200, snapshot]))
    saved = get(app)
    %w[messages turn_drawings failed_turn edits objectives].each { |key| expect(live[key]).to eq(saved[key]), key }
  end

  it "skips an entry that is no message" do
    snapshot["snapshot"]["messages"] = ["damaged", nil, *wire]
    expect(shown(get(app("snapshot" => [200, snapshot]))).size).to eq(shown(get(app)).size)
  end

  it "reads the tail's answer alike from GET tail, an older worker's snapshot and the file" do
    answer = wire.find { |m| m["content"] == "Fixed in a.rb." }
    tail = { "session_state_snapshot" => { "status" => "idle" }, "working_directory" => state_dir, "answer" => answer, "cards" => [] }
    path = "?tail=1&turn_id=#{TURN}"
    roads = [
      get(app("tail?turn_id=#{TURN}" => [200, tail]), path),
      get(app("tail?turn_id=#{TURN}" => [404, { "error" => "not_found" }], "snapshot" => [200, snapshot]), path),
      get(app, path)
    ]
    expect(roads.map { |data| data["messages"] }).to all(eq(roads.last["messages"]))
    expect(roads.last["messages"]).to match([a_hash_including("content" => "Fixed in a.rb.", "display" => "Fixed.",
                                                              "display_refs" => [a_hash_including("match" => "JIRA-1")])])
    without = tail.merge("answer" => nil)
    expect(get(app("tail?turn_id=#{TURN}" => [200, without]), path)["messages"]).to eq([])
  end

  it "builds the working set from them as from the file" do
    File.write(File.join(state_dir, "a.rb"), "body\n")
    live = get(app("snapshot" => [200, snapshot]), "/working_set")
    expect(live["items"]).to eq(get(app, "/working_set")["items"])
    expect(live["items"].map { |item| item["key"] }).to eq([File.join(state_dir, "a.rb")])
  end
end
