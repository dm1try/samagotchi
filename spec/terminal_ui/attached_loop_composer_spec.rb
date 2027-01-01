# frozen_string_literal: true

require "json"
require "samagotchi/worker_link"
require_relative "../support/worker_fixtures"
require_relative "../support/worker_links"
require "samagotchi/terminal_ui"
require "samagotchi/terminal_ui/attached_loop"
require_relative "../support/recording_surface"

RSpec.describe Samagotchi::TerminalUI::AttachedLoop, "input" do
  let(:screen) { RecordingSurface.new(columns: 80) }
  let(:client) { instance_double(Samagotchi::BridgeClient, session_id: "s-1234") }
  let(:history_dir) { Dir.mktmpdir("attached-history") }
  let(:ack) { Samagotchi::BridgeClient::Response.new(status: 202, body: '{"enqueued_id":"e1","command_id":"c1"}') }

  around do |example|
    saved = ENV.to_h.slice("SAMAGOTCHI_HISTORY_FILE", "SAMAGOTCHI_DEFAULT_INPUT")
    ENV["SAMAGOTCHI_HISTORY_FILE"] = File.join(history_dir, "history.json")
    example.run
  ensure
    %w[SAMAGOTCHI_HISTORY_FILE SAMAGOTCHI_DEFAULT_INPUT].each { |k| ENV.delete(k) }
    saved.each { |k, v| ENV[k] = v }
    FileUtils.remove_entry(history_dir)
    Reline::HISTORY.clear
  end

  before do
    allow(client).to receive(:follow) do |&block|
      block.call("type" => "snapshot", "snapshot" => { "messages" => [], "current_turn" => nil, "queued" => [], "event_seq" => 1 })
      double("stream", close: nil)
    end
    allow(client).to receive_messages(post_turn: ack, post_command: ack)
  end

  def run_loop(inputs, **opts)
    reads = []
    described_class.new(client: client, screen: screen, client_id: "tui:1", **opts)
                   .run(input: ->(_prompt, prefill) { reads << prefill; inputs.shift })
    reads
  end

  it "keeps what was typed in the prompt history file, and loads it on the next run" do
    run_loop(["hello", "!ls", "/model", "!rollback", "/stats"].tap { allow(client).to receive(:get_json) })

    expect(JSON.parse(File.read(ENV["SAMAGOTCHI_HISTORY_FILE"]))).to eq(["hello", "!ls"])
    Reline::HISTORY.clear
    run_loop([])
    expect(Reline::HISTORY.to_a).to eq(["hello", "!ls"])
  end

  it "sends #name as typed" do
    run_loop(["PR #1: check #notes and #project/todo"])

    expect(client).to have_received(:post_turn)
      .with(prompt: "PR #1: check #notes and #project/todo", client_id: "tui:1")
  end

  it "offers the attached commands on Tab, /quit, /queue and /unqueue too" do
    attached = described_class.new(client: client, screen: screen, client_id: "tui:1")

    expect(attached.send(:assist_path_completion_candidates, "/q")).to eq(%w[/queue /quit])
    expect(attached.send(:assist_path_completion_candidates, "/u")).to eq(["/unqueue"])
    expect(attached.send(:assist_path_completion_candidates, "/mo")).to eq(%w[/model /models /more])
  end

  describe "@path on Tab" do
    let(:attached) { described_class.new(client: client, screen: screen, client_id: "tui:1") }

    around do |example|
      Dir.mktmpdir("at-path") do |dir|
        project = File.join(dir, "project")
        FileUtils.mkdir_p(File.join(project, "lib/samagotchi"))
        %w[lib/.hidden lib/setup.rb lib/version.rb lib/samagotchi/engine.rb README.md ../outside.rb].each do |path|
          File.write(File.join(project, path), "")
        end
        Dir.chdir(project) { example.run }
      end
    end

    def offered(word) = attached.send(:assist_path_completion_candidates, word)

    it "lists a folder after its slash, hidden files only after a typed dot" do
      expect(offered("@lib/")).to eq(["@lib/samagotchi/", "@lib/setup.rb", "@lib/version.rb"])
      expect(offered("@lib/samagotchi/")).to eq(["@lib/samagotchi/engine.rb"])
      expect(offered("@lib/.")).to eq(["@lib/.hidden"])
    end

    it "narrows by what follows the last slash" do
      expect(offered("@li")).to eq(["@lib/"])
      expect(offered("@lib/s")).to eq(["@lib/samagotchi/", "@lib/setup.rb"])
    end

    it "lists at most the candidate limit" do
      stub_const("Samagotchi::TerminalUI::InputSupport::AT_PATH_COMPLETION_MAX_CANDIDATES", 2)

      expect(offered("@lib/")).to eq(["@lib/samagotchi/", "@lib/setup.rb"])
    end

    it "offers nothing outside the working directory" do
      expect(offered("@../")).to eq([])
      expect(offered("@lib/../../")).to eq([])
      expect(offered("@/")).to eq([])
    end
  end

  it "offers no @path when the folder can't be listed, and logs it" do
    attached = described_class.new(client: client, screen: screen, client_id: "tui:1")
    allow(Samagotchi::Log).to receive(:warn)
    allow(Dir).to receive(:children).and_raise(Errno::EACCES, "lib")

    expect(attached.send(:assist_path_completion_candidates, "@li")).to eq([])
    expect(Samagotchi::Log).to have_received(:warn).with(:attached, "path_completion_failed", hash_including(error: "Errno::EACCES"))
  end

  it "types the default input into a new session's first read, unless told not to" do
    ENV["SAMAGOTCHI_DEFAULT_INPUT"] = "Please "

    expect(run_loop([nil], default_input: true)).to eq(["Please "])
    expect(run_loop([nil], default_input: false)).to eq([nil])
  end
