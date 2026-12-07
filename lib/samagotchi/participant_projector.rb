# frozen_string_literal: true

require_relative "redact"
require_relative "web/participant_view"

module Samagotchi
  # What one participant sees of the owner's events, as events (the
  # participant audience's projector; docs/internals/participants.md, What
  # a participant sees): pure (no I/O, no plugin), its state its own, one
  # per audience instance (ParticipantAudience), called from its thread.
  #
  # #event takes the owner's next event (string keys from the stream's
  # JSON, or symbols) and returns the events the participant gets for it,
  # symbol-keyed, without the owner's event_seq (#state keeps the last as
  # +source_seq+). Each event is rebuilt by Web::ParticipantView.event (the
  # allowlist: named fields, Redact). The reply's text goes on as it came:
  # core's text guard after it (Bridge::AudienceTextGuard) holds it by whole
  # lines and withholds a private key block, whatever a projector made of it.
  #
  # #turn_items is one finished turn's conversation items (Web::ParticipantView
  # .messages), the replies' text as it came (the text guard's too).
  class ParticipantProjector
    # The enqueued ids of the viewer's own turns: those whose
    # :turn_enqueued this projector sent them as theirs, and any +known+
    # names (chi web's record of who sent a turn, ParticipantAccess#own_turn?).
    class OwnEnqueued
      MAX_IDS = 1000

      def initialize(known)
        @known = known
        @ids = []
      end

      def add(id)
        @ids << id
        @ids.shift while @ids.size > MAX_IDS
      end

      def include?(id) = @ids.include?(id) || (!@known.nil? && @known.call(id) == true)
    end

    # @param viewer [Redact::Viewer] whose view (their author, the
    #   session's folder, the owner's secrets)
    # @param own_enqueued [#call, nil] (enqueued_id) -> whether the viewer
    #   sent that turn, for one this projector didn't see queued
    def initialize(viewer, own_enqueued: nil)
      @viewer = viewer
      @own = OwnEnqueued.new(own_enqueued)
      @source_seq = nil
    end

    # @param event [Hash] the owner's next event
    # @return [Array<Hash>] what the participant gets for it, in order
    def event(event)
      return [] unless event.is_a?(Hash)

      seq = Web::ParticipantView.field(event, :event_seq)
      @source_seq = seq if seq.is_a?(Integer)
      shown = Web::ParticipantView.event(event, @viewer, own_enqueued: @own) or return []
      @own.add(shown["enqueued_id"]) if shown["type"] == "turn_enqueued" && shown["enqueued_id"]
      [out(shown)]
    end

    # One finished turn's conversation items as the participant sees them
    # (Web::ParticipantView.messages over the turn's display messages: its
    # prompt, its replies with their tool rows), symbol-keyed.
    # @param messages [Array<Hash>] the turn's display messages
    #   (App#messages_for_display with parts: true)
    # @param automatic [#include?] ids of turns no person sent
    # @return [Array<Hash>]
    def turn_items(messages, automatic: [])
      Web::ParticipantView.messages(messages, @viewer, automatic: automatic).map { |item| symbolized(item) }
    end

    # The projector's state as a value: the last owner event_seq it saw.
    def state = { source_seq: @source_seq }

    private

    # +shown+ (ParticipantView's, string keys) as an output event:
    # symbol-keyed, its type a symbol, the owner's event_seq taken out.
    def out(shown) = symbolized(shown.except("event_seq"))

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
