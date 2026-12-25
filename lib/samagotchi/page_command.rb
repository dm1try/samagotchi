# frozen_string_literal: true

require "json"
require_relative "cli/command"
require_relative "cli/exit"
require_relative "cli/flags"
require_relative "message_time"
require_relative "pages"
require_relative "pages/store"
require_relative "pages/launch"
require_relative "pages/text_form"

module Samagotchi
  # `chi page`: run, show, list and remove pages (docs/pages.md). run goes through
  # Pages::Launch, the one launch path chi web's Refresh takes too, and
  # prints what a model needs to check its own work: per block a few lines,
  # a table's labels, first rows and total, formatted as the page shows them
  # (the words are Pages::TextForm's). show prints the stored result and runs
  # nothing. expect tells the session it runs in what its user presses on a
  # page (Pages::Expect).
  class PageCommand
    include CLI::Command

    # The help, with the folder chi page reads its scripts from as the user
    # sees it (~ for the home folder). Read when printed, so a config home set
    # after load (XDG_CONFIG_HOME) names its own pages folder.
    def self.usage(pages_dir: Paths.tilde(Pages.scripts_dir))
      <<~TEXT
        Usage: chi page <run|show|list|rm|expect> [options]
          run NAME [name=value …] [--format text|json|lines]   run #{pages_dir}/NAME.rb (else an installed bundle's page NAME) in a process of its own (in the
               pages folder, cut at #{Pages::TIMEOUT_SECONDS} s with what it started), store what it built and print a summary of
               each block (json: the stored page; lines: the stored page in full, a line per text line and table
               row, `|` between cells (`\\|` and `\\\\` for a `|` and a `\\` in one), `== block N` before each block (a
               block's own line starting `== block ` gets a `\\` before it)). A name=value sets a param the script
               declares (`param`); the run is strict, so a value the page doesn't offer fails it, and a param-less
               page runs as before. A failed run keeps the last good result.
               Exit 1 when the script raised, was stopped or broke a limit, when there is no such page or it is
               already running.
        show NAME [N] [--format text|json|lines]   print the stored result and run nothing: the title, when it ran, each param
               with its choices (the one shown in brackets), a line per block and the `run` line for these choices.
               With N, block N in full: a text's lines, a table's rows, a walk's steps (json and lines: as `run`
               prints them, without N). Exit 1 when there is no such page or no such block; 0 for a page that never
               ran or whose last run failed.
        list [--format text|json]   every page: its title, when it last ran or failed (and on which line),
               (never ran), "changed" when the script changed since the result was made, and the bundle a page
               comes with (json: bundle, and script: the path of the script it runs)
        rm NAME   remove a page: its script and its stored result (a bundle's page stays: uninstall the bundle)
        expect NAME [--why TEXT]   inside a chi session only: when the user presses another choice on the page in chi
               web, this session gets one note with the choices, right before the user's next message. For 24 h; run
               it again to start from the choices shown now. --why: what the choice is for (the note says it).
        expect NAME --stop   no more notes about this page
      TEXT
    end

    # The help as chi loaded, for callers that want the text itself.
    USAGE = usage

    SUBCOMMANDS = %w[run show list rm expect].freeze

    FLAGS = {
      "run" => CLI::Flags.new(help: HELP_WORDS) { |f| f.value "--format" },
      "show" => CLI::Flags.new(help: HELP_WORDS) { |f| f.value "--format" },
      "list" => CLI::Flags.new(help: HELP_WORDS) { |f| f.value "--format" },
      "rm" => CLI::Flags.new(help: HELP_WORDS),
      "expect" => CLI::Flags.new(help: HELP_WORDS) do |f|
        f.value "--why"
        f.switch "--stop"
      end
    }.freeze

    # The formats run and show print (list: text and json).
    RUN_FORMATS = %w[text json lines].freeze

    def initialize(argv, stdout: $stdout, stderr: $stderr, env: ENV)
      @argv = argv.dup
      @stdout = stdout
      @stderr = stderr
      @env = env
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
      failed(e.message)
    rescue Interrupt
      CLI::Exit::INTERRUPTED
    end

    private

    def command_name = @sub && SUBCOMMANDS.include?(@sub) ? "chi page #{@sub}" : "chi page"
    def usage_on_error = nil

    # @return [Integer] 1, after the line
    def failed(message)
      error_line("#{command_name}: #{message}")
      CLI::Exit::FAILED
    end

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
        Pages::TextForm.lines(result.page, stderr: (result.stderr unless result.ok?)).each { |line| @stdout.puts(line) }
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
      pline = Pages::TextForm.params_line(page)
      @stdout.puts(pline) if pline
      page.blocks.each { |block| Pages::TextForm.summary(block).each { |line| @stdout.puts(line) } }
    end

    def print_failure(result)
      page = result.page
      error = page.error
      @stdout.flush
      @stderr.puts("error: #{"line #{error.line}: " if error&.line}#{error&.message}")
      Pages::TextForm.stderr_tail(result.stderr.to_s).each { |line| @stderr.puts("  #{line}") }
      @stderr.puts("the result of #{local(page.ran_at)} is kept") if page.ran_at
    end

    # The stored page: no run, no lock, nothing written.
    def run_show(options, args)
      format = options[:format]
      refused = format_refusal(format, RUN_FORMATS)
      return refused if refused

      parsed = show_args(args, format)
      return parsed if parsed.is_a?(Integer)

      name, number = parsed
      raise Pages::Missing, name unless Pages.exists?(name)

      page = Pages::Store.read(name)
      return no_block(page, number) if number && number > page.blocks.size

      lines = if format == "json" then [JSON.generate(page.to_json_hash)]
              elsif format == "lines" then Pages::TextForm.lines(page)
              elsif number then Pages::TextForm.opened(page, number)
              else Pages::TextForm.tree(page)
              end
      lines.each { |line| @stdout.puts(line) }
      CLI::Exit::OK
    end

    # `chi page show`'s arguments: NAME, then at most one block number, from
    # 1, for the text format only.
    # @return [Array(String, Integer), Array(String, nil), Integer] [name,
    #   number] or an exit code
    def show_args(args, format)
      return usage_error("give the page's NAME") if args.empty?

      name, number, extra = args
      stray = extra || (number unless number.nil? || number.match?(/\A[1-9]\d*\z/))
      return usage_error("show takes NAME and a block number (unexpected #{stray})") if stray
      return usage_error("a block number goes with the tree: leave --format out") if number && !["text", nil].include?(format)

      [Pages.check_name!(name), number&.to_i]
    end

    def no_block(page, number)
      size = page.blocks.size
      has = if size.zero?
              "no blocks"
            else
              "#{size} #{size == 1 ? "block" : "blocks"} (no block #{number})"
            end
      failed("page #{page.name} has #{has}")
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

    # For the session chi's execute runs this in, no other.
    def run_expect(options, args)
      name = one_name(args)
      return name if name.is_a?(Integer)
      return usage_error("--why and --stop don't go together") if options[:why] && options[:stop]

      id = @env.fetch("SAMAGOTCHI_PARENT_SESSION", "").to_s.strip
      return failed("only inside a chi session, for that session") if id.empty? || id == "chi"

      options[:stop] ? stop_expecting(name, id) : expect_choice(name, options[:why], id)
    rescue Pages::Expect::Refused, ContextSources::Invalid => e
      failed(e.message)
    end

    def expect_choice(name, why, id)
      source = Pages::Expect.start(name, session_id: id, why: why)
      @stdout.puts("page #{name}: when your user presses another choice (now #{source.expects.text.lines(chomp: true).join(", ")}), " \
                   "you get a note before their next message. For 24 h; chi page expect #{name} --stop ends it.")
      CLI::Exit::OK
    end

    def stop_expecting(name, id)
      return failed("this session isn't waiting for a choice on page #{name}") unless Pages::Expect.stop(name, session_id: id)

      @stdout.puts("page #{name}: no more notes about its choices")
      CLI::Exit::OK
    end
  end
end
