# frozen_string_literal: true

# The spec map's runner side, required by spec/spec_helper.rb's first line
# when SPEC_MAP_DIR is set. It loads child.rb (a no-op when RUBYOPT already
# did) and keeps its -r in RUBYOPT for the processes this one starts.
#
# The process becomes a runner only when rspec is running it
# (RSpec::Core::Runner is defined) and no spec file started it (no
# SPEC_MAP_SPEC): a plain `ruby` requiring spec_helper (git_env_spec), or an
# rspec a spec starts on a temp spec file, stays a child. A runner drops the
# child role and records one row per top-level example group in its own part
# file (runner-<pid>.jsonl, JSON lines):
#
#   {"runner":pid}                           first, when the listener starts
#   {"spec":"spec/x_spec.rb","t":1.2,"m":[…]} per top-level group
#   {"load":[…]}                             what ran outside every group
#   {"end":true,"examples":N,"failures":N}   last; a part without it is a lost runner
require_relative "child"

if defined?(SpecMapChild)
  child = "-r#{File.expand_path("child.rb", __dir__)}"
  ENV["RUBYOPT"] = [ENV["RUBYOPT"], child].compact.join(" ").strip unless ENV["RUBYOPT"].to_s.split.include?(child)

  if defined?(RSpec::Core::Runner) && !ENV["SPEC_MAP_SPEC"]
    SpecMapChild.become_runner!

    module SpecMapChild
      # A runner's rspec listener: one Coverage delta per top-level group.
      class Listener
        NOTIFICATIONS = %i[example_group_started example_group_finished dump_summary].freeze

        def initialize
          @pid = Process.pid
          @out = File.open(File.join(DIR, "runner-#{@pid}.jsonl"), "a")
          @out.sync = true
          line("runner" => @pid)
        end

        def example_group_started(note)
          return unless top?(note.group)

          load_bucket
          @spec = spec_of(note.group)
          @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          ENV["SPEC_MAP_SPEC"] = @spec
        end

        def example_group_finished(note)
          return unless top?(note.group) && @spec

          seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started
          line("spec" => @spec, "t" => seconds.round(3), "m" => take)
          @spec = nil
          ENV.delete("SPEC_MAP_SPEC")
        end

        # After the last group: the end marker, with the run's counts (an
        # error outside the examples, a file that failed to load, counts as a
        # failure).
        def dump_summary(note)
          load_bucket
          failures = note.failure_count + note.errors_outside_of_examples_count
          line("end" => true, "examples" => note.example_count, "failures" => failures)
        end

        private

        def top?(group) = group.metadata[:parent_example_group].nil?

        def spec_of(group)
          path = File.expand_path(group.metadata[:file_path].to_s)
          path.start_with?(ROOT) ? path[ROOT.size..] : path
        end

        # Methods that ran between groups (loading the spec files, the suite
        # hooks) belong to no spec file.
        def load_bucket
          keys = take
          line("load" => keys) unless keys.empty?
        end

        def take = SpecMapChild.keys(Coverage.result(stop: false, clear: true))

        # A fork of the runner that comes back through rspec writes nothing here.
        def line(record)
          @out.puts(JSON.generate(record)) if Process.pid == @pid
        end
      end
    end

    RSpec.configure do |config|
      config.reporter.register_listener(SpecMapChild::Listener.new, *SpecMapChild::Listener::NOTIFICATIONS)
    end
  end
end
