# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require "tmpdir"
require "samagotchi/testing/rspec"
require "samagotchi/memory_bundle/installer"
require "samagotchi/pages"
require "samagotchi/pages/launch"
require "samagotchi/page_command"

# The reflect bundle as installed: a run (a real runner process, as `chi
# page run` and chi web's Refresh start it) over fixture sessions written as
# plain JSON (a session file, analytics.json, cards.json, with the writers'
# field names) under the sandbox's state. The golden's turns sit at noon UTC
# 2 to 12 days back, so its Last 24 hours table is empty whatever the hour;
# the 24-hour case has its own fixtures. Dates and the project's folder are
# masked in the golden. UPDATE_GOLDENS=1 rewrites it after an intended change.
RSpec.describe "The reflect bundle's page", :bundle do
  let(:shipped) { File.expand_path("..", __dir__) }
  let(:golden) { File.join(File.expand_path("fixtures", __dir__), "page_golden.json") }
  let(:day) { 86_400 }
  let(:noon) { Time.now.utc.then { |t| Time.utc(t.year, t.month, t.day, 12) } }
  # A git repository (realpath'd: its root is what the sessions carry).
  let(:repo) do
    File.realpath(Dir.mktmpdir("acme-client")).tap do |dir|
      system("git", "init", "-q", dir, exception: true)
      @made << dir
    end
  end
  let(:name) { File.basename(repo) }

  around do |example|
    @made = []
    saved = ENV.fetch("TZ", nil)
    ENV["TZ"] = "UTC"
    example.run
  ensure
    ENV["TZ"] = saved
    @made.each { |dir| FileUtils.rm_rf(dir) }
  end

  before do
    Samagotchi::MemoryBundle::Installer.new(source: shipped, name: "reflect", scope: "system", strict: true).run
  end

  def sessions_dir = File.join(Samagotchi::Paths.state_dir, "sessions")
  def iso(time) = time.utc.iso8601(3)
  def sid(n) = format("33333333-aaaa-4aaa-8aaa-%012d", n)
  def days_back(n) = noon - (n * day)

  # A session file (Session.list reads it) and its sidecars.
  def session(n, root: repo, updated: days_back(2), created: days_back(13), messages: [], turns: [], tools: [], cards: nil,
              **fields)
    id = sid(n)
    FileUtils.mkdir_p(File.join(sessions_dir, id))
    data = { "id" => id, "mode" => "assist", "model_name" => "main:m-big", "working_directory" => root,
             "created_at" => iso(created), "updated_at" => iso(updated), "title" => "SECRET-TITLE",
             "messages" => messages, "project_root" => root }.merge(fields.transform_keys(&:to_s))
    File.write(File.join(sessions_dir, "#{id}.json"), JSON.generate(data.compact))
    File.write(File.join(sessions_dir, id, "analytics.json"),
               JSON.generate("turn_records" => turns, "tool_records" => tools, "context" => { "window_tokens" => 200_000 }))
    File.write(File.join(sessions_dir, id, "cards.json"), JSON.generate("version" => 2, "turn_log" => [], "entries" => cards)) if cards
    id
  end

  def turn(id, at, status: "completed", **fields)
    { "id" => id, "status" => status, "started_at" => iso(at), "completed_at" => iso(at + 5), "model" => "m-big",
      "model_ref" => "main:m-big", "cost" => 0.01, "context_used_tokens" => 40_000 }.merge(fields.transform_keys(&:to_s))
  end

  def tool(turn_id, tool, status = "ok", iteration: 1, call_index: 1)
    { "id" => "#{turn_id}:#{iteration}:#{call_index}", "turn_id" => turn_id, "iteration" => iteration,
      "call_index" => call_index, "tool" => tool, "status" => status }
  end

  def failed(id, at, summary = "host main rejected the request: HTTP 404: model m-big not found")
    turn(id, at, status: "failed", model: nil, cost: 0, failure: { "summary" => summary, "error_class" => "HostError" })
  end

  def opening(turn_id, text = "SECRET-PROMPT") = { "role" => "user", "content" => text, "turn_id" => turn_id }
  def calls(*list) = { "role" => "model", "content" => "", "tool_calls" => list.map { |id, n, a| { "id" => id, "name" => n, "arguments" => a } } }
  def response(id, content) = { "role" => "tool_response", "content" => content, "tool_call_id" => id }

  def question(turn_id, rule, answer: nil, cancelled: nil)
    { "type" => "question", "in_turn" => true, "turn_id" => turn_id, "cancelled" => cancelled, "answer" => answer,
      "pending_question" => { "id" => "q-#{rule}-#{rand(1_000_000)}", "question" => "SECRET-COMMAND", "kind" => "approval",
                              "created_at" => iso(days_back(4)),
                              "approval" => { "tool" => "execute", "command" => "SECRET-COMMAND", "rule" => rule,
                                              "scopes" => %w[once session] } } }.compact
  end

  def schedules(*entries)
    File.write(File.join(Samagotchi::Paths.state_dir, "schedules.json"),
               JSON.generate("version" => 1, "updated_at" => iso(noon), "last_tick_at" => nil, "schedules" => entries))
  end

  def schedule(id, title, anchor)
    { "id" => id, "title" => title, "anchor" => anchor, "head" => anchor, "mode" => "chain", "prompt" => "reflect",
      "recurrence" => { "kind" => "every", "interval" => "1d" }, "next_due" => iso(noon + day), "skips" => 0,
      "max_skips" => 12, "failures" => 0, "max_failures" => 3, "enabled" => true, "created_at" => iso(days_back(5)),
      "history" => [] }
  end

  def run_page(launch_dir: repo)
    result = Samagotchi::Pages::Launch.run("reflect", launch_dir: launch_dir)
    expect(result).to be_ok, result.page.error&.message
    result.page
  end

  def texts(page) = page.blocks.select { |block| block["type"] == "text" }.map { |block| block["text"] }
  def tables(page) = page.blocks.select { |block| block["type"] == "table" }
  def table(page, label) = tables(page).find { |block| block["columns"].first["label"] == label }
  def column(block, key) = block["rows"].map { |row| row[block["columns"].index { |c| c["key"] == key }] }

  def settings(values)
    sandbox.config("bundles" => { "reflect" => values })
  end

  # Every kind of count: a person session with a failed turn, paired
  # errors, a cancel and approvals; a heartbeat with automatic turns, an
  # MCP error, steers and a hook's cancel; a delegate; a chain link; another
  # project.
  def standard_sessions
    session(1, first_turn_client_id: nil, updated: days_back(2),
               messages: [opening("t1"), calls(["c1", "read", { "path" => "a.rb" }]), response("c1", "[read]\nok"),
                          calls(["c2", "execute", { "command" => "rake spec" }]), response("c2", "[execute]\nexit: 1\nboom"),
                          { "role" => "model", "content" => "SECRET-ANSWER" },
                          opening("t2"), opening("t3"),
                          { "role" => "user", "kind" => "input", "content" => "SECRET-LINE", "at" => iso(days_back(6)) }],
               turns: [turn("t1", days_back(6)), failed("t2", days_back(6) + 60),
                       turn("t3", days_back(5), status: "canceled", cancellation_reason: "user")],
               tools: [tool("t1", "read"), tool("t1", "execute", "error", iteration: 2)],
               cards: [question("t1", "shell-touches-chi", answer: { "selected_indices" => [0] }),
                       question("t1", "shell-touches-chi", answer: { "selected_indices" => [1] }),
                       question("t3", "write-outside", answer: { "selected_indices" => [5], "by" => "parent_agent" }),
                       question("t3", "write-outside", cancelled: true),
                       { "type" => "hook_notice", "hook" => "plugin.rb (bundle skills)", "turn_id" => "t1", "text" => "x" }])
    session(2, first_turn_client_id: "system:schedule:beat0001", updated: days_back(3),
               messages: [opening("h1"), calls(["d1", "call_tool", { "tool" => "github/search_issues" }]),
                          response("d1", "[call_tool]\nError: rate limited"),
                          { "role" => "user", "kind" => "steer", "source" => "ruby", "content" => "x", "at" => iso(days_back(3)) }],
               turns: [turn("h1", days_back(3), automatic: true, model: "m-small", cost: 0.002, context_used_tokens: 9000),
                       turn("h2", days_back(3) + 600, automatic: true, model: "m-small", status: "canceled",
                                                      cancellation_reason: "hook", cancelled_by: "loop-guard"),
                       turn("h3", days_back(12), automatic: true, model: "m-small", status: "worker_stopped")],
               tools: [tool("h1", "call_tool", "error"), tool("h2", "execute"), tool("h2", "execute", "blocked", call_index: 2)])
    session(3, delegate: true, parent_id: sid(1), updated: days_back(4),
               turns: [turn("d1", days_back(4))], tools: [tool("d1", "execute"), tool("d1", "edit", "error", call_index: 2)])
    session(4, continues: sid(1), updated: days_back(2) + 60, turns: [turn("l1", days_back(2))])
    session(5, root: "/work/other-client", updated: days_back(2), turns: [turn("o1", days_back(2))])
  end

  # Dates and the project's folder as words, so the golden holds whatever day it runs.
  def masked(page)
    text = JSON.pretty_generate(page.blocks)
    text = text.gsub(repo, "PROJECT").gsub(Samagotchi::Paths.tilde(repo), "PROJECT").gsub(name, "NAME")
    "#{text.gsub(/\d{4}-\d\d-\d\d( \d\d:\d\d)?/, "DATE")}\n"
  end

  it "draws a project's 14 days from the folder it was typed in (golden)" do
    standard_sessions
    page = run_page
    actual = masked(page)
    File.write(golden, actual) if ENV["UPDATE_GOLDENS"]
    expect(actual).to eq(File.read(golden)), "page_golden.json changed: UPDATE_GOLDENS=1 rewrites it after an intended change"
    expect(page.title).to eq("Reflect: #{name}")
    expect(texts(page).first.lines.first(3).map(&:chomp))
      .to eq(["Project #{name} (#{Samagotchi::Paths.tilde(repo)}), picked by the folder chi page run was typed in.",
              texts(page).first.lines[1].chomp, "4 sessions (1 delegate, 1 chain link)."])
    expect(texts(page).first).to include("Other projects: other-client (1).")
    expect(JSON.generate(page.blocks)).not_to include("SECRET")
  end

  it "says there are no sessions with one text block and no table" do
    session(1, root: "/work/other-client", turns: [turn("o1", days_back(2))])
    page = run_page
    expect(page.title).to eq("Reflect: #{name}")
    expect(page.blocks.map { |block| block["type"] }).to eq(["text"])
    expect(texts(page).first).to end_with("No sessions in the last 14 days.")
  end

  it "picks the newest session you started's project with no launch folder, and says so" do
    session(1, first_turn_client_id: nil, updated: days_back(3), turns: [turn("a", days_back(3))])
    session(2, root: "/work/other-client", first_turn_client_id: "system:schedule:x1", updated: days_back(2),
               turns: [turn("b", days_back(2))])
    page = run_page(launch_dir: nil)
    expect(page.title).to eq("Reflect: #{name}")
    expect(texts(page).first.lines.first.chomp)
      .to eq("Project #{name} (#{Samagotchi::Paths.tilde(repo)}), picked by the newest session you started.")
  end

  it "leaves out a reflect schedule's anchor and its links, and counts them in the header" do
    anchor = session(1, turns: [turn("r0", days_back(5))])
    session(2, first_turn_client_id: "system:schedule:refl0001", turns: [turn("r1", days_back(4))])
    session(3, first_turn_client_id: "system:schedule:beat0001", turns: [turn("x1", days_back(4))])
    schedules(schedule("refl0001", "Reflect: acme", anchor), schedule("beat0001", "Heartbeat", sid(9)))
    page = run_page
    expect(texts(page).first).to include("1 session (0 delegates, 0 chain links); 2 reflect sessions left out.")
    expect(column(table(page, "Worst session"), "session")).to eq([sid(3)])
  end

  it "says the counts are lower bounds when a session's cards or notices are at their cap" do
    entries = (1..12).map { |i| question("t1", "r#{i}") } + (1..8).map { |i| { "type" => "card", "id" => "c#{i}" } } +
              (1..20).map { { "type" => "hook_notice", "hook" => "plugin.rb (bundle skills)", "turn_id" => "t1" } }
    session(1, turns: [turn("t1", days_back(3))], cards: entries)
    page = run_page
    expect(texts(page)).to include(start_with("At least: a session's cards keep only the last 20 questions and cards.\n"),
                                   "At least: a session's cards keep only the last 20 notices.")
  end

  it "shows a failed turn in Failures with its kind and in Failing calls with its line" do
    session(1, messages: [opening("f1")], turns: [failed("f1", days_back(3))])
    page = run_page
    failures = table(page, "Failure")
    expect([column(failures, "kind"), column(failures, "failed"), column(failures, "models")])
      .to eq([["host_model_not_found"], [1], ["main:m-big"]]) # its model_ref: the sandbox's config names no host main
    calls = table(page, "Failing call: session")
    expect(calls["rows"]).to eq([[sid(1)[0, 8], "f1", calls["rows"][0][2], "turn failed", "failed", nil,
                                  "host main rejected the request: HTTP 404: model m-big not found"]])
  end

  it "counts clean since: a failure's later turns in its session that didn't fail, and a tool's calls after its last error" do
    session(1, turns: [failed("f1", days_back(6)), turn("ok1", days_back(5)), turn("ok2", days_back(4)), turn("ok3", days_back(3))],
               tools: [tool("ok1", "read", "error"), tool("ok2", "read"), tool("ok3", "read"), tool("ok3", "read", call_index: 2)])
    page = run_page
    expect(column(table(page, "Failure"), "clean")).to eq([3])
    expect(column(table(page, "Tool"), "clean")).to eq([3])
  end

  it "fills Last 24 hours from the turns of the last day only" do
    session(1, updated: Time.now - 3600,
               turns: [turn("new", Time.now - 3600, cost: 0.5), turn("old", Time.now - (30 * 3600), cost: 0.25)],
               tools: [tool("new", "read", "error")])
    page = run_page
    recent = table(page, "Last 24 hours")
    all = recent["rows"].last
    keys = recent["columns"].map { |c| c["key"] }
    expect(keys.zip(all).to_h.slice("what", "turns", "tool_errors", "cost")).to eq("what" => "all, 24 hours", "turns" => 1, "tool_errors" => 1,
                                                                                   "cost" => 0.5)
    expect(column(table(page, "Turns (14 days)"), "turns").last).to eq(2)
  end

  it "adds the Turn text table with include_text" do
    settings("include_text" => true)
    session(1, messages: [opening("t1", "please fix it"), calls(["c1", "execute", { "command" => "x" }]),
                          response("c1", "[execute]\nexit: 1"), { "role" => "model", "content" => "could not" }],
               turns: [turn("t1", days_back(3))], tools: [tool("t1", "execute", "error")])
    page = run_page
    expect(table(page, "Turn text: session")["rows"]).to eq([[sid(1)[0, 8], "t1", "please fix it", "could not"]])
  end

  it "masks MCP names and the project with mask_names, keeps call_tool, and leaves the failing calls out" do
    settings("mask_names" => true)
    session(1, messages: [opening("t1"), calls(["c1", "call_tool", { "tool" => "github/search_issues" }]),
                          response("c1", "[call_tool]\nError: github says no")],
               turns: [turn("t1", days_back(3)), failed("t2", days_back(3) + 60)],
               tools: [tool("t1", "call_tool", "error"), tool("t1", "mcp__jira__find", "error", call_index: 2),
                       tool("t1", "jira/get_issue", "error", call_index: 3), tool("t1", "mcp__jira__find", "error", call_index: 4)])
    session(2, root: "/work/other-client", turns: [turn("o1", days_back(2))])
    page = run_page
    expect(page.title).to eq("Reflect: this project")
    expect(column(table(page, "Tool"), "tool")).to eq(%w[mcp:1 call_tool mcp:2])
    expect(table(page, "Failing call: session")).to be_nil
    expect(texts(page)).to include("Failing calls are left out (reflect.mask_names): it keeps your other sessions' " \
                                   "failing-call text off the page.")
    expect(texts(page).first).to start_with("Project this project, picked by")
    expect(texts(page).first).to include("1 other project in the window.")
    stored = JSON.generate(page.to_json_hash)
    [name, repo, Samagotchi::Paths.tilde(repo), "other-client", "github", "jira", "says no"].each do |word|
      expect(stored).not_to include(word)
    end
  end

  # 500 sessions with long Cyrillic results, long and many names, both caps
  # hit and include_text on: the page as `--format lines` prints it stays in
  # the budget a model reads in one execute output, within the page limits.
  it "stays within 40,000 characters and 60 KB as lines, and within the page's limits, at 500 sessions" do
    settings("include_text" => true)
    long = "Ошибка: файл не найден по пути /very/long/path/с/кириллицей " * 8
    500.times do |n|
      at = days_back((n % 12) + 2) + n
      ids = (1..3).map { |i| "t#{n}-#{i}" }
      messages = ids.flat_map do |id|
        [opening(id, "Почини это, пожалуйста #{long}"),
         calls(*(1..8).map { |c| ["#{id}c#{c}", "mcp__server#{n % 40}__tool_with_a_long_name_#{c}", { "q" => long }] }),
         *(1..8).map { |c| response("#{id}c#{c}", "[call_tool]\n#{long}") }, { "role" => "model", "content" => "Ответ #{long}" }]
      end
      cards = (1..20).map { |i| question(ids.first, "rule-with-a-long-owner-written-name-#{(n + i) % 50}", answer: { "selected_indices" => [0] }) } +
              (1..20).map { |i| { "type" => "hook_notice", "hook" => "plugin.rb (bundle bundle-#{(n + i) % 30})", "turn_id" => ids.first } }
      session(n + 1, updated: at + 60, model_name: "main:model-#{n % 25}", messages: messages, cards: cards,
                     turns: ids.each_with_index.map { |id, i| i.zero? ? failed(id, at, "HTTP 500 #{long}") : turn(id, at + i, model: "model-#{n % 25}") },
                     tools: ids.flat_map { |id| (1..8).map { |c| tool(id, "mcp__server#{n % 40}__tool_with_a_long_name_#{c}", "error", call_index: c) } })
    end
    page = run_page
    lines = Samagotchi::PageCommand.lines(page).join("\n")
    expect(lines.size).to be <= 40_000
    expect(lines.bytesize).to be <= 60 * 1024
    expect(JSON.generate(page.to_json_hash).bytesize).to be < Samagotchi::Pages::MAX_OUTPUT_BYTES
    expect(page.blocks.size).to be <= 20
    expect(table(page, "Failing call: session")).not_to be_nil
    expect(table(page, "Turn text: session")).not_to be_nil
    expect(texts(page)).to include(start_with("At least: a session's cards keep only the last 20 questions"))
  end
end
