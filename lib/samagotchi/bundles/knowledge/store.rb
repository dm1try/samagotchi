# frozen_string_literal: true

# The knowledge bundle's first part (manifest.yml plugin: parts:): Store, one
# catalog's SQLite FTS5 index, through the sqlite3 CLI (no gem). The rules
# (docs/internals/knowledge.md):
# - every run is `sqlite3 -init /dev/null -safe -bail -nofollow [-json] DB`
#   with the SQL on stdin (after `.timeout BUSY_MS`), never argv, and no
#   shell: no rc file is read
#   (a user's .mode would break the JSON), -safe refuses .shell, ATTACH,
#   readfile() and the rest, -nofollow a db reached through a symlink;
# - the SQL text is constant per operation: every value, and the MATCH
#   string, goes in as a hex literal (cast(x'…' as text)), JSON arrays
#   read with json_each; numbers are Integer()s;
# - the folder is realpath'd once and index.db made here, 0600, before the
#   CLI opens it (-nofollow can't create one): built whole as index.db.new
#   and renamed into place, so a search never sees it half made;
# - searches open it read-write with `pragma query_only=1` first (Apple's
#   -readonly fails on a WAL db whose -wal/-shm are gone) and never wait on
#   a write transaction (WAL); the exclusive lock a sole connection takes
#   when it opens or closes the db (WAL recovery, the close-time checkpoint)
#   is waited out by the busy timeout, every run's, a few ms in practice;
# - -json prints nothing, not [], for no rows.
require "fileutils"
require "json"
require "open3"

