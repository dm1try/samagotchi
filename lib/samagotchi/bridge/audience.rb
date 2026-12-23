# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "../degrade"
require_relative "../background_thread"
require_relative "../events"
require_relative "../log"
require_relative "../session_observer"
require_relative "../llm/utf8_scrub"
require_relative "audience_feed"
require_relative "audience_gate"
require_relative "audience_pipeline"
require_relative "client_event"
require_relative "event_id"
require_relative "ring_buffer"
require_relative "sse_writer"
require_relative "turn_ranges"

module Samagotchi
  class Bridge
    # One attached audience instance: one viewer's (or, not per viewer, the
    # audience's) copy of the session (docs/internals/audiences.md).
    #
    # Its AudienceFeed takes the owner's events on the turn's thread; its
    # own thread projects each (ClientEvent, a JSON round trip, the
    # registration's projector), gates the outputs (AudienceGate) and
    # notifies them into the generation's own log, whose subscribers are
    # the ring, the fold and the writers. At each turn's end the turn's
    # items are re-read from the session's messages (the projector's
    # #turn_items, gated) and settled into the fold in one step with the
    # end event; a :turn_settled event says so when they differ from what
    # streamed.
    #
    # A Generation is one epoch: its log, ring, fold and writers. A gap in
    # the feed or a raise starts a new one (#poison: a new epoch, a new
    # projector, the old writers closed, the history backfilled again);
    # STRIKES of those within STRIKE_SECONDS detach it.
    class Audience
      # One epoch of the instance. +ready+ opens once its backfill is in
      # the fold; +writers+ (guarded by the instance's mutex) are the
      # streams it serves.
      Generation = Data.define(:epoch, :log, :ring, :fold, :ready, :writers)

      # Opens once; #wait returns whether it did within the timeout.
      class Latch
        def initialize
          @mutex = Mutex.new
          @cv = ConditionVariable.new
          @open = false
        end

        def open!
          @mutex.synchronize do
            @open = true
            @cv.broadcast
          end
        end

        def wait(timeout)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          @mutex.synchronize do
            until @open
              left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
              break unless left.positive?

              @cv.wait(@mutex, left)
            end
            @open
          end
        end
      end

      # The feed dropped an event: what streamed since can't be trusted.
      class Gap < StandardError; end

      RING_CAPACITY = 256
      STRIKES = 3
      STRIKE_SECONDS = 60.0
      # How long the thread waits to join at a detach.
      JOIN_SECONDS = 1.0
      IDENTITY = ->(event) { event }
      # The type of the event that says a turn's items were settled (built
      # here, never by a projector; not an owner event).
      TURN_SETTLED = :turn_settled
      # A turn to settle: its kept range in +messages+.
      Settle = Data.define(:turn_id, :from, :to, :messages)

      attr_reader :registration, :viewer

      # @param registration [Audiences::Registration]
      # @param viewer [String, nil] its viewer key (nil: not per viewer)
      # @param event_log [SessionObserver] the owner's event log
      # @param messages [#call] -> the session's messages now
      # @param stopped [#call] the Bridge's #stopped?
      # @param poll_interval [Float] how often the thread asks #active?
      # @param feed_capacity [Integer]
      # @param on_detach [#call] (instance, struck_out) once it detached
      # @param owner_turn [#call] -> the Bridge's copy of its turn state (the
      #   registration's +seed+ reads it)
      # @param running_turn [#call] -> the running turn's owner events since
      #   its turn_started, [] for none (Bridge#audience_running_turn)
      def initialize(registration:, viewer:, event_log:, messages:, stopped:, poll_interval:, on_detach:,
                     feed_capacity: AudienceFeed::DEFAULT_CAPACITY, owner_turn: -> { {} }, running_turn: -> { [] })
        @registration = registration
        @viewer = viewer
        @event_log = event_log
        @messages = messages
        @stopped = stopped
        @owner_turn = owner_turn
        @running_turn = running_turn
        @poll_interval = poll_interval
        @on_detach = on_detach
        @feed = AudienceFeed.new(interest: registration.interest, messages: messages, capacity: feed_capacity)
        @gate = AudienceGate.new(outputs: registration.outputs, secrets: registration.secrets, audience: registration.name,
                                 cwd: registration.cwd)
        @mutex = Mutex.new
        @closed = false
        @strikes = []
        @displayed = nil
        @persist_owed = false
      end

      # Attach: subscribe the feed and take the session's messages in one
      # hold of the owner's log (nothing between the two), then the thread
      # backfills the finished turns and goes live. A turn running now goes
      # into the feed first, from its turn_started, as the owner's ring
      # holds it (one slice, in the same hold): the projector sees it from
      # its start. Without its start in the ring it streams blind. Either
      # way it is settled at its end. What the feed holds at the seed (the
      # slice, and any event since) is handled before the instance is
      # ready (#backfill), so a first read mid-turn gets the turn so far,
      # never a blind start the stream then starts again.
      # @return [self, nil] nil when it was detached meanwhile
      def start
        generation = new_generation
        @pipeline = AudiencePipeline.for(@registration, @viewer, gate: @gate)
        messages = @event_log.synchronize do
          @feed_handle = @event_log.subscribe(observer: @feed)
          running_turn.each { |event| @feed.call(event) }
          @messages.call
        end
        # Detached meanwhile (a Bridge stopping): its feed goes again.
        closed = @mutex.synchronize do
          @generation = generation unless @closed
          @closed
        end
        if closed
          @feed_handle.unsubscribe
          return nil
        end

        # Below the owner's threads (priority -3): its backfill shares their GVL and yields between turns.
        @thread = BackgroundThread.start("audience:#{@registration.name}", area: :bridge, kind: :loop,
                                         priority: -3, report_on_exception: false) { run(generation, messages) }
        self
      end

      def closed? = @mutex.synchronize { @closed }

      # The running turn's owner events (none when its read fails: blind).
      def running_turn
        Array(@running_turn.call)
      rescue StandardError => e
        Degrade.note(:bridge, "audience_running_turn_failed", e, audience: @registration.name)
        []
      end

      # The current generation once its backfill is in, nil when closed or
      # not ready within +timeout+ (a poisoning meanwhile: the next one's).
      # @return [Generation, nil]
      def ready(timeout)
        deadline = monotonic + timeout
        loop do
          generation = current or return nil
          left = deadline - monotonic
          return nil unless left.positive? && generation.ready.wait(left)
          return generation if current.equal?(generation)
        end
      end

      # Serve a stream on +io+ from the current generation until the client
      # leaves, the Bridge stops or the generation ends. A cursor of the
      # generation's epoch replays; any other (an older generation's, a
      # restarted worker's) gets a reset from the fold; none joins with a
      # snapshot frame.
      # @param cursor [String, nil] "<seq>-<epoch>"
      def serve(io, cursor:, heartbeat_interval:, session_id:)
        writer = generation = nil
        @mutex.synchronize do
          generation = @generation
          return false if @closed || generation.nil?

          writer = SSEWriter.new(event_log: generation.log, ring: generation.ring, session_id: session_id, last_event_id: cursor,
                                 epoch: generation.epoch, frame_provider: -> { frame(generation) },
                                 join_with_snapshot: cursor.nil?, stopped: @stopped, heartbeat_interval: heartbeat_interval,
                                 project: IDENTITY)
          generation.writers << writer
        end
        writer.serve!(io)
        true
      ensure
        @mutex.synchronize { generation&.writers&.delete(writer) } if writer
      end

      # @return [Hash, nil] {items:, state:, event_seq:, event_id:} as of one
      #   seq of its log
      def snapshot
        generation = current or return nil
        generation.log.synchronize do
          seq = generation.log.event_count
          body = { items: copy(generation.fold.items), state: copy(generation.fold.state), event_seq: seq,
                   event_id: EventId.format(seq, generation.epoch) }
          body[:drawings] = copy(generation.fold.drawings) if generation.fold.respond_to?(:drawings)
          body
        end
      end

      # @return [Hash, nil] {turn_id:, items:, event_seq:, event_id:}; nil when
      #   the fold has no such turn
      def turn(turn_id)
        generation = current or return nil
        generation.log.synchronize do
          items = generation.fold.turn(turn_id)
          next nil if items.nil?

          seq = generation.log.event_count
          { turn_id: turn_id, items: copy(items), event_seq: seq, event_id: EventId.format(seq, generation.epoch) }
        end
      end

      # Whether its viewer may still see it (the registration's #active)
      # and the Bridge still runs.
      def live?
        !@stopped.call && @registration.active.call(@viewer) == true
      rescue StandardError => e
        Degrade.note(:bridge, "audience_active_failed", e, audience: @registration.name)
        false
      end

      # Stop: the feed off the owner's log, the thread ended (joined unless
      # +join+ is false or it is the caller), the writers closed, the
      # generation dropped. Idempotent.
      def detach(join: true, struck_out: false)
        generations = @mutex.synchronize do
          return if @closed

          @closed = true
          [@generation, @previous].tap { @generation = @previous = nil }
        end
        @feed_handle&.unsubscribe
        @feed.wake!
        generations.compact.each do |generation|
          # An ask waiting on its backfill returns now (and finds it closed).
          generation.ready.open!
          writers(generation).each(&:close!)
        end
        self.join if join
        @on_detach.call(self, struck_out)
        nil
      end

      # Wait for the thread to end (after #detach(join: false)).
      def join
        @thread.join(JOIN_SECONDS) if @thread && !Thread.current.equal?(@thread)
      end

      private

      def current = @mutex.synchronize { @generation }

      def writers(generation)
        return [] unless generation

        @mutex.synchronize { generation.writers.dup }
      end

      # The writer's snapshot and reset frames, from the fold (never the
      # owner's snapshot): called with the generation's log held.
      def frame(generation)
        { snapshot: { items: copy(generation.fold.items), event_seq: generation.log.event_count },
          session_state_snapshot: copy(generation.fold.state) }
      end

      def new_generation
        log = SessionObserver.new
        ring = RingBuffer.new(capacity: RING_CAPACITY)
        fold = @registration.fold.call
        log.subscribe(observer: ->(event) { ring.push(seq: event[:event_seq], data: event) })
        log.subscribe(observer: ->(event) { apply_fold(fold, event) })
        Generation.new(epoch: SecureRandom.hex(4), log: log, ring: ring, fold: fold, ready: Latch.new, writers: [])
      end

      # The fold's subscriber: a raise is kept for the thread to poison on
      # (the log would swallow it).
      def apply_fold(fold, event)
        fold.apply(event)
      rescue StandardError => e
        @fold_failed = e
      end

      def run(generation, messages)
        backfill(generation, messages, held: true)
        @persist_owed = true
        last_check = monotonic
        loop do
          break if closed?

          item = @feed.pop(@poll_interval)
          break if closed?

          if item.nil? || monotonic - last_check >= @poll_interval
            last_check = monotonic
            unless live?
              detach(join: false)
              break
            end
          end
          if @feed.gap?
            poison(Gap.new("the feed dropped #{@feed.counts[:dropped]} events"))
          elsif item
            handle(item)
          end
          persist_backfill
        rescue StandardError => e
          poison(e)
        end
      rescue StandardError => e
        Log.exception(:bridge, "audience_failed", e)
        detach(join: false, struck_out: true)
      end

      # One owner event: its outputs, and at a turn's end the turn's settle
      # with them. An answer's display settles its turn again.
      def handle(item)
        event = item.event
        type = event[:type]
        displayed = @displayed
        @displayed = nil if type == :answer_display || type == :turn_started || Events::TURN_END.include?(type)
        outputs = @pipeline.event(round_trip(ClientEvent.project(event)))
        if Events::TURN_END.include?(type)
          owed = Settle.new(turn_id: event[:turn_id], from: event[:kept_from], to: event[:kept_to], messages: item.messages)
          @displayed = owed if event[:display_pending]
          return settle(owed, outputs)
        end

        emit(outputs)
        settle_displayed(displayed, item.messages) if type == :answer_display && item.messages
      end

      # An :answer_display's turn, from the messages it carries (the answer
      # with its display): the one whose end said display_pending (+owed+;
      # nothing to do when the hooks presented nothing: the same messages),
      # else (the instance attached or poisoned after that end) their last
      # turn: the display goes on the last message.
      def settle_displayed(owed, messages)
        return settle_last(messages) if owed.nil?

        settle(owed.with(messages: messages)) unless messages.equal?(owed.messages)
      end

      # The outputs into the generation's log; a raise in its fold is raised
      # here (#run poisons on it).
      def emit(outputs)
        outputs.each { |out| current&.log&.notify(out) if out }
        return unless @fold_failed

        failed = @fold_failed
        @fold_failed = nil
        raise failed
      end

      # The projector's input as chi web gets it today: the event as JSON
      # read back (string keys, plain values).
      def round_trip(event)
        JSON.parse(JSON.generate(event))
      rescue JSON::GeneratorError
        JSON.parse(JSON.generate(LLM::Utf8Scrub.call(event)))
      end

      # A finished turn's items from its own messages, gated, in the fold
      # in place of what streamed; :turn_settled when they differ. No kept
      # range, no items or a failure keeps what streamed (one degrade).
      #
      # +outputs+: the turn's end event (and what it releases), notified in
      # the same hold of the log, once the items and the drawing are made:
      # a snapshot that shows the turn ended has its drawing. No event says
      # a drawing came later, so a page that read the turn without one would
      # draw it as plain rows until its next read.
      #
      # A fold that has #retain(ids) is told the turns the messages hold
      # now (and the one settled): a turn the messages no longer hold (a
      # rollback's, a turn that kept nothing) leaves it, with a
      # :turn_settled for it.
      def settle(owed, outputs = [])
        generation = current or return
        ranges = owed.messages ? TurnRanges.of(owed.messages) : nil
        range = ranges && turn_range(owed, ranges)
        items = turn_items(owed, range)
        drawing = items && range ? turn_drawing(owed.messages, range, items) : nil
        key = range&.id || owed.turn_id
        generation.log.synchronize do
          emit(outputs)
          fold = generation.fold
          if items
            same = fold.respond_to?(:same?) ? fold.same?(key, items) : fold.turn(key) == items
            settle_fold(fold, key, items, drawing)
            generation.log.notify(type: TURN_SETTLED, turn_id: key) unless same
          end
          gone = ranges && fold.respond_to?(:retain) ? Array(fold.retain(ranges.map(&:id))) : []
          gone.each { |id| generation.log.notify(type: TURN_SETTLED, turn_id: id) }
        end
        @persist_owed = false
        persist(generation)
      end

      # A backfill's items are handed over once the feed is drained (the
      # running turn's ring slice, the events since the attach): an ask
      # answered as the backfill ends sees those first, never a disk write.
      def persist_backfill
        return unless @persist_owed && @feed.empty?

        @persist_owed = false
        generation = current or return
        persist(generation)
      end

      # The registration's +persist+ (false: none) with a copy of the fold's
      # finished items and their drawings ({} for a fold without
      # #drawings), taken under the log's lock and handed over outside
      # it, on this thread. Only a complete backfill's or a settle's: a
      # backfill a detach cut short (closed) or a generation a poisoning
      # replaced hands over nothing. A raise is one log line (Degrade: one
      # WARN), never a poison: a full disk never strikes out the live view.
      # A hanging one holds this thread (the owner never waits on it; the
      # feed may overflow, a poison then).
      def persist(generation)
        persist = @registration.persist or return
        return if closed? || !current.equal?(generation)

        items, drawings = generation.log.synchronize do
          fold = generation.fold
          [copy(fold.items), fold.respond_to?(:drawings) ? copy(fold.drawings) : {}]
        end
        persist.call(@viewer, items, drawings)
      rescue StandardError => e
        Degrade.note(:bridge, "audience_persist_failed", e, audience: @registration.name)
      end

      # The last turn of +messages+, settled (a late answer display's).
      def settle_last(messages)
        range = TurnRanges.of(messages).last or return
        settle(Settle.new(turn_id: range.id, from: range.from, to: range.to, messages: messages))
      end

      # The fold's key for a finished turn: its TurnRanges id (the one a
      # backfill gives it: a Continue's second range of the same turn id is
      # "<id>~<from>"), so a live settle and a backfill after a poison fill
      # the same fold. The end event's turn_id when no range starts there.
      # That range (TurnRanges), nil when none starts at or covers +from+.
      def turn_range(owed, ranges)
        return nil unless owed.from.is_a?(Integer)

        ranges.find { |r| r.from == owed.from } || ranges.find { |r| r.range.cover?(owed.from) }
      end

      # A turn's messages, read from its opening when that sits before the
      # range (a wake turn's note: TurnRanges keeps it outside), so a
      # projector sees how the turn opened.
      def turn_slice(messages, from, to, range)
        start = range&.opening && range.opening < from ? range.opening : from
        messages[start...to] || []
      end

      def turn_items(owed, range = nil)
        unless owed.turn_id && owed.from.is_a?(Integer) && owed.to.is_a?(Integer) && owed.messages
          return note_kept("no_range", owed)
        end

        items = Degrade.call(:bridge, "audience_turn_items_failed", audience: @registration.name) do
          @pipeline.turn_items(turn_slice(owed.messages, owed.from, owed.to, range))
        end
        return note_kept("no_items", owed) if items.nil? || items.empty?

        items
      end

      # A finished turn's drawing (the projector's optional
      # #turn_drawing(messages, range, items): the full messages, its
      # TurnRanges range, its gated items), gated; nil without one, and on a
      # failure (one degrade line: the turn draws as plain rows, never a
      # poison).
      def turn_drawing(messages, range, items)
        return nil unless @pipeline.drawing?

        Degrade.call(:bridge, "audience_turn_drawing_failed", audience: @registration.name) do
          @pipeline.turn_drawing(messages, range, items)
        end
      end

      # The fold's settle, with the turn's drawing when the projector draws.
      def settle_fold(fold, key, items, drawing)
        return fold.settle(key, items) unless @pipeline.drawing?

        fold.settle(key, items, drawing: drawing)
      end

      def note_kept(why, owed)
        Log.debug(:bridge, "audience_settle_kept_streamed", audience: @registration.name, why: why, turn_id: owed.turn_id)
        nil
      end

      # The finished turns in +messages+ settled into the fold, oldest
      # first, then the generation is ready.
      # Then the registration's seed (what the session is doing now), after
      # the finished turns: a running turn comes after them; then, when
      # +held+ (an attach's), what the feed holds now (the running turn's
      # ring slice, the events since), which overrides the seed.
      def backfill(generation, messages, held: false)
        list = Array(messages)
        generation.log.synchronize do
          TurnRanges.of(list).each do |range|
            break if closed? # detached meanwhile: no use finishing

            begin
              items = Degrade.call(:bridge, "audience_backfill_failed", audience: @registration.name) do
                @pipeline.turn_items(turn_slice(list, range.from, range.to, range))
              end
              if items && !items.empty?
                Degrade.call(:bridge, "audience_settle_failed", audience: @registration.name) do
                  settle_fold(generation.fold, range.id, items, turn_drawing(list, range, items))
                end
              end
            ensure
              Thread.pass
            end
          end
        end
        seed(generation)
        take_held if held
      ensure
        generation.ready.open!
      end

      # The feed's items held now, handled as the loop would; a gap is the
      # loop's to poison, a raise is poisoned here.
      def take_held
        @feed.size.times do
          break if closed? || @feed.gap?

          item = @feed.pop(0) or break
          handle(item)
        end
      rescue StandardError => e
        poison(e)
      end

      # The registration's seed (nil: none) from the Bridge's copy of its
      # turn state (through its filter, AudiencePipeline#seed), taken now
      # (after the feed's subscribe: the events the feed holds since override
      # it), gated, into the fold; a projector
      # that takes it (#seed) gets it too. A failure seeds nothing.
      def seed(generation)
        return unless @pipeline.seed? && !closed?

        value = Degrade.call(:bridge, "audience_seed_failed", audience: @registration.name) do
          @pipeline.seed(@owner_turn.call)
        end
        return unless value

        if @pipeline.projector.respond_to?(:seed)
          Degrade.call(:bridge, "audience_projector_seed_failed", audience: @registration.name) do
            @pipeline.projector.seed(value)
          end
        end
        return unless generation.fold.respond_to?(:seed)

        Degrade.call(:bridge, "audience_fold_seed_failed", audience: @registration.name) do
          generation.log.synchronize { generation.fold.seed(value) }
        end
      end

      # A gap or a raise: a new generation from a fresh attach point (the
      # feed cleared and the messages taken in one hold of the owner's
      # log), a new projector, the old writers closed (their clients
      # reconnect with the old epoch's cursor and get a reset), the history
      # backfilled again. STRIKES within STRIKE_SECONDS detach it instead.
      def poison(error)
        Degrade.note(:bridge, "audience_poisoned", error, audience: @registration.name)
        now = monotonic
        @strikes = @strikes.select { |at| now - at < STRIKE_SECONDS } << now
        if @strikes.size >= STRIKES
          Log.warn(:bridge, "audience_struck_out", audience: @registration.name)
          return detach(join: false, struck_out: true)
        end

        # Everything that may raise comes before the swap: a raise here
        # detaches (#run), which closes the current generation's writers.
        pipeline = AudiencePipeline.for(@registration, @viewer, gate: @gate)
        generation = new_generation
        messages = @event_log.synchronize do
          @feed.reset!
          @messages.call
        end
        old = @mutex.synchronize do
          return if @closed

          # Until its writers are closed, a detach closes them too.
          @previous = @generation
          @generation = generation
          @previous
        end
        @pipeline = pipeline
        @displayed = nil
        @fold_failed = nil
        writers(old).each(&:close!)
        @mutex.synchronize { @previous = nil if @previous.equal?(old) }
        backfill(generation, messages)
        @persist_owed = true
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # A deep copy of what the fold hands out: it is serialised outside
      # the log's lock, and the fold may grow its strings in place.
      def copy(value)
        case value
        when Hash then value.to_h { |key, item| [key, copy(item)] }
        when Array then value.map { |item| copy(item) }
        when String then value.dup
        else value
        end
      end
    end
  end
end
