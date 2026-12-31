# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_commands"
require "samagotchi/turn_flow"
require "samagotchi/plugin/context"
require_relative "support/fake_provider_server"

# messages-edit P5: where a plugin's ctx.conversation lands, through a real
# Engine and its ChatLoop over HTTP (Engine#plugin_conversation_place): a
# hook of the running turn edits the turn's own copy (the next request
# sends the edit), after_turn and a command between turns the stored
# messages, and the places it refuses (fail closed).
RSpec.describe "A plugin's ctx.conversation in an Engine" do
  around do |example|
    FakeProviderServer.without_webmock do
      Dir.mktmpdir { |dir| Dir.chdir(dir) { example.run } }
    end
  end

  let(:server) { FakeProviderServer.start.tap { |s| s.default("/v1/models", json: { data: [] }) } }
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: { "ant" => { url: server.root_url, api: :anthropic, remote: true } })
  end
  let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "ant:claude-x").tap { |e| e.interface = :worker } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "ant:claude-x", working_directory: Dir.pwd).tap do |s|
      engine.store_model!(s)
      engine.session = s
    end
  end
  let(:ctx) do
    Samagotchi::Plugin::Context.new(bundle: "tidy", label: "plugin.rb (bundle tidy)", settings: {},
                                    host: engine.send(:plugin_host))
  end

  after { server.stop }

  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    File.write("a.txt", "hello\n")
  end

  def sse(*events) = events.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join

  def tool_use(id, name, input)
    sse({ type: "message_start", message: { id: "msg_#{id}", type: "message", role: "assistant", model: "m", content: [],
                                            usage: { input_tokens: 10, output_tokens: 1 } } },
        { type: "content_block_start", index: 0, content_block: { type: "tool_use", id: id, name: name, input: {} } },
        { type: "content_block_delta", index: 0, delta: { type: "input_json_delta", partial_json: JSON.generate(input) } },
        { type: "content_block_stop", index: 0 },
        { type: "message_delta", delta: { stop_reason: "tool_use" }, usage: { output_tokens: 5 } },
        { type: "message_stop" })
  end

  def text_reply = FakeProviderServer.fixture("text_stream.hand-written.sse", api: "anthropic")

  def requests = server.requests.select { |r| r.path == "/v1/messages" }

  def tool_use_ids(body)
    body["messages"].flat_map { |m| Array(m["content"]).select { |b| b.is_a?(Hash) && b["type"] == "tool_use" }.map { |b| b["id"] } }
  end

  # A hook as a plugin's runs: ctx's helpers act as the event's.
  def on(event, &)
    engine.register_hook(event) { |payload| ctx.with_event(payload) { yield(payload) } }
  end

  def two_reads
    server.enqueue("/v1/messages", sse: tool_use("toolu_1", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: tool_use("toolu_2", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: text_reply)
  end

  it "from a hook of the running turn drops an earlier step: the next request leaves it out, the turn keeps the edit" do
    session
    two_reads
    done = nil
    calls = 0
    on(:after_tool_call) do |_event|
      next unless (calls += 1) == 2

      done = ctx.conversation.edit([{ op: :drop, refs: ["step:t1"] }], note: "repeated call")
    end
    events = []

    engine.run_turn(session, "go", on_event: ->(event) { events << event })

    expect(done.stored).to eq(["step:t1"])
    expect(tool_use_ids(requests[1].json)).to eq(["toolu_1"])
    expect(tool_use_ids(requests[2].json)).to eq(["toolu_2"])
    step = session.messages.index { |m| m[:role].to_s == "tool_response" && Array(m[:tool_ids]).include?("t1") }
    expect(Samagotchi::LLMContextEdit.on(session.messages[step])["t1"]).to have_attributes(kind: :drop, by: "plugin:tidy")
    expect(events.select { |event| event[:type] == :llm_context_edited }.size).to eq(1)
  end

  # payoff holds the forget (it frees less than it makes the server read
  # again); at the turn's end nothing of the outputs would be left.
  it "asks for a hook's drop of the outputs the agent's staged forget left" do
    with_env("SAMAGOTCHI_LLM_CONTEXT_STRATEGY" => "forget", "SAMAGOTCHI_LLM_CONTEXT_APPLY" => "payoff") do
      output = (1..2000).map { |n| "line #{n} of the log" }.join("\n")
      session.messages = [{ role: "system", content: "base" }, { role: "user", content: "look" }] + (1..8).flat_map do |n|
        [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: "execute", arguments: { "command" => "log #{n}" } }] },
         { role: "tool_response", content: "[execute]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }]
      end + [{ role: "model", content: "Seen." }]
      server.enqueue("/v1/messages", sse: tool_use("toolu_1", "forget_outputs", { steps: %w[t1 t2 t3 t4], note: "read" }))
      server.enqueue("/v1/messages", sse: text_reply)
      rules = []
      engine.set_question_sync_handler do |pending|
        rules << pending.dig(:approval, :rule)
        { selected: [pending[:options].last], selected_indices: [pending[:options].size - 1] }
      end
      done = nil
      on(:after_tool_call) { |_| done = ctx.conversation.edit([{ op: :drop, refs: %w[step:t5 step:t6 step:t7 step:t8] }], note: "old logs") }

      engine.run_turn(session, "go")

      forgot = session.messages.reverse.find { |m| m[:role].to_s == "tool_response" }[:content]
      expect(forgot).to include("staged until the turn ends")
      expect(rules).to eq(["llm-context-wipe"])
      expect(done.stored).to eq([])
    end
  end

  it "from after_turn edits the stored messages the turn kept, and leaves the answer's entry as it was" do
    session
    two_reads
    answer = nil
    on(:after_turn) do |_event|
      answer = session.messages.last
      ctx.conversation.edit([{ op: :drop, refs: ["step:t1"] }], note: "repeated call")
    end

    engine.run_turn(session, "go")

    expect(session.messages.last).to equal(answer)
    step = session.messages.index { |m| Array(m[:tool_ids]).include?("t1") }
    expect(Samagotchi::LLMContextEdit.on(session.messages[step])["t1"]).to have_attributes(kind: :drop)
  end

  it "counts the after_turn edits of one turn in that turn's wipe tally, and a command between turns on its own" do
    session
    two_reads
    seen = []
    on(:after_turn) do |_event|
      place = engine.plugin_conversation_place(true)
      seen << place.tally
      seen << ctx.conversation.edit([{ op: :drop, refs: ["step:t1"] }], note: "first").batch
      seen << engine.plugin_conversation_place(true).tally
    end

    engine.run_turn(session, "go")

    turn_tally = engine.instance_variable_get(:@tool_host).llm_context_turn.tally
    expect(seen[0]).to equal(turn_tally)
    expect(seen[2]).to equal(turn_tally)
    expect(turn_tally.batches).to include(seen[1])
    expect(engine.plugin_conversation_place(false).tally).not_to equal(turn_tally)
  end

  it "keeps another hook's display and refs of the answer when an after_turn edit copies the answer's entry" do
    session
    server.enqueue("/v1/messages", sse: text_reply)
    engine.register_hook(:after_turn) do |event|
      event[:present].call { |text| "**#{text}**" }
      event[:refs].call(match: "Hello", kind: "issue", target: { id: "H-1" },
                        actions: [{ id: "open", label: "Open", url: "https://issues.test/H-1" }])
    end
    on(:after_turn) do |_event|
      answer = ctx.conversation.entries(kind: :answer).last
      ctx.conversation.edit([{ op: :replace, ref: answer.ref, text: "short" }], note: "trim")
    end

    engine.run_turn(session, "go")

    last = session.messages.last
    expect(Samagotchi::LLMContextEdit.saved_in?([last])).to be(true)
    expect(last).to include(Samagotchi::AnswerDisplay::KEY => "**Hello! How can I help you today?**")
    expect(Array(last[Samagotchi::AnswerRefs::KEY]).size).to eq(1)
  end

  it "refuses before the loop's turn started, from a thread of its own, and in a participant's turn" do
    session
    server.enqueue("/v1/messages", sse: text_reply)
    errors = []
    on(:before_turn) do |_event|
      ctx.conversation.entries
    rescue Samagotchi::Plugin::ConversationError => e
      errors << e.message
    end
    engine.run_turn(session, "go")
    expect(errors).to eq([Samagotchi::Plugin::Conversation::WORDS[:not_started]])

    expect { ctx.conversation.entries }.to raise_error(Samagotchi::Plugin::ConversationError, /not from a thread of its own/)

    context = instance_double(Samagotchi::TurnContext, participant?: true)
    allow(engine).to receive(:turn_context).and_return(context)
    allow(engine.instance_variable_get(:@turn_state)).to receive(:phase).and_return(:turn)
    expect(engine.plugin_conversation_place(true)).to eq(:participant)
  end

  it "from a command between turns edits the stored messages: the worker saves them and a rollback past it is closed" do
    session
    two_reads
    engine.run_turn(session, "go")
    turn_flow = Samagotchi::TurnFlow.new(engine: engine)
    engine.command_registry.register("/tidy", "tidy", source: "tidy") do |_args|
      ctx.as_command do
        rows = ctx.conversation.entries(kind: :step)
        ctx.conversation.edit([{ op: :drop, refs: [rows.first.ref] }], note: "tidy").batch
      end
    end
    commands = Samagotchi::SessionCommands.new(engine: engine, turn_flow: turn_flow, default_model: nil,
                                               registry: engine.command_registry)
    expect(turn_flow).to receive(:note_conversation_changed)

    result = commands.run("/tidy")

    expect(result).to have_attributes(status: :ok, changed: [:messages])
    expect(result.output).to match(/\Ab[0-9a-f]{4}\z/)
    expect(Samagotchi::LLMContextEdit.saved_in?(session.messages)).to be(true)
  end

  # R2-F3: a plugin's batch on the stored messages gets the same ✂ row as
  # one in a turn (LLMContextNotice), between turns, with the cost words.
  it "announces a ✂ row between turns for a command's edit and its restore, and for an after_turn edit" do
    session
    two_reads
    rows = []
    engine.subscribe(observer: ->(event) { rows << event if event[:type] == :llm_context_edited })
    on(:after_turn) { |_event| ctx.conversation.edit([{ op: :drop, refs: ["step:t1"] }], note: "repeated call") }
    engine.run_turn(session, "go", on_event: ->(_event) {})
    expect(rows.size).to eq(1)
    expect(rows.last).to include(between_turns: true, moment: "turn_end", batches: [include(kind: "drop", by: "plugin:tidy")])
    expect(rows.last[:text]).to start_with("✂ tidy dropped 1 step · frees ~")
    expect(rows.last[:text]).to include(". The next turn reads what comes after the first change again (about ")

    batch = nil
    engine.command_registry.register("/tidy", "tidy", source: "tidy") do |args|
      ctx.as_command do
        if args.to_s.strip == "back"
          ctx.conversation.restore(batch).restored.join(",")
        else
          batch = ctx.conversation.edit([{ op: :drop, refs: ["step:t2"] }], note: "tidy").batch
        end
      end
    end
    commands = Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                               default_model: nil, registry: engine.command_registry)
    commands.run("/tidy")
    expect(rows.size).to eq(2)
    expect(rows.last[:text]).to start_with("✂ tidy dropped 1 step · frees ~")

    commands.run("/tidy back")
    expect(rows.size).to eq(3)
    expect(rows.last).to include(between_turns: true, groups: [include(kind: "restore", by: "plugin:tidy")])
    expect(rows.last[:text]).to start_with("✂ tidy restored 1 step. The next turn reads what comes after the first change again")
  end

  # A command between turns reads the stored list, then commits a copy: a
  # turn that ran meanwhile (a card the command waits on can outlast one;
  # anytime and panel commands run on their own threads) must not be put
  # back to the list from before it.
  describe "a turn that ran between the call's read and its commit" do
    before do
      session
      two_reads
      engine.run_turn(session, "go")
    end

    it "refuses the edit after a card the user answered once the turn was over, keeps the turn, saves nothing" do
      server.enqueue("/v1/messages", sse: text_reply)
      allow(engine.instance_variable_get(:@guardrail_wiring)).to receive(:request_approval) do |verdict, _turn|
        engine.run_turn(session, "and now?")
        verdict.settle!(:allow, decided_by: "user").tap { verdict.scope = "once" }
      end

      expect do
        ctx.as_command do
          user = ctx.conversation.entries(kind: :message).first
          ctx.conversation.edit([{ op: :replace, ref: user.ref, text: "[redacted]" }], note: "redact")
        end
      end.to raise_error(Samagotchi::Plugin::ConversationError, Samagotchi::Plugin::Conversation::WORDS[:changed])

      expect(session.messages.map { |m| m[:content].to_s }).to include("and now?")
      expect(Samagotchi::LLMContextEdit.saved_in?(session.messages)).to be(false)
    end

    it "refuses an edit with no card when a turn ran after the read" do
      server.enqueue("/v1/messages", sse: text_reply)
      place = engine.plugin_conversation_place(false)
      engine.run_turn(session, "and now?")

      expect do
        Samagotchi::LLMContextPlugin.edit(place, [{ op: :drop, refs: ["step:t1"] }], note: "tidy", actor: "plugin:tidy")
      end.to raise_error(Samagotchi::Plugin::ConversationError, Samagotchi::Plugin::Conversation::WORDS[:changed])
      expect(session.messages.map { |m| m[:content].to_s }).to include("and now?")
      expect(Samagotchi::LLMContextEdit.saved_in?(session.messages)).to be(false)
    end

    it "refuses an edit whose commit comes while a turn runs" do
      place = engine.plugin_conversation_place(false)
      allow(engine.instance_variable_get(:@turn_state)).to receive(:running?).and_return(true)

      expect do
        Samagotchi::LLMContextPlugin.edit(place, [{ op: :drop, refs: ["step:t1"] }], note: "tidy", actor: "plugin:tidy")
      end.to raise_error(Samagotchi::Plugin::ConversationError, Samagotchi::Plugin::Conversation::WORDS[:changed])
      expect(Samagotchi::LLMContextEdit.saved_in?(session.messages)).to be(false)
    end
  end

  it "refuses a service's start block that a command's first value starts: a service is no command" do
    session
    service = Samagotchi::Plugin::Service.new("tidy:svc") do
      ctx.conversation.entries
    rescue Samagotchi::Plugin::ConversationError => e
      e.message
    end
    at_start = after = nil

    ctx.as_command do
      at_start = service.value
      after = ctx.conversation.entries
    end

    expect(at_start).to eq(Samagotchi::Plugin::Conversation::WORDS[:own_thread])
    expect(after).to all(be_a(Samagotchi::LLMContextPlugin::Row))
  end

  it "refuses a command beside a real running turn, from the command's own thread" do
    session
    server.enqueue("/v1/messages", sse: text_reply)
    started = Queue.new
    go_on = Queue.new
    engine.register_hook(:before_generation) do |_event|
      started << true
      go_on.pop
    end
    turn = Thread.new { engine.run_turn(session, "go") }
    started.pop

    error = begin
      ctx.as_command { ctx.conversation.entries }
    rescue Samagotchi::Plugin::ConversationError => e
      e.message
    end
    go_on << true
    join!(turn, "the turn")

    expect(error).to eq(Samagotchi::Plugin::Conversation::WORDS[:turn_runs])
  end

  it "refuses every call in a real participant's turn, its hooks' and after its end" do
    session
    server.enqueue("/v1/messages", sse: tool_use("toolu_1", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: text_reply)
    errors = []
    %i[after_tool_call before_generation after_turn].each do |name|
      on(name) do |_event|
        ctx.conversation.entries
      rescue Samagotchi::Plugin::ConversationError => e
        errors << [name, e.message]
      end
    end

    engine.run_turn(session, "go", origin: Samagotchi::TurnOrigin.new(author: "p:p_0123abcd"))

    words = Samagotchi::Plugin::Conversation::WORDS[:participant]
    expect(errors.map(&:first).uniq).to contain_exactly(:after_tool_call, :before_generation, :after_turn)
    expect(errors.map(&:last).uniq).to eq([words])
  end

  it "refuses a thread a hook started (a thread of its own)" do
    session
    server.enqueue("/v1/messages", sse: text_reply)
    error = nil
    on(:after_turn) do |_event|
      thread = Thread.new do
        ctx.conversation.entries
      rescue Samagotchi::Plugin::ConversationError => e
        error = e.message
      end
      join!(thread, "the hook's thread")
    end

    engine.run_turn(session, "go")

    expect(error).to eq(Samagotchi::Plugin::Conversation::WORDS[:own_thread])
  end

  it "refuses a command beside a running turn (its end would overwrite the stored messages)" do
    session
    allow(engine.instance_variable_get(:@turn_state)).to receive(:phase).and_return(:beside)
    expect { ctx.as_command { ctx.conversation.entries } }.to raise_error(Samagotchi::Plugin::ConversationError, /a turn runs/)
  end

  it "asks the user's card from a hook before it changes the user's message, and a Deny changes nothing" do
    session
    server.enqueue("/v1/messages", sse: tool_use("toolu_1", "read", { path: "a.txt" }))
    server.enqueue("/v1/messages", sse: text_reply)
    asked = []
    allow(engine.instance_variable_get(:@guardrail_wiring)).to receive(:request_approval) do |verdict, _turn|
      asked << verdict
      verdict.settle!(:deny, decided_by: "user", note: "The user denied it.")
    end
    done = nil
    on(:after_tool_call) do |_event|
      user = ctx.conversation.entries(kind: :message).first
      done = ctx.conversation.edit([{ op: :replace, ref: user.ref, text: "[redacted]" }], note: "redact")
    end

    engine.run_turn(session, "my key is sk-1")

    expect(asked.map(&:rule)).to eq(["llm-context-edit"])
    expect(done.stored).to be_empty
    expect(requests.last.json["messages"].first["content"].to_s).to include("sk-1")
  end
end
