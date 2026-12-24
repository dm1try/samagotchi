# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/llm_context_forget"
require "samagotchi/llm_context_batch"
require "samagotchi/llm_context_strategy"
require "samagotchi/llm_context_listing"
require "samagotchi/prompt"
require "samagotchi/tools/builtin_calls"
require "samagotchi/kernel_loop"
require "samagotchi/llm/chat_loop"
require_relative "support/fake_chat_adapter"
require_relative "support/test_kernel"

# messages-edit P3 (~/.claude/plans/messages-edit.md): the agent's tool
# grows. forget_outputs forgets whole steps and old answers in one batch
# with one note, lists its context, answers a dry run, restores a batch, and
# asks the user before a wipe of more than half of what the turn sent at
# its first forget (LLMContextBatch::Guard).
RSpec.describe Samagotchi::LLMContextForget do
  let(:dir) { Dir.mktmpdir("chi-forget-entries") }
  let(:now) { "2026-12-15T10:00:00.000Z" }
  let(:log) { (1..30).map { |n| "make: line #{n} of the failed build" }.join("\n") }

  after { FileUtils.remove_entry(dir) }

  def step(n, name, args, output)
    [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: name, arguments: args }] },
     { role: "tool_response", content: "[#{name}]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }]
  end

  ANSWER_ONE = "The build fails at the linker: libfoo is missing (checked three ways)."
  ANSWER_TWO = "Fixed: the Makefile now links libfoo."

  # Turn 1: three failed builds and an answer; turn 2: a read and an
  # answer; turn 3: four steps, then the forget call (step 9).
  def conversation
    [{ role: "system", content: "base" }, { role: "user", content: "fix the build" },
     *step(1, "execute", { "command" => "make" }, log),
     *step(2, "execute", { "command" => "make all" }, log),
     *step(3, "execute", { "command" => "make -B" }, log),
     { role: "model", content: ANSWER_ONE },
     { role: "user", content: "try again" },
     *step(4, "read", { "path" => File.join(dir, "Makefile") }, log),
     { role: "model", content: ANSWER_TWO },
     { role: "user", content: "now the docs" },
     *step(5, "execute", { "command" => "ls docs" }, log),
     *step(6, "execute", { "command" => "ls doc" }, log),
     *step(7, "execute", { "command" => "ls man" }, log),
     *step(8, "execute", { "command" => "ls -R" }, log),
     { role: "model", content: "", tool_calls: [{ id: "c9", name: "forget_outputs", arguments: {} }] }]
  end

  def llm_context(rule = :next_request)
    Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget], source: :config,
                                                 apply: rule, protect_steps: 3)
  end

  def forget(entries, args, resolved = llm_context, guard: nil, turn: nil, turn_context: nil, pinned: nil)
    turn ||= described_class::Turn.new(conversation: entries, context: nil)
    apply = lambda do
      Samagotchi::LLMContextApply.run!(entries, layers: resolved.active_layers, rule: resolved.apply, moment: :request,
                                                protect_steps: resolved.protect_steps, root: dir, now: now)
    end
    call = Samagotchi::Tools::BuiltinCalls.build("forget_outputs", args)
    described_class.call(turn, call, llm_context: resolved, apply: apply, root: dir, now: now, guard: guard,
                                     turn_context: turn_context, pinned: pinned)
  end

  # What the next request sends: the view, left-out entries skipped.
  def sent(entries) = Samagotchi::Prompt.sent(Samagotchi::LLMContextView.new(strategy: %i[stale forget]).messages(entries))

  def answer_ref(entries, text) = Samagotchi::LLMContextRefs.entry_ref(entries, entries.index { |e| e[:content] == text })

  describe "steps" do
    it "forgets three failed steps: the first keeps its call with the note, nothing of the other two is sent" do
      entries = conversation

      result = forget(entries, { "steps" => %w[t1 t2 t3], "note" => "make fails: libfoo missing (VERIFIED). NEXT: Makefile" })

      expect(result).to match(/\Aforgot 3 steps \((b\h{4})\) · frees ~[\d.]+k? tokens\napplied: the next request sends it; it reads [\d.]+k? again\z/)
      request = sent(entries)
      contents = request.map { |entry| entry[:content].to_s }
      expect(request.count { |entry| Array(entry[:tool_calls]).any? { |call| call[:name] == "execute" && call[:arguments]["command"].start_with?("make") } }).to eq(1)
      expect(contents).to include("[execute] [#t1] (forgotten) make fails: libfoo missing (VERIFIED). NEXT: Makefile [restore: t1] · 2 more steps left out")
      expect(contents.join).not_to include("[#t2]", "[#t3]")
      expect(request.flat_map { |entry| Array(entry[:tool_calls]) }.map { |call| call[:id] }).not_to include("c2", "c3")
    end

    it "takes a bare id, a step: ref or a step: ref in ids alike, and a step's own output goes with it" do
      entries = conversation

      forget(entries, { "ids" => %w[step:t1 t1], "steps" => ["step:t2"], "note" => "failed builds" })

      batches = [entries[2], entries[3], entries[4], entries[5]].flat_map { |e| Samagotchi::LLMContextEdit.on(e).values }.map(&:batch)
      expect(batches.uniq.size).to eq(1)
      expect(Samagotchi::LLMContextEdit.on(entries[2])).to be_empty # the first step keeps its call
      expect(Samagotchi::LLMContextEdit.on(entries[4]).keys).to eq(["self"])
    end

    it "refuses an answer's ref or a batch id passed in steps, naming the right parameter" do
      entries = conversation
      ref = answer_ref(entries, ANSWER_ONE)

      result = forget(entries, { "steps" => [ref, "b3f9a"], "note" => "old" })

      not_a_step = "not a step: steps takes an output's id (t41) or step:t41; pass an answer's ref (#57:3fa2) in ids"
      expect(result).to eq("nothing forgotten\nnot done:\n- #{ref}: #{not_a_step}\n- b3f9a: #{not_a_step}")
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
    end

    it "does not apply the small-output rule to a step" do
      entries = conversation
      entries[3][:content] = "[execute]\nError: no rule"

      result = forget(entries, { "steps" => ["t1"], "note" => "a failed make" })

      expect(result).to start_with("forgot 1 step (b")
    end

    it "is staged under the payoff rule when it frees less than the tail it makes the server read again" do
      entries = conversation

      result = forget(entries, { "steps" => ["t1"], "note" => "a failed make" }, llm_context(:payoff))

      expect(result).to match(/\Aforgot 1 step \(b\h{4}\) · frees ~[\d.]+k? tokens\nstaged until the turn ends: now it would read [\d.]+k again\z/)
      expect(Samagotchi::LLMContextEdit.on(entries[3])["t1"]).not_to be_applied
    end

    it "refuses a step of the last protect_steps steps, a pinned one, one with a read the rule keeps, one already edited" do
      entries = conversation
      Samagotchi::LLMContextEdit.store(entries[5], Samagotchi::LLMContextEdit.new(
        id: "t2", kind: :drop, note: "", by: "user", staged_at: now, applied_at: now
      ))
      Samagotchi::LLMContextEdit.store(entries[7], Samagotchi::LLMContextEdit.new(
        id: "t3", kind: :stale, note: "old", by: "chi", staged_at: now, applied_at: now
      ))

      result = forget(entries, { "steps" => %w[t2 t3 t1 t7 t9], "note" => "noise" }, pinned: ->(_) { Set["t1"] })

      expect(result).to include("- step:t2: dropped by the user", "- step:t3: already forgotten or stubbed",
                                "- step:t1: pinned by the user: it stays in your context",
                                "- step:t7: from your last 3 steps; you may still need it, forget it later",
                                "- step:t9: no output with that id in context")
      expect(result).to start_with("nothing forgotten")
    end

    it "refuses a step whose read a recent edit keeps, in the step's words" do
      entries = conversation
      makefile = File.join(dir, "Makefile")
      entries[-1] = step(10, "edit", { "path" => makefile, "old_text" => "a", "new_text" => "b" }, "edited")[0]
      entries.insert(-1, step(10, "edit", { "path" => makefile, "old_text" => "a", "new_text" => "b" }, "edited")[1])
      entries << { role: "model", content: "", tool_calls: [{ id: "c11", name: "forget_outputs", arguments: {} }] }
      resolved = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget],
                                                              source: :config, apply: :next_request, protect_steps: 2)

      result = forget(entries, { "steps" => ["t4"], "note" => "the Makefile read" }, resolved)

      expect(result).to include("- step:t4: it holds a read of a file you edited in your last 2 steps; forget that " \
                                "output with keep (the lines you edit against) or forget the step later")
    end
  end

  describe "answers" do
    it "forgets an old answer: one stub line in its place" do
      entries = conversation
      ref = answer_ref(entries, ANSWER_ONE)

      result = forget(entries, { "ids" => [ref], "note" => "told the user: the linker misses libfoo" })

      expect(result).to start_with("forgot 1 answer (b")
      request = sent(entries)
      expect(request.map { |entry| entry[:content] }).to include("(forgotten) told the user: the linker misses libfoo")
      expect(request.map { |entry| entry[:content] }).not_to include(ANSWER_ONE)
      expect(request.size).to eq(entries.size)
    end

    it "refuses the last answer, a user message and a ref that no longer fits, each in its words" do
      entries = conversation
      user = Samagotchi::LLMContextRefs.entry_ref(entries, 9)

      result = forget(entries, { "ids" => [answer_ref(entries, ANSWER_TWO), user, "#12:0000"], "note" => "old" })

      expect(result).to eq(<<~TEXT.chomp)
        nothing forgotten
        not done:
        - #{answer_ref(entries, ANSWER_TWO)}: your last answer: it stays
        - #{user}: not yours: the user's messages and notes stay (forget your own outputs, steps and old answers)
        - #12:0000: the conversation changed: list again
      TEXT
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
    end
  end

  describe "restore" do
    it "brings a batch of steps and an answer back by its id" do
      entries = conversation
      result = forget(entries, { "steps" => %w[t1 t2], "ids" => [answer_ref(entries, ANSWER_ONE)], "note" => "noise" })
      batch = result[/\(b\h{4}\)/][1..-2]

      restored = forget(entries, { "restore" => [batch] })

      expect(restored).to start_with("restored #{batch} (2 steps and 1 answer): the next request sends it whole again")
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
      expect(sent(entries).map { |entry| entry[:content] }).to include(ANSWER_ONE)
    end

    it "takes nothing off on a dry run" do
      entries = conversation
      batch = forget(entries, { "steps" => %w[t1 t2], "note" => "noise" })[/\(b\h{4}\)/][1..-2]

      answer = forget(entries, { "restore" => [batch], "dry_run" => true })

      expect(answer).to eq("dry run, nothing saved: would restore #{batch} (2 steps)")
      expect(Samagotchi::LLMContextEdit.on(entries[5])["t2"].batch).to eq(batch)
    end

    it "names what a dry run would restore beside what it would forget" do
      entries = conversation
      batch = forget(entries, { "steps" => %w[t1 t2], "note" => "noise" })[/\(b\h{4}\)/][1..-2]

      answer = forget(entries, { "steps" => ["t3"], "restore" => [batch], "dry_run" => true, "note" => "noise" })

      expect(answer).to match(/\Adry run, nothing saved: would forget 1 step · .*\nwould restore #{batch} \(2 steps\)\z/)
      expect(Samagotchi::LLMContextEdit.on(entries[5])["t2"].batch).to eq(batch)
      expect(Samagotchi::LLMContextEdit.on(entries[7])).to be_empty
    end

    it "refuses to restore the user's drop by its batch id, and an edit not its own" do
      entries = conversation
      result = Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t2"])], note: "mine"
      ), actor: "user", now: now)
      other = Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: ["t5"])], note: "chi's"
      ), actor: "chi", now: now)

      answer = forget(entries, { "restore" => [result.batch_id, other.batch_id, "b0000"] })

      expect(answer).to eq("not done:\n- #{result.batch_id}: dropped by the user\n- #{other.batch_id}: not forgotten\n" \
                           "- b0000: not forgotten")
      expect(Samagotchi::LLMContextEdit.on(entries[5])["t2"].kind).to eq(:drop)
    end

    it "brings the whole batch back for the id its stub names, and names the batch" do
      entries = conversation
      batch = forget(entries, { "steps" => %w[t1 t2 t3], "note" => "noise" })[/\(b\h{4}\)/][1..-2]

      restored = forget(entries, { "restore" => ["t1"] })

      expect(restored).to start_with("restored #{batch} (3 steps): the next request sends it whole again")
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
      expect(sent(entries).flat_map { |entry| Array(entry[:tool_calls]) }.map { |call| call[:id] }).to include("c1", "c2", "c3")
    end
  end

  describe "list and dry_run" do
    it "lists outputs, step calls and old answers with refs, the biggest first, never their texts" do
      entries = conversation

      text = forget(entries, { "list" => true })

      lines = text.lines(chomp: true)
      expect(lines[0]).to match(/\Acontext: [\d.]+k tokens sent · 9 steps · 3 turns\z/)
      expect(lines[1]).to match(/\Aturn 3 · [\d.]+k?    turn 1 · [\d.]+k?    turn 2 · [\d.]+k?\z/)
      expect(lines).to include(a_string_matching(/\At1 · output · turn 1 · 8 steps ago · [\d.]+ tokens · tail [\d.]+k · sent\z/))
      expect(lines).to include(a_string_matching(/\Astep:t1 · step · turn 1 · 8 steps ago · \d+ tokens · tail [\d.]+k · sent\z/))
      expect(lines).to include(a_string_matching(/\A#{Regexp.escape(answer_ref(entries, ANSWER_ONE))} · answer · turn 1 · /))
      expect(text).not_to include(answer_ref(entries, ANSWER_TWO), "make: line", ANSWER_ONE)
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
    end

    it "lists one turn, at most the limit, and names an edit's state and batch" do
      entries = conversation
      forget(entries, { "steps" => ["t1"], "note" => "noise" })

      text = Samagotchi::LLMContextListing.call(entries, layers: %i[stale forget], turn: 1, limit: 2)

      lines = text.lines(chomp: true)
      expect(lines.size).to eq(4)
      expect(lines.last).to match(/\A… \d+ more \(the biggest are listed\)\z/)
      all = Samagotchi::LLMContextListing.call(entries, layers: %i[stale forget], turn: 1)
      expect(all).to match(/^t1 · output · .* · forgotten \(b\h{4}\)$/)
      expect(all.lines.grep(/ turn 2 /)).to be_empty
    end

    it "answers a dry run with what it would forget and cost, and saves nothing" do
      entries = conversation

      result = forget(entries, { "steps" => %w[t1 t2], "dry_run" => true, "note" => "noise" })

      expect(result).to match(/\Adry run, nothing saved: would forget 2 steps · frees ~[\d.]+k? tokens · now it would read [\d.]+k again\z/)
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
    end
  end

  describe "the big-wipe card (rule llm-context-wipe)" do
    let(:asked) { [] }
    let(:wipe) { { "steps" => %w[t1 t2 t3 t4 t5], "ids" => [answer_ref(conversation, ANSWER_ONE)], "note" => "phase 1 done" } }

    def guard(decision: :allow, interface: :worker, delegate: false)
      session = Struct.new(:delegate, :working_directory) { def delegate? = delegate }.new(delegate, dir)
      Samagotchi::LLMContextBatch::Guard.new(
        approve: lambda do |verdict, _turn|
          asked << verdict
          decision == :allow ? verdict.settle!(:allow) : verdict.settle!(:deny, note: "The user declined this call.")
        end,
        session: -> { session }, interface: -> { interface }
      )
    end

    it "asks once only, fresh, with the cost, before it saves; Allow saves" do
      entries = conversation

      result = forget(entries, wipe, guard: guard)

      expect(asked.size).to eq(1)
      verdict = asked.first
      expect(verdict).to have_attributes(rule: "llm-context-wipe", scopes: %w[once], source: "chi")
      expect(verdict.fresh_ask?).to be(true)
      expect(verdict.reason).to match(/\AThe agent wants to forget more than half of what this turn sent at its first forget: 5 steps and 1 answer from turns 1–3\. Its note: "phase 1 done"\. Frees about [\d.]+k tokens\. The next request reads what comes after the first change again \(about [\d.]+k? tokens\)\.\z/)
      expect(result).to start_with("forgot 5 steps and 1 answer (b")
    end

    it "saves nothing after a Deny, and says so after the deny text" do
      entries = conversation

      result = forget(entries, wipe, guard: guard(decision: :deny))

      expect(result).to start_with("The user declined this call.").and end_with(" Nothing was forgotten.")
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
    end

    it "asks the user's card through the Engine's real approval road, and a Deny there saves nothing" do
      require "samagotchi/engine"
      engine = Samagotchi::Engine.new(client: instance_double(Samagotchi::Client))
      engine.interface = :worker
      entries = conversation
      result = nil

      thread = Thread.new { result = forget(entries, wipe, guard: engine.instance_variable_get(:@tool_host).services.edit_guard) }
      wait_for("the wipe card", interval: 0.005) { engine.pending_question }
      pending = engine.pending_question
      expect(pending).to have_attributes(kind: "approval", user_only: true, effects: %w[permit deny])
      expect(pending.approval).to include(rule: "llm-context-wipe", scopes: %w[once])
      engine.answer_question(id: pending.id, selected: [pending.options[pending.effects.index("deny")]])
      join!(thread, "the wipe card")

      expect(result).to end_with("Nothing was forgotten.")
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
    end

    it "counts the turn's earlier forgets too: two calls can't slip past it" do
      entries = conversation
      turn = described_class::Turn.new(conversation: entries, context: nil)
      seat = guard

      forget(entries, { "steps" => %w[t1 t2], "note" => "first half" }, guard: seat, turn: turn)
      expect(asked).to be_empty
      forget(entries, { "steps" => %w[t3 t4 t5], "ids" => [answer_ref(entries, ANSWER_ONE)], "note" => "the rest" },
             guard: seat, turn: described_class::Turn.new(conversation: entries, context: nil, tally: turn.tally))

      expect(asked.size).to eq(1)
    end

    it "does not count a restored batch carried into a Continue" do
      entries = conversation
      turn = described_class::Turn.new(conversation: entries, context: nil)
      seat = guard
      first = forget(entries, { "steps" => %w[t1 t2], "note" => "first half" }, guard: seat, turn: turn)
      batch = first[/\((b\h{4})\)/, 1]

      expect(asked).to be_empty
      forget(entries, { "restore" => [batch] }, guard: seat, turn: turn)
      forget(entries, { "steps" => ["t3"], "note" => "one more step" },
             guard: seat, turn: described_class::Turn.new(conversation: entries, context: nil, tally: turn.tally))

      expect(asked).to be_empty
    end

    it "starts a new tally on a normal turn after a step-limit Continue offer" do
      entries = conversation
      seat = guard
      first = described_class::Turn.new(conversation: entries, context: nil)

      forget(entries, { "steps" => %w[t1 t2], "note" => "first half" }, guard: seat, turn: first)
      forget(entries, { "steps" => %w[t3 t4 t5], "ids" => [answer_ref(entries, ANSWER_ONE)], "note" => "the rest" },
             guard: seat, turn: described_class::Turn.new(conversation: entries, context: nil))

      expect(asked).to be_empty
    end

    it "is refused where nobody can be asked: a delegate's session, a one-turn run, a participant's turn" do
      participant = Struct.new(:participant) { def participant? = participant }.new(true)
      {
        guard(delegate: true) => [nil, "a delegate's session has nobody to ask"],
        guard(interface: :non_interactive) => [nil, "a one-turn run has nobody to ask"],
        guard => [participant, "a participant's turn can't ask the owner"]
      }.each do |seat, (turn_context, where)|
        entries = conversation
        result = forget(entries, wipe, guard: seat, turn_context: turn_context)
        expect(result).to eq("not done: it would stop sending more than half of what this turn sent at its first forget, and " \
                             "#{where}; nothing was forgotten; forget less in one call")
        expect(entries.none? { |entry| entry[:edits] }).to be(true)
      end
      expect(asked).to be_empty
    end

    it "lets a forget of less than half through without a card" do
      result = forget(conversation, { "steps" => ["t1"], "note" => "noise" }, guard: guard)

      expect(asked).to be_empty
      expect(result).to start_with("forgot 1 step (b")
    end

    it "is asked through the kernel's seat in a turn: the model reads the Deny, nothing is forgotten" do
      adapter = FakeChatAdapter.new(FakeChatAdapter.tools(["a", "execute", { "command" => "seq 1 400" }]),
                                    FakeChatAdapter.tools(["b", "forget_outputs", { "ids" => ["t1"], "note" => "a count" }]),
                                    FakeChatAdapter.text("Done."))
      kernel = test_kernel(edit_guard: guard(decision: :deny))
      chat = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter)
      resolved = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget],
                                                              source: :config, apply: :next_request, protect_steps: 0)
      context = run_context(tools: Samagotchi::Tools::Builtins.default,
                            settings: Samagotchi::LLM::TurnSettings.none.with(llm_context: resolved))

      chat.complete(messages: [{ role: "system", content: "base" }, { role: "user", content: "go" }], max_iterations: 5,
                    on_stream_event: ->(_event) {}, context: context)

      expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
      last = adapter.requests.last[:messages]
      expect(last.find { |message| message[:tool_call_id] == "b" }[:content])
        .to end_with("Do not retry it or reach the same result another way; ask the user how to proceed. " \
                     "Nothing was forgotten.")
      expect(last.find { |message| message[:tool_call_id] == "a" }[:content]).to include("400")
    end

    it "is a rule only the user answers: never a parent agent, never System 1" do
      expect(Samagotchi::Guardrails::Verdict::PROTECTED_RULES).to include("llm-context-wipe")
      require "samagotchi/system_one/self_protect"
      expect(Samagotchi::SystemOne::SelfProtect::NEVER_AUTO).to include("llm-context-wipe")
    end
  end
