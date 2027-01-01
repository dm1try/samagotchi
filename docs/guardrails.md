# Guardrails

Every tool call the model makes passes one check before it runs, in both
loops (native and chat hosts). The verdict is **allow**, **ask** or
**deny**; the strictest vote wins, and a deny can't be undone by a later
voter. Of two asks the first one names the rule, except a rule only the
user may allow (`chi-config`, `chi-home`, `chi-shim`, `chi-hooks`, `shell-touches-chi`,
`chi-context-cmd`, `chi-broadcast`, `chi-send-edits`, `prompt-memory-write`, `model-overlay-write`,
`chi-answer-piped`, `chi-answer-http`, `chi-command-http`, `bundle-secrets-shell`, `chi-schedule-if`,
`plugin-switch`, `llm-context-wipe`, `llm-context-edit`, `git-hooks-path-write`): it takes over, and only the
scopes both asks offer are offered. When a second YAML rule with another id asks about the same call (`git merge y && git push`), no
[rule grant](#approvals) answers it and none is offered.

Who votes, in order:

1. `before_tool_call` hooks (Ruby; see [Hooks](hooks.md#guardrails-from-a-hook)).
2. Core checks (`GuardrailWiring#checks`): a required guardrail that failed to load, then (a participant's turn only)
   [the pair boundary](#a-participants-pair-boundary) (or, for a turn this chi doesn't run under the owner's rules,
   [the refusal seat](#a-participants-turn-without-a-current-invite)), then protected paths, then (a `chi scratch` session only)
   writes to the memories folder (rule `scratch-session`), then (a delegate child only)
   [the child boundary](#a-delegate-childs-boundary).
3. YAML rules: `config.yml`'s `guardrails:` section, then installed bundles' rule files (by bundle name).

The UI shows the tool line first, then the approval under it.

## Ask

The attached TUI and the web show what would run, where and why:

```
Approve tool call?
! execute: git push origin main
  in /home/me/app (repo app, branch main)
  why: git push publishes commits (rule git-push, bundle guardrails)
  1) Allow once
  2) Allow this call for the session
  3) Allow this call in this repo
  4) Allow rule git-push in this repo
  5) Deny
```

In a terminal, answer with a number, the exact label, `y` (Allow once) or `n`
(Deny); add `; reason` to tell the model why (`n; open a PR instead`). An empty
answer, Ctrl-C, the web's Deny button or a cancelled turn deny it (on the web card, Enter in the reason box or
on an option submits, never denies). The prompt stays open during turns: when the question comes up it turns
into a yellow `? `, with the call and the options listed under it; only a line
submitted there answers it (never one typed before), and what you had typed comes back
once it closes. On a short terminal the list shrinks (the hint row, then the `in`/`why`
lines, then the header go, then the options fold onto fewer rows). Once answered, one
line stays in the scrollback: `! execute: git push origin main → Allow once`.

An `edit` or `write` also shows the change it would make, computed without
touching the file: a `change: +3 −1` line in the question (`new file, 12 lines`;
`would fail: old text not found in …` when the edit can't apply), and the
unified diff itself. The web card shows the diff under the path (20 lines,
then "show all"); the terminals print it above the question, green and red,
40 lines at most (the rest is on the web). Binary files and files over 1 MB
say so instead of a diff. After the call runs, its row shows what really
changed: `diff +3 −1` under the row on the web (closed, it survives a
reload) and ` +3 −1` at the end of the terminal's tool line. The model never
sees these diffs.

The card also carries the ask's facts as `approval:` (tool, command or paths, where, rule, scopes, preview…):
`Guardrails::Approval.payload` builds them as a `Guardrails::ApprovalFacts` value, which System 1 and the parent
checks read in the worker; the card and the session file get its `to_h`, the same hash every UI reads, and a saved
card comes back through `ApprovalFacts.from_h` (string or symbol keys, missing fields nil).

A call is allowed only by an answer to its own card. One question is open at a time: a command's question
(`ctx.ask_user` in an `anytime: true` command) asked while an approval is open shows once that one is closed, and an
approval waits the same way behind a command's open question (after a second, a line says that an approval is waiting).

Who answers:

- A session's worker (plain `chi`, `chi -p …`, the web): any attached TUI or web page. With none attached,
  the approval waits (in the session file) and shows on attach.
- `-p … --non-interactive`: nobody; the call is denied ("No one to approve it
  (non-interactive run)"), and the model is told to go on with the rest and to end with what was not done.
- A delegated child session (the `delegate` tool), while its parent waits:
  the parent's user, on the parent's own card (the approval relay; see
  [Sessions: Delegating](sessions.md#delegating)). The child's card stays
  answerable too, the first answer wins. The parent's model sees only the
  outcome.
- A parent agent running chi as a sub-agent (`chi send --wait` exits 3 with
  the approval): `chi answer` may deny it, give "Allow once" under
  `guardrails.parent_answers: soft` (the default; never a wider scope), or
  leave it for the user. See [Answers from a parent agent](#answers-from-a-parent-agent).

The model gets one line on a deny. A rule's or hook's deny reads
`[execute] Error: denied by guardrail (rule git-push, bundle guardrails): git push publishes commits. The user was not asked. Do not retry it or reach the same result another way; ask the user how to proceed.`
When the user picks Deny on an ask, it leads with the user's answer (a parent
agent's Deny says `The parent agent declined this call`):
`[execute] Error: The user declined this call: "open a PR instead". It needed approval (rule git-push, bundle guardrails): git push publishes commits. Do not retry it or reach the same result another way; ask the user how to proceed.`

### When nobody answers

An approval or the model's own question in a turn nobody is there for closes by itself after 30 minutes, and the turn
goes on without the call. **No answer is never an approval.** Nobody is there for a turn when

- a schedule started it, or
- a parent session started it (`delegate`) in a turn nobody was there for, or
- another sender that is no person started it (another agent, a peer, a finished task, a child's report), and one of
  these is true: an enabled schedule runs against the session (schedules chi can't read count as none), or the session's
  last turn from a schedule, a parent or a person was one of the two above. This second reason ends as soon as you write
  in the session or answer or dismiss a card there (`chi answer` doesn't count); the turn that runs keeps its limit.

A turn a person started waits for as long as it takes, also when another session passed their message on
([Forwarding](sessions.md#forwarding)), and so does a Continue a person answered. The step-limit question,
a cap and any other question of a hook or a bundle always wait.

**A child session's card.** While a turn waits for a child (`delegate`, `delegate_result`), the child's approval is also
shown in the parent session. Each session's own turn decides about its own card, and only the child decides its question:

- The child's question closes after 30 minutes when nobody was there for the parent's turn that gave it the work. The
  parent's card closes with it and says "Nobody answered in 30 min: not run". The child goes on without the call, and
  its reply comes to the parent.
- You started the child yourself and a scheduled turn waits for it: only the card in the parent closes after 30 minutes.
  The question stays open in the child until you answer it there. The card says "Nobody answered here in 30 min: still
  open in ab12cd34". The parent's model reads that it still waits, and its wait for the child ends there: the scheduled
  turn goes on, and the child's reply comes as a delegate report once you have answered.
- A turn nobody is there for shows only the card of the child it waits for. Your answer to another child's question is
  given in that child's session. After a card that nobody answered, the turn shows no card of the next child either:
  the parent's model is told that it wasn't shown, and whether the child closes it by itself.
- In a turn you started, the card closes only when the child's question closes (or after the minutes you set for every
  turn, below).
- The parent's model is also told not to run the call itself or delegate it again in that turn, and to end its reply with
  what waits for you.
- A child's cost cap or another hook's question has no limit, also not as a card in the parent.

[`session.unanswered_minutes`](configuration.md#per-session-settings) changes it: `N` is the limit in every turn, yours
too; `0` means never, and so does anything that is no whole number (`off`; chi warns about it). It is read at each question, so an edit of config.yml counts from the next one, in a running
session too. The card says how long it waits (`PendingQuestion#closes_after`, from `UnansweredLimit.minutes`), in chi web and the
terminal, and once closed "Nobody answered in 30 min" (an approval's adds "not run").

The model reads that nobody answered, not a "no" (`Approval.settle`; decided by `no one`, and no guard's block in the
counts):
`[execute] Error: Nobody answered this approval in time, so the call was not run. This is not a "no" from the user: they may not have seen it. It needed approval (rule git-push, bundle guardrails): git push publishes commits. Do not try it again in this turn, and do not reach the same result another way. Go on with the work that does not need it. End your reply with what was not done and what you need from the user.`
After that, later approvals and questions of the same turn aren't opened, so an unattended turn doesn't wait 30 minutes
for each. The text of such an approval, in its tool row too, starts `Nobody is answering in this turn, so the user was
not asked; the call was not run.` System 1 still runs first and may allow the call. Cards are shown again, with their
full time, as soon as somebody is there: any card is answered or dismissed, or a person's message joins the turn (or waits to
join it; an agent's doesn't count). The next turn starts afresh. System 1 gets no label from a closed approval or from one that wasn't opened.

- **The time is counted, not read from the clock**: at most 5 s for each look at it, so a machine that slept doesn't
  close a card as it wakes.
- **An answer or a Stop always wins** over a limit reached at the same moment; an answer after it is refused as no longer
  pending.
- **An approval that waits behind another open question** has the same limit there, and ends as one that wasn't opened;
  the open question stays. If it opens in time, it gets the full time again.

## Approvals

Allowing beyond "once" is stored in `$XDG_STATE_HOME/samagotchi/guardrails/approvals.json`
(default `~/.local/state/samagotchi/guardrails/`):

| Scope | Allows |
|---|---|
| session | this exact call in this session: the tool + command, or for a file tool its paths, so its label names them (`Allow edits to config.yml for the session`) and a later edit of that file needs no ask. A command's holds only where it was given: the same worktree or folder (`repo_root`, never the repository's other checkouts) and the same `env:` (a sha256 of it is stored as `env`, never the values) |
| repo | this exact call in this repo (the cwd outside a repo), any session |
| rule | anything this rule asks about in this repo |

A session entry of a command from before chi kept its place (no `repo_root`) no longer matches: the call asks once
more. `/guardrails` shows a session entry with its folder (`session 3fa2c1d0 in /work/app`, `with its env:`).

"This repo" is the git repository, not the folder: an approval given in one
worktree holds in the main checkout and every other worktree of it (it is
stored with the repository's common git dir as `repo`, and the worktree as
`repo_root`). The ask names the repository (`Allow this call in this repo
(samagotchi)`). An entry stored before chi 0.20 has no `repo` and still only
matches its exact folder.

A stored approval only relaxes an ask; a deny rule is never approvable. An ask names one rule, so on a call two YAML
rules ask about (`git merge y && git push`, `git push && git reset --hard`, `git merge y && rm -rf ~`;
`Verdict#second_rule_ask?`) no **rule** grant answers it, whichever rule it was given for, System 1 doesn't auto-allow
it, and it offers the scopes both rules allow, minus the rule. A session or repo approval for exactly that command still
answers it, since it is keyed on the whole command you saw: `git branch -D x && git push origin --delete x` offers
once, session and repo, while `git merge y && git push` offers once, as `git-merge` offers only once and its rule.
Two rules with one id (a config.yml copy of a bundle's rule) are one rule; a core ask followed by a rule's (the
[child boundary's](#a-delegate-childs-boundary)) keeps its own scopes.

Which stored approvals an ask may use is decided in one place, `Guardrails::ApprovalUse` (before `Gate#settle_ask`
looks in the store): an owner's ask uses every scope; a [participant's turn](#a-participants-pair-boundary) and a
[delegate child's boundary](#a-delegate-childs-boundary) use only this session's own `session` entries; a fresh ask
(`Verdict#fresh_ask`) uses none.
The file is a versioned store (`{"version": 1, "approvals": [...]}`, `Approvals::FORMAT`); a write keeps its version,
the keys this chi doesn't know and an entry with no `scope`. A bare list of entries, as chi 0.166 and before wrote it,
is now set aside like an unreadable file. Chi 0.165 and before set a versioned store aside, so restart their sessions
(`chi sessions restart`); a downgrade to 0.165 or before moves the store to a recoverable `approvals.json.corrupt-*`.
A file that doesn't parse, or a versioned store whose `approvals` isn't a list, is moved aside to
`approvals.json.corrupt-<UTC time>` with one warning, and chi starts with no stored approvals (more asks, nothing lost).
`/guardrails` lists the rules and approvals; `/guardrails revoke N` removes
approval N. When System 1 is enabled or has judgments, it also shows this
session's recent auto-allows and each rule's record summary, and its heading says
when the settings mean nothing can be judged (`System 1 (on, but nothing is judged:
system_one.host is not set):`; no request is made to check). The heading names the judge, the records are that judge's
own, and each says whether the rule is answered for you (`clean 3 of 5: asks you`). While the judge isn't known
(`served`, and its host has listed nothing yet) the records are every judge's. In System 1 `on`
mode, `/guardrails wrong [N]` flags the Nth newest auto-allowed call in this
session as one System 1 should have asked about (default 1). The flag is
appended to the judgments log; the rule asks again until its record is rebuilt.
The file tools can't write the store.

### Answers from a parent agent

A chi parent's `delegate` children don't need any of this for approvals: they
go to the user on the parent's own card (the approval relay), as do the hook
questions (the cost cap's Continue/Stop, a bundle's `ctx.ask_user`) where the
parent may pick nothing but a deny under the child's `parent_answers`; the
others come back to the parent's model with the block below. A dismissal
always passes (the hook decides what no answer means): the strategy is a
convention for an honest parent, not a barrier. This section is
the path for other agents, and for a chi parent that can't host the relay (a
`--non-interactive` one-shot): there the model gets the question
block and the rules below. With the relay, the same rules still hold for a
parent model that answers its own relay card (a piped or marked `chi --attach`
on the parent): that answer is a parent agent's, checked by the parent and
again by the child.

When another agent (Claude Code, Codex, a script) runs chi with
`chi send --wait`, a question comes back to it as exit 3 and `chi answer`
answers it. Every question's options carry an **effect**, set by whoever asks:

- `answer`: a plain choice (the model's own questions, an untagged plugin or
  hook option);
- `deny`: Deny on an approval, Stop on the step-limit question or a plugin's
  stop option;
- `spend`: more time and tokens, no new permission (Continue on the step-limit
  question, cost-cap's and work-cap's Continue);
- `permit`: one tool call (an approval's "Allow once");
- `permit_wide`: more than one call (this session, this repo or directory,
  the rule).

One setting says which effects a parent may pick:

```yaml
guardrails:
  parent_answers: soft    # hard | standard | soft (the default)
```

- `hard`: `deny` and `answer` only. A parent can deny an approval
  (`--option Deny --text "why"`, `--text` alone or `--dismiss`), Stop a
  step-limit question and answer plain questions.
- `standard`: also `spend`: a parent may Continue a turn (or cost-cap's or work-cap's cap).
- `soft` (the default): also `permit`: `chi answer --option "Allow once"`
  goes through, picked by the option's scope, not its label.

A parent never picks `permit_wide`: the wider scopes stay with the web and the
terminal. An approval that doesn't offer "once" can't be allowed from a
parent, and neither can one whose offered scopes are missing or don't fit its
options: then only Deny goes. A refused pick exits 1 with what to do instead
(`only Allow once (guardrails.parent_answers: soft) can be given here: deny it
(--option Deny --text WHY), and tell your user`), never how to allow it. The
question block chi prints says what the parent may give: under `soft` an
approval's block lists the Allow once command next to the deny; under
`standard` and `hard` it says allowing is up to the user. An invalid value
warns and is `hard`.

#### A session's own level

A session may carry its own `parent_answers`, set when it is created (`chi
--parent-answers LEVEL`, `chi send --new --parent-answers LEVEL`) and kept by
its respawns, forks and continues; a `delegate` child starts with its parent's,
as it is then. It can only tighten: config.yml's value is the ceiling, and the
stricter of the two applies, in `chi answer`'s check (from the session file),
the worker's (from its session) and in what the question block offers. A refusal
then names it: `a parent agent may only stop this turn here (parent_answers:
hard (this session))`. A looser one is saved as given with a warning
(`soft is looser than config.yml's guardrails.parent_answers: standard;
standard applies`) and takes effect only if config.yml is loosened later. A
value that isn't a level reads as `hard`.

`/parent-answers` shows the level that applies, the session's own and
config.yml's; `/parent-answers LEVEL` sets the session's own, `/parent-answers
default` drops it (config.yml's applies). Anyone may tighten it, a parent too
(`chi send ID -m "/parent-answers hard"`). Loosening it (toward `soft`, or
`default`) is yours alone: the line must come from you at an attached
terminal or the web composer. chi refuses it (`loosening parent_answers is the
user's: …`) from `chi send` (a parent's or yours: the worker can't tell them
apart), from a piped or marked `chi --attach`, from `chi -p
--non-interactive`, from a delegate's follow-up and from a plugin; `chi answer`
has no command route. `--parent-answers` on `--attach`/`--resume` is ignored,
never sent as the command.

config.yml is read each time an answer is checked; a session's own value stays
as saved and binds whenever it is the stricter of the two. A session saved as
`standard` under a `hard` config.yml follows `hard`, and `standard` again once
config.yml is loosened. A `delegate` child keeps the value it started with,
whatever its parent changes later.

A parent agent on a real terminal (a PTY: tmux, a kitty window) with no agent
marker set looks like you, and can loosen it; so can one that edits a session
file (`<id>.json`, read again by the next worker that wakes for it). That is
not a security boundary either: config.yml still caps the result.

A setting form waits for a running turn to end, as `/toolkit`'s does: a
tightening typed while a child's question is pending applies after that turn,
and a parent may answer the question meanwhile under the level before it.

`soft` suits a capable parent model: it can let a child run one more command
it asked about, still with every guardrail rule in force. For a weak or
unknown parent model, set `standard` or `hard` (and see
[chi-nah](#an-external-guard-chi-nah) for a deterministic guard on the calls
themselves).

A child that has to work in another folder (`write-outside-repo`,
`git-outside-repo`) gets at most Allow once per call this way. Start it in that folder instead
(`chi send --new --dir PATH`), or have your user allow "rule … in this repo"
once on the web (it is stored for later sessions in that repo), or switch the
rules off: `guardrails: {disable: [write-outside-repo, git-outside-repo]}`.

Whatever the setting, a parent can't allow a call on chi's own files: a
`write`, `edit` or `execute` on the config dir (config.yml, installed bundles'
rules), the hooks dir or the approval store, by its rule (`chi-config`, `chi-home`,
`chi-shim`, `chi-hooks`, `shell-touches-chi`), its paths or its command. "Allow once" on a
config.yml rewrite would allow everything from then on, so those questions are
the user's alone (`user_only`): `chi answer` and the worker refuse the allow
with `only the user can allow it`. The same holds for the guardrails bundle's
other user-only rules (`chi-context-cmd`, `chi-broadcast`, `chi-send-edits`,
`prompt-memory-write`, `model-overlay-write`, and `chi-answer-piped` /
`chi-answer-http`, which answer a grandchild's question as the user,
`chi-command-http`, a session command or edit posted as if the user typed it,
`chi-schedule-if`, a schedule's condition the tick runs unattended,
`git-hooks-path-write`, a file written where git runs it), and core's
`bundle-secrets-shell` (a command naming a bundle's secrets),
`plugin-switch` (the agent's `plugin_reload`, below), `llm-context-wipe` (a plugin
that stops sending more than half of the conversation, below) and `llm-context-edit` (a plugin changing what the model
is sent of a user's message, below).

`child-boundary` isn't one of them: an ask before a delegate child acts outside
its folder follows the level, so a `soft` parent may give Allow once. If that
call names chi's own files, it is the user's as above.

A plugin's or a hook's question (`ask_user`) tags its options the same way
(`effects:`, see [Plugins](plugins.md)); an untagged one is a plain `answer`.

The guardrails settings (`enabled`, `mode`, `small_models`, `parent_answers`) are
read from config.yml only (a session's own `parent_answers` can only tighten it): they have no environment variable, and a worker
chi starts unsets every `SAMAGOTCHI_GUARDRAILS_*` it would inherit. What a
parent's environment does choose is the config dir: `XDG_CONFIG_HOME` picks
which config.yml chi reads, and a worker the parent starts or wakes (`chi
send` to a stopped session) reads the one the parent's `XDG_CONFIG_HOME`
points at (a relative one made absolute from the parent's directory). chi
doesn't record the config dir per session.

The worker checks it too. `chi answer` marks its answers as a parent's
(`client_id: "cli:answer"`), and the worker's Bridge refuses such a pick
beyond what the *worker's* config.yml permits (`403 parent_answer_refused`
with its `reason`; `chi answer` exits 1 with the line), checked against the
question pending at that moment. Answers from the web and an attached
terminal keep every option.

If `chi answer` reaches a worker that refuses its Bridge secret (`403
bridge_secret`), it prints a session-specific recovery message rather than
treating that as a refused answer: `"session ID's worker refused this chi's
request (it didn't name its secret): a chi web or terminal started before chi
was updated can't reach it; restart chi web, re-attach with chi --attach ID,
or restart the worker with chi sessions restart ID"`. `chi sessions restart
ID` can also recover when the worker cannot be asked, but only if disk shows
no running turn, pending question or approval, queued prompt, or running
background task; when one exists, stop it explicitly and then send a prompt.

A parent may also type its answer into chi itself: a piped `chi --attach ID`
or `printf '2\n' | chi -p …`. So chi treats an answer as a
parent's, held to the same setting, when its input isn't a terminal or an
agent marker is set: `CLAUDECODE` (Claude Code), `CODEX_THREAD_ID`
(Codex CLI), `VIBE_SESSION` (Mistral Vibe), `AI_AGENT`, or `SAMAGOTCHI_PARENT_SESSION`,
which chi's own `execute` and `task_create` export (the session's id) into the
commands they run. The markers survive a PTY wrapper (`script`, `expect`). A
person at a terminal with no marker keeps every scope. The same list names an
agent's `chi send` (`agent:claude`: [driver and
visitor](sub-agent.md#an-agents-messages-driver-and-visitor)), whose `/more yes`
goes in as `chi answer`'s.

This guards an honest but eager parent, not a hostile one: it is not a
security boundary. The worker's Bridge and the web's answer route on localhost
take an answer from any local process, which can leave the marker out (or
post through the web) and get every scope. In the same way a parent can
loosen a session's own level by posting `/parent-answers` with a forged
`tui:<pid>` or `web:<tab>` client id to the Bridge or the web's command route,
by editing the session file, or by running `chi --attach` on a PTY with the
markers cleared. chi's instructions for parents ([chi as a
sub-agent](sub-agent.md)) tell them to use `chi answer` only.

### Approvals from a surface without detail

A thin client that declares `reply_for` with `detail: false` (a voice Shortcut:
[thin-clients.md](thin-clients.md#replies-that-fit-the-surface)) is told an
approval, a spending question (a hook's: cost-cap, work-cap) or a question
with `user_only` options in words (`needs: "detail"`, no options), and
`POST …/answer` with that `reply_for` refuses such a question with 403
`needs_detail` (`ReplyFor#answers?`, told by the question's `kind`, never by
its `approval:` facts, which a relayed approval may have empty). The model's
own questions and the step-limit question stay answerable. Like `client_id`,
this is a convention for an honest client, not a barrier: the token can still
answer anything, and an answer without the field is the owner's.

## Who may run a session command

A message that is a session command (`/model x`, `!cmd`, `!rollback`) runs as the command only when a person sends
it: a web tab, an attached chi TUI, `chi send` (yours, or one a model runs from `execute`: the trust model above), a
session's own first prompt, and `chi answer`'s lines (`cli:answer`: a parent agent's `/more yes` and
`/parent-answers`), which may send any session command, with the same trust as `chi send`.
`!cmd` runs its shell line with no rule or ask (it is yours), so from anyone else it is refused: a delegating parent's
task or follow-up, a schedule's firing (both modes), a plugin's message, a context or task wake. Chi web's Bridge answers
`403 command_not_permitted` with one message, an input file's line shows as the command's error, and nothing runs.
Their `/word` line is plain text: the model reads it. `delegate`, `schedule_task` and `chi schedule add` refuse a task
or prompt that starts with `!` with the same message, so the model can rewrite it. A participant's command is refused
as before ([their boundary](#a-participants-pair-boundary)). A message that names no sender (an input file from an
older chi, a Bridge `POST /turn` without `client_id`) is nobody's: its `/word` line is text, its `!` line refused
(`ClientId::NONE` is never the owner's). The rule is `CommandIntake` (`lib/samagotchi/command_intake.rb`, on
`ClientId.owner?`), asked by `Bridge#handle_post_turn`, `WorkerInbound#queue_as_command` and `Bridge#handle_command`
(`POST /command`, a UI's or a card's explicit command line): that route must name its sender (without `client_id` 400
`missing_client_id`), and from any other sender (a participant, a delegate, a plugin, an unknown id) it answers 403
`command_not_permitted` (`CommandIntake::COMMAND_REFUSED`; a `!` line's is `REFUSED`) and runs nothing.
`switch:NAME` is one of those senders: the worker runs the agent's approved plugin switch under that id itself (the
next section), and a post naming itself so gets the 403.

## The agent's plugin switch: `plugin-switch`

The agent's `plugin_reload` tool ([plugins.md](plugins.md#loading-and-when-it-fails)) asks before every switch, new
version, `back`, `to` and `out` alike, through the approval card with rule `plugin-switch` (source `chi`, decided by
core, `Allow once` or `Deny`, a fresh ask every time: no grant answers it). It asks with guardrails off too: the seat
(`Plugin::AgentSwitch`) calls `GuardrailWiring#request_approval` itself. The rule is user-only
(`Verdict::PROTECTED_RULES`: a parent's `chi answer` is refused) and never System 1's (`SelfProtect::NEVER_AUTO`); a
participant's turn, a delegate session and a one-turn run have no switch at all. This approval is the accident guard
every tool approval is, on a trusted model: it shows you the facts (the hash, the files, where they came from, the
name's data and secrets) before code you didn't type runs in chi with your rights, and it is no new boundary. An agent
could reach the same rights in other ways your rules don't stop (`chi bundle install --dev` and a restart, a shell
line that edits an installed plugin). One accident rule is new beside it: `chi-command-http` (the guardrails
bundle) asks the user before a shell line posts to a session's `/command`, `/turn` or `/ask` route (a `/reload` line
there runs as a person's; the rule is a pattern, so it holds accidents, not a determined agent).

## What the model is sent: `llm-context-wipe` and `llm-context-edit`

### The agent's forget never asks

Under the `forget` layer the agent's `forget_outputs` forgets its own outputs, whole steps and old answers without a
card, however much it forgets, in every session: yours, one another agent or a schedule started, a delegate's, a
one-turn run (docs/internals/llm-context-forget.md). It covers only the model's own work, never a message of yours, a
participant's or a peer's, your answer to its question (`ask_user_question`), or the newest answer. You see its row in the conversation, and `/edits restore ID` brings
the text back. The tool itself is a normal tool: a `config.yml` rule by its name (`forget_outputs`) adds an ask or a
deny as for any tool.

A participant's turn can't use the tool at all, for a small forget either, in every guardrails mode: it is one of the
tools [the pair boundary](#a-participants-pair-boundary) denies.

### A plugin's edits

A plugin's `ctx.conversation` ([plugins.md](plugins.md#editing-what-the-model-is-sent-ctxconversation)) drops and
replaces without a card, except two cases:

- `llm-context-edit`: a change to an entry that is not the model's (the user's message, a participant's, a note).
- `llm-context-wipe`: a batch with which the turn's plugin edits would stop sending more than half of what the model would
  be sent now without them (a fixed bound, no setting). All plugins' edits of the turn count together, across a
  step-limit Continue too. What the agent forgot itself counts on neither side, also
  while the forget still waits to reach the prompt (`llm_context.apply`).

The card (source `chi`, decided by core, `Allow once` or `Deny`, a fresh ask every time) names the bundle and says what
the edit covers, from which turns, its note, and the cost ("Frees about 118k tokens. The next request reads what comes
after the first change again (about 74k tokens, ≈$0.37)."). The seat (`LLMContextBatch::Guard`, `Engine#edit_guard`)
calls `GuardrailWiring#request_approval` itself, as `plugin-switch` does. Both rules are user-only
(`Verdict::PROTECTED_RULES`) and never System 1's (`SelfProtect::NEVER_AUTO`). After a Deny nothing is changed and the
plugin's call returns its refs refused with the deny's words then "Nothing was changed.". Where nobody can be asked (a
delegate's session, a one-turn run) the edit is refused; in a participant's turn a plugin edits nothing at all.

## Protected paths

Built in, for a call whose [targets](plugins.md#guardrails) say it writes
its paths: `write`, `edit`, `memory_write`, and a plugin tool's `targets:`
with `writes: true` (symlinks resolved; see
[How paths resolve](#how-paths-resolve)):

- deny: the approval store's dir, installed bundles (`memories/.bundles/`),
  [attached context](context.md) sources (`<state dir>/context/`: a
  source's command runs later, outside the gate; `chi context` changes them),
  a peer's [mailbox](peers.md) (`<state dir>/mailbox/`: chi's own tools never
  write a peer's messages or pairing, `chi-mailbox`; `chi peer` does),
  [System 1's saved runs](system-one.md) (`<state dir>/system_one/`)
  and the [schedules](scheduling.md) file (`<state dir>/schedules.json`,
  `chi-schedules`: a schedule's prompt and its [condition](scheduling.md#conditions---if)
  run unattended, the condition outside the guardrails; `chi schedule` changes it);
- ask (once or for the session): `config.yml`, `home.json` (the [chi home](configuration.md#the-chi-home): the Ruby every chi launch boots), the chi shim (`$XDG_STATE_HOME/samagotchi/bin/chi`, the `chi` every tool runs: `chi-shim`) and the plain hooks dir.

`execute` can still reach them; the guardrails bundle asks about shell
commands that name them.

A bundle's secrets ([`ctx.secrets`](plugins.md#secrets-ctxsecrets):
`<state dir>/plugins/<bundle>/secrets/`) are kept from chi's model whatever
the call does, reads too:

- deny (`bundle-secrets`): `read`, `write`, `edit` and a plugin tool's
  `targets:` paths there (symlinks resolved);
- ask, once, the user only (`bundle-secrets-shell`, a protected rule): an
  `execute` or `task_create` command that names the folder
  (`…/samagotchi/plugins/<bundle or a glob>/secrets`, or this state dir's
  path spelled out), `ls` and `cat` included.

It is an accident guard, not a sandbox: a command that doesn't name the
folder (one that `cd`s there first, a variable, a script) still reads it.

## A delegate child's boundary

Built in, for [delegate](sessions.md#delegating) children only, in every
mode (also with `guardrails.enabled: false`) and without the guardrails
bundle: a child asks before it changes anything outside its folder, the work
tree top of the folder it was started in (a worktree from `delegate cwd:`,
else the parent's checkout). Rule `child-boundary`, source `core`; it asks when

- a call whose [targets](plugins.md#guardrails) say it writes its paths —
  `write`, `edit`, and a plugin tool's `targets:` with `writes: true` —
  names a path outside it (tmp dirs and memory files don't count);
- a shell call runs mutating git in another dir (`git -C`, `cd`, `GIT_DIR`:
  what `git: outside_repo` matches), or a command that isn't read-only starts
  outside it (its `cwd:`) or names a path in the repository's other checkouts
  (the main one and sibling worktrees, read from
  `<common git dir>/worktrees/*/gitdir`) or in its common git dir. A shell
  call is `execute`, `task_create`, or a plugin call whose `targets:` carry a
  `command:`;
- a shell call runs git that changes what every checkout shares, even from its
  own worktree: a `git config` write (not `--get`, `--list`, `--worktree`),
  `update-ref`, `worktree add|remove|move|prune`, `stash drop|clear|pop`,
  creating or deleting a tag, and deleting, forcing or overwriting a branch
  other than its own;

Read-only commands (`git -C ../app log`, `cat ../app/x`) and paths elsewhere
(`/usr/bin`, `~/.gem`) never ask, nor does a read-only command that writes only
into a tmp dir (`/tmp`, `/var/tmp`, `$TMPDIR`): its `>` / `>>` targets, `cp`'s
destination (the last argument, or `-t` / `--target-directory`) and `tee`'s
files, resolved against its `cwd:` and any `cd` or `pushd` before them, as in
`sqlite3 -readonly -safe ../app/x.db "select 1" > /tmp/rows` or
`cp ../app/x.db /tmp/x.db`. A target that links back out of the tmp dir (a
symlink, a dangling one, a file with another hard link), `cp -l`/`-s`, `mv`,
`&>`, `>|` and `>&file` still ask, as does a target with a `$` or `~` (the
call's `env:` may set it), a `popd`, and a `cd`/`pushd` that isn't one existing
dir spelt `/…`, `.` or `..` joined by `&&` only (it may fail or be skipped and
leave the shell elsewhere); so does every tmp write when the
child's folder is itself in that tmp dir. A `task_create` call's paths resolve under chi's env and
under its own `env:` (its `$TMPDIR`, `$HOME`, `GIT_DIR`, …): either one naming another checkout asks. An `env:` that
redefines the shell (`BASH_ENV`, `BASH_FUNC_cat%%`, `CDPATH`, …, as under `skip_read_only` below) always asks, even
for `cat a.txt` in the child's own folder: what it runs is in no word of the command. The answer is once or for the child's
session only: a repo or rule answer would hold in every worktree, for every
child, so a stored repo or rule approval doesn't let it through either (`ApprovalUse::SESSION_ONLY_RULES`). Its
ask goes before the rules, so with the guardrails bundle in strict mode the
card still names `child-boundary`. The parent (never a delegate), forks and
ordinary sessions don't get it. Like the rules it reads command text: a
`sh -c` body, a script or `$(…)` isn't looked into.

## A participant's turn without a current invite

chi runs no read-only turn: no turn an older chi ran read-only may run with tool rights here. The worker refuses a
participant's turn whose invite is an older chi's (a grant or `participants.json` entry whose role isn't
`participant`), a Verify fresh child saved for a read-only turn, a participant with no invite at all, and a participant's turn in the owner's
own Verify fresh child (the parent's participants are the parent's), before it starts; one function decides it for the
worker and the guardrails alike (`ParticipantTurnMode`)
([participants](internals/participants.md#turns)). Should such a turn start anyway, its seat in
`GuardrailWiring#checks` is `Guardrails::ParticipantRefusal` (rule `participant-refused`, source `core`): every call
is denied, nobody is asked, in every mode and with `guardrails.enabled: false`.

## A participant's pair boundary

A participant's turn acts with the session's tools under the owner's
guardrails, as the owner's own turns do: the rules and the protected paths
apply, and an ask goes to the owner. Of the owner's stored approvals only this
session's own ("Allow … for the session") answer its asks
(`Guardrails::ApprovalUse`): a call the owner allowed in this repo or for a
rule asks the owner again, on a card.
Every invite (role `participant`) runs pair turns; the turn's mode is decided once at its
start (`ParticipantTurnMode` via `GuardrailWiring#participant_turn_mode`, into the turn's
`TurnContext#participant_mode`), and it runs only on a worker that names the
`pair_turns` feature.

`Guardrails::PairBoundary` (rule `pair-boundary`, source `core`) sits in the
participant boundary's seat in `GuardrailWiring#checks`, in every mode (also with
`guardrails.enabled: false`), and **denies, never asks**, each with its own
message:

- secrets, read or written: `ReviewPaths`' denylist (chi's state and
  config dirs, so `grants.json`, the web token and every `participants.json`;
  `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.config/gh`, `~/.config/fish`,
  `~/.config/git`, `~/Library/LaunchAgents`, `~/.local/bin`; the home's shell
  startup files, histories, `.gitconfig`, `.netrc`, `.npmrc`, `.pypirc`, `.claude.json`;
  the project's secret files, any config under `.git`) on every file tool's
  path (`read`, `write`, `edit`, a plugin's `targets:` paths) and on the paths
  a command names (`execute`, and any call whose targets carry a command),
  each word resolved as `touches: chi_dirs` resolves it; a glob that matches a
  secret or whose fixed part leads into a denied folder (`~/.ss?/id_*`,
  `~/.config/*/config.yml`, `.en?`), a `$var` word whose fixed part does
  (`~/.ss${d}h`), with a leading `~`, `$HOME`, XDG dir (its default when
  unset) or `$TMPDIR` expanded (`ls $XDG_CONFIG_HOME/samago*`); after `$TMPDIR`
  the fixed part counts only inside a denied folder, not as the start of one's
  name (an isolated run's state dir is in tmp: `ls $TMPDIR/*` isn't denied);
  and a text match for the rest. A prefix that comes through a
  variable (`x=~/.s; cat ${x}sh/config`) isn't followed: such a command isn't
  denied, it asks (its `$var` word and the assignment's path place it outside
  the project);
- sweeping a folder that holds secrets: `find`, `tar`, `cp`, `rsync`, `scp`,
  `zip`, `ditto`, `grep`/`rg`/`ag` and the like given home or any folder above
  a denied one, and linking to one (`ln -s ~/.config g`, `ln -s ../.. up`);
- the environment, the keychain and stored credentials: `env` or `printenv`
  alone, `set`, `export`, `declare` or `typeset` that list, `launchctl
  getenv`, `ps e`/`ps -E`, `security`, `/proc/*/environ`, and the commands
  that print a credential (`gh auth token`, `git credential fill` and the
  `git credential-*`/`docker-credential-*` helpers, `gcloud … print-access-token`,
  `op`, `aws configure get`/`export-credentials`, `az account
  get-access-token`, `heroku auth:token`, `kubectl config view --raw`;
  `PairCommand::CREDENTIAL_PRINTERS`). On top of it, a pair turn's `execute` runs
  without every variable whose name matches `KEY|TOKEN|SECRET|PASS|CREDENTIAL|AUTH`
  (`PairBoundary::SECRET_ENV_NAME`, case-insensitive) and without the session's
  project env ([Project env](sessions.md#project-env)); a command that runs
  `mise` or `direnv` asks the owner (`ENV_LOADER`: they load the project's env
  files, and `.envrc`, `mise.local.toml` and its kin are secrets like `.env`),
  and so does a write (by a file tool or a command) to mise's config, its
  `.tool-versions` included (`MISE_CONFIG`: the owner's next worker start runs
  its `[env]` and installs what it pins; a command asks when a part of it that
  names one may write: `rm`, `mv`, `find … -delete` and `find … | xargs rm`
  do, a read-only part such as `find . -name mise.toml && make` doesn't, the
  list split at `;`, `&&`, `||` and newlines outside `( … )`; mise's own
  writes, `mise use`/`mise set`, ask as runs of mise; a config that changes
  without being named, by `git checkout`, `git stash pop`, `tar x`, `patch` or
  `cp -r dir/. .`, isn't asked about: the owner's next restart runs it);
  and a command still
  running at the limit is killed, never handed over as a background task;
- git config writes, whatever the key (any may make git run a command later
  in the owner's name: hooks, `core.fsmonitor`, a filter, diff or merge
  driver, a credential or gpg helper, `hook.<name>.command`, an include): a
  pair turn's `git config` only reads, parsed strictly
  (`PairCommand#git_config_read?`: `--get`, `--get-all`, `--get-regexp`,
  `--get-urlmatch`, `--get-color(bool)`, `-l`/`--list`, `get`, `list` or a lone
  key, with `--show-origin`, `--show-scope`, `--name-only`, `-z`, `--type=…`,
  `--default`, `--file F` and the like, every word accounted for; any other
  option, an abbreviation git would take (`--glob`, `--comm`), a short form
  (`-t`) or a word too many is a write). Denied too: `git -c`, `--config-env`,
  a clone's, init's or submodule's `-c`/`--config`, an assignment of
  `GIT_CONFIG_*` or `GIT_TEMPLATE_DIR`, `git` under an alias, `git config` after
  `xargs` or in `find -exec`, and an interpreter's script naming `git config`
  or `git -c`, behind any of git's own options (`--attr-source X`,
  `--shallow-file X`; one chi doesn't know is read both with and without the
  next word as its value, `PairCommand.git_command_starts`), and by a
  builtin's dashed name (`git-config`, `…/git-core/git-submodule foreach`:
  judged as `git config`, `git submodule`). A command git runs now from its text (`git submodule foreach`,
  `rebase --exec`, `bisect run`, a `filter-branch` filter, `--upload-pack`,
  `--receive-pack`, `--extcmd`, an `ext::` URL) is read as a command of its
  own and asks as an outside write. A `.gitattributes` write isn't asked
  about: it only selects a driver, and defining one is what's denied;
  and writing git's hooks: a `write` or `edit` of a path in a `.git/hooks`
  folder, a submodule's `.git/modules/<name>/hooks` and the folder
  `core.hooksPath` names too (as given or as it resolves), or a command whose part that names one isn't read-only
  (`printf … > .git/hooks/pre-commit`, `cp x .git/hooks/`), and installing
  them: `git init`/`clone --template`, and the hook installers
  (`PairCommand::HOOK_INSTALLERS`: `pre-commit install`, `husky`, `lefthook
  install`, `simple-git-hooks`, `overcommit --install`);
- running chi, by any wrapper (`bin/chi`, `bundle exec chi`, `ruby … bin/chi`,
  `env … chi`, `watch`, `npx`, `sh -c 'chi …'`, `$(chi …)`), in an assignment's
  value or an alias, a function, after `-exec`/`-c`/`-e`, but `chi --version` and
  `chi --help`: its commands act in the owner's name (shares, caps, sends,
  answers, sessions);
- calling chi web on this machine: a command whose text names a loopback name
  (`localhost` and its subdomains, `127.x`, `0.0.0.0`, `[::1]`, `::ffff:127.x`,
  `0:PORT`) or this machine's host name together with chi web's port (the one
  the running chi web recorded in `web.json`, config's `web.port`, 4567), by
  `curl`, `wget`, `nc`, `/dev/tcp`, a script's URL or anything else
  (`PairBoundary::CHI_WEB`): defense in depth, as a LAN chi web asks loopback
  for the token too, and a loopback-only one still takes it as the owner. A
  Bridge answers only with its secret, which sits in chi's state dir;
- opening a URL or a file in the owner's apps (`open`, `xdg-open`, `gio open`,
  a browser, `osascript`'s `open location`, a script's `webbrowser`) and
  listening on a port (`nc -l`, `socat …LISTEN`, `python -m http.server`,
  `ruby -run -e httpd`, `php -S`, a static server, a script's `listen(`/
  `HTTPServer`/`createServer`): the owner's browser sends its cookies (chi
  web's on 127.0.0.1 or the LAN address, kept for every port) to the page
  it opens (`PairBoundary::OPENER`, `PairBoundary::LISTENER`). The list
  names generic servers only: a project's dev server (`npm run dev`, `npx
  vite`, `bundle exec rails server`) runs and listens until the execute's
  limit kills it (above);
- a program whose name the shell expands: a `$var`, a `$(…)` or a glob in a
  command's name (`bin/ch? …`, `e=ch; ${e}i …`, `$CMD x`), whatever it would
  turn out to be (`PairBoundary::VERB`);
- leaving something running: `&` at a command's end, `nohup`, `setsid`,
  `disown`, `screen -d…`, `tmux new -d`, and scheduling it: `crontab`, `at`,
  `batch`;
- owner-voiced tools, which act in the owner's name beyond the turn:
  `delegate` and any `delegate_*` tool, `register_reminder`,
  `cancel_reminder`, `schedule_task`, `cancel_schedule`
  (a durable schedule outlives the session and fires on this machine),
  `send_note`, `ask_session`, `forward`, `forget_outputs`, `task_create`,
  `task_stop`, `find_tools` (it loads tools into the session), `objectives`
  (a move on the owner's list), and
  `memory_write` (a memory reaches the owner's later sessions); the tools
  that read the owner's background tasks and their output, `task_wait`,
  `task_get`, `task_list` (a pair turn starts none); and the ones that read
  the owner's other sessions, reminders and schedules and the session's
  attached context: `list_sessions`, `list_projects`, `project_memory`, `list_reminders`, `list_schedules`,
  `context_read`. Every built-in tool has its place in
  `PairBoundary::TOOL_CLASSES` (a spec fails on one that hasn't);
- a plugin tool its bundle gave a bundle privilege
  `privilege: "<bundle>.<action>"` (`PairBoundary::BUNDLE_OWNER`,
  [plugins](plugins.md#privilege-a-bundle-privilege)), by its name or through `call_tool`, before any
  check or ask; any other plugin's or an MCP server's tool goes on to the path and command checks;
- `ask_user_question`, with the advice to ask in the reply: nobody on the
  participant's side answers a card.

A script a command hands on is read too (`Guardrails::PairCommand`): one a
shell runs (`sh -c`, `eval`, a heredoc or here-string) as a command of its
own, one another interpreter runs (`ruby -e`, `python - <<EOF`) by its text
(chi, secrets, the environment, detaching). So is a command handed through a
variable a program runs through a shell (`PairCommand::COMMAND_ENV`:
`GIT_EDITOR`, `GIT_SEQUENCE_EDITOR`, `EDITOR`, `VISUAL`, `GIT_EXTERNAL_DIFF`,
`GIT_SSH_COMMAND`, `GIT_SSH`, `GIT_PROXY_COMMAND`, `GIT_PAGER`, `PAGER`,
`MANPAGER`, `GIT_ASKPASS`, `SSH_ASKPASS`, bash's `PROMPT_COMMAND`), as a prefix,
`env`'s or `export`'s: read as `sh -c` would run it, for the refusals and for
an outside write. An assigned value that keeps a `$(…)`, `${ …; }` or backticks
as text (`PS4='$(…)' bash -x`, `PS0`, `PS1`, `$'\x24(…)'`: the shell expands it
later), a prefix's, a bare assignment's or `export`'s (not `grep 'X=$(…)'`), is
refused for what its `$(…)` runs (`PS4='$(git config …)'`), and otherwise the
owner approves it (`PairBoundary::NET`: `CFLAGS='$(BASE)' make`).
The program is found behind the wrappers (`env`, `sudo`, `timeout`, `xargs`,
`nice`, `exec`, `command`, `builtin`, `xcrun`, `arch`, `script`'s file, `npx`,
`bunx`, `uvx`, and two-word ones: `uv`/`poetry`/`pdm`/`hatch`/`pipx run`,
`pnpm`/`yarn exec`/`dlx`, `npm exec`/`x`, `bun x`, `mise exec`/`x`) and their
value options (`env -u X`, `sudo -u root`, `timeout -s KILL 5`; `xcrun -r`,
`sudo -n` are flags). A command line a program takes as text is read as a
command: `env -S S` (`-vS S` too), `script -c S`, `npx`/`npm exec -c S`
(`--call`), `rsync -e S` (`--rsh`), ssh's (scp's, sftp's) `-o ProxyCommand=S`
(`LocalCommand`, `KnownHostsCommand`: they run here), `hyperfine`'s arguments,
`parallel`'s and `watch`'s. And as a net for a runner no list knows, any word
but the program's (a wrapper's option value too) that names git is read as git
from there, one naming chi before a chi command counts (`chronic chi share x`;
not `cp bin/chi /tmp/x`), and a command line starting with git or chi is read
as a command (`some-runner 'git config k v'`): a hit asks the owner
(`PairBoundary::NET`), it doesn't refuse, since chi can't tell whether that
word runs (`gh pr create --title 'git config fix'` asks too). A read stays a
read, and a command that only reads (`rg 'git config'`) isn't netted. A heredoc written as data (`cat`,
`tee`, `git commit -F -`) is not looked into: where it goes is checked. A
command the checks can't read is refused, never let through on a text match.
A program is told by its name in any case, on every disk (`GIT config`, `Chi
share`, `/bin/SH -c`, `NOHUP`: a disk that folds case, macOS's default, runs
them as git, chi, sh, nohup; `ShellLex.program_name`), and so is chi or git
config in a script's text.

It asks the owner, fresh and once, before a call of a plugin tool not carrying a bundle `privilege:`, or of an MCP tool, whose `targets:` name no command or path
(`PairBoundary::UNTARGETED`: a browser
MCP's navigate, say), since nothing here can tell what it reaches.

And it **asks the owner** before a `write` or `edit` that may land outside the
session's project root, and before a command that may write there, every time:
the ask is fresh (`Verdict#fresh_ask`: no stored approval answers it, and no
rule lowers it), so it comes even in auto mode. A command fails closed
(`PairCommand#outside_writes?`): it runs unasked only when it

- only reads (`ReadOnlyShell.read_only?`, wherever it reads), or
- only reads but for writes it can name (a `>`/`>>` target, `cp`'s
  destination, `tee`'s files) into the project or a tmp dir
  (`ReadOnlyShell.read_only_but_writes?`), or
- stays inside the project: every part of it runs in the project, and every
  path it names lands in the project or a tmp dir, an option's or an
  assignment's value (`of=`, `--output=`, `GIT_DIR=`), a glob's fixed part
  (`~/oth*`), `git -C`'s folder and the paths in a script it hands on (`sh -c`
  read as a command, `python -c`/`ruby -e`/a heredoc by the paths in its text)
  among them. The program's own word doesn't count (`/usr/bin/sed`), nor does
  `PATH=…`, nor a message's heredoc (`git commit -m "$(cat <<'EOF' … EOF)"`);
  and it runs no program that writes to its own place outside with no word
  naming it (`Guardrails::ImplicitWriters`, examples rather than a closed
  set: `npm`/`pnpm`/`bun`/`deno` global in any spelling (`-g`, `--global=true`,
  `--location global`, `npm_config_global=true`), `npm`/`yarn`/`bun link`,
  `npm config set`/`login` (`~/.npmrc`), `yarn global`, `pip install`/`pip
  config` by any interpreter (`python3.12 -m pip`, `pypy3 -mpip`; with or
  without `--user`: its site-packages is wherever its Python is; a project
  venv's `.venv/bin/pip` and `-t`/`--target`/`--prefix` don't count), `uv pip
  install --system`, `gem install`, `bundle config set` without `--local`,
  `brew` but its reading verbs, `defaults write`, `cargo install`, `go
  install`/`go env -w`, `pipx`, `uv tool`/`uv python install`, `dotnet tool
  install -g`, `corepack enable`, `rustup`/`pyenv`/`rbenv`/`asdf`/`volta`/`nvm`
  installs and globals, `code --install-extension`, `gh auth`/`config
  set`/`extension install`, `launchctl` but its reading verbs, `git maintenance register`/`start`, `git
  lfs install`/`update` (git's words from its subcommand on: not `git add
  maintenance start`), `scalar register`/`clone`; a project
  install such as `npm install` or `bundle install` and build caches don't
  count), and no shell or interpreter that reads its script from stdin: one
  on the receiving end of a pipe whatever its options (`… | sh`, `| bash -x`,
  `| sh -e`, `| python3 -c 'exec(input())'`), `< file`, `bash -s`, `python3 -`,
  or with no script at all: chi can't see that script. A shell's `-e`, `-x`
  and `-o …` are flags, only `-c` (or a cluster holding it, `-ec`, `-cx`)
  hands it a script: the first word after its options (`sh -c -- S`, `bash -c
  -x S`), and fish's `--command S` (`--command=S`) or `-C`/`--init-command S`,
  a command it runs first (also attached, `-C'S'`, in a cluster, `-lC S`, and
  by a prefix fish takes, `--comm`, `--init`); an interpreter's own code flag does (`python -c`, `ruby -e`,
  `node -e`/`-p`/`--eval=`, `perl -e`/`-E`, `php -r`/`-B`/`-R`/`-E`, `jruby`/`raku`/`julia -e`), alone or in a cluster
  (`ruby -we`, `perl -le`, `node -pe`, `python3 -Ic`, `python3 -c'…'`;
  `PairCommand.cluster_code_at`: a letter that takes the rest of the word,
  `ruby -rset`, holds no code). A script file it names (`sh
  run.sh`, `ruby x.rb`) is not read.

  Accepted gaps (an accident guard for a trusted team): a script file the turn
  wrote and then runs; inline scripts read only by their text for paths
  (`find … -exec sh -c '…'`, `flock … sh -c`, `awk 'BEGIN{system(…)}'`,
  `deno eval`); a `GIT_CONFIG_*` or a `COMMAND_ENV` variable set by `printf -v`
  or `read` and exported (`printf -v GIT_PAGER …; export GIT_PAGER; git log`);
  a variable outside `COMMAND_ENV` whose value a program runs (`LESSOPEN`,
  `BROWSER`, a tool's own `*_EDITOR`; `GIT_EXEC_PATH` runs only a file the
  turn wrote); an interpreter no list names (as `awk`); `npx -y`,
  `npm exec`, `pnpm dlx`, `uvx`: they fetch into a cache, which doesn't count,
  and run the package (judged as the program) as in-project work; a wrapper's
  value option no list names (`uv run --with x git …` reads `x` as the program;
  the net still reads the git or chi after it).

Anything else asks: `rm -rf ~/x`, `sed -i … ~/x`, `curl -o ~/x`, `dd of=~/x`,
`touch`/`mkdir` outside, `perl -pi … ~/x`, `cd .. && make`, `cd && make`, and
whatever the checks can't place: a `$var` (`rm -rf $DIR`, `> "$OUT"`), a `$(…)`,
`xargs`, a `cd $X`. A path "lands" in the project or a tmp dir every way it
resolves ([How paths resolve](#how-paths-resolve)) and never through a dangling
symlink or onto a file with another hard link (`Outside.inside?`,
`Outside.tmp_write?`, the child boundary's tmp rule): the tmp dirs are
`Dir.tmpdir`, `/tmp` and `/var/tmp`, except the one the project itself is in.
`/dev/null` and the like neither ask nor deny. A script file's body (`ruby
x.rb`, `make`, `sh ./run.sh`) isn't read: it runs as in-project work.
A command that makes a link asks too, wherever it points (`ln`, `link`, `cp
-s`/`-l`, `sh -c 'ln …'`, an interpreter's `symlink`/`link(`): a path through
a link the same command makes is judged before the link exists, so `ln -s ..
up && cat up/…` can't be read for what it reaches.
A session whose folder is the home folder or above it has no project to
keep the turn in (`ReviewPaths.home_root?`): every
write there asks.

A participant's ask names them on the owner's card ("Sam's turn asks: approve
tool call?", `approval.author`/`author_name`, `approval.asked_by`, the same
line in the plain question: `Approval::ASKED_BY`) and offers **Allow once**
only: no session, repo or rule approval is made from a participant's call.
System 1 never judges it, and `chi guardrails replay` skips it. A pair turn
stops before its next generation once the participant passed their spending
cap or their link was revoked or expired
([participants](internals/participants.md#limits-and-the-cap)).

The trust model is a team's (everyone invited is trusted): the boundary is an
**accident guard** for secrets and the owner's voice, not containment of a
hostile participant. A participant's turn can still reach, through
the owner's rules: `web_fetch` (an open egress path: what the turn can read it
can send out in a URL), plugin and MCP tools, `memory_read` and `context_read`,
`list_sessions` (the owner's other sessions' titles), chi web by a name the
check doesn't know (a DNS name or a decimal address for 127.0.0.1, a port
forward, a port spelt in a variable), where a LAN chi web still takes a
token-less loopback request as the owner's, and anything a script
does that the command checks don't read (a script file's body, an interpreter's
`-e` code). Share a working session only with people you would let type in it.

## A Verify fresh child's boundary

A [Verify fresh](internals/participants.md#what-a-participant-sees) child (a
delegate child chi web starts for an unclear verdict) runs a participant's
check under **the boundary that participant has in the parent**. A verdict a
participant recorded is always checked again as them, even when the owner
clicks (the claim is their text; their link must still be live), so it never
runs with the owner's rules or System 1's auto-allows. The mode is saved on the
child at its start (`verify_fresh.mode`: `pair`, every live grant's); a child an
older chi saved `review` is refused, never run.
`GuardrailWiring#begin_turn` reads the saved mode and never looks it up again,
and every turn of the child carries the participant as its author, whoever
started it, so the boundary can't fall away for a turn the owner typed into it
or for an author lookup that finds nobody (the child has no
`participants.json`; revoke and cap read the parent's). It fails closed: a
`verify_fresh` field that doesn't read is a participant nobody has, whose turns
are refused. `ChildBoundary` applies on top, as for every
delegate child, and its asks go to the owner (once only, as a participant's
do; System 1 skips them). The owner's own fresh child is an ordinary delegate
child: the owner's turns, `ChildBoundary`.

## Rules in config.yml

```yaml
guardrails:
  enabled: true              # false: no rules, and hooks' asks are dropped (a deny still applies); config.yml only
  mode: auto                 # or strict: also the rules tagged modes: [strict]; config.yml only
  rules:
    - id: git-push
      tool: shell            # shell calls, including plugin targets with command:; or a name, glob or list
      command: '\bgit\s+push\b'   # Ruby regex on the command (data heredoc bodies left out)
      verdict: ask           # ask | deny
      reason: git push publishes commits
      scopes: [once, session, repo]   # optional; default all four
    - id: write-outside-repo
      tool: [write, edit]
      path: outside_repo     # or git_hooks, or a glob: "**/.git/hooks/**", "/etc/**", "config/*.yml"
      verdict: ask
      reason: writes outside this session's repo
    - id: git-outside-repo
      tool: shell
      git: outside_repo      # a shell call runs commit/add/reset/… in another checkout
      verdict: ask
      scopes: [once, session, rule]
```

A rule gives at least one of `tool`, `command`, `path`, `git`, `touches`, `rm` and `memory`.

`command:` reads the command without the body of a heredoc its command
only reads as data: `cat` or `tee` to stdout, `git commit`/`git tag` with
`-F -`/`--file -`, `gh pr|issue`/`gh release` with `--body-file -`/
`--notes-file -`, and a `"$(cat <<'EOF' … EOF)"` given to `-m`, `--body`
or another message option. Each counts only when its command ends at a
newline, `;`, `&&` or `||` and sits outside any `( … )` or `{ … }` group;
the `<<TAG` word and the terminator line stay in the text, so a rule on
`<<` or on what follows the terminator still matches. A heredoc fed to
anything else (`bash`, an interpreter, `ssh`, a wrapper), an unquoted one
whose body holds `$(…)` or backticks, a piped one, a file-writing
`cat`/`tee` (a `>&2` or `>&-` writes no file; `>& file` does), a
here-string and an unterminated heredoc all stay in it, and so does every
`cat`/`tee` body after an `exec` that sent the shell's output to a file
(`exec >r.sh; cat <<E`, `exec 3>r.sh; cat <<E >&3`). Approvals, the
approval question and hooks see the whole command.

`memory: remove` matches a `memory_write` with `remove: true` (it moves a
memory into the bundle trash). Nothing else asks about it: a memory's file is
never outside the repo (below), so without such a rule any session, a delegate
child included, removes a memory unasked. `memory: overlay` matches a
`memory_write` of a model overlay (`current_model_only: true`). `memory:
prompt` matches a `memory_write`, `write` or `edit` of a memory file that
reaches the system prompt (`identity.md`, `model_notes_*.md` and their
overlays) right in a memories folder (the system scope's or a project's),
resolved: symlinks, `..` and the case the disk has; the name in any case.

`rm: outside_tmp` (shell tools) matches a command whose `rm -r -f` reaches
outside the tmp folders (`$TMPDIR`, `/tmp`, `/var/tmp`): every such `rm` in a
chain must name only paths inside one, resolved like `touches` (so
`/tmp/../etc` and a link from `/tmp` to `/` are outside). The tmp folder
itself, a glob (`/tmp/*`), a `$VAR` other than `$HOME`/`$TMPDIR`, an `rm`
behind `sudo`/`xargs`/`sh -c` or in `$(…)`, and the tmp folder the session's
repo is in count as outside.

`touches: chi_dirs` (shell tools) matches a command that names a path in chi's
own folders: the config folder (`config.yml`, `memories/`), the hooks folder,
the approval store, attached context, System 1's saved runs, installed bundles (`memories/.bundles`), the session repo's
git hooks or any `.git/hooks` (a submodule's `.git/modules/<name>/hooks` too) outside a tmp folder.
The session repo's git hooks are two folders when `core.hooksPath` is set, in
the repo's or your global git config: the one it names, and the repo's own
`hooks` in its git dir. The own one counts although git passes it over: a
`core.hooksPath` script may call it, and it runs again once the setting is
gone. A `core.hooksPath` that is no folder (`/dev/null`) or that holds the
whole work tree (an empty value, `.`) doesn't count.
Each word is read as a path against the folder the command is in by then
(`cd`, `pushd`/`popd` and `( … )` followed), with `~`, `$HOME` and
`$XDG_CONFIG_HOME`/`$XDG_STATE_HOME` expanded and symlinks resolved. So
`/tmp/x/config/samagotchi/config.yml` and chi's own source
(`lib/samagotchi/hooks/…`) don't match. A word it can't resolve (another
`$VAR`, `$(…)`, a glob, a relative path after `cd $X`) or one that reads as a
script (`sh -c '…'`, `ruby -e '…'`) is matched as text instead (`.config/samagotchi`,
`samagotchi/config.yml`, `samagotchi/hooks`, `samagotchi/guardrails`,
`memories/.bundles`, `.git/hooks`).

`skip_read_only: true` lets a shell command through when it only reads:
every command in it (split at `;`, `&&`, `||`, `|`) is `ls`, `cat`, `head`,
`tail`, `wc`, `stat`, `du`, `grep`, `rg`, `find`, `tree`, `file`, `sort`,
`uniq`, `cut`, `diff`, `echo`, `cd`, `sed`, `awk` or a reading `git`
(`log`, `show`, `diff`, `status`, `branch` listing, …), with no option that
writes or runs something (`sed -i`, `sed 's/a/b/w f'`, `find -delete`/`-exec`,
`rg --pre`, `sort -o`, `awk` with `>`/`|`/`system(`, `git -c`, `git diff
--ext-diff`, …) and no redirection other than to `/dev/null` or another fd.
`sqlite3` is read-only only with both `-readonly` and `-safe`; options are
checked even after the database name, and only its read/display options are
allowed (unknown options and dot-command arguments are rejected). `gh` allows
only `run list|view`, `pr list|view|diff|checks`, `issue list|view` and
`repo view`; `--web`/`-w`, `gh api` and `pr checks --watch` are not read-only.
`test` and `[ … ]` (with its closing `]`) are read-only as one check, optionally after `!`: a file or string
test (`-e`, `-f`, `-d`, `-s`, `-r`, `-w`, `-x`, `-L`, `-h`, `-b`, `-c`, `-p`, `-S`, `-g`, `-u`, `-k`, `-O`, `-G`,
`-n`, `-z` with one operand) or a comparison (`=`, `==`, `!=`, `-eq`, `-ne`, `-lt`, `-le`, `-gt`, `-ge`), so
`test -f x && cat x` and `[ -d dir ] && ls dir` only read; `-a`/`-o`, `( … )`, any other operator or a missing
operand, and `[[ … ]]` are not.
`$(…)`, backticks, `$VAR` (other than `$HOME`, `$XDG_*`, `$TMPDIR` and `$PWD`
at a word's start), an env prefix, `sh -c`, `xargs`, `eval`, `sudo` and the
like make a command not read-only, as does a `task_create` `env:` that sets `BASH_ENV`, `ENV`, `CDPATH`, `IFS`,
`SHELLOPTS`, `BASHOPTS`, `BASH_FUNC_…`, `LD_PRELOAD`, `LD_AUDIT`, `DYLD_INSERT_LIBRARIES`, `GIT_EXTERNAL_DIFF`,
or a git config variable (`GIT_CONFIG`, `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, `GIT_CONFIG_PARAMETERS`,
`GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_n`/`VALUE_n`: `ShellGitDirs::CONFIG_ENV`) (they change what its words run; `PATH`
doesn't count; a pair turn's command that assigns a git config variable is denied like `git -c`). It errs
towards asking.

A tool name may be a glob, so one rule covers a plugin's tools (an MCP server's,
say): `tool: "mcp_*"` or `tool: ["mcp_{git,gh}_*", web_fetch]` (`*`, `?`, `[…]` and
`{a,b}`, matched with `File.fnmatch`). `/guardrails` lists the glob as given.
A plugin tool whose `targets:` name no command or path (an MCP tool) is asked
about with its arguments (`x: sum: a=20 b=22`), and an approval of "this
call" is keyed by them.

A plugin tool that runs other tools for the model (a dispatcher such as
`call_tool`) can say, in its `targets:`, which tool a call acts as (`acts_as:`)
and with which arguments (`args:`). A rule's `tool:` then matches the call's
own name **or** the tool it acts as: `tool: mcp_github_*` fires for a
`call_tool` that acts as `mcp_github_merge_pull_request`, and `tool: call_tool`
fires whatever MCP tool it acts as. The question names the tool it acts as (by the
`label:` its `targets:` gives, if any: display only) and shows its arguments, and an approval of "this call" is keyed by the real name, the
alias and those arguments (`/guardrails` lists it as
`call_tool>mcp_github_merge_pull_request:number=7 …`), so it never covers a
direct call of that tool, nor a direct call's approval it. A tool can't act as
one of chi's own tools or another bundle's tool: that `acts_as:` is dropped
(and logged as `plugin_acts_as_dropped`), and the call is matched by its own
name only. Hooks and loop-guard's `ignore_tools` still see the call's own
name.

chi's `call_tool` is exempt from the "another bundle's tool" drop (not the
core-tool one): its `acts_as` is always a tool its sources published, so a
bundle tool that happens to share an MCP tool's `mcp_<server>_<tool>` name
can't take `call_tool` calls of that MCP tool out of your `mcp_*` rules. The
trade-off, when such a clash exists:
- an `allow` or `ask` rule by that name matches both the bundle tool and the
  MCP call;
- a `rule`-scope approval ("always for this rule") covers both, because it
  matches by rule, source and place, not by tool;
- `session` and `repo` approvals stay distinct (`call_tool>mcp_x:…` vs
  `mcp_x:…`);
- deny rules cover both, which is the point.

A `call_tool` of one of chi's own tools (`chi/delegate`: a built-in the
session's toolkit leaves out, [toolkits](configuration.md#toolkits)), or of
a bundle's `chi.tool` it leaves out (`chi/claude_send`), is gated **as that
tool**: it is turned into the `delegate` call before the guardrails run, so
every rule on `delegate` (or `execute`'s `command:`, the `rm` check, a
delegate child's boundary, a plugin tool's `targets:`) gives the same
verdict as for a direct call, and an approval is keyed `delegate:…` either
way. `tool:
call_tool` rules no longer see such calls, only MCP calls and misses. A
`chi/` name the toolkit removes is refused before the gate, with no card.

On a Messages host (`api: anthropic`) those tools are also callable by their
own names (they go out deferred): a direct `delegate` call is gated as any
declared tool's, keyed `delegate:…` (the same approval as through
`call_tool`); a direct call of an MCP tool's `mcp_<server>_<tool>` name is
gated as the `call_tool` call it stands for: `mcp_*` rules match it, and its
approval is `call_tool>mcp_x:…`, the same as the `call_tool` route's. A tool
the toolkit removes stays refused before the gate.

```yaml
    - id: mcp-ask
      # every MCP call (call_tool, acting as mcp_<server>_<tool>); not a find_tools search.
      # Before the rename (mcp_call) it also matched that tool's own name, for a call whose
      # tool resolved to nothing; call_tool refuses such a call anyway.
      tool: "mcp_*"
      verdict: ask
      reason: an MCP server's tool
```

All the fields a rule gives must match. Absolute and `**/` globs match the
absolute path; other globs match the path relative to the repo root. A glob
matches the path as the call gives it (against the cwd, `~` expanded) and as it
resolves (symlinks, `..` the kernel's way: see How paths resolve), a relative
glob then from the repo root as it resolves (`/tmp` is `/private/tmp` on
macOS): `write hl/pre-commit` with `hl` a link to `.git/hooks` matches
`**/.git/hooks/**`. Rules only ask or deny, so the resolved path only ever adds
a vote; were a verdict ever to let a call through, a symlink into its glob
would not count.

`path: git_hooks` matches a path in the session repo's git hooks folders (the
two above) or in any `.git/hooks`, a submodule's too.

`outside_repo` is measured from the session's repo: the git work tree its
folder is in (a linked worktree is its own), or the folder itself outside a
repo. Not the call's own `cwd:`: an `execute` with `cwd:` in another checkout
is outside. Symlinks are resolved on both sides (`/tmp` and `/private/tmp` are
one folder; a link in the repo that points elsewhere is outside). Never outside:

- a memory's file: a `*.md` right in the project or system memories folder (not
  `index.md`, not a hidden file). `write`/`edit` there is what `memory_write`
  does unasked, and the model is told to `edit` a memory for a small change.
  The memories folder's `index.md`, `.bundles/`, and the rest of chi's config
  folder still count as outside, as does chi's state folder (sessions,
  approvals);
- a tmp folder (`$TMPDIR`, `/tmp`, `/var/tmp`), unless the session's repo is
  itself in that tmp folder: a sandbox there still gets asked about its siblings.

A path that is or goes through a dangling symlink (a write would create the
link's target) or a file with another hard link (a write changes the other
name too) is always outside, in the repo or a tmp folder alike
(`Outside.resolve`, which the child boundary's tmp writes read as well).

#### How paths resolve

Every path check (protected paths, `outside_repo`, `touches`, `rm`, `memory:
prompt`, the child and pair boundaries, System 1's own-files test)
resolves paths with `Guardrails::PathResolve` (the map below):

- `..` is taken the kernel's way (`.expand`): after a symlinked folder it
  climbs out of the link's target, so `repo/link/../x` with `link` pointing
  to `/elsewhere/deep` is `/elsewhere/x`, not `repo/x`;
- symlinks are resolved on the longest part that exists, and a dangling
  symlink is followed to the file a write through it would create (`.real`);
- a check reads the path both ways, the lexical answer (`File.expand_path`,
  stopping at a dangling link) and where the kernel lands (`.reals`): it
  refuses, asks or votes when either is protected, outside or a secret, so
  the kernel's answer only ever adds to the lexical one. A file tool call's
  paths (`Targets#paths`, what approvals show) list both when they differ.

In a shell command a file argument resolves the same way, against the folder
the command is in by then. A `cd` or `pushd` to such a path may land either
way: `cd link/..` is back where it started only while that logical folder
exists (zsh, which chi's shell is on macOS, and bash chdir to the physical one
when it doesn't), and `cd -P`, `set -P` and zsh's `chase_links`/`chase_dots`
always take the physical one. So after it the command counts as in both
folders: each later word is resolved against each (a word that can't be
resolved from one isn't resolved), and judged both ways as above; past eight
folders, or after `cd -`, the folder is unknown. After `cd link` a `../x`
climbs out of the link's target as well. git's `-C`, `--git-dir` and
`--work-tree` (and `GIT_DIR`/`GIT_WORK_TREE`) are counted both ways, from each
folder the command may be in, with a leading `~`, `$HOME`, XDG dir or `$TMPDIR`
expanded as a `cd` expands it (`PathResolve.expand_word`).

On a disk that folds case (macOS), a path is in a protected folder however its
letters are cased, also where the rest doesn't exist yet (`PathResolve.under?`):
a write to `<state dir>/CONTEXT/x` is a write to the attached context dir once it
exists.

For whoever changes these checks, one shared helper per primitive, each surface
keeping its own predicate (`spec/guardrails/path_consistency_spec.rb` pins what
every surface answers for the same paths):

| Primitive | Where | Used by |
|---|---|---|
| expand (`..` the kernel's way), real, lexical_real, reals | `PathResolve` (`ProtectedPaths` keeps the old names) | every surface |
| in a dir: `under?` (case-folded on a folding disk; `fold: false` exact), `strictly_under?`, `within?` (root resolved too) | `PathResolve` | `under?`: ShellPaths, ReviewPaths, PairCommand, ChildBoundary, SelfProtect's words; `Outside.under_folding_existing?` and RmTargets' `strictly_under?` fold only when the dir exists (a missing session root keeps the case it was typed in); `within?`: ProtectedPaths, ScratchWrites, ParentApprovals, SelfProtect's paths, ChiDirs.review (`ProtectedPaths.within?` is the same predicate) |
| tmp dirs and "not one the session is in" | `PathResolve.tmp_roots(session:)` (exact case) | Outside (`Outside.tmp_roots` is the list it and Targets read), RmTargets; `touches_chi?` takes all of them |
| a shell word's `~`, `$HOME`, XDG dirs, `$TMPDIR` | `PathResolve.expand_word` | ShellPaths::Walk, ShellGitDirs; PairCommand has its own `~`/`$HOME` (`expand_tilde`) |
| a program word's name: basename, case-folded on every disk (`GIT`, `/bin/SH`, `ſh`) | `ShellLex.program_name` / `.program?` | PairCommand, ImplicitWriters, SelfProtect's file runners, ShellGitDirs, SharedGit |
| chi's dirs | `ChiDirs.protected` / `.touches` / `.self_protect` / `.review` | ParentApprovals, Targets, SelfProtect, ReviewPaths (`ProtectedPaths` and `ScratchWrites` get theirs from the wiring) |

Left apart on purpose: `Targets.prompt_memory_path?` compares in any case on
every disk, `PairCommand#leads_into_denied?` matches a partial name (`~/.ss`),
and each surface resolves its root its own way.

`git: outside_repo` (shell tools only) reads the command for git subcommands
that change a checkout: `commit`, `add`, `reset`, `checkout`, `switch`,
`rebase`, `merge`, `push`, `stash` (not `stash list`/`show`), `rm`, `mv`,
`cherry-pick`, `revert`, `pull`, `restore`, `am`. It follows `cd`,
`pushd`/`popd`, `( … )`, `git -C`, `--git-dir`/`--work-tree`, `GIT_DIR`/`GIT_WORK_TREE`
and the call's `cwd:`, and matches when one of them runs outside the session's
repo (the same `outside_repo` as above). `cd /other && git status`, `git -C
/other log` and `cd /other && bundle exec rspec` don't match. A folder the text
doesn't tell (`cd $REPO`, `cd "$(…)"`, `cd -`; a `$XDG_CONFIG_HOME` or
`$TMPDIR` is told) doesn't either; see Limits.

To switch off single rules (a bundle's, say) without editing its files, list
them under `disable:`. A plain id switches off every rule with that id; `bundle:id`
only that bundle's. A single id works without the list (`disable: git-rebase`):

```yaml
guardrails:
  disable: [git-rebase, guardrails:git-push]
```

`/guardrails` marks them `disabled (guardrails.disable)` and names entries that
match no rule. `disable:` only removes rules; hooks and the core checks still vote.

### Rules for some models

`models:` makes a rule vote only for some models: `small`, or a glob on the
model's name (`Qwen3.6-*`, matched on the bare name without the host prefix and
on the model key `qwen3-6-27b`, case-insensitively), or a list of them (a YAML list or
`|`-separated, `"small|deepseek-*"`; model notes take the same grammar, see
[Memory](memory.md#model-notes)). Without
`models:` a rule is for every model. With no model name set, a `models:` rule
doesn't vote.

```yaml
guardrails:
  small_models: auto          # the default; or a list of globs, or [] for none
  rules:
    - id: no-force-push-small
      tool: shell
      command: '\bgit\s+push\b.*--force'
      models: small             # or "gemma-*", or [small, "deepseek-*"]
      verdict: deny
```

Which models are small is `guardrails.small_models`. Nothing reports a model's
size, so `auto` reads it from the name: `Qwen3.6-27B` is 27B, `gemma-4-E4B-it`
4B, `Mixtral-8x7B` 56B, and for an MoE the active size counts
(`Ornith-1.5-35B-A3B` is 3B, `Qwen3-235B-A22B` 22B). 32B or less is small. A name
without a size (`deepseek-v4.1-flash`) is not small. A list of globs names the
small models yourself (`auto` may be one of them), and `[]` means no model is
small. It is read on every check, so `/model` and config edits apply at once.

`/guardrails` names the model and whether it is small (`model: Qwen3.6-27B —
small (auto, 27B)`), shows each rule's `models`, and marks a rule that doesn't
vote for the current model `off for this model`.

Rules are read again on the next tool call after `config.yml` or an installed
bundle's rules change, so a long-running worker follows edits without a
restart. A rule that doesn't parse (an unknown key, a bad regex, no
verdict, a `disable:` that isn't an id or a list of ids) makes chi **deny every tool call** and say why, rather than run
without it.

A `config.yml` that stops parsing while a session runs (a bracket left open, a
wrong indentation), or that can't be read, changes nothing in that session: the
last good settings and rules stay, `guardrails.mode` and `disable:` with them,
and a `guardrails>` line says once per broken version of the file what is wrong
and near which line. When the file parses again, it counts from the next tool
call.

A session that *starts* with such a file (or with an empty one that breaks later)
never read its rules, so it runs without them: tool calls are **not** denied for
that, a `guardrails>` line, at the start or when the file breaks, says
that none of the file's settings and rules are loaded. Fix the file, then restart the
session: the rules load on the next tool call, but the settings a worker reads only
at its start (`hosts:`, `hooks:`) wait for the restart. `chi guardrails rule ID`
names the broken file too.

A bundle whose `requires_chi` the running chi doesn't meet (installed by a
newer chi while the session's worker kept running) isn't read again: the
rules the session loaded from it before stay, and a `guardrails>` line says
once per bundle version to restart the session (`chi sessions stop ID`, then
`chi --resume ID`). A chi that never loaded that bundle's rules (it starts
older than the bundle) denies every tool call, as for a rule that doesn't
parse, until chi is updated or the bundle uninstalled.

### Modes

`guardrails.mode` (config.yml only) picks how much is asked:

- `auto`, the default: the rules tagged `modes: [strict]` don't vote. Asks
  are kept for what is hard to undo or reaches chi itself.
- `strict`: every rule votes.

```yaml
guardrails:
  mode: strict
  rules:
    - id: no-docker
      tool: shell
      command: '\bdocker\b'
      modes: [strict]        # or auto, or [auto, strict] (the same as leaving it out)
      verdict: ask
```

A rule without `modes:` votes in every mode, so a rule you add to config.yml
always applies unless you tag it. The core checks (protected paths, hooks)
vote in both modes. In the guardrails bundle, `git-rebase`,
`write-outside-repo` and `git-outside-repo` are strict only; its small-model
rules (`models: small`) are untagged, so they ask a small model in both modes.
`/guardrails` shows the mode on its first lines and marks the rules this mode
leaves out `(strict only)`.

A rule in config.yml that uses a key this chi doesn't know yet (`modes:`,
`touches:`, `rm:`, `skip_read_only:` before 0.20, `memory:` before 0.36) doesn't parse, and a rule
that doesn't parse denies every tool call (see Failing closed). Bundles say
which chi they need (`requires_chi`), so their rules don't hit this.

## System 1 (experimental)

System 1 is a cheap classifier that judges an approval — "would the user
allow this?" — before it reaches them, so the asks they always allow stop
reaching them. With `mode: audit` every ask a person is about to see is
judged and logged and **nothing about the ask changes**: the user is asked
exactly as they would have been, and their answer is what settles the call.
With `mode: on` an ask that passes every gate is allowed **once** without
reaching them — see [Answering for the user](#answering-for-the-user-on-mode).

`Samagotchi::SystemOne` (lib/samagotchi/system_one/) speaks the TypeSafe
"System One" judgment API: `POST <host>/v1/systemone` with
`{model, state, questions}` and answers of type `noul` (a probability),
`choice` or `score`. A `score` answer's number is not a level: it is the
probability-weighted level index (Σ index × its probability), so a two-level
question's score is exactly the probability of its second level. The response
also sends `legend` (level index => name) and `probabilities` per index; chi
keeps the score as sent and reads the level with the most probability as
`answer.level`. A score that isn't a number, or is past the last level, is no
answer. The host is a `hosts:` entry with `api: openai` — a
local Splash server, or the hosted Jev API — and its key is that host's own
`api_key_env:`.

```yaml
system_one:                  # what every use of System 1 shares
  host: splash               # the hosts: entry serving /v1/systemone
  model: Qwen3.8-Flash-Next-GSQ-RCO-GGUF:Q2_0   # or served (what the host serves now); else the host's first model
  timeout_ms: 2000           # a slower judgment is no judgment
guardrails:
  system_one:                # approvals' own
    mode: off                # off (default) | audit (judge, log, never decide) | on
    rules: [git-push, git-rebase]                  # the rule ids it may answer for
    repo_rules: [git-merge]  # the rules whose record goes by repository (the default)
    threshold: 0.8           # the probability an auto-allow needs
    min_record: 5            # clean records a rule needs before it is trusted
    message_approval: off    # off (default) | audit | on: a short record, but your own message asked for the call
    message_approval_threshold: 0.9   # the probability that second question needs
```

`system_one.model: served` judges with whatever `system_one.host` serves now (the one id its `/v1/models` lists,
as `host:served` does for a session: [configuration.md](configuration.md#the-model-a-host-serves-now-served)).
`HttpBackend#target` and `/guardrails` read the id last listed, with no request; an ask lists again when that is
older than 30 s, within `timeout_ms`. A host that swapped models answers the ask `422 model X is not served by
this endpoint`: the ask re-lists and is asked again once with the new id while 300 ms of `timeout_ms` are left.
A host listing none or several models is no judgment, and `/guardrails` says why. Each model
has its own clean record (gate 7 below), so after a swap the user is asked until the new judge has earned one. Each
change of the judge logs `system_one_model_changed` (warn, once per change per process), and each saved run and
judgment names the id that answered.
Unset still means the host's first declared model.

`SystemOne::Client.from_config(host_registry:, mode:)` reads these on every
call, so a config.yml change takes effect on the next ask. `mode: off` (the
default) or no `system_one.host` means there is no client at all. Anything else is no
judgment and one `Log.warn(:guardrails, "system_one_failed", …)`: an
unreachable host, a host that isn't `api: openai`, a status other than 200,
a body that isn't JSON, a question with no answer, a request longer than
`timeout_ms`. A nil means "ask the user", which is what the caller would
have done anyway.

Toolkit suggestions are a second use of System 1. When
`toolkit.suggest.mode` is `audit` or `on`, the engine asks a `choice`
question from a background thread after the turn starts. This uses the same
configured host, model and timeout, but is gated by `toolkit.suggest.mode`,
not `guardrails.system_one.mode`. Audit never changes the session's toolkit;
on mode's turn waits for the answer (at most `timeout_ms`, cut by a Stop)
and may start the session on the suggested kit (configuration.md, Toolkits).
Its warnings use the `toolkit` tag and its records are written to
`toolkit_suggestions.jsonl` beside the guardrail logs. The session's own
checks come first; the kits and the
suggestion log are read only for a session that can be asked, the log only
after an earlier `undecided`.

The candidate judge is a third use (`context.candidates.mode`, off by
default; [context.md, The judge](context.md#the-judge)): two `noul`
questions per proposed candidate, "Is this session's work about the
candidate?" and "Has the user stated a task yet?", on the same host and
model, gated by its own mode alone. It logs to `context_candidates.jsonl`
with the `context` tag; in on mode `ContextCandidateChoice` acts on the
answer (attach, card, or nothing). Both side judgments run
through `SideJudgments` (one ask in flight per kind, a failure is one warn,
shutdown waits up to a second).

### What the audit writes

With a client, `GuardrailWiring#request_approval` asks System 1 one `noul`
question, `allow`, before the user is asked. Its instruction is a constant
in code (`SystemOne::ApprovalQuestion::INSTRUCTIONS`), reviewed like a
prompt; the state is the ask's own facts — the rule and its source, the
reason, the tool, the command (or the paths) cut to 2000 characters
(`ApprovalQuestion::TEXT_CHARS`), the edit's diff, the cwd, the repo and branch, and the session's title when it
has one. A memory ask also names what it is about: the entry and its scope,
and for a removal the description that entry's index line carries
(`Targets#memory`, read into the card by `Guardrails::Approval`): a path
alone tells the judge too little. The state then carries up to five of the
user's **earlier asks they answered** (`SystemOne::Similar`) — this rule in
this repository first, then this rule anywhere, then any answered ask, ranked
by how many words the logged call shares with this one, ties going to the
newest. Reading the log is best-effort, so a log that cannot be read simply
offers no examples. A participant's turn is never judged:
there is no user there to ask, and its asks go to the owner. The judgment runs before the card appears, so an ask is
slower by up to `timeout_ms` (2000 ms by default).

Each ask is also saved whole, with what the user answered, as a [run](system-one.md); the line's `id` is the
run's. Each judgment is a line in `judgments.jsonl`, beside `approvals.json` in
`$XDG_STATE_HOME/samagotchi/guardrails/` (`SystemOne::Log`): 0600, appended
under an exclusive `flock` (several workers write it), and rewritten —
keeping the newest half of its lines — once it passes 5 MB. A line is never
rewritten to add its label. Its `call` is shorter than the state's: cut to 300
characters (`ApprovalQuestion::CALL_CHARS`), with `call_digest` the SHA256 of
the whole call:

```json
{"kind":"judgment","id":"…","at":"…","session_id":"…","rule":"git-push","source":"config","tool":"execute","call":"git push origin main","call_digest":"<sha256 of the whole call>","repo_name":"samagotchi","p":0.97,"threshold":0.8,"model":"Qwen3.8-Flash","latency_ms":180,"decision":"audit","origin":"live"}
{"kind":"label","id":"…","at":"…","answer":"allow_once","question_id":"…"}
```

`model` is the one that answered, else the one asked, never the word `served`.
`model_asked` is there when the reply named another id than the request,
`model_configured` when `system_one.model` isn't the id (`served`), and
`model_unknown: true` (with `model` null) when no id is known: the host's
listing failed.

`decision` is what the judgment led to: `audit` (audit mode), `asked` (on
mode, the user was asked), `auto` (on mode, System 1 answered for the user).
With `message_approval` set a line can also have `asked_p`, `message_approval` and
`via` ([Asked for in your message](#asked-for-in-your-message)).
When two rules ask about one call the line's `rule` is the one the card names
and `other_rules` lists the rest (`Verdict#other_ask_rules`), so a second
rule's record (`SystemOne::Record`) counts the ask too; a line with one rule
has no `other_rules` at all.
A judgment that never arrived is logged too, with `p` null, so the failures
count as well. The label line, keyed by the judgment's id, is what the user
did: `allow_once`, `allow_wide` (any scope wider than once), `deny`, or
`none` for an ask that was cancelled. A live label carries the card's
`question_id` when the user answered (the judgment is written before the card
exists), so a replay knows the ask was judged. **A parent agent's answer is not the
user's: its allow labels nothing. Its deny is a label only where the parent
could have allowed instead** — the ask is not `user_only` and the session's
parent level permits a permit (`Guardrails::ParentPolicy`); a parent that was
not allowed to allow says nothing about what the user would have done. An
auto-allow has no label at all, since nobody was asked.
`SystemOne::Log#entries` reads the file and returns the judgments joined with
their last label.

Everything about the log is best-effort: a write that fails is one
`Log.warn(:guardrails, "system_one_log_failed", …)` and the approval goes on
as if System 1 were not there.
A turn stopped while the judge is asked is not a failed judgment: the cancel
(`LLM::RequestCancelled`) goes through `SystemOne::Client#ask`, no line is
written, and the call is denied without a card; a turn that stopped as the
judgment came back opens no card either.

`ruby script/system-one-probe HOST [MODEL]` asks three fixed approval-like
questions, then a choice and a score question, through the client and prints
each answer and the latency of the call — how a host is checked before any of
this is turned on.

### Answering for the user: `on` mode

In `on` mode an ask is allowed **once**, without reaching the user, when every
gate below passes, in this order (a pair turn's fresh ask, or [a second rule's
ask](#approvals) on the call, is judged and logged but always goes to the user):

1. the mode is `on` (in `audit` the judgment decides nothing);
2. the ask's rule is in `guardrails.system_one.rules` — `"git-push|git-rebase"`
   or a YAML list, read like `guardrails.small_models`. Nothing is auto-allowed
   by default: the user names the rules they want;
3. the rule is not one of those that let an agent answer chi's own
   questions — `chi-answer-piped`, `chi-answer-http`, `chi-command-http`,
   `chi-broadcast`, `chi-send-edits` — nor `chi-schedule-if` (a schedule's condition, which the
   tick runs unattended, is the owner's), nor `plugin-switch` (plugin code the
   agent asks to load), nor `llm-context-wipe` (a plugin that stops sending more
   than half of the context in one turn), nor `llm-context-edit` (a plugin changing what the model is sent of a user's
   message): these are never auto-allowed, even when listed
   (`SystemOne::SelfProtect::NEVER_AUTO`);
4. the call does not change chi itself (`SystemOne::SelfProtect.refuse?`), by
   its own set of chi's dirs (`Guardrails::ChiDirs.self_protect`: the dirs whose
   asks only the user may answer, `ParentApprovals.chi_files?`, plus the whole
   state dir), wider than that test: no edit or write whose paths are in chi's
   config dir (config.yml), the hooks dir, the installed bundles dir, the
   guardrails store (where `approvals.json` and `judgments.jsonl` live), the
   attached context dir or anywhere else in chi's state dir (the sessions), and
   no `execute` or `task_create` command naming any of them: a write's paths and
   a `cat` of them answer alike (`SelfProtect.chi_dirs`). `chi_files?` itself
   still applies on top (its text match, the command spelling a dir). A command is checked twice: by its text
   (`ParentApprovals::CHI_TEXT`: `$XDG_CONFIG_HOME/samagotchi/config.yml`,
   `~/.config/samagotchi/…`, a `cd ~/.config` then `samagotchi/config.yml`),
   and by its words resolved as `shell-touches-chi` resolves them
   (`Guardrails::ShellPaths::Walk`: cd chains, `~`, `$HOME` and the XDG dirs,
   symlinks, `..`; under the call's `env:` too), so `cd ~/.config; cd
   samagotchi; cat config.yml` or a symlink into the config dir is refused.
   A call whose `env:` redefines the shell (`Targets#redefines_shell?`:
   `BASH_ENV`, `BASH_FUNC_…`, …) is refused whatever it names. The memories
   dir is deliberately not one of these: reading or appending a memory file
   can be auto-allowed, by a command none of whose words lands in chi's dirs
   outside the memories, whose text shows no climb (`SelfProtect::CLIMB`: a
   `..` segment, any `$` or `$(…)`, backticks, a `~` other than the home one,
   `cd -`), and whose words the walk can't resolve are only data read while
   it knew the dir: a script or heredoc body (`python3 -c '…'`, `cat >> x.md
   <<'EOF'`), a phrase (`echo "- a note"`) or a glob with no `/`. So
   `cd memories; cd ..`, `cd "${PWD%/*}"`, `cd $(dirname $PWD)` or `cd -`
   loses the exemption, and the memories text then refuses it. So does a
   script a shell or interpreter runs that climbs by its own calls
   (`SelfProtect::SCRIPT_CLIMB`: `os.pardir`, `dirname`, `chdir`, `Dir.pwd`,
   `Path.parent`, `rindex`, a slice from the end), and one chi can't see: a
   script file (`cd memories && python3 x.py`) or stdin (`… | python3`,
   `sh < f`, any interpreter or shell a pipe feeds, `| sh -x` too), by any
   version's name (`python3.12`, `pypy3`, `Rscript`, `tclsh`), or a program
   that runs a file (`SelfProtect::FILE_RUNNERS`: `make`, `rake`, `awk -f`,
   `deno run`, `npm run`). A heredoc only written (`cat >> x.md <<'EOF'`) is
   data whatever it says. A script body is not looked into beyond its text:
   an accident guard, not containment (a script can build a path some other
   way: `p.replace("memories", "config.yml")`, `p[0:len(p)-8]`, `.sub`,
   `.slice` aren't caught). The price is some harmless commands the user now
   answers: `python3 scripts/lint.py <memories>/notes.md`, `cat notes.md |
   python3 -c …` from the memories folder, a climb word written as data by a
   script (`File.write(".../notes.md", "dirname")`).
   A protected rule
   (`Verdict::PROTECTED_RULES`) may be listed by name and System 1 may answer
   it, but a call that really writes config.yml or the hooks is refused here;
5. the judge was shown the whole call (`SystemOne::ApprovalQuestion.look`).
   When the command, a path or the change was cut at 2000 characters, when the
   diff itself was shortened (over 120 lines or 8 KB) or there is none (a
   binary file, one over 1 MB), or when the call is a plugin tool's that names
   only arguments, which the judge is not shown, the user is asked. This holds
   with a clean record too: the part that was cut may be the one that pushes;
6. the judgment's `p` is at least `guardrails.system_one.threshold` (0.8).
   That is a number over 0 and up to 1: with any other value (`-1`, `90`, an
   empty one) nothing passes, and chi warns
   (`Config::Probability`; `message_approval_threshold` is read the same way);
7. the rule's record is clean (`SystemOne::Record`, read from the log once per
   ask): at least `guardrails.system_one.min_record` (5) of its asks judged at
   or above the threshold that the user allowed, and none of its **last 20
   labelled** asks judged at the threshold that the user denied or later
   flagged as one System 1 should have asked about. Asks with no label, no
   probability, or a `none` label count for neither side and take no place
   among the 20, which go by when the user was asked (`asked_at`, else `at`).

   The record is **the judge's own**, by exact id: another model, or another
   quantisation of the same one (`…:Q4` and `…:Q8`), starts from none and asks
   until it has its own clean allows; going back to an earlier judge brings its
   record back. A line counts when both its names are the judge's: the id that
   answered (`model`) and the one asked (`model_asked`, when it differs). A line
   that names no model (`served` from chi 0.220.0 and before, `model_unknown`)
   gives no trust to anyone, but its false allow blocks every judge while it is
   among the last 20 of that judge's and the unknown asks. A known other judge's
   false allow doesn't block. When nothing says which model answered, the user
   is asked. A local name can't show that the file behind it was replaced.

   A rule in
   `guardrails.system_one.repo_rules` (default `git-merge`) counts only this
   repository's asks (the judgment's `repo`, its common git dir, so a repository's
   worktrees share it): a clean record at home doesn't let a merge pass in an
   unknown project. Outside a repository such a rule never qualifies, and lines
   written before `repo` was recorded, or by `chi guardrails replay`, are in no
   repository's record. `/guardrails` shows the judge's record of the rule from
   all repositories, labelled `git-merge (per repo)`.

   A record that is only too short can be made up for by what you typed: see
   [Asked for in your message](#asked-for-in-your-message).

Then the judgment's `decision` is `auto`, the verdict settles as
`settle!(:allow, decided_by: "system one")` with scope `once`, and nothing is
written to `approvals.json` — the next call is judged again. **No question is
opened, so no card appears, no `:question_asked` hook fires, and no
notification is sent.** The verdict's activity carries
`note: "auto-allowed by System 1 (p=0.97)"`, `judgment_id` and `p`, and the
call's tool row shows it: the terminal's tool line ends in
`· auto-allowed (System 1, p=0.97)`
(`TerminalUI::Formatting#format_tool_guardrail_suffix`, live and when
attaching to a saved turn), and the web's activity row carries
**auto-allowed · System 1** with `rule …, p=…, allowed once` on hover and the
owner's **should have asked** button (below). The stage trail shows no mark.
If the judgment line cannot be written to the log, the ask goes to the user.

A delegate child answers from its own session's settings: its System 1 can
auto-allow a call even when the child's `parent_answers: hard` bars a parent
from allowing it — the record gate is about the rule, not about who answers.

To correct an auto-allow after the fact, run `/guardrails` to see this
session's recent unlabelled auto-allows, newest first, then
`/guardrails wrong [N]` to label one. In chi web, the owner can instead click
**should have asked** on that tool row; participants cannot use that route.
The label is appended, not written over the judgment. `should_have_asked`
makes the rule's record fail the false-allow check, so the rule asks again
until enough later clean asks rebuild its record.

### Asked for in your message

While a rule's record is still short, its card shows even for a push you have
just asked for. With `guardrails.system_one.message_approval: on` the judge
gets a second question then: "did the user explicitly ask for this action in
their message?" If its answer reaches
`guardrails.system_one.message_approval_threshold` (0.9), the call is allowed
once, with no card. It is `off` by default; then nothing more is asked and
nothing changes. With `audit` the question is asked and its answer is written
down, but the card still shows.

The question is asked only when all of this holds. In any other case the card
shows as before, and no second request is made:

- gates 1 to 6 above pass, and it is not a pair turn's fresh ask or a second
  rule's ask. So a call the judge scores under `threshold` shows the card
  even when you asked for it, and so does every rule you didn't list;
- the record is only too short (`SystemOne::Record#short?`): the judge is
  known, there is no false allow among the last 20 labelled asks, and a rule
  that goes by repository is in one;
- you typed the turn in a terminal or a web tab (`TurnOrigin#typed?`). A turn
  from `chi send`, a script, a button of the page (**Not yet** on the
  objectives card), an agent, a delegate, a schedule, a participant, a
  message another session forwarded here (`forward:<id8>`) or a restart does
  not count: only the ids in `ClientId::TYPED_FORMS` do. A
  continue, a wake, a Verify and a Revise turn have no typed text
  (`TurnContext#prompt` is nil);
- your prompt is at most 600 characters
  (`SystemOne::MessageApprovalQuestion::MESSAGE_CHARS`). The judge must read it
  whole: a "wait with the push" in the middle of a longer one counts;
- no other line came for this turn after your prompt
  (`Engine#more_lines?`): one that was merged into it, whoever sent it, or one
  of yours that still waits to be merged. "Wait, don't push yet" sent while the
  turn runs brings the card back, also when it arrives while the judge is
  being asked. A message you queued for after the turn, and one with images,
  is a turn of its own and does not count here;
- you gave no newer answer in this turn (`Engine#question_closed`). Once you
  deny or dismiss an approval card, or answer or dismiss a question of the
  agent, your message approves nothing more until the turn ends, whatever rule
  the card was for. The same goes for a card or a question that closed with no
  answer. An Allow on a card changes nothing. Your next message starts fresh.

The judge sees the facts of the call as for the first question, without the
earlier asks, and the text of your prompt
(`SystemOne::MessageApprovalQuestion`). A request that fails or takes too long, an
answer with no score, or a setting chi can't read shows the card.

The judgment line then has `asked_p` (the second answer's probability, null
when there was none) and `message_approval` (`audit` or `on`). An allowed one
has `decision: "auto"`, `via: "message"` and its `turn_id`; any other has
`decision: "asked"`. The tool row says **auto-allowed · you asked** in chi web
and `· auto-allowed (you asked, p=0.97)` in the terminal, with the second
question's probability; the activity's `note` is `auto-allowed: you asked for it
(System 1, p=0.97)`.

**A call allowed this way counts in the rule's record like an answered card.**
After five of them (`min_record`) the rule passes on its own, also in turns
where you did not ask for the call. One request counts once: a push that failed
and ran again in the same turn is one line of the five (`SystemOne::Record`
counts one per session and turn). **should have asked** and `/guardrails wrong`
work on it as on any auto-allow: the line becomes a false allow, and the
rule asks again. `/guardrails` shows how a short record stands:
`clean 2 of 5 (1 by message): asks you, unless your message asked for it`. If
you press Stop while the judge is asked, the call is denied with no card and
its line does not count.

It costs time. The two questions are asked one after the other, so a slow judge can
hold a call for up to twice `timeout_ms`. On a host that answers one request at
a time, another session's ask can wait behind both.

### Seeding the record: `chi guardrails replay`

A rule's record starts empty, so `chi guardrails replay` (this machine only)
judges the asks the sessions here already answered and writes them to the same
log, with the user's answer as the label:

```sh
chi guardrails replay [--dry-run] [--threshold T] [--model M]
```

It reads every session's sidecar, `$XDG_STATE_HOME/samagotchi/sessions/<id>/cards.json`
(the file `Bridge::CardStore` saves), and takes the entries of type `question`
whose `pending_question.approval` is there and that have an `answer` or were
`cancelled`. A label is the scope the user took — `allow_once` for "Allow once",
`allow_wide` for a wider one, `deny` for anything else, `none` for a cancelled
ask. Skipped: a question no one answered, a relay card, which carries no
approval of its own, a question id a previous replay with the same judge
already logged — so running it twice adds nothing, but an ask that got no
judgment is tried again — and an ask this judge already judged live (audit or on
mode): by the `question_id` its label carries, or, for a live judgment with
none (a cancelled ask, an older line), by its session and `call_digest`, one
card per such line. A parent agent's answer is not the user's: its
allow is skipped, and its deny is replayed only where the parent could have
allowed (the card is not `user_only` and the session's parent level permits a
permit). A cards file that doesn't parse is skipped with one warning line,
never a failed run.

Each ask is judged exactly as a live one is (`SystemOne::ApprovalQuestion`),
and written as a `judgment` line with `decision` and `origin` both `replay`,
its `question_id` and the card's `created_at` as `asked_at`, followed by its
label. Then a table, one row per rule sorted by how many asks it had, and a
total: the asks, how many the user allowed, denied, how many at the threshold
System 1 would have auto-allowed, how many of those the user denied (the false
allows), and how many got no judgment. `--threshold` overrides
`guardrails.system_one.threshold` for the table; `--model` overrides the model
for this run; `--dry-run` judges and prints without writing a line. Without a
client (`mode: off`, or no `host`) it exits 2 saying what to set.

The judge is fixed at the start: `--model`, else the configured one, and for
`served` the id the host lists then. When there is none to name, it exits 1 with
the reason and writes nothing. If the host loads another model in the middle, the
rest of the asks get no judgment, not a second judge's. So
`chi guardrails replay --model M` builds M's own record from your past answers.
**Restart your sessions (`chi sessions restart`) before you replay with a second
judge:** a worker of chi 0.220.0 or before adds up every judge's lines.

Limits of a replayed record:

- `CardStore` keeps only the last 20 questions per session, so older asks are not
  replayable.
- A replay sends no earlier examples, as a live ask does, so its `p` isn't exactly
  the live one.
- Only asks that reached you have a card. Calls that were auto-allowed are missing,
  also the ones you flagged as **should have asked**: a new judge isn't tested on them.
- A replay writes no `repo`, so a rule that goes by repository (`git-merge`) can't
  be seeded.

## The guardrails bundle

```sh
chi bundle install guardrails    # chi bootstrap installs it, with the core profile
```

installs a default rule set plus a short memory telling the model not to
route around a deny. In both modes it asks before `git push`, `reset --hard`,
`clean -f`, `branch -D`, `filter-branch`/`filter-repo`; `rm -rf` on `/`, `~`,
`$HOME` or `..` paths, unless every target is inside a tmp folder; `curl … |
sh` and `base64 -d … | sh`; shell commands that name a path in chi's config,
hooks, approvals, bundles, attached context sources, the peer mailbox,
System 1's saved runs or `schedules.json`, or chi's state dir itself (a
`cp`/`mv`/`rsync` naming only the dir lands a file there), or a `.git/hooks`
(`shell-touches-chi`, `touches: chi_dirs`), unless they only read
(`skip_read_only`); `chi schedule add|edit … --if CMD` and `--no-if`
(`chi-schedule-if`, once at a time and only by the user, never System 1: the
tick runs CMD later, unattended and outside the guardrails, and `chi schedule`
refuses the flag inside a session; the rule also sees `chi --remote NAME
schedule`, quoted words, continuations and `xargs chi schedule add|edit`; see
[Conditions](scheduling.md#conditions---if)); `chi context add … --cmd` (`chi-context-cmd`, once at a
time: a command chi will run every few minutes outside the guardrails; see
[Attached context](context.md#safety); the rule also sees `chi --remote NAME context add`, and a remote's `context push`
reaches its session with the trust of its chi web token, as your own `chi context push` does there); `chi broadcast` (`chi-broadcast`,
once at a time and only by the user: it is the user's command, which also
refuses to run inside a session; see [Broadcast](broadcast.md)); an `/edits`
`restore`, `drop` or `apply` in `chi send`'s message or stdin (including a here-string or heredoc), or a
`-p`/`--prompt` run with `--attach`/`--resume` (`chi-send-edits`, also with `--remote` and flags in any order,
once at a time and only by the user: it changes what the model is sent in a session); removing a memory with
`memory_write remove: true` (`memory-remove`, once at a time:
a delegate child could otherwise remove its parent's handoff unasked; see
[Memory](memory.md)); writing the identity memory, a model note or an overlay
of either with `memory_write`, `write` or `edit` (`prompt-memory-write`), or a
model overlay of any memory (`model-overlay-write`), each once at a time and
only by the user: these change a model's system prompt for later sessions (see
[Model notes](memory.md#model-notes); a shell command reaches them only under
`shell-touches-chi`'s text heuristic); and answering chi's
questions around `chi answer`: `chi --attach` or `chi -p` with stdin from a
pipe, a here-string or a file, not `/dev/null` (`chi-answer-piped`, which also sees
`chi --remote NAME --attach|--resume|-p` and `CHI_REMOTE=NAME chi …`), and `curl`/`wget` to a
session's `/answer` route (`chi-answer-http`), both once or for the session, and only by the
user (a parent agent allowing one would answer as the user); and `curl`/`wget` posting to a session's `/command`, `/turn`,
`/ask` or `/edits` route (`chi-command-http`: a session command, `/reload` among them, or an edit of what the model is
sent, as if the user typed it in a web tab), once,
only by the user. Both match a tool run as a command word (`curl`, `wget`, HTTPie's `http`/`https`, `xh`/`xhs`, any case:
`curl …`, `$(curl …)`, `sudo curl …`, a line continued past a trailing `\`) or a URL to chi's own server
(`localhost`, `127.0.0.1`, `[::1]`, `0.0.0.0`, or any host's `/api/sessions/`), so a one-line script such as
`python3 -c "…urlopen('http://127.0.0.1:4567/api/sessions/x/ask')"` asks too. A foreign URL in a command that
isn't an HTTP tool (`git clone http://host/turn`, `echo http://x/ask`) doesn't.
`chi answer` itself isn't asked about. It denies writes into `.git/hooks`
(`git-hooks-write`), and asks before a `write` or `edit` in the folder
`core.hooksPath` names or in a submodule's hooks (`git-hooks-path-write`, only by the user).

In strict mode (`guardrails: { mode: strict }`) it also asks before `git
rebase`, writes outside the session's repo (`write-outside-repo`) and git that
changes another checkout (`git-outside-repo`: `cd ../main && git commit`, `git
-C ../main add .`; it offers once, this session and "rule in this repo", the
last stored for later sessions in that repo). The rules are in
`lib/samagotchi/bundles/guardrails/guardrails/rules.yml`.

Small models (`models: small`, see above) get two more asks, in
`guardrails/small-models.yml`: `git checkout -- <path>`, `git checkout <rev> --
<path>`, `git checkout .` and `git restore <path>` (not `--staged` alone), which
discard uncommitted changes, and `git stash drop`/`clear`. They offer only
"once" and "this session", so an approval doesn't silence them for good. To get
them on every model, set `small_models` to `"*"`; to drop them, `[]` (or
`disable:` the ids).

The coordinator bundle (in `dev`, not here: everyone with the core profile would get a new ask) adds `git-merge`, which
asks before every `git merge` ([the coordinator bundle](bundles.md#the-coordinator-bundle)). `chi guardrails rule <id>`
says whether a rule asks on this machine now.

A bundle ships rules as `guardrails/*.yml` (the same `rules:` shape). Install
records each file's sha256; a file changed afterwards, missing, or not parsing
denies every call until the bundle is reinstalled.

## The known-names bundle

```sh
chi bundle install known-names    # or chi bundle install dev
```

installs a plugin with one `before_tool_call` hook (`chi.on`, priority 50) and a short memory. It lives in its own repo,
which has its settings and issues: [chi-known-names](https://github.com/dm1try/chi-known-names#readme). chi ships a copy
of one tagged version, so install it by name, not from the repo's address: `chi update` then keeps it current.

A local model that
once misspells a name inside a path (`jonathandoe` → `jonathndoe`)
keeps copying the wrong spelling from its context, and every call after
that fails. The hook knows the right names and compares strings: the
user's home folder name, login (`$USER`), git `user.name` words and email
local part, the repo folder name, and any names from config. A token in a
call's command, `cwd` or paths (never a write's content) that is within one
edit of a known name shorter than 10 characters, or two edits of a longer
one, is a near miss. Tokens and names shorter than `min_length` (6) are
skipped, as is a token that equals another known name. A token with a shell
glob (`*?[]{}`, as in `ls -d samagotchi*`) is not checked. In `~name` (that
user's home folder) the name after `~` is what is checked. For a name with a
digit, a token that differs from it only in digits (`ISSUE-8932` next to a
repo named `ISSUE-8926`, `run-3` for `run-2`) is a numbered sibling, not a
near miss. A name without digits still catches a digit typo (`j0hndoe` or
`johndoe2` for `johndoe`).
Three right spellings are let through: a known name after a glued `-r`
(`ruby -rNAME/x`), one followed by a backslash (`NAME\.rb`), and one with
another separator (`coffee-assistant` for `coffee_assistant`; with no
separator, `coffeeassistant` is still a near miss).
The folder name of a git worktree of this repository that is there is never a
near miss (`app-fix-b` seen from `app-fix-a`); in a worktree the main checkout's
name is protected too.

By default (`mode: reject`) the call is denied with advice in place of the
usual tail, so the model retries it corrected:

```
[execute] Error: denied by guardrail (hook known_names, bundle known-names): "johndeo" in the command is 1 edit away from the known name "johndoe". The user was not asked. Retry with "johndoe". If "johndeo" is really what you meant, say so to the user instead of retrying.
```

and the user sees one line: `known-names> rejected execute: "johndeo" looks like "johndoe"`.

`mode: correct` rewrites the call (whole tokens, everywhere they appear in
the command, the `cwd` and the paths; never in file text: a write's content
or an edit's `old_text`/`new_text`) and says so; `mode: ask` shows the call with three choices, *Correct it and
run*, *Run as is*, *Deny*; with no one to ask (`--non-interactive`) or a
dismissed question it rejects. A real near name (a folder `jondoe` next to
user `johndoe`, a login one letter from another) is caught too: list it under
`ignore:`. The hook is `on_error: log`: a bug in it warns and lets the call
through. As with every plugin, a running worker picks it up after its
next start.

The system prompt names the home directory once, with the advice to write
it as `~` or `$HOME`, so the model rarely has to spell it.

## An external guard: chi-nah

[chi-nah](https://github.com/dm1try/chi-nah) is a bundle kept in its own repo (`chi bundle install
https://github.com/dm1try/chi-nah`). Its plugin's `before_tool_call` hook (`chi.on`, chi-nah 0.2.0;
0.1.x shipped it as a class-file hook, which chi no longer loads: `chi bundle upgrade chi-nah`) asks
[nah](https://github.com/manuelschipper/nah)'s deterministic guards about every `execute`, `task_create`,
`read`, `write` and `edit`: a call nah blocks (secret exfiltration, `rm -rf ~`, `git reset --hard`,
`curl | sh`…) is denied with the guard's name and how the user pauses it (`nah nap <guard>`); everything
else goes to chi's own rules. It needs nah installed; see its README for the settings.

## Failing closed

- A config hook with `required: true`, or a bundle plugin its manifest marks `required: true`
  (`plugin:` `required: true`, for a `chi.on(:before_tool_call, on_error:
  :fail_closed)` guard, chi 0.157.0 or newer, [plugins.md](plugins.md#a-guard-that-fails-closed-on_error-fail_closed)),
  that fails to load (missing, syntax error, an unmet `requires_chi`, or for a
  plugin a sha256 that differs from the installed one, or its bundle's
  manifest.json that doesn't read) makes chi deny
  every tool call. (An older chi's class-file bundle hooks don't load at all,
  `fail_closed` or not, [hooks.md](hooks.md#class-file-hooks-are-retired).) A fail-closed hook that raises when called denies that call.
- A `config.yml` that doesn't parse denies nothing: a running session keeps its last good
  rules, a session started with it has none and says so
  ([Rules for some models](#rules-for-some-models), the end).
- Other hooks stay fail-open; a load failure is a warning.
- Every load failure is shown once, at the start of the first turn
  (`guardrails> …` in the terminal, a red line on the web).

## Participants' text in later turns

A participant's message (see
[internals/participants.md](internals/participants.md#attribution)) stays in
the history, so later **owner** turns read it. chi marks it: the wire header
above it says it is a participant's and not the owner's instruction, and the
system prompt says the same while the session has participants. Owner turns
keep every guardrail. But an owner turn that says "do what Alex said" hands
Alex's text the owner's tools: the model will act on it as the owner asked.
That is the residual risk, documented rather than engineered away: on a
session with sensitive tools, quote what you want done in your own turn
instead. A quote lowers the risk, it doesn't remove it: your line still asks
the model to act on what it quotes, with your tools, so read it before you send
it.

Within its own turn a participant's text acts, by design ([the pair boundary](#a-participants-pair-boundary)):
invite only people you would let type in your session, under your guardrails. It can also make the model *say*
what the history holds: a participant's turn sees the whole conversation, earlier tool outputs included, so invite
them to a fresh session (or a continue) when the history holds what they shouldn't read. A
line of a participant's text that looks like one of chi's own headers goes
out quoted (`(quoted) [Steer from the user, …]`), under the real one, in any
case and after any spaces, format characters (a zero-width space) or markdown leads (`>`, `**`, a backtick), at
the start of any line (after `\n`, `\r`, U+2028, U+2029, U+0085, `\v` or `\f`); chi's context-note and task
frames too. The owner's
due reminders wait for the owner's next turn: they never go into a
participant's.

## Limits

Text matching on shell commands stops accidents, not a model set on getting
around it: `sh -c`, base64, a script written earlier, `git -C` variants and
aliases can get past a regex, and these rules are built for trusted models (a
model set on getting around them is chi-nah's job). A heredoc counts as data
only for the consumers listed under [Rules in config.yml](#rules-in-configyml)
(`cat`/`tee` to stdout, `git commit`/`git tag` `-F -`, `gh`'s body and notes
files, a `"$(cat <<'EOF' … EOF)"` message): anything else keeps its body in
the text a rule sees, and a function or alias shadowing a reader in the same
command isn't seen at all. `outside_repo` covers the file tools and git
only: `sed -i`, `cp` or `cat > file` into another folder from the shell aren't
asked about, and neither is git run through `sh -c`, a script, an alias, `make`
or a folder in a variable. `!cmd` lines typed by you are not checked (see
[Who may run a session command](#who-may-run-a-session-command)). The only
real defence against an adversarial model is isolation (a sandbox, a git
identity without push rights).

Nor do they stop a file or a web page from asking the model for something in
plain words. On llama.cpp chat hosts chi only keeps such text from posing as
your message by its control tokens
([Control tokens in text](configuration.md#control-tokens-in-text-control_tokens)).
