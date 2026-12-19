# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# Plugin::Reload#after_swap: what follows a swap that stood (the removed
# services stopped, the old init tasks replaced, the tools published with
# the new init tasks and the judgments fact, the audiences swapped), the
# same for a switch, a take out, and a raise after either.
RSpec.describe "Plugin reload after-swap steps" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-after-swap-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:gate) { Queue.new }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it", "XDG_STATE_HOME" => File.join(tmpdir, "state")) { example.run }
  end

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow(Samagotchi::Log).to receive(:info)
    allow(Samagotchi::Log).to receive(:warn)
  end

  after do
    gate << :go
    if @engine
      join_tasks
      @engine.shutdown
    end
    FileUtils.rm_rf(tmpdir)
  end

  # Every kind the after-steps act on: a service, an init task, an
  # audience, a judgment and a tool.
  def version(word, hold: nil)
    body = hold ? "sleep 0.01 until File.exist?(#{hold.inspect})" : "nil"
    <<~RUBY
      # #{word}
      class Plugin
        def register(chi)
          chi.tool("thing_#{word}", "ping", params: {}) { |_args, _ctx| "pong" }
          chi.service(:#{word}) { :up }
          chi.init(#{word.inspect}) { |_ctx| #{body} }
          chi.judgment("fit", questions: { "ok" => { type: "noul", instructions: "Is it fine?" } })
          chi.audience "participant", contract: 1, interest: ["generation_chunk"], outputs: ["generation_chunk"],
                                      projector: ->(_viewer) { Object.new }, fold: -> { Object.new }
        end
      end
    RUBY
  end

  def write_bundle(dir, name, code)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), code)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(code)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    dir
  end

  def install(name, code)
    dir = write_bundle(File.join(tmpdir, "src-#{name}"), name, code)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: true).run
    dir
  end

  def edit(dir, code) = File.write(File.join(dir, "plugin.rb"), code)

  def build_engine
    @engine = Samagotchi::Engine.new(client: client)
    @audience_calls = []
    @engine.audiences_changed = ->(bundle) { @audience_calls << bundle; 0 }
    @engine
  end

  def tasks = @engine.instance_variable_get(:@plugin_tasks).tasks
  def join_tasks = tasks.filter_map(&:thread).each { |thread| join!(thread, "plugin init task") }

  # The bundle's one init task, held running until the gate opens.
  def run_old_task
    task = tasks.first
    task.block = ->(_ctx) { gate.pop }
    @engine.start_init_tasks!
    wait_for("the old init task to run") { task.state == :running }
    task
  end

  def spy_after_steps
    allow(@engine).to receive(:stop_plugin_services).and_call_original
    allow(@engine).to receive(:publish_tools!).and_call_original
    allow(@engine).to receive(:warn_undeclared_judgments).and_call_original
  end

  def expect_after_steps(old_task, started:)
    expect(@engine).to have_received(:stop_plugin_services).with("thing", [have_attributes(name: "thing:v1")], :reload)
    expect(old_task.state).to eq(:replaced)
    expect(@engine).to have_received(:publish_tools!)
    expect(@engine).to have_received(:warn_undeclared_judgments)
    expect(@audience_calls).to eq(["thing"])
    expect(tasks.map(&:label)).to eq(started ? %w[v1 v2] : %w[v1])
    expect(tasks.last.state).not_to eq(:pending) if started
  end

  it "a switch stops the old services, replaces the old init tasks, publishes, starts the new tasks and swaps the audiences" do
    dir = install("thing", version("v1"))
    build_engine
    old_task = run_old_task
    spy_after_steps
    edit(dir, version("v2"))

    expect(@engine.reload_plugin("thing", ask: ->(_) {}).kind).to eq(:reloaded)
    expect_after_steps(old_task, started: true)
  end

  it "a raise after the swap stood (the record) still runs every after-step, then raises on" do
    dir = install("thing", version("v1"))
    build_engine
    old_task = run_old_task
    spy_after_steps
    edit(dir, version("v2"))
    allow(@engine.plugin_registries).to receive(:loaded).and_return(->(*) { raise "record broke" })

    expect { @engine.reload_plugin("thing", ask: ->(_) {}) }.to raise_error(RuntimeError, "record broke")
    expect_after_steps(old_task, started: true)
    expect(@engine.audience_declarations.names).to include("participant")
  end

  it "a raise after the swap raises its own error when an after-step raises too, and the others still run" do
    dir = install("thing", version("v1"))
    build_engine
    old_task = run_old_task
    spy_after_steps
    allow(@engine).to receive(:stop_plugin_services).and_raise("stop broke")
    edit(dir, version("v2"))
    allow(@engine.plugin_registries).to receive(:loaded).and_return(->(*) { raise "record broke" })

    expect { @engine.reload_plugin("thing", ask: ->(_) {}) }.to raise_error(RuntimeError, "record broke")
    expect(old_task.state).to eq(:replaced)
    expect(@engine).to have_received(:publish_tools!)
    expect(@audience_calls).to eq(["thing"])
  end

  it "a take out runs the same after-steps with nothing new" do
    build_engine
    released = File.join(tmpdir, "released")
    dir = write_bundle(File.join(tmpdir, "test-thing"), "thing", version("v1", hold: released))
    command = Samagotchi::ReloadCommand.new(engine: @engine)
    expect(command.run("thing --from #{dir}", confirm: true, user_ui: true)[1]).to eq(:ok)
    @audience_calls.clear
    old_task = tasks.first
    wait_for("the old init task to run") { old_task.state == :running }
    spy_after_steps

    expect(command.run("thing --out", confirm: true, user_ui: true)[1]).to eq(:ok)
    expect_after_steps(old_task, started: false)
  ensure
    FileUtils.touch(released) if released
  end

  it "a signal during the swap stops the build's eager services and drops its namespace before it raises on" do
    stopped = File.join(tmpdir, "stopped")
    dir = install("thing", version("v1"))
    build_engine
    edit(dir, version("v2").sub("chi.service(:v2) { :up }",
                                "chi.service(:eager, eager: true) { |svc| svc.on_stop { File.write(#{stopped.inspect}, 'x') } }"))
    allow(Samagotchi::Plugin::Swap).to receive(:call).and_raise(SignalException.new("TERM"))
    allow(Samagotchi::Plugin::Loader).to receive(:remove_namespace).and_call_original

    expect { @engine.reload_plugin("thing", ask: ->(_) {}) }.to raise_error(SignalException)
    expect(File.exist?(stopped)).to be(true)
    expect(Samagotchi::Plugin::Loader).to have_received(:remove_namespace).once
    expect(@engine.plugin_runtime.record("thing").names[:services]).to eq(["thing:v1"])
  end

  it "runs the later after-steps when an earlier one raises, and says what failed" do
    dir = install("thing", version("v1"))
    build_engine
    old_task = run_old_task
    spy_after_steps
    allow(@engine).to receive(:stop_plugin_services).and_raise("stop broke")
    edit(dir, version("v2"))

    outcome = @engine.reload_plugin("thing", ask: ->(_) {})
    expect(outcome).to have_attributes(kind: :reloaded, trouble: "RuntimeError: stop broke")
    line = Samagotchi::ReloadCommand::Line.parse("thing")
    words = Samagotchi::ReloadCommand.new(engine: @engine).words(outcome, line)
    expect(words).to include("But a step after the switch failed (RuntimeError: stop broke)")
    expect(old_task.state).to eq(:replaced)
    expect(@engine).to have_received(:publish_tools!)
    expect(@audience_calls).to eq(["thing"])
    expect(Samagotchi::Log).to have_received(:warn)
      .with(:plugins, "plugin_reload_after_swap_failed", hash_including(bundle: "thing", step: :services))
  end
end
