# frozen_string_literal: true

require "fileutils"
require_relative "../atomic_file"
require_relative "../paths"

module Samagotchi
  # Only a write needs these.
  autoload :ConfigTextEdit, File.expand_path("../config_text_edit", __dir__)
  autoload :YAMLLines, File.expand_path("../yaml_lines", __dir__)

  # ConfigFile's writers: each sets one key in config.yml's text and leaves
  # the rest as the user wrote it, or refuses (Broken).
  module ConfigFile
    # A config.yml chi won't write into, as it doesn't parse: what the user
    # wrote in it would be lost. The message is the line the user sees.
    class Broken < StandardError
      # @param problem [Config::FileProblem]
      def initialize(path, problem)
        super("#{Paths.tilde(path)} #{problem.text}, so chi won't change it. Fix it in an editor, then try again")
      end
    end

    module_function

    # Sets default.model in config.yml; the rest of the file, comments
    # included, stays as written (ConfigTextEdit).
    def write_default_model!(model_name, env: ENV, path: global_path(env: env))
      resolved = model_name.to_s.strip
      raise ArgumentError, "model name is required" if resolved.empty?

      write_config_key(path, "default", "model", resolved) do |data|
        data["default"] = {} unless data["default"].is_a?(Hash)
        data["default"]["model"] = resolved
      end
      Samagotchi::Config.reload!(cli_overrides: Samagotchi::Config.cli_overrides)
      true
    end

    # Sets one registry key (a Config::Entry with a section.key yaml_path,
    # e.g. "web.markdown") in config.yml, its value typed as the entry
    # reads it (true is written bare); the rest of the file, comments
    # included, stays as written (ConfigTextEdit). No Config.reload!: a
    # caller reading Config.get afterwards reloads itself.
    # @raise [ArgumentError] an unknown key, or one config.yml doesn't hold
    #   as section.key
    # @raise [SessionConfig::Error] a value the entry's type doesn't take
    # @raise [Broken] a config.yml that doesn't parse (every writer)
    def write_setting!(key, value, env: ENV, path: global_path(env: env))
      entry = Config.find_by_key(key)
      raise ArgumentError, "unknown config key: #{key}" unless entry
      raise ArgumentError, "#{key} isn't a section.key setting of config.yml" unless entry.config_exposed? && entry.yaml_path.size == 2

      typed = Config.coerce!(entry, value)
      raise ArgumentError, "#{key} needs a value" if typed.nil?

      section, leaf = entry.yaml_path
      write_config_key(path, section, leaf, typed) do |data|
        data[section] = {} unless data[section].is_a?(Hash)
        data[section][leaf] = typed
      end
      typed
    end

    def write_model_alias!(alias_name, model_name, env: ENV, path: global_path(env: env))
      error = model_alias_error(alias_name, model_name)
      raise ArgumentError, error if error
      raise ArgumentError, "model name is required" if model_name.to_s.strip.empty?

      lowered_key = alias_name.to_s.strip.downcase
      resolved_model = model_name.to_s.strip

      previous = nil
      write_config_key(path, MODEL_ALIASES_KEY, lowered_key, resolved_model) do |data|
        previous = aliases_in(data)[lowered_key]
        aliases = data[MODEL_ALIASES_KEY].is_a?(Hash) ? data[MODEL_ALIASES_KEY] : {}
        aliases.delete_if { |k, _| k.to_s.strip.downcase == lowered_key }
        aliases[lowered_key] = resolved_model
        data[MODEL_ALIASES_KEY] = aliases
      end
      previous
    end

    # For a caller that does more than write (/model X --default switches
    # first): raises before anything is done.
    # @raise [Broken] when a writer would refuse
    def check_writable!(env: ENV, path: global_path(env: env))
      text_to_edit(path)
      nil
    end

    # [text, data] of the file a writer is about to change: nil and {} for no
    # file, {} for an empty one.
    # @raise [Broken]
    def text_to_edit(path)
      return [nil, {}] unless File.file?(path)

      text = File.read(path, encoding: "UTF-8")
      data = YAMLLines.parse(text)
      data = {} if data.nil?
      raise Broken.new(path, Config::FileProblem::NOT_A_MAPPING) unless data.is_a?(Hash)

      [text, data]
    rescue Broken
      raise
    rescue StandardError => e
      raise Broken.new(path, Config::FileProblem.of(e, source: -> { text }))
    end
    private_class_method :text_to_edit

    # Write +section+.+key+ = +value+ into config.yml, through a symlink,
    # keeping the file's mode. The block makes the same change in the whole
    # file's data, parsed from the very text that is edited.
    def write_config_key(path, section, key, value)
      target = File.exist?(path) ? File.realpath(path) : path
      text, expected = text_to_edit(path)
      yield expected
      FileUtils.mkdir_p(File.dirname(target))
      perm = File.stat(target).mode & 0o7777 if text
      AtomicFile.write(target, ConfigTextEdit.set(text, section: section, key: key, value: value, expected: expected), perm: perm)
      clear_yaml_cache!(path)
    end
    private_class_method :write_config_key
  end
end
