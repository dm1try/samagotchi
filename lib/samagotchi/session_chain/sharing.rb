# frozen_string_literal: true

require_relative "../session"
require_relative "../session_transition"
require_relative "successor"

module Samagotchi
  module SessionChain
    # The one answer an arrival gets when it takes a session's transition
    # lock shared (SessionTransition.shared) and another holds it
    # exclusively: moved (Moved: who continues the session, and the kind of
    # the hold) or held (Held: nobody to name). Each caller decides what it
    # does with it: the inbox names nobody under a delete, a stop or an
    # archive, a context change says Busy's words there, a peer say, pair or
    # push names the saved successor whatever the kind.
    #
    # The rule (docs/internals/session-lifecycle.md, The transition lock),
    # on SessionTransition::Busy.held's read of the holder:
    # 1. a continue in flight that names its new link (Busy#successor_id:
    #    never under a delete, a stop or an archive, whatever a crashed
    #    continue left) → Moved(kind: :continue, in flight);
    # 2. a saved successor (Successor.of without the anchor), under every
    #    kind → Moved(kind: the holder's, saved);
    # 3. else Held(kind: the holder's).
    # The saved lookup lists the sessions (Links): one Session.list per
    # refused arrival with no continue in flight, only while a transition
    # holds the lock.
    module Sharing
      # +busy+ is the holder's Busy (Busy.held), +successor+ a Successor.
      Moved = Data.define(:kind, :successor, :busy) do
        def id = successor.id
        def in_flight? = successor.in_flight?

        # The refusal naming the new link ("is being continued as Y", "was
        # continued as S"): callers add what to do next as a tail.
        # @return [Continued]
        def refusal = Continued.for(busy.session_id, successor)
      end

      # +busy+ is the holder's Busy (Busy.held): its words name the holder.
      Held = Data.define(:kind, :busy) do
        # @return [SessionTransition::Busy]
        def refusal = busy
      end

      module_function

      # The block under a shared hold of +id+'s transition lock, its
      # argument nil when the hold was taken (or this thread holds it
      # exclusively), else a Moved or a Held by the rule above. An id that
      # is no session id fails closed, as SessionTransition.shared's false:
      # Held, nobody named, Busy's plain words (callers check the id first).
      # Nothing is held while a Moved or a Held is yielded.
      # @yieldparam sharing [Moved, Held, nil]
      # @return the block's value
      def under(id, state_dir:)
        return yield(Held.new(kind: nil, busy: SessionTransition::Busy.new(id))) unless Session.valid_id?(id)

        SessionTransition.shared(id, state_dir: state_dir) do |free|
          next yield(nil) if free

          yield answer(id, state_dir: state_dir)
        end
      end

      # What a held lock of +id+ answers (the rule).
      # @return [Moved, Held]
      def answer(id, state_dir:)
        busy = SessionTransition::Busy.held(id, state_dir: state_dir)
        if busy.successor_id
          return Moved.new(kind: :continue, successor: Successor.new(id: busy.successor_id, via: :in_flight), busy: busy)
        end

        successor = Successor.of(id, state_dir: state_dir, anchor: false)
        successor ? Moved.new(kind: busy.kind, successor: successor, busy: busy) : Held.new(kind: busy.kind, busy: busy)
      end
    end
  end
end
