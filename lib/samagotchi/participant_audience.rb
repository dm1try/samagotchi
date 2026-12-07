# frozen_string_literal: true

require_relative "bridge/audiences"
require_relative "bridge/audience_contract"
require_relative "audience_roles"
require_relative "plugin/api"
require_relative "plugin/loader"
require_relative "participant_fold"
require_relative "participant_input"
require_relative "participant_projector"
require_relative "audience_view_store"
require_relative "web/participant_view"

module Samagotchi
  # The participant audience (docs/internals/audiences.md, docs/internals/
  # participants.md "The participant audience (worker)"): each active
  # participant's own copy of the session from the worker's Bridge, one
  # instance per grant id. It registers through the plugin seam
  # (chi.audience) as the participants bundle will (#register is that
  # bundle's plugin body; its files are still core's): its projector is
  # ParticipantProjector, its fold ParticipantFold, its seed the input
  # filter's. Everything else is core's for the participant role
  # (AudienceRoles: the grants it serves, the input filter ParticipantInput,
  # the view on disk), and so are the text guard, never-list and gate after
  # it (Bridge::AudiencePipeline). Everything here runs on the instance's
  # thread (Bridge::Audience) behind its poison, or (the factories) is a
  # constructor: nothing of it on the owner's turn thread or under the
  # owner's lock. The Worker registers it (Worker#audiences) when no loaded
  # bundle declared it.
  module ParticipantAudience
    NAME = "participant"
    # The bundle it registers as (P5.3 moves it there).
    BUNDLE = "participants"
    # The role that reads it: core's (Web::AudienceRef::BY_ROLE).
    ROLE = :participant
    # A grant id (Grants::ID_RE): core's who-field (AudienceRoles).
    VIEWER_RE = AudienceRoles::PARTICIPANT_VIEWER
    # What it emits: ParticipantView's events, never the writer's frames
    # (all of the contract's outputs today).
    OUTPUTS = (Web::ParticipantView::EVENTS.keys - %w[snapshot reset]).freeze
    # The owner events its feed takes: its outputs' sources and the answer's
    # display (a settle owed to it).
    INTEREST = (OUTPUTS + %w[answer_display]).freeze

    module_function

    # What the participants bundle's plugin registers (chi: a Plugin::Api).
    def register(chi)
      chi.audience(NAME, contract: Bridge::AudienceContract::VERSION, interest: INTEREST, outputs: OUTPUTS,
                         projector: ->(_viewer) { ParticipantProjector.new }, fold: -> { ParticipantFold.new },
                         # ParticipantInput#seed's value, as the fold takes it.
                         seed: ->(_viewer, value) { value })
    end

    # Its declaration, made through chi.audience (#register) as a bundle's.
    # @return [Bridge::AudienceContract::Declaration]
    def declaration
      declared = Bridge::AudienceContract::Declared.new
      api = Plugin::Api.new(bundle: BUNDLE, label: "core (bundle #{BUNDLE})", registries: Plugin::Registries.new(audiences: declared))
      register(api)
      api.commit!
      declared.fetch(NAME)
    end

    # Its registration with core's who-fields (AudienceRoles.registration).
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
      AudienceRoles.registration(declaration, AudienceRoles::Env.new(watch: watch, cwd: cwd, secrets: secrets,
                                                                     session_dir: session_dir, first_turn_id: first_turn_id))
    end
  end
end
