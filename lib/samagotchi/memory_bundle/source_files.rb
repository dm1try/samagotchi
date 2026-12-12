# frozen_string_literal: true

require_relative "../bundle_manifest"

module Samagotchi
  module MemoryBundle
    # A bundle source folder's own files, checked the one way: the install
    # (AssetInstaller) and a plugin trial from a working folder (hot reload
    # B) read the plugin's files through here, so a trial refuses what an
    # install refuses, in the same words. A file that is a link, or that
    # resolves outside the folder, is refused (#linked?); a file the
    # manifest names that isn't there is refused too. Nothing is read: the
    # caller reads the paths (Plugin::Source.read takes #plugin_entries).
    module SourceFiles
      # A file the manifest names is missing or a link, in words both
      # readers share; each caller adds its own ending for a link
      # (+linked+): the install's "(not installed)" (AssetInstaller raises
      # them as Installer::InstallError), a trial's "(not tried)".
      class Refused < StandardError
        attr_reader :linked

        def initialize(message = nil, linked: false)
          super(message)
          @linked = linked
        end
      end

      module_function

      # Whether the bundle file +src+ reads through a symlink: it is one, or
      # it (or its dir, hooks/ say) resolves outside +bundle_dir+. A tar,
      # zip or git repo keeps links; copying through one would install any
      # file the user can read. MemoryFiles skips linked memories the same
      # way. ShippedUpdate's plan reads it too.
      def linked?(src, bundle_dir)
        return true if File.symlink?(src)

        root = File.realpath(bundle_dir)
        !File.realpath(src).start_with?("#{root}/")
      rescue SystemCallError
        true
      end

      # The manifest's plugin file in +bundle_dir+, checked; nil without one.
      # @param manifest [BundleManifest, nil]
      # @raise [Refused]
      def plugin_file(bundle_dir, manifest)
        plugin = manifest&.plugin
        return unless plugin

        src = File.join(bundle_dir, plugin[:file])
        raise Refused, "the manifest names plugin #{plugin[:file]}, which the bundle doesn't have" unless File.file?(src)
        raise Refused.new("plugin #{plugin[:file]} is a symlink", linked: true) if linked?(src, bundle_dir)

        src
      end

      # The manifest's plugin parts in +bundle_dir+, checked, in load order.
      # @return [Hash{String => String}] part name => the source file
      # @raise [Refused]
      def plugin_parts(bundle_dir, manifest)
        (manifest&.plugin_parts || {}).keys.to_h do |part|
          part = part.to_s
          src = File.join(bundle_dir, part)
          raise Refused, BundleManifest.missing_part(part) unless File.file?(src)
          raise Refused.new("plugin part #{part} is a symlink", linked: true) if linked?(src, bundle_dir)

          [part, src]
        end
      end

      # Every file of the plugin, checked (the plugin file first, then the
      # parts: the install's order of refusals), as [name, path] in load
      # order (the parts, then the file): what Plugin::Source.read takes.
      # [] without a plugin.
      # @return [Array<Array(String, String)>]
      # @raise [Refused]
      def plugin_entries(bundle_dir, manifest)
        file = plugin_file(bundle_dir, manifest) or return []

        plugin_parts(bundle_dir, manifest).to_a + [[manifest.plugin[:file].to_s, file]]
      end
    end
  end
end
