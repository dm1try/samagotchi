# frozen_string_literal: true

require_relative "loader"

module Samagotchi
  module Plugin
    # A hook failure that marked a version (KeptVersions#failed): the hook's
    # label and "Class: message", strings only (an error object may be of a
    # class the old load defined, and would keep it alive). The label may be
    # a prompt section's ("prompt section NAME (bundle B)", or "prompt
    # section NAME" from a reload's refusal: plan K1b); every reader prints
    # it as a label, so the wire's kind stays "hook".
    HookFailure = Data.define(:hook, :error)

    # One file of a kept version: its +name+ as the manifest names it, the
    # +path+ errors and backtraces show, and its raw +bytes+ as read (binary,
    # frozen): loaded again through Source.of_texts, they hash the same.
    KeptFile = Data.define(:name, :path, :bytes)

    # One version of a bundle's plugin this worker read (hot reload B), by
    # its code hash. Plain data: strings, symbols, numbers, a Time; never the
    # namespace, the plugin object or anything it registered, else the old
    # load's classes would stay. Three separate facts, since a version may
    # be loaded and asked about at once (going back to a version whose
    # tools differ asks first):
    #   ran, ran_at  it loaded: the order and the time it last became the
    #                running version (nil: it never loaded); --back, the
    #                list and the cap go by it
    #   failure      HookFailure, nil: a hook or a prompt section of it
    #                failed (stays while the worker runs)
    #   asked        the last question about a tool or prompt text change for this bundle
    #                is about it (display only): cleared by a newer question
    #                or a switch of the bundle; a question nobody answers
    #                gives no signal, so it stays until one of those
    #   was_asked    a question was about it once (stays): a --to HASH
    #                --yes for it later applies an earlier question
    # A refused version has none of the three, only +refused+ (why).
    #   origin       Origin: where its bytes were first read from
    #   files        its KeptFiles in load order, nil when it holds none:
    #                refused before it ran, or dropped by the cap
    #   plugin_file  the plugin file's name (the last of the files)
    #   recent       its last run, question or read, in order (the cap;
    #                a read moves it too: what is being tried now stays)
    #   at_start     the version the Engine started on
    KeptVersion = Data.define(:bundle, :code_hash, :origin, :files, :plugin_file, :ran, :ran_at, :failure, :asked,
                              :was_asked, :refused, :recent, :at_start, :differs) do
      def initialize(bundle:, code_hash:, origin:, files:, plugin_file:, ran:, ran_at:, failure:, asked:, was_asked:,
                     refused:, recent:, at_start:, differs: [])
        super(bundle: bundle, code_hash: code_hash, origin: origin, files: files, plugin_file: plugin_file, ran: ran,
              ran_at: ran_at, failure: failure, asked: asked, was_asked: was_asked, refused: refused, recent: recent,
              at_start: at_start, differs: Array(differs).freeze)
      end

      def loaded? = !ran.nil?

      # Its bytes went with the cap (a refused one never kept them).
      def dropped? = files.nil? && refused.nil?

      # A way back may load it: it loaded, holds its bytes, and no hook of
      # it was seen to raise.
      def good? = loaded? && !files.nil? && failure.nil?

      # Its bytes as a Source to load again (Source.of_texts from the raw
      # bytes: the same hash), nil when it holds none.
      def source = files && Source.of_texts(files.map { |file| [file.name, file.path, file.bytes] })
    end

    # The versions of each bundle's plugin one Engine read (hot reload B):
    # kept in the worker's memory only and gone with it (the owner's choice;
    # one object, so keeping them on disk later changes no caller). The
    # same bytes are kept once, by their hash. Per bundle, the bytes of
    # three versions are never dropped: the start one, the running one and
    # the one --back would load now (#last_good); of the others, the KEEP
    # that ran or were asked about most recently keep theirs, and an older
    # one drops its bytes and stays in the list (KeptVersion#dropped?).
    # Of the versions holding no bytes (dropped, or refused), the LISTED
    # newest by their last run, question or read stay listed; older ones
    # are forgotten (the list and every answer that carries it stay
    # bounded); never the three kept ones.
    # A held hash (#hold: an agent's switch that waits for its turn's end,
    # plan D) keeps its bytes and its line until it is released, whatever
    # the cap and a refusal say.
    # Thread-safe: a hook failure marks from any thread.
    class KeptVersions
      # How many versions besides the three kept ones keep their bytes, per
      # bundle.
      KEEP = 20
      # How many versions holding no bytes stay listed, per bundle.
      LISTED = 50

      # The most characters of a refusal's why or a failure's hook and
      # error a version keeps: its line stays after its bytes drop, so its
      # text is bounded.
      TEXT = 500

      def initialize(keep: KEEP, listed: LISTED)
        @keep = keep
        @listed = listed
        @lock = Mutex.new
        @versions = Hash.new { |hash, bundle| hash[bundle] = {} }
        @running = {}
        # bundle => {code_hash => how many holds}
        @held = Hash.new { |hash, bundle| hash[bundle] = Hash.new(0) }
        @seq = 0
      end

      # Hold +code_hash+'s bytes (an agent's switch from its read until it
      # ran, was denied or dropped, plan D): #trim and #refused leave it as
      # it is. Holds count: each #hold wants its own #release.
      # @return [void]
      def hold(bundle, code_hash)
        @lock.synchronize { @held[bundle.to_s][code_hash.to_s] += 1 }
        nil
      end

      # One hold of +code_hash+ ends; the cap applies to it again once none
      # is left. A release with no hold does nothing.
      # @return [void]
      def release(bundle, code_hash)
        @lock.synchronize do
          bundle = bundle.to_s
          # fetch: the default block would leave an empty entry behind.
          holds = @held.fetch(bundle, nil)
          next unless holds&.key?(code_hash.to_s)

          holds[code_hash.to_s] -= 1
          holds.delete(code_hash.to_s) unless holds[code_hash.to_s].positive?
          @held.delete(bundle) if holds.empty?
          trim(bundle)
        end
        nil
      end

      # Forget an unheld version that was only staged for an attempt that
      # never loaded it. Running and held versions are never removed.
      def discard(bundle, code_hash)
        @lock.synchronize do
          bundle = bundle.to_s
          next if @running[bundle] == code_hash.to_s || held_locked?(bundle, code_hash)

          versions = @versions.fetch(bundle, nil)
          versions&.delete(code_hash.to_s)
          @versions.delete(bundle) if versions && versions.empty?
        end
        nil
      end

      # Whether +code_hash+ is held (#hold).
      def held?(bundle, code_hash) = @lock.synchronize { @held.key?(bundle.to_s) && @held[bundle.to_s].key?(code_hash.to_s) }

      # Keep +source+'s bytes before they are evaluated (read → hash →
      # keep → evaluate). A version kept before keeps its facts and origin,
      # and holds its bytes again if it had dropped them.
      # @param origin [Origin]
      # @return [KeptVersion]
      def keep(bundle, source, origin:, differs: nil)
        @lock.synchronize { keep_locked(bundle.to_s, source, origin, at_start: false, differs: differs) }
      end

      # A load ran (the Engine's Registries#loaded, with its LoadRecord):
      # its version is kept (the first of the Engine's start is its start
      # version) and becomes the running one, now: a --back is a run too.
      # Its question, if one was open, is answered.
      # @param record [LoadRecord] with its source
      # @return [KeptVersion, nil] nil for a record without its source
      def ran(record)
        return nil unless record.source

        bundle = record.bundle.to_s
        origin = record.origin || Origin.new(kind: :start)
        @lock.synchronize do
          version = keep_locked(bundle, record.source, origin, at_start: origin.kind == :start)
          @running[bundle] = version.code_hash
          seq = next_seq
          clear_asked(bundle) # the bundle switched: no question of it stands
          put(@versions[bundle][version.code_hash].with(ran: seq, ran_at: Time.now, refused: nil, recent: seq))
          trim(bundle)
          @versions[bundle][version.code_hash]
        end
      end

      # Nothing of +bundle+ runs now (a test bundle taken out: /reload NAME
      # --out). The version that ran stays, a loaded one like any other, so
      # #last_good is the one that just left and the cap keeps its bytes as
      # --back's; an open question of the bundle is answered.
      # @return [void]
      def out(bundle)
        @lock.synchronize do
          bundle = bundle.to_s
          @running.delete(bundle)
          clear_asked(bundle)
          trim(bundle)
        end
        nil
      end

      # The version was refused (a syntax error, out of scope, a guard): it
      # drops its bytes and keeps its line, with why. One that loaded before
      # stays as it was: the refusal isn't about its bytes; so does a held
      # one (#hold: its switch's own answer says why).
      # @param why [String]
      # @return [KeptVersion, nil]
      def refused(bundle, code_hash, why)
        update(bundle, code_hash) do |version|
          version.loaded? || held_locked?(version.bundle, code_hash) ? version : version.with(refused: why.to_s[0, TEXT], files: nil, asked: false)
        end
      end

      # A question about a tool or prompt text change is open for it: it keeps its bytes,
      # so applying the question loads exactly them.
      # @return [KeptVersion, nil]
      def asked(bundle, code_hash)
        update(bundle, code_hash) do |version|
          clear_asked(version.bundle) # a newer question replaces the one before
          version.with(asked: true, was_asked: true, refused: nil, recent: next_seq)
        end
      end

      # A hook (or a prompt section: plan K1b) of +code_hash+'s load failed:
      # mark the version failed, once.
      # @return [Boolean] whether this marked it (false: marked before, or
      #   not a version kept here)
      def failed(bundle, code_hash, hook:, error:)
        @lock.synchronize do
          bundle = bundle.to_s
          version = @versions.fetch(bundle, {})[code_hash]
          next false if version.nil? || version.failure

          put(version.with(failure: HookFailure.new(hook: hook.to_s[0, TEXT], error: error.to_s[0, TEXT])))
          trim(bundle) # the --back target may have changed
          true
        end
      end

      # @return [KeptVersion, nil] the version that runs now
      def running(bundle) = read(bundle) { |versions, running| versions[running] }

      # @return [KeptVersion, nil] the version the Engine started on
      def start_version(bundle) = read(bundle) { |versions, _| versions.values.find(&:at_start) }

      # The versions whose hash starts with +prefix+ (hex), dropped and
      # refused ones too: the caller tells none, several and a dropped one
      # apart. [] for a prefix that isn't hex.
      # @return [Array<KeptVersion>]
      def matching(bundle, prefix)
        prefix = prefix.to_s.downcase
        return [] unless prefix.match?(/\A\h+\z/)

        list(bundle).select { |version| version.code_hash.start_with?(prefix) }
      end

      # What --back loads: the version that was the running one most
      # recently, other than the running one (+except+: other than that
      # hash, a version a reload is switching to), that loaded, holds its
      # bytes and is not marked failed. nil: none.
      # @return [KeptVersion, nil]
      def last_good(bundle, except: nil) = read(bundle) { |versions, running| last_good_in(versions, except || running) }

      # Every version of +bundle+ kept here: the ones that loaded by the
      # time they last became the running one, the newest first, then the
      # others (refused, or read and not loaded) by their last read.
      # @return [Array<KeptVersion>]
      def list(bundle) = read(bundle) { |versions, _| sorted(versions) }

      # #list and the running version's hash, read as one moment (a switch
      # or a refusal between two reads would show in only one).
      # @return [Array(Array<KeptVersion>, String)] the list, and nil when none runs
      def list_and_running(bundle) = read(bundle) { |versions, running| [sorted(versions), running] }

      # The bundles with a version kept here.
      # @return [Array<String>]
      def bundles = @lock.synchronize { @versions.keys.reject { |bundle| @versions[bundle].empty? } }

      private

      def keep_locked(bundle, source, origin, at_start:, differs: nil)
        hash = source.code_hash
        old = @versions[bundle][hash]
        version = if old
                    # Its bytes held again: no longer refused (a refusal
                    # keeps no bytes), until its next outcome says so.
                    old.with(files: old.files || files_of(source), refused: old.files ? old.refused : nil, recent: next_seq,
                             differs: differs.nil? ? old.differs : Array(differs).freeze)
                  else
                    KeptVersion.new(bundle: bundle, code_hash: hash, origin: origin, files: files_of(source),
                                    plugin_file: source.files.last&.name, ran: nil, ran_at: nil, failure: nil, asked: false,
                                    was_asked: false,
                                    refused: nil, recent: next_seq, at_start: at_start && @versions[bundle].values.none?(&:at_start),
                                    differs: Array(differs))
                  end
        put(version)
        trim(bundle)
        @versions[bundle][hash]
      end

      def held_locked?(bundle, code_hash) = @held.key?(bundle) && @held[bundle].key?(code_hash)

      # No version of +bundle+ has a question open (under the lock).
      def clear_asked(bundle)
        @versions[bundle].each_value { |version| put(version.with(asked: false)) if version.asked }
      end

      def files_of(source)
        source.files.map { |file| KeptFile.new(name: file.name, path: file.path, bytes: file.raw) }.freeze
      end

      def last_good_in(versions, running)
        versions.values.reject { |version| version.code_hash == running }.select(&:good?).max_by(&:ran)
      end

      def update(bundle, code_hash)
        @lock.synchronize do
          bundle = bundle.to_s
          version = @versions.fetch(bundle, {})[code_hash]
          next nil unless version

          put(yield(version))
          trim(bundle)
          @versions[bundle][code_hash]
        end
      end

      def sorted(versions) = versions.values.sort_by { |version| [version.ran ? 0 : 1, -(version.ran || version.recent)] }

      def read(bundle)
        @lock.synchronize do
          bundle = bundle.to_s
          yield(@versions.fetch(bundle, {}), @running[bundle])
        end
      end

      def put(version)
        @versions[version.bundle][version.code_hash] = version
      end

      def next_seq = (@seq += 1)

      # The cap: the start, the running, the --back and the held versions
      # keep their bytes; of the others, the KEEP most recent.
      def trim(bundle)
        versions = @versions[bundle]
        running = @running[bundle]
        back = last_good_in(versions, running)&.code_hash
        kept = [running, back, *(@held.key?(bundle) ? @held[bundle].keys : [])]
        holders = versions.values.select(&:files).reject { |version| version.at_start || kept.include?(version.code_hash) }
        holders.sort_by { |version| -version.recent }.drop(@keep).each { |version| put(version.with(files: nil)) }
        bare = versions.values.reject { |version| version.files || version.at_start || kept.include?(version.code_hash) }
        bare.sort_by { |version| -version.recent }.drop(@listed).each { |version| versions.delete(version.code_hash) }
      end
    end
  end
end
