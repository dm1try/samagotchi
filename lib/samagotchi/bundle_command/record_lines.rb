# frozen_string_literal: true

require_relative "../installed_bundles"
require_relative "../memory_bundle/manifest_standing"

module Samagotchi
  class BundleCommand
    # What `chi bundle` says of one installed bundle's record: a manifest.json
    # that doesn't read (#manifest_unreadable?), and status' and list's words.
    # The including class sets @stderr.
    module RecordLines
      private

      # Whether +name+'s manifest.json can't be read, said in one line with
      # the way out: with the file gone the bundle installs over what is
      # there, an edited memory kept.
      # @return [Boolean] refused
      def manifest_unreadable?(name)
        dir = Samagotchi::InstalledBundles::Dir.new(name: name)
        dir.record
        false
      rescue *Samagotchi::InstalledBundles::UNREADABLE => e
        @stderr.puts "bundle #{name}: its manifest.json can't be read (#{e.message.scrub.split.join(" ")}); " \
                     "delete #{File.join(dir.bundle_dir, "manifest.json")} and install the bundle again"
        true
      end

      # "Manifest: [kept]", or "[from the install record]", and what its case
      # says (MemoryBundle::ManifestStanding).
      def manifest_line(record)
        standing = Samagotchi::MemoryBundle::ManifestStanding
        ["Manifest:", standing.label(record), standing.status_line(record)].compact.join(" ")
      end

      # " dev → /path (missing)" when a dev install's source isn't there, else "".
      def dev_label(record)
        return "" unless record.dev

        " dev → #{record.source}#{" (missing)" unless File.directory?(record.source)}"
      end

      # "team (unknown)" for a scope this chi can't resolve (Status#bundle_status).
      def status_scope(st) = st.scope_error ? "#{st.scope} (unknown)" : st.scope
    end
  end
end
