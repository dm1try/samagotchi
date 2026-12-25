# frozen_string_literal: true

module Samagotchi
  module MemoryBundle
    # Which of a bundle dir's top-level *.md files are its memories (the
    # ones an install copies into the scope dir, docs/memory.md):
    #   - a manifest whose files: lists any: exactly those (that exist);
    #   - else (no manifest, no files: key, or files: {}): every *.md but a
    #     repo's meta files (README, CHANGELOG, LICENSE, ...), so a bundle
    #     kept in its own git repo doesn't install its README as a memory.
    # A listed file is installed whatever its name: `chi bundle build` of
    # a user's own security.md lists it, and it is a memory.
    # files: {} means "no list" rather than "no memories": shipped bundles
    # with nothing to install write it (mcp), and an external bundle that
    # left the map empty installed its *.md before this rule.
    # A symlink is never a memory (.symlinks names the ones skipped): a
    # tar, zip or git repo keeps links, and copying through one would put
    # any file the user can read (~/.ssh/..., an API key) into a memory.
    module MemoryFiles
      # A repo's meta files, by name without extension (case-insensitive).
      REPO_META = %w[readme changelog license licence contributing code_of_conduct security].freeze
      META_EXTENSIONS = %w[.md .markdown .txt].freeze

      module_function

      # @return [Array<String>] the memories' basenames, sorted
      def select(bundle_dir, manifest)
        candidates(bundle_dir, manifest).reject { |name| File.symlink?(File.join(bundle_dir, name)) }
      end

      # The memories .select leaves out because they are symlinks, sorted.
      def symlinks(bundle_dir, manifest)
        candidates(bundle_dir, manifest).select { |name| File.symlink?(File.join(bundle_dir, name)) }
      end

      # The files: entries that name no top-level *.md of the bundle (a
      # symlink is in .symlinks, not here).
      def unshipped(bundle_dir, manifest)
        listed = manifest&.files&.keys || []
        listed.reject do |name|
          path = File.join(bundle_dir, name)
          name.end_with?(".md") && !name.include?("/") && (File.symlink?(path) || File.file?(path))
        end
      end

      # The top-level *.md files the rules above pick, symlinks included.
      def candidates(bundle_dir, manifest)
        present = Dir.glob(File.join(bundle_dir, "*.md")).map { |f| File.basename(f) }.sort
        listed = manifest&.files&.keys
        return present & listed if listed && !listed.empty?

        present.reject { |name| repo_meta?(name) }
      end
      private_class_method :candidates

      # Whether +name+ is a repo's meta file: README, README.md,
      # readme.markdown, LICENSE.txt, ...
      def repo_meta?(name) = REPO_META.include?(meta_stem(name))

      # +name+ as REPO_META writes one: lowercase, without a META_EXTENSIONS
      # extension.
      def meta_stem(name)
        base = name.downcase
        base.delete_suffix(META_EXTENSIONS.find { |ext| base.end_with?(ext) }.to_s)
      end
    end
  end
end
