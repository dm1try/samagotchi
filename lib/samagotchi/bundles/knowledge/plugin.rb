# frozen_string_literal: true

# The knowledge bundle (docs/bundles.md, The knowledge bundle): one local
# SQLite FTS5 index per catalog of sources (docs/internals/knowledge.md).
# Its parts (manifest.yml plugin: parts:, loaded first, in this order):
# store.rb (Store: the index through the sqlite3 CLI), query.rb (Query:
# the FTS5 MATCH string), chunker.rb (Chunker) and adapters.rb
# (FolderAdapter, MemoriesAdapter: a source's items and their text).
#
# The sqlite3 CLI is the setting's, else /usr/bin/sqlite3, else the first
# on PATH. A probe at load runs the real statement shapes under -safe (an
# FTS5 table, a hex-literal json_each insert, a snippet()/bm25() select
# with a hex MATCH); a CLI that fails it gets no tools (no dead tool in
# every session) and one warning.
class Plugin
  def initialize(settings = {})
    @settings = settings
    @sqlite = sqlite_path(settings["sqlite3"])
    @unavailable = probe
    Samagotchi::Log.warn(:plugins, "knowledge_unavailable", bundle: "knowledge", msg: @unavailable) if @unavailable
  end

  # Why the bundle can't work here (no sqlite3 with FTS5 and -safe), nil when it can.
  attr_reader :unavailable

  # The sqlite3 CLI it runs.
  attr_reader :sqlite

  def register(chi); end

  PROBE = <<~SQL
    create virtual table probe using fts5(title, body, tokenize='porter unicode61');
    insert into probe(title, body) select json_extract(value, '$.t'), json_extract(value, '$.b')
      from json_each(cast(%<rows>s as text));
    select snippet(probe, 1, '«', '»', '…', 8) as s, bm25(probe, 5.0, 1.0) as r from probe
      where probe match cast(%<match>s as text);
  SQL

  private

  def sqlite_path(setting)
    return setting.to_s unless setting.to_s.strip.empty?
    return "/usr/bin/sqlite3" if File.executable?("/usr/bin/sqlite3")

    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "sqlite3") }
       .find { |path| File.executable?(path) && !File.directory?(path) } || "sqlite3"
  end

  # nil, or "knowledge needs a sqlite3 with FTS5 and -safe; <cli>: <why>".
  def probe
    sql = format(PROBE, rows: Store.json([{ t: "probe", b: "the probe's text" }]), match: Store.hex('"probe"'))
    out, err, status = Open3.capture3(@sqlite, *Store::BASE_ARGS, "-json", ":memory:", stdin_data: sql)
    return nil if status.success? && JSON.parse(out).size == 1

    unavailable_line(err.to_s.lines.first.to_s.strip.then { |line| line.empty? ? "the probe found nothing" : line })
  rescue SystemCallError, JSON::ParserError => e
    unavailable_line(e.message)
  end

  def unavailable_line(why) = "knowledge needs a sqlite3 with FTS5 and -safe; #{@sqlite}: #{why}"
end
