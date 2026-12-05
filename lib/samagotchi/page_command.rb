# frozen_string_literal: true

require "json"
require_relative "cli/command"
require_relative "cli/exit"
require_relative "cli/flags"
require_relative "message_time"
require_relative "pages"
require_relative "pages/store"
require_relative "pages/launch"

module Samagotchi
  # `chi page`: run, list and remove pages (docs/pages.md). run goes through
  # Pages::Launch, the one launch path chi web's Refresh takes too, and
  # prints what a model needs to check its own work: per block a few lines,
  # a table's labels, first rows and total, formatted as the page shows them.
  class PageCommand
    include CLI::Command

    # The help, with the folder chi page reads its scripts from as the user
    # sees it (~ for the home folder). Read when printed, so a config home set
    # after load (XDG_CONFIG_HOME) names its own pages folder.
    def self.usage(pages_dir: Paths.tilde(Pages.scripts_dir))
      <<~TEXT
        Usage: chi page <run|list|rm> [options]
          run NAME [name=value …] [--format text|json|lines]   run #{pages_dir}/NAME.rb (else an installed bundle's page NAME) in a process of its own (in the
               pages folder, cut at #{Pages::TIMEOUT_SECONDS} s with what it started), store what it built and print a summary of
               each block (json: the stored page; lines: the stored page in full, a line per text line and table
               row, `|` between cells (`\\|` and `\\\\` for a `|` and a `\\` in one), `== block N` before each block (a
               block's own line starting `== block ` gets a `\\` before it)). A name=value sets a param the script
               declares (`param`); the run is strict, so a value the page doesn't offer fails it, and a param-less
               page runs as before. A failed run keeps the last good result.
               Exit 1 when the script raised, was stopped or broke a limit, when there is no such page or it is
               already running.
        list [--format text|json]   every page: its title, when it last ran or failed (and on which line),
               (never ran), "changed" when the script changed since the result was made, and the bundle a page
               comes with (json: bundle, and script: the path of the script it runs)
        rm NAME   remove a page: its script and its stored result (a bundle's page stays: uninstall the bundle)
      TEXT
    end

    # The help as chi loaded, for callers that want the text itself.
    USAGE = usage

    SUBCOMMANDS = %w[run list rm].freeze

    FLAGS = {
      "run" => CLI::Flags.new(help: HELP_WORDS) { |f| f.value "--format" },
      "list" => CLI::Flags.new(help: HELP_WORDS) { |f| f.value "--format" },
      "rm" => CLI::Flags.new(help: HELP_WORDS)
    }.freeze

    # The formats run prints (list: text and json).
    RUN_FORMATS = %w[text json lines].freeze

    # How much of a run's summary each block gets.
    TEXT_LINES = 3
    TEXT_CHARS = 240
    TABLE_ROWS = 3
    STDERR_LINES = 10
    BLANK = "—"

    def initialize(argv, stdout: $stdout, stderr: $stderr)
      @argv = argv.dup
      @stdout = stdout
      @stderr = stderr
    end

    # @return [Integer] 0 done, 1 failed (the script, no such page, busy), 2 usage
    def run
      @sub = @argv[0]
      if @sub.nil? || HELP_WORDS.include?(@sub)
        @stdout.puts(usage_text)
        return CLI::Exit::OK
      end
      return usage_error("unknown subcommand #{@sub}") unless SUBCOMMANDS.include?(@sub)

      parsed = parse_flags(FLAGS.fetch(@sub), @argv[1..])
      return parsed if parsed.is_a?(Integer)

      send(:"run_#{@sub}", parsed.options, parsed.args)
    rescue Pages::BadName => e
      usage_error(e.message)
    rescue Pages::Missing, Pages::Busy, Pages::FromBundle => e
      error_line("#{command_name}: #{e.message}")
      CLI::Exit::FAILED
    rescue Interrupt
      CLI::Exit::INTERRUPTED
    end

    # The summary's form of a cell: :money as $0.0000, :count as 1.2k / 3.4M,
    # nil as —, anything else as it is.
    def self.cell(value, format)
      return BLANK if value.nil?
      return value.to_s unless value.is_a?(Numeric)

      case format
      when "money" then Kernel.format("$%.4f", value)
      when "count" then count(value)
      else value.to_s
      end
    end

    # What starts a block's header in `--format lines`.
    HEADER = "== block "

    # The stored page as lines, uncut (`--format lines`): what a model reads
    # in parts (a tool's saved output, by start_line) where the one-line
    # JSON can't be. The name and title, when it ran (and the params of that
    # run, if any, then the failure since, if any, with the last lines of the
    # failed run's stderr), then `== block N: type` before each block: a
    # text's lines as they are; a table's labels, one row a line (cells as
    # the summary formats them, `|` between, a newline in a cell as a space,
    # `\` and `|` in a cell as `\\` and `\|`) and the total; a walk's title
    # and one step a line. A block's line that starts with `== block ` gets a
    # `\` before it, so no block forges a header.
    # @param page [Pages::Stored]
    # @param stderr [String, nil] a failed run's stderr (its tail follows the error)
    # @return [Array<String>]
    def self.lines(page, stderr: nil)
      head = [%(page #{page.name}: #{page.title.to_s.inspect}), "ran_at: #{page.ran_at || "never"}"]
      pline = params_line(page)
      head << pline if pline
      error = page.error
      if error
        head << "error: #{"line #{error.line}: " if error.line}#{error.message.to_s.gsub(/[\r\n]+/, " ")}"
        head.concat(stderr_tail(stderr.to_s).map { |line| "  #{line}" })
      end
      blocks = Array(page.blocks).each_with_index.flat_map do |block, i|
        ["#{HEADER}#{i + 1}: #{block["type"]}", *block_lines(block).map { |line| line.start_with?(HEADER) ? "\\#{line}" : line }]
      end
      head + blocks
    end

    # The summary's params line, the same in `--format text` (after the head
    # line) and `--format lines` (after `ran_at:`): one `name=value` per
    # param with its choice values in brackets, joined ", ". nil when the
    # stored page has no params.
    # @param page [Pages::Stored]
    # @return [String, nil]
    def self.params_line(page)
      params = page.params
      return nil if params.nil? || params.empty?

      parts = params.map do |param|
        values = Array(param["choices"]).map { |choice| choice["value"] }.join(", ")
        "#{param["name"]}=#{param["value"]} (#{values})"
      end
      "params: #{parts.join(", ")}"
    end

    # The last non-empty lines of a run's stderr, as a failure prints them.
    def self.stderr_tail(text)
      text.lines.map(&:chomp).reject(&:empty?).last(STDERR_LINES)
    end

    def self.block_lines(block)
      case block["type"]
      when "text" then block["text"].to_s.split("\n", -1)
      when "table" then table_lines(block)
      when "walk" then walk_lines(block["data"] || {})
      else []
      end
    end

    # A cell as `--format lines` prints it: one line, `\` and `|` escaped,
    # so a `|` in a cell never reads as another column.
    def self.line_cell(text)
      text.to_s.gsub(/[\r\n]+/, " ").gsub(/[\\|]/) { |c| "\\#{c}" }
    end

    def self.table_lines(block)
      columns = Array(block["columns"])
      row = ->(cells) { columns.each_with_index.map { |c, i| line_cell(cell(cells[i], c["format"])) }.join(" | ") }
      dropped = block["dropped"].to_i
      [columns.map { |c| line_cell(c["label"]) }.join(" | "), *Array(block["rows"]).map(&row),
       *("total: #{row.call(block["total"])}" if block["total"]), *("(#{dropped} rows dropped)" unless dropped.zero?)]
    end

    def self.walk_lines(data)
      steps = Array(data["steps"]).map do |step|
        if step.is_a?(Hash)
          step.values.map { |v| line_cell(v.is_a?(String) ? v : JSON.generate(v)) }.join(" | ")
        else
          step.to_s
        end
      end
      ["walk: #{data["title"]}", *steps]
    end

    def self.count(value)
      size = value.abs
      return value.to_s if size < 1000

      text, unit = size < 1_000_000 ? [value / 1000.0, "k"] : [value / 1_000_000.0, "M"]
      "#{Kernel.format("%.1f", text).delete_suffix(".0")}#{unit}"
    end

    private

    def command_name = @sub && SUBCOMMANDS.include?(@sub) ? "chi page #{@sub}" : "chi page"
    def usage_on_error = nil
    def usage_text = self.class.usage

    def one_name(args)
      return usage_error("give the page's NAME") if args.empty?
      return usage_error("#{@sub} takes one NAME (unexpected #{args[1]})") if args.size > 1

      Pages.check_name!(args.first)
    end

    def run_run(options, args)
      format = options[:format]
      refused = format_refusal(format, RUN_FORMATS)
      return refused if refused

      parsed = run_args(args)
      return parsed if parsed.is_a?(Integer)

      name, params = parsed

      result = Pages::Launch.run(name, launch_dir: launch_dir, params: params)
      if format == "json"
        @stdout.puts(JSON.generate(result.page.to_json_hash))
      elsif format == "lines"
        self.class.lines(result.page, stderr: (result.stderr unless result.ok?)).each { |line| @stdout.puts(line) }
      elsif result.ok?
        print_summary(result)
      else
        print_failure(result)
      end
      result.ok? ? CLI::Exit::OK : CLI::Exit::FAILED
    end

    # `chi page run`'s arguments: the page's NAME, then any number of
    # name=value params, each split at the first "=" (the name matching
    # Pages::PARAM_NAME, the value not empty, no name twice). Anything else
    # is a usage error, like a bad page name. The run is strict (Launch's
    # default), so a value the page doesn't offer fails it.
    # @return [Array(String, Hash), Integer] [name, params] or an exit code
    def run_args(args)
      return usage_error("give the page's NAME") if args.empty?

      name = Pages.check_name!(args.first)
      params = {}
      args[1..].each do |arg|
        key, value = arg.split("=", 2)
        unless key && !key.empty? && Pages::PARAM_NAME.match?(key) && value && !value.empty?
          return usage_error("#{arg.inspect} isn't name=value (the name a param's, the value not empty)")
        end
        return usage_error("param #{key} is given twice") if params.key?(key)

        params[key] = value
      end
      [name, params]
    end

    # The folder it was typed in: the script's runtime.launch_dir; nil
    # when that folder is gone (the run itself happens in the pages folder).
    def launch_dir
      Dir.pwd
    rescue Errno::ENOENT
      nil
    end

    def print_summary(result)
      page = result.page
      @stdout.puts(%(page #{page.name}: #{page.title.inspect} (#{Kernel.format("%.1f", result.seconds)} s)))
      pline = self.class.params_line(page)
      @stdout.puts(pline) if pline
      page.blocks.each { |block| summary(block).each { |line| @stdout.puts(line) } }
    end

    def summary(block)
      case block["type"]
      when "text" then text_summary(block["text"].to_s)
      when "table" then table_summary(block)
      when "walk" then [%(- walk: #{block.dig("data", "title").to_s.inspect}, #{Array(block.dig("data", "steps")).size} steps)]
      else ["- #{block["type"]}"]
      end
    end

    def text_summary(text)
      lines = text.lines.map(&:chomp)
      shown = lines.first(TEXT_LINES).join("\n")
      cut = lines.size > TEXT_LINES || shown.size > TEXT_CHARS
      shown = shown[0, TEXT_CHARS]
      first, *rest = shown.split("\n", -1)
      ["- text: #{first}#{" …" if cut && rest.empty?}", *rest.each_with_index.map do |line, i|
        "    #{line}#{" …" if cut && i == rest.size - 1}"
      end]
    end

    def table_summary(block)
      columns = Array(block["columns"])
      rows = Array(block["rows"])
      dropped = block["dropped"].to_i
      head = "- table, #{rows.size} rows#{" (#{dropped} dropped)" unless dropped.zero?}, columns: " \
             "#{columns.map { |c| c["label"] }.join(", ")}"
      line = ->(cells) { columns.each_with_index.map { |c, i| self.class.cell(cells[i], c["format"]) }.join(" | ") }
      [head, *rows.first(TABLE_ROWS).map { |cells| "    #{line.call(cells)}" },
       *("    total: #{line.call(block["total"])}" if block["total"])]
    end

    def print_failure(result)
      page = result.page
      error = page.error
      @stdout.flush
      @stderr.puts("error: #{"line #{error.line}: " if error&.line}#{error&.message}")
      self.class.stderr_tail(result.stderr.to_s).each { |line| @stderr.puts("  #{line}") }
      @stderr.puts("the result of #{local(page.ran_at)} is kept") if page.ran_at
    end

    def run_list(options, args)
      return usage_error("list takes no NAME (unexpected #{args.first})") unless args.empty?

      format = options[:format]
      refused = format_refusal(format)
      return refused if refused

      pages = Pages::Store.list
      if format == "json"
        @stdout.puts(JSON.generate(pages.map do |page|
          page.to_json_hash.except("blocks").merge("state" => page.state.to_s, "changed" => page.changed?,
                                                   "bundle" => page.bundle, "script" => page.script)
        end))
      elsif pages.empty?
        @stdout.puts("no pages (a page is a script at #{Paths.tilde(Pages.scripts_dir)}/NAME.rb)")
      else
        print_list(pages)
      end
      CLI::Exit::OK
    end

    def print_list(pages)
      table = pages.map do |page|
        # A control character (a newline, a tab) in a title would break the row.
        title = page.state == :never_ran ? "(never ran)" : page.title.to_s.gsub(/[[:cntrl:]]+/, " ")
        notes = [status(page), ("changed" if page.changed?), ("#{page.bundle} bundle" if page.bundle)]
        [page.name, title, notes.compact.reject(&:empty?).join(", ")]
      end
      widths = table.transpose.map { |column| column.map(&:length).max }
      table.each do |row|
        @stdout.puts(row.each_with_index.map { |cell, i| i == row.size - 1 ? cell : cell.ljust(widths[i]) }.join("  ").rstrip)
      end
    end

    def status(page)
      case page.state
      when :ok then "ran #{ago(page.ran_at)}"
      when :failed then "failed #{ago(page.error.at)}#{" (line #{page.error.line})" if page.error.line}"
      else ""
      end
    end

    def ago(iso)
      seconds = Time.now - Time.iso8601(iso.to_s)
      seconds < 60 ? "#{[seconds.round, 0].max} s ago" : "#{MessageTime.ago(seconds)} ago"
    rescue ArgumentError
      "at #{iso}"
    end

    def local(iso)
      Time.iso8601(iso.to_s).localtime.strftime("%Y-%m-%d %H:%M")
    rescue ArgumentError
      iso.to_s
    end

    def run_rm(_options, args)
      name = one_name(args)
      return name if name.is_a?(Integer)

      Pages::Store.remove(name)
      @stdout.puts("removed page #{name}")
      CLI::Exit::OK
    end
  end
end
