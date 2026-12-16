# frozen_string_literal: true

module Samagotchi
  module SessionModelName
    module_function

    # A continue can follow an alias that has since been retargeted.
    def carry(session, follow_retarget: false)
      return session.model_name if session.model_typed.to_s.empty?

      require_relative "host_config"
      parsed = HostConfig.model_ref(session.model_typed)
      return session.model_name unless parsed.alias_name && !parsed.host_conflict
      return session.model_name if !follow_retarget && parsed.ref != session.model_name

      session.model_typed
    end

    def self.alias_of(session)
      return nil unless session

      alias_for(session.model_typed, session.model_name)
    end

    def self.alias_for(name, ref, env: ENV, hosts: nil)
      return nil if name.to_s.empty?

      require_relative "host_config"
      parsed = HostConfig.model_ref(name, env: env, hosts: hosts)
      name if parsed.alias_name && parsed.ref == ref
    end

    def self.alias_sets_thinking?(name, env: ENV, hosts: nil)
      !alias_thinking(name, env: env, hosts: hosts).nil?
    end

    def self.alias_thinking(name, env: ENV, hosts: nil)
      return nil if name.to_s.strip.empty?

      require_relative "host_config"
      parsed = HostConfig.model_ref(name, env: env, hosts: hosts)
      return nil unless parsed.alias_name

      require_relative "model_settings"
      models = env.equal?(ENV) ? ModelSettings.all : ModelSettings.all(env: env)
      ModelSettings.find([name, parsed.alias_name], :thinking, models: models)&.value
    end

    def self.thinking_cleared_note(old:, name:, level:, explained: nil)
      note = "session thinking #{old} cleared: #{name} sets #{level}"
      if explained && ["--thinking", "SAMAGOTCHI_THINKING_LEVEL"].include?(explained.source)
        note += "; #{explained.label} overrides the alias"
      end
      note
    end

    module InstanceMethods
      def model_alias = SessionModelName.alias_of(self)
    end
  end
end
