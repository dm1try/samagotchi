# frozen_string_literal: true

require "samagotchi/client"
require "samagotchi/llm/backend"
require "samagotchi/llm/chat_loop"
require "samagotchi/model_profile"
require "samagotchi/reminder_store"
require "samagotchi/tool_call_parser"
require "samagotchi/tool_host"
require "samagotchi/turn_context"
require "samagotchi/tools/tool_surface"

# What an Engine or loop spec that asks no model hands in: a backend whose
# answers the spec stubs, a tool host, and a Client double that answers the
# Engine's per-turn calls (the window probe, /props) with nothing.
#
#   let(:client) { test_client }
#   let(:backend) { test_backend }
#   let(:engine) { test_engine(backend, client: client) }
#   before { allow(backend).to receive(:complete) { |messages:, **| ... } }
#
# A spec that runs real turns takes a chat_engine: an Engine on an api: openai
# host whose answers are a FakeChatAdapter's steps (its own ChatLoop, prompt
# and tools). A TerminalUI takes that host as host_registry: chat_registry(adapter).
#
# A spec whose Engine runs no turn needs no backend:
# Engine.new(client: test_client). One that runs tools without an Engine
# takes a test_tool_host; a chat loop over it is
# test_chat_loop(tool_host, adapter: FakeChatAdapter.new(...)).
#
# What the Engine would hand its tool host (ToolHost::Services: hooks:,
# tools:, gate:, peers:…) goes in as test_tool_host's options, or onto a
# host already built with attach_services(tool_host, tools: …).
#
# A run outside an Engine turn takes its turn as a TurnContext
# (#run_context): ChatLoop#complete(context: run_context(settings: …)),
# ToolRunner#run(call, context:), Guardrails::Gate#evaluate(call, context:).
module TestBackend
  # What ChatLoop.new takes as its kernel: a tool host, and how a finished
  # reply loses its thoughts.
  LoopSeat = Data.define(:tool_host, :strip) do
    def strip_model_thought(text) = strip.call(text)
  end

  # A backend that has no answer: the spec stubs its #complete (the real
  # signature is checked), and an unstubbed turn raises NotImplementedError.
  # @return [Samagotchi::LLM::ModelBackend]
  def test_backend = Samagotchi::LLM::ModelBackend.new

  # An Engine whose turns run on +backend+ (#run_on).
  # @param options [Hash] Engine.new's
  # @return [Samagotchi::Engine]
  def test_engine(backend, **options)
    Samagotchi::Engine.new(**options).tap { |engine| run_on(engine, backend) }
  end

  # Run +engine+'s turns on +backend+, whatever host its model is on (an
  # Engine a TerminalUI built, or one a spec already has).
  def run_on(engine, backend)
    allow(engine).to receive(:backend_for).and_return(backend)
  end

  # A HostRegistry with one host, `default`, on api: openai, that asks
  # +adapter+ (a FakeChatAdapter) for every answer.
  # @param host [Hash] more of its entry (HostConfig's fields: sampling:, models:…)
  # @return [Samagotchi::HostRegistry]
  def chat_registry(adapter, **host)
    registry = Samagotchi::HostRegistry.new(hosts_config: { "default" => { host: "localhost", port: 8080, api: :openai, models: {}, **host } })
    allow(registry).to receive(:adapter_for).and_return(adapter)
    registry
  end

  # A HostRegistry with one host, `default`, on api: openai at +server+ (a
  # FakeProviderServer), for a spec about the real adapter's stream.
  def server_registry(server, **host)
    Samagotchi::HostRegistry.new(hosts_config: { "default" => { host: "127.0.0.1", port: server.port, api: :openai, models: {}, **host } })
  end

  # An Engine on a chat_registry: its turns run its own ChatLoop.
  # @param options [Hash] Engine.new's
  # @return [Samagotchi::Engine]
  def chat_engine(adapter, client: test_client, **)
    Samagotchi::Engine.new(client: client, host_registry: chat_registry(adapter), **)
  end

  # The host +engine+'s tools run on.
  # @return [Samagotchi::ToolHost]
  def engine_tool_host(engine) = engine.instance_variable_get(:@tool_host)

  # @param services [Hash] ToolHost::Services fields (a fresh
  #   ReminderStore, the built-in tools and nothing else by default)
  # @return [Samagotchi::ToolHost]
  def test_tool_host(client: test_client, **services)
    Samagotchi::ToolHost.new(client: client, services: Samagotchi::ToolHost::Services.none(reminder_store: Samagotchi::ReminderStore.new, **services))
  end

  # A ChatLoop whose tools run on +tool_host+.
  # @param strip [#call, nil] text → the text without its thoughts; by
  #   default the strip of the host's model's family
  # @param options [Hash] ChatLoop.new's (adapter:, reprefill:, sleeper:…)
  # @return [Samagotchi::LLM::ChatLoop]
  def test_chat_loop(tool_host = test_tool_host, strip: nil, **)
    strip ||= Samagotchi::ToolCallParser.for_profile(Samagotchi::ModelProfile.from_model_name(tool_host.turn_settings.model_name)).method(:strip_thought)
    Samagotchi::LLM::ChatLoop.new(kernel: LoopSeat.new(tool_host, strip), **)
  end

  # Swap some of +tool_host+'s services (ToolHost::Services fields), the
  # rest kept: ToolHost#attach with them.
  # @return [Samagotchi::ToolHost::Services]
  def attach_services(tool_host, **fields)
    tool_host.attach(tool_host.services.with(**fields))
  end

  # A TurnContext outside an Engine turn (TurnContext.none): +settings+
  # (LLM::TurnSettings.none by default; a kernel's own are its
  # tool_host.turn_settings) and any other field given (session:, author:,
  # participant_mode:, cwd:, session_dir:, model_key:…). +tools+ (a
  # Tools::Registry, a kernel's are its tool_host.tools; nil: none): its
  # surface, built as a bare host builds its own (Tools::ToolSurface.bare, under the
  # settings' layers and loads_tools); a context handed to a loop, a
  # runner or a dispatch needs one (none raises Tools::MissingSurface).
  # @return [Samagotchi::TurnContext]
  def run_context(settings: Samagotchi::LLM::TurnSettings.none, **fields)
    context = Samagotchi::TurnContext.none(settings: settings, **fields.except(:tools))
    fields.key?(:tools) ? Samagotchi::Tools::ToolSurface.bare(context, fields[:tools]) : context
  end

  # What a tool handler (call, kctx) gets from a tool host with +peers+ (a
  # Tools::Peers, nil: a bare host's none), its turn #run_context's of
  # +fields+ (participant_mode:, surface:…).
  # @return [Samagotchi::ToolHost::ToolContext]
  def tool_kctx(peers = nil, **fields)
    Samagotchi::ToolHost::ToolContext.new(test_tool_host(peers: peers), run_context(**fields))
  end

  # @param stubs [Hash] more Client methods and their answers
  def test_client(**stubs)
    instance_double(Samagotchi::Client, invalidate_context_window!: nil, server_props: nil, cached_server_props: nil, slot_status: nil, **stubs)
  end
end

RSpec.configure { |config| config.include TestBackend }
