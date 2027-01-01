# frozen_string_literal: true

require "json"
require "samagotchi/worker_link"
require "samagotchi/terminal_ui"
require "samagotchi/terminal_ui/attached_loop"
require "samagotchi/session_access"
require_relative "../support/recording_surface"

# /continue [TASK]: what the loop asks the session access for, what it says,
# and where it sends its AttachLauncher (#onward). The continue itself is
# session_continue_spec's.
RSpec.describe Samagotchi::TerminalUI::AttachedLoop, "/continue" do
  let(:screen) { RecordingSurface.new(columns: 200) }
  let(:client) { instance_double(Samagotchi::BridgeClient, session_id: "s1aaaaaaaa") }
  let(:access) { instance_double(Samagotchi::SessionAccess::Local, create: created, await_worker: true) }
  let(:created) { Samagotchi::SessionAccess::Created.new(id: "s2bbbbbbbb") }
  let(:idle) { { "messages" => [], "current_turn" => nil, "queued" => [], "event_seq" => 1 } }
  let(:reads) { [] }

  before { allow(Samagotchi::SessionAccess::Local).to receive(:new).and_return(access) }

  def loop_for(**options) = described_class.new(client: client, screen: screen, client_id: "tui:1", **options)

  def run_lines(*lines, snapshot: idle, attached: loop_for)
    allow(client).to receive(:follow) { |**, &block| block.call("type" => "snapshot", "snapshot" => snapshot) && double("stream", close: nil) }
    [attached.run(input: ->(_prompt, prefill) { reads << prefill; lines.shift }), attached.onward]
  end

  it "continues the session idle, and goes on to the new link with the task as typed" do
    ended, onward = run_lines("/continue fix the login page,\nand its test")

    expect(ended).to eq(:continued)
    expect(onward).to have_attributes(session_id: "s2bbbbbbbb", prompt: "fix the login page,\nand its test", draft: nil)
    expect(access).to have_received(:create)
      .with(Samagotchi::SessionAccess::NewSession.new(prompt: nil, idle: true, continues: "s1aaaaaaaa"))
    expect(screen.lines.last).to eq("Continued s1aaaaaa in s2bbbbbb; s1aaaaaa is archived")
  end

  it "alone, sends nothing on" do
    expect(run_lines("/continue").last).to have_attributes(session_id: "s2bbbbbbbb", prompt: nil)
  end

  it "says what moved and the model's warning" do
    allow(access).to receive(:create).and_return(created.with(moved_children: %w[k1], model_warning: "model x is gone"))
    run_lines("/continue")
    expect(screen.lines.last).to eq("Continued s1aaaaaa in s2bbbbbb; s1aaaaaa is archived; 1 open delegate moved; model x is gone")
  end

  it "goes on though the new link's worker can't be asked: the continue is done" do
    allow(access).to receive(:await_worker).and_raise(Errno::ECONNREFUSED)
    expect(run_lines("/continue fix it").first).to eq(:continued)
  end

  it "says the step limit's line to a bare yes or no, and never continues with it" do
    ["/continue yes", "/continue No", "/continue n"].each do |line|
      expect(run_lines(line, nil)).to eq([:detached, nil])
      expect(screen.lines).to include("not continued: #{Samagotchi::ContinueLine::STEP_LIMIT}")
    end
    expect(access).not_to have_received(:create)
  end

  {
    busy: "a turn is running",
    offer: Samagotchi::ContinueLine::STEP_LIMIT,
    queued: "queued"
  }.each do |reason, words|
    it "refused (#{reason}): says why, and the line is back in the input" do
      allow(access).to receive(:create).and_raise(Samagotchi::SessionManager::ArchiveRefused.new("s1aaaaaaaa", reason))

      attached = loop_for
      typed = Queue.new
      prefills = Queue.new
      allow(client).to receive(:follow) { |**, &block| block.call("type" => "snapshot", "snapshot" => idle) && double("stream", close: nil) }
      thread = Thread.new { attached.run(input: ->(_prompt, prefill) { prefills << prefill; typed.pop }) }
      expect(prefills.pop(timeout: 2)).to be_nil
      typed << "/continue fix it"
      # The read after the line may open before it is refused.
      wait_for("the line back in the input", timeout: 2) { prefills.pop(timeout: 0.05) == "/continue fix it" }
      expect(screen.lines.last).to start_with("not continued: ").and include(words)
      typed << nil
      join!(thread, "the attached loop")
      expect(attached.onward).to be_nil
    end
  end

  it "with a question open it is the command, never the answer: refused, the question stays" do
    allow(access).to receive(:create).and_raise(Samagotchi::SessionManager::ArchiveRefused.new("s1aaaaaaaa", :busy))
    allow(client).to receive(:answer)
    asked = idle.merge("current_turn" => { "prompt" => "go", "events" => [] },
                       "pending_question" => { "id" => "q1", "question" => "Which?", "options" => %w[a b], "allow_freeform" => true })
    typed = Queue.new
    prompts = Queue.new
    allow(client).to receive(:follow) { |**, &block| block.call("type" => "snapshot", "snapshot" => asked) && double("stream", close: nil) }
    attached = loop_for
    thread = Thread.new { attached.run(input: ->(prompt, _prefill) { prompts << prompt; typed.pop }) }
    wait_for("the question prompt", timeout: 2) { prompts.pop(timeout: 0.05) == "? " }
    ["/continue fix it", nil].each { |line| typed << line }
    join!(thread, "the attached loop")

    expect(client).not_to have_received(:answer)
    expect(screen.lines).to include("? /continue fix it", start_with("not continued: "))
  end

  it "continued already: that link, the task in its input, unsent" do
    allow(access).to receive(:create).and_raise(Samagotchi::SessionContinue::Refused.new("s1aaaaaaaa", :continued, ids: ["s9cccccccc"]))

    ended, onward = run_lines("/continue fix it")

    expect(ended).to eq(:continued)
    expect(onward).to have_attributes(session_id: "s9cccccccc", prompt: nil, draft: "fix it")
    expect(screen.lines.last).to end_with(": opening that one")
  end

  it "is a person's at a terminal: an agent's terminal and a pipe are refused" do
    [{ as_parent: true }, { wait_at_eof: true }].each do |options|
      expect(loop_for(**options).send(:submit, "/continue fix it")).to be_nil
      expect(screen.lines.last).to eq("not continued: #{described_class::Continuing::CONTINUE_TYPED_ONLY}")
    end
    expect(access).not_to have_received(:create)
  end

  it "isn't sent as a message by /cut or /queue, nor run by -p" do
    allow(client).to receive(:post_turn)
    loop_for.send(:submit, "/queue /continue fix it")
    expect(screen.lines.last).to eq("refused: /continue goes alone, at the prompt")

    run_lines(nil, attached: loop_for(first_prompt: "/continue fix it"))
    expect(screen.lines).to include(start_with("(not run from here: "))
    expect(client).not_to have_received(:post_turn)
    expect(access).not_to have_received(:create)
  end

  it "starts the next loop's input with a draft" do
    run_lines(nil, attached: loop_for(draft: "typed on"))
    expect(reads).to eq(["typed on"])
  end
end
