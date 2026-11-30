# frozen_string_literal: true

require "fileutils"
require "open3"
require "samagotchi/testing/rspec"

# The knowledge bundle's Store and Query through the real sqlite3 CLI
# (docs/internals/knowledge.md). These need a sqlite3 with FTS5 and -safe:
# they fail without one, so CI says so; SAMAGOTCHI_SKIP_SQLITE=1 skips them
# on a machine that has none.
RSpec.describe "The knowledge bundle's store", :bundle do
  before { skip "SAMAGOTCHI_SKIP_SQLITE=1" if ENV["SAMAGOTCHI_SKIP_SQLITE"] == "1" }

  let(:bundle) { shipped_bundle("knowledge") }
  let(:store_class) { bundle.namespace::Plugin::Store }
  let(:query) { bundle.namespace::Plugin::Query }
  let(:dir) { File.join(sandbox.state_dir, "plugins", "knowledge", "projects", "p") }
  let(:store) { store_class.new(dir, sqlite: bundle.plugin.sqlite).tap(&:ensure_schema!) }

  def item(key, body, source: "docs", title: key, updated_at: 1_700_000_000, line: 1)
    { source: source, key: key, title: title, ptr: "/x/#{key}", url: nil, path: "/x/#{key}", updated_at: updated_at,
      sig: "1:#{body.size}", chunks: [{ title: title, body: body, line: line }] }
  end

  def find(words, sources: %w[docs], **)
    store.search(query.build(query.words(words)), sources: sources, **)
  end

  it "finds the plugin usable on this machine's sqlite3 (the load probe)" do
    expect(bundle.plugin.unavailable).to be_nil
  end

  it "stores quotes, newlines and dot-commands as text, and matches by a hex MATCH" do
    evil = "x'; drop table items; --\n.shell echo PWNED\n.output /tmp/pwned"
    store.put([item("a.md", "the SSO login flow #{evil}", title: evil)])

    hits = find("login")
    expect(hits.map { |hit| hit["title"] }).to eq([evil])
    expect(hits.first["snippet"]).to include("«login»")
    expect(store.counts).to eq("docs" => { items: 1, chunks: 1 })
    expect(find(%("drop" AND 1=1 --))).to eq([])
  end

  it "replaces an item's chunks, deletes gone items, and keeps sources apart" do
    store.put([item("a.md", "alpha one"), item("b.md", "beta two"), item("n.md", "alpha notes", source: "notes")])
    store.put([item("a.md", "gamma three")])
    expect(find("alpha", sources: %w[docs notes]).map { |hit| hit["key"] }).to eq(["n.md"])
    expect(find("gamma").map { |hit| hit["key"] }).to eq(["a.md"])
    store.delete([%w[docs b.md]])
    expect(store.sigs("docs").keys).to eq(["a.md"])
    store.delete_source("notes")
    expect(store.counts.keys).to eq(["docs"])
  end

  it "filters by updated_at (since:) and ranks a title hit first" do
    store.put([item("old.md", "deploy steps", updated_at: 100), item("deploy.md", "the steps", title: "deploy guide",
                                                                                                  updated_at: 200)])
    expect(find("deploy").map { |hit| hit["key"] }).to eq(%w[deploy.md old.md])
    expect(find("deploy", since: 150).map { |hit| hit["key"] }).to eq(["deploy.md"])
  end

  it "ignores an rc file under XDG_CONFIG_HOME (-init /dev/null): the JSON stays parseable" do
    rc = File.join(ENV.fetch("XDG_CONFIG_HOME"), "sqlite3", "sqliterc")
    FileUtils.mkdir_p(File.dirname(rc))
    File.write(rc, "select 'RC-LOADED';\n.headers on\n.mode box\n")
    store.put([item("a.md", "login")])
    expect(find("login").size).to eq(1)
  end

  it "creates the db 0600 in a 0700 folder under a symlinked state dir (-nofollow can't create one)" do
    real = File.join(sandbox.root, "real-state")
    FileUtils.mkdir_p(real)
    link = File.join(sandbox.root, "linked-state")
    File.symlink(real, link)
    linked = store_class.new(File.join(link, "cat"), sqlite: bundle.plugin.sqlite)
    linked.ensure_schema!
    linked.put([item("a.md", "login")])

    db = File.join(real, "cat", "index.db")
    expect(File.stat(db).mode & 0o777).to eq(0o600)
    expect(File.stat(File.dirname(db)).mode & 0o777).to eq(0o700)
    expect(linked.search(query.build(["login"]), sources: ["docs"]).size).to eq(1)
  end

  it "searches a WAL db whose -wal and -shm are gone, and refuses a write on the search path" do
    store.put([item("a.md", "login")])
    %w[-wal -shm].each { |suffix| FileUtils.rm_f(File.join(store.dir, "index.db#{suffix}")) }
    expect(find("login").size).to eq(1)
    expect { store.select("insert into meta(k, v) values('x', 'y');", read_only: true) }
      .to raise_error(store_class::Error, /readonly/)
  end

  it "reads an empty -json answer as no rows" do
    expect(store.select("select 1 where 0;")).to eq([])
    expect(find("nothing")).to eq([])
  end

  it "answers a search during a write transaction without waiting" do
    store.put([item("a.md", "login")])
    stdin, stdout, wait = Open3.popen2(bundle.plugin.sqlite, *store_class::BASE_ARGS, File.join(store.dir, "index.db"))
    stdin.puts("begin immediate; insert into meta(k, v) values('lock', '1'); select 'held';")
    stdin.flush
    expect(stdout.gets).to eq("held\n")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect(find("login").size).to eq(1)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.5
  ensure
    stdin&.puts("rollback;")
    stdin&.close
    stdout&.close
    wait&.value
  end

  # The lock a sole connection takes opening or closing the db (WAL
  # recovery, the close-time checkpoint), held here by an exclusive-mode
  # connection: a search with no busy timeout read "database is locked".
  it "waits out another connection's exclusive lock (the busy timeout), then answers" do
    store.put([item("a.md", "login")])
    stdin, stdout, wait = Open3.popen2(bundle.plugin.sqlite, *store_class::BASE_ARGS, File.join(store.dir, "index.db"))
    stdin.puts("pragma locking_mode=exclusive; begin exclusive; commit; select 'held';")
    stdin.flush
    expect([stdout.gets, stdout.gets]).to eq(%W[exclusive\n held\n])
    release = Thread.new do
      sleep 0.3 # sleep-ok: the holder keeps its lock a while, under the busy timeout
      stdin.close
    end
    expect(find("login").size).to eq(1)
  ensure
    release&.join
    stdin&.close unless stdin&.closed?
    stdout&.close
    wait&.value
  end

  it "builds the db whole beside it and renames it in (a search never meets one half made)" do
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "index.db.new"), "a killed build's leftover")
    store.put([item("a.md", "login")])
    expect(Dir.children(store.dir).grep(/\.new/)).to eq([])
    expect(File.stat(File.join(store.dir, "index.db")).mode & 0o777).to eq(0o600)
    expect(store.select("pragma journal_mode;")).to eq([{ "journal_mode" => "wal" }])
    expect(find("login").size).to eq(1)
  end

  describe "the query" do
    it "drops words with no letter or digit, quotes the rest and makes the last a prefix" do
      expect(query.words(%(login -- "sso" ... é))).to eq(["login", %("sso"), "é"])
      expect(query.build(query.words(%(login "sso")))).to eq(%("login" AND """sso"""*))
      expect(query.build(%w[a b], op: "OR")).to eq(%("a" OR "b"*))
      expect(query.build(query.words("-- ..."))).to be_nil
    end

    it "finds by prefix and survives punctuation" do
      store.put([item("a.md", "the sqlite3 index and PROJ-12")])
      expect(find("sqli").size).to eq(1)
      expect(find("login --").size).to eq(0)
      expect(find("PROJ-12").size).to eq(1)
    end
  end
end
