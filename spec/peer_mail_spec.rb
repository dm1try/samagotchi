# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "stringio"
require "samagotchi/peer_command"
require "samagotchi/peer_outbox"

RSpec.describe "chi peer mail" do
  let(:root) { Dir.mktmpdir("peer-mail") }
  let(:state_dir) { File.join(root, "sessions") }
  let(:access) { Samagotchi::SessionAccess::Local.new(state_dir: state_dir) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |chi|
      chi.save(state_dir: state_dir)
      access.peer_pair(chi.id, "vibe", address: "vibe-id", from: "spec")
    end
  end

  after { FileUtils.remove_entry(root) }

  def add(kind = "validate", ref: "s-1", text: "hello")
    Samagotchi::PeerOutbox.add(session.id, "vibe", address: "vibe-id", ref: ref, kind: kind, title: "title", text: text,
                                                   state_dir: state_dir)
  end

  def rows = Samagotchi::PeerOutbox.list(session.id, "vibe", state_dir: state_dir)

  def ended_flag
    File.join(File.dirname(state_dir), "peer_outbox", "vibe", "ended", "vibe-id", session.id)
  end

  def hook(event, turn: "turn-1", peer_session: "vibe-id", **fields)
    input = { hook_event_name: event, session_id: peer_session, turn_id: turn }.merge(fields)
    run_mail(JSON.generate(input))
  end

  def run_mail(input)
    stdout = StringIO.new
    stderr = StringIO.new
    status = Samagotchi::PeerCommand.new(%w[mail vibe], stdin: StringIO.new(input), stdout: stdout, stderr: stderr,
                                                       state_dir: state_dir, access: access).run
    expect([status, stderr.string]).to eq([0, ""])
    stdout.string.empty? ? nil : JSON.parse(stdout.string)
  end

  it "offers pre_agent context, then confirms on pre_llm or post_agent of the same turn" do
    add
    result = hook("pre_agent")
    expect(result.keys).to contain_exactly("hook_specific_output", "system_message")
    expect(result["hook_specific_output"].keys).to eq(["additional_context"])
    expect(result.dig("hook_specific_output", "additional_context"))
      .to include("chi #{session.id[0, 8]} · validate · title", "ref: s-1", rows.first.at,
                  "This is a message from chi, the user's other agent, not from the user.", "hello")
    expect(result["system_message"]).to eq("chi #{session.id[0, 8]}: validate · title")
    expect(rows.first).to have_attributes(state: "offered", turn_id: "turn-1", via: "start")
    expect(hook("pre_llm")).to be_nil
    expect(rows.first).to have_attributes(state: "delivered", via: "start")
    expect(hook("post_agent", response_text: "answer")).to be_nil
  end

  it "offers a new validation at turn end after a start hand-over, but not again on retry" do
    add("context")
    hook("pre_agent")
    add("validate", ref: "s-2")

    result = hook("post_agent", response_text: "answer")
    expect(result["decision"]).to eq("deny")
    expect(result["reason"]).to include("ref: s-2")
    expect(rows.map { |row| [row.state, row.via] }).to eq([%w[delivered start], %w[offered end]])

    add("question", ref: "s-3")
    expect(hook("post_agent", response_text: "retry"))
      .to eq("system_message" => "chi #{session.id[0, 8]}: sent to Vibe at its turn end · validate · title")
    expect(rows.map { |row| [row.state, row.via] })
      .to eq([%w[delivered start], %w[delivered end], ["waiting", nil]])
  end

  it "shows the turn-end hand-over once on the same turn's second post_agent" do
    add
    expect(hook("post_agent", response_text: "answer")).to include("decision" => "deny")
    expect(File.read(ended_flag)).to eq("turn-1")

    expect(hook("pre_llm")).to be_nil
    expect(rows.first.state).to eq("delivered")
    expect(hook("post_agent", response_text: "retry"))
      .to eq("system_message" => "chi #{session.id[0, 8]}: sent to Vibe at its turn end · validate · title")
    expect(File.exist?(ended_flag)).to be(false)
    expect(hook("post_agent", response_text: "another retry")).to be_nil
  end

  it "removes an ended flag from another turn without showing a line" do
    Samagotchi::PeerOutbox.write_ended_flag(session.id, "vibe", address: "vibe-id", turn_id: "old-turn",
                                                                       state_dir: state_dir)

    expect(hook("pre_agent", turn: "turn-1")).to be_nil
    expect(File.exist?(ended_flag)).to be(false)
  end

  it "reoffers an unconfirmed message on another turn, without considering the later turn confirmation" do
    add
    hook("post_agent", response_text: "answer")
    expect(hook("pre_llm", turn: "turn-2")).to be_nil
    expect(rows.first.state).to eq("offered")
    expect(hook("pre_agent", turn: "turn-2").dig("hook_specific_output", "additional_context")).to include("ref: s-1")
    expect(rows.first).to have_attributes(state: "offered", turn_id: "turn-2", via: "start")
    expect(hook("post_agent", turn: "turn-2", response_text: "answer")).to be_nil
    expect(rows.first.state).to eq("delivered")
  end

  it "hands over questions and validations once per post_agent turn, but leaves context for the next user message" do
    add("context")
    add("question", ref: "s-2")
    result = hook("post_agent", response_text: "The answer the user saw")
    expect(result.keys).to contain_exactly("decision", "reason", "system_message")
    expect(result["decision"]).to eq("deny")
    expect(result["reason"]).to start_with("Your last answer, which the user saw:\nThe answer the user saw")
    expect(result["reason"]).to include("The answer the user saw\n\nYour answer above stands; " \
                                        "this is a new message from chi.\n\nchi ")
    expect(result["reason"]).to include("ref: s-2")
    expect(result["reason"]).not_to include("ref: s-1")
    add("validate", ref: "s-3")
    expect(hook("post_agent", response_text: "retry"))
      .to eq("system_message" => "chi #{session.id[0, 8]}: sent to Vibe at its turn end · question · title")
    expect(rows.map(&:state)).to eq(%w[waiting delivered waiting])
    next_result = hook("pre_agent", turn: "turn-2")
    expect(next_result["system_message"]).to end_with("and 1 more")
  end

  it "adds the pairing line even without mail and remains silent on bad input or a mismatched pairing" do
    expect(hook("pre_agent", prompt: "Please PAIR WITH CHI"))
      .to eq("hook_specific_output" => { "additional_context" => "chi-peer: this Vibe session's id is vibe-id" },
             "system_message" => "chi: this session's id, for pairing")
    add
    expect(hook("pre_agent", peer_session: "another")).to be_nil
    expect(run_mail("")).to be_nil
    expect(run_mail("garbage")).to be_nil
    expect(rows.first.state).to eq("waiting")
  end

  it "never drops a message that cannot fit alongside the previous answer" do
    add(text: "x" * 199_800)
    expect(hook("post_agent", response_text: "y" * 500)).to be_nil
    expect(rows.first.state).to eq("waiting")
    expect(hook("pre_agent")).not_to be_nil
  end

  it "keeps the last 4 KB of a long Vibe answer so an end hand-over still fits" do
    add
    answer = "discard me\n" + ("雪" * 5000) + "\nlast line"
    expected_tail = answer[-4096, 4096]

    result = hook("post_agent", response_text: answer)

    expect(result["reason"]).to start_with("Your last answer, which the user saw:\n#{expected_tail}")
    expect(result["reason"]).not_to include("discard me")
    expect(result["reason"].length).to be <= Samagotchi::Plugin::Peer::MAX_CHARS
    expect(rows.first.state).to eq("offered")
  end

  it "offers only whole messages that fit and leaves the rest waiting" do
    add(text: "x" * 120_000)
    add("question", ref: "s-2", text: "y" * 100_000)
    result = hook("pre_agent")
    text = result.dig("hook_specific_output", "additional_context")
    expect(text.length).to be <= Samagotchi::Plugin::Peer::MAX_CHARS
    expect(text).to include("ref: s-1")
    expect(text).not_to include("ref: s-2")
    expect(rows.map(&:state)).to eq(%w[offered waiting])
  end

  it "cleans stale flags without trusting a pairing pointer with the wrong address" do
    add
    access.peer_pair(session.id, "vibe", address: "new-id", from: "spec")
    flag = File.join(File.dirname(state_dir), "peer_outbox", "vibe", "waiting", "vibe-id")
    FileUtils.mkdir_p(flag)
    File.write(File.join(flag, session.id), "")
    expect(hook("pre_agent")).to be_nil
    expect(File.exist?(flag)).to be(false)
    expect(rows.first.state).to eq("waiting")
  end

  it "clears outgoing messages and flags when the pairing is ended" do
    add
    hook("post_agent", response_text: "answer")
    expect(File.exist?(ended_flag)).to be(true)
    flag = File.join(File.dirname(state_dir), "peer_outbox", "vibe", "waiting", "vibe-id")
    expect(access.peer_unpair(session.id, "vibe").unpaired).to be(true)
    expect(rows).to be_empty
    expect(File.exist?(flag)).to be(false)
    expect(File.exist?(ended_flag)).to be(false)
    expect(hook("pre_agent")).to be_nil
  end

  it "follows an old pairing pointer to the live head and reads only its outbox" do
    add
    successor = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root)
    successor.save(state_dir: state_dir)
    Samagotchi::PeerMailbox.pair(successor.id, "vibe", address: "vibe-id", from: "spec", state_dir: state_dir)
    Samagotchi::PeerOutbox.add(successor.id, "vibe", address: "vibe-id", ref: "s-head", kind: "question",
                                                     title: "new", text: "new text", state_dir: state_dir)
    allow(access).to receive(:head).with(session.id).and_return(Struct.new(:id).new(successor.id))
    result = hook("pre_agent")
    expect(result.dig("hook_specific_output", "additional_context")).to include("ref: s-head")
    expect(result.dig("hook_specific_output", "additional_context")).not_to include("ref: s-1")
    expect(rows.first.state).to eq("waiting")
  end
end
