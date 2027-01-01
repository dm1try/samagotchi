# frozen_string_literal: true

require_relative "log"
require_relative "tools/memory"

module Samagotchi
  # Memories hidden from one session (`--mute NAME`): name normalization and
  # the index-text filter, shared by the Engine (the prompt's index, the
  # identity auto-load, the preload list) and the ToolHost (a memory_read
  # guard). Nothing on disk changes: a muted memory keeps its file and its
  # index line.
  module MutedMemories
    # A managed index line (MemoryIndex::Updater.managed_line), plus the legacy
    # `- **name**: desc` and `- **name.md** ·` shapes still found in indexes.
    INDEX_LINE = /\A- \*\*(.+?)\*\*[ \t]*(?:[·•].*|:.*)?\z/

    # What one session doesn't see, taken where a list of muted names is
    # (#muted?, .filter_index): its own mutes, and the memories of the
    # bundles that are out of it (SessionBundles), read at each question, so
    # a bundle brought in shows its memories at once.
    class Hidden
      # @param muted [Array<String>] normalized
      # @param bundles [SessionBundles]
      def initialize(muted, bundles)
        @muted = muted
        @muted_keys = muted.to_h { |name| [name.downcase, true] }
        @bundles = bundles
      end

      def to_a = @muted | @bundles.memory_names
      def empty? = @muted.empty? && @bundles.memory_names.empty?
      def include?(key) = @muted_keys.key?(key.to_s.downcase) || !@bundles.memory_owner(key).nil?

      # Why +name+ (hidden) is, for the model and a log line.
      # @return [String] "is muted for this session", or the out bundle's words
      def why(name)
        bundle = @bundles.memory_owner(name)
        return MUTED if bundle.nil? || @muted_keys.key?(MutedMemories.normalize(name).to_s.downcase)

        "belongs to the bundle #{bundle}, which is out of this session: the user loads it with /bundle #{bundle}"
      end
    end

    MUTED = "is muted for this session"

    # Why +name+ is hidden by +muted+ (a list, or a Hidden).
    def self.why(name, muted) = muted.respond_to?(:why) ? muted.why(name) : MUTED

    # A mute wins over a preload, whether it came from config.yml or
    # --memory: said once, as the prompt's builder is made.
    # @param preloads [Array<String>] names as given
    def self.warn_preloads(preloads, muted)
      preloads.each do |raw|
        next unless muted?(raw, muted)

        Log.warn(:memory, "preload_muted", echo: "Warning: preloaded memory '#{raw}' #{why(raw, muted)}", memory: raw)
      end
    end

    # `project/gh-helper`, `gh-helper.md`, ` gh-helper ` → `gh-helper`.
    # nil for a blank name or a name containing a NUL.
    def self.normalize(raw)
      value = raw.to_s.strip
      return nil if value.empty? || value.include?("\0")

      if value.include?("/")
        scope, rest = value.split("/", 2)
        value = rest if Tools::VALID_SCOPES.include?(scope)
      end
      base = File.basename(value, ".md").strip
      base.empty? ? nil : base
    end

    def self.index_name?(name) = name.to_s.strip.casecmp?("index")

    # Names as given (comma lists allowed) → normalized, deduped.
    def self.normalize_list(names)
      Array(names).flat_map { |raw| raw.to_s.split(",") }.map { |n| normalize(n) }.compact.uniq
    end

    # Match names only: case is ignored, and an undotted mute also covers
    # `<name>.<model-key>`. A full dotted mute matches only itself.
    def self.muted?(name, muted)
      return false if muted.nil? || muted.empty?

      key = normalize(name)
      return false if key.nil?

      key = key.downcase
      names = muted.is_a?(Array) ? muted.filter_map { |n| normalize(n)&.downcase } : muted
      return true if names.include?(key)

      base, suffix = key.split(".", 2)
      suffix.to_s.match?(/\A[a-z0-9-]+\z/) && names.include?(base)
    end

    # The index text without the lines that name a muted memory: a managed
    # line (`- **name** · …`) or a bare name (the "no index yet" fallback).
    # Every other byte stays.
    def self.filter_index(text, muted)
      return text if muted.nil? || muted.empty? || text.nil?

      text.each_line.reject { |line| muted_index_line?(line, muted) }.join
    end

    def self.muted_index_line?(line, muted)
      muted?(index_line_name(line), muted)
    end

    # The memory an index line names, normalized: a managed line's
    # `**name**`, else the bare line (the "no index yet" list). nil for a
    # line that names none (a heading, prose with spaces).
    def self.index_line_name(line)
      stripped = line.chomp
      name = stripped.match(INDEX_LINE)&.[](1) || stripped
      return nil if name.include?(" ")

      normalize(name)
    end
  end
end
