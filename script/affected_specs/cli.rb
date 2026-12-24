# frozen_string_literal: true

require "open3"
require "optparse"
require_relative "git_tree"
require_relative "map_picks"
require_relative "picker"
require_relative "thread_leftovers"
require_relative "../spec_processes"

module AffectedSpecs
  # script/affected-specs [RANGE] [--why] [--all] [--cap N] [--run] [--map FILE | --no-map] [--audit FILE]
  #
  # The Ruby specs go to stdout, one per line (`script/affected-specs --run`
  # runs them); the node tests, hints, the "more" line and the spec map's
  # summary go to stderr.
  class CLI
    DEFAULT_CAP = 16
    NO_MAP = "no spec map (script/spec-map record makes one): name matches only"
    # A spec file named in any text: a failures log, a pasted CI log.
    SPEC_PATH = %r{(?:\./)?((?:spec|lib/samagotchi/bundles/[\w-]+/spec)/[\w/.-]*?_spec\.rb)}

    def initialize(argv, out: $stdout, err: $stderr, dir: Dir.pwd)
      @argv = argv.dup
      @out = out
      @err = err
      @dir = dir
    end

    # @return [Integer] 0, or 2 for a usage or git error
    def run
      options = parse
      return 2 unless options

      root = git("rev-parse", "--show-toplevel")&.chomp
      return fail_with("not in a git repository") || 2 unless root

      @root = root

      changed, tree = changes(root, options[:range])
      return 2 unless changed

      map = spec_map(options)
      return 2 if map == false

      result = Picker.new(changed: changed, tree: tree).pick
      picks = MapPicks.new(map: map, tree: tree, files: changed) if map
      return audit(result, options, picks) if options[:audit]

      report(result, options, picks)
    end

    private

    def parse
      options = { cap: DEFAULT_CAP }
      parser = OptionParser.new do |o|
        o.banner = <<~TEXT
          usage: script/affected-specs [RANGE] [options]

          Lists the spec files to run for a change, best first. With the spec map
          (script/spec-map record writes it): the changed specs, the specs that execute a
          changed method (or any method of a file changed outside its methods), the rules
          marked always, then the name matches below. The map's picks and the always rules'
          (these without a map too) are never cut by --cap; a summary line on stderr says what the answer rests on.
          The name matches: specs named after a changed file, the rules for specs that read
          docs or source as text, the other name matches, specs that name a changed method
          and its class (prism >= 1.0), specs that name the changed file's class, then specs
          that name only the method.
          Ruby specs on stdout (--run runs them); node tests and hints on stderr.

          RANGE: A..B, A...B (from their merge-base), or a base REV (compared with the
          working tree). Default: the merge-base with main (or origin/main), plus
          uncommitted and untracked files.
        TEXT
        o.on("--why", "Print the reason for each pick") { options[:why] = true }
        o.on("--all", "No cap") { options[:cap] = nil }
        o.on("--cap N", Integer, "Show at most N Ruby specs (default #{DEFAULT_CAP})") do |n|
          raise OptionParser::InvalidArgument, n.to_s if n.negative?

          options[:cap] = n
        end
        o.on("--run", "Run the Ruby picks: rspec, or parallel_rspec above #{MapPicks::PARALLEL_SECONDS} recorded seconds") do
          options[:run] = true
        end
        o.on("--jobs N", Integer, "Processes for a parallel --run (default #{SpecProcesses.picked}: one per two cores, #{SpecProcesses::MOST_PICKED} at most)") do |n|
          raise OptionParser::InvalidArgument, n.to_s unless n.positive?

          options[:jobs] = n
        end
        o.on("--map FILE", "Read this spec map (default: tmp/spec_map.json in the main checkout)") { |file| options[:map] = file }
        o.on("--no-map", "Read no spec map: name matches only") { options[:no_map] = true }
        o.on("--audit FILE", "For spec files FILE names as failing: picked, beyond the cap, or missed (and why)") do |file|
          options[:audit] = file
        end
      end
      rest = parser.parse(@argv)
      return usage(parser) if rest.size > 1

      options.merge(range: rest.first)
    rescue OptionParser::ParseError => e
      @err.puts "affected-specs: #{e.message}"
      usage(parser)
    end

    def usage(parser)
      @err.puts parser.help
      nil
    end

    # [changed paths, tree] for the range; nil after an error message.
    def changes(root, range)
      if range&.include?("..")
        from, to = range.split(/\.{2,3}/, 2)
        to = "HEAD" if to.to_s.empty?
        from = git("merge-base", from, to, chdir: root)&.chomp || from if range.include?("...")
        diff = git("diff", "--name-only", "--no-renames", from, to, chdir: root)
        return fail_with("bad range #{range}") unless diff

        @tip = to
        return [diff.lines(chomp: true), GitTree.new(root, to, base: from)]
      end

      base = range || main_base(root)
      diff = git("diff", "--name-only", "--no-renames", base, chdir: root)
      return fail_with("bad revision #{base}") unless diff

      untracked = git("ls-files", "--others", "--exclude-standard", chdir: root).to_s
      [(diff.lines(chomp: true) + untracked.lines(chomp: true)).uniq, GitTree.new(root, base: base)]
    end

    # The merge-base with main, else origin/main (a single-branch clone, CI);
    # else HEAD, said on stderr: only uncommitted changes count then.
    def main_base(root)
      %w[main origin/main].each do |ref|
        base = git("merge-base", ref, "HEAD", chdir: root)&.chomp
        return base if base
      end
      @err.puts "affected-specs: no main or origin/main; only uncommitted changes"
      "HEAD"
    end

    # The map --map names, the clone's map, or nil (--no-map, or none);
    # false after an error message.
    def spec_map(options)
      return nil if options[:no_map]
      return SpecMap.load(@root) unless options[:map]

      SpecMap.read(options[:map]) || fail_with("cannot read the spec map #{options[:map]}") || false
    end

    def report(result, options, map_picks)
      ruby, more, missing, executing = listed(result, options, map_picks)
      @err.puts "affected-specs: not in this checkout, skipped: #{missing.map(&:path).join(" ")}" unless missing.empty?
      node = options[:cap] ? result.node.first(options[:cap]) : result.node
      if ruby.empty?
        @err.puts "affected-specs: no Ruby specs picked; a bare `bundle exec rspec` runs the whole suite"
      end
      ruby.each { |pick| @out.puts(options[:why] ? "#{pick.path}  # #{pick.reason}" : pick.path) }
      @err.puts "affected-specs: #{more} more (--all lists them)" if more.positive?
      unless node.empty?
        if options[:why]
          node.each { |pick| @err.puts "npm: #{pick.path}  # #{pick.reason}" }
        else
          @err.puts "npm test targets: node --import ./spec/web/public/storage_shim.js --test #{node.map(&:path).join(" ")}"
        end
      end
      result.hints.each { |hint| @err.puts "affected-specs: #{hint}" }
      if options[:why]
        result.unmatched.each { |path| @err.puts "affected-specs: no spec found for #{path}" }
        result.notes.each { |note| @err.puts "affected-specs: #{note}" }
        map_picks&.notes&.each { |note| @err.puts "affected-specs: #{note}" }
      end
      if map_picks
        @err.puts summary(map_picks, ruby, executing)
      elsif (options[:why] || options[:run]) && !options[:no_map]
        @err.puts "affected-specs: #{NO_MAP}"
      end
      return 0 unless options[:run] && !ruby.empty?

      @out.flush
      leftovers = ThreadLeftovers.new(@root)
      leftovers.clear
      status = run_specs(ruby.map(&:path), map_picks, options[:jobs] || SpecProcesses.picked)
      leftovers.hint&.then { |hint| @err.puts "affected-specs: #{hint}" }
      status
    end

    # [the Ruby picks to show, how many more, the picks this checkout
    # lacks, how many shown the map picked]. Without a map: Picker's list,
    # capped, then the always rules' picks beyond the cap. With one:
    # MapPicks#list.
    def listed(result, options, map_picks)
      # A range ending at another commit can pick specs this checkout lacks.
      missing, present = result.ruby.partition { |pick| !File.file?(File.join(@root, pick.path)) }
      unless map_picks
        first = present.first(options[:cap] || present.size)
        ruby = first + present.drop(first.size).select { |pick| pick.required && pick.reason != "changed" }
        return [ruby, present.size - ruby.size, missing, 0]
      end

      listing = map_picks.list(present, options[:cap])
      gone, ruby = listing.ruby.partition { |pick| !File.file?(File.join(@root, pick.path)) }
      executing = listing.executing - gone.count(&:required)
      [ruby, listing.more, missing + gone, executing]
    end

    # Up to PARALLEL_SECONDS recorded seconds (a spec without a row counts
    # one), or without a map: rspec. Above: parallel_rspec, with a --format
    # on its command line: that replaces .rspec_parallel's formatters, its
    # two loggers included, so tmp/parallel_runtime_rspec.log and
    # tmp/parallel_failures.log stay as the last full run left them
    # (parallel_tests 5.9.0; a plain `parallel_rspec FILES` rewrites the
    # runtime log with only these files). The map's seconds balance the groups.
    def run_specs(files, map_picks, jobs)
      if map_picks && files.sum { |file| map_picks.seconds(file) } > MapPicks::PARALLEL_SECONDS
        return SpecProcesses.balanced(map_picks.map) do |balance|
          system("bundle", "exec", "parallel_rspec", "-n", jobs.to_s, *balance, "-o", "--format progress", *files, chdir: @root) ? 0 : 1
        end
      end

      system("bundle", "exec", "rspec", *files, chdir: @root) ? 0 : 1
    end

    # The line that says what the answer rests on: the map's commit and
    # where it stands, the verdicts, the picks and their recorded seconds.
    def summary(map_picks, ruby, executing)
      map = map_picks.map
      verdicts = map_picks.verdicts.group_by(&:kind)
      whole = verdicts.fetch(:whole_file, [])
      seconds = ruby.sum { |pick| map_picks.seconds(pick.path) }
      line = "affected-specs: map #{map.sha.to_s[0, 9]} (#{stamp(map)}): "
      line << "#{count(verdicts.fetch(:answered, []).size, "file")} answered, #{count(whole.size, "whole file")}"
      line << " (#{whole.map { |v| "#{v.path}: #{v.why}" }.join("; ")})" if whole.any?
      line << ", #{verdicts.fetch(:unknown, []).size} unknown"
      line << ", #{verdicts[:nothing].size} without a code change" if verdicts[:nothing]
      line << "; #{count(executing, "spec file")} execute the change, #{ruby.size - executing} more by name; "
      line << "about #{seconds.round} s recorded"
      volatile = map_picks.verdicts.flat_map(&:volatile).uniq
      line << "; #{volatile.size} volatile (#{volatile.join(", ")}: its users can be missed, the full run is the check)" if volatile.any?
      line << "; more than half of the suite: script/spec-map record costs about the same" if seconds > map_picks.suite_seconds / 2
      line
    end

    # The map's day and where its commit stands against this tree's; red, dirty.
    def stamp(map)
      counts = git("rev-list", "--left-right", "--count", "#{@tip || "HEAD"}...#{map.sha}", chdir: @root)
      behind, ahead = counts&.split&.map(&:to_i)
      where = if behind.nil? then "at a commit this clone lacks"
              elsif ahead.zero? then "#{behind} behind this base"
              else "#{behind} behind, #{ahead} ahead of this base"
              end
      [map.recorded_at.to_s[0, 10], where, ("recorded red: #{map.failures} failures" if map.failures.positive? || map.data.fetch("exit", 0) != 0),
       ("recorded on a dirty tree" if map.dirty?)].compact.join(", ")
    end

    def count(number, noun) = "#{number} #{noun}#{"s" unless number == 1}"

    # --audit FILE: each spec file FILE names, as picked (with its reason),
    # beyond the cap, or missed with what the map knows of it. A report: 0.
    def audit(result, options, map_picks)
      text = File.read(options[:audit])
      failing = text.scan(SPEC_PATH).flatten.uniq
      ruby, _, _, executing = listed(result, options, map_picks)
      all, = listed(result, options.merge(cap: nil), map_picks)
      shown = ruby.to_h { |pick| [pick.path, pick] }
      every = all.to_h { |pick| [pick.path, pick] }
      @out.puts "affected-specs: #{failing.size} failing spec files named in #{options[:audit]}"
      failing.each do |spec|
        if shown[spec] then @out.puts "picked: #{spec}  # #{shown[spec].reason}"
        elsif every[spec] then @out.puts "beyond the cap: #{spec}  # #{every[spec].reason}"
        else @out.puts "missed: #{spec}  # #{missed(spec, map_picks)}"
        end
      end
      @err.puts summary(map_picks, ruby, executing) if map_picks
      0
    rescue SystemCallError => e
      fail_with("cannot read #{options[:audit]}: #{e.message}")
      2
    end

    def missed(spec, map_picks)
      return "no spec map" unless map_picks
      return "no row in the map (newer than it, or it ran no example)" unless map_picks.map.row?(spec)

      ran = map_picks.verdicts.select { |v| map_picks.map.specs_for_file(v.path).include?(spec) }
      return "a row; it executes none of the changed files" if ran.empty?

      "a row; it executes #{ran.map { |v| "#{v.path} (#{v.kind})" }.join(", ")}"
    end

    def git(*, chdir: @dir)
      out, status = Open3.capture2("git", *, chdir: chdir, err: File::NULL)
      status.success? ? out : nil
    end

    def fail_with(message)
      @err.puts "affected-specs: #{message}"
      nil
    end
  end
end
