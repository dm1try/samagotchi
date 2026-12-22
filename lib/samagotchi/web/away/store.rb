# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require_relative "../../atomic_file"
require_relative "../../log"
require_relative "../../session"

module Samagotchi
  module Web
    class Away
      # Away's one small file, web_away.json beside the sessions folder (as
      # last_ask.json): when the owner was last at a chi page, in which
      # session, and the list still waiting for them. Ids, times and flags
      # only, never a name or a text. Every chi web on one state folder
      # shares it, under LOCK.
      #
      #   {"v":1, "here":TIME, "session":ID|null, "draft":BOOL,
      #    "list":{"since":TIME, "shown_at":TIME, "session":ID|null, "draft":BOOL,
      #            "opened":[ID…], "more":N, "rows":[[ID, GROUP]…]}|null}
      #
      # A file that can't be read is none: one warning, and the next write
      # goes over it (nothing in it is worth keeping). Keys it doesn't know
      # are ignored, so an older chi reads a newer one's.
      class Store
        VERSION = 1
        FILE = "web_away.json"
        LOCK = "web_away.lock"
        GROUPS = %w[need middle finished running].freeze
        # Seconds #update waits for the lock: a send or a page's report waits
        # for this file, never longer.
        LOCK_WAIT = 1.0
        LOCK_POLL = 0.02

        # Another process holds the lock.
        class Busy < StandardError; end

        # @!attribute here [Time] the last touch on a chi page
        # @!attribute session [String, nil] the session it was in
        # @!attribute draft [Boolean] text was left unsent there
        # @!attribute list [List, nil] what the owner came back to
        Note = Data.define(:here, :session, :draft, :list)
        # @!attribute since [Time] when the owner left
        # @!attribute shown_at [Time] the first touch after it
        # @!attribute session [String, nil] the session they left (+draft+: with
        #   text unsent)
        # @!attribute opened [Array<String>] the sessions opened or written to since
        # @!attribute more [Integer] the finished ones over the limit, counted only
        # @!attribute rows [Array<Array(String, String)>] id and group, in order
        List = Data.define(:since, :shown_at, :session, :draft, :opened, :more, :rows)

        def self.path(state_dir:) = File.join(File.dirname(File.expand_path(state_dir)), FILE)

        def initialize(state_dir:)
          @path = Store.path(state_dir: state_dir)
          @warned = false
        end

        # @return [Note, nil]
        def read
          note_of(JSON.parse(File.read(@path)))
        rescue Errno::ENOENT
          nil
        rescue SystemCallError, IOError, JSON::ParserError, ArgumentError, TypeError => e
          Log.warn(:web, "away_unreadable", error: e.class.name) unless @warned
          @warned = true
          nil
        end

        # Read, change and write under the lock: the block gets the note and
        # returns the one to keep; written only when the file would differ.
        # @raise [Busy] the lock is held for LOCK_WAIT
        # @raise [SystemCallError] the folder can't be written
        def update
          FileUtils.mkdir_p(File.dirname(@path))
          File.open(File.join(File.dirname(@path), LOCK), File::RDWR | File::CREAT, 0o600) do |lock|
            take(lock)
            before = read
            after = yield(before)
            next if after.nil? || (before && hash_of(before) == hash_of(after))

            AtomicFile.write(@path, JSON.generate(hash_of(after)), perm: 0o600)
          end
          nil
        end

        private

        def take(lock)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LOCK_WAIT
          until lock.flock(File::LOCK_EX | File::LOCK_NB)
            raise Busy if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

            sleep LOCK_POLL
          end
        end

        def hash_of(note)
          { "v" => VERSION, "here" => stamp(note.here), "session" => note.session, "draft" => note.draft,
            "list" => note.list && list_hash(note.list) }
        end

        def list_hash(list)
          { "since" => stamp(list.since), "shown_at" => stamp(list.shown_at), "session" => list.session, "draft" => list.draft,
            "opened" => list.opened, "more" => list.more, "rows" => list.rows }
        end

        def stamp(time) = time.getutc.iso8601(3)

        # @raise [ArgumentError, TypeError] without a readable +here+
        def note_of(data)
          raise TypeError, "not a note" unless data.is_a?(Hash)

          Note.new(here: Time.iso8601(data["here"]), session: id(data["session"]), draft: data["draft"] == true,
                   list: list_of(data["list"]))
        end

        # A list whose times can't be read is none: the rest of the note stands.
        def list_of(data)
          return nil unless data.is_a?(Hash)

          rows = Array(data["rows"]).select { |row| row.is_a?(Array) && row.size == 2 && id(row[0]) && GROUPS.include?(row[1]) }
          List.new(since: Time.iso8601(data["since"]), shown_at: Time.iso8601(data["shown_at"]), session: id(data["session"]),
                   draft: data["draft"] == true, opened: ids(data["opened"]), more: count(data["more"]), rows: rows)
        rescue ArgumentError, TypeError
          nil
        end

        def id(value) = value.is_a?(String) && Session.valid_id?(value) ? value : nil
        def ids(value) = value.is_a?(Array) ? value.select { |one| id(one) } : []
        def count(value) = value.is_a?(Integer) && value.positive? ? value : 0
      end
    end
  end
end
