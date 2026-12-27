# frozen_string_literal: true

require "tmpdir"
require "samagotchi/terminal_ui"
require_relative "support/recording_surface"

# The in-process TUI runs its own Engine, so it owns its session like a worker
# does: a session a worker owns can't be resumed here, and while the TUI runs
# its session no worker can take it.
RSpec.describe "TerminalUI session ownership" do
  let(:state_home) { Dir.mktmpdir("tui-owner-state") }
  let(:client) { instance_double(Samagotchi::Client) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: Dir.pwd).tap(&:save)
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id) }

  around do |example|
    saved = ENV.to_h.slice("SAMAGOTCHI_DEFAULT_MODEL", "XDG_STATE_HOME")
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "gemma4"
    ENV["XDG_STATE_HOME"] = state_home
    example.run
  ensure
    %w[SAMAGOTCHI_DEFAULT_MODEL XDG_STATE_HOME].each { |k| ENV.delete(k) }
    saved.each { |k, v| ENV[k] = v }
    FileUtils.remove_entry(state_home)
  end

  it "refuses to resume a session a worker owns, before loading it" do
    lock = Samagotchi::OwnerLock.acquire(session_dir, kind: "worker")
    expect(Samagotchi::Session).not_to receive(:load)

    expect { Samagotchi::TerminalUI.new(client: client, session_id: session.id) }
      .to raise_error(Samagotchi::TerminalUI::SessionBusy, /chi web.*pid #{Process.pid}/)
  ensure
    lock&.release
  end

  it "refuses an unknown session before claiming it" do
    expect { Samagotchi::TerminalUI.new(client: client, session_id: "deadbeef") }
      .to raise_error(Samagotchi::Session::NotFound, "no session deadbeef")
    expect(Dir.exist?(Samagotchi::Session.session_dir("deadbeef"))).to be false
  end

  it "owns a resumed session for as long as it lives" do
    ui = Samagotchi::TerminalUI.new(client: client, session_id: session.id)

    expect(Samagotchi::OwnerLock.owner(session_dir)).to have_attributes(kind: "tui", pid: Process.pid)
    expect(Samagotchi::OwnerLock.acquire(session_dir, kind: "worker", wait: 0)).to be_nil
    expect(ui).to be_a(Samagotchi::TerminalUI)
  end

  # The next worker could no longer tell which messages the dead turn had
  # merged once this run settled its mark (LeftInputs).
  it "settles the messages a dead worker had claimed with its turn, before this run's own" do
    inbox = Samagotchi::SessionInbox
    { "merged" => "m1", "not taken" => "m2" }.each do |prompt, id|
      inbox.claim_input_file(inbox.write_input(session_dir, prompt: prompt, client_id: "cli:send", enqueued_id: id))
    end
    session.messages = [{ role: "user", content: "task" }, { role: "user", content: "merged" }]
    session.status = Samagotchi::Session::STATUS_RUNNING
    session.interrupted_turn = Samagotchi::InterruptedTurn.new(id: "t1", iteration: 2, enqueued_id: "q1", merged: %w[m1])
    session.save

    expect { Samagotchi::TerminalUI.new(client: client, session_id: session.id, prompt: "/toolkit").run }.to output.to_stdout

    expect(inbox.waiting_inputs(session_dir).map { |input| input[:prompt] }).to eq(["not taken"])
    expect(inbox.claimed_input_files(session_dir)).to be_empty
    expect(inbox.merged_into(session_dir, "m1")&.into).to eq("q1")
    saved = Samagotchi::Session.load(session.id)
    expect(saved.interrupted_turn).to be_nil
    expect(saved.messages.map { |m| m[:content] }).to match(["task", "merged", /worker-stopped/])
  end

  # A worker that died while it waited left its question in the file; this
  # TUI owns the session now, so nobody can answer it (Worker#drop_dead_question).
  it "drops a question a dead worker saved, on resume" do
    session.pending_question = { id: "q1", question: "Which?", options: %w[a b] }
    session.save

    Samagotchi::TerminalUI.new(client: client, session_id: session.id)

    expect(Samagotchi::Session.load(session.id).pending_question).to be_nil
  end
end
