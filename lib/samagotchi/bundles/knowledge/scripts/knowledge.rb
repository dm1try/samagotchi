# frozen_string_literal: true

# The Knowledge page (#/p/knowledge, chi page run knowledge), from the
# knowledge bundle (docs/bundles.md, "The knowledge bundle"): how
# knowledge_search is used on this machine, every catalog stacked. Read-only,
# no model, no chi lock: each catalog's queries.1.jsonl and queries.jsonl
# (the query log), catalog.json, and counts from index.db through the
# sqlite3 CLI (read-only SQL, the plugin's own flags; sqlite's own brief
# open/close locks remain). docs/internals/knowledge.md, "The page", has the
# rules ("opened a hit" is about: a hit named in what the agent typed next).
#
# config.yml `bundles: knowledge: mask: true` prints counts, percentages and
# medians under fixed labels only: no query text, session ids, paths,
# project, source, model or own toolkit names, error text, tool arguments or
# dates, and no Last searches table. Anything but false or no value masks (fail closed).
# `chi page run knowledge --format lines` with it on is the printout to paste
# from another machine (its ran_at line is the runner's: delete it).
#
# To make it your own, copy this file to ~/.config/samagotchi/pages/knowledge.rb
# (chi page list --format json gives its path as script): yours replaces
# this one, but runtime.data_dir and runtime.settings are a bundle page's, so
# your copy must name the folder itself
# ($XDG_STATE_HOME/samagotchi/plugins/knowledge).
#
# The text reads as plain text too (no headings or bold); each table's
# first column is named for the table.

require "date"
require "json"
require "open3"
require "time"

LOG_FILES = %w[queries.1.jsonl queries.jsonl].freeze
LOG_NOTE = "(the log keeps about 5 MB twice; older searches are gone)"
CATALOG_JSON = "catalog.json"
DB = "index.db"
# The plugin's own sqlite3 invocation (Store::BASE_ARGS, Store::BUSY_MS):
# no rc file, -safe, -bail, a db reached through a symlink refused.
SQLITE_ARGS = ["-init", File::NULL, "-safe", "-bail", "-nofollow", "-json"].freeze
BUSY_MS = 2000
# One row of counts; vec and chunk_map's hash exist once meaning search ran.
SHAPE_SQL = <<~SQL
  pragma query_only=1;
  select (select count(*) from sqlite_master where type = 'table' and name = 'vec') as vec,
         (select count(*) from pragma_table_info('chunk_map') where name = 'hash') as hash,
         (select count(*) from chunk_map) as chunks,
         (select v from meta where k = 'vec_model') as model,
         (select v from meta where k = 'vec_error') as error;
SQL
DONE_SQL = <<~SQL
  pragma query_only=1;
  select count(*) as done from chunk_map m join vec v on v.hash = m.hash;
SQL
# The latency budget is < 500 ms a search on the Studio (< 1 s on the
# laptop); a median meaning scan past this leaves little of it: the page
# says it is time for the vector cache.
SCAN_WARN_MS = 300
LAST_SEARCHES = 30
QUERY_CHARS = 120
ERROR_CHARS = 120
SOURCE_ERROR_CHARS = 80
NAME_CHARS = 60
WEEKS = 12
SOURCE_ROWS = 40
# The health text stays well under a text block's 16 KB; the rest is
# counted in a "+N more catalogs" line.
HEALTH_BYTES = 10_000
THIN = 20
# What a first follow-up was, in the After a search table's order.
KINDS = ["opened a hit (about)", "read something else", "grep / find", "other command", "other tool", "searched again",
         "nothing logged"].freeze
READS = %w[read memory_read context_read].freeze
GREPS = /\A\s*(?:grep|rg|find|ag|git\s+grep)\b/
RANKINGS = ["meaning off", "words (fallback)", "meaning · and", "meaning · or_fill"].freeze
# The toolkits mask may name: chi's own and its coordinator bundle's.
KITS = %w[full lean child coordinator coding].freeze
UNKNOWN_KIT = "unknown (older)"
# The most days runtime.sessions takes.
MAX_DAYS = 366