end

RSpec.describe Samagotchi::TerminalUI::AttachedLoop, "Ctrl-C and exit at an idle prompt (D4)" do
  let(:screen) { RecordingSurface.new(columns: 80) }
  let(:client) { instance_double(Samagotchi::BridgeClient, session_id: "s-1234") }
  let(:now) { [0.0] }
  let(:attached) { described_class.new(client: client, screen: screen, client_id: "tui:1", clock: -> { now.first }) }

  before do
    allow(client).to receive(:follow) do |&block|
      block.call("type" => "snapshot", "snapshot" => { "messages" => [], "current_turn" => nil, "queued" => [], "event_seq" => 1 })
      double("stream", close: nil)
    end
    allow(client).to receive(:cancel)
  end

  after { Samagotchi::TerminalUI::RelineSeam.interrupt_handler = nil }

  # Each entry is a read: a line, nil (Ctrl-D), or [:ctrl_c, typed, at] for a
  # Ctrl-C with +typed+ in the line at time +at+ (Reline's seam sees the text
  # before the read ends).
  def run_reads(*reads)
    attached.run(input: lambda do |_prompt, _prefill|
      entry = reads.shift
      return entry unless entry.is_a?(Array)

      _, typed, at = entry
      now[0] = at
      allow(Reline).to receive(:line_buffer).and_return(typed)
      Samagotchi::TerminalUI::RelineSeam.interrupt_handler&.call
      raise Interrupt
    end)
  end

  it "says how to detach on a first Ctrl-C at an empty prompt, and detaches on a second within 2 s" do
    expect(run_reads([:ctrl_c, "", 10.0], [:ctrl_c, "", 11.5])).to eq(:detached)

    expect(screen.lines).to include("Ctrl-D to detach, /exit stops the worker")
    expect(screen.lines.last).to start_with("Detached; the session keeps running.")
    expect(client).not_to have_received(:cancel)
  end

  it "only says it again when the second press comes later" do
    expect(run_reads([:ctrl_c, "", 10.0], [:ctrl_c, "", 13.0], nil)).to eq(:detached)

    expect(screen.lines.count("Ctrl-D to detach, /exit stops the worker")).to eq(2)
  end

  it "takes a Ctrl-C that cleared typed text as just that" do
    expect(run_reads([:ctrl_c, "half typed", 10.0], [:ctrl_c, "", 10.5], nil)).to eq(:detached)

    expect(screen.lines.count("Ctrl-D to detach, /exit stops the worker")).to eq(1)
  end

  it "cancels a running turn on Ctrl-C and leaves the typed text in the prompt (the read goes on)" do
    allow(client).to receive(:follow) do |&block|
      block.call("type" => "snapshot", "snapshot" => { "messages" => [], "current_turn" => { "prompt" => "p", "parts" => [] },
                                                       "queued" => [], "event_seq" => 1 })
      double("stream", close: nil)
    end
    handled = nil

    attached.run(input: lambda do |_prompt, _prefill|
      # The read starts on its own thread as the loop takes the snapshot in.
      wait_for("the turn running") { attached.running? }
      allow(Reline).to receive(:line_buffer).and_return("half typed")
      handled = Samagotchi::TerminalUI::RelineSeam.interrupt_handler.call
      nil # then Ctrl-D, in the same read
    end)

    expect(handled).to be(true)
    expect(client).to have_received(:cancel).with(reason: "ctrl_c")
  end

  it "names the turn it shows when cancelling on Ctrl-C, so a late Stop can't hit the next turn" do
    allow(client).to receive(:follow) do |&block|
      block.call("type" => "snapshot", "snapshot" => { "messages" => [], "queued" => [], "event_seq" => 1,
                                                       "current_turn" => { "prompt" => "p", "parts" => [], "turn_id" => "t7" } })
      double("stream", close: nil)
    end

    attached.run(input: lambda do |_prompt, _prefill|
      wait_for("the turn running") { attached.running? }
      allow(Reline).to receive(:line_buffer).and_return("")
      Samagotchi::TerminalUI::RelineSeam.interrupt_handler.call
      nil
    end)

    expect(client).to have_received(:cancel).with(reason: "ctrl_c", turn_id: "t7")
  end

  it "says a new turn started when the Stop named an older one (turn_mismatch)" do
    allow(client).to receive(:cancel).and_return(
      Samagotchi::BridgeClient::Response.new(status: 409, body: '{"error":"turn_mismatch"}')
    )
    allow(client).to receive(:follow) do |&block|
      block.call("type" => "snapshot", "snapshot" => { "messages" => [], "queued" => [], "event_seq" => 1,
                                                       "current_turn" => { "prompt" => "p", "parts" => [], "turn_id" => "t7" } })
      double("stream", close: nil)
    end

    attached.run(input: lambda do |_prompt, _prefill|
      wait_for("the turn running") { attached.running? }
      allow(Reline).to receive(:line_buffer).and_return("")
      Samagotchi::TerminalUI::RelineSeam.interrupt_handler.call
      nil
    end)

    expect(screen.lines).to include("a new turn started; Ctrl-C again stops it")
  end

  # A shell command runs (no turn): each entry of +presses+ is what the line
  # held at a Ctrl-C, its answer +reply+.
  def press_under_command(*presses, reply: nil)
    allow(client).to receive(:stop_command).and_return(reply)
    allow(client).to receive(:follow) do |&block|
      block.call("type" => "snapshot", "snapshot" => { "messages" => [], "current_turn" => nil, "queued" => [], "event_seq" => 1,
                                                       "running_command" => { "command_id" => "c1", "client_id" => "tui:1", "line" => "! sleep 9" } })
      double("stream", close: nil)
    end
    handled = []
    ended = attached.run(input: lambda do |_prompt, _prefill|
      wait_for("the running command") { attached.instance_variable_get(:@shell_running) }
      presses.each do |typed|
        allow(Reline).to receive(:line_buffer).and_return(typed)
        handled << Samagotchi::TerminalUI::RelineSeam.interrupt_handler.call
      end
      nil # then Ctrl-D, in the same read
    end)
    [handled, ended]
  end

  def answered(status, **body) = Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body))

  it "stops the running shell command on Ctrl-C, by its id, and leaves the typed text (the read goes on)" do
    handled, = press_under_command("half typed", reply: answered(202, status: "stop_requested"))

    expect(handled).to eq([true])
    expect(client).to have_received(:stop_command).once.with("c1")
    expect(client).not_to have_received(:cancel)
  end

  it "never counts such a press as one that detaches: a second one, or one that comes as the command ends, says nothing" do
    handled, = press_under_command("", "", reply: answered(409, error: "not_running"))

    expect(handled).to eq([true, true])
    expect(screen.lines).not_to include("Ctrl-D to detach, /exit stops the worker")
    expect(screen.lines.grep(/could not|older/)).to eq([])
  end

  it "stops the command it was pressed for, never a turn that began meanwhile" do
    allow(client).to receive(:stop_command).and_return(answered(409, error: "not_running"))
    attached.handle_event("type" => "turn_started", "prompt" => "p", "turn_id" => "t8")
    attached.send(:interrupt, { text: "", at: 1.0, command_id: "c1" })

    expect(client).to have_received(:stop_command).with("c1")
    expect(client).not_to have_received(:cancel)
  end

  it "says why a command couldn't be stopped: an older worker, or none that answers" do
    press_under_command("", reply: answered(404, error: "not_found"))
    expect(screen.lines).to include(a_string_including("runs an older chi and can't stop commands"))
    attached.send(:interrupt, { text: "", at: 1.0, command_id: "c1" })
    allow(client).to receive(:stop_command).and_raise(Errno::ECONNREFUSED)
    attached.send(:interrupt, { text: "", at: 1.0, command_id: "c1" })
    expect(screen.lines.last).to start_with("could not stop the command (")
  end

  it "sets the running turn id when a turn starts and clears it when the turn ends" do
    attached.send(:start_turn, { turn_id: "t9" })
    expect(attached.instance_variable_get(:@running_turn_id)).to eq("t9")
    attached.send(:end_turn)
    expect(attached.instance_variable_get(:@running_turn_id)).to be_nil
  end

  it "asks the worker to exit on a bare exit, any case" do
    allow(client).to receive(:request_exit).and_return(Samagotchi::BridgeClient::Response.new(status: 200, body: '{"status":"exiting"}'))

    expect(run_reads("exit")).to eq(:detached)
    inputs = ["EXIT"]
    expect(described_class.new(client: client, screen: screen, client_id: "tui:1").run(input: ->(_p, _f) { inputs.shift }))
      .to eq(:detached)
    expect(client).to have_received(:request_exit).twice.with(client_id: "tui:1")
  end
