# frozen_string_literal: true

require_relative "../log"

module Samagotchi
  class Worker
    module AudiencesPart
      def swap_audiences(bundle)
        require_relative "../audience_roles"
        declarations = @engine.audience_declarations.all.select { |declaration| declaration.bundle == bundle }
        registrations = declarations.map do |declaration|
          AudienceRoles.registration(declaration, @audience_env)
        rescue StandardError => e
          Log.exception(:bridge, "audience_register_failed", e, audience: declaration.name, bundle: declaration.bundle)
          raise
        end
        names_before = @audience_bundles.select { |_name, owner| owner == bundle }.keys
        before = @audiences.to_sidecar
        count = @audiences.swap(names_before, registrations)
        names_before.each { |name| @audience_bundles.delete(name) }
        registrations.each { |registration| @audience_bundles[registration.name] = bundle }
        @bridge.audiences_changed! if before != @audiences.to_sidecar
        count
      end
    end
  end
end
