# frozen_string_literal: true

require "yaml"
require_relative "../bundle_manifest"

module Samagotchi
  module MemoryBundle
    # One exact version of a bundle that lives in its own git repo: where it
    # is, and what must come out of there (docs/bundle-authoring-repo.md).
    #   name    the bundle's name, as its manifest says it
    #   repo    the repo's https:// address (file:// for a local one)
    #   tag     v + the manifest's version: v0.2.1
    #   commit  the full sha the tag points at
    #   digest  sha256:<hex> over the bundle's files (Pin::Files.digest)
    # Pin::Fetch gets a pin's files and checks them, or makes a new pin.
    Pin = Data.define(:name, :repo, :tag, :commit, :digest)

    class Pin
      # A pin that doesn't read, or whose repo doesn't give what it says.
      class Error < StandardError; end

      # Each field's shape, and that shape in words.
      SHAPES = {
        name: [BundleManifest::BUNDLE_NAME, "a bundle name (letters, digits, - and _)"],
        repo: [%r{\A(?:https|file)://[!-"$-~]+\z}, "an https:// address in plain ASCII, without a #ref"],
        tag: [/\Av\d+\.\d+\.\d+\z/, "v and a version, like v0.2.1"],
        commit: [/\A[0-9a-f]{40}\z/, "a full commit sha (40 hex digits)"],
        digest: [/\Asha256:[0-9a-f]{64}\z/, "sha256: and 64 hex digits"]
      }.freeze

      # @param hash [Hash{String => String}] the five fields; other keys are ignored
      # @raise [Error] naming the field that is missing or malformed
      def self.read(hash) = new(**members.to_h { |field| [field, check(field, hash[field.to_s])] })

      # @return [String] +value+, when it is a good +field+
      # @raise [Error]
      def self.check(field, value)
        shape, words = SHAPES.fetch(field)
        raise Error, "the pin has no #{field}: it is #{words}" if value.nil? || value == ""
        raise Error, "the pin's #{field} #{value.inspect} is not #{words}" unless value.is_a?(String) && value.valid_encoding? && value.match?(shape)

        value
      end

      # What a pinned bundle may ask of chi: only a released one. So no
      # requires_chi_next (that marker is for bundles inside chi's own repo),
      # and a requires_chi that chi +version+ meets.
      # @param dir [String] the bundle's folder
      # @raise [Error]
      def self.check_requires_chi(dir, version)
        manifest = BundleManifest.read(dir: dir)
        if YAML.load_file(File.join(dir, "manifest.yml")).key?("requires_chi_next")
          raise Error, "#{manifest.name}: requires_chi_next is only for bundles inside chi's repo: " \
                       "wait for the chi release it needs, and name that one in requires_chi"
        end

        failure = BundleManifest.requires_chi_failure(manifest.requires_chi, version)
        raise Error, "#{manifest.name} #{manifest.version}: #{failure}" if failure
      rescue BundleManifest::ValidationError => e
        raise Error, e.message
      end

      # The fields under string keys, as .read takes them.
      def to_h = super.transform_keys(&:to_s)
    end
  end
end
