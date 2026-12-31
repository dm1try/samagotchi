# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/llm_context_forget"
require "samagotchi/llm_context_batch"
require "samagotchi/llm_context_strategy"
require "samagotchi/llm_context_listing"
require "samagotchi/prompt"
require "samagotchi/tools/builtin_calls"
require "samagotchi/llm/chat_loop"
require "samagotchi/engine"
require_relative "support/fake_chat_adapter"
require_relative "support/test_backend"

# messages-edit P3 (~/.claude/plans/messages-edit.md): the agent's tool
# grows. forget_outputs forgets whole steps and old answers in one batch
# with one note, lists its context, answers a dry run and restores a batch.
# A big forget never asks; only a participant's turn is refused one that
# would stop sending more than half of what the turn sent at its first forget.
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

  def forget(entries, args, resolved = llm_context, turn: nil, turn_context: nil, pinned: nil)
    turn ||= described_class::Turn.new(conversation: entries, context: nil)
    apply = lambda do
      Samagotchi::LLMContextApply.run!(entries, layers: resolved.active_layers, rule: resolved.apply, moment: :request,
                                                protect_steps: resolved.protect_steps, root: dir, now: now)
    end
    call = Samagotchi::Tools::BuiltinCalls.build("forget_outputs", args)
    described_class.call(turn, call, llm_context: resolved, apply: apply, root: dir, now: now, turn_context: turn_context,
                                     pinned: pinned)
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

  describe "a big forget (more than half of what the turn sent at its first forget)" do
    let(:big) { { "steps" => %w[t1 t2 t3 t4 t5], "ids" => [answer_ref(conversation, ANSWER_ONE)], "note" => "phase 1 done" } }
    let(:participant) { run_context(author: "p:ann") }
    let(:refused) do
      "not done: it would stop sending more than half of what this turn sent at its first forget, and " \
        "a participant's turn can't ask the owner; nothing was forgotten; forget less in one call"
    end

    def turn_of(entries, tally: nil) = described_class::Turn.new(conversation: entries, context: nil, tally: tally)

    def edited?(entries) = entries.any? { |entry| entry[:edits] }

    it "saves at once, and leaves the turn's count of a plugin's edits alone" do
      entries = conversation
      turn = turn_of(entries)

      result = forget(entries, big, turn: turn, turn_context: run_context)

      expect(result).to start_with("forgot 5 steps and 1 answer (b")
      expect(turn.tally).to have_attributes(started_chars: nil, batches: [])
    end

    it "never covers a message of the user's or a peer's, or the newest answer" do
      peers = "[peer claude] the linker flag is -lfoo"
      entries = conversation.insert(-2, { role: "user", content: peers, kind: "peer" })
      mine = answer_ref(entries, "fix the build")
      peer = answer_ref(entries, peers)
      last = answer_ref(entries, ANSWER_TWO)

      result = forget(entries, big.merge("ids" => [mine, peer, last]))

      expect(result).to start_with("forgot 5 steps (b").and include("- #{mine}: not yours", "- #{peer}: not yours",
                                                                    "- #{last}: your last answer: it stays")
      expect(sent(entries).map { |entry| entry[:content] }).to include("fix the build", peers, ANSWER_TWO)
    end

    it "is brought back whole by its batch id" do
      entries = conversation
      before = sent(entries).map { |entry| entry[:content] }
      batch = forget(entries, big)[/\((b\h{4})\)/, 1]

      expect(sent(entries).map { |entry| entry[:content] }).not_to eq(before)
      expect(forget(entries, { "restore" => [batch] })).to start_with("restored #{batch}")
      expect(sent(entries).map { |entry| entry[:content] }).to eq(before)
    end

    it "is refused in a participant's turn, with nothing saved and a log line" do
      entries = conversation
      allow(Samagotchi::Log).to receive(:info)

      expect(forget(entries, big, turn_context: participant)).to eq(refused)

      expect(edited?(entries)).to be(false)
      expect(Samagotchi::Log).to have_received(:info).with(:model, "llm_context_edit", hash_including(kind: "forget", why: "wipe"))
    end

    it "lets a participant's turn forget less than half" do
      expect(forget(conversation, { "steps" => ["t1"], "note" => "noise" }, turn_context: participant))
        .to start_with("forgot 1 step (b")
    end

    it "counts the earlier forgets of a participant's turn, across a step-limit Continue too" do
      entries = conversation
      turn = turn_of(entries)
      rest = { "steps" => %w[t3 t4 t5], "ids" => [answer_ref(entries, ANSWER_ONE)], "note" => "the rest" }

      expect(forget(entries, { "steps" => %w[t1 t2], "note" => "first half" }, turn: turn, turn_context: participant))
        .to start_with("forgot 2 steps")
      expect(forget(entries, rest, turn: turn_of(entries, tally: turn.tally), turn_context: participant)).to eq(refused)
      expect(forget(entries, rest, turn: turn_of(entries), turn_context: participant)).to start_with("forgot 3 steps")
    end

    it "does not count a batch a participant's turn restored" do
      entries = conversation
      turn = turn_of(entries)
      first = forget(entries, { "steps" => %w[t1 t2], "note" => "first half" }, turn: turn, turn_context: participant)

      forget(entries, { "restore" => [first[/\((b\h{4})\)/, 1]] }, turn: turn, turn_context: participant)

      expect(forget(entries, { "steps" => ["t3"], "note" => "one more step" }, turn: turn, turn_context: participant))
        .to start_with("forgot 1 step")
    end

    it "answers a dry run: only a participant's is told it would be refused, nobody is said to be asked" do
      dry = big.merge("dry_run" => true)
      entries = conversation

      expect(forget(entries, dry)).to match(/\Adry run, nothing saved: would forget 5 steps and 1 answer · .* again\z/)
      expect(forget(entries, dry, turn_context: participant).lines.last)
        .to eq("it would stop sending more than half of what this turn sent at its first forget: " \
               "refused in a participant's turn; forget less in one call")
      expect(edited?(entries)).to be(false)
    end

    it "reaches a participant's turn through the tool host: the refusal is what the model reads" do
      adapter = FakeChatAdapter.new(FakeChatAdapter.tools(["a", "execute", { "command" => "seq 1 400" }]),
                                    FakeChatAdapter.tools(["b", "forget_outputs", { "ids" => ["t1"], "note" => "a count" }]),
                                    FakeChatAdapter.text("Done."))
      resolved = llm_context.with(protect_steps: 0)
      context = run_context(tools: Samagotchi::Tools::Builtins.default, author: "p:ann",
                            settings: Samagotchi::LLM::TurnSettings.none.with(llm_context: resolved))

      test_chat_loop(test_tool_host, adapter: adapter)
        .complete(messages: [{ role: "system", content: "base" }, { role: "user", content: "go" }], max_iterations: 5,
                  on_stream_event: ->(_event) {}, context: context)

      last = adapter.requests.last[:messages]
      expect(last.find { |message| message[:tool_call_id] == "b" }[:content]).to end_with(refused)
      expect(last.find { |message| message[:tool_call_id] == "a" }[:content]).to include("400")
    end
  end

  describe "a big forget in an Engine's turn" do
    around do |example|
      with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it", "SAMAGOTCHI_LLM_CONTEXT_STRATEGY" => "forget",
               "SAMAGOTCHI_LLM_CONTEXT_APPLY" => "next_request") { example.run }
    end

    # Outputs much bigger than the Engine's system prompt.
    let(:log) { (1..1000).map { |n| "make: line #{n} of the failed build" }.join("\n") }

    before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }

    {
      "the owner's" => [:worker, { client_id: "web:tab" }, false],
      "an agent's" => [:worker, { client_id: "agent:claude" }, false],
      "a schedule's" => [:worker, { client_id: "system:schedule:beat" }, false],
      "a delegate session's" => [:worker, { client_id: "delegate:parent" }, true],
      "a one-turn run's" => [:non_interactive, {}, false]
    }.each do |whose, (interface, origin, delegate)|
      it "forgets with no question and shows its row: #{whose} turn" do
        adapter = FakeChatAdapter.new(FakeChatAdapter.tools(["f", "forget_outputs", big_call]), FakeChatAdapter.text("Done."))
        engine = chat_engine(adapter)
        engine.interface = interface
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: dir)
        allow(session).to receive(:delegate?).and_return(delegate)
        session.messages = conversation[0...-1]
        questions = []
        # Any question is answered with its deny, so a card can't hang the turn.
        engine.set_question_sync_handler do |pending|
          questions << pending
          { selected: [pending[:options].last], selected_indices: [pending[:options].size - 1] }
        end
        events = []

        engine.run_turn(session, "go on", origin: origin, on_event: ->(event) { events << event })

        expect(questions).to eq([])
        result = session.messages.reverse.find { |entry| entry[:role] == "tool_response" }[:content]
        expect(result).to include("forgot 5 steps (b")
        expect(events.count { |event| event[:type] == :llm_context_edited }).to eq(1)
      end
    end

    def big_call = { "steps" => %w[t1 t2 t3 t4 t5], "note" => "phase 1 done" }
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

RSpec.describe "The Engine's seat for a plugin's asks (LLMContextBatch::Guard)" do
  it "asks through the guardrail wiring, and not in a one-turn run" do
    engine = Samagotchi::Engine.new(client: test_client)
    guard = engine.send(:edit_guard)
    asked = []
    allow(engine.instance_variable_get(:@guardrail_wiring)).to receive(:request_approval) do |verdict, _turn|
      asked << verdict
      verdict.settle!(:allow)
    end

    facts = Samagotchi::LLMContextBatch::Guard::PluginAsk.new(who: "tidy", what: "2 steps", turns: "turn 1", note: "n",
                                                              freed_chars: 4000, tail_chars: 8000, between_turns: false)
    rule = Samagotchi::LLMContextBatch::Guard::RULE
    # A one-turn run (the Engine's interface by default) has nobody to ask.
    expect(guard.plugin_ask(rule, facts, nil)).to include("a one-turn run has nobody to ask")
    expect(asked).to be_empty

    engine.interface = :worker
    expect(guard.plugin_ask(rule, facts, nil)).to be_nil
    expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
  end
end
