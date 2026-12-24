# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"
require_relative "../../support/mcp_plugin_of"

RSpec.describe "MCP bundle reload" do
  include McpPluginOf

  let(:tmpdir) { Dir.mktmpdir("plugin-reload-mcp-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:shipped) { File.expand_path("../../../lib/samagotchi/bundles/mcp", __dir__) }
  let(:fake_server) { File.expand_path("../../fixtures/mcp/fake_server.rb", __dir__) }
  let(:pids) { File.join(tmpdir, "pids") }
  let(:fake_command) do
    ["/usr/bin/env", "-u", "RUBYOPT", "FAKE_MCP_PIDS=#{pids}", RbConfig.ruby, "--disable-gems", fake_server]
  end
  let(:settings) { { "servers" => { "fake" => { "command" => fake_command } }, "startup_timeout" => 2, "timeout" => 5 } }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it", "XDG_STATE_HOME" => File.join(tmpdir, "state")) { example.run }
  end

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    @mcp_settings = settings
    allow_any_instance_of(Samagotchi::ExtensionLoad).to receive(:bundle_settings) do
      { "mcp" => @mcp_settings }
    end
  end

  after do
    @engine&.shutdown
    wait_for("fake MCP server processes to stop") { live_pids.empty? }
    FileUtils.rm_rf(tmpdir)
  end

  def install_copy
    source = File.join(tmpdir, "mcp")
    FileUtils.cp_r(shipped, source)
    Samagotchi::MemoryBundle::Installer.new(source: source, name: "mcp", scope: "system", strict: false,
                                            force: true, dev: true).run
    source
  end

  def engine
    @engine ||= Samagotchi::Engine.new(client: client).tap do |built|
      built.start_init_tasks!
      built.instance_variable_get(:@plugin_tasks).tasks.each do |task|
        join!(task.thread, "MCP setup #{task.id}", timeout: 10) if task.thread
      end
      built.apply_staged_tools!
    end
  end

  def invoke(name, args)
    tools = engine.tools
    surface = Samagotchi::Tools::ToolSurface.for(tools)
    turn = Samagotchi::TurnContext.none(surface: surface)
    tools[name].handler.call({ name: name, args: args },
                             Samagotchi::ToolHost::ToolContext.new(engine.instance_variable_get(:@tool_host), turn))
  end

  def call_echo(server: "fake", text: "hello")
    invoke("call_tool", { "tool" => "#{server}/echo", "args" => { "text" => text } })
  end

  def live_pids
    return [] unless File.exist?(pids)

    File.readlines(pids, chomp: true).map(&:to_i).select do |pid|
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    end
  end

  def mcp_lines
    plugin = mcp_plugin_of(engine)
    plugin.send(:listing).lines.map(&:chomp)
  end

  it "/reload mcp after an edit: the old server's pid is gone and call_tool fake/echo answers from a new pid" do
    install_copy
    old_engine = engine
    old_pid = live_pids.fetch(0)
    expect(engine.running_services).to contain_exactly(include(id: "mcp:fake", pid: old_pid))
    File.open(File.join(tmpdir, "mcp", "plugin.rb"), "a") { |file| file.puts("# edited") }

    output, status, = Samagotchi::ReloadCommand.new(engine: old_engine).run("mcp", confirm: true, user_ui: true)
    expect(engine.running_services).to eq([])
    wait_for("the old MCP server to stop") { !live_pids.include?(old_pid) }
    answer = call_echo(text: "after reload")

    expect(status).to eq(:ok), output
    expect(answer).to eq("echo: after reload")
    expect(live_pids).not_to include(old_pid)
    expect(live_pids).to have_attributes(size: 1)
    expect(engine.running_services).to contain_exactly(include(id: "mcp:fake", pid: live_pids.first))
  end

  it "with two servers configured, after /reload mcp exactly one process per server is alive" do
    @mcp_settings = settings.merge("servers" => {
      "fake" => { "command" => fake_command }, "other" => { "command" => fake_command }
    })
    install_copy
    engine
    old_pids = live_pids
    expect(old_pids.size).to eq(2)
    File.open(File.join(tmpdir, "mcp", "plugin.rb"), "a") { |file| file.puts("# edited") }

    output, status, = Samagotchi::ReloadCommand.new(engine: @engine).run("mcp", confirm: true, user_ui: true)
    wait_for("both old MCP servers to stop") { (live_pids & old_pids).empty? }
    expect(call_echo(server: "fake", text: "first")).to eq("echo: first")
    expect(call_echo(server: "other", text: "second")).to eq("echo: second")

    expect(status).to eq(:ok), output
    expect(live_pids.size).to eq(2)
    expect(live_pids & old_pids).to be_empty
  end

  it "/mcp after a reload lists the servers from the new plugin object, and its 'Every request carries …' line equals the one before" do
    install_copy
    engine
    before_plugin = mcp_plugin_of(@engine)
    before_lines = mcp_lines
    before_total = before_lines.find { |line| line.start_with?("Every request carries ") }
    File.open(File.join(tmpdir, "mcp", "plugin.rb"), "a") { |file| file.puts("# edited") }

    output, status, = Samagotchi::ReloadCommand.new(engine: @engine).run("mcp", confirm: true, user_ui: true)
    after_plugin = mcp_plugin_of(@engine)
    after_lines = mcp_lines

    expect(status).to eq(:ok), output
    expect(after_plugin).not_to be(before_plugin)
    expect(after_lines.join("\n")).to include("**fake**")
    expect(after_lines.find { |line| line.start_with?("Every request carries ") }).to eq(before_total)
  end

  it "a waiting sign-in refuses /reload mcp with 'mcp refused the reload: a sign-in to linear is waiting; finish or cancel it, then reload. Nothing changed.', and the old pid stays alive" do
    install_copy
    engine
    old_pid = live_pids.fetch(0)
    plugin = mcp_plugin_of(@engine)
    done = false
    waiting = Thread.new { sleep 0.01 until done } # rubocop:disable Samagotchi/SpecSleep -- holds the sign-in waiting for cleanup
    plugin.instance_variable_get(:@sign_in_lock).synchronize do
      plugin.instance_variable_get(:@sign_ins)["linear"] = waiting
    end
    File.open(File.join(tmpdir, "mcp", "plugin.rb"), "a") { |file| file.puts("# edited") }

    output, status, = Samagotchi::ReloadCommand.new(engine: @engine).run("mcp", confirm: true, user_ui: true)

    expect(status).to eq(:error)
    expect(output).to include("mcp refused the reload: a sign-in to linear is waiting; finish or cancel it, then reload. Nothing changed.")
    expect(live_pids).to include(old_pid)
  ensure
    done = true
    join!(waiting, "the waiting MCP sign-in") if waiting
  end

  it "a server with start: eager is booted again by the new version's setup, and the old process is gone" do
    @mcp_settings = settings.merge("servers" => { "fake" => { "command" => fake_command, "start" => "eager" } })
    install_copy
    engine
    old_pid = live_pids.fetch(0)
    File.open(File.join(tmpdir, "mcp", "plugin.rb"), "a") { |file| file.puts("# edited") }

    output, status, = Samagotchi::ReloadCommand.new(engine: @engine).run("mcp", confirm: true, user_ui: true)
    engine.start_init_tasks!
    engine.instance_variable_get(:@plugin_tasks).tasks.each do |task|
      join!(task.thread, "MCP eager setup #{task.id}", timeout: 10) if task.thread
    end
    wait_for("the old eager MCP server to stop") { !live_pids.include?(old_pid) }

    expect(status).to eq(:ok), output
    expect(live_pids.size).to eq(1)
    expect(live_pids).not_to include(old_pid)
  end

  it "a boot cancelled by a reload logs info mcp_server_setup_canceled and no mcp_server_failed" do
    gate = File.join(tmpdir, "gate")
    pids_file = File.join(tmpdir, "pids-gate")
    command = ["/usr/bin/env", "-u", "RUBYOPT", "FAKE_MCP_PIDS=#{pids_file}", "FAKE_MCP_MODE=slow", "FAKE_MCP_GATE=#{gate}",
               RbConfig.ruby, "--disable-gems", fake_server]
    @mcp_settings = settings.merge("servers" => { "fake" => { "command" => command, "start" => "eager" } },
                                   "startup_timeout" => 30)
    install_copy
    engine = Samagotchi::Engine.new(client: instance_double(Samagotchi::Client, complete: nil))
    allow(Samagotchi::Log).to receive(:info).and_call_original
    allow(Samagotchi::Log).to receive(:warn).and_call_original
    engine.start_init_tasks!
    wait_for("the eager init task to start") do
      engine.instance_variable_get(:@plugin_tasks).tasks.any? { |task| task.state == :running }
    end
    old_task = engine.instance_variable_get(:@plugin_tasks).tasks.find { |task| task.state == :running }
    File.open(File.join(tmpdir, "mcp", "plugin.rb"), "a") { |file| file.puts("# edited") }
    output, status = Samagotchi::ReloadCommand.new(engine: engine).run("mcp", confirm: true, user_ui: true)
    wait_for("the old boot thread to end") { !old_task.thread&.alive? }
    engine.shutdown

    expect(status).to eq(:ok), output
    expect(output).to include("Its setup was stopped")
    expect(Samagotchi::Log).to have_received(:info).with(:plugins, "mcp_server_setup_canceled", hash_including(server: "fake")).at_least(:once)
    expect(Samagotchi::Log).not_to have_received(:warn).with(:plugins, "mcp_server_failed", anything)
  ensure
    engine&.shutdown rescue nil
  end

  it "a failed boot still logs the WARN mcp_server_failed" do
    @mcp_settings = settings.merge("servers" => { "fake" => { "command" => ["/nonexistent/mcp-server"] } })
    install_copy
    engine = Samagotchi::Engine.new(client: instance_double(Samagotchi::Client, complete: nil))
    allow(Samagotchi::Log).to receive(:warn).and_call_original
    engine.start_init_tasks!
    engine.instance_variable_get(:@plugin_tasks).tasks.each do |task|
      join!(task.thread, "MCP init task #{task.id}", timeout: 10) if task.thread
    end

    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "mcp_server_failed", hash_including(server: "fake"))
  end

  it "shutdown after /reload mcp leaves no server process alive" do
    install_copy
    engine
    File.open(File.join(tmpdir, "mcp", "plugin.rb"), "a") { |file| file.puts("# edited") }
    output, status, = Samagotchi::ReloadCommand.new(engine: @engine).run("mcp", confirm: true, user_ui: true)
    expect(status).to eq(:ok), output
    call_echo(text: "run new server")

    @engine.shutdown
    wait_for("all MCP servers to stop") { live_pids.empty? }

    expect(live_pids).to be_empty
  end
end
