# frozen_string_literal: true

require_relative "client_id"
require_relative "speaker"

module Samagotchi
  # Who queued a turn: the client that sent it (+client_id+, ClientId), the
  # input file's id (+enqueued_id+, the reply's and the events' key) and,
  # for a participant's, its +author+ ("p:<id>"; none for the owner's).
  # Engine#run_turn's, the Worker's and GuardrailWiring's. On the wire (a
  # turn's boundary events, Bridge SSE, the inbox JSON's own fields) an
  # origin stays the Hash it always was: #to_h writes it, .from reads it
  # back, so a value that crosses a boundary is turned there, once.
  TurnOrigin = Data.define(:client_id, :enqueued_id, :author) do
    def initialize(client_id: nil, enqueued_id: nil, author: nil) = super

    # An origin from what a boundary carries: a TurnOrigin as it is, a Hash
    # (symbol or string keys: an event, an SSE line, a spec) as one; nil for
    # nil, an empty Hash and anything else (no sender named).
    # @return [TurnOrigin, nil]
    def self.from(value)
      return value if value.is_a?(TurnOrigin)
      return nil unless value.is_a?(Hash)

      field = ->(key) { value.key?(key) ? value[key] : value[key.to_s] }
      origin = new(client_id: field.call(:client_id), enqueued_id: field.call(:enqueued_id), author: field.call(:author))
      origin.empty? ? nil : origin
    end

    # An origin either way: .from's, or NONE when the value names no
    # sender (nil, {}). In-process an owner's turn has NONE, never nil.
    # @return [TurnOrigin]
    def self.of(value) = from(value) || self::NONE

    # Whether it names no sender (NONE): its wire form is left out.
    def empty? = to_h.empty?

    # The wire form where a field may carry no origin: #to_h, nil for NONE
    # (an event's origin:, a hook's context).
    # @return [Hash, nil]
    def wire = empty? ? nil : to_h

    # Whether a participant queued the turn (Speaker.participant_author?: any
    # author but none or the owner's).
    def participant? = Speaker.participant_author?(author)

    # The author when a participant's (Speaker.sender_author), else nil.
    def participant_author = Speaker.sender_author(author)

    # The participant's id (Speaker.participant_id: its author without "p:"),
    # nil for the owner's.
    def participant_id = participant_author && Speaker.participant_id(participant_author)

    # What sent the turn, by its client (ClientId.origin): "client",
    # "reminder", "delegate", "participant"...
    def source = ClientId.origin(client_id)

    # Whether the owner sent the turn themselves (ClientId.owner?, and no
    # participant's author): not a schedule, an agent, or one naming no sender.
    def owner? = ClientId.owner?(client_id) && !participant?

    # Whether the owner typed it on a screen: an attached terminal or a web
    # tab. Not chi send's, a script's with no client id (web:unnamed) or a
    # restart's (web:restart).
    def typed?
      owner? && ClientId.interactive?(client_id) && ![ClientId::WEB_UNNAMED, ClientId::WEB_RESTART].include?(client_id)
    end

    # Whether a human sent the turn (ClientId.human?: a missing client is).
    def human? = ClientId.human?(client_id)

    # The wire form: only the fields set, as a turn's origin always went out.
    def to_h = super.compact
  end

  # No sender named: an owner's turn with no client, run_turn's default
  # (TurnOrigin.of).
  TurnOrigin::NONE = TurnOrigin.new
end
