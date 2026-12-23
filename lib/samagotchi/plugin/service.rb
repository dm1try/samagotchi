# frozen_string_literal: true

require "monitor"
require_relative "../log"

module Samagotchi
  module Plugin
    # A plugin's long-lived thing (a server process, a connection), from
    # chi.service (docs/plugins.md, Services). Its block starts it: on
    # first #value, or at register time with eager: true. What the block
    # returns is #value. Stop callbacks (#on_stop, given inside the block)
    # run when the Engine shuts down (Engine#shutdown), newest first.
    class Service
      # The service was stopped (the Engine shut down): it doesn't start
      # again.
      class Stopped < StandardError; end

      # The thread-local Context#with_event keeps its handler events in;
      # the start block runs with it cleared.
      CURRENT_EVENTS = :samagotchi_plugin_current_events
      # The thread-local Context#as_command keeps its commands in (cleared
      # the same way: a service started from a command is no command).
      CURRENT_COMMANDS = :samagotchi_plugin_commands
      # Thread.current key: true while a start block runs (the turn's own
      # thread too: a ctx.http call there isn't the turn's).
      STARTING = :samagotchi_plugin_service_starting

      # What #process= was given, and since when.
      Child = Data.define(:process, :started_at)
      private_constant :Child

      # Whether a service's start block runs on this thread.
      def self.starting? = !!Thread.current[STARTING]

      # @return [String] "<bundle>:<name>"
      attr_reader :name, :bundle

      def initialize(name, bundle: nil, &start)
        @name = name
        @bundle = bundle || name.to_s.split(":", 2).first
        @start = start
        @mutex = Monitor.new
        @state = :idle
        @value = nil
        @on_stop = []
        @child = nil
      end

      # Start it if it hasn't started, and return what its block returned.
      # A block that raises leaves it idle (its on_stop callbacks so far
      # run), so the next use tries again.
      # @raise [Stopped] after #stop
      def value
        @mutex.synchronize do
          raise Stopped, "service #{@name} is stopped" if @state == :stopped
          return @value if @state == :running

          begin
            @value = start_outside_handler
            @state = :running
            Log.info(:plugins, "service_started", service: @name)
            @value
          rescue Exception # rubocop:disable Lint/RescueException -- clean up, then re-raise as is
            run_on_stop
            raise
          end
        end
      end
      alias start value

      # A callback for #stop, given in the start block (close the pipes,
      # kill the process).
      def on_stop(&block)
        raise ArgumentError, "on_stop needs a block" unless block

        @mutex.synchronize { @on_stop << block }
        nil
      end

      # The process this service runs, for Running now (docs/plugins.md): the
      # waiter thread of Open3.popen3 or Process.detach, or an object that
      # says itself whether it runs (#alive?) and its #pid, nil when unknown.
      # Given again after a restart: its time starts again.
      #
      # Neither this nor #running_process takes the service's lock: #value
      # holds it for a whole start, and a list never waits for that. Hence
      # one frozen value, replaced whole.
      def process=(process)
        unless process.respond_to?(:pid) && process.respond_to?(:alive?)
          raise ArgumentError, "service #{@name}: process= takes the waiter thread of Open3.popen3 or Process.detach, " \
                               "or an object with pid and alive?"
        end

        @child = Child.new(process: process, started_at: monotonic_now)
      end

      # @return [Hash, nil] {pid:, elapsed_ms:} while its process runs. Not
      #   #state's: that one stays :running after the process died.
      def running_process
        child = @child
        return unless child&.process&.alive?

        { pid: child.process.pid, elapsed_ms: ((monotonic_now - child.started_at) * 1000).round }
      end

      # @return [Boolean]
      def running? = @state == :running

      # @return [Symbol] :idle, :running or :stopped
      attr_reader :state

      # Run the stop callbacks (newest first) once; a raise is logged, the
      # rest still run. It never starts again after this. +reason+ is why
      # the service was stopped (:reload, a worker exit's nil), passed to
      # any callback that takes one; a callback with none keeps working.
      # @param reason [Symbol, String, nil] why the service was stopped
      def stop(reason = nil)
        @mutex.synchronize do
          return if @state == :stopped

          was = @state
          @state = :stopped
          @value = nil
          run_on_stop(reason)
          Log.info(:plugins, "service_stopped", service: @name) if was == :running
        end
        nil
      end

      private

      def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # The start block is the service's, not the handler's whose first
      # #value started it: no event helper or ctx.http turn cancel inside.
      def start_outside_handler
        events = Thread.current[CURRENT_EVENTS]
        commands = Thread.current[CURRENT_COMMANDS]
        starting = Thread.current[STARTING]
        Thread.current[CURRENT_EVENTS] = nil
        Thread.current[CURRENT_COMMANDS] = nil
        Thread.current[STARTING] = true
        @start.call(self)
      ensure
        Thread.current[CURRENT_EVENTS] = events
        Thread.current[CURRENT_COMMANDS] = commands
        Thread.current[STARTING] = starting
      end

      def run_on_stop(reason = nil)
        callbacks = @on_stop.reverse
        @on_stop = []
        callbacks.each do |callback|
          callback.arity == 1 ? callback.call(reason) : callback.call
        rescue StandardError => e
          Log.warn(:plugins, "service_stop_failed", service: @name, error: e.class.name, msg: e.message)
        end
      end
    end

    # An Engine's services, in the order they were registered. #stop_all
    # stops them newest first.
    class Services
      def initialize
        @list = []
        @swap_positions = {}
        @mutex = Mutex.new
      end

      def add(service)
        @mutex.synchronize { @list << service }
        service
      end

      # @return [Array<Service>]
      def to_a = @mutex.synchronize { @list.dup }

      def swap_bundle(bundle, services)
        @mutex.synchronize do
          old = @list.select { |service| service.bundle == bundle }
          @swap_positions[bundle] = old.map { |service| @list.index(service) }
          first = @list.index { |service| service.bundle == bundle }
          @list = if first
                    kept = @list.reject { |service| service.bundle == bundle }
                    kept.insert([first, kept.length].min, *services)
                  else
                    @list + services
                  end
          old
        end
      end

      def restore_bundle(bundle, services)
        @mutex.synchronize do
          @list = @list.reject { |service| service.bundle == bundle }
          positions = @swap_positions.delete(bundle) || []
          services.each_with_index do |service, index|
            @list.insert([positions[index] || @list.length, @list.length].min, service)
          end
        end
        nil
      end

      def stop_all(reason = nil)
        to_a.reverse_each { |service| service.stop(reason) }
        nil
      end
    end
  end
end
