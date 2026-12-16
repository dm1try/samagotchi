# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "atomic_file"
require_relative "log"
require_relative "session"
require_relative "session_model_name"
require_relative "session_inbox"
require_relative "session_metrics"
require_relative "session_row"
require_relative "worker_link"
require_relative "speaker"
require_relative "verify_anchor"
require_relative "verify_fresh_origin"

module Samagotchi
  autoload :SessionManager, File.expand_path("session_manager", __dir__)

  # Verify fresh (docs/internals/participants.md, Verify fresh): an unclear
  # verdict checked again by a delegate child that sees only the claim, in
  # the parent session's own folder, with none of its history. The child's
  # field (VerifyFreshOrigin) makes every turn of a participant's child
  # theirs: their author, the boundary their grant has in the parent, their
  # cap counted across the parent and all their fresh children (.spend).
  #
  # Two files in the parent's directory, neither in its conversation:
  # - LEDGER, one line per child started (child id, the verdict it checks,
  #   who asked): the running check (one fresh child per verdict at a time)
  #   and the spend rollup read it;
  # - INBOX, the child's verdicts (.forward, written by the child's worker
  #   after its turn's save), taken into the parent's verdicts by the
  #   parent's worker between turns (.take) and shown before that by chi
  #   web (.verdicts_of). Verdicts are display state: nothing here enters a
  #   prompt.
  module VerifyFresh
    LEDGER = "verify_fresh.jsonl"
    LOCK = "verify_fresh.lock"
    INBOX = "fresh_verdicts"
    # The child's first message, after the claim.
    ASK = "Verify this claim against the files here. You have none of the original session's context. " \
          "End with a line `Verdict: confirmed|refuted|unclear — <one-line reason>`."
    # A start refused: the HTTP +status+, the error +code+ and its words.
    class Refused < StandardError
      attr_reader :status, :code

      def initialize(status, code, detail)
        @status = status
        @code = code
        super(detail)
      end
    end

    NOT_FOUND = "no Verify verdict with that check turn in this session"
    NOT_UNCLEAR = "only an unclear verdict can be verified fresh"
    RUNNING = "a fresh check of this claim is already running"
    BUSY = "a fresh check this requester started is still running: one at a time each"
    FULL = "this session has as many delegates running as it may (session.max_children): wait for one to finish"

    module_function

    # The child's first prompt: the claim, quoted, and the ask. Nothing of
    # the parent's conversation.
    def prompt_for(quote)
      claim = quote.to_s.lines.map { |line| "> #{line.chomp}" }.join("\n")
      "Claim:\n#{claim}\n\n#{ASK}"
    end

    # Starts a fresh child for the parent's unclear verdict +of+ (its
    # check_turn_id). +author+: the requester ("p:<id>"), nil for the
    # owner; +mode+: a participant's turns' mode in the parent
    # (ParticipantTurnMode::PAIR_MODE), saved on the child.
    # @return [Session] the child
    # @raise [Refused] no such verdict, not unclear, or a fresh check of it
    #   still runs
    def start(parent_id, of:, author:, mode: nil, state_dir: Session.default_state_dir, spawn: nil)
      parent = Session.load(parent_id, state_dir: state_dir)
      record = original(parent.verdicts, of) or raise Refused.new(404, "not_found", NOT_FOUND)
      raise Refused.new(409, "not_unclear", NOT_UNCLEAR) unless field(record, :verdict).to_s == "unclear"

      anchor = VerifyAnchor.from(field(record, :anchor)) or raise Refused.new(404, "not_found", NOT_FOUND)
      author = Speaker.sender_author(author)
      origin = VerifyFreshOrigin.new(author: author, mode: author && mode.to_s, of: of, anchor: anchor)
      dir = Session.session_dir(parent.id, state_dir: state_dir)
      spawn ||= SessionManager.method(:spawn_session)
      locked(dir) do
        refuse_busy!(parent.id, of, author, state_dir)

        # The parent's own parent_answers, as the delegate tool's child
        # takes it: the child's answers are held at least as tight.
        child = spawn.call(prompt: prompt_for(anchor.quote), working_directory: parent.working_directory,
                           model_name: SessionModelName.carry(parent),
                           setup: SessionSetup.new(preloaded_memory_names: [Session::DELEGATE_MEMORY],
                                                   parent_answers: parent.parent_answers),
                           parent_id: parent.id, delegate: true, verify_fresh: origin, state_dir: state_dir,
                           client_id: ClientId.delegate(parent.id))
        append_ledger(dir, { "child_id" => child.id, "of" => of, "author" => author, "at" => Time.now.utc.iso8601(3) })
        child
      end
    end

    # Under the lock: one fresh check per verdict, one running fresh child
    # per requester (a participant or the owner: each start passes the cap
    # on saved spend, so parallel children would multiply it), and no more
    # running children of any kind than session.max_children.
    def refuse_busy!(parent_id, of, author, state_dir)
      fresh = running(parent_id, state_dir: state_dir)
      raise Refused.new(409, "fresh_running", RUNNING) if fresh.any? { |row| row[:of] == of }
      raise Refused.new(409, "fresh_busy", BUSY) if fresh.any? { |row| row[:author] == author }

      require_relative "tools/delegate"
      return if Tools::Delegate.running_children(parent_id, state_dir: state_dir).size < Tools::Delegate.max_children

      raise Refused.new(409, "children_full", FULL)
    end
    private_class_method :refuse_busy!

    # The parent's verdict +of+ names, never a fresh one (a fresh verdict
    # lands on its original's card; the original takes another check).
    def original(verdicts, of)
      Array(verdicts).find do |record|
        record.is_a?(Hash) && field(record, :check_turn_id) == of && !field(record, :fresh)
      end
    end

    # The fresh children of +parent_id+ running now, newest last: [{of:,
    # child_id:, author:}].
    def running(parent_id, state_dir: Session.default_state_dir)
      ledger(Session.session_dir(parent_id, state_dir: state_dir)).select do |row|
        child_running?(row[:child_id], state_dir)
      end
    end

    # What +author+ spent in the fresh children of +parent_id+ (their saved
    # analytics), but +except+'s (the child asking, whose own spend its
    # worker counts live).
    # @return [Float]
    def children_spend(parent_id, author, state_dir: Session.default_state_dir, except: nil)
      return 0.0 unless Speaker.participant_author?(author)

      ledger(Session.session_dir(parent_id, state_dir: state_dir)).sum(0.0) do |row|
        next 0.0 unless row[:author] == author && row[:child_id] != except

        SessionMetrics.saved_spend(Session.session_dir(row[:child_id], state_dir: state_dir), author)
      end
    end

    # What +author+ spent outside +session+'s own metrics that counts
    # against their cap there: in a parent, their fresh children's; in a
    # fresh child, the parent's and its other fresh children's.
    # @return [Float]
    def related_spend(session, author, state_dir: Session.default_state_dir)
      return 0.0 unless Speaker.participant_author?(author) && session

      if session.verify_fresh && session.parent_id
        parent_dir = Session.session_dir(session.parent_id, state_dir: state_dir)
        SessionMetrics.saved_spend(parent_dir, author) +
          children_spend(session.parent_id, author, state_dir: state_dir, except: session.id)
      else
        children_spend(session.id, author, state_dir: state_dir)
      end
    rescue StandardError => e
      Log.warn(:worker, "fresh_spend_failed", error: e.class.name, msg: e.message)
      0.0
    end

    # The child's new verdicts (+records+, Engine's verdict records) into
    # its parent's INBOX, marked fresh: true with the child's id and the
    # verdict they check again (of). Best effort. A session inbox delivery
    # (InboxDelivery.deliver :fresh_verdict): pinned to the parent the child
    # names (its original verdict's card is there, a continued one's too),
    # never a worker started for it; a parent that is gone gets nothing.
    # @param child [Session] a Verify fresh child
    # @return [Integer] how many were written
    def forward(child, records, state_dir: Session.default_state_dir)
      fresh = child&.verify_fresh
      return 0 unless fresh&.of && child.parent_id

      written = 0
      InboxDelivery.deliver(:fresh_verdict, child.parent_id, state_dir: state_dir, wake: false) do |at|
        written = write_verdicts(Session.session_dir(at, state_dir: state_dir), child, fresh.of, records)
        false
      end
      written
    rescue StandardError => e
      Log.warn(:worker, "fresh_forward_failed", parent: child&.parent_id.to_s[0, 8], error: e.class.name, msg: e.message)
      0
    end

    # +records+ into +session_dir+'s INBOX, one file per check turn.
    # @return [Integer] how many were written
    def write_verdicts(session_dir, child, of, records)
      dir = File.join(session_dir, INBOX)
      FileUtils.mkdir_p(dir)
      Array(records).count do |record|
        check = field(record, :check_turn_id).to_s
        next false unless Session.valid_id?(check)

        out = record.to_h { |key, value| [key.to_s, value.is_a?(Hash) ? value.transform_keys(&:to_s) : value] }
        out.merge!("fresh" => true, "of" => of, "child_id" => child.id)
        AtomicFile.write(File.join(dir, "#{check}.json"), JSON.generate(out))
        true
      end
    end
    private_class_method :write_verdicts

    # The verdicts waiting in +session_dir+'s INBOX: [[record, file]],
    # oldest first.
    def pending(session_dir)
      Dir.glob(File.join(session_dir, INBOX, "*.json")).sort_by { |path| [File.mtime(path), path] }.filter_map do |path|
        record = JSON.parse(File.read(path))
        record.is_a?(Hash) && record["fresh"] == true ? [record, path] : nil
      rescue JSON::ParserError, SystemCallError
        nil
      end
    end

    # The parent's side, between turns (its worker): the waiting verdicts
    # appended to +session+'s verdicts (one already there is not added
    # twice). The caller saves the session, then deletes the files.
    # @return [Array(Array<Hash>, Array<String>)] the records added and the
    #   files taken
    def take(session, session_dir)
      waiting = pending(session_dir)
      return [[], []] if waiting.empty?

      known = session.verdicts.map { |record| field(record, :check_turn_id) }
      added = waiting.map(&:first).reject { |record| known.include?(record["check_turn_id"]) }
      session.verdicts = session.verdicts + added unless added.empty?
      [added, waiting.map(&:last)]
    end

    # +session+'s verdicts as a page shows them: its own, then the fresh
    # ones still waiting in its INBOX (no worker took them yet).
    def verdicts_of(session, session_dir)
      own = Array(session.verdicts)
      known = own.map { |record| field(record, :check_turn_id) }
      own + pending(session_dir).map(&:first).reject { |record| known.include?(record["check_turn_id"]) }
    rescue StandardError
      Array(session.verdicts)
    end

    # The LEDGER's rows: [{child_id:, of:, author:}].
    def ledger(session_dir)
      path = File.join(session_dir, LEDGER)
      return [] unless File.exist?(path)

      File.readlines(path, chomp: true).filter_map do |line|
        row = JSON.parse(line)
        next unless row.is_a?(Hash) && Session.valid_id?(row["child_id"].to_s)

        { child_id: row["child_id"], of: row["of"].to_s, author: row["author"] }
      rescue JSON::ParserError
        nil
      end
    rescue SystemCallError
      []
    end

    def append_ledger(session_dir, row)
      FileUtils.mkdir_p(session_dir)
      File.open(File.join(session_dir, LEDGER), File::WRONLY | File::APPEND | File::CREAT, 0o600) do |io|
        io.write("#{JSON.generate(row)}\n")
      end
    end
    private_class_method :append_ledger

    # One start at a time per parent: the running check and the spawn.
    def locked(session_dir)
      FileUtils.mkdir_p(session_dir)
      File.open(File.join(session_dir, LOCK), File::RDWR | File::CREAT, 0o600) do |io|
        io.flock(File::LOCK_EX)
        yield
      end
    end
    private_class_method :locked

    # A child runs while its worker runs a turn, or while it is marked
    # running and its worker is on its way (SessionRow.running_or_starting?,
    # the delegates' rule).
    def child_running?(child_id, state_dir)
      child = Session.summary_from_file(Session.session_file(child_id, state_dir: state_dir)) or return false
      live = WorkerLink.resolve(Session.session_dir(child_id, state_dir: state_dir), unlink: false).worker_owned?
      SessionRow.running_or_starting?(saved_status: child.status, live: live,
                                      busy: live && child.status == Session::STATUS_RUNNING, updated_at: child.updated_at)
    end
    private_class_method :child_running?

    def field(record, key) = record[key] || record[key.to_s]
    private_class_method :field
  end
end
