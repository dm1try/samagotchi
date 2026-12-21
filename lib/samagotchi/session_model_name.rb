# frozen_string_literal: true

module Samagotchi
  module SessionModelName
    module_function

    # The name a continue, delegate, Verify fresh or plugin fork carries:
    # the still-valid alias, else the saved ref. Continue may follow a retarget.
    def carry(session, follow_retarget: false)
      return session.model_name if session.model_typed.to_s.empty?

      require_relative "host_config"
      parsed = HostConfig.model_ref(session.model_typed)
      return session.model_name unless parsed.alias_name && !parsed.host_conflict
      return session.model_name if !follow_retarget && parsed.ref != session.model_name

      session.model_typed
    end

    # The saved session's current alias, if it still names its ref: model_alias
    # for the session's owner-facing summaries and snapshots.
    def self.alias_of(session)
      return nil unless session

      alias_for(session.model_typed, session.model_name)
    end

    # The typed alias when it names +ref+, else nil: Engine and
    # ModelAliasSwitch use it to identify and compare the selected aliases.
    def self.alias_for(name, ref, env: ENV, hosts: nil)
      return nil if name.to_s.empty?

      require_relative "host_config"
      parsed = HostConfig.model_ref(name, env: env, hosts: hosts)
      name if parsed.alias_name && parsed.ref == ref
    end

    # Whether a picked alias sets thinking: ModelAliasSwitch's cache question.
    def self.alias_sets_thinking?(name, env: ENV, hosts: nil)
      !alias_thinking(name, env: env, hosts: hosts).nil?
    end

    # The picked alias's own thinking level, or nil: /model and Continue use it
    # to clear the session level and explain the choice.
    def self.alias_thinking(name, env: ENV, hosts: nil)
      return nil if name.to_s.strip.empty?

      require_relative "host_config"
      parsed = HostConfig.model_ref(name, env: env, hosts: hosts)
      alias_thinking_for_ref(name, parsed, env: env, hosts: hosts)
    end

    # The thinking level from an already parsed ref (one alias pass).
    def self.alias_thinking_for_ref(name, parsed, env: ENV, hosts: nil)
      return nil unless parsed&.alias_name

      require_relative "model_settings"
      models = env.equal?(ENV) ? ModelSettings.all : ModelSettings.all(env: env)
      ModelSettings.find([name, parsed.alias_name], :thinking, models: models)&.value
    end

    # The clearing notice for /model and Continue; only /model knows whether
    # this worker's process default overrides the alias.
    def self.thinking_cleared_note(old:, name:, level:, explained: nil)
      note = "session thinking #{old} cleared: #{name} sets #{level}"
      if explained && ["--thinking", "SAMAGOTCHI_THINKING_LEVEL"].include?(explained.source)
        note += "; #{explained.label} overrides the alias"
      end
      note
    end

    module InstanceMethods
      # The session's alias for its owner-facing readers, nil without one.
      def model_alias = SessionModelName.alias_of(self)
    end
  end
end
