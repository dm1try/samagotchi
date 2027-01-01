# frozen_string_literal: true

require "monitor"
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
    #
    # A text for a read is kept until a read has shown it, so a Reprompt that
    # drops the read first loses nothing. There are two: @typed, what the user
    # had typed in a dropped read, and @prefill, one handed over by #prefill.
    # The typed one goes first; the other waits for the read after it.
    class LineReader
      # Raised into the reader thread; only lands inside a read, or right
      # before one starts (#take).
      class Reprompt < StandardError
        # @return [Boolean] whether what is typed in the dropped read goes along
        attr_reader :keep
        # @return [String, nil] the next read's text in its place
        attr_reader :text

        def initialize(keep: true, text: nil)
          @keep = keep
          @text = text
          super()
        end
      end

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
      # @param read [#call] (prompt, prefill) -> line (nil = Ctrl-D). Its block
      #   is called with shown: once the line is this read's: true with the
      #   prefill in it, false when this read shows none (a question's). A
      #   read that never calls it counts as having shown it when it returns.
      # @param prefill [String, nil] typed into the first read
      # @param clock [#call] monotonic seconds
      def initialize(sink, prompt:, read:, prefill: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @sink = sink
        @prompt = prompt
        @read = read
        @current = nil
        @prefill = prefill
        @typed = nil
        # The open read's text, whether that was @prefill's, and whether the
        # line is its own by now (until then Reline holds the one before).
        @given = nil
        @given_handed = false
        @open = false
        # Also held while a Reprompt is raised: one never lands in a read that
        # took the text set with it.
        @lock = Monitor.new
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
      # @param keep_text [Boolean] with what is typed there by then
      # @param prefill [String, nil] with this text instead
      def reprompt(keep_text: false, prefill: nil)
        @lock.synchronize { @thread&.raise(Reprompt.new(keep: keep_text, text: prefill.to_s.empty? ? nil : prefill)) }
      end

      # @return [String, nil] what the open read holds, or will once it has
      #   opened: never the line submitted before it, which Reline shows until then
      def typed_text
        @lock.synchronize { @open ? line_text : @typed || @prefill }
      end

      # #typed_text for the caller to keep: a text no read has shown yet
      # isn't shown any more. Follow with a #reprompt that drops the read's.
      def take_text
        @lock.synchronize do
          typed_text.tap do
            next if @open

            @typed ? @typed = nil : @prefill = nil
          end
        end
      end

      # Start the read again with +text+ in it, unless something is typed
      # there already (that would be lost). What is typed after this looked
      # stays, and +text+ comes in the read after it.
      # @return [Boolean] whether the text went in
      def prefill(text)
        @lock.synchronize do
          return false unless (@open ? line_text : @typed).to_s.strip.empty?

          @prefill = text
          reprompt(keep_text: true)
        end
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
            text = take
            @current = @prompt.call
            begin
              line = Thread.handle_interrupt(Reprompt => :immediate, Stop => :immediate) do
                @read.call(@current, text) { |shown:| opened(shown: shown) }
              end
            rescue Reprompt, Stop
              raise
            rescue StandardError => e
              # A text that never got into the line may be what broke it.
              returned
              failed(e) ? next : break
            end
            returned
            @sink << [:line, line]
            break if line.nil?
          rescue Reprompt => e
            dropped(e)
          rescue Interrupt
            returned
            # What the line held at the press (AttachedLoop#note_interrupted_line).
            @sink << [:interrupt, Thread.current[:interrupted_line]]
            Thread.current[:interrupted_line] = nil
          end
        end
      rescue Stop
        nil
      end

      # The next read's text. A Reprompt that came between two reads is done
      # with here: the read about to start is the new one already.
      def take
        @lock.synchronize do
          begin
            Thread.handle_interrupt(Reprompt => :immediate) { Thread.pass }
          rescue Reprompt => e
            dropped(e)
            retry
          end
          @given_handed = @typed.nil?
          @given = @typed || @prefill
        end
      end

      # The read's block: the line is this read's, with its text or without.
      def opened(shown:)
        Thread.handle_interrupt(Reprompt => :never, Stop => :never) do
          @lock.synchronize do
            @open = true
            self.shown if shown
          end
        end
      end

      # The open read's text is done with (a newer one handed over since isn't).
      def shown
        @lock.synchronize do
          @typed = nil if @typed.equal?(@given)
          @prefill = nil if @prefill.equal?(@given)
        end
      end

      # The read ended by itself (a line, an Interrupt, an error): what Reline
      # holds now is no read's.
      def returned
        @lock.synchronize do
          shown unless @open
          @open = false
        end
      end

      # A Reprompt dropped the read, or landed between two (then none is open).
      # What the line held goes along: not a handed-over text still as it came
      # when a newer one waits.
      def dropped(reprompt)
        @lock.synchronize do
          held = @open ? line_text.to_s : ""
          @open = false
          next @typed = reprompt.text unless reprompt.keep
          next if held.strip.empty? || (@given_handed && @prefill && held.strip == @given.to_s.strip)

          @typed ||= held
        end
      end

      # @return [String, nil] what Reline's line holds (nil: no terminal)
      def line_text
        return nil unless $stdin.tty?

        Reline.line_buffer.to_s
      rescue StandardError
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
    end
  end
end
