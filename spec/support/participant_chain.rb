# frozen_string_literal: true

require "samagotchi/participant_input"
require_relative "participants_bundle"
require "samagotchi/bridge/audience_pipeline"
require "samagotchi/bridge/audience_text_guard"

# The participant audience's stages before the never-list and the gate as
# one object, with the calls the specs of a participant's stream and turns
# make (docs/internals/audiences.md, The core stages): core's input filter
# (ParticipantInput), the participants bundle's projector, then core's text guard
# (Bridge::AudienceTextGuard), through Bridge::AudiencePipeline.
class ParticipantChain
  # @param viewer [Samagotchi::Redact::Viewer]
  # @param own_enqueued [Array<String>] the viewer's queued turns as the
  #   attach's turn state names them (ParticipantInput#seed)
  # @param blind [Boolean] the guard starts blind (an audience's always does)
  def initialize(viewer, own_enqueued: [], blind: true)
    @input = Samagotchi::ParticipantInput.new(viewer: -> { viewer }, cwd: viewer.cwd, session_dir: -> {})
    @input.seed({ "queued" => own_enqueued.map { |id| { "enqueued_id" => id, "author" => viewer.author } } }) if own_enqueued.any?
    @projector = ParticipantsBundle.projector_class.new
    @guard = Samagotchi::Bridge::AudienceTextGuard.new(viewer: -> { viewer }, blind: blind)
    @pipeline = Samagotchi::Bridge::AudiencePipeline.new(filter: @input, projector: @projector, guard: @guard)
  end

  def event(event) = @pipeline.event(event)

  # One finished turn's items from its display messages.
  def turn_items(shown, automatic: []) = @guard.items(@projector.turn_items(@input.items(shown, automatic: automatic)))

  def state = @guard.state
end
