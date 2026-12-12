# frozen_string_literal: true

require "yaml"
require_relative "loader"
require_relative "../bundle_manifest"
require_relative "../installed_bundles"
require_relative "../memory_bundle/source_files"
require_relative "../version"

module Samagotchi
  module Plugin
    # A bundle folder's plugin read for a trial (hot reload B, /reload NAME
    # --from PATH): the files its manifest.yml names now, read once with
    # the install's checks (MemoryBundle::SourceFiles), the hash taken from
    # the bytes (the manifest's sha lines are a working folder's, stale).
    # Read in this order, each refusal before any byte of the plugin is
    # read: the folder and its manifest.yml (the tolerant reader: a bad key
    # elsewhere does not refuse a plugin trial), its name (NAME's), not the
    # installed copy itself, a plugin: in it, no required: true in it, its
    # requires_chi. Only the plugin's code is tried: the other keys that
    # differ from the installed manifest are named (#differs), not loaded.
    module TrialFolder
      # The folder read: its +source+ (Source) and the top-level manifest
      # keys that differ from the installed manifest.yml (+differs+, sorted).
      Read = Data.define(:source, :differs)

      # Why the folder isn't tried. +kind+: :no_folder, :no_manifest,
      # :manifest (it doesn't read: +detail+ why), :other_bundle (+detail+
      # its name), :installed_copy, :no_plugin, :guard, :too_new and :files
      # (+detail+ the refusal's words); +path+ the full path looked at.
      Refusal = Data.define(:kind, :path, :detail) do
        def initialize(kind:, path:, detail: nil) = super
      end

      # The manifest keys a trial reads itself: never named as differing.
      READ_KEYS = %w[name version description plugin requires_chi requires_chi_next].freeze

      module_function

      # @param bundle [String] NAME
      # @param path [String] the folder, full (ReloadCommand::Line.expand)
      # @param record [InstalledBundles::Record, nil] NAME's installed
      #   record; nil for a test bundle (plan J1): no installed copy to tell
      #   apart, and #differs names every key the manifest has that it does
      #   not load
      # @return [Read, Refusal]
      def read(bundle, path, record)
        return Refusal.new(kind: :no_folder, path: path) unless File.directory?(path)

        manifest_path = File.join(path, "manifest.yml")
        return Refusal.new(kind: :no_manifest, path: manifest_path) unless File.file?(manifest_path)

        manifest, problems = begin
          BundleManifest.tolerant(path: manifest_path)
        rescue BundleManifest::ValidationError, SystemCallError => e
          return Refusal.new(kind: :manifest, path: manifest_path, detail: e.message.lines.first.to_s.strip)
        end
        refusal = manifest_refusal(bundle, path, manifest_path, manifest, problems, record)
        return refusal if refusal

        entries = begin
          MemoryBundle::SourceFiles.plugin_entries(path, manifest)
        rescue MemoryBundle::SourceFiles::Refused => e
          return Refusal.new(kind: :files, path: path, detail: e.linked ? "#{e.message} (not tried)" : e.message)
        end
        Read.new(source: Source.read(entries), differs: differs(manifest_path, record, problems))
      end

      # The manifest's own refusals, in order, nil when it may be tried.
      def manifest_refusal(bundle, path, manifest_path, manifest, problems, record)
        bad = (problems.keys & %w[name plugin requires_chi]).first
        return Refusal.new(kind: :manifest, path: manifest_path, detail: "#{bad}: #{problems[bad]}") if bad
        return Refusal.new(kind: :other_bundle, path: path, detail: manifest.name) unless manifest.name == bundle
        return Refusal.new(kind: :installed_copy, path: path) if installed_copy?(path, record)
        return Refusal.new(kind: :no_plugin, path: manifest_path) unless manifest.plugin
        return Refusal.new(kind: :guard, path: manifest_path) if manifest.plugin[:required] == true

        failure = BundleManifest.requires_chi_failure(manifest.requires_chi, Samagotchi::VERSION)
        Refusal.new(kind: :too_new, path: manifest_path, detail: failure) if failure
      end

      # Whether +path+ is the installed bundle's own folder (or in it): a
      # --dev install's installed place holds links into the user's folder,
      # which is the one to try.
      def installed_copy?(path, record)
        dir = record&.dir or return false
        real = File.realpath(path)
        installed = File.realpath(dir)
        real == installed || real.start_with?("#{installed}/")
      rescue SystemCallError
        false
      end

      # The top-level keys whose value differs between the folder's
      # manifest.yml and the installed one (rules, scripts, memories,
      # settings…), and the ones the tolerant reader had a problem with. An
      # empty value (files: {}) counts as no key.
      def differs(manifest_path, record, problems)
        mine = filled(raw(manifest_path))
        theirs = record&.kept_manifest_path ? filled(raw(record.kept_manifest_path)) : {}
        keys = (mine.keys | theirs.keys) - READ_KEYS
        (keys.reject { |key| mine[key] == theirs[key] } | problems.keys).sort
      end

      def raw(path)
        data = YAML.safe_load_file(path, permitted_classes: [], aliases: false)
        data.is_a?(Hash) ? data.transform_keys(&:to_s) : {}
      rescue StandardError # degrade-ok: a manifest that doesn't read differs in nothing we can name
        {}
      end

      def filled(manifest)
        manifest.reject { |_key, value| value.nil? || (value.respond_to?(:empty?) && value.empty?) }
      end
    end
  end
end
