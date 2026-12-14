# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_inbox"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"
require "support/test_kernel"

# Plan K1b in a real Engine: a running prompt section that fails at a later
# build marks its version failed, as a hook's failure does: one line to the
# user, one note to the model when there is a way back, and --back skips it.
RSpec.describe "A prompt section that fails later (plan K1b)" do
  let(:tmpdir) { Dir.mktmpdir("plugin-section-failed-") }
  let(:state) { File.join(tmpdir, "state") }
  let(:client) { test_client(complete: nil) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  around do |example|
    $k1b_raises = {}
    example.run
  ensure
    $k1b_raises = nil
  end

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow_any_instance_of(Samagotchi::Engine).to receive(:cache_restart_tokens).and_return(41_000)
    allow_any_instance_of(Samagotchi::Engine).to receive(:cache_restart_cached).and_return(nil)
    allow_any_instance_of(Samagotchi::Engine).to receive(:cache_restart_price).and_return(nil)
  end

  after { FileUtils.rm_rf(tmpdir) }

  # Version +word+: its section teach gives "TEXT word" until
  # $k1b_raises[word] is set, then raises "boom word".
  def version(word)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.prompt_section("teach") { |_ctx| $k1b_raises[#{word.inspect}] ? raise("boom #{word}") : "TEXT #{word}" }
        end
      end
    RUBY
  end

  def folder(path, source)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(path, "manifest.yml"), YAML.dump("name" => "probe", "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    path
  end

  def install(word)
    src = folder(File.join(tmpdir, "src-probe"), version(word))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: "probe", scope: "system", strict: true).run
  end

  def short(word) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(version(word))}\n")[0, 8]

  def trial(word) = folder(File.join(tmpdir, "trial-#{word}"), version(word))

  # A worker's Engine on a saved session with a model reply (a note needs both).
  def worker_engine
    engine = Samagotchi::Engine.new(client: client)
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir)
    session.messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]
    session.save(state_dir: state)
    engine.instance_variable_set(:@session, session)
    engine.session_state_dir = state
    engine.interface = :worker
    engine
  end

  # The answer, with the apply line run when it asked first.
  def reload(engine, line)
    output, _status, _changed, ask = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true)
    return output unless ask

    Samagotchi::ReloadCommand.new(engine: engine).run(ask.line.delete_prefix("/reload "), confirm: true, user_ui: true).first
  end

  def build(engine)
    engine.prompt_changed!
    engine.system_prompt
  end

  def notes(engine)
    dir = Samagotchi::Session.session_dir(engine.session.id, state_dir: state)
    Samagotchi::SessionInbox.find_new_note_files(dir).map { |file| Samagotchi::SessionInbox.read_note(file) }
  end

  def failure_notes(engine) = notes(engine).map { |note| note[:text] }.grep(/\Aprompt section teach/)

  def routes(engine) = engine.instance_variable_get(:@hook_routes)

  def kept(engine, word) = engine.plugin_runtime.versions.matching("probe", short(word)).first

  def line(word, back)
    "prompt section teach (bundle probe) failed (RuntimeError: boom #{word}): the prompt keeps its last good text, " \
      "if it has one. probe@#{short(word)} is marked failed: `/reload probe --back` loads #{short(back)}"
  end

  it "marks a switched-to version, tells the line with the way back and notes it once; a reload forgets the line" do
    install("v0")
    engine = worker_engine
    reload(engine, "probe --from #{trial("A")}")
    expect(build(engine)).to include("From probe (teach):\nTEXT A")
    allow(routes(engine)).to receive(:guardrail_notify).and_call_original

    $k1b_raises["A"] = true
    expect(build(engine)).to include("From probe (teach):\nTEXT A")
    build(engine)

    expect(routes(engine)).to have_received(:guardrail_notify).once
    expect(routes(engine).hook_failures_message).to start_with(line("A", "v0"))
    expect(failure_notes(engine)).to eq(["#{routes(engine).hook_failures_message}. #{Samagotchi::Plugin::ReloadWords::HOOK_NOTE}"])
    expect(kept(engine, "A").failure.to_h).to eq(hook: "prompt section teach (bundle probe)", error: "RuntimeError: boom A")
    expect(reload(engine, "probe --list")).to include("#{short("A")} ") &
                                              include("failed (prompt section teach (bundle probe): RuntimeError: boom A)")

    row = engine.plugin_runtime.state.find { |item| item.bundle == "probe" }
    expect(row.failure).to eq(kind: "hook", hook: "prompt section teach (bundle probe)", error: "RuntimeError: boom A")

    reload(engine, "probe")
    expect(routes(engine).hook_failures_message).to be_nil
  end

  it "skips a version whose section failed while it ran: --back from a later version loads the good one before it" do
    install("v0")
    engine = worker_engine
    reload(engine, "probe --from #{trial("A")}")
    $k1b_raises["A"] = true
    build(engine)
    reload(engine, "probe --from #{trial("B")}")

    reload(engine, "probe --back")
    expect(engine.plugin_runtime.record("probe").code_hash).to start_with(short("v0"))
  end

  it "marks a kept version that ran, refused now for its section, so the next --back goes to the one before" do
    install("v0")
    engine = worker_engine
    reload(engine, "probe --from #{trial("A")}")
    build(engine)
    reload(engine, "probe --from #{trial("B")}")
    $k1b_raises["A"] = true

    first = reload(engine, "probe --back")
    expect(first).to eq("probe not reloaded: prompt section teach: RuntimeError: boom A; still running #{short("B")}")
    expect(kept(engine, "A").failure.to_h).to eq(hook: "prompt section teach", error: "RuntimeError: boom A")
    expect(kept(engine, "A").refused).to be_nil

    reload(engine, "probe --back")
    expect(engine.plugin_runtime.record("probe").code_hash).to start_with(short("v0"))
  end

  it "leaves a version that never ran as refused, unmarked" do
    install("v0")
    engine = worker_engine
    $k1b_raises["A"] = true
    expect(reload(engine, "probe --from #{trial("A")}")).to start_with("probe not reloaded: prompt section teach: RuntimeError: boom A")
    expect(kept(engine, "A").failure).to be_nil
    expect(kept(engine, "A").refused).to include("prompt section teach")
  end

  it "marks a start version and tells its line, with no note when there is no way back" do
    $k1b_raises["v0"] = false
    install("v0")
    engine = worker_engine
    build(engine)
    $k1b_raises["v0"] = true
    build(engine)

    expect(routes(engine).hook_failures_message)
      .to eq("prompt section teach (bundle probe) failed (RuntimeError: boom v0): the prompt keeps its last good text, if it has one")
    expect(kept(engine, "v0").failure).not_to be_nil
    expect(notes(engine)).to be_empty
  end

  it "writes the note during a turn's prompt build without changing that turn's request: it lands for the next" do
    install("v0")
    engine = worker_engine
    reload(engine, "probe --from #{trial("A")}")
    build(engine)
    FileUtils.rm_f(Dir[File.join(Samagotchi::Session.session_dir(engine.session.id, state_dir: state), "**", "*.json")]
      .select { |file| file.include?("notes") })
    prompts = []
    allow(client).to receive(:complete) { |prompt, **| (prompts << prompt.to_s) && "done" }
    events = []
    $k1b_raises["A"] = true
    engine.prompt_changed!

    engine.run_turn(engine.session, "go", on_event: ->(event) { events << event })

    expect(prompts).not_to be_empty
    expect(prompts).to all(include("From probe (teach):\nTEXT A"))
    expect(prompts.join).not_to include("is marked failed")
    expect(failure_notes(engine).size).to eq(1)
    expect(events.select { |event| event[:type] == :guardrail_warning }.map { |event| event[:message] })
      .to eq([routes(engine).hook_failures_message])
  end

  it "tells a failure at a build outside a turn (record: false, as the warm-up builds) as a line and a note" do
    install("v0")
    engine = worker_engine
    reload(engine, "probe --from #{trial("A")}")
    build(engine)
    allow(routes(engine)).to receive(:guardrail_notify).and_call_original
    $k1b_raises["A"] = true
    engine.prompt_changed!

    expect(engine.system_prompt(nil, record: false)).to include("From probe (teach):\nTEXT A")
    expect(routes(engine)).to have_received(:guardrail_notify).with(start_with(line("A", "v0")), label: "plugins")
    expect(failure_notes(engine).size).to eq(1)
  end
end
