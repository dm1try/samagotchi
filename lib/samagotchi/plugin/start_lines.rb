# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "../log"
require_relative "../installed_bundles"
require_relative "loader"

module Samagotchi
  module Plugin
    # The one small file a worker keeps in the session's folder while a
    # bundle runs a version a new worker would not load (hot reload B: a
    # trial, or a kept version loaded with --back or --to), naming the
    # bundle and the hash: {"bundles": {NAME: HASH}, "tests": [NAME]} ("tests"
    # the names that were not installed when noted: test bundles, plan J1;
    # an older chi's file has none). Removed when no bundle
    # is in that state. A worker that finds it at its start says one line
    # per bundle (#take_left: the start line, D2) and removes it. A continue
    # copies it (SessionContinue :plugin_trials), so the new link says the
    # line too.
    #
    # The file is in a folder an agent can write: a line is built from a
    # bundle's name and a hash (hex letters) only, both checked by their
    # shapes, so it never shows a path or a command taken from the file. A
    # name that is not installed gives the test bundle's line (plan J1): so
    # an agent could make chi print that line for any name of that shape.
    module StartLines
      FILE = "plugin_trials.json"
      # The most bytes of the file #take_left reads (a few bundles' names and
      # hashes; anything bigger is not this file's).
      MAX_BYTES = 64 * 1024
      # The hash characters a line shows.
      SHOWN = 8
      # The most test bundles (names not installed) the file keeps for the
      # next worker's lines: a newer one drops the oldest (logged).
      MAX_TEST_NAMES = 20

      module_function

      # After a switch of +bundle+: kept in the file when it now runs a
      # version a new worker would not load (+trial+), else dropped from
      # it; the file goes when it names no bundle. Never raises: it runs
      # after a reload's point of no return (logged).
      # @param session_dir [String]
      def note(session_dir, bundle, code_hash, trial:)
        path = File.join(session_dir, FILE)
        bundles = read(path)
        return if !trial && !bundles.key?(bundle)

        tests = read_tests(path) - [bundle]
        bundles.delete(bundle) # a trial goes last: the file's order is the newest last
        if trial
          bundles[bundle] = code_hash
          tests << bundle unless installed?(bundle)
        end
        bundles = capped(bundles, ->(name) { installed?(name) })
        if bundles.empty?
          FileUtils.rm_f(path)
        else
          FileUtils.mkdir_p(session_dir)
          tmp = "#{path}.tmp-#{Process.pid}"
          tests &= bundles.keys
          File.write(tmp, JSON.generate({ "bundles" => bundles, "tests" => (tests unless tests.empty?) }.compact))
          File.rename(tmp, path)
        end
      rescue StandardError => e
        Log.warn(:plugins, "plugin_trials_write_failed", bundle: bundle, error: e.class.name, msg: e.message.to_s[0, 300])
      end

      # Whether running +code_hash+ of +bundle+ leaves a version a new
      # worker would not load: anything but the installed one as it is now
      # (the version this worker started on too, once the install moved on:
      # a --dev folder edited since).
      def trial?(bundle, code_hash)
        code_hash != installed_hash(bundle)
      end

      # The installed plugin's code hash now (a --dev install's linked
      # folder as it is), nil when it doesn't read.
      # @return [String, nil]
      def installed_hash(bundle)
        standing = InstalledBundles.standing(bundle)
        return nil unless standing&.usable? && standing.record.plugin

        Source.read(InstalledBundles::Dir.new(name: bundle).plugin_files(standing.record)).code_hash
      rescue StandardError # degrade-ok: no hash read, compared as none
        nil
      end

      # One bundle's start line: the hash it ran until its worker left
      # (lowercase hex as the file names it), and the line said.
      Left = Data.define(:code_hash, :line)

      # At a worker's start: the line for each bundle the file names that
      # this worker runs another hash of (none for the very hash that was
      # tried), and the test bundle's line for a name that is not installed
      # (a test bundle's worker left: nothing loads it now), with that hash
      # (Plugin::Runtime keeps both), and the file removed.
      # @param running [#call] bundle → the hash this worker runs, nil (it
      #   could not load it)
      # @param installed [#call] bundle → whether it is installed with a plugin
      # @return [Hash{String => Left}]
      def take_left(session_dir, running:, installed:)
        path = File.join(session_dir, FILE)
        return {} unless File.file?(path)

        bundles = capped(read(path), installed)
        tests = read_tests(path)
        FileUtils.rm_f(path)
        bundles.each_with_object({}) do |(bundle, hash), lines|
          next unless bundle.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,99}\z/) && hash.match?(/\A\h{8,64}\z/)

          unless installed.call(bundle)
            words = tests.include?(bundle) ? test_line(bundle, hash) : gone_line(bundle, hash)
            lines[bundle] = Left.new(code_hash: hash.downcase, line: words)
            next
          end

          now = running.call(bundle)
          next if now == hash.downcase

          lines[bundle] = Left.new(code_hash: hash.downcase, line: line(bundle, hash, now))
        end
      rescue StandardError => e
        Log.warn(:plugins, "plugin_trials_read_failed", error: e.class.name, msg: e.message.to_s[0, 300])
        {}
      end

      # +bundles+ with at most MAX_TEST_NAMES names +installed+ says no to,
      # the newest (last) kept; one log line names the ones dropped.
      def capped(bundles, installed)
        tests = bundles.keys.reject { |name| installed.call(name) }
        return bundles if tests.size <= MAX_TEST_NAMES

        dropped = tests.first(tests.size - MAX_TEST_NAMES)
        Log.info(:plugins, "plugin_trials_capped", kept: MAX_TEST_NAMES, dropped: dropped.first(50))
        bundles.except(*dropped)
      end

      # Whether +bundle+ is installed with a plugin now.
      def installed?(bundle)
        standing = InstalledBundles.standing(bundle)
        !!(standing&.usable? && standing.record.plugin)
      rescue StandardError # degrade-ok: counted as a test bundle's name
        false
      end

      # NAME ran another version (hash A) until its worker left; this
      # worker runs the installed one (hash B) / could not load it.
      def line(bundle, hash, now)
        tail = now ? "this worker runs the installed one (#{now[0, SHOWN]})" : "this worker could not load it"
        "#{bundle} ran another version (#{hash[0, SHOWN].downcase}) until its worker left; #{tail}"
      end

      # A test bundle (not installed) ran until its worker left: fixed words,
      # the name and the hash only.
      def test_line(bundle, hash)
        "#{bundle} (a test bundle, #{hash[0, SHOWN].downcase}) ran until its worker left; it is not loaded now"
      end

      # An installed bundle's trial (or kept version) whose bundle was
      # uninstalled before its worker left: fixed words, the name and the
      # hash only.
      def gone_line(bundle, hash)
        "#{bundle} ran another version (#{hash[0, SHOWN].downcase}) until its worker left; it was uninstalled since " \
          "and is not loaded now"
      end

      # The file's names noted as test bundles (strings), [] for none.
      def read_tests(path)
        return [] unless File.file?(path) && File.size(path) <= MAX_BYTES

        tests = JSON.parse(File.read(path))["tests"]
        tests.is_a?(Array) ? tests.grep(String) : []
      rescue JSON::ParserError, TypeError, NoMethodError, SystemCallError
        []
      end

      # The file's bundles (name => hash, strings only), {} for none or a
      # file that isn't this one's shape.
      def read(path)
        return {} unless File.file?(path) && File.size(path) <= MAX_BYTES

        bundles = JSON.parse(File.read(path))["bundles"]
        return {} unless bundles.is_a?(Hash)

        bundles.select { |name, hash| name.is_a?(String) && hash.is_a?(String) }
      rescue JSON::ParserError, TypeError, NoMethodError, SystemCallError
        {}
      end
    end
  end
end
