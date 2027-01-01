# frozen_string_literal: true

require "samagotchi/session_commands"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/turn_flow"

# /llm-context: the session's own LLM context values, shown with where each
# came from, set and reset; what a switch does is in its reply.
RSpec.describe Samagotchi::SessionCommands, "/llm-context" do
  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    allow(Samagotchi::ModelSettings).to receive(:all).and_return(models)
    Samagotchi::ConfigFile.reset_warnings!
    engine.session = session
  end

  let(:models) { { "qwen3-14b" => Samagotchi::ModelSettings.new(llm_context_strategy: [:stale], llm_context_budget_tokens: 48_000) } }
  let(:registry) { Samagotchi::HostRegistry.new(hosts_config: { "beta" => { host: "beta.test", port: 2222 } }) }
  let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "beta:Qwen3-14B") }
  let(:saved) { [] }
  let(:commands) do
    described_class.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: "beta:Qwen3-14B",
                        save: ->(session) { saved << session.llm_context })
  end
  let(:body) { (1..40).map { |n| "#{n}: line #{n} of the cart" }.join("\n") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "beta:Qwen3-14B", working_directory: "/work/shop")
  end

  def chat_read(id, tool_id)
    [{ role: "model", content: "", tool_calls: [{ id: id, name: "read", arguments: { "path" => "lib/cart.rb" } }] },
     { role: "tool_response", content: "[read]\n#{body}", tool_call_id: id, tool_ids: [tool_id] }]
  end

  def run(line, confirm: true) = commands.run(line, confirm: confirm)

  # A session whose second read has an applied stale stub.
  def with_stale_stub
    session.messages = [{ role: "user", content: "go" }, *chat_read("c1", "t1"), *chat_read("c2", "t2")]
    edit = Samagotchi::LLMContextEdit.new(id: "t1", kind: :stale, note: "lib/cart.rb: superseded", by: "chi",
                                          staged_at: "x", applied_at: "x")
    Samagotchi::LLMContextEdit.store(session.messages[2], edit)
  end

  it "shows what the next turn runs under and where each value came from" do
    result = run("/llm-context")

    expect(result.status).to eq(:ok)
    expect(result.changed).to eq([])
    expect(result.output).to eq(<<~TEXT.chomp)
      llm context: stale (models: qwen3-14b)
        apply:  payoff (llm_context.apply)
        budget: 48000 tokens (models: qwen3-14b)
        cut:    window (llm_context.cut)
        this session's own: none (follows the model, its host, then llm_context.*)
    TEXT
    expect(saved).to be_empty
  end

  it "sets the session's own values, saves them, and shows them from the session" do
    result = run("/llm-context strategy stale forget apply turn_end budget 64k")

    expect(result.changed).to eq([:llm_context])
    expect(session.llm_context).to eq(Samagotchi::LLMContextOverride.new(strategy: %i[stale forget], apply: :turn_end,
                                                                         budget_tokens: 64_000))
    expect(saved).to eq([session.llm_context])
    expect(result.output).to start_with(<<~TEXT.chomp)
      llm context: stale, forget (session)
        apply:  turn_end (session)
        budget: 64000 tokens (session)
        cut:    window (llm_context.cut)
        this session's own: strategy stale, forget; apply turn_end; budget 64000
      From the next turn's start (a running turn keeps its own).
    TEXT
    expect(result.output).to include("forget_outputs joins the tool list and the system prompt (and outputs show their ids): " \
                                     "the next request re-reads the whole prompt (a full cache break).")
    expect(engine.llm_context_explained.resolved.forget?).to be(true)
    # /stats shows the same budget (/stats' snapshot feeds it).
    expect(engine.stats_snapshot[:llm_context]).to include(budget_tokens: 64_000, budget_where: "session")
  end

  describe "the cut" do
    it "is set with a budget in one line, asks nothing, and says when chi shortens old outputs" do
      session.messages = [{ role: "user", content: "go" }, *chat_read("c1", "t1")]
      result = run("/llm-context budget 200k cut budget")

      expect(session.llm_context).to eq(Samagotchi::LLMContextOverride.new(budget_tokens: 200_000, cut: :budget))
      expect(result.output).to eq(<<~TEXT.chomp)
        llm context: stale (models: qwen3-14b)
          apply:  payoff (llm_context.apply)
          budget: 200000 tokens (session)
          cut:    budget (session)
          this session's own: budget 200000; cut budget
        From the next turn's start (a running turn keeps its own).
        cut budget: chi shortens old tool outputs once the context reaches 200000 tokens, and when it wouldn't fit the model's window. Over it already, the next turn starts with that. After each cut the server reads the rest of the conversation again.
      TEXT
      expect(run("/llm-context budget 100k").output).to include("once the context reaches 100000 tokens")
      expect(run("/llm-context apply turn_end").output).not_to include("cut budget: ")
    end

    it "works as window with no budget set, and says so" do
      models.clear
      result = run("/llm-context cut budget")

      expect(result.output).to include("  cut:    budget (session); no budget is set, so as window\n",
                                       "cut budget: no budget is set, so chi shortens old tool outputs only when the next request " \
                                       "wouldn't fit the model's window. Set one with /llm-context budget 200k.")
    end

    it "says what window and off do" do
      expect(run("/llm-context cut off").output)
        .to end_with("cut off: a turn that outgrows the model's window fails, and its work is rolled back.")
      expect(run("/llm-context cut window").output)
        .to end_with("cut window: chi shortens old tool outputs only when the next request wouldn't fit the model's window.")
      expect(run("/llm-context cut sometimes").output).to include("unknown llm_context cut sometimes (window, budget, off)")
    end
  end

  it "takes none and off as values, unsets one with default, and goes back to the model's with reset" do
    run("/llm-context strategy none budget off")
    expect(engine.llm_context_explained.resolved.to_h).to include(strategy: :none, source: :session, budget_tokens: nil)

    run("/llm-context budget default")
    expect(session.llm_context).to eq(Samagotchi::LLMContextOverride.new(strategy: []))
    expect(engine.llm_context_explained.resolved.budget_tokens).to eq(48_000)

    result = run("/llm-context reset")
    expect(session.llm_context).to be_nil
    expect(result.output).to start_with("llm context: stale (models: qwen3-14b)")
    expect(engine.llm_context_explained.resolved.source).to eq(:model_setting)
  end

  it "says how many past reads turning stale on stages, and when they go in under the apply rule" do
    models.clear
    session.messages = [{ role: "user", content: "go" }, *chat_read("c1", "t1"), *chat_read("c2", "t2"), *chat_read("c3", "t3")]

    result = run("/llm-context strategy stale apply next_request")

    expect(result.output).to include("stale: 2 past reads already superseded go in as one batch under apply next_request: " \
                                     "at the next request.")
    expect(result.output).not_to include("forget_outputs")

    run("/llm-context reset --yes")
    result = run("/llm-context strategy stale apply hard_edge")

    expect(result.output).to include("stale: 2 past reads already superseded go in as one batch under apply hard_edge: " \
                                     "at a request once the prompt about to be sent reaches 95% of what the " \
                                     "context buckets count against (while only the budget is reached, small trims wait " \
                                     "until they free enough to pay for the re-read), or when a forget the model " \
                                     "asks for goes in; never at the turn's end.")
  end

  it "says hard_edge goes in as payoff does with context.status off" do
    models.clear
    session.messages = [{ role: "user", content: "go" }, *chat_read("c1", "t1"), *chat_read("c2", "t2")]
    saved = ENV.fetch("SAMAGOTCHI_CONTEXT_STATUS", nil)
    ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"

    result = run("/llm-context strategy stale apply hard_edge")

    expect(result.output).to include("goes in as one batch under apply hard_edge (context.status is off, so as payoff): " \
                                     "at the next request if what it frees pays for the re-read tail, else at the end " \
                                     "of the next turn.")
  ensure
    ENV["SAMAGOTCHI_CONTEXT_STATUS"] = saved
  end

  it "says a layer turned off sends its stubs whole again, and that nothing changed when nothing did" do
    with_stale_stub

    expect(run("/llm-context strategy stale").output).to include("(no change to what the next turn runs under)")
    expect(run("/llm-context strategy stale,forget --yes").output).to include("forget_outputs joins")
    expect(run("/llm-context strategy stale --yes").output)
      .to include("forget_outputs leaves the tool list", "Its past forget_outputs calls and their results stay in the history.")
    expect(run("/llm-context strategy none --yes").output)
      .to include("stale's 1 stub goes out whole again (a cache break from the first; the originals stay in the session, " \
                  "and turning stale back on brings the stubs back).")
  end

  # CacheConfirm: once the session has a model reply, a change that
  # restarts the prompt cache asks a person first; --yes applies it.
  describe "the confirm step" do
    before { with_stale_stub }

    def expect_asked(result, line)
      expect([result.status, result.changed, result.confirm&.line]).to eq([:ok, [], line])
      expect(result.output).to start_with("llm context: stale (models: qwen3-14b)")
      expect(result.output).to include("\nChange the LLM context?\n")
      expect(result.output).to end_with("Nothing has changed yet: send `#{line}` to apply.")
      expect([result.confirm.title, result.confirm.button]).to eq(["Change the LLM context?", "Change LLM context"])
      expect(session.llm_context).to be_nil
      expect(saved).to be_empty
    end

    it "asks before forget goes on or off (a full break), naming the size it rereads" do
      allow(engine).to receive(:cache_restart_tokens).and_return(30_000)
      result = run("/llm-context strategy stale,forget")

      expect_asked(result, "/llm-context strategy stale,forget --yes")
      expect(result.output).to include("forget_outputs joins the tool list",
                                       "The next turn starts without a prompt cache: the model reads the whole " \
                                       "conversation again (about 30k tokens).")

      session.llm_context = Samagotchi::LLMContextOverride.new(strategy: %i[stale forget])
      off = run("/llm-context reset")
      expect([off.confirm&.line, off.changed]).to eq(["/llm-context reset --yes", []])
      expect(off.output).to include("forget_outputs leaves the tool list")
    end

    it "asks before a layer with applied stubs goes off (they go out whole again)" do
      result = run("/llm-context strategy none")

      expect_asked(result, "/llm-context strategy none --yes")
      expect(result.output).to include("stale's 1 stub goes out whole again")
    end

    it "applies with --yes or -y, anywhere, reset --yes too, or for a sender that can't answer" do
      expect(run("/llm-context --yes strategy none").changed).to eq([:llm_context])
      expect(session.llm_context).to eq(Samagotchi::LLMContextOverride.new(strategy: []))
      expect(run("/llm-context reset --yes").changed).to eq([:llm_context])
      expect(session.llm_context).to be_nil
      expect(run("/llm-context strategy stale,forget -y").changed).to eq([:llm_context])
      expect(run("/llm-context reset", confirm: false).changed).to eq([:llm_context])
      expect(session.llm_context).to be_nil
    end

    it "doesn't ask where nothing breaks now: stale on, the apply rule (next_request too), the budget, no reply yet" do
      session.messages.reject! { |entry| entry[:role] == "model" }
      expect(run("/llm-context strategy none").confirm).to be_nil
      with_stale_stub
      expect(run("/llm-context strategy stale").confirm).to be_nil
      expect(run("/llm-context apply next_request").confirm).to be_nil
      expect(run("/llm-context budget 64k").confirm).to be_nil
      expect(session.llm_context).to eq(Samagotchi::LLMContextOverride.new(strategy: [:stale], apply: :next_request,
                                                                           budget_tokens: 64_000))
    end

    it "refuses a bad line before asking" do
      result = run("/llm-context strategy stale,summarize")

      expect([result.status, result.confirm]).to eq([:error, nil])
    end
  end

  it "refuses a line that isn't one, changing nothing" do
    result = run("/llm-context strategy stale,summarize")
    expect(result.status).to eq(:error)
    expect(result.output).to include("unknown llm_context strategy summarize")

    expect(run("/llm-context speed fast").output).to include("unknown /llm-context word speed", "usage: /llm-context")
    expect(run("/llm-context apply turn_end payoff").output).to include("apply takes one value")
    expect(run("/llm-context budget").output).to include("budget needs a value")
    expect(session.llm_context).to be_nil
    expect(saved).to be_empty
  end

  it "is a session command the worker runs between turns (not anytime)" do
    entry = Samagotchi::SessionCommandCatalog.builtin_registry.lookup("/llm-context strategy stale")

    expect(entry.name).to eq("/llm-context")
    expect(entry.anytime).to be(false)
    expect(Samagotchi::SessionCommandCatalog.builtin_registry.command?("/llm-contextx")).to be(false)
  end
end
