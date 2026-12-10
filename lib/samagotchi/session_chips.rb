# frozen_string_literal: true

require "json"
require "fileutils"
require "monitor"
require "time"
require_relative "atomic_file"
require_relative "session_paths"

module Samagotchi
  # The chips bundles draw in a session's bar (ctx.chips, docs/plugins.md,
  # Chips): chips.json in the session's own folder (beside cards.json), so
  # chi web serves them with no worker running. Written whole through
  # AtomicFile: {"<bundle>" => {"<name>" => {"label", "state", "dot", "title",
  # "at", "body", "actions", "set_at"}}}. Checked chips only: Plugin::Chips
  # builds them. A continue or a fork copies nothing (the bundle sets its
  # chips again); a delete removes the folder. The file doesn't make a
  # session count as used (SessionManager's emptiness). A second store of
  # the same kind keeps the words of the bundles' panels (Plugin::PanelWords,
  # its own +file+).
  class SessionChips
    FILE = "chips.json"
    # A chip's key a write doesn't compare: the same content again writes
    # nothing and announces nothing.
    STAMP = "set_at"
    # Every write in the process, every session's: they are rare (a bundle's
    # change), and one lock keeps a read-change-write whole.
    LOCK = Monitor.new

    # @return [String] the session's chips.json (or +file+)
    def self.path(session_id, state_dir:, file: FILE)
      File.join(SessionPaths.session_dir(session_id, state_dir: state_dir), file)
    end

    # A session's chips, every bundle's: {} for none, or a file that doesn't
    # read (or isn't a mapping of mappings).
    # @return [Hash{String => Hash{String => Hash}}]
    def self.read(session_id, state_dir:, file: FILE)
      from_file(path(session_id, state_dir: state_dir, file: file))
    end

    def self.from_file(path)
      data = JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))
      return {} unless data.is_a?(Hash)

      data.select { |bundle, chips| bundle.is_a?(String) && chips.is_a?(Hash) && chips.values.all?(Hash) }
    rescue JSON::ParserError, SystemCallError
      {}
    end

    # Whether two chip lists of a bundle show the same (their stamps aside).
    def self.same?(one, other)
      strip = ->(chips) { chips.transform_values { |chip| chip.except(STAMP) } }
      strip.call(one) == strip.call(other)
    end

    # +fresh+ with each chip that didn't change keeping its stamp from
    # +old+, the others stamped +now+.
    def self.stamped(old, fresh, now)
      fresh.to_h do |name, chip|
        was = old[name]
        stamp = was && was.except(STAMP) == chip.except(STAMP) ? was[STAMP] : now
        [name, chip.merge(STAMP => stamp)]
      end
    end

    # @param session_id [String]
    # @param state_dir [String] the sessions dir
    # @param on_change [#call, nil] called after a write that changed
    #   something (the Engine's :chips_updated), outside the lock
    # @param file [String] the file's name in the session's folder
    def initialize(session_id, state_dir:, on_change: nil, file: FILE)
      @path = self.class.path(session_id, state_dir: state_dir, file: file)
      @on_change = on_change
    end

    # @return [Hash{String => Hash{String => Hash}}] every bundle's chips now
    def all = self.class.from_file(@path)

    # Read +bundle+'s chips, change them, write the file when they changed.
    # @yieldparam mine [Hash{String => Hash}] the bundle's chips now (a copy)
    # @yieldreturn [Hash{String => Hash}] what they are after
    # @return [Boolean] whether anything was written (and announced)
    def update(bundle)
      changed = LOCK.synchronize do
        chips = all
        old = chips[bundle] || {}
        fresh = yield(old.transform_values(&:dup))
        next false if self.class.same?(old, fresh)

        fresh = self.class.stamped(old, fresh, Time.now.utc.iso8601)
        fresh.empty? ? chips.delete(bundle) : chips[bundle] = fresh
        write(chips)
        true
      end
      @on_change&.call if changed
      changed
    end

    private

    def write(chips)
      if chips.empty?
        FileUtils.rm_f(@path)
      else
        FileUtils.mkdir_p(File.dirname(@path))
        AtomicFile.write(@path, "#{JSON.generate(chips)}\n")
      end
    end

    # The bundle test kit's store (Testing::Recorder#chips): the same
    # update, in memory; #writes counts the changes.
    class Memory
      attr_reader :writes

      def initialize
        @chips = {}
        @writes = 0
        @mutex = Monitor.new
      end

      def all = @mutex.synchronize { @chips.transform_values(&:dup) }

      def update(bundle)
        @mutex.synchronize do
          old = @chips[bundle] || {}
          fresh = yield(old.transform_values(&:dup))
          next false if SessionChips.same?(old, fresh)

          fresh = SessionChips.stamped(old, fresh, Time.now.utc.iso8601)
          fresh.empty? ? @chips.delete(bundle) : @chips[bundle] = fresh
          @writes += 1
          true
        end
      end
    end
  end
end
