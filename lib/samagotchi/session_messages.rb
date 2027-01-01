# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require_relative "atomic_file"
require_relative "session_field"
require_relative "session_paths"
require_relative "log"

module Samagotchi
  # A session's conversation as its file holds it: how messages are written
  # to <id>.json and read back from it. Session (.load, #save, #to_h) and the
  # readers that parse a session file themselves (TurnExcerpts, SessionStats,
  # `chi bundle try`'s trace) go through it, so a change of where messages
  # live is a change here. A parsed file becomes a Session in one place,
  # Session.from_file (.load, .summary_from_file, MemoryUsage and the
  # report scripts, which parse the files themselves), which asks .of_file.
  #
  # Two forms, string-keyed hashes scrubbed to valid UTF-8 in both (in
  # memory they have symbol keys, .restore):
  #
  # - inline: the file's "messages" key (#save's bytes are pinned by
  #   spec/session_messages_spec.rb). What a save writes while
  #   session.split_messages is off (set false to keep new sessions inline).
  # - split: the messages in their own file beside it, a generation
  #   <id>/messages-<gen8>.jsonl (one JSON.generate per line), which the
  #   file names in place of "messages": "messages_log" => {v: 1, file:,
  #   count:, bytes:}, the generation's committed lines. <id>.json is the one
  #   commit point: bytes past +bytes+ (a torn or unrecorded append) are
  #   ignored, and a generation it doesn't name is a stray. A save appends
  #   (truncating to the committed bytes first) when only lines were added
  #   since its last commit, else writes a new generation (File::EXCL, never
  #   changed after); the generation it replaced stays a stray for
  #   STRAY_GRACE, so a reader that parsed the older metadata still reads
  #   its committed bytes. A session read split is saved split whatever the
  #   setting says (Store).
  module SessionMessages
    KEY = "messages"
    LOG_KEY = "messages_log"
    LOG_VERSION = 1
    GENERATION_GLOB = "messages-*.jsonl"
    GENERATION_NAME = /\Amessages-[0-9a-f]{8}\.jsonl\z/
    # How long a generation no metadata names is kept (seconds since its
    # last write or its replacement): an in-flight rewrite's of another
    # process, or the one a reader's metadata named a moment ago.
    STRAY_GRACE = 60

    # The file's messages can't be read as written. A JSON::ParserError, so
    # every reader that counts a file that doesn't parse as unreadable (or
    # Session.load's "Session file corrupted") counts this alike.
    class Corrupt < JSON::ParserError; end

    # The generation the metadata named is gone: a later save replaced it
    # and the stray was removed. .parse reads <id>.json again, once.
    class Gone < Corrupt; end

    # What "messages_log" says: the generation's file and its committed
    # lines (+count+) and bytes.
    Generation = Data.define(:file, :count, :bytes) do
      # @raise [Corrupt] not a version 1 log
      def self.from(raw)
        sizes = raw.is_a?(Hash) ? raw.values_at("count", "bytes") : []
        valid = raw.is_a?(Hash) && raw["v"] == LOG_VERSION && GENERATION_NAME.match?(raw["file"].to_s) &&
                sizes.all? { |size| size.is_a?(Integer) && !size.negative? }
        raise Corrupt, "#{LOG_KEY} is not a version #{LOG_VERSION} log: #{raw.inspect[0, 200]}" unless valid

        new(file: raw["file"], count: raw["count"], bytes: raw["bytes"])
      end

      def to_file = { "v" => LOG_VERSION, "file" => file, "count" => count, "bytes" => bytes }

      # The committed lines of this generation in +dir+ (UTF-8, frozen,
      # without their newline).
      # @raise [Gone] the file isn't there
      # @raise [Corrupt] shorter than +bytes+, or not +count+ whole lines
      def read(dir)
        text = File.open(File.join(dir, file), "rb") do |io|
          short!(io.size)
          io.read(bytes).to_s.force_encoding(Encoding::UTF_8)
        end
        lines = text.split("\n", -1)
        raise Corrupt, "#{file}'s committed bytes don't end a line" unless lines.pop.to_s.empty?
        raise Corrupt, "#{file} holds #{lines.size} lines, its log says #{count}" unless lines.size == count

        lines.each(&:freeze)
      rescue Errno::ENOENT
        raise Gone, "#{file} is gone"
      end

      # What a read without the messages checks (a listing's): the file is
      # there and holds its committed bytes. A stat, nothing read.
      # @raise [Gone] the file isn't there
      # @raise [Corrupt] shorter than +bytes+
      def check(dir)
        short!(File.size(File.join(dir, file)))
      rescue Errno::ENOENT
        raise Gone, "#{file} is gone"
      end

      private

      def short!(size)
        raise Corrupt, "#{file} holds #{size} of its #{bytes} committed bytes" if size < bytes
      end
    end

    # A file's messages as .load read them: +generation+ and +lines+ (its
    # committed ones) nil for inline messages.
    Loaded = Data.define(:messages, :generation, :lines)

    @locks = {}
    @locks_guard = Mutex.new

    # fcntl(2)'s F_FULLFSYNC (darwin's <sys/fcntl.h>), which Fcntl doesn't name.
    FULLFSYNC = 51

    module_function

    # +messages+ (symbol or string keys) as the file has them: string keys
    # (top level; nested hashes keep theirs, JSON writes them alike), valid
    # UTF-8.
    # @return [Array<Hash>]
    def dump(messages) = SessionField.scrub_utf8(messages.map { |msg| SessionField.stringify_keys(msg) })

    # The file's messages as a session holds them (symbol keys).
    # @param raw [Array<Hash>, nil] as parsed (string keys)
    # @return [Array<Hash>]
    def restore(raw) = Array(raw).map { |msg| symbolize(msg) }

    # Whether a session not read split is saved split (session.split_messages).
    def split?
      # Here, not at load: the readers that load this file alone (a page's
      # runtime.turn_excerpts) don't load the settings.
      require_relative "config"
      require_relative "degrade"
      # If config is unreadable, keep writes in the format every chi reads.
      Degrade.call(:config, "split_messages_unreadable", fallback: false) { Config.get("session.split_messages") == true }
    end

    # The saved messages of a session file already parsed (+data+, read from
    # +path+), as written: string keys. [] when +data+ holds none (or isn't a
    # session file's mapping).
    # @return [Array] the entries as they are (callers keep their own Hash checks)
    # @raise [Gone] the generation +data+ names is gone (.parse reads again)
    # @raise [Corrupt] it doesn't hold what +data+ says
    def of_file(data, path:) = load(data, path: path).messages

    # +data+'s messages (.of_file) with, for split ones, the generation and
    # its committed lines.
    # @return [Loaded]
    def load(data, path:)
      inline = data.is_a?(Hash) && data[KEY].is_a?(Array) ? data[KEY] : []
      return Loaded.new(messages: inline, generation: nil, lines: nil) unless data.is_a?(Hash) && data.key?(LOG_KEY)

      generation = Generation.from(data[LOG_KEY])
      lines = generation.read(dir_of(path))
      logged = begin
        lines.map { |line| JSON.parse(line) }
      rescue JSON::ParserError => e
        raise Corrupt, "#{generation.file}: #{e.message}"
      end
      Loaded.new(messages: reconcile(logged, inline), generation: generation, lines: lines)
    end

    # The session file at +path+ parsed, given to the block, whose value
    # this returns. A block that meets its generation gone (Gone) runs once
    # more on a fresh parse, so what it builds never mixes an older file's
    # fields with newer messages; a second miss raises.
    # @raise [JSON::ParserError, SystemCallError] as reading the file does
    def parse(path)
      retried = false
      begin
        yield JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))
      rescue Gone
        raise if retried

        retried = true
        retry
      end
    end

    # The saved messages of the session file at +path+ (string keys).
    # @raise [JSON::ParserError, SystemCallError] as reading the file does
    def read(path) = parse(path) { |data| of_file(data, path: path) }

    # The session folder beside the session file at +path+ (<id>.json).
    def dir_of(path) = path.delete_suffix(SessionPaths::FILE_EXT)

    # The folder's strays no metadata names and that are older than
    # STRAY_GRACE (the retention sweep's pass over every session dir): a
    # session whose last save was a rewrite (a continue's head and its
    # copy, an archived chain) is never saved again for Store#sweep to
    # take them. +path+ is <id>.json. The generation it names is never
    # removed, and one younger than STRAY_GRACE is an in-flight rewrite's
    # (replaced files carry their replacement's time) or a reader's moment
    # ago, so kept: the same contract Store#sweep keeps under the save
    # lock, and the same cross-process safety — a rewrite names its new
    # generation before it times the replaced one, and a reader that
    # parsed older metadata re-reads (.parse). Metadata that doesn't
    # parse, or names a malformed log, leaves the folder alone: what it
    # names can't be told.
    # @return [Array<String>] the removed generation file names
    def sweep_strays(path)
      data = begin
        JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))
      rescue JSON::ParserError, SystemCallError
        nil
      end
      return [] unless data.is_a?(Hash)

      named = begin
        data[LOG_KEY] ? Generation.from(data[LOG_KEY]).file : nil
      rescue Corrupt
        nil
      end
      return [] if data.key?(LOG_KEY) && named.nil?

      cutoff = Time.now - STRAY_GRACE
      removed = []
      Dir.glob(File.join(dir_of(path), GENERATION_GLOB)).each do |stray|
        next if File.basename(stray) == named
        next unless File.mtime(stray) < cutoff

        File.unlink(stray)
        removed << File.basename(stray)
      rescue SystemCallError
        nil
      end
      removed
    end

    # The text of a split session file: +file+ (a session file's mapping)
    # with +generation+'s messages_log in place of its messages.
    def file_text(file, generation)
      meta = file.except(LOG_KEY).to_h { |key, value| key == KEY ? [LOG_KEY, generation.to_file] : [key, value] }
      "#{JSON.pretty_generate(meta)}\n"
    end

    # Convert the session file at +path+ to split in place (StorageMigration,
    # the compatibility corpus): its messages (inline, or an older chi's
    # inline ones read after the log beside them, .reconcile) into a new
    # generation +name+, then <id>.json naming it, every other key as it was
    # (not a save: updated_at and written_by stay). Whatever the setting says.
    # @return [String] the generation's file name
    # @raise [ArgumentError] not a session file's mapping, or already split
    # @raise [JSON::ParserError, SystemCallError] as reading or writing does
    def split_file!(path, name: "messages-#{SecureRandom.hex(4)}.jsonl")
      data = JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))
      raise ArgumentError, "#{path} is not a session file" unless data.is_a?(Hash)
      raise ArgumentError, "#{path} is split already" if data.key?(LOG_KEY) && !data.key?(KEY)

      messages = of_file(data, path: path)
      content = messages.map { |message| "#{JSON.generate(message)}\n" }.join
      dir = dir_of(path)
      FileUtils.mkdir_p(dir)
      target = File.join(dir, name)
      File.open(target, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o666) do |io|
        io.write(content)
        sync!(io) # on the disk before <id>.json names it, as a save's
        generation = Generation.new(file: name, count: messages.size, bytes: content.bytesize)
        AtomicFile.write(path, file_text(data.key?(KEY) ? data : data.merge(KEY => []), generation))
      rescue StandardError
        FileUtils.rm_f(target)
        raise
      end
      name
    end

    # +io+'s bytes (flushed first) on the disk, before <id>.json names them
    # (a save's generation, #split_file!'s): F_FULLFSYNC on macOS, which
    # flushes the drive's cache too (fsync there doesn't), else, or where it
    # is refused, fsync. About 5 ms a save on an M5 Ultra's SSD.
    def sync!(io)
      io.flush
      return io.fsync unless RUBY_PLATFORM.include?("darwin")

      begin
        io.fcntl(FULLFSYNC)
      rescue Errno::ENOTSUP, Errno::EOPNOTSUPP, Errno::EINVAL, Errno::ENOTTY
        io.fsync
      end
    end

    # compat shim messages_inline_beside_log: chi 0.201.0 and older read a
    # split file as no messages, and save the turns they ran inline beside
    # the messages_log they keep (an unknown key). Those came after the
    # log's: the log's messages, then the inline ones, the inline system
    # head (role system, no kind) first, in place of the log's if it has one.
    def reconcile(logged, inline)
      return logged if inline.empty?

      return logged + inline unless system_head?(inline.first)

      [inline.first, *(system_head?(logged.first) ? logged.drop(1) : logged), *inline.drop(1)]
    end

    def system_head?(message) = message.is_a?(Hash) && message["role"] == "system" && message["kind"].nil?

    # One save at a time per session file in this process, across Session
    # objects (Session.mark_error saves a fresh one beside a worker's). Each
    # path's entry counts the threads that hold or wait for its lock (under
    # @locks_guard, before the mutex is touched) and goes once the count drops
    # to zero, so a long-lived process that saves many sessions doesn't keep a
    # Mutex per path for its whole life. The lock is not reentrant: a thread
    # that locks its own path again gets ThreadError, as before.
    def locked(path, &)
      key = File.expand_path(path)
      entry = @locks_guard.synchronize do
        current = (@locks[key] ||= { mutex: Mutex.new, count: 0 })
        current[:count] += 1
        current
      end
      begin
        entry[:mutex].synchronize(&)
      ensure
        @locks_guard.synchronize do
          entry[:count] -= 1
          @locks.delete(key) if entry[:count].zero?
        end
      end
    end

    # How +now+ (a save's messages, comparable entries) differs from
    # +before+ (the last saved; nil for none): the save_shape fields.
    def shape_of(before, now)
      return { shape: "new", count: now.size } unless before

      common = [before.size, now.size].min
      at = (0...common).find { |index| before[index] != now[index] } || common
      added = now.size - before.size
      shape = if at == before.size
                added.zero? ? { shape: "same" } : { shape: "append", added: added }
              elsif at.zero? && added >= 0 && before.drop(1) == now[1, before.size - 1]
                { shape: "head", added: added }
              else
                { shape: "rewrite", at: at }
              end
      shape.merge(saved: before.size, count: now.size)
    end

    # A message as the file has it, with symbol keys; so do a chat turn's
    # tool_calls ({id:, name:, arguments:}; the arguments keep the model's
    # string keys) and image refs ({file:, mime:, width:, …}).
    def symbolize(hash)
      message = hash.each_with_object({}) { |(k, v), h| h[k.to_sym] = v }
      %i[tool_calls images].each do |key|
        next unless message[key].is_a?(Array)

        message[key] = message[key].map do |entry|
          entry.is_a?(Hash) ? entry.each_with_object({}) { |(k, v), h| h[k.to_sym] = v } : entry
        end
      end
      symbolize_lost(symbolize_empty_answer(message))
    end

    # An empty-answer note's marker (TurnNote.empty), its steps and its
    # refusal, as they were saved.
    def symbolize_empty_answer(message)
      marker = message[:empty_answer]
      return message unless marker.is_a?(Hash)

      marker = marker.transform_keys(&:to_sym)
      marker[:steps] = marker[:steps].map { |step| step.is_a?(Hash) ? step.transform_keys(&:to_sym) : step } if marker[:steps].is_a?(Array)
      marker[:refusal] = marker[:refusal].transform_keys(&:to_sym) if marker[:refusal].is_a?(Hash)
      message.merge(empty_answer: marker)
    end
    private_class_method :symbolize_empty_answer

    # A rolled-back turn's lost-fact marker, with its data keys as symbols.
    def symbolize_lost(message)
      marker = message[:lost]
      return message unless marker.is_a?(Hash)

      message.merge(lost: marker.transform_keys(&:to_sym))
    end
    private_class_method :symbolize_lost

    # A Session's messages on disk: how its #save writes them and what it
    # wrote (or read) last. One per Session, used under its save lock;
    # .from_file makes the one of a session read from its file.
    #
    # Inline (the setting off, never read split): the whole file, and the
    # save-shape counter's record. Split: the save's messages serialized
    # line by line and compared with the lines it committed last, at the
    # same path, which <id>.json still names (anything else wrote since:
    # another Session object, another process, an older chi inline): only
    # lines added, an append into the same generation; anything else, a new
    # generation. Each split save logs its save_shape record from that
    # comparison, with store=split, by=append|rewrite (what it wrote) and
    # wrote= (bytes, metadata and messages).
    class Store
      # The generation an append was writing was unlinked before its
      # metadata named it again (a rewrite elsewhere replaced it): rewrite.
      class Superseded < StandardError; end
      # The session was deleted while a rewrite wrote its new generation.
      class Deleted < StandardError; end
      private_constant :Superseded, :Deleted

      # What <id>.json holds as a split save starts: its messages_log as
      # written (+log+) and its inline messages (+inline+; nil without the
      # key, [] for one that isn't a list).
      OnDisk = Data.define(:log, :inline) do
        def self.read(path)
          data = JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))
          return new(log: nil, inline: nil) unless data.is_a?(Hash)

          inline = data[KEY].is_a?(Array) ? data[KEY] : [] if data.key?(KEY)
          new(log: data[LOG_KEY], inline: inline)
        rescue JSON::ParserError, SystemCallError
          new(log: nil, inline: nil)
        end

        # Whether it is +generation+'s commit (a store's last): its log, no
        # inline messages (an older chi's save beside the log is foreign).
        def names?(generation) = !generation.nil? && log == generation.to_file && inline.nil?

        # The generation it names (a rewrite keeps it a fresh stray), if any.
        def generation_file = log.is_a?(Hash) && GENERATION_NAME.match?(log["file"].to_s) ? log["file"] : nil
      end
      private_constant :OnDisk

      # The store of a session read from +path+ (parsed: +data+); +messages+
      # false: read without them (#left_out?), and never written, a split
      # file's generation only checked (Generation#check: a listing doesn't
      # show healthy what a full load calls corrupted).
      # @raise [Gone, Corrupt] as .load does
      def self.from_file(data, path:, messages:)
        unless messages
          Generation.from(data[LOG_KEY]).check(SessionMessages.dir_of(path)) if data.is_a?(Hash) && data.key?(LOG_KEY)
          return new(left_out: true)
        end

        loaded = SessionMessages.load(data, path: path)
        new(read: loaded.messages, path: path, generation: loaded.generation, lines: loaded.lines)
      end

      # @param read [Array, nil] the messages the file held (string keys),
      #   kept until the first save (a split save's first baseline)
      # @param generation [Generation, nil] the split file's, as read
      # @param lines [Array<String>, nil] its committed lines
      def initialize(read: nil, left_out: false, path: nil, generation: nil, lines: nil)
        @read = read
        @left_out = left_out
        @save_shape = SaveShape.new(read: generation ? nil : read)
        @path = path && File.expand_path(path)
        @generation = generation
        @lines = lines
        @swept = false
      end

      # Read without its messages: #messages is not the conversation, so a
      # save would write [] over it (Session#save refuses).
      def left_out? = @left_out

      # The messages read, as a session holds them (symbol keys).
      def messages = SessionMessages.restore(@read)

      # Write +file+ (Session#to_h) as the session file at +path+, and log
      # its save-shape record. A +persisted+ session (read from its file or
      # saved once) whose file is gone was deleted: nothing is written, the
      # skip logged (save_skipped_deleted).
      # @return [Boolean] whether it wrote
      def write(path, file, sid:, persisted:)
        SessionMessages.locked(path) do
          next deleted(sid) if persisted && !File.exist?(path)

          @generation || SessionMessages.split? ? write_split(path, file, sid, persisted) : write_inline(path, file, sid)
        end
      end

      private

      def deleted(sid)
        Log.warn(:worker, "save_skipped_deleted", sid: sid)
        false
      end

      # What it read is in the file now (or replaced): dropped, so a long
      # session doesn't keep a second copy of its messages. A split save
      # after the setting is turned on reads its baseline from the file.
      def write_inline(path, file, sid)
        shape = @save_shape.measure(file[KEY])
        AtomicFile.write(path, "#{JSON.pretty_generate(file)}\n")
        @save_shape.saved(shape, sid: sid)
        @read = nil
        true
      end

      def write_split(path, file, sid, persisted)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        lines = file[KEY].map { |message| JSON.generate(message).freeze }
        dir = SessionMessages.dir_of(path)
        disk = OnDisk.read(path)
        before = prior_lines(path, disk)
        base = before if @lines && same_path?(path) && disk.names?(@generation)
        written = append(path, dir, file, lines, base) if base && lines.first(base.size) == base
        written ||= rewrite(path, dir, file, lines, persisted: persisted, replaced: disk.generation_file)
        return deleted(sid) if written == :deleted

        sweep(dir) unless @swept
        @path = File.expand_path(path)
        @lines = lines
        @read = nil
        by, wrote = written
        ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
        fields = SessionMessages.shape_of(before, lines).merge(store: "split", by: by, wrote: wrote, ms: ms)
        Log.log(SaveShape::LEVEL, :worker, "save_shape", sid: sid, **fields)
        true
      end

      # The lines this store last committed at +path+; for one not saved
      # split yet, the inline messages the file holds (or the ones it read)
      # serialized: the save-shape record's baseline only. nil for none.
      def prior_lines(path, disk)
        return nil unless same_path?(path)

        @lines || (disk.inline || @read)&.map { |message| JSON.generate(message) }
      end

      def same_path?(path) = @path == File.expand_path(path)

      # The lines past the committed ones, appended to the same generation
      # after cutting it to its committed bytes (a torn or unrecorded tail).
      # @return [Array(Symbol, Integer), Symbol, nil] [:append, bytes];
      #   :deleted when the session went; nil when it must rewrite (the
      #   file shorter than its committed bytes, gone, or replaced)
      def append(path, dir, file, lines, base)
        tail = lines.drop(base.size).map { |line| "#{line}\n" }.join
        File.open(File.join(dir, @generation.file), File::WRONLY | File::BINARY) do |io|
          return nil if io.size < @generation.bytes

          io.truncate(@generation.bytes)
          io.seek(@generation.bytes)
          io.write(tail)
          SessionMessages.sync!(io) # on the disk before <id>.json names it
          generation = @generation.with(count: lines.size, bytes: @generation.bytes + tail.bytesize)
          meta = commit(path, file, generation) { raise Superseded if io.stat.nlink.zero? }
          @generation = generation
          [:append, meta + tail.bytesize]
        end
      rescue Superseded
        nil
      rescue Errno::ENOENT
        File.exist?(path) ? nil : :deleted
      end

      # Every line into a new generation, then the metadata naming it. The
      # one it replaces (this store's, or the one <id>.json named:
      # +replaced+) is kept as a fresh stray (its time set to now) for a
      # reader that parsed the older metadata. A +persisted+ session deleted
      # meanwhile is not brought back: its new generation (and the folder,
      # when that leaves it empty) goes.
      # @return [Array(Symbol, Integer), Symbol] [:rewrite, bytes]; :deleted
      def rewrite(path, dir, file, lines, persisted:, replaced:)
        gone = -> { persisted && !File.exist?(path) }
        return :deleted if gone.call

        FileUtils.mkdir_p(dir)
        content = lines.map { |line| "#{line}\n" }.join
        name = "messages-#{SecureRandom.hex(4)}.jsonl"
        target = File.join(dir, name)
        File.open(target, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o666) do |io|
          io.write(content)
          SessionMessages.sync!(io) # on the disk before <id>.json names it
        rescue StandardError
          FileUtils.rm_f(target)
          raise
        end
        generation = Generation.new(file: name, count: lines.size, bytes: content.bytesize)
        meta = begin
          commit(path, file, generation) { raise Deleted if gone.call }
        rescue StandardError => e
          FileUtils.rm_f(target)
          raise unless e.is_a?(Deleted) || (e.is_a?(Errno::ENOENT) && gone.call)

          return remove_empty(dir)
        end
        now = Time.now
        [@generation&.file, replaced].compact.uniq.each do |old|
          File.utime(now, now, File.join(dir, old))
        rescue SystemCallError
          nil
        end
        @generation = generation
        sweep(dir)
        [:rewrite, meta + content.bytesize]
      rescue Errno::ENOENT
        raise unless gone.call

        :deleted
      end

      # A deleted session's folder this save made again, once empty.
      # @return [Symbol] :deleted
      def remove_empty(dir)
        Dir.rmdir(dir)
        :deleted
      rescue SystemCallError
        :deleted
      end

      # <id>.json naming +generation+ in place of the messages (the yield is
      # AtomicFile's last check before the rename).
      # @return [Integer] its bytes
      def commit(path, file, generation, &)
        text = SessionMessages.file_text(file, generation)
        AtomicFile.write(path, text, &)
        text.bytesize
      end

      # Remove the generations the metadata doesn't name that are older
      # than STRAY_GRACE (a crashed rewrite's, a replaced one).
      def sweep(dir)
        cutoff = Time.now - STRAY_GRACE
        Dir.glob(File.join(dir, GENERATION_GLOB)).each do |stray|
          File.unlink(stray) if File.basename(stray) != @generation&.file && File.mtime(stray) < cutoff
        rescue SystemCallError
          nil
        end
        @swept = true
      end
    end

    # The save-shape counter: how each Session#save's messages differ from
    # the ones the session last saved (or read from its file), as one
    # `save_shape` record in the debug log under the session's sid. It
    # measures what an append-only messages file would write, and writes
    # nothing itself:
    #
    #   shape=new      the session's first save (nothing saved before)
    #   shape=same     the messages saved are the ones saved last
    #   shape=append   only new messages at the end (added=)
    #   shape=head     the system head (index 0) changed, the rest kept, new
    #                  messages possibly added at the end (added=)
    #   shape=rewrite  a message before the end changed or went (at= the
    #                  first one; at=count is a cut of the tail)
    #
    # with saved= and count= (the message counts before and after) and ms=
    # (the counter's own time). A message is compared by a digest of its
    # JSON (the file form, SessionMessages.dump): an edit in place shows
    # whatever object it touched. One Session holds one, used under its
    # save lock.
    class SaveShape
      # The counter's records' level: info, the default log.level, so the
      # records are there to count without a debug log.
      LEVEL = :info

      Measure = Data.define(:digests, :fields)

      # @param read [Array, nil] the messages the session's file held when it
      #   was loaded (string keys, as parsed); nil for a session not read from
      #   a file. Digested at the first save, so a load that never saves pays
      #   nothing.
      def initialize(read: nil)
        @read = read
        @digests = nil
      end

      # How +dumped+ (the messages a save writes, file form) differs from
      # the last saved ones; nil when the records wouldn't be written.
      # @return [Measure, nil]
      def measure(dumped)
        return nil unless Log.level?(LEVEL)

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        before = saved_digests
        now = dumped.map { |message| digest(message) }
        fields = SessionMessages.shape_of(before, now)
        fields[:ms] = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
        Measure.new(digests: now, fields: fields)
      rescue StandardError # degrade-ok: a measurement, never in a save's way
        nil
      end

      # After the save wrote: log +measure+ and take its messages as the
      # saved ones.
      def saved(measure, sid:)
        @read = nil
        return unless measure

        @digests = measure.digests
        Log.log(LEVEL, :worker, "save_shape", sid: sid, **measure.fields)
      end

      private

      def saved_digests
        @digests ||= @read&.map { |message| digest(message) }
      end

      def digest(message) = JSON.generate(message).hash
    end
  end
end
