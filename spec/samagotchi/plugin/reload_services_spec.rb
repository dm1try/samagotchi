# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

RSpec.describe "Plugin services reload" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-services-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it", "XDG_STATE_HOME" => File.join(tmpdir, "state")) { example.run }
  end

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after do
    @engine&.shutdown
    FileUtils.rm_rf(tmpdir)
  end

  def plugin_source(_name, body)
    <<~RUBY
      class Plugin
        def register(chi)
          #{body}
        end
      end
    RUBY
  end

  def service_declaration(name, version, log, eager: true, on_stop: nil, start: nil)
    start ||= "File.open(#{log.inspect}, 'a') { |file| file.puts('start #{version}') }; :#{version}"
    on_stop ||= "File.open(#{log.inspect}, 'a') { |file| file.puts('stop #{version}') }"
    <<~RUBY
      chi.service(#{name.inspect}, eager: #{eager}) do |service|
        service.on_stop { #{on_stop} }
        #{start}
      end
    RUBY
  end

  def install(name, source)
    dir = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(dir)
    write_bundle(dir, name, source)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: true).run
    dir
  end

  def write_bundle(dir, name, source)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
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

  def service_list(engine)
    engine.instance_variable_get(:@services).to_a
  end

  def stop_threads(engine)
    engine.instance_variable_get(:@plugin_service_stop_threads)
  end

  def service_log(path)
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def code_hash(source)
    Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")
  end

  def wait_for_stops(engine)
    stop_threads(engine).each { |thread| thread.join(10) or raise "service stop thread still running" }
  end

  it "lists services and toolkits in the answer" do
    old_source = plugin_source("thing", <<~RUBY)
      chi.toolkit("probe-kit", base: "lean", prompt: "x")
      #{service_declaration(:worker, "v1", File.join(tmpdir, "services.log"))}
    RUBY
    dir = install("thing", old_source)
    engine = build_engine
    new_source = plugin_source("thing", <<~RUBY)
      chi.toolkit("probe-kit", base: "lean", prompt: "y")
      #{service_declaration(:worker, "v2", File.join(tmpdir, "services.log"))}
    RUBY
    File.write(File.join(dir, "plugin.rb"), new_source)

    output, status, = reload(engine, "thing")
    wait_for_stops(engine)

    expect(status).to eq(:ok)
    expect(output).to include("1 service, 1 toolkit")
    expect(output).not_to include("tool kits")
  end

  it "after a reload the Engine's list holds only the new service, the old one is stopped, and shutdown stops the new one" do
    log = File.join(tmpdir, "services.log")
    old_source = plugin_source("thing", service_declaration(:worker, "v1", log))
    dir = install("thing", old_source)
    engine = build_engine
    new_source = plugin_source("thing", service_declaration(:worker, "v2", log))
    File.write(File.join(dir, "plugin.rb"), new_source)

    expect(reload(engine, "thing")[1]).to eq(:ok)
    expect(service_list(engine).map(&:name)).to eq(["thing:worker"])
    expect(service_log(log)).to eq(["start v1", "start v2", "stop v1"])
    engine.shutdown

    expect(service_log(log)).to eq(["start v1", "start v2", "stop v1", "stop v2"])
  end

  it "after a reload each service name is in Services#to_a once" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log)))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", service_declaration(:worker, "v2", log)))

    reload(engine, "thing")

    expect(service_list(engine).map(&:name)).to eq(["thing:worker"])
  end

  it "a new version's no_reload starts no service of the new version" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log)))
    engine = build_engine
    source = plugin_source("thing", "chi.no_reload('keep this version'); #{service_declaration(:worker, "v2", log)}")
    File.write(File.join(dir, "plugin.rb"), source)

    output, status, = reload(engine, "thing")

    expect(status).to eq(:error)
    expect(output).to include('it says "keep this version"')
    expect(service_log(log)).to eq(["start v1"])
    expect(service_list(engine).first).to have_attributes(state: :running)
  end

  it "a refused build (a broken kit base) starts no service of the new version" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log)))
    engine = build_engine
    body = <<~RUBY
      chi.toolkit("coding", base: "missing")
      #{service_declaration(:worker, "v2", log)}
    RUBY
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", body))

    output, status, = reload(engine, "thing")

    expect(status).to eq(:error)
    expect(output).to include("toolkit coding", "no toolkit named missing")
    expect(service_log(log)).to eq(["start v1"])
    expect(service_list(engine).first).to have_attributes(state: :running)
  end

  it "a new eager service that raises fails the reload with 'service X didn't start: <message>; still running …' and keeps the old one running" do
    log = File.join(tmpdir, "services.log")
    old_source = plugin_source("thing", service_declaration(:old, "v1", log))
    dir = install("thing", old_source)
    engine = build_engine
    broken = <<~RUBY
      chi.service(:broken, eager: true) { raise "start exploded" }
    RUBY
    new_source = plugin_source("thing", broken)
    File.write(File.join(dir, "plugin.rb"), new_source)

    output, status, = reload(engine, "thing")

    expect(status).to eq(:error)
    expect(output).to include("service broken didn't start: start exploded; still running #{code_hash(old_source)[0, 8]}")
    expect(output).not_to include("RuntimeError")
    expect(service_list(engine).map { |service| [service.name, service.state] }).to eq([["thing:old", :running]])
  end

  it "the failed-start words name the eager service that raised, not a lazy service declared before it" do
    log = File.join(tmpdir, "services.log")
    old_source = plugin_source("thing", service_declaration(:old, "v1", log))
    dir = install("thing", old_source)
    engine = build_engine
    source = plugin_source("thing", <<~RUBY)
      #{service_declaration(:lazy, "lazy", log, eager: false)}
      chi.service(:eager, eager: true) { raise "eager exploded" }
    RUBY
    File.write(File.join(dir, "plugin.rb"), source)

    output, status, = reload(engine, "thing")

    expect(status).to eq(:error)
    expect(output).to include("service eager didn't start: eager exploded")
    expect(output).not_to include("service lazy didn't start")
    expect(service_log(log)).to eq(["start v1"])
    expect(service_list(engine).first).to have_attributes(state: :running)
  end

  it "a switch that raises after the eager starts stops the new services and keeps the old one running" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log)))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", service_declaration(:worker, "v2", log)))
    allow(engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise("hook swap broke")

    output, status, = reload(engine, "thing")
    wait_for_stops(engine)

    expect(status).to eq(:error)
    expect(output).to include("hook swap broke")
    expect(service_log(log)).to eq(["start v1", "start v2", "stop v2"])
    expect(service_list(engine).map { |service| [service.name, service.state] }).to eq([["thing:worker", :running]])
  end

  it "an old on_stop that sleeps 3 s: the reload returns in under 2.5 s and logs plugin_service_stop_slow once" do
    log = File.join(tmpdir, "services.log")
    slow_stop = "sleep 3; File.open(#{log.inspect}, 'a') { |file| file.puts('stop v1') }"
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log, on_stop: slow_stop)))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", service_declaration(:worker, "v2", log)))
    allow(Samagotchi::Log).to receive(:warn).and_call_original
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    expect(reload(engine, "thing")[1]).to eq(:ok)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

    expect(elapsed).to be < 2.5
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "plugin_service_stop_slow", bundle: "thing", timeout_s: 2).once
  ensure
    stop_threads(engine).each { |thread| join!(thread, "the slow service stop") }
    engine&.shutdown
  end

  it "shutdown right after a reload waits for the stop thread: the old on_stop has run before shutdown returns" do
    log = File.join(tmpdir, "services.log")
    slow_stop = "sleep 2.1; File.open(#{log.inspect}, 'a') { |file| file.puts('stop v1') }"
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log, on_stop: slow_stop)))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", service_declaration(:worker, "v2", log)))

    expect(reload(engine, "thing")[1]).to eq(:ok)
    engine.shutdown

    expect(service_log(log)).to include("stop v1")
  ensure
    stop_threads(engine).each { |thread| join!(thread, "the old service stop") }
    engine&.shutdown
  end

  it "finished stop threads are dropped from the Engine's list" do
    engine = build_engine
    engine.send(:stop_plugin_services, "thing", [])
    wait_for_stops(engine)

    engine.send(:stop_plugin_services, "thing", [])

    expect(stop_threads(engine).size).to eq(1)
  end

  it "an old on_stop that raises logs service_stop_failed and the outcome is :reloaded" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log, on_stop: 'raise "stop exploded"')))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", service_declaration(:worker, "v2", log)))
    allow(Samagotchi::Log).to receive(:warn).and_call_original

    output, status, = reload(engine, "thing")
    wait_for_stops(engine)

    expect(status).to eq(:ok)
    expect(output).to include("thing reloaded")
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "service_stop_failed",
                                                         hash_including(service: "thing:worker", msg: "stop exploded")).once
  end

  it "--out of a test bundle with a service stops it and says 'Its service X was stopped.'" do
    log = File.join(tmpdir, "services.log")
    engine = build_engine
    source = plugin_source("test-bundle", service_declaration(:worker, "test", log))
    folder = test_bundle("test-bundle", source)
    reload(engine, "test-bundle --from #{folder}")

    output, status, = reload(engine, "test-bundle --out")
    wait_for_stops(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its service worker was stopped.")
    expect(service_log(log)).to eq(["start test", "stop test"])
  end

  it "a version that drops its service says the old one was stopped" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", service_declaration(:worker, "v1", log)))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", ""))

    output, status, = reload(engine, "thing")
    wait_for_stops(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its service worker was stopped.")
  end

  it "a lazy service of the new version is not started by the reload; its first value starts it" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", ""))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", service_declaration(:worker, "lazy", log, eager: false)))

    expect(reload(engine, "thing")[1]).to eq(:ok)
    service = service_list(engine).find { |item| item.name == "thing:worker" }
    expect([service.state, service_log(log)]).to eq([:idle, []])

    expect(service.value).to eq(:lazy)
    expect([service.state, service_log(log)]).to eq([:running, ["start lazy"]])
  end

  it "a service the new version declares in a command after the reload joins the Engine's list and stops at shutdown" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", ""))
    engine = build_engine
    body = <<~RUBY
      chi.command("/late", "register late service") do |_args, _ctx|
        #{service_declaration(:late, "late", log)}
        "started"
      end
    RUBY
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", body))
    reload(engine, "thing")

    expect(service_list(engine)).to be_empty
    expect(engine.command_registry.lookup("/late").handler.call("")).to eq("started")
    expect(service_list(engine).map { |service| [service.name, service.state] }).to eq([["thing:late", :running]])
    engine.shutdown

    expect(service_log(log)).to eq(["start late", "stop late"])
  end

  it "an eager service declared in a command after the reload starts at once" do
    log = File.join(tmpdir, "services.log")
    dir = install("thing", plugin_source("thing", ""))
    engine = build_engine
    body = <<~RUBY
      chi.command("/late", "register late service") do |_args, _ctx|
        #{service_declaration(:late, "late", log)}
        "started"
      end
    RUBY
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", body))
    reload(engine, "thing")

    expect(engine.command_registry.lookup("/late").handler.call("")).to eq("started")

    expect(service_log(log)).to eq(["start late"])
    expect(service_list(engine).map(&:state)).to eq([:running])
  end

  it "the old version's on_reload runs before any new service starts" do
    log = File.join(tmpdir, "services.log")
    old = <<~RUBY
      chi.on_reload { |_change, _ctx| File.open(#{log.inspect}, "a") { |file| file.puts("on_reload") } }
      #{service_declaration(:worker, "v1", log)}
    RUBY
    dir = install("thing", plugin_source("thing", old))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("thing", service_declaration(:worker, "v2", log)))

    reload(engine, "thing")

    expect(service_log(log)).to eq(["start v1", "on_reload", "start v2", "stop v1"])
  end

  it "--to FULLHASH --yes starts the new eager service and stops the old one" do
    log = File.join(tmpdir, "services.log")
    old_source = plugin_source("thing", "chi.tool('old_tool', 'old') { |_args, _ctx| 'old' }; #{service_declaration(:worker, "v1", log)}")
    dir = install("thing", old_source)
    engine = build_engine
    allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil)
    new_source = plugin_source("thing", "chi.tool('new_tool', 'new') { |_args, _ctx| 'new' }; #{service_declaration(:worker, "v2", log)}")
    File.write(File.join(dir, "plugin.rb"), new_source)
    asked = reload(engine, "thing")

    expect(asked[3].line).to eq("/reload thing --to #{code_hash(new_source)[0, 8]} --yes")
    output, status, = reload(engine, "thing --to #{code_hash(new_source)} --yes")
    wait_for_stops(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its service worker starts fresh; the old version's was stopped.")
    expect(service_log(log)).to eq(["start v1", "start v2", "stop v1"])
  end

  it "a first --from of a test bundle with a service starts it and says 'Its service X starts fresh.'" do
    log = File.join(tmpdir, "services.log")
    engine = build_engine
    source = plugin_source("test-bundle", service_declaration(:worker, "test", log))
    folder = test_bundle("test-bundle", source)

    output, status, = reload(engine, "test-bundle --from #{folder}")

    expect(status).to eq(:ok)
    expect(output).to include("Its service worker starts fresh.")
    expect(output).not_to include("there was no old version to stop")
    expect(service_log(log)).to eq(["start test"])
  end

  it "--back to the kept version stops the running service and starts the kept version's fresh" do
    log = File.join(tmpdir, "services.log")
    old_source = plugin_source("thing", service_declaration(:worker, "v1", log))
    dir = install("thing", old_source)
    engine = build_engine
    new_source = plugin_source("thing", service_declaration(:worker, "v2", log))
    File.write(File.join(dir, "plugin.rb"), new_source)
    reload(engine, "thing")

    output, status, = reload(engine, "thing --back")
    wait_for_stops(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its service worker starts fresh; the old version's was stopped.")
    expect(service_log(log)).to eq(["start v1", "start v2", "stop v1", "start v1", "stop v2"])
  end

  it "a bundle installed since the start (J2) with a service starts it on /reload NAME" do
    engine = build_engine
    log = File.join(tmpdir, "services.log")
    install("later", plugin_source("later", service_declaration(:worker, "late", log)))

    output, status, = reload(engine, "later")

    expect(status).to eq(:ok)
    expect(output).to include("Its service worker starts fresh.")
    expect(service_log(log)).to eq(["start late"])
  end

  it "a copy of decision-card reloads after an edit; an open short ends with its reload words; the answer has the services line" do
    shipped = File.expand_path("../../../lib/samagotchi/bundles/decision-card", __dir__)
    copy = File.join(tmpdir, "decision-card")
    FileUtils.cp_r(shipped, copy)
    Samagotchi::MemoryBundle::Installer.new(source: copy, name: "decision-card", scope: "system", strict: true,
                                            force: true, dev: true).run
    engine = build_engine
    service = service_list(engine).find { |item| item.name == "decision-card:short_requests" }
    plugin = service.instance_variable_get(:@start).binding.receiver
    started = Queue.new
    release = Queue.new
    cards = []
    context = double(turn_running?: false, messages: [], last_answer: "a long answer")
    allow(context).to receive(:card) do |title:, body:, id: nil, **|
      cards << { id: id, title: title, body: body }
      id || "short-card"
    end
    allow(context).to receive(:ask_model) do |**|
      started << true
      release.pop
      "A short answer."
    end
    short_thread = Thread.new { plugin.send(:short, context) }
    wait_for("the short request to start") { started.pop unless started.empty? }
    File.open(File.join(copy, "plugin.rb"), "a") { |file| file.puts("# reload edit") }

    output, status, = reload(engine, "decision-card")
    wait_for_stops(engine)

    expect(status).to eq(:ok)
    expect(output).to include("Its service short_requests starts fresh; the old version's was stopped.")
    expect(cards.last).to eq(id: "short-card", title: "Short version", body: plugin.class.const_get(:SHORT_RELOADED))
  ensure
    release << true if release && short_thread&.alive?
    join!(short_thread, "the short request") if short_thread
    stop_threads(engine).each { |thread| join!(thread, "a service stop") }
    engine&.shutdown
  end
end
