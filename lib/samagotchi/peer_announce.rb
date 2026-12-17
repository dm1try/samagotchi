# frozen_string_literal: true

require "json"
require_relative "codex_rollout"
require_relative "memory_paths"
require_relative "peer_mailbox"
require_relative "peer_presence"
require_relative "session"

module Samagotchi
  # `chi peer announce NAME`: a peer's SessionStart hook (the peer bundles'
  # start hook, `/<peer> install-skill`'s "Add the start hook"). Its stdout
  # enters the peer's start context, so what it prints costs no turn.
  # Who the peer is comes from one of two readers (an Announcer):
  # - Claude Code's (`announce claude`): nothing unless
  #   CLAUDE_CODE_SESSION_ATTENDED is 1 (a headless run, a nested
  #   `claude -p`; subagents fire no SessionStart); its socket is the
  #   address; it lists itself here and refreshes its pairings;
  # - Codex's (`announce codex`): the hook's stdin only (Codex gives the
  #   hook no env of its own: it runs under Codex's app-server daemon), a
  #   SessionStart with source startup whose rollout's first line says an
  #   interactive Codex (CodexRollout); the thread id is the address; it
  #   lists nothing (no pid, no socket: PeerPresence.live? can't hold) and
  #   only takes a mark (steps 3 and 4: a thread with a pairing takes none).
  # For Claude it:
  # 1. reads Claude's hook env (above);
  # 2. lists this Claude here (PeerPresence::PeerHere), superseding a live
  #    entry on the same socket under another session id (a /clear): its
  #    pairing files and its links' peer_session move to the new id;
  # 3. refreshes each pairing this Claude made (paired/<its session>/)
  #    with the new socket, through SessionAccess::Local#peer_pair (its
  #    busy, continue and worker-age rules), when the chain's live link is
  #    still paired with it ("chi <id8>: pairing refreshed"); a Claude that
  #    has a pairing takes no mark;
  # 4. pairs the one fresh mark of its project (claimed first: a lost claim
  #    says nothing; a refused pairing gives it back), or names the
  #    sessions when two or more wait.
  # Any failure prints nothing. As unauthenticated as pair and say: any
  # local process can list itself; the owner's Pair is what trusts a row.
  # See docs/internals/peers.md.
  class PeerAnnounce
    TITLE_CHARS = 60
    STDIN_MAX_BYTES = 65_536
    STDIN_SECONDS = 2

    # The peer that announces: its +session+ (the peer's own id), the
    # +address+ chi sends to, its +cwd+ and +project+, its +pid+ (0: none),
    # whether it +lists_itself+ here (a PeerHere), who paired (+from+) and
    # what a line calls it (+app+: "Claude Code", "Codex").
    Announcer = Data.define(:session, :address, :cwd, :project, :pid, :lists_itself, :from, :app)

    # @param access [SessionAccess::Local]
    # @param sleeper [#call] CodexRollout's wait between tries
    def initialize(peer, stdin:, env:, access:, state_dir:, now: -> { Time.now }, sleeper: ->(seconds) { sleep(seconds) })
      @peer = peer
      @stdin = stdin
      @env = env
      @access = access
      @state_dir = state_dir
      @now = now
      @sleeper = sleeper
    end

    # @return [Array<String>] the lines for the peer's start context (none: say nothing)
    def run
      return [] unless PeerMailbox.valid_name?(@peer)

      announcer = this_peer or return []
      if announcer.lists_itself
        entry = here_entry(announcer)
        superseded = PeerPresence.announce!(entry, state_dir: @state_dir)
        superseded.each { |old| retag(old, entry.session) }
      end
      refreshed = refresh(announcer)
      return refreshed.lines if refreshed.paired

      take_mark(announcer)
    rescue StandardError, ScriptError # degrade-ok: any failure says nothing to Claude (its start context)
      []
    end

    # The title a line names: one line, no control characters, TITLE_CHARS.
    def self.title_line(text)
      line = text.to_s.gsub(/[[:cntrl:]]/, " ").gsub(/\s+/, " ").strip
      line.length > TITLE_CHARS ? "#{line[0, TITLE_CHARS - 1]}…" : line
    end

    # The id8 and title of chi session +id+: "3f2a9c1e (Daily review)".
    def self.named(id, state_dir:)
      title = title_of(id, state_dir: state_dir)
      title.empty? ? id[0, 8] : "#{id[0, 8]} (#{title})"
    end

    # Chi session +id+'s title as one line ("" when it can't be read).
    def self.title_of(id, state_dir:)
      title_line(Session.load(id, state_dir: state_dir).display_title)
    rescue StandardError # degrade-ok: a session that can't be read is named by its id alone
      ""
    end

    private

    # Refreshing found +paired+ (a live pairing of this Claude's, refreshed
    # or already on this socket): no mark is taken.
    Refreshed = Data.define(:paired, :lines)

    # The Codex peer's name: its reader is #codex_peer.
    CODEX = "codex"

    # This peer as an Announcer; nil when it isn't one to announce (a
    # headless run) or something it needs is missing.
    def this_peer
      case @peer
      when CODEX then codex_peer
      when "claude" then claude_peer
      end
    end

    # Claude Code, from the hook's stdin and env.
    def claude_peer
      return nil unless @env["CLAUDE_CODE_SESSION_ATTENDED"] == "1"

      input = read_input
      session = input["session_id"].is_a?(String) ? input["session_id"] : @env["CLAUDE_CODE_SESSION_ID"]
      address = @env["CLAUDE_CODE_MESSAGING_SOCKET"].to_s
      return nil unless PeerPresence.peer_session?(session) && address.start_with?("/")

      cwd = [input["cwd"], @env["CLAUDE_PROJECT_DIR"]].find { |dir| dir.is_a?(String) && dir.start_with?("/") } || Dir.pwd
      Announcer.new(session: session, address: address, cwd: cwd, project: project_of(cwd), pid: pid_of(address),
                    lists_itself: true, from: "Claude Code in #{cwd}", app: "Claude Code")
    end

    # Codex, from the hook's stdin alone: a SessionStart with source
    # startup (never a resume, clear, compact or fork) whose rollout says a
    # fresh interactive Codex (CodexRollout). Its address is its thread id.
    def codex_peer
      input = read_input
      session = input["session_id"]
      cwd = input["cwd"]
      return nil unless input["hook_event_name"] == "SessionStart" && input["source"] == "startup" &&
                        PeerPresence.peer_session?(session) && cwd.is_a?(String) && cwd.start_with?("/")
      return nil unless CodexRollout.interactive_start?(input["transcript_path"], session: session, codex_home: codex_home,
                                                                                  sleeper: @sleeper)

      Announcer.new(session: session, address: session, cwd: cwd, project: project_of(cwd), pid: 0, lists_itself: false,
                    from: "Codex in #{cwd}", app: "Codex")
    end

    # The hook env's CODEX_HOME (the daemon's: the env of the Codex that
    # started it), else ~/.codex.
    def codex_home
      dir = @env["CODEX_HOME"].to_s.strip
      dir.empty? ? File.join(Dir.home, ".codex") : File.expand_path(dir)
    end

    def here_entry(announcer)
      PeerPresence::PeerHere.new(peer: @peer, session: announcer.session, address: announcer.address, cwd: announcer.cwd,
                                 project: announcer.project, pid: announcer.pid, at: @now.call.utc.iso8601)
    end

    # CLAUDE_PID, else the number in the socket's name (cc-socks/<pid>.sock).
    def pid_of(address)
      Integer(@env["CLAUDE_PID"].to_s, 10, exception: false) || Integer(File.basename(address)[/\A(\d+)\.sock\z/, 1].to_s, 10, exception: false) || 0
    end

    def project_of(cwd)
      MemoryPaths.project_key(cwd)
    rescue StandardError # degrade-ok: no project (a ProjectIdConflict): no mark is taken
      nil
    end

    # The hook's stdin JSON ({} for none, a terminal or garbage), read
    # within STDIN_SECONDS.
    def read_input
      return {} if @stdin.nil? || (@stdin.respond_to?(:tty?) && @stdin.tty?)

      data = JSON.parse(read_stdin.to_s)
      data.is_a?(Hash) ? data : {}
    rescue JSON::ParserError, EncodingError, IOError, SystemCallError
      {}
    end

    def read_stdin
      return @stdin.read(STDIN_MAX_BYTES) unless @stdin.is_a?(IO)

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STDIN_SECONDS
      buffer = +""
      while buffer.bytesize < STDIN_MAX_BYTES
        left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break unless left.positive? && @stdin.wait_readable(left)

        chunk = @stdin.read_nonblock(STDIN_MAX_BYTES - buffer.bytesize, exception: false)
        break if chunk.nil?
        next if chunk == :wait_readable

        buffer << chunk
      end
      buffer
    end

    # A superseded session's links (a /clear): their peer_session renamed.
    def retag(old, new)
      PeerPresence.paired_sessions(@peer, new, state_dir: @state_dir).each do |chi|
        @access.peer_retag(chi, @peer, from: old, to: new)
      end
    end

    def refresh(entry)
      lines = []
      found = false
      PeerPresence.paired_sessions(@peer, entry.session, state_dir: @state_dir).each do |chi|
        paired = @access.peer_refresh(chi, @peer, address: entry.address, peer_session: entry.session)
        next unless paired

        found = true
        lines << "chi #{(paired.forwarded_to || chi)[0, 8]}: pairing refreshed" if paired.status == :paired
      end
      Refreshed.new(paired: found, lines: lines)
    end

    def take_mark(entry)
      return [] unless entry.project

      marks = PeerPresence.marks(@peer, project: entry.project, state_dir: @state_dir, now: @now.call)
      return [] if marks.empty?
      return [several(marks, entry.app)] if marks.size > 1

      claim = PeerPresence.claim(@peer, marks.first.session, state_dir: @state_dir, now: @now.call) or return []
      paired = @access.peer_pair(marks.first.session, @peer, address: entry.address, from: entry.from,
                                                           peer_session: entry.session, folder: entry.cwd)
      unless paired.status == :paired
        PeerPresence.release(claim)
        return []
      end

      on = paired.forwarded_to || marks.first.session
      ["paired with chi #{self.class.named(on, state_dir: @state_dir)}: chi sends parts for you to validate; answer " \
       "with the chi-peer skill"]
    rescue StandardError
      PeerPresence.release(claim)
      []
    end

    def several(marks, app)
      names = marks.map { |mark| self.class.named(mark.session, state_dir: @state_dir) }
      "#{marks.size} chi sessions wait for a #{app} session here: #{names.join(", ")}; ask your user which, then " \
        "pair with chi <id>"
    end
  end
end
