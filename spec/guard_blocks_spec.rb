# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "spec_helper"
require "samagotchi/guard_blocks"
require "samagotchi/testing/rspec"

# The calls a guard blocked (runtime.guard_blocks, docs/pages.md): made-up
# session files as plain JSON, inline and split, under a tmp XDG_STATE_HOME,
# read at a fixed now.
RSpec.describe Samagotchi::GuardBlocks do
  let(:now) { Time.utc(2026, 11, 30, 12) }

  around do |example|
    Dir.mktmpdir("guard-blocks") do |tmp|
      with_env("XDG_STATE_HOME" => File.join(tmp, "state"), "TZ" => "UTC") { example.run }
    end
  end

  def iso(time) = time.utc.iso8601(3)
  def sid(n) = format("66666666-aaaa-4aaa-8aaa-%012d", n)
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

  def user(content, turn_id = "t1", at: now - 600, **fields)
    { "role" => "user", "content" => content, "turn_id" => turn_id, "at" => at && iso(at) }.merge(fields.transform_keys(&:to_s)).compact
  end

  def denied(source, reason, tool: "execute") = "[#{tool}] Error: denied by guardrail (#{source}): #{reason}"

  LOOP = ["bundle loop-guard", "repeated call. The user was not asked. You already ran this exact call 2 times this turn and it " \
                               "returned the same result each time (QUOTED (x)). Don't repeat it. Try a different approach."].freeze
  SLOW = ["bundle slow-commands", "slow command. The user was not asked. This command ran past the execute limit (120 s)."].freeze

  def near_miss(word, name)
    ["hook known_names, bundle known-names",
     "\"#{word}\" in the command is 1 edit away from the known name \"#{name}\". The user was not asked. Retry with \"#{name}\"."]
  end

  # One step: the model's message with +calls+ ([name, arguments, result]),
  # then a result each.
  def step(*calls)
    @ids = @ids.to_i
    ids = calls.map { "c#{@ids += 1}" }
    [{ "role" => "model", "content" => "", "tool_calls" => calls.zip(ids).map { |(name, args, _), id| { "id" => id, "name" => name, "arguments" => args } } },
     *calls.zip(ids).map { |(name, _, result), id| { "role" => "tool_response", "content" => result.sub(/\A(?!\[|ran as)/, "[#{name}]\n"), "tool_call_id" => id } }]
  end

  def run(command, result = "ok", **more) = step(["execute", { "command" => command }.merge(more.transform_keys(&:to_s)), result])
  def blocked(source, command = "make") = run(command, denied(*source))

  def read(**) = described_class.read(project: :all, now: now, **)
  def blocks(**) = read(**).blocks
  def only(**) = blocks(**).then { |list| list.size == 1 ? list.first : raise("#{list.size} blocks") }

  describe "what counts as a block" do
    it "is a result that opens with a deny, not one that quotes it, a declined call or a legacy hook's" do
      write(1, [user("go"), *run("cat log", "stdout:\n#{denied("bundle x", "no")}"),
                *run("a", "[execute] Error: The user declined this call. It needed approval (rule r, config): x."),
                *run("b", "[execute] Error: blocked by guardrail: no"), *blocked(["bundle x", "no"])])
      expect(only).to have_attributes(session_id: sid(1), at: iso(now - 600), guard: "x", tool: "execute", next_step: "ended")
    end

    it "finds one behind a corrected call's line" do
      write(1, [user("go"), *run("a", "ran as: execute command=b\n#{denied("bundle x", "no")}")])
      expect(only.guard).to eq("x")
    end

    it "reads split and inline sessions alike" do
      write(1, [user("go"), *blocked(LOOP)], split: true)
      write(2, [user("go", "t2"), *blocked(LOOP)])
      expect(blocks.map(&:session_id)).to eq([sid(1), sid(2)])
    end

    it "names the guard by the last part, whatever the rule's id holds" do
      { "bundle loop-guard" => "loop-guard", "hook known_names, bundle known-names" => "known-names", "rule a, b, config" => "your rules",
        "rule participant, core" => "chi", "core" => "chi", "hook" => "hook", "rule alone" => "hook", "rule x, nah" => "nah" }
        .each { |decider, guard| expect(described_class.guard_of(decider)).to eq(guard) }
    end
  end

  describe "results joined in one entry (no call ids)" do
    def joined(calls, parts)
      [user("go"), { "role" => "model", "content" => "", "tool_calls" => calls.map { |name, args| { "name" => name, "arguments" => args } } },
       { "role" => "tool_response", "content" => parts.join("\n\n---\n\n") }]
    end

    it "gives each call its own, one behind a corrected call's line and one that holds the separator too" do
      write(1, joined([["read", { "path" => "a" }], ["execute", { "command" => "b" }], ["execute", { "command" => "c" }]],
                      ["[read]\none\n\n---\n\ntwo", "ran as: execute command=b\n#{denied("bundle x", "no")}", "[execute]\nok"]))
      expect(only(include_text: true)).to have_attributes(tool: "execute", call: "command=b")
    end

    it "takes the whole entry for a single call's result" do
      write(1, joined([["execute", { "command" => "cat log" }]], ["[execute]\nx", denied("bundle x", "no")]))
      expect(blocks).to eq([])
    end

    it "counts a block it can't match to a call, and never guesses" do
      write(1, joined([["read", {}], ["execute", {}]], ["[read]\nx", "[y]\nx", denied("bundle x", "no")]))
      expect([read.blocks, read.unpaired]).to eq([[], 1])
    end
  end

  describe "the next step" do
    def next_step(*after) = write(1, [user("go"), *blocked(LOOP), *after]).then { only(include_text: true) }

    it "is the same call (execute's description aside), the same tool or another" do
      expect(next_step(*run(" make ", "ok", description: "again")).next_step).to eq("same")
      expect(next_step(*run("make -k"))).to have_attributes(next_step: "changed", next_call: "execute command=make -k")
      expect(next_step(*step(["read", { "path" => "a" }, "x"])).next_step).to eq("other")
    end

    it "finds the same tool behind another in a step of several, not in the step after" do
      expect(next_step(*step(["read", {}, "x"], ["execute", { "command" => "b" }, "x"])).next_call).to eq("execute command=b")
      expect(next_step(*step(["read", {}, "x"]), *run("make")).next_step).to eq("other")
    end

    it "ends with the turn, not at a line typed into it" do
      expect(next_step({ "role" => "model", "content" => "done" }, user("next", "t2"), *run("make"))).to have_attributes(next_step: "ended", next_call: nil)
      expect(next_step(user("hurry", nil, kind: "input"), *run("make")).next_step).to eq("same")
    end
  end

  describe "a repeated call's facts" do
    def facts(*before, tool: ["execute", { "command" => "make" }])
      write(1, [user("before", "t0"), *run("make"), user("go"), *before, *step([*tool, denied(*LOOP, tool: tool.first)])])
      blocks.last.then { |block| [block.repeats, block.written_between] }
    end

    it "counts the turn's earlier results of the same call: no other turn's, other call's or denied one's" do
      expect(facts).to eq([0, nil])
      expect(facts(*run("make"), *run("make", "ok", description: "x"), *run("make -k"), *blocked(LOOP))).to eq([2, false])
    end

    it "reads a dropped step as it was stored" do
      drop = { "edits" => { "e1" => { "kind" => "drop", "on" => true } } }
      expect(facts(*run("make").map { |m| m.merge(drop) }, *run("make"))).to eq([2, false])
    end

    it "sees a file written after the last one, by a write that worked" do
      edit = step(["edit", { "path" => "a.rb" }, "ok"])
      failed = step(["edit", { "path" => "a.rb" }, "[edit] Error: no match"])
      expect(facts(*run("make"), *edit)).to eq([1, true])
      expect(facts(*edit, *run("make"), *failed)).to eq([1, false])
    end

    it "asks the same file of a read, by its path in the session's folder, and a memory by its name" do
      reading = ["read", { "path" => "/work/proj/a.rb" }]
      expect(facts(*step([*reading, "x"]), *step(["edit", { "path" => "a.rb" }, "ok"]), tool: reading)).to eq([1, true])
      expect(facts(*step([*reading, "x"]), *step(["edit", { "path" => "lib/a.rb" }, "ok"]), tool: reading)).to eq([1, false])
      memory = ["memory_read", { "name" => "notes" }]
      expect(facts(*step([*memory, "x"]), *step(["write", { "path" => "/m/notes.md" }, "ok"]), tool: memory)).to eq([1, true])
      expect(facts(*step([*memory, "x"]), *step(["memory_write", { "name" => "other" }, "ok"]), tool: memory)).to eq([1, false])
    end

    it "says nothing of a file for another tool" do
      search = ["web_search", { "q" => "a" }]
      expect(facts(*step([*search, "x"]), *step(["edit", { "path" => "a" }, "ok"]), tool: search)).to eq([1, nil])
    end
  end

  describe "a near miss's facts" do
    def facts(word, name, *before)
      write(1, [user("go"), *before, *blocked(near_miss(word, name))])
      only.then { |block| [block.word_seen, block.same_letters] }
    end

    it "sees the word in an earlier result, as a whole word, and not in a corrected call's line" do
      expect(facts("acne", "acme", *run("ls", "src/acne/x"))).to eq([true, false])
      expect(facts("acne", "acme", *run("ls", "acnes"), *run("x", "ran as: execute command=acne\n[execute]\nok"))).to eq([false, false])
    end

    it "leaves an earlier denial of the same word out" do
      write(1, [user("go"), *blocked(near_miss("acne", "acme")), *blocked(near_miss("acne", "acme"))])
      expect(blocks.map(&:word_seen)).to eq([false, false])
    end

    it "sees the known name behind case and punctuation" do
      expect(facts("AcmeTools", "acme_tools")).to eq([false, true])
    end

    it "has none for another guard" do
      write(1, [user("go"), *blocked(LOOP)])
      expect(only).to have_attributes(word_seen: nil, same_letters: nil)
    end
  end

  describe "how long the task of a slow command ran" do
    let(:task) { step(["task_create", { "command" => "make" }, "[task_create]\ntask_id: 7-a\nstatus: running\ncreated_at: 2026-11-30T11:00:00Z"]) }
    let(:wait) { step(["task_wait", { "task_id" => "7-a" }, "[task_wait]\ntask_id: 7-a\nstatus: completed\nexit_code: 0"]) }
    let(:record) { { "turn_id" => "t1", "tool" => "task_wait", "iteration" => 3, "call_index" => 1, "completed_at" => "2026-11-30T11:02:10.400Z" } }

    it "goes from its start to the end of the wait" do
      write(1, [user("go"), *blocked(SLOW), *task, *wait], analytics: { "tool_records" => [record] })
      expect(only.task_seconds).to eq(130)
    end

    it "is unknown with no finished wait, or records that don't match the calls" do
      write(1, [user("go"), *blocked(SLOW), *task], analytics: { "tool_records" => [record] })
      write(2, [user("go", "t2"), *blocked(SLOW), *task, *wait], analytics: { "tool_records" => [record] })
      write(3, [user("go", "t3"), *blocked(SLOW), *run("other")])
      expect(blocks.map(&:task_seconds)).to eq([nil, nil, nil])
    end
  end

  describe "when" do
    it "leaves out a block older than the period in a session updated inside it" do
      write(1, [user("old", "t1", at: now - (12 * 86_400)), *blocked(LOOP), user("new", "t2"), *blocked(SLOW)])
      expect(blocks(days: 10).map(&:guard)).to eq(["slow-commands"])
      expect(blocks(days: 14).map(&:guard)).to eq(%w[loop-guard slow-commands])
    end

    it "takes the turn record's time when the message has none, and keeps a block with neither" do
      write(1, [user("a", "t1", at: nil), *blocked(LOOP)], analytics: { "turn_records" => [{ "id" => "t1", "started_at" => iso(now - 300) }] })
      write(2, [user("b", "t2", at: nil), *blocked(LOOP)])
      expect(blocks.map { |block| [block.session_id, block.at] }).to eq([[sid(2), nil], [sid(1), iso(now - 300)]])
    end
  end

  it "counts a block once when a fork copied it, the older session's, and two alike in one session twice" do
    turn = [user("go"), *blocked(LOOP), *blocked(LOOP)]
    write(2, turn, created: now - 60, parent_id: sid(1))
    write(1, turn)
    expect(blocks.map(&:session_id)).to eq([sid(1), sid(1)])
  end

  describe "the texts" do
    let(:messages) { [user("go"), *blocked(near_miss("acne", "acme"), "ls acne"), *run("ls acme")] }

    it "come only when asked for" do
      write(1, messages)
      expect(only).to have_attributes(reason: nil, call: nil, next_call: nil)
      expect(only(include_text: true))
        .to have_attributes(reason: "\"acne\" in the command is 1 edit away from the known name \"acme\".",
                            call: "command=ls acne", next_call: "execute command=ls acme")
    end

    it "are redacted before the cut, on one line" do
      write(1, [user("go"), *blocked(SLOW, "echo\n#{"x" * 270} sk-ant-#{"k" * 40}\e[31m #{"y" * 99}")])
      text = only(include_text: true).call
      expect(text).to start_with("command=echo xxx").and end_with("…")
      expect(text).not_to match(/k{4}|\e/)
      expect(text.size).to eq(300)
    end

    it "leave out the advice after the reason, where loop-guard quotes the earlier result" do
      write(1, [user("go"), *blocked(LOOP)])
      expect(only(include_text: true).reason).to eq("repeated call.")
    end

    it "stay out of a participant's turn, whose facts still count" do
      messages[0] = user("go", author: "p:p1", client_id: "participant:p1")
      write(1, messages)
      expect(only(include_text: true)).to have_attributes(reason: nil, call: nil, next_call: nil, next_step: "changed")
    end

    it "stay out when a message of either step is hidden or masked, and a forget doesn't count" do
      (1..4).each do |at|
        { "drop" => nil, "replace" => nil, "forget" => "command=ls acne" }.each do |kind, call|
          list = messages.dup
          list[at] = list[at].merge("edits" => { "e1" => { "kind" => kind } })
          write(1, list)
          expect(only(include_text: true).call).to eq(call)
        end
      end
    end
  end

  # A page keeps what it is given, and a failed one its error.
  it "holds no text of a session without include_text" do
    mark = "MARK-7f3"
    write(1, [user("go #{mark}"), *run(mark, mark), *run(mark, denied("rule #{mark}, bundle x", mark)), *run(mark, mark)], title: mark)
    write(2, [user("go"), *run(mark, denied(*near_miss(mark, mark)))])
    expect(read.blocks.size).to eq(2)
    expect(read.inspect).not_to include(mark)
  end

  it "counts a file that doesn't read, tells nothing of it, and reads the others" do
    write(1, [user("go"), *blocked(LOOP)])
    write(2, [user("gone", "t2")], split: true)
    File.write(File.join(dir, sid(2), "messages-c0ffee02.jsonl"), "MARK-7f3".ljust(File.size(File.join(dir, sid(2), "messages-c0ffee02.jsonl"))))
    write(3, [user("gone", "t3")], split: true)
    File.delete(File.join(dir, sid(3), "messages-c0ffee02.jsonl"))
    result = read
    expect([result.blocks.size, result.unreadable]).to eq([1, 2])
    expect(result.inspect).not_to include("MARK")
  end

  # The words it reads are the bundles' own: what they say today.
  describe "the shipped guards' words", :bundle do
    def bundle(name, **settings) = load_bundle(File.expand_path("../lib/samagotchi/bundles/#{name}", __dir__), settings: settings.transform_keys(&:to_s))

    it "reads known-names' word and name" do
      verdict = bundle("known-names", names: ["jonathandoe"]).tool_call({ name: "execute", content: "ls /home/jonathndoe" })
      decider, reason = "Error: #{verdict.deny_text}".match(described_class::DENIED).captures
      expect([described_class.guard_of(decider), *reason.match(described_class::NEAR_MISS).captures]).to eq(%w[known-names jonathndoe jonathandoe])
    end

    it "reads loop-guard's name, and its quote of the result is in the advice" do
      guard = bundle("loop-guard")
      call = { name: "execute", content: "make" }
      verdicts = Array.new(3) do
        guard.tool_call(call).tap { guard.fire(:after_tool_call, tool: "execute", output: "[execute]\nQUOTED") }
      end
      decider, reason = "Error: #{verdicts.last.deny_text}".match(described_class::DENIED).captures
      expect(described_class.guard_of(decider)).to eq("loop-guard")
      reason, advice = reason.split(Samagotchi::Guardrails::Verdict::NOT_ASKED)
      expect([reason, advice]).to match([/\Arepeated call\. \z/, /QUOTED/])
    end
  end
end
