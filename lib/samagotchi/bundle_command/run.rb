# frozen_string_literal: true

require_relative "../cli/exit"
require_relative "../installed_bundles"
require_relative "runtime"

module Samagotchi
  class BundleCommand
    # `chi bundle run NAME [words…]`: an installed bundle's own terminal
    # command, the script its manifest's command: names (docs/plugins.md, "A
    # terminal command"). A bundle that can't run is refused with one line that
    # says why. The script is loaded into this process, on chi's Ruby, with a
    # fresh module as its wrap (Kernel#load, as Pages::Runner does), which gives
    # its top level `runtime` and `args`; a file it requires sees neither. The
    # folder, the terminal and stdin are the user's, and there is no time
    # limit. Its `exit N` is the status.
    class Run
      # Why the bundle's command doesn't run (one line).
      class Refused < StandardError; end

      HELP = <<~TEXT
        Usage: chi bundle run NAME [WORDS...]
          Runs the command an installed bundle brings (its manifest's command:), here, on chi's Ruby. Every word after
          NAME goes to it as it is, --help too. The exit status is the command's; 1 when it can't run, with why.
      TEXT
      # One word, no path and no flag; whether it is installed is asked next.
      NAME = %r{\A[^-./][^/\0]*\z}

      KEPT_FILE_WORDS = { missing: "is missing", stale: "may be another version's", edited: "differs from the installed one" }.freeze

      # @param argv [Array<String>] what follows `chi bundle run`: a help word
      #   counts before the name only
      # @return [Integer] exit status
      def self.call(argv, stdout: $stdout, stderr: $stderr)
        name, *words = argv
        if %w[-h --help].include?(name)
          stdout.puts(HELP)
          return CLI::Exit::OK
        end
        return new(name, words, stderr: stderr).run if name&.match?(NAME)

        stderr.puts(HELP.lines.first)
        CLI::Exit::USAGE
      end

      # @param words [Array<String>] what follows the name, unread
      def initialize(name, words, stderr: $stderr)
        @name = name
        @words = words
        @stderr = stderr
      end

      # @return [Integer] exit status
      def run
        path = script_path
      rescue Refused => e
        fail_with(e.message)
      else
        run_script(path)
      end

      private

      # The installed script, once the whole bundle is as installed: the
      # script loads its neighbours, so each is checked, as a context
      # provider's are (ContextProviders.command_for).
      def script_path
        standing = InstalledBundles.standing(@name)
        raise Refused, "bundle #{@name} isn't installed: chi bundle install #{@name}" unless standing
        raise Refused, "bundle #{@name}: #{standing.refusal.text}" unless standing.usable?

        file = command_file(standing.record.manifest)
        dir = InstalledBundles::Dir.new(name: @name)
        standing.record.scripts.each do |script, sha|
          refusal = dir.file_refusal(:scripts, script, sha)
          raise Refused, refusal.text if refusal
        end
        File.join(dir.scripts_dir, file)
      end

      # command: is read from the kept manifest.yml only (never mirrored in
      # the record), so one that isn't as installed is said here: the bundle
      # counts as usable then.
      def command_file(manifest)
        if manifest.origin != :kept
          words = KEPT_FILE_WORDS.fetch(manifest.standing || :missing)
          raise Refused, "bundle #{@name}'s manifest.yml #{words} (reinstall the bundle)"
        end
        problem = manifest.problems["command"]
        raise Refused, "bundle #{@name}'s manifest.yml: #{problem} (reinstall the bundle)" if problem

        manifest.command or raise Refused, "bundle #{@name} has no command"
      end

      def run_script(path)
        load(path, dsl(File.dirname(path)))
        CLI::Exit::OK
      rescue SystemExit => e
        e.status
      rescue Interrupt
        CLI::Exit::INTERRUPTED
      # SystemStackError and NoMemoryError are no StandardError, but a script's own bug all the same.
      rescue StandardError, ScriptError, SystemStackError, NoMemoryError => e
        fail_with("bundle #{@name}'s command failed: #{describe(e, File.dirname(path))}")
      end

      def dsl(scripts_dir)
        runtime = Runtime.new(scripts_dir: scripts_dir)
        words = @words
        Module.new do
          define_method(:runtime) { runtime }
          define_method(:args) { words }
          private :runtime, :args
        end
      end

      # The error on one line, with its place in the bundle.
      def describe(error, scripts_dir)
        frame = Array(error.backtrace).find { |line| line.start_with?("#{scripts_dir}/") }
        place = frame && frame.delete_prefix("#{scripts_dir}/")[/\A[^:]+:\d+/]
        text = error.message.lines.map(&:strip).reject(&:empty?).first.to_s.delete_prefix("#{scripts_dir}/")
        "#{text.empty? ? error.class : text}#{" (#{place})" if place}"
      end

      def fail_with(line)
        @stderr.puts("chi bundle run: #{line}")
        CLI::Exit::FAILED
      end
    end
  end
end
