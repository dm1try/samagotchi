# frozen_string_literal: true

require_relative "../memory_paths"
require_relative "../peer_mailbox"
require_relative "../peer_outbox"
require_relative "../peer_presence"
require_relative "../peer_receipts"
require_relative "../session"

module Samagotchi
  module Plugin
    # ctx.peers (docs/plugins.md, Peers): what a peer bundle reads of its
    # peer's side of the session (PeerMailbox): the pairing (where its
    # sends go) and the peer's messages; and pairing from chi's side: the
    # peer sessions here (PeerPresence, chi peer announce), this session's
    # wait for one, and #pair / #unpair over SessionAccess::Local (the one
    # writer, with its worker-age and continue rules). A peer says through
    # `chi peer` (its skill); the worker takes the messages
    # (WorkerInbound#absorb_mail). Plugin::Peer is its caller.
    class Peers
      # @param host [Host] session_id and state_dir
      # @param continues [#call] the id of the session this one continues, or nil
      def initialize(host, continues:)
        @host = host
        @continues = continues
      end

      # This session's pairing with +name+ ("claude").
      # @return [PeerMailbox::PeerLink, nil] nil when not paired (or no session yet)
      def link(name) = read_link(@host.session_id.call, name)

      # The previous link's pairing, in a continue's new link: the one the
      # continue copied here (PeerContinue), as the previous link keeps it.
      # @return [PeerMailbox::PeerLink, nil] nil when this session continues none, or it wasn't paired
      def left_behind(name) = read_link(@continues.call, name)

      # +name+'s message +serial+ (its text, summary, wake, re, at). +box+
      # names the mailbox: this session's box for +name+ (the note's), or the
      # first 8 of the session this one continues (a continue's note points
      # there for a message it cut: PeerContinue::CUT), so only the link one
      # hop back in this session's own chain; anything else reads nothing.
      # @return [PeerMailbox::PeerMessage, nil] nil when it isn't there (trimmed) or isn't good
      def message(name, serial, box: nil)
        id = @host.session_id.call or return nil
        previous = @continues.call
        if box && previous && box == previous.to_s[0, 8]
          id = previous
        elsif box && PeerReceipts.read(id, state_dir: state_dir).peer(name.to_s).box != box
          return nil
        end

        PeerMailbox.message(id, name.to_s, serial, state_dir: state_dir)
      rescue PeerMailbox::Invalid, SessionPaths::InvalidId
        nil
      end

      # +name+'s newest message that is still in the mailbox.
      # @return [PeerMailbox::PeerMessage, nil]
      def last_message(name)
        id = @host.session_id.call or return nil
        PeerMailbox.serials(id, name.to_s, state_dir: state_dir).reverse_each do |serial|
          found = PeerMailbox.message(id, name.to_s, serial, state_dir: state_dir)
          return found if found
        end
        nil
      rescue PeerMailbox::Invalid, SessionPaths::InvalidId
        nil
      end

      # Pairs +name+ with this session (SessionAccess::Local#peer_pair: its
      # refusals; a pairing that paired ends this session's wait).
      # @return [PeerPaired]
      def pair(name, address:, from:, peer_session: nil, folder: nil)
        access.peer_pair(session_id!, name.to_s, address: address, from: from, peer_session: peer_session, folder: folder)
      end

      # Ends the pairing and this session's wait (SessionAccess::Local#peer_unpair).
      # @return [PeerUnpaired]
      def unpair(name, why: "unpaired") = access.peer_unpair(session_id!, name.to_s, why: why)

      # Durable outgoing messages for peers whose own hooks collect them.
      def outbox_add(name, address:, ref:, kind:, title:, text:)
        PeerOutbox.add(session_id!, name.to_s, address: address, ref: ref, kind: kind, title: title, text: text,
                                               state_dir: state_dir)
      end

      def outbox(name) = PeerOutbox.list(session_id!, name.to_s, state_dir: state_dir)

      def outbox_clear(name) = PeerOutbox.clear(session_id!, name.to_s, state_dir: state_dir)

      # The live +name+ sessions of this session's project (its cwd's
      # MemoryPaths.project_key), oldest first; none without a project.
      # @return [Array<PeerPresence::PeerHere>]
      def here(name)
        key = project or return []
        PeerPresence.here(name.to_s, project: key, state_dir: state_dir)
      end

      # The live +name+ sessions of other projects than this session's
      # (PeerPresence.another_project?), oldest first; none when this
      # session's project can't be told.
      # @return [Array<PeerPresence::PeerHere>]
      def elsewhere(name)
        key = project or return []
        PeerPresence.here(name.to_s, state_dir: state_dir)
                    .select { |entry| PeerPresence.another_project?(entry, project: key, cwd: cwd) }
      end

      # This session starts waiting for +name+ (10 minutes; again: anew);
      # +app+: the peer's product name ("Claude Code"), chi web's waiting chip's.
      # @return [PeerPresence::PeerWaiting]
      def wait(name, app: nil)
        PeerPresence.wait!(name.to_s, session: session_id!, project: project, app: app, state_dir: state_dir)
      end

      # Ends this session's wait for +name+ when it is still +mark+ (the
      # one #wait returned: a start whose window didn't open), leaving any other
      # wait, a claim and any pairing alone (PeerPresence.drop_wait).
      # @return [Boolean] whether it was removed
      def stop_waiting(name, mark)
        id = @host.session_id.call or return false
        PeerPresence.drop_wait(name.to_s, id, mark, state_dir: state_dir)
      end

      # This session's wait for +name+, stale too (PeerWaiting#stale?), or nil.
      def waiting(name)
        id = @host.session_id.call or return nil
        PeerPresence.waiting(name.to_s, id, state_dir: state_dir)
      end

      # Takes this session's fresh wait for +name+ before a pairing against
      # it (PeerPresence.claim); nil when none is there to take.
      def claim(name)
        id = @host.session_id.call or return nil
        PeerPresence.claim(name.to_s, id, state_dir: state_dir)
      end

      # Whether another pairing holds this session's wait for +name+ now
      # (PeerPresence.claimed?): a pair then writes nothing.
      def claimed?(name)
        id = @host.session_id.call or return false
        PeerPresence.claimed?(name.to_s, id, state_dir: state_dir)
      end

      # A claim whose pairing didn't pair, given back.
      def release(claim) = PeerPresence.release(claim)

      private

      def state_dir = @host.state_dir&.call || Session.default_state_dir

      def access
        require_relative "../session_access/local"
        SessionAccess::Local.new(state_dir: state_dir)
      end

      def session_id! = @host.session_id.call || raise(ArgumentError, "this session has no id yet")

      def cwd = @host.cwd&.call || Dir.pwd

      def project
        MemoryPaths.project_key(cwd)
      rescue StandardError # degrade-ok: a folder whose project can't be told (a ProjectIdConflict) lists no peer
        nil
      end

      def read_link(id, name)
        return nil unless id

        PeerMailbox.link(id, name.to_s, state_dir: state_dir)
      rescue PeerMailbox::Invalid, SessionPaths::InvalidId
        nil
      end
    end
  end
end
