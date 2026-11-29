# frozen_string_literal: true

require_relative "memory_paths"
require_relative "peer_announce"
require_relative "peer_mailbox"
require_relative "peer_presence"
require_relative "session_chain"

module Samagotchi
  # `chi peer pair NAME --here`: the pair script with no id ("pair with
  # chi"). Which session: the one fresh mark of this folder's project
  # (claimed first); else, of the sessions of that project a worker runs
  # now (by MemoryPaths.project_key, so a worktree's session counts: not
  # `sessions list --cwd`, a path-prefix filter), the one already paired
  # with this peer (by its peer session, or by this address: a Codex its
  # start hook paired, whose older script passes no --peer-session), the
  # pairing kept as it is (+same+), else the only one; else none, with the
  # candidates. Also the path of a Claude started before its start hook.
  class PeerPairHere
    # What it found: +id+ to pair (and the +claim+ taken on its mark), or a
    # +refusal+ (its lines: the first one the reason, then the candidates);
    # +gone+: the pairing on +id+'s chain whose peer is gone, which this
    # pairing replaces; +same+: the pairing (a PeerLink) of +id+, a live
    # session, with this peer already, which wins.
    Found = Data.define(:id, :claim, :refusal, :gone, :same) do
      def initialize(id:, claim:, refusal:, gone: nil, same: nil) = super
    end
    # A pairing whose peer is gone (PeerLink#socket_gone?): +link+, on the
    # chain's live link +head+.
    Gone = Data.define(:head, :link)

    # @param access [SessionAccess::Local]
    def initialize(peer, access:, state_dir:, cwd: Dir.pwd, now: -> { Time.now })
      @peer = peer
      @access = access
      @state_dir = state_dir
      @cwd = cwd
      @now = now
    end

    # +peer_session+ and +address+ are this peer's: a session paired with
    # another live peer is refused (owner: never replaced silently; a pair
    # with its id still replaces), the same one pairs again, and one whose
    # peer is gone (its socket missing, as /claude pair ends it) is
    # replaced, named in +gone+.
    # @return [Found]
    def resolve(peer_session: nil, address: nil)
      found = pick(peer_session: peer_session, address: address)
      return found if found.refusal || found.same

      head, link = other_pairing(found.id, peer_session, address)
      return found unless link
      return found.with(gone: Gone.new(head: head, link: link)) if link.socket_gone?

      PeerPresence.release(found.claim)
      refused("chi #{found.id[0, 8]} is paired with another #{PeerMailbox.label(@peer)} already; /#{@peer} unpair there first", [])
    end

    # The peer session pairing from +address+: the one given, else the
    # PeerHere listed at that address.
    def peer_session(given, address)
      return given if given
      return nil if address.nil?

      PeerPresence.here(@peer, state_dir: @state_dir).find { |entry| entry.address == address }&.session
    end

    private

    # The one fresh mark (claimed), else the live session of the project
    # already paired with this peer, else the one live session; a mark
    # another pairing holds now (hidden from #marks while claimed) is
    # refused, never passed over for the live one. A stopped session's
    # pairing never wins (a resumed Codex keeps its thread for days).
    def pick(peer_session:, address:)
      project = MemoryPaths.project_key(@cwd)
      marks = PeerPresence.marks(@peer, project: project, state_dir: @state_dir, now: @now.call)
      if marks.size == 1
        claim = PeerPresence.claim(@peer, marks.first.session, state_dir: @state_dir, now: @now.call)
        return claim ? Found.new(id: marks.first.session, claim: claim, refusal: nil) : pairing_now(marks.first.session)
      elsif marks.size > 1
        return refused("#{marks.size} chi sessions wait for #{PeerMailbox.label(@peer)} in this project: pair with one's id",
                       marks.map { |mark| "  #{mark.session[0, 8]}  waiting  #{PeerAnnounce.title_of(mark.session, state_dir: @state_dir)}".rstrip })
      end
      paired = paired_here(project, peer_session, address) and return paired

      found = live(project)
      found.id && PeerPresence.claimed?(@peer, found.id, state_dir: @state_dir, now: @now.call) ? pairing_now(found.id) : found
    rescue MemoryPaths::ProjectIdConflict, ArgumentError => e
      refused("can't tell this folder's project (#{e.message}): pair with an id", [])
    end

    def pairing_now(id)
      refused("a #{PeerMailbox.label(@peer)} is pairing with chi #{id[0, 8]} now: try again, or pair with its id", [])
    end

    # [head, link]: the chain's live link of +id+ and its pairing with
    # another peer, or [head, nil]: none, or this peer's own (this address:
    # the same socket is the same Claude, a /clear's new session id too;
    # else, when both are named, this peer session: a resume's new socket).
    def other_pairing(id, peer_session, address)
      head = SessionChain::Links.new(state_dir: @state_dir).first_live(id) || id
      link = PeerMailbox.link(head, @peer, state_dir: @state_dir) or return [head, nil]
      return [head, nil] if !address.to_s.empty? && link.address.to_s == address.to_s
      return [head, nil] if link.peer_session && peer_session && link.peer_session == peer_session

      [head, link]
    end

    # Found with +same+: the live session of +project+ whose pairing with
    # this peer is this +peer_session+'s or at this +address+; nil: none.
    def paired_here(project, peer_session, address)
      project_rows(project).each do |row|
        link = PeerMailbox.link(row.id, @peer, state_dir: @state_dir) or next
        next unless (peer_session && link.peer_session == peer_session) || (!address.to_s.empty? && link.address.to_s == address.to_s)

        return Found.new(id: row.id, claim: nil, refusal: nil, same: link)
      end
      nil
    end

    # The live sessions of +project+ (read once).
    def project_rows(project)
      @project_rows ||= begin
        cache = {}
        @access.summaries(live: true, include_tests: true).select do |row|
          cache.fetch(row.cwd) { cache[row.cwd] = key_of(row.cwd) } == project
        end
      end
    end

    def live(project)
      rows = project_rows(project)
      return Found.new(id: rows.first.id, claim: nil, refusal: nil) if rows.size == 1
      return refused("no live chi session in this project: start one, or pair with an id", []) if rows.empty?

      refused("#{rows.size} live chi sessions in this project: pair with one's id",
              rows.map { |row| "  #{row.id[0, 8]}  #{row.status}  #{PeerAnnounce.title_line(row.title.to_s.empty? ? row.desc : row.title)}" })
    end

    def key_of(cwd)
      cwd.to_s.empty? ? nil : MemoryPaths.project_key(cwd)
    rescue StandardError # degrade-ok: a row whose folder has no project is no candidate
      nil
    end

    def refused(reason, candidates) = Found.new(id: nil, claim: nil, refusal: [reason, *candidates])
  end
end