# The helpers below are the script's own (the runner's wrap module keeps
# them off Object).
def cut(text, chars) = text.size > chars ? "#{text[0, chars - 1]}…" : text

def plural(count, word, many = "#{word}s") = "#{count} #{count == 1 ? word : many}"

# A count as logged, 0 for anything else (an odd line never fails the page).
def int(value) = value.is_a?(Numeric) ? value.to_i : 0

def pct(part, whole) = whole.zero? ? nil : (100.0 * part / whole).round(1)

def time_of(iso)
  iso.is_a?(String) ? Time.iso8601(iso) : nil
rescue ArgumentError
  nil
end

def median(values)
  return nil if values.empty?

  sorted = values.sort
  mid = sorted.size / 2
  (sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0).round
end

def p90(values)
  values.empty? ? nil : values.sort[((values.size * 0.9).ceil - 1).clamp(0, values.size - 1)].round
end

def numbers(lines, key) = lines.filter_map { |line| line[key] if line[key].is_a?(Numeric) }

def age(seconds)
  return "never" if seconds.nil?

  seconds = seconds.clamp(0, nil)
  if seconds < 3600 then "#{seconds / 60} m"
  elsif seconds < 86_400 then "#{seconds / 3600} h"
  else "#{seconds / 86_400} d"
  end
end

# The ISO week's Monday (local) of a time.
def monday(time)
  date = time.localtime.to_date
  date - (date.cwday - 1)
end

# A search line's ranking row: no rank key is a search with meaning search
# off; a meaning line before meaning_rank existed ranked as and.
def ranking(line)
  case line["rank"]
  when nil then RANKINGS[0]
  when "meaning" then line["meaning_rank"] == "or_fill" ? RANKINGS[3] : RANKINGS[2]
  else RANKINGS[1]
  end
end

# A toolkit's name without the session's own changes ("lean +web_fetch" is
# lean), nil for none saved.
def kit_name(label)
  name = label.is_a?(String) ? label.strip.sub(/(?:\s+[+-]\S+)+\z/, "") : ""
  name.empty? ? nil : name
end

# "16 of 41 (39%)", nil of none.
def share(part, whole) = whole.zero? ? nil : "#{part} of #{whole} (#{(100.0 * part / whole).round}%)"

def sqlite_path(setting)
  return setting.to_s unless setting.to_s.strip.empty?
  return "/usr/bin/sqlite3" if File.executable?("/usr/bin/sqlite3")

  ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "sqlite3") }
     .find { |path| File.executable?(path) && !File.directory?(path) } || "sqlite3"
end

# One sqlite3 run's single row; raises with its first error line.
def sqlite_row(sqlite, db, sql)
  out, err, status = Open3.capture3(sqlite, *SQLITE_ARGS, db, stdin_data: ".timeout #{BUSY_MS}\n#{sql}")
  raise(err.to_s.lines.first.to_s.strip.then { |line| line.empty? ? "sqlite3 failed (#{status.exitstatus})" : line }) unless status.success?

  rows = out.strip.empty? ? [] : JSON.parse(out)
  rows.first || {}
end

# index.db's counts: {chunks:, done: (nil: words only), model:, error:};
# nil with no index.
def index_counts(sqlite, dir)
  db = File.join(dir, DB)
  return nil unless File.file?(db)

  shape = sqlite_row(sqlite, db, SHAPE_SQL)
  meaning = shape["vec"].to_i == 1 && shape["hash"].to_i == 1
  done = meaning ? sqlite_row(sqlite, db, DONE_SQL)["done"].to_i : nil
  { chunks: shape["chunks"].to_i, done: done, model: shape["model"], error: shape["error"] }
end

