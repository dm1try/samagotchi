# frozen_string_literal: true

require_relative "host_config"

module Samagotchi
  module SessionModelName
    module_function

    # A continue can follow an alias that has since been retargeted.
    def carry(session, follow_retarget: false)
      return session.model_name if session.model_typed.to_s.empty?

      parsed = HostConfig.model_ref(session.model_typed)
      return session.model_name unless parsed.alias_name && !parsed.host_conflict
      return session.model_name if !follow_retarget && parsed.ref != session.model_name

      session.model_typed
    end
  end
end