end

RSpec.describe Samagotchi::TerminalUI::AttachedLoop, "a read that fails" do
  let(:screen) { RecordingSurface.new(columns: 80) }
  let(:client) { instance_double(Samagotchi::BridgeClient, session_id: "s-1234") }
  let(:ack) { Samagotchi::BridgeClient::Response.new(status: 202, body: '{"enqueued_id":"e1"}') }
  let(:now) { [0.0] }

  before do
    allow(client).to receive(:follow) do |&block|
      block.call("type" => "snapshot", "snapshot" => { "messages" => [], "current_turn" => nil, "queued" => [], "event_seq" => 1 })
      double("stream", close: nil)
    end
    allow(client).to receive(:post_turn).and_return(ack)
    allow(Samagotchi::Log).to receive(:exception)
    allow(Reline::IOGate).to receive(:deprep)
  end

  # Each entry is a read: a line, nil (Ctrl-D), or [error, at] for a read
  # that raises at time +at+.
  def run_reads(*reads, **opts)
    @attached = described_class.new(client: client, screen: screen, client_id: "tui:1", clock: -> { now.first }, **opts)
    @attached.run(input: lambda do |_prompt, _prefill|
      entry = reads.shift
      next entry unless entry.is_a?(Array)

      error, now[0] = entry
      raise error
    end)
  end

  def reader = @attached.instance_variable_get(:@reader)

  it "says so on one line, logs it, and takes the next line" do
    error = TypeError.new("no implicit conversion\nof nil")

    expect(run_reads([error, 10.0], "hello", nil)).to eq(:detached)

    expect(screen.lines.grep(/input line failed/))
      .to eq(["(the input line failed: TypeError: no implicit conversion; what you typed in it is lost)"])
    expect(client).to have_received(:post_turn).once.with(prompt: "hello", client_id: "tui:1")
    expect(Samagotchi::Log).to have_received(:exception).once.with(:attached, "input_read_failed", error)
  end

  it "detaches when the next read fails at once, saying how to come back" do
    expect(run_reads([TypeError.new("one"), 10.0], [TypeError.new("two"), 11.0], "never read")).to eq(:failed)

    expect(screen.lines.last(2)).to eq(
      ["(the input line failed: TypeError: one; what you typed in it is lost)",
       "Detached: the prompt can't be shown (the input line failed again: TypeError: two). " \
       "The session keeps running. Re-attach with: chi --attach s-1234"]
    )
    expect(reader).not_to be_alive
    # Bracketed paste isn't left on in the shell.
    expect(Reline::IOGate).to have_received(:deprep)
    expect(client).not_to have_received(:post_turn)
  end

  it "doesn't offer a scratch session, which goes with its terminal" do
    expect(run_reads([TypeError.new("one"), 10.0], [TypeError.new("two"), 10.0], scratch: true)).to eq(:failed)

    expect(screen.lines.last).to eq("Detached: the prompt can't be shown (the input line failed again: TypeError: two).")
  end
end
