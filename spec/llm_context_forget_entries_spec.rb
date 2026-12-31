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
require "samagotchi/question_answer"
require "samagotchi/question_desk"
require_relative "support/fake_chat_adapter"
require_relative "support/test_backend"

# messages-edit P3 (~/.claude/plans/messages-edit.md): the agent's tool
# grows. forget_outputs forgets whole steps and old answers in one batch
# with one note, lists its context, answers a dry run and restores a batch.
# A big forget never asks.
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

  def forget(entries, args, resolved = llm_context, turn: nil, pinned: nil)
    turn ||= described_class::Turn.new(conversation: entries, context: nil)
    apply = lambda do
      Samagotchi::LLMContextApply.run!(entries, layers: resolved.active_layers, rule: resolved.apply, moment: :request,
                                                protect_steps: resolved.protect_steps, root: dir, now: now)
    end
    call = Samagotchi::Tools::BuiltinCalls.build("forget_outputs", args)
    described_class.call(turn, call, llm_context: resolved, apply: apply, root: dir, now: now, pinned: pinned)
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

  describe "the user's answer to a question (ask_user_question)" do
    let(:reply) { JSON.generate(Samagotchi::QuestionAnswer.new(id: "q1", selected: ["Vendor it"], freeform: "keep it at 2.1").to_h) }
    let(:stays) { "the user's answer to your question: it stays" }
    let(:step_stays) { "it holds the user's answer to your question; forget its other outputs by their ids" }

    # The conversation with +entries+ put in as its first step.
    def with_first(*entries) = conversation.insert(2, *entries)

    def asked(output, name: "ask_user_question", args: {})
      entries = step(20, name, args, output)
      entries.last[:content] = "[ask_user_question]\n#{output}"
      entries
    end

    def chat_batch(*results)
      calls = results.map.with_index(20) { |(name, _), n| { id: "c#{n}", name: name, arguments: {} } }
      [{ role: "model", content: "", tool_calls: calls }] + results.map.with_index(20) do |(name, output), n|
        { role: "tool_response", content: "[#{name}]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }
      end
    end

    it "is not forgotten, by its id or with its step, and a dry run says so" do
      entries = with_first(*asked(reply))

      result = forget(entries, { "ids" => ["t20"], "steps" => %w[t20 t1], "note" => "vendored" })
      expect(result).to start_with("forgot 1 step (b").and include("- t20: #{stays}", "- step:t20: #{stays}")
      expect(forget(entries, { "steps" => ["t20"], "note" => "vendored", "dry_run" => true }))
        .to eq("nothing to forget\nnot done:\n- step:t20: #{stays}")
      expect(sent(entries).map { |entry| entry[:content] }.join).to include("keep it at 2.1")
    end

    it "keeps its step whole beside other outputs, which can go by their ids" do
      entries = with_first(*chat_batch(["execute", log], ["ask_user_question", reply]))

      expect(forget(entries, { "steps" => ["t20"], "note" => "noise" })).to include("- step:t20: #{step_stays}")
      expect(forget(entries, { "ids" => %w[t20 t21], "note" => "noise" })).to start_with("forgot t20").and include("- t21: #{stays}")
    end

    it "is known when the question came through call_tool, or its result can't be paired with its call" do
      reached = with_first(*asked(reply, name: "call_tool", args: { "tool" => "chi/ask_user_question", "args" => {} }))
      expect(forget(reached, { "ids" => ["t20"], "note" => "n" })).to include("- t20: #{stays}")

      unpaired = with_first(*asked(reply))
      unpaired[3][:content] = "The call was changed.\n#{unpaired[3][:content]}"
      expect(forget(unpaired, { "steps" => ["t20"], "note" => "n" })).to include("- step:t20: #{stays}")
    end

    it "is known in a native batch, whose results are one entry" do
      calls = [["execute", { "command" => "make" }], ["ask_user_question", { "question" => "Vendor it?" }]].map do |name, args|
        body = args.map { |key, value| "<parameter=#{key}>\n#{value}\n</parameter>" }.join("\n")
        "<tool_call>\n<function=#{name}>\n#{body}\n</function>\n</tool_call>"
      end
      runs = ["[execute]\n#{log}", "[ask_user_question]\n#{reply}"].join(Samagotchi::ToolResponse::SEPARATOR)
      entries = with_first({ role: "model", content: calls.join("\n") },
                           { role: "tool_response", content: runs, tool_ids: %w[t20 t21] })

      expect(forget(entries, { "ids" => ["t21"], "steps" => ["t20"], "note" => "n" }))
        .to include("- t21: #{stays}", "- step:t20: #{step_stays}")
    end

    it "is not listed, nor is its step's call; the step's other outputs are" do
      listed = forget(with_first(*chat_batch(["execute", log], ["ask_user_question", reply])), { "list" => true })

      expect(listed).to include("\nt20 · output").and include("\nstep:t1 ·")
      expect(listed).not_to match(/^(t21|step:t20) /)
    end

    it "lets a question nobody answered go" do
      dismissed = JSON.generate({ dismissed: true, id: "q1", note: Samagotchi::QuestionDesk::DISMISSED_NOTE })
      [dismissed, "Error: ask_user_question requires 2-8 options (got 1)."].each do |output|
        expect(forget(with_first(*asked(output)), { "steps" => ["t20"], "note" => "n" })).to start_with("forgot 1 step (b")
      end
    end

    it "is brought back when an older chi let it go" do
      entries = with_first(*asked(reply))
      Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: ["step:t20"])], note: "n"
      ), actor: "model")

      expect(forget(entries, { "restore" => ["step:t20"] })).to start_with("restored step:t20")
    end

    it "is the user's to drop" do
      entries = with_first(*asked(reply))
      result = Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["step:t20"])], note: ""
      ), actor: "user")

      expect(result.stored).to eq(["step:t20"])
    end
  end

  describe "a big forget (more than half of what is sent)" do
    let(:big) { { "steps" => %w[t1 t2 t3 t4 t5], "ids" => [answer_ref(conversation, ANSWER_ONE)], "note" => "phase 1 done" } }

    it "saves at once, and leaves the turn's count of a plugin's edits alone" do
      entries = conversation
      turn = described_class::Turn.new(conversation: entries, context: nil)

      result = forget(entries, big, turn: turn)

      expect(result).to start_with("forgot 5 steps and 1 answer (b")
      expect(turn.tally).to have_attributes(batches: [])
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

    it "says in a dry run what it would do, and nothing of asking or refusing" do
      expect(forget(conversation, big.merge("dry_run" => true)))
        .to match(/\Adry run, nothing saved: would forget 5 steps and 1 answer · .* again\z/)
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
