# frozen_string_literal: true

require "spec_helper"
require "support/worker_loop_rounds"
require "tmpdir"
require "json"
require "yaml"
require "digest"
require "support/test_backend"

require "samagotchi/engine"
require "samagotchi/bridge"
require "samagotchi/worker"
require "samagotchi/memory_bundle/installer"

# Plan D1: the agent's approved plugin switch runs at its turn's end, in the
# worker, as `/reload NAME --to HASH --yes` from client switch:<bundle>; its
# result waits in memory and starts a wake turn (session.task_wakes: wake),
# or joins the next prompt as a plain note. A canceled or failed turn loads
# nothing.
RSpec.describe Samagotchi::Worker, "plugin switches" do
  include WorkerLoopRounds

  around do |example|
    WebMock.allow_net_connect! if defined?(WebMock)
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") do
      with_config_home(File.join(tmpdir, "config")) { example.run }
    end
  ensure
    WebMock.disable_net_connect! if defined?(WebMock)
  end

  let(:tmpdir) { Dir.mktmpdir("worker-plugin-switches-spec") }
  let(:state_dir) { File.join(tmpdir, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let!(:session) do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir).tap do |s|
      s.messages = [{ role: "system", content: "sys" }, { role: "user", content: "a" }, { role: "model", content: "b" }]
      s.save(state_dir: state_dir)
    end
  end
  let(:session_dir) { Samagotchi::Session.session_dir(session.id, state_dir: state_dir) }
  # Whether probe is installed before the Engine loads its plugins.
  let(:preinstall) { false }
  let(:out_at_start) { false }
  let!(:engine) do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    if preinstall
      src = write_folder(File.join(tmpdir, "src-start"), "probe", version("start"))
      Samagotchi::MemoryBundle::Installer.new(source: src, name: "probe", scope: "system", strict: true).run
    end
    if out_at_start
      src = write_folder(File.join(tmpdir, "src-out"), "probe", version("installed"))
      Samagotchi::MemoryBundle::Installer.new(source: src, name: "probe", scope: "system", strict: true).run
      session.bundles_out = ["probe"]
      session.save(state_dir: state_dir)
    end
    Samagotchi::Engine.new(client: test_client, bundles: Samagotchi::SessionBundles.of(session))
  end
  let(:turns) { Queue.new }
  let(:turns_done) { Queue.new }
  let(:events) { [] }
  let(:approvals) { [] }
  let(:result) { instance_double(Samagotchi::LLM::ModelResult, output: "", canceled?: false, resumable?: false) }
  let(:canceled) { instance_double(Samagotchi::LLM::ModelResult, output: "", canceled?: true, resumable?: false, conversation: nil) }
  let(:results) { [] }
  let(:config) { { "session.max_wakes" => 10, "session.task_wakes" => "wake" } }
  let(:scripts) { {} }

  before do
    stub_const("Samagotchi::Worker::WAKE_START_GRACE", 0)
    FileUtils.mkdir_p(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR))
    allow(Samagotchi::Config).to receive(:get).and_call_original
    config.each_key { |key| allow(Samagotchi::Config).to receive(:get).with(key) { config[key] } }
    allow(Samagotchi::Engine).to receive(:new).and_return(engine)
    allow(engine).to receive(:start_idle)
    allow(engine).to receive(:stop_idle)
    allow(engine).to receive(:run_turn) do |turn_session, prompt, **kwargs|
      turns << [prompt, kwargs, turn_session.messages.last]
      scripts.fetch(prompt, []).each { |step| step.call(turn_session) }
      failing = @fail_next
      @fail_next = false
      turns_done << prompt
      raise Samagotchi::LLM::ServerError.new("main: HTTP 500: boom", host: "main", status: 500) if failing

      results.shift || result
    end
    engine.subscribe(observer: ->(event) { events << event })
  end

  after do
    @thread&.kill
    join!(@thread, "the worker thread") if @thread
    FileUtils.rm_rf(tmpdir)
  end

  def version(word)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/probe-#{word}", "probe") { |_args, _ctx| "probe #{word}" }
        end
      end
    RUBY
  end

  def write_folder(dir, name, source)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump({ "name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin }))
    dir
  end

  def code_hash(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")

  # The seat as the Engine builds it, its card answered by the spec.
  def seat(answer: :allow)
    approve = lambda do |verdict, _turn|
      approvals << verdict
      verdict.settle!(answer, decided_by: "user")
    end
    Samagotchi::Plugin::AgentSwitch.new(
      runtime: engine.plugin_runtime, reader: -> { engine.send(:plugin_reloader) }, approve: approve,
      words: ->(outcome, line) { Samagotchi::ReloadCommand.new(engine: engine).words(outcome, line) },
      failures: engine.plugin_failures, guard_failures: engine.instance_variable_get(:@guardrail_failures),
      session: -> { session }, interface: -> { :worker }
    )
  end

  # A turn step: the agent asks for +dir+'s version, the user taps Allow.
  def ask_from(dir) = ->(_) { expect(seat.call(bundle: "probe", from: dir)).to start_with("approved: probe@") }
  def ask_installed = ->(_) { expect(seat.call(bundle: "probe")).to start_with("approved: probe@") }

  def start_worker
    worker = described_class.new(session_id: session.id, state_dir: state_dir, session_dir: session_dir,
                                 idle_exit_minutes: 0, poll_interval: 0.05)
    @worker = worker
    count_loop_rounds(worker)
    @thread = Thread.new { worker.run }
    @thread.report_on_exception = false
    wait_for("the worker's sidecar") { File.exist?(File.join(session_dir, Samagotchi::WorkerSidecar::FILE)) }
    worker
  end

  def restart_worker
    expect(@worker.send(:exit_request, "web:test", restart: true, ask: false)).to be_nil
    join!(@thread, "the worker thread")
    @thread = nil
    restarted_session = Samagotchi::Session.load(session.id, state_dir: state_dir)
    allow(Samagotchi::Engine).to receive(:new).and_call_original
    restarted = Samagotchi::Engine.new(client: test_client, bundles: Samagotchi::SessionBundles.of(restarted_session))
    allow(restarted).to receive(:start_idle)
    allow(restarted).to receive(:stop_idle)
    allow(Samagotchi::Engine).to receive(:new).and_return(restarted)
    start_worker
    restarted
  end

  def run_prompt(prompt)
    Samagotchi::SessionManager.write_turn_input(session.id, prompt: prompt, client_id: "web:tab1", state_dir: state_dir)
    expect(pop!(turns, "#{prompt}'s turn to start", timeout: 15).first).to eq(prompt)
    expect(pop!(turns_done, "#{prompt}'s turn to finish", timeout: 15)).to eq(prompt)
  end

  def switch_ran = events.select { |e| e[:type] == :command_ran && e[:client_id].to_s.start_with?("switch:") }

  # The last note in the conversation the worker saved.
  def last_note
    Samagotchi::Session.load(session.id, state_dir: state_dir).messages.reverse.find { |m| m[:kind] == "note" }
  end

  it "loads the approved bytes at the turn's end (the folder edited after the tap), then wakes the agent with the result" do
    work = File.join(tmpdir, "work")
    shown = version("one")
    write_folder(work, "probe", shown)
    others = (1..25).map { |i| write_folder(File.join(tmpdir, "other-#{i}"), "probe", version("x#{i}")) }
    waits = []
    ask_whether_waiting = ->(_) { waits << engine.next_turn_waiting.call }
    scripts["try it"] = [ask_whether_waiting, ask_from(work), ask_whether_waiting,
                         ->(_) { write_folder(work, "probe", version("two")) },
                         ->(_) { others.each { |dir| engine.send(:plugin_reloader).read_version("probe", from: dir) } }]
    start_worker
    run_prompt("try it")
    expect(waits.map { |waiting| !!waiting }).to eq([false, true]) # the turn-end warm-up holds off for the switch

    prompt, kwargs, last = pop!(turns, "the switch's wake turn", timeout: 15)
    expect(prompt).to be_nil
    expect(kwargs[:origin]).to have_attributes(client_id: "switch:probe")
    expect(last).to include(role: "system", kind: "note", turn_start: true, turn_id: kwargs[:id])
    expect(last[:content]).to include("probe@#{code_hash(shown)[0, 8]}", Samagotchi::WorkerSwitchWakes::APPROVED,
                                      Samagotchi::WorkerSwitchWakes::WAKE_TEXT, "with the user's rights and config")
    expect(last[:content]).not_to include("your rights")
    expect(engine.plugin_runtime.record("probe").code_hash).to eq(code_hash(shown))
    expect(engine.plugin_runtime.versions.held?("probe", code_hash(shown))).to be false
    ran = switch_ran.first
    expect(ran).to include(client_id: "switch:probe", status: "ok")
    expect(ran[:command] || ran[:line]).to include("/reload probe --to #{code_hash(shown)} --yes")
    # The agent's road is in the note only: the switch's row shows the person's answer alone.
    road = Samagotchi::Plugin::ReloadWords::AGENT_ROAD
    expect(last[:content]).to include("#{Samagotchi::WorkerSwitchWakes::APPROVED}\n#{Samagotchi::WorkerSwitchWakes::WAKE_TEXT}")
    expect(Samagotchi::WorkerSwitchWakes::APPROVED).to end_with(road)
    expect(ran[:output]).not_to include(road, "plugin_reload")
  end

  it "loads nothing after a canceled turn: the next prompt reads that it was stopped, and no wake runs" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [ask_from(work)]
    results << canceled
    start_worker
    run_prompt("try it")
    loop_rounds
    expect(turns).to be_empty
    expect(engine.plugin_runtime.record("probe")).to be_nil
    expect(engine.plugin_runtime.versions.held?("probe", code_hash(version("one")))).to be false
    expect(switch_ran).to be_empty

    run_prompt("next")
    _ = nil
    last = engine.session.messages.reverse.find { |m| m[:kind] == "note" }
    expect(last[:content]).to include("the turn was stopped: probe@#{code_hash(version("one"))[0, 8]} was not loaded; ask again")
    expect(last).not_to include(:turn_start)
  end

  it "loads nothing after a failed turn" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [ask_from(work), ->(_) { @fail_next = true }]
    start_worker
    run_prompt("try it")
    loop_rounds
    expect(turns).to be_empty
    expect(engine.plugin_runtime.record("probe")).to be_nil
    expect(engine.plugin_runtime.waiting?).to be false
  end

  # A person's line in the turn (what the user may type between asks).
  def person(line) = ->(_) { Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true) }

  def ask_out = ->(_) { expect(seat.call(bundle: "probe", out: true)).to eq("approved: probe goes out of this session when this turn ends") }

  it "takes an allowed out of a test bundle at the turn's end" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [person("probe --from #{work}"), ask_out]
    start_worker
    run_prompt("try it")

    _, kwargs, last = pop!(turns, "the switch's wake turn", timeout: 15)
    expect(kwargs[:origin]).to have_attributes(client_id: "switch:probe")
    expect(last[:content]).to include("probe is out", Samagotchi::WorkerSwitchWakes::APPROVED)
    expect(engine.plugin_runtime.record("probe")).to be_nil
    expect(switch_ran.first[:command] || switch_ran.first[:line]).to include("/reload probe --out --yes")
  end

  context "with probe installed when the worker started" do
    let(:preinstall) { true }

    it "takes an allowed out of the plugin uninstalled since at the turn's end" do
      expect(engine.plugin_runtime.record("probe")).not_to be_nil
      FileUtils.rm_rf(File.join(Samagotchi::InstalledBundles.dir, "probe"))
      scripts["try it"] = [ask_out]
      start_worker
      run_prompt("try it")

      _, kwargs, last = pop!(turns, "the switch's wake turn", timeout: 15)
      expect(kwargs[:origin]).to have_attributes(client_id: "switch:probe")
      expect(last[:content]).to include(Samagotchi::WorkerSwitchWakes::APPROVED)
      expect(engine.plugin_runtime.record("probe")).to be_nil
    end
  end

  context "with probe out of the session at the worker's start" do
    let(:out_at_start) { true }

    it "loads an allowed installed bundle at the turn's end and keeps it in a new worker" do
      scripts["try it"] = [ask_installed]
      start_worker
      run_prompt("try it")

      prompt, kwargs, last = pop!(turns, "the switch's wake turn", timeout: 15)
      expect(prompt).to be_nil
      expect(kwargs[:origin]).to have_attributes(client_id: "switch:probe")
      expect(last[:content]).to include("probe@", Samagotchi::WorkerSwitchWakes::APPROVED)
      turns_done.pop(timeout: 15)
      expect(approvals.size).to eq(1)
      expect(approvals.first.reason).to include("It stays in this session, after a restart too.")
      expect(engine.plugin_runtime.record("probe")).not_to be_nil
      expect(engine.plugin_runtime.left_out?("probe")).to be false
      expect(Array(Samagotchi::Session.load(session.id, state_dir: state_dir).bundles_out)).not_to include("probe")

      restarted = restart_worker
      expect(restarted.plugin_runtime.record("probe")).not_to be_nil
    end

    it "leaves the bundle out after a Deny" do
      scripts["try it"] = [->(_) { seat(answer: :deny).call(bundle: "probe") }]
      start_worker
      run_prompt("try it")
      loop_rounds

      expect(approvals.size).to eq(1)
      expect(engine.plugin_runtime.record("probe")).to be_nil
      expect(engine.plugin_runtime.left_out?("probe")).to be true
      expect(Samagotchi::Session.load(session.id, state_dir: state_dir).bundles_out).to include("probe")
      expect(switch_ran).to be_empty
    end

    it "leaves the bundle out after a canceled turn" do
      scripts["try it"] = [ask_installed]
      results << canceled
      start_worker
      run_prompt("try it")
      loop_rounds

      expect(approvals.size).to eq(1)
      expect(engine.plugin_runtime.record("probe")).to be_nil
      expect(engine.plugin_runtime.left_out?("probe")).to be true
      expect(Samagotchi::Session.load(session.id, state_dir: state_dir).bundles_out).to include("probe")
      expect(switch_ran).to be_empty
    end
  end

  it "says an allowed out was not taken after a canceled turn" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [person("probe --from #{work}"), ask_out]
    results << canceled
    start_worker
    run_prompt("try it")
    loop_rounds
    expect(engine.plugin_runtime.record("probe")).not_to be_nil

    run_prompt("next")
    expect(last_note[:content]).to include("the turn was stopped: probe was not taken out; ask again")
  end

  it "puts a build that fails at the turn's end in the result, and loads nothing" do
    work = write_folder(File.join(tmpdir, "work"), "probe", "class Plugin\n  def register(_chi) = raise(\"boom at build\")\nend\n")
    scripts["try it"] = [ask_from(work)]
    start_worker
    run_prompt("try it")

    _, kwargs, last = pop!(turns, "the switch's wake turn", timeout: 15)
    expect(kwargs[:origin]).to have_attributes(client_id: "switch:probe")
    expect(last[:content]).to include("boom at build", Samagotchi::WorkerSwitchWakes::APPROVED)
    expect(engine.plugin_runtime.record("probe")).to be_nil
  end

  it "gives the result to a prompt typed before the turn ended, as a plain note, and starts no wake" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    typed = lambda do |_|
      Samagotchi::SessionManager.write_turn_input(session.id, prompt: "typed", client_id: "web:tab1", state_dir: state_dir)
    end
    scripts["try it"] = [ask_from(work), typed]
    start_worker
    run_prompt("try it")

    prompt, = pop!(turns, "the typed prompt's turn", timeout: 15)
    expect(prompt).to eq("typed")
    expect(pop!(turns_done, "typed's turn to finish", timeout: 15)).to eq("typed")
    loop_rounds
    expect(turns).to be_empty
    expect(last_note[:content]).to include(Samagotchi::WorkerSwitchWakes::APPROVED)
    expect(last_note).not_to include(:turn_start)
  end

  it "keeps the result as a plain note when its wake turn fails, and wakes no more" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [ask_from(work)]
    scripts[nil] = [->(_) { @fail_next = true }]
    start_worker
    run_prompt("try it")
    expect(pop!(turns, "the switch's wake turn", timeout: 15).first).to be_nil
    expect(turns_done.pop(timeout: 15)).to be_nil
    loop_rounds
    expect(turns).to be_empty

    note = last_note
    expect(note[:content]).to include(Samagotchi::WorkerSwitchWakes::APPROVED)
    expect(note[:content]).not_to include(Samagotchi::WorkerSwitchWakes::WAKE_TEXT)
    expect(note).not_to include(:turn_start)
  end

  it "says what is known when the switch raises after its line ran" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [ask_from(work)]
    allow_any_instance_of(described_class).to receive(:announce_command).and_raise(RuntimeError, "announce boom")
    start_worker
    run_prompt("try it")

    _, _, last = pop!(turns, "the switch's wake turn", timeout: 15)
    expect(last[:content]).to include("probe: the switch raised after it ran (its answer: probe@",
                                      "(RuntimeError: announce boom); `chi self plugins` says what runs now")
    expect(last[:content]).not_to include("nothing changed")
    expect(engine.plugin_runtime.record("probe")).not_to be_nil
  end

  it "runs the switch of a turn stopped at its step limit, and the /continue turn reads its result" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [ask_from(work)]
    results << Samagotchi::LLM::ModelResult.new(
      text: "", conversation: session.messages + [{ role: "model", content: "calling it" }, { role: "tool_response", content: "ok" }],
      exhausted: true, pending_tool_calls: true, canceled: false, tool_activity: [{ tool: "plugin_reload", status: "ok", params: "" }]
    )
    start_worker
    run_prompt("try it")
    wait_for("the switch to load") { engine.plugin_runtime.record("probe") }
    loop_rounds
    expect(turns).to be_empty # the open offer holds the wake

    Samagotchi::SessionManager.write_turn_input(session.id, prompt: "/continue yes", client_id: "web:tab1", state_dir: state_dir)
    prompt, kwargs, last = pop!(turns, "the continue turn", timeout: 15)
    expect([prompt, kwargs[:continue]]).to eq([nil, true])
    expect(last).to include(role: "system", kind: "note")
    expect(last[:content]).to include(Samagotchi::WorkerSwitchWakes::APPROVED)
    expect(last).not_to include(:turn_start)
  end

  it "drops the waiting switch, its hash released, when the turn's end raises" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    scripts["try it"] = [ask_from(work)]
    worker = nil
    allow_any_instance_of(described_class).to receive(:ring_parent_after_turn) do |instance|
      worker = instance
      raise "ring boom"
    end
    start_worker
    run_prompt("try it")
    wait_for("the turn's end to raise") { worker }
    wait_for("the waiting switch to go") { !engine.plugin_runtime.waiting? }
    expect(engine.plugin_runtime.versions.held?("probe", code_hash(version("one")))).to be false
    expect(engine.plugin_runtime.record("probe")).to be_nil
  end

  it "drops a test bundle's switch when the name was installed meanwhile" do
    work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
    install = lambda do |_|
      src = write_folder(File.join(tmpdir, "src"), "probe", version("inst"))
      Samagotchi::MemoryBundle::Installer.new(source: src, name: "probe", scope: "system", strict: true).run
    end
    scripts["try it"] = [ask_from(work), install]
    start_worker
    run_prompt("try it")

    _, kwargs, last = pop!(turns, "the switch's wake turn", timeout: 15)
    expect(kwargs[:origin]).to have_attributes(client_id: "switch:probe")
    expect(last[:content]).to include("probe was installed meanwhile: the switch did not run; ask again")
    expect(engine.plugin_runtime.record("probe")).to be_nil
    expect(switch_ran).to be_empty
  end

  context "with session.task_wakes: off" do
    let(:config) { { "session.max_wakes" => 10, "session.task_wakes" => "off" } }

    it "runs the switch and leaves its result as a plain note for the next prompt" do
      work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
      scripts["try it"] = [ask_from(work)]
      start_worker
      run_prompt("try it")
      loop_rounds
      expect(turns).to be_empty
      expect(engine.plugin_runtime.record("probe")).not_to be_nil

      run_prompt("next")
      note = last_note
      expect(note[:content]).to include(Samagotchi::WorkerSwitchWakes::APPROVED)
      expect(note[:content]).not_to include(Samagotchi::WorkerSwitchWakes::WAKE_TEXT)
    end
  end

  context "with session.max_wakes: 1" do
    let(:config) { { "session.max_wakes" => 1, "session.task_wakes" => "wake" } }

    it "counts the switch's wake toward it: a second switch asked in that wake joins the next prompt" do
      work = write_folder(File.join(tmpdir, "work"), "probe", version("one"))
      again = write_folder(File.join(tmpdir, "again"), "probe", version("two"))
      scripts["try it"] = [ask_from(work)]
      scripts[nil] = [ask_from(again), ->(_) { scripts.delete(nil) }]
      start_worker
      run_prompt("try it")
      expect(pop!(turns, "the first switch's wake turn", timeout: 15)[1][:origin]).to have_attributes(client_id: "switch:probe")
      expect(turns_done.pop(timeout: 15)).to be_nil # the wake turn's (no prompt)
      wait_for("the second switch to load") { engine.plugin_runtime.record("probe")&.code_hash == code_hash(version("two")) }
      loop_rounds
      expect(turns).to be_empty

      run_prompt("next")
      note = last_note
      expect(note[:content]).to include("probe@#{code_hash(version("two"))[0, 8]}", Samagotchi::WorkerSwitchWakes::APPROVED)
      expect(note).not_to include(:turn_start)
    end
  end
end
