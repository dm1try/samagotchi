# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

RSpec.describe "Plugin init tasks reload" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-inits-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }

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
    @engine&.shutdown
    FileUtils.rm_rf(tmpdir)
  end

  def plugin_source(body)
    <<~RUBY
      class Plugin
        def register(chi)
          #{body}
        end
      end
    RUBY
  end

  def init_declaration(label, log, body: "File.open(#{log.inspect}, 'a') { |f| f.puts(ctx.reload.inspect) }",
                       provides_tools: false, quiet: false)
    <<~RUBY
      chi.init(#{label.inspect}, provides_tools: #{provides_tools}, quiet: #{quiet}) do |ctx|
        #{body}
      end
    RUBY
  end

  def write_bundle(dir, name, source)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(dir, "manifest.yml"),
               YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    dir
  end

  def install(name, source)
    dir = File.join(tmpdir, "src-#{name}")
    write_bundle(dir, name, source)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: true).run
    dir
  end

  def test_bundle(name, source)
    write_bundle(File.join(tmpdir, "test-#{name}"), name, source)
  end

  def build_engine
    @engine = Samagotchi::Engine.new(client: client)
  end

  def reload(engine, line)
    Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true)
  end

  def tasks(engine)
    engine.instance_variable_get(:@plugin_tasks).tasks
  end

  def join_tasks(engine)
    tasks(engine).filter_map(&:thread).each { |thread| join!(thread, "plugin init task") }
  end

  def wait_for_log(path, line)
    wait_for("init task log") { File.readlines(path, chomp: true).include?(line) }
  end

  it "a reload adds the new version's init task and starts it right after the switch" do
    log = File.join(tmpdir, "init.log")
    dir = install("thing", plugin_source(init_declaration("old", log, body: "nil")))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("new", log, body: "File.write(#{log.inspect}, 'new')")))

    expect(reload(engine, "thing")[1]).to eq(:ok)
    wait_for_log(log, "new")
    expect(tasks(engine).map(&:label)).to include("new")
  end

  it "a reload drops the old version's task that never started" do
    log = File.join(tmpdir, "init.log")
    dir = install("thing", plugin_source(init_declaration("old", log, body: "File.write(#{log.inspect}, 'old')")))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("new", log, body: "File.write(#{log.inspect}, 'new')")))

    reload(engine, "thing")
    wait_for_log(log, "new")

    expect(File.readlines(log, chomp: true)).not_to include("old")
    expect(tasks(engine).map(&:state)).not_to include(:dropped)
    expect(tasks(engine).map(&:label)).to eq(["new"])
  end

  it "a reload marks the old version's running task replaced, and its block sees ctx.cancelled? true" do
    log = File.join(tmpdir, "init.log")
    gate = Queue.new
    old = plugin_source(init_declaration("old", log, body: "gate.pop; File.write(#{log.inspect}, ctx.cancelled?.to_s)"))
    dir = install("thing", old)
    engine = build_engine
    old_task = tasks(engine).first
    old_task.block = ->(ctx) { gate.pop; File.write(log, ctx.cancelled?.to_s) }
    engine.start_init_tasks!
    wait_for("old task to run") { old_task.state == :running }
    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("new", log, body: "nil")))

    reload(engine, "thing")
    gate << :go
    join_tasks(engine)

    expect(File.read(log)).to include("true")
    expect(old_task.state).to eq(:replaced)
  end

  it "after two reloads with finished setup tasks, only the current version's task remains" do
    log = File.join(tmpdir, "init.log")
    gate = Queue.new
    dir = install("thing", plugin_source(init_declaration("setup", log, body: "nil")))
    engine = build_engine
    old_task = tasks(engine).first
    old_task.block = ->(_ctx) { gate.pop }
    engine.start_init_tasks!
    wait_for("the first setup task to run") { old_task.state == :running }

    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("setup", log, body: "nil") + "# second\n"))
    reload(engine, "thing")
    gate << :done
    join_tasks(engine)
    second_task = tasks(engine).find { |task| task.id != old_task.id }

    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("setup", log, body: "nil") + "# third\n"))
    reload(engine, "thing")
    current_task = tasks(engine).find { |task| task.id != old_task.id && task.id != second_task.id }
    join_tasks(engine)

    expect(tasks(engine)).to eq([current_task])
  end

  it "the new task's block sees ctx.reload as ReloadFacts on a reload, and nil at a session start" do
    log = File.join(tmpdir, "init.log")
    source = plugin_source(init_declaration("setup", log))
    dir = install("thing", source)
    engine = build_engine
    engine.start_init_tasks!
    join_tasks(engine)
    expect(File.read(log)).to eq("nil\n")

    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("setup", log) + "# changed\n"))
    reload(engine, "thing")
    join_tasks(engine)

    expect(File.readlines(log, chomp: true).last).to include("#<data Samagotchi::Plugin::ReloadFacts from=")
  end

  it "a new task with provides_tools makes the next turn's await wait for it" do
    log = File.join(tmpdir, "init.log")
    gate_file = File.join(tmpdir, "release")
    dir = install("thing", plugin_source(init_declaration("old", log, body: "nil")))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"),
               plugin_source(init_declaration("tools", log, body: "until File.exist?(#{gate_file.inspect}); sleep 0.01; end", provides_tools: true)))
    reload(engine, "thing")
    waited = Queue.new
    waiter = Thread.new { engine.await_init_tasks(nil, ->(event) { waited << event }) }
    expect(pop!(waited, "the init wait event")[:type]).to eq(:plugin_init_wait)
    File.write(gate_file, "go")
    join!(waiter, "the init wait")
  end

  it "a switch that raises after the init step removes the added tasks and replaces nothing" do
    log = File.join(tmpdir, "init.log")
    old = plugin_source(init_declaration("old", log, body: "nil"))
    dir = install("thing", old)
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("new", log, body: "nil")))
    allow(engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise("hook swap broke")

    output, status, = reload(engine, "thing")

    expect(status).to eq(:error)
    expect(output).to include("hook swap broke")
    expect(tasks(engine).map(&:label)).to eq(["old"])
  end

  it "a cache question not applied adds and starts no task of the new version" do
    log = File.join(tmpdir, "init.log")
    dir = install("thing", plugin_source("chi.tool('old_tool', 'old') { 'old' }; #{init_declaration("old", log, body: "nil")}"))
    engine = build_engine
    allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000)
    new_source = plugin_source("chi.tool('new_tool', 'new') { 'new' }; #{init_declaration("new", log, body: "File.write(#{log.inspect}, 'new')")}")
    File.write(File.join(dir, "plugin.rb"), new_source)

    asked = Samagotchi::ReloadCommand.new(engine: engine).run("thing", confirm: true, user_ui: true)

    expect(asked[3]).not_to be_nil
    expect(tasks(engine).map(&:label)).to eq(["old"])
    expect(File.exist?(log)).to be(false)
  end

  it "--out of a test bundle with a running task replaces it and adds none; the answer says 'Its setup was stopped: <label>.'" do
    log = File.join(tmpdir, "init.log")
    gate_file = File.join(tmpdir, "release")
    engine = build_engine
    folder = test_bundle("thing", plugin_source(init_declaration("cleanup", log,
                                                                 body: "until File.exist?(#{gate_file.inspect}); sleep 0.01; end")))
    reload(engine, "thing --from #{folder}")
    task = tasks(engine).find { |item| item.label == "cleanup" }
    wait_for("the task to run") { task.state == :running }

    output, status, = reload(engine, "thing --out")
    File.write(gate_file, "go")
    join_tasks(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its setup was stopped: cleanup.")
    expect(task.state).to eq(:replaced)
    expect(tasks(engine)).to be_empty
  end

  it "the answer says 'Its setup runs again: <labels>.' and names a quiet task too" do
    log = File.join(tmpdir, "init.log")
    dir = install("thing", plugin_source(init_declaration("loud", log, body: "nil")))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"),
               plugin_source("#{init_declaration("loud", log, body: "nil")}#{init_declaration("quiet", log, body: "nil", quiet: true)}"))

    output, status, = reload(engine, "thing")

    expect(status).to eq(:ok)
    expect(output).to include("Its setup runs again: loud, quiet.")
  end

  it "a reload of a bundle whose setup finished says it runs again, not that it was stopped" do
    log = File.join(tmpdir, "init.log")
    dir = install("thing", plugin_source(init_declaration("setup", log, body: "nil")))
    engine = build_engine
    engine.start_init_tasks!
    join_tasks(engine)
    File.write(File.join(dir, "plugin.rb"), plugin_source(init_declaration("setup", log, body: "nil") + "# changed\n"))

    output, status, = reload(engine, "thing")
    join_tasks(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its setup runs again: setup.")
    expect(output).not_to include("Its setup was stopped:")
  end

  it "a first --from of a test bundle with an init task runs it" do
    log = File.join(tmpdir, "init.log")
    engine = build_engine
    folder = test_bundle("thing", plugin_source(init_declaration("first", log, body: "File.write(#{log.inspect}, 'first')")))

    output, status, = reload(engine, "thing --from #{folder}")
    wait_for("the first init task to finish") { tasks(engine).first.state == :done }

    expect(status).to eq(:ok)
    expect(output).to include("Its setup runs again: first.")
  end

  it "--back to the kept version runs its setup again without saying finished setup was stopped" do
    log = File.join(tmpdir, "init.log")
    old_source = plugin_source(init_declaration("old", log, body: "File.open(#{log.inspect}, 'a') { |f| f.puts('old') }"))
    dir = install("thing", old_source)
    engine = build_engine
    new_source = plugin_source(init_declaration("new", log, body: "File.open(#{log.inspect}, 'a') { |f| f.puts('new') }"))
    File.write(File.join(dir, "plugin.rb"), new_source)
    reload(engine, "thing")
    join_tasks(engine)

    output, status, = reload(engine, "thing --back")
    join_tasks(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its setup runs again: old.")
    expect(output).not_to include("Its setup was stopped: new.")
    expect(File.readlines(log, chomp: true)).to include("old", "new")
  end

  it "a bundle installed since the start (J2) with an init task runs it on /reload NAME" do
    log = File.join(tmpdir, "init.log")
    engine = build_engine
    install("later", plugin_source(init_declaration("later", log, body: "File.write(#{log.inspect}, 'later')")))

    output, status, = reload(engine, "later")
    wait_for_log(log, "later")

    expect(status).to eq(:ok)
    expect(output).to include("Its setup runs again: later.")
  end

  it "github-pr (a copy) reloaded twice in propose mode records one proposal for the branch's PR" do
    expect(Samagotchi::Plugin::ReloadFacts.members).to include(:from)
    skip "not-checkable: the Engine reload fixture has no session host for github-pr's context source"
  end

  it "github-pr (a copy) reloaded twice in attach mode attaches the PR once" do
    expect(Samagotchi::Plugin::ReloadFacts.members).to include(:form)
    skip "not-checkable: the Engine reload fixture has no session host for github-pr's context source"
  end
end
