# frozen_string_literal: true

require_relative "config"
require_relative "log"
require_relative "child_reports"

module Samagotchi
  # A worker's wake budget: turns nobody typed (a delegate report's wake
  # turn, a finished background task's, an attached context source's) run
  # only past the start grace, at most session.max_wakes in a row with no
  # human input, and not after a failed one until a human's input (a
  # provider outage doesn't loop). Shared by every kind of wake; the Worker asks it before each and tells
  # it what happened. It also holds the reports a delegate wake turn was
  # started for until the turn's first boundary takes them (#hand_over,
  # #take_handed).
  #
  # A peer agent's messages (its mailbox: WorkerInbound#absorb_mail) have a
  # budget of their own on top: peer.turns wake turns in a row,
  # reset only by input typed in the web or a TUI (ClientId.interactive?),
  # not by chi send, which a peer can run (docs/peers.md). That count
  # outlives the worker: it starts from +peer_in_a_row+ (what the last
  # worker saved) and each change goes to +on_peer_count+ (the Worker saves
  # it in peer_receipts.json), so a peer that speaks once per idle exit is
  # held after peer.turns wakes as one that speaks every minute is.
  class WorkerWakes
    PEER_TURNS_KEY = "peer.turns"
    PEER_TURNS_DEFAULT = 3

    # @param grace [Numeric] seconds after the start with no wake turn
    # @param clock [#call] monotonic seconds
    # @param max [#call, nil] the budget; nil reads session.max_wakes
    # @param peer_max [#call, nil] the peer budget; nil reads peer.turns
    # @param peer_in_a_row [Integer] the peer wake turns in a row a previous
    #   worker left (PeerReceipts#peer_wakes)
    # @param on_peer_count [#call, nil] called with the peer count each time
    #   it changes (on the loop thread)
    def initialize(grace:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, max: nil, peer_max: nil,
                   peer_in_a_row: 0, on_peer_count: nil)
      @grace = grace
      @clock = clock
      @max = max
      @peer_max = peer_max
      @started_at = clock.call
      @in_a_row = 0
      @peer_in_a_row = peer_in_a_row.is_a?(Integer) && peer_in_a_row.positive? ? peer_in_a_row : 0
      @on_peer_count = on_peer_count
      @paused = false
      @budget_noticed = false
      @visitor_noticed = false
      @peer_noticed = false
      @cold_noticed = false
      @handed = nil
    end

    # Wake turns run since the last human input; peer wake turns since the
    # last interactive one.
    attr_reader :in_a_row, :peer_in_a_row

    def grace_left = @grace - (@clock.call - @started_at)

    def in_grace? = grace_left.positive?

    def max
      return @max.call if @max

      value = Integer(Config.get(ChildRing::MAX_WAKES_KEY), exception: false)
      value&.positive? ? value : ChildRing::MAX_WAKES_DEFAULT
    rescue StandardError
      ChildRing::MAX_WAKES_DEFAULT
    end

    # peer.turns: 0 (or less) is 0, the peer policy off.
    def peer_max
      return @peer_max.call if @peer_max

      value = Integer(Config.get(PEER_TURNS_KEY), exception: false)
      value ? [value, 0].max : PEER_TURNS_DEFAULT
    rescue StandardError
      PEER_TURNS_DEFAULT
    end

    # The peer wake turns that may run in a row: peer.turns, or
    # session.max_wakes when it is lower; 0 when the peer policy is off.
    def peer_turns
      peers = peer_max
      peers.zero? ? 0 : [peers, max].min
    end

    # Whether session.max_wakes holds wake turns now.
    def spent? = @in_a_row >= max

    # Why a wake (an attached context source's; +peer+: a peer agent's
    # answer) is held now, apart from the start grace, which is the
    # callers' (a wake may wait it out): :paused (a failed wake turn, until
    # a human's input), :continue (a continue offer waits), :max_wakes
    # (session.max_wakes spent), :peer_turns (a peer's, the peer budget
    # spent: peer.turns, or 0 with the peer policy off); nil when
    # nothing holds it. The first that applies, in that order. It logs
    # nothing: the callers write the lines.
    # @return [Symbol, nil]
    def wake_hold(awaiting_continue:, peer:)
      return :paused if @paused
      return :continue if awaiting_continue
      return :max_wakes if @in_a_row >= max
      return :peer_turns if peer && @peer_in_a_row >= peer_turns

      nil
    end

    # For delegate reports: :due when a wake turn may run now (the block
    # says reports wait; asked only when nothing else holds), :budget when
    # only the budget stops it, nil otherwise. The start grace is the
    # caller's (it shortens the idle sleep instead).
    def delegate_state(awaiting_continue:)
      return nil if @paused || awaiting_continue
      return nil unless yield

      @in_a_row < max ? :due : :budget
    end

    # For an attached context source asking to wake: no continue offer,
    # not paused, past the start grace and under the budget. +names+: the
    # sources asking, for the log line when the budget holds them.
    def context_open?(awaiting_continue:, names:)
      return false if in_grace?

      context_ready?(awaiting_continue:, names:)
    end

    # The context wake gates apart from start grace; used to decide whether
    # a wake must remain pending until that grace ends.
    def context_ready?(awaiting_continue:, names:)
      hold = wake_hold(awaiting_continue:, peer: false)
      Log.info(:worker, "context_wake_held", reason: "max_wakes", names: names.join(",")) if hold == :max_wakes
      hold.nil?
    end

    # For a background task that finished unseen (TaskWatch): no continue
    # offer, not paused, past the start grace and under the budget. #count!
    # when its wake turn starts.
    def task_open?(awaiting_continue:)
      !@paused && !awaiting_continue && !in_grace? && @in_a_row < max
    end

    # A wake turn starts; +peer+: for a peer's answer, which counts toward
    # both budgets. @return [Integer] the wake turns in a row now
    def count!(peer: false)
      if peer
        @peer_in_a_row += 1
        @on_peer_count&.call(@peer_in_a_row)
      end
      @in_a_row += 1
    end

    # A wake turn failed (or was stopped before it got anywhere): none
    # starts again until a human's input.
    def pause!
      @paused = true
    end

    # A human's input resets the budget, the pause and the budget notice;
    # an +interactive+ one (ClientId.interactive?: the web, a TUI) the peer
    # budget and its notice too. chi send isn't: a peer can run it.
    def human_input!(interactive: true)
      @in_a_row = 0
      @paused = false
      @budget_noticed = false
      @visitor_noticed = false
      return unless interactive

      @peer_noticed = false
      @cold_noticed = false
      return if @peer_in_a_row.zero?

      @peer_in_a_row = 0
      @on_peer_count&.call(0)
    end

    # @return [Boolean] true the first time the budget is spent since the
    #   last human input: the UIs hear it once
    def notice_budget!
      return false if @budget_noticed

      @budget_noticed = true
    end

    # @return [Boolean] true the first time a visitor's turn (an agent's
    #   that doesn't drive the session) is refused since the last human
    #   input: the UIs hear it once. Apart from #notice_budget!, which a
    #   delegate's or a task's notice may have spent this stretch.
    def notice_visitor!
      return false if @visitor_noticed

      @visitor_noticed = true
    end

    # @return [Boolean] true the first time a peer's answer is held since
    #   the last interactive input: the UIs hear it once
    def notice_peer_budget!
      return false if @peer_noticed

      @peer_noticed = true
    end

    # @return [Boolean] true the first time a peer's message is held for a
    #   cold cache (WorkerInbound::MailPart, :cold) since the last
    #   interactive input: the UIs hear it once. Apart from
    #   #notice_peer_budget!, whose text is about turn counts.
    def notice_peer_cold!
      return false if @cold_noticed

      @cold_noticed = true
    end

    # The idle loop's sleep: +poll+, or less while a wake (the block says
    # one is due) waits out the start grace.
    def idle_wait(poll)
      left = grace_left
      left.positive? && yield ? [left, poll].min : poll
    end

    # The reports a delegate wake turn runs for, until its first boundary
    # takes them (#take_handed); #drop_handed when the turn is over.
    def hand_over(reports)
      @handed = reports
    end

    # @return [Array, nil] the handed reports, once
    def take_handed
      reports = @handed
      @handed = nil
      reports
    end

    def drop_handed
      @handed = nil
    end
  end
end
