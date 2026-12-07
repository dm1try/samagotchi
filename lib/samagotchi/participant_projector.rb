# frozen_string_literal: true

module Samagotchi
  # The participant audience's projector (docs/internals/audiences.md, The
  # core stages): what the fold and the stream get of what core's input
  # filter (ParticipantInput) passed, as the participant's page reads it.
  # Pure (no I/O), stateless, called from the instance's thread; core's
  # text guard, never-list and gate come after it (Bridge::AudiencePipeline).
  #
  # #event: a filtered owner event as the participant's event, symbol-keyed,
  # its type a symbol, without the owner's event_seq (the audience's log
  # numbers its own). #turn_items: a finished turn's filtered items,
  # symbol-keyed. #turn_drawing: its filtered drawings as they are.
  class ParticipantProjector
    # @param event [Hash] ParticipantInput#event's (string keys)
    # @return [Array<Hash>] what the participant gets for it
    def event(event) = [symbolized(event.except("event_seq"))]

    # @param items [Array<Hash>] ParticipantInput#turn_items' (string keys)
    # @return [Array<Hash>]
    def turn_items(items) = items.map { |item| symbolized(item) }

    # @param drawings [Hash] ParticipantInput#turn_drawing's
    # @return [Hash] {turn_id => {events:, end:}}
    def turn_drawing(drawings, _range, _items) = drawings

    private

    # Symbol keys all through; an event's own type a symbol too.
    def symbolized(value, top: true)
      case value
      when Hash
        value.to_h do |key, item|
          [key.to_sym, top && key.to_s == "type" ? item.to_s.to_sym : symbolized(item, top: false)]
        end
      when Array then value.map { |item| symbolized(item, top: false) }
      else value
      end
    end
  end
end
