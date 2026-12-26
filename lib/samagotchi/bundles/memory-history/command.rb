# frozen_string_literal: true

require "shellwords"

class Plugin
  # /memory-history: reads the history, and forgets.
  class Command
    USAGE = <<~TEXT
      usage:
        /memory-history status
        /memory-history log [NAME] [--scope project|system] [--since 7d] [N]
        /memory-history diff NAME [N] [--scope project|system]
        /memory-history export WHEN DIR
        /memory-history forget NAME [--scope project|system] [--yes]
        /memory-history forget --all [--yes]
      WHEN: 3h, 7d or 2w ago, 2026-12-20, 2026-12-20T14:30, or a commit id from the log
    TEXT
    SCOPES = %w[project system].freeze
    UNITS = { "h" => 3600, "d" => 86_400, "w" => 604_800 }.freeze
    LOG_ROWS = 20
    DIFF_LINES = 400
    FILES_SHOWN = 3
    TIME = "%Y-%m-%d %H:%M"
    # What `log` reads of a commit, in this order.
    LOG_LINES = %w[Source Tool Model Seen-by-model Session Seen-by-session].freeze

    # What the user should read instead of an answer.
    class Refused < StandardError; end

    def initialize(ctx, history)
      @ctx = ctx
      @history = history
    end

    def run(text)
      words, @options = parse(text)
      action, *rest = words
      case [action, rest.size]
      in [nil | "status", 0] then status
      in ["log", 0..2] then log(rest)
      in ["diff", 1..2] then diff(*rest)
      in ["export", 2] then export(*rest)
      in ["forget", 1] unless @options[:all] then forget(rest.first)
      in ["forget", 0] if @options[:all] then forget_all
      else USAGE
      end
    rescue Refused, ArgumentError => e # ArgumentError: Shellwords on an open quote
      e.message
    end

    private

    def parse(text)
      words = Shellwords.split(text)
      options = {}
      rest = []
      until words.empty?
        case word = words.shift
        when "--yes", "--all" then options[word.delete_prefix("--").to_sym] = true
        when "--scope", "--since" then options[word.delete_prefix("--").to_sym] = words.shift or raise Refused, USAGE
        when /\A--/ then raise Refused, "no option #{word}\n#{USAGE}"
        else rest << word
        end
      end
      raise Refused, "--scope is project or system" if options[:scope] && !SCOPES.include?(options[:scope])

      [rest, options]
    end

    # The block's answer, with a Git to read the history.
    def reading(...)
      @history.read(...) or raise Refused, "no history yet: it starts with the next turn"
    end

    def status
      reading do |git|
        count, = git.run("rev-list", "--count", "HEAD")
        first, = git.run("log", "--reverse", "--format=%ct", "HEAD")
        last, = git.run("log", "-1", "--format=%ct", "HEAD")
        waiting = @history.changed(git).size
        <<~TEXT.chomp
          history: #{@history.repo} (#{size(@history.repo)})
          of: #{@history.root}
          commits: #{count.strip}, from #{time(first)} to #{time(last)}
          not committed yet: #{files_text(waiting)}#{" (the next turn commits them)" if waiting.positive?}
        TEXT
      end
    end

    def log(rest)
      rows = Integer(rest.last, 10, exception: false) if rest.any?
      rest = rest[..-2] if rows
      return USAGE if rest.size > 1 || (rows && rows < 1)

      rows ||= LOG_ROWS
      since = "--since=@#{moment(@options[:since]).to_i}" if @options[:since]
      reading do |git|
        memory = find(git, rest.first) if rest.any?
        format = "%x1e%h%x1f%ct#{LOG_LINES.map { |key| "%x1f%(trailers:key=#{key},valueonly,separator=%x2C)" }.join}%x1f"
        out, = git.run("log", "--name-only", "--no-renames", "--format=#{format}", "--max-count=#{rows + 1}", *since,
                       "HEAD", "--", *memory&.recorded(git))
        commits = out.scrub("?").split("\x1e").drop(1).map { |record| row(record.split("\x1f")) }
        next "no commits#{" since #{moment(@options[:since]).strftime(TIME)}" if since}" if commits.empty?

        commits[rows..] = ["the newest #{rows}: /memory-history log N shows more"] if commits.size > rows
        commits.join("\n")
      end
    end

    # "2026-12-26 14:03 · a1b2c3d · tool memory_write · main:qwen · session 0c0a5c0e · notes.md, index.md"
    def row(fields)
      id, at, source, tool, model, seen_model, session, seen_session, files = fields
      session = [session, seen_session].find { |text| !text.empty? }
      files = files.to_s.split("\n").reject(&:empty?)
      shown = files.first(FILES_SHOWN).join(", ")
      shown += " and #{files.size - FILES_SHOWN} more" if files.size > FILES_SHOWN
      [time(at), id, "#{source} #{tool}".strip, model + seen_model, ("session #{session[0, 8]}" if session), shown]
        .compact.reject(&:empty?).join(" · ")
    end

    # The memory now against its N-th older version; a version is a text, so
    # one that is the same as now isn't older.
    def diff(name, back = "1")
      back = Integer(back, 10, exception: false)
      return USAGE unless back&.positive?

      reading do |git|
        memory = find(git, name)
        file = File.join(@history.root, memory.files.first)
        next "#{memory.label} is a link: the history has no text of it" if File.symlink?(file)

        versions = versions(git, memory)
        now, = File.file?(file) ? git.run("hash-object", "--no-filters", "--", file) : [""]
        versions.shift if versions.first&.last == now.strip
        next "#{memory.label} has no older version yet" if versions.empty?
        next "#{memory.label} has #{versions.size} older version#{"s" if versions.size > 1}" if back > versions.size

        at, blob = versions[back - 1]
        "--- #{memory.name} (#{time(at)})\n+++ #{memory.name} (#{now.empty? ? "removed" : "now"})\n#{changes(git, blob, file)}"
      end
    end

    # @return [Array<Array(String, String)>] [time, blob id] of each text it had, newest first
    def versions(git, memory)
      out, = git.run("log", "--format=%x1e%ct", "--raw", "--no-abbrev", "--no-renames", "HEAD", "--", *memory.files)
      found = out.split("\x1e").drop(1).filter_map do |record|
        at, *raw = record.lines.map(&:strip)
        # A renamed project folder is a removed file and a new one in one commit.
        blob = raw.filter_map { |line| line.split[3] if line.start_with?(":") }.find { |id| !id.match?(/\A0+\z/) }
        [at, blob] if blob
      end
      found.chunk_while { |a, b| a.last == b.last }.map(&:last)
    end

    def changes(git, blob, file)
      old, = git.run("cat-file", "blob", blob)
      out, = git.run("diff", "--no-index", "--no-color", "--no-ext-diff", "--no-textconv", "--", "-",
                     File.file?(file) ? file : File::NULL, input: old, ok: [0, 1])
      lines = out.scrub("?").lines.drop_while { |line| !line.start_with?("@@", "Binary") }
      return "the same text as now" if lines.empty?

      more = lines.size - DIFF_LINES
      lines = [*lines.first(DIFF_LINES), "… #{more} more lines"] if more.positive?
      lines.join.chomp
    end

    def export(at, dir)
      target = File.expand_path(dir, @ctx.cwd)
      return "#{target} is there already: name a new folder" if File.exist?(target) || File.symlink?(target)
      return "#{target} is in the memories folder: name one outside it" if @history.holds?(target)

      reading(seconds: History::LONG_LIMIT) do |git|
        commit = commit_at(git, at)
        @history.export(git, commit, target)
        made, = git.run("log", "-1", "--format=%ct", commit)
        <<~TEXT.chomp
          #{target} has the memories as they were in commit #{commit[0, 7]}, made #{time(made)}
          For an eval's own config home, export to HOME/samagotchi/memories, put a config.yml in HOME/samagotchi, and set XDG_CONFIG_HOME=HOME
        TEXT
      end
    end

    def commit_at(git, at)
      if at.match?(/\A\h{7,64}\z/)
        id, _, code = git.run("rev-parse", "--quiet", "--verify", "#{at}^{commit}", ok: [0, 1])
        return id.strip if code.zero?

        raise Refused, "no commit #{at}"
      end
      id, = git.run("rev-list", "-1", "--before=@#{moment(at, last: true).to_i}", "HEAD")
      raise Refused, "the history starts later than #{at}: /memory-history status" if id.empty?

      id.strip
    end

    # @param last [Boolean] the end of the day or the minute given, not its start
    # @return [Time]
    def moment(text, last: false)
      if (ago = text.match(/\A(\d+)([hdw])\z/))
        return Time.now - (ago[1].to_i * UNITS[ago[2]])
      end

      parts = text.match(/\A(\d{4})-(\d\d)-(\d\d)(?:[T ](\d\d):(\d\d))?\z/) or raise Refused, "#{text} is no time\n#{USAGE}"
      year, month, day, hour, minute = parts.captures.map { |part| part&.to_i }
      hour ||= last ? 23 : 0
      minute ||= last ? 59 : 0
      Time.new(year, month, day, hour, minute, last ? 59 : 0)
    rescue ArgumentError
      raise Refused, "#{text} is no time"
    end

    def forget(name)
      memory, paths, count = reading do |git|
        memory = find(git, name)
        paths = memory.recorded(git)
        [memory, paths, git.run("rev-list", "--count", "HEAD", "--", *paths).first.to_i]
      end
      return plan(memory, paths, count) unless @options[:yes]

      typed_by_user!
      from = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @history.forget(paths)
      ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - from) * 1000).round
      @ctx.log.info(:memory_history_forgot, files: paths.size, commits: count, ms: ms)
      "#{memory.label} is forgotten: its old versions are gone from the history. #{today(paths)}"
    end

    def plan(memory, paths, count)
      index = memory.name == "index"
      <<~TEXT.chomp
        This takes #{memory.label} out of the history. #{count} commit#{"s" if count != 1} changed it:
        #{paths.map { |path| "  #{path}" }.join("\n")}
        #{today(paths)} The memories folder is not touched. Commits get new ids.
        It does not touch other places with the old text:
          the bundle trash (chi bundle trash)
          the skills bundle's own older versions, when it is a skill
          sessions that read or wrote it, and folders you exported
          the same text under another name, such as a renamed memory
        #{"  its name and one-line description in old versions of index.md, and its name in commit titles\n" unless index}
        To do it: /memory-history forget #{Shellwords.escape(memory.name)} --scope #{memory.scope} --yes
      TEXT
    end

    def today(paths)
      left = paths.count { |path| File.file?(File.join(@history.root, path)) }
      return "Nothing of it is a memory today, so nothing of it stays." if left.zero?

      "Today's version stays, as the first one of a new history."
    end

    def forget_all
      unless @options[:yes]
        return "This deletes the whole history in #{@history.repo}. Your memories are not touched. The next turn starts a new " \
               "history.\nTo do it: /memory-history forget --all --yes"
      end

      typed_by_user!
      return "no history yet" unless @history.forget_all

      @ctx.log.info(:memory_history_forgot, all: true)
      "The history is deleted. The next turn starts a new one."
    end

    def typed_by_user!
      raise Refused, "only you can do this: type it in chi web or in a chi terminal" unless @ctx.user_typed?
    end

    # The memory +name+: without --scope the project's first, as memory_read looks.
    def find(git, name)
      raise Refused, "#{name} is no memory name" if name.include?("/")

      dirs = { "project" => @ctx.project.memories_dir, "system" => @history.root }.compact
      dirs = dirs.slice(@options[:scope]) if @options[:scope]
      dirs.each do |scope, dir|
        memory = Memory.new(name, scope, @history.folders(dir))
        return memory if memory.recorded(git).any?
      end
      raise Refused, "the history has no memory #{name}#{" in the #{@options[:scope]} scope" if @options[:scope]}"
    end

    def files_text(count) = "#{count} file#{"s" if count != 1}"

    def time(seconds) = Time.at(seconds.to_i).strftime(TIME)

    def size(dir)
      bytes = Dir.glob("**/*", base: dir).sum { |path| File.size?(File.join(dir, path)).to_i }
      format("%.1f MB", bytes / 1_048_576.0)
    end
  end
end
