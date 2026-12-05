# frozen_string_literal: true

# The spec map's recorder, in every Ruby process of a recording run
# (`script/spec-map record` puts `-r<this file>` in RUBYOPT): the lib, bin and
# script methods this process called, written to its own part file in
# SPEC_MAP_DIR under the spec file that started it (SPEC_MAP_SPEC). Written at
# exit, before exit! (which skips at_exit), every 0.5 s (a worker ends by a
# signal), and in each fork under a new part file. An rspec runner drops this
# role (script/spec_map/rspec.rb): its listener records per spec file instead.
#
# Requires only coverage and json; silent (nothing on stdout or stderr, every
# error rescued); a no-op unless SPEC_MAP_DIR and SPEC_MAP_ROOT are set.
if ENV["SPEC_MAP_DIR"] && ENV["SPEC_MAP_ROOT"] && !defined?(SpecMapChild)
  require "coverage"
  require "json"

  unless Coverage.running?
    Coverage.setup(methods: true)
    Coverage.resume
  end

  module SpecMapChild
    DIR = ENV.fetch("SPEC_MAP_DIR")
    ROOT = "#{ENV.fetch("SPEC_MAP_ROOT").chomp("/")}/".freeze
    # The folders whose methods are keys; the bundles' own specs are not
    # code, and the recorder's own (child.rb, rspec.rb) run in every spec file.
    KEEP = %w[lib/ bin/ script/].freeze
    SKIP = %r{\A(?:lib/samagotchi/bundles/[^/]+/spec/|script/spec_map/(?:child|rspec)\.rb\z)}
    TICK = 0.5

    @mutex = Mutex.new
    @runner_pid = nil
    @written = 0

    class << self
      # A path under the root's lib/, bin/ or script/ as the map's relative
      # path, else nil.
      def rel(path)
        return unless path.start_with?(ROOT)

        rel = path[ROOT.size..]
        return if !rel.start_with?(*KEEP) || rel.match?(SKIP)

        rel
      end

      # "path#name" for every method of the repo that ran, from a Coverage
      # result ({ path => { methods: { [class, name, lines…] => calls } } }).
      def keys(result)
        keys = []
        result.each do |path, data|
          rel = rel(path) or next
          data[:methods]&.each { |key, calls| keys << "#{rel}##{key[1]}" if calls.positive? }
        end
        keys.uniq
      end

      def runner? = @runner_pid == Process.pid

      # This process is an rspec runner: no thread, no exit write, no part of
      # its own (one a tick may have written is removed); a fork of it is a
      # child again (#after_fork).
      def become_runner!
        @mutex.synchronize do
          @runner_pid = Process.pid
          @flusher&.kill
          @flusher = nil
          File.delete(@part) if @part && File.exist?(@part)
        end
      rescue Exception # rubocop:disable Lint/RescueException,Lint/SuppressedException -- the recorder never changes what the process does
      end

      # Writes what this process ran so far to its part file (atomic). Nothing
      # when it is a runner or ran no method of the repo, or nothing new.
      def write
        return if runner?

        @mutex.synchronize do
          keys = keys(Coverage.peek_result)
          return if keys.empty? || keys.size == @written

          @part ||= File.join(DIR, "child-#{Process.pid}-#{Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)}.json")
          tmp = "#{@part}.#{Thread.current.object_id}.tmp"
          File.write(tmp, JSON.generate({ "spec" => ENV.fetch("SPEC_MAP_SPEC", nil), "m" => keys }))
          File.rename(tmp, @part)
          @written = keys.size
        end
      rescue Exception # rubocop:disable Lint/RescueException,Lint/SuppressedException -- the recorder never changes what the process does
      end

      def start_flusher
        @flusher = Thread.new do
          Thread.current.report_on_exception = false
          Thread.current.name = "spec-map"
          loop do
            sleep TICK
            write
          end
        end
      rescue Exception # rubocop:disable Lint/RescueException,Lint/SuppressedException -- the recorder never changes what the process does
      end

      # In a fork: a new part file, a new lock, its own thread.
      def after_fork
        @mutex = Mutex.new
        @part = nil
        @written = 0
        start_flusher
      end
    end

    # Process.exit! and Kernel#exit! skip at_exit: write first.
    module ExitBang
      def exit!(*)
        SpecMapChild.write
        super
      end
    end

    # Every fork goes through Process._fork.
    module ForkHook
      def _fork
        pid = super
        SpecMapChild.after_fork if pid.zero?
        pid
      end
    end
  end

  Process.singleton_class.prepend(SpecMapChild::ExitBang)
  Kernel.prepend(SpecMapChild::ExitBang)
  Process.singleton_class.prepend(SpecMapChild::ForkHook)
  at_exit { SpecMapChild.write }
  SpecMapChild.start_flusher
end