class Plugin
  class Store
    # A sqlite3 run failed: its first error line.
    class Error < StandardError; end

    SCHEMA_VERSION = "1"
    DB = "index.db"
    BASE_ARGS = ["-init", File::NULL, "-safe", "-bail", "-nofollow"].freeze
    # Every run's busy timeout: what it waits on is another sqlite3's
    # open/close-time exclusive lock (and a writer, another's transaction).
    BUSY_MS = 2000
    # A batch's JSON stays well under the CLI's line and memory limits.
    BATCH_BYTES = 1_500_000

    SCHEMA = <<~SQL
      pragma journal_mode=wal;
      create table if not exists meta(k text primary key, v text);
      create table if not exists items(id integer primary key, source text, key text, title text, ptr text, url text,
                                       path text, updated_at integer, sig text, unique(source, key));
      create table if not exists chunk_map(chunk integer primary key, item integer, line integer);
      create index if not exists chunk_map_item on chunk_map(item);
      create virtual table if not exists chunks using fts5(title, body, tokenize='porter unicode61');
      insert or ignore into meta(k, v) values('schema', '#{SCHEMA_VERSION}');
      select v from meta where k = 'schema';
    SQL

    # Upserts a batch of items (their old chunks gone) and inserts their
    # chunks: temp.batch holds the JSON array, one row per item.
    PUT = <<~SQL
      create temp table batch as select value as v from json_each(cast(%<json>s as text));
      create temp table keys as select json_extract(v, '$.source') as s, json_extract(v, '$.key') as k from temp.batch;
      delete from chunks where rowid in (select chunk from chunk_map where item in
        (select id from items where (source, key) in (select s, k from temp.keys)));
      delete from chunk_map where item in (select id from items where (source, key) in (select s, k from temp.keys));
      insert into items(source, key, title, ptr, url, path, updated_at, sig)
        select json_extract(v, '$.source'), json_extract(v, '$.key'), json_extract(v, '$.title'), json_extract(v, '$.ptr'),
               json_extract(v, '$.url'), json_extract(v, '$.path'), json_extract(v, '$.updated_at'), json_extract(v, '$.sig')
        from temp.batch where true
        on conflict(source, key) do update set title = excluded.title, ptr = excluded.ptr, url = excluded.url,
          path = excluded.path, updated_at = excluded.updated_at, sig = excluded.sig;
      create temp table bchunks as
        select i.id as item, json_extract(c.value, '$.title') as title, json_extract(c.value, '$.body') as body,
               json_extract(c.value, '$.line') as line
        from temp.batch b join items i on i.source = json_extract(b.v, '$.source') and i.key = json_extract(b.v, '$.key'),
             json_each(b.v, '$.chunks') c;
      create temp table base as select coalesce(max(rowid), 0) as b from chunks;
      insert into chunks(rowid, title, body) select (select b from temp.base) + rowid, title, body from temp.bchunks;
      insert into chunk_map(chunk, item, line) select (select b from temp.base) + rowid, item, line from temp.bchunks;
      drop table temp.batch; drop table temp.keys; drop table temp.bchunks; drop table temp.base;
    SQL

    # Deletes the items (and their chunks) temp.gone names.
    DELETE_GONE = <<~SQL
      delete from chunks where rowid in (select chunk from chunk_map where item in
        (select id from items where (source, key) in (select s, k from temp.gone)));
      delete from chunk_map where item in (select id from items where (source, key) in (select s, k from temp.gone));
      delete from items where (source, key) in (select s, k from temp.gone);
      drop table temp.gone;
    SQL

    # @param dir [String] the catalog's folder (made 0700, realpath'd here)
    # @param sqlite [String] the sqlite3 CLI
    def initialize(dir, sqlite:)
      FileUtils.mkdir_p(dir, mode: 0o700)
      @dir = File.realpath(dir)
      @db = File.join(@dir, DB)
      @sqlite = sqlite
    end

    attr_reader :dir

    # cast(x'…' as text)'s literal for +text+: no quote, newline or
    # dot-command of it reaches the SQL as anything but a value.
    def self.hex(text) = "x'#{text.to_s.b.unpack1("H*")}'"

    # The SQL literal of +value+ as JSON (hex), for json_each.
    def self.json(value) = hex(JSON.generate(value))

    # Whether the index has been made (a search of a catalog never indexed
    # finds nothing, without making it).
    def exists? = File.file?(@db) && !File.symlink?(@db)

    # Make the db (0600) and its schema; a schema of another version is
    # dropped and made again (re-creatable data). Call under the catalog's
    # index lock.
    def ensure_schema!
      if exists?
        return if run(SCHEMA).lines.last.to_s.strip == SCHEMA_VERSION

        [@db, "#{@db}-wal", "#{@db}-shm"].each { |path| FileUtils.rm_f(path) }
      end
      build!
    end

    # One write transaction of +sql+ (constant text with hex values).
    def write(sql) = run("begin immediate;\n#{sql}\ncommit;\n")

    # Put +items+ ({source:, key:, title:, ptr:, url:, path:, updated_at:,
    # sig:, chunks: [{title:, body:, line:}]}), in transactions of at most
    # BATCH_BYTES of JSON. +stop+ (→ true) ends it between batches.
    def put(items, stop: -> { false })
      batches(items).each do |batch|
        break if stop.call

        write(format(PUT, json: Store.json(batch)))
      end
    end

    # Delete the items +keys+ ([source, key] pairs) and their chunks.
    def delete(keys)
      keys.each_slice(2000) do |slice|
        rows = slice.map { |source, key| { s: source, k: key } }
        write("create temp table gone as select json_extract(value, '$.s') as s, json_extract(value, '$.k') as k " \
              "from json_each(cast(#{Store.json(rows)} as text));\n#{DELETE_GONE}")
      end
    end

    # Delete every item of +source+.
    def delete_source(source)
      write("create temp table gone as select source as s, key as k from items where source = cast(#{Store.hex(source)} as text);\n" \
            "#{DELETE_GONE}")
    end

    # {key => sig} of +source+'s items.
    def sigs(source)
      select("select key, sig from items where source = cast(#{Store.hex(source)} as text);")
        .to_h { |row| [row["key"], row["sig"]] }
    end

    # {source => {items:, chunks:}}.
    def counts
      select("select i.source as source, count(distinct i.id) as items, count(m.chunk) as chunks " \
             "from items i left join chunk_map m on m.item = i.id group by i.source;")
        .to_h { |row| [row["source"], { items: row["items"].to_i, chunks: row["chunks"].to_i }] }
    end

    # The db's bytes on disk (with its -wal).
    def size = [@db, "#{@db}-wal"].sum { |path| File.file?(path) ? File.size(path) : 0 }

    # The best chunks for an FTS5 +match+ string (Query#build's), as rows
    # {source, key, title, ptr, url, path, updated_at, chunk_title, snippet,
    # line, part (the chunk's place among its line's: a long message's
    # pieces share one line), score}, best first (bm25 with the title weighted 5, ties by the
    # newer item); only +sources+ (names), items updated at or after
    # +since+ (epoch seconds), none of +skip+ ([source, key] pairs: the
    # searching session's own), at most +limit+ rows. Read-only.
    def search(match, sources:, since: nil, limit: 40, skip: [])
      return [] unless exists?

      filters = ["chunks match cast(#{Store.hex(match)} as text)",
                 "i.source in (select value from json_each(cast(#{Store.json(sources)} as text)))"]
      filters << "i.updated_at >= #{Integer(since)}" if since
      unless skip.empty?
        pairs = Store.json(skip.map { |source, key| { s: source, k: key } })
        filters << "(i.source, i.key) not in (select json_extract(value, '$.s'), json_extract(value, '$.k') " \
                   "from json_each(cast(#{pairs} as text)))"
      end
      select(<<~SQL, read_only: true)
        select i.source as source, i.key as key, i.title as title, i.ptr as ptr, i.url as url, i.path as path,
               i.updated_at as updated_at, chunks.title as chunk_title, m.line as line,
               (select count(*) from chunk_map p where p.item = m.item and p.line = m.line and p.chunk < m.chunk) as part,
               snippet(chunks, 1, '«', '»', '…', 14) as snippet, bm25(chunks, 5.0, 1.0) as score
        from chunks join chunk_map m on m.chunk = chunks.rowid join items i on i.id = m.item
        where #{filters.join(" and ")}
        order by score, i.updated_at desc
        limit #{Integer(limit)};
      SQL
    end

    # The stored chunks of item +key+ in one of +sources+ (names), in line
    # order: rows {source, key, title, updated_at, line, chunk_title, body}
    # (knowledge_search open:). Read-only.
    def chunks_of(key, sources:)
      return [] unless exists?

      select(<<~SQL, read_only: true)
        select i.source as source, i.key as key, i.title as title, i.updated_at as updated_at, m.line as line,
               chunks.title as chunk_title, chunks.body as body
        from items i join chunk_map m on m.item = i.id join chunks on chunks.rowid = m.chunk
        where i.key = cast(#{Store.hex(key)} as text)
          and i.source in (select value from json_each(cast(#{Store.json(sources)} as text)))
        order by i.source, m.line, m.chunk;
      SQL
    end

    # Rows of a select, as Hashes; +read_only+ runs it under query_only.
    def select(sql, read_only: false)
      out = run(read_only ? "pragma query_only=1;\n#{sql}" : sql, json: true)
      out.strip.empty? ? [] : JSON.parse(out)
    end

    private

    # index.db.new made 0600 with the schema, then renamed to index.db: a
    # search finds no db or a whole one, never one without its tables or
    # one switching to WAL. Its -wal, checkpointed and truncated (Apple's
    # sqlite3 keeps it at close), is removed before the rename.
    def build!
      fresh = "#{@db}.new"
      leftovers = ["#{fresh}-wal", "#{fresh}-shm"]
      [fresh, *leftovers].each { |path| FileUtils.rm_f(path) }
      File.open(fresh, File::CREAT | File::EXCL | File::NOFOLLOW | File::WRONLY, 0o600) { nil }
      run("#{SCHEMA}pragma wal_checkpoint(truncate);\n", db: fresh)
      leftovers.each { |path| FileUtils.rm_f(path) }
      raise Error, "#{@db} is not a plain file" if File.symlink?(@db) || (File.exist?(@db) && !File.file?(@db))

      File.rename(fresh, @db)
    end

    def run(sql, json: false, db: @db)
      args = [*BASE_ARGS, *(json ? ["-json"] : []), db]
      out, err, status = Open3.capture3(@sqlite, *args, stdin_data: ".timeout #{BUSY_MS}\n#{sql}")
      raise(Error, err.to_s.lines.first.to_s.strip.then { |line| line.empty? ? "sqlite3 failed (#{status.exitstatus})" : line }) unless status.success?

      out
    rescue SystemCallError => e
      raise Error, "#{@sqlite}: #{e.message}"
    end

    def batches(items)
      batch = []
      bytes = 0
      out = []
      items.each do |item|
        size = JSON.generate(item).bytesize
        if !batch.empty? && bytes + size > BATCH_BYTES
          out << batch
          batch = []
          bytes = 0
        end
        batch << item
        bytes += size
      end
      out << batch unless batch.empty?
      out
    end
  end
end