# The log's lines, the rotated file first; a line that doesn't parse (a
# writer mid-line) is skipped.
def log_lines(dir)
  LOG_FILES.flat_map do |file|
    path = File.join(dir, file)
    next [] unless File.file?(path)

    File.foreach(path, encoding: Encoding::UTF_8).filter_map do |text|
      line = JSON.parse(text)
      line.is_a?(Hash) ? line : nil
    rescue JSON::ParserError, EncodingError
      nil
    end
  end
end

# Every catalog folder with a catalog.json, a log or an index:
# [label, folder], projects first, then system, then named catalogs.
def catalog_dirs(data_dir)
  found = ->(dir) { [CATALOG_JSON, DB, *LOG_FILES].any? { |file| File.file?(File.join(dir, file)) } }
  children = lambda do |sub|
    path = File.join(data_dir, sub)
    File.directory?(path) ? Dir.children(path).sort.map { |name| [name, File.join(path, name)] } : []
  end
  projects = children.call("projects").map { |name, dir| ["project #{name}", dir] }
  named = children.call("catalogs").map { |name, dir| ["catalog #{name}", dir] }
  (projects + [["system", File.join(data_dir, "system")]] + named).select { |_, dir| !File.symlink?(dir) && File.directory?(dir) && found.call(dir) }
end

# Did +follow+ (a follow-up line) open one of +top+ (a search's pointers)?
# About: a knowledge_search open:, or the follow-up's arg naming a hit's
# path or file, a session's id prefix, a memory's name or a context's key.
def opened?(follow, top)
  return true if follow["tool"] == "knowledge_search"

  arg = follow["arg"].to_s
  return false if arg.empty?

  Array(top).any? do |ptr|
    ptr = ptr.to_s
    case ptr
    when /\As:(.+)\z/ then arg.include?(Regexp.last_match(1)[0, 8])
    when /\Amemory_read (\S+)/ then arg.include?(Regexp.last_match(1))
    when /\Ac:(.+)\z/ then (key = Regexp.last_match(1)).end_with?(arg) || arg.include?(key)
    else
      path = ptr.sub(%r{\A[a-z0-9-]+:(?!/)}, "") # a github hit is repo:path
      file = File.basename(path)
      arg.include?(path) || (file.size >= 3 && arg.include?(file))
    end
  end
end

# A first follow-up's kind (KINDS), or nil for none.
def kind_of(follow, top)
  return nil unless follow
  return KINDS[0] if opened?(follow, top)
  return KINDS[1] if READS.include?(follow["tool"])
  return (follow["arg"].to_s.match?(GREPS) ? KINDS[2] : KINDS[3]) if follow["tool"] == "execute"

  KINDS[4]
end

# One search line with what the page says of it.
Search = Struct.new(:line, :catalog, :at, :follows, :again) do
  def era? = line.key?("prev")
end

settings = runtime.settings
mask = !(settings["mask"].nil? || settings["mask"] == false)
sqlite = sqlite_path(settings["sqlite3"])
data_dir = runtime.data_dir
now = Time.now

