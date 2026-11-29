# frozen_string_literal: true

require "json"
require_relative "memory_paths"
require_relative "peer_mailbox"
require_relative "peer_presence"
require_relative "session"

module Samagotchi
  # `chi peer announce NAME`: Claude Code's SessionStart hook (claude-peer's
  # start hook, `/claude install-skill`'s "Add the start hook"). Its stdout
  # enters Claude's start context, so what it prints costs no turn. It:
  # 1. does nothing unless CLAUDE_CODE_SESSION_ATTENDED is 1 (a headless
  #    run, a nested `claude -p`; subagents fire no SessionStart);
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

    # @param access [SessionAccess::Local]
    def initialize(peer, stdin:, env:, access:, state_dir:, now: -> { Time.now })
      @peer = peer
      @stdin = stdin
      @env = env
      @access = access
      @state_dir = state_dir
      @now = now
    end

    # @return [Array<String>] the lines for Claude's start context (none: say nothing)
    def run
      return [] unless PeerMailbox.valid_name?(@peer) && @env["CLAUDE_CODE_SESSION_ATTENDED"] == "1"

      entry = this_peer or return []
      superseded = PeerPresence.announce!(entry, state_dir: @state_dir)
      superseded.each { |old| retag(old, entry.session) }
      refreshed = refresh(entry)
      return refreshed.lines if refreshed.paired

      take_mark(entry)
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

    # This Claude as PeerHere, from the hook's stdin and env; nil when
    # something it needs is missing.
    def this_peer
      input = read_input
      session = input["session_id"].is_a?(String) ? input["session_id"] : @env["CLAUDE_CODE_SESSION_ID"]
      address = @env["CLAUDE_CODE_MESSAGING_SOCKET"].to_s
      return nil unless PeerPresence.peer_session?(session) && address.start_with?("/")

      cwd = [input["cwd"], @env["CLAUDE_PROJECT_DIR"]].find { |dir| dir.is_a?(String) && dir.start_with?("/") } || Dir.pwd
      PeerPresence::PeerHere.new(peer: @peer, session: session, address: address, cwd: cwd, project: project_of(cwd),
                                 pid: pid_of(address), at: @now.call.utc.iso8601)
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
      return [several(marks)] if marks.size > 1

      claim = PeerPresence.claim(@peer, marks.first.session, state_dir: @state_dir, now: @now.call) or return []
      paired = @access.peer_pair(marks.first.session, @peer, address: entry.address, from: "Claude Code in #{entry.cwd}",
                                                           peer_session: entry.session)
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

    def several(marks)
      names = marks.map { |mark| self.class.named(mark.session, state_dir: @state_dir) }
      "#{marks.size} chi sessions wait for a Claude Code session here: #{names.join(", ")}; ask your user which, then " \
        "pair with chi <id>"
    end
  end
end
