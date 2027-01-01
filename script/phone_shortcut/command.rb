# frozen_string_literal: true

require "fileutils"
require "open3"
require "optparse"
require_relative "check"
require_relative "plist"
require_relative "recipe"

module PhoneShortcut
  # script/phone-shortcut build: writes, checks and signs the file. It imports,
  # opens and runs nothing, and reads no config, session or token of chi's.
  class Command
    SHORTCUTS = "/usr/bin/shortcuts"
    DIR = File.expand_path("../../tmp/phone-shortcut", __dir__)
    SIGNED = <<~TEXT
      Don't share the signed file: it holds your Apple ID's signing data.
      Next: open it on this Mac and answer its two questions (chi web's address and token); iCloud brings it to the iPhone.
    TEXT

    def initialize(argv, out: $stdout, err: $stderr, shortcuts: SHORTCUTS)
      @argv = argv.dup
      @out = out
      @err = err
      @shortcuts = shortcuts
      @options = { name: "chi voice", out: DIR, new_toolkit: nil, typed: false }
    end

    # @return [Integer] the exit code: 0, 1 (a failed check or signing), 2 (usage)
    def run
      parser.parse!(@argv)
      return usage(parser.to_s, @out, 0) if @help
      return usage("usage: script/phone-shortcut build [options] (--help lists them)") unless @argv == ["build"]
      return usage("--name is the file's name too: not empty, no / and no leading dot") if @options[:name].match?(%r{\A\s*\z|\A\.|/})

      build
    rescue OptionParser::ParseError => e
      usage(e.message)
    end

    private

    def parser
      @parser ||= OptionParser.new do |opts|
        opts.banner = "usage: script/phone-shortcut build [options]"
        opts.on("--name NAME", "the Shortcut's name (#{@options[:name]})") { |value| @options[:name] = value }
        opts.on("--new-toolkit NAME", "the toolkit a New session gets (none: chi's default)") { |value| @options[:new_toolkit] = value }
        opts.on("--out DIR", "where the files go (tmp/phone-shortcut)") { |value| @options[:out] = value }
        opts.on("--typed", "for a test at a desk: typed messages, and each spoken text also shown") { @options[:typed] = true }
        opts.on("-h", "--help") { @help = true }
      end
    end

    def usage(text, stream = @err, code = 2)
      stream.puts text
      code
    end

    def build
      file = Recipe.build(@options[:name], new_toolkit: @options[:new_toolkit], typed: @options[:typed])
      problems = Check.new(file, new_toolkit: @options[:new_toolkit]).problems
      return usage(["the steps are wrong, nothing written:", *problems], @err, 1) if problems.any?

      dir = File.expand_path(@options[:out])
      unsigned, signed = ["unsigned.shortcut", "shortcut"].map { |ending| File.join(dir, "#{@options[:name]}.#{ending}") }
      FileUtils.mkdir_p(dir)
      FileUtils.rm_f(signed)
      File.write(unsigned, Plist.dump(file))
      @out.puts "checked: #{file["WFWorkflowActions"].size} steps, no problems", "unsigned: #{unsigned}"
      sign(unsigned, signed)
    end

    # The default mode only: the other one sends the file to Apple, for everybody to use.
    def sign(unsigned, signed)
      unless File.executable?(@shortcuts)
        @out.puts "not signed: no #{@shortcuts} here (macOS has it), and Shortcuts opens only signed files"
        return 0
      end
      said, status = Open3.capture2e(@shortcuts, "sign", "--mode", "people-who-know-me", "--input", unsigned, "--output", signed)
      return usage("signing failed: #{said.strip}", @err, 1) unless status.success? && File.size?(signed)

      @out.puts "signed: #{signed}", SIGNED
      0
    end
  end
end
