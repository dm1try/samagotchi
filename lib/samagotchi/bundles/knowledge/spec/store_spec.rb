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

  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:bundle) { load_bundle(bundle_dir) }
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

  it "drops an older schema version's index and builds it again" do
    store.put([item("a.md", "login")])
    store.select("update meta set v = '0' where k = 'schema';")
    store.ensure_schema!
    expect(store.schema_version).to eq(store_class::SCHEMA_VERSION)
    expect(find("login")).to eq([])
  end

  it "leaves a newer chi's index as it is: nothing dropped or written, NewerSchema" do
    store.put([item("a.md", "login")])
    store.select("update meta set v = '#{store_class::SCHEMA_VERSION.to_i + 1}' where k = 'schema';")
    db = File.join(store.dir, "index.db")
    inode = File.stat(db).ino
    tables = store.select("select name from sqlite_master order by name;")

    expect(store.newer?).to be(true)
    expect { store.ensure_schema! }.to raise_error(store_class::NewerSchema, /newer chi's index \(schema 2, this chi's is 1\)/)
    expect(File.stat(db).ino).to eq(inode)
    expect(store.select("select name from sqlite_master order by name;")).to eq(tables)
    expect(find("login").size).to eq(1)
  end

  it "reads no schema version, and isn't newer, with no db" do
    fresh = store_class.new(File.join(sandbox.root, "none"), sqlite: bundle.plugin.sqlite)
    expect(fresh.schema_version).to be_nil
    expect(fresh.newer?).to be(false)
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

  describe "vectors (meaning search's additive tables)" do
    let(:vectors) { bundle.namespace::Plugin::Vectors }

    def vector(hot) = Array.new(768, 0.0).tap { |vec| vec[hot] = 1.0 }

    def embed_pending(hot = 0)
      rows = store.pending(64)
      store.put_vectors(rows.map { |row| { hash: row["hash"], short: vectors.short(vector(hot)), full: vectors.full(vector(hot)) } })
      rows
    end

    def columns = store.select("select name from pragma_table_info('chunk_map');").map { |row| row["name"] }

    it "finds the CLI's sha3() under -safe, and says why on a sqlite3 that has none" do
      expect(store_class.sha3_refusal(bundle.plugin.sqlite)).to be_nil
      broken = sandbox.fake_executable("sqlite3-nosha3", "echo 'Parse error: no such function: sha3' >&2; exit 1")
      expect(store_class.sha3_refusal(broken)).to eq("Parse error: no such function: sha3")
    end

    it "reads a db in the previous release's shape as one with no vectors, never an error" do
      store.put([item("a.md", "alpha one"), item("b.md", "beta two")])
      expect(store.vectors?).to be(false)
      expect(columns).not_to include("hash")
      expect(store.vector_coverage(sources: %w[docs])).to eq(total: 2, done: 0)
      expect(store.short_vectors(sources: %w[docs])).to eq([])
      expect(store.full_vectors([1])).to eq([])
      expect(store.pending(10)).to eq([])
      expect(store.vector_meta).to eq({})
    end

    it "upgrades it in place: column and table added, hashes filled, vectors put; keyword search works throughout" do
      store.put([item("a.md", "alpha one"), item("b.md", "beta two")])
      store.ensure_vectors!
      store.ensure_vectors! # again: no second column
      expect(columns.count("hash")).to eq(1)
      expect(find("alpha").size).to eq(1)
      expect(store.pending(10)).to eq([]) # no hash yet
      store.hash_chunks
      expect(store.pending(10).map { |row| row["hash"] }).to all(match(/\A[0-9a-f]{32}\z/))
      embed_pending
      expect(store.vector_coverage(sources: %w[docs])).to eq(total: 2, done: 2)
      expect(store.short_vectors(sources: %w[docs]).map { |row| [row["key"], row["s"].size] })
        .to contain_exactly(["a.md", 512], ["b.md", 512])
      expect(find("alpha").size).to eq(1)

      # A put by code that knows nothing of hash (the previous release's PUT is today's): found by its words,
      # without a vector until the next pass.
      store.put([item("c.md", "gamma three")])
      expect(find("gamma").size).to eq(1)
      expect(store.vector_coverage(sources: %w[docs])).to eq(total: 3, done: 2)
      store.hash_chunks
      expect(embed_pending.size).to eq(1)
      expect(store.vector_coverage(sources: %w[docs])).to eq(total: 3, done: 3)
    end

    it "keys a vector by its chunk's text: a reused chunk id never gets the old text's vector" do
      store.put([item("a.md", "alpha one"), item("z.md", "zulu last")])
      store.ensure_vectors!
      store.hash_chunks
      embed_pending
      last = store.select("select max(chunk) as c from chunk_map;").first["c"]
      store.delete([%w[docs z.md]])
      store.put([item("y.md", "yankee new")])
      expect(store.select("select max(chunk) as c from chunk_map;").first["c"]).to eq(last) # the id is reused
      expect(store.short_vectors(sources: %w[docs]).map { |row| row["key"] }).to eq(["a.md"])
      expect(store.full_vectors([last])).to eq([])
      store.hash_chunks
      expect(store.pending(10).map { |row| row["body"] }).to eq(["yankee new"])
      store.sweep_vectors
      expect(store.select("select count(*) as n from vec;").first["n"]).to eq(1)
    end

    it "keeps one vector for two chunks of the same text, and records a rejected text as done without one" do
      store.put([item("a.md", "same text", title: "t"), item("b.md", "same text", title: "t"), item("c.md", "rejected")])
      store.ensure_vectors!
      store.hash_chunks
      rows = store.pending(10)
      expect(rows.size).to eq(2)
      rejected = rows.find { |row| row["body"] == "rejected" }
      store.put_vectors([{ hash: rejected["hash"], short: nil, full: nil }])
      embed_pending
      expect(store.vector_coverage(sources: %w[docs])).to eq(total: 3, done: 3)
      expect(store.short_vectors(sources: %w[docs]).map { |row| row["key"] }).to contain_exactly("a.md", "b.md")
      chunk = store.short_vectors(sources: %w[docs]).first["chunk"]
      expect(store.full_vectors([chunk]).first["f"].size).to eq(1536)
      expect(store.chunk_rows([chunk]).first).to include("chunk" => chunk, "source" => "docs", "snippet" => "same text",
                                                         "score" => nil, "part" => 0, "line" => 1)
    end

    it "filters the vectors by source, since and skip as a search does" do
      store.put([item("a.md", "alpha", updated_at: 100), item("b.md", "beta", updated_at: 200),
                 item("n.md", "notes", source: "notes")])
      store.ensure_vectors!
      store.hash_chunks
      embed_pending
      keys = ->(**opts) { store.short_vectors(**opts).map { |row| row["key"] }.sort }
      expect(keys.call(sources: %w[docs])).to eq(%w[a.md b.md])
      expect(keys.call(sources: %w[docs], since: 150)).to eq(%w[b.md])
      expect(keys.call(sources: %w[docs notes], skip: [%w[docs a.md]])).to eq(%w[b.md n.md])
    end

    it "refuses a hash that isn't one (the vectors' literals)" do
      store.ensure_vectors!
      expect { store.put_vectors([{ hash: "x'); drop table items; --", short: nil, full: nil }]) }
        .to raise_error(store_class::Error, /not a chunk hash/)
    end

    it "records the model (a reset empties vec) and the last pass's error, cleared by nil" do
      store.put([item("a.md", "alpha")])
      store.ensure_vectors!
      store.hash_chunks
      embed_pending
      store.reset_vectors("model-b")
      expect(store.vector_meta).to eq("vec_model" => "model-b")
      expect(store.vector_coverage(sources: %w[docs])).to eq(total: 1, done: 0)
      store.vec_error = "the embedding server isn't up"
      expect(store.vector_meta["vec_error"]).to eq("the embedding server isn't up")
      store.vec_error = nil
      expect(store.vector_meta).not_to have_key("vec_error")
    end
  end
end
