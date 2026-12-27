# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require "samagotchi/testing/rspec"

# The Guards page as installed: a real runner process over made-up sessions
# under the sandbox's state. What a turn and a call are is runtime.turns' own
# spec (spec/saved_turns_spec.rb); this is the facts about a block, the signs,
# the guards' real words, and what the page shows.
RSpec.describe "The reflect bundle's Guards page", :bundle do
  mark = "MARK-7f3"

  def sid(n) = format("77777777-aaaa-4aaa-8aaa-%012d", n)

  def denied(source, reason) = "Error: denied by guardrail (#{source}): #{reason}"
  def loop_guard = denied("bundle loop-guard", "repeated call. The user was not asked. You already ran it (MARK-7f3).")
  def slow = denied("bundle slow-commands", "slow command. MARK-7f3")
  def near_miss(word, name) = denied("hook known_names, bundle known-names", "\"#{word}\" in the command is 1 edit away from the known name \"#{name}\".")

  # A session with one turn of execute calls: [command, result] each.
  def session(n, *calls, at: Time.now - 86_400)
    saved(n, [opening(at: at), *calls.flat_map { |command, result| step(["execute", { "command" => command }, result]) }], at: at)
  end

  def opening(turn_id = "t#{@turns = @turns.to_i + 1}", at: Time.now - 86_400, **fields)
    { "role" => "user", "content" => "MARK-7f3", "turn_id" => turn_id, "client_id" => "web:t", "at" => at.iso8601(3) }.merge(fields.transform_keys(&:to_s))
  end

  # One step: the model's message with the calls ([tool, arguments, result]), then a result each.
  def step(*calls)
    ids = calls.map { "c#{@calls = @calls.to_i + 1}" }
    [{ "role" => "model", "content" => "", "tool_calls" => calls.zip(ids).map { |(tool, args, _), id| { "id" => id, "name" => tool, "arguments" => args } } },
     *calls.zip(ids).map { |(tool, _, result), id| { "role" => "tool_response", "content" => "[#{tool}] #{result}", "tool_call_id" => id } }]
  end

  def hidden(messages) = messages.map { |message| message.merge("edits" => { "self" => { "kind" => "drop", "by" => "user", "applied_at" => Time.now.iso8601 } }) }
  def participant = { client_id: "participant:p", author: "p:p" }

  def saved(n, messages, at: Time.now - 86_400, analytics: nil, **fields)
    id = sid(n)
    dir = File.join(sandbox.state_dir, "sessions")
    FileUtils.mkdir_p(File.join(dir, id))
    data = { "id" => id, "mode" => "assist", "model_name" => "main:m", "working_directory" => "/work/acme", "project_root" => "/work/acme",
             "title" => "MARK-7f3", "created_at" => at.iso8601, "updated_at" => Time.now.iso8601, "messages" => messages }
    File.write(File.join(dir, "#{id}.json"), JSON.generate(data.merge(fields.transform_keys(&:to_s))))
    File.write(File.join(dir, id, "analytics.json"), JSON.generate(analytics)) if analytics
  end

  def run_page(**params)
    run = Samagotchi::Testing::Pages.run(File.expand_path("..", __dir__), "guards", params: params)
    expect(run).to be_ok, run.error
    run
  end

  def texts(page) = page.blocks.filter_map { |block| block["text"] }.join("\n")
  def tables(page) = page.blocks.select { |block| block["type"] == "table" }
  # A table's rows as {column label => cell}.
  def rows(table) = table["rows"].map { |row| table["columns"].map { |column| column["label"] }.zip(row).to_h }

  it "counts each guard's blocks, the next steps and the ones that look wrong, with no text of a session" do
    session(1, %w[MARK-7f3 ok], ["MARK-7f3", loop_guard], ["MARK-7f3", loop_guard])
    session(2, %w[MARK-7f3 ok], %w[MARK-7f3 ok], ["MARK-7f3", loop_guard], %w[other ok])
    session(3, %w[ls acne], ["ls acne", near_miss("acne", "acme")])
    session(4, ["x", denied("rule r, config", "MARK-7f3")])
    page = run_page
    expect(page.title).to eq("Guards")
    expect(texts(page)).to match(/\ATool calls your guards blocked: all projects, the last 14 days and today, since \d{4}-\d\d-\d\d\.\n5 blocks in 4 sessions\. 3 look wrong\./)
    day = (Time.now - 86_400).strftime("%Y-%m-%d")
    few = "few: read the cases"
    expect(tables(page).size).to eq(1)
    expect(tables(page).first["rows"].map { |row| row.map { |cell| cell.is_a?(Hash) ? cell.values.first : cell } })
      .to eq([["loop-guard", 3, "2 of 3", 2, 1, 1, 0, 1, day, day, few],
              ["known-names", 1, "1 of 1", 1, 0, 0, 0, 1, day, day, few],
              ["your rules", 1, "no sign for it", 1, 0, 0, 0, 1, day, nil, few]])
    expect(texts(page)).to include("What looks wrong:\n- loop-guard, 2: the turn had fewer than 2 earlier results of the same call.\n- loop-guard, 0:",
                                   "- known-names, 1: the blocked word was already in an earlier result, as a whole word.\n- known-names, 0:",
                                   "its mode is ask, correct or notify")
    expect(page.json).not_to match(/MARK|acne|acme/)
  end

  it "gives a guard with no rule plain counts: no sign, no line under the table, no reason in its case" do
    session(1, ["a", denied("bundle other-guard", "no")], %w[a ok])
    page = run_page(show: "cases")
    expect(rows(tables(page).first)).to match([include("Guard" => "other-guard", "Blocks" => 1, "Look wrong" => "no sign for it",
                                                       "Next: same call" => 1, "Last that looks wrong" => nil)])
    expect(rows(tables(page).last)).to match([include("Why it looks wrong" => nil, "Reason" => "no", "Next call" => "execute command=a")])
    expect(texts(page)).to include("0 look wrong")
    expect(texts(page)).not_to include("What looks wrong:")
  end

  it "drops the note of few blocks at ten, and says slow-commands has no sign but how long its tasks ran" do
    session(1, *Array.new(10) { |i| ["c#{i}", slow] })
    page = run_page
    expect(rows(tables(page).first)).to match([include("Blocks" => 10, "Look wrong" => "no sign for it", "Note" => nil)])
    expect(texts(page)).to include("- slow-commands: no sign. How long the tasks took instead isn't known (known for 0 of 10).")
  end

  it "shows the cases when asked: at most 20, those that look wrong first, then the newest" do
    session(1, %w[ls acne], ["ls acne", near_miss("acne", "acme")], ["ls acme", "ok"], at: Time.now - (3 * 86_400))
    session(2, *Array.new(25) { |i| ["slow #{i}", slow] })
    page = run_page(show: "cases")
    cases = rows(tables(page).last)
    expect(cases.size).to eq(20)
    expect(cases.first).to include("Guard" => "known-names", "Tool" => "execute", "Why it looks wrong" => "word seen before",
                                   "Reason" => "\"acne\" in the command is 1 edit away from the known name \"acme\".",
                                   "Blocked call" => "command=ls acne", "Next call" => "execute command=ls acme")
    expect(cases[1]).to include("Blocked call" => "command=slow 24", "Next call" => "(the turn ended)", "Why it looks wrong" => nil)
    expect(page.json).to include(sid(1))
    expect(texts(page)).to include("20 of 26 blocks, those that look wrong first", "stays in this page's saved result")
  end

  it "keeps the cases and other guards' names off the page with mask_names, and says so" do
    sandbox.config("bundles" => { "reflect" => { "mask_names" => true } })
    session(1, ["a", slow], ["b", denied("bundle secret-guard", "MARK-7f3")], ["c", denied("rule r, config", "MARK-7f3")])
    page = run_page(show: "cases")
    expect(tables(page).size).to eq(1)
    expect(rows(tables(page).first).map { |row| row["Guard"] }).to contain_exactly("slow-commands", "guard 1", "guard 2")
    expect(texts(page)).to include("The cases are left out (reflect.mask_names is on)")
    expect(page.json).not_to match(/MARK|secret-guard/)
  end

  # Each session's number and why its block looks wrong (but slow-commands', which has no sign).
  def whys(page)
    rows(tables(page).last).reject { |row| row["Guard"] == "slow-commands" }.to_h { |row| [Integer(row["Session"][-3..], 10), row["Why it looks wrong"]] }.sort.to_h
  end

  it "finds a file written between two same calls: for a command any, for a read that file, for a memory its name" do
    edit = ->(path) { step(["edit", { "path" => path }, "ok"]) }
    twice = ->(tool, args) { step([tool, args, "ok"]) + step([tool, args, "ok"]) }
    blocked = ->(tool, args) { step([tool, args, loop_guard]) }
    read = ["read", { "path" => "/work/acme/a.rb" }]
    memory = ["memory_read", { "name" => "notes" }]
    make = ["execute", { "command" => "make" }]
    nobody = ["read", { "path" => "~nosuchuser9/x" }]
    between = { 1 => [make, edit["b.rb"]], 2 => [read, edit["a.rb"]], 3 => [read, edit["lib/a.rb"]], 4 => [memory, step(["write", { "path" => "/m/notes.md" }, "ok"])],
                5 => [memory, step(["memory_write", { "name" => "other" }, "ok"])], 6 => [make, step(["edit", { "path" => "b.rb" }, "Error: no match"])],
                7 => [["web_search", { "q" => "a" }], edit["a"]], 8 => [nobody, edit["b.rb"]], 9 => [nobody, edit["~nosuchuser9/x"]],
                10 => [make, hidden(edit["b.rb"])], 11 => [read, hidden(edit["a.rb"])] }
    between.each { |n, (call, written)| saved(n, [opening, *twice[*call], *written, *blocked[*call]]) }
    changed = "file changed"
    expect(whys(run_page(show: "cases")))
      .to eq(1 => changed, 2 => changed, 3 => nil, 4 => changed, 5 => nil, 6 => nil, 7 => nil, 8 => nil, 9 => changed, 10 => changed, 11 => nil)
  end

  it "counts the turn's earlier results of the same call: no other turn's, other call's or denied one's" do
    run = ->(command, result = "ok") { step(["execute", { "command" => command }, result]) }
    saved(1, [opening, *run["make"], *run["make"], opening, *run["make"], *run["make -k"], *run["make", slow], *run["make", loop_guard]])
    saved(2, [opening, *hidden(run["make"]), *step(["execute", { "command" => " make ", "description" => "again" }, "ok"]), *run["make", loop_guard]])
    expect(whys(run_page(show: "cases"))).to eq(1 => "not a repeat", 2 => nil)
  end

  it "looks for the blocked word in the session's earlier results: whole, in your home's name too, not where chi took it out" do
    run = ->(command, result) { step(["execute", { "command" => command }, result]) }
    home = File.basename(Dir.home)
    { 1 => "src/acne/x", 2 => "acnes", 3 => near_miss("acne", "acme"), 4 => "API_TOKEN=acne" }
      .each { |n, result| saved(n, [opening, *run["ls", result], opening, *run["ls acne", near_miss("acne", "acme")]]) }
    saved(5, [opening, *run["pwd", "#{Dir.home}/proj"], *run["ls", near_miss(home, "#{home}x")]])
    saved(6, [opening, *run["x", near_miss("AcmeTools", "acme_tools")]])
    saved(7, [opening, *run["ls", "token=abcdef"], *run["x", near_miss("sk-ant-#{"k" * 20}", "acme")]])
    saved(8, [opening, *hidden(run["ls", "acne"]), *run["ls acne", near_miss("acne", "acme")]])
    saved(9, [opening(**participant), *run["ls", "acne"], opening, *run["ls acne", near_miss("acne", "acme")]])
    seen = "word seen before"
    page = run_page(show: "cases")
    expect(whys(page)).to eq(1 => seen, 2 => nil, 3 => nil, 4 => nil, 5 => seen, 6 => "same letters", 7 => nil, 8 => nil, 9 => nil)
    expect(page.json).not_to include("kkkk")
  end

  it "says how long the tasks took, one waited for in the next turn too" do
    at = Time.now - 80_000
    task = step(["task_create", { "command" => "make" }, "task_id: 7-a\nstatus: running\ncreated_at: #{at.utc.iso8601}"])
    wait = step(["task_wait", { "task_id" => "7-a" }, "task_id: 7-a\nstatus: completed\nexit_code: 0"])
    record = ->(turn, seconds) { { "tool_records" => [{ "turn_id" => turn, "tool" => "task_wait", "iteration" => 3, "call_index" => 1, "completed_at" => (at + seconds).utc.iso8601 }] } }
    saved(1, [opening("a"), *step(["execute", {}, slow]), *task, *wait], analytics: record["a", 130])
    saved(2, [opening("b"), *step(["execute", {}, slow]), *task, opening("c"), *wait], analytics: record["c", 200])
    saved(3, [opening("d"), *step(["execute", {}, slow]), *task])
    expect(texts(run_page)).to include("- slow-commands: no sign. The task started instead took 130 to 200 seconds (known for 2 of 3).")
  end

  it "counts a block once when a fork copied it, and what the fork did after in that turn" do
    turn = [opening("t"), *step(["execute", { "command" => "a" }, slow])]
    saved(1, turn, at: Time.now - 86_400)
    saved(2, [*turn, *step(["execute", { "command" => "b" }, slow])], at: Time.now - 80_000)
    expect(rows(tables(run_page).first)).to match([include("Blocks" => 2, "Sessions" => 2)])
  end

  it "finds the next step: the same tool's call in the next step, else the first, in the same turn" do
    blocked = step(["execute", { "command" => "a" }, slow])
    saved(1, [opening, *blocked, *step(["read", {}, "x"], ["execute", { "command" => "b" }, "x"])])
    saved(2, [opening, *blocked, *step(["read", {}, "x"]), *step(["execute", { "command" => "a" }, "x"])])
    saved(3, [opening, *blocked, opening, *step(["execute", { "command" => "a" }, "x"])])
    saved(4, [opening, *blocked, { "role" => "user", "kind" => "input", "content" => "hurry" }, *step(["execute", { "command" => "a" }, "x"])])
    expect(rows(tables(run_page).first)).to match([include("Next: same call" => 1, "Next: same tool, changed" => 1, "Next: another tool" => 1, "Next: turn ended" => 1)])
  end

  it "shows no text of a case in a participant's turn or with a hidden step, and counts it" do
    call = ->(result) { step(["execute", { "command" => "MARK-7f3" }, result]) }
    saved(1, [opening(**participant), *call[slow], *call["ok"]], analytics: { "tool_records" => [{ "turn_id" => "t1", "tool" => "execute", "iteration" => 1, "call_index" => 1, "status" => "blocked" },
                                                                                                 { "turn_id" => "t1", "tool" => "execute", "iteration" => 2, "call_index" => 1, "status" => "ok" }] })
    saved(2, [opening, *step(["execute", { "command" => "x" }, denied("bundle slow-commands", "no")]), *hidden(call["ok"])])
    page = run_page(show: "cases")
    expect(rows(tables(page).last)).to match([include("Reason" => "(not shown)", "Blocked call" => nil, "Next call" => nil)] * 2)
    expect(rows(tables(page).first)).to match([include("Guard" => "slow-commands", "Blocks" => 2, "Next: same tool, changed" => 1, "Next: same call" => 1)])
    expect(page.json).not_to include("MARK")
  end

  it "takes known key shapes out of a case, an argument's by its name, and cuts after that" do
    saved(1, [opening, *step(["login", { "password" => "hunter2 zz", "n" => { "api_key" => "abcd1234" }, "x" => "#{"y" * 245} sk-ant-#{"k" * 40}" }, denied("bundle g", "no")])])
    call = rows(tables(run_page(show: "cases")).last).first["Blocked call"]
    expect(call).to start_with('password=[redacted] n={"api_key":"[redacted]"} x=yyy').and end_with("…")
    expect(call.size).to eq(300)
    expect(call).not_to include("kkk")
  end

  # The words the page reads are the bundles' own: what they say today.
  describe "the shipped guards' words" do
    def guard(name, **settings) = load_bundle(File.expand_path("../../#{name}", __dir__), settings: settings.transform_keys(&:to_s))

    it "are read from known-names: its word and name" do
      verdict = guard("known-names", names: ["jonathandoe"]).tool_call({ name: "execute", content: "ls /home/jonathndoe" })
      session(1, ["ls", "/home/jonathndoe"], ["ls /home/jonathndoe", "Error: #{verdict.deny_text}"])
      expect(rows(tables(run_page).first)).to match([include("Guard" => "known-names", "Look wrong" => "1 of 1")])
    end

    it "are read from loop-guard, and its quote of the result stays off the page" do
      loops = guard("loop-guard")
      call = { name: "execute", content: "make" }
      verdicts = Array.new(3) do
        loops.tool_call(call).tap { loops.fire(:after_tool_call, tool: "execute", output: "[execute]\nQUOTED") }
      end
      session(1, ["make", "Error: #{verdicts.last.deny_text}"])
      page = run_page(show: "cases")
      expect(rows(tables(page).last)).to match([include("Guard" => "loop-guard", "Why it looks wrong" => "not a repeat", "Reason" => "repeated call.")])
      expect(page.json).not_to include("QUOTED")
    end
  end

  it "says so when there is nothing, and tells only the number of a file that doesn't read" do
    session(1, %w[a ok])
    path = File.join(sandbox.state_dir, "sessions", "#{sid(2)}.json")
    File.write(path, "{ #{mark}")
    page = run_page(days: 30)
    expect(texts(page)).to match(/the last 14 days and today.*\nNo blocks\.\n1 file didn't read\./)
    expect(tables(page)).to eq([])
    expect(page.json).not_to include(mark)
  end
end
