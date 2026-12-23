# frozen_string_literal: true

require "json"

require_relative "client_event"
require_relative "event_id"
require_relative "../llm/utf8_scrub"
require_relative "bounded_queue"

module Samagotchi
  class Bridge
    # Per-connection SSE writer.
    #
    # This object doubles as the per-connection live observer wired into the
    # event log via `SessionObserver#subscribe`: its `#call` is invoked synchronously from
    # `Engine#emit_event` inside the turn thread, so it must be strictly
    # non-blocking — it only enqueues onto a bounded queue and returns. A
    # dedicated writer thread (the connection's own thread) drains the queue
    # and serialises SSE frames onto the socket, so a slow / hung client can
    # never stall the running turn or other subscribers.
    #
    # #serve! performs the replay wiring in the correctness-ordered sequence
    # mandated by the bridge design invariants:
    #   1. subscribe the live queue FIRST
    #   2. capture `event_count` (snapshot)
    #   3. replay buffered `seq ∈ (from_seq, snapshot]`
    #   4. drain the live queue for `seq > snapshot`
    # which guarantees no gap and no overlap; a per-connection `event_seq`
    # high-water mark de-duplicates the subscribe→capture window.
    #
    # A client joining with `?snapshot=1` (and no cursor) instead gets one
    # `snapshot` frame: the session's messages, the turn in progress and the
    # event_seq they cover, taken with the event log held, together with the
    # subscribe. Live events follow from the next seq. A `reset` frame (the
    # cursor can't be replayed) carries the same snapshot, numbered with its
    # own seq.
    #
    # Frame ids are `<seq>-<epoch>`: event_seq starts over in each worker, so
    # the epoch (one per Bridge, so per worker) tells whose seq a cursor is.
    # A cursor from another epoch gets a `reset` frame. A plain numeric
    # cursor (a client that keeps event_seq itself) replays as before.
    class SSEWriter
      DEFAULT_MAX_QUEUE = 1024
      DEFAULT_HEARTBEAT_INTERVAL = 15.0
      # Queued by the hang-up watcher (#watch_hangup) to wake #drain!.
      HANGUP = Object.new.freeze
      # How long #serve! waits for its hang-up watcher to die (#stop_watcher).
      WATCHER_JOIN_TIMEOUT = 1.0

      # @param event_log [Samagotchi::SessionObserver] the Engine's event log (live fan-out)
      # @param ring [Samagotchi::Bridge::RingBuffer] shared capture buffer
      # @param session_id [String]
      # @param last_event_id [String, nil] reconnect cursor (or ?from_seq=):
      #   `<seq>-<epoch>` or a plain seq
      # @param epoch [String, nil] this worker's epoch, in every frame id
      # @param frame_provider [#call, nil] -> {snapshot: {messages:,
      #   current_turn:, queued:, event_seq:, ...}, session_state_snapshot:
      #   {status:, message_count:, ...}}; called with the event log held, so
      #   both describe the same event_seq (Bridge#snapshot_frame). Defaults
      #   to just the event_seq.
      # @param join_with_snapshot [Boolean] start with a snapshot frame rather
      #   than a replay
      # @param stopped [#call, nil] whether the stream should end (the
      #   Bridge's #stopped?): asked when an idle wait ends
      # @param max_queue [Integer] bounded-queue capacity
      # @param heartbeat_interval [Float] idle-seconds between `: ping` frames
      # @param raw [Boolean] write events as the engine emitted them, not as
      #   clients get them (ClientEvent): `?raw=1`, for debugging
      # @param project [#call] what a client gets for an event
      #   (ClientEvent.project); an audience's writer passes identity: its
      #   events are already projected (Bridge::Audience)
      def initialize(event_log:, ring:, session_id:, last_event_id: nil, epoch: nil,
                     frame_provider: nil, join_with_snapshot: false, stopped: nil,
                     max_queue: DEFAULT_MAX_QUEUE,
                     heartbeat_interval: DEFAULT_HEARTBEAT_INTERVAL, raw: false,
                     project: ClientEvent.method(:project))
        @event_log = event_log
        @ring = ring
        @session_id = session_id
        @last_event_id = last_event_id
        @epoch = epoch
        @frame_provider = frame_provider || -> { { snapshot: { event_seq: @event_log.event_count }, session_state_snapshot: {} } }
        @join_with_snapshot = join_with_snapshot
        @stopped = stopped
        @max_queue = max_queue
        @heartbeat_interval = heartbeat_interval
        @raw = raw
        @project = project

        @queue = BoundedQueue.new(capacity: @max_queue)
        cursor_seq, cursor_epoch = EventId.parse(@last_event_id)
        # A foreign cursor's seq means nothing here; its reset sets the mark.
        @foreign_cursor = !cursor_epoch.nil? && cursor_epoch != @epoch
        @high_water = @foreign_cursor ? 0 : cursor_seq
        @handle = nil
        @hung_up = false
      end

      # Non-blocking enqueue used as the per-connection live observer. Any
      # caller runs in the turn thread; must never block. Events already
      # served (seq <= high water) are dropped to avoid replay overlap.
      def call(payload)
        seq = payload[:event_seq]
        return if seq && seq <= @high_water

        @queue.push(payload)
      rescue StandardError
        # Enqueue isolation is best-effort; a bad payload must not break the
        # running turn.
        nil
      end

      # End the stream now: #drain! wakes and leaves at once, as on a
      # hang-up (an audience's poisoned generation, Bridge::Audience). Safe
      # from any thread, and again.
      def close!
        @hung_up = true
        @queue.push(HANGUP)
        nil
      end

      # Run the serve loop on the caller's (connection) thread. Blocks until
      # the client disconnects or the bridge stops.
      def serve!(io)
        write_sse_headers(io)
        watcher = watch_hangup(io)
        begin
          if @join_with_snapshot
            # Subscribe and snapshot as one step of the event log, then go live.
            frame = @event_log.synchronize do
              @handle = @event_log.subscribe(observer: self)
              take_snapshot
            end
            write_snapshot_frame(io, :snapshot, frame)
          else
            # (1) subscribe the live queue FIRST.
            @handle = @event_log.subscribe(observer: self)
            # (2) capture the snapshot sequence.
            snapshot_seq = @event_log.event_count
            # (3) replay buffered (from_seq, snapshot].
            replay!(io, snapshot_seq)
          end
          # (4) drain live events for seq > snapshot.
          drain!(io)
        rescue Errno::EPIPE, Errno::ECONNRESET, IOError
          # Client hung up; nothing to do.
        ensure
          @event_log.unsubscribe(handle: @handle) if @handle
          stop_watcher(watcher)
        end
      end

      private

      # Stop the hang-up watcher and wait for it to finish (bounded). The
      # caller closes the socket as soon as #serve! returns; a thread left
      # blocked in #wait_readable on an IO another thread closes is a known
      # VM-crash pattern (a segfault on CI's macOS Ruby 3.4), so no watcher
      # may outlive #serve!, however it ended.
      def stop_watcher(watcher)
        return unless watcher

        watcher.kill
        watcher.join(WATCHER_JOIN_TIMEOUT)
      end

      # A client that hangs up is noticed now, not at the next write (a
      # heartbeat, up to its interval away): the Bridge stops counting its
      # stream (Bridge#open_streams_except), so an attached /exit from the
      # TUI attached after it isn't held by it. A thread waits for the
      # socket to read EOF and wakes #drain!. A client sends nothing after
      # its request; bytes it does send are dropped. Real sockets only.
      def watch_hangup(io)
        return nil unless io.is_a?(IO)

        # thread-ok: a stream's hang-up watch, tracked and ended by its writer
        Thread.new do
          loop do
            case io.read_nonblock(4096, exception: false)
            when nil then break
            when :wait_readable then io.wait_readable
            end
          end
        rescue IOError, SystemCallError
          nil
        ensure
          @hung_up = true
          @queue.push(HANGUP)
        end.tap { |thread| thread.report_on_exception = false }
      end

      def replay!(io, snapshot_seq)
        from_seq = @high_water
        oldest = @ring.oldest_seq
        if @foreign_cursor || from_seq > snapshot_seq || (oldest && from_seq < oldest - 1 && (from_seq.positive? || @ring.dropped?))
          # Cursor is from another worker (epoch), ahead of the engine (a
          # worker restarted, plain cursor) or behind the
          # ring's buffered window (overflow): the server cannot replay the
          # gap, so it emits a reset marker and the client re-syncs. A cursor
          # at oldest - 1 has seen everything before the window, so it
          # replays. A cold connect (from_seq == 0) is behind the window too
          # once the ring has evicted an event (it would start mid-turn), so
          # it resets; on a ring that never evicted (its first seq may be
          # above 1: events before the Bridge started) it replays the whole
          # window. A fully caught-up cursor (from_seq == snapshot_seq)
          # is NOT a reset case — it gets an empty replay and holds for live
          # events.
          emit_reset(io)
        else
          @ring.events_in_range(after_seq: from_seq, to_seq: snapshot_seq).each { |record| write_event(io, record[:data]) }
        end
      end

      def drain!(io)
        loop do
          payload = @queue.pop(@heartbeat_interval)
          # The watcher's flag, not only its HANGUP: an overflow can drop that.
          break if @hung_up

          if payload
            if payload.is_a?(Hash) && payload[:sse_reset]
              emit_reset(io)
              next
            end

            # A fresh overflow since the last drain: the queue dropped events,
            # so this payload — and everything after it — may sit right after a
            # gap (a private key block's body, whose BEGIN line was dropped).
            # Emit the reset BEFORE writing it, not after: the client re-reads
            # from the snapshot, and write_event then drops every payload the
            # reset covers (its seq is at or below the snapshot's), so no body
            # chunk reaches the filter behind its missing BEGIN.
            if @queue.overflow_dropped?
              @queue.clear_overflow!
              emit_reset(io)
            end

            write_event(io, payload)
          elsif @stopped&.call
            break
          else
            write_heartbeat(io)
          end
        end
      rescue Errno::EPIPE, Errno::ECONNRESET, IOError
        nil
      end

      def write_event(io, event)
        seq = event[:event_seq]
        return if seq && seq <= @high_water

        write_frame(io, seq: seq, data: @raw ? event : @project.call(event))
        @high_water = seq if seq && seq > @high_water
      end

      def write_sse_headers(io)
        io.write(
          "HTTP/1.1 200 OK\r\n" \
          "Content-Type: text/event-stream\r\n" \
          "Cache-Control: no-cache\r\n" \
          "Connection: keep-alive\r\n" \
          "X-Accel-Buffering: no\r\n" \
          "\r\n"
        )
        io.flush
      end

      # Serialise one SSE event: an `id:` line (the replay cursor), an optional
      # `event:` line for EventSource.addEventListener, one or more `data:` lines,
      # and the terminating blank line.
      def write_frame(io, seq:, data:)
        lines = []
        lines << "id: #{EventId.format(seq, @epoch)}"
        # both-keys: chi's events have symbols, a plugin's projector may answer strings
        event_type = data.is_a?(Hash) && (data[:type] || data["type"])
        lines << "event: #{event_type}" if event_type && !event_type.to_s.empty?
        frame_json(data).each_line { |line| lines << "data: #{line.chomp}" }
        io.write(lines.join("\r\n") + "\r\n\r\n")
        io.flush
      end

      # An event holding bytes JSON can't take (a plugin's card, a tool's text)
      # goes out scrubbed: raising here would end this stream, and every stream
      # after it, for as long as the ring holds the event.
      def frame_json(data)
        JSON.generate(data)
      rescue JSON::GeneratorError
        JSON.generate(LLM::Utf8Scrub.call(data))
      end

      def write_heartbeat(io)
        io.write(": ping\r\n\r\n")
        io.flush
      end

      # Emit a control frame carrying the current snapshot so a client that
      # cannot replay can re-derive state, then continue live.
      def emit_reset(io)
        write_snapshot_frame(io, :reset, @event_log.synchronize { take_snapshot })
      end

      # With the event log held: the snapshot frame's content (the snapshot
      # and the session state, both as of one event_seq), and the high-water
      # mark moved to that seq (down too, for a cursor from before a worker
      # restart), so events after it pass #call and events it covers are
      # skipped.
      def take_snapshot
        frame = @frame_provider.call
        seq = frame[:snapshot][:event_seq].to_i
        @high_water = seq
        id = EventId.format(seq, @epoch)
        { snapshot: frame[:snapshot].merge(event_id: id),
          session_state_snapshot: frame[:session_state_snapshot].merge(event_seq: seq, event_id: id) }
      end

      def write_snapshot_frame(io, type, frame)
        write_frame(io, seq: frame[:snapshot][:event_seq], data: { type: type, **frame })
      end
    end
  end
end
