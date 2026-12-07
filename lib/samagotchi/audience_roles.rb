# frozen_string_literal: true

require_relative "web/principal"

module Samagotchi
  # Core's side of a bundle's audience (chi.audience; docs/internals/
  # audiences.md, The plugin seam): which role reads it and everything about
  # who and how safely, so a bundle gives only how the audience's copy looks
  # (its projector, fold and seed: Bridge::AudienceContract::Declaration).
  #
  # The role is core's: an audience's name is the one a role reads
  # (Web::AudienceRef::BY_ROLE), never a bundle's claim, and a role with no
  # core input filter (FILTERS) can't have one (its projector would get the
  # owner's raw events). A role's who-fields (viewers, active, viewer_valid,
  # persist, holds_worker) and its input filter are built here
  # (#registration) from what the worker gives (Env); the secrets, the
  # session's folder and core's text guard, never-list and gate are the
  # same for every audience (Bridge::AudiencePipeline).
  module AudienceRoles
    # What a worker (or the testing kit) gives a role's registration: +watch+
    # the role's viewers (#active: [{id:}], ParticipantsWatch for
    # participants), +cwd+ the session's folder, +secrets+ -> [String] (the
    # owner's literals), +session_dir+ -> the session's folder of files,
    # +first_turn_id+ -> a delegate child's first turn id (nil otherwise).
    Env = Data.define(:watch, :cwd, :secrets, :session_dir, :first_turn_id) do
      def initialize(watch:, cwd:, secrets:, session_dir:, first_turn_id: -> {})
        super
      end
    end

    # The roles with a core input filter: only these can have an audience.
    FILTERS = %i[participant].freeze
    # A participant's viewer key: their grant's id (Grants::ID_RE, not
    # required here: it brings Grants).
    PARTICIPANT_VIEWER = /\Ap_[0-9a-f]{8}\z/

    module_function

    # The role that reads the audience +name+ (Web::AudienceRef::BY_ROLE).
    # @return [Symbol]
    # @raise [ArgumentError] (naming +bundle+) no role reads it, or its role
    #   has no core input filter
    def role_for!(name, bundle:)
      role = Web::AudienceRef::BY_ROLE.key(name.to_s)
      unless role
        raise ArgumentError, "audience #{name} (bundle #{bundle}): no role reads it " \
                             "(roles read #{Web::AudienceRef::BY_ROLE.values.inspect}; core maps them)"
      end
      unless FILTERS.include?(role.to_sym)
        raise ArgumentError, "audience #{name} (bundle #{bundle}): role #{role} has no core input filter"
      end

      role.to_sym
    end

    # A declared audience as the Bridge registers it: the bundle's
    # projector, fold and seed, core's who-fields and input filter for its
    # role.
    # @param declaration [Bridge::AudienceContract::Declaration]
    # @param env [Env]
    # @return [Bridge::Audiences::Registration]
    def registration(declaration, env)
      require_relative "bridge/audiences"
      Bridge::Audiences::Registration.new(
        name: declaration.name, version: declaration.contract, role: declaration.role,
        interest: declaration.interest, outputs: declaration.outputs,
        projector: declaration.projector, fold: declaration.fold, seed: declaration.seed,
        secrets: env.secrets, cwd: env.cwd, **who(declaration, env)
      )
    end

    # The role's who-fields and input filter.
    def who(declaration, env)
      case declaration.role
      when :participant then participant(declaration.name, env)
      else raise ArgumentError, "audience #{declaration.name}: role #{declaration.role} has no core input filter"
      end
    end

    # A participant's: one instance per grant id, the session's active
    # grants (+env.watch+), ParticipantInput in front, their view on disk
    # (AudienceViewStore), counted as the owner's streams are.
    def participant(name, env)
      require_relative "participant_input"
      require_relative "audience_view_store"
      watch = env.watch
      cwd = env.cwd
      secrets = env.secrets
      session_dir = env.session_dir
      first_turn_id = env.first_turn_id
      {
        per_viewer: true, holds_worker: true,
        viewers: -> { watch.active.map { |row| row[:id] } },
        active: ->(viewer) { watch.active.any? { |row| row[:id] == viewer } },
        viewer_valid: ->(viewer) { PARTICIPANT_VIEWER.match?(viewer.to_s) },
        filter: lambda { |viewer|
          ParticipantInput.new(viewer: -> { ParticipantInput.viewer(viewer, cwd: cwd, secrets: secrets) }, cwd: cwd,
                               session_dir: session_dir, first_turn_id: first_turn_id)
        },
        persist: lambda { |viewer, items, drawings|
          AudienceViewStore.write(session_dir.call, name, viewer, items: items, drawings: drawings)
        }
      }
    end
  end
end
