# frozen_string_literal: true

require_relative "bridge/audiences"
require_relative "participant_fold"
require_relative "participant_input"
require_relative "participant_projector"
require_relative "audience_view_store"
require_relative "web/participant_view"

module Samagotchi
  # The participant audience (docs/internals/audiences.md, docs/internals/
  # participants.md "The participant audience (worker)"): each active
  # participant's own copy of the session from the worker's Bridge, one
  # instance per grant id. Core's input filter is ParticipantInput (what the
  # participant may read of the owner's events, a turn's messages and
  # drawing lines, the turn state at an attach); its projector is
  # ParticipantProjector over that, its fold ParticipantFold; core's text
  # guard, never-list and gate come after (Bridge::AudiencePipeline).
  # Everything here runs on the instance's thread (Bridge::Audience) behind
  # its poison, or (the factories, #active) is a constructor or a
  # stat-cached read: nothing of it on the owner's turn thread or under the
  # owner's lock. The Worker registers it (Worker#audiences).
  module ParticipantAudience
    NAME = "participant"
    VERSION = 1
    # An opaque role (Web::Roles::BY_NAME's key); P1 resolves no privilege.
    ROLE = :participant
    # A grant id (Grants::ID_RE, not required here: it brings Grants).
    VIEWER_RE = /\Ap_[0-9a-f]{8}\z/
    # What the gate lets into its log: ParticipantView's events, never the
    # writer's frames.
    OUTPUTS = (Web::ParticipantView::EVENTS.keys - %w[snapshot reset]).freeze
    # The owner events its feed takes: its outputs' sources and the answer's
    # display (a settle owed to it).
    INTEREST = (OUTPUTS + %w[answer_display]).freeze

    module_function

    # @param watch [ParticipantsWatch] the worker's own (its #active ids)
    # @param cwd [String, nil] the session's folder
    # @param secrets [#call] -> [String] the owner's literals (chi web's token
    #   and loopback cookie)
    # @param session_dir [#call] -> the session's folder of files (its
    #   analytics' turn records; each viewer's view on disk,
    #   AudienceViewStore, written after the backfill and each settle)
    # @param first_turn_id [#call] -> a delegate child's first turn id, nil
    #   for any other session
    # @return [Bridge::Audiences::Registration]
    def registration(watch:, cwd:, secrets:, session_dir:, first_turn_id: -> {})
      Bridge::Audiences::Registration.new(
        name: NAME, version: VERSION, per_viewer: true, role: ROLE, interest: INTEREST, outputs: OUTPUTS,
        viewers: -> { watch.active.map { |row| row[:id] } },
        active: ->(viewer) { watch.active.any? { |row| row[:id] == viewer } },
        viewer_valid: ->(viewer) { VIEWER_RE.match?(viewer.to_s) },
        filter: lambda { |viewer|
          ParticipantInput.new(viewer: -> { ParticipantInput.viewer(viewer, cwd: cwd, secrets: secrets) }, cwd: cwd,
                               session_dir: session_dir, first_turn_id: first_turn_id)
        },
        projector: ->(_viewer) { ParticipantProjector.new },
        fold: -> { ParticipantFold.new },
        # ParticipantInput#seed's value, as the fold takes it.
        seed: ->(_viewer, value) { value },
        secrets: secrets, persist: ->(viewer, items, drawings) { AudienceViewStore.write(session_dir.call, NAME, viewer, items: items, drawings: drawings) },
        holds_worker: true, cwd: cwd
      )
    end
  end
end
