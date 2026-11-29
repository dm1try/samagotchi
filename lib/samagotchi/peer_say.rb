# frozen_string_literal: true

require_relative "chi_invocation"
require_relative "peer_mailbox"
require_relative "peer_receipts"
require_relative "session_chain/successor"
require_relative "session_paths"
require_relative "session_transition"

module Samagotchi
  # What chi peer say tells the peer, in chi's own words: the message's
  # number, then what chi did with it (a receipt within the wait), or why it
  # can't say yet, or why the say was refused; then the peer's other
  # messages held and unread now. Built where the say ran (SessionAccess::
  # Local#peer_say: this machine, or the remote's chi web) and drawn by
  # #line, so a --remote say prints the remote's line.
  #
  # +status+: :received, or a refusal (nothing written): :gone (no such
  # session), :deleting, :continued (+next_id+; +in_flight+ while its
  # continue runs: the new link is not saved yet), :busy (another change
  # of the session holds its transition lock), :not_paired, :old_worker
  # (a live worker without the peer mail), :full (UNTAKEN_MAX unread).
  # +serial+: the message's. +wake+: what the say saw at once, when it
  # didn't wait: :running (a turn runs), :starting, :stopped, :archived,
  # :owned (a one-turn chi run's), :start_failed, :no_turn (no turn yet),
  # :not_running (no worker, none asked), :deleting; nil when it waited.
  # +receipt+: the worker's (PeerReceipts::Receipt) within the wait, nil
  # without one. +earlier+: [[serial, reason]…] of the peer's other held
  # messages. +turns+: the wakes in a row that a held receipt's reason
  # names (peer turns or max wakes), as configured where the say ran.
  # +forwarded_to+: the link it went to when the id said to was continued
  # (the chain's live link, which has the pairing), nil when it went there.
  PeerSay = Data.define(:status, :serial, :wake, :receipt, :earlier, :next_id, :turns, :in_flight, :forwarded_to) do
    def initialize(status:, serial: nil, wake: nil, receipt: nil, earlier: [], next_id: nil, turns: nil,
                   in_flight: false, forwarded_to: nil) = super

    def received? = status == :received

    # The line for +peer+ (its name): "#12 received · woke chi". +id+: the
    # session said to, and +via+ how its commands are spelled where the
    # line is drawn: a stopped session's line names its chi --resume.
    def line(peer, id: nil, via: ChiInvocation::HERE)
      return PeerSay.refusal(status, peer, next_id, in_flight: in_flight) unless received?

      parts = ["##{serial} received", tail(peer, forwarded_to || id, via)]
      parts << "also held: #{PeerSay.held_list(earlier)}" unless earlier.empty?
      parts << "session continued as #{forwarded_to[0, 8]}: answer there" if forwarded_to
      parts.join(" · ")
    end

    def to_h
      { "status" => status.to_s, "serial" => serial, "wake" => wake&.to_s, "receipt" => receipt&.to_h,
        "earlier" => earlier, "next_id" => next_id, "turns" => turns, "in_flight" => (true if in_flight),
        "forwarded_to" => forwarded_to }.compact
    end

    # The JSON a chi web answered (#to_h); nil for another shape.
    def self.from_h(data)
      return nil unless data.is_a?(Hash) && PeerSay::STATUSES.include?(data["status"].to_s)

      earlier = Array(data["earlier"]).select { |pair| pair.is_a?(Array) && pair[0].is_a?(Integer) }
                                       .map { |serial, reason| [serial, reason.to_s] }
      new(status: data["status"].to_sym, serial: (data["serial"] if data["serial"].is_a?(Integer)),
          wake: (data["wake"].to_sym if PeerSay::WAKES.include?(data["wake"].to_s)),
          receipt: PeerReceipts::Receipt.from_h(data["receipt"]), earlier: earlier,
          next_id: data["next_id"]&.to_s, turns: (data["turns"] if data["turns"].is_a?(Integer)),
          in_flight: data["in_flight"] == true, forwarded_to: PeerSay.id_or_nil(data["forwarded_to"]))
    end

    # A session id a chi web named, else nil.
    def self.id_or_nil(value) = value.is_a?(String) && SessionPaths.valid_id?(value) ? value : nil

    # The words of a refused say, nothing written.
    def self.refusal(status, peer, next_id, in_flight: false)
      case status
      when :gone then "no such session"
      when :deleting then "this session is being deleted"
      when :continued then PeerSay.continued(next_id, in_flight, "say it there", "say it again")
      when :busy then SessionTransition::Busy.new(nil).message
      when :not_paired then "not paired: run the pair script"
      when :old_worker then "this session's chi is older than chi peer: restart the session (chi sessions restart)"
      when :full then "chi has #{PeerMailbox::UNTAKEN_MAX} unread messages from #{peer}"
      else status.to_s
      end
    end

    # A continued link's refusal (SessionChain::Continued, "this session"),
    # then what to do: +what+ there, or, while its continue still runs,
    # +again+ in a moment (the same command: once the new link is saved, a
    # say or pair of this id goes there).
    def self.continued(next_id, in_flight, what, again)
      "#{SessionChain::Continued.new(nil, next_id, in_flight: in_flight).message}: #{in_flight ? "#{again} in a moment" : what}"
    end

    # "#10, #11 (paused)", a run of one reason at a time.
    def self.held_list(earlier)
      earlier.chunk_while { |a, b| a[1] == b[1] }.map do |run|
        "#{run.map { |serial, _| "##{serial}" }.join(", ")} (#{PeerSay::SHORT_WORDS.fetch(run.first[1], run.first[1].tr("_", " "))})"
      end.join(", ")
    end

    private

    def tail(peer, id, via)
      return "#{PeerSay::AT_ONCE.fetch(wake)} (#{via.resume(id[0, 8])})" if wake == :stopped && id
      return PeerSay::AT_ONCE.fetch(wake) if wake
      return "no answer from chi yet" unless receipt

      case receipt.state
      when "woke" then "woke chi"
      when "noted" then "noted"
      when "read" then "chi is reading it"
      when "ended" then "chi read it (#{receipt.outcome == "canceled" ? "stopped" : receipt.outcome})"
      when "held" then "held: #{held_words(receipt.reason)} · #{PeerSay::HELD_UNTIL.fetch(receipt.reason, PeerSay::HELD_UNTIL["paused"])}"
      else "refused: #{refused_words(receipt.reason, peer)}"
      end
    end

    def held_words(reason)
      count = turns || 0
      case reason
      when "peer_turns" then "#{count} peer turn#{"s" unless count == 1} in a row (#{PeerSay::PEER_TURNS_KEY})"
      when "max_wakes" then "#{count} wake turn#{"s" unless count == 1} in a row (session.max_wakes)"
      else PeerSay::HELD_WORDS.fetch(reason, reason.to_s.tr("_", " "))
      end
    end

    def refused_words(reason, peer)
      return "no bundle in that session declares peer #{peer}" if reason == "undeclared"

      "chi couldn't read that message file"
    end
  end

  # The longest a say waits for chi's answer (--wait).
  PeerSay::WAIT_MAX = 30
  # Between two looks at the receipts while it waits.
  PeerSay::POLL_SECONDS = 0.25

  # What chi peer pair did: :paired (+link+), or a refusal (nothing
  # written): :continued (+next_id+, +in_flight+ as PeerSay's), :busy,
  # :old_worker (a live worker without the peer mail). +forwarded_to+ as
  # PeerSay's: the chain's live link it paired, when the id was continued.
  PeerPaired = Data.define(:status, :link, :next_id, :in_flight, :forwarded_to) do
    def initialize(status:, link: nil, next_id: nil, in_flight: false, forwarded_to: nil) = super

    def refusal
      case status
      when :continued then PeerSay.continued(next_id, in_flight, "pair with it", "pair again")
      when :busy then SessionTransition::Busy.new(nil).message
      when :old_worker then PeerSay.refusal(:old_worker, nil, nil)
      end
    end
  end

  # What chi peer unpair did: whether there was a pairing (+unpaired+),
  # whether a wait for the peer ended (+waited+: /claude pair's mark,
  # PeerPresence) and, when the id was continued, the chain's live link it
  # ended (+forwarded_to+).
  PeerUnpaired = Data.define(:unpaired, :forwarded_to, :waited) do
    def initialize(unpaired:, forwarded_to: nil, waited: false) = super
  end

  PeerSay::STATUSES = %w[received gone deleting continued busy not_paired old_worker full].freeze
  PeerSay::WAKES = %w[running starting stopped archived owned start_failed no_turn not_running deleting].freeze
  # The setting a peer_turns hold names (WorkerWakes::PEER_TURNS_KEY: the
  # CLI loads no worker).
  PeerSay::PEER_TURNS_KEY = "peer.turns"
  # What the say says at once, without waiting for a receipt.
  PeerSay::AT_ONCE = {
    running: "chi is in a turn: it reads this when the turn ends",
    starting: "chi is starting",
    # Only its owner's message starts it again (a peer's never does): the
    # line adds its chi --resume when it knows the session.
    stopped: "chi is stopped: it reads this when its user starts it",
    archived: "this session is archived: it reads this if you reopen it",
    owned: "a one-turn chi run has this session: it reads this at its next start",
    start_failed: "chi's worker isn't running and couldn't be started from here: it reads this at its next start",
    no_turn: "chi hasn't had a turn yet: it reads this with its first",
    not_running: "chi's worker isn't running: it reads this at its next start",
    deleting: "this session is being deleted"
  }.freeze
  # A held receipt's reason in a sentence (peer_turns and max_wakes count).
  PeerSay::HELD_WORDS = {
    "off" => "#{PeerSay::PEER_TURNS_KEY} is 0",
    "paused" => "wakes are paused after a failed wake turn",
    "continue" => "a continue offer waits for the user",
    "queued" => "a message is queued ahead of it",
    "exit" => "chi is exiting",
    "leaving" => "chi's worker is leaving",
    "before_turn" => "a turn is starting",
    "cold" => "chi's cache is cold"
  }.freeze
  # And until when it waits.
  PeerSay::HELD_UNTIL = {
    "off" => "waits for the user's next message", "paused" => "waits for the user's next message",
    "continue" => "waits for the user's next message", "max_wakes" => "waits for the user's next message",
    "peer_turns" => "waits for the user's next message", "cold" => "waits for the user's next message",
    "queued" => "chi reads it in its next turn", "before_turn" => "chi reads it in that turn",
    "exit" => "it reads this at its next start", "leaving" => "it reads this at its next start"
  }.freeze
  # A reason in a few words (the "also held" list, the chip's).
  PeerSay::SHORT_WORDS = {
    "off" => "off", "paused" => "paused", "continue" => "continue offer", "max_wakes" => "max wakes",
    "peer_turns" => "peer turns", "queued" => "queued", "exit" => "exit", "leaving" => "leaving",
    "before_turn" => "before a turn", "cold" => "cold"
  }.freeze
end
