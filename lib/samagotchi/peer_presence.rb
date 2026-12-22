# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "time"
require_relative "archive_store"
require_relative "atomic_file"
require_relative "memory_paths"
require_relative "peer_mailbox"
require_relative "session_paths"

module Samagotchi
  # Which peer sessions run here and which chi sessions wait for one, so a
  # pairing needs no id copied by hand (docs/peers.md, Pairing). One folder
  # per peer, inside the mailbox root on purpose (the one folder a sandboxed
  # peer may write; chi's own tools can't, the chi-mailbox guardrail):
  #   .here/<peer>/<peer session>.json         PeerHere: a peer session that announced itself (chi peer announce)
  #   .here/<peer>/waiting/<chi session>.json  PeerWaiting: a session that waits for one (/claude pair), 10 minutes
  #   .here/<peer>/paired/<peer session>/<chi session>   one empty file per pairing made with a peer session
  # Nothing here is trusted: any local process can write it. Every name is
  # checked before it becomes a path, every file read with lstat, a size cap
  # and no link followed; a dead PeerHere is removed by whoever reads it; a
  # stale mark is never removed by a reader (only its session's worker, its
  # unpair and its delete), so its worker still says it timed out. The
  # owner's Pair is what trusts a row. See docs/internals/peers.md.
  module PeerPresence
    DIR = ".here"
    WAITING = "waiting"
    PAIRED = "paired"
    # How long a mark waits (owner decision 3: a constant).
    WAIT_SECONDS = 600
    # The longest product name a wait mark keeps (PeerWaiting's +app+).
    APP_CHARS = 60
    # A peer session's id as a file name: Claude Code's uuid, a Codex thread.
    PEER_SESSION_RE = /\A[A-Za-z0-9][A-Za-z0-9-]{0,63}\z/
    FILE_MAX_BYTES = 8192
    # A claimed mark's name: <session>.json.claimed-<hex> (never a mark's).
    CLAIMED = ".claimed-"

    # A peer session that announced itself: its +peer+ name, its +session+
    # id, the +address+ chi sends to (its inbox socket), its +cwd+ and
    # +project+ (MemoryPaths.project_key of the cwd, computed once by the
    # announce), its +pid+ and when (+at+). Never a messaging token.
    PeerHere = Data.define(:peer, :session, :address, :cwd, :project, :pid, :at) do
      def to_h = { "peer" => peer, "session" => session, "address" => address, "cwd" => cwd, "project" => project,
                   "pid" => pid, "at" => at }

      # @return [PeerHere, nil] nil for a value of the wrong shape
      def self.from_h(data)
        return nil unless data.is_a?(Hash) && PeerMailbox.valid_name?(data["peer"])
        return nil unless data["session"].is_a?(String) && data["session"].match?(PEER_SESSION_RE)
        return nil unless %w[address cwd at].all? { |key| data[key].is_a?(String) && !data[key].empty? }
        return nil unless (data["project"].nil? || data["project"].is_a?(String)) && data["pid"].is_a?(Integer)

        new(peer: data["peer"], session: data["session"], address: data["address"], cwd: data["cwd"],
            project: data["project"], pid: data["pid"], at: data["at"])
      end
    end

    # A chi +session+ that waits for a peer of its +project+ since +at+;
    # +app+: the peer's product name as its bundle words it ("Claude Code":
    # chi web's waiting chip, which loads no plugins), nil from an older
    # worker's mark.
    PeerWaiting = Data.define(:session, :project, :at, :app) do
      def initialize(session:, project:, at:, app: nil) = super

      def to_h = { "session" => session, "project" => project, "at" => at, "app" => app }.compact

      def self.from_h(data)
        return nil unless data.is_a?(Hash) && SessionPaths.valid_id?(data["session"].to_s)
        return nil unless [data["project"], data["at"]].all? { |value| value.nil? || value.is_a?(String) }

        new(session: data["session"], project: data["project"], at: data["at"], app: app_of(data["app"]))
      end

      # +value+ as an +app+: a String of 1 to APP_CHARS characters, else
      # none (any peer can write the folder).
      def self.app_of(value) = (value if value.is_a?(String) && !value.empty? && value.length <= APP_CHARS)

      # When the wait ends; nil for an unparsable +at+.
      def until_at
        Time.iso8601(at.to_s) + WAIT_SECONDS
      rescue ArgumentError
        nil
      end

      # Past its 10 minutes, or an +at+ in the future or unparsable (any
      # peer can write the folder).
      def stale?(now = Time.now)
        ends = until_at or return true
        ends - WAIT_SECONDS > now || now >= ends
      end
    end

    # A claimed mark: its file, renamed to +claimed+ from +path+.
    Claim = Data.define(:path, :claimed)

    module_function

    # <state dir>/mailbox/.here
    def root(state_dir: nil) = File.join(PeerMailbox.root(state_dir: state_dir), DIR)

    # @raise [PeerMailbox::Invalid] a bad peer name
    def peer_dir(peer, state_dir: nil) = File.join(root(state_dir: state_dir), PeerMailbox.check_name!(peer))

    def peer_session?(id) = id.is_a?(String) && id.match?(PEER_SESSION_RE)

    # Writes +entry+ (written whole), and supersedes a live entry with the
    # same address under another session (a /clear gives Claude a new
    # session id on the same socket): removed, its pairing files moved to
    # +entry+'s session.
    # @return [Array<String>] the superseded sessions
    # @raise [PeerMailbox::Invalid] a link where a folder should be, a bad id
    def announce!(entry, state_dir: nil)
      raise PeerMailbox::Invalid, "#{entry.session.to_s[0, 40].inspect} isn't a peer session id" unless peer_session?(entry.session)

      dir = writable_dir(entry.peer, state_dir: state_dir)
      superseded = here(entry.peer, state_dir: state_dir).select do |other|
        other.address == entry.address && other.session != entry.session
      end
      AtomicFile.write(File.join(dir, "#{entry.session}.json"), "#{JSON.generate(entry.to_h)}\n")
      superseded.each do |other|
        FileUtils.rm_f(File.join(dir, "#{other.session}.json"))
        move_paired(entry.peer, from: other.session, to: entry.session, state_dir: state_dir)
      end
      superseded.map(&:session)
    end

    # The live peer sessions of +peer+ (+project+'s only when given), oldest
    # first; a dead one (its pid gone, or its socket) is removed.
    # @return [Array<PeerHere>]
    def here(peer, project: nil, state_dir: nil)
      dir = peer_dir(peer, state_dir: state_dir)
      return [] unless real_dir?(dir)

      entries = Dir.children(dir).filter_map do |name|
        session = name.delete_suffix(".json")
        next unless name.end_with?(".json") && peer_session?(session)

        entry = read_entry(File.join(dir, name), peer, session)
        next unless entry

        next entry if live?(entry)

        FileUtils.rm_f(File.join(dir, name))
        nil
      end
      entries = entries.select { |entry| entry.project == project } if project
      entries.sort_by { |entry| [entry.at, entry.session] }
    rescue PeerMailbox::Invalid, SystemCallError
      []
    end

    # +peer+'s live entry for +session+, or nil.
    def find(peer, session, state_dir: nil)
      here(peer, state_dir: state_dir).find { |entry| entry.session == session }
    end

    # Whether +entry+ runs in another project than a chi session in +cwd+,
    # whose project is +project+. Not when either project can't be told, nor
    # in the same folder (its key can change under a Claude that announced
    # itself before: a later `chi project init`).
    def another_project?(entry, project:, cwd:)
      return false if [entry.project, project].any? { |key| key.to_s.empty? } || entry.project == project

      real_path(entry.cwd) != real_path(cwd)
    end

    # The live entry of the peer +link+ (a PeerMailbox::PeerLink) pairs, by
    # its address, else by its peer session, when it runs in another project
    # than a chi session in +cwd+; nil when it doesn't or can't be told (not
    # listed: a Claude with no start hook, any Codex). What the pairing's
    # note and a send's `folder:` line go by.
    # @return [PeerHere, nil]
    def paired_elsewhere(peer, link, cwd:, state_dir: nil)
      return nil if link.nil? || cwd.to_s.empty?

      listed = here(peer, state_dir: state_dir)
      entry = listed.find { |one| one.address == link.address } || listed.find { |one| one.session == link.peer_session }
      entry if entry && another_project?(entry, project: MemoryPaths.project_key(cwd), cwd: cwd)
    rescue StandardError # degrade-ok: a folder whose project can't be told (a ProjectIdConflict): not another project
      nil
    end

    def real_path(path)
      File.realpath(path)
    rescue SystemCallError
      File.expand_path(path)
    end

    # Its pid alive and its address a socket that exists (a crashed Claude
    # leaves its socket file). A socket named <n>.sock (Claude Code's, by
    # its pid) must be +pid+'s: a forged entry with a real Claude's pid and
    # its own socket would borrow that Claude's window title and Show.
    def live?(entry)
      return false unless entry.pid.positive? && File.socket?(entry.address)
      return false if (named = File.basename(entry.address)[/\A(\d+)\.sock\z/, 1]) && Integer(named, 10) != entry.pid

      Process.kill(0, entry.pid)
      true
    rescue Errno::EPERM
      true
    rescue Errno::ESRCH, RangeError
      false
    end

    # Session +session+ waits for +peer+ (written whole; again: a new wait),
    # +app+ the peer's product name (PeerWaiting).
    # @return [PeerWaiting]
    def wait!(peer, session:, project:, app: nil, state_dir: nil, now: Time.now)
      SessionPaths.check_id!(session)
      dir = writable_dir(peer, WAITING, state_dir: state_dir)
      mark = PeerWaiting.new(session: session, project: project, at: now.utc.iso8601,
                             app: PeerWaiting.app_of(app))
      AtomicFile.write(File.join(dir, "#{session}.json"), "#{JSON.generate(mark.to_h)}\n")
      mark
    end

    # Session +session+'s mark for +peer+, stale or not; nil without one.
    # @return [PeerWaiting, nil]
    def waiting(peer, session, state_dir: nil)
      return nil unless SessionPaths.valid_id?(session.to_s)

      read_mark(File.join(peer_dir(peer, state_dir: state_dir), WAITING, "#{session}.json"), session)
    rescue PeerMailbox::Invalid
      nil
    end

    # The fresh marks of +project+ for +peer+ (a stale or claimed one isn't
    # one, nor an archived session's: stale on read; none is removed),
    # oldest first.
    # @return [Array<PeerWaiting>]
    def marks(peer, project:, state_dir: nil, now: Time.now)
      sessions = state_dir || SessionPaths.default_state_dir
      all_marks(peer, state_dir: state_dir).select { |mark| mark.project == project && !mark.stale?(now) }
                                           .reject { |mark| ArchiveStore.archived?(SessionPaths.session_dir(mark.session, state_dir: sessions)) }
                                           .sort_by { |mark| [mark.at, mark.session] }
    end

    # Session +session+'s marks, stale ones too: [[peer, PeerWaiting]], by peer.
    def session_marks(session, state_dir: nil)
      peers(state_dir: state_dir).filter_map do |peer|
        mark = waiting(peer, session, state_dir: state_dir)
        [peer, mark] if mark
      end
    end

    # Takes session +session+'s fresh mark for +peer+ (an atomic rename), so
    # one pairing pairs against it. A claim that lost (no mark, a stale one,
    # another took it) is nil. #release puts it back; a pairing that paired
    # ends it (#stop_waiting).
    # @return [Claim, nil]
    def claim(peer, session, state_dir: nil, now: Time.now)
      mark = waiting(peer, session, state_dir: state_dir)
      return nil if mark.nil? || mark.stale?(now)

      path = File.join(peer_dir(peer, state_dir: state_dir), WAITING, "#{session}.json")
      claimed = "#{path}#{CLAIMED}#{SecureRandom.hex(4)}"
      File.rename(path, claimed)
      Claim.new(path: path, claimed: claimed)
    rescue Errno::ENOENT, PeerMailbox::Invalid
      nil
    end

    # Whether a pairing holds session +session+'s mark for +peer+ now (a
    # claim taken, its pair not done): while it does, the mark is only its
    # claimed file, so #waiting and #marks don't see it. A claimed leftover
    # past its 10 minutes (a crash) isn't held.
    def claimed?(peer, session, state_dir: nil, now: Time.now)
      return false unless SessionPaths.valid_id?(session.to_s)

      dir = File.join(peer_dir(peer, state_dir: state_dir), WAITING)
      return false unless real_dir?(dir)

      prefix = "#{session}.json#{CLAIMED}"
      Dir.children(dir).any? do |name|
        next false unless name.start_with?(prefix)

        mark = read_mark(File.join(dir, name), session)
        mark && !mark.stale?(now)
      end
    rescue PeerMailbox::Invalid, SystemCallError
      false
    end

    # A claim whose pairing didn't pair: the mark back, unless a new one
    # took its place.
    def release(claim)
      return unless claim
      return File.delete(claim.claimed) if File.exist?(claim.path)

      File.rename(claim.claimed, claim.path)
    rescue Errno::ENOENT
      nil
    end

    # Ends session +session+'s wait for +peer+: its mark and any claimed
    # leftover (a crash between a claim and its pair).
    # @return [Boolean] whether a mark was there
    def stop_waiting(peer, session, state_dir: nil)
      return false unless SessionPaths.valid_id?(session.to_s)

      dir = File.join(peer_dir(peer, state_dir: state_dir), WAITING)
      return false unless real_dir?(dir)

      name = "#{session}.json"
      found = Dir.children(dir).select { |entry| entry == name || entry.start_with?("#{name}#{CLAIMED}") }
      found.each { |entry| FileUtils.rm_f(File.join(dir, entry)) }
      found.include?(name)
    rescue PeerMailbox::Invalid, SystemCallError
      false
    end

    # Removes session +session+'s wait for +peer+ only when it is +mark+
    # (the one a caller wrote: a /<peer> start whose tab didn't open), never
    # a newer wait nor a claimed file an announce holds.
    # @return [Boolean] whether it was removed
    def drop_wait(peer, session, mark, state_dir: nil)
      return false unless mark && waiting(peer, session, state_dir: state_dir) == mark

      File.delete(File.join(peer_dir(peer, state_dir: state_dir), WAITING, "#{session}.json"))
      true
    rescue Errno::ENOENT, PeerMailbox::Invalid
      false
    end

    # The pairing of chi session +chi+ with +peer+'s session +peer_session+:
    # one empty file, never rewritten (a resume's refresh lists them).
    def paired!(peer, peer_session, chi, state_dir: nil)
      return unless peer_session?(peer_session) && SessionPaths.valid_id?(chi.to_s)

      dir = writable_dir(peer, PAIRED, peer_session, state_dir: state_dir)
      FileUtils.touch(File.join(dir, chi))
    end

    # The chi sessions +peer+'s session +peer_session+ paired, by name.
    # @return [Array<String>]
    def paired_sessions(peer, peer_session, state_dir: nil)
      return [] unless peer_session?(peer_session)

      dir = File.join(peer_dir(peer, state_dir: state_dir), PAIRED, peer_session)
      return [] unless real_dir?(File.dirname(dir)) && real_dir?(dir)

      Dir.children(dir).select { |name| SessionPaths.valid_id?(name) }.sort
    rescue PeerMailbox::Invalid, SystemCallError
      []
    end

    # The one file of +peer_session+'s pairing of +chi+ (a refresh that found
    # it no longer paired).
    def drop_paired(peer, peer_session, chi, state_dir: nil)
      return unless peer_session?(peer_session) && SessionPaths.valid_id?(chi.to_s)

      dir = File.join(peer_dir(peer, state_dir: state_dir), PAIRED, peer_session)
      FileUtils.rm_f(File.join(dir, chi))
      rmdir_if_empty(dir)
    end

    # Chi session +chi+'s pairing files for +peer+, whichever peer session
    # made them (an unpair, a delete).
    # @return [Array<String>] the paths removed
    def unpaired!(peer, chi, state_dir: nil)
      return [] unless SessionPaths.valid_id?(chi.to_s)

      dir = File.join(peer_dir(peer, state_dir: state_dir), PAIRED)
      return [] unless real_dir?(dir)

      Dir.children(dir).filter_map do |peer_session|
        path = File.join(dir, peer_session, chi)
        next unless peer_session?(peer_session) && (File.exist?(path) || File.symlink?(path))

        FileUtils.rm_f(path)
        rmdir_if_empty(File.dirname(path))
        path
      end
    rescue PeerMailbox::Invalid, SystemCallError
      []
    end

    # A peer session's pairing folder once its last pairing ended (rmdir: a
    # pairing written there meanwhile keeps it, never rm_rf).
    def rmdir_if_empty(dir)
      Dir.rmdir(dir)
    rescue SystemCallError
      nil
    end

    # A superseded session's pairing files, moved to +to+.
    def move_paired(peer, from:, to:, state_dir: nil)
      paired_sessions(peer, from, state_dir: state_dir).each do |chi|
        paired!(peer, to, chi, state_dir: state_dir)
      end
      FileUtils.rm_rf(File.join(peer_dir(peer, state_dir: state_dir), PAIRED, from)) if peer_session?(from)
    end

    # A deleted chi session's marks and pairing files, every peer's.
    # @return [Array<String>] what was removed
    def remove_session(session, state_dir: nil)
      peers(state_dir: state_dir).flat_map do |peer|
        removed = stop_waiting(peer, session, state_dir: state_dir) ? [File.join(peer_dir(peer, state_dir: state_dir), WAITING, "#{session}.json")] : []
        removed + unpaired!(peer, session, state_dir: state_dir)
      end
    end

    # A continue's carry (SessionContinue :peers): each mark of +from+ moves
    # to +to+, keeping when it started, so the new link shows it, pairs on
    # it, cancels it and times it out.
    # @return [Array<String>] the peers whose mark moved
    def carry(from:, to:, state_dir: nil)
      session_marks(from, state_dir: state_dir).filter_map do |peer, mark|
        dir = writable_dir(peer, WAITING, state_dir: state_dir)
        moved = mark.with(session: to)
        AtomicFile.write(File.join(dir, "#{to}.json"), "#{JSON.generate(moved.to_h)}\n")
        FileUtils.rm_f(File.join(dir, "#{from}.json"))
        peer
      end
    end

    # The peers with a folder here, sorted.
    def peers(state_dir: nil)
      dir = root(state_dir: state_dir)
      return [] unless real_dir?(dir)

      Dir.children(dir).select { |name| PeerMailbox.valid_name?(name) && real_dir?(File.join(dir, name)) }.sort
    rescue SystemCallError
      []
    end

    # Every readable mark of +peer+ (stale ones too).
    def all_marks(peer, state_dir: nil)
      dir = File.join(peer_dir(peer, state_dir: state_dir), WAITING)
      return [] unless real_dir?(dir)

      Dir.children(dir).filter_map do |name|
        session = name.delete_suffix(".json")
        next unless name.end_with?(".json") && SessionPaths.valid_id?(session)

        read_mark(File.join(dir, name), session)
      end
    rescue PeerMailbox::Invalid, SystemCallError
      []
    end

    def read_entry(path, peer, session)
      entry = PeerHere.from_h(read_json(path))
      entry if entry && entry.peer == peer && entry.session == session
    end

    def read_mark(path, session)
      mark = PeerWaiting.from_h(read_json(path))
      mark if mark&.session == session
    end

    # A regular file's JSON (no link followed, at most FILE_MAX_BYTES), else nil.
    def read_json(path)
      stat = File.lstat(path)
      return nil unless stat.file? && stat.size <= FILE_MAX_BYTES

      JSON.parse(File.open(path, File::RDONLY | File::NOFOLLOW) { |io| io.read(FILE_MAX_BYTES + 1) }.to_s)
    rescue SystemCallError, IOError, JSON::ParserError, EncodingError
      nil
    end

    # .here/<peer>/<parts…> made, refusing a link anywhere on the way.
    # @raise [PeerMailbox::Invalid]
    def writable_dir(peer, *parts, state_dir: nil)
      dir = peer_dir(peer, state_dir: state_dir)
      paths = [root(state_dir: state_dir), dir]
      parts.each { |part| paths << File.join(paths.last, part) }
      paths.each do |path|
        raise PeerMailbox::Invalid, "#{path} is a link; chi doesn't follow links there" if File.symlink?(path)
      end
      FileUtils.mkdir_p(paths.last)
      paths.last
    end

    def real_dir?(path) = PeerMailbox.real_dir?(path)
  end
end
