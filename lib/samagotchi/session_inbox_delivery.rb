# frozen_string_literal: true

require_relative "session"
require_relative "session_inbox"
require_relative "archive_store"
require_relative "client_id"
require_relative "worker_presence"
require_relative "continue_intent"
require_relative "session_chain/links"
require_relative "session_chain/sharing"
require_relative "session_chain/successor"
require_relative "session_transition"

module Samagotchi
  # Loaded on first use: this autoload keeps SessionManager and its ~80
  # files unloaded until a delivery starts a worker.
  autoload :SessionManager, File.expand_path("session_manager", __dir__)

  # The session inbox's one delivery path (InboxDelivery.deliver): which link
  # a delivery goes to (Head), whether it is refused, its write (the kind's
  # own writer, unchanged), one read of the worker's presence after it, and
  # what that means for a worker (WakePolicy). Its own name, apart from the
  # file queue (SessionInbox) it writes through: the queue reads files, this
  # starts workers. Loaded on first use, from session_inbox.rb's autoload:
  # the bundle test kit's load budget (spec/samagotchi/testing/sandbox_spec.rb)
  # stays as it was.
  module InboxDelivery
    # A delivery of +kind+ to session +target+ (Dispatch.deliver: resolve,
    # refuse, the block's write, one presence read, the WakePolicy's wake).
    # @return [Delivered]
    def self.deliver(kind, target, **, &) = Dispatch.deliver(kind, target, **, &)

    # The wake half of #deliver alone (Dispatch.wake).
    # @return [Delivered]
    def self.wake(kind, target, **) = Dispatch.wake(kind, target, **)

    # Where a delivery for +asked+ goes: +id+, reached +via+ :pinned (the
    # kind never follows a chain), :same (followed, nothing to follow),
    # :head (a later link of +asked+'s chain) or :continuing (a send whose
    # link is being continued: +id+ is the successor, not saved yet; the
    # sender asks again in a moment, Head.resolve).
    Resolved = Data.define(:id, :asked, :via) do
      # How a line names where it went: +asked+'s short id, or
      # "OLD → NEW (continued)" when a later link took it (chi send's and
      # chi note's one wording).
      def self.label(asked, id)
        return asked[0, 8] if asked == id

        "#{asked[0, 8]} → #{id[0, 8]} (continued)"
      end

      def label = Resolved.label(asked, id)

      def continuing? = via == :continuing

      # The refusal of a send whose link is still being continued once the
      # sender's wait is over.
      def continuing_refusal = "#{SessionChain::Continued.new(asked, id, in_flight: true).message}; send again in a moment"
    end

    # A delivery's outcome.
    # @!attribute kind [Symbol] the WakePolicy row
    # @!attribute id [String] the session whose worker the outcome is about
    #   (a ring's file stays with +asked+: WakePolicy#resolves :reader)
    # @!attribute asked [String] the id the caller named
    # @!attribute via [Symbol] Resolved#via
    # @!attribute status [Symbol] :refused (nothing written), :queued (a
    #   worker sees it: one runs, is starting or was started) or :waits (no
    #   worker comes: it waits for the next start)
    # @!attribute wake [Symbol] WakePolicy#decide's outcome, :woken for a
    #   start made, or the refusal (:gone, :deleting: a deleter holds its
    #   lock, :owned: a one-turn chi run's, :scratch; a :shared row's
    #   :continued, a continue holding the transition lock names its new
    #   link, or :busy, another transition holds it: Hold.under). :deleting after the
    #   write (status :waits) is a delete that took the lock meanwhile: the
    #   file goes with the session (a caller that reports the delivery takes
    #   it back, SessionInbox.withdraw)
    # @!attribute queued [Integer, nil] notes waiting (a note kind's), nil else
    # @!attribute successor [SessionChain::Successor, nil] the new link a
    #   refused :continued names (the continue in flight, or the saved
    #   successor: Hold.under / Sharing.answer's read), nil otherwise
    Delivered = Data.define(:kind, :id, :asked, :via, :status, :wake, :queued, :successor) do
      def initialize(kind:, id:, asked:, via:, status:, wake:, queued: nil, successor: nil) = super

      def refused? = status == :refused
    end

    # What a delivery of one kind may do to a session's worker: one frozen
    # row per kind (ROWS), decided on WorkerPresence's predicates alone, in
    # one order for every kind (#decide).
    # @!attribute kind [Symbol] :send, :note, :push, :peer, :ring, :fresh_verdict,
    #   :leave (WorkerBoot's respawn, not a delivery), or a turn delivery's
    #   unattended sender (deliver_turn, #for_sender): :schedule, :plugin,
    #   :delegate, :participant, :automatic
    # @!attribute resolves [Symbol] which link it goes to (Head.resolve):
    #   :pinned the id named; :head the chain's newest link from it; :reader
    #   the link that reads the named one's file (a ring: the file stays with
    #   the parent parent.json names, ChildReports reads its predecessor's
    #   rings, so the wake goes one hop at most)
    # @!attribute starts [Boolean] it may start a worker
    # @!attribute unstops [Boolean] it starts a stopped session (a resume
    #   clears the stop): send only (a person's)
    # @!attribute starts_archived [Boolean] it starts an archived link
    #   (input from a person un-archives it): send (and leave) only
    # @!attribute refuse_tui [Boolean] a one-turn chi run's session refuses it
    # @!attribute refuse_scratch [Boolean] a chi scratch session refuses it
    # @!attribute hold [Symbol] what the delivery holds of the session's
    #   transition lock around its check and write (Hold.under, in the
    #   seats: Dispatch.deliver / .wake, SessionManager.deliver_turn):
    #   :shared (a transition holding it refuses the delivery, naming the
    #   continue's new link when one is in flight, else busy) or :none (it
    #   goes in as before, for +hold_reason+). Every row names it.
    # @!attribute hold_reason [String, nil] why a :none row takes no hold
    #   (nil for :shared)
    WakePolicy = Data.define(:kind, :resolves, :starts, :unstops, :starts_archived, :refuse_tui, :refuse_scratch,
                             :hold, :hold_reason) do
      def initialize(hold:, hold_reason: nil, **) = super

      # Whether the delivery takes the transition lock shared.
      def shared? = hold == :shared

      # @return [WakePolicy]
      # @raise [ArgumentError] no such kind
      def self.for(kind) = WakePolicy::ROWS.fetch(kind) { raise ArgumentError, "no inbox kind #{kind.inspect}" }

      # The row a turn delivery from +client_id+ reads: its kind by the
      # sender (ClientId.wake_kind), never a caller's flag.
      # @return [WakePolicy]
      def self.for_sender(client_id) = self.for(ClientId.wake_kind(client_id))

      # Why the delivery is refused before anything is written, else nil:
      # :gone (no session), :deleting (a deleter holds its lock: what is
      # written goes with it), :owned (a one-turn chi run's), :scratch.
      # @param load [#call, nil] the session, read only when the scratch
      #   flag decides (nil: not a scratch session)
      # @return [Symbol, nil]
      def refusal(presence, load: nil)
        return :gone unless presence.exists?
        return :deleting if presence.deleting?
        return :owned if refuse_tui && presence.tui_owned?

        :scratch if refuse_scratch && scratch?(load)
      end

      # What the delivery means for the session's worker, in this order:
      # :gone, :owned (a one-turn chi run's), :deleting (a deleter holds the
      # lock: the session is going, no worker sees it), :starting (a
      # storage migration holds it still: OwnerLock::MIGRATING), :live (a worker holds it: it
      # sees the delivery), :stopped (the stop marker: the only "stopped",
      # the file's status never decides), :archived, :starting (a worker is
      # being started: it reads the store on its first pass), :none (the
      # kind never starts one), :off (+wake+ false: none was asked),
      # :scratch (its terminal's alone; the file is read last, only here),
      # :start (start one).
      # @param wake [Boolean] the delivery asks for a worker (a ring in wake
      #   mode, a push with wake)
      # @return [Symbol]
      def decide(presence, wake: true, load: nil)
        return :gone unless presence.exists?
        return :owned if presence.tui_owned?
        return :deleting if presence.deleting?
        # A storage migration still holding the lock past the wait
        # (WorkerPresence.settled): read as a start pending, the delivery
        # on disk for the next start.
        return :starting if presence.migrating?
        return :live if presence.owned?
        return :stopped if presence.stop_marked? && !unstops
        return :archived if presence.archived? && !starts_archived
        # A stop cancels a start's hold-off for a kind that clears it
        # (WorkerPresence#start_pending?).
        return :starting if unstops ? presence.start_pending? : presence.starting?
        return :none unless starts
        return :off unless wake
        return :scratch if scratch?(load)

        :start
      end

      private def scratch?(load) = load ? load.call.scratch == true : false
    end

    # A send follows a chain as a note does: input for a continued link
    # goes to its chain's newest link (chi send resolves it up front,
    # SessionAccess#head; SessionManager.deliver_turn resolves nothing, but
    # refuses that followed send when a continue took the archived link
    # since, and chi send resolves again: deliver_turn's follow:).
    # What stays on the id it names doesn't ask Head: the web composer (a
    # person on that page means that session), a participant's grant (one
    # session), delegate follow-ups, Plugin::Sessions and Schedules (the
    # chain's end, SessionChain::Links#latest: a firing continues the end,
    # and never un-archives a retired chain).
    WakePolicy::ROWS = {
      send: WakePolicy.new(kind: :send, resolves: :head, starts: true, unstops: true, starts_archived: true,
                           refuse_tui: true, refuse_scratch: true, hold: :shared),
      # A note's moves are its own: one written before a continue's
      # NoteMove.move moves, one after is adopted by the new link
      # (NoteMove.adoption), a failed continue's go back (give_back), and the
      # new link's boot writes its own (objectives) inside the continue's
      # hold: a refusal would lose what those already carry.
      note: WakePolicy.new(kind: :note, resolves: :head, starts: false, unstops: false, starts_archived: false,
                           refuse_tui: true, refuse_scratch: true, hold: :none,
                           hold_reason: "NoteMove moves, adopts and gives back a note written during a continue; " \
                                        "the new link's boot writes its own inside the continue's hold"),
      push: WakePolicy.new(kind: :push, resolves: :pinned, starts: true, unstops: false, starts_archived: false,
                           refuse_tui: false, refuse_scratch: false, hold: :shared),
      # A peer agent's message (chi peer say, PeerMailbox.post): a push's row.
      peer: WakePolicy.new(kind: :peer, resolves: :pinned, starts: true, unstops: false, starts_archived: false,
                           refuse_tui: false, refuse_scratch: false, hold: :shared),
      ring: WakePolicy.new(kind: :ring, resolves: :reader, starts: true, unstops: false, starts_archived: false,
                           refuse_tui: false, refuse_scratch: false, hold: :none,
                           hold_reason: "ChildReports rings once, no retry; a continue's ChildMove moves the rings " \
                                        "(return_rings gives them back), and its undo wakes for them on its own token"),
      fresh_verdict: WakePolicy.new(kind: :fresh_verdict, resolves: :pinned, starts: false, unstops: false,
                                    starts_archived: false, refuse_tui: false, refuse_scratch: false, hold: :none,
                                    hold_reason: "VerifyFresh.forward writes once, no retry; the verdict is for " \
                                                 "the card in the parent it names, continued or not, and starts " \
                                                 "no worker"),
      # Not a delivery: a worker's own leave starting its successor for
      # what waits (input, rings) or a restart (WorkerBoot, after the
      # lock's release). A stop wins; an archived session's input still
      # starts it, as a send's would have.
      leave: WakePolicy.new(kind: :leave, resolves: :pinned, starts: true, unstops: false, starts_archived: true,
                            refuse_tui: false, refuse_scratch: false, hold: :none,
                            hold_reason: "a respawn after the worker's own release spans two processes (outside " \
                                         "the lock, D3); a refusal would drop a restart or queued input's start with " \
                                         "no retry, and a continue stops the worker first (the stop wins)"),
      # A turn delivery's unattended senders (deliver_turn reads the row by
      # the sender, ClientId.wake_kind): they start an idle session as a send
      # does, but a stop and an archive are the owner's (the sender is
      # refused, SessionManager::DeliverResult::STOPPED / ARCHIVED). They
      # stay on the id they name. :agent is an agent's chi send (it follows a
      # chain itself: SendCommand#target). :automatic is any sender chi
      # doesn't name.
      **%i[schedule plugin delegate participant agent automatic].to_h do |kind|
        [kind, WakePolicy.new(kind: kind, resolves: :pinned, starts: true, unstops: false, starts_archived: false,
                              refuse_tui: true, refuse_scratch: true, hold: :shared)]
      end
    }.freeze

    # Which link of a chain a delivery goes to.
    module Head
      module_function

      # +id+ for a pinned kind, or for an id not archived (the cheap check
      # first: only an archived id is walked, with one Session.list).
      # Else the walk forward over archived links that have a successor (a
      # schedule's pruned anchor: its head, Links#anchor_forward):
      # to the first link not archived, or the last (a loop a hand-edited
      # file could make ends where it started); a :reader kind goes one hop
      # at most. Then, for a kind that would un-archive the link it reaches
      # (a send: WakePolicy#starts_archived), a continue of that link in
      # flight (ContinueIntent.in_flight) gives the successor's id: via
      # :continuing while it is not saved yet, :head once it is
      # (#continuing). A note needs no such check: written to the link
      # before NoteMove.move it moves, after it the new link's worker adopts
      # it (NoteMove.adoption).
      # @return [Resolved]
      def resolve(kind, id, state_dir:)
        policy = WakePolicy.for(kind)
        return Resolved.new(id: id, asked: id, via: :pinned) if policy.resolves == :pinned

        resolved = walk(policy.resolves, id, state_dir)
        (continuing(resolved, state_dir) if policy.starts_archived) || resolved
      end

      # The chain walk is SessionChain::Links': #first_live for :head (the
      # send/note rule: the first live link, not the chain's end that a
      # schedule fires at, Links#latest), its successor alone for :reader.
      def walk(how, id, state_dir)
        links = SessionChain::Links.new(state_dir: state_dir)
        reached = how == :reader ? reader(links, id) : links.first_live(id)
        reached == id ? Resolved.new(id: id, asked: id, via: :same) : Resolved.new(id: reached, asked: id, via: :head)
      end

      # The link that reads an archived +id+'s file: its successor, one hop.
      def reader(links, id)
        return id unless links.archived?(id)

        links.next_of(id) || id
      end

      # +resolved+'s link being continued: its successor, via :continuing
      # while it is not saved yet, via :head once it is (saved after the
      # walk's listing: the walk still named the old link, which a send
      # would un-archive beside it); else nil (none in flight). A continue
      # that ends after this look is deliver_turn's to catch (a followed
      # send to an archived link with a successor is refused, and chi send
      # resolves again).
      def continuing(resolved, state_dir)
        successor = SessionChain::Successor.in_flight(resolved.id, state_dir: state_dir)&.id
        return nil if successor.nil?

        via = Session.exist?(successor, state_dir: state_dir) ? :head : :continuing
        Resolved.new(id: successor, asked: resolved.asked, via: via)
      end
    end

    # What a delivery holds of its session's transition lock (its row's
    # WakePolicy#hold), taken once in each seat (Dispatch.deliver / .wake,
    # SessionManager.deliver_turn) around the check, the write and the
    # start, so no transition (a continue) starts in between; never taken
    # again inside it (a nested seat on this thread opens a second shared
    # hold, which a shared one never conflicts with).
    module Hold
      module_function

      # The block under +policy+'s hold of +id+, or, when a transition
      # holds the lock now (not waited for), +refused+ called with who
      # continues +id+ (SessionChain::Sharing's Moved: the holding
      # continue's new link, in flight, else a saved successor, its
      # SessionChain::Successor), nil (busy: Busy's words), and the Busy
      # the holder's read already made (Sharing.answer), so a refusal
      # never re-reads the holder. A :none row, or an id that is no
      # session id (the caller's own refusal follows), is the block alone.
      # @param refused [#call] (successor, busy) the refusal's value
      # @return the block's value, or +refused+'s
      def under(policy, id, state_dir, refused:)
        return yield unless policy.shared? && Session.valid_id?(id)

        SessionChain::Sharing.under(id, state_dir: state_dir) do |sharing|
          next yield if sharing.nil?

          # A delete, a stop or an archive holding it names nobody (Busy's
          # "being deleted": a link being deleted or pruned is not
          # continued anywhere new), on purpose, even with a saved
          # successor; a holder that names no kind (an older chi's
          # continue) still names it.
          moved = sharing.is_a?(SessionChain::Sharing::Moved) && !SessionTransition.other_than_continue?(sharing.kind)
          refused.call(moved ? sharing.successor : nil, sharing.busy)
        end
      end
    end

    # InboxDelivery.deliver and InboxDelivery.wake.
    module Dispatch
      # What a start each kind makes is logged as (SessionManager.start_for_inbox).
      START_EVENTS = { ring: :delegate_woke_parent, push: :context_woke_session, peer: :peer_woke_session,
                       schedule: :schedule_woke_session }.freeze

      module_function

      # Deliver one +kind+ of thing to session +target+, in this order:
      # resolve the link (Head.resolve), then under the row's transition
      # hold (Hold.under: refused :continued or :busy while a transition
      # holds it) refuse (WakePolicy#refusal: before any write), write (the
      # block: the kind's own writer, given the id it writes under), read
      # the presence once, then decide and apply (#wake).
      # @param wake [Boolean] the delivery may ask for a worker; the block's
      #   value says whether it does (truthy: asks)
      # @param pin [Boolean] write under +target+ itself, whatever the kind's
      #   row resolves (a writer whose text is +target+'s own: an
      #   /objectives list built from its conversation)
      # @param resolved [Resolved, nil] the link, as the caller resolved it
      #   already (Head.resolve for this kind): not walked again
      # @param owner [#call, nil] (id) the owner lock's holder (a stand-in
      #   manager's session_owner); nil: OwnerLock.for_session
      # @param start [#call, nil] (id) starts a worker, returns :woken (or
      #   why not); nil: SessionManager.start_for_inbox
      # @yieldparam id [String] the session it is written under
      # @yieldreturn [Boolean] whether it asks for a worker
      # @return [Delivered]
      def deliver(kind, target, state_dir: nil, wake: true, pin: false, resolved: nil, owner: nil, start: nil)
        sd = state_dir || Session.default_state_dir
        policy = WakePolicy.for(kind)
        resolved = Resolved.new(id: target, asked: target, via: :pinned) if pin
        resolved ||= Head.resolve(kind, target, state_dir: sd)
        at = policy.resolves == :reader ? resolved.asked : resolved.id
        Hold.under(policy, at, sd, refused: ->(successor, _busy) { held(policy, resolved, successor) }) do
          if (why = refusal(policy, at, sd, owner))
            next Delivered.new(kind: kind, id: resolved.id, asked: resolved.asked, via: resolved.via, status: :refused,
                               wake: why)
          end

          asks = yield(at)
          apply(policy, resolved, sd, wake: wake && asks ? true : false, owner: owner, start: start)
        end
      end

      # The wake half of #deliver alone, for a delivery already on disk (a
      # failed continue's previous link with rings that came meanwhile),
      # under the row's hold as #deliver's, or +hold+ instead (:shared: the
      # ring's wake, SessionManager.wake_for_report, whose row holds none
      # for its write).
      # @return [Delivered]
      def wake(kind, target, state_dir: nil, owner: nil, start: nil, hold: nil)
        sd = state_dir || Session.default_state_dir
        policy = WakePolicy.for(kind)
        policy = policy.with(hold: hold, hold_reason: nil) if hold
        resolved = Head.resolve(kind, target, state_dir: sd)
        Hold.under(policy, resolved.id, sd, refused: ->(successor, _busy) { held(policy, resolved, successor) }) do
          apply(policy, resolved, sd, wake: true, owner: owner, start: start)
        end
      end

      # A delivery a transition's hold refused, nothing written: :continued
      # (+successor+ names the continue's new link) or :busy.
      def held(policy, resolved, successor)
        Delivered.new(kind: policy.kind, id: resolved.id, asked: resolved.asked, via: resolved.via, status: :refused,
                      wake: successor ? :continued : :busy, successor: successor)
      end

      # Every kind reads the presence: a session being deleted refuses
      # them all (WakePolicy#refusal).
      def refusal(policy, id, state_dir, owner)
        return :gone unless Session.exist?(id, state_dir: state_dir)

        policy.refusal(presence(id, state_dir, owner), load: -> { Session.load(id, state_dir: state_dir) })
      end

      # The decision reads the presence once a storage migration's hold is
      # gone (WorkerPresence.settled: a ring, a note, a verdict land, and a
      # ring's wake starts its worker after it).
      def apply(policy, resolved, state_dir, wake:, owner:, start:)
        id = resolved.id
        found = presence(id, state_dir, owner, settled: true)
        outcome = policy.decide(found, wake: wake, load: -> { Session.load(id, state_dir: state_dir) })
        if outcome == :start
          outcome = if start
                      start.call(id)
                    else
                      SessionManager.start_for_inbox(
                        id, state_dir: state_dir, event: START_EVENTS.fetch(policy.kind)
                      )
                    end
        end
        status = %i[live woken starting].include?(outcome) ? :queued : :waits
        Delivered.new(kind: policy.kind, id: id, asked: resolved.asked, via: resolved.via, status: status,
                      wake: outcome, queued: notes_waiting(policy, status, id, state_dir))
      end

      # A note's count of the notes waiting for a start (0 when a worker
      # sees them); nil for the other kinds.
      def notes_waiting(policy, status, id, state_dir)
        return nil unless policy.kind == :note
        return 0 unless status == :waits

        SessionInbox.find_new_note_files(Session.session_dir(id, state_dir: state_dir)).size
      end

      def presence(id, state_dir, owner, settled: false)
        reader = owner ? -> { owner.call(id) } : -> { OwnerLock.for_session(id, state_dir: state_dir) }
        return WorkerPresence.settled(id, state_dir: state_dir, owner: reader) if settled

        WorkerPresence.read(id, state_dir: state_dir, owner: reader)
      end
    end
  end
end
