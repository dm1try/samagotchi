# frozen_string_literal: true

require "fileutils"
require "time"
require_relative "line"
require_relative "../bundle_manifest"
require_relative "../guardrails/chi_dirs"
require_relative "../guardrails/path_resolve"
require_relative "../plugin/reload_words"

module Samagotchi
  class ReloadCommand
    # /reload NAME [--to HASH] --save DIR (hot reload B): the running
    # version's plugin files, or a kept one's, written into the new folder
    # DIR under their names, as the raw bytes that were read, plus one text
    # file (INFO) with the hash, where the bytes came from and when. No
    # manifest.yml: the folder is the plugin's files, not a bundle, so
    # nobody installs it by mistake. Nothing is ever written over: DIR must
    # not exist or be empty, its parent must exist (DIR only is made), and
    # it may not be under one of chi's own folders (Guardrails::ChiDirs
    # .self_protect: a worker's own write passes no guard). Each file name
    # is checked (BundleManifest::PLUGIN_FILE) before anything is written:
    # a start version's names come from the install record, unchecked.
    class Save
      NAME = Plugin::ReloadWords::NAME
      SHOWN = Plugin::ReloadWords::SHOWN

      # The text file beside the plugin's files (not a plugin file name:
      # those end in .rb).
      INFO = "reload-version.txt"

      # @param runtime [Plugin::Runtime, nil] what runs (its kept versions),
      #   nil when the session loads no plugins
      # @param cwd [String, nil] the session's working folder (a relative DIR)
      def initialize(runtime:, cwd:)
        @runtime = runtime
        @cwd = cwd
      end

      # @return [Array(String, Symbol, Array, nil)] ReloadCommand#run's reply
      def call(name, path, hash)
        versions = @runtime&.versions or return error("this session loads no plugins")

        version = hash ? kept(versions, name, hash) : versions.running(name)
        return error(version) if version.is_a?(String)
        return error("no version of #{name} runs in this worker") unless version

        dir, why = Line.expand(path, cwd: @cwd)
        return error(why) unless dir

        why = refusal(dir, version)
        return error("not written: #{why}") if why

        written = []
        write(dir, version, written)
        files = version.files.size
        ["wrote #{name}@#{version.code_hash[0, SHOWN]} to #{dir}: #{files} file#{"s" unless files == 1} and #{INFO}. " \
         "It is the plugin's files, not a bundle folder (no manifest.yml): to try them, copy them into a bundle " \
         "folder and `#{NAME} #{name} --from` it.", :ok, [], nil]
      rescue SystemCallError => e
        return error("not written: #{e.message}") if written.nil? || written.empty?

        error("partly written: #{written.join(", ")} (then #{e.message}); remove the folder #{dir} and try again")
      end

      private

      def error(text) = [text, :error, [], nil]

      # The one kept version +hash+ names that holds its bytes, or why not.
      def kept(versions, name, hash)
        found = versions.matching(name, hash)
        return "no version of #{name} this worker kept starts with #{hash}" if found.empty?
        return "more than one version of #{name} starts with #{hash}: type more of its hash" if found.size > 1
        return "version #{found.first.code_hash[0, SHOWN]} of #{name} holds no bytes (refused, or dropped)" unless found.first.files

        found.first
      end

      # Why DIR is not written to, nil when it may be.
      def refusal(dir, version)
        if File.exist?(dir) || File.symlink?(dir)
          return "#{dir} is not a folder" unless File.directory?(dir)
          return "#{dir} is not empty" unless Dir.empty?(dir)
        end
        parent = File.dirname(dir)
        return "the folder #{parent} doesn't exist (--save makes #{File.basename(dir)} only)" unless File.directory?(parent)
        return "#{dir} is inside one of chi's own folders" if chi_dir?(dir)

        bad = version.files.map(&:name).reject { |file| file.to_s.match?(BundleManifest::PLUGIN_FILE) }
        "#{bad.join(", ")} is not a plugin file name" unless bad.empty?
      end

      def chi_dir?(dir)
        own = Guardrails::ChiDirs.self_protect
        Guardrails::PathResolve.reals(dir).any? { |real| own.any? { |root| Guardrails::PathResolve.under?(real, root) } }
      end

      # Each file written is added to +written+ (a failure half way names
      # them).
      def write(dir, version, written)
        Dir.mkdir(dir) unless File.directory?(dir)
        version.files.each do |file|
          File.binwrite(File.join(dir, file.name), file.bytes)
          written << file.name
        end
        File.write(File.join(dir, INFO), info(version))
      end

      def info(version)
        <<~TEXT
          #{version.bundle}@#{version.code_hash}
          from: #{Plugin::ReloadWords.origin_words(version.origin)}
          files, in load order: #{version.files.map(&:name).join(", ")}
          saved: #{Time.now.utc.iso8601} by /reload --save (the plugin's files, not a bundle folder)
        TEXT
      end
    end
  end
end
