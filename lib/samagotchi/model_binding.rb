# frozen_string_literal: true

require_relative "effective_model"
require_relative "model_overlay"
require_relative "model_profile"
require_relative "served_ref"

module Samagotchi
  # An Engine's model choice (ModelChoice: the model as given and as typed)
  # and the prompt profile resolved for it, under one mutex; the counterpart
  # of ToolkitBinding. The memory overlay keys follow the choice
  # (#sync_model_key!), which each turn's TurnContext takes.
  #
  # The choice changes in one assignment under the mutex (#switch!), so a
  # reader on another thread sees the old pair or the new one. A resolution
  # is kept and applied only for the choice it was resolved for, by
  # identity (#store_profile: a /stats on a Bridge thread probing while
  # /model runs keeps nothing). Nothing else takes the mutex.
  #
  # What it needs from the Engine comes through lookups, called at use; the
  # Engine forwards each method here.
  class ModelBinding
    # @param choice         [ModelChoice] the starting model
    # @param given_profile  [ModelProfile, nil] a caller's profile (until a switch)
    # @param registry       [HostRegistry]
    # @param kernel         [#call] → KernelLoop
    # @param prompt_builder [#call] → SystemPrompt, nil while the Engine is built
    # @param bare_name      [#call] (ref) → the model id sent for +ref+
    def initialize(choice:, given_profile:, registry:, kernel:, prompt_builder:, bare_name:)
      @choice = choice
      @given_profile = given_profile
      @registry = registry
      @kernel = kernel
      @prompt_builder = prompt_builder
      @bare_name = bare_name
      # Guards the model choice and the profile cached for it (#store_profile).
      @mutex = Mutex.new
      # [choice, resolution]: the resolution kept, with the choice it is for.
      @resolution = nil
      @model_key = nil
      @fallback_model_key = nil
      # A served choice starts on the id known now (no request): what the
      # overlay key and notes key with until the first turn start lists.
      @pin = [choice, registry.cached_served_id(choice.name)]
    end

    # @return [ModelChoice] the model turns run on now
    attr_reader :choice

    # @return [ModelProfile, nil] the profile given to the Engine, nil after a switch
    attr_reader :given_profile

    # The effective model's key (ModelOverlay.key_for its bare name), and
    # the typed name's when that differs (#sync_model_key!).
    # @return [String, nil]
    attr_reader :model_key, :fallback_model_key

    # The id a served choice (main:served) runs on: the one the last turn
    # start listed (#follow!), seeded at start and by a switch with the id
    # known then (#pin_served!); nil for any other model, or while nothing
    # is known. Every read of the effective model passes it
    # (EffectiveModel.of's served_id:), so one turn sees one id even when a
    # side ask re-lists the host meanwhile.
    # @return [String, nil]
    def served_id = served_id_for(@choice)

    # Moves to +choice+ (Engine#switch_model!): the given profile, the kept
    # resolution and the served pin go with the old one.
    def switch!(choice)
      @mutex.synchronize do
        # One assignment: a reader on another thread sees the old pair or the new one.
        @choice = choice
        # A profile given to .new was for the starting model.
        @given_profile = nil
        @resolution = nil
        @pin = nil
      end
    end

    # A served choice's host now serves +id+ (Engine#follow_served!): a new
    # choice object of the same name and typed name, so the profile kept by
    # identity is dropped, pinned to +id+. Unlike #switch!, a given profile
    # (--profile) stays: nobody typed /model.
    def follow!(id)
      @mutex.synchronize do
        @choice = ModelChoice.new(name: @choice.name, typed: @choice.typed)
        @resolution = nil
        @pin = [@choice, id]
      end
    end

    # Pins the served choice to +id+ without the resets (the id a start or a
    # switch keyed with; nil while nothing was known).
    def pin_served!(id)
      @mutex.synchronize { @pin = [@choice, id] }
    end

    # The pin for +choice+: the binding's when it was set for that choice.
    # The pin and its choice are one value (one read, no lock: the profile's
    # apply runs under the mutex and may read the model).
    def served_id_for(choice)
      choice_pinned, id = @pin
      choice_pinned.equal?(choice) ? id : nil
    end

    # Which profile the effective model gets and where that came from
    # (ModelProfile.resolve: --profile/env, models:, hosts.<name>.profile,
    # the server's chat template, the name, qwen36). Resolved on first need
    # and kept, so the system prompt and the server's KV prefix stay stable;
    # #switch! starts over, and a failed server probe is retried before
    # the next turn (#refresh_profile!). The kernel follows each resolution.
    # Kept with the model choice it was resolved for: one that finishes
    # after a switch is neither kept nor applied (#store_profile).
    # @return [ModelProfile::Resolution]
    def profile_resolution
      choice = @choice
      cached = @resolution
      return cached.last if cached&.first.equal?(choice)

      store_profile(choice, resolve_profile(choice))
    end

    # +choice+'s profile (ModelProfile.resolve; may probe /props), or the
    # one given to .new.
    def resolve_profile(choice)
      given = @given_profile
      return ModelProfile::Resolution.new(profile: given, source: :given, detail: nil, retry: false) if given

      EffectiveModel.of(@registry, choice, served_id: served_id_for(choice)).profile_resolution
    end

    # Keeps +resolution+ as +choice+'s and applies it, unless the model
    # switched while it was resolved (a /stats on a Bridge thread probing
    # as a /model ran): then it is only returned, and the new model's is
    # resolved on its first need.
    # @return [ModelProfile::Resolution]
    def store_profile(choice, resolution)
      @mutex.synchronize do
        return resolution unless @choice.equal?(choice)

        apply_profile(resolution)
        @resolution = [choice, resolution]
      end
      resolution
    end

    # Everything that holds a profile follows the resolution: the kernel's
    # prompt format and parser, and the system prompts built for the old one.
    def apply_profile(resolution)
      kept = @resolution&.last
      @prompt_builder.call&.reset! if kept && kept.profile.name != resolution.profile.name
      @kernel.call.use_profile!(resolution)
      resolution
    end

    # Before a turn: resolve now if nothing has yet, or again if the last
    # server probe failed (unreachable, or 503 while loading a model). A
    # profile that changes here drops the cached system prompts.
    def refresh_profile!
      choice, kept = @resolution
      return profile_resolution unless choice.equal?(@choice) && kept.retry?

      store_profile(choice, resolve_profile(choice))
    end

    # The memory overlay key follows the model sent (ModelOverlay.key_for
    # its id). A model typed as an alias used to key overlays by the alias
    # (before aliases were applied there): that key is read when the
    # target's overlay is missing. A turn takes both in its TurnContext
    # (Engine#generate): memory_read and the gate read them there.
    def sync_model_key!
      choice = @choice
      @model_key = ModelOverlay.key_for(@bare_name.call(choice.name))
      typed = @registry.parse_qualified_model(choice.typed).last
      # A typed `served` keyed nothing: the id it resolves to is the key.
      typed_key = ServedRef.word?(typed) ? nil : ModelOverlay.key_for(typed)
      @fallback_model_key = typed_key == @model_key ? nil : typed_key
    end
  end
end
