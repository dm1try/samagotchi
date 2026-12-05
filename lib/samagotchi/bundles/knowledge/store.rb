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

    # The index was made by a newer chi (a higher SCHEMA_VERSION): this one
    # leaves it as it is (#ensure_schema!).
    class NewerSchema < Error; end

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
    # The schema version as it is, nothing written (no table made).
    VERSION_READ = "pragma query_only=1;\nselect v from meta where k = 'schema';\n"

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

    # Make the db (0600) and its schema; an older schema version is dropped
    # and made again (re-creatable data). A newer one (a newer chi's index,
    # its workers sharing the catalog) is left as it is, read before
    # anything is written: NewerSchema, logged. Call under the catalog's
    # index lock.
    # @raise [NewerSchema]
    def ensure_schema!
      if exists?
        if newer?
          message = "#{@db} is a newer chi's index (schema #{schema_version}, this chi's is #{SCHEMA_VERSION}): " \
                    "left as it is, not refreshed here; restart this session on the newer chi"
          Samagotchi::Log.warn(:plugins, "knowledge_newer_index", bundle: "knowledge", msg: message)
          raise NewerSchema, message
        end
        return if run(SCHEMA).lines.last.to_s.strip == SCHEMA_VERSION

        [@db, "#{@db}-wal", "#{@db}-shm"].each { |path| FileUtils.rm_f(path) }
      end
      build!
    end

    # The index's schema version, read only (nil with no db, no meta table
    # or no version row).
    def schema_version
      return nil unless exists?

      version = run(VERSION_READ).lines.last.to_s.strip
      version.empty? ? nil : version
    rescue Error
      nil
    end

    # Whether the index was made by a newer chi: a schema version that is a
    # number above SCHEMA_VERSION. Its rows are that chi's: this one writes
    # none (ensure_schema!) and deletes none (Refresh#sweep, Plugin#remove).
    def newer?
      version = schema_version
      version.to_s.match?(/\A\d+\z/) && version.to_i > SCHEMA_VERSION.to_i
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

    # ── meaning search (docs/internals/knowledge.md, Meaning search) ─────
    # Additive to SCHEMA, never in it: chunk_map's hash column and the vec
    # table are made by the embedding pass (ensure_vectors!), so a db
    # without them (never passed, or rebuilt by build!) is one with no
    # vectors, never an error; SCHEMA, PUT and the refresh don't know them.
    # A vector is keyed by its chunk's text's hash, not its chunk id (PUT
    # reuses ids; a previous release's worker re-puts chunks any time).

    # Fills the hash of every chunk that has none, from its text as it is
    # now, in one transaction (a hash never names another text).
    HASH_CHUNKS = <<~SQL
      update chunk_map set hash = (select lower(substr(hex(sha3(coalesce(c.title, '') || char(10) || coalesce(c.body, ''), 256)), 1, 32))
                                   from chunks c where c.rowid = chunk_map.chunk)
      where hash is null;
    SQL
    HASH = /\A[0-9a-f]{32}\z/

    # Whether +sqlite+ has the CLI's sha3() under -safe: nil, or why not.
    def self.sha3_refusal(sqlite)
      out, err, status = Open3.capture3(sqlite, *BASE_ARGS, ":memory:", stdin_data: "select hex(sha3('x', 256));\n")
      return nil if status.success? && out.strip.match?(/\A[0-9A-F]{64}\z/)

      err.to_s.lines.first.to_s.strip.then { |line| line.empty? ? "sha3() gave nothing" : line }
    rescue SystemCallError => e
      e.message
    end

    # Whether the db has vectors' tables (chunk_map.hash and vec).
    def vectors?
      return false unless exists?

      row = select("select (select count(*) from pragma_table_info('chunk_map') where name = 'hash') as h, " \
                   "(select count(*) from sqlite_master where type = 'table' and name = 'vec') as v;", read_only: true).first
      row.to_h["h"].to_i == 1 && row.to_h["v"].to_i == 1
    end

    # Add chunk_map's hash column and the vec table when missing (a write;
    # the pass calls it under the index lock, never a search).
    def ensure_vectors!
      columns = select("select name from pragma_table_info('chunk_map');").map { |row| row["name"] }
      sql = []
      sql << "alter table chunk_map add column hash text;" unless columns.include?("hash")
      sql << "create table if not exists vec(hash text primary key, short blob, full blob);"
      write(sql.join("\n"))
    end

    # {total:, done:} chunks of +sources+ (done: its hash has a vec row,
    # with or without a vector). Read-only.
    def vector_coverage(sources:)
      return { total: 0, done: 0 } unless exists?

      in_sources = "i.source in (select value from json_each(cast(#{Store.json(sources)} as text)))"
      unless vectors?
        row = select("select count(*) as n from chunk_map m join items i on i.id = m.item where #{in_sources};",
                     read_only: true).first
        return { total: row.to_h["n"].to_i, done: 0 }
      end
      row = select(<<~SQL, read_only: true).first.to_h
        select count(*) as total, count(v.hash) as done
        from chunk_map m join items i on i.id = m.item left join vec v on v.hash = m.hash
        where #{in_sources};
      SQL
      { total: row["total"].to_i, done: row["done"].to_i }
    end

    # Rows {chunk, source, key, s (the scan vector, hex)} of every chunk of
    # +sources+ with a vector, filtered as #search is. Read-only.
    def short_vectors(sources:, since: nil, skip: [])
      return [] unless vectors?

      filters = ["v.short is not null", *item_filters(sources, since, skip)]
      select(<<~SQL, read_only: true)
        select m.chunk as chunk, i.source as source, i.key as key, hex(v.short) as s
        from chunk_map m join vec v on v.hash = m.hash join items i on i.id = m.item
        where #{filters.join(" and ")};
      SQL
    end

    # Rows {chunk, f (the full vector, hex)} of the chunk ids +chunks+.
    def full_vectors(chunks)
      return [] if chunks.empty? || !vectors?

      select(<<~SQL, read_only: true)
        select m.chunk as chunk, hex(v.full) as f
        from chunk_map m join vec v on v.hash = m.hash
        where v.full is not null and m.chunk in (select value from json_each(cast(#{chunk_ids(chunks)} as text)));
      SQL
    end

    # The chunk ids +chunks+ as #search's rows (snippet: the body's first
    # 200 chars, score nil), in no order. Read-only.
    def chunk_rows(chunks)
      return [] if chunks.empty? || !exists?

      select(<<~SQL, read_only: true)
        select m.chunk as chunk, i.source as source, i.key as key, i.title as title, i.ptr as ptr, i.url as url,
               i.path as path, i.updated_at as updated_at, chunks.title as chunk_title, m.line as line,
               (select count(*) from chunk_map p where p.item = m.item and p.line = m.line and p.chunk < m.chunk) as part,
               substr(chunks.body, 1, 200) as snippet, null as score
        from chunk_map m join chunks on chunks.rowid = m.chunk join items i on i.id = m.item
        where m.chunk in (select value from json_each(cast(#{chunk_ids(chunks)} as text)));
      SQL
    end

    # At most +limit+ distinct {hash, title, body} with a hash and no vec row.
    def pending(limit)
      return [] unless vectors?

      select(<<~SQL, read_only: true)
        select m.hash as hash, c.title as title, c.body as body
        from chunk_map m join chunks c on c.rowid = m.chunk left join vec v on v.hash = m.hash
        where m.hash is not null and v.hash is null
        group by m.hash
        limit #{Integer(limit)};
      SQL
    end

    # Fill the chunks' missing hashes (a write, under the index lock).
    def hash_chunks = write(HASH_CHUNKS)

    # Insert +rows+ ({hash:, short:, full:}: packed byte Strings, or nil for
    # a text the server rejected: done, no vector). The one place values
    # are literals in the SQL (a blob can't come through cast(… as text),
    # unhex() needs SQLite 3.41): a hash is checked against HASH and the
    # blobs are hex this method makes.
    def put_vectors(rows)
      return if rows.empty?

      blob = ->(bytes) { bytes.nil? ? "null" : "x'#{bytes.b.unpack1("H*")}'" }
      values = rows.map do |row|
        hash = row[:hash].to_s
        raise Error, "not a chunk hash: #{hash[0, 40].inspect}" unless hash.match?(HASH)

        "('#{hash}', #{blob.call(row[:short])}, #{blob.call(row[:full])})"
      end
      write("insert or ignore into vec(hash, short, full) values #{values.join(", ")};")
    end

    # Delete the vec rows no chunk's hash names.
    def sweep_vectors = write("delete from vec where hash not in (select hash from chunk_map where hash is not null);")

    # Empty vec and record +model+ as the vectors' (a model change).
    def reset_vectors(model)
      write("delete from vec;\ninsert or replace into meta(k, v) values('vec_model', cast(#{Store.hex(model)} as text));")
    end

    # {"vec_model" => …, "vec_error" => …} as recorded (each may be absent).
    def vector_meta
      return {} unless exists?

      select("select k, v from meta where k in ('vec_model', 'vec_error');", read_only: true)
        .to_h { |row| [row["k"], row["v"]] }
    end

    # Record the last pass's failure (nil: it finished), for every worker.
    def vec_error=(text)
      write(if text.nil?
              "delete from meta where k = 'vec_error';"
            else
              "insert or replace into meta(k, v) values('vec_error', cast(#{Store.hex(text)} as text));"
            end)
    end

    # Rows of a select, as Hashes; +read_only+ runs it under query_only.
    def select(sql, read_only: false)
      out = run(read_only ? "pragma query_only=1;\n#{sql}" : sql, json: true)
      out.strip.empty? ? [] : JSON.parse(out)
    end

    private

    # #search's source, since and skip filters, on items i (#search keeps
    # its own copy: it is left as the previous release has it).
    def item_filters(sources, since, skip)
      filters = ["i.source in (select value from json_each(cast(#{Store.json(sources)} as text)))"]
      filters << "i.updated_at >= #{Integer(since)}" if since
      unless skip.empty?
        pairs = Store.json(skip.map { |source, key| { s: source, k: key } })
        filters << "(i.source, i.key) not in (select json_extract(value, '$.s'), json_extract(value, '$.k') " \
                   "from json_each(cast(#{pairs} as text)))"
      end
      filters
    end

    def chunk_ids(chunks) = Store.json(chunks.map { |chunk| Integer(chunk) })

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
