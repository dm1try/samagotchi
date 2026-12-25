# frozen_string_literal: true

require "digest"
require_relative "../../bundle_manifest"
require_relative "../../installed_bundles/file_digest"
require_relative "../memory_files"
require_relative "../pin"

module Samagotchi
  module MemoryBundle
    class Pin
      # Which files of a folder are the bundle, and one digest over them. The
      # folder is a checkout of the bundle's repo, or a copy of its files: a
      # copy gives the same digest.
      #
      # Everything is the bundle but paths with a part that starts with a dot
      # and, at the top, the files a repo has for its own sake (a README, a
      # Gemfile). A LICENSE is the bundle's. A file under the manifest's files:
      # always is, whatever its name (MemoryFiles has the same rule).
      module Files
        REPO_DOCS = (MemoryFiles::REPO_META - %w[license licence] + %w[agents claude]).freeze
        REPO_CODE = %w[Gemfile Gemfile.lock Rakefile].freeze

        module_function

        # @return [Array(Array<String>, Array<String>)] the bundle's paths and
        #   the left-out ones, relative to +dir+, each sorted by bytes
        # @raise [Pin::Error] a link or another special file, a path that isn't
        #   ASCII, tests in test/, no readable manifest, one that lists a file
        #   the folder doesn't have
        def split(dir)
          paths = walk(dir).sort
          named = BundleManifest.read(dir: dir).files.keys
          if (missing = (named - paths).first)
            raise Error, "#{File.basename(dir)}/manifest.yml names #{missing}, which isn't there"
          end

          files, left_out = paths.partition { |path| named.include?(path) || !repo_file?(path) }
          if (test = paths.find { |path| path.start_with?("test/") })
            raise Error, "#{test}: a pinned bundle keeps its tests in spec/ (move them there; test/ is not read)"
          end

          [files, left_out]
        rescue BundleManifest::ValidationError => e
          raise Error, e.message
        end

        # sha256 over a line per file of the bundle: its mode (755 when its
        # owner may run it, else 644), its path and its own sha256.
        # @return [String] sha256:<hex>
        # @raise [Pin::Error] as .split
        def digest(dir)
          lines = split(dir).first.map do |path|
            file = File.join(dir, path)
            mode = File.stat(file).mode.anybits?(0o100) ? "755" : "644"
            "#{mode} #{path}\0#{InstalledBundles::FileDigest.hex(file)}\n"
          end
          "sha256:#{Digest::SHA256.hexdigest(lines.join)}"
        end

        # @raise [Pin::Error]
        def check_ascii(path)
          raise Error, "#{path.inspect}: a pinned bundle's paths are plain ASCII (rename it)" unless path.ascii_only?
        end

        # Two of a commit's +paths+ that a disk may hold as one: the same path
        # twice, or two that differ only in case, in a folder's name too.
        # @return [Array(String, String), nil]
        def clash(paths)
          seen = {}
          paths.each do |path|
            parts = path.split("/")
            (1..parts.size).each do |count|
              place = parts.first(count).join("/")
              file = count == parts.size
              was, first, was_file = seen[place.downcase]
              return [first, path] if was && (was != place || file || was_file)

              seen[place.downcase] ||= [place, path, file]
            end
          end
          nil
        end

        # Every file under +dir+, left-out ones too: a repo with a link in it
        # is refused, wherever the link is.
        def walk(dir, below = nil)
          Dir.children(File.join(dir, *below)).flat_map do |name|
            path = [below, name].compact.join("/")
            check_ascii(path)
            case File.lstat(File.join(dir, path)).ftype
            when "directory" then walk(dir, path)
            when "file" then [path]
            when "link" then raise Error, "#{path} is a symlink: a pinned bundle's repo holds only regular files (put the file itself there)"
            else raise Error, "#{path} is not a regular file: a pinned bundle's repo holds only regular files (remove it)"
            end
          end
        end
        private_class_method :walk

        def repo_file?(path)
          return true if path.split("/").any? { |part| part.start_with?(".") }
          return false if path.include?("/")

          REPO_DOCS.include?(MemoryFiles.meta_stem(path)) || REPO_CODE.include?(path) || path.end_with?(".gemspec")
        end
        private_class_method :repo_file?
      end
    end
  end
end
