# frozen_string_literal: true

module Samagotchi
  module Guardrails
    # What failed to load at Engine start: config hooks, a required
    # plugin, rule files, an older chi's class-file bundle hooks (which no
    # longer load). A required one makes the gate deny every tool call (a
    # guardrail that silently vanished is the failure this guards against);
    # the rest are only announced.
    class LoadFailures
      # +location+: "path:line" of the first frame of the error inside the
      # bundle that failed (nil when none is), for `chi bundle check`.
      # +line+: the user's line in its own words, instead of "<what> failed
      # to load (<reason>)".
      Failure = Struct.new(:what, :reason, :required, :group, :location, :line, keyword_init: true)

      # "path:line" where +error+ was raised inside +dir+ (its first
      # backtrace frame there; a SyntaxError's own file:line), or nil.
      def self.location(error, dir)
        prefix = "#{File.expand_path(dir)}/"
        frame = Array(error.backtrace).find { |line| line.start_with?(prefix) }
        frame ||= error.message.lines.first if error.is_a?(SyntaxError)
        frame&.start_with?(prefix) ? frame[/\A[^:]+:\d+/] : nil
      end

      def initialize
        @list = []
        @mutex = Mutex.new
      end

      # @param what [String] e.g. "hook guard.rb (config)"
      # @param group [Symbol, nil] what loads it again (#drop): :rules
      # @param location [String, nil] Failure#location
      # @param line [String, nil] Failure#line
      def add(what, reason, required:, group: nil, location: nil, line: nil)
        @mutex.synchronize do
          @list << Failure.new(what: what, reason: reason, required: required, group: group, location: location, line: line)
        end
      end

      # Forget a group's failures before it loads again.
      def drop(group)
        @mutex.synchronize { @list.reject! { |failure| failure.group == group } }
      end

      # Forget the failures of +what+ (a plugin that loads now: "plugin
      # plugin.rb (bundle x)", as #add was given it).
      def forget(what)
        @mutex.synchronize { @list.reject! { |failure| failure.what == what } }
        nil
      end

      def list = @mutex.synchronize { @list.dup }
      def any? = !list.empty?
      def required = list.select(&:required)

      # A core check: deny every call while a required guardrail is missing.
      def check(verdict)
        first = required.first
        return verdict unless first

        verdict.deny!("required guardrail #{first.what} failed to load: #{first.reason}",
                      rule: "guardrail-load", source: "core", decided_by: "core")
      end

      # One line for the UIs, or nil.
      def message
        items = list
        return nil if items.empty?

        text = items.map { |f| f.line || "#{f.what} failed to load (#{f.reason})" }.join("; ")
        text += ". Every tool call is denied until it is fixed" if items.any?(&:required)
        text
      end
    end
  end
end
