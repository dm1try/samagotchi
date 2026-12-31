# frozen_string_literal: true

require_relative "../continue_offer"
require_relative "../log"
require_relative "../session"
require_relative "../session_inbox"
require_relative "../session_lifecycle"
require_relative "../session_manager"
require_relative "../session_row"
require_relative "../worker_link"
require_relative "../worker_presence"

module Samagotchi
  class Schedules
    # The busy check (docs/scheduling.md, "The busy check"): whether a
    # schedule may act on its target now, or the skip and its words.
    module BusyPart
      # Seconds a tick waits for a live worker's GET /activity.
      ACTIVITY_TIMEOUT = 2.0
      # The skip of a session a one-turn chi --non-interactive run (or an
      # older chi's terminal) holds: the owner lock's kind tui, the
      # lifecycle table's tui_owned state. The table's schedule columns
      # answer :owned_by_tui for it (#busy_cell reads it) and OwnerLock's
      # own words are the skip's: a skip like every other busy skip, never
      # a failure toward max_failures.
      TUI_WORDS = "the session is #{OwnerLock::TUI_BUSY}"
      TUI_CODE = "owned_by_tui"
      # The skip words of each busy cell (SessionLifecycle::ALLOWED's
      # sched_chain / sched_same) but :go and :worker_newer (WorkerLink::Skew's
      # own words, #busy_words). spec/schedules_spec.rb checks every cell the
      # table holds has words; one it misses still skips (#busy_words), so a
      # table edit never aborts a tick.
      BUSY_WORDS = {
        deleting: SessionManager::DeliverResult::DELETING["detail"],
        stopped: SessionManager::DeliverResult::STOPPED["detail"],
        worker_busy: "its worker is starting or leaving",
        owned_by_tui: TUI_WORDS
      }.freeze
      # The skip of a session a storage migration (`chi sessions migrate`,
      # StorageMigration) still holds past OwnerLock.settled's wait: its own
      # words (OwnerLock::MIGRATING_BUSY), never a worker's. Not a lifecycle
      # table cell (#busy_cell), so not in BUSY_WORDS.
      MIGRATING_SKIP = "the session is #{OwnerLock::MIGRATING_BUSY}"
      MIGRATING_CODE = "migrating"
      # A chain's skip while a terminal or a web tab is open on its target
      # (#live_busy_reason), and its code (MarksPart reads the code; the
      # words only for a row an older chi wrote without one).
      OPEN_TAB_WORDS = "a terminal or a web tab is open on it"
      OPEN_TAB = "open_tab"
      # A message waits in the session and no worker is there to run it (a
      # crash kept it): only a start frees the schedule, so the tick makes one
      # (#start_for_waiting) and its skip says so, with this code.
      WAITING_WORDS = "a prompt is queued for it"
      WAITING = "waiting"
      STARTED_WORDS = "a message waited in it, so the session was started to run it first"
      STARTED = "started_for_waiting"
      # A question is open in the session and its live worker waits for the
      # owner's answer: a skip that counts nothing (HistoryPart#waiting_skip),
      # so a schedule never turns itself off for it. One code for every kind,
      # the step limit's with its own words.
      WAITING_ANSWER = "waiting_for_answer"
      WAITING_ANSWER_WORDS = "a question in it waits for your answer"
      STEP_LIMIT_WORDS = "its step-limit question waits for an answer"
      # The codes of a skip for a stop: the busy cell's, and a same-mode
      # firing's wake refusal (SessionManager::DeliverResult::STOPPED's
      # error) when the stop landed after the check.
      STOP_CODES = ["stopped", SessionManager::DeliverResult::STOPPED["error"]].freeze

      # The one reading of "stopped" for schedules: every firing on the
      # session skips as stopped (#busy_cell). The stop marker, unless a
      # deleter holds the lock: SessionLifecycle's stopped states
      # (STOPPED_STATES), and with them, while F1 stands (spec/session_lifecycle/
      # matrix_spec.rb's KNOWN_DIFFERENCES), a marked session a one-turn
      # run or a lock still blank holds. #busy_cell, #stopped?
      # (ProtectionPart#stopped_target, #waiting) and the page's marks
      # (Web::SessionSummary) read it.
      # @param presence [WorkerPresence]
      def self.stop_holds?(presence) = presence.stop_marked? && !presence.deleting?

      # Whether every firing on +session_id+ skips as stopped now
      # (BusyPart.stop_holds?, one presence read).
      # @return [Boolean]
      def stopped?(session_id)
        BusyPart.stop_holds?(WorkerPresence.read(session_id, state_dir: @state_dir))
      end

      private

      # [:skip, words, code] (busy now, or being continued: try the next
      # tick; code: BusyPart's, nil where none) or [:fail, words] (the target
      # is gone or archived); nil when the entry may fire. The
      # continue's skip comes before the busy check: its successor holds no
      # worker lock yet, and the old link's busy signals say nothing.
      def check(entry, links)
        target, reason, kind = target_of(entry, links)
        return [kind || :fail, reason] if target.nil?

        busy_reason(entry, links, target)
      end

      # Two paths (FR7). The state's answer comes from the lifecycle table
      # (#busy_cell: SessionLifecycle::ALLOWED, plus two op-local overrides);
      # then a live worker is asked through its Bridge (#live_busy_reason)
      # and with no worker the files say what the tick can know
      # (#file_busy_reason). A session being deleted is a skip first, then
      # one its owner stopped, in both modes: a schedule restarts nothing the
      # owner stopped (deliver_turn would refuse a same-mode firing too,
      # SessionManager::DeliverResult::STOPPED, in the same words).
      def busy_reason(entry, links, target)
        dir = Session.session_dir(target, state_dir: @state_dir)
        # A storage migration's holder (OwnerLock::MIGRATING) is no worker:
        # waited out (OwnerLock.settled), then the session read as it is
        # after the conversion; one still held past the wait skips as a
        # migration, never as a starting worker's.
        owner = OwnerLock.settled(dir)
        presence = WorkerPresence.read(target, state_dir: @state_dir, owner: owner, link: :look)
        return [:skip, MIGRATING_SKIP, MIGRATING_CODE] if presence.migrating?

        # exists: true: #target_of resolved the target already, and a delete
        # mid-way (its JSON gone, the deleting lock held) must read deleting,
        # not absent. No extra read: SessionLifecycle.read would add a
        # ContinueIntent read this check doesn't use.
        state = SessionLifecycle::Reading.derive(presence.with(exists: true)).state
        cell = busy_cell(entry, presence, state)
        return [:skip, busy_words(cell, presence.link), cell.to_s] unless cell == :go
        return live_busy_reason(entry, links, target, presence.link) if state == :live

        file_busy_reason(links.session(target), dir)
      end

      # The table's cell for this mode in +state+, then the one fact the
      # state doesn't hold, read in today's order (spec/session_lifecycle/
      # matrix_spec.rb's KNOWN_DIFFERENCES names it):
      # - the stop marker before the owner (F1, chain and same; an unknown
      #   owner's stop too): stopped under any lock but a deleter's.
      # The tui_owned state needs no override here: the table's schedule
      # columns answer :owned_by_tui for it (a one-turn run's session
      # skips, not worker_busy — the lock's holder is the fact).
      def busy_cell(entry, presence, state)
        chain = entry.mode == CHAIN
        cell = SessionLifecycle.allowed(chain ? :sched_chain : :sched_same, state)
        return :stopped if BusyPart.stop_holds?(presence)

        cell
      end

      # A newer worker's Bridge cannot be asked (:worker_newer); updating chi
      # or restarting chi web fixes it, and max_skips still bounds a stuck
      # schedule. A worker that has not published its Bridge yet, or is
      # closing it (:worker_busy): nothing can be read from it, and firing
      # now would race with it.
      def busy_words(cell, link)
        return link.short_message if cell == :worker_newer

        BUSY_WORDS.fetch(cell) { "it is not free now (#{cell})" }
      end

      # A live worker, asked through its Bridge.
      def live_busy_reason(entry, links, target, link)
        activity = ask_activity(link, target)
        if activity == :old
          # Its chi predates GET /activity. The file checks cannot see an open
          # tab, so a chain firing would archive under someone's terminal:
          # refuse with a restart, never silently degrade. Same mode only
          # queues a turn, so for it the files are enough.
          return [:skip, "its worker is too old to ask: chi sessions restart #{target[0, 8]}"] if entry.mode == CHAIN

          session = links.session(target)
          return question_skip(session) || file_busy_reason(session, Session.session_dir(target, state_dir: @state_dir))
        end
        return [:skip, "its worker is not answering"] if activity.nil?

        # An open question first, whatever else goes on, a command's own with no
        # turn too: a turn queued now would wait behind a loop command's card,
        # and run beside an anytime one's; both hold the schedule. It comes
        # from the tick's listing, seconds old at most: a wrong guess costs one
        # skip of the other kind.
        waiting = question_skip(links.session(target))
        return waiting if waiting
        return [:skip, "a turn is running in it"] if activity[:turn_running]
        return [:skip, WAITING_WORDS] if activity[:input_pending]
        # The offer with no question saved (yet, or any more): it counts, so
        # an offer nobody can answer never holds the schedule for good.
        return [:skip, STEP_LIMIT_WORDS] if activity[:awaiting_continue]

        # A chain firing archives the session and stops its worker: a
        # terminal or a web tab on it would be cut off. A queued turn into
        # an open session is fine, so same mode does not count streams.
        return [:skip, OPEN_TAB_WORDS, OPEN_TAB] if entry.mode == CHAIN && activity[:open_streams].to_i.positive?

        # An idle live worker: free, whatever a starting marker its own
        # start left (Worker#start clears it just after the lock).
        nil
      end

      # The skip of an open question, nil with none. Only for a session whose
      # worker is live: with no worker a saved question waits for no one.
      def question_skip(session)
        question = open_question(session) or return nil

        [:skip, question.kind == ContinueOffer::KIND ? STEP_LIMIT_WORDS : WAITING_ANSWER_WORDS, WAITING_ANSWER]
      end

      # The session's saved question while it is open: not a cancelled one; a
      # file from before the status has none.
      # @return [PendingQuestion, nil]
      def open_question(session)
        question = session&.pending_question
        question if question&.id && [nil, "pending"].include?(question.status)
      end

      # The worker's activity snapshot, :old when it has no /activity route, or
      # nil when it did not answer at all. A worker published its features when
      # it started, so a sidecar without "activity" is an older chi's: asking it
      # would only cost a round trip to a 404.
      def ask_activity(link, session_id)
        return :old unless Array(link.features).include?(WorkerLink::ACTIVITY_FEATURE)

        status, body = link.client(session_id, read_timeout: ACTIVITY_TIMEOUT).get("activity")
        return nil if status.nil?
        return body.transform_keys(&:to_sym) if status == 200 && body.is_a?(Hash)

        :old
      rescue StandardError => e
        Log.warn(:worker, "activity_failed", sid: session_id, error: e.class.name, msg: e.message)
        nil
      end

      # The signals RemovalPart#archive_refusal reads, from the files alone.
      def file_busy_reason(session, dir)
        return nil if session.nil?

        if SessionRow.running_or_starting?(saved_status: session.status, live: false, busy: false, updated_at: session.updated_at)
          return [:skip, "a turn is running in it"]
        end
        return [:skip, WAITING_WORDS, WAITING] unless SessionInbox.find_new_input_files(dir).empty?

        nil
      end

      # +verdict+ (#check's), once the session is started when all that holds
      # the schedule is a message no worker is there for: this firing still
      # skips, and the next tick finds the message run, or dropped at its
      # second crash (WorkerInbound#take_input). A stop, an archive, a start
      # under way and a transition refuse the start as they refuse a
      # schedule's turn (WakePolicy::ROWS[:schedule]).
      # @return [Array, nil] the verdict to record
      def start_for_waiting(entry, links, verdict)
        return verdict unless verdict&.last == WAITING

        plain = verdict.take(2)
        target, = target_of(entry, links)
        return plain if started_in_vain?(entry, target)

        wake_waiting(target) ? [:skip, STARTED_WORDS, STARTED] : plain
      rescue StandardError => e
        Log.warn(:worker, "schedule_start_failed", sid: target, id: entry.id, error: e.class.name, msg: e.message)
        plain
      end

      # Whether this schedule started the session before for what waits there
      # and that worker took nothing (it crashed as it started, say): another
      # start would end the same way, at every tick. Taking, dropping or
      # sending a message changes the folder, and an enable starts afresh.
      def started_in_vain?(entry, target)
        rows = HistoryPart.rows(entry.history).reverse.take_while { |row| row[:status] != "enabled" }
        started = rows.find { |row| row[:code] == STARTED } or return false

        input = File.join(Session.session_dir(target, state_dir: @state_dir), SessionInbox::INPUT_DIR)
        File.mtime(input) < Time.iso8601(started[:at])
      end

      # The firing's two refusal→Outcome constructors, beside the skip
      # vocabulary they answer with (the codes and words above and in
      # SKIP_REASONS, the host's): #classify a refusal's +reason+ (an
      # exception's, a DeliverResult's code) is the outcome's code, its
      # +message+ the words; #unresolved a firing whose target no longer
      # resolves (#target_of: gone, archived, or being continued since the
      # tick's check) says what #check would say.
      def unresolved(entry, reason, kind, code = nil)
        Outcome.new(id: entry.id, title: entry.title, status: kind == :skip ? "skipped" : "failed", detail: reason, entry: entry,
                    code: code)
      end

      def classify(entry, reason, message)
        status = SKIP_REASONS.include?(reason.to_s) ? "skipped" : "failed"
        Outcome.new(id: entry.id, title: entry.title, status: status, detail: message, entry: entry, code: reason&.to_s)
      end
    end
  end
end
