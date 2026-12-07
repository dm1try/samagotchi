# frozen_string_literal: true

module Samagotchi
  # The participant audience's fold (ParticipantAudience; docs/internals/
  # audiences.md): what its snapshot and turn sink read, built only from
  # the audience's own gated events (ParticipantProjector's, through core's
  # stages: Bridge::AudiencePipeline), each finished turn's settled items
  # (#settle: ParticipantInput#turn_items then ParticipantProjector#turn_items
  # over that turn's own messages) and the attach's seed (#seed), never from the
  # owner's events or snapshot.
  #
  # #items: the finished turns' conversation items, the show's shape
  # (ParticipantView.messages: a turn's prompt, then one assistant item per
  # step with its text and tool rows); a settled turn's items in place of
  # what streamed. The running turn is never in them: it is #state's
  # +current_turn+ (its start's fields; +blind+ when the audience joined it
  # after its start) and +replay+ (its events since its start, bounded), so
  # a page never draws it twice. #state also holds the session's +status+,
  # what it waits for the owner on (+waiting+) and the viewer's own
  # +queued+ turns. Called from the audience's thread (#apply) and under
  # its log's lock (the rest).
  class ParticipantFold
    # A turn: +id+ its events' turn id, +key+ the key it was settled under
    # (Bridge::TurnRanges' id; nil until settled), +user+ its prompt's item,
    # +steps+ by iteration, +open+ while it runs, +items+ once settled,
    # +drawing+ its settled drawing ({turn_id => {events:, end:}}; nil for
    # none).
    Turn = Struct.new(:id, :key, :user, :steps, :open, :items, :drawing)

    TURN_ENDS = %i[turn_completed turn_canceled turn_failed].freeze
    WAITING_CLEARED = %i[question_answered question_cancelled continue_resolved].freeze
    # A turn_started's fields the prompt's item keeps (the show's).
    USER_FIELDS = %i[at turn_id author author_name participant_mode mine images revises verify].freeze
    # The running turn's start fields its +current_turn+ keeps.
    CURRENT_FIELDS = %i[turn_id at author author_name participant_mode mine images prompt automatic continue revises
                        verify].freeze
    # The running turn's replay: past this many events it is dropped and
    # the turn read as blind (the page draws it at its end).
    MAX_REPLAY = 2000
    MAX_QUEUED = 100

    def initialize
      @turns = []
      @status = "idle"
      @waiting = nil
      @current = nil
      @replay = []
      @queued = {}
    end

    # A copy that shares nothing it changes (a spec's snapshot of it).
    def initialize_copy(other)
      super
      @turns = other.instance_variable_get(:@turns).map do |turn|
        turn.dup.tap do |copy|
          copy.steps = turn.steps.transform_values { |step| { content: step[:content].dup, tools: step[:tools].dup } }
        end
      end
      @replay = @replay.dup
      @queued = @queued.dup
    end

    # One of the audience's events (symbol keys, a Symbol or String type).
    def apply(event)
      type = event[:type].to_s.to_sym
      track_replay(type, event)
      case type
      when :turn_started then start(event)
      when :generation_chunk then step(event)[:content] << event[:text].to_s
      when :tool_call_started then step(event)[:tools] << { tool: event[:tool], **event.slice(:ref) }
      when *TURN_ENDS then finish(event)
      when :question_requested, :continue_offered then @waiting = event[:kind]
      when *WAITING_CLEARED then @waiting = nil
      when :turn_enqueued then enqueue(event)
      when :turn_dequeued then @queued.delete(event[:enqueued_id])
      when :input_merged then Array(event[:origins]).each { |origin| @queued.delete(origin[:enqueued_id]) }
      end
    end

    # What the session was doing as the audience attached (ParticipantAudience
    # #seed, gated): +status+, +waiting+, the running turn's start fields
    # (+current_turn+: blind, its text never seen), the viewer's own
    # +queued+ entries. The events after it (the feed's, which may repeat
    # some of what it holds) override it.
    def seed(value)
      return unless value.is_a?(Hash)

      @status = value[:status].to_s == "running" ? "running" : "idle"
      @waiting = value[:waiting]
      Array(value[:queued]).each { |entry| enqueue(entry) if entry.is_a?(Hash) }
      current = value[:current_turn]
      return unless current.is_a?(Hash) && @status == "running"

      @current = current.slice(*CURRENT_FIELDS).merge(blind: true)
      @replay = []
      @turns << Turn.new(current[:turn_id], nil, nil, {}, true, nil)
    end

    # A finished turn's items (ParticipantProjector#turn_items, gated) in
    # place of what streamed. The turn it settles: the one settled under
    # +key+ before, else the last turn when it is finished and unsettled
    # (a turn's settle comes before the next turn starts), else a new one
    # at the end (a backfill, oldest first). +drawing+: the turn's
    # drawing (ParticipantDrawings, gated), in place of any before.
    def settle(key, items, drawing: nil)
      turn = @turns.find { |candidate| candidate.key == key }
      turn ||= @turns.last if @turns.last && !@turns.last.open && @turns.last.key.nil?
      turn ||= Turn.new(nil, nil, nil, {}, false, nil).tap { |fresh| @turns << fresh }
      turn.key = key
      turn.items = items
      turn.drawing = drawing
    end

    # The finished turns' drawings, merged ({turn_id => {events:, end:}}):
    # what the show draws each finished turn from (a turn without one
    # draws as plain rows).
    def drawings
      @turns.each_with_object({}) { |turn, out| out.merge!(turn.drawing) if !turn.open && turn.drawing.is_a?(Hash) }
    end

    # Keep only the finished turns the session's messages hold (+ids+:
    # their TurnRanges ids, and the turn being settled): one the owner
    # rolled back, or one that kept nothing, leaves the view as it leaves
    # the show. The running turn stays.
    # @return [Array<String>] the keys (or ids) of the turns that left
    def retain(ids)
      gone = @turns.reject { |turn| turn.open || ids.include?(turn.key || turn.id) }
      @turns -= gone
      gone.map { |turn| turn.key || turn.id }.compact
    end

    # A turn's items: the one settled under +key+, else the turn whose
    # events carry that id (what streamed, or the running turn's so far).
    # nil for none.
    def turn(key)
      turn = @turns.find { |candidate| candidate.key == key } ||
             @turns.reverse_each.find { |candidate| candidate.key.nil? && candidate.id == key }
      turn && items_of(turn)
    end

    # What streamed for the turn +key+ would settle (#settle's pick), nil
    # for none: Bridge::Audience asks it before a settle (#same?).
    def streamed_items(key)
      turn = @turns.find { |candidate| candidate.key == key }
      turn ||= @turns.last if @turns.last && !@turns.last.open && @turns.last.key.nil?
      turn && items_of(turn)
    end

    # Whether +items+ show what the turn +key+ already shows, as a page
    # draws them (a reply's text without the space at its ends, no time on
    # a reply: the stream's chunks carry none, no html or drawn stamp): no
    # turn_settled then.
    def same?(key, items)
      shown = streamed_items(key) or return false
      comparable(shown) == comparable(items)
    end

    # Each turn's key (or, unsettled, its events' id), oldest first.
    def turn_ids = @turns.map { |turn| turn.key || turn.id }

    # The finished turns' items, oldest first.
    def items = @turns.reject(&:open).flat_map { |turn| items_of(turn) }

    def state
      { status: @status, waiting: @waiting, current_turn: @current, replay: @replay, queued: @queued.values }
    end

    private

    def items_of(turn)
      return turn.items if turn.items

      steps = turn.steps.values.filter_map do |step|
        next if step[:content].strip.empty? && step[:tools].empty?

        { role: "assistant", content: step[:content], **(step[:tools].empty? ? {} : { tools: step[:tools] }) }
      end
      [turn.user, *steps].compact
    end

    def comparable(items)
      Array(items).map do |item|
        next item unless item.is_a?(Hash)

        out = item.transform_keys(&:to_sym).except(:html, :drawn)
        out[:role].to_s == "assistant" ? out.except(:at).merge(content: out[:content].to_s.strip) : out
      end
    end

    def start(event)
      user = { role: "user", content: event[:prompt].to_s, **event.slice(*USER_FIELDS) }
      user.merge!(content: "", automatic: true) if event[:automatic]
      user[:turn_id] = user[:turn_id].to_s if user.key?(:turn_id)
      # The seed's blind turn when this is its start (the feed repeats it).
      last = @turns.last
      @turns.pop if last&.open && last.id == event[:turn_id] && last.user.nil?
      @turns << Turn.new(event[:turn_id], nil, user, {}, true, nil)
      @status = "running"
      @waiting = nil
      @queued.delete(event[:enqueued_id]) if event[:enqueued_id]
      @current = event.except(:type).slice(*CURRENT_FIELDS).merge(blind: false)
    end

    # The running turn's events, its start first; a turn joined blind
    # keeps those after the join, still blind.
    def track_replay(type, event)
      if type == :turn_started || TURN_ENDS.include?(type)
        @replay = type == :turn_started ? [event] : []
        @replay_cut = false
      elsif (@status == "running" || @current) && !@replay_cut
        @replay << event
        if @replay.size > MAX_REPLAY
          # The rest of the turn is drawn at its end (its settle).
          @replay = []
          @replay_cut = true
          @current = (@current || {}).merge(blind: true)
        end
      end
    end

    # The open turn's step for the event's iteration; a turn joined blind
    # (no start seen) gets a turn of its own, its id from its end.
    def step(event)
      turn = @turns.last
      unless turn&.open
        turn = Turn.new(nil, nil, nil, {}, true, nil)
        @turns << turn
        @status = "running"
        @current ||= { blind: true }
      end
      turn.steps[event[:iteration]] ||= { content: +"", tools: [] }
    end

    def finish(event)
      turn = @turns.last
      if turn&.open
        turn.id ||= event[:turn_id]
        turn.open = false
      else
        @turns << Turn.new(event[:turn_id], nil, nil, {}, false, nil)
      end
      @status = "idle"
      @waiting = nil
      @current = nil
    end

    # The viewer's own queued turn (ParticipantView.queued_entry's shape;
    # another person's turn_enqueued is bare: no id, nothing kept).
    def enqueue(entry)
      id = entry[:enqueued_id]
      return unless id.is_a?(String) && !id.empty? && @queued.size < MAX_QUEUED

      @queued[id] = entry.except(:type).slice(:enqueued_id, :client_id, :prompt, :delivery, :author, :images)
    end
  end
end
