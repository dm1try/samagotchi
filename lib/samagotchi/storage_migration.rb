# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "atomic_file"
require_relative "owner_lock"
require_relative "session"
require_relative "session_messages"
require_relative "session_paths"
require_relative "session_transition"
require_relative "starting_marker"
require_relative "worker_presence"

module Samagotchi
  # Saved sessions moved from one storage format to the next, one named,
  # versioned step at a time (`chi sessions migrate`). A step reads each
  # session file and says whether it is :pending, :done or skipped
  # ([:skip, reason]), converts a pending one and checks what it wrote,
  # putting the file back when the check fails. No ledger: a step detects
  # the format, so running again converts only what is left.
  #
  # A session someone holds is left for later: a worker or a one-turn run
  # owns it (it converts at its own next save), a worker is being started,
  # or a transition holds it (a continue, a delete, a send). A conversion
  # runs under the session's transition lock (kind :migrate, one try) and
  # its owner lock (OwnerLock::MIGRATING, one try), for the milliseconds it
  # takes. Meanwhile a delivery that holds the transition lock shared (a
  # send, a push, a peer's say, a turn sender) is refused "being migrated";
  # a stop waits for the lock (its lock wait), else is refused the same;
  # a note, a ring, a fresh verdict and a leaving worker's respawn are
  # written and wait for it (WorkerPresence.settled) before deciding on a
  # worker; a resume spawns the worker, and a worker started meanwhile
  # waits for it to take the lock (WorkerBoot). Nothing signals the
  # migrating process. A dry run reads only: no lock, no folder made.
  module StorageMigration
    # A step's outcome over the sessions: the ids converted (or, in a dry
    # run, to convert: +pending+), how many were done already, the ids
    # skipped by reason and the ones that failed with why; the session
    # files' bytes before (pending ones) and after (converted ones).
    StepReport = Data.define(:id, :version, :pending, :converted, :done, :skipped, :failed, :bytes_before, :bytes_after)

    # +dry_run+: nothing was written.
    Report = Data.define(:dry_run, :steps) do
      def to_h = { dry_run: dry_run, steps: steps.map(&:to_h) }
    end

    # session.split_messages: a session's messages in their own file beside
    # <id>.json (SessionMessages, split), converted with
    # SessionMessages.split_file!.
    module SplitMessages
      # What a conversion replaced: the file's bytes and what it held, and
      # the generation it wrote.
      Converted = Data.define(:bytes, :data, :messages, :generation)

      module_function

      def id = "session-split-messages"
      def version = 1

      # :done for a split file; :pending for one with inline messages (an
      # older chi's beside a log too); [:skip, "unreadable"] for one that
      # doesn't parse or whose messages can't be read, [:skip, "not a
      # session"] for other JSON (its id isn't its name: schedules.json),
      # [:skip, "messages not a list"] for a "messages" that isn't one.
      def detect(path)
        data = JSON.parse(File.read(path))
        return [:skip, "unreadable"] unless data.is_a?(Hash)
        return [:skip, "not a session"] unless data["id"] == File.basename(path, SessionPaths::FILE_EXT)
        return :done if data.key?(SessionMessages::LOG_KEY) && !data.key?(SessionMessages::KEY)
        return [:skip, "messages not a list"] if data.key?(SessionMessages::KEY) && !data[SessionMessages::KEY].is_a?(Array)

        SessionMessages.of_file(data, path: path)
        :pending
      rescue JSON::ParserError, SystemCallError
        [:skip, "unreadable"]
      end

      # @return [Converted]
      def convert(path)
        bytes = File.binread(path)
        data = JSON.parse(bytes)
        messages = SessionMessages.of_file(data, path: path)
        Converted.new(bytes: bytes, data: data, messages: messages, generation: SessionMessages.split_file!(path))
      end

      # @return [String, nil] what doesn't match, nil when all does
      def verify(path, converted)
        data = JSON.parse(File.read(path))
        kept = converted.data.except(SessionMessages::KEY, SessionMessages::LOG_KEY)
        return "the session file's other keys changed" unless data.except(SessionMessages::LOG_KEY) == kept
        return "the messages read back differ" unless SessionMessages.read(path) == converted.messages

        nil
      rescue JSON::ParserError, SystemCallError => e
        "the session file can't be read back: #{e.message}"
      end

      # The file as it was, the generation gone.
      def undo(path, converted)
        AtomicFile.write(path, converted.bytes)
        FileUtils.rm_f(File.join(SessionMessages.dir_of(path), converted.generation))
      end
    end

    STEPS = [SplitMessages].freeze
    # Beside <id>.json: its bytes from before a conversion whose check
    # failed and whose undo failed too (#undone).
    PREMIGRATE_EXT = ".premigrate"
    # The transition hold a conversion takes ("being migrated"; not one a
    # stop refuses at once: Busy::TRANSITIONS, it is short).
    HOLD_KIND = :migrate

    module_function

    # Run each of +steps+ over the session files in +state_dir+, archived
    # ones included (or only +ids+).
    # @return [Report]
    def run(steps: STEPS, state_dir: Session.default_state_dir, dry_run: false, ids: nil)
      paths = session_paths(state_dir, ids)
      Report.new(dry_run: dry_run, steps: steps.map { |step| run_step(step, paths, state_dir, dry_run) })
    end

    # Every session file (named by a valid id), or +ids+' files.
    def session_paths(state_dir, ids)
      return ids.map { |id| Session.session_file(id, state_dir: state_dir) } if ids
      return [] unless Dir.exist?(state_dir)

      Dir.glob(File.join(state_dir, "*#{SessionPaths::FILE_EXT}"))
         .select { |path| Session.valid_id?(File.basename(path, SessionPaths::FILE_EXT)) }.sort
    end

    def run_step(step, paths, state_dir, dry_run)
      tally = { pending: [], converted: [], done: 0, skipped: Hash.new { |h, k| h[k] = [] }, failed: {},
                bytes_before: 0, bytes_after: 0 }
      paths.each do |path|
        id = File.basename(path, SessionPaths::FILE_EXT)
        outcome = File.exist?(path) ? migrate(step, path, id, state_dir, dry_run) : [:skip, "missing"]
        record(tally, id, path, outcome)
      end
      StepReport.new(id: step.id, version: step.version, pending: tally[:pending], converted: tally[:converted],
                     done: tally[:done], skipped: tally[:skipped].to_h, failed: tally[:failed],
                     bytes_before: tally[:bytes_before], bytes_after: dry_run ? nil : tally[:bytes_after])
    end

    # @return [Symbol, Array] :done, [:pending, bytes] (a dry run),
    #   [:converted, bytes before], [:skip, reason], [:failed, why]
    def migrate(step, path, id, state_dir, dry_run)
      state = step.detect(path)
      return state unless state == :pending

      held = held_by(id, state_dir)
      return [:skip, held] if held
      return [:pending, File.size(path)] if dry_run

      convert(step, path, id, state_dir)
    end

    # Why +id+ is held now (read only): "owned", "starting", "held"; nil
    # when nobody holds it.
    def held_by(id, state_dir)
      return "owned" if WorkerPresence.read(id, state_dir: state_dir).owned?
      return "starting" if StartingMarker.fresh?(id, state_dir: state_dir)

      "held" if SessionTransition.held?(id, state_dir: state_dir)
    end

    # The conversion under the session's locks, its state read again there.
    # A session deleted since the first look is skipped, the transition
    # lock's folder taken back (SessionTransition.forget): no skeleton.
    def convert(step, path, id, state_dir)
      SessionTransition.exclusive([id], kind: HOLD_KIND, state_dir: state_dir, deadline: 0) do
        next [:skip, "missing"] unless File.exist?(path)

        lock = OwnerLock.acquire(Session.session_dir(id, state_dir: state_dir), kind: OwnerLock::MIGRATING, wait: 0)
        next [:skip, "owned"] unless lock

        begin
          next [:skip, "starting"] if StartingMarker.fresh?(id, state_dir: state_dir)

          state = step.detect(path)
          next state unless state == :pending

          before = File.size(path)
          converted = step.convert(path)
          error = step.verify(path, converted)
          error ? [:failed, undone(step, path, converted, error)] : [:converted, before]
        ensure
          lock.release
        end
      end
    rescue SessionTransition::Busy
      [:skip, "held"]
    rescue StandardError => e
      [:failed, "#{e.class}: #{e.message}"[0, 300]]
    ensure
      SessionTransition.forget(id, state_dir: state_dir)
    end

    # The file put back after a failed check (+error+, the failure); when
    # that fails too, its bytes from before go beside it
    # (<id>.json.premigrate), named in the failure (and, when that fails
    # as well, the failure says the file is left converted).
    # @return [String] the failure
    def undone(step, path, converted, error)
      step.undo(path, converted)
      error
    rescue StandardError => e
      failed = "#{error}; putting the file back failed (#{e.class}: #{e.message})"
      kept = "#{path}#{PREMIGRATE_EXT}"
      begin
        File.binwrite(kept, converted.bytes)
        "#{failed}, its original is in #{kept}"
      rescue StandardError => e
        "#{failed}, and keeping its original in #{kept} failed (#{e.class}: #{e.message}): the file is left converted"
      end
    end

    def record(tally, id, path, outcome)
      kind, value = outcome
      case kind
      when :done then tally[:done] += 1
      when :skip then tally[:skipped][value] << id
      when :failed then tally[:failed][id] = value
      when :pending
        tally[:pending] << id
        tally[:bytes_before] += value
      when :converted
        tally[:converted] << id
        tally[:bytes_before] += value
        tally[:bytes_after] += File.size(path)
      end
    end
  end
end
