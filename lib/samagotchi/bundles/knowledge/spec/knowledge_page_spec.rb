# frozen_string_literal: true

require "json"
require "fileutils"
require "open3"
require "time"
require "samagotchi/testing/rspec"

# The knowledge bundle's page as installed: a run (a real runner process, as
# `chi page run` and chi web's Refresh start it) over fixture catalogs
# written as the plugin writes them (queries.jsonl lines, catalog.json, an
# index.db made with the real sqlite3) under the sandbox's plugin data
# folder. Times sit at noon UTC on days relative to this ISO week's Monday,
# with TZ=UTC, so the weeks hold whatever day it runs; dates are masked in
# the golden. UPDATE_GOLDENS=1 rewrites it after an intended change.
RSpec.describe "The knowledge bundle's page", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:golden) { File.join(File.expand_path("fixtures", __dir__), "page_golden.json") }
  let(:day) { 86_400 }
  let(:monday) do
    today = Time.now.utc.to_date
    start = today - (today.cwday - 1)
    Time.utc(start.year, start.month, start.day, 12)
  end
  let(:data_dir) { sandbox.data_dir("knowledge") }
  let(:acme) { File.join(data_dir, "projects", "acme_1234abcd") }
  let(:system) { File.join(data_dir, "system") }
  let(:sqlite) { File.executable?("/usr/bin/sqlite3") ? "/usr/bin/sqlite3" : "sqlite3" }

  around do |example|
    saved = ENV.fetch("TZ", nil)
    ENV["TZ"] = "UTC"
    example.run
  ensure
    ENV["TZ"] = saved
  end

  before do
    skip "SAMAGOTCHI_SKIP_SQLITE=1" if ENV["SAMAGOTCHI_SKIP_SQLITE"] == "1"
  end

  def iso(time) = time.utc.iso8601(3)
  def at(days, seconds = 0) = iso(monday + (days * day) + seconds)

  def search(at, query, session: "s-1", hits: 1, top: [], ms: 40, **keys)
    { "at" => at, "session_id" => session, "toolkit" => "default", "model" => "MARKER-model-name", "catalog" => "MARKER-label",
      "query" => query, "words" => query.split, "sources" => [], "since" => nil, "hits" => hits, "top" => top, "stale" => [],
      "ms" => ms, "author" => "owner" }.merge(keys.transform_keys(&:to_s))
  end

  def follow(after, tool, arg) = { "after" => after, "tool" => tool, "arg" => arg }

  def log(dir, lines, file: "queries.jsonl", torn: nil)
    FileUtils.mkdir_p(dir)
    text = lines.map { |line| "#{JSON.generate(line)}\n" }.join
    File.write(File.join(dir, file), "#{text}#{torn}")
  end

  def catalog(dir, sources)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "catalog.json"), JSON.pretty_generate("sources" => sources, "seeded" => true))
  end

  def source(name, kind: "folder", items: 3, chunks: 4, refreshed: Time.now.to_i - 7200, **keys)
    { "name" => name, "kind" => kind, "location" => "/work/MARKER-location", "items" => items, "chunks" => chunks,
      "refreshed_at" => refreshed, "max_age" => "1h" }.merge(keys.transform_keys(&:to_s))
  end

  # An index.db with the tables the page reads: chunk_map (with hash and vec
  # once meaning search ran) and meta.
  def index(dir, chunks:, done: nil, meta: {})
    FileUtils.mkdir_p(dir)
    sql = ["create table meta(k text primary key, v text);", "insert into meta values('schema', '1');"]
    meta.each { |k, v| sql << "insert into meta values('#{k}', '#{v}');" }
    if done
      sql << "create table chunk_map(chunk integer primary key, item integer, line integer, hash text);"
      sql << "create table vec(hash text primary key, short blob, full blob);"
      chunks.times { |i| sql << "insert into chunk_map values(#{i + 1}, 1, 1, 'h#{i}');" }
      done.times { |i| sql << "insert into vec values('h#{i}', null, null);" }
    else
      sql << "create table chunk_map(chunk integer primary key, item integer, line integer);"
      chunks.times { |i| sql << "insert into chunk_map values(#{i + 1}, 1, 1);" }
    end
    _out, err, status = Open3.capture3(sqlite, File.join(dir, "index.db"), stdin_data: sql.join("\n"))
    raise err unless status.success?
  end

  # A saved session as chi writes it: its file and analytics.json, a turn for
  # each toolkit label (nil: from before chi saved it).
  def session(id, *kits, at: at(-1), **fields)
    dir = File.join(sandbox.state_dir, "sessions")
    FileUtils.mkdir_p(File.join(dir, id))
    File.write(File.join(dir, "#{id}.json"),
               JSON.generate({ "id" => id, "mode" => "assist", "model_name" => "MARKER-model", "working_directory" => "/work/acme",
                               "created_at" => at, "updated_at" => at, "messages" => [] }.merge(fields.transform_keys(&:to_s))))
    turns = kits.each_with_index.map do |kit, i|
      { "id" => "#{id}-t#{i}", "status" => "completed", "started_at" => at, "toolkit" => kit }.compact
    end
    File.write(File.join(dir, id, "analytics.json"), JSON.generate("turn_records" => turns, "tool_records" => []))
    id
  end

  def sid(n) = format("44444444-aaaa-4aaa-8aaa-%012d", n)

  def settings(values) = sandbox.config("bundles" => { "knowledge" => values })

  # A run, good or failed.
  def launch = Samagotchi::Testing::Pages.run(bundle_dir, "knowledge")

  def run_page
    run = launch
    expect(run).to be_ok, run.error
    run
  end

  def texts(page) = page.blocks.select { |block| block["type"] == "text" }.map { |block| block["text"] }
  def tables(page) = page.blocks.select { |block| block["type"] == "table" }
  def table(page, label) = tables(page).find { |block| block["columns"].first["label"] == label }
  def column(block, key) = block["rows"].map { |row| row[block["columns"].index { |c| c["key"] == key }] }
  def lines(page) = page.lines.join("\n")

  # Two catalogs: a project's with meaning search on (and a rotated log, a
  # torn last line, a pass that failed, a failing source), and the system
  # one, words only. Searches two weeks back, last week and this week; every
  # kind of first follow-up, a "searched again" across the two catalogs.
  def standard
    s1 = search(at(-14), "sso callback", hits: 2, top: ["/work/acme/docs/sso.md", "s:abcdef12-3456"], ms: 250,
                                         rank: "meaning", meaning_rank: "and", embed_ms: 18, scan_ms: 120)
    log(acme, [s1, follow(s1["at"], "execute", "cat /work/acme/docs/sso.md")], file: "queries.1.jsonl")
    s2 = search(at(-7), "gateway outage", hits: 0, ms: 300, rank: "meaning", meaning_rank: "or_fill", embed_ms: 20,
                                          scan_ms: 301, prev: nil)
    s3 = search(at(-7, 30), "gateway notes", top: ["memory_read notes project"], rank: "words", prev: s2["at"])
    s4 = search(at(-6), "MARKER-query /work/MARKER-path", session: "s-2", hits: 3, top: ["/work/acme/a.rb"], ms: 260,
                                                          rank: "meaning", meaning_rank: "and", embed_ms: 19, scan_ms: 301, prev: nil)
    s6 = search(at(0, 120), "retry ticket", session: "s-3", top: ["c:abc/jira"], rank: "words", prev: at(0, 60))
    log(acme, [s2, s3, follow(s3["at"], "memory_read", "notes"), s4, follow(s4["at"], "execute", "rg -n MARKER /work/MARKER-path"),
               s6, follow(s6["at"], "web_fetch", "https://MARKER-url")],
        torn: %({"at":"#{at(0, 500)}","query":"MARKER-torn))
    index(acme, chunks: 4, done: 3, meta: { "vec_model" => "MARKER-model", "vec_error" => "MARKER-error at /work/MARKER-path" })
    catalog(acme, [source("project-docs", skipped: { "too_big" => 2 }),
                   source("MARKER-source", last_error: "MARKER-error no such folder", last_error_at: Time.now.to_i)])

    s5 = search(at(0, 60), "readme setup", session: "s-3", top: ["/work/acme/README.md"], prev: nil)
    s7 = search(at(0, 600), "deploy steps", session: "s-4", hits: 2, prev: nil)
    s8 = search(at(0, 900), "nothing after", session: "s-5", prev: nil)
    log(system, [s5, follow(s5["at"], "read", "docs/other.md"), follow(s5["at"], "context_read", "jira"), s7,
                 follow(s7["at"], "execute", "git log -3"), s8])
    index(system, chunks: 2)
    catalog(system, [source("chi-memories", kind: "chi", items: 1, chunks: 2)])
  end

  def masked(page)
    "#{JSON.pretty_generate(page.blocks).gsub(/\d{4}-\d\d-\d\d|\d\d-\d\d \d\d:\d\d/, "DATE")}\n"
  end

  it "draws every catalog's searches, follow-ups, speed, last searches and sources (golden)" do
    standard
    page = run_page
    actual = masked(page)
    File.write(golden, actual) if ENV["UPDATE_GOLDENS"]
    expect(actual).to eq(File.read(golden)), "page_golden.json changed: UPDATE_GOLDENS=1 rewrites it after an intended change"
    expect(page.title).to eq("Knowledge")
    expect(page.blocks.size).to eq(10)
    expect(texts(page).first.lines.first).to match(/\A8 searches since \d{4}-\d\d-\d\d · 2 catalogs · meaning search: MARKER-model\n\z/)
    health = texts(page)[1].lines.map(&:chomp)
    expect(health).to eq(["median meaning scan 301 ms last week: time for the vector cache",
                          "project acme_1234abcd: 3 of 4 chunks indexed for meaning",
                          "project acme_1234abcd: last pass failed: MARKER-error at /work/MARKER-path",
                          "project acme_1234abcd: 1 source failing (MARKER-source)",
                          "system: words only (2 chunks, none indexed for meaning)"])
    ranking = table(page, "Ranking")
    expect(column(ranking, "rank")).to eq(["meaning off", "words (fallback)", "meaning · and", "meaning · or_fill"])
    expect(column(ranking, "searches")).to eq([3, 2, 2, 1])
    # s2 was searched again (s3 names it); s5 too, from the other catalog (s6).
    expect(column(ranking, "again")).to eq([33.3, 0.0, 0.0, 100.0])
    after = table(page, "After a search")
    expect(column(after, "kind").zip(column(after, "count")).to_h)
      .to eq("opened a hit (about)" => 2, "read something else" => 1, "grep / find" => 1, "other command" => 1, "other tool" => 1,
             "searched again" => 1, "nothing logged" => 1)
    last = table(page, "Last searches")
    expect(column(last, "query")).to eq(["nothing after", "deploy steps", "retry ticket", "readme setup", "MARKER-query /work/MARKER-path",
                                         "gateway notes", "gateway outage", "sso callback"])
    expect(column(last, "again")).to eq(%w[no no no yes no no yes] + [nil])
    expect(column(last, "hits")[6]).to eq("none")
    expect(column(table(page, "Source: catalog"), "source")).to eq(%w[MARKER-source project-docs chi-memories])
  end

  # Two kits of the user's, chi's own, a delegate, sessions from before the
  # toolkit was saved, and sessions that don't count.
  def by_toolkit
    s1 = search(at(-2), "a", session: sid(1), toolkit: "MARKER-review", hits: 2, top: ["/work/acme/a.md"], prev: nil)
    s2 = search(at(-2, 9), "b", session: sid(1), toolkit: "MARKER-review", hits: 0, prev: s1["at"])
    s3 = search(at(-2, 20), "c", session: sid(2), toolkit: "MARKER-review", prev: nil)
    log(acme, [s1, follow(s1["at"], "read", "/work/acme/a.md"), s2, s3])
    log(system, [search(at(-1), "d", session: sid(4), toolkit: "coordinator", prev: nil),
                 search(at(-1, 5), "e", session: sid(5), toolkit: "full"),
                 search(at(-1, 9), "f", session: "gone", toolkit: nil, prev: nil)])
    session(sid(1), "MARKER-review")
    session(sid(2), nil, "MARKER-review +web_fetch", delegate: true, parent_id: sid(4))
    session(sid(3), "MARKER-review", delegate: true, parent_id: sid(4))
    session(sid(4), "coordinator")
    session(sid(5), nil)
    session(sid(6), nil)
    session(sid(7), "MARKER-mine")
    session(sid(8), "coordinator -knowledge_search")
    session(sid(9), "coordinator", test_run: true)
    session(sid(10), "coordinator", scratch: true)
    session(sid(11))
  end

  it "splits searches and sessions by toolkit, a delegate and an older session too, with the page's own sums" do
    by_toolkit
    page = run_page
    kits = table(page, "By toolkit")
    expect(kits["rows"]).to eq([["MARKER-review", "2 of 3 (67%)", 3, 33.3, 33.3, 33.3],
                                ["unknown (older)", "1 of 2 (50%)", 1, 0.0, 0.0, 0.0],
                                ["coordinator", "1 of 1 (100%)", 1, 0.0, 0.0, 0.0],
                                ["full", nil, 1, 0.0, 0.0, nil],
                                ["MARKER-mine", "0 of 1 (0%)", 0, nil, nil, nil]])
    expect(kits["columns"].select { |c| c["key_column"] }.map { |c| c["key"] }).to eq(%w[sessions searches])
    total = column(kits, "searches").sum
    expect(total).to eq(column(table(page, "Ranking"), "searches").sum)
    expect(total).to eq(column(table(page, "After a search"), "count").sum)
    expect(texts(page).first).to start_with("#{total} searches since ")
    expect(lines(page)).to include("MARKER-review | 2 of 3 (67%) | 3 | 33.3 | 33.3 | 33.3\n")
    expect(texts(page)).to include(a_string_matching(/\ASessions are the ones chi still has with a turn in the last \d+ days, delegates too;/))
  end

  it "names only chi's own toolkits with mask" do
    by_toolkit
    settings("mask" => true)
    page = run_page
    expect(column(table(page, "By toolkit"), "kit")).to eq(["own kit 1", "unknown (older)", "coordinator", "full", "own kit 2"])
    expect(page.json).not_to include("MARKER")
  end

  it "counts a session as one that searched only for a search in the days its sessions cover" do
    old = search(at(-40), "a", session: sid(1), toolkit: "lean", prev: nil)
    log(system, [old, search(at(-1), "b", session: sid(2), toolkit: "lean", prev: nil)])
    session(sid(1), "lean")
    session(sid(2), "lean")
    page = run_page
    expect(table(page, "By toolkit")["rows"].first.first(3)).to eq(["lean", "1 of 2 (50%)", 2])
    expect(texts(page)).to include(start_with("Sessions are the ones chi still has with a turn in the last 14 days,"))
  end

  it "has no toolkit table with no searches, and no session counts when no search has a time" do
    session(sid(1), "lean")
    index(system, chunks: 2)
    expect(table(run_page, "By toolkit")).to be_nil
    log(system, [search("soon", "a", session: sid(1), toolkit: "lean")])
    page = run_page
    expect(table(page, "By toolkit")["rows"]).to eq([["lean", nil, 1, 0.0, 0.0, nil]])
    expect(texts(page)).not_to include(start_with("Sessions are"))
  end

  it "masks every name, text, path and date with mask, and leaves the last searches out" do
    standard
    settings("mask" => true)
    page = run_page
    stored = JSON.generate(page.blocks)
    printed = lines(page)
    [stored, printed.lines.drop(2).join].each do |text|
      expect(text).not_to include("MARKER")
      expect(text).not_to include("acme")
      expect(text).not_to match(/\d{4}-\d\d-\d\d/)
    end
    expect(table(page, "Last searches")).to be_nil
    expect(texts(page).first.lines.first).to eq("8 searches · 2 catalogs · meaning search: on\n")
    expect(texts(page)[1]).to include("catalog 1: last pass failed: yes", "catalog 1: 1 source failing\n")
    expect(column(table(page, "Week of"), "week")).to eq(["week 0", "week -1", "week -2"])
    expect(column(table(page, "Source: catalog"), "source")).to eq(["source 1", "source 2", "source 3"])
    expect(column(table(page, "Source: catalog"), "error")).to eq(["yes", nil, nil])
  end

  it "says an index it can't read on the catalog's health line, masked without the error, and renders the rest" do
    standard
    File.write(File.join(system, "index.db"), "MARKER not a database #{"x" * 200}")
    page = run_page
    expect(texts(page)[1]).to match(/^system: index unreadable: .+/)
    expect(table(page, "Ranking")).not_to be_nil
    settings("mask" => true)
    page = run_page
    expect(texts(page)[1]).to include("catalog 2: index unreadable\n").or end_with("catalog 2: index unreadable")
    expect(page.json).not_to include("MARKER")
  end

  it "fails with one fixed message under mask, naming no path, and with the error's own words without" do
    standard
    projects = File.join(data_dir, "projects")
    File.chmod(0o000, projects)
    skip "running as root: a 000 folder still reads" if File.readable?(projects)
    settings("mask" => true)
    result = launch
    expect(result).not_to be_ok
    expect(result.error).to eq("the knowledge page failed (mask is on: no details)")
    [result.stderr, lines(result)].each { |text| expect(text).not_to include("projects") }
    settings("mask" => false)
    expect(launch.error).to include("Permission denied")
  ensure
    File.chmod(0o700, projects) if projects
  end

  it "says a log it can't read on the catalog's health line, masked without the path, and odd values read as 0" do
    standard
    log(system, [search(at(0, 1000), "odd", hits: [1], ms: "slow")])
    catalog(system, [source("chi-memories", kind: "chi", items: "many", chunks: nil, skipped: "x", refreshed: "x")])
    page = run_page
    expect(column(table(page, "Last searches"), "hits").first).to eq("none")
    expect(column(table(page, "Source: catalog"), "items").last).to eq(0)
    log_file = File.join(acme, "queries.jsonl")
    File.chmod(0o000, log_file)
    skip "running as root: a 000 file still reads" if File.readable?(log_file)
    settings("mask" => true)
    page = run_page
    expect(texts(page)[1].lines.first).to eq("catalog 1: the query log is unreadable\n")
    expect(JSON.generate(page.blocks)).not_to include("queries")
  ensure
    File.chmod(0o600, log_file) if log_file
  end

  it "shows the last 30 searches, newest first" do
    log(system, (1..45).map { |n| search(at(0, n), "query #{n}", session: "s-#{n}", prev: nil) })
    page = run_page
    expect(column(table(page, "Last searches"), "query")).to eq((16..45).to_a.reverse.map { |n| "query #{n}" })
    expect(table(page, "Last searches")["columns"].map { |c| c["key"] }).not_to include("catalog")
  end

  it "warns of the scan at a last-week median over 300 ms, not at 300" do
    log(system, [search(at(-7), "a", rank: "meaning", scan_ms: 300), search(at(-6), "b", rank: "meaning", scan_ms: 300),
                 search(at(0), "c", rank: "meaning", scan_ms: 900)])
    expect(texts(run_page)[1]).not_to include("vector cache")
    log(system, [search(at(-7), "a", rank: "meaning", scan_ms: 301), search(at(-6), "b", rank: "meaning", scan_ms: 301)])
    expect(texts(run_page)[1].lines.first).to eq("median meaning scan 301 ms last week: time for the vector cache\n")
  end

  it "does not list a link beside a project catalog" do
    standard
    File.symlink(acme, File.join(data_dir, "projects", "acme_old"))

    page = run_page

    expect(lines(page)).not_to include("acme_old")
    expect(texts(page).first.lines.first).to include("· 2 catalogs ·")
  end

  it "says there is no knowledge data with one text block when the folder is absent or empty" do
    page = run_page
    expect(page.blocks).to eq([{ "type" => "text", "text" => "No knowledge searches or indexes on this machine yet." }])
    FileUtils.mkdir_p(File.join(data_dir, "projects", "empty"))
    expect(run_page.blocks.size).to eq(1)
    expect(File.exist?(File.join(data_dir, "system"))).to be(false)
  end

  # 60 catalogs with long errors and 30 sources each: the page as `--format
  # lines` prints it stays in what one execute output keeps whole.
  it "stays within 40,000 characters and 60 KB as lines and within the page's limits with many catalogs" do
    long = "Ошибка: нет такой папки /very/long/path/с/кириллицей " * 6
    60.times do |n|
      dir = File.join(data_dir, "projects", format("project-with-a-long-name-%03d", n))
      log(dir, (1..20).map { |i| search(at(-(i % 10), n), "#{long} #{i}", session: "s-#{n}-#{i}", rank: "meaning", scan_ms: 200, prev: nil) })
      index(dir, chunks: 3, done: 1, meta: { "vec_model" => "model-#{n}", "vec_error" => long })
      catalog(dir, (1..30).map { |i| source("source-with-a-long-name-#{i}", last_error: i.odd? ? long : nil) })
    end
    page = run_page
    printed = lines(page)
    expect(printed.size).to be <= 40_000
    expect(printed.bytesize).to be <= 60 * 1024
    expect(page.blocks.size).to be <= 20
    expect(texts(page)[1]).to match(/\n\+\d+ more catalogs\z/)
    expect(column(table(page, "Source: catalog"), "catalog").last).to eq("+1760 more sources")
  end
end
