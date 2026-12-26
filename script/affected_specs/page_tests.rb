# frozen_string_literal: true

require "tempfile"

module AffectedSpecs
  # The page tests (`npm test`, all of them: 15 s) beside a --run's Ruby
  # specs: #start, then #finish waits for them and answers. Their output is
  # kept, and shown only when they are red.
  class PageTests
    COMMAND = %w[npm test].freeze
    # Without the summary Node prints last, this much of the output's end.
    TAIL_LINES = 80

    # +count+: how many tests Node says it ran (nil when it did not say);
    # +failures+: what to show of a red run, nil for a green one.
    Result = Data.define(:green, :count, :failures)

    def initialize(root, command: COMMAND)
      @root = root
      @command = command
    end

    def start
      @log = Tempfile.create("page-tests-")
      @pid = Process.spawn(*@command, chdir: @root, in: File::NULL, pgroup: true, %i[out err] => @log.path)
    rescue SystemCallError => e
      @error = "can't start #{@command.join(" ")}: #{e.message}"
    end

    # @return [Result]
    def finish
      return Result.new(green: false, count: nil, failures: @error) if @error

      _, status = Process.wait2(@pid)
      @pid = nil
      text = File.read(@log.path, encoding: "UTF-8").scrub
      Result.new(green: status.success?, count: text[/^\S+ tests (\d+)$/, 1], failures: (failures(text) unless status.success?))
    end

    # Ends the tests when nobody will #finish them, and removes the log.
    def close
      if @pid
        Process.kill("TERM", -@pid)
        Process.wait(@pid)
      end
    rescue SystemCallError
      nil # already gone
    ensure
      if @log
        @log.close
        File.delete(@log.path)
      end
    end

    private

    # Node lists the failed tests again after its counts.
    def failures(text)
      shown = text[/^\S+ failing tests:$.*/m] || text.lines.last(TAIL_LINES).join
      return shown if File.directory?(File.join(@root, "node_modules"))

      "#{shown.chomp}\nno node_modules in this checkout: run npm ci\n"
    end
  end
end
