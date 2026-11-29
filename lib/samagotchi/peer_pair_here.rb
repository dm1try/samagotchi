# frozen_string_literal: true

require_relative "memory_paths"
require_relative "peer_announce"
require_relative "peer_mailbox"
require_relative "peer_presence"

module Samagotchi
  # `chi peer pair NAME --here`: the pair script with no id ("pair with
  # chi"). Which session: the one fresh mark of this folder's project
  # (claimed first), else the one session of that project a worker runs
  # now (by MemoryPaths.project_key, so a worktree's session counts: not
  # `sessions list --cwd`, a path-prefix filter), else none, with the
  # candidates. Also the path of a Claude started before its start hook.
  class PeerPairHere
    # What it found: +id+ to pair (and the +claim+ taken on its mark), or a
    # +refusal+ (its lines: the first one the reason, then the candidates).
    Found = Data.define(:id, :claim, :refusal)

    # @param access [SessionAccess::Local]
    def initialize(peer, access:, state_dir:, cwd: Dir.pwd, now: -> { Time.now })
      @peer = peer
      @access = access
      @state_dir = state_dir
      @cwd = cwd
      @now = now
    end

    # @return [Found]
    def resolve
      project = MemoryPaths.project_key(@cwd)
      marks = PeerPresence.marks(@peer, project: project, state_dir: @state_dir, now: @now.call)
      if marks.size == 1
        claim = PeerPresence.claim(@peer, marks.first.session, state_dir: @state_dir, now: @now.call)
        return Found.new(id: marks.first.session, claim: claim, refusal: nil) if claim
      elsif marks.size > 1
        return refused("#{marks.size} chi sessions wait for #{PeerMailbox.label(@peer)} in this project: pair with one's id",
                       marks.map { |mark| "  #{mark.session[0, 8]}  waiting  #{PeerAnnounce.title_of(mark.session, state_dir: @state_dir)}".rstrip })
      end
      live(project)
    rescue MemoryPaths::ProjectIdConflict, ArgumentError => e
      refused("can't tell this folder's project (#{e.message}): pair with an id", [])
    end

    # The peer session pairing from +address+: the one given, else the
    # PeerHere listed at that address.
    def peer_session(given, address)
      return given if given
      return nil if address.nil?

      PeerPresence.here(@peer, state_dir: @state_dir).find { |entry| entry.address == address }&.session
    end

    private

    def live(project)
      cache = {}
      rows = @access.summaries(live: true, include_tests: true).select do |row|
        cache.fetch(row.cwd) { cache[row.cwd] = key_of(row.cwd) } == project
      end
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
