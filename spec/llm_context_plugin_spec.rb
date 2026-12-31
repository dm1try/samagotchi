# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/llm_context_plugin"
require "samagotchi/llm_context_forget"
require "samagotchi/llm_context_strategy"
require "samagotchi/tools/builtin_calls"
require "samagotchi/prompt"
require "samagotchi/guardrails/verdict"

# messages-edit P5 (~/.claude/plans/messages-edit.md): a plugin's edits
# through core (LLMContextPlugin): its rows, drops and replaces as
# "plugin:NAME", its rules and asks (LLMContextBatch::Guard), its own
# restores only.
RSpec.describe Samagotchi::LLMContextPlugin do
  let(:actor) { "plugin:tidy" }
  let(:now) { "2026-12-15T10:00:00.000Z" }
  let(:asked) { [] }
  let(:log) { (1..30).map { |n| "make: line #{n} of the failed build" }.join("\n") }

  def step(n, name, args, output)
    [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: name, arguments: args }] },
     { role: "tool_response", content: "[#{name}]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }]
  end

  def conversation
    [{ role: "system", content: "base" }, { role: "user", content: "fix the build, my key is sk-123" },
     *step(1, "execute", { "command" => "make" }, log),
     *step(2, "execute", { "command" => "make" }, log),
     { role: "model", content: "The build fails at the linker." },
     { role: "user", content: "try again" },
     *step(3, "read", { "path" => "Makefile" }, log),
     { role: "model", content: "Fixed." }]
  end

  def guard(decision: :allow, interface: :worker)
    session = Struct.new(:working_directory) { def delegate? = false }.new(Dir.pwd)
    approve = lambda do |verdict, _turn|
      asked << verdict
      verdict.settle!(decision, decided_by: "user", note: decision == :deny ? "The user denied it." : nil)
    end
    Samagotchi::LLMContextBatch::Guard.new(approve: approve, session: -> { session }, interface: -> { interface })
  end

  def place(entries, where: :stored, guard: self.guard, commit: nil, tally: nil, emit: nil, layers: [])
    fields = { where: where, conversation: entries, layers: layers, guard: guard, commit: commit, emit: emit }
    fields[:tally] = tally if tally
    described_class::Place.new(**fields)
  end

  def sent(entries) = Samagotchi::Prompt.sent(Samagotchi::LLMContextView.new(strategy: []).messages(entries))

  def ref_of(entries, text) = Samagotchi::LLMContextRefs.entry_ref(entries, entries.index { |e| e[:content] == text })

  describe ".rows" do
    it "lists tool results, steps, answers and messages with refs, sizes, states and the text the model reads" do
      entries = conversation
      rows = described_class.rows(place(entries))

      expect(rows.map(&:kind)).to eq(%i[message step tool_result step tool_result answer message step tool_result answer])
      result = rows.find { |row| row.ref == "t2" }
      expect(result).to have_attributes(kind: :tool_result, tool: "execute", state: "sent", turn: 1)
      expect(result.text).to start_with("[execute]\nmake: line 1")
      expect(result.tokens).to be_positive
      expect(rows.find { |row| row.ref == "step:t2" }).to have_attributes(tool: "execute")
      expect(described_class.rows(place(entries), kind: :answer).map(&:text)).to eq(["The build fails at the linker.", "Fixed."])
      expect { described_class.rows(place(entries), kind: :nope) }.to raise_error(ArgumentError, /kind: one of/)
    end

    it "gives a masked message's and a dropped output's text as the model reads it, never the original" do
      entries = conversation
      key = ref_of(entries, "fix the build, my key is sk-123")
      described_class.edit(place(entries, where: :turn), [{ op: :replace, ref: key, text: "fix the build, my key is [redacted]" }],
                           note: "redact: API key", actor: actor)
      described_class.edit(place(entries, where: :turn), [{ op: :drop, refs: ["t1"] }], note: "repeat", actor: actor)

      rows = described_class.rows(place(entries))
      message = rows.find { |row| row.ref == key }
      expect(message.text).to include("[redacted]")
      expect(message.text).not_to include("sk-123")
      expect(message.state).to start_with("edited by tidy (b")
      expect(rows.find { |row| row.ref == "t1" }.text).not_to include("make: line")
    end
  end

  it "logs the model an edit was for, never the word" do
    logged = []
    allow(Samagotchi::Log).to receive(:info).and_call_original
    allow(Samagotchi::Log).to receive(:info).with(:model, "llm_context_edit", anything) { |*_a, **f| logged << f }
    ["main:q8", "main:served"].each do |model|
      described_class.edit(place(conversation, commit: ->(list) { list }).with(model: model), [{ op: :drop, refs: ["step:t2"] }],
                           note: "repeated call", actor: actor, now: now)
    end
    expect(logged.map { |f| f.slice(:model, :model_configured, :model_unknown) })
      .to eq([{ model: "main:q8" }, { model_configured: "main:served", model_unknown: true }])
  end

  describe ".edit" do
    it "drops a step between turns on a copy the commit puts in place, as the plugin, and logs one record" do
      entries = conversation
      committed = nil
      logged = []
      allow(Samagotchi::Log).to receive(:info).and_call_original
      allow(Samagotchi::Log).to receive(:info).with(:model, "llm_context_edit", anything) { |*_a, **f| logged << f }

      done = described_class.edit(place(entries, commit: ->(list) { committed = list }), [{ op: :drop, refs: ["step:t2"] }],
                                  note: "repeated call", actor: actor, now: now)

      expect(done).to have_attributes(stored: ["step:t2"], refused: [], dry_run?: false)
      expect(done.batch).to match(/\Ab[0-9a-f]{4}\z/)
      expect(done.cost).to start_with("Frees about")
      expect(done.cost).to include("The next turn reads")
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
      expect(Samagotchi::LLMContextEdit.on(committed[5])["t2"]).to have_attributes(kind: :drop, by: actor, note: "repeated call")
      # The entries it didn't edit are the same objects (the answer's display keeps its target).
      expect(committed.last).to equal(entries.last)
      expect(sent(committed).map { |m| m[:content] }.join).not_to include("c2")
      expect(logged).to contain_exactly(include(via: "plugin", by: actor, refs: "step:t2", where: "stored", sent: true))
    end

    it "edits the turn's own copy in place and emits the ✂ row" do
      entries = conversation
      events = []
      described_class.edit(place(entries, where: :turn, emit: ->(event) { events << event }),
                           [{ op: :drop, refs: ["t1"] }], note: "repeated call", actor: actor)

      expect(Samagotchi::LLMContextEdit.on(entries[3])["t1"]).to have_attributes(kind: :drop, by: actor)
      expect(events.map { |event| event[:type] }).to eq([:llm_context_edited])
    end

    it "saves nothing on a dry run, and asks nothing" do
      entries = conversation
      key = ref_of(entries, "try again")
      done = described_class.edit(place(entries), [{ op: :drop, refs: [key, "t1"] }], note: "n", actor: actor, dry_run: true)

      expect(done).to have_attributes(dry_run?: true, batch: nil, stored: [key, "t1"])
      expect(done.freed_tokens).to be_positive
      expect(entries.none? { |entry| entry[:edits] }).to be(true)
      expect(asked).to be_empty
    end

    it "asks the user (rule llm-context-edit) before it changes a message that is not the model's; Deny changes nothing" do
      entries = conversation
      key = ref_of(entries, "fix the build, my key is sk-123")
      committed = nil
      done = described_class.edit(place(entries, guard: guard(decision: :deny), commit: ->(list) { committed = list }),
                                  [{ op: :replace, ref: key, text: "fix the build, my key is [redacted]" }],
                                  note: "redact: API key", actor: actor)

      expect(asked.map(&:rule)).to eq(["llm-context-edit"])
      expect(asked.first.reason).to start_with("tidy wants to change what the model is sent of messages that are not the model's: " \
                                               "1 message from turn 1. Its note: \"redact: API key\". What was sent before stays sent.")
      expect(asked.first).to be_fresh_ask
      expect(done.stored).to be_empty
      expect(done.refused.map { |item| item[:ref] }).to eq([key])
      expect(done.refused.first[:why]).to start_with("The user denied it.").and end_with("Nothing was changed.")
      expect(committed).to be_nil

      allowed = described_class.edit(place(entries, commit: ->(list) { committed = list }),
                                     [{ op: :replace, ref: key, text: "fix the build, my key is [redacted]" }],
                                     note: "redact: API key", actor: actor)
      expect(allowed.stored).to eq([key])
      expect(sent(committed)[1][:content]).to eq("(edited by tidy: redact: API key)\nfix the build, my key is [redacted]")
    end

    it "refuses the ask where nobody can be asked (a one-turn run) and without a guard" do
      entries = conversation
      key = ref_of(entries, "try again")
      done = described_class.edit(place(entries, guard: guard(interface: :non_interactive)), [{ op: :drop, ref: key }],
                                  note: "n", actor: actor)
      expect(done.refused).to eq([{ ref: key, why: "not done: it needs the user's OK, and a one-turn run has nobody to ask; " \
                                                   "nothing was changed" }])
      expect(described_class.edit(place(entries, guard: nil), [{ op: :drop, ref: key }], note: "n", actor: actor).stored).to be_empty
    end

    it "asks before a wipe of more than half (rule llm-context-wipe), counting the turn's earlier edits" do
      entries = conversation
      tally = Samagotchi::LLMContextForget::Tally.new(batches: [])
      first = described_class.edit(place(entries, where: :turn, tally: tally), [{ op: :drop, refs: ["step:t1"] }], note: "a",
                                                                                                                   actor: actor)
      expect(first.stored).to eq(["step:t1"])
      expect(asked).to be_empty

      second = described_class.edit(place(entries, where: :turn, tally: tally, guard: guard(decision: :deny)),
                                    [{ op: :drop, refs: %w[step:t2 step:t3] }], note: "b", actor: actor)
      expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
      expect(asked.first.reason).to start_with("tidy wants to stop sending more than half of what the model is sent: 2 steps")
      expect(second.stored).to be_empty
    end

    # The agent's forget (forget_outputs) on the same turn as the plugin's
    # edits: its own turn, or a step-limit Continue that got its tally.
    def agent_forgets(entries, steps, tally, rule: :next_request)
      resolved = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[forget], strategy: %i[forget], source: :config,
                                                              apply: rule, protect_steps: 0)
      call = Samagotchi::Tools::BuiltinCalls.build("forget_outputs", { "steps" => steps, "note" => "done" })
      apply = lambda do
        Samagotchi::LLMContextApply.run!(entries, layers: %i[forget], rule: rule, moment: :request,
                                                  protect_steps: 0, root: Dir.pwd, now: now)
      end
      turn = Samagotchi::LLMContextForget::Turn.new(conversation: entries, context: nil, tally: tally)
      Samagotchi::LLMContextForget.call(turn, call, llm_context: resolved, apply: apply, now: now)
    end

    def long_conversation
      conversation[0...-1] + (4..14).flat_map { |n| step(n, "execute", { "command" => "make #{n}" }, log) } +
        [{ role: "model", content: "Fixed." }]
    end

    describe "in a turn where the agent forgets too" do
      let(:entries) { long_conversation }
      let(:tally) { Samagotchi::LLMContextForget::Tally.new(batches: []) }

      def drop(*refs)
        described_class.edit(place(entries, where: :turn, layers: %i[forget], tally: tally, guard: guard(decision: :deny)),
                             [{ op: :drop, refs: refs }], note: "tidy", actor: actor).stored
      end

      def steps(range) = range.map { |n| "step:t#{n}" }

      it "doesn't ask for a small edit after the agent's big forget" do
        expect(drop("t14")).to eq(["t14"])
        expect(agent_forgets(entries, (1..8).map { |n| "t#{n}" }, tally)).to start_with("forgot 8 steps")
        expect(drop("t13")).to eq(["t13"])
        expect(asked).to be_empty
      end

      it "asks before it drops nearly all that the agent's forget left" do
        expect(drop("step:t14")).to eq(["step:t14"])
        agent_forgets(entries, (1..8).map { |n| "t#{n}" }, tally)

        expect(drop(*steps(9..13))).to eq([])
        expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
      end

      it "counts a dropped stub as the stub, not as the output the agent had forgotten" do
        agent_forgets(entries, (1..8).map { |n| "t#{n}" }, tally)
        expect(drop(*steps(1..5)).size).to eq(5)
        # A second hand of the plugin on its own edit: the forget is under both.
        expect(drop("t1")).to eq(["t1"])

        expect(drop("t14")).to eq(["t14"])
        expect(asked).to be_empty
      end

      it "counts its edits made before a step-limit Continue" do
        expect(drop(*steps(1..6)).size).to eq(6)
        # The Continue runs on the saved session, with the same tally.
        entries.replace(JSON.parse(JSON.generate(entries)).map { |entry| entry.transform_keys(&:to_sym) })
        agent_forgets(entries, %w[t14], tally)
        expect(asked).to be_empty

        expect(drop(*steps(7..9))).to eq([])
        expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
      end

      # llm_context.apply: payoff may hold a forget until the turn's end: it
      # is still sent whole now, and won't be then.
      describe "with the forget staged (llm_context.apply: payoff)" do
        def staged_forget(range)
          result = agent_forgets(entries, range.map { |n| "t#{n}" }, tally, rule: :payoff)
          expect(result).to include("staged until the turn ends")
          result
        end

        it "asks before it drops all the rest, and leaves the forget staged" do
          staged_forget(1..7)
          before = JSON.generate(entries)

          expect(drop(*steps(8..14))).to eq([])
          expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
          expect(JSON.generate(entries)).to eq(before)
        end

        it "asks after a step-limit Continue too, its earlier edits counted" do
          staged_forget(1..7)
          expect(drop(*steps(8..10)).size).to eq(3)
          entries.replace(JSON.parse(JSON.generate(entries)).map { |entry| entry.transform_keys(&:to_sym) })

          expect(drop(*steps(11..12))).to eq([])
          expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
        end

        it "doesn't count a forget the agent took back before" do
          batch = staged_forget(1..7)[/\((b\h{4})\)/, 1]
          call = Samagotchi::Tools::BuiltinCalls.build("forget_outputs", { "restore" => [batch] })
          resolved = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[forget], strategy: %i[forget], source: :config,
                                                                  apply: :payoff, protect_steps: 0)
          turn = Samagotchi::LLMContextForget::Turn.new(conversation: entries, context: nil, tally: tally)
          Samagotchi::LLMContextForget.call(turn, call, llm_context: resolved, apply: -> {}, now: now)

          expect(drop(*steps(8..12)).size).to eq(5)
          expect(asked).to be_empty
        end

        it "doesn't ask for a small edit, nor for a drop of what is forgotten" do
          staged_forget(1..7)

          expect(drop(*steps(1..5)).size).to eq(5)
          expect(drop("t14")).to eq(["t14"])
          expect(asked).to be_empty
        end

        # A turn that was stopped or ran out of steps leaves it staged.
        it "asks between turns too" do
          staged_forget(1..7)
          done = described_class.edit(place(entries, layers: %i[forget], guard: guard(decision: :deny), commit: ->(_) { raise "saved" }),
                                      [{ op: :drop, refs: steps(8..14) }], note: "tidy", actor: actor)

          expect(done.stored).to eq([])
          expect(asked.map(&:rule)).to eq(["llm-context-wipe"])
        end
      end
    end

    it "refuses what holds the user's drop or another plugin's replace, a whole step's part, and a ref that changed" do
      entries = conversation
      Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t1"])], note: ""
      ), actor: "user")
      answer = ref_of(entries, "Fixed.")
      Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :replace, refs: [answer], text: "Done.")], note: "x"
      ), actor: "plugin:other")

      done = described_class.edit(place(entries), [{ op: :drop, refs: ["t1", answer, "#2:0000"] },
                                                   { op: :replace, refs: ["step:t3"], text: "x" }], note: "n", actor: actor)
      expect(done.refused).to contain_exactly(
        { ref: "t1", why: "dropped by the user" }, { ref: answer, why: "edited by other" },
        { ref: "#2:0000", why: "the conversation changed: list again" }, { ref: "step:t3", why: "the whole step or nothing" }
      )
      expect(done.stored).to be_empty
    end

    it "takes no forget, no restore op, no replace without its text or a note" do
      entries = conversation
      expect { described_class.edit(place(entries), [{ op: :forget, refs: ["t1"] }], note: "n", actor: actor) }
        .to raise_error(ArgumentError, /op: one of drop, replace/)
      expect { described_class.edit(place(entries), [{ op: :replace, refs: ["t1"] }], note: "n", actor: actor) }
        .to raise_error(ArgumentError, /text/)
      expect { described_class.edit(place(entries), [{ op: :replace, refs: ["t1"], text: "x" }], note: "", actor: actor) }
        .to raise_error(ArgumentError, /note/)
      expect { described_class.edit(place(entries), [], note: "n", actor: actor) }.to raise_error(ArgumentError, /ops/)
    end
  end

  describe ".restore" do
    it "takes back its own batch, and refuses the user's and another plugin's" do
      entries = conversation
      mine = described_class.edit(place(entries, where: :turn), [{ op: :drop, refs: ["step:t2"] }], note: "n", actor: actor).batch
      Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t3"])], note: ""
      ), actor: "user")
      theirs = Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t1"])], note: ""
      ), actor: "plugin:other").batch_id

      committed = nil
      done = described_class.restore(place(entries, commit: ->(list) { committed = list }), [mine, "t3", theirs], actor: actor)
      expect(done.restored).to eq([mine])
      expect(done.refused).to contain_exactly({ ref: "t3", why: "made by the user: a plugin takes back its own edits only" },
                                              { ref: theirs, why: "made by other: a plugin takes back its own edits only" })
      expect(done.cost).to start_with("The next turn reads")
      expect(Samagotchi::LLMContextEdit.on(committed[5])["t2"]).to be_nil
    end
  end

  it "makes both asks rules only the user answers: never a parent agent, never System 1" do
    expect(Samagotchi::Guardrails::Verdict::PROTECTED_RULES).to include("llm-context-edit", "llm-context-wipe")
    require "samagotchi/system_one/self_protect"
    expect(Samagotchi::SystemOne::SelfProtect::NEVER_AUTO).to include("llm-context-edit", "llm-context-wipe")
  end
end
