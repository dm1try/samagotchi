# frozen_string_literal: true

require "fileutils"
require "open3"
require "time"
require_relative "map"
require_relative "../spec_processes"

class SpecMap
  # script/spec-map record [-n N] | show SPEC | show FILE#name | show FILE
  #
  # record: the full suite (both spec roots) through parallel_rspec with the
  # recorder in every Ruby process, then the map, written to the main
  # checkout's tmp/spec_map.json. show: what the map says, to read a miss.
  class Command
    USAGE = <<~TEXT
      usage: script/spec-map record [-n N]
             script/spec-map show SPEC | FILE#name | FILE [--map FILE]

      record   runs the full suite (spec and the bundles' own specs) with
               bundle exec parallel_rspec (-n N; default one process per
               core, #{SpecProcesses::MOST} at most, or PARALLEL_TEST_PROCESSORS), recording which lib, bin and
               script methods each spec file runs; writes the main checkout's
               tmp/spec_map.json and exits with the suite's status. A red run
               still writes the map, stamped with its failures; an interrupted
               run, or one that lost a runner, writes nothing.
      show     what a spec file executes, which spec files execute a method
               (FILE#name) or any method of a file (FILE).
    TEXT

    # +command+: the suite's argv (the default is parallel_rspec over both
    # spec roots); +env+: the environment the command starts from.
    def initialize(argv, out: $stdout, err: $stderr, dir: Dir.pwd, command: nil, env: ENV)
      @argv = argv.dup
      @out = out
      @err = err
      @dir = dir
      @command = command
      @env = env
    end

    # @return [Integer] the suite's status for record; 0 for show; 2 for a
    # usage error; 1 for a refusal.
    def run
      case @argv.shift
      when "record" then record
      when "show" then show
      else usage
      end
    end

    private

    def usage
      @err.puts USAGE
      2
    end

    def root
      @root ||= begin
        out, status = Open3.capture2("git", "-C", @dir, "rev-parse", "--show-toplevel", err: File::NULL)
        status.success? ? File.realpath(out.chomp) : nil
      end
    end

    def record
      n = nil
      until @argv.empty?
        arg = @argv.shift
        return usage unless arg == "-n" && @argv.first.to_s.match?(/\A[1-9]\d*\z/)

        n = @argv.shift
      end
      return refuse("not in a git repository") unless root
      return refuse("already inside a recording (SPEC_MAP_DIR is set)") if @env["SPEC_MAP_DIR"]

      file = SpecMap.path(root)
      sha = git("rev-parse", "HEAD")
      dirty = !git("status", "--porcelain").to_s.empty?
      parts = File.join(root, "tmp", "spec_map_parts-#{Process.pid}-#{Time.now.strftime("%Y%m%d%H%M%S")}")
      FileUtils.mkdir_p(parts)
      status, interrupted = SpecProcesses.balanced(SpecMap.read(file)) { |balance| run_suite(parts, n, balance) }
      return refuse("interrupted: no map written") if interrupted

      data = SpecMap.merge(parts)
      map = stamp(data, sha: sha, dirty: dirty, exit: status.exitstatus || 1)
      volatile = map.fill_volatile(SpecMap.read(file))
      map.write(file)
      @out.puts summary(map, data, volatile)
      status.success? ? 0 : (status.exitstatus || 1)
    rescue Refused => e
      refuse("#{e.message}; no map written")
    ensure
      FileUtils.rm_rf(parts) if parts
    end

    # [Process::Status, interrupted?]. Ctrl-C reaches the suite through the
    # terminal; a TERM sent to this process is passed on.
    def run_suite(parts, n, balance)
      interrupted = false
      env = suite_env(parts)
      pid = Process.spawn(env, *suite_command(n, balance), chdir: root)
      previous = %w[INT TERM].to_h do |signal|
        [signal, trap(signal) do
          interrupted = true
          Process.kill(signal, pid) if signal == "TERM"
        end]
      end
      _, status = Process.wait2(pid)
      [status, interrupted || status.signaled?]
    ensure
      previous&.each { |signal, handler| trap(signal, handler || "DEFAULT") }
    end

    # RUBYOPT is set here, outside the suite, so Bundler's unbundled env
    # (chi bundle test's child) keeps it.
    def suite_env(parts)
      child = File.expand_path("child.rb", __dir__)
      rubyopt = @env["RUBYOPT"].to_s.split.reject { |opt| opt.end_with?("/script/spec_map/child.rb") }
      { "SPEC_MAP_DIR" => parts, "SPEC_MAP_ROOT" => root, "SPEC_MAP_SPEC" => nil,
        "RUBYOPT" => [*rubyopt, "-r#{child}"].join(" ") }
    end

    def suite_command(n, balance = [])
      return @command if @command

      bundles = Dir.glob("lib/samagotchi/bundles/*/spec", base: root).sort
      ["bundle", "exec", "parallel_rspec", *(n ? ["-n", n] : SpecProcesses.full_suite(env: @env)), *balance, "spec", *bundles]
    end

    def stamp(data, sha:, dirty:, exit:)
      fields = { "version" => VERSION, "sha" => sha, "dirty" => dirty, "recorded_at" => Time.now.utc.iso8601,
                 "ruby" => RUBY_VERSION, "platform" => RUBY_PLATFORM, "examples" => data["examples"],
                 "failures" => data["failures"], "exit" => exit }
      SpecMap.new(fields.merge(data.slice("methods", "specs", "load", "floor")).merge("volatile" => []))
    end

    def summary(map, data, (volatile, how))
      "spec-map: #{map.sha.to_s[0, 9]}#{" (dirty)" if map.dirty?}: #{map.spec_paths.size} spec files, " \
        "#{map.method_keys.size} methods, #{data["load"].size} at load, #{data["floor"].size} floor; #{data["runners"]} runner parts, " \
        "#{data["children"]} child parts merged, #{data["dropped"]} dropped; #{volatile} volatile (#{how}); " \
        "#{map.examples} examples, #{map.failures} failures -> #{SpecMap.path(root)}"
    end

    def show
      at = @argv.index("--map")
      file = at && @argv.slice!(at, 2)[1]
      args = @argv
      return usage if (at && !file) || args.size != 1
      return refuse("not in a git repository") unless file || root

      map = file ? SpecMap.read(file) : SpecMap.load(root)
      return refuse("no spec map at #{file || SpecMap.path(root)} (script/spec-map record makes one)") unless map

      @out.puts "map #{map.sha.to_s[0, 9]}, recorded #{map.recorded_at}#{" (dirty)" if map.dirty?}, " \
                "#{map.failures} failures"
      show_one(map, args.first)
      0
    end

    def show_one(map, arg)
      if arg.include?("#")
        path, name = arg.split("#", 2)
        return @out.puts("#{arg}: not in the map (never ran in the recording)") unless map.knows?(path, name)

        flags = [("ran at load" if map.load_time?(path, name)), ("volatile" if map.volatile?(path, name))].compact
        specs = map.specs_for(path, [name])
        @out.puts "#{arg}: executed by #{specs.size} spec files#{" (#{flags.join(", ")})" unless flags.empty?}"
        specs.each { |spec| @out.puts "  #{spec}" }
      elsif map.row?(arg)
        methods = map.methods_of(arg)
        @out.puts "#{arg}: #{methods.size} methods, #{map.seconds(arg)} s"
        methods.each { |key| @out.puts "  #{key}" }
      elsif map.knows_file?(arg)
        specs = map.specs_for_file(arg)
        @out.puts "#{arg}: its methods executed by #{specs.size} spec files"
        specs.each { |spec| @out.puts "  #{spec}" }
      else
        @out.puts "#{arg}: no row and no method in the map"
      end
    end

    def git(*)
      out, status = Open3.capture2("git", "-C", root, *, err: File::NULL)
      status.success? ? out.chomp : nil
    end

    def refuse(message)
      @err.puts "spec-map: #{message}"
      1
    end
  end
end