page "Knowledge" do |ui|
  if data_dir.nil?
    ui.text "No data folder: runtime.data_dir is the knowledge bundle's page's (this is a copy; name the folder in it)."
    next
  end
  begin
    root = File.directory?(data_dir) ? File.realpath(data_dir) : nil
    catalogs = root ? catalog_dirs(root) : []
    if catalogs.empty?
      ui.text "No knowledge searches or indexes on this machine yet."
      next
    end

    shown = catalogs.each_with_index.to_h { |(label, dir), i| [dir, mask ? "catalog #{i + 1}" : label] }
    health = []
    searches = []
    sources = []
    models = []
    catalogs.each do |_label, dir|
      name = shown[dir]
      lines = []
      begin
        log = log_lines(dir)
        follows = log.select { |line| line.key?("after") && !line.key?("query") }.group_by { |line| line["after"] }
        log.each do |line|
          next unless line.key?("query")

          searches << Search.new(line, dir, time_of(line["at"]), follows[line["at"]] || [], false)
        end
      rescue StandardError => e
        lines << "#{name}: the query log is unreadable#{": #{cut(e.message.to_s, ERROR_CHARS)}" unless mask}"
      end
      begin
        counts = index_counts(sqlite, dir)
        lines << if counts.nil?
                   "#{name}: no index yet"
                 elsif counts[:done].nil?
                   "#{name}: words only (#{plural(counts[:chunks], "chunk")}, none indexed for meaning)"
                 else
                   "#{name}: #{counts[:done]} of #{plural(counts[:chunks], "chunk")} indexed for meaning"
                 end
        models << counts[:model] if counts && counts[:model]
        lines << "#{name}: last pass failed: #{mask ? "yes" : cut(counts[:error].to_s, ERROR_CHARS)}" if counts && counts[:error]
      rescue StandardError => e
        lines << "#{name}: index unreadable#{": #{cut(e.message.to_s, ERROR_CHARS)}" unless mask}"
      end
      begin
        path = File.join(dir, CATALOG_JSON)
        data = File.file?(path) ? JSON.parse(File.read(path, encoding: Encoding::UTF_8)) : {}
        list = data.is_a?(Hash) && data["sources"].is_a?(Array) ? data["sources"].grep(Hash) : []
        failing = list.select { |source| source["last_error"] }
        unless failing.empty?
          names = mask ? "" : " (#{cut(failing.map { |source| source["name"].to_s }.join(", "), ERROR_CHARS)})"
          lines << "#{name}: #{plural(failing.size, "source")} failing#{names}"
        end
        list.each { |source| sources << [dir, source] }
      rescue StandardError => e
        lines << "#{name}: catalog.json is unreadable#{": #{cut(e.message.to_s, ERROR_CHARS)}" unless mask}"
      end
      # A catalog with more than its coverage line has a problem: it comes
      # first, so the cut never hides it.
      health << [lines, lines.size > 1 || lines.none?(/: (no index yet|words only|\d+ of)/)]
    end

    # "Searched again": a later search of the same session names this one in prev.
    named = searches.to_h { |s| [[s.line["session_id"], s.line["at"]], s] }
    searches.each do |s|
      prev = s.line["prev"]
      named[[s.line["session_id"], prev]]&.again = true if prev
    end
    searches.sort_by! { |s| s.at.to_f }
    then_of = ->(s) { kind_of(s.follows.first, s.line["top"]) || (s.again ? KINDS[5] : KINDS[6]) }
    opened = ->(s) { s.follows.any? { |follow| opened?(follow, s.line["top"]) } }

    # What the Ranking and By toolkit tables say of some searches.
    rates = lambda do |of|
      era = of.select(&:era?)
      { "searches" => of.size, "none" => pct(of.count { |s| int(s.line["hits"]).zero? }, of.size),
        "opened" => pct(of.count(&opened), of.size), "again" => pct(era.count(&:again), era.size) }
    end

    # 1. The head.
    meaning_on = !models.empty? || searches.any? { |s| s.line.key?("rank") }
    meaning = if !meaning_on then "off"
              elsif mask || models.empty? then "on"
              else cut(models.uniq.join(", "), NAME_CHARS)
              end
    first = searches.find(&:at)&.at
    since = first && !mask ? " since #{first.localtime.strftime("%Y-%m-%d")}" : ""
    ui.text "#{plural(searches.size, "search", "searches")}#{since} · #{plural(catalogs.size, "catalog")} · meaning search: #{meaning}\n#{LOG_NOTE}"

    # 2. Health, one text block for every catalog. The scan warning reads
    # the last completed ISO week.
    last_week = monday(now) - 7
    scans = numbers(searches.select { |s| s.at && monday(s.at) == last_week }.map(&:line), "scan_ms")
    warn = median(scans)
    out = []
    out << "median meaning scan #{warn} ms last week: time for the vector cache" if warn && warn > SCAN_WARN_MS
    left = health.size
    health.each_with_index.sort_by { |(_, problem), i| [problem ? 0 : 1, i] }.each do |(lines, _), _|
      break if (out + lines).sum { |line| line.bytesize + 1 } > HEALTH_BYTES

      out.concat(lines)
      left -= 1
    end
    out << "+#{plural(left, "more catalog")}" if left.positive?
    ui.text out.join("\n")

    unless searches.empty?
      # 3. By ranking.
      rows = searches.group_by { |s| ranking(s.line) }.sort_by { |label, _| RANKINGS.index(label) }.map do |label, of|
        { "rank" => label, **rates.call(of), "ms" => median(numbers(of.map(&:line), "ms")) }
      end
      ui.table rows, columns: { "rank" => "Ranking", "searches" => "Searches", "none" => "No hits %",
                                "opened" => "Opened a hit % (about)", "again" => "Searched again %", "ms" => "Median ms" },
                     key: %w[searches none]
      ui.text "Opened a hit is about: a hit named in what the agent typed next. Searched again counts only searches " \
              "logged since the log's prev key (— before). words (fallback) is a search the meaning side didn't answer, " \
              "not a control group. A row under #{THIN} searches is too thin to compare."

      # 4. By toolkit: every search under the kit its line names, and the
      # sessions chi still has since the first one, under their last turn's
      # (none saved: unknown). A session that searched is one the log names,
      # so an open: or a failed call is no search here either.
      listing = first && runtime.sessions(project: :all, days: ((now - first) / 86_400).ceil.clamp(1, MAX_DAYS))
      from = listing && Time.iso8601(listing.since)
      searched = searches.select { |s| from && s.at && s.at >= from }.to_h { |s| [s.line["session_id"], true] }
      kits = Hash.new { |hash, kit| hash[kit] = { sessions: [], searches: [] } }
      searches.each { |s| kits[kit_name(s.line["toolkit"])][:searches] << s }
      (listing&.sessions || []).each do |session|
        label = session.turns.filter_map(&:toolkit).last
        next if session.turns.empty? || label.to_s.split.include?("-knowledge_search")

        kits[kit_name(label)][:sessions] << session.id
      end
      own = 0
      rows = kits.sort_by { |kit, of| [-of[:searches].size, -of[:sessions].size, kit.to_s] }.map do |kit, of|
        name = if kit.nil? then UNKNOWN_KIT
               elsif mask && !KITS.include?(kit) then "own kit #{own += 1}"
               else cut(kit, NAME_CHARS)
               end
        { "kit" => name, "sessions" => share(of[:sessions].count { |id| searched[id] }, of[:sessions].size), **rates.call(of[:searches]) }
      end
      ui.table rows, columns: { "kit" => "By toolkit", "sessions" => "Searched (sessions)", "searches" => "Searches",
                                "none" => "No hits %", "opened" => "Opened a hit % (about)", "again" => "Searched again %" },
                     key: %w[sessions searches]
      if listing
        ui.text "Sessions are the ones chi still has with a turn in the last #{plural(listing.days, "day")}, delegates too" \
                "#{" (only the newest #{listing.sessions.size} were read)" if listing.sessions_capped}; test and scratch ones, " \
                "and ones without the search tool, are left out. #{UNKNOWN_KIT} is a session from before chi saved the toolkit " \
                "with each turn; its searches still count under the toolkit the log names."
      end

      # 5. After a search: the first follow-up of each.
      kinds = searches.map(&then_of).tally
      ui.table KINDS.map { |kind| { "kind" => kind, "count" => kinds[kind] || 0, "pct" => pct(kinds[kind] || 0, searches.size) } },
               columns: { "kind" => "After a search", "count" => "Searches", "pct" => "%" }, key: %w[count pct]

      # 6. Speed by ISO week, the newest first.
      this_week = monday(now)
      weeks = searches.select(&:at).group_by { |s| monday(s.at) }.sort_by { |week, _| week }.reverse.first(WEEKS)
      rows = weeks.map do |week, of|
        lines = of.map(&:line)
        label = mask ? "week #{-((this_week - week).to_i / 7)}" : week.strftime("%Y-%m-%d")
        { "week" => label, "searches" => of.size,
          "ms" => median(numbers(lines, "ms")), "ms90" => p90(numbers(lines, "ms")),
          "embed" => median(numbers(lines, "embed_ms")), "embed90" => p90(numbers(lines, "embed_ms")),
          "scan" => median(numbers(lines, "scan_ms")), "scan90" => p90(numbers(lines, "scan_ms")) }
      end
      ui.table rows, columns: { "week" => "Week of", "searches" => "Searches", "ms" => "ms", "ms90" => "ms p90",
                                "embed" => "Embed ms", "embed90" => "Embed p90", "scan" => "Scan ms", "scan90" => "Scan p90" },
                     key: %w[searches ms]

      # 7. The last searches, never with mask.
      unless mask
        rows = searches.last(LAST_SEARCHES).reverse.map do |s|
          { "when" => s.at&.localtime&.strftime("%m-%d %H:%M"), "catalog" => shown[s.catalog],
            "query" => cut(s.line["query"].to_s, QUERY_CHARS), "hits" => int(s.line["hits"]).zero? ? "none" : int(s.line["hits"]),
            "rank" => ranking(s.line), "then" => then_of.call(s), "again" => if s.era?
                                                                               s.again ? "yes" : "no"
                                                                             else
                                                                               nil
                                                                             end }
        end
        columns = { "when" => "Last searches", "catalog" => "Catalog", "query" => "Query", "hits" => "Hits", "rank" => "Ranking",
                    "then" => "Then", "again" => "Searched again" }
        columns.delete("catalog") if catalogs.size == 1
        ui.table rows, columns: columns, key: %w[query hits]
      end
    end

    # 8. Sources, the failing first.
    unless sources.empty?
      ordered = sources.each_with_index.sort_by { |(_, source), i| [source["last_error"] ? 0 : 1, i] }.map(&:first)
      number = 0
      rows = ordered.first(SOURCE_ROWS).map do |dir, source|
        number += 1
        refreshed = source["refreshed_at"].is_a?(Numeric) ? source["refreshed_at"].to_i : nil
        skipped = source["skipped"].is_a?(Hash) ? source["skipped"] : {}
        error = if source["last_error"]
                  mask ? "yes" : cut(source["last_error"].to_s, SOURCE_ERROR_CHARS)
                else
                  nil
                end
        { "catalog" => shown[dir], "source" => mask ? "source #{number}" : cut(source["name"].to_s, NAME_CHARS),
          "kind" => cut(source["kind"].to_s, NAME_CHARS), "items" => int(source["items"]), "chunks" => int(source["chunks"]),
          "age" => refreshed ? age(now.to_i - refreshed) : "never", "error" => error,
          "skipped" => skipped.values.sum { |n| int(n) } }
      end
      more = ordered.size - rows.size
      rows << { "catalog" => "+#{plural(more, "more source")}" } if more.positive?
      ui.table rows, columns: { "catalog" => "Source: catalog", "source" => "Source", "kind" => "Kind", "items" => "Items",
                                "chunks" => "Chunks", "age" => "Age", "error" => "Error", "skipped" => "Skipped" },
                     format: { "items" => :count, "chunks" => :count }, key: %w[source age]
    end
  rescue StandardError => e
    raise e unless mask

    # A raw message can quote what it read (a query, a path): none, and no cause.
    raise RuntimeError, "the knowledge page failed (mask is on: no details)", cause: nil
  end
end
