# frozen_string_literal: true

require "json"
require_relative "peer_announce"
require_relative "peer_mailbox"
require_relative "peer_mail"
require_relative "peer_pair_here"
require_relative "peer_say"
require_relative "peer_roster"
require_relative "session"
require_relative "peer_pair_note"
require_relative "cli/command"
require_relative "cli/exit"
require_relative "cli/flags"
require_relative "session_access/local"

module Samagotchi
  # `chi peer`: a peer agent's side of a session (PeerMailbox). The pair
  # scripts run pair (pair --here with no id); the peer's skill runs say for
  # every message and quotes the line it prints (what chi did with it,
  # PeerSay); ls is what the owner or the peer looks at; announce is Claude
  # Code's and Codex's start hook (PeerAnnounce). Through --remote the remote's chi web does the
  # same (SessionAccess::Remote).
  class PeerCommand
    include CLI::Command

    USAGE = <<~TEXT
      Usage: chi peer <pair|unpair|say|ls|announce|mail> [options]
        pair NAME ID [--address ADDR] [--from TEXT] [--peer-session ID]   pair peer NAME with session ID
              --address: where chi's sends go (none: it only answers); --from: who paired;
              --peer-session: the peer's own session id (a resume finds its pairings by it)
        pair NAME --here --address ADDR [--from TEXT] [--peer-session ID]
              no id: the session that waits for NAME in this folder's project, else its live session paired
              with this peer already (said paired), else its one live session
        announce NAME                                 a peer's start hook (stdin: the hook's JSON): claude lists this Claude
                                                      here; codex pairs a new interactive Codex with a waiting session
        mail NAME                                     a peer's mail hook (stdin: the hook's JSON; local only)
        unpair NAME ID                                end the pairing (its messages stay)
        say NAME ID (--wake|--nowake) [--summary TEXT] [--re REF] [-m TEXT] [--wait SECONDS]
              a message from NAME (stdin without -m); prints what chi did with it.
              --wake: chi may run a turn for it; --re: the send it answers;
              --wait: how long to wait for chi's answer (0 to #{PeerSay::WAIT_MAX}, default 0)
        ls ID [--format json]                         the session's peers, their messages and receipts
      NAME: the peer (claude, codex): a lowercase letter, then lowercase letters and digits.
      ID: a session id or unique prefix. Find ids with: chi sessions list [--live]
    TEXT

    SUBCOMMANDS = %w[pair unpair say ls announce mail].freeze

    FLAGS = {
      "pair" => CLI::Flags.new(help: HELP_WORDS) do |f|
        f.value "--address"
        f.value "--from"
        f.value "--peer-session"
        f.switch "--here"
      end,
      # The hook passes no flags; anything else is ignored (it prints nothing).
      "announce" => CLI::Flags.new(help: HELP_WORDS),
      "mail" => CLI::Flags.new(help: HELP_WORDS),
      "unpair" => CLI::Flags.new(help: HELP_WORDS),
      "say" => CLI::Flags.new(help: HELP_WORDS) do |f|
        f.switch "--wake"
        f.switch "--nowake", key: :wake, set: false
        f.value "--summary"
        f.value "--re"
        f.value "-m", "--message", key: :text
        f.value "--wait"
      end,
      "ls" => CLI::Flags.new(help: HELP_WORDS) { |f| f.value "--format" }
    }.freeze

    # @param argv [Array<String>] the arguments after "peer"
    # @param access [SessionAccess::Local, SessionAccess::Remote, nil] where
    #   the sessions are; default this machine's, in +state_dir+
    # @param sleeper [#call, nil] a say's wait between two looks (specs)
    # @param env [Hash] announce reads Claude Code's hook env from it
    def initialize(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, state_dir: nil, access: nil, sleeper: nil, env: ENV)
      @env = env
      @argv = argv.dup
      @stdin = stdin
      @stdout = stdout
      @stderr = stderr
      @state_dir = state_dir || Session.default_state_dir
      @access = access || SessionAccess::Local.new(state_dir: @state_dir)
      @sleeper = sleeper
    end

    # @return [Integer] exit status: 0 done, 1 refused or failed, 2 usage
    def run
      @sub = @argv[0]
      if @sub.nil? || HELP_WORDS.include?(@sub)
        @stdout.puts(USAGE)
        return 0
      end
      return usage_error("unknown subcommand #{@sub}") unless SUBCOMMANDS.include?(@sub)
      # The start hook's: never a word on stderr, always exit 0.
      return run_announce(@argv[1]) if @sub == "announce"
      return run_mail(@argv[1]) if @sub == "mail"

      parsed = parse_flags(FLAGS.fetch(@sub), @argv[1..])
      return parsed if parsed.is_a?(Integer)

      send(:"run_#{@sub}", parsed.options, parsed.args)
    rescue PeerMailbox::Invalid => e
      error_line("#{command_name}: #{e.message}")
      CLI::Exit::FAILED
    rescue ArgumentError, SessionAccess::RemoteFailed => e
      error_line("#{command_name}: #{e.message}")
      CLI::Exit::FAILED
    end

    private

    def command_name = @sub && SUBCOMMANDS.include?(@sub) ? "chi peer #{@sub}" : "chi peer"

    # NAME and ID, checked: [name, id], or the exit status.
    def name_and_id(args)
      return usage_error("give the peer's NAME and the session ID") unless args.size == 2

      name, given = args
      return usage_error(PeerMailbox.name_problem(name)) unless PeerMailbox.valid_name?(name)

      [name, @access.resolve_id(given)]
    end

    def run_pair(options, args)
      return run_pair_here(options, args) if options[:here]

      checked = name_and_id(args)
      return checked if checked.is_a?(Integer)

      name, id = checked
      paired = @access.peer_pair(id, name, address: options[:address], from: options[:from],
                                           peer_session: options[:peer_session], folder: Dir.pwd)
      paired_line(name, id, paired)
    end

    # The pairing's line ("3f2a9c1e  paired with Claude"; :same, a pairing
    # kept as it was, says the same), or its refusal.
    def paired_line(name, id, paired)
      unless %i[paired same].include?(paired.status)
        error_line("#{command_name}: #{paired.refusal}")
        return CLI::Exit::FAILED
      end

      @stdout.puts("#{(paired.forwarded_to || id)[0, 8]}  paired with #{PeerMailbox.label(name)}#{continued(id, paired.forwarded_to)}")
      0
    end

    # pair NAME --here (PeerPairHere): the session that waits in this
    # folder's project, else its one live session; else exit 1 with the
    # candidates. A refused pairing gives a claimed mark back.
    def run_pair_here(options, args)
      return usage_error("give the peer's NAME and no session ID with --here") unless args.size == 1
      return usage_error(PeerMailbox.name_problem(args.first)) unless PeerMailbox.valid_name?(args.first)
      return usage_error("--here needs --address (where chi's sends go)") if options[:address].to_s.empty?

      name = args.first
      here = PeerPairHere.new(name, access: @access, state_dir: @state_dir)
      peer_session = here.peer_session(options[:peer_session], options[:address])
      found = here.resolve(peer_session: peer_session, address: options[:address])
      if found.refusal
        found.refusal.each_with_index { |line, index| error_line(index.zero? ? "#{command_name}: #{line}" : line) }
        return CLI::Exit::FAILED
      end
      if (same = found.same)
        # The project's session already paired with this peer wins: kept as
        # it is when nothing changed, else paired again with this address
        # and peer session (its own, when none was given).
        peer_session ||= same.peer_session
        kept = same.address.to_s == options[:address].to_s && same.peer_session == peer_session
        return paired_line(name, found.id, PeerPaired.new(status: :same, link: same)) if kept
      end

      paired = begin
        @access.peer_pair(found.id, name, address: options[:address], from: options[:from],
                                          peer_session: peer_session, folder: Dir.pwd)
      rescue StandardError
        PeerPresence.release(found.claim)
        raise
      end
      PeerPresence.release(found.claim) unless paired.status == :paired
      ended_gone(name, found.gone) if found.gone && paired.status == :paired
      paired_line(name, found.id, paired)
    end

    # The pairing --here replaced, its peer gone: its pairing file dropped,
    # and said on stderr (the pair script reads stdout's first word).
    def ended_gone(name, gone)
      old = gone.link
      PeerPresence.drop_paired(name, old.peer_session, gone.head, state_dir: @state_dir) if old.peer_session
      error_line("#{command_name}: the #{PeerMailbox.label(name)} chi #{gone.head[0, 8]} was paired with is gone " \
                 "(no inbox at #{old.address}): that pairing ended")
      # The pairing that ended leaves a note too (its pairing file is gone).
      PeerPairNote.write(gone.head, PeerPairNote.ended(name, "its inbox is gone"), state_dir: @state_dir)
    end

    # announce NAME (PeerAnnounce): its lines on stdout, for the peer's start
    # context; nothing on any failure, exit 0.
    def run_announce(name)
      lines = PeerAnnounce.new(name.to_s, stdin: @stdin, env: @env, access: @access, state_dir: @state_dir).run
      lines.each { |line| @stdout.puts(line) }
      0
    rescue StandardError # degrade-ok: the start hook prints nothing on any failure (PeerAnnounce)
      0
    end

    def run_mail(name)
      return 0 unless @argv.size == 2

      result = PeerMail.new(name.to_s, stdin: @stdin, access: @access, state_dir: @state_dir).run
      @stdout.puts(JSON.generate(result)) if result
      0
    rescue StandardError, ScriptError # degrade-ok: the hook must never interrupt the peer
      0
    end

    # The tail naming the chain's live link a command of +id+ ran on.
    def continued(id, forwarded_to) = forwarded_to ? " (session #{id[0, 8]} continued as #{forwarded_to[0, 8]})" : ""

    def run_unpair(_options, args)
      checked = name_and_id(args)
      return checked if checked.is_a?(Integer)

      name, id = checked
      ended = @access.peer_unpair(id, name)
      if !ended.unpaired && ended.waited
        @stdout.puts("#{(ended.forwarded_to || id)[0, 8]}  stopped waiting for #{PeerMailbox.label(name)}#{continued(id, ended.forwarded_to)}")
        return 0
      end
      unless ended.unpaired
        error_line("#{command_name}: #{(ended.forwarded_to || id)[0, 8]} isn't paired with #{name}#{continued(id, ended.forwarded_to)}")
        return CLI::Exit::FAILED
      end

      @stdout.puts("#{(ended.forwarded_to || id)[0, 8]}  unpaired from #{PeerMailbox.label(name)} (its messages stay)" \
                   "#{continued(id, ended.forwarded_to)}")
      0
    end

    def run_say(options, args)
      return usage_error("give --wake or --nowake") unless options.key?(:wake)

      wait = wait_seconds(options[:wait]) or return CLI::Exit::USAGE

      checked = name_and_id(args)
      return checked if checked.is_a?(Integer)

      name, id = checked
      text = utf8(options[:text] || read_stdin)
      return usage_error("no text: pass -m TEXT or pipe it in") if text.nil? || text.strip.empty?

      said = @access.peer_say(id, name, text: text, summary: options[:summary], wake: options[:wake], re: options[:re],
                                        wait: wait, **(@sleeper ? { sleeper: @sleeper } : {}))
      unless said.received?
        error_line("#{command_name}: #{said.line(name)}")
        return CLI::Exit::FAILED
      end

      @stdout.puts(said.line(name, id: id, via: @access.invocation))
      said.receipt&.state == "refused" ? CLI::Exit::FAILED : 0
    end

    # --wait's seconds (0 without it); nil after its usage error.
    def wait_seconds(value)
      return 0 if value.nil?

      seconds = Float(value, exception: false)
      return seconds if seconds&.between?(0, PeerSay::WAIT_MAX)

      usage_error("--wait takes seconds from 0 to #{PeerSay::WAIT_MAX}, not #{value.inspect}")
      nil
    end

    def run_ls(options, args)
      refused = format_refusal(options[:format])
      return refused if refused
      return usage_error("give the session ID") unless args.size == 1

      id = @access.resolve_id(args.first)
      on = live_link(id)
      peers = @access.peer_list(on)
      if options[:format] == "json"
        @stdout.puts(JSON.pretty_generate(peers.map(&:to_h)))
        return 0
      end

      @stdout.puts("session #{id[0, 8]} continued as #{on[0, 8]}: its peers") unless on == id
      @stdout.puts("no peers") if peers.empty?
      peers.each { |peer| print_peer(peer) }
      0
    end

    # The link ls lists for +id+: its chain's live link when it was continued
    # (the access's head, as chi send's), else +id+ (a continue in flight
    # too: its new link isn't saved yet).
    def live_link(id)
      resolved = @access.head(id)
      resolved.via == :head ? resolved.id : id
    end

    def print_peer(peer)
      paired = peer.paired? ? "paired #{peer.paired_at}#{" by #{peer.from}" if peer.from}" : "not paired"
      @stdout.puts("#{peer.name}  #{paired}#{"  sends to #{peer.address}" if peer.address}")
      peer.messages.each do |row|
        @stdout.puts("  ##{row.serial} #{PeerRoster.state_words(row.receipt)}  #{row.summary}".rstrip)
      end
    end
  end
end
