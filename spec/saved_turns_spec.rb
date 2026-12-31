# frozen_string_literal: true

require "fileutils"
require "json"
require "pp"
require "tmpdir"
require "spec_helper"
require "samagotchi/saved_turns"

# Your turns and their tool calls (runtime.turns, docs/internals/pages.md):
# made-up session files as plain JSON, inline and split, under a tmp
# XDG_STATE_HOME, read at a fixed now.
RSpec.describe Samagotchi::SavedTurns do
  let(:now) { Time.utc(2026, 11, 30, 12) }

  around do |example|
    Dir.mktmpdir("saved-turns") do |tmp|
      with_env("XDG_STATE_HOME" => File.join(tmp, "state"), "XDG_CONFIG_HOME" => File.join(tmp, "config"), "TZ" => "UTC") { example.run }
    end
  end

  def iso(time) = time.utc.iso8601(3)
  def sid(n) = format("88888888-aaaa-4aaa-8aaa-%012d", n)
  def dir = Samagotchi::Session.default_state_dir

  def write(n, messages, updated: now - 60, created: now - 7200, split: false, analytics: nil, **fields)
    id = sid(n)
    FileUtils.mkdir_p(File.join(dir, id))
    data = { "id" => id, "mode" => "assist", "model_name" => "main:m1", "working_directory" => "/work/proj",
             "project_root" => "/work/proj", "created_at" => iso(created), "updated_at" => iso(updated) }
    data = data.merge(fields.transform_keys(&:to_s))
    if split
      lines = messages.map { |message| "#{JSON.generate(message)}\n" }.join
      File.write(File.join(dir, id, "messages-c0ffee02.jsonl"), lines)
      data["messages_log"] = { "v" => 1, "file" => "messages-c0ffee02.jsonl", "count" => messages.size, "bytes" => lines.bytesize }
    else
      data["messages"] = messages
    end
    File.write(File.join(dir, "#{id}.json"), JSON.generate(data))
    File.write(File.join(dir, id, "analytics.json"), JSON.generate(analytics)) if analytics
    id
  end

  def user(content, turn_id = "t1", at: now - 600, client_id: "web:t", **fields)
    { "role" => "user", "content" => content, "turn_id" => turn_id, "client_id" => client_id, "at" => at && iso(at) }
      .merge(fields.transform_keys(&:to_s)).compact
  end

  def said(content, **fields) = { "role" => "model", "content" => content }.merge(fields.transform_keys(&:to_s))

  # One step: the model's message with +calls+ ([name, arguments, result];
  # no result: none saved), then a result each.
  def step(*calls)
    @ids = @ids.to_i
    ids = calls.map { "c#{@ids += 1}" }
    [{ "role" => "model", "content" => "", "tool_calls" => calls.zip(ids).map { |(name, args, _), id| { "id" => id, "name" => name, "arguments" => args } } },
     *calls.zip(ids).filter_map { |(name, _, result), id| { "role" => "tool_response", "content" => "[#{name}]\n#{result}", "tool_call_id" => id } if result }]
  end

  def run(command, result = "ok") = step(["execute", { "command" => command }, result])
  def denied(source, reason) = "Error: denied by guardrail (#{source}): #{reason}"

  def edited(messages, applied: iso(now), **edit)
    edit = { "kind" => "drop", "by" => "user", "applied_at" => applied }.merge(edit.transform_keys(&:to_s)).compact
    messages.map { |message| message.merge("edits" => { "self" => edit }) }
  end

  PARTICIPANT = { author: "p:p1", client_id: "participant:p1" }.freeze

  def sessions(**)
    [].tap { |found| @found = described_class.read(project: :all, now: now, **) { |session| found << session } }
  end

  def turns(**) = sessions(**).flat_map(&:turns)
  def calls(**) = turns(**).flat_map(&:calls)
  def text_turns(**) = turns(include_text: true, **)
  def text_calls(**) = calls(include_text: true, **)

  # Every way a page may print a value, whether or not it means to.
  def printed(values)
    values.flat_map { |value| [value.inspect, value.to_s, value.to_h.inspect, value.pretty_inspect, JSON.generate(value), value.instance_variables.map { |name| value.instance_variable_get(name) }.inspect] }.join("\n")
  end

  # The same, of the sessions and all they hold.
  def everything(sessions)
    turns = sessions.flat_map(&:turns)
    printed(sessions + turns + turns.flat_map(&:calls))
  end

  describe "a turn" do
    it "has its id, time, sender and calls, with the texts only when asked for" do
      write(1, [user("the question"), said("let me look", tool_calls: [{ "id" => "a", "name" => "read", "arguments" => { "path" => "x" } }]),
                { "role" => "tool_response", "content" => "[read]\nthe file", "tool_call_id" => "a" }, said("SECRET-THOUGHT</think>the answer")],
            continues: sid(9))
      session = sessions(include_text: true).first
      expect(session).to have_attributes(id: sid(1), project: "/work/proj", working_directory: "/work/proj", continues: sid(9))
      expect(session.turns.size).to eq(1)
      expect(session.turns.first).to have_attributes(id: "t1", at: iso(now - 600), by: "you", via_send: false, counted: true, skills: [],
                                                     message: "the question", answer: "the answer")
      expect(session.turns.first.calls.first)
        .to have_attributes(tool: "read", step: 1, outcome: "ok", guard: nil, alike: 1, counted: true, args: { "path" => "x" }, result: "the file")
      expect(turns.first).to have_attributes(by: "you", message: nil, answer: nil)
      expect(calls.first).to have_attributes(tool: "read", args: nil, result: nil)
      expect(@found).to have_attributes(picked_by: "all", days: 14, since: "2026-11-16T00:00:00Z", sessions_capped: false, unreadable: 0, unmatched: {})
    end

    it "gives a text whole, on its own lines, without terminal controls" do
      write(1, [user("a\r\nb\tc\e[31md\n\n#{"x" * 5000}"), said("y")])
      expect(text_turns.first.message).to eq("a\nb c[31md\n\n#{"x" * 5000}")
    end

    it "says who opened it: you, a participant or something else" do
      write(1, [user("a"), user("b", "t2", client_id: "cli:send"), user("c", "t3", **PARTICIPANT),
                user("d", "t4", client_id: "system:schedule:beat0001"), user("e", "t5", client_id: "web:restart")])
      expect(turns.map { |turn| [turn.by, turn.via_send] })
        .to eq([["you", false], ["you", true], ["participant", false], ["other", false], ["other", false]])
    end

    it "takes its last answer, not a step's text, and none when it left none" do
      write(1, [user("a"), said("first"), *run("x"), said("last"), user("b", "t2"), said("a step", tool_calls: [{ "id" => "z", "name" => "read" }])])
      expect(text_turns.map(&:answer)).to eq(["last", nil])
    end

    it "doesn't end at a line typed into it" do
      write(1, [user("a"), *run("x"), user("hurry", nil, kind: "input"), *run("y")])
      expect(turns.map { |turn| turn.calls.size }).to eq([2])
    end

    it "is one with no sender for what comes before the first message, so a continued session's first message stays its first" do
      write(1, [*run("x"), user("go on")], continues: sid(9))
      write(2, [{ "role" => "system", "content" => "You are chi." }, user("go", "t2")])
      expect(sessions.map { |session| session.turns.map(&:by) }).to eq([[nil, "you"], ["you"]])
      expect(calls.first).to have_attributes(counted: true)
    end

    it "names the skills its message asks for, of those you have, whoever wrote it" do
      memories = File.join(ENV.fetch("XDG_CONFIG_HOME"), "samagotchi", "memories")
      FileUtils.mkdir_p(memories)
      %w[skill_tidy.md skill_tidy_up.md skill_tidy_up.main_m1.md notes.md].each { |name| File.write(File.join(memories, name), "x") }
      write(1, [user("Follow skill_tidy_up, not skill_MARK.", **PARTICIPANT), user("skill_tidy skill_tidy: go", "t2"), user("notes", "t3")])
      expect(turns.map(&:skills)).to eq([%w[skill_tidy_up], %w[skill_tidy], []])
    end
  end

  describe "a call" do
    it "says how it ended" do
      write(1, [user("a"), *step(["read", {}, "Error: no such file"]), *run("x", "stdout:\nno\n\nexit: 1"), *run("x", denied("bundle b", "no.")),
                *run("x", "Error: The user declined this call. It needed approval (rule r, config): x."),
                *step(["task_wait", {}, "task_id: 1\nstatus: stopped"]), *step(["read", {}])])
      expect(calls.map(&:outcome)).to eq(%w[error error blocked declined stopped none])
    end

    it "names the guard as the deny does" do
      { "bundle some-guard" => "some-guard", "hook h, bundle some_guard" => "some_guard", "rule a, b, config" => "your rules",
        "rule r, core" => "chi", "hook" => "hook", "hook my_hook.rb" => "hook my_hook.rb" }.each do |decider, guard|
        write(1, [user("a"), *run("x", denied(decider, "no."))])
        expect(calls.first.guard).to eq(guard)
      end
    end

    it "has the deny's reason for its result, without the advice, which may quote an earlier result" do
      write(1, [user("a"), *run("x", denied("bundle b", "no (why). The user was not asked. You already ran it (QUOTED)."))])
      expect(text_calls.first.result).to eq("no (why).")
    end

    it "gives the same number to the same call, in the whole session, execute's description and the spacing aside" do
      write(1, [user("a"), *run("make"), *step(["execute", { "command" => " make ", "description" => "again" }, "ok"]), *run("make -k"),
                user("b", "t2"), *run("make"), *step(["read", { "command" => "make" }, "ok"])])
      expect(calls.map(&:alike)).to eq([1, 1, 2, 1, 3])
    end

    it "takes its times from the turn's tool records, when there is one a call" do
      records = [2, 1].map { |i| { "turn_id" => "t1", "tool" => "execute", "iteration" => i, "call_index" => 1, "status" => "ok", "started_at" => "2026-11-30T11:00:0#{i}Z", "completed_at" => "2026-11-30T11:00:1#{i}Z" } }
      write(1, [user("a"), *run("x"), *run("y"), *step(["read", {}, "z"])], analytics: { "tool_records" => records })
      expect(calls.map { |call| [call.started_at, call.ended_at] })
        .to eq([["2026-11-30T11:00:01Z", "2026-11-30T11:00:11Z"], ["2026-11-30T11:00:02Z", "2026-11-30T11:00:12Z"], [nil, nil]])
      write(1, [user("a"), *run("x")], analytics: { "tool_records" => records })
      expect(calls.first.started_at).to be_nil
    end

    it "finds its result in a joined entry, and counts by outcome what it can't match" do
      joined = lambda do |names, parts|
        [{ "role" => "model", "content" => "", "tool_calls" => names.map { |name| { "name" => name, "arguments" => {} } } },
         { "role" => "tool_response", "content" => parts.join("\n\n---\n\n") }]
      end
      write(1, [user("a"), *joined.call(%w[read execute], ["[read]\none\n\n---\n\ntwo", "ran as: execute command=b\n[execute]\nok"]),
                *joined.call(%w[read read], ["[read]\nx", "[y]\nx", "[read]\n#{denied("bundle b", "no.")}"])])
      expect(text_calls.map { |call| [call.outcome, call.result] }).to eq([["ok", "one\n\n---\n\ntwo"], %w[ok ok], ["none", nil], ["none", nil]])
      expect(@found.unmatched).to eq("ok" => 2, "blocked" => 1)
    end

    it "has empty arguments when it was made with none, and nil when they are left out" do
      write(1, [user("a"), *step(["read", nil, "x"])])
      expect([text_calls.first.args, calls.first.args]).to eq([{}, nil])
    end
  end

  describe "what is counted" do
    it "is what started since the midnight that many days ago, or at no known time" do
      write(1, [user("a", at: Time.utc(2026, 11, 22, 23, 59)), *run("x"), user("b", "t2", at: Time.utc(2026, 11, 23)), *run("x"), user("c", "t3", at: nil), *run("x")])
      expect(turns(days: 7).map { |turn| [turn.counted, turn.calls.first.counted] }).to eq([[false, false], [true, true], [true, true]])
      expect(@found.since).to eq("2026-11-23T00:00:00Z")
    end

    it "takes the turn record's time when the message has none" do
      write(1, [user("a", at: nil)], analytics: { "turn_records" => [{ "id" => "t1", "started_at" => iso(now - (20 * 86_400)) }] })
      expect(turns.first).to have_attributes(at: iso(now - (20 * 86_400)), counted: false)
    end

    it "leaves out a fork's copies, call by call: what the fork did in the turn it was made in counts" do
      copied = [user("a"), *run("x"), *run("y")]
      write(2, [*copied, *run("z"), user("b", "t2"), *run("y")], created: now - 60, parent_id: sid(1))
      write(1, [*copied, said("done")])
      expect(sessions.map { |session| [session.id, session.turns.map { |turn| [turn.counted, turn.calls.map(&:counted)] }] })
        .to eq([[sid(1), [[true, [true, true]]]], [sid(2), [[false, [false, false, true]], [true, [true]]]]])
    end

    it "counts one id met twice in a session once, and two old turns with the same words and no id twice" do
      write(1, [user("a"), user("a")])
      write(2, [user("go", nil), user("go", nil)])
      write(3, [user("go", nil, at: nil)])
      write(4, [user("go", nil, at: nil)])
      expect(sessions.map { |session| session.turns.map(&:counted) }).to eq([[true, false], [true, true], [true], [true]])
    end

    it "takes a fork's copy of a turn with no id by its time and words" do
      write(1, [user("go", nil)])
      write(2, [user("go", nil)], created: now - 60)
      expect(turns.map(&:counted)).to eq([true, false])
    end
  end

  describe "known key shapes" do
    let(:key) { "sk-ant-#{"k" * 24}" }

    def args(value) = write(1, [user("a"), *step(["login", value, "x"])]).then { text_calls.first.args }

    it "go from every text, after the controls that may split one" do
      write(1, [user("see #{key[0, 12]}\e#{key[12..]} in #{Dir.home}/x"), *step(["read", {}, "token=abc123 #{key}"]), said("it is #{key}")])
      expect(text_turns.first).to have_attributes(message: "see [redacted] in ~/x", answer: "it is [redacted]")
      expect(text_calls.first.result).to eq("token=[redacted] [redacted]")
    end

    it "go from an argument by its key too, whole, however deep and whatever its kind" do
      expect(args("password" => "two words", "token" => 12_345_678, "n" => { "api_key" => ["abcd", { "a" => "b" }], "list" => [{ "secret" => "s", "ok" => 1 }] },
                  "headers" => { "Authorization" => "Bearer abc" }, "tokens" => 5, "path" => "a"))
        .to eq("password" => "[redacted]", "token" => "[redacted]", "n" => { "api_key" => "[redacted]", "list" => [{ "secret" => "[redacted]", "ok" => 1 }] },
               "headers" => { "Authorization" => "[redacted]" }, "tokens" => 5, "path" => "a")
    end

    it "go from an argument's name, and from arguments that are no JSON object" do
      expect(args(key => "v", "n" => { key => 1 })).to eq("[redacted]" => "v", "n" => { "[redacted]" => 1 })
      expect(args("{ password=abc, #{key}")).to eq("{ password=[redacted], [redacted]")
      expect(args([key, 1])).to eq(["[redacted]", 1])
    end

    it "go from a tool's and a guard's name, which hold only a name" do
      write(1, [user("a"), *step([key, {}, denied("bundle #{key}", "no.")]), *step(["some words of a text", {}, "x"]),
                *step(["server/tool", {}, denied("rule a, some words of a text", "no.")]), *run("x", denied("bundle #{"g" * 90}", "no."))])
      expect(calls.map { |call| [call.tool, call.guard] }).to eq([["(unnamed)", "hook"], ["(unnamed)", nil], ["server/tool", "hook"], %w[execute hook]])
    end

    it "go from the folders, with the home as ~" do
      write(1, [user("a")], working_directory: "#{Dir.home}/token=abc/x", project_root: "#{Dir.home}/token=abc")
      expect(sessions.first).to have_attributes(project: "~/token=[redacted]", working_directory: "~/token=[redacted]")
    end

    it "are in nothing a value prints, nor is any other text, also when it was read" do
      write(1, [user("MARK #{key}"), *step(["read", { "MARK" => "MARK #{key}" }, "MARK #{key}"]), *run("MARK", denied("bundle b", "MARK.")), said("MARK #{key}")])
      found = sessions(include_text: true)
      expect(everything(found)).not_to match(/MARK|kkkk/)
      found.flat_map(&:turns).each { |turn| [turn.message, turn.answer, *turn.calls.flat_map { |call| [call.args, call.result] }] }
      expect(everything(found)).not_to match(/MARK|kkkk/)
      expect { Marshal.dump(found) }.to raise_error(TypeError)
    end

    it "wait in values that hold their own text alone, not the session's others" do
      write(1, [user("a"), *run("x"), said("b"), user("MARK", "t2", **PARTICIPANT)])
      held = text_turns.first.then { |turn| [turn, *turn.calls] }.flat_map { |value| value.instance_variables.map { |name| value.instance_variable_get(name) }.grep(Proc) }
      expect(held.map { |text| text.binding.receiver }).to eq([described_class] * 4)
    end
  end

  # The marker is in every text of the turn that is not to be read, a
  # result that imitates a deny too.
  describe "a turn or a step that is not to be read" do
    let(:fake) { denied("bundle MARK-guard", "MARK. The user was not asked. MARK") }

    def texts(turns) = turns.map { |turn| [turn.message, turn.answer, *turn.calls.flat_map { |call| [call.args, call.result] }] }

    def expect_no_mark
      [true, false].each do |include_text|
        found = sessions(include_text: include_text)
        expect([texts(found.flat_map(&:turns)).inspect, everything(found)].join).not_to include("MARK")
      end
    end

    it "gives nothing of a participant's turn but its facts, and your next turn's texts" do
      write(1, [user("MARK", **PARTICIPANT), *run("MARK", "MARK"), *step(["read", { "MARK" => "MARK" }, fake]), said("MARK"), user("mine", "t2"), said("yours")])
      expect_no_mark
      expect(texts(text_turns)).to eq([[nil, nil, nil, nil, nil, nil], %w[mine yours]])
      expect(text_turns.first).to have_attributes(by: "participant", counted: true)
      expect(text_calls.map { |call| [call.tool, call.outcome, call.guard, call.alike] }).to eq([["execute", "ok", nil, 1], ["read", "blocked", "hook", 2]])
    end

    it "calls an approval and a question nobody answered unanswered, not declined or ok" do
      nobody = ["Nobody answered this approval in time, so the call was not run. It needed approval (rule x): y.",
                "Nobody is answering in this turn, so the user was not asked; the call was not run. It needed approval (rule x): y."]
      no = "The user declined this call. It needed approval (rule x): y."
      asked = [%({"unanswered":true,"id":"q1","note":"Nobody answered in time"}), %({"unanswered":true,"note":"not asked"}), %({"dismissed":true,"id":"q1"})]
      steps = [*[*nobody, no].map { |text| step(["execute", { "command" => "ls" }, "Error: #{text}"]) },
               *asked.map { |json| step(["ask_user_question", { "question" => "?" }, json]) },
               step(["read", { "path" => "a" }, asked.first])]
      write(1, [user("a"), *steps.flatten, said("b")])
      expect(calls.map(&:outcome)).to eq(%w[unanswered unanswered declined unanswered unanswered ok ok])
    end

    it "gives no text of a turn a participant wrote a line into" do
      write(1, [user("a"), *run("x"), user("MARK", nil, kind: "input", source: "participant", author: "p:p1"), *run("MARK", "MARK"), said("MARK")])
      expect_no_mark
      expect(texts(text_turns)).to eq([[nil] * 6])
    end

    it "names the guard of a real deny there: its tool record says blocked" do
      record = { "turn_id" => "t1", "tool" => "execute", "iteration" => 1, "call_index" => 1, "status" => "blocked" }
      write(1, [user("a", **PARTICIPANT), *run("x", denied("bundle some-guard", "MARK"))], analytics: { "tool_records" => [record] })
      expect(calls.first.guard).to eq("some-guard")
      write(1, [user("a"), *run("x", fake)], analytics: { "tool_records" => [record.merge("status" => "ok")] })
      expect(calls.first.guard).to eq("hook")
    end

    it "gives no arguments and no result of a step with a hidden or masked part, and its facts" do
      %w[drop replace].each do |kind|
        [0, 1, 2].each do |at|
          hidden = step(["read", { "MARK" => "MARK" }, "MARK"], ["read", { "path" => "MARK" }, fake])
          hidden[at] = edited([hidden[at]], kind: kind, text: "masked").first
          write(1, [user("a"), *hidden, *run("shown", "too"), said("b")])
          expect_no_mark
          expect(texts(text_turns)).to eq([["a", "b", nil, nil, nil, nil, { "command" => "shown" }, "too"]])
          expect(calls.map(&:outcome)).to eq(%w[ok blocked ok])
        end
      end
    end

    it "gives a hidden or masked message and answer as the model reads them, and none while the edit isn't applied" do
      write(1, [*edited([user("MARK")], kind: "replace", text: "my key is gone"), *edited([said("MARK")], note: "old")])
      expect_no_mark
      expect(text_turns.first.message).to include("my key is gone")
      expect(text_turns.first.answer).to eq("(dropped by the user: old)")
      write(1, [*edited([user("MARK skill_MARK")], applied: nil), said("first"), *edited([said("MARK")], applied: nil, kind: "replace", text: "t")])
      expect_no_mark
      expect(text_turns.first).to have_attributes(message: nil, answer: nil)
    end

    it "gives what a forget saved space on: the agent may still read it" do
      write(1, [user("a"), *edited(run("x", "y"), kind: "forget", note: "n")])
      expect(text_calls.first).to have_attributes(args: { "command" => "x" }, result: "y")
    end
  end

  it "counts the texts you typed on question cards in the days, without the text, and says when they don't read" do
    card = ->(answer, at = (now - 60)) { { "type" => "question", "pending_question" => { "id" => "q", "created_at" => iso(at) }, "answer" => answer } }
    write(1, [user("a")])
    write(2, [user("b", "t2")])
    write(3, [user("c", "t3")])
    entries = [card.call({ "freeform" => "MARK" }), card.call({ "freeform" => "" }), card.call({ "freeform" => "x", "by" => "parent_agent" }),
               card.call({ "freeform" => "old" }, now - (20 * 86_400)), { "type" => "hook_notice" }]
    File.write(File.join(dir, sid(1), "cards.json"), JSON.generate("version" => 2, "entries" => entries))
    File.write(File.join(dir, sid(2), "cards.json"), "MARK")
    found = sessions(include_text: true)
    expect(found.map(&:card_texts)).to eq([1, nil, 0])
    expect(found.map { |session| session.turns.size }).to eq([1, 1, 1])
    expect(everything(found)).not_to include("MARK")
  end

  it "gives one session at a time, the oldest first, split and inline alike" do
    write(2, [user("b", "t2")], created: now - 60)
    write(1, [user("a")], split: true)
    order = []
    allow(Samagotchi::SessionMessages).to(receive(:read).and_wrap_original { |read, path| read.call(path).tap { order << :read } })
    described_class.read(project: :all, now: now) { |session| order << session.id }
    expect(order).to eq([:read, sid(1), :read, sid(2)])
  end

  it "counts a file that doesn't read, tells nothing of it, and reads the others" do
    write(1, [user("a")])
    write(2, [user("gone", "t2")], split: true)
    File.write(File.join(dir, sid(2), "messages-c0ffee02.jsonl"), "MARK-7f3".ljust(File.size(File.join(dir, sid(2), "messages-c0ffee02.jsonl"))))
    expect(turns.size).to eq(1)
    expect(@found.unreadable).to eq(1)
    expect(@found.inspect).not_to include("MARK")
  end

  it "passes an error of the caller's own block on: it is no unreadable file" do
    write(1, [user("a")])
    expect { described_class.read(project: :all, now: now) { raise ArgumentError, "mine" } }.to raise_error(ArgumentError, "mine")
  end

  it "wants a block, and days in the range" do
    expect { described_class.read(project: :all) }.to raise_error(ArgumentError, /do \|session\|/)
    expect { described_class.read(project: :all, days: 0) { nil } }.to raise_error(ArgumentError, /1 to 366/)
  end
end
