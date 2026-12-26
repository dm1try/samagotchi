# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require "samagotchi/testing/rspec"

# The Guards page as installed: a real runner process over made-up sessions
# under the sandbox's state. What counts as a block, and the facts about it,
# are runtime.guard_blocks' own spec (spec/guard_blocks_spec.rb); this is the
# signs and what the page shows.
RSpec.describe "The reflect bundle's Guards page", :bundle do
  mark = "MARK-7f3"

  def sid(n) = format("77777777-aaaa-4aaa-8aaa-%012d", n)

  def denied(source, reason) = "Error: denied by guardrail (#{source}): #{reason}"
  def loop_guard = denied("bundle loop-guard", "repeated call. The user was not asked. You already ran it (MARK-7f3).")
  def slow = denied("bundle slow-commands", "slow command. MARK-7f3")
  def near_miss(word, name) = denied("hook known_names, bundle known-names", "\"#{word}\" in the command is 1 edit away from the known name \"#{name}\".")

  # A session with one turn of execute calls: [command, result] each.
  def session(n, *calls, at: Time.now - 86_400)
    id = sid(n)
    dir = File.join(sandbox.state_dir, "sessions")
    FileUtils.mkdir_p(File.join(dir, id))
    list = [{ "role" => "user", "content" => "MARK-7f3", "turn_id" => "t#{n}", "client_id" => "web:t", "at" => at.iso8601(3) }]
    calls.each_with_index do |(command, result), i|
      list << { "role" => "model", "content" => "", "tool_calls" => [{ "id" => "c#{i}", "name" => "execute", "arguments" => { "command" => command } }] }
      list << { "role" => "tool_response", "content" => "[execute] #{result}", "tool_call_id" => "c#{i}" }
    end
    File.write(File.join(dir, "#{id}.json"),
               JSON.generate("id" => id, "mode" => "assist", "model_name" => "main:m", "working_directory" => "/work/acme",
                             "project_root" => "/work/acme", "title" => "MARK-7f3", "created_at" => at.iso8601,
                             "updated_at" => Time.now.iso8601, "messages" => list))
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
    expect(texts(page)).to match(/\ATool calls your guards blocked: all projects, the last 14 days, since \d{4}-\d\d-\d\d\.\n5 blocks in 4 sessions\. 3 look wrong\./)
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

  it "says so when there is nothing, and tells only the number of a file that doesn't read" do
    session(1, %w[a ok])
    path = File.join(sandbox.state_dir, "sessions", "#{sid(2)}.json")
    File.write(path, "{ #{mark}")
    page = run_page(days: 30)
    expect(texts(page)).to match(/the last 14 days.*\nNo blocks\.\n1 file didn't read\./)
    expect(tables(page)).to eq([])
    expect(page.json).not_to include(mark)
  end
end
