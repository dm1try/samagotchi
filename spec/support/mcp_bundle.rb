# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "json"
require "rbconfig"
require "samagotchi/engine"
require "samagotchi/llm/chat_loop"
require "samagotchi/session"
require "samagotchi/session_commands"
require "samagotchi/turn_flow"
require "samagotchi/memory_bundle/installer"
require_relative "mcp_plugin_files"

# The shipped mcp bundle and the fake MCP server its specs run
# (mcp_client_spec, mcp_bundle_spec, mcp_bundle_cache_spec).
MCP_SHIPPED = File.expand_path("../../lib/samagotchi/bundles/mcp", __dir__)
MCP_FAKE = File.expand_path("../fixtures/mcp/fake_server.rb", __dir__)
# How a spec starts it: without RubyGems and without the RUBYOPT that
# `bundle exec` sets (-rbundler/setup). It needs only the default json, and
# boots in ~0.02 s instead of ~0.25 s; most examples start a server or more.
MCP_FAKE_COMMAND = ["/usr/bin/env", "-u", "RUBYOPT", RbConfig.ruby, "--disable-gems", MCP_FAKE].freeze

def alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
end

# The shipped mcp bundle (lib/samagotchi/bundles/mcp), installed into an
# Engine: its settings, ENV and the helpers that reach its tools.
RSpec.shared_context "the mcp bundle in an Engine" do
  let(:tmpdir) { Dir.mktmpdir("mcp-") }
  let(:system_dir) { Samagotchi::MemoryPaths.system_dir }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:fake) { { "command" => MCP_FAKE_COMMAND } }
  let(:servers) { { "fake" => fake } }
  let(:settings) { { "servers" => servers, "startup_timeout" => 2, "timeout" => 5 } }
  let(:session_dir) { File.join(tmpdir, "session").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:tiny_png) { File.expand_path("../fixtures/images/tiny.png", __dir__) }
  # A "slow" fake server's FAKE_MCP_GATE: it answers initialize once the
  # file exists (#start_gated_server_during).
  let(:gate) { File.join(tmpdir, "start-gate") }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    saved = ENV.to_h.slice("SAMAGOTCHI_DEFAULT_MODEL", "XDG_STATE_HOME")
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    ENV["XDG_STATE_HOME"] = File.join(tmpdir, "state")
    example.run
  ensure
    %w[SAMAGOTCHI_DEFAULT_MODEL XDG_STATE_HOME].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
  end

  before do
    FileUtils.mkdir_p(system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow_any_instance_of(Samagotchi::ExtensionLoad).to receive(:bundle_settings).and_return("mcp" => settings)
    Samagotchi::MemoryBundle::Installer.new(source: MCP_SHIPPED, name: "mcp", scope: "system", strict: true).run
  end

  after do
    @engine&.shutdown
    FileUtils.rm_rf(tmpdir)
  end

  # An Engine whose init tasks (a server's first start) ran, as its first
  # turn sees it: the tasks done, their tools applied.
  def engine
    @engine ||= Samagotchi::Engine.new(client: client).tap do |built|
      @init_events = []
      built.subscribe(observer: ->(e) { @init_events << e })
      built.start_init_tasks!
      built.instance_variable_get(:@plugin_tasks).tasks.each do |task|
        join!(task.thread, "MCP init task #{task.id}", timeout: 10) if task.thread
      end
      built.apply_staged_tools!
    end
  end

  def tools = engine.tools

  # The Registry's surface now: what a turn starting now would see (call_tool's
  # preview and targets read one).
  def surface_now = Samagotchi::Tools::ToolSurface.for(tools)

  # A tool's handler on a call, as a turn's dispatch runs it: its
  # ToolContext carries #surface_now.
  def handle(name, args = {})
    turn = Samagotchi::TurnContext.none(surface: surface_now)
    tools[name].handler.call({ name: name, args: args },
                             Samagotchi::ToolHost::ToolContext.new(engine.instance_variable_get(:@tool_host), turn))
  end

  # An MCP tool through call_tool (<server>/<tool>).
  def mcp(tool, args = {}, server: "fake")
    handle("call_tool", { "tool" => "#{server}/#{tool}", "args" => args })
  end

  # The block's value, run in a thread while a gated server is starting:
  # the gate opens once that thread's call reached the tool index's wait for
  # a starting server (Source#wait), so the block waited for the start. Not
  # the thread's status: any earlier sleep (a lock, a poll) looks the same.
  def start_gated_server_during(&)
    waiting = false
    allow_any_instance_of(Samagotchi::Tools::ToolIndex::Source).to receive(:wait).and_wrap_original do |original, *args|
      waiting = true
      original.call(*args)
    end
    thread = Thread.new(&)
    wait_for("the call to wait for the server") { waiting || !thread.alive? }
    FileUtils.touch(gate)
    join!(thread, "the call", timeout: 15).value
  end

  def find(query, group = nil)
    handle("find_tools", { "query" => query, "group" => group }.compact)
  end

  # The tool index's tools in the registry (the mcp bundle publishes into
  # it), and the bundle's own (none).
  def mcp_tools = tools.entries.select { |entry| %w[index mcp].include?(entry.source) }.map(&:name)

  # call_tool through ToolRunner, with the session's images in +session_dir+.
  def run_mcp(tool, args = {}, vision: nil)
    run_tool("call_tool", { "tool" => "fake/#{tool}", "args" => args }, vision: vision)
  end

  # Through ToolRunner, with the session's images in +session_dir+.
  def run_tool(name, args = {}, vision: nil)
    kernel = engine.instance_variable_get(:@kernel)
    vision ||= Samagotchi::VisionContext.new(session_dir: session_dir, resizer: Samagotchi::ImageResizer.new(nil))
    context = Samagotchi::Tools::ToolSurface.bare(
      Samagotchi::TurnContext.none(settings: kernel.tool_host.turn_settings.with(vision: vision)), kernel.tool_host.tools
    )
    Samagotchi::ToolRunner.new(kernel.tool_host).run({ name: name, args: args }, context: context, iteration: 1, call_index: 1, call_count: 1,
                                                                       on_stream_event: nil, max_tool_output_chars: nil)
  end

  # What the Engine's load and init tasks showed: notices and cards.
  def load_events
    engine
    engine.send(:announce_guardrail_failures, ->(e) { @init_events << e })
    @init_events.select { |e| %i[hook_notice card].include?(e[:type]) }
  end

  # The tokens /mcp should estimate for these tools of the server (by the
  # server's names, from its cache): what LLM::ChatLoop#tool_definitions
  # would send for them as tools, its JSON ÷ CHARS_PER_TOKEN.
  def chat_tokens(names, server: "fake")
    cache = File.join(ENV["XDG_STATE_HOME"], "samagotchi", "plugins", "mcp", "tools-#{server}.json")
    listed = JSON.parse(File.read(cache))["tools"].select { |tool| names.include?(tool["name"]) }
    schemas = listed.map do |tool|
      name = "mcp_#{server}_#{tool["name"]}".downcase.gsub(/[^a-z0-9_]+/, "_").squeeze("_")
      Samagotchi::Plugin::ToolSpec.build(name, tool["description"], schema: tool["inputSchema"]) { nil }.schema
    end
    definition_tokens(schemas)
  end

  # What find_tools and call_tool take in every request, estimated as
  # #chat_tokens.
  def fixed_tokens = definition_tokens(%w[find_tools call_tool].map { |name| tools[name].schema })

  def definition_tokens(schemas)
    tools = Samagotchi::Tools::Registry.new
    schemas.each { |schema| tools.register(schema[:name], schema: schema, handler: ->(*) {}, source: "mcp") }
    tool_host = Struct.new(:tools, :turn_settings).new(tools, Samagotchi::LLM::TurnSettings.none)
    chat = Samagotchi::LLM::ChatLoop.new(kernel: Struct.new(:tool_host).new(tool_host))
    chat.tool_definitions.sum { |definition| Samagotchi::TokenUsage.estimate(JSON.generate(definition)) }
  end

  # /mcp's last line.
  def mcp_total(tokens)
    "Every request carries find_tools and call_tool: ~#{fixed_tokens} tokens. The tools above, ~#{tokens} tokens, " \
      "reach the model only in a search's answer (estimated: their JSON as the chat API gets it, ÷ 4)."
  end

  def server_pid
    engine.instance_variable_get(:@services).to_a.first.value.pid
  end
end
