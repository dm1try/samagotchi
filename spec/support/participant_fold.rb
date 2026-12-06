# frozen_string_literal: true

# A prototype of the participant audience's fold (the plan's P1 snapshot
# source; spec/participant_projector_spike_spec.rb): an item list and a
# state built only from ParticipantProjector's events, never from the
# owner's. Items are the show's conversation shape (ParticipantView.messages:
# a turn's prompt, then one assistant item per step with its text and tool
# rows); the state is the session's status and what it waits for the owner
# on. A turn the projector withheld (its reset after the boundary) is owed
# its items: #reread names it, #complete takes them (ParticipantProjector
# #turn_items over the turn's messages).
class ParticipantFold
  Turn = Struct.new(:turn_id, :user, :steps, :open, :items)

  TURN_ENDS = %i[turn_completed turn_canceled turn_failed].freeze
  WAITING_CLEARED = %i[question_answered question_cancelled continue_resolved].freeze

  attr_reader :state, :reread

  def initialize
    @turns = []
    @state = { status: "idle", waiting: nil }
    @last = nil
    @reread = nil
  end

  def initialize_copy(other)
    super
    @turns = other.instance_variable_get(:@turns).map do |turn|
      Turn.new(turn.turn_id, turn.user, turn.steps.transform_values { |step| { content: step[:content].dup, tools: step[:tools].dup } },
               turn.open, turn.items)
    end
    @state = other.state.dup
  end

  def apply(event)
    type = event[:type]
    case type
    when :turn_started then start(event)
    when :generation_chunk then step(event)[:content] << event[:text].to_s
    when :tool_call_started then step(event)[:tools] << { tool: event[:tool], **event.slice(:ref) }
    when *TURN_ENDS then finish(event)
    when :reset then reset
    when :question_requested, :continue_offered then @state[:waiting] = event[:kind]
    when *WAITING_CLEARED then @state[:waiting] = nil
    end
    @last = event
  end

  # The turn running when the audience attached (+turn_id+): its start and
  # the text before the attach were never seen, so its end owes a re-read
  # whether or not the projector withheld anything after it.
  def owe!(turn_id)
    @owed = turn_id
  end

  # A withheld turn's items (ParticipantProjector#turn_items), in its place.
  def complete(turn_id, items)
    turn = @turns.find { |candidate| candidate.turn_id == turn_id } || Turn.new(turn_id, nil, {}, false, nil).tap { |t| @turns << t }
    turn.items = items
    @reread = nil if @reread == turn_id
  end

  # Items a page draws: each turn's prompt and its steps (a turn completed
  # by #complete: its items).
  def items
    @turns.flat_map do |turn|
      next turn.items if turn.items

      steps = turn.steps.values.filter_map do |step|
        next if step[:content].strip.empty? && step[:tools].empty?

        { role: "assistant", content: step[:content], **(step[:tools].empty? ? {} : { tools: step[:tools] }) }
      end
      [turn.user, *steps].compact
    end
  end

  def turn_ids = @turns.map(&:turn_id)

  private

  def start(event)
    user = { role: "user", content: event[:prompt].to_s, **event.slice(:at, :turn_id, :author, :author_name, :participant_mode, :mine,
                                                                       :images, :revises, :verify) }
    user.merge!(content: "", automatic: true) if event[:automatic]
    @turns << Turn.new(event[:turn_id], user, {}, true, nil)
    @state = { status: "running", waiting: nil }
  end

  # The open turn's step for the event's iteration; a turn joined blind
  # (no start seen) gets a turn of its own, its id from its end.
  def step(event)
    turn = @turns.last
    unless turn&.open
      turn = Turn.new(nil, nil, {}, true, nil)
      @turns << turn
    end
    turn.steps[event[:iteration]] ||= { content: +"", tools: [] }
  end

  def finish(event)
    turn = @turns.last
    if turn&.open
      turn.turn_id ||= event[:turn_id]
      turn.open = false
    else
      @turns << Turn.new(event[:turn_id], nil, {}, false, nil)
    end
    @state = { status: "idle", waiting: nil }
    return unless @owed && @owed == event[:turn_id]

    @reread = @owed
    @owed = nil
  end

  # The projector's re-read after a boundary: the turn it ended is owed. A
  # reset anywhere else (a Bridge reset) changes nothing here: the turn it
  # cut is re-read at its end.
  def reset
    return unless @last && TURN_ENDS.include?(@last[:type])

    @reread = @last[:turn_id]
  end
end
