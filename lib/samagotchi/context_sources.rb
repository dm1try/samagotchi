# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "time"
require_relative "atomic_file"
require_relative "memory_paths"
require_relative "paths"
require_relative "session_paths"
require_relative "session"
require_relative "log"

module Samagotchi
  # Attached context: named external sources a session keeps fresh (a PR, a
  # thread, a script's output). A Source says how to get the text (a command,
  # or nothing for a pushed one) and why it's attached; its Snapshot is the
  # last good text; a session's Subscription is what it has seen and read.
  # Everything lives under one root, <state dir>/context/, apart from the
  # session dirs:
  #   projects/<project_key>/<name>.json           a project's Source
  #   projects/<project_key>/<name>.snapshot.json  its Snapshot
  #   sessions/<id>/<name>.json, …snapshot.json    a session's own
  #   sessions/<id>/subscriptions.json             {name => Subscription}; the worker writes it
  #   sessions/<id>/muted/<name>                   a marker: this session ignores <name>
  #   sessions/<id>/declined/<name>                a marker (its hint inside): the user removed <name>
  #   sessions/<id>/candidates/<name>.json         a Candidate: a source a plugin proposed here (ctx.context.propose)
  #   sessions/<id>/left.json                      [Left]: what a continue left with the previous link (.move)
  # The guardrails protect the root (ProtectedPaths, CHI_TEXT): a source's
  # command runs later, outside the gate.
  module ContextSources
    DIR = "context"
    NAME_RE = /\A[a-z0-9][a-z0-9-]{0,39}\z/
    # subscriptions.json and left.json share a session's folder with its sources.
    RESERVED_NAMES = %w[subscriptions left].freeze
    SCOPES = %w[session project].freeze
    MIN_EVERY_SECONDS = 30
    DEFAULT_EVERY_SECONDS = 300
    TEXT_MAX_BYTES = 1024 * 1024
    SUMMARY_MAX_CHARS = 200
    LINE_MAX_CHARS = 300
    SNAPSHOT_SUFFIX = ".snapshot.json"
    SUBSCRIPTIONS_FILE = "subscriptions.json"
    LEFT_FILE = "left.json"
    MUTED_DIR = "muted"
    DECLINED_DIR = "declined"
    CANDIDATES_DIR = "candidates"
    # A candidate keeps this many mentions, each one line of up to LINE_MAX_CHARS.
    MENTIONS_MAX = 10
    DESCRIBE_MAX_CHARS = 1000

    # A name, a command, a value the store can't take.
    class Invalid < ArgumentError; end

    # A change to a session's own sources refused while a transition holds
    # the session's lock (ContextChange.under): a continue copies them to
    # its new link, so one written then would stay behind. Its words name
    # who continues the session, or say who holds it.
    class Held < Invalid; end

    # What a held source waits for: another text than the one its session
    # knows already. +text+ is that starting text and +serial+ the snapshot's
    # serial it was written at (a note since has a higher one: Source#told);
    # +page+ the page whose choices the text is (Pages::Expect).
    Expected = Data.define(:page, :text, :serial) do
      def to_h = { "page" => page, "text" => text, "serial" => serial }

      # nil for anything but #to_h's.
      def self.from_h(data)
        return nil unless data.is_a?(Hash)

        page, text, serial = data.values_at("page", "text", "serial")
        new(page: page, text: text, serial: serial) if page.is_a?(String) && text.is_a?(String) && serial.is_a?(Integer)
      end
    end

    # A source's definition. +cmd+ nil: pushed only (chi context push).
    # +provider+: the bundle whose context provider made it (a URL), whose
    # folder its cmd's {bundle_dir} names (ContextProviders.command_for).
    # +title+: what a person reads it as (a candidate's, when one was
    # attached; nil for most).
    # +movable+: whether a continue or a fork takes it to the new session
    # (ContextSources.move); nil derives it (#movable?).
    # +expects+: Expected for a held source, whose note comes only right
    # before the owner's own turn (ContextAbsorber); nil for every other. An older chi
    # ignores it: an ordinary pushed source there.
    Source = Data.define(:name, :cmd, :every_seconds, :why, :hint, :scope, :added_by, :created_at, :provider, :title,
                         :movable, :expects) do
      def initialize(name:, cmd:, every_seconds:, why:, hint:, scope:, added_by:, created_at:, provider: nil, title: nil,
                     movable: nil, expects: nil) = super

      def push? = cmd.nil?

      # Given (+movable+), else derived from who writes the text: a command
      # source moves (chi runs its command, in the new session too); a
      # pushed one stays (its writer holds the old session's id).
      def movable? = movable.nil? ? !push? : movable

      # The revision the session knows: its last note's, or a held source's
      # starting text while no note came after it.
      # @param sub [Subscription]
      # @return [String, nil]
      def told(sub)
        expects && sub.seen_serial < expects.serial ? ContextSources.revision_of(expects.text) : sub.seen
      end

      # Whether +snapshot+'s text is news to the agent: not read with
      # context_read, or for a held source (its note says it all) not told.
      # @param sub [Subscription, nil]
      def unread?(snapshot, sub)
        return false unless snapshot.text?

        (expects ? told(sub || Subscription.blank(name)) : sub&.read) != snapshot.revision
      end

      def to_h
        { "name" => name, "cmd" => cmd, "every_seconds" => every_seconds, "why" => why, "hint" => hint,
          "scope" => scope, "added_by" => added_by, "created_at" => created_at, "provider" => provider,
          "title" => title, "movable" => movable, "expects" => expects&.to_h }.compact
      end

      def self.from_h(data)
        movable = data["movable"]
        new(name: data["name"].to_s, cmd: data["cmd"], every_seconds: data["every_seconds"]&.to_i,
            why: data["why"], hint: data["hint"], scope: data["scope"].to_s, added_by: data["added_by"],
            created_at: data["created_at"], provider: data["provider"], title: data["title"],
            movable: [true, false].include?(movable) ? movable : nil, expects: Expected.from_h(data["expects"]))
      end
    end

    # A source's last result. +text+ nil until a fetch or push succeeds;
    # +serial+ counts the revisions (an absorb that missed some says how
    # many); +error+ is the last failure, +error_since+ when the failures
    # began (cleared by a success), so a session hears about each run of
    # failures once. +summary+, +wake+ and +hint+ come with the revision;
    # +wake_serial+ is the serial of the newest revision that asked to wake
    # (nil: none), so a change that doesn't ask, recorded before an absorb,
    # doesn't hide a wake asked since the session's last one.
    # +fetched_at+ is the last success, +checked_at+ the last try (the
    # poller's clock: a failing source isn't run again every tick).
    Snapshot = Data.define(:text, :summary, :revision, :serial, :fetched_at, :checked_at, :wake, :wake_serial, :hint,
                           :error, :error_since) do
      def self.empty
        new(text: nil, summary: nil, revision: nil, serial: 0, fetched_at: nil, checked_at: nil, wake: false,
            wake_serial: nil, hint: nil, error: nil, error_since: nil)
      end

      def to_h
        { "text" => text, "summary" => summary, "revision" => revision, "serial" => serial,
          "fetched_at" => fetched_at, "checked_at" => checked_at, "wake" => (wake ? true : nil),
          "wake_serial" => wake_serial, "hint" => hint,
          "error" => error, "error_since" => error_since }.compact
      end

      # A snapshot 0.32.0 wrote has no wake_serial: its wake is the latest
      # revision's. A peer's answer an older chi pushed had a "re": ignored.
      def self.from_h(data)
        serial = data["serial"].to_i
        wake = data["wake"] == true
        new(text: data["text"], summary: data["summary"], revision: data["revision"], serial: serial,
            fetched_at: data["fetched_at"], checked_at: data["checked_at"] || data["fetched_at"], wake: wake,
            wake_serial: data["wake_serial"]&.to_i || (serial if wake), hint: data["hint"], error: data["error"],
            error_since: data["error_since"])
      end

      def text? = !text.nil?

      # Seconds since the last try; nil for never.
      def age(now = Time.now)
        checked_at && (now - Time.iso8601(checked_at))
      rescue ArgumentError
        nil
      end
    end

    # What one session has had of a source: +seen+ the revision its last
    # note was about (+seen_serial+ that revision's serial), +read+ the
    # revision context_read last returned, +error_seen+ the error_since it
    # was told about, +wakes_at+ when a change last woke it (C4).
    Subscription = Data.define(:name, :seen, :seen_serial, :read, :error_seen, :wakes_at) do
      def self.blank(name)
        new(name: name, seen: nil, seen_serial: 0, read: nil, error_seen: nil, wakes_at: nil)
      end

      def to_h
        { "seen" => seen, "seen_serial" => seen_serial, "read" => read, "error_seen" => error_seen,
          "wakes_at" => wakes_at }.compact
      end

      def self.from_h(name, data)
        new(name: name, seen: data["seen"], seen_serial: data["seen_serial"].to_i, read: data["read"],
            error_seen: data["error_seen"], wakes_at: data["wakes_at"])
      end
    end

    # What a command printed or a push sent (the contract, ContextSources.parse_output).
    Fetched = Data.define(:text, :summary, :wake, :hint)

    # A source a plugin proposed for a session, not attached
    # (ctx.context.propose): its spec (+url+, through an installed bundle's
    # provider, or +cmd+), +title+ (what a person or a judge reads),
    # +describe+ (optional, more of the same), +mentions+ (the words in an
    # owner prompt that name it), +proposed_by+ ("plugin:<bundle>") and
    # +at+, when it was proposed (ISO 8601). Written once: whether it is
    # attached or declined is the store's (a source of its name, a declined
    # marker), never kept here.
    Candidate = Data.define(:name, :url, :cmd, :title, :describe, :mentions, :proposed_by, :at) do
      def to_h
        { "url" => url, "cmd" => cmd, "title" => title, "describe" => describe, "mentions" => mentions,
          "proposed_by" => proposed_by, "at" => at }.compact
      end

      def self.from_h(name, data)
        new(name: name, url: data["url"], cmd: data["cmd"], title: data["title"].to_s, describe: data["describe"],
            mentions: Array(data["mentions"]).map(&:to_s), proposed_by: data["proposed_by"], at: data["at"])
      end
    end

    # A source as one session sees it: the definition, where it lives, and
    # +shadowed+ for a project source hidden by a session one of its name.
    Attached = Data.define(:source, :location, :shadowed) do
      def name = source.name
      def snapshot = location.snapshot(source.name)
    end

    # A folder of sources: a project's or a session's.
    Location = Data.define(:scope, :dir, :key) do
      def session? = scope == "session"

      def source_path(name) = File.join(dir, "#{ContextSources.check_name!(name)}.json")
      def snapshot_path(name) = File.join(dir, "#{ContextSources.check_name!(name)}#{SNAPSHOT_SUFFIX}")
      def lock_path(name) = File.join(dir, "#{ContextSources.check_name!(name)}.lock")

      # @return [Array<Source>] by name
      def sources
        return [] unless Dir.exist?(dir)

        Dir.children(dir).sort.filter_map do |file|
          next unless file.end_with?(".json") && !file.end_with?(SNAPSHOT_SUFFIX)

          name = file.delete_suffix(".json")
          # subscriptions.json, left.json: not sources.
          name.match?(NAME_RE) && !RESERVED_NAMES.include?(name) ? source(name) : nil
        end
      end

      # @return [Source, nil]
      def source(name)
        data = ContextSources.read_json(source_path(name))
        data && Source.from_h(data.merge("name" => name, "scope" => scope))
      end

      # @raise [Invalid] a source of that name exists here
      def add(source)
        FileUtils.mkdir_p(dir)
        path = source_path(source.name)
        raise Invalid, "#{source.name} is already attached here (chi context rm #{source.name} first)" if File.exist?(path)

        AtomicFile.write(path, "#{JSON.pretty_generate(source.to_h)}\n")
        # Added again on purpose: no longer declined.
        FileUtils.rm_f(declined_path(source.name))
        source
      end

      # Starts the held source +source+ (its +expects+ set here) on
      # +fetched+, which its session knows already, or starts it again: a new
      # starting text and created_at, the why kept when none is given. The
      # serial follows the clock (milliseconds), so one removed and started
      # again doesn't repeat a note's id.
      # @return [Source] the one written
      # @raise [Invalid] an ordinary source of that name is here
      def expect(source, page:, fetched:, now: Time.now)
        locked(source.name) do
          existing = source(source.name)
          if existing && !existing.expects
            raise Invalid, "#{source.name} is already attached here (chi context rm #{source.name} first)"
          end

          serial = [snapshot(source.name).serial + 1, (now.to_r * 1000).to_i].max
          revision = ContextSources.revision_of(fetched.text)
          written = source.with(why: source.why || existing&.why, created_at: now.utc.iso8601,
                                expects: Expected.new(page: page, text: fetched.text, serial: serial))
          AtomicFile.write(source_path(source.name), "#{JSON.pretty_generate(written.to_h)}\n")
          write_snapshot(source.name, Snapshot.empty.with(text: fetched.text, summary: fetched.summary, revision: revision,
                                                          serial: serial, fetched_at: written.created_at,
                                                          checked_at: written.created_at))
          FileUtils.rm_f(declined_path(source.name))
          written
        end
      end

      # @return [Boolean] whether there was a source to remove
      # The lock file stays: a fetch running now still holds it, and a new
      # source of the name must wait for that fetch (which then finds its
      # source gone and writes nothing: ContextFetch) instead of opening a
      # fresh lock beside it.
      # A session's source removed leaves a declined marker holding its hint
      # (#declined?): an auto-attach (ctx.context, the github-pr bundle) on
      # the worker's next start must not bring back what the user took off.
      def remove(name)
        removed = source(name)
        [source_path(name), snapshot_path(name)].each { |path| FileUtils.rm_f(path) }
        decline(name, removed.hint) if removed && session?
        !removed.nil?
      end

      # Whether the user removed +name+ from this session (#remove).
      def declined?(name) = File.exist?(declined_path(name))

      # The hints (often URLs) of the sources removed here.
      def declined_hints
        folder = File.join(dir, DECLINED_DIR)
        return [] unless Dir.exist?(folder)

        Dir.children(folder).sort.filter_map do |file|
          hint = File.read(File.join(folder, file)).strip
          hint.empty? ? nil : hint
        rescue SystemCallError
          nil
        end
      end

      # @return [Snapshot] Snapshot.empty when there is none yet
      def snapshot(name)
        data = ContextSources.read_json(snapshot_path(name))
        data ? Snapshot.from_h(data) : Snapshot.empty
      end

      def write_snapshot(name, snapshot)
        FileUtils.mkdir_p(dir)
        AtomicFile.write(snapshot_path(name), JSON.generate(snapshot.to_h))
        snapshot
      end

      # A fetch or a push that worked: a new revision, or the same text
      # fetched again (only fetched_at moves; its summary and wake are
      # ignored). Clears the error.
      # @return [Snapshot] the one written
      def record_text(name, fetched, now: Time.now)
        previous = snapshot(name)
        revision = ContextSources.revision_of(fetched.text)
        stamp = now.utc.iso8601
        written = if revision == previous.revision
                    previous.with(fetched_at: stamp, checked_at: stamp, error: nil, error_since: nil)
                  else
                    Snapshot.new(text: fetched.text, revision: revision, serial: previous.serial + 1, fetched_at: stamp,
                                 checked_at: stamp, summary: fetched.summary || ContextSources.plain_summary(previous.text, fetched.text),
                                 wake: fetched.wake, wake_serial: fetched.wake ? previous.serial + 1 : previous.wake_serial,
                                 hint: fetched.hint || previous.hint, error: nil, error_since: nil)
                  end
        write_snapshot(name, written)
      end

      # Run the block holding <name>.lock (blocking), the lock a fetch
      # holds while it runs and records: a push's read-modify-write of the
      # snapshot (its serial) doesn't interleave with another writer.
      def locked(name)
        FileUtils.mkdir_p(dir)
        File.open(lock_path(name), File::RDWR | File::CREAT, 0o644) do |lock|
          lock.flock(File::LOCK_EX)
          yield
        end
      end

      # A fetch that failed: the last good text stays.
      # @return [Snapshot] the one written
      def record_error(name, message, now: Time.now)
        previous = snapshot(name)
        # Microseconds: two runs of failures never share a start.
        stamp = now.utc.iso8601(6)
        write_snapshot(name, previous.with(error: ContextSources.one_line(message, LINE_MAX_CHARS),
                                           error_since: previous.error_since || stamp, checked_at: stamp))
      end

      def declined_path(name) = File.join(dir, DECLINED_DIR, ContextSources.check_name!(name))

      def decline(name, hint)
        FileUtils.mkdir_p(File.join(dir, DECLINED_DIR))
        AtomicFile.write(declined_path(name), "#{hint}\n")
      end

      # Clears the declined marker of +name+ and any whose hint is +hint+
      # (the user's explicit attach: a URL declined under another name).
      def undecline(name, hint: nil)
        FileUtils.rm_f(declined_path(name))
        folder = File.join(dir, DECLINED_DIR)
        return if hint.to_s.empty? || !Dir.exist?(folder)

        Dir.children(folder).each do |file|
          path = File.join(folder, file)
          FileUtils.rm_f(path) if File.read(path).strip == hint
        rescue SystemCallError
          nil
        end
      end

      def candidate_path(name) = File.join(dir, CANDIDATES_DIR, "#{ContextSources.check_name!(name)}.json")

      # Session only: records +candidate+ unless one of its name is here
      # already (the first proposal stays as it was). Neither an add nor a
      # decline clears it; deleting the session does.
      # @return [Candidate] the one recorded (+candidate+ or the earlier one)
      def add_candidate(candidate)
        existing = candidate(candidate.name)
        return existing if existing

        FileUtils.mkdir_p(File.join(dir, CANDIDATES_DIR))
        AtomicFile.write(candidate_path(candidate.name), "#{JSON.generate(candidate.to_h)}\n")
        candidate
      end

      # @return [Candidate, nil]
      def candidate(name)
        data = ContextSources.read_json(candidate_path(name))
        data ? Candidate.from_h(name, data) : nil
      end

      # Removes the candidate +name+ (an attached source of its name stays).
      # @return [Boolean] whether there was one
      def remove_candidate(name)
        path = candidate_path(name)
        existed = File.exist?(path)
        FileUtils.rm_f(path)
        existed
      end

      # @return [Array<Candidate>] by name
      def candidates
        folder = File.join(dir, CANDIDATES_DIR)
        return [] unless Dir.exist?(folder)

        Dir.children(folder).sort.filter_map do |file|
          name = file.delete_suffix(".json")
          candidate(name) if file.end_with?(".json") && name.match?(NAME_RE) && !RESERVED_NAMES.include?(name)
        end
      end

      # Session only: the markers and the worker's subscription file.
      def muted?(name) = File.exist?(File.join(dir, MUTED_DIR, ContextSources.check_name!(name)))

      def mute(name)
        FileUtils.mkdir_p(File.join(dir, MUTED_DIR))
        FileUtils.touch(File.join(dir, MUTED_DIR, ContextSources.check_name!(name)))
      end

      def unmute(name) = FileUtils.rm_f(File.join(dir, MUTED_DIR, ContextSources.check_name!(name)))

      # @return [Hash{String => Subscription}]
      def subscriptions
        data = ContextSources.read_json(File.join(dir, SUBSCRIPTIONS_FILE)) || {}
        data.to_h { |name, value| [name, Subscription.from_h(name, value.is_a?(Hash) ? value : {})] }
      end

      def subscription(name) = subscriptions[name] || Subscription.blank(name)

      # Only the session's worker (its absorb step, its context_read) calls this.
      def write_subscriptions(subs)
        FileUtils.mkdir_p(dir)
        AtomicFile.write(File.join(dir, SUBSCRIPTIONS_FILE), JSON.generate(subs.transform_values(&:to_h)))
      end

      # What a continue left with the previous link (ContextSources.move).
      # @return [Array<Left>] none without the file
      def left
        rows = ContextSources.read_json_value(File.join(dir, LEFT_FILE))
        Array(rows).filter_map { |row| Left.from_h(row) if row.is_a?(Hash) && row["name"].is_a?(String) }
      end

      def write_left(rows)
        FileUtils.mkdir_p(dir)
        AtomicFile.write(File.join(dir, LEFT_FILE), JSON.generate(rows.map(&:to_h)))
      end

      def update_subscription(name)
        subs = subscriptions
        subs[name] = yield(subs[name] || Subscription.blank(name))
        write_subscriptions(subs)
        subs[name]
      end
    end

    # A source a move left behind (ContextSources.move): its +name+ and
    # +why+, :pushed (derived: its writer holds the old id) or :not_movable
    # (its movable: false).
    Stayed = Data.define(:name, :why) do
      def label = why == :pushed ? "pushed" : "not movable"
    end
    # A source a continue left with the previous link (+from+), as the new
    # link's left.json keeps it: its +name+ and +hint+, the snapshot's (a
    # pushed hint) else the source's. ctx.context.left_behind reads it.
    Left = Data.define(:name, :hint, :from) do
      def to_h = { "name" => name, "hint" => hint, "from" => from }.compact

      def self.from_h(data) = new(name: data["name"].to_s, hint: data["hint"]&.to_s, from: data["from"]&.to_s)
    end

    # A send's id (Plugin::Peer.send_id), as a peer's message names it
    # (PeerMailbox: its re).
    RE_RE = /\A[a-z0-9-]{1,32}\z/

    # What ContextSources.move did: the names it took to the new session
    # (+moved+) and the sources it left (+stayed+, Stayed).
    Moved = Data.define(:moved, :stayed) do
      def self.none = new(moved: [], stayed: [])

      def empty? = moved.empty? && stayed.empty?

      # The new session's note (one sentence each, no instructions); nil
      # when nothing moved or stayed.
      # @param from [String] the session the sources came from
      def note_text(from)
        return nil if empty?

        lines = []
        lines << "Context moved with this session: #{moved.join(", ")}." unless moved.empty?
        lines << "Left with #{from.to_s[0, 8]}: #{left_words.join(", ")}." unless stayed.empty?
        lines.join(" ")
      end

      # Each stayed source with why.
      def left_words = stayed.map { |stayed| "#{stayed.name} (#{stayed.label})" }

      # A UI's few words (chi send --new --continues); nil for nothing.
      def words
        parts = []
        parts << "context moved: #{moved.join(", ")}" unless moved.empty?
        parts << "context stayed: #{stayed.map(&:name).join(", ")}" unless stayed.empty?
        parts.empty? ? nil : parts.join("; ")
      end

      # chi web's continue answer (moved_context).
      def to_h = { "moved" => moved, "stayed" => stayed.map { |s| { "name" => s.name, "why" => s.label } } }

      # @param data [Hash, nil] #to_h's; nil (an older chi web): nil
      def self.from_h(data)
        return nil unless data.is_a?(Hash)

        stayed = Array(data["stayed"]).filter_map do |row|
          next unless row.is_a?(Hash)

          Stayed.new(name: row["name"].to_s, why: row["why"] == "pushed" ? :pushed : :not_movable)
        end
        new(moved: Array(data["moved"]).map(&:to_s), stayed: stayed)
      end
    end

    module_function

    # Takes the movable sources of session +from+'s own location
    # (Source#movable?) to session +to+, the new link of a continue or a
    # plugin fork (+mode+ :continue or :fork), before +to+'s worker starts:
    # each one's source and snapshot (a plain read: writes are AtomicFile
    # renames; never Location#locked, which a fetch holds for its whole
    # command), every declined/ and muted/ marker (the user's choices),
    # and a subscription per source moved. A continue's says nothing seen
    # (the new link's first absorb gives the Attached note) at the
    # snapshot's serial (an old wake doesn't wake it). A fork's is what
    # its +seed+ (the fork's messages) last had: the newest note about the
    # source (its note_id, ContextAbsorber#text_note_id), else as a
    # continue's. Never candidates/, lock files, or a source +to+ has
    # already (it wins). A continue's link keeps what stayed in left.json
    # (Left, Location#left).
    # @param seed [Array<Hash>] a fork's messages
    # @return [Moved]
    def move(from:, to:, mode:, state_dir:, seed: nil)
      raise ArgumentError, "mode is :continue or :fork, not #{mode.inspect}" unless %i[continue fork].include?(mode)

      source_loc = session_location(from, state_dir: state_dir)
      target = session_location(to, state_dir: state_dir)
      return Moved.none unless Dir.exist?(source_loc.dir)

      moved = []
      stayed = []
      left = []
      subs = {}
      source_loc.sources.each do |source|
        unless source.movable?
          stayed << Stayed.new(name: source.name, why: source.movable.nil? ? :pushed : :not_movable)
          left << Left.new(name: source.name, hint: source_loc.snapshot(source.name).hint || source.hint, from: from)
          next
        end
        next if File.exist?(target.source_path(source.name))

        snapshot = copy_source(source, from: source_loc, to: target) or next
        subs[source.name] = moved_subscription(source.name, snapshot, mode == :fork ? seed : nil)
        moved << source.name
      end
      [DECLINED_DIR, MUTED_DIR].each { |folder| copy_markers(source_loc.dir, target.dir, folder) }
      target.write_subscriptions(target.subscriptions.merge(subs)) unless subs.empty?
      target.write_left(left) if mode == :continue && !left.empty?
      Moved.new(moved: moved, stayed: stayed)
    end

    # The source's file and its snapshot's (when it has one), as they are.
    # @return [Snapshot, nil] the snapshot copied (Snapshot.empty: none);
    #   nil when the source went meanwhile (nothing copied)
    def copy_source(source, from:, to:)
      source_raw = File.read(from.source_path(source.name))
      snapshot_path = from.snapshot_path(source.name)
      snapshot_raw = File.file?(snapshot_path) ? File.read(snapshot_path) : nil
      FileUtils.mkdir_p(to.dir)
      AtomicFile.write(to.snapshot_path(source.name), snapshot_raw) if snapshot_raw
      AtomicFile.write(to.source_path(source.name), source_raw)
      data = snapshot_raw && read_json_text(snapshot_raw)
      data ? Snapshot.from_h(data) : Snapshot.empty
    rescue SystemCallError
      nil
    end

    def read_json_text(raw)
      data = JSON.parse(raw)
      data.is_a?(Hash) ? data : nil
    rescue JSON::ParserError
      nil
    end

    def copy_markers(from_dir, to_dir, folder)
      source = File.join(from_dir, folder)
      return unless Dir.exist?(source)

      Dir.children(source).each do |name|
        next unless name.match?(NAME_RE)

        path = File.join(to_dir, folder, name)
        next if File.exist?(path)

        FileUtils.mkdir_p(File.dirname(path))
        AtomicFile.write(path, File.read(File.join(source, name)))
      rescue SystemCallError
        next
      end
    end

    # A moved source's subscription in the new session (#move).
    def moved_subscription(name, snapshot, seed)
      blank = Subscription.blank(name).with(seen_serial: snapshot.serial)
      held = seed && seed_note(name, seed)
      return blank unless held

      serial, prefix = held
      same = snapshot.serial == serial && snapshot.revision.to_s.start_with?(prefix)
      # A partial revision differs from every full one: an Updated note follows.
      Subscription.blank(name).with(seen: same ? snapshot.revision : prefix, seen_serial: serial)
    end

    # The serial and revision prefix of the newest text note about +name+
    # in +messages+ (ContextAbsorber's note_id, ctx-<name>-<serial>-<rev12>).
    # @return [Array(Integer, String), nil]
    def seed_note(name, messages)
      pattern = /\Actx-#{Regexp.escape(name)}-(\d+)-(\h{12})\z/
      Array(messages).reverse_each do |message|
        next unless message.is_a?(Hash)

        context_source = message.key?(:context_source) ? message[:context_source] : message["context_source"]
        next unless context_source == name

        note_id = (message.key?(:note_id) ? message[:note_id] : message["note_id"]).to_s
        match = pattern.match(note_id) or next
        return [match[1].to_i, match[2]]
      end
      nil
    end

    # <state dir>/context; +state_dir+ is the sessions dir (SessionPaths.default_state_dir).
    def root(state_dir: nil)
      File.join(File.dirname(state_dir || SessionPaths.default_state_dir), DIR)
    end

    def session_location(session_id, state_dir: nil)
      Location.new(scope: "session", dir: File.join(root(state_dir: state_dir), "sessions", SessionPaths.check_id!(session_id)),
                   key: session_id)
    end

    def project_location(project_key, state_dir: nil)
      Location.new(scope: "project", dir: File.join(root(state_dir: state_dir), "projects", project_key.to_s), key: project_key)
    end

    # The project a session's sources come from: nil when it is in no repo.
    # @param project_root [String, nil] Session#project_root
    # @param project_id [String, nil] Session#project_id (a marked project's
    #   id keys its folder: MemoryPaths.key_for)
    def project_location_for(project_root, project_id: nil, state_dir: nil, env: ENV)
      return nil if project_root.to_s.empty?

      project_location(MemoryPaths.key_for(root: project_root, id: project_id, env: env), state_dir: state_dir)
    end

    # A session's sources: its own, then the project's it doesn't shadow
    # (+shadowed+ lists those too, marked).
    # @return [Array<Attached>]
    def attached(session_id, project_root:, project_id: nil, state_dir: nil, shadowed: false)
      own = session_location(session_id, state_dir: state_dir)
      list = own.sources.map { |source| Attached.new(source: source, location: own, shadowed: false) }
      project = project_location_for(project_root, project_id: project_id, state_dir: state_dir)
      return list unless project

      names = list.map(&:name)
      project.sources.each do |source|
        hidden = names.include?(source.name)
        list << Attached.new(source: source, location: project, shadowed: hidden) if !hidden || shadowed
      end
      list
    end

    # Where a project's source runs: the project root when it is a checkout
    # (its .git is there) or a marked folder (MemoryPaths::MARKER), else
    # +fallback+ (the session's folder): a bare
    # repo, proj/.bare or --separate-git-dir makes the root the git dir
    # itself (MemoryPaths.project_root), and a command run there sees no
    # files.
    def project_cwd(project_root, fallback)
      root = project_root.to_s
      checkout = !root.empty? && [".git", MemoryPaths::MARKER].any? { |name| File.exist?(File.join(root, name)) }
      checkout ? root : fallback
    end

    # A deleted session's sources, snapshots, subscriptions and markers.
    # @return [Array<String>] the paths removed
    def remove_session(session_id, state_dir: nil)
      return [] unless SessionPaths.valid_id?(session_id.to_s)

      dir = session_location(session_id, state_dir: state_dir).dir
      return [] unless Dir.exist?(dir)

      FileUtils.rm_rf(dir)
      [dir]
    rescue SystemCallError
      []
    end

    # @return [String] +name+
    # @raise [Invalid]
    def check_name!(name)
      name = name.to_s
      unless name.match?(NAME_RE)
        raise Invalid, "#{name.inspect} isn't a source name: lowercase letters, digits and -, up to 40, starting with a letter or digit"
      end
      raise Invalid, "#{name} is a reserved name" if RESERVED_NAMES.include?(name)

      name
    end

    # @raise [Invalid] below MIN_EVERY_SECONDS or not a number
    def check_every!(value)
      return nil if value.nil?

      seconds = Integer(value.to_s, 10, exception: false)
      raise Invalid, "--every takes seconds, not #{value.inspect}" unless seconds
      raise Invalid, "--every is #{seconds}; the least is #{MIN_EVERY_SECONDS} seconds" if seconds < MIN_EVERY_SECONDS

      seconds
    end

    def revision_of(text) = Digest::SHA256.hexdigest(text.to_s)

    # The contract: stdout that parses as a JSON object with a string "text"
    # is {text, summary, wake, hint}; anything else is all text. Unknown
    # keys are ignored (an older peer skill's re among them); summary and
    # hint become one line, cut.
    # @return [Fetched]
    # @raise [Invalid] nothing to keep (empty, or over TEXT_MAX_BYTES)
    def parse_output(raw)
      raw = raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub
      data = json_object(raw)
      fetched = if data.is_a?(Hash) && data["text"].is_a?(String)
                  Fetched.new(text: data["text"].scrub, summary: one_line(data["summary"], SUMMARY_MAX_CHARS),
                              wake: data["wake"] == true, hint: one_line(data["hint"], LINE_MAX_CHARS))
                else
                  Fetched.new(text: raw, summary: nil, wake: false, hint: nil)
                end
      raise Invalid, "the output is empty" if fetched.text.strip.empty?
      if fetched.text.bytesize > TEXT_MAX_BYTES
        raise Invalid, "the text is #{fetched.text.bytesize} bytes; the limit is 1 MiB (#{TEXT_MAX_BYTES} bytes)"
      end

      fetched
    end

    # A send ref (a peer message's re): a String of RE_RE, else nil.
    def send_ref(value) = value.is_a?(String) && value.match?(RE_RE) ? value : nil

    def json_object(raw)
      return nil unless raw.lstrip.start_with?("{")

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    # chi's summary of a plain-text change: "content changed (+12/−3 lines)",
    # or the size of the first text.
    def plain_summary(before, after)
      return "#{after.lines.size} #{after.lines.size == 1 ? "line" : "lines"} of text" if before.nil?

      require_relative "text_diff"
      diff = TextDiff.unified(before, after, max_lines: 0, max_bytes: 0)
      "content changed (+#{diff[:added]}/−#{diff[:removed]} lines)"
    end

    # One line, whitespace collapsed, cut at +max+ chars with "…"; nil for blank.
    def one_line(value, max)
      return nil unless value.is_a?(String)

      line = value.scrub.gsub(/\s+/, " ").strip
      return nil if line.empty?

      line.length > max ? "#{line[0, max - 1]}…" : line
    end

    def read_json(path)
      data = read_json_value(path)
      data.is_a?(Hash) ? data : nil
    end

    # The JSON value in +path+; nil when there is none or it isn't JSON.
    def read_json_value(path)
      return nil unless File.file?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError, SystemCallError
      nil
    end
  end
end