end

RSpec.describe Samagotchi::Tools::ForgetOutputs do
  it "reads steps, entry refs, batch ids, list and dry_run in every form" do
    request = described_class.parse({ ids: '["t41", "#31:9c1e", "step:t52", "12:abcd"]', steps: ["t53", "step: t55"],
                                      restore: "b3f9a, t9 and step:t60 #4:00ff", list: "turn:7", dry_run: "true",
                                      content: "a note" })

    expect(request).to have_attributes(ids: ["t41"], entries: ["#31:9c1e", "#12:abcd"],
                                       steps: %w[step:t52 step:t53 step:t55], restore: %w[b3f9a t9 step:t60 #4:00ff],
                                       list: 7, dry_run: true, note: "a note")
    expect(described_class.parse({ list: true }).list).to eq(:all)
    expect(described_class.parse({ list: "all" }).list).to eq(:all)
    expect(described_class.parse({ list: "false" }).list).to be_nil
    expect(described_class.parse({ ids: ["t1"] })).to have_attributes(list: nil, dry_run: false, steps: [], entries: [])
  end
end

RSpec.describe "The Engine's big-wipe seat" do
  it "gives its kernel an LLMContextBatch::Guard that asks through the guardrail wiring" do
    require "samagotchi/engine"
    engine = Samagotchi::Engine.new(client: test_client)
    guard = engine.instance_variable_get(:@tool_host).services.edit_guard
    expect(guard).to be_a(Samagotchi::LLMContextBatch::Guard)
    asked = []
    allow(engine.instance_variable_get(:@guardrail_wiring)).to receive(:request_approval) do |verdict, _turn|
      asked << verdict
      verdict.settle!(:allow)
    end

    facts = Samagotchi::LLMContextBatch::Guard::Wipe.new(what: "2 steps", turns: "turn 1", note: "n", freed_chars: 4000,
                                                         tail_chars: 8000)
    # A one-turn run (the Engine's interface by default) has nobody to ask.
    expect(guard.wipe(facts, nil)).to include("a one-turn run has nobody to ask")
    expect(asked).to be_empty

    engine.interface = :worker
    expect(guard.wipe(facts, nil)).to be_nil
    expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
  end
end
