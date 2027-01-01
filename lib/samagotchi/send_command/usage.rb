# frozen_string_literal: true

require_relative "../thinking"

module Samagotchi
  class SendCommand
    USAGE = <<~TEXT
      Usage: chi send [-m TEXT] [--image PATH]... [--cut | --queue] [--as NAME] (ID|PREFIX)...
             chi send --new [--dir DIR] [--model M] [--llm-context LAYERS] [--thinking LEVEL] [--toolkit NAME] [--set KEY=VALUE]... [--bundle NAME]... [--parent-answers LEVEL] [--driver NAME] [-m TEXT] [--image PATH]...
             chi send --new --continues (ID|PREFIX|last:ID) [--model M] [-m TEXT] [--image PATH]...
             chi send --wait [--timeout S] [--format json] [-m TEXT] [--image PATH]... (--new | ID)
             chi send --queue --wait [--timeout S] [--format json] [-m TEXT] ID
             chi send --wait [--timeout S] [--format json] [--turn T] ID
        Sends a message to each session, as if typed in it: a turn starts, or a
        running one takes it at its next step. Yours starts a stopped session's
        worker (an agent's doesn't: see --as). A session that was continued: the
        newest link of its chain gets it (OLD → NEW (continued)), and the old
        link stays archived; one being continued now waits a moment for its new
        link. A chain's first id is a stable address for it.
        A session command (/model x, !cmd) runs as the command; --wait
        then has no reply to wait for (exit 0, status command).
        -m TEXT     the message; stdin, when piped too, goes above it as a
                    quote (context); without -m, stdin is the message
        --image PATH
                    an image sent with the message (png, jpeg, gif, webp;
                    others converted, large ones downscaled); repeat for
                    more, up to 20. Needs text too (-m or stdin) and a
                    model that sees images: a session whose model is
                    known not to is refused before anything is sent
        --new       start a new session with the message instead, as the
                    web does, and print its id
        --dir DIR   (--new) its folder, the project it belongs to; default
                    the current one (with --remote: required, that
                    machine's absolute path)
        --continues ID
                    (--new) start the next link of that session's chain:
                    in its folder, on its model (or --model's; one whose
                    host is gone falls back to the default, with a
                    warning), LLM context, thinking level, toolkit,
                    bundles and their settings, with a note carrying its recap and
                    last answer; it
                    is archived.
                    last:ID names the chain's latest link.
                    Without -m the new session waits idle. Refused for a
                    session continued already (naming the next link) or
                    with delegates still open
        --model M   (--new) its model; default the configured one
        --llm-context LAYERS, --llm-context-apply RULE, --llm-context-budget N,
        --llm-context-cut WHEN
                    (--new) its own LLM context strategy (none, stale,forget),
                    apply rule, budget (64k, off) and cut (window, budget,
                    off), as chi takes them
        --thinking LEVEL
                    (--new) its own thinking level (#{Thinking::LEVELS.join(", ")};
                    default: none of its own), above a process
                    default such as SAMAGOTCHI_THINKING_LEVEL
        --toolkit NAME, --tool NAME, --no-tool NAME
                    (--new) its toolkit, the tools its prompts declare
                    (full, lean, child, a config or bundle one; default
                    config's toolkit.default), and tools declared on top
                    of it or left out (repeatable, a comma list too)
        --set KEY=VALUE
                    (--new) a setting for this session, as chi --set:
                    a core key a session may set (recap.enabled,
                    recap.sentences, session.unanswered_minutes),
                    typed by it, or BUNDLE.KEY over
                    config.yml's bundles: (a key its bundle's manifest
                    lists in session_settings:; numbers (3, .5) and
                    booleans (true, off, no) are typed, the rest is
                    text); repeatable: --set recap.enabled=false,
                    --set cost-cap.cap=3
        --bundle NAME
                    (--new) start with this bundle although config.yml's
                    bundle.on_demand leaves it out of new sessions
                    (repeatable, a comma list too; a --set BUNDLE.KEY
                    brings its bundle in as well)
        --parent-answers LEVEL
                    (--new) what a parent agent may answer on its
                    questions: hard, standard or soft, only stricter than
                    config.yml's guardrails.parent_answers (a looser one
                    warns; config.yml's applies)
        --driver NAME
                    (--new) name the agent NAME its driver (its messages go
                    in uncounted, with no header); an agent that creates
                    one drives it
        --as NAME   send as the agent NAME (agent:NAME; lowercase letters,
                    digits, - and _, up to 32), not as you. Without it, an
                    agent's marker names the sender (CLAUDECODE: claude,
                    CODEX_THREAD_ID: codex, VIBE_SESSION: vibe, AI_AGENT:
                    its value; inside a chi session its own, chi-ID8, and
                    --as is ignored).
                    An agent's message restarts no stopped session, brings
                    back no archived one and runs no ! line
        --wait      wait for the answer and print it (one session); the
                    other lines go to stderr. Exit 3: it waits for an
                    answer from you: the question, its options and the
                    chi answer command go to stderr (or chi --attach ID,
                    the web). With no message (no -m, nothing piped)
                    nothing is sent: it waits for the session's next
                    reply, a running turn's too (after exit 3, 4 or 130,
                    wait again this way). To an idle session whose last
                    turn already ended, that ended turn is the answer:
                    its reply, or its end when it left none. --turn T
                    waits for that running, queued or last-ended turn
        --cut       ask the running turn to cut the generation it is
                    streaming and take the message now (a generation that
                    has streamed only thinking for steer.cut_after; else
                    the message waits for the thinking to pass it). A
                    message without --cut goes in at the running turn's
                    next step and cuts nothing. To an idle session it
                    sends normally. Refused with --wait into a running
                    turn (the steer's turn is the running one)
        --queue     run the message as a turn of its own after the running
                    turn ends, instead of merging it at its next step. To
                    an idle session it runs at once. With --wait it
                    waits for that turn's own answer, so a running turn
                    is fine. Not with --cut. Refused for a worker older
                    than queueing (it would steer; restart it)
        --timeout S (--wait) give up after S seconds, exit 4 (the turn
                    goes on); default no limit
        --turn T    (--wait, no message) wait for this turn id, from the
                    JSON's turn_id; not with -m
        --format json
                    (--wait) one JSON object on stdout, whatever the end:
                    status answered (text), question (question,
                    answer_with), turn_id when known, running, or failed, canceled,
                    limit, no_answer, error, worker_gone, stopped,
                    command, waiting_for_owner (detail); with --cut or --queue also
                    delivery (what the worker applied: next_step, cut,
                    queue), with --cut also cut (now, waits, off)
        Exit with --wait: 0 answered, 1 failed or gone, 2 usage, 3 a
        question waits (or the owner, for a participant's token), 4
        still running (--timeout), 130 Ctrl-C.
        Sessions on this machine, or another's: chi --remote NAME send …
        (chi remote). Answers show in the attached TUI or web page, not
        here.
        Find ids with: chi sessions list --live [--scope=all] [--format tsv]
    TEXT
  end
end
