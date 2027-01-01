# frozen_string_literal: true

require_relative "../config"

module Samagotchi
  module SessionAccess
    # Which session commands and flags run against another machine's
    # sessions (chi --remote NAME …, CHI_REMOTE; SessionAccess::Dispatch)
    # and which run on this machine only (refused under a remote, exit 2:
    # "chi <cmd> runs on this machine only: run it on <remote>"). The v1 scope is the remote-sessions plan's
    # D3: send, answer, note, a session's context (add, push, ls, show, rm)
    # and sessions list/stop/restart/archive/unarchive/delete, chi share
    # (the shared-sessions plan's P2), chi peer (peer-mailbox); the rest
    # stays local. bin/chi's subcommands that act on the machine, not on
    # sessions, are MACHINE. The run flags (chi --attach, -p, --resume: a
    # session in this terminal, a remote attach there) are RUN's.
    #
    # spec/session_access_contract_spec.rb fails when a subcommand, one of
    # its subcommands or one of a supported one's flags is in neither, or
    # a run flag (RunOptions.switches) is in neither RUN list and isn't a
    # config registry flag.
    module Contract
      SUPPORTED = :supported
      LOCAL_ONLY = :local_only

      # chi web's 404 for a path no route takes (Web::App#serve_static's):
      # its `reason` beside `error: "not_found"` and the words ("not found:
      # /path"), which Remote#missing_route? reads first; an older chi web's
      # 404 has no reason, and its words are the fallback.
      NO_ROUTE = "no_route"

      # bin/chi subcommands that act on this machine: never sessions. chi
      # remote (this machine's list of remotes) runs here under a remote too
      # (Dispatch); the others are refused there.
      MACHINE = %w[bootstrap update models desktop memory page bundle guardrails toolkit judgments remote home project schedule].freeze

      # "command", "command sub" or either with a flag (its long name) →
      # SUPPORTED or LOCAL_ONLY. A LOCAL_ONLY command or subcommand lists
      # no flags: all of it is local.
      TABLE = {
        "send" => SUPPORTED,
        "send --message" => SUPPORTED,
        "send --new" => SUPPORTED,
        # Required with --new under a remote (D4: no laptop path guessed).
        "send --dir" => SUPPORTED,
        "send --continues" => SUPPORTED,
        "send --model" => SUPPORTED,
        "send --llm-context" => SUPPORTED,
        "send --llm-context-apply" => SUPPORTED,
        "send --llm-context-budget" => SUPPORTED,
        "send --llm-context-cut" => SUPPORTED,
        "send --thinking" => SUPPORTED,
        "send --toolkit" => SUPPORTED,
        "send --tool" => SUPPORTED,
        "send --no-tool" => SUPPORTED,
        "send --set" => SUPPORTED,
        # A chi web without it (Remote#create checks its feature) refuses
        # with RemoteTooOld, nothing started.
        "send --bundle" => SUPPORTED,
        "send --parent-answers" => SUPPORTED,
        "send --image" => SUPPORTED,
        "send --wait" => SUPPORTED,
        "send --cut" => SUPPORTED,
        "send --queue" => SUPPORTED,
        "send --timeout" => SUPPORTED,
        "send --format" => SUPPORTED,
        "send --turn" => SUPPORTED,
        "send --as" => SUPPORTED,
        "send --driver" => SUPPORTED,
        # Refused on both (there is no --all).
        "send --all" => SUPPORTED,

        "answer" => SUPPORTED,
        "answer --question" => SUPPORTED,
        "answer --option" => SUPPORTED,
        "answer --text" => SUPPORTED,
        "answer --dismiss" => SUPPORTED,
        "answer --timeout" => SUPPORTED,
        "answer --format" => SUPPORTED,

        "note" => SUPPORTED,
        "note --message" => SUPPORTED,
        "note --source" => SUPPORTED,
        "note --all" => SUPPORTED,

        "context" => SUPPORTED,
        "context add" => SUPPORTED,
        "context add --cmd" => SUPPORTED,
        "context add --push" => SUPPORTED,
        "context add --every" => SUPPORTED,
        "context add --why" => SUPPORTED,
        "context add --hint" => SUPPORTED,
        "context add --movable" => SUPPORTED,
        "context add --no-movable" => SUPPORTED,
        "context add --project" => LOCAL_ONLY,
        "context push" => SUPPORTED,
        "context push --message" => SUPPORTED,
        "context push --project" => LOCAL_ONLY,
        "context ls" => SUPPORTED,
        "context ls --format" => SUPPORTED,
        "context ls --project" => LOCAL_ONLY,
        "context show" => SUPPORTED,
        "context show --json" => SUPPORTED,
        "context show --project" => LOCAL_ONLY,
        "context rm" => SUPPORTED,
        "context rm --project" => LOCAL_ONLY,
        "context refresh" => LOCAL_ONLY,
        "context mute" => LOCAL_ONLY,
        "context unmute" => LOCAL_ONLY,
        # This machine's candidates log (ContextReportCommand).
        "context report" => LOCAL_ONLY,

        "sessions" => SUPPORTED,
        "sessions list" => SUPPORTED,
        "sessions list --sort" => SUPPORTED,
        "sessions list --order" => SUPPORTED,
        "sessions list --limit" => SUPPORTED,
        "sessions list --cwd" => SUPPORTED,
        "sessions list --format" => SUPPORTED,
        # Remotely every project's by default (D4); --scope=project needs
        # --cwd there.
        "sessions list --scope" => SUPPORTED,
        "sessions list --live" => SUPPORTED,
        "sessions list --archived" => SUPPORTED,
        "sessions stop" => SUPPORTED,
        "sessions restart" => SUPPORTED,
        "sessions archive" => SUPPORTED,
        # A chi web without stop_tasks (Remote#archive and #delete check its
        # feature) refuses with RemoteTooOld.
        "sessions archive --stop-tasks" => SUPPORTED,
        "sessions unarchive" => SUPPORTED,
        "sessions delete" => SUPPORTED,
        "sessions delete --force" => SUPPORTED,
        "sessions delete --chain" => SUPPORTED,
        "sessions delete --stop-tasks" => SUPPORTED,
        # A chi web without delete_plan_all (Remote#delete_plan checks its
        # feature) refuses with RemoteTooOld, nothing deleted.
        "sessions delete --dry-run" => SUPPORTED,
        "sessions prune" => LOCAL_ONLY,
        "sessions clean" => LOCAL_ONLY,
        "sessions stats" => LOCAL_ONLY,
        "sessions migrate" => LOCAL_ONLY,

        # Participants (docs/internals/participants.md): the remote's link,
        # through its chi web's participants routes.
        "share" => SUPPORTED,
        "share --name" => SUPPORTED,
        "share --expires" => SUPPORTED,
        "share --cap" => SUPPORTED,
        # A chi web without bound grants (Remote#invite checks its
        # bound_grants feature) is refused, never sent the identity.
        "share --identity" => SUPPORTED,
        "share cap" => SUPPORTED,
        "share ls" => SUPPORTED,
        "share ls --format" => SUPPORTED,
        "share revoke" => SUPPORTED,
        "share revoke --all" => SUPPORTED,

        # chi as an MCP server (docs/mcp-server.md): its tools over the
        # remote's chi web, as chi send and chi answer.
        "mcp" => SUPPORTED,
        "mcp serve" => SUPPORTED,

        # A peer agent's side of a session (PeerMailbox): the remote's chi
        # web pairs and writes, and a say waits there (POST …/say, wait:).
        "peer" => SUPPORTED,
        "peer pair" => SUPPORTED,
        "peer pair --address" => SUPPORTED,
        "peer pair --from" => SUPPORTED,
        "peer pair --peer-session" => SUPPORTED,
        # No id: this machine's marks and live sessions (PeerPairHere); the
        # pair script says "pair with an id over a remote" itself.
        "peer pair --here" => LOCAL_ONLY,
        # The peers' start hooks (Claude Code's, Codex's) pair on this machine (PeerPresence).
        "peer announce" => LOCAL_ONLY,
        "peer mail" => LOCAL_ONLY,
        "peer unpair" => SUPPORTED,
        "peer say" => SUPPORTED,
        "peer say --wake" => SUPPORTED,
        "peer say --nowake" => SUPPORTED,
        "peer say --summary" => SUPPORTED,
        "peer say --re" => SUPPORTED,
        "peer say --message" => SUPPORTED,
        "peer say --wait" => SUPPORTED,
        "peer ls" => SUPPORTED,
        "peer ls --format" => SUPPORTED,

        "broadcast" => LOCAL_ONLY
      }.freeze

      # bin/chi's run flags under a remote (chi --remote NAME --attach ID,
      # RemoteAttachCommand): what a remote attach takes, and what runs
      # this machine's Engine or reads this machine's files (P4-D2..D4). A
      # config registry flag (--recap-base-url …) is this machine's
      # config: LOCAL_ONLY without being listed.
      RUN = {
        SUPPORTED => %w[--attach --resume -p --prompt --model --thinking --llm-context --llm-context-apply
                        --llm-context-budget --llm-context-cut --toolkit --tool --no-tool --set --bundle --parent-answers --no-interrupt
                        --no-default-input --dir --version -h --help],
        LOCAL_ONLY => %w[--non-interactive -v --verbose --append-system-prompt --memory --mute --profile
                         --port --open --new-token --tunnel --start-dir --scope --web-markdown --no-web-markdown]
      }.freeze
      # A short run flag's name in a refusal.
      RUN_WORDS = { "-v" => "--verbose" }.freeze

      module_function

      # @param flag [String] a run flag as RunOptions.switches lists it
      # @return [Symbol, nil] SUPPORTED or LOCAL_ONLY; nil: not a run flag
      def run_status(flag)
        RUN.each { |status, flags| return status if flags.include?(flag) }
        LOCAL_ONLY if Config.cli_entries.any? { |entry| [entry.cli_flag, entry.cli_flag.sub("--", "--no-")].include?(flag) }
      end

      # @param words [Array<String>] a command, maybe its subcommand, maybe
      #   a flag's long name: status("context", "add", "--cmd")
      # @return [Symbol, nil] SUPPORTED, LOCAL_ONLY, or nil when not listed
      def status(*words) = TABLE[words.join(" ")]

      # Whether +words+ run against a remote: the command, its subcommand
      # and the flag each listed SUPPORTED.
      def supported?(*words) = (1..words.size).all? { |n| status(*words.first(n)) == SUPPORTED }
    end
  end
end
