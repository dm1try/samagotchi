# frozen_string_literal: true

require "fileutils"
require "securerandom"
require_relative "client_id"
require_relative "session"
require_relative "session_inbox"
require_relative "reply_wait"
require_relative "steer"
require_relative "turn_origin"
require_relative "log"
require_relative "background_thread"
require_relative "config"
require_relative "tools/delegate_wait"
require_relative "tools/delegate_cursor"

module Samagotchi
  # Loaded on first use: this autoload keeps SessionManager and its ~80
  # files unloaded until the delegate/session path needs them.
  autoload :SessionManager, File.expand_path("session_manager", __dir__)

  # A delegate child's news reaching its parent by itself (the delegate
  # tool's wait: false). The child rings (ChildRing): a small file in the
  # parent's children/ dir. The parent's worker reads the rings
  # (ChildReports) and asks each child what happened, as delegate_result
  # would, and hands the model a report: mid-turn at the next iteration
  # boundary, or in a turn of its own when the parent was idle (Worker).
  # The rings stay on disk until the turn that took them is kept, so a
  # worker that exits, restarts or crashes meanwhile loses nothing.
  module ChildRing
    MODE_KEY = "session.delegate_reports"
    MODES = %w[wake queue off].freeze
    # Turns an idle parent runs for reports in a row with no human input.
    MAX_WAKES_KEY = "session.max_wakes"
    MAX_WAKES_DEFAULT = 10
    # How long a leaving worker waits for the parent wakes it started
    # (#await_wakes): a wake only spawns a worker, well under a second.
    WAKE_JOIN_SECONDS = 5

    # The wake threads #ring started in this process, until #await_wakes.
    @wakes = []
    @wakes_mutex = Mutex.new

    module_function

    # wake: an idle parent runs a turn for a report; queue: reports wait
    # for its next turn; off: no rings at all.
    def mode
      value = Config.get(MODE_KEY).to_s
      MODES.include?(value) ? value : "wake"
    rescue StandardError
      "wake"
    end

    # Ring +child+'s parent; best effort (a failure is logged, never
    # raised): a ring delivery (InboxDelivery.deliver :ring). The ring file
    # goes to the parent parent.json names; its WakePolicy decides whether
    # a worker starts (a parent with none, idle, in wake mode), and for an
    # archived parent with a later link, that link (the one whose
    # ChildReports reads the ring). A start runs on a thread.
    # @param child [Session] a delegate child
    # @param why [String] "turn_end", "question" or "crash"
    # @param wake [#call, nil] (parent id) starts the worker the policy
    #   decided on; nil: SessionManager.start_for_inbox on a thread
    # @return [String, nil] the ring file, nil when none was written
    # The parent is read fresh: a continue may have moved the child to the
    # chain's new link (Session::PARENT_FILE) since its worker loaded it.
    def ring(child, why:, state_dir:, wake: nil)
      return nil if mode == "off"
      return nil unless child&.delegate?
      # A Verify fresh child's verdict reaches its parent's card
      # (VerifyFresh.forward), never its conversation.
      return nil if child.verify_fresh

      parent_id = Session.parent_override(child.id, state_dir: state_dir) || child.parent_id
      return nil unless parent_id

      # A deleted parent gets no orphan dir: the delivery refuses it (:gone).
      path = nil
      InboxDelivery.deliver(:ring, parent_id, state_dir: state_dir, wake: mode == "wake",
                                             start: starter(state_dir, wake)) do |at|
        path = SessionInbox.write_ring(Session.session_dir(at, state_dir: state_dir), child_id: child.id, why: why)
        Log.info(:worker, "delegate_rang", parent: at[0, 8], why: why)
        true
      end
      path
    rescue StandardError => e
      Log.warn(:worker, "delegate_ring_failed", parent: child&.parent_id.to_s[0, 8], error: e.class.name, msg: e.message)
      nil
    end

    # The ring delivery's start: +wake+, or SessionManager.start_for_inbox
    # on a thread (#await_wakes joins it), so the child's turn doesn't wait
    # for a spawn.
    def starter(state_dir, wake)
      return ->(id) { wake.call(id).then { :woken } } if wake

      lambda do |id|
        thread = BackgroundThread.start("delegate-wake", area: :worker, kind: :one_shot) do
          SessionManager.start_for_inbox(id, state_dir: state_dir, event: :delegate_woke_parent)
        rescue StandardError => e
          Log.warn(:worker, "delegate_wake_failed", parent: id[0, 8], error: e.class.name, msg: e.message)
        end
        @wakes_mutex.synchronize { @wakes = @wakes.select(&:alive?) << thread }
        :woken
      end
    end

    # Waits up to +timeout+ for the parent wakes this process started: a
    # worker's teardown, since its process exits right after (a crash's
    # ring comes just before it) and an exit kills a wake midway, before
    # it spawned the parent's worker.
    # @return [Integer] the wakes still running after it
    def await_wakes(timeout = WAKE_JOIN_SECONDS)
      threads = @wakes_mutex.synchronize { @wakes.tap { @wakes = [] } }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      threads.each { |thread| thread.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max) }
      left = threads.count(&:alive?)
      Log.warn(:worker, "delegate_wakes_left", count: left) if left.positive?
      left
    end
  end

  # The parent's side: reads the rings in its children/ dir and turns them
  # into reports for its model. One per worker; the turn thread and the
  # loop thread both call it (never at once: worker turns run on the loop
  # thread, the drain inside them).
  #
  # A turn takes reports (#take, at each boundary) and the worker settles
  # them as the turn ends: #commit when the turn stays in the conversation
  # (completed, canceled, or failed but kept: its work stayed, or a reminder
  # or continue turn's): the cursors move on (DelegateCursors) and the rings
  # go; #release when its end rolled it back (a failed turn that got
  # nowhere, a canceled continue turn): the next turn reads the same rings
  # again. So the model gets each report once (a later !rollback that
  # erases a kept turn drops what it read, as before).
  class ChildReports
    SOURCE = Speaker::DELEGATE_REPORT

    # A report for the model: the text delegate_result would return
    # (DelegateWait.finish, its report variant), the cursor it moves the child to,
    # and the cursor it was read from (a commit after the model moved it
    # itself, with delegate_result, leaves it alone).
    # +relay+: the child's question when it goes to the parent's user
    # (Tools::DelegateRelay.relay?): #resolve relays it on the turn thread
    # and gives the report its outcome line; +text+ is the question's
    # report until then (what a parent with no relay gets).
    Report = Data.define(:child_id, :text, :before, :after, :rings, :claim_id, :relay) do
      def initialize(relay: nil, **) = super

      def line(mark: nil) = Steer::Line.new(text: text, source: ChildReports::SOURCE, mark: mark)
      def origin = TurnOrigin.new(client_id: "#{ClientId::CHILD_PREFIX}#{child_id[0, 8]}")
    end

    # @param predecessor [String, nil] the link this session continues
    #   (Session#continues): a child a continue moved here may have rung it
    #   just as it moved (#ring_files)
    def initialize(session_id:, state_dir:, predecessor: nil)
      @session_id = session_id
      @state_dir = state_dir
      @session_dir = Session.session_dir(session_id, state_dir: state_dir)
      @predecessor_dir = Session.valid_id?(predecessor) ? Session.session_dir(predecessor, state_dir: state_dir) : nil
      Tools::DelegateCursors.clear_report_claims(@session_id, state_dir: @state_dir)
      # child id → the Report this turn took for it (rings merged).
      @taken = {}
      # child id → the question id whose relay card a Stop closed (#hold_back).
      @held = {}
    end

    # The user's next input: questions held back after a Stop are offered again.
    def release_holds = @held.clear

    # Whether a ring this turn hasn't taken waits (the idle loop's check).
    def waiting?
      return false if ChildRing.mode == "off"

      taken = taken_rings
      ring_files.any? { |file| !taken.include?(file) && !held?(file) }
    end

    # The reports for rings this turn hasn't taken yet, recorded as taken.
    # A ring that turns out to say nothing new (the reply was already given,
    # an approval the user answers on the child's card) is deleted.
    # @return [Array<Report>]
    def take
      return [] if ChildRing.mode == "off"

      taken = taken_rings
      fresh = ring_files.reject { |file| taken.include?(file) || held?(file) }
      by_child = fresh.group_by { |file| SessionInbox.read_ring(file)&.dig(:child_id) }
      by_child.filter_map do |child_id, rings|
        report = child_id && report_for(child_id, rings)
        unless report
          delete_rings(rings)
          next
        end

        @taken[child_id] = merge_taken(@taken[child_id], report)
        report
      end
    end

    # The turn that took the reports was kept: move each child's cursor on
    # and delete the rings.
    def commit
      @taken.each_value do |report|
        Tools::DelegateCursors.update(@session_id, report.child_id, state_dir: @state_dir) do |cursor|
          next cursor unless cursor.report_claim&.id == report.claim_id

          current = cursor.without_claim
          current == report.before.without_claim ? report.after.without_claim : current
        end
        delete_rings(report.rings)
      rescue StandardError => e
        Log.warn(:worker, "delegate_commit_failed", child: report.child_id[0, 8], error: e.class.name, msg: e.message)
      end
      @taken = {}
    end

    # The turn was rolled back: its rings stay for the next one.
    def release
      @taken.each_value do |report|
        Tools::DelegateCursors.update(@session_id, report.child_id, state_dir: @state_dir) do |cursor|
          cursor.report_claim&.id == report.claim_id ? cursor.without_claim : cursor
        end
      end
      @taken = {}
    end

    # A report whose question goes to the parent's user, settled: relayed
    # through +relay+ (DelegateRelay.call: blocks until the card is
    # answered, closed or the turn stopped) and given the outcome line as
    # its text. Runs on the turn thread, before the boundary merges it.
    # The child's question answered since the ring was taken opens no card;
    # nor does one already answered on a relay (RelayDesk#settled?).
    # @param relay [#open_question, #relay_desk, nil] Engine#relay_peer;
    #   nil: the report's question text, as without P4's relay
    # @return [Report, nil] nil when the parent's turn was stopped with the
    #   card open: the report is released (its ring and the cursor stay), so
    #   the next turn offers it again
    def resolve(report, relay:)
      return report unless report.relay
      return report.with(relay: nil) unless relay

      question = report.relay
      label = Tools::DelegateRelay.label(question)
      line = if Session.load(report.child_id, state_dir: @state_dir).pending_question&.id.to_s != question.id.to_s
               Tools::DelegateRelay.line(label, Tools::DelegateRelay::CLOSED_ON_CHILD)
             elsif relay.relay_desk.settled?(report.child_id, question.id)
               Tools::DelegateRelay.line(label, "answered on a relay already; it waits for the user on the child")
             else
               outcome = Tools::DelegateRelay.call(report.child_id, question, relay: relay, state_dir: @state_dir)
               return hold_back(report) if outcome.stopped

               outcome.line
             end
      resolved = report.with(relay: nil, text: relayed_text(report.child_id, line))
      @taken[report.child_id] = resolved if @taken[report.child_id]&.claim_id == report.claim_id
      resolved
    rescue ArgumentError => e
      # The child is gone (or a bug): its question's report, as without a relay.
      Log.info(:worker, "delegate_relay_unresolved", child: report.child_id[0, 8], error: e.message)
      report.with(relay: nil)
    end

    # A relay report the parent's turn stopped on, or one behind it in the
    # same take: released (its ring and the cursor stay) and held back, so
    # no wake turn offers that question again until the user's next input
    # (#release_holds); other children's rings go on.
    # @return [nil]
    def hold_back(report)
      @held[report.child_id] = report.relay.id.to_s
      release_report(report)
    end

    private

    # A ring of a child whose held-back question still waits.
    def held?(file)
      child_id = SessionInbox.read_ring(file)&.dig(:child_id)
      question_id = @held[child_id] or return false
      Session.load(child_id, state_dir: @state_dir).pending_question&.id.to_s == question_id
    rescue ArgumentError
      false
    end

    # A relayed question's report: the outcome line, then the next reply's
    # promise (as a report's question text ends).
    def relayed_text(child_id, line)
      Tools::DelegateWait.result(child_id, "question", "#{line}\n#{Tools::DelegateWait::REPORT_NEXT_REPLY}")
    end

    # One taken report back: its cursor claim goes, its rings stay untaken.
    # @return [nil]
    def release_report(report)
      @taken.delete(report.child_id)
      Tools::DelegateCursors.update(@session_id, report.child_id, state_dir: @state_dir) do |cursor|
        cursor.report_claim&.id == report.claim_id ? cursor.without_claim : cursor
      end
      nil
    end

    def taken_rings
      @taken.values.flat_map(&:rings)
    end

    # The rings in children/, and the predecessor's rings from children a
    # continue moved here (their parent.json names this session): a ring
    # its child wrote as the move went on. Another child's ring there is
    # the predecessor's, left alone.
    def ring_files
      own = SessionInbox.find_ring_files(@session_dir)
      return own unless @predecessor_dir

      strays = SessionInbox.find_ring_files(@predecessor_dir).select do |file|
        child_id = SessionInbox.read_ring(file)&.dig(:child_id)
        Session.valid_id?(child_id) && Session.parent_override(child_id, state_dir: @state_dir) == @session_id
      end
      own + strays
    end

    # A second ring for a child taken earlier in this turn: this report's
    # cursors (#report_for), both reports' rings.
    def merge_taken(earlier, report)
      return report unless earlier

      report.with(rings: earlier.rings + report.rings)
    end

    # @return [Report, nil] nil when the child has nothing to report
    def report_for(child_id, rings)
      child = Session.load(child_id, state_dir: @state_dir)
      return nil unless child.parent_id == @session_id

      current = Tools::DelegateCursors.get(@session_id, child_id, state_dir: @state_dir)
      earlier = @taken[child_id]
      # Until the turn commits, the file holds the cursor from before the
      # first report, plus its claim. A second ring reads on from where that
      # report left it, and a commit moves on from the file's. If the model
      # moved the cursor meanwhile (delegate_result), the file's is the truth.
      kept = earlier && current.without_claim == earlier.before.without_claim ? earlier : nil
      before = kept ? kept.after : current
      # A follow-up's turn (DelegateCursor#turn) is reported by its own
      # reply, as delegate_result takes it, not a newer queued turn's.
      wait = ReplyWait.call(child_id, state_dir: @state_dir, **ReplyWait::Target.from_cursor(before, child: child).to_h,
                                      timeout: 0)
      return nil unless reportable?(wait)

      claim_id = before.report_claim&.id || SecureRandom.hex(16)
      after = before.without_claim.with(reply_file: wait.status == :done ? wait.file : before.reply_file,
                                        turn: wait.status == :waiting_for_answer ? before.turn : nil)
                    .with_baseline(ReplyWait.baseline_of(wait.session))
      claim = Tools::ReportClaim.new(id: claim_id, file: wait.file, cursor: after)
      return nil unless Tools::DelegateCursors.claim_report(@session_id, child_id, expected: current, claim: claim,
                                                            state_dir: @state_dir)

      # A reported end is the follow-up turn's too (DelegateCursor#turn):
      # a later wait on it would repeat its reply.
      after = after.with(report_claim: claim)
      text = Tools::DelegateWait.finish(wait, child_id, timeout: 0, report: true)
      Report.new(child_id: child_id, text: text, before: kept ? kept.before : before, after: after, rings: rings, claim_id: claim_id,
                 relay: relay?(wait) ? wait.question : nil)
    rescue ArgumentError
      nil # the child is gone
    end

    # A reply, a turn that left none, a crash, or a question the parent's
    # model decides (its own ask_user_question, the step-limit continue, a
    # hook's question). Approvals are the user's (the relay, while the
    # parent waits; else on the child's card).
    def reportable?(wait)
      case wait.status
      when :done, :no_reply, :error then true
      when :waiting_for_answer then REPORTED_KINDS.include?(wait.question&.kind&.to_s)
      else false
      end
    end

    REPORTED_KINDS = [nil, "", "continue", Tools::DelegateRelay::HOOK_KIND].freeze

    # Whether the child's question goes to this parent's user rather than
    # its model (Tools::DelegateRelay.relay?, under the child's strategy).
    def relay?(wait)
      wait.status == :waiting_for_answer && wait.question.kind.to_s == Tools::DelegateRelay::HOOK_KIND &&
        Tools::DelegateRelay.relay?(wait.question, strategy: Guardrails::ParentPolicy.for_session(wait.session))
    end

    def delete_rings(rings)
      rings.each { |file| FileUtils.rm_f(file) }
    end
  end
end
