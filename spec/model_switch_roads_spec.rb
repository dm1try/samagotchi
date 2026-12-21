# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"
require "yaml"
require "samagotchi/engine"
require "samagotchi/memory_bundle/system_bundle"
require "samagotchi/plugin/context"
require "samagotchi/remote_attach_command"
require "samagotchi/schedules"
require "samagotchi/send_command"
require "samagotchi/session_commands"
require "samagotchi/session_continue"
require "samagotchi/session_manager"
require "samagotchi/terminal_ui"
require "samagotchi/terminal_ui/attach_launcher"
require "samagotchi/tools/delegate"
require "samagotchi/turn_flow"
require "samagotchi/verify_fresh"
require_relative "support/fake_provider_server"
require_relative "support/remote_backend"
require_relative "support/worker_links"

# Every way a session gets onto another model, one row each: what its saved
# thinking level and context budget are after it, which lines its
# conversation (cards.json) holds and which ones the program printed or
# returned. Each session starts with thinking xhigh and a 200K budget; the
# model it goes to, main:small, offers low and high and has a 128K window.
# A list names a fact once per time it is said, so one said twice fails.
RSpec.describe "Model switch roads" do
  include WorkerLinks

  fitted = [:high, 128_000]
  own = [:xhigh, 200_000]
  both = %i[thinking budget]

  # road => [saved settings, facts in the conversation, facts printed or returned]
  {
    model_command: [fitted, both, []],
    model_command_when_only_the_budget_changes: [fitted, %i[budget], []],
    one_shot_model_command: [fitted, both, both],
    one_shot_new: [fitted, both, both],
    one_shot_resume: [own, [], both],
    attached_create: [fitted, both, []],
    scratch: [fitted, both, []],
    send_new: [fitted, both, both],
    send_new_remote: [fitted, both, both],
    web_create: [fitted, both, both],
    ask_create: [fitted, both, both],
    ask_create_retry: [fitted, both, both],
    remote_attached_create: [fitted, both, []],
    continue_on_a_model: [fitted, both, both],
    continue_on_a_retargeted_alias: [fitted, %i[retarget thinking budget], %i[retarget thinking budget]],
    continue_with_a_fallback: [fitted, %i[fallback thinking budget], %i[fallback thinking budget]],
    schedule_chain_with_a_fallback: [fitted, %i[fallback thinking budget], []],
    plugin_fork: [fitted, both, []],
    plugin_fork_on_the_same_model: [own, [], []],
    delegate_on_an_unlisted_model: [[nil, nil], %i[unlisted], %i[unlisted]],
    verify_fresh: [[nil, nil], [], []],
    served_change_and_back: [own, %i[limit], []]
  }.each do |road, (settings, conversation, printed)|
    it "#{road.to_s.tr("_", " ")}: saves #{settings.inspect}, #{conversation.inspect} in the conversation, #{printed.inspect} printed" do
      id, output = send(road)

      saved = load_session(id)
      expect([saved.thinking, saved.llm_context&.budget_tokens]).to eq(settings)
      expect(facts(Samagotchi::Bridge::CardStore.saved(session_dir(id)).filter_map { |entry| entry[:text] })).to eq(conversation)
      expect(facts(output)).to eq(printed)
    end
  end

  let(:patterns) do
    { thinking: /your thinking xhigh becomes high/, budget: /your budget 200K becomes 128K/, limit: /your budget 200K stays/,
      unlisted: /doesn't list model/, fallback: /can't run/, retarget: /now means/ }
  end
  let(:config) do
    { "default" => { "model" => "main:big" }, "hosts" => { "main" => { "url" => server.base_url, "api" => "openai" } } }
  end
  let(:server) { FakeProviderServer.new }
  let(:state_dir) { Samagotchi::Session.default_state_dir }
  let(:tmp) { File.realpath(Dir.mktmpdir("switch-roads")) }

  before do
    server.start
    serve("big", "small")
    write_config
    allow(Process).to receive(:spawn).and_return(12_345)
    allow(Samagotchi::WorkerLink).to receive(:await).and_return(live_link(client: :client))
    allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:ensure!)
  end

  around do |example|
    FakeProviderServer.without_webmock do
      with_config_home(File.join(tmp, "config")) do
        with_env("XDG_STATE_HOME" => File.join(tmp, "state"), "SAMAGOTCHI_DEFAULT_MODEL" => nil, "SAMAGOTCHI_THINKING_LEVEL" => nil) do
          Dir.chdir(tmp) { example.run }
        end
      end
    end
  ensure
    server.stop
    FileUtils.rm_rf(tmp)
  end

  it "prints the lines of a create whose conversation can't be written" do
    allow_any_instance_of(Samagotchi::Bridge::CardStore).to receive(:save_notice_batch).and_raise(IOError, "disk full")
    id, output = attached_create

    expect(facts(output)).to eq(both)
    expect(File.exist?(File.join(session_dir(id), "cards.json"))).to be(false)
    expect(load_session(id).thinking).to eq(:high)
  end

  it "asks no host about a fork on the same model" do
    plugin_fork_on_the_same_model

    expect(server.requests).to be_empty
  end

  def serve(*ids)
    small = { "context_length" => 128_000, "reasoning" => { "supported_efforts" => %w[low high] } }
    server.default("/v1/models", json: { "object" => "list", "data" => ids.map { |id| { "id" => id }.merge(id == "small" ? small : {}) } })
  end

  def write_config(**changes)
    path = File.join(tmp, "config", "samagotchi", "config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, YAML.dump(config.merge(changes.transform_keys(&:to_s))))
  end

  # The facts said in +lines+, in order, once per time said.
  def facts(lines)
    text = Array(lines).join("\n")
    patterns.flat_map { |name, pattern| text.enum_for(:scan, pattern).map { [Regexp.last_match.begin(0), name] } }.sort.map(&:last)
  end

  def session_dir(id) = Samagotchi::Session.session_dir(id)
  def load_session(id) = Samagotchi::Session.load(id)
  def setup = Samagotchi::SessionSetup.new(thinking: :xhigh, llm_context: Samagotchi::LLMContextOverride.new(budget_tokens: 200_000))

  def source(model: "main:big", typed: nil, thinking: :xhigh)
    messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]
    Samagotchi::Session.new_session(mode: "assist", model_name: model, model_typed: typed, working_directory: tmp,
                                    messages: messages, setup: setup.with(thinking: thinking))
                       .tap { |made| made.first_preview = "hi" }.tap(&:save)
  end

  # What +block+ writes to $stderr.
  def stderr_of
    original = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = original
  end

  # An engine on +session+ whose notices go to its cards.json, as a worker's do.
  def engine_on(session)
    Samagotchi::Engine.new(host_registry: Samagotchi::HostRegistry.new, model_name: session.model_name).tap do |engine|
      engine.session = session
      path = File.join(session_dir(session.id), Samagotchi::Bridge::CardStore::FILE)
      engine.subscribe(observer: Samagotchi::Bridge::CardStore.new(path: path, messages: -> { session.messages }))
    end
  end

  def model_command(session = source)
    engine = engine_on(session)
    commands = Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                               default_model: nil, save: :save.to_proc)
    [session.id, commands.run("/model main:small --yes").output]
  end

  def model_command_when_only_the_budget_changes = model_command(source(thinking: :high))

  def one_shot(prompt, **options)
    server.enqueue("/v1/chat/completions", sse: FakeProviderServer.fixture("text_stream.sse"))
    out = StringIO.new
    surface = instance_double(Samagotchi::TerminalUI::PlainSurface)
    allow(surface).to receive(:commit) { |text| out.puts(text) }
    ui = Samagotchi::TerminalUI.new(prompt: prompt, host_registry: Samagotchi::HostRegistry.new, surface: surface, **options)
    err = stderr_of { ui.run }
    [ui.engine.session.id, [out.string, err]]
  end

  def one_shot_model_command = one_shot("/model main:small", session_id: source.id)
  def one_shot_new = one_shot("hi", model_name: "main:small", thinking: "xhigh", llm_context: { budget_tokens: "200k" })
  def one_shot_resume = one_shot("hi", session_id: source.id, model_name: "main:small")

  # The id of the one session +block+ makes.
  def made
    before = Samagotchi::Session.list.map(&:id)
    yield
    (Samagotchi::Session.list.map(&:id) - before).fetch(0)
  end

  def attached_create(**)
    err = StringIO.new
    id = made do
      Samagotchi::TerminalUI::AttachLauncher.connect(model: "main:small", thinking: "xhigh", wait: 0.2, err: err,
                                                     llm_context: { budget_tokens: "200k" }, **)
    end
    [id, err.string]
  end

  # Its listing leaves scratch sessions out: found by its folder.
  def scratch
    allow(Samagotchi::SessionManager).to receive(:spawn_session).and_wrap_original do |original, **options|
      original.call(**options).tap { |session| @scratch = session.id }
    end
    err = StringIO.new
    Samagotchi::TerminalUI::AttachLauncher.connect(model: "main:small", thinking: "xhigh", wait: 0.2, err: err, scratch: true,
                                                   llm_context: { budget_tokens: "200k" })
    [@scratch, err.string]
  end

  def send_new(access: nil, dir: [])
    out = StringIO.new
    err = StringIO.new
    argv = ["--new", *dir, "--model", "main:small", "--thinking", "xhigh", "--llm-context-budget", "200k", "-m", "hi"]
    id = made do
      status = Samagotchi::SendCommand.new(argv, stdin: StringIO.new(""), stdout: out, stderr: err, access: access).run
      expect(status).to eq(0), err.string
    end
    [id, [out.string, err.string]]
  end

  def remote = RemoteBackend.access(state_dir: state_dir)
  def send_new_remote = send_new(access: remote, dir: ["--dir", tmp])

  def post_create(**body)
    app = Samagotchi::Web::App.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0,
                                   wait_poll_interval: 0.01)
    input = JSON.generate({ dir: tmp, model: "main:small", thinking: "xhigh", llm_context: { budget: "200k" } }.merge(body))
    status, _headers, chunks = app.call(Rack::MockRequest.env_for("/api/sessions", "HTTP_HOST" => "127.0.0.1", method: "POST", input: input))
    answer = JSON.parse(chunks.to_a.join)
    expect(status).to eq(201), answer.inspect
    [answer["session_id"] || answer["id"], [*answer["notice_lines"], answer["model_warning"]]]
  end

  def web_create = post_create(idle: true)

  def ask_create
    ack = { "enqueued_id" => "t1" }
    allow(Samagotchi::SessionManager).to receive(:deliver_turn)
      .and_return(Samagotchi::SessionManager::DeliverResult.new(status: :accepted, via: :bridge, ack: ack))
    post_create(prompt: "hi", request_id: "r1", timeout: 0.05)
  end

  def ask_create_retry
    first, = ask_create
    ask_create.tap { |second, _lines| expect(second).to eq(first) }
  end

  def remote_attached_create
    err = StringIO.new
    launcher = class_double(Samagotchi::TerminalUI::AttachLauncher, run: nil, exit_status: 0, warn_memory_flags_ignored: nil)
    options = { dir: tmp, model: "main:small", thinking: "xhigh", llm_context: { budget_tokens: "200k" } }
    id = made { Samagotchi::RemoteAttachCommand.new(options, access: remote, stderr: err, launcher: launcher).run }
    [id, err.string]
  end

  def continue(session, **)
    link = Samagotchi::SessionContinue.run(session.id, recap_wait: 0, archive_wait: 0, **)
    [link.id, [*link.notice_lines, link.model_warning]]
  end

  def continue_on_a_model = continue(source, model: "main:small")

  def continue_on_a_retargeted_alias
    write_config(model_aliases: { "fast" => "main:small" })
    continue(source(typed: "fast"))
  end

  def continue_with_a_fallback
    write_config(default: { "model" => "main:small" })
    continue(source(model: "gone:org/model"))
  end

  def schedule_chain_with_a_fallback
    write_config(default: { "model" => "main:small" })
    schedules = Samagotchi::Schedules.new(state_dir: state_dir, clock: -> { Time.now })
    schedules.add(target: source(model: "gone:org/model").id, prompt: "Audit", recurrence: Samagotchi::Schedules.recurrence(every: "1m"))
    fired = nil
    err = stderr_of { fired = schedules.tick(now: Time.now + 60).outcomes.first }
    [fired.entry.head, [err, fired.detail]]
  end

  def plugin_fork(model: "main:small")
    from = source
    host = Samagotchi::Plugin::Host.new(session_id: -> { from.id }, cwd: -> { tmp }, model_name: -> { model },
                                        state_dir: -> { state_dir },
                                        setup: -> { Samagotchi::SessionSetup.of(load_session(from.id), forked: true) })
    sessions = Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: host).sessions
    [sessions.fork(messages: from.messages, title: "forked"), []]
  end

  def plugin_fork_on_the_same_model = plugin_fork(model: "main:big")

  def delegate_on_an_unlisted_model
    Samagotchi::ModelListStore.save("main", %w[big small])
    from = source
    peers = Samagotchi::Tools::Peers.new(session_id: from.id, state_dir: state_dir, relay: Object.new)
    answer = nil
    id = made { answer = Samagotchi::Tools::Delegate.call("look", model: "main:smal", wait: false, peers: peers) }
    [id, answer]
  end

  def verify_fresh
    from = source
    from.verdicts = [{ check_turn_id: "t-3", verdict: "unclear",
                       anchor: { turn_id: "44444444-4444-4444-8444-444444444444", quote: "unsure" } }]
    from.save
    child = Samagotchi::VerifyFresh.start(from.id, of: "t-3", author: nil)
    [child.id, [*child.notice_lines, child.model_warning]]
  end

  def served_change_and_back
    session = source(model: "main:served")
    engine = engine_on(session)
    [%w[big], %w[small], %w[small], %w[big]].each do |ids|
      serve(*ids)
      engine.send(:follow_served!)
    end
    session.save
    [session.id, []]
  end
end
