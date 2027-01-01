# frozen_string_literal: true

require "reline"

module Samagotchi
  class TerminalUI
    # Reads input lines on its own thread, so output keeps rendering while
    # the user types, and hands each line (nil = Ctrl-D) or Ctrl-C to a sink
    # (anything with #<<, such as a Thread::Queue); the attached loop reads
    # this way. #reprompt makes it drop the open read and start
    # again with the current prompt (a question opened or closed); #prefill
    # starts it again with text already typed in (a failed prompt). A read
    # that raises is told to the sink and started again; one that raises
    # again at once ends the reader (#failed).
    class LineReader
      # Raised into the reader thread; only lands inside a read.
      class Reprompt < StandardError; end
      # Ends the reader from inside its read, so Reline restores the terminal.
      class Stop < StandardError; end

      # Two failed reads this close (seconds) end the reader: a read that
      # can't even draw its prompt would fail forever.
      FAILED_AGAIN_WINDOW = 2.0
      # What a read raises once its terminal is gone (the window was closed).
      TERMINAL_GONE = [Errno::EIO, Errno::ENXIO, Errno::ENOTTY, Errno::EBADF].freeze

      # @param sink [#<<] gets [:line, String|nil], [:interrupt, Hash|nil],
      #   [:read_failed, error] (the read starts again) and
      #   [:reader_dead, error] (it doesn't: the reader ended)
      # @param prompt [#call] -> the prompt for the next read
      # @param read [#call] (prompt, prefill) -> line (nil = Ctrl-D)
      # @param prefill [String, nil] typed into the first read
      # @param clock [#call] monotonic seconds
      def initialize(sink, prompt:, read:, prefill: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @sink = sink
        @prompt = prompt
        @read = read
        @current = nil
        @prefill = prefill
        @clock = clock
        @failed_at = nil
      end

      # @return [String, nil] the prompt of the read in progress
      attr_reader :current

      def start
        # Created masked (threads inherit the mask), so a Reprompt raised
        # before #run is entered waits for the first read too.
        # thread-ok: the Thread#raise target under handle_interrupt: the TUI's own masked lifecycle
        Thread.handle_interrupt(Reprompt => :never, Stop => :never) { @thread = Thread.new { run } }
        @thread.report_on_exception = false
        self
      end

      def alive? = @thread&.alive? || false

      # Drop the open read and start it again with the current prompt.
      # @param keep_text [Boolean] with what is typed there now
      # @param prefill [String, nil] with this text instead
      def reprompt(keep_text: false, prefill: nil)
        text = keep_text ? typed_text : prefill
        @prefill = text unless text.to_s.empty?
        @thread&.raise(Reprompt)
      end

      # Type +text+ into the next read (from the sink, between two reads).
      def prefill_next(text)
        @prefill = text
      end

      # @return [String, nil] what the open read holds
      def typed_text
        return nil unless $stdin.tty?

        Reline.line_buffer.to_s
      rescue StandardError
        nil
      end

      # Start the read again with +text+ in it, unless something is typed
      # there already (that would be lost).
      # @return [Boolean] whether the text went in
      def prefill(text)
        return false unless line_empty?

        @prefill = text
        reprompt
        true
      end

      # #prefill for a line refused right after its Enter: until the next
      # read opens, Reline still shows that very line, which isn't typed text.
      # @return [Boolean] whether the text went in
      def put_back(text)
        return prefill(text) unless typed_text.to_s.strip == text.strip

        @prefill = text
        reprompt
        true
      end

      def stop
        return unless @thread&.alive?

        @thread.raise(Stop)
        @thread.join(0.5) || (@thread.kill && @thread.join(0.5))
      end

      private

      def run
        # A Reprompt may only interrupt the read itself; one that comes
        # while a line is being handed over waits for the next read (and
        # just restarts it). The mask is also inherited from #start.
        Thread.handle_interrupt(Reprompt => :never, Stop => :never) do
          loop do
            drop_pending_reprompt
            @current = @prompt.call
            prefill = @prefill
            @prefill = nil
            begin
              line = Thread.handle_interrupt(Reprompt => :immediate, Stop => :immediate) { @read.call(@current, prefill) }
            rescue Reprompt, Stop
              raise
            rescue StandardError => e
              failed(e) ? next : break
            end
            @sink << [:line, line]
            break if line.nil?
          rescue Reprompt
            next
          rescue Interrupt
            # What the line held at the press (AttachedLoop#note_interrupted_line).
            @sink << [:interrupt, Thread.current[:interrupted_line]]
            Thread.current[:interrupted_line] = nil
          end
        end
      rescue Stop
        nil
      end

      # One that came between two reads: the read about to start is the new
      # one already, and restarting it would lose the prefill it took.
      def drop_pending_reprompt
        Thread.handle_interrupt(Reprompt => :immediate) { Thread.pass }
      rescue Reprompt
        nil
      end

      # Tell the sink that a read raised +error+. What was typed isn't put
      # back: Reline may still hold the line before it, and a text that
      # broke the read would break the next one.
      # @return [Boolean] whether to read again
      def failed(error)
        return false if terminal_gone?(error)

        now = @clock.call
        again = @failed_at && now - @failed_at <= FAILED_AGAIN_WINDOW
        @failed_at = now
        @sink << [again ? :reader_dead : :read_failed, error]
        !again
      end

      # Nobody is left to read a message, nor to type.
      def terminal_gone?(error)
        TERMINAL_GONE.any? { |gone| error.is_a?(gone) } || (error.is_a?(IOError) && $stdin.closed?)
      end

      def line_empty? = typed_text.to_s.strip.empty?
    end
  end
end
