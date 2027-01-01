# Changelog

All notable changes to samagotchi (the `chi` command) are listed here. The
format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
versions follow [Semantic Versioning](https://semver.org/); before 1.0, config
and commands may change between minor versions. How releases are made:
[docs/releasing.md](docs/releasing.md).

## [Unreleased]

## [0.232.0] - 2027-01-02

### Added

- **Answer chi's question with your next message from the phone.** When the Shortcut says "shop asks: Gross or net prices? Choices: gross, net.", run it again with Last and say "net", "two" or words of your own: that is the answer, and you hear what came of it. A question you have not heard, or heard more than 30 minutes ago, is read out first and your message is not sent; an approval still needs a full screen. The Shortcut itself needs no change ([docs/thin-clients.md](docs/thin-clients.md#the-next-message-answers-the-question)).

- **knowledge** 0.3.10: searches by meaning can use an optional gem, `chi-knowledge-ext`, that compares the question with a big catalog in C. On one machine with 62,000 chunks that step took 17 ms instead of 843 ms. Install it into the chi home's gems and restart the session's worker. `/knowledge` shows `scan: C` when it is in use; without the gem nothing changes ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)).

### Fixed

- **A repeated ask from a thin client says the question it missed.** When an answer with a question got lost on the way and the same `request_id` was sent again, chi said only "timeout". The same key sent to `last` also goes back to its own session now, when you asked another one in between, where it could run twice ([docs/thin-clients.md](docs/thin-clients.md#your-last-session)).

- **A forwarded message from a thin client is answered with only "Sent to shop."** before the answer itself, not with what the forwarding session's model wrote about it ([docs/thin-clients.md](docs/thin-clients.md#when-the-message-was-forwarded)).

Update with `chi update` (knowledge 0.3.10).

## [0.231.0] - 2027-01-01

### Added

- **A session that opens slowly in the browser now says why in chi's log.** When opening takes a second or more, one `open_slow` line has the time spent waiting, receiving and drawing; `show_slow` says when chi web or the session's worker was the slow part. Numbers only, no text of yours ([docs/configuration.md](docs/configuration.md#debug-log-file)).

- **`/continue fix the login page` goes on in a new session with that as its first message**, typed in the page or an attached terminal (`chi --remote` too): the same as the `continue →` button, and the terminal stays in its window. `/continue` alone only continues ([docs/sessions.md](docs/sessions.md#session-chains)).

- **A turn that fills the context window goes on.** When the next request would not fit the model's window, or the server refuses it as too long, chi now shortens old tool outputs in what it sends: the model reads a short pointer that says where the whole text is. Before, such a turn failed and its work was lost. A ✂ line says what was shortened, and `/edits restore` takes it back. Your messages, the model's answers and the newest steps stay whole, and nothing changes while the conversation fits. It is on by default; `llm_context.cut: off` turns it off, and `budget` also cuts at your context budget ([docs/configuration.md](docs/configuration.md#llm-context-chis-own-cut)).

- **A session can stay under a budget you choose.** `/llm-context budget 200k cut budget` shortens old tool outputs each time the context reaches 200,000 tokens, which suits a session that runs for days. Also at start with `--llm-context-budget 200k --llm-context-cut budget` (`chi` and `chi send --new`), and in the page's ⚙ panel under Context. Without `cut budget` a budget only warns, as before ([docs/configuration.md](docs/configuration.md#llm-context-chis-own-cut)).

- **The voice Shortcut now speaks the answer to a message that was passed on to another session.** Before, it heard only "Sent to shop."; now it waits there and says "From shop: …", "shop is still working." or "shop asks: …". Your Shortcut works as it is; add one step to also hear "Sent to shop." at once ([docs/thin-clients.md](docs/thin-clients.md#when-the-message-was-forwarded)). For your own client: an ask with `reply_for` answers with the other session's `session_id`, a `token` and `forwarded_from` (feature `ask_follow`). The reply there is written for the same surface. The session that passes the message on must run this chi: restart it if it is older.

### Changed

- **`/more` goes on after the step limit**, in place of `/continue` (`/more no` stops, `/more no, <reason>` says why). `/continue` now starts a new session (above), so while the step-limit question waits it only tells you to type `/more`, as `/continue yes` and `/continue no` always do; the buttons and `chi answer` are as before. Scripts and agents that send `/continue yes` must send `/more yes`.
- A continued session now starts with facts chi collects itself: your messages word for word (also from earlier links), the message that got no answer, uncommitted files, background tasks and delegates, with the recap and last answer after them.
- **A session in the middle of a long turn opens much faster over a slow connection.** chi web now compresses what it sends to the browser, and sends the running turn once instead of twice. A session you invited someone to is not compressed.

### Fixed

- The voice Shortcut now speaks a question chi asks, with its choices. Before it said nothing: the answer's `text` was empty.
- A context-overflow rollback now tells the next turn which files its tool steps wrote or edited and which tasks still run.
- loop-guard no longer denies a repeated call when its earlier results are out of the context (forgotten or dropped): the model can't see them any more, so it may ask again ([docs/bundles.md](docs/bundles.md#the-loop-guard-bundle)).
- **With git's `core.hooksPath` set, the guardrails now watch both hooks folders**: the one it names and the repo's own. Before, only the one it names counted as the repo's hooks, so a shell write to the own one went through without a question in a repo under a tmp folder or with a git folder not called `.git`; and `write` and `edit` in the folder it names were never asked about. They now ask (`git-hooks-path-write`, only you can answer), a submodule's hooks too, and a participant's turn is denied them. A `core.hooksPath` of `/dev/null` no longer makes every `> /dev/null` ask ([docs/guardrails.md](docs/guardrails.md#the-guardrails-bundle)).
- **A text chi puts back in the terminal's input no longer gets lost**, such as a message taken back with `/unqueue` or a failed prompt. If the input line was just starting again, the text could vanish; what you type in that moment stays too.

Update with `chi update` (guardrails 0.10.3, loop-guard 0.4.5, reflect 0.4.3, the core profile 0.4.8).

## [0.230.0] - 2027-01-01

### Added

- **A message you wrote in the wrong session can go to the right one.** Ask for it, and the model passes your message on with the new tool `forward`: to another session, or to a project, where it starts a new session. Your words arrive as you typed them, in a turn of their own that says where they came from, and chi web tells you when that turn is done. A stopped session is started only after your yes, an archived one never. Your words approve nothing there: a call that needs your approval still asks. A thin client's `last` goes on in the session that got the message. Restart running sessions after the update so they can take such a message ([docs/sessions.md](docs/sessions.md#forwarding)).
- **An agent can see your other projects.** `list_projects` shows the projects with chi sessions, how many wait for you, and each project's card; `project_memory` reads another project's memories and never changes them. To give a project a card, save a project memory named `project_card` whose first line says what the project is.
- The `full` toolkit declares these three tools, so its sessions read their prompt again once after the update. On `lean` the agent finds them with `find_tools`.
- For bundle authors: `ctx.projects` lists the projects with saved chi sessions, and the session's own, with session counts, waiting questions, newest activity, card and memories folder ([docs/plugins.md](docs/plugins.md)).

### Changed

- **The approval of a child session now closes by itself too when nobody is there.** When a scheduled turn gives work to a child (`delegate`) and the child needs an approval, the question closes after 30 minutes, in the child and on the card in the parent. The call is not run, the child goes on with the rest, and its reply comes to the parent. Before, both waited until you came. If you started the child yourself, only the card in the parent closes: the question stays open in the child, and your answer there still counts. In turns you start yourself nothing changes, and a cost cap, a bundle's question and the step limit still wait ([docs/guardrails.md](docs/guardrails.md#when-nobody-answers)).
- A scheduled turn no longer shows approvals of children it doesn't wait for. They stay open in those children, so a child of yours can't hold the schedule.
- `chi bundle diff` shows your changes, the new version's changes, and where they clash; `--full` prints the whole texts. The agent that merges an upgrade gets the same differences ([docs/cli.md](docs/cli.md#updating)).

### Fixed

- After a one-time schedule had fired, a later turn in that session that no person started (a finished task, a child's report) could wait for an approval without end. It now has the 30 minutes too, until you write in the session or answer a card.
- A memory hidden with `--mute` stays hidden however its name is written (capital letters, a model's own version of it), and an invalid name gets a clear error instead of a crash.

Update with `chi update`.

## [0.229.0] - 2027-01-01

### Added

- The command of a bundle that is out of the session (`/btw …` with btw in `bundle.on_demand`) now offers to load it: a **Load** button in chi web, `/bundle NAME` ready in the terminal's input. What you typed after the command is not sent, and the answer says so ([docs/configuration.md](docs/configuration.md#bundles-on-demand)).
- An agent can give a new delegate child bundles that `bundle.on_demand` leaves out: `delegate(task: …, bundles: "mermaid, wiki")`. The tool's text grew by one argument, so a session that declares `delegate` reads its prompt again once after the update ([docs/configuration.md](docs/configuration.md#bundles-on-demand)).
- chi web's start page offers a few commands while you type `/`, the ones that set up a new session: `/objectives`, `/title`, `/bundle` when a bundle is out of new sessions, and `/cap`, `/workcap` and `/coordinate` with their bundles (after `chi update`). Pick one, type the rest, and Enter starts the session with it ([docs/sessions.md](docs/sessions.md)).
- For bundle authors: `start_commands:` in the manifest names the bundle's commands that the start page offers (experimental, [docs/plugins.md](docs/plugins.md#start-commands)). An older chi ignores it.
- For a bundle that was out of the session, the agent's `plugin_reload` card says it stays in this session, after a restart too.
- **An approval given in your message.** While System 1 is still learning a rule, its card shows even for a push you have just asked for. With `guardrails.system_one.message_approval: on` such a call runs with no card when your message asked for exactly that, and its row says **auto-allowed · you asked**. Only a message you typed in a terminal or a web tab counts, up to 600 characters. The card comes back once you say something newer in the same turn: a line that goes into the running turn, a denied card or an answer to a question of the agent. Each such request counts once in the rule's record: after five the rule passes on its own, also when you didn't ask. It is off by default; `audit` only writes the judge's answer down ([docs/guardrails.md](docs/guardrails.md#asked-for-in-your-message)).

### Changed

- The agent's `forget_outputs` no longer asks before a big forget, and a delegate's session or a one-turn run is no longer refused one. You see it in the conversation and can undo it with `/edits restore`. A bundle's edits still ask, and only bundles' edits count for that. A participant's turn still can't use the tool at all. The tool's text got shorter, so a session with the `forget` layer reads its prompt again once after the update ([docs/guardrails.md](docs/guardrails.md#the-agents-forget-never-asks)).
- The agent's `forget_outputs` keeps your answers to its questions in its context, like your messages.
- An approval or a question of the model now closes by itself after 30 minutes when nobody is there: in a turn that a schedule started, or that an agent or a finished task started in a session with a schedule. The call is not run, the model is told that nobody answered (not that you said no), and it goes on with the rest; later approvals of that turn aren't shown until you answer a card or write. No answer is never an approval. In turns you start yourself nothing changes: a card waits as long as it takes. Set `session.unanswered_minutes` to change it: a number is the limit in every turn, `0` or `off` means never. The card of a child session, shown on its parent, has no limit yet: a scheduled turn that waits for it still waits for you ([docs/guardrails.md](docs/guardrails.md#when-nobody-answers)).
- In a `--non-interactive` run, a call that needs an approval is still refused, but the model is no longer told to ask you, as nobody is there: it goes on with the work that doesn't need the call and ends its reply with what was not done.
- known-names 0.2.6 is marked as a guard: chi always loads it, also when `bundle.on_demand` lists it.

### Fixed

- With `guardrails.system_one.threshold` at 0, below 0 or empty, System 1 let calls run that it had judged unsafe. The threshold must be over 0 and up to 1 now: with any other value System 1 allows nothing, and chi warns.
- **System 1 no longer answers for a call it can't see whole.** It reads the first 2,000 characters of a command, a path or a change. A `git push` that stood after a very long commit message was cut off, so the call could run with no card once the rule had a clean record. Now such a call always shows its card. So does an edit whose diff was shortened, and a plugin tool's call that shows only its arguments ([docs/guardrails.md](docs/guardrails.md#answering-for-the-user-on-mode)).
- A schedule no longer turns itself off, or counts a failure, while its session waits for your answer (an approval, a cost cap, the step limit). It goes on after you answer ([docs/scheduling.md](docs/scheduling.md#the-busy-check)).
- **An answer to a command's question can no longer approve a tool call.** When a bundle's command asked something while an approval was open, its question took the approval's place, and answering it could allow the waiting call, unseen. Now an answer counts only for the question it was given to, and the second question waits and opens when the first one is closed; a line says so when an approval waits ([docs/guardrails.md](docs/guardrails.md#ask)).
- A question that a command asked before the running turn began is shown again after you reload the page or attach a terminal. Before, it was hidden until the turn ended.
- In chi web, a command (or an edit of what the model is sent) to a session whose worker starts slowly now waits up to 10 s for it instead of 5. If the worker is still starting or stopping then, the answer says so, and that the command doesn't run twice when you send it again, instead of "no live worker". Enter pressed again while a command waits doesn't run it twice.
- `chi send --wait` (and a delegate's wait) no longer says "the worker is gone" after 5 s for a worker that is still starting: it waits on, for up to about a minute, and gives the answer. An agent that believed it sent the same work twice. A worker that died is told as gone as before.
- A message is no longer lost when its session's worker crashes after taking it but before its turn began: it waits, and the session's next start runs it, before what was sent since. This holds for the first message of a new session and for every later one, from any sender and with images. It gets one more try: if that worker crashes on it too, it is dropped. A message whose turn had begun is not run again. Nothing starts the session by itself after a crash, and it can't be archived while a message waits; a schedule on it starts it for that message, skips once and fires at a later tick. A schedule's own message isn't kept: its next firing sends it again. A dropped message ends its wait at once (`cancel_reason: worker_crashed`). When the message is kept, `chi send --wait`, a delegate's result, `ask_session` and the MCP server say so (`message_kept: true` in JSON), that it must not be sent again, and `chi send --wait` which commands start it and wait for its answer.
- When a session's worker dies before it took your message, `chi send --wait`, a delegate's result, `ask_session` and the MCP server say that the message is kept and runs at the next start. Before, some of them invited you to send it again, and the model got it twice.
- A queued message you removed with × no longer runs when a second copy of it was waiting (a retried `ask_session` can leave two).
- `chi send --wait` to a session whose worker crashed earlier no longer reports that old crash as the new message's failure when the next worker starts slowly: it waits for the answer.
- In chi web, pressing Enter twice on the start page no longer makes two sessions that both run the message. A different message sent there meanwhile stays in the box, and a short notice says that it was not sent.
- In chi web, a new session that takes a while to start no longer pulls you out of the session you opened meanwhile. Your first message still goes to the new session, and a notice with **Open** says so. The text you typed in the open session stays there.
- A command, an edit or an opened page no longer now and then gives up at once on a session whose worker is just starting ("still starting", "not live"): for a moment the new worker was taken for the one before it, which was leaving.
- In chi web, a line you send runs once, also when it is sent twice: every message and command now has an id, and chi knows it again after its worker or chi web was restarted. If you reload while a line waits for its answer, the page sends it again by itself. After a minute, or when the session was stopped or archived meanwhile, the line is back in the box instead, with its images and its Verify or Revise; if the session was deleted, its text is in the start page's box. Enter there is safe as long as you change nothing (the text, the images, Verify or Revise), and the notice says so; when the box had other text already, the page says to check the session first. A message that still waits in a stopped session stays there, and the page says so. If a message was taken back or its turn failed, the page says so and keeps the text. Lines with a secret (`/callback`, private commands) are never kept.
- In chi web, **Continue →** no longer runs while a message of the session is still on its way: a short notice asks you to wait. Before, the message could be left behind in the old session.
- In chi web, text typed while a new session starts for a command (`!ls` on the start page) is no longer erased when the command is taken.
- In chi web, a message or command that failed to send is no longer lost when you typed something else meanwhile: it comes back under your text, and your cursor stays where it was. The notice then says when chi may have it already. In a box you emptied it comes back alone, and Enter sends it as the same message. If you were looking at an older prompt with ↑, your own draft comes back first.
- In chi web, the text of a command that chi keeps out of sight (`/callback` with its one-time code, `/edits`, `/share`, `/participants`, and the private commands of bundles) is no longer saved in the browser while you type it. It stays in the box when you switch sessions, and a reload empties it. One case is still open: a bundle's private command typed on the start page is saved while that browser tab has not yet opened a session with the bundle.
- In chi web, `/callback` with its code as the first message on the start page is no longer saved as the new session's preview, the text that names the session in lists.
- In chi web, text you type while a command is on its way as a message (a command the page did not know yet) is no longer erased when the session answers.
- chi no longer says that a message "was not sent" when it can't know. If a session's worker takes a message and gives no answer, chi web, the terminal, `chi send`, `ask_session`, a delegate's follow-up and the MCP server now say that it isn't known whether the message arrived, and what is safe: a line sent again from chi web's box doesn't run twice; from elsewhere, check the session first. An agent that believed the old words sent the same work twice.
- In chi web, the notice that a `!cmd` could not be sent no longer disappears when the conversation is read again.
- chi web's start page no longer calls real commands unknown. A command alone there (`/help`) is answered with where it runs, and one of a bundle's with "No session is open, so chi can't tell".
- A new session whose first line was a `/` command (`/cap 5`) is named by your first message after it, no longer by the command. After `!echo hi` it keeps that name, as before.

Update with `chi update` (coordinator 0.15.0, cost-cap 0.4.0, dev 0.7.24, known-names 0.2.6, work-cap 0.2.0).

## [0.228.0] - 2026-12-30

### Added

- Bundles on demand: list bundles in config.yml under `bundle: {on_demand: [btw]}` and new sessions start without them, so their tools, prompt texts, commands, memories and buttons take no room. `/bundle NAME` loads one in a session, for good; `/bundle` lists what is out; `chi --bundle NAME` starts a session with it, and so does `--set NAME.KEY=VALUE`. The command of a bundle that is out answers how to load it, and nothing goes to the model. A delegate child whose toolkit comes from such a bundle gets the bundle with it. Sessions you have keep every bundle. Guards, mcp, participants and bundles without a plugin always load ([docs/configuration.md](docs/configuration.md#bundles-on-demand)).
- For bundle authors: `guard: true` in the manifest says that the bundle guards the session, so chi always loads it. loop-guard 0.4.4, cost-cap 0.3.2, work-cap 0.1.6 and slow-commands 0.2.10 set it ([docs/plugins.md](docs/plugins.md#a-guard)).

### Fixed

- known-names 0.2.5 no longer blocks the folder name of another existing git worktree (`app-fix-b` seen from `app-fix-a`); in a worktree, the main checkout's name is protected too.

Update with `chi update` (cost-cap 0.3.2, known-names 0.2.5, loop-guard 0.4.4, slow-commands 0.2.10, work-cap 0.1.6).

## [0.227.0] - 2026-12-29

### Added

- For bundle authors: `ctx.redact(text)` gives a copy of a text with common key shapes, `token=…`-like values and URL passwords replaced by `[redacted]`, and the home folder by `~`, by the rules chi uses for what participants read. It is a second line of defence, not proof that a text is safe to publish ([docs/plugins.md](docs/plugins.md#the-context-ctx)).
- For bundle authors: `after_tool_call`'s `status: "stopped"` is now documented for `execute` and `task_create` too: a stop killed the command or kept it from starting. chi has sent it since 0.173.0 at the latest; slow-commands 0.2.8 reads it instead of comparing chi's texts ([docs/hooks.md](docs/hooks.md)).
- For bundle authors: the test from `chi bundle new` also runs one whole turn in a real session.
- For bundle authors: more of what a block is handed is now stable: the service of `chi.service`, the votes on `event[:guardrail]` (`deny!`, `ask!`, `allow?`, `ask?`, `deny?`), and three keys of a message, `role` and `content` always, `kind` sometimes. `chi bundle check` also sees a wrong call written straight on `chi.service(…)` ([docs/plugins.md](docs/plugins.md#stable-for-bundles)).
- For bundle authors: what a page script calls is now stable, `runtime.sessions` with all it returns, `runtime.launch_dir`, `runtime.settings` and `runtime.data_dir` too; `runtime.turn_excerpts`, `runtime.follow_ups` and `runtime.guard_blocks` stay experimental ([docs/pages.md](docs/pages.md#what-stays)). `chi bundle check` reads page scripts now: it warns about a call or a keyword the page API lacks and about one newer than `requires_chi` admits, and a page Ruby can't read is an error. Before, it said "ok" for such a page. `chi update` says the same of the bundles you installed from elsewhere. A page may rescue `Samagotchi::Pages::Runtime::Unreadable` without a warning.
- `generation_completed` log records include server-reported written tokens (`out`) and draft counts (`draft_n`, `draft_accepted`) when sent.
- The debug log has one `session_deleted` record for each deleted session, however it went.
- `tool_call_completed` log records say how a call that didn't go well ended: `status=error`, `blocked` or `stopped`, as the session's own numbers count it. A command that exited non-zero had no mark before; `error=true` still means an `Error:` answer.
- `turn_started` log records have the turn's id (`turn_id`) and its message's (`enqueued_id`), and `question_requested` the question's (`id`), to join them with the records that follow and the session's analytics.
- The debug log has one `left_input` record for each message a killed worker had taken: `fate` says whether it runs again, was in the cut turn, or is only shown.
- `input_merged` log records name the messages that went into the running turn (`enqueued_ids`), and `interrupted_turn_settled` the message whose turn a killed worker left (`enqueued_id`), with its turn's id (`turn_id`) also when the worker died before the turn's first step.
- Pages: `runtime.turns(project:, days:) { |session| … }` gives a page your turns and their tool calls over the last days, one session at a time: who opened a turn, how each call ended, which guard blocked it, and whether a fork copied it. With `include_text: true` it gives their texts too, with known key shapes replaced by `[redacted]` and nothing of a participant's turn or of a step you hid with `/edits`. Experimental ([docs/pages.md](docs/pages.md#reading-chis-data-runtime)).
- `chi bundle install` says in one line when a page of the bundle asks chi for text of your sessions (`Page guards: this page reads text of your sessions`), and `chi bundle check` has the same as an info line. `chi bundle upgrade` and `chi update` say it only for a page that didn't read text before. It is a hint, not a gate: a page can also open the session files by itself ([docs/pages.md](docs/pages.md#pages-that-read-text-of-your-sessions)).
- knowledge 0.3.9: the Knowledge page has a table by toolkit: how many of its sessions searched, how many searches they made, and how often a search found nothing, led to an opened hit or was repeated. With `mask: true` a toolkit of your own reads `own kit 1` ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)).
- For bundle authors: the test kit's `sandbox.worktrees` makes a git repository with two linked worktrees and a plain folder, to test that what your bundle learned in one worktree is known in the other. The docs say how to choose whose a saved thing is ([docs/plugins.md](docs/plugins.md#what-am-i-saving-and-who-owns-it)).

### Changed

- For bundle authors: the test kit refuses values chi never sends. `bundle.fire` and `bundle.after_turn` raise on a value of the wrong kind and say what chi sends (`after_turn's status: is "completed" or "canceled", not "ok"`). `bundle.http` is now only the fake server, with no `call` and no `stream`: give an object of your plugin `bundle.ctx.http`. `fire` and `after_turn` also refuse an entry of `messages:` that chi never sends: string keys, no `role:` or `content:`, or another role than `"user"`, `"model"`, `"system"` and `"tool_response"` (an answer's role is `"model"`, not `"assistant"`). A bundle's test may turn red after the update; the installed bundle works as before ([docs/plugins.md](docs/plugins.md#testing-a-bundle-experimental)).
- Pages: when a page that read text of your sessions fails, only the kind of the error and the line are saved and shown, without the error's words, because they could quote that text.
- reflect 0.4.2: the Corrections page reads your sessions through `runtime.turns`. Your message after a participant's turn is only counted, since it would show their turn's answer. A session whose file of question cards doesn't read keeps its pairs. It needs this chi: `chi update` updates both.
- Pages: `runtime.follow_ups` and `runtime.guard_blocks` go away after the next release. `runtime.turns` replaces both ([docs/pages.md](docs/pages.md#reading-chis-data-runtime)).
- reflect 0.4.1: the Guards page reads your sessions through `runtime.turns`. It counts whole days and today. It no longer uses text of a participant's turn or of a step you hid with `/edits` to say that a block looks wrong, so a few blocks that looked wrong before now only count as blocks. It needs this chi: `chi update` updates both.
- ruby 0.1.3, skills 0.1.14 and decision-card 0.2.4 live in repos of their own, [chi-ruby](https://github.com/dm1try/chi-ruby), [chi-skills](https://github.com/dm1try/chi-skills) and [chi-decision-card](https://github.com/dm1try/chi-decision-card). chi still ships them: install and update them by name, as before. They work the same as the versions before them (ruby 0.1.2, skills 0.1.13, decision-card 0.2.3).
- Pages: when a bundle has the page but chi can't use it, `no page NAME` now says why and what to run: the bundle needs a newer chi, isn't installed, or its installed copy is older or can't be used ([docs/pages.md](docs/pages.md#pages-from-a-bundle)).

### Fixed

- `gem update samagotchi` no longer hangs at "Parsing documentation". The fix in 0.222.0 helped only `gem install`: an update builds the docs twice, and the second time still read all of chi's code. If an update to an older version hangs there, stop it with Ctrl-C: the new version is already installed.
- `chi bundle check` says that `requires_chi` admits a too old chi for 12 more calls and keywords, such as `ctx.tool_id`, `ctx.session_state_dir`, `ctx.peers.outbox`, `ctx.turn_running?` and `chi.tool(refs:)`. Before, it said nothing, or named an older chi than the call needs. The CI example for a bundle's own repo has a lane for the oldest chi ([docs/bundle-authoring-repo.md](docs/bundle-authoring-repo.md#ci)).
- A bundle's page no longer runs when another Ruby file in the bundle's `scripts/` was edited after the install. Before, only the page's own file was checked, so an edited helper ran. The run fails and names the file; reinstall the bundle ([docs/pages.md](docs/pages.md#pages-from-a-bundle)).
- reflect 0.4.1: one session with a path such as `~nobody/x` is no longer left out of the Guards page, and text of a tool result that looks like a guard's answer no longer shows as a guard's name. `chi update` brings it.
- A message you sent is no longer lost when chi's worker is killed (`kill -9`, out of memory) in the moment after it took the message. The next time the session starts, the message runs; one that had already joined a running turn stays in that turn. A message sent more than 24 hours before is shown in the conversation with the note that its turn was cut, and is not run. The same goes for a new session's first prompt, and for a worker that was asked to end (TERM) while it still prepared a turn ([docs/sessions.md](docs/sessions.md)).
- After a worker crashed before a new session's first turn was saved, the next worker no longer sends the text of that error to the model as if you had written it.
- A new session's first prompt is no longer lost when the session's worker crashes while it starts. The session shows the error as before, and the prompt waits: it runs once, the next time the session starts without a crash. Until then the session can't be archived, as with any message that waits ([docs/sessions.md](docs/sessions.md)). A schedule's prompt doesn't wait: its next firing sends it again.
- A stopped worker always leaves its `stop` record in the debug log. Before, a signal that came just as the worker left could end it first.
- The Running now list works again in a session whose folder was deleted (a removed worktree), when the session started no background tasks.
- loop-guard 0.4.2: an edit that differs from earlier ones only in its indentation is no longer denied as a repeat. Before, a model that tried a third indentation for a Python or YAML line could be denied with "You already ran this exact call 2 times". The same goes for the texts of `write` and `memory_write`, and for commands of several lines. In a command of one line, extra spaces still make no difference ([docs/bundles.md](docs/bundles.md#the-loop-guard-bundle)).
- When a finished task, a peer's message or a changed attached context starts a turn right after the session's worker restarted, the note about changed memories now comes before that news. Before, it came after it, so the last thing the model read was about the memory list, not what it was woken for.
- memory-history 0.1.1: on macOS, after a memory was renamed only in case (`Notes` to `notes`), the next write is recorded with its session, tool and author.
- memory-history 0.1.1: a memory file chi has no right to read is left out, with one warning, and every other change is recorded as always. Before, it stopped the history for a minute at a time, and changes made then lost their author.
- `chi update` no longer ends the row of a bundle whose new version it merged into your edited memory with the path of an internal file (`…/manifest.json`), as if something had gone wrong. The update itself was right.
- When you copied a chi project folder (`chi project init`), the sessions of the copy counted as the first folder's too, in reflect's numbers and the knowledge bundle's past sessions and attached context. Each folder has its own again, also after `chi project init --new-id` in the copy. A moved folder still keeps its older sessions ([docs/memory.md](docs/memory.md)). What the knowledge bundle already took from a copy's sessions stays in its index until you remove the `sessions` source and add it again.
- Pages: a very small number, such as a price per token, reads the same in the terminal as in chi web: `0.00005`. Before, `chi page run` and `chi page show` printed `5.0e-05`.
- `chi web`: a long whole number on a page, such as the id of a post, shows all its digits. Before, a number over 2^53 was rounded (`1739284756102938624` read `1739284756102938600`), so an id copied from the page was wrong. A page needs no new run ([docs/pages.md](docs/pages.md#what-ui-takes)).
- knowledge 0.3.9: when secrets can't be taken out of a past session's title, the refresh of the past sessions fails and says why. Before, that session was left out of the results without a word. No session's text is ever stored without that step.
- agents-md 0.1.4: a repository made inside the checkout during a session (`git init` in a subfolder, or a new worktree there) is seen at once. Before, if a file in that folder had been touched earlier, the folder's `AGENTS.md` could still be added to the conversation ([docs/bundles.md](docs/bundles.md#the-agents-md-bundle)).
- `chi update` says when the chi you typed isn't the chi home's and stays old, and what to run for it. Before, it could end on "everything is up to date" while `chi --version` stayed old. A chi older than this release can't say its version, so its row says only `older` ([docs/cli.md](docs/cli.md#updating)).
- `chi home doctor` no longer suggests `chi home set` from a chi that is older than the home's: it says how to update that chi. `chi home set` says when the new home has an older chi than the one before ([docs/configuration.md](docs/configuration.md#checking-it-chi-home-doctor)).
- mcp 0.9.10: a server no longer starts just because a session opens in another folder or worktree. Its saved tool list now belongs to its config, and the folder counts only when you set `cwd:`. Each server without a `cwd:` starts once more after the update. If a server's tools depend on the folder, set its `cwd:` ([docs/bundles.md](docs/bundles.md#the-mcp-bundle)).
- slow-commands 0.2.9: all worktrees of a repository share one list, and so do the subfolders of a `chi project init` folder, so a slow command is learned once per project. Before, each worktree learned it again. An old entry whose text starts with a `cd` to an absolute path in the checkout, or that ran in a folder outside it, is learned once more ([docs/bundles.md](docs/bundles.md#the-slow-commands-bundle)).
- When a running session's folder is deleted, such as a removed git worktree, a turn that wants a tool, or a `!cmd`, now says so: it names the folder and what to do. Before, it failed with `No such file or directory - getcwd` ([docs/sessions.md](docs/sessions.md)).
- `chi home set` and `chi home doctor`, run from a source checkout, no longer advise `chi update` for an older home: a checkout's `chi update` refuses. They name the `gem install samagotchi` command of the home's Ruby, with the home's gem folder, so it works in any shell ([docs/configuration.md](docs/configuration.md#checking-it-chi-home-doctor)).
- `chi schedule list` says when it leaves out disabled schedules: `1 disabled, not shown: chi schedule list --all`. Before, a schedule that turned itself off after too many skips or failures looked deleted. One-time schedules that already ran are not counted. The agent's `list_schedules` tool has the same line, and now gives the right reason: a schedule turned off by skips, or by you, no longer reads "disabled after N failures" ([docs/scheduling.md](docs/scheduling.md#skip-not-failure)).
- loop-guard 0.4.3: a turn that makes progress is no longer stopped for repeating an edit. When a `write` or `edit` works and is new in the turn, the counts of the other changes start again. Before, a model that put a debug line in, ran a test and took the line out a few times, fixing other things in between, was denied and then stopped. The same edit again and again, and edits that only undo each other, are still stopped. A denied change now also says that it was not run and changed nothing ([docs/bundles.md](docs/bundles.md#the-loop-guard-bundle)).
- `chi -p … --non-interactive` exits 1 when a bundle such as loop-guard, cost-cap or work-cap stopped the turn, and so does `chi bundle try`. Nothing goes to stdout, and the last line on stderr says who stopped the turn, why, and how to continue it. Before, chi printed an empty line and exited 0, so a script took the stop for a success: a script that relied on that exit 0 now sees 1. `chi -p` with input from a pipe exits 1 too, also after a Stop by a user. An interactive terminal's exit status is the same as before. `chi bundle try` no longer advises `chi --resume ID`, which couldn't find the sandbox's session ([docs/cli.md](docs/cli.md#entrypoint-scenarios)).
- `chi send --wait`, `chi answer`, the MCP server and delegates name the bundle that stopped a turn: `the turn was canceled: stopped by loop-guard`. Before, they said only `the turn was canceled`.
- `chi bootstrap` says what to do when the Markdown gem (commonmarker) has no ready-made build for your Ruby yet and building it failed: install Rust, or go on without Markdown. Before, it only advised the command that had just failed ([docs/cli.md](docs/cli.md#first-setup)).
- Recaps, `/btw`, decision cards and chi's other short side questions get their answer from Splash 1.9.3 with a model that can't turn thinking off, such as NemoChonk or Muse Glimmer. The model could use the whole answer limit for thinking, and the answer came empty or cut. chi now also sends Splash `thinking_token_budget: 0` with these requests; no other server gets it ([docs/configuration.md](docs/configuration.md#thinking)).

Update with `chi update` (agents-md 0.1.4, check-in 0.4.2, decision-card 0.2.4, knowledge 0.3.9, loop-guard 0.4.3, mcp 0.9.10, memory-history 0.1.1, reflect 0.4.2, ruby 0.1.3, skills 0.1.14, slow-commands 0.2.9, source-links 0.7.3, the dev profile 0.7.23).

## [0.226.0] - 2026-12-26

### Added

- For bundle authors: whole-turn test answers can be callables, and `session.command(line)` runs a bundle command between turns or mid-turn, including private commands; a bundle chi ships can now run whole-turn tests from its own repo ([docs/plugins.md](docs/plugins.md#testing-a-bundle-experimental)).
- Pages: when chi asks you to press a choice on a page, it can now see what you pressed. The page says so under the choices ("chi sees your choice here", with a link to the session), and right before your next message chi gets one note, such as `Period: 30 days`. chi switches this on for one page and one session, for 24 hours, with `chi page expect NAME`; pressing starts no turn ([docs/pages.md](docs/pages.md#chi-expects-a-choice)).
- The **memory-history** bundle keeps a history of your memories and skills on git: every change is one commit that says when, which session and model, and which tool made it. `/memory-history` shows the changes, compares a memory with an older version, writes out all memories as they were at a time, and forgets one memory's old versions. It is in no profile: `chi bundle install memory-history` ([docs/bundles.md](docs/bundles.md#the-memory-history-bundle)).
- reflect 0.4.0: a **Guards** page (`chi page run guards`) shows what known-names, loop-guard, slow-commands and your other guards blocked, what the model did next, and which blocks look wrong. It shows counts; press "Show: cases" to read single cases ([docs/bundles.md](docs/bundles.md#the-guards-page)). A page of your own can read the same with `runtime.guard_blocks` (experimental) ([docs/pages.md](docs/pages.md#reading-chis-data-runtime)).

### Changed

- When an unused session starts again, its first answer is no longer slow only because another session saved or edited a memory. chi keeps the memory list the session already sent, so the model server doesn't read the whole conversation again, and adds one note that tells the model which memories are new, edited or removed. With more than 20 changed memories, or when something else in the prompt changed too, chi sends the current list as before; `memory.index_on_restart: fresh` always does ([docs/memory.md](docs/memory.md#the-memory-lists-in-the-prompt)).
- check-in 0.4.1, model-notes 0.2.1, known-names 0.2.4, source-links 0.7.2 and web-search 0.2.1 live in repos of their own, [chi-check-in](https://github.com/dm1try/chi-check-in), [chi-model-notes](https://github.com/dm1try/chi-model-notes), [chi-known-names](https://github.com/dm1try/chi-known-names), [chi-source-links](https://github.com/dm1try/chi-source-links) and [chi-web-search](https://github.com/dm1try/chi-web-search). chi still ships them: install and update them by name, as before.
- **check-in is off by default** and is not in the core profile: install it with `chi bundle install check-in`; with no `bundles: check-in:` section (or an empty one), there are no cards, nudges, notices or System 1 questions. Turn it on with a section such as `check-in: {after: 50}`, or run `/checkin 30` / `/checkin on` for the current session. After adding the section to config.yml, restart a running session; `/reload` keeps the settings read at the worker's start.
- `chi web`: with an empty field, no image and no armed choice, the desktop delivery line shows only where a message goes in (and any cutting-off reason). Typing, attaching an image or arming a choice reveals its clock, size and cut details; focus alone does not.

### Fixed

- A participant's message could be refused while its session's worker was starting or exiting. The send now waits briefly and retries the whole delivery when the worker becomes available; if it still cannot send, chi says why and asks you to send again.
- loop-guard 0.4.1: `drop_repeats: on` and `drop_repeats: off` work without quotes. Before, YAML read them as true and false, and loop-guard used `log` without saying so.
- loop-guard 0.4.1: a call that differs from an earlier one in any argument is no longer denied as a repeat. Before, loop-guard did not compare some arguments, so a `memory_write` that changed only the `description` could be denied with "You already ran this exact call 2 times", and the new description was not saved. The same could happen with other tools, such as `ask_session` with the same question to another session. Two `execute` calls that differ only in their `description` still count as the same call.
- loop-guard 0.4.1: a file can be read again, and a command run again, after a file change. Before, two reads of a note, an edit of that note and one more read were denied with "it returned the same result each time", and so was a third `rake lint` after edits. Now a `write`, `edit` or `memory_write` that worked starts the count again for reads of that file and for all commands. Loops without a file change are stopped as before ([docs/bundles.md](docs/bundles.md#the-loop-guard-bundle)).
- known-names 0.2.4 no longer blocks three right spellings: a known name after a glued `-r` (`ruby -rNAME/x`), a known name followed by a backslash (`rg 'NAME\.rb'`, an escaped space), and a known name with another separator (`coffee-assistant` for `coffee_assistant`; with no separator at all, `coffeeassistant` is still blocked).
- `chi schedule run-now` works after a continue that crashed half-way: it brings the session back first, as a normal tick does. Before, it failed with `archived`, and the failure counted.
- Before, moving a chi project folder could make its old sessions and attached context disappear. They now stay available; projects without a chi id keep the previous behavior.
- `chi project init` also moves the knowledge bundle's sources and index when it gives an older project an id (knowledge 0.3.8). `--new-id` doesn't copy them: the new project starts with its own default sources.
- knowledge 0.3.8: after a project folder moved, its knowledge results could still point to the old path. They now follow the folder, and existing knowledge stays searchable; if the old folder still exists, chi leaves it unchanged.
- knowledge 0.3.8: a search now tells you once when a folder it uses is gone, with its path and when its results were last refreshed. It also says how to remove the source or add its new path; participants do not get this warning.
- `chi web`: the Model's view shows the line the model gets for a dropped step that keeps its tool calls. Before, it still showed the step's old text and thinking.
- ruby 0.1.2: when a spec file fails to load, chi no longer tells the model to check the path or the filter. RSpec's own error already says what is wrong; the hint still comes when a run really found no examples.
- `chi web`: when chi rebuilds an older or forked turn, a notice from before its first step shows at the start again, not after the last step.

Update with `chi update` (check-in 0.4.1, core 0.4.7, knowledge 0.3.8, known-names 0.2.4, loop-guard 0.4.1, model-notes 0.2.1, reflect 0.4.0, ruby 0.1.2, source-links 0.7.2, web-search 0.2.1, the dev profile 0.7.22). New and installed by name: memory-history 0.1.0.

## [0.225.0] - 2026-12-25

### Added

- `chi web`: an **Ask aside** button under each finished answer, from the **btw** bundle (0.2.0). Tap it, type a question in the message box and press Send: a side answer about exactly that answer comes as a card at the end. The conversation doesn't change, and it works for an old answer and while chi is busy ([docs/bundles.md](docs/bundles.md#the-btw-bundle)).
- `web.hidden_message_actions` hides such buttons: a bundle's (`btw`), one (`btw/aside`) or `all` ([docs/configuration.md](docs/configuration.md)).
- For bundle authors: a bundle can add its own button to an answer with `message_actions:` in its manifest, no page code needed, and its command reads the conversation up to that answer with `ctx.messages(through:)` (experimental, [docs/plugins.md](docs/plugins.md#message-actions)).
- `chi update` says when a bundle that isn't from chi has a newer version, with the command to install it: `skipped (not from chi; 0.2.2 is out: chi bundle upgrade chi-nah)`. For this it asks the `https://`, `http://` or `file://` git address you installed the bundle from for its version tags. It never asks for a password, and takes at most about 10 seconds. `--no-bundles` turns it off ([docs/cli.md](docs/cli.md#updating)).
- For bundle authors: the test kit can run whole turns with a bundle in them, with no model and no network. `start_session(dir).turn("run the specs", answers: ["done"])` runs chi's own loop, tools and hooks; your test writes what the model answers, and reads the steers, cards and lines the turn gave (experimental, [docs/plugins.md](docs/plugins.md#testing-a-bundle-experimental)).
- For bundle authors: more of a bundle can be tested on the kit alone: its page (`Samagotchi::Testing::Pages.run`), a finished answer (`bundle.after_turn`), its toolkits (`bundle.toolkit_tools`), context sources (`bundle.context_sources`) and widgets (`bundle.widgets`), another agent's open session (`bundle.announce_peer`), a saved session (`sandbox.save_session`), its log (`sandbox.log_records`), and a script that calls `chi` (`sandbox.chi_executable`) (experimental, [docs/plugins.md](docs/plugins.md#testing-a-bundle-experimental)).
- For bundle authors: three calls chi already had are documented now, so they stay: `Samagotchi::ProjectEnv.spawn_env` (the env for a command you start for the session), `Samagotchi::ProcessGroup.stop` (stops that command and what it started) and, in a `Samagotchi::Plugin::Peer` subclass, `hook_chi` (the chi another program's hook should run). `ctx.peers.outbox_add` raises `ArgumentError` with the reason when it refuses ([docs/plugins.md](docs/plugins.md#stable-for-bundles)).
- `chi desktop refresh [--dry-run]` brings the macOS desktop helper up to date and nothing else: after an edit of `kitty:` or `tmux:` it only rewrites the helper's launch file, and it rebuilds the app only when its sources changed, as `chi update` does ([docs/desktop.md](docs/desktop.md#commands)).
- For bundle authors: a bundle can bring its own terminal command. The manifest's `command:` names a Ruby script in `scripts/`, and `chi bundle run NAME …` runs it with every word after the name (experimental, [docs/plugins.md](docs/plugins.md#a-terminal-command)).
- `chi page show NAME` prints what a page shows now without running it: its choices with the one in use, its blocks, and the command that runs the page with these choices. `chi page show NAME 2` prints block 2 in full. chi's pages skill uses it to read a page ([docs/pages.md](docs/pages.md#running)).
- `chi web`: a session's id in a table of the **Schedules** and **Reflect** pages is a link now: a click opens that session, and the browser's Back returns to the page. Your own page does the same with `format: { "session" => :session }` and the full id in the cell ([docs/pages.md](docs/pages.md#what-ui-takes)).

### Changed

- Pages: `chi page run NAME --format lines` prints a walk's actors and names each field of a step: `s1 | user | does: presses Save`. Before, it was `s1 | user | presses Save`, and nothing said whether the user does or sees it ([docs/pages.md](docs/pages.md#running)).
- `chi bootstrap` sets up llama.cpp through its OpenAI API now (`api: openai`), as every other server, and its test request declares a tool: a `llama-server` that refuses tools is told to start with `--jinja`. A host you already have stays as it is ([docs/cli.md](docs/cli.md#first-setup)).
- **llama.cpp hosts without `api:`** use chi's old way to talk to llama.cpp, which a later release removes (not before 2027-01-22). Nothing changes yet, but each session on such a host says once what to write in config.yml: `api: openai` under the host. What you lose with it: the next answer may start a little later (about 0.3 s instead of 0.1 s in our test); the prompt comes from the chat template in the model file, so an old file without tools in its template may work badly; plugin and MCP tools are sent whole, which an old llama.cpp may refuse; a tool call the model breaks gets one more try, not several; `profile:` does nothing. Works worse for you? [Tell us](https://github.com/dm1try/samagotchi/issues). How to move: [docs/configuration.md](docs/configuration.md#model-server-api).
- The macOS desktop helper is a bundle now, `desktop`, and part of the `dev` profile. `chi desktop …` works as before once the bundle is there: `chi update` brings it with `dev`; without `dev`, run `chi bundle install desktop` once (the helper's row in `chi update` says so). An installed app keeps working and isn't rebuilt for this. `chi self` no longer has a `desktop` line: `chi desktop status` says it ([docs/desktop.md](docs/desktop.md#install)).
- A session whose last turn loop-guard stopped now says `stopped by loop-guard`, as for any other hook: in `chi web`'s session cards and in `chi sessions list`, older sessions too. Before, it said `looped`, and the search over all sessions found it by that word ([docs/sessions.md](docs/sessions.md)).
- `chi web`: a paragraph that starts with `Concerns O2` shows the objective as a chip on every bundle's card. Before, only on decision-card's.
- For bundle authors: the test kit is closer to real use. `bundle.fire` refuses a key chi never sends in that event and names the real ones, where a misspelled key passed before; `bundle.tool_call` also applies the bundle's own `guardrails/*.yml` rules after its hooks ([docs/plugins.md](docs/plugins.md#testing-a-bundle-experimental)).
- For bundle authors: `chi bundle check` now also warns about a call or a keyword that `ctx.chips`, `ctx.panels`, `ctx.panes`, `ctx.conversation` or `ctx.grants` doesn't have.

### Fixed

- Pages: a number in a table now reads the same in `chi web` and in the terminal. Before, an exact half could differ: 1250 was `1.3k` on the page and `1.2k` from `chi page run`, and 12.0 was `12` and `12.0` ([docs/pages.md](docs/pages.md#what-ui-takes)).
- `chi web`: the peers list now follows the cards and lines of any bundle built on `Samagotchi::Plugin::Peer`. Before, only chi's own three peer bundles refreshed it, so after a pair wait ran out another bundle's waiting chip could stay up to a minute ([docs/peers.md](docs/peers.md)).
- After `chi project init` in the folder of a running session, `/coordinate resume` and the knowledge tools now use the new project at once. Before, a session that had used them already looked in the folder's old place until a restart, so `/coordinate resume` missed a handoff saved after the init. For bundle authors: `ctx.project` is looked up on every call, and its `memories_dir` is the memory tools' folder also when the session's folder is reached through a symlink ([docs/plugins.md](docs/plugins.md#the-context-ctx)).
- For bundle authors: when `chi project init` gives a project a new id, it now also moves what any bundle keeps for that project, in a `project-<key>` folder inside a folder of `ctx.data_dir`. Before, only the skills bundle's moved ([docs/plugins.md](docs/plugins.md#the-context-ctx)).

### Security

- On llama.cpp with `api: openai`, text in files, web pages and tool results that looks like the model's control tokens (`<|im_start|>`, `<|turn>`) is no longer read as such. Before, a file could pose as a message from you, and copies of such text lost lines. chi now sends these words in another form and turns them back in answers and tool calls. It does not stop instructions written in plain words. llama.cpp behind `https` or a proxy, and other local servers: set `control_tokens: escape` on the host. A session that holds such text is read again once after the update ([docs/configuration.md](docs/configuration.md#control-tokens-in-text-control_tokens)).

Update with `chi update` (btw 0.2.0, desktop 0.1.0 (new, with the `dev` profile 0.7.21), mcp 0.9.9, reflect 0.3.1, schedules 0.1.4, skills 0.1.13, source-links 0.7.1, vibe-peer 0.1.3).

## [0.224.0] - 2026-12-24

### Changed

- New sessions start on the `lean` toolkit and delegate children on `child`, so each request carries about half the tool text. The other tools are still there: the model finds them with `find_tools` and calls them with `call_tool`. A child can no longer write memories or start children of its own. Existing sessions, their forks and continues keep their toolkit. To keep every tool declared, set `toolkit: {default: full, child: full}` ([docs/configuration.md](docs/configuration.md#toolkits)).
- `chi bundle try` runs on the `full` toolkit unless `--toolkit` names another, so the bundle's own tools are declared ([docs/cli.md](docs/cli.md#trying-a-bundle)).
- **web-search** 0.2.0: every toolkit now declares `web_search`, `lean` and `child` too, so the model can call it at once. Before, those toolkits hid it behind `find_tools`. To keep it out, `remove:` it in your kit ([docs/bundles.md](docs/bundles.md#the-web-search-bundle)).

### Fixed

- When its context is nearly full, a delegate child that can't start children is no longer told to delegate work to subagents.
- In the terminal, Tab after `@lib/` lists what is in that folder. Before, it offered nothing until you typed the next letter.
- An error in the terminal's input line no longer leaves you without a prompt and without a word. chi says what failed and shows the prompt again; if it fails again within 2 seconds, chi detaches and prints how to come back. The session keeps running ([docs/cli.md](docs/cli.md)).
- A computer clock that jumps ahead no longer empties the session list. When the last automatic clean-up seems to be more than 7 days ago, chi waits one more day before it deletes old sessions ([docs/sessions.md](docs/sessions.md)).
- In `chi web`, a session whose worker is frozen now opens after 30 seconds instead of 60.

Update with `chi update` (coordinator 0.14.1, web-search 0.2.0).

## [0.223.0] - 2026-12-24

### Added

- **reflect**: reflect on what you had to correct or repeat. Type "Reflect on my corrections: follow skill_reflect_corrections" and it suggests at most 3 exact changes, and applies none by itself. The new Corrections page (`chi page run corrections`) shows what it reads: the end of each answer and the start of your next message ([docs/bundles.md](docs/bundles.md#your-corrections)).
- A page can read those pairs too: `runtime.follow_ups` (experimental) ([docs/pages.md](docs/pages.md#reading-chis-data-runtime)).

### Changed

- When a long `read` is cut, its last line now says which lines were shown and the exact `start_line` to read on from, so the model no longer guesses.
- When a long `web_fetch` is cut, the page's text (up to 500,000 characters) is saved in the session's folder, and the last line names the file and where to read on.
- Reading long shell commands takes less than half the time, so a big session with many commands opens faster in `chi web`. The guardrails read every command exactly as before.
- Long sessions prepare each model request a little faster.

### Fixed

- When `config.yml` stops parsing while a session runs, the session keeps the last good settings and guardrail rules and says so. Before, your own rules silently stopped ([docs/guardrails.md](docs/guardrails.md)).
- `/model X --default` and `/model X --alias` no longer erase a `config.yml` that doesn't parse: they refuse, and name the line to fix.
- A chi started with a broken `config.yml` says so and names the line, instead of asking you to set a `default.model` that is already set.
- Peers: when a pairing has been quiet (`peer.quiet_minutes`), the question, the refusal and the `/claude` card now say it is still paired, so you don't pair again for nothing ([docs/peers.md](docs/peers.md#quiet-pairings)).
- Peers: when a send is refused because the pairing is quiet, chi's model no longer takes the peer as unavailable: its skill tells it to say what it would send and that the check is still missing, and never to ask you to pair again.
- Participants: a page opened or reloaded just as a turn ended could show that turn as plain rows, not drawn step by step as it ran, until the next reload.
- Participants: a command that `find` runs with `-ok` or `-okdir` now asks you first when it runs mise or direnv or makes a link, as with `-exec`. Before, it ran without asking.
- A disk that is full when a turn ends no longer stops the session: the answer is kept in memory and saved with the next save that works. Before, the session stopped and the answer was lost.

Update with `chi update` (claude-peer 0.11.1, codex-peer 0.9.1, reflect 0.3.0, vibe-peer 0.1.2).

## [0.222.0] - 2026-12-23

### Added

- A page (`chi page`) can read the sessions of every project (`runtime.sessions(project: :all)`) and up to 366 days back, as far as your session retention keeps them; before, it read one project's last days ([docs/pages.md](docs/pages.md)).
- A turn's saved numbers now say what it ran with: the chi version, the thinking level, the context strategy and the toolkit. A page can compare them; older turns show them as unknown.

### Changed

- `chi web` uses less CPU while idle: it looks for a crashed continue every 10 seconds, not every second.

### Fixed

- `gem install samagotchi` no longer hangs at "Parsing documentation": the gem builds no ri pages for chi's code.
- A schedule whose session was left archived by a crashed continue runs again: the tick repairs the session first, instead of failing with "archived".
- Two edits of a conversation (`/edits`) can no longer get the same id, where undoing one undid both.

Update with `chi update` (agents-md 0.1.3, check-in 0.3.4, knowledge 0.3.7, mcp 0.9.8).

## [0.221.0] - 2026-12-23

### Added

- The session lists say when a session still has background tasks running with no turn, also after its worker left or you stopped it: `2 tasks` on its card in chi web, `idle · 2` or `stopped · 2` in `chi sessions list` and on the status in the session bar, `running_tasks` in `--format json` ([docs/sessions.md](docs/sessions.md)).

### Changed

- **Stop all** in chi web's stop window also names and stops your own `!` command that became a background task. **Stop session only** leaves it running.
- Logs and saved records name the model that answered, also when config says `served` or an alias: System 1's judgments and runs, objective checks, recaps, broadcasts, plugins' side requests and knowledge searches. When it isn't known the record says `model_unknown` and keeps the configured word in `model_configured`.
- System 1's record goes by model: after you change the judge, or the host loads another model, each rule asks you again until that model has its own clean record. `/guardrails` shows the judge and its record, and `chi guardrails replay --model M` can build one from your past answers.

### Fixed

- A message that waits (behind a `!` command or a running turn) stays on the page when the session stops, marked `queued: runs when the session starts again`. A terminal says that it waits.
- A message sent after a waiting one is shown below it, not above.
- Stopping a session while a turn runs no longer starts the message queued behind that turn and cuts it off: it runs when the session starts again.

Update with `chi update` (knowledge 0.3.6, reflect 0.2.1).

## [0.220.0] - 2026-12-23

### Added

- The status in the session bar opens **Running now**: the turn and its step, your `!` command, background tasks and setup, each with its time and a Stop where it can be stopped. The MCP servers a session has started are listed under Services. `/running` prints the same in a terminal, and `/running stop PID` ends a background task there ([docs/cli.md](docs/cli.md#session-commands)).
- A running `!` command can be stopped: Stop on its bubble in chi web, Ctrl-C in a terminal (what you typed stays). What it printed so far stays in the conversation.
- A slow `!` command shows at once in every open tab and terminal, with `running…` in chi web until its output comes, also in a tab opened or reloaded meanwhile. A command sent while it runs says `queued: runs after this command`.
- `/stats` works in chi web, on desktop and phone: the same text as in the terminal. With no worker running it shows the saved numbers and says so.
- `/stats` and `chi sessions stats` of a running session show the last cache miss: when it was, whether chi or the server caused it, and how much was read again.
- The log says why the model server read a conversation again: `prompt_changed` names what chi changed in the prompt and why, `cache_miss` says whether chi or the server caused it ([docs/internals/prompt-caching.md](docs/internals/prompt-caching.md#reading-the-numbers)).
- `/claude` also lists the Claude Code sessions open in your other projects, each with Show and Pair. They pair only when you tap or type it. chi's note then says Claude works in another project, and what chi sends names chi's folder. Run `/claude install-skill` (Replace) once, so Claude knows what that line means ([docs/peers.md](docs/peers.md#pairing)).
- The log names a hook that took 1 s or more (`slow_step`: its bundle, event and time), and a `git` or `gh` command of github-pr that did ([docs/hooks.md](docs/hooks.md#watching-the-stream)).

### Changed

- A `!` command still running at the 120 s limit is no longer killed: it goes on as a background task and what waited for it runs. Running now shows and stops it, and chi adds a note when it ends, while the session runs. `execute.on_timeout: kill` now counts for `!` too and brings the kill back ([docs/cli.md](docs/cli.md)).
- A wrong `chi send` command line prints one line with `(see chi send --help)`, not the whole help.

### Fixed

- Stopping a session while a `!` command runs keeps the line and what it printed so far. Before, both were lost.
- chi web's stop on a background task no longer signals a process chi can't confirm is that task's. Before, it could stop another program that had taken over the process id.
- chi web: the answer to a command you type (`/help`, `/stats`, `/running`) shows from its first line. Before, a long one could show only its last lines, or land out of sight.
- chi web: a page that stands at the end stays there when you type `/help`, `/stats` or another command in a second tab or a terminal. Before, the answer grew out of sight, and the page no longer followed what came after.
- chi web: a `!` command typed with a space after the `!` (`! ls`), or two sent one after the other, no longer shows its output twice.
- chi web: a session with long answers or code, opened from another one, stands at its very end instead of a few lines above it.
- chi web on a phone: a tap outside an open sheet only closes it. Before, the tap also pressed what was under it, for example `+`, which left the session.
- chi web on a phone: a continued session with no message yet gives its message box the full width, and a long draft there is no longer cut off after a reload.
- Only one `chi update` runs at a time, chi web's included. Two at once could break each other's gem install. The second says another update is running and stops; an automatic one tries again later.
- When the gem install fails, `chi update` and `chi bootstrap` show gem's own error, not the last line of a backtrace.

Update with `chi update` (claude-peer 0.11.0, github-pr 0.6.8, mcp 0.9.7, the dev profile 0.7.20).

## [0.219.0] - 2026-12-22

### Added

- A fourth `llm_context.apply` rule, `hard_edge`: staged trims wait until the prompt about to be sent is at/over 95% of the window (or a model forget takes the whole queue with it), never at turn end. At/over 95% of a smaller context budget, small trims still wait until they free at least a tenth of what the server would re-read.
- chi web: an open page says when its script ran somewhere else (a terminal, an agent, a schedule, another tab): "new result, tap to see", or "the last run failed, tap to see", at the bottom. The tap shows the stored result and runs nothing. The Pages list's times follow every run ([docs/pages.md](docs/pages.md#in-chi-web)).
- chi web: when you come back after 45 minutes without a touch on any chi page, one list says what needs you, what you were in the middle of, what finished and what still runs. Phone and desktop share it. It folds to one line when you start working, and stays until you have been through it or close it ([docs/configuration.md](docs/configuration.md#while-you-were-away)).

### Changed

- chi web: scrolling with a wheel or trackpad counts as being at the page, so your phone stays quiet while you read.
- Under `llm_context.apply: payoff`, a small automatic trim over 95% of the context budget now waits too, until it frees at least a tenth of what the server would re-read or the turn ends; only at/over 95% of the model's window does it go in at once. Before, a session over its budget could re-read almost the whole conversation for each tiny trim.
- After a request that didn't fit the model's window, waiting trims stay due until a request succeeds (a failed, stopped or cut one no longer uses that up), and a reply cut short by a full window makes them due as well.
- When a host refuses a request as too long and context trims are waiting, chi applies them and asks the same step once more (`↻ retrying (conversation too long, trimmed)`), so the turn keeps its work. With nothing waiting, or when the second request is refused too, the turn fails and is rolled back as before.
- In the web, each delegate in a card's "N delegates" list shows its live line under its title, as the card does: the running step or the command that waits for approval with its age, the answer's first sentence, or how the turn failed or was canceled.
- The coordinator skill (coordinator 0.14.0) merges the way the repo does instead of always `--ff-only`, asks before outward steps (push, PR, tag, release), sees that a squash-merged branch is already in, and drops a leftover daily-review line. An installed copy edited by hand in step 6 may need a 3-way upgrade fix (`chi bundle upgrade --agent`).
- A new session on a model its host doesn't list says so in its conversation, as a yellow line on every screen, not only in the program that started it. In chi web's create answers (and `chi send --new`'s stderr) that line is now one of the `notice_lines` (`notice:`); `model_warning` has only the lines that couldn't be saved, so a script that looks for a mistyped model must read both. The configured default, a delegate or fork on its parent's model and a continue on the same model are no longer checked.
- `chi scratch --model X --thinking L` and a plugin's fork onto another model fit the thinking level and context budget to that model, as other creates do, with a line in the conversation.
- `chi -p … --non-interactive --resume ID --model X` no longer changes the session: a thinking level or context budget that X can't take is fitted for that run only, and stderr says so with `(this run only)`. Before, the session kept X's limits though it stayed on its own model.
- When a host loads another model by itself (`main:served`), your session's thinking level and context budget stay as you set them. A line says when the new model's window is smaller than your budget. Before, they were rewritten and didn't come back with the old model.
- The settings a `/model` changes are said once, as lines in the conversation; its reply no longer repeats them. `chi -p "/model X" --non-interactive` prints the lines on stderr.
- After a provider refused images, `/model X` tries them again with the next message, also when X is the model you are on. With images in the conversation it asks first and says so. Before, only a worker restart helped. The refusal of a new image names that `/model`.

### Fixed

- A mistyped model given to a terminal's `chi --model` or on the web's start page no longer starts a session without a word.
- A new session from `chi --remote` no longer shows each model-switch line twice (a `chi send: notice:` line, then the same line in the conversation).
- When a continue falls back to the default model because the previous model's host is gone, the new conversation says so. A schedule's chain fell back without a word before, and elsewhere only the program that made the continue said it.
- A model switch in a session whose own thinking level already fits the new model no longer loses the other lines: the context budget is lowered to the new window, and images the model can't see are named.
- A switch to a native host, or to a host whose model list can't be read, lowers a context budget that is over the window config.yml gives (`window_tokens`). Before, the budget stayed too large without a word.
- A one-shot resume with both `--thinking` and an alias's `--model` runs at the level you typed; the alias's own level cleared it.
- `chi -p … --non-interactive --model X` warns when the host doesn't list X, for a new session as other creates do, and with `--resume ID`.
- Thinking `off` on a model that always thinks but lists no levels is reported as that, not as "doesn't say which levels" with a sampling hint that wouldn't help.
- A turn's first context estimate no longer jumps after a short turn: a long prompt could read as several times its size (115% for a true 15%), and every waiting trim went in for nothing.
- On chat hosts, the context estimate counts only the images the request sends: none of a trimmed output, none for a model that can't see images.
- Gemini's and Copilot's messages for a too long prompt are recognized as such.
- A model switch no longer says images "will be sent as text lines" when they already are, because the current model's provider refused them. When a host goes back by itself to a model that refused images, a line now says they go as text.
- The web's "Switch model" button (and any other button that applies a costly change) works right after a turn too. Until the turn moved up into the conversation, a click did nothing.
- `chi -p "/thinking …" --non-interactive --resume ID --model X` (also `/llm-context`, `/reasoning-history`, `/toolkit` and other commands that save the session) no longer makes X the session's model: `--model` is for that run only.
- `/stats` counts only network retries under `retries:`, as documented: a reply that was only an unreadable tool call, asked again, no longer adds one.
- One session file that can't be read no longer stops every schedule: only the schedule waiting on it fails (`session file damaged`), and the others fire.
- `chi schedule add` on a session whose file is damaged says so in one line instead of a Ruby backtrace; `chi schedule edit --if` works on one.
- `chi bundle status`, `diff`, `uninstall`, `upgrade` and `install` of a bundle whose `manifest.json` can't be read say so in one line, with the way to repair it, instead of a Ruby backtrace.
- `-h` and `--help` after each `chi sessions` subcommand print the usage; `list`, `stop`, `restart`, `prune`, `clean`, `stats` and `migrate` called them unknown options. `prune --keep-status` refuses a flag as its value (`--keep-status --dry-run` deleted for real).
- `-h` after a `chi bundle` subcommand prints its help, as `--help` does; it was taken as a bundle, a file or an unknown flag (`chi bundle install -h`: "source does not exist").
- "Session file corrupted" stays on one line; it could break in two where the file broke off.
- The terminal says why the worker refused a prompt (an image it can't take, say) instead of a code such as `bad_images`.
- chi web's one-line headlines and step titles keep a file name such as `__init__.py` as written; it read `init.py`.

Update with `chi update` (coordinator 0.14.0).

## [0.218.0] - 2026-12-21

### Changed

- Switching to a model that can't see the conversation's images now says so: a line in the `/model` confirm box, or a notice when nobody answers (Continue, `--model`, a served model change, a one-shot `--resume --model` on stderr). Settings don't change.
- A new session keeps the thinking level you give with the model: a model alias with its own level no longer clears it on a create (local, web, ask, remote, one-shot). Continue and `/model` keep the alias rule.
- Near the context budget (the top context bucket), a small automatic trim no longer forces the server to read the whole conversation again: it waits until it frees at least a tenth of what the server would re-read, or until the context reaches 95 %. Forgets you or the model ask for still apply at once. A held trim is logged once, and `llm_context_apply` log lines name the first changed entry (`entry=`).

### Fixed

- After a provider refuses images, later turns for that model send earlier images as text lines instead of failing every turn; the refusal lasts until the worker restarts (`vision: false` makes it lasting).
- Create-time model-switch notices are saved once and returned as `notice_lines`, so the "thinking cleared" line no longer shows twice; `model_warning` keeps real warnings and lines that couldn't be saved.

## [0.217.0] - 2026-12-20

### Added

- The bundle test kit's Install result reports the bundle's services and judgments.

### Changed

- A model switch now asks before it changes what a setting you set in the session does: a thinking level the new
  model doesn't offer moves to the nearest one, `off` on a model that always thinks becomes its lowest effort, an
  alias with its own thinking clears yours, and a context budget above the new model's window drops to the window.
  The confirm box lists each change (also in a session with no reply yet), and Apply writes the new value into the
  setting. A switch nobody answers (Continue, `chi send --new --model`, `--model`, a host serving a new model) applies
  it and posts a line. Values that come from defaults never ask.
- A model that always thinks gets its lowest effort when thinking is `off`, instead of a refused request and a resend
  at the model's own default; its thinking levels no longer offer `off` (OpenRouter's `reasoning.mandatory`).
- A host refusing a sampling field now says so in a notice, not only in the log.

### Fixed

- A host whose model list fails no longer holds a turn for seconds: the list is asked once, and the last good list
  is kept.
- A resumed session whose alias points to another alias sends the same model as before a setup change.
- A plugin command's parameters keep a later bare `--` as a word; only the first one ends the options.

## [0.216.0] - 2026-12-19

Run `chi update` for the bundles below: vibe-peer 0.1.1 (outbox and hand-over fixes; reinstall its Vibe plugin
with `/vibe install-skill`), knowledge 0.3.5, github-pr 0.6.7 and decision-card 0.2.3 (safe reloads), and the dev
profile 0.7.19.

### Changed

- vibe-peer 0.1.1: the install card says that without the two allowlist lines Vibe asks before each chi command;
  after a turn-end hand-over, a line under Vibe's answer names what chi sent (reinstall with /vibe install-skill).
- The web's peer popover marks a message still waiting for a peer (Vibe) to pick it up as "not handed over", and its
  sends line counts them ("1 not handed over yet") instead of calling them sent.
- `/model ALIAS` keeps the model the alias named at that moment: changing the alias in config.yml no longer moves a
  running session; Continue and new sessions follow the change, as a resumed session already did.

### Fixed

- `/edits drop`, `/working-set drop` and a plugin's edit no longer say an output was dropped when chi can't cut it
  out of its batch (it was still sent to the model); they refuse it and say why.
- "Don't send" on a step whose result loaded tools no longer keeps sending the model's text and thinking of that
  step; only its call stays.
- A plugin's edit or restore of what the model is sent, made between turns, now shows its ✂ line with the cost, in
  the page and the terminal, as the agent's edits do.
- An edit that meets a conversation changed since it was read saves nothing and asks you to run it again, instead
  of losing a message.
- A `/reload` that fails after its switch, or whose old services fail to stop, still stops the old version's setup
  tasks, starts the new ones and updates the web's participant view; its reply names the failed step.
- A `/reload` whose switch fails half way puts back every other part of the old version even when one part fails to
  go back.
- A reload no longer leaves a bundle's old job running beside the new version: knowledge waits for its embedding
  pass, github-pr for its pull request lookup or refresh (both refuse the reload and say why), and decision-card
  cancels its question in flight.
- vibe-peer: the outbox keeps the last 20 handed-over messages (the `/vibe` card shows the last 10); a long Vibe
  answer no longer holds back the turn-end hand-over; an outbox error on Continue no longer drops the other peers'
  unread note.

## [0.215.0] - 2026-12-18

### Added

- Pair chi with Mistral's Vibe CLI (`chi bundle install vibe-peer`): messages wait until your next message in Vibe,
  or the end of its turn.

### Fixed

- Terminal QR codes no longer show light stripes between rows in macOS Terminal, making them more reliable to scan.
- chi recognises Mistral's Vibe CLI (`VIBE_SESSION`): its `chi send` messages are Vibe's, not yours, and its answers
  follow the agent rules.

Update with `chi update` (the new vibe-peer bundle 0.1.0: `chi bundle install vibe-peer`).

## [0.214.0] - 2026-12-17

### Added

- Model aliases (`model_aliases:` in config.yml) are in the web's model picker, right after Recent: each shows the
  model it stands for and its thinking level, search finds it by either name, and one whose host is down or missing is
  greyed out. The alias you picked is the name shown in the session bar, `/model`, the terminal's status row and
  `chi sessions stats`, with the real model beside it.
- Three more thinking levels, minimal, xhigh and max, everywhere a level is set. A level the model doesn't have runs at
  its nearest one (the higher of two equally near), always with a warning.
- `/thinking` and the web's ⚙ Thinking row show the levels this model has, and where a missing one runs
  (`thinking: max (session), runs at xhigh on this model`).

### Changed

- A session keeps its model alias in its continues, delegates, Verify fresh and plugin forks. If you point the alias at
  another model, the next continue follows it and says so; if you remove it, the continue uses the saved model.
- Picking an alias that has its own thinking level (`models: <alias>: thinking:`), with `/model` or for a continue,
  clears the session's level; the notice names both.
- Switching between two aliases of one model leaves a line in the conversation, and asks first when the new settings
  would restart the prompt cache.
- The `execute` tool's text names the task tools only when the session has them.
- `/reload`'s trial question names the manifest.yml keys that differ.

### Fixed

- `/model` in a running session accepts a host you added to config.yml after the session started, instead of failing or
  sending the request to the default host. A host you changed still needs a restart.
- A `/model` that failed (unknown host, missing model) leaves a warning line in the conversation, kept after a reload:
  `still glm; deepseek-max: <the error>`.
- The forget_outputs warning measures its limit against what the turn sent at its first forget.
- guardrails: chi also asks when an `/edits` restore, drop or apply reaches a session through `chi send` on stdin, or
  through `-p` with `--attach` or `--resume`.

Update with `chi update` (guardrails 0.10.2).

## [0.213.0] - 2026-12-15

### Added

- The working set shows which earlier search found a file, memory or URL: a "found by knowledge_search · t3·s2" line
  under its row (`/working-set` adds "found by knowledge_search t41" at the line end). In chi web the step tag jumps
  to the search's row when it is still on the page. chi knows the order, not the reason: it says "found by", never
  "because".
- Plugin tools can call `ctx.found` to say which files, memories and URLs their result listed. knowledge 0.3.4 reports
  its hits; web-search 0.1.1 reports its result URLs, so a later `web_fetch` of one is marked.

### Changed

- The big-forget card counts a step-limit Continue with its earlier turn; two near-half forgets now ask first.

### Fixed

- A working-set peek of long plain text (a fetched page) scrolls inside its box instead of running under the
  "Open the timeline · go to the call" line.

Update with `chi update` (knowledge 0.3.4, web-search 0.1.1).

## [0.212.0] - 2026-12-15

### Added

- A config kit (`toolkit.kits`) may take `tools:` — a closed kit whose tools are exactly the list (built-ins
  stay open): nothing comes from a base, tools not listed are not declared, not reachable and never named in a
  prompt line, and a name in `tools:` that no tool has warns once at worker start. Under the `forget` layer the
  layer's tool (`forget_outputs`) still comes with the layer. A kit that lists `call_tool` is the lazy form — the
  rest of the session's tools are reachable through `find_tools`/`call_tool` (group `chi`), as on an open kit —
  while `find_tools` alone is ignored with a warning. `base:` and `tools:` together, or a `tools:` that is not a
  list, leaves the kit out with a warning.
- A memory kit (`toolkit_<name>.md`) may take `tools:` the same way, and a bundle may declare one with
  `chi.toolkit(tools:)`: a closed kit exactly like a config kit. `base:` is optional in `chi.toolkit`;
  exactly one of `base:` or `tools:`, both or neither is a load error.
- `/toolkit`, the 🧰 chip and the start page's 🧰 list say a closed kit's list ("declares only: …") and never
  the tools it leaves out. The toolkit report grades a closed kit by its list (a kit that lists `call_tool`
  reaches everything it doesn't remove), the same way the kit declares tools: an `:always` tool counts only when listed.
- The long-`execute` words (the hand-over line and the kill-mode timeout hint, and the slow-commands deny's
  advice) name only the task tools the turn declares — `task_wait`, `task_stop` and `task_create` — and, when
  none is declared, ask to check the task's log and exit-code paths with `execute`, never promising a new turn.
- Under the `forget` layer, `forget_outputs` forgets whole steps (`steps`: the first keeps its call and the note,
  the others are left out) and the agent's old answers (never its last one, never your messages), lists the agent's
  context with sizes and costs (`list`), answers a `dry_run`, and restores a whole edit by its id. When the agent's
  forgets in one turn would stop sending more than half of what the turn sent at its first forget, you get a card
  first (rule `llm-context-wipe`, Allow once or Deny; refused where nobody can be asked) (docs/guardrails.md).
- `/edits` lists the edits of what the model is sent (what the agent forgot, what you or a plugin dropped or
  replaced, chi's stubs of outdated outputs): the newest turn's edits with who made them, what they cover, their
  size and note, then one line per older turn. `/edits restore ID` sends an edit again, whole; `/edits drop REF…
  [NOTE]` stops sending a tool output, a whole step (`step:t41`) or any other entry. A change asks nothing first,
  says what it frees and what the next turn reads again, waits for a running turn's end, and is yours only: an
  agent's line is refused (docs/cli.md).
- chi web has the same as `GET` and `POST /api/sessions/:id/edits`: the list (no worker started for it), and a
  change or a `dry_run` with its cost (docs/internals/llm-context-edits.md). A worker that runs an older chi
  answers "restart it".
- The guardrails bundle (0.10.1) asks before a shell line posts to a session's `edits` route too (rule
  `chi-command-http`), and before `chi send` sends a session an `/edits` change (rule `chi-send-edits`,
  only you may allow it).
- chi web shows what the model is sent: a session with edits has a ✂ chip in its bar (`✂ 37`; on a phone, the ⋯
  row "Edits · 37"). It opens the list of edits — the newest turn open, who made each edit, what it covers and
  frees, and Restore with what it costs — and the switch between **Everything** (the conversation as it happened)
  and the **Model's view** (each edited part shows what the model reads in its place, the steps it doesn't get are
  gone, and a line pinned above the conversation says so). The view is kept per session in this browser
  (docs/internals/web-frontend.md, "The two views and the list of edits").
- chi web: select text in an answer, a message of yours or a tool row, and the selection bar offers **Don't send to
  the model…** (on a phone, "Don't send…"). It asks why (the note the model reads in its place; a tool row also
  asks: this output or the whole step) and says what it frees and what the next turn reads again, counted by the
  session's worker (it starts the worker; "counting…" until it answers, and the button already works). Don't send
  runs `/edits drop REF "NOTE"`; during a turn it waits for the turn's end ("queued: runs after this turn"). On
  something already not sent the pill reads **Not sent: show the edit** and opens the list at that edit.
- chi web: an opened edit in the list has **Show in the conversation**: the Model's view as it was after that edit,
  with its place outlined, and ‹ › on the pinned line ("Model's view · after edit 12 of 37") to the edit before
  and after (docs/internals/web-frontend.md, "Asking from the page, walking through the edits").
- Plugins: `ctx.conversation` reads and changes what the model is sent — `entries(kind:)` (each entry's ref, size,
  state and the text the model reads), `edit(ops, note:, dry_run:)` (drops and replaces, shown as the bundle's
  edits) and `restore(batch)` (its own edits only). From a hook on the turn or a command between turns; a thread
  of the plugin's own, a command during a turn, `before_turn` and a participant's turn raise
  `Plugin::ConversationError`. A change to a message that is not the model's asks first (new user-only rule
  `llm-context-edit`), and so does one that would stop sending more than half (`llm-context-wipe`). The test kit
  gets `bundle.set(conversation:)`, `bundle.conversation`, `bundle.edit_answers` and `bundle.edit_asks`
  (docs/plugins.md, "Editing what the model is sent").
- Hooks: `after_tool_call`'s event names the output's id (`tool_id`, "t41"), the ref `ctx.conversation` takes.
- loop-guard 0.4.0: `drop_repeats` (`log`, the default, `on`, `off`) leaves a step whose calls repeated an earlier
  call with the same result out of what the model is sent (the first stays); `log` only writes what it would drop
  (docs/bundles.md, "The loop-guard bundle").

### Changed

- After you Revise an answer, the model is no longer sent its earlier version: when the Revise turn completes, chi
  drops the old answer by itself (its prompt and steps stay sent), with no question first. The turn's ✂ line says
  it with what the next turn reads again (`✂ chi dropped 1 answer · frees ~1.2k tokens. The next turn reads …`),
  the log has the record, and `/edits` and the list of edits show it as chi's ("revised in turn 8"); Restore sends
  both versions again. A session that holds such a drop and is run by an older chi sends the old answer again
  (docs/internals/llm-context-edits.md, "chi's own drop").
- chi web: every item of a session's conversation carries its ref (`#57:3fa2`, `step:t41`) and a turn's end read
  names its prompt's and answer's, with or without edits (they were only sent once the session held an edit); a
  first turn's bubbles get theirs while they are still on the stage. A tool row carries its output's id. The list
  opened at an edit of a turn behind "Older turns…" shows the older turns.
- `/edits drop` reads a quoted word as the note, never as a ref: `/edits drop t9 "t41"` drops t9 with the note
  "t41" (it dropped t41 too), and a quoted ref alone (`/edits drop "t41"`) now answers the usage; write refs bare.
- chi web no longer puts a ✂ line on an edited tool row of a reloaded turn: Everything shows the conversation as it
  happened, and the Model's view shows the row's stub in place of its output. A turn's own ✂ line stays; a tap on it
  opens the list of edits.
- Groundwork for editing a session's conversation: an edit can now ride on any entry (a message, an answer, a whole
  step), as a drop, a forget or a new "send this instead" replace, and chi sends it marked with who made it. A
  dropped step is left out of the request whole, with one line on the result before it. Nothing changes for
  sessions without such edits (docs/internals/llm-context-forget.md, "Edits on any entry"). A session that holds
  such edits, opened by an older chi, sends the dropped entries again, a dropped message of yours too.
- What you or a plugin hid or masked in a session's conversation also stays out of the side requests: the recap,
  a plugin's `ctx.messages` and `ctx.sessions.read`, the hooks' messages, the objectives checks, the context judge,
  the continue note, a block fix, `chi broadcast`'s card and a page's turn excerpts read it as the model does. A
  fork from `ctx.messages` never holds the original, a recap that covered it is made again, and a block fix of a
  hidden answer is refused (docs/internals/llm-context-forget.md, "Hidden or masked text and the side requests").
- Before a cache restart (`/model`, `/thinking` and the other settings that ask first) the question says how much
  of the last request was cached and, with a configured price, what reading it again costs: `(about 182k tokens,
  176k of them cached now, ≈$0.27)`. The agent's `plugin_reload` card says that the next turn reads the whole
  conversation again when the bundle's tools or prompt text change.
- `/reload NAME` lists every kind of thing the new version registers, and the agent's reload card names invited
  people only when the version registers an audience. decision-card 0.2.2: an open `/short` says "reloaded" when
  chi reloads the bundle.

### Fixed

- mcp 0.9.6: a server start cut short by a reload logs one info line, not a failure warning.

Update with `chi update` (decision-card 0.2.2, guardrails 0.10.1, loop-guard 0.4.0, mcp 0.9.6, slow-commands 0.2.7, the core profile 0.4.6).

## [0.211.0] - 2026-12-13

### Added

- Participant views reload without restarting the session; people watching see their pages redraw.
- Plugin judgments reload without restarting the session; changed questions are tracked as a new digest.
- MCP tool sources swap on reload; mcp servers restart cold, and a waiting sign-in refuses it.
- Plugins' services can reload cold: new services start before the old version's services stop.
- Reloading a peer bundle swaps its peer names too; dropped names' pairings stay, and their messages
  wait until redeclared.
- Reloading a bundle also swaps its toolkit declarations atomically; a reload asks first when it changes the
  toolkit this session is on.
- A plugin can say how it takes a reload on the fly: `chi.no_reload(why)` (never), `chi.on_reload { … }` (raise
  `Samagotchi::Plugin::ReloadRefused` to say "not now", 2 s to answer) and `ctx.reload` (what the new version
  replaces). A refusal changes nothing and shows the plugin's own words; a test bundle can always go `--out`
  (docs/plugins.md, Reload).
- The agent can ask to switch a plugin's version (`plugin_reload`: a test bundle from a folder, back, to a hash that
  ran, or out). Every switch shows a card with the exact version, only you can allow it, and it loads at the turn's
  end; the agent then gets the result (docs/plugins.md, Loading, and when it fails). The card says the plugin may add
  prompt text. A delegate can't ask (its parent's user switches), and the `child` toolkit removes the tool. Its
  refusals name the agent's own call (`plugin_reload(bundle: "probe", out: true)`), never a `/reload` line; what you
  read for `/reload` is unchanged.
- The `plugin_reload` card and `/reload`'s answer name the files a plugin loads with `require_relative`, as a hint:
  they are not on the card, and a second load keeps their first copy. `chi bundle check` warns of one
  (`require-relative`): list the file under `plugin: parts:`.
- `chi self plugins NAME` names what that plugin registered when it loaded: its commands, tools, hooks and the rest,
  so the agent can check what a test bundle brought in.
- `/reload NAME` loads a plugin with prompt sections (inline-widgets, mermaid, a test bundle that teaches the model its
  tool) without a restart. A changed text asks first, since the prompt cache restarts once; a code-only change asks
  nothing. A new section that fails to give text is refused, and the running version keeps its text.
- Plugin setup tasks run again after a reload and can skip repeatable work with `ctx.reload`.
- `chi judgments report` names the question versions its runs span, one line before the counts (newest version last), and `--digest PREFIX` limits it to runs of one version.

### Changed

- `chi home set` lists what should follow the move (the desktop helper to upgrade, the chi script tools run), as `chi home doctor` does.
- chi web's forms show a field's `description:` behind an ⓘ next to it (tap or hover).
- The coordinator bundle (0.13.0) no longer declares `objectives` or asks the model to use it: a coordinator gives its children their goals in the delegate prompt.
- `call_tool` on a tool the session declares (`call_tool(tool: "knowledge_search")`, `chi/knowledge_search`, `forget_outputs`) runs it as the direct call, through the same guardrails, approvals and hooks, instead of refusing it; `tools.call_tool_declared: reject` keeps the refusal ("call it directly"), now for `forget_outputs` too instead of a list of unrelated tools.
- A `call_tool` row's label names the source of the tool it calls (an MCP tool's `mcp`, also while its server still starts), none for chi's own tools and misses; it used to say `mcp` for every call.
- `call_tool` with no tool name says how to call it, and names the declared tool whose arguments it was given ("call forget_outputs(…) directly").
- The guardrails bundle (0.10.0) asks before a `curl`, `wget`, `http` or `xh` line posts to a session's `/command`, `/turn` or `/ask` route (rule `chi-command-http`, once, only you answer it): such a post runs a session command, `/reload` among them, as if you typed it.

### Fixed

- A pairing that starts or ends adds a non-waking note to the conversation ("Paired with a Claude Code session
  (folder F)…", "No longer paired with Claude Code (unpaired)." or "(its inbox is gone)."), so the agent sees a
  pairing at its next turn; a read of a message number past the newest one says the not-yet-answered wording while
  a peer is paired ("No message #N … yet: a Claude Code session is paired; its answer arrives as a note."), instead
  of "Error: no message".
- Plugin reload answers say setup was stopped only for init tasks that were starting or running.
- Toolkit reload answers now name kit changes accurately and explain that running children keep their own kits.
- Plugin reload reports now use accurate registration totals for capped name lists, cap approval cards at 20 manifest
  files with the full total size, and preserve differing manifest keys when a trial folder is applied by hash.
- A plugin's prompt section that starts failing after its version loaded now marks that version failed, as a failing
  hook does: you see one line (the prompt keeps the section's last good text), the model gets a note once when there
  is a way back, and `/reload NAME --back` skips that version (`--list` and `chi self plugins` say
  `marked failed (prompt section NAME …)`). A kept version that ran and is refused at `--back` because its section
  fails now is marked too, so the next `--back` goes to the good one before it.
- `chi self plugins` no longer says "installed after it started" and "unknown ()" for a test bundle the agent's
  approved switch waits to load: it says "not loaded yet (a test bundle, not installed)".
- The guardrails bundle (0.10.0) no longer asks about a line that only names a foreign `http://` URL ending in `/answer`, `/turn`, `/ask` or `/command` (`git clone http://host/turn`, `echo http://x/ask`). `chi-answer-http` and `chi-command-http` ask for an HTTP tool run as a command (`curl`, `wget`, `http`/`https`, `xh`/`xhs`, any case, also continued over lines) or for a URL to chi's own server (localhost or `/api/sessions/`), so a `python3 -c`, `node -e` or `ruby -e` line posting there asks too.
- **cost-cap** 0.3.1: a check that raises with a cap set (a bug, a surprising cost) stops the turn the way the
  cap does, with a card and a log line, instead of letting the generation go on with the cap not enforced;
  with no cap it logs only. Run `chi update`
  ([docs/bundles.md](docs/bundles.md#the-cost-cap-bundle)).

Update with `chi update` (cost-cap 0.3.1, the coordinator bundle moves to 0.13.0, guardrails to 0.10.0, mcp to 0.9.5).

## [0.210.0] - 2026-12-12

### Added

- `/reload NAME` in a session runs bundle NAME's plugin as it is on disk now, from the next turn on: after
  `chi bundle upgrade`, after an edit to a `--dev` bundle, or for a plugin that failed to load at the start. When it
  can't (an error in the file, a plugin with services such as mcp), it says why and the old version keeps running.
  A change to the plugin's tools asks first, as `/toolkit` does. Open terminals and web tabs offer the new commands
  at once.
  - `/reload NAME --from PATH` tries the plugin as it is in a bundle folder you are editing, without installing it;
    `/reload NAME --back` goes back to the good version that ran before, and `/reload NAME --to HASH` to any
    version this worker ran. Going back reads no folder, so it works after the folder moved on or was deleted.
    `/reload NAME` loads the installed one.
  - A version whose hook fails says so once, with the ways back. Nothing switches by itself.
  - `/reload` lists the plugins (the version that runs, where it came from, the version on disk when it differs),
    `/reload NAME --list` the versions this worker kept, and `/reload NAME --save DIR` writes one version's files
    into a new folder.
  - Tried versions live while the worker runs. When the worker leaves during a trial (a restart, an idle exit, a
    continue), the next one runs the installed version and says so once.
  - After a question about a tool change, the line that applies it is `/reload NAME --to HASH --yes`.

### Changed

- In a terminal, a session command's answer (`/thinking`, `/toolkit`, `/reload`, a bundle's command) starts with a dim
  `chi>`, no longer the cyan `model>`: the model did not write it.

### Fixed

- A terminal that attaches to a running session (or whose worker restarts) shows the warnings the worker gave at its
  start, such as a `memory>` line, as the web does.

Update with `chi update`.

## [0.209.0] - 2026-12-11

### Changed

- coordinator 0.12.0: the coordinator toolkit declares `send_note`, and `claude_send` / `codex_send` when claude-peer
  or codex-peer is installed, so a coordinator session calls them directly instead of looking them up first.
- `chi send --new --continues last:ID` reads the session list twice, not three times, so it starts sooner with many
  sessions.

Update with `chi update` (the coordinator bundle moves to 0.12.0).

## [0.208.0] - 2026-12-11

### Added

- chi web: a session card's second line says where the session stands: the step it runs, the question or approval
  it waits on, the answer's first sentence, or how its last turn failed.

### Fixed

- chi web: closing a tab frees its session-list stream within about a second, not at the next ping (up to 15 s).
- A session with non-English text no longer fails to save when chi runs under a locale that isn't UTF-8 (for
  example `ja_JP.eucJP`).
- Under such a locale, a session's recap, participants, chips, objectives cards and usage stats with non-English
  text are read correctly too, not garbled or dropped.
- chi web: an open bundle panel (Participants) closes when you switch to another session, so its buttons never act on
  the new one.
- chi web: a bundle panel's form checks numbers and lengths as the command does (`+2`, `1e3`, a big number and a
  name with emoji are no longer refused or changed by the page).
- A session's worker that fails while starting is now marked errored and cleaned up (its bundles' services stopped,
  a delegate's parent told) as one that fails later is.
- A private command (such as `/participants`) cut by its session's worker stopping or restarting now says its answer
  is lost (a link shown once may be gone: check before running it again), not only that the worker didn't answer.
- A session whose messages file lost its end (after a crash) is no longer listed as healthy: `chi sessions list` shows
  it as `damaged: …` and chi web as "can't open: file damaged" with the reason; it can still be deleted, and old ones
  are pruned like any other.
- A power loss or an OS crash no longer leaves a session unreadable because its last messages never reached the disk:
  chi syncs a session's messages file before the session file names them (about 5 ms a save on a Mac's SSD).

## [0.207.1] - 2026-12-10

### Fixed

- chi web: a closed browser tab no longer holds its session's worker (`/exit` `client_connected`) for ~30 s; its
  proxied stream ends within 0.5 s.

Update with `chi update`.

## [0.207.0] - 2026-12-08

### Added

- Terminal: `/help NAME` shows a command's fields and what each is for (a plugin command's `description:`); a wrong
  field's error points there.

### Changed

- An installed participants bundle older than 0.3.0 no longer shows its participant-bar line and `chi bundle check`
  reports its old `participants` panel block; `chi update` upgrades it.

### Removed

- Plugin authors: `chi.tool(participant: :deny)`, deprecated in 0.204.0, is gone: a plugin still passing
  `participant:` fails to load with a line naming `privilege:`, its replacement (docs/plugins.md).

### Fixed

- Plugin command params: a bare `--` ends option parsing, so later `--words` can be passed as field values.
- Plugin commands: an array-wrapped `ctx.reply(...)` is refused with guidance to return it alone.
- Private commands: one that doesn't answer within 10 s says it may still finish, that a shown-once link or token from
  it is lost, and to check before running it again (a terminal no longer says "could not run"). For chi web's Invite:
  `/participants` lists the invite; revoke it and invite again.
- A worker that crashes, is stopped or gets a signal no longer takes a command while it shuts down, and a terminal
  or web tab that reaches it then waits for the next worker instead of failing to connect.

Update with `chi update`.

## [0.206.0] - 2026-12-08

### Added

- Plugin authors: `chi.command … params:` declares a command's fields (typed as words or by name, checked before
  your block runs; `Plugin::CommandError` refuses one by name), and `private: true` keeps a command's answer to
  whoever asked: nothing of it reaches other screens or the session, and it runs only typed in a chi terminal or
  from its panel in chi web (docs/plugins.md, Commands). A private command can answer with `ctx.reply`: rows,
  buttons, forms that ask for its fields, a warning and a value shown once with its QR code; a terminal prints it as
  it prints a card.
- Plugin authors: a panel in chi web's info bar can show a private command's reply (`panels:` with `view:
  /command`), with a form for its fields; `ctx.panels` sets its chip's words, dot and look, and asks an open panel
  to look again. `ctx.grants` gives a bundle's commands the session's participants (list, invite, cap, revoke; the
  changing ones only in a private command), and the `participants_changed` hook fires when someone joins or leaves.
  `chi bundle check` checks a `view:` and warns about the old `participants` block. The walkthrough has a new step,
  "A panel with a form" (docs/bundle-authoring.md).
- Terminal: `/share NAME` takes `--identity EMAIL` too (a link that opens only for that account, behind an auth
  proxy).

### Changed

- `chi share ID --name` starts the session when it is not running, as other session actions do.
- Participants: chi web's Participants panel and a terminal's `/share` and `/participants` are now the participants
  bundle's (update it with `chi update`). They answer at once, beside a running turn too, and only on the screen
  that asked: the link shown once is in no event, log or session file. The panel is the running session's answer:
  opening it never starts the session; with none running it says so and offers Start (or Restart, for a session
  that started before the bundle was updated). Without the bundle, `/share` and `/participants` say how to install
  it, and are never sent to the model.
- Web: messages you didn't type — schedules, a parent's brief to a child session, plugins, `chi send` and the
  desktop helper — start as one closed row (its sender, first line and size), like an agent's; a one-line short one
  just shows. A tap opens it, and your choice is kept per session.

Update with `chi update` (the participants bundle moves to 0.3.0).

## [0.205.0] - 2026-12-08

### Changed

- A note that starts a turn (a context change, a finished task) starts folded in the notes row, like other notes.
- Web: a participant's view loading a long session's history slows the owner's turn less: it runs at a lower
  priority and steps aside after each turn.

### Fixed

- chi share and chi web refuse invites when a live worker doesn't serve participants; restart it after
  installing the participants bundle.
- Background loops (attached context polling, idle jobs, a worker's connection listener, chi web's update check) keep
  running after an unexpected error instead of stopping until a restart.

Update with `chi update`.

## [0.204.0] - 2026-12-07

### Changed

- Sharing a session with participants is now the **participants bundle**, which no profile installs: to keep
  sharing, run `chi bundle install participants` (then `chi sessions restart ID` for a session already running).
  Until you do, `chi share ID --name …` and chi web's Invite refuse with "Sharing needs the participants bundle: chi
  bundle install participants", your existing links run no turns and show no live conversation (the session's title,
  status and working-set file names still show until you revoke them), and `chi share ls` says so under its table.
  `chi share ls`, `cap` and `revoke` still work, so you can end old links without installing it.
- Web: the Participants chip and panel (⋯'s Participants row on a phone) and the line on a participant's bar
  ("chi acts under the owner's rules") are the participants bundle's own panels: with it installed nothing you see
  changes; without it chi web shows no Participants chip, and a participant's send is refused with "sharing is off
  on this session owner's chi" where a refused send always shows.
- `chi share` exits 1 (was 2) when it refuses an invite because the session's worker is too old: it is a refusal,
  not a usage error.
- Continuing, archiving and deleting a session, and the web's delete sheet, are faster with many sessions: they read
  only the session's own delegates' state, not every session's, and list the sessions once per step, not once per
  question.
- A parent waiting on delegates uses much less CPU while it waits: relaying the other children's approval questions
  reads only those children's own session files at every poll, instead of listing every session on the machine.
- Web: a long turn's live card stays smooth past a hundred tool calls, and in a long conversation the composer growing
  or a toast showing no longer restyles the whole history.
- Web: a dropped session stream picks up where it left off instead of redrawing the conversation, and a redraw
  keeps the turn you were reading.
- Web: a participant's live view (their stream and their page's read) now comes from the session's worker, which
  keeps their filtered copy of the session: a participant who opens the page mid-turn sees the turn so far, a turn
  they start into a sleeping session streams live, and a dropped stream picks up where it left off for them too. A
  session whose worker started before this release shows a participant a line asking the owner to restart it.
- Web: a participant who opens a session that isn't running sees the conversation as it was on their last visit,
  with a line saying so, or, if they never saw it running, a line saying the conversation shows when it runs. Their
  view is kept in the session's folder and goes with the session.
- Participant links made before this release stop working: invite again. Whoever opens an old link reads "This link
  is from an older chi — ask the owner for a new link." Turns an older chi's participants ran read-only stay
  read-only to the model in a saved session.
- `chi.tool` gains `privilege: "<bundle>.<action>"`: a bundle privilege that keeps its tool for the owner on a
  participant's pair turn, exactly as `participant: :deny` did (the pair boundary refuses it before any check or
  ask). A bundle may name only its own `<bundle>.<action>`; another's prefix is a load error. `Web::Roles` gained
  `BUNDLE` (which non-owner roles hold a bundle privilege: a participant holds `participants.view`, which shows them
  the participants bundle's bar line and nothing else) and
  `Roles.holds?`, the one check `Principal#permits?` now goes through: core names behave exactly as before, a
  dotted name is held by the owner always and by another role only as `BUNDLE` lists. A participant's pair turn still
  refuses every tool with a privilege. `participant: :deny` is replaced by
  `privilege:`: it loads for one release with a warning line naming the replacement, and goes next release.
- knowledge: its catalog tools (`knowledge_add`, `knowledge_list`, `knowledge_remove`) declare the bundle privilege
  `knowledge.manage` in place of `participant: :deny` (0.3.3, re-sha'd, `requires_chi_next`: the keyword needs the
  next chi, so an older chi keeps loading its current copy until `chi update`).
- Bundles (experimental): a manifest's `panels:` declares what chi web's bars show of the bundle: a `session_bar`
  panel in the owner's info bar (a label, a title, markdown text, or core's participants list) and a
  `participant_bar` line a participant sees when their role holds its `visible_to: <bundle>.<action>`. chi web serves
  them from the installed manifests with no plugin loaded (`GET …/context`'s `panels` for the owner, a participant's
  session read's `panels`) and the page draws them: a text panel is a chip and popover of its own (a ⋯ row on a
  phone), a panel with the participants list is the Participants chip, a `participant_bar` line goes on the
  participant's bar. `chi bundle check` lists each panel and who sees it, and the test kit's
  `bundle.panels(seen_by:)` gives what a role sees.
- Bundles (experimental): `chi.audience` lets a bundle give the projector, fold and seed of a role's live view of a
  session (the participants bundle's is the first). Core keeps the role, the input filter, the reply text guard,
  the list of owner-only fields and the gate, so a bundle never sees or sends what core withholds. The test kit's
  `bundle.audience(role)` shows what a role sees through it.

### Fixed

- A participant is never sent part of a private key block: where their stream can't follow a turn's text from its
  start, it holds that text back until the turn ends and the page then reads the finished answer, and every read a
  participant makes (the conversation, the replay, a finished turn's drawing, a wait's reply) withholds a key block
  split over several texts as one, a PGP private key block included.
- A background task could be marked `process_ended_without_exit_code` although its shell had written an exit code: a
  refresh reading the `exit_code` file between the writer creating it and filling it in saw it empty. Both writers (the
  shell's EXIT trap and chi's waiter) now write the code through a temp file and a rename, so a reader sees the whole
  code or no file, and a reader treats an empty file an older chi left as "not written yet".

Update with `chi update` (knowledge 0.3.3, the dev profile 0.7.16). To keep sharing, `chi bundle install participants` (0.2.0, new, in no
profile), then `chi sessions restart ID` for each running session you share.

## [0.203.0] - 2026-12-06

### Changed

- Sessions keep their conversation in a separate file by default (`session.split_messages` is now on): saving a turn
  appends instead of rewriting the whole session file, and lists read only the small file. chi 0.201.0 and older
  show such sessions as empty (nothing is lost; downgrade at most to 0.202.0). Set `session.split_messages: false`
  to save new sessions inline. `chi sessions migrate` converts sessions saved before (`--dry-run` reports).

### Fixed

- A session whose last save was a rewrite (a continue's two within milliseconds at its start, an archived chain) kept
  the message generations they replaced for good: strays go at a save or a rewrite, and a session never saved again
  has no next save. The lazy retention sweep now takes them once older than `STRAY_GRACE`, walking every session dir
  (archived included) and keeping the named generation and the in-flight ones (`SessionMessages.sweep_strays`).
- A schedule's firing at a session a one-turn run (`chi -p X --non-interactive`, or an older chi's terminal) holds
  skips with the run's own words and a code (`owned_by_tui`), counting as a skip like the other busy skips; before,
  the fire path's refusal failed it, and three such failures turned the schedule off.
- A chain schedule whose continue can't resolve a model for the new link (`ModelProfile::MissingModel`: the
  session's model's host is gone and no default is configured) turns itself off at its first failure, code
  `model_missing` beside words naming the session's model and the fix; before, it retried like a flaky failure.
  Update the schedules bundle with `chi update` (0.1.3) for its "off: needs a fix" line for the new code.
- `chi sessions migrate` no longer makes a session it is converting look like it runs a worker: delete, the delete
  sheet, archive and a schedule's busy check wait the migration out (up to 5 s) and then read the session as it is
  after; one still held is refused "being migrated; try again in a moment", never as a running worker.

Update with `chi update` (schedules 0.1.3).

## [0.202.0] - 2026-12-05

### Added

- The debug log (and `chi -v`) has one `save_shape` line per session save, saying how the conversation changed since
  the last save (`append`, `head`, `rewrite at=k`…): it measures how sessions are saved, ahead of a lighter session file.
- `session.split_messages` (off by default): a session's conversation is kept in its own file beside `<id>.json`, so
  saving a turn appends instead of rewriting the whole session, and listings read only the small session file. chi
  0.201.0 and older show such a session as empty (nothing is lost). `chi sessions migrate` converts saved sessions
  (`--dry-run` reports).

### Changed

- chi no longer falls back to `cli:send` for an agent's turn sent to a worker or chi web older than 0.185.0.
- chi web works out which session each schedule waits on (the line under the session bar, the card's schedule badge)
  from the sessions it already holds instead of reading every session file again: on a fleet of ~400 sessions, about
  200 ms and ~900k allocations every 5 s while a session saves become about 2 ms.

### Fixed

- A session waiting on its delegates (and the delegate tools) no longer builds a summary row for every session each
  poll, only for its own children: about a third less time per check on a fleet of ~400 sessions.
- The retention sweep (and `chi sessions prune`) now removes a session folder left with only an `analytics.json` after
  its session file went, once it is older than `session.retention_days`; before, such folders stayed forever.
- chi web no longer lists every session each second while a continue runs.
- Listing sessions (`chi sessions list` and the other readers of the session list) no longer reads the archived
  sessions it leaves out: on a fleet with many archived sessions, it takes about half the time.
- A crashed continue whose repair keeps failing on the disk (full, or not writable) no longer stops the session lists
  updating: it is logged once and tried again after a minute, then less often.
- chi web: a page run whose tapped choice the script no longer has no longer takes the default silently: a toast
  says what ran instead (`Ran Period: 7 days: 90 days is no longer a choice`).
- chi web: the Stop sheet (or the Stop confirm) no longer opens over another session when the open one changes while
  the worker's holds are being read; the next Stop asks again.
- knowledge: a worker on an older chi no longer drops and rebuilds the index a newer chi made (the two sharing a
  catalog, as after an upgrade with sessions still running): it leaves it as it is and its source's age line says why.
- knowledge: removing a source, or adding it again (a named catalog's sessions source from another project, other
  globs), while a refresh of it runs no longer lets that refresh put its rows back, record its time on the new source,
  or leave a removed GitHub source's clone on disk.
- knowledge: a deleted session's text leaves the index at the next search or `knowledge_add` of its catalog, not only at
  a search that selects the sessions source.
- chi web: the line under the session bar names a schedule a stopped session holds in two cases it missed: while a
  one-turn run (`chi -p X --non-interactive`) holds the stopped session, and when you stop a session while a
  schedule's firing on it is in flight (the Stop sheet named that schedule, the bar didn't).
- A schedule whose turn fails because the host doesn't serve the session's model, or refused the key, turns itself off
  at that first failure (it used to try 3 times) and says how to fix it: `host main doesn't serve main:m: /model
  main:served or edit the session's model`, in the phone notification, `chi schedule show` and the Schedules page
  ("off: needs a fix"). A flaky failure (a connection, a server error, a timeout) still gets 3 tries. Update the
  schedules bundle with `chi update` (0.1.2) for its new line.
- Continuing, archiving, deleting or moving a session with delegates lists the sessions once instead of once per
  delegate (a continue of a session with 10 sessions under it read every session file 34 times in its first check).
- chi web: archiving or unarchiving a session now moves a schedule's line under the session bar (and its badge) to the
  chain's new end within seconds; before, it waited for another session to save or for `schedules.json` to change.

Update with `chi update` (knowledge 0.3.2, schedules 0.1.2).

## [0.201.0] - 2026-12-05

### Added

- Page parameters: a page script may declare `param "days", { "7" => "7 days", "30" => "30 days" }, label: "Period"`
  (a fixed list of up to 6 choices, the first the default, at most 3 params a page) and gets the run's value as text.
  `chi page run NAME days=30` runs it with that value (strict: a value the script doesn't offer fails the run, the
  last result kept) and prints `params: days=30 (7, 30)`; chi web shows the choices as buttons under the page's
  title, the one that made the result pressed, and a tap runs the script with that choice as Refresh does (a choice
  the script no longer has takes the default there). One stored result per page, as before. See
  [Parameters](docs/pages.md#parameters-choices-on-the-page).
- Stopping a session a schedule runs on says the schedule will be skipped (web and `chi sessions stop`): chi web's Stop
  confirm (or its sheet) and `chi sessions stop` (`--remote` too) name the schedule, say that it turns itself off after
  enough skips, and how to start the session again. A warning, never a refusal.
- chi web shows the schedule waiting on a session: a line under the session bar (desktop and phone) says when a
  schedule skips because the session is stopped (with Start) or because a terminal or a web tab is open on a chain's
  link, and how many of its skips it has used ("skipped 3 of 12"); the session's card wears a `⏸ schedule` badge.
### Changed

- `chi schedule add` / `chi schedule enable` and the `schedule_task` tool say when the session the schedule runs against is
  stopped — one line naming it and how to start it again, after the usual output. The coordinator's `/children` card
  Stop says the same of a waiting schedule: it names it before stopping and appends it to the card's note.

### Fixed

- A `last:<id>` continue (`chi send --new --continues last:ID`, a schedule's chain firing) that met another continue of
  the same chain now follows to its new link even while that link's worker is still starting: it waits for the start
  (out of its 10 s lock wait) instead of refusing "its worker is starting; try again in a moment". A new link started
  with a message is running its first turn by then, and is refused as a running turn is.
- chi web: the Stop sheet's "Stop session only" stops the session. It asked the worker again and reopened the
  sheet, so a session holding a reminder, a background task or a delegate could only be stopped with "Stop all".
- chi web: a paired peer's chip list says what chi did with a peer's message (held, noted, read, completed) as soon
  as it did. It could stay at "unread" or "woke" until the next refresh (a window focus, a send).

Update with `chi update` (coordinator 0.11.1).

## [0.200.0] - 2026-12-03

### Added

- A `/model` switch leaves a line where it happened: `model: gemma-4 → qwen-3.5 · Dec 3, 09:31`, a quiet divider in
  chi web's conversation (kept after a reload and on an archived link) and `model> …` in the attached terminal. The model
  never reads it; a participant never sees it. A switch before the first reply leaves none.
- chi web: the info bar's model name is a button: a click (on a phone, ⋯ → Model) opens the searchable model list for
  the session; a pick asks first when it restarts the prompt cache, and once applied only the line above shows. Plain
  text while a turn runs, for a terminal's session, an archived or continued link, and for participants.

### Changed

- Every prompt-cache confirm (`/model`, `/thinking`, `/reasoning-history`, `/llm-context`, `/toolkit`, a plugin's
  `ctx.cache_confirm`) says the next turn pays: "The next turn starts without a prompt cache: X reads the whole
  conversation again (about N tokens). Nothing has changed yet." In chi web it is a yellow warning block with one button
  (`Switch model`, …) instead of the plain bubble's Apply; the ⚙ panel's note uses the same words.

### Fixed

- **knowledge** 0.3.1: a github source failed to clone with gh older than 2.90 (`gh repo clone` has no `--no-upstream`
  there); the bundle now clones with git, your `gh` login as its credentials.
- **knowledge** 0.3.1: a git timeout names the git command and its subcommand (`git clone`, `git fetch`, …),
  not the `-c` flag it can't tell apart.
- A `chi-ui` block that nests too deep is refused with "the block nests too deep", whichever libyaml reports the
  limit: on the one that carries its own nesting-depth cap it was "not YAML: exceeded maximum nesting depth".

Update with `chi update` (knowledge 0.3.1).

## [0.199.0] - 2026-12-02

### Added

- **knowledge** 0.3.0: a Knowledge page in chi web (`#/p/knowledge`, `chi page run knowledge`): how searches went
  on this machine, every catalog stacked: each catalog's health, searches by ranking, what the agent did after a
  search, speed by week, the last 30 searches and the sources. `mask: true` shows counts only, for a printout from
  another machine ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)). The query log now says which search of
  the turn came before.

### Security

- Pages: a page's last result (`output.json`) is readable by you only (0600 in a 0700 folder); it was readable by
  other users of the machine.

Update with `chi update` (the dev profile 0.7.15).

## [0.198.0] - 2026-12-01

### Added

- **knowledge** 0.2.1: the `meaning_rank` setting. `or_fill` lets meaning search also take hits that match only some
  of the query's words, to try on your own data; the default, `and`, is as before. The query log says which ran
  ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)).

### Changed

- chi web: with a mouse, the Annotate bar shows once you let go of the button, instead of following the selection
  while you drag.
- chi web: a message an agent sends into a session (`chi send` from Claude Code, Codex or another agent, and another
  chi session's question) starts as one closed row, like a delegate report's: "agent codex · ‹first line› · N lines",
  a tap opens it, live and after a reload ([docs/sub-agent.md](docs/sub-agent.md)).

### Fixed

- chi web: Markdown answers keep their tables, strikethrough, task lists, links and emoji with commonmarker 3, which
  turned them off by default (a fresh `chi bootstrap` installs it).
- chi web: after a reload, a message keeps the label of who sent it on `api: openai` and `api: anthropic` hosts too,
  as it already did live and on the other hosts: "agent codex" for an agent's, and "web" or "tui" for your own
  messages sent from another tab or a terminal.
- chi web: undoing a continue ("Delete this link" right after a continue) now sends the draft that followed the
  continue back to the link that comes back, instead of dropping it ([docs/sessions.md](docs/sessions.md#session-chains)).
- chi web: a command for an archived session is refused with 409 ("unarchive it") instead of waking a worker for
  it ([docs/sessions.md](docs/sessions.md)).

Update with `chi update` (knowledge 0.2.1).

## [0.197.0] - 2026-12-01

### Added

- **knowledge** 0.2.0: meaning search. With a local embedding server (`llama-server --embeddings`, EmbeddingGemma 2)
  and `bundles: knowledge: embed_url:` set, `knowledge_search` ranks hits by words and meaning together, so a question
  worded differently from the document still finds it; exact identifiers stay first, and the answer's last line says
  how it ranked. Without the setting nothing changes. Run `chi update`
  ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)).

### Fixed

- A participant's `call_tool` with arguments that can't be read is refused at once with a clear reason, instead of
  going on to the owner's approval ([docs/guardrails.md](docs/guardrails.md)).
- A host URL with an IPv6 address, such as `http://[::1]:8080`, now connects.
- chi web: the ages in an open group of attached sources (`PRs 3 · 2m`) keep counting, and the group's chips refresh
  after the stream reconnects.

Update with `chi update` (knowledge 0.2.0).

## [0.196.0] - 2026-11-30

### Added

- `ctx.speaker(message)`: who wrote a message (`:owner`, `:participant`, `:chi`, `:sender`, `:plugin`, `:model`, `:tool`) ([docs/plugins.md](docs/plugins.md)).
- `chi.tool …, participant: :deny`: a bundle tool a participant's turn is refused, by name or through `call_tool`, without asking the owner ([docs/plugins.md](docs/plugins.md)).
- chi web: two or more attached sources of one bundle are one chip in the session bar, such as `PRs 3 · 2m` for
  **github-pr**'s pull requests, which lists them; a row opens that source's own view. PRs you attached before group
  too, with no re-attach ([docs/context.md](docs/context.md)).
- A bundle's manifest can name that chip's label with `context_group:` ([docs/plugins.md](docs/plugins.md#context-providers-in-the-manifest)).
- `ctx.chips`: a bundle can draw a chip of its own in chi web's session bar, with a label, a warn or error look, and
  a small card of text and up to four buttons ([docs/plugins.md](docs/plugins.md#chips-ctxchips)).
- **cost-cap** 0.3.0: chi web's session bar shows the session's spend against its cap, `cap · $4.10 of $5.00`, warn
  from `warn_at` and red at the cap; its card raises the cap to twice it or turns it off. Run `chi update`
  ([docs/bundles.md](docs/bundles.md#the-cost-cap-bundle)).

### Changed

- `chi share` while its session is being continued names the new session to invite in instead of asking to try again
  ([docs/cli.md](docs/cli.md#participants)).
- A peer say or pair and a context push during a continue say "is being continued as" its new session until the
  continue finishes, and a context add or remove on a session continued earlier names the new session
  ([docs/context.md](docs/context.md)).
- knowledge: a participant's turn is refused knowledge_add/list/remove up front, without an approval ask to the owner first.
- `runtime.turn_excerpts` gives no `prompt`, `answer` or `calls` for a participant's turn, so the **reflect** page shows the owner's words only ([docs/pages.md](docs/pages.md#reading-chis-data-runtime)).

### Fixed

- chi web: text you were typing in a session now moves to its next link when the session is continued somewhere
  else (a terminal's `/continue`, a chain schedule, `chi send --continues`, another tab), as Continue → does; a next
  link that already has a draft keeps it ([docs/sessions.md](docs/sessions.md#session-chains)).
- **knowledge**: a participant's turns are no longer indexed as yours ("you:") in a past-sessions source; an existing index re-lists its sessions once ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)).
- chi web: a peer chip waiting for its session to pair ("waiting 8 min") now counts down in a session with no
  attached source.
- `chi schedule cancel` with the id of a schedule that can't be read no longer removes a different schedule whose
  id starts with the same characters ([docs/scheduling.md](docs/scheduling.md)).

Update with `chi update` (cost-cap 0.3.0, github-pr 0.6.6, knowledge 0.1.1, the core profile 0.4.5, the dev profile 0.7.14).

## [0.195.0] - 2026-11-30

### Added

- Page scripts get experimental `runtime.sessions(project:)` and `runtime.turn_excerpts`. The first gives a
  project's sessions over the last 14 days as counts (turns failed by kind and cancelled, mid-turn lines, tool
  errors, approvals by rule, plugin steers and notices, cost, context). The second gives the failing tool calls of
  given turns, trimmed. Also `runtime.launch_dir` (the folder `chi page run` was typed in) and `runtime.settings` (a
  bundle page's own settings) ([docs/pages.md](docs/pages.md#reading-chis-data-runtime)).
- `chi page run NAME --format lines` prints the stored page in full, a line per text line and table row with `|`
  between cells and `== block N` before each block: a page a model reads in parts ([docs/pages.md](docs/pages.md#running)).
- The new opt-in **reflect** bundle: a Reflect page (`#/p/reflect`) showing how a project's sessions went over 14
  days and the last day, with the worst turns' failing calls, and no model turn. `chi bundle install reflect`
  ([docs/bundles.md](docs/bundles.md#the-reflect-bundle)).
- **reflect**: a nightly reflect session per project. `skill_reflect` reads the Reflect page, verifies each
  candidate on disk and suggests up to 3 exact changes, never applying them; every answer ends with a ledger the next
  night keeps. A two-step recipe sets up a daily chain schedule under a cost cap
  ([docs/bundles.md](docs/bundles.md#a-nightly-reflect-session)).
- New `knowledge` bundle in the dev profile: `knowledge_search` a project's docs and memories, plus folders a session
  (most often a coordinator) adds to the project's catalog or a named catalog, in one local SQLite index, each
  answer saying how old each source is; plugin tools can be `declare: :always` (every kit) or `:kit` (only a kit that
  adds them); `ctx.project` ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)).
- The `knowledge` bundle also indexes GitHub repositories (`kind: github`, a shallow clone through your `gh` login,
  pulled in the background), past sessions (`kind: chi, location: sessions`: your and the model's text, a hit read
  with `knowledge_search open:`, a deleted session gone at the next search) and attached context; plugins get
  `ctx.sessions.list` / `present_ids` and `ctx.context.snapshots` ([docs/bundles.md](docs/bundles.md#the-knowledge-bundle)).

### Changed

- `/claude start` and `/codex start` open the peer in a kitty pane next to this session's chi terminal (in its tab,
  from chi web or the phone too), and fall back to a background tab when the session has no chi terminal in kitty;
  `bundles: claude-peer: open_in: tab` (or codex-peer's) keeps the tab. The pane comes with chi itself, so an older
  installed claude-peer or codex-peer opens panes too after the upgrade; `open_in: tab` works there, though that bundle
  warns that it doesn't take the key until `chi update` (claude-peer, codex-peer).

Update with `chi update` (claude-peer 0.10.0, codex-peer 0.9.0, coordinator 0.11.0, the new knowledge 0.1.0
and reflect 0.2.0, the dev profile 0.7.13).

## [0.194.0] - 2026-11-29

### Added

- Pairing chi with Claude Code without copying an id: `/claude pair` pairs the one Claude Code session open in the
  project, else waits 10 minutes (the next Claude you start pairs on its own) and lists them, each with Show (its
  kitty window to the front) and Pair; in Claude, "pair with chi" with no id pairs the session that waits, else
  the project's one live session (a session paired with another open Claude is refused: unpair there first). A
  `/claude pair` whose paired Claude is gone (its socket missing) ends that pairing and says so. The waiting chip
  counts down and has Cancel; a wait that runs out says so in one line. With claude-peer's start hook (the skill
  card's **Add the start hook…** shows the merged settings as a diff; its Add merges it into Claude Code's
  settings.json on your tap) a `claude --resume` or `/clear` keeps the pairing. `/codex pair` waits for "pair with
  chi" in Codex. New: `chi peer announce`, `chi peer pair --here`, `--peer-session`. Update with `chi update`
  (claude-peer, codex-peer).
- `/claude start`: chi opens a background kitty tab titled `claude · chi <id8>` in the session's folder, running
  Claude Code, which pairs on its own when it starts (it needs the start hook and kitty's remote control,
  `kitty.listen_on`; the command is the new setting `bundles: claude-peer: start_command:`, default `claude`). `/claude`
  then says "Paired · started by chi" with Show (`/claude show`), and "Its kitty tab is closed" with Start one in kitty
  after; the chip reads "Claude · ended" once the paired Claude is gone. `/codex start` opens Codex the same way with the first prompt "pair with chi" (one Codex turn). Both run only
  from your typing or tap (no tool call, `chi send`, agent, schedule or delegate reaches them). Update with `chi update` (claude-peer, codex-peer).
- codex-peer's start hook: the `/codex install-skill` card's **Add the start hook…** shows the merged
  `~/.codex/hooks.json` (or `$CODEX_HOME`'s) as a diff, and its Add appends `chi peer announce codex` there on your tap
  (never `config.toml`, every other hook kept in its place). With it, a new Codex in the project pairs with a session
  that waits (`/codex pair`, `/codex start`) at its first message, whatever it says; a `codex exec` or a resume never
  takes the wait (chi reads the session's rollout, checked on Codex 0.172.0), and a Codex subagent should not (untested:
  the check fails closed unless its `thread_source` and `originator` match); a `/new` likely takes it, as a new window
  does. Codex asks you to review
  the hook at its next start (Review hooks, or `/hooks`) and skips it until you trust it; a `/codex start` tab stops
  on that screen the first time (Show it). "pair with chi" in a Codex already paired says paired, even with two live
  chi sessions in the project. Update with `chi update` (codex-peer).
- Plugins: `ctx.card(rows:)` (a list to pick from, each row with its own buttons), `ctx.peers.pair`, `here`,
  `wait`, `claim`, `stop_waiting`, `ctx.panes` (`find`, `show`, and `open`, `alive?`, `paste` for a background kitty
  tab, only under the user-typed seam), `ctx.user_typed?` and the `:peer_wait_ended` event.
- A model can be `host:served` (`main:served`; a bare `served` is the default host's): the one model the host's
  `/v1/models` lists now. A session saves `served`, so it and its schedules follow when you load another model;
  each turn names the model it ran on, and a change says `host main now serves Y (was X)`. Settings, notes, prices
  and guardrails go by the model that runs. A host listing none or several refuses it. An alias named `served` is
  ignored. Upgrade every chi that shares your config.yml before writing `served` into it: an older chi sends
  `served` as a model id.
- `system_one.model: served` judges with whatever `system_one.host` serves now; a judgment the host refuses as not
  served is asked again once with the model it lists. Approvals' clean record stays as it is across a change (as
  after a hand edit), and each change logs `system_one_model_changed`. An older chi with `system_one.model: served`
  gets no judgment at all (every approval goes to you), with only a log line saying why.
- `recap.model`, `broadcast.triage_model` and `ctx.ask_model(model:)` (btw, block fixes, the objectives' check)
  take `served` too, and the session's own served model is followed between turns: each asks the model the host
  lists now. A recap or `ctx.ask_model` the host refuses as not served is asked once more with the new one; a
  broadcast lists the host just before it asks. A `recap.model: main:served` is no longer resolved once at start.
- chi web's model picker, `chi models` and `/models` offer `host:served` for a host serving one model, as that
  host's first row (`served`, now `<id>`; `chi models --format json` marks it `served: true`), and a served session
  shows the id it runs on: `served · <id>` in the info bar, `model=main:served·<id>` in the status row,
  `main:served → <id>` in `/model` and `chi self`, a `model:` line in `/stats`. A worker from before this release
  shows `main:served` as it is until it restarts.

### Changed

- A turn refused because its model isn't served names the model the host serves now and how to follow it
  (`; host main serves Y now: /model main:served follows it`); nothing switches on its own.
- `kitty.listen_on` and `kitty.binary` are read live by the worker too (claude-peer's Show), besides the desktop
  helper's copy.

- A stopped session's refusals say how to start it again: an agent's `chi sessions restart` and `chi send` on a stopped
  session end "ask your user to start it: `chi --resume ID`, or a message from a terminal or the web", and a peer's
  say reads `chi is stopped: it reads this when its user starts it (chi --resume <id8>)` (with `--remote`,
  `chi --remote NAME --resume …`). The rule is the same: only the owner's message starts a stopped session.
- `chi sessions restart` and the web's Restart start a stopped session again (one being stopped, once its stop
  finishes); an agent's restart still asks its user, and chi web's restart after an update leaves stopped sessions
  stopped.

### Fixed

- Web: a `chi-ui` block chi couldn't draw no longer stays on "asking for a fix…" when the fix fails: it says "a fix
  didn't help", and its Ask in chat puts the sentence in the composer again (it did nothing).

Update with `chi update` (claude-peer 0.9.0, codex-peer 0.8.0, the dev profile 0.7.12).

## [0.193.0] - 2026-11-29

### Added

- coordinator 0.10.0: the coordinator attaches what can change an epic's scope (another team's PR, a pipeline, a
  planning page) as context, a PR by its URL and the rest through a small script of its own, instead of polling it;
  each script source asks you first.

### Changed

- Peers: a message Claude or Codex starts on its own (or a `VERDICT OK` closer) while chi's prompt cache has gone cold
  no longer wakes chi to re-read the whole conversation at the write price: it waits as a note for your next message,
  the say's line says `held: chi's cache is cold`, the chip `held · cold`. An answer chi asked for still wakes it. Only
  where chi's requests carry cache breakpoints (Claude models remotely), past `cache.ttl` since the last turn, and on
  a conversation over 20,000 tokens.
- Peers: when chi's model sends to a peer it hasn't exchanged anything with for 30 minutes (`peer.quiet_minutes`, 0
  turns it off), you are asked first ("Claude last heard from chi 2 h ago: its session may be cold. Send?") in a turn
  you started from the web or a TUI; in a schedule's, a delegate's or a wake turn the send is refused at once and the
  model told you decide. A `/claude …` you type never asks, and the pairing stays.
- Peers: a peer's message cut at 4 KiB in a continue's note now says how chi reads the rest (`claude_read` with the
  previous session as its box) instead of pointing at `chi peer ls`, which never printed it.
- Peers: `peer.turns` counts across a worker restart, so a peer that speaks every 40 minutes is held after its wakes
  as one that speaks every minute is.
- Peers: a continue takes the Claude or Codex pairing along, and the peer does nothing: no `moved` message, no pair
  script, no turn of its own spent on it. chi's next send names the new id; a `chi peer say`, `pair`, `unpair` or `ls` to
  the old id runs on the new session, and the say's line ends `session continued as <id8>: answer there`. A chain an
  older chi continued still refuses the say, naming the new id. Run `chi update`: claude-peer 0.8.0 and codex-peer
  0.7.0 (then `/claude install-skill` or `/codex install-skill`, Replace): the chi-peer skill says its answer from a
  file, so a say refused with "try again" is run again without writing the answer twice.
- The thin-client docs' iOS Shortcut recipe is checked on an iPhone: a JSON request body, Pick's steps spelled out
  and the accepted `request_id` key formats.
- A participant's turn can no longer list the owner's sessions or reminders or read the session's attached context
  (`list_sessions`, `list_reminders`, `context_read`); every built-in tool is classified for a participant's turn, so
  a new one can't slip through unexamined.
- chi web: a peer's answer starts closed, one row with the peer, its verdict, its summary and its length (a tap opens
  it), and every delegate report starts closed, a short one too.
- chi web: delegate reports, peers' answers and background notes side by side show as one closed line, "1 report ·
  Claude: changes · 3 notes"; a tap on a segment shows those rows under it.
- chi web: a finished turn's steps join that line as "N calls" when a report or a peer's answer is in it ("1 report ·
  Claude: changes · 2 calls"); a tap shows the steps row as before, the working set's footprint in it. A typed turn's
  steps, also next to its notes, and cancelled or failed steps look as before. At a narrow width the line cuts the
  notes first, then the calls, then the reports, then the peers, one at a time.

### Fixed

- A send answered `not_found` while another session is open now keeps the line in the new-session draft and names
  the gone session in a toast instead of losing it to the draft sweep; the toast stays until you dismiss it.

Update with `chi update` (claude-peer 0.8.0, codex-peer 0.7.0, coordinator 0.10.0, mcp 0.9.4).

## [0.192.0] - 2026-11-28

### Added

- Phone Shortcuts get three flows: a new session answered in one call (`POST /api/sessions` with `reply_for`,
  `timeout` or `request_id`; set `web.ask_dir` and the Shortcut can leave out the folder), `POST
  /api/sessions/last/ask` for the session you last asked from your phone (following continues), and a recent-sessions
  list without delegates (`GET /api/sessions/summaries?delegates=0`). docs/thin-clients.md has an iOS Shortcut recipe
  with a New / Last / Pick menu.

### Changed

- Each session keeps its own draft in the web composer: text typed in one session no longer shows in another, a pick or
  quote goes into the open session's draft, and + new has its own. The draft's text survives a reload in this browser;
  attached images don't.
- Continuing a session moves its draft to the new link, even if you are in another session when it finishes; the new
  link gets the opener only when there was no draft. The "Restore draft" button is gone.
- Stopping a session that is being continued, deleted or archived is refused right away and says what to do
  ("session ab12cd34 is being continued as 7b2d41aa-…: stop that one") instead of waiting 10 seconds; in the web the
  toast offers Open on the new link. A refused stop no longer ends the running turn.
- A participant's client id from chi 0.171 and before (`review:<id>`) is no longer read as a participant's; such turns in
  old sessions show as automatic.

### Fixed

- `chi send --new --continues last:<id>` (or a chain schedule's firing) racing another continue of the same chain no
  longer fails with "was continued as …"; it follows to the new link.
- chi web no longer shows a session as stopped while a one-turn `chi -p` run or a delete holds it, and a worker being
  stopped no longer shows as connected (its worker badge, open card and question go as the stop lands).
- `chi schedule cancel` (and the `cancel_schedule` tool) says when the schedule it removes was what kept a pruned chain
  reachable from its first session, and names the newest link to send to; before, later sends to the first session
  landed there silently.
- A block fixed in an answer that a hook's display replaced is redrawn right away, not on the next reload; a live
  answer's bubble shows its time on hover like a reloaded one.
- A failed block whose fix couldn't be shown no longer stays at "asking for a fix…": it offers Ask in chat.

Update with `chi update` (mcp 0.9.3).

## [0.191.0] - 2026-11-27

### Changed

- Continuing, deleting, pruning, stopping and archiving a session no longer race each other: each waits briefly for
  the other change to finish, then goes on or is refused, naming what holds the session ("session ab12cd34 is being
  deleted; try again in a moment").
- A message sent while its session is being continued is no longer lost: `chi send` and thin-client asks retry and
  reach the new link; a schedule's firing skips that tick; `chi peer say`/`pair` and `chi context push` are refused,
  naming the new link to send to.

### Fixed

- Schedule pruning no longer stalls partway down a chain when one session can't go yet: it stops there, shows
  `pruning held at …` in `chi schedule list` (and why in `show`), and tries again on the next tick.
- A child's report waking its parent no longer undoes a stop of that parent that is in progress.
- A stop or an archive no longer slips into the middle of a continue or a delete: `chi sessions stop`, the web's
  stop and an archive wait (up to 10 s) for the change to finish, then go on or are refused in its words.
- Retention and a scratch session's cleanup no longer delete a session in the middle of a continue.

## [0.190.1] - 2026-11-26

### Fixed

- known-names no longer blocks a folder or ticket id that differs from a protected name only in its digits
  (`~/projects/ISSUE-8932` while in a repo named `ISSUE-8926`); a letter typo next to the digits is still caught
  (known-names 0.2.2).
- A pruned schedule's first session keeps working as the chain's address: once `keep_links` pruning had deleted
  the session after it, `chi send <its id>` from another agent was refused as archived, a person's send brought
  that old session back beside the chain, and `last:<its id>` named it instead of the newest link. These now reach
  the schedule's newest link, and continuing that first session directly is refused, naming the newest link.
- Schedule pruning no longer stops for good after its first deletion; a chain stays at its `keep_links` length.

Update with `chi update` (known-names 0.2.2).

## [0.190.0] - 2026-11-26

### Added

- `chi schedule add|edit --if CMD` (and `edit --no-if`): the tick runs CMD in the session's folder before a firing;
  exit 0 fires as before, any other exit is a quiet "not needed" that uses no budget; a condition that can't run or
  times out counts as a failure (`schedule.condition_timeout_seconds`, default 30). Only from your own terminal:
  chi's tools can't set it, and every chi that ticks must be this one or newer (an older one leaves such a schedule
  alone) ([docs/scheduling.md](docs/scheduling.md#conditions---if)).

### Changed

- `schedules.json` is a protected path for chi's file tools, and a shell command naming it asks (shell-touches-chi).
  With the guardrails bundle (0.9.4), `chi schedule add|edit … --if` from chi's shell asks you every time
  (`chi-schedule-if`: no parent agent or System 1 may allow it). Run `chi update`.
- The schedules bundle (0.1.1): the Schedules page has an If column (a schedule's `--if` command).

### Fixed

- A finished background task whose output had non-ASCII text (accents, dashes, ✓) no longer fails its wake turn;
  `task_wait` and a handed-over `execute` show such output as is.
- A turn that fails because of chi itself (not the model's host) says so on the web, in the terminal and on
  `-p --non-interactive`'s stderr: "turn failed: chi error: <message> (<Class>); details in samagotchi.log", where
  the log has where it failed. Its `error_kind` (`chi send --wait --format json`, a schedule's last result) is
  `chi_error`. A turn that fails before it begins (its session can't be saved) now shows that line too, instead of
  nothing.
- Raw bytes in a conversation (a tool's output that isn't valid UTF-8) no longer fail the next turn on any model
  host; such text goes to the model with the bad bytes replaced. `execute` returns a command's output as valid UTF-8.
- `chi schedule list` says how many entries of `schedules.json` can't be read and how to remove one, instead of
  hiding them; chi's `cancel_schedule` tool can remove such an entry by its exact id.

Update with `chi update` (guardrails 0.9.4, schedules 0.1.1).

## [0.189.0] - 2026-11-25

### Added

- `chi schedule show ID` lists the schedule's last 20 outcomes, newest first (fired, skipped, failed, missed, your
  enable and disable), each with its reason and session; `list --format json` has them as `history`.
- `chi schedule edit ID` changes a schedule in place: its title, prompt, recurrence, catch-up or budgets (only the
  flags given), keeping its id, session, mode and counters ([docs/cli.md](docs/cli.md#durable-schedules-chi-schedule)).
- The schedules bundle (`chi bundle install schedules`): a Schedules page in chi web (`#/p/schedules`): every
  schedule, why one is off and the `chi schedule enable ID` that turns it on, and the recent runs; read-only
  ([docs/scheduling.md](docs/scheduling.md#the-schedules-page)).
- Page scripts get `runtime.schedules`: the schedules read in chi itself, no `chi` command
  ([docs/pages.md](docs/pages.md#reading-chis-data-runtime)). A bundle can ship pages (the manifest's `pages:`); your
  own `NAME.rb` replaces a bundle's page, and `chi page rm` refuses one ([docs/pages.md](docs/pages.md#pages-from-a-bundle)).
- `chi schedule list --format json` gives each schedule's `name`, `state` (on, firing, off) and `off_reason`.

### Changed

- A schedule turned off by its skip or failure budget notifies the phone whatever ran the tick: a cron
  `chi schedule tick` or a `run-now` too, not only chi web's own tick (chi web pushes it, with `schedule.auto_tick`
  off as well).
- chi web: pages have their own `pages` pill in the top bar (when there is at least one page, in every view, on a
  desktop and a phone); it opens the Pages list, and appears without a reload when chi makes the first page. All
  sessions no longer shows a Pages group ([docs/pages.md](docs/pages.md#in-chi-web)).

### Fixed

- `chi schedule cancel|enable|disable` (and the `cancel_schedule` tool) say "no schedule" instead of ok when another
  cancel removed the schedule in between.
- Pairing claude-peer or codex-peer again removes that peer's old inbox/outbox context sources (their chips).
- A `schedules.json` that can't be read (not JSON, not a schedules document, a file chi can't open, or a schedule in
  it that doesn't read) no longer leaves its sessions unprotected: the retention sweep deletes nothing that round (it
  tries again at the next sweep interval) and a delete (`chi sessions delete`, `prune`, the web's, `--remote`) is
  refused with "schedules.json is unreadable (…): fix or remove it before deleting sessions". For one schedule that
  doesn't read, the refusal names it and `chi schedule cancel <id>` removes it. A missing file is still no schedules.
- chi web: when a claim is shown while the Pages list or a page is open, the address bar no longer jumps to the
  session's hash: Back or a Reload now returns you to the page instead of to the session.

Update with `chi update` (the new schedules bundle: `chi bundle install schedules`).

## [0.188.0] - 2026-11-24

### Added

- `chi peer pair|unpair|say|ls` (also through `--remote`), `claude_read` / `codex_read` for a long message, and chi
  web's `…/peers` routes (a message's text, Unpair, a remote's pair and say).

### Changed

- **Breaking:** peers (claude-peer, codex-peer) talk to chi through a mailbox, not attached context
  ([docs/peers.md](docs/peers.md)). Each message from Claude or Codex is its own note, in order, with its text;
  `chi peer say` prints what chi did with it (`#12 received · woke chi`, or `held: 3 peer turns in a row (peer.turns)
  · waits for the user's next message`), and the peer chip's list says it too. The `claude-inbox` / `claude-outbox`
  (`codex-…`) context sources are gone, with no compatibility. To upgrade:
  1. `chi update` (claude-peer and codex-peer need this chi; an older peer bundle fails to load with "upgrade this
     bundle", and chi starts without it).
  2. In Claude Code: `/claude install-skill`, Replace. In Codex: `/codex install-skill`, and change its
     `writable_roots` line in `config.toml` from `…/samagotchi/context` to `…/samagotchi/mailbox`.
  3. Pair again (`pair with chi <id>`). Until then `/claude` says "paired the old way: pair again".
- **Breaking:** `context.peer_turns` is renamed `peer.turns` (no alias: an old key in config.yml or the environment is ignored, so
  rename it). `peer.turns: 0` means a peer's message never wakes chi; `context.wake` no longer applies to peers.
- A continue leaves a peer's pairing with the previous session, as before: the peer is told the new id and pairs
  again; what it said that the old session hadn't read reaches the new one as one note.
- **Breaking:** plugins: `chi.peer_source` is gone (it raises how to upgrade); a peer bundle declares `chi.peer NAME` and reads
  its pairing with `ctx.peers`.
- `chi schedule list`: each row names its schedule (its title, or the start of its prompt in quotes), so a
  disabled one is easy to tell apart; the name column is padded to the widest name of the rows printed.
  `list_schedules` names them the same way.
- chi web: plugin lines and context notes under a turn's answer fold into one closed row, "▸ 3 notes · source-links,
  skills, objectives"; tap it to read them. A warning marks the row. Your prompt, the answer, a peer's answer and a
  note that starts a turn stay as they are.
- skills (0.1.11): "a step failed, the skill wasn't updated" is a warning now (yellow in the web, `warning:` in the
  terminal).
- skills (0.1.12): a skill a bundle ships (the pages skill, say) no longer gets the "a step failed, update the skill"
  nudge or warning.

### Fixed

- The system prompt names the real system memories folder when the config lives outside ~/.config.
- chi web: a message an agent or visitor sent keeps its "agent NAME" label after a reload.
- chi send / ask_session: a session whose worker is too old for the message reads "refused: ... restart it", not
  "failed: ...".
- chi web: after a reload, a plugin's line after a turn stays right under that turn instead of moving below the next
  time divider and notes.
- chi page: a run that finishes just before its 30 s cut keeps its result instead of "stopped after 30 s", and the
  runner's own "stopped" record is no longer overwritten by "ended without a result"; text in another encoding (a
  Latin-1 file) reads right instead of turning into `�`; a cut run leaves no `output.json.*.tmp` behind; a failed run
  keeps fields a newer chi wrote in the page's output.
- `chi page`: help names the pages folder it reads, including when `XDG_CONFIG_HOME` is set.
- chi web: a live wake note opens its turn, as it does after a reload.

Update with `chi update` (claude-peer 0.7.0, codex-peer 0.6.0, skills 0.1.12, the dev profile 0.7.11).

## [0.187.0] - 2026-11-23

### Added

- Pages: ask chi for "a page of …" and it writes a small Ruby script under the config's `pages/` folder that builds
  text, a table and a walk (the shipped pages skill teaches it how). `chi page run | list | rm` runs, lists and
  removes them; a run gets 30 s, one at a time per page, and a failed run keeps the last result under its failure
  line. In chi web a page opens at `#/p/NAME` (All sessions → Pages, or a `#/p/` link in an answer, in place): Refresh
  runs it again, a table sorts on a desktop and opens its rows on a phone, and ⋯ deletes it. Owner only.

Update with `chi update`.

## [0.186.0] - 2026-11-23

### Added

- `reply_for` on `POST …/ask`: a thin client says what its surface can show (`"voice"`, a name from config.yml's new
  `surfaces:`, or the values formatting, room, choices, detail), and the reply fits it: chi tells the model in a line
  with that message, a plain surface's answer comes back without markdown (the session and the web keep the model's
  text), and the next message from the web gets full formatting again. A surface without detail is told an approval,
  a spending question or a user-only option in words (`needs: "detail"`), and `POST …/answer` with its `reply_for`
  refuses them (403 `needs_detail`). `GET /api/info` lists `reply_for`; a session whose worker is older is refused
  with 409 `reply_for_unavailable` (update chi if needed, then restart it). The iOS Shortcut recipe sends
  `"reply_for": "voice"`.

### Fixed

- Peer text: a line in a peer's text that opens like one of chi's frames is now also quoted when it is led by an
  invisible character (U+3164, U+2800, combining marks, variation selectors) or a markdown list, heading or table
  mark, and so is a line that opens like chi's own `Updated:` / `Attached:` notes; a peer's own `(quoted) ` prefix
  stays in the shown text, and a web bubble reads the same live and after a reload for openings like `ß`.

Update with `chi update`.

## [0.185.0] - 2026-11-22

### Added

- claude-peer's `pair-remote`: Claude pairs with a chi on another machine over SSH in one call (the socket forward in
  the background, ended by the next run or the command it prints); when ssh needs a password or 2FA it prints the
  commands to run instead.
- `ask_session`: chi's model can ask another chi session a question and get its answer as the tool's result (a turn
  of its own there, labelled `session <id8>`; a token when it takes longer than 35 s).
- `chi send --as NAME`, `chi send --new --driver NAME` and `/driver NAME|none`: name the agent that sends, and the
  agent that drives a session.

### Changed

- An agent's `chi send` (Claude Code, Codex, an MCP host, another chi session's shell: `CLAUDECODE`, `CODEX_THREAD_ID`,
  `AI_AGENT`, chi's own marker, or `--as`) goes in as that agent (`agent:claude`, labelled "agent claude"), not as you:
  it no longer restarts a stopped session, brings back an archived one or runs a `!` line. In a session it created (or
  you named it the driver) its messages are as before; anywhere else they are a visitor's: one header line for the
  model, counted toward `session.max_wakes` and refused past it (`--wait` says why) until your next message. Also for
  every agent, driver included: its prompts skip the objectives audit, its turns count as automatic in the metrics, a
  participant no longer sees its prompts as a person's, and its message into a delegate child rings that child's
  parent. A session an agent started before this upgrade has no driver: `/driver claude` once (sessions are kept 14
  days). `chi mcp serve` sends as the host's marker or `mcp`; an older worker or chi web gets `chi send`'s id. The
  chi-peer skills (claude-peer 0.6.1, codex-peer 0.5.1) say why a peer never answers with `chi send`.
- A paired Claude's or Codex's answer is in chi's conversation with its whole text (up to the tool output cap,
  10,000 characters by default, for one that wakes chi; up to 2,000 for one that doesn't), so chi no longer reads the
  outbox for it and every answer keeps its text; the web's answer bubble shows it. A message the peer starts by itself
  wakes chi when it asks, under the same `context.peer_turns` count (claude-peer 0.6.1, codex-peer 0.5.1: their
  skills say when to wake).

### Fixed

- Config-preloaded prompt memories no longer appear held twice or open on an empty read tab in the web's working set.
- An owner's disable stays off after an in-flight skip or failure; a `date` one-off still returns after a skip, and
  run-now refusals on disabled schedules leave their counters alone.
- The mcp bundle bounds waits for a concurrent session re-handshake by the request's timeout and Stop (0.9.2).
- A block-fix result settles only its own block, so another block in the same answer stays asking while its fix runs.
- A forged frame line in outside text is quoted even when a format character, an invisible character or markdown
  comes before its bracket.
- A diagram's arrow marks keep their style when the browser still has an older page cached.

Update with `chi update` (claude-peer is now 0.6.1, codex-peer 0.5.1, the mcp bundle 0.9.2, the dev profile 0.7.10).

## [0.184.0] - 2026-11-22

### Added

- The web's working set: every "From the start" row has a ▸ that shows the text chi was sent for that part of its
  prompt (a memory, AGENTS.md, the base prompt, the tools' names and sizes), with a tab per hold when a memory is in
  the prompt twice or was also read. The list is 520 wide always, so opening a row no longer moves the others.
- The web's working set: a "From the start" row whose memory or AGENTS.md changed after chi was sent it says `stale`,
  and its "now · changed" tab shows the difference and when chi gets the new text (a stopped session too). When chi
  changed it itself, the row says `✎ edited` and links the call instead: chi has the new text in its conversation.
- The phone gets a notification when chi web's schedule tick turns off a recurring schedule that kept failing or
  being skipped, with the last reason and the `chi schedule enable` that turns it back on.
- A thin client's ask takes an optional `request_id`: the same ask sent again (a retry after a dropped connection)
  answers the first one's turn instead of running it twice.

### Changed

- An ask of `/continue yes` (a thin client's `POST …/ask`, an MCP host's `chi_ask`) waits for the continued turn and
  answers its reply, or a wait token while it runs, instead of `status: command`.
- The web's working set: a memory chi read and then edited itself no longer says `read · stale`.
- For bundle authors, nested plugin-part names say how to list the file; `chi bundle check` warns when an unlisted
  `.rb` under a subdirectory won't be installed (but not under `spec/` or `test/`).

### Fixed

- A thin client's ask and an MCP host's `chi_ask` over `POST /api/mcp` answer within about 45 s even when the
  session's worker hangs taking the message in (it could take more than a minute, past Claude Code's 60 s limit).
- The mcp bundle: concurrent tool calls whose remote session expired wait for one new session instead of failing with
  "the session expired (404)" or sending a half-initialized request.
- chi as an MCP server refuses a request id that is an object, an array or a boolean (JSON-RPC -32600) instead of
  echoing it, and answers a message with an id but no method with -32600 instead of leaving the host waiting.
- The web's delete sheet: closing it during "Stop its worker, then delete" no longer leaves the worker stopped and the
  session in place; the delete goes on and a toast says how it went.
- `chi schedule enable` resets a schedule's skip and failure counts, so its next skip no longer turns it off again;
  `chi schedule list --all` says whether skips or failures turned a schedule off.

Update with `chi update` (the mcp bundle is now 0.9.1).

## [0.183.0] - 2026-11-22

### Added

- chi as an MCP server: `claude mcp add chi -- chi mcp serve` lets Claude Code (or Codex, any MCP host) drive your
  sessions with four tools: list them, ask one and wait for its answer, answer the question it waits on. `chi
  --remote NAME mcp serve` reaches another machine's; chi web serves the same at `POST /api/mcp`. The host counts
  as a parent agent (`guardrails.parent_answers`). See docs/mcp-server.md.
- The mcp bundle takes remote MCP servers: `url: https://mcp.context7.com/mcp` in place of `command:` under
  `bundles: mcp: servers: <name>:`, with `bearer_token_env: VAR` for a token (sent as `Authorization: Bearer`) and
  optional `headers:`. They work like local ones (the cached tools, `find_tools`, `call_tool`, guardrail names);
  `/mcp` shows `connected (https://host)`. Run `chi update`.
- The mcp bundle signs in to a remote server that asks (OAuth): a server with no token that answers 401 shows
  `needs sign-in` in `/mcp` and a card with a **Sign in** button; `/mcp login NAME` registers chi with its provider
  and opens the sign-in page (or `/callback` the address from another device). The token is kept per address for
  every session, renewed by itself, and `/mcp logout NAME` forgets it. A client of your own: `oauth: client_id:`
  with `issuer:`. A provider that takes a client id metadata document gets chi's own
  (`https://dmitry.it/samagotchi/oauth/client.json`) with no registration; `client_metadata_url:` names another,
  `false` none. Nothing signs in by itself. See docs/bundles.md (The mcp bundle, Sign-in).
- For bundle authors: `ctx.card(…, between_turns: true)`, a card from a thread of your own that never lands in a
  running turn's block; `chi.tool_source` groups take `state: :needs_user` (a search and a call say the source's
  line); `Samagotchi::Plugin::Secrets::Busy` and `Unavailable` are stable to rescue.
- For bundle authors: `ctx.http.stream(method, url, …) { |res| … }`, a streamed answer: the status and headers
  first, then the body as it arrives (`res.each_event` reads Server-Sent Events, `res.each_chunk` the raw pieces).
  Leaving the block closes the connection. The test kit's `bundle.http.stub` takes `events:` and `chunks:`.
- For bundle authors: a plugin can be split into several files, listed under `plugin: parts:` in manifest.yml
  (each with its sha256; `chi bundle check --fix` fills them). chi checks and loads them in order before the plugin
  file, into the same namespace; `chi bundle status`, `diff`, `build` and `check` know them. See
  [plugins.md](docs/plugins.md#a-plugin-in-several-files).
- For bundle authors: `ctx.cancel_controller`, the Stop `ctx.cancelled?` reads on this thread (an init task's own, else
  the running turn's), to hand to `ctx.http`'s `cancel:` or a thread of your own.
- chi web takes a message and answers it in one call (`POST /api/sessions/ID/ask`), for a thin client such as an
  iOS Shortcut or a script: the answer comes back within 35 s, or a wait token to send to `…/wait` until it does.
  `…/answer` takes `wait`, and a new session's 201 has a token too. See docs/thin-clients.md.
- In the web's picture viewer, a diagram's nodes can be pointed at, when its bundle reports them (chi-mermaid 0.2.0
  and later): the mouse over a node outlines it, a tap or click selects it and a card above the zoom bar names it, an
  arrow or its label selects the arrow, a tap on empty space clears. On a phone a tap takes the nearest node within a
  fingertip, unless an arrow or its label is right under it. Tab, the arrow keys and Enter reach the nodes; Esc
  clears, then closes. A drag, a pinch and a double tap work as before. For bundle authors: `render` may return
  `{ svg, regions }` when `chi.features.regions` is set ([plugins.md](docs/plugins.md#block-renderers)).
- For bundle authors: a card action can open an address, `{label:, url:}` (an http(s) one with a host): the web
  draws a link to a new tab with the host named under the buttons, the terminal prints the address whole. It sends
  nothing to the session and doesn't make a card ask. Set `requires_chi: ">= 0.183.0"` by hand.
- For bundle authors: `ctx.secrets` (`get`, `set`, `delete`, `update`), the bundle's tokens in 0600 files under the
  state dir, apart per bundle; `update` reads, changes and writes under a lock that holds across workers. The test
  kit keeps them in memory (`bundle.secrets`, `bundle.set(secrets: …)`). chi's model is kept off them by accident
  guards: its file tools are refused there, and a shell command naming the folder asks you once.
- For bundle authors: `ctx.sign_in(title:, button:) { |redirect_uri| address }`, a browser round trip: a card with a
  button to the address, a listener on 127.0.0.1 for the browser's return, and `flow.wait` for its query. A browser
  on another device ends on an address that doesn't load: `/callback <address>` (a new session command) finishes it
  there, shown as `/callback …` everywhere. Timeout, cancel and the worker leaving replace the card; `cancel:`
  (a tool's `ctx.cancel_controller`) lets the turn's Stop end it.

### Changed

- chi web asks about a delete in one sheet that says what goes, what is stopped first and what stays, with one button
  that names the outcome (no browser dialog, no second ask). Archive asks in the same sheet when background tasks still
  run, or says why it can't archive now. The tap stops only the tasks the sheet named.
- In the picture viewer, a double tap whose finger moved a little (up to 10 px) now counts as one.
- `chi bundle install` and `chi bundle upgrade` (`--dry-run` too) start with the bundle's version: `mcp 0.8.0 → 0.9.0`
  when it changes, `mcp 0.9.0` when it doesn't, and `mcp 0.9.0 (already current)` when the upgrade has nothing to write.

After updating, reload any open chi web page: one still on 0.182.0 shows the mcp sign-in card without its button.

Update with `chi update` (bundles: mcp 0.9.0, the dev profile 0.7.9).

## [0.182.0] - 2026-11-21

### Added

- In the web, a fenced block chi can't draw in the newest answer (a `chi-ui` picks or walk, a Mermaid diagram) is
  asked for again once, on the side: no message is sent and no turn runs. The fixed block draws with "Drawn after a
  fix" under it, and the saved answer holds it. A fix that didn't help, or an older answer's block, gets an "Ask in
  chat" button that fills the composer. `web.block_fix: off` turns it off.
- `chi sessions delete --dry-run ID...` prints what the delete would do and deletes nothing: what goes, what is
  stopped first and what stays (the web's delete sheet in the terminal), and which of `--force` / `--stop-tasks` it
  needs; with `--chain`, the chain's. It exits 1 when the delete would be refused. With `--remote` it needs a chi
  web of this version.

### Changed

- Deleting a session (the web, `chi sessions delete`, `/exit --delete`) now deletes its stopped delegates with it; a
  running delegate keeps running on its own. With `--remote`, an older chi web still leaves them.

### Fixed

- A remote archive refusal keeps the hidden session count and names every worker stopped before its task check.

Update with `chi update`.

## [0.181.0] - 2026-11-21

### Added

- In the web, an attached image opens in a full-screen viewer, fitted: pinch, Ctrl/Cmd + scroll or the bar's − and +
  zoom (sharp at every size), a drag or scroll moves, a double tap goes close and back, ✕ or Esc closes. A tap on
  the picture no longer closes it.
- In the web, one tap on a drawn diagram (a mermaid block) opens it in that viewer, fitted to the screen, to zoom in
  and move around; in the answer it stays fitted to the column (the tap no longer switches it to its natural size).
  On a phone the diagram's rendered | source switch stays shown, faint.
- In the web, the working set's reader and peek show a memory and a whole read of a `.md` file as rendered
  markdown, with a `rendered | source` switch on the reader's cards (the same small pill on a phone); a memory's
  peek starts at its body, without the front matter. A slice of a file stays numbered source.
- chi reminds you once on stderr when no core safety bundles are installed, including in a one-shot.

### Changed

- A background task's folder (`tmp/tasks/`) is added to the repository's `.git/info/exclude`, so `git status`
  doesn't list it.
- In the web, the working set's peek and reader say an item read in the step still running shows once that step's
  tools finish, rather than "Nothing of it in the conversation yet".
- `chi bundle status NAME` reports a rule or script with no recorded sha256 as `[unrecorded]`, not `[modified]`.
- The web's working-set list opens on what chi touched last: "Read in this session" first, newest first (a row's
  step tag is its last touch), the conversation's row, then "From the start", folded to one line with its
  `held twice` count. Rows don't move while the list is open; new ones come in on top.

### Fixed

- The known-names guardrail no longer flags a project's class name in backticks
  (`CoffeeAssistant` for `coffee_assistant`) as a typo.
- A streamed answer that stops mid-way (no text, reasoning or tool call for `stream_idle_timeout` seconds; default
  120 on remote hosts, off on local) is closed and asked again like a dropped stream, then fails with `the model's
  stream stalled …`, instead of waiting on keep-alives until the read timeout.
- The objectives strip no longer shows an empty 0/0 bar when every objective is dropped, and disappears at once when
  the list goes away.
- A continue no longer starts with an empty Objectives bubble when every objective was dropped.
- Deleting a session no longer sometimes refuses it as in use while chi web is checking it.
- The peer chip says when no inbox is attached, rather than blaming a remote.
- Sending a peer the same part twice no longer marks the first, answered send "not sent" in the web: each send has
  its own id.

Update with `chi update` (known-names 0.2.1 carries the backtick fix).


## [0.180.0] - 2026-11-20

### Added

- In the web, a send to a paired peer (Claude, Codex) and its answer link to each other: the send's row says
  "waiting 2m", "changes · answered after 6m" or "not sent" and jumps down to the answer; the answer is a bubble
  from the peer with its verdict and summary that jumps back up to the send, chi's instruction to the model folded
  away.
- In the web, a paired peer is one chip in the session bar instead of its two `-inbox`/`-outbox` chips: it says
  paired, waiting 2m, answered (with the unread dot), can't send or answers only, and opens a popover with the
  last exchanges (a tap jumps to the send), View latest answer, the status card and Unpair (a bottom sheet on a
  phone).

### Changed

- The terminal shows a peer's answer note as `Claude answered · <summary>` (`Codex answered · …`) instead of `note from context claude-outbox: …`.
- A bundle that needs a newer chi now gets a warning for its `bundles:` section in config.yml, and
  `--set` refuses its settings saying so, whether or not it has a plugin.
- A bundle's plugin, rule or script that isn't as installed is refused in one wording and one order everywhere (the
  log, the load failures, the web's errors): "bundle NAME's plugin/FILE isn't recorded / is missing / differs from
  the installed one (reinstall the bundle)". A rule with no recorded sha256 now says so instead of "differs", and
  `chi bundle status NAME` shows such a plugin `[unrecorded]` instead of `[modified]`.

### Fixed

- A background task whose shell ends just as chi exits no longer stays marked running with its leftover process left behind.
- A context source from a bundle whose manifest.json doesn't read, or isn't an object, now fails its fetch with a clear
  reason, instead of an internal error or running its command unchecked.

## [0.179.0] - 2026-11-20

### Added

- A peer's answer names the send it answers: claude-peer and codex-peer messages carry a `ref:` line, the peers'
  chi-peer skills give it back as `re` in their reply (reinstall the skill with `/claude install-skill` or
  `/codex install-skill`), and chi keeps it on the answer's note and the send's row for the web to tie them. The
  model reads the same text as before; an older skill's answer works as before, unlinked.
- A per-session peer exchange log records sends, transport failures and answer summaries for the owner's web view,
  without storing answer texts.

### Changed

- The retention sweep, and a `chi scratch` session's cleanup, stop the background tasks a deleted session started
  (logged per task); the sweep now runs off chi web's session list lock.

### Fixed

- A guardrail plugin (`plugin: required: true`) whose bundle's manifest.json doesn't read now denies tool calls,
  as its rules would, instead of only being reported.
- A reloaded turn keeps an answered question and an asking card (check-in's) in the order they showed live: a card
  that stopped asking mid-turn no longer moves back into its first step, and one still asking no longer jumps above
  the question answered after it.

Update with `chi update`.

## [0.178.0] - 2026-11-20

### Changed

- Deleting or archiving a session whose background tasks still run now asks first: the web names them and offers to
  stop them and delete/archive; `chi sessions delete|archive` (and `/archive`, `/exit --delete`) refuse and name them,
  and `--stop-tasks` stops them first. With `--remote` this needs this chi on both ends: an older chi web can't stop
  them, an older CLI can't delete or archive such a session there.
- chi no longer reads a guardrail approvals.json list written by chi 0.166 and before (set aside with a warning; allow
  again what you need), or a session's cards.json from before 0.151.0 (earlier cards don't show).

### Fixed

- `chi sessions restart` no longer refuses its fallback for a background task that already ended (a record a crashed
  worker left marked running).
- A background task's leftover process holding its log is stopped even when chi exits just after the task's shell
  ends, instead of running on after a one-shot or worker exit.
- chi web: the working set's peek and reader show a running turn's reads while it runs, not only once the turn has
  ended; they ask again only when the open item changed.
- `chi sessions restart` (and the web's restart) of a session being deleted says "the session is being deleted"
  instead of "its worker is still starting"; a schedule's skip says the same, and for a worker on a newer chi says
  to restart chi web or update chi, instead of "its worker is starting or leaving".

Update with `chi update`.

## [0.177.1] - 2026-11-19

### Fixed

- chi web: deleting a chained session no longer deletes more than the sheet showed when something changed since it
  opened (a delegate that finished, a schedule, a continue); the sheet shows the new plan to confirm.
- chi web: a participant's failed Verify turn comes back in their composer as a Verify turn, not plain text.
- `/working-set add system/x` is no longer refused as "already in the system prompt" when only a project memory x
  is there (and the reverse); a bare name still matches either scope.
- A message sent to a session while it is being deleted is refused ("the session is being deleted") instead of being
  reported delivered and then lost.
- `chi sessions restart` (and the web's restart) of a stopped session, or one being stopped, is refused at once with
  what to do, instead of waiting for a restart that never comes.

Update with `chi update`.

## [0.177.0] - 2026-11-17

### Added

- chi web: the working-set list is now a view of what is in chi's head, in three groups: **From the start** (every
  part of the system prompt, with its size: tools, the base prompt, the identity memory, model notes, preloaded
  memories, AGENTS.md, plugin sections, the memory indexes), **Read in this session** (files, memories and URLs) and
  **Conversation** (the rest of the context). The line under the header says how much is in chi's head now. Each
  group folds, and the fold is kept per session.
- chi web: the list's turn picker is a lens. Picking a turn (the arrows, a footprint, the rail) keeps the whole list
  and lights the rows that turn touched with its step tags; the rest dim. The line under the header says what the
  turn touched and how many items were new.
- chi web: a memory that is in the system prompt and was also read again shows "held twice", with the extra size.
- Sessions record the sizes of their system prompt's parts (`prompt_parts`), which the list above reads.

### Changed

- chi web: the working-set list's header no longer shows "N items · ctx %"; the line under it does. On the phone the
  header fits on one line, and the list's rows and buttons are 44 px tall.

### Fixed

- chi web: the working-set list includes model notes in the system prompt and redraws an open list when notes change.
- /working-set add: refuse to re-read a memory already in the system prompt unless its output is in the working set.
- chi web: a project memory and a system memory with the same name are no longer shown as one row.

Update with `chi update`.

## [0.176.0] - 2026-11-16

### Added

- chi web: `web.stage_collapsed` (off by default) starts every session's stage folded to its status row, a
  participant's page too; a session you fold or unfold by hand keeps its own.

### Changed

- chi web: the stage's fold, the working-set rail's, the composer's fold and its dragged height are kept per
  session (per browser): what you do in one session no longer shows in another, and coming back finds it as you
  left it. A running turn's opened cloud, the steps opened in it and the working-set reader come back too when you
  switch away and back during the same turn (this tab only). The old page-wide choices are not carried over.

### Fixed

- chi web: a participant's failed turn puts their text and images back in their composer (it gave them nothing
  back before); only their own turn does, never the owner's or another participant's.

## [0.175.0] - 2026-11-16

### Added

- chi web: the page's session read says how the live worker's snapshot read went (`live_read`: ok, none, failed),
  and a failed one logs the why and the elapsed ms to chi web's debug log.

### Fixed

- chi web: a running session always has its stage — the turn in progress, or a bare "running" row with Stop turn
  when the page has nothing to draw — so a turn missing from the stage no longer leaves the page with nothing. The
  stage marks itself when that happens (`data-stage-missing`), and says once in the console what the read had.
- Tool output with invalid UTF-8 no longer breaks task tracking or finishing a background task.

Update with `chi update`.

## [0.174.0] - 2026-11-15

### Added

- `chi sessions delete --chain` deletes every link of a session chain, with their finished delegates (running ones are
  left running). A schedule on the chain refuses it.
- chi web: Delete on a session of a chain asks first, in the ⋯ panel (or at a card's ✕): delete this link, or the
  whole chain, each saying what comes back and what goes. A session in no chain keeps the plain confirm.

### Changed

- Deleting a chain's newest link (CLI, web, `/exit --delete`) undoes its continue: the previous link comes back to the
  lists (not started) with the delegates and notes that had moved on, and the CLI says so. Before, the earlier links
  stayed archived and dropped out of every list. A delete is refused while a continue of that session is under way,
  and a schedule's first or current link can't be deleted. Against an older chi web, `--remote` deletes plainly.
- chi web: a chain whose earlier links were deleted says "earlier links deleted", whoever deleted them (it said "pruned
  by a schedule").

### Removed

- Bundles: `Samagotchi::Tools::TaskRuntime::TASKS_DIR` and `::EXIT_CODE_FILENAME`, kept one release after they moved;
  name `Samagotchi::TaskFiles::TASKS_DIR` and `::EXIT_CODE_FILENAME`.

### Fixed

- chi web answers successful requests without draining large ignored bodies first, closing the connection instead.

Update with `chi update`.

## [0.173.0] - 2026-11-14

### Added

- chi web: a participant's ↑ in the composer recalls their own earlier messages in that session (never the owner's or
  another participant's). Messages they sent before this update aren't recalled, and a new invite starts empty.

### Changed

- The terminal and chi web start a little faster and use a little less memory: they no longer load the code that runs
  tools (about 40 fewer files).

### Fixed

- Web: after a reload, a second question or approval from the same step of a finished turn no longer repeats the step's
  reply above it, as live.
- Web: `/api/update`'s answer to a body over 16 KB is `413 too_large`, as every other route's, and a stop whose body
  is over 4 KB is refused instead of using the default wait.

### Security

- chi web no longer reads a form or file body sent with the page's `?token=` link before checking the token: a large
  one sent to the login page was read into memory or temp files by anyone who could reach chi web.
- chi web caps every request body: 64 KB unless a route needs more (a turn, an image, a context push). A bigger one
  gets `413 too_large` and the connection is closed, instead of being read whole, so a participant can't fill chi
  web's memory with one request.

Update with `chi update` (slow-commands 0.2.6, the core profile 0.4.4).

## [0.172.1] - 2026-11-14

### Fixed

- `execute`: the hint for a background process that left the command's process group and is still running now says chi
  can't stop it and to kill it if it shouldn't run, instead of advising how to keep it running.
- Web: a card you folded while the turn waits stays folded after a reload or a reconnect when the session has an answered
  question (in its history, or earlier in the same turn); it used to come back unfolded. Answering one card no longer
  unfolds another you folded.

Update with `chi update`.

## [0.172.0] - 2026-11-14

### Changed

- Participants: one kind of invite. An invited person's turns act in the session under your guardrails (asks come to you, Allow once only); there are no read-only turns any more. `chi share` and the panel's Invite always say so, and refuse to invite anyone to a session whose worker is older ("restart the session first").
- `chi share`: text invites and `ls` label the stored `reviewer` role as `participant`.
- Participants: a link an older chi issued for read-only review turns has ended: opening it says "This link is from an older chi: ask the session's owner for a new one", the panel lists it as "ended (older link)", and its queued turns are refused. Invite them again. Restart `chi web` after updating: an older chi web still running keeps such a link opening (and its conversation readable) until then; restarted sessions refuse its turns either way.
- A session an older chi started as a review is an ordinary session now: it stays in the list, its participants' turns act like anyone's, and a continue carries its last answer and objectives.
- `toolkit.kits.review` is an ordinary config kit name now (there is no built-in review kit).
- `chi` commands that run no turn start faster: `bin/chi` no longer loads the engine for every command (`chi --version` 203 → 63 ms, `chi home` 204 → 69 ms, `chi sessions list` 206 → 149 ms on a Mac Studio).
- Participants' words: links are "this link …" rather than "this review link …", a participant's prompt is labelled `invited`, their badge reads `· pair` (an older chi's read-only turn `· read-only`), and `chi send` says "queued as turn T".
- Participants: a participant's turn uses only your approvals for this session ("Allow … for the session"); a call your repo or rule approval would allow asks you on a card.
- Participants: a participant's turn in your own Verify fresh child is refused before it starts ("revoked"), rather than starting and having every call denied as an older chi's.
- Input that names no sender is never taken as yours: its `/model x` line is text and its `!` line is refused, it doesn't un-archive the session, and the worker's `POST /command` without a `client_id` answers 400 (every chi UI and command names itself); from a participant, a delegate, a plugin or an id chi doesn't know it answers 403 and runs nothing. A session's first prompt and your Continue / Stop on a card still count as yours.
- Participants: a participant's client id is `participant:<id>` (was `review:<id>`); a `review:<id>` from before (drawn turns, queued input, an older `chi web` or worker still running) is read as a participant's until 0.173.

### Removed

- Review sessions: `chi review` (and `chi --remote … review`), the web's Start review and the start page's review files.
- Apply: the owner's turn quoting a review turn's proposal, on the web.
- `chi share --agent`, `/share --agent` and the panel's person / agent choice: a participant is a participant. An invite link still works from the command line (its token as a Bearer header).
- The plugin API's `ctx.review?` and `ctx.sessions.review`, with no stub: a bundle that still calls them gets an error (NoMethodError) there, and is flagged by `chi bundle check` and on `chi update`. The coordinator bundle's `/coordinate review` goes with them (coordinator 0.9.0; inline-widgets 0.1.2 and github-pr 0.6.5 treat every session alike).

### Fixed

- `chi -p` in a terminal: a turn that ends with an empty answer prints "chi: the model gave an empty answer" again, instead of an error (NameError) since 0.171.0.
- chi web: a memory in the working set is marked stale when a project memory or model overlay now answers its read.
- A background task that leaves processes running after its command ends (`cmd &` without `wait`) has them stopped, as `execute` does, and the task's result says so. `execute`'s note on a stopped background process now says to start a long job with `task_create` in the foreground (no `&`).

Update with `chi update` (it upgrades coordinator to 0.9.0, github-pr to 0.6.5 and inline-widgets to 0.1.2), then restart chi web and running sessions (`chi sessions restart`).

## [0.171.0] - 2026-11-14

### Added

- chi web: see what chi has of a working-set item: a row's ▸ in the working set list peeks at its latest edit or read, and "Open the timeline" (also a tool row's "timeline" and a file ref's "What chi has") shows every read as merged line slices over a strip of the file, every edit as its diff, slices chi no longer has greyed, and for a memory that changed since chi read it, the diff to what it says now.
- chi web: a participant can attach images to their own turn (paste, drop or the image button); they see their own thumbnails only, up to 40 images per invite, within their cap.
- chi web: a participant can Revise the answer to their own message (when no one else's turn came after it); the earlier version folds into a stack on every page, and a participant's page now draws Revise stacks too.

### Changed

- chi web: the opt-in reload check (`web.reload_check`) now compares a turn's cards and answered questions, not just its rows: a card or question a reload places differently is a mismatch.
- chi web: a participant's message sent while their own turn runs now goes into that turn at its next step, as the owner's does; during someone else's turn it still waits and runs as their own turn after it.
- chi web: a participant's link now opens the main page: the same conversation, live turn box and composer as the owner's, with their name and link expiry at the top, their spending against the cap under the composer, Stop turn on their own turns, "waiting for the owner" (and for what kind of thing) when their turn needs you, and the composer giving way to one line at their limit, in a stopped session or once their link ended. Your messages read "owner" to them; they get none of your controls and no file panel.
- chi web: pressing Enter twice while a message is still being sent sends it once.

### Removed

- chi web: the separate participant page (with its Plan view of a review's files) and the owner's "Participant view ↗" in the participants panel.

### Fixed

- A reply that is only a tool call written as text, closing with `</tool_call>`, is asked again instead of taken as the answer.
- chi web: a memory in the working set is marked stale when its file, or the model overlay read with it, changed since chi read it.
- chi web: a page opened while a turn runs shows the context percent at once, not `ctx ?`.
- chi web: in the iPhone Home Screen app, the top bar no longer sits in iOS's blurred band under the clock.
- chi web: a question card folded in the turn box stays folded after a reload or when the page reconnects mid-turn.

## [0.170.0] - 2026-11-13

### Fixed

- chi web: the working set between turns now matches the running session's next-turn view, including pending adds.
- chi web: when two cards wait, answering the front card fits the box to the card left (no gap under check-in).
- chi web: the session cards' "question" / "approval" / "out of steps" badge goes as soon as it is answered.
- chi web: a question replaced before it was answered no longer leaves its old message saying "asking you".

### Changed

- chi web: an answered approval shows chi's line first, then the command and the answer.
- chi web: while check-in waits during a tool call, the box's top row shows that call's time.

## [0.169.0] - 2026-11-12

### Changed

- chi web: every card that waits for you docks alone above the composer, and the turn so far (your message, the steps
  line) goes into the conversation: chi's question with or without a message before it, an approval, a delegate's
  relayed card, a hook's question and check-in's card. chi's line before its own question or approval becomes a bubble
  in the conversation (`chi · step N · asking you`, `↑ its reason` on the card); a relayed card, a hook's question or a
  card with no line before it shows alone. The box has no steps chip once the turn is in the conversation. Folded, its
  row says what the card asks (an approval: its summary and the command's start; check-in: its title).
- chi web: while check-in's card waits, the box's top row says the call chi runs now and the dot keeps blinking; when
  chi writes with the card still open, the text streams in the box under the card and the row says "writing". The
  composer no longer says a message waits for the card: check-in doesn't stop the turn.
- chi web: with two cards waiting at once (check-in still open, then a question or an approval) the box shows one at a
  time, the one that stops chi in front, with `‹ 1 of 2 ›` in its top row to page between them.
- chi web: at the step limit the turn goes into the conversation at once with its card right under it, as a reload
  draws it; no box waits with it.
- chi web: no amber on question and approval cards or on the box a card waits in (edge, tint, ▸, the option's radio);
  amber stays on a waiting message's edge and "asking you", and on the box's "waiting for you".
- chi web: the question waiting above the composer has one fold, the stage's ▾. Folded, its row says "waiting for you"
  and the question (on a phone, on a second line), so the conversation gets the room; a tap on the row brings the card
  back. The fold is for that question only and isn't saved: a question always arrives open, also when you keep the
  stage folded while chi works, and after the answer the stage is as you had it.

### Fixed

- Bridge: a broken objectives store no longer breaks snapshots, SSE resets or attached clients; the web falls back to
  its file view.
- Guardrails: approvals saved by chi 0.166 and before as a list are read and retained after the next write.
- chi web: after a reload, the objectives strip matches the running session's view; it no longer flips on update.
- Guardrails: approvals in an unversioned `approvals.json` object are read instead of set aside.
- chi web: a card waiting in the stage (a question, an approval) no longer closes to its title line in an empty box
  when its title is clicked; its own ▾ is gone while it waits.

Update with `chi update`, then restart chi web and running sessions (`chi sessions restart`).

## [0.168.0] - 2026-11-11

### Changed

- Stored approvals from chi 0.166 and before (a list in `guardrails/approvals.json`) are no longer read: such a file is
  set aside as `approvals.json.corrupt-*` and those calls ask again once.
- chi web: when the model asks its own question after a reply, the reply is a bubble in the conversation (`chi · step N
  · asking you`) and the stage keeps only the question's card above the composer, so you can scroll back through the
  conversation while it waits; the turn's prompt and steps move into the conversation with it, and the card's
  `↑ its reason` leads back to the reply. Answered, the card sits under the reply; when the turn ends the reply folds
  into the card's two lines as before. The same after a reload while the card waits or after it was answered. The
  question's own room and its `❓ Answer ↓` pill are gone. Approvals, relayed and hook questions are unchanged.
- chi web: in a session the running turn's stage and the composer are as wide as the conversation's column (at most
  960 px, centred, and clear of an always-shown scrollbar), so a wide window no longer draws them wider than the
  messages above.

### Fixed

- chi web: after a reload mid-turn, a question answered earlier in the running turn keeps the reply that asked it (its
  two muted lines), as it does live.
- chi web: the opt-in reload check (`web.reload_check`) no longer reports every turn with a question as different.
- `chi bundle list`, `status` and `diff`: an extra argument is refused (exit 2) instead of ignored.

Update with `chi update`, then restart chi web and running sessions (`chi sessions restart`).

## [0.167.0] - 2026-11-11

### Added

- Objectives: a move says where its objective stands, `progress` (the default), `blocked` or `done` (the `objectives`
  tool's new `state`). `/objectives` and the web's move line and list say "claims done" or "blocked" beside the move;
  a done move is the agent's claim, and you still mark the objective done yourself.
- Objectives: a done move whose own turn's last command failed, or that edited files again after a command checked its
  edits, is marked `not backed: …` under it (muted, in `/objectives` and the web), read from the turn's runs by chi,
  not the model.
- chi web: the newest turn that edited, wrote or ran a command and recorded no move on the objectives says `no move
  recorded` under its steps, while the list has an active objective (not for a canceled or failed turn, nor a
  participant's).
- Objectives: the tracker, `/objectives track`: one side request reads the session's record and says where each active
  objective stands (`done`, `progress`, `blocked` or `no sign`, with what in the record shows it), as a card and as
  `track: …` under each objective, beside the agent's own moves; in chi web, "Where are we?" at the list's foot and on
  the `no move recorded` line. Information only, on `objectives.check_model`, at most
  8 objectives per read. `objectives.tracker: on` (default `off`) also runs it by itself after a turn of yours that did
  work and recorded no move; your next turn cancels it. With a hosted `check_model` that sends the session's record off
  the machine after such a turn, without a tap.

### Changed

- The `objectives` tool's schema has a new optional `state` (on `full`, the coordinator kit, and among the deferred
  tools on Anthropic's wire): a one-time change of the request's tools block, so the first request after the upgrade
  doesn't reuse the prompt cache's tool prefix. A session with no objectives list sees no other change.
- Guardrails: approvals.json is now written versioned (`{"version", "approvals"}`), and a list file from 0.166 or
  before is rewritten versioned on its first read. Sessions still on 0.165 or older should be restarted
  (`chi sessions restart`); a downgrade to 0.165 or older sets the store aside as a recoverable
  `approvals.json.corrupt-*` file.
- Bundles: an install record from 0.157 with class-file hooks is no longer announced (at the first turn, in
  `chi bundle status` or in `chi update`); its hooks still don't load. Reinstall or upgrade the bundle to clear them.

### Fixed

- Web: the Invite form's note on binding a link says "their account", as its field and `chi share --identity` do,
  not "their email".
- chi web on iPhone: no text field gets Safari's "AutoFill Contact" bar any more (the composer, the all view's search,
  the rename field, and the composer after a picks note or the invite form has been shown).
- chi web's top bar: the all-sessions header (search, count, archived, Select) moves to a line of its own with the bell
  where it doesn't fit beside the sessions pill (about 601-760px wide) instead of covering the pill's end; on a phone the
  project chip cuts its name with an ellipsis rather than pushing "all" under the pill (a 320px start page with the strip
  hidden).
- chi web: when the page can't reach chi web, the session bar's status chip says "retrying", then "offline" (the full
  words in its tooltip) instead of "reconnecting…" / "can't reach chi web", so the bar no longer shifts; during a running
  turn only the stage says "reconnecting…" and the chip keeps "running".
- chi web on a phone: the status bar takes the top bar's tint (the theme-color under 600px wide is the colour the page's
  top edge starts with, and the page's accent tint now runs down from that edge), so there is no seam between them in
  the Home Screen app or a Safari tab, light or dark.
- `chi schedule add --date`: a day the month doesn't have (2026-02-30, 2026-04-31) is refused as not a real date
  instead of rolling into the next month.
- `chi sessions list`: an unknown `--sort` or `--order` value is refused (exit 2, naming the ones it takes) instead of
  listing in the default order under a footer that names the bogus value.
- `chi schedule list` and `chi schedule tick`: a `--format` other than `text` or `json` is refused (exit 2), as the
  other commands' `--format` is, instead of printing text; `tick` fires nothing then.
- `chi bundle status`, `diff` and `list`: an unknown flag is refused (exit 2) as for `install`, instead of being dropped
  and its value read as the bundle's name (`chi bundle status --format json` looked for a bundle `json`); `--help`
  prints their usage.

Update with `chi update`, then restart chi web and running sessions (`chi sessions restart`).

## [0.166.0] - 2026-11-11

### Added

- Web: a running turn that has sent nothing for 30 s says so in the stage ("quiet 0:40", "thinking quietly 0:50"
  before the first token, "reconnecting…" when the stream dropped); it clears on the next event and stays off while a
  tool runs or a card waits.

### Changed

- Guardrails: approvals.json reads a versioned `{"version", "approvals"}` store as well as today's list, and keeps
  writing the list for one more release so a 0.165 session sharing the store doesn't set it aside. From 0.167 the
  store is written versioned.
- chi web on a phone: the composer has no row above the text field. While a turn runs and you type (the text field
  focused or holding text or images) or have `cut in` or `queue` armed, where a message goes in and those chips show
  in the session bar, in place of the status, ctx and speed; otherwise the bar keeps them. The composer is shorter and
  still never changes height.
- chi web on iPhone: the page uses the full screen and keeps the composer, sheets, toasts and the lightbox clear of the
  notch and the home indicator (Home Screen app and Safari); in a Safari tab the composer no longer sits under the
  toolbar (100dvh).
- chi web: the top bar is one line at every width: its words share one text line, the plus is drawn, both pills are
  as tall as the bell, and the project pill and `all` are one control. A phone's bar keeps its tap targets and its row.

### Fixed

- A plugin's `ctx.sessions.read` of a live session gets its messages and running turn again (it read an older reply
  shape and saw no messages and never running).
- chi web on a phone: the ⚙ chip marks changed settings with its blue dot alone, without the accent border that was cut off at the top and bottom.
- chi web going away while a session is open no longer replaces its conversation with "Error: Failed to fetch": the
  conversation stays and the session bar's status says "reconnecting…", then "can't reach chi web" once the retries
  run out; it clears when chi web is back and the session is read again.
- `chi web --help`: `--new-token` says it replaces chi web's access token for every way in (LAN, `--tunnel tailscale`, a proxy), not only the LAN's.

Update with `chi update`, then restart chi web and running sessions (`chi sessions restart`).

## [0.165.0] - 2026-11-11

### Changed

- Guardrails: `tool: shell` rules and child boundaries also match plugin tools whose `targets:` declare a command,
  so a plugin's read-only command in another checkout no longer asks.
- web: the session bar is one row at every window width. What doesn't fit folds into `⋯` by priority, lowest first
  (the folder and 🧰 first, then the notes, set and participants, the model, the clock…); `⋯` is on the row everywhere,
  with a count of what it holds on a desktop and its dot when a folded item asks for a look. Archive and delete live in
  `⋯` alone. A chain whose earlier links a schedule pruned now says so on the bar (`↩ earlier links pruned`).
- A session you stopped or archived stays that way for senders other than you: a schedule's firing, a plugin's
  `sessions.send`, a `delegate` follow-up and a participant's turn start an idle session as before, but no longer
  un-stop or un-archive one (`the session is stopped; only its owner's message starts it again`). `chi send`, a web tab
  and a terminal still do.
- chi web on a phone: a session's panel runs edge to edge, tap targets are about 40px, the brand in a session is a
  round `+` (new session), and an answer's copy button floats so the first line wraps short of it. Inline code's side
  padding is 3px at every width.

### Fixed

- chi web on touch: Revise no longer looks disabled.
- chi web: an answered card that ends exactly at its line's edge brings the line back.
- chi web: a `/command` from a client that names no sender is recorded as `web:unnamed` instead of as you.
- The retention sweep's skeleton-folder prune reads the folder again under the session's lock, so a session file
  or content written between its check and its removal is kept instead of deleted.
- A worker's `GET /session/:id/state` reply is read under the event lock, so its `event_id` always matches its state.
- A Verify fresh child now keeps its session's own `parent_answers` (`--parent-answers`, `/parent-answers`), as a
  `delegate` child does, instead of falling back to config.yml's.
- A schedule no longer restarts a session you stopped: it skips it (`the session is stopped; …`), in both modes, and a
  stop that lands just before a firing counts as a skip, not a failure.
- Project marker ids no longer reuse another project's memory folder; `chi project init --new-id` gives it a safe id.
- A schedule that comes due while you are continuing its session (`chi send --new --continues`, web `continue →`) is
  skipped for that tick (`being continued as 7b2d41aa; retry at the next tick`) instead of failing as `archived`, so
  the race no longer counts toward `max_failures`. A chain you archived yourself still fails its schedules.
- A context source from a bundle whose script is gone, or that its install record has no sha256 for, now says so
  (`scripts/pr.rb is missing (reinstall the bundle)`) instead of claiming the script "differs from the installed one".
- A chain schedule whose session was archived between the tick's check and its firing now fails as `archived`, as the
  check says, instead of `the chain is gone`.
- web: a ```` ```chi-ui ```` picks row whose id starts with `!` or `/` no longer makes **Fill reply** start a shell
  line or a session command: the leading `!` and `/` are dropped from the id (`!touch x` reads `touch x: …`), and an id
  of nothing else refuses the block.
- `chi send` to a continued session no longer brings the old link back beside the new one when the continue finishes
  just as the send goes in: it resends to the new link (or says `refused: being continued; send again in a moment`
  after 10 s), and a same-mode schedule firing at that moment queues its turn in the new link instead of failing as
  `archived`. With `--remote`, the other machine's chi web needs this release for the send half.
- `chi send OLD NEW` no longer sends twice when a continue makes NEW out of OLD just as the send goes in, and a send
  with `--image` that resends that way no longer leaves its images copied into the old link (on this machine).

Update with `chi update`, then restart chi web and running sessions (`chi sessions restart`).

## [0.164.0] - 2026-11-10

### Changed

- `chi send` to a session that was continued goes to the newest link of its chain, as `chi note` does, and the old
  link stays archived (it used to come back beside the new one): `3f9a1c2e → 7b2d41aa (continued)  sent`. So a
  chain's first id keeps working as its address. `--wait --format json` reports the link it waited on as `session_id`
  and the id you gave as `asked`. A send while the continue is still running waits a moment for the new link. With
  `--remote`, the other machine's chi web needs this release too; an older one sends to the id named, as before.
- chi web has a new icon: a white brushed χ on the same dark tile (tab, Home Screen app, notifications). An iOS
  Home Screen app keeps the old icon until you remove it and add it again.

### Fixed

- A review session (`chi review`) no longer teaches the model the `chi-ui` picks and walk widgets: its participants'
  page doesn't draw them, so they read raw YAML. The owner's working sessions, paired ones too, keep them.
  (inline-widgets 0.1.1)
- chi web behind an auth proxy: when the proxy answered the widgets' stylesheet with its login page, `chi-ui` widgets
  stayed unstyled until a reload; the next widget drawn now fetches the stylesheet again.
- chi web: a `chi-ui` walk step whose only cases loop back (a retry from an earlier step) no longer hides Next, so
  the walk can go on past it.

Update with `chi update` (it upgrades inline-widgets to 0.1.1), then restart chi web.

## [0.163.0] - 2026-11-10

### Added

- `chi project init` and `chi project` name memories saved from a project's subfolders before init (found from this
  machine's sessions), and `chi project init --merge-subfolders` moves them into the project's memories folder.

### Changed

- One way to draw a finished turn on reload. A tab opened before 0.157 shows turns without their steps until it
  reloads.

Update with `chi update`, then restart chi web (it draws every finished turn from its drawing now); workers from
0.162.0 keep working (N-1).

## [0.162.0] - 2026-11-10

### Changed

- chi web draws every finished turn the way it was drawn live; turns from before drawings (and past the newest 100)
  are drawn from a drawing rebuilt from their messages, with small differences (no hook notices or durations that were
  never kept).
- chi --attach draws the last turn the same way for every session.
- A forked session and a one-shot run keep their turns' drawings.

### Fixed

- The copied-folder notice (two folders sharing a chi project id) no longer tells the original to take a new id: it
  names both folders and says to run `chi project init --new-id` in the copy.
- chi --attach draws the last turn as live even when a note came after it.
- chi web no longer leaves a language's diagrams as source for the whole session when a renderer file's download
  stalls (behind a proxy or a tunnel): the download is bounded at 15 s like the rest of the load.
- A chi-ui walk's case that goes back to its own step (a retry) is drawn disabled as "this step" instead of a button
  that did nothing.

Update with `chi update`, then restart chi web and running sessions (`chi sessions restart`): workers from 0.161.0
keep working (N-1); the turn drawing changes apply to workers started by 0.162.0.

## [0.161.0] - 2026-11-10

### Added

- `chi bundle upgrade NAME` and `chi bundle uninstall NAME`, when the bundle's plugin changed (or an upgrade brought
  one in) and a session running it can be restarted, end with one line naming those sessions and
  `chi sessions restart ID` for each (nothing on a dry run, with no restartable worker, or when the plugin is
  unchanged — only the plugin stays in a worker's memory; its rules reload by stamp and its scripts run from disk).

### Changed

- Worker restart hints now follow one compatibility rule: the current and previous minor release are supported.
- `chi bundle install` and `chi bundle upgrade` refuse a memory, plugin or script whose bytes disagree with the
  sha256 its manifest declares, before writing anything (`Checksum mismatch for FILE: ...; chi bundle install
  --force installs it anyway`, exit 1). `--force` installs it anyway, as it already does for an edited memory (its
  copy going to the trash first) and for a bundle whose `requires_chi` this chi doesn't meet; a dev install, a
  non-strict run, `chi update` and a bundle profile keep the warning-only behaviour.
- Core guardrail checks judge a plugin tool by what its `targets:` say it acts on, not by its name: paths it
  declares it writes (`writes: true`) are checked like `write` and `edit`. See docs/plugins.md (Guardrails).
- `chi context push` says what a wake push did: `· chi woken` (an idle-exited session started), `· chi is stopped:
  it sees this at its next start` (a stopped session is never started) or `· chi is starting`; chi web's push
  answer carries it as `wake`. A delegate's report, or a push, now wakes a session whose file still said stopped
  without a `chi sessions stop` behind it: only the stop marker means stopped.

### Fixed

- A session being started is no longer pulled from under its worker: a session resumed while the retention sweep runs
  is not deleted, two starts at once (chi web and a `chi send`, a delegate's report) start one worker, and a second
  continue of a chain can't archive the link the first one just started. A deleted session no longer comes back
  when a worker that still had it saves.
- A `chi sessions stop` that lands while a session's worker is leaving (an idle exit, `/exit`, a signal) is no longer
  undone by a new worker started for input or delegate reports that were waiting: the session stays stopped and
  they wait for its next start, as a stop during a restart already did.
- Session deletion and retention now also end participant grants and purge System 1 runs and context-candidate records.
- An interrupted continue now repairs its archived previous link when no successor was saved, so the session stays listed.
- A note sent to a session that was continued (`chi note`, `send_note`, `chi broadcast`, chi web) reaches the new link
  (`chi note` prints `OLD → NEW (continued)`), and notes waiting when it was continued move with it; a note that
  still lands in the old link as it is continued is taken by the new link's worker, and a continue that fails gives
  the notes back. An `/objectives` edit stays in its own session.
- `chi bundle uninstall NAME` of a bundle whose install was interrupted before its record (only the
  `pending.json` journal left) retags the index line of a kept shared file in the journal's own target folder, not the
  current folder's: run from another project, it no longer edits that project's `index.md` for a file living elsewhere.
- A schedule counts a firing only after its turn completes: failed, canceled or unanswered turns now count toward
  `max_failures` with the reason visible in `chi schedule list` and `show`.
- A schedule firing left without a turn after a process interruption is recorded as a failure instead of staying
  stuck; its uncertain occurrence is not replayed.
- `chi schedule run-now` reserves an entry under the tick lock before firing, preventing an overlapping tick from
  starting the same work.
- Retention protects an enabled schedule's stored anchor and head as well as its resolved target; cancel the
  schedule with `chi schedule cancel ID` before deleting any of them.
- Schedule add, list and `schedule_task` warn when the ticker is stale and auto-tick is off; acquired ticks record
  their timestamp.
- chi web's schedule tick runs outside the session scan loop, and overlapping hub scans do not start a second
  tick while one is in flight.
- The web chain chip waits until its session is in the loaded list before saying earlier links were pruned.
- A `chi send`, delegate or schedule delivery whose Bridge answered an error after it had queued the prompt no
  longer runs it twice: the client makes the enqueued id, the input-file fallback reuses it, and the worker runs
  each id once (also after a restart, a turn that already ran or was cut off by the worker's death).
- The continue's carry note of unabsorbed pushed context keeps the sources after one trimmed to the per-source 4 KiB
  cap: a source that fits the room left is carried whole even when that room is under the cap, the note ends only at a
  source it has no room for, and "[additional pushed text omitted]" is added whenever text is left out.
- The memory-orphan hint says how the other folder is keyed: a `chi project init` folder is named by its project id
  instead of "another path's hash", and a project keyed by an id is named by its folder, not by that id (so a marked
  folder whose memories stayed in its id folder after `git init` is described correctly).
- A browser tab or terminal that connects to a worker with no cursor, after its event ring has wrapped, is re-synced
  from the session instead of replaying from the middle of a turn.
- Stop (the web button, Ctrl-C in the terminal) names the turn it was pressed for, so one pressed as that turn ends no
  longer cancels the queued turn that starts next.
- `chi bundle install` and `upgrade` check that the plugin and scripts the manifest names are in the bundle before
  they write anything, so a bundle that lacks one is refused with your memories, plugin and record as they were.
- A bundle install or upgrade that is killed or fails after it copied memories (a `pending.json` journal in
  `.bundles/NAME/`) no longer leaves them as your own files or local edits: a retry owns them, `chi bundle status`
  shows no edit, the next upgrade fast-forwards them and uninstall removes them.
- A `delegate` follow-up the child's worker refuses says why, in the same sentence `chi send` prints for a delivery
  that did not go in (`DeliverResult#refusal_text`): "Error: session abc12345 refused: this session's worker predates
  queueing ... and send again" rather than the bare error code.
- A fork and a continue keep the session's `--memory` and `--mute` lists; a non-delegate child does not inherit the
  reserved `system/delegated` memory.
- A review fork carries its source's `--mute` list, but not its `--memory` preloads.

Update with `chi update`, then restart chi web and running sessions (`chi sessions restart`): workers from
0.160.0 keep working (N-1), but the new starting marker, session inbox and stop-during-leave rule apply only to
workers started by 0.161.0.

## [0.160.0] - 2026-11-09

### Added

- A folder made a chi project with `chi project init` keeps its memories when you move or rename it (an `id:` in
  .chi/project.yml); rerun `chi project init` in an older project to adopt one, `--new-id` to split a copied folder.

### Changed

- `schedules.json` keeps what a newer chi wrote (its format version, unknown fields, entries this chi can't read) when
  an older chi rewrites it.
- The `SessionManager.run_session_loop` forwarder for older boot strings is gone: a chi web or terminal still
  running 0.158.0 or older must be restarted after updating, because a worker it spawns names that entry.

### Fixed

- A message that starts with `!` runs as a shell command only when a person sends it (a web tab, a chi TUI, `chi send`):
  from a delegating parent, a schedule or a plugin it is refused and nothing runs, and a `/command` line from them is
  plain text for the model. `chi answer`'s lines (a parent agent's `/continue yes`, `/parent-answers`) still run as
  commands, with the same trust as `chi send`.
- A delegate's task and a chain schedule's firing now start their session as their sender's turn, not yours: its
  `last_turn` origin reads `delegate` or `schedule`, the turn counts as automatic in the session's metrics, and the
  objectives audit skips it as it skips a delegate's follow-up; it no longer counts as your input either (it doesn't
  unarchive the session or reset its wakes). Restart `chi web` (and any worker) after updating: one
  still running the older chi starts chain links whose first message runs as yours.
- `delegate`, `schedule_task` and `chi schedule add` refuse a task or prompt that starts with `!`, saying why, so the
  model can write it as an instruction. A schedule stored with one before this fails when it fires (counted toward
  its `max_failures`; nothing is started or delivered).
- A command you allow "for this session" is allowed again only in the same worktree or folder, with the same `env:`
  (kept as a digest); the same text run in another checkout asks again. Session approvals stored before this ask one
  more time.
- `chi bundle upgrade` and `chi update` report a replaced guardrail rule as Updated, like other bundle assets.
- Bundle install, upgrade and dry runs now name the guardrail, plugin and script files a new version drops.
- `chi bundle upgrade --dry-run` names edited files it would copy to the trash, including marked memories.
- `chi bundle uninstall` names a plugin it removes even when the bundle has no memories or hooks.
- `chi bundle status` labels retired hooks as present or missing; they are not loaded.
- `chi update` plan rows name memory files a shipped bundle adds.

## [0.159.0] - 2026-11-09

Update with `chi update`.

### Added

- `chi schedule <add|list|show|tick|run-now|enable|disable|cancel>`: durable schedules that outlive every worker. Each entry is a prompt with a clock in `~/.local/state/samagotchi/schedules.json`, fired by a tick run by cron, systemd or (with `schedule.auto_tick: true`) chi web's hub, and each firing is either the next link of the session's chain (the default, with `--keep-links` pruning the older links and their delegates) or a turn queued in the session itself (`--mode same`). Recurrence is `--every 45m`, `--weekday 1 --time 09:00` or `--date 2026-11-20T09:00`; a busy target is skipped and retried at the next tick, and 12 consecutive skips or 3 consecutive failures disable it (any success resets both). The model registers its own with `schedule_task`, `list_schedules` and `cancel_schedule`. `register_reminder` is unchanged: a reminder lives in a live worker and holds it up; a schedule wakes one. See docs/scheduling.md.

### Changed

- `chi bundle status NAME` lists the bundle's guardrail rules and scripts, and says which you edited (an edited one is
  replaced by the next install, its copy kept in the trash).

### Fixed

- A peer's wake push now starts a session that went idle (never one you stopped).
- Continuing a session carries a peer's pushed text the old session hadn't absorbed or read yet, as a separate
  third-party context note.

## [0.158.0] - 2026-11-08

### Added

- A folder in no git repository can be a chi project: `chi project init [DIR]` writes `DIR/.chi/project.yml`, and DIR and every subfolder share one project memories folder, group their sessions (`chi sessions list`, chi web's projects) and take `chi context --project`. `chi project` shows which project a folder is in. A git repository stays the project wherever there is one (init writes nothing there), and `$HOME` or a folder above it can't be marked. A folder chi already ran in at its top keeps its memories. A session in a subfolder of a marked project reads the AGENTS.md chain from the project's top, and `delegate`'s `cwd:` takes any folder of it (not a nested repository or marked project); sessions already running in a folder when it is marked keep the old project until `chi sessions restart`.
- chi web's project picker has a New project… row: type a folder path, and chi creates the folder if needed and marks it as a project, as `chi project init` does (a folder inside a git repository opens that repository's project).

### Removed

- Bundles can no longer ship class-file hooks (`hooks/*.rb` and the manifest's `hooks:`): a bundle hooks events from its `plugin.rb` with `chi.on` (docs/plugins.md). An installed bundle that still has them keeps its memories, rules, plugin and scripts, and chi says at the first turn that its hooks no longer load (`chi bundle status` and `chi update` say so too); installing or upgrading it is refused until they move. An older install's `on_error: fail_closed` class-file hook (chi-nah 0.1.x) stops guarding: move it to `chi.on(…, on_error: :fail_closed)` with `plugin: required: true` (docs/plugins.md). Your config's own `hooks:` are unchanged.
- The next install or upgrade of such a bundle from a source without hooks removes its old `hooks/` (an edited hook is copied to the trash first; `--dry-run` lists the hooks under "Would remove", and `chi update`'s plan names an edited one), and `chi bundle uninstall` still removes them. An external bundle whose source still ships hooks stays on the first-turn warning until its source moves them or you uninstall it. `chi bundle build` no longer copies an installed bundle's hooks, and `chi bundle check` reports a source's hooks as `hooks-retired`.
- The test kit's `Testing::Bundle#hooks_namespace` (the module a bundle's hook files were loaded in); `Testing::Install::Result#hook_failures` and `Registered#hooks` stay, filled from the plugin and config hooks.

### Fixed

- `chi bundle install --dev` no longer warns of a checksum mismatch for the bundle's memories (stale shas while you edit); `chi bundle check` still flags them.
- `chi update --dry-run` now shows the same memory checksum warnings as the update itself.
- A conflicted memory that chi retries at the same version (at start, or in `chi update`) now warns when the bundle's file doesn't match its manifest's sha256, as an install or an upgrade does.
- A session whose first message, last prompt or title held bytes that aren't valid UTF-8 (pasted binary, a broken terminal) no longer fails to save; the bad bytes are saved as `?`.
- A damaged turn-drawings file no longer stops a terminal from joining a session or chi web from showing it; the turn is drawn from the saved messages instead.
- `chi bundle try --json` no longer crashes when the answer or the trace holds non-ASCII text.
- `chi bundle upgrade` (and `chi update`) list a plugin or script that the new version adds under Installed, not Updated.

Update with `chi update`.

## [0.157.0] - 2026-11-08

### Added

- `web.reload_check` (off by default): chi web checks each finished turn against a reload of it and logs `reload_mismatch` with the kinds that differed and the known divergences that explain them (no content).
- A bundle's plugin can guard tool calls fail-closed: `chi.on(:before_tool_call, on_error: :fail_closed)` denies the call its block raised on, and a plugin its manifest marks `required: true` (under `plugin:`) that fails to load (an edited file, an unmet `requires_chi`, a raise) makes chi deny every tool call until it is fixed, as a fail-closed bundle hook does. `chi bundle check` warns about a fail-closed hook whose plugin isn't marked required (docs/plugins.md).

### Changed

- `/llm-context`, `/stats` and the web's LLM context chip name where a value came from as the other settings do: `session` and `hosts.NAME` (were `the session` and `hosts entry 'NAME'`).
- `chi sessions list` prints one line wherever it runs: the `--live`, `--cwd` and `--format text` listings and `chi --remote NAME sessions list` show the plain list's state (`idle`, not `live`) and description (no folder prefix), and the plain list's footer. The plain list's `ctx N%` now rounds as the picker and chi web round it (it could read 1% apart).
- A delegating parent's wait says `worker_gone` 5 s after a child's worker dies (was 15 s); a child whose worker never starts is reported `worker_gone` ("its worker did not start") after the 30 s boot limit (or the wait's timeout, if shorter: then the child shows as `running`, as for any wait that timed out).
- In chi web, a long tool output's hover shows the same cut live as after a reload (the first 2000 characters of a file read, the start and end of other output).
- A turn nobody typed (a reminder, an attached context change, a finished task, a delegate report) has an id of its own, `wake-` and 16 hex digits: `chi send --wait --format json` names it as the `turn_id`, and the `--turn` hints carry it.
- `chi send --wait -m` to a session left running by a worker that died names the message's own id as the `turn_id` in `--format json`, where it named the running turn's.
- `chi bundle install` of a bundle already installed from a source that moved on now takes the new text of each memory you never edited, as `chi bundle upgrade` would, and records the new version; a memory you edited is still kept (`--force` or `chi bundle upgrade` brings the bundle's changes).
- The known-names and source-links bundles hook through their plugin (known-names 0.2.0, source-links 0.7.0); `chi update` installs them. Nothing changes in what they do.

### Fixed

- A `delegate` follow-up that the child's ending turn didn't take gets its own turn's reply, not the ended turn's.
- `chi send --wait` with no message on a wake turn (a reminder, a context change, a task's finish, a delegate report) names its `turn_id`, ends `canceled` (`worker_stopped`) when its worker dies in it, and `--turn` waits for it.
- A message or a delegate follow-up merged into a running turn as a steer waits for that turn's reply or end, which the worker now records, not for the session's next reply (a newer turn's could answer for it).
- `chi bundle uninstall` asks for `--force` before taking a memory you edited that has no base copy (chi compares it with the checksum its install recorded; with neither, it counts as edited), as it does for any edited file; it used to move it to the trash without asking.
- `chi bundle status` says `modified` for an edited memory that has no base copy; it said `ok` while the next upgrade left the file behind.
- `chi update`'s plan names every edited hook, rule, plugin file and script it replaces or removes, as its `Copied to the trash first` line does; it left out edited scripts and hooks installed with no recorded sha, and its row now says `a copy goes to the trash first` instead of `it wasn't loading`.
- `chi bundle install --dry-run` and `chi bundle upgrade --dry-run` report hooks, rules, the plugin and scripts as the real run does (`Would update`, `Would install`, `Up to date`); a changed hook showed as skipped, an unchanged rule or plugin as would install, and scripts not at all.
- `chi bundle install core --dry-run` (a profile's dry run) no longer names a hook it would replace as your own kept file.
- `chi bundle upgrade --dry-run` lists a memory that already has the bundle's text as up to date, as the upgrade itself does; it listed it as skipped.
- `chi bundle upgrade` (and `chi update`'s plan) leaves behind a memory that `chi bundle status` calls `modified` but whose base copy equals it, as it does any edit it can't merge; it replaced the file with the bundle's text and kept no copy.
- `chi bundle upgrade` (and `chi update`'s plan) takes the bundle's new text for a memory you never edited that has no base copy (chi compares it with the checksum its install recorded), as for any unedited memory; it left the file behind as a conflict while `chi bundle status` called it `ok`.
- A bundle memory whose bytes don't match the manifest's `files:` sha now warns `Checksum mismatch` when `chi bundle upgrade` (or a re-install from a source that moved on) brings its new text or merges it into your edit, as a first install does: a bad download warns on an upgrade too. A `--dry-run` checks the bundle's file it would write, a memory or a hook, so it warns as the real run does and no longer blames a memory you edited (`install --force --dry-run`) or the hook an upgrade would replace. `chi update` and `chi bootstrap` show these warnings on the bundle's row (a system bundle install, update or restore, and a shipped bundle's update); they dropped them.
- A system bundle memory chi puts back after you deleted it is checked against the manifest's `files:` sha too, and warns `Checksum mismatch` when its bytes differ, as an installed one does.
- A context window given with `--context-window-tokens` to a one-shot run (`-p … --non-interactive`) is named `cli`, not `config`, where its source shows: the debug log, and chi web's context tooltip for that session.
- A tool row's duration is the same live, after a reload and in the attached terminal (each timed the call with its own clock).
- chi web draws a finished turn after a reload or a reconnect exactly as it drew it live: the empty answer's "asking again" row stays in its step, a failed turn keeps its last step, a card the turn showed comes back where it was, and the reminders that went into a turn are shown. Turns from before this release, or run by a worker not yet restarted, show as before.
- `chi --attach` shows the last turn's tool rows as they ran (status, duration, retries).
- A saved recap is placed after the turn it covers, by that turn's id, where counting turns could put it a turn off (after a check-in, for one).
- In chi web, a turn that fails after its tool steps shows the same time on its timing line live as after a reload (the turn record's, as a canceled turn does).

Update with `chi update` (known-names 0.2.0, source-links 0.7.0).

## [0.156.0] - 2026-11-08

### Changed

- An id or prefix that names no session is refused in one wording everywhere: `no session ID` (the CLI commands, `chi --resume`/`--attach`, chi web's 404s and the session tools), where some said `Session not found: ID`. A `chi --remote` command shows it the same against an older chi web.

### Fixed

- `chi sessions list` shows a session whose worker died mid-turn as idle, as chi web does, instead of running (the plain and the `--live`/`--cwd` listings; with `--remote`, once that chi web runs this release).

Update with `chi update`.

## [0.155.0] - 2026-11-07

### Added

- The inline-widgets bundle (in the `dev` profile, `chi update`): it teaches the model the `chi-ui` blocks chi web draws, so an answer that leaves you several things to decide comes with picks that fill your reply, and a "how does this work" answer with a walk you step through. The terminal shows the block's YAML; a delegate child and a `-p --non-interactive` run don't get it.
- `chi bundle check` lists a bundle's prompt sections among what it registers.

### Fixed

- At the very start of a turn, a plugin's `ctx.turn_author`, a hook's `author:` and `/objectives` could still see the previous turn (its participant, its conversation); they now see the turn that just started.
- chi web's session bar no longer slides its time and speed chips under the buttons with a long model name: the model name shortens, the buttons move to their own line together, and on a narrow window the ctx/speed/time chips get a line of their own instead of being cut off.

Update with `chi update` (the dev profile 0.7.8, inline-widgets 0.1.0 new).

## [0.154.1] - 2026-11-07

### Fixed

- chi web refuses a scratch session's page and stream (409 `scratch`, in the words every other client gets) when a tab is opened at its id by hand, and a scratch worker counts only its terminal's stream: such a tab no longer keeps the worker up after its terminal is killed.
- A card in chi web comes back where it was after a reload: the page finds the turn it came after (or `/continue no`'s reason line) by its id instead of counting the turns drawn after it, so the page and the worker can no longer disagree on the count.
- A Qwen model's turn that was asked to finish an open tool call no longer splits in two after a reload of chi web: the request to finish it is part of the turn, drawn as nothing, as it was live.
- chi web starting just as `chi scratch` did no longer deletes the new scratch session before its worker takes it (the worker crashed with "Session not found" and the terminal said the Bridge did not start in time): the retention sweep, `chi sessions prune` and `clean` leave an unowned scratch session alone for 30 s after its last save.
- A terminal joining a session (`chi --attach`, `--resume`) shows the last turn's own prompt instead of a Qwen model's request to finish an open tool call, with the input merged into that turn on its `input>` lines; the idle recap no longer counts either as a turn of its own.
- A turn no longer fails when a plugin changes its tools or prompt section (or a profile change drops the system prompt) at the moment the system prompt is built.

Update with `chi update` (btw 0.1.5, coordinator 0.8.1, github-pr 0.6.4, skills 0.1.10: comments only; the desktop helper rebuilds once).

## [0.154.0] - 2026-11-07

### Changed

- `chi scratch` in a terminal runs attached, on a session worker of its own that saves nothing (no memory writes, no delegates, approvals for this session only). Ctrl-D, `/detach`, `/exit` or a second Ctrl-C ends it: the worker stops and the session is deleted ("Scratch session deleted."); a worker whose terminal is gone (a killed terminal) deletes it too. `chi send`, chi web and `chi --attach`/`--resume` refuse a scratch session, in one wording. `chi scratch -p TEXT --non-interactive` still runs its turn in this process.
- `chi -v` runs attached: the terminal shows the session's debug records (raw LLM responses, tool calls and results) above the prompt, and a worker this chi starts logs at debug. A worker that was already running keeps the level it started with, and one line says so. With `--non-interactive`, `-v` still mirrors the records to stderr.
- A session a `chi -p … --non-interactive` run has open is refused as "in use by a one-turn chi --non-interactive run or an older chi's terminal" (`chi send`, `chi note`, `chi sessions delete`/`archive`, chi web, the delegate tools), not as "open in a chi REPL".
- `chi bundle upgrade --agent` merges the conflicts in the attached terminal.
- chi now writes a warning to the debug log when part of its work falls back after an error (a system prompt section left out, a Bridge route or a chi web answer given empty, a session command's lookup) instead of dropping it silently: once per process for each kind, later ones at `debug`.

### Removed

- The in-process REPL: an interactive `chi` (plain, `-p`, `--resume`, `--attach`) always runs attached to its session's worker; `--non-interactive` runs its one turn in this process as before.
- The `--shared` and `--no-shared` flags (they are an unknown option now) and the `session.shared` setting (config.yml warns "removed: chi always runs attached"; `SAMAGOTCHI_SESSION_SHARED` is ignored).
- The `:repl` interface: a hook event's `interface` and a plugin's `ctx.frontend` are never `:repl` (a bundle that checks for it never matches).

### Fixed

- `chi scratch`: a terminal whose stream drops and reconnects no longer has its turn cancelled and its session deleted by the worker; the worker waits about 25 s with no stream before it takes the terminal as gone.
- chi web: a diagram drawn by a block renderer is usable without a mouse: a screen reader hears that its source is behind the "Show the source" button, and a button that shows on keyboard focus zooms it to full size and back.
- The objectives tool refuses a proposal its card's Apply would refuse (an add or reword whose text is only a status like `[done]` or only `(done when: …)`, or `done` for a dropped objective), so the model hears why instead of leaving a card that can't apply.
- A thought the model never closed no longer reaches the continue note's "Its last answer" or decision-card's `/short`: both read the answer as you saw it, with the one rule a Check this record uses (a bundle gets it as `ctx.last_answer`). decision-card 0.2.1.
- chi web: a reply that is only a thought the model never closed is no longer shown as an answer or taken as the session's last answer.

Update with `chi update` (decision-card 0.2.1, the dev profile 0.7.7).

## [0.153.0] - 2026-11-06

### Added

- A `web-search` bundle (`chi bundle install web-search`, in no profile): a `web_search` tool that searches the web through your own SearXNG and returns titles, URLs and snippets for `web_fetch` to read. It is declared on `full` and kits on `base: full`; on kits built on `lean` or `child` it is reachable (`find_tools` finds `chi/web_search`, `call_tool` runs it); `add: [web_search]` in a kit declares it. [docs/bundles.md](docs/bundles.md#the-web-search-bundle)

### Changed

- A bundle's tools (`chi.tool`) follow a toolkit's tool list as built-ins do: `full`, the kits on `base: full` (the `kits:` default) and a kit's `add:` declare them, any other kit leaves them reachable through `find_tools` / `call_tool` (deferred on `api: anthropic`), and `remove:` removes them. [docs/configuration.md](docs/configuration.md#toolkits)

### Fixed

- An attached context change that arrives while the worker's leaving pass is already in flight is saved as a note before the worker stops, instead of being dropped with its poller.

Update with `chi update` (no installed bundle's version moved; `chi bundle install web-search` adds the new one).

## [0.152.0] - 2026-11-06

### Added

- `chi bundle install` and `chi bundle check` name a manifest key this chi doesn't read (`unknown-key`); `chi bundle check` also warns (`requires-chi-floor`) when a manifest uses a key newer than its `requires_chi` admits. [docs/plugins.md](docs/plugins.md)
- `chi bundle status NAME` has a `Manifest:` line saying where the bundle's manifest is read from, and why.

### Changed

- An installed bundle keeps its `manifest.yml` and chi reads it live, so a newer chi reads keys the installing chi didn't know, with no reinstall. Bundles installed earlier get theirs on `chi update` (shipped bundles, or a folder or archive that is still there; the system bundle at the next start); for one from git, `chi update` names the `chi bundle upgrade NAME` to run. [docs/internals/bundles.md](docs/internals/bundles.md)
- `chi bundle install` and `chi bundle upgrade` refuse a bundle whose `requires_chi` this chi doesn't meet, and write nothing; `--force` installs it anyway. [docs/plugins.md](docs/plugins.md)
- `chi bundle upgrade NAME` upgrades a bundle from a folder, archive or git URL from the source its record keeps: the name alone is enough.
- "Stable for bundles" now covers the manifest schema. [docs/plugins.md](docs/plugins.md)

### Fixed

- `chi bundle diff NAME FILE` shows the bundle's new text for a file that stays behind, so the sections the "stays behind" line names can be read.
- `chi bundle try` no longer passes the user's dropped settings (guardrails, memories, hooks, log…) to its sandboxed chi through the environment.
- A bundle's `context_providers:` are skipped when this chi is older than the bundle's `requires_chi`.
- Reinstalling a bundle from the same source says what it did: `Up to date:` for unchanged files, and a last line naming what was rewritten and which of your memories were kept.
- A `files:` entry with no checksum no longer warns "Checksum mismatch" on every install.
- Objectives proposal cards no longer appear after a canceled or failed turn.
- A `delegate` child in a linked worktree is no longer told to re-delegate to the main checkout.

Update with `chi update` (agents-md 0.1.2, btw 0.1.4, loop-guard 0.3.10, mcp 0.7.6, skills 0.1.9, slow-commands 0.2.5: their `requires_chi` now names the chi that reads their settings).

## [0.151.0] - 2026-11-05

### Added

- A bundle can declare `block_renderers:` in its manifest: a fenced code block's language and the `scripts/` files that draw it in chi web. See docs/plugins.md (Block renderers).
- chi web draws such a block as a picture in answers and closed steps, once a bundle for its language is installed and `web.markdown` is on. A toggle shows the source; a block that can't be drawn stays source, with one muted line. The renderer runs in a sandboxed frame with no access to the page or its cookie, and a CSP that closes its network but for WebRTC.
- [chi-mermaid](https://github.com/dm1try/chi-mermaid), a separate bundle, draws ```` ```mermaid ```` blocks this way and tells the model it can write them: `chi bundle install https://github.com/dm1try/chi-mermaid`.

### Changed

- After a reload, a card a command showed names it (`from /short`) in the web, since the command's line isn't there any more.

### Fixed

- A card or notice keeps its place in the web after a reload, however many turns came after it: a finished task's or an attached context's wake no longer sends it above earlier prompts, and a reminder or a Continue no longer pushes it toward the bottom. A card now stays with the turn it came after, also through a `!rollback` or a restart. A session's existing cards keep the places they have. Going back to an older chi on a session afterwards clears that session's cards.
- A saved recap sits where it belongs in the web after a task or context wake, or a `!cmd`.
- A card shown after a failed turn stays below that turn's prompt after a reload, as it was live.

Update with `chi update`.

## [0.150.0] - 2026-11-05

### Changed

- The web's steps block closes to its summary line after a turn and after a reload, whatever its steps said; opened, it shows the outline as before. A canceled or failed turn with a narrated step stays open. [docs/cli.md](docs/cli.md#how-the-page-draws-a-turn)
- The web's working-set footprint is now the steps block's summary line, in body colour, the steps' count at its right (a phone shows the footprint alone); there is no separate line under the block. A click on its words opens the turn's list, the chevron or the count opens the steps. [docs/cli.md](docs/cli.md#the-working-set)
- Check this also reads the agent's visible answers, never its thinking, so a claim about what the agent said or asked can be confirmed. They settle only that: a claim of work with nothing but the agent's words behind it isn't `confirmed`. With `objectives.check_model` they go to that host too. [docs/sessions.md](docs/sessions.md#objectives)
- An upgrade now merges a memory you edited with the bundle's new version instead of leaving it behind. `chi bundle upgrade`, `chi update` and the automatic system bundle update run a text merge (needs `git`): a clean merge replaces the file, with the old one in the bundle trash and the report saying `merged 0.8.0 into your x.md`, and `--dry-run` says `would merge`. When a chi start updates the system bundle, a terminal launch says so in one line. Entries both sides added under a `Changelog` heading are kept, yours first. A real conflict, no `git`, or no recorded base leaves your file untouched, as before, and a file marked by an older chi can stay behind too (see the next line).
- A memory left behind as a conflict gets another try without waiting for the bundle's next version: the system bundle retries its files marked conflict at every chi start and on `chi update`, the other bundles chi ships on `chi update`, and any other bundle on `chi bundle upgrade`. It touches memory files only, and a row reads `0.8.0  merged 0.8.0 into your x.md`. A file marked by an older chi merges normally when its recorded base is a version chi shipped, checked against the samagotchi gems still installed. Otherwise that base may be your own text, so the file merges only if the bundle takes out or rewords no line it still holds. If it does, it stays behind until resolved by hand, with `--agent` or with `--force`, and the retry can't fix that.
- Everything that reports an edited bundle file now says what happened in one wording: `merged 0.8.0 into your x.md`, or `x.md stays behind 0.8.0: missed ## Steps, ## Rules and 2 more` with the reason when there is one (`no merge possible (git not found)`). The record keeps why and what was missed, and the bundle's text is saved at `.bundles/<name>/incoming/<file>` until the file settles. `kept your edits` is gone from `chi update`, whose `--json` rows gain `merged` next to `kept`, and from `chi bundle upgrade`, `chi bootstrap` and the system bundle's line at a start.

### Fixed

- `bundle exec chi home set --ruby X` no longer records the bundle's vendor folder as X's gems when the bundle has a `path` and holds samagotchi: the probe of X still took `BUNDLER_SETUP`. A home set that way keeps its wrong `gem_home` until you run `chi home set` again.
- Under a `bundle exec chi`, a tool's plain `ruby` no longer loads Bundler: `BUNDLER_SETUP` still reached it, so in a folder whose Gemfile needs a missing gem `ruby -e` exited 1, and with Bundler 4 (`BUNDLE_LOCKFILE`) a folder with any other Gemfile had its lock written over chi's own `Gemfile.lock`. `execute`, tasks, `!cmd`, context sources and MCP servers all run without them, and `task_create` refuses them in `env`, saying to write `KEY=value cmd` in the command instead.
- `chi bundle install <git url>` run from a git hook or `git rebase --exec` no longer takes the repo git's variables name for its own: `GIT_WORK_TREE` failed the clone, `GIT_OBJECT_DIRECTORY` wrote the bundle's objects into that repo, and `GIT_DIR` alone recorded that repo's HEAD as the bundle's `source_commit`. Settings given around chi (`git -c url.….insteadOf=…`, `GIT_CONFIG_COUNT`) still apply to the clone. `delegate`'s `cwd:` check also asks about the folder it was given, as do the known-names (the git name), github-pr (the branch, `gh pr view`) and source-links (the remote) bundles.
- The web no longer loses a reply you steered: a line sent while a text-only step streamed left that step's whole text hidden, with no row or summary to open, live and after a reload. The step is now a row of the steps block (`1 step`), like any other text step.
- A web card updated just as a finished turn slid into the history no longer stays stuck on its first text until a reload (`/short` could stay on "Short version: …").
- A web card no longer lands a turn too early for good after `!rollback` of a canceled or failed turn: the rollback takes the turn out of the count. A rolled-back or failed turn's own cards stay where the turn was, without their buttons, instead of being read as the next turn's.
- A web card no longer lands one turn late for good after a worker was killed in the next turn (`kill -9`, a pod that didn't wait): the turn is counted, since its prompt stays in the session.
- A web card keeps its place after a reload when the turn after it failed with nothing kept: above the failed prompt, as it showed live, not below it, and an older card no longer lands one turn too late. A failed prompt isn't counted as a turn any more.
- `chi bundle list` and `chi self` say when a bundle has a file behind (`1 file behind`), and `chi bundle status` says it per file. `issues=` now counts files that stay behind, are missing or can't be read: an edit alone is no issue. A file `chi bundle status` can't read no longer crashes it.
- Every merge now leaves a note on the file's record, since a worker's reaches only the log and an automatic update's rows no one reads: `chi bundle status` shows it (with the old copy's folder), `chi update` names an earlier one in its row, and a row printed to you, or `chi bundle upgrade`'s output, ends the note. An automatic update names it without clearing it.
- `chi update` no longer crashes on an edited memory it can't read at a newer version: that bundle's row fails and says which file, and the others go on.
- The start-up hint `… can be updated: chi update` counts a bundle whose file would now merge at the same version.
- The update sheet shows `chi update`'s own words for an edited file, and the phone's push after an automatic update counts both sides (`Merged the update into 1 file you edited. 2 files stay behind.`): a merge used to go unmentioned, and every kept file read as `Kept your edits`.
- `chi update` no longer reads `up to date` for a file that stays behind at the same version: a real conflict, no `git`, a timeout, a file it can't read, or one left for the bundle's next version now name the file and why, and the summary counts them.
- A file marked by an older chi whose base chi can't vouch for no longer claims to hold your edits: it says chi can't tell, and why.
- `chi update`'s table no longer carries the trash's long path: the row says `old copies: chi bundle trash`, and `--json`'s `trash_copy` has the full line.
- The `--force` suggestions say what happens to your file: it is copied to the trash first.
- `chi bundle install --force` and `chi bundle upgrade --force` no longer destroy what they overwrite: a memory that differs from the bundle's, your own same-name file too, is copied to the bundle trash first, and the output names it (`Copied to the trash first: …`; `chi bundle trash` lists it).
- An install, upgrade or `chi update` that replaces or removes a hook, rule, plugin or script you edited copies it to the bundle trash first, under its own subfolder (`hooks/x`, `scripts/sub/x`) at any depth, and says so. A `--dev` install's links are left out.
- `chi bundle uninstall`, with `--force` or without, copies a hook, rule, plugin or script you edited to the bundle trash before removing it, and names it. Only memories reached the trash before.
- An install, upgrade or uninstall that can't read a file or write the bundle trash fails with a message naming the file, not a backtrace, and running it again after fixing that picks up where it stopped.
- A memory whose conflict was resolved through `chi bundle upgrade --agent` keeps its description in the bundle's record.
- `chi bundle upgrade --agent` no longer calls a conflict resolved when nothing merged it. A file the session didn't change, or one still holding conflict markers, stays a conflict, the output says so (`Nothing changed in X: still behind.`), and the command exits 2. It used to mark the file resolved, so later upgrades kept it without a word and the bundle's change never arrived.
- An edited memory with no recorded base keeps surviving upgrades as a conflict. Its own text used to become the base, so the following upgrade overwrote it with nothing in the trash. A record an older chi already left that way (marked conflict, the base being your text) stays behind when the update would take out a line it holds. Otherwise it takes the update, with your text copied to the bundle trash first and a line saying so.
- A plain `chi bundle install` keeps the conflict mark on a file it skipped, so `chi bundle status` still shows the file missed an update.
- `chi bundle upgrade --dry-run` no longer prints a false `Checksum mismatch` for a memory you edited, and its `Kept` line now names those files. This only changes a dry run's output.
- `chi bundle upgrade --agent` no longer takes your file as the new base when the bundle's copy disappears during the session. The next upgrade used to overwrite the edit with nothing in the trash; the file now stays a conflict and the command says so.
- An install or upgrade no longer fails at its last step on a memory that isn't valid UTF-8.
- A Changelog merge compares whole entries, nested items included: your `- a` / `  - note` beside the bundle's `- b` / `  - note` no longer loses the bundle's `  - note`.
- Putting back a deleted system memory at the same version now restores that file alone. It used to run a whole upgrade, replacing hooks, rules and the plugin under live sessions.

Update with `chi update` (github-pr 0.6.3, known-names 0.1.9, source-links 0.6.3: their git calls ask about the session's folder, and they need this chi; dev profile 0.7.6).

## [0.149.0] - 2026-11-04

### Added

- `/objectives` gives a session a short list of what it is to achieve (`set A | B`, `add`, `done`, `drop`), kept in the conversation as a note; a continue carries it, and a session with no list gets no note and no prompt line. A first version to try. [docs/sessions.md](docs/sessions.md#objectives)
- The `objectives` tool lets the model record a move on an objective (a line, optional evidence): information only, it never changes the list, and `/objectives` shows each objective's latest. Declared on `full` and the coordinator toolkit, so a `full` request carries its schema with or without a list; other kits name it in the not-loaded line. The coordinator bundle's skill says a move or a `done` is never approval to merge. [docs/sessions.md](docs/sessions.md#objectives)
- The `decision-card` bundle (in the `dev` profile): in a session with objectives, a long answer ending in a question gets a card with a short summary and the question, which you answer in the composer. One side request per such answer; a session with no list makes none, and nothing enters the conversation. `chi bundle uninstall decision-card` takes it away. Plugins get `ctx.objectives`. [docs/bundles.md](docs/bundles.md#the-decision-card-bundle)
- The web shows a session's objectives in the conversation: a strip above it with the current list, each list note drawn as pills or a line of what you changed, and the model's moves as chips above an answer. A tap edits the list with no message or turn (`/objectives edit ID TEXT` is new, and the terminals keep the command), Not yet tells the agent in a message, and on a phone it is one line and a bottom sheet. The `objectives` tool gains `propose`: the model suggests a change and you apply it from a card; it never changes the list by itself. `decision-card`'s `/short` gives a long answer's short version on demand. A session with no list shows nothing new. The tool's schema changed, so the prompt cache misses once. [docs/sessions.md](docs/sessions.md#objectives)
- Check this (`/objectives check O2`, or the button in the web's list): on request, one side request reads an objective's latest move against what the session's tools returned and people said, and reports a verdict with reasons in a card. Information only: no status changes and nothing enters the conversation. `objectives.check_model` picks a cheaper model, whose host then gets up to 24,000 characters of tool output, known secret shapes redacted.
- `objectives.system_one: audit` (off by default) saves a System 1 yes/no per active objective on incoming messages and finished answers, for `chi judgments`; nothing acts on it. Its text goes to the System 1 host.

Update with `chi update` (coordinator 0.8.0, decision-card 0.2.0, dev profile 0.7.5). `chi update` installs decision-card for anyone on the dev profile; it does nothing in a session with no objectives.

## [0.148.0] - 2026-11-04

### Added

- `chi guardrails rule <id>` prints exactly `asks` when that rule votes `ask` on this machine now, and says why not otherwise. [docs/cli.md](docs/cli.md)
- `guardrails.system_one.repo_rules` (default `git-merge`): a rule's System 1 record per repository, so a clean record at home doesn't let System 1 answer it in an unknown project. [docs/guardrails.md](docs/guardrails.md#answering-for-the-user-on-mode)

### Changed

- A continue's carry note now holds the previous session's last answer after its recap (its last 4000 characters when longer), so a wrap-up's exact shas, paths and next steps reach the next link without a paste; `session.carry_last_answer: false` keeps it recap-only. A note can no longer exceed its 16 KiB and fail the continue: a recap of many non-ASCII characters used to.
- The coordinator's merges are now guardrail approvals (bundle coordinator 0.7.0). A verified branch that can fast-forward merges with no question from the model: you get the new `git-merge` rule's card, and **Allow rule git-merge in this repo** lets later merges there pass, so trusted projects merge on green and an unknown one still asks. Anything less certain still gets the question, and with no grant a yes is followed by the card. The rule votes in every session on a machine with the coordinator bundle, in any repo, children and background builds too (a child's `git merge main` raises a card), and `--non-interactive` merges are now denied. `chi update` brings it. [docs/bundles.md](docs/bundles.md#the-coordinator-bundle)

### Fixed

- A stored approval no longer covers another rule's ask on the same call. With rule `git-push` allowed in the repo, `git push && git reset --hard` ran with no ask, because an ask keeps the first rule's id. When a second rule asks about a call, no rule grant answers it, none is offered and System 1 doesn't auto-allow it; a session or repo approval for exactly that command still answers. [docs/guardrails.md](docs/guardrails.md#approvals)

## [0.147.0] - 2026-11-03

### Changed

- With `update.auto: install` a newer chi installed some other way, such as `chi update` in a terminal, now gets the
  same unattended restarts as one chi web installed itself: idle workers and chi web move onto it within about 10
  minutes once no turn runs, and the phone hears "chi updated to X". The page offers no **Restart** buttons meanwhile,
  unless the restart failed or has waited an hour; `update.restart: never` keeps them.
  [docs/configuration.md](docs/configuration.md#unattended-updates-updateauto)

### Fixed

- An automatic update's sheet no longer offers **Restart workers** and **Restart chi web** beside a run already doing
  both, and its worker restarts no longer stack sticky toasts unless one fails.

## [0.146.0] - 2026-11-03

### Added

- `chi memory usage [--scope project|system] [--top N] [--format text|json]` reports what the memories
  cost, counted from the saved sessions: each scope's index tokens against `memory.index_warn_tokens` and
  how many of its lines name a memory no session read, the memories read most by tokens with the share they
  make of all read tokens, and the user's own memories no saved session read. It reads only — no grades, no
  advice to delete, nothing written. [docs/memory.md](docs/memory.md) has the details.

### Changed

- A `delegate` child started with no `cwd:` whose task names another checkout of the repository gets a
  `Warning:` line in the tool result naming that checkout and how to start the child there; the child still
  runs in the parent's folder. [docs/sessions.md](docs/sessions.md#delegating)
- The session option on a file ask says what it covers: "Allow edits to config.yml for the session"
  rather than "Allow this call for the session".

### Fixed

- The session bar's status chip follows a question or approval card the moment it is answered,
  instead of holding "waiting" until the next tick while the turn is already running again.
- A parent agent may give Allow once on a delegate child's `child-boundary` ask under
  `guardrails.parent_answers: soft`. It was refused with a false "changes chi's own config"; an ask
  that really names chi's own files stays yours.
- A parent agent's Deny on a child's approval says so: the child read "The user declined this call".
- A delegate child's second report in one parent turn reaches the parent. A reply that came after a
  reported question, while the parent's turn was still running, was lost with nothing left to wake it.

Update with `chi update`.

## [0.145.0] - 2026-11-02

### Changed

- On a phone, a web approval uses more of the screen, and a short one shows its question, command and Submit without
  scrolling. A tall card can use the stage's raised height, as a long question already could.
- The stage shrinks back once at the next step after you answer a question or approval, so no empty room stays under the
  answered card. Otherwise it still only grows during a turn.
- The web's approval card has no Deny radio. The Deny button denies in one tap, and a reason typed in the box now goes
  with it. Terminals, `chi answer` and relayed approvals still answer Deny by its label.
- On a phone or touch screen, the composer folds while a card's text field has focus and comes back afterwards. Your
  saved fold and draft are untouched.
- The session bar says "waiting" instead of "running" while a card blocks the turn.
- A live answer's new line appears at once instead of fading in, which takes about a quarter off the CPU a streaming
  answer uses on a Mac Studio.

### Fixed

- An approval card's folder and reason wrap at words instead of splitting them.
- The text fields on web cards ask iOS Safari not to offer its AutoFill Contact bar.

Update with `chi update`.

## [0.144.0] - 2026-11-02

### Changed

- `chi update`'s re-check of the bundles chi doesn't ship warns about a reference to chi's internals only when this chi
  no longer has it: the constant doesn't resolve, or the method the name gives isn't there. The row reads
  `warn boundary plugin.rb: Samagotchi::OldInternal::Thing is gone from this chi, so this bundle may fail`; a name that
  still works (`Samagotchi::Log`) gets no row, so the table stops repeating warnings about bundles that load fine.
  `chi bundle check` (the author's own run) stays strict.
- The web's session bar on a phone no longer swipes: id, status, model and ⚙ stay on the row, and ⋯ opens a bottom sheet with the
  rest (toolkit, working set, participants, chain links, delegates, the telemetry, Continue, Archive, Stop, Delete). A dot on ⋯ says
  when something there needs a look. See [docs/cli.md](docs/cli.md#the-session-bar-on-a-phone).
- chi web uses much less CPU during a turn: about a fifth of a core less on a Mac Studio while a question waits or the model
  is silent, and less while text streams. The stage's dot and running tick are now a slow opacity blink instead of a pulsing
  ring, the spinners turn in small steps, and while a question or an approval blocks the turn they stand still, so movement
  means chi is working. An in-turn card like check-in's keeps its dot blinking, as that turn goes on.

### Fixed

- An event with bytes JSON can't take (a plugin's card, say) no longer ends every stream that reaches it: it goes out scrubbed.
- A waiting approval on the web page opens at its question and command, on a phone and on a desktop, when it arrives and when the page
  loads on it. A card too tall for the stage showed its options with what it asks scrolled out of sight; the options are now a scroll
  down the stage's one scroll.
- `chi update` tells you a `chi web` started with `--port` runs old code; it only looked on `web.port`.
- `chi self` finds a `chi web` started with `--port`; it said `not running on port N` for `web.port`.
- `/guardrails` in chi web or an attached terminal shows all of its listing: a command's reply was cut at 4 KB, so with the core
  bundle's rules System 1's section never showed and the text stopped mid-word. A reply now goes up to 64 KB, and a longer one ends
  with a line saying it was cut.
- A `!` command that prints bytes that aren't valid UTF-8 no longer breaks the session's page and attached terminals: its output
  stopped every stream that reached it, on each reconnect. The bad bytes show as `?`, as they do in the saved conversation.
- `/guardrails` no longer shows `System 1 (on):` when the settings mean nothing can be judged: it reads
  `System 1 (on, but nothing is judged: system_one.host is not set):`, and likewise for a host that isn't in `hosts:`,
  isn't `api: openai` or names no model.
- A `bundles:` entry in config.yml for a bundle that isn't installed (or a key it doesn't take) warns once, not in every new session,
  respawn and delegate; a changed finding warns again, as does one fixed and then back.
- An answer with a line that opens and closes backticks itself (```` ```foo``` first ````) no longer loses every link after it: the source-links
  and github-pr bundles and the web's file refs read it as inline code, not as a code block left open.
- A session whose cost-cap, work-cap or check-in saved nothing no longer leaves an empty folder under `plugins/<bundle>/sessions/`.
  `ctx.session_dir(create: false)` is the path with no folder made, for a bundle that only reads. `chi update` gets them
  (cost-cap 0.2.5, work-cap 0.1.5, check-in 0.3.3).
- A Stop that arrives on an empty reply ends the turn cancelled. It used to end
  as "no answer: the model returned nothing".

Update with `chi update` (the core profile 0.4.3): check-in 0.3.3, cost-cap 0.2.5 and work-cap 0.1.5 (these three need this chi), github-pr 0.6.2 and source-links 0.6.2.

## [0.143.0] - 2026-11-01

### Added

- `chi update` checks the bundles chi doesn't ship, such as one from GitHub, against the new chi, and adds a row for each warning or error: a `requires_chi` it fails, a plugin or
  hook that no longer loads, a `ctx` call the API lacks, a reference to chi's internals. It never changes them, and these rows don't fail the update (`--json`: a new `level` field). `--no-bundles` skips
  it, and `--dry-run` with a newer gem to install says `not checked`, as only that chi could answer. See [docs/cli.md](docs/cli.md#updating).
- `chi bundle check` warns (`api`) on a `ctx.*` or `chi.*` call, or a keyword, that this chi's API lacks, at its line:
  `ctx.settingz`, `ctx.sessions.nope`, `ctx.card(titel:)`. It reads the plugin's source, so a path no test runs counts too.
- `ctx.session_dir`: a session's own folder for a bundle, created on use, removed with the session, so a bundle no longer
  builds that path itself. cost-cap, work-cap and check-in now keep their state there (`state.json`); a running session's
  file moves in by itself. `chi update` gets them (cost-cap 0.2.4, work-cap 0.1.4, check-in 0.3.1).
- A manifest may list `settings:`, the keys config.yml's `bundles: <name>:` takes, with `session_settings:`' types. A key it rules out warns
  when a session starts, in every UI, and so does a `bundles:` name no installed bundle has. Only a warning: the session goes on.
  The shipped bundles with settings list theirs (`chi update`).
- A plugin's `chi.on` handler that raises now tells you, once per event in a worker, in the TUI and the web
  (`plugins> plugin.rb (bundle x) before_turn hook failed (…)`). Before, only the log knew. The hook is still skipped, and the log
  still has each failure.
- A bundle's `hooks/*.rb` file that raises now tells you the same way, once per hook in a worker, whatever its `on_error` —
  including the default `skip`, which logged nothing at all. A guard bundle that broke (`chi-nah`, say) used to fail quietly;
  now `plugins> guard.rb (bundle chi-nah) before_tool_call hook failed (…)` says so. `on_error` still decides logging and
  the deny; the notice is only added, and config.yml's own hooks are unchanged.

### Changed

- With System 1 on the model's own local server, its asks now run during your turn as on any other host: toolkit suggestions (audit, the
  deferred switch and the worker's warm-up, all skipped there before), context candidates (held to the turn's end before) and bundles' judgments (skipped before).
  Measured on Splash, they don't push out the session's cached prompt. Each costs the running generation about 0.15 s.

### Removed

- `shared_host:` on `chi.judgment`, the `:shared_host` reason, and `shared_host_busy` in the bundle test kit: a bundle still passing `shared_host:` fails to load, with an
  `ArgumentError`. check-in 0.3.1 no longer passes it, so run `chi update`.

### Fixed

- `chi sessions delete` now also drops the session's lines from `context_candidates.jsonl` (its `judged` lines keep 200
  characters of its prompts), as it already purges that session's System 1 runs.
- A reply that is only a tool call the host could not read is now caught when the block has nothing inside it
  (`<function=task_list></function>`, `<tool_call>{"name":"x"}</tool_call>`), and its close must be the tag that opened it.
- A Stop that arrives on a reply that is only a tool call the host could not read ends the turn cancelled. It used to fail
  it with "the reply came back as a ... block the host could not read, twice in a row".
- With `update.auto: install`, "chi updated to X" counts the sessions the old chi web restarted (it said 0 of them), and a run
  chi web is restarted in the middle of still tries the sessions it had left.
- With `update.auto: install`, an error in one step (a full disk, a hiccup reading the sessions) no longer stops automatic updates until
  chi web restarts: the step is tried again 5 minutes later.
- With `update.auto: install` and `update.restart: idle`, sessions that were busy or recently used at the update really are tried again for
  a day, as documented. They used to stay on the old chi once chi web had restarted. The extra tries respect the idle rule, and the page only hears of one that restarts a session.
- A hung `chi update` run by chi web (the **Update** button, `update.auto: install`) is stopped after 30 minutes and reported as failed. It used to answer "update running" to every later update until chi web restarted.
- Web: a hash that names no session (`#/`, or none) while one is open now leaves it, as the **+** button does. It used to change
  only the URL: the page kept showing that session, and Send went into it.
- `chi bundle check`'s `requires-chi-floor` knows the calls and keywords it was missing: `ctx.context.propose`, `candidates`, `withdraw` and
  `left_behind`, `ctx.review?`, `ctx.continues`, `ctx.context.attach(movable:)` and others, so a bundle using them with a lower `requires_chi` is told.
- `/context attach` and `/context decline`, typed in or from audit or off mode, no longer show a "closed" card when no offer card was open.
- Web: on a phone, a Revise stub's "superseded by vN" stays readable, so two stubs that open with the same line can be told apart.

Update with `chi update` (the core profile 0.4.2): check-in 0.3.1, cost-cap 0.2.4 and work-cap 0.1.4 keep their state in `ctx.session_dir`, and check-in no longer passes `shared_host:` (the older check-in 0.3.0 fails to load on this chi until it is updated). btw, agents-md, claude-peer, codex-peer, coordinator, github-pr, known-names, loop-guard, mcp, ruby, skills, slow-commands and source-links only list their settings or have small fixes.

## [0.142.0] - 2026-11-01

### Added

- System 1's asks are saved, so a later comparison or fine-tune has what was sent, answered and done: approvals, toolkit
  suggestions and context candidates, with the user's answers as labels, under `<state dir>/system_one/runs/`, 0600 and
  local only. They hold prompts, commands and diffs, as sent. They last as long as sessions (`session.retention_days`, 100 MB
  in all), `chi sessions delete` purges a session's, and `system_one.runs: off` stops it. `chi judgments ls` and
  `chi judgments report NAME [--days N]` show what's there. See docs/system-one.md.
- Bundles can ask System 1 cheap questions of their own: `chi.judgment` declares one, `ctx.judge` and `ctx.judge_later` ask it,
  `ctx.judgments.label` says what came of it, and each ask saves a run. Each is off until you set its mode under
  `system_one.judgments`, which may also give it its own host and model (core's judgments take neither). Bundles' judgments stay out of
  the session's spend, so no cost cap covers them on a hosted host. The test kit has `bundle.judgments`. See docs/plugins.md (Judgments).
- check-in asks System 1 `check-in.progress` at every check-in ("is this turn still making progress toward what the user asked?"),
  off until you set its mode. The turn's prompt, the calls since the last check-in, the count and the elapsed time go, and what you
  then did with the card is saved as a label on that run. Nothing is acted on: the card, the nudge and the notice are as they were.
  It is the first use to send tool output to System 1 (docs/system-one.md). `chi update` gets it (check-in 0.3.0).

### Changed

- `memory_read` reads a memory whole: `max_tool_output_chars` no longer cuts it, so a skill or memory over 10,000 characters
  arrives complete (before, the end was lost and "read it in parts" had no parts). `memory.read_max_chars` (default `0`, no
  fixed cap) caps it if you want one. A result over half a known context window is still cut, since an overflow would roll
  the turn back. A cut now says where the rest is: the memory's `.md` file, read with `start_line`.
- A write that takes a memory over `memory.entry_warn_tokens` (default `5000` tokens) ends with a note to tighten it, once
  per crossing (`0` turns it off); `chi self` has a `big memories` row for the ones already over. See docs/memory.md.
- **Edit your config:** System 1's shared settings moved out of `guardrails.system_one`, with no alias:
  `guardrails.system_one.host` → `system_one.host`, `.model` → `system_one.model`, `.timeout_ms` →
  `system_one.timeout_ms`. `mode`, `rules`, `threshold` and `min_record` stay where they are. Until all of them have moved chi warns
  at start, nothing is judged and nothing auto-allows: approvals ask you, and toolkit suggestions and context candidates
  ask nothing. Move `model` rather than deleting it: with no model set, the host's first model would answer under approvals'
  existing record. Restart workers on an older chi after the edit. See docs/configuration.md.

### Fixed

- A reply that was only a tool call written as text, which the host couldn't read, ended the turn as if it were the answer:
  exit 0, work left uncommitted. The chat loop now asks again once with a hidden note; two in a row fail the turn visibly
  and keep its earlier steps. Seen with Flash Next.
- A System 1 `score` answer was dropped: the host sends `score` as the probability-weighted level index (a fraction,
  not a level number), and chi only accepted a whole number. The score is kept as sent and `answer.level` names the
  level with the most probability. See docs/guardrails.md (System 1).

Update with `chi update` (check-in 0.3.0, the core profile 0.4.1).

## [0.141.0] - 2026-10-31

### Added

- Movable context: a continue (`chi send --new --continues`, the web's Continue →) and a bundle's fork take the
  session's attached context with them, with a note in the new session naming what moved and what stayed. A command
  source moves, a pushed one stays; `chi context add --movable / --no-movable` (and `ctx.context.attach(movable:)`)
  say it outright, and `chi context ls` marks one that stays. A push into a continued session is refused with the
  next link's id. See docs/context.md (Movable context).
- A paired Claude Code or Codex session follows a continue: the new session asks it once to pair again with the new
  id (a `moved` message to the inbox the old session had), and a reply pushed to the old id is refused with the new
  one, so the peer pairs again then (claude-peer 0.4.6, codex-peer 0.3.5: install the chi-peer skill again with
  `/claude install-skill` or `/codex install-skill`). Bundles get `ctx.continues` and `ctx.context.left_behind`. See
  docs/context.md (Peers and a continue).

Update with `chi update` (claude-peer 0.4.6, codex-peer 0.3.5).

## [0.140.0] - 2026-10-31

### Added

- Candidates for attached context: a bundle proposes a source (`ctx.context.propose`, `candidates`, `withdraw`),
  and chi attaches it when the session's owner mentions it; `chi context ls` and `/context` list them with their
  state (proposed, attached, declined). See docs/context.md (Candidates).
- The candidate judge, audit only and opt-in (`context.candidates.mode: audit`; off by default): System 1 is asked
  whether the session's work is about each proposed candidate, and the answers go to `context_candidates.jsonl`;
  nothing is attached. `chi context report [--days N]` counts them against what you attached or declined. Jev
  through OpenRouter works as the System 1 host. See docs/context.md (The judge).
- The candidate judge's on mode (`context.candidates.mode: on`): a candidate judged at `threshold` (0.8) or above
  is attached quietly (its note comes before your next turn, never mid-turn; removing it declines it), one from
  `offer_threshold` (0.6) gets a card once (Attach / Not here), lower ones stay proposed. `/context attach NAME` and
  `/context decline NAME` choose a candidate yourself; `chi context report` counts the judge's attaches you removed
  later. See docs/context.md (On mode).

### Changed

- github-pr no longer attaches the branch's PR by itself: mention it (#N, the branch, the URL), or set
  `auto_attach: attach` for the old behaviour. It proposes the PR as a candidate when the worker starts (a delegate
  child too), and a prompt of yours that names it attaches it before that turn runs, its note in that turn.
  `auto_attach: offer` (the card with Attach and Not here, `/pr-attach`, `/pr-decline`) is gone and reads as
  `propose`, as does an unknown value. (github-pr 0.6.0)

### Fixed

- chi web's update check no longer holds up the page, the API or the automatic install while it fetches from
  RubyGems (~10 s): reading and saving the auto-update record take their own lock.
- Stopping chi web while the automatic update's preflight runs waits for it (up to 25 s) instead of abandoning it,
  and a preflight that ends after the stop no longer restarts chi web.
- An automatic install with `update.restart: idle` no longer offers the "installed" toast's Restart buttons (a
  failed run, `restart: never` or a manual install still do).

Update with `chi update` (the dev profile 0.7.4).

## [0.139.1] - 2026-10-31

### Fixed

- A project's mise.toml can no longer set `TMPDIR` for the session's tools: the guardrails judge `$TMPDIR` paths
  by chi's own, so a write there could have been taken for a tmp write while it landed in the project.
- MCP servers (mcp 0.7.4) and context sources start like `execute`'s commands: without chi's own Bundler setup
  (`RUBYOPT=-rbundler/setup`, `BUNDLE_GEMFILE`) or the project's `RUBYOPT`/`RUBYLIB`/Bundler variables, so a
  chi run from a checkout no longer hands them its Gemfile.
- A worker that never starts its Bridge (`chi --attach`, the web's wake) now points at `chi home doctor`, which names
  a worker that failed to boot the chi home's chi.
- The system bundle's self-knowledge names `execute`'s early hand-over to a task (a message for the turn), not only
  its time limit.
- Web: a Revise stack's version chip names the version you are looking at ("v1 of 3"), and an earlier version you
  switched to has no Copy link (it linked the newest turn with the earlier version's quote).
- Web: the bell is one control in each place: a toggle in a browser tab, the notifications sheet's opener in the
  Home Screen app.
- Web: a markdown report in the stage's one-line rows is exactly a plain row's height.
- Web: on a phone, Revise, the stack switcher, Copy, the composer's Revise ✕, a fold's size and the activity
  summaries no longer stay tinted after a tap.

Update with `chi update` (system, mcp 0.7.4).

## [0.139.0] - 2026-10-30

### Added

- Unattended updates (opt-in): `update.auto: install` makes chi web install a new release by itself once no turn runs
  and no question waits anywhere (one try per release). With `update.restart: idle` (the default) it then restarts
  workers whose sessions have been idle for 10 minutes, then chi web itself after checking the new chi starts; the
  phone gets "chi updated to X", or a push saying what failed. See docs/configuration.md (Unattended updates).

### Changed

- A message you send while a turn waits on a delegate (`delegate_result`, `delegate` with wait) ends that wait; the
  child keeps running and its reply still comes.
- A message you send while `execute` runs a command hands the command over as a background task after 3 seconds,
  instead of at its 120 s limit (never in pair turns or `!cmd`).

Update with `chi update`.

## [0.138.0] - 2026-10-30

### Changed

- Web: All sessions' header is the top bar: the sessions pill shows pressed in the all view and takes you back (Esc
  too); the search is a pill, "archived" a toggle chip, the count reads "4 · 5 delegates", the storage path a footer
  under the list.
- Web: session cards show one mark per state and no status dots: a waiting card a warn outline and "question", an
  error a red badge, "live" only when not waiting; titles one line; an untitled session reads "Untitled" over its
  first message.
- Web: Stop turn is a button in the running turn's status row (the composer's and the bar's Stop buttons are gone);
  after a reload that knows only that a turn runs, the stage shows that row alone.
- Web: the session bar reads in three groups (setup, relations, telemetry) with hairlines between, on one line on
  a desktop; the parent chip reads "↑ id", the clock "7m 52s"; continue is a plain button unless archived.
- Web: the start composer keeps model, ⚙ and 🧰 left and 🖼 and Start right; the keyboard hint shows under the
  placeholder only while the box is focused and empty.
- Web: the "+ URL" chip is gone (`chi context` still attaches URLs).
- Web: on a phone a tap no longer leaves a hover tint on a card, a bar button, a question option or a fold.

### Fixed

- Web: on a phone the sessions search takes a whole line, so its placeholder reads; the start page keeps the
  project chip's words.
- Web: a session with no turn yet shows no clock, not "0ms".
- Web: the cards' shadow is no longer cut into a band at the sessions list's edges (light theme).

Update with `chi update`, then restart `chi web`.

## [0.137.0] - 2026-10-30

### Changed

- Web: a Revise stack's top answer has a ‹ N/M › switcher that shows an earlier version in its place (view only;
  Copy copies the version shown; a reload shows the latest).
- Web: a long prompt folds like a long answer (same threshold, open by default; this browser remembers the fold).
- Web: every popover behaves like the ⚙ panel: a modal dialog (Tab stays in it, Esc gives focus back to its chip),
  and on a phone a tap no longer leaves a hover tint.
- Web: a delegate report's code blocks get copy buttons, like an answer's. On a phone or touch screen a code
  block's copy button sits in a strip above the first line, not over it.
- Web: a phone's session bar shows ⚙ on first view, right after the status.
- Web: the open ⚙ panel's running-turn note follows a turn starting or ending.
- Web: a markdown delegate report in the running turn's stage reads as one plain row.
- A Verify or Revise sent during a running turn always queues behind it (it no longer cuts the model's thinking
  for a line that waits anyway); the page says it queues.
- Guardrails: a write to the chi shim asks, and only you can allow it, like home.json. A pair turn's plugin tool
  call that names no command or path asks the owner.

### Fixed

- Web: other viewers of a Verify turn no longer see a Revise offer on its answer until they reload.
- Web: a stale `?view=` (the removed turn view's) leaves the address bar.
- Desktop: the helper checks the chi home the helper's chi actually reads.

Update with `chi update`, then restart `chi web`.

## [0.136.1] - 2026-10-30

### Changed

- Web: collapsibles keep their shape. A steps block, a thinking block, the recap and a long answer's fold are the
  same box open or closed (the bar, the border, the width); a click changes the height, animated unless the system
  prefers reduced motion. A closed answer fold is its box's one line, "▸ first line · N lines"; open, the row is the
  box's top edge, "▾ N lines", and no longer repeats the answer's first line above the answer (a delegate report's
  likewise, in the report's tint).

Update with `chi update`, then restart `chi web`. `chi home doctor` says what else to do.

## [0.136.0] - 2026-10-30

### Changed

- Web: an unfolded long answer's fold row is the answer's header: it keeps the first line and size, and its bar runs
  on into the answer's. The recap's ▸/▾ matches the steps' and thinking's in place of the browser's triangle.
- Web: a long delegate report folds to one row, "delegate report · its first heading · N lines", where the report
  sits; a click opens it and this browser remembers that. A report merged into a running turn gets its row on the
  next reload.
- Web: a delegate report in a reloaded history renders as markdown (headings, lists, code), as answers do; Copy
  still copies its text. A report that arrives live shows as plain text until the next reload.
- Web: the session bar's id copies itself on click; the copy chi --attach button is gone.
- Web: the session bar's think, reasoning and llm ctx chips are one ⚙ chip whose panel is the start page's:
  segments, a pick applies at once; the chip names only what the session set.
- Web: the session bar's tools chip is a 🧰 chip after ⚙: 🧰 alone while the session is on the configured default
  kit (its tooltip names it), "🧰 lean" on another.

### Fixed

- Web: a `!cmd`'s output in a reloaded history is its command bubble alone: it no longer opens a turn that showed
  the next turn's steps and "turn N" timing a second time.
- Web: on a phone, a labelled line in the history (a delegate report, a tui line, a participant's) puts its label
  above the text instead of squeezing the text into a narrow column beside it.
- Web: a session's recap is the page's last line again: the last turn's check-in notice no longer lands under it.

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`). `chi home doctor`
says what else to do.

## [0.135.0] - 2026-10-30

### Added

- Web: Revise on a finished answer: your next message rewrites it, and once that turn completes the earlier version
  folds in place to one stub row ("v1 · its first line · N lines — superseded by v2", a click unfolds it); the newest
  answer's "v2 · 1 earlier ▾" chip lists the versions by their prompts. Stacks show on every owner's page, live and
  after a reload.

### Changed

- Guardrails: a file or string check (`test -f x`, `[ -d dir ]`, `[ "$a" = b ]`) counts as read-only, so
  `test -f x && cat x` no longer asks where `cat x` alone wouldn't.

### Removed

- Web: the turn view (`web.view: turn`, `chi web --web-view`, `SAMAGOTCHI_WEB_VIEW`, `?view=`): the stage is the only
  view; finished turns still show as blocks of steps in the history. A config.yml that still sets `web.view` warns
  about an unknown key; a chi web started with `--web-view` doesn't come back from an Update restart (start it again
  without the flag).

### Fixed

- Web: opening another session clears the previous one's init row, markdown tip and card actions at once; they no
  longer stayed when the open failed.
- Web: a canceled turn's timing shows in the info bar right away, not at the next unrelated redraw.
- Web: the info bar follows a terminal taking the open session (its Continue and Stop, the title's ✎) at once, not at
  the hub's next event.
- Web: Verify fresh on a verdict's card says it's unavailable as soon as the open session's worker goes, not at the
  hub's next event.
- Web: a turn's end no longer shows the session idle while the next queued turn already runs (its late re-read wrote
  the stored "idle" over "running").
- Web: a sign-in that lapsed behind an auth proxy is reported (the sign-in prompt) by the notification bell and the
  push devices list too.
- Pair turns: a program is judged by its name in any case, as macOS's disk runs it: `GIT config …`, `CHI share`,
  `NOHUP`, `PRINTENV` or `Bash -c` are refused like their lower-case names (System 1's memories exemption reads
  `MAKE` or `RUBY x.rb` the same way). More spellings that hid a command are caught: fish's `--command S` and
  `-C`/`--init-command S`, `PROMPT_COMMAND` and a `$(…)` kept in a value bash expands later (`PS4='$(…)' bash -x`),
  the program behind `xcrun`, `arch`, `script`, `builtin`, `uv run`, `pnpm exec`, `bunx` and a wrapper's value option
  (`env -u X`, `sudo -u root`), the command lines `env -S`, `ssh -o ProxyCommand=`, `hyperfine` and `parallel` run,
  `php -B/-R/-E`, `perl -de`, `jruby`/`raku`/`julia -e`. git or chi behind a program chi doesn't know
  (`some-runner git config …`, `chronic chi share x`) and a `$(…)` kept in a value now ask you (refused when what it
  runs reads as git config or chi). `git add maintenance start` no longer asks you; `git lfs update` does.

Update with `chi update`, then restart `chi web` (without `--web-view`) and the session workers (`chi sessions
restart`). `chi home doctor` says what else to do.

## [0.134.0] - 2026-10-30

### Added

- Web: a long answer (over ~25 lines or ~2,000 characters) gets a fold row above it: one click folds it to its first
  line and its length, another opens it. Your folds are kept per browser across reloads; a jump into a folded answer
  (a claim link, the working set, "View check") opens it.

### Fixed

- Web: the start page's ⚙ and 🧰 buttons say whether their panel is open (`aria-expanded`) to screen readers.
- Web: an open sheet or popover is placed again when the window resizes (a rotation, a phone's keyboard): its header
  no longer ends up above the screen, and a sheet turns back into a popover on a wide window.
- Web: on a phone the ⚙ panel's sheet may take 85 % of the screen, so with "Apply and budget" open its closing note is
  no longer cut off at the bottom edge.
- Web: the ⚙ and 🧰 panels keep the keyboard focus while open (Tab wraps inside, `aria-modal`), their override chips
  say whether the panel is open (`aria-expanded`), and Esc or × gives focus back to the chip that opened it.
- Web: "default" on the ⚙ panel's Context row now clears a set apply rule and budget too: the chip read "ctx apply
  payoff · budget 64000" while the row showed default, and the new session got them.
- Web: on a touch screen a tapped row or link in the ⚙ and 🧰 panels (and the ⚙ and 🧰 buttons) no longer keeps its
  hover tint.
- Web: a sheet's and a popover's × is a 36 px tap target on a touch screen (it was 22x16 px).
- Web: the Stop sheet's "+N more" no longer sits 74 px to the right (it shared a class with the ⚙ panel's row).
- Pair turns: a read-only mention of mise's config (`find . -name mise.toml && make`) no longer asks the owner; a
  delete, move or write of it still does, and `.tool-versions` (mise reads it too) is covered the same way.
- `chi home doctor` checks the desktop helper only when the helper's chi reads this chi's config dir: a run with
  `XDG_CONFIG_HOME` elsewhere no longer reports the installed helper against a home it never boots.
- The new-version hint ("… the desktop helper can be updated: chi update") follows the same rule: a run with
  `XDG_CONFIG_HOME` elsewhere no longer hints about the installed helper.
- `chi home set` under `bundle exec` refuses to record its own Ruby, whose gem path is the bundle's, instead of making
  it the home every launch boots (`--ruby` another Ruby still works).
- `chi update` under `bundle exec`, run on another Ruby than the chi home's, hands over to the home's chi outside the
  bundle instead of loading the bundle into it (which failed noisily).
- `chi self`'s home row says when this chi runs on the home's Ruby and gems but isn't the home's newest chi (`this chi
  is X`), as the terminal line and `chi home doctor` do.
- `chi home doctor` reports a worker that couldn't boot the chi home's chi (the debug log's newest `boot_failed` line
  since the home was set, unless a worker started after it), with what to run.
- Toolkit suggestions (`toolkit.suggest.mode: on`): a suggestion that times out or gets no answer from System 1 now
  says so in a notice (the session runs its default kit) and a timeout logs a warning, instead of falling back silently.
- Pair turns: a participant can no longer write git's config at all, so no setting makes git run a command later in
  your name (a hook, a filter or driver, a helper, an include): `git config` only reads, parsed strictly (an unknown or
  abbreviated option counts as a write), and `git -c`, `--config-env`, a clone's `-c`/`--config`, `--template` and
  `GIT_TEMPLATE_DIR` are denied, as are a submodule's hooks (`.git/modules/*/hooks`) and the hook installers
  (`pre-commit install`, `husky`, `lefthook install`). A command git runs from its text (`rebase --exec`,
  `submodule foreach`) is checked like any command. Reading git's config (`git config --get`, `-l`) is no longer
  refused.
- Pair turns: a command that writes outside the project with no word naming where now asks you like any other
  outside write: global installs (`npm -g`, `pip install`, `gem install`, `brew`, `cargo`/`go install`, `pipx`,
  `uv tool`), user config (`npm config set` writes `~/.npmrc`, `gh config set`), `defaults write`, `launchctl`; and
  so does a shell or interpreter reading its script from stdin (`… | sh`, `| bash -x`, `curl … | bash`,
  `sh < run.sh`). Global installs are recognised in any spelling (`npm i --location global`, `python3.12 -m pip`,
  `npm_config_global=true`, `npm link`), with more tools (`deno`, `dotnet tool`, `corepack`, `bundle config set`).
- System 1 no longer auto-allows a command that names the memories folder and then climbs out of it by a script's
  own calls (`python3 -c '…os.chdir(os.pardir)…'`, `ruby -e '…File.dirname(Dir.pwd)…'`) or runs a script it can't
  see (a file, stdin, `| sh -x`, `python3.12 x.py`, `make`, `awk -f`): it could write `config.yml`. You decide
  those; plain memory edits stay eligible.
- Guardrails: a `task_create` whose `env:` points git at another config (`GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`,
  `GIT_CONFIG_KEY_n`/`VALUE_n`) is no longer read-only, and a pair turn's command that sets one is denied like
  `git -c`.
- Pair turns: more spellings that hid a git config write or a command are caught: a git global option that takes a
  value (`--attr-source`, `--shallow-file`, one git adds later), `git-config` and the other dashed builtins, a script
  after a shell's options (`sh -c -- S`, `bash -c -x S`) or in an option cluster (`ruby -we`, `perl -le`, `node -pe`,
  `python3 -Ic`), and a command handed through an environment variable (`GIT_EDITOR`, `GIT_SSH_COMMAND`,
  `GIT_EXTERNAL_DIFF`, `GIT_PAGER`, `EDITOR`, …). `git maintenance register/start`, `git lfs install` and
  `scalar register` now ask you.

## [0.133.0] - 2026-10-30

### Added

- Sessions follow their project: a session's worker reads its folder's `mise env` once at start, and `execute`,
  tasks, `!cmd`, MCP servers and context sources run in it, getting the project's Ruby (and node, …) whoever started
  the worker (`session.project_env: mise`, the default; `off` skips mise). chi's own process keeps its
  env (its keys, proxies and config never come from a project). The starter's GEM_HOME/GEM_PATH are dropped when the
  Ruby changes. `chi` inside those tools stays the chi home's (a `chi` script in `$XDG_STATE_HOME/samagotchi/bin`). A
  mise.toml edit needs `chi sessions restart`; a `mise env` that fails (an untrusted mise.toml) changes nothing and
  logs one `project_env` warning. A session started from a tool for another folder never gets this one's env.
  `chi self` shows `home` and `project env`. See docs/sessions.md (Project env).
- Pair turns: their `execute` runs without the project env; a command that runs `mise` or `direnv`, and a write to
  mise's config (the owner's next worker start runs it), ask the owner; `.envrc` and mise's local files are secrets,
  as `.env` is.
- Bundles: mcp 0.7.3 starts its servers in the session's project env.
- `chi home doctor` checks what should follow the chi home, one row each with `ok`/`warn`/`fail` and the command to
  run: the chi you ran, the desktop helper's launch file (`chi desktop upgrade`), sessions saved by a newer chi than
  the home's, the tools' `chi` script, a Gemfile.lock in this project that bundles samagotchi, mise, and the last
  worker's `project_env` warning in this folder (e.g. `mise trust`). See docs/configuration.md (Checking it).
- A chi run at a terminal on another Ruby than the chi home's says so in one dim line, at most once a day
  (`chi X on <ruby>; the chi home is <ruby> (chi Y) (chi home doctor)`).
- Web start page: a 🧰 beside ⚙ picks the new session's toolkit. **Auto** (the default, nothing sent) leaves the
  first message to `toolkit.suggest.mode: on`'s suggestion when one can come, else `toolkit.default`; a picked kit is
  sent (no suggestion then) and shows as a `tools: lean` chip (a dot on a phone). The list holds the built-in and
  config kits a new session can start on; `GET /api/models` lists them as `toolkits`. A kit Start refuses is said in
  the list. See docs/configuration.md (Toolkits).

### Changed

- Web start page: thinking, LLM context and review files move into one ⚙ panel beside the model picker (a bottom
  sheet on a phone): each a row of segments that applies at once, the first one the picked model's own
  (`default (high)`), the context's apply rule and budget under **Apply and budget ▸**, and **Review files…** as a
  view of its own. Only what is set shows on the row, as accent chips (`think high`, `ctx stale`,
  `review: README.md`) that open the panel; on a phone ⚙ carries a dot instead. Still for the next new session
  only. See docs/configuration.md (A new web chat).

Update with `chi update` (mcp 0.7.3), then restart `chi web` and the session workers (`chi sessions restart`). If
you use the desktop helper, run `chi desktop upgrade` once; `chi home doctor` says what else to do.

## [0.132.0] - 2026-10-29

### Added

- `chi home`, `chi home set [--ruby PATH]`, `chi home doctor`: the chi home, the one Ruby and gem path every chi
  launch boots (`~/.config/samagotchi/home.json`). The first `chi bootstrap` or `chi update` records it once (the
  desktop helper's Ruby when it has samagotchi, else chi's own); see docs/configuration.md (The chi home). A
  write or edit of home.json asks, as config.yml does (rule `chi-home`, the user's alone).
- Bundles: model-notes 0.2.0 ships `model_notes_tone` (`models: *`): every model answers first, in plain words, without
  preambles or closing offers. Off with `chi --mute model_notes_tone`; your own note of that name wins.
- Plugins: `chi.prompt_section(name) { |ctx| … }` adds a bundle's text to the system prompt's stable part (after the
  toolkit's prompt, before the memory indexes), and `chi.prompt_changed!` builds the prompt again at the next turn.
  A section that fails keeps its last good text; `/stats` names the sections (`prompt sections:`).
- Plugins: a command can ask before a change that restarts the prompt cache, as `/thinking` does:
  `ctx.cache_confirm(line, changed:)` gives a confirm for a person at a web tab or a TUI once the session has a
  model reply, and the command returns `[text, confirm]` (the TUI prefills the `--yes` line, the web shows Apply).
- Plugins: `ctx.model_names` lists the names chi looks the session's model up under (alias, target, ref, bare id),
  so a bundle can match a per-model map the way config.yml's `models:` settings are matched.

### Changed

- With a chi home, every session worker (whoever starts or wakes it), chi web's restart and Update, `chi update`
  and `chi bootstrap`'s commonmarker install run on it: the home's Ruby with its gem path set inside Ruby, never in
  an env, so session tools keep the spawner's GEM_HOME/GEM_PATH. `chi update` from another Ruby runs the home's
  (`updating the chi home (<ruby>)`) and installs into its gems; a worker whose home can't load chi logs one
  `boot_failed` line instead of a silent spawn timeout. Without a home every launch is as before.
- Desktop helper: `chi desktop install` and `upgrade` make it boot the chi home when there is one, and its launch
  file no longer carries `RUBYLIB`, nor `GEM_HOME`/`GEM_PATH` when it boots the home (they reached every command its
  sessions ran). `chi update` drops `RUBYLIB` from an existing one, and `GEM_HOME`/`GEM_PATH` once it boots the home.
- `/model` asks before switching to another model once the session has a model reply, from a web tab or a TUI (the
  new model has no cache of the conversation): the reply names the size it rereads and the line that applies it,
  flags and all (`/model qwen --default --yes`); `--yes` (or `-y`) applies at once, and a typo is an error before any
  question. `chi send`, delegates and `chi --model` on an attached or resumed session apply at once.
- `/llm-context` asks the same way before the two changes that break the prompt cache now: `forget` turned on or off,
  and a layer with applied stubs turned off (`/llm-context reset --yes` applies too). Turning `stale` on, the apply
  rule and the budget don't ask; the web's `llm ctx` chip and `chi --llm-context` on an attached or resumed session
  apply at once.

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`): a new TUI's
`--model X` on a worker from before this release switches it to the model "X --yes".

## [0.131.0] - 2026-10-29

### Changed

- Web: the start page's composer row stays one row at any width: a long model name ellipsizes instead of pushing
  Start to a second row.
- Web: the start page's model button shows a short name (`openrouter · deepseek-v4.1-flash`: no org prefix, the tag
  kept, the host only when it isn't the default); its tooltip and label keep the full name.
- Cache: confirmations for prompt-cache changes estimate the reread size when known and warn that Anthropic drops
  preserved thinking after a full-prefix change.

### Fixed

- Web: a Verify verdict card sits right after the answer it quotes, on your page and a participant's, instead of
  under the turn's prompt, screens above the claim in a long turn. A quote the page can't find yet puts the card at
  the turn's end.
- Web: Verify on a claim in a model's reply on a participant's page records its verdict and shows the card again;
  the claim was sent without its turn, so the check ran as a plain comment.
- Web: after a fresh verdict lands on an unclear card, its button reads **Verify fresh again**: each press starts
  another paid check (a participant's counts against their cap).
- Web: Verify is offered only on a finished turn's final answer, on your page and a participant's: the one place a
  verdict card can come from. Selecting an earlier reply, a step, a message, a line added mid-turn or a turn still
  running no longer offers a Verify that silently ran as a plain comment; the bar keeps its other actions there.
- Web: on a participant's page, a turn a delegate's report or a context note woke opens as "An automatic turn"
  (still without the report or note). Its answer read as one more reply of the turn before: Verify was offered on
  it and refused, and hidden on that turn's real final answer.
- Web: Verify on a claim that names a file in the session's folder or your home folder (or holds a key) records its
  verdict: the pages quote such a path relative, or with `~`, and the check compared it against the answer's full
  path, so it ran as a plain comment with no card.

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`).

## [0.130.1] - 2026-10-29

### Fixed

- Sessions started from the desktop helper find the tools your terminal finds (mise, Homebrew, `codex`):
  `chi desktop install` writes your shell's PATH into the helper's launch file, `chi update` adds it to a
  launch file that has none (it never changes a baked one; `chi desktop install --force` does), and
  `chi desktop status` shows it. Run `chi update` once from your terminal, then restart the sessions the
  panel started.
- `chi update` no longer repoints the desktop helper at the Ruby or chi it runs from, nor refreshes the launch file
  from an older chi: only `chi desktop install --force` and `chi desktop upgrade` pick the current shell's Ruby,
  chi and PATH. When the helper's Ruby or chi is gone, `chi update` says so and names that command.
- An older chi that saves a session a newer chi wrote (waking it from a project whose Ruby has an older chi, say)
  keeps the session's fields it doesn't know instead of dropping them, and the session file names the chi that saved
  it last (`written_by`; a worker woken on a file a newer chi saved logs `newer_writer`). This works from this release
  on: chi 0.130.0 and older still drop them, so update the chi in every Ruby you run it from.
- `execute` (and a user's `!cmd`) no longer hands a project's commands chi's own Bundler setup: run under
  `bundle exec`, chi passed on `RUBYOPT=-rbundler/setup` and its `BUNDLE_GEMFILE`, so `ruby -e` or `bundle exec`
  in another project loaded chi's Gemfile. It now scrubs them the way `task_create` always has.

### Security

- On the LAN (`web.host: lan`), the cookie chi web sets for this machine's 127.0.0.1 no longer holds the access
  token: a server on another local port gets every 127.0.0.1 cookie, so a dev server that logs headers caught the
  token. It now holds a value that works only as that cookie on this machine and ends with `chi web --new-token`.
  An open 127.0.0.1 tab lands on the 401 page once: open the `Local:` link. If you ran a participant's pair turns
  with dev servers on 0.130.0, run `chi web --new-token`. The LAN address's cookie (your phone's) still holds the
  token.

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`).

## [0.130.0] - 2026-10-29

### Changed

- A message you send while the model is blocked in `task_wait` ends the wait within half a second instead of
  waiting for the task: the task keeps running, the result says `wait_result: message_waiting`, and the model reads
  your message at once and decides whether to wait again. A queued message, a plugin's steer and a delegate child's
  report don't end it. A worker started before the upgrade keeps the old behaviour until it is restarted.

- `chi web --web-host lan` prints a `Local:` link for this machine with an owner's one-time code (10 minutes, once),
  and `--open` opens it; a second `chi web` prints a new one. `chi remote add` without a token refuses a chi web that
  asks for one (through an SSH tunnel to its loopback) instead of saving a remote that would 401.

### Security

- chi web on the LAN (`web.host: lan`) now asks this machine's 127.0.0.1 for its access token too: a token-less
  loopback request was the owner, so a participant's pair turn could `curl` it (by a decimal IP or a DNS alias past
  the pair boundary's text check) to mint grants, queue owner turns and read every session. Only chi's token-less
  `GET /api/info` probe (its version, pid, features, LAN address and start folder) is answered without it. A chi web
  on 127.0.0.1 only is unchanged. After the upgrade an open 127.0.0.1 tab (and a push link opened in one) lands on
  the 401 page: open the `Local:` link chi web prints (its one-time code sets the cookie; `chi web --open` opens
  it), the LAN link, or paste the token. A browser left with an ended participant cookie gets the ended page there
  instead of becoming the owner again.
- A participant's pair turn can no longer open a URL or a file in the owner's apps (`open`, `xdg-open`, a browser,
  `osascript`'s `open location`) or listen on a port (`nc -l`, `socat …LISTEN`, `python -m http.server`, `php -S`, a
  static server): a page opened at a port it listens on would catch the owner's chi web cookie.
- System 1 no longer auto-allows a `write`/`edit` anywhere in chi's state dir (`state/sessions/x.json`), as it already
  refused a command naming one: a file tool's paths are judged by the same dirs as a command's words.
- On a disk that folds case (macOS) a write to `<state dir>/CONTEXT/…` before the attached context dir exists is denied
  as one to it (`chi-context`), and a command naming it touches chi: the protected-path checks compared the typed case.
- `git -C $XDG_CONFIG_HOME …` (an XDG dir or `$TMPDIR`) counts as the folder it names for `git: outside_repo` and the
  delegate child's boundary, as a `cd` there already did; it was an unknown folder that never asked.
- A guardrail rule's `path:` glob also matches the path as it resolves: `write hl/pre-commit` with `hl` a symlink to
  `.git/hooks` is denied by `git-hooks-write` (a relative glob is read from the repo root as it resolves, `/tmp` being
  `/private/tmp` on macOS). Rules only ask or deny, so this only adds votes.
- A participant's pair turn can no longer glob or `$var` its way into a secret through an XDG dir: `ls
  $XDG_CONFIG_HOME/samago*` is denied like `ls ~/.config/samago*`. After `$TMPDIR` only what lands in a denied folder
  counts, so `ls $TMPDIR/*` stays allowed when chi's state dir is in tmp (isolated test runs).
- A `hooks.hooks_dir` configured outside chi's config dir is one of chi's dirs for participants too: neither a review
  nor a pair turn reads it (the owner's own checks already counted it).
- `outside_repo` and `rm: outside_tmp` compare a path with an existing root in any case on a disk that folds case,
  as the protected-path checks do; a session root that doesn't exist yet keeps the case it was typed in.

## [0.129.0] - 2026-10-28

### Changed

- A delegate child's read-only command that writes only into a tmp dir (`sqlite3 -readonly -safe ../main/x.db "…" >
  /tmp/rows`, `cp ../main/x.db /tmp/`, `… | tee /tmp/f`) no longer asks as a change outside its folder
  (`child-boundary`); a tmp path that links back into the repository still asks, as does a target spelt with `$` or
  `~`, or one after a `cd`/`pushd` the shell may not have taken (anything but one existing dir joined by `&&`).

### Fixed

- The owner page's Verify fresh button no longer stays disabled ("restart this session to use Verify") after the
  session's worker comes back with the `verify` feature: the cards follow the session's update without a reload.
- The web's "Couldn't start a fresh check." under a verdict card no longer vanishes at the next redraw (the participant
  page re-creates its cards on every update): the page keeps it until the next attempt.
- A `write` or `edit` of a dangling symlink (or a path through one) or of a file with another hard link no longer
  counts as in a tmp dir or in the session's repo: a write there lands outside, so the delegate child's
  `child-boundary` and `path: outside_repo` rules ask for it.
- A `task_create` call's `env:` now counts in the guardrails' path checks: `env: {TMPDIR: <main checkout>}` with
  `echo x > $TMPDIR/a.txt` (or a `HOME`, `GIT_DIR`, `GIT_WORK_TREE` there) asks as the delegate child's
  `child-boundary`, and `rm -rf`, chi-dir and `git: outside_repo` checks read it too. An `env:` setting `BASH_ENV`,
  `ENV`, `CDPATH`, `IFS`, an exported `BASH_FUNC_…`, `LD_PRELOAD` or a git config/diff-program variable makes the
  command not read-only.
- An exit and a restart asked of one worker at once (an attached terminal's `/exit` with "stop them and exit" while
  chi web's "Restart workers" runs) no longer both hear yes: the first one taken decides, and the other is refused
  ("the worker is already leaving as a plain exit"), so a restart no longer reports "restarted" for a worker that
  left with no successor.
- A delegate child's `task_create` whose `env:` redefines the shell (`BASH_ENV`, an exported `BASH_FUNC_cat%%`,
  `CDPATH`, …) now asks as `child-boundary` from its own folder too: `cat a.txt` there with a startup file or an
  exported function that writes the main checkout no longer ran unasked.

### Security

- A participant's pair turn (`chi share`, a working session) can no longer call this machine's chi web on a loopback
  name (`curl -X POST 127.0.0.1:4567/api/sessions/ID/participants`, `localhost`, `[::1]`, `0.0.0.0`, the host name,
  with chi web's recorded or configured port, by any client or script): a LAN chi web takes a token-less loopback
  request as the owner's, so the command could mint a grant or queue an owner turn. chi web's own auth is unchanged.
- A pair turn's "a write outside the project always asks the owner" now fails closed. A command runs unasked only when
  it only reads, only writes (`>`, `cp`, `tee`) into the project or a tmp dir, or stays inside the project (it runs
  there and every path it names lands there or in a tmp dir). `rm -rf ~/x`, `sed -i … ~/x`, `curl -o ~/x`,
  `dd of=~/x`, `touch`/`mkdir` outside, `perl -pi`, `python -c "open('/…', 'w')"`, `cd .. && make`, and a command with
  a `$var`, a `$(…)` (but a commit message's heredoc), `xargs` or a `cd` it can't follow now ask. A tmp path is one by
  the delegate child's rule (`/var/tmp` too, not the tmp dir the project is in, never through a dangling symlink or
  onto a file with another hard link).
- A pair turn in a session whose folder is the home folder or above it asks before every write (the review boundary
  already read nothing there).
- A pair command that makes a link (`ln`, `cp -s`/`-l`, a script's `symlink`) asks the owner, and one linking to home
  or a folder above a secret is denied: `ln -s ~/.config g && cat g/gh/hosts.yml` passed, as the link didn't exist yet
  when the paths were judged.
- A pair turn can no longer write git's hooks (`.git/hooks/*`, by `write`/`edit` or a command), schedule a command
  (`crontab`, `at`, `batch`), run a credential printer (`gh auth token`, `git credential fill`, `gcloud … print-access-token`,
  `op`, `aws configure get`, …) or `ps -E`, read the owner's background tasks (`task_wait`, `task_get`, `task_list`), or
  run a program whose name is a `$var`, a `$(…)` or a glob (`bin/ch? …`).
- A guardrail check no longer cuts a heredoc's body out of the command it then runs (since 0.81.0,
  `ShellLex.code_text` built its result on the caller's string): with the guardrails bundle's `command:` rules, an
  owner's `git commit -m "$(cat <<'EOF' … EOF)"` or `git commit -F - <<EOF` could run with an empty message, and a pair
  turn's `cat > docs/x.md <<EOF … EOF` with an empty body.
- Guardrails take a path's `..` the way the kernel does: after a symlinked folder it climbs out of the link's target.
  A participant's review turn could read `node_modules/foo/../../.config/gh/hosts.yml` (with `foo` an `npm link` to
  `~/src/foo`) as a project file while the read opened `~/.config/gh/hosts.yml`; a pair turn's secret check, the
  protected paths (`mem/../config.yml` with `mem` a link to chi's memories), `outside_repo`, the delegate child's
  boundary, `touches: chi_dirs` and `rm: outside_tmp` had the same gap. Each now refuses or asks when either reading of
  the path does, and a write through a dangling symlink to `config.yml`, the hooks or `.bundles/` is asked or denied
  like the file it creates.
- A shell `cd` or `pushd` whose `..` climbs out of a symlinked folder's target now counts as landing in either folder:
  zsh (chi's shell on macOS) and bash chdir to the physical one when the logical one doesn't exist, and `cd -P`
  always does. A pair turn's `cd node_modules/foo/../../.config/gh && cat hosts.yml` (or `cd -P
  node_modules/foo/../.. && echo x > .zshrc`) was allowed while it read or wrote outside the project; `touches:
  chi_dirs`, `git: outside_repo` and the delegate child's boundary read the same cd logically only. Later words are
  now resolved and judged against both folders, and `cd -` leaves the folder unknown.
- System 1 (`on` mode) no longer auto-allows a command that climbs out of chi's memories folder into its config:
  `cd …/memories; cd ..; echo 'mode: off' >> config.yml`, `cd "${PWD%/*}"` or `cd $(dirname $PWD)` passed its
  own-files check, since only the text was read. The check now resolves the command's words like
  `shell-touches-chi` (cd chains, symlinks, `..`, the call's `env:`), so `cd ~/.config; cd samagotchi; cat
  config.yml` is refused too. A memories command keeps its exemption while its text shows no climb (`..`, `$`,
  backticks, `cd -`) and every word resolves or is data (a `python3 -c` or heredoc body, `echo "- a note"`); a call
  whose `env:` redefines the shell is never auto-allowed.

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`).

## [0.128.0] - 2026-10-28

### Changed

- Verify needs a worker that knows Verify turns: on an older worker chi web disables Verify and Verify fresh with
  "restart this session to use Verify", and refuses anchored turns and fresh checks sent to it.
- `sqlite3 -readonly -safe …` (only with both flags and read/display options) and `gh`'s reading subcommands
  (`run`/`pr`/`issue` list and view, `pr diff`/`checks`, `repo view`; never `--web`, `api` or `--watch`) count as
  read-only shell commands, so they no longer ask.
- The shared composer card footer has less vertical padding on phones.

### Fixed

- A Verify turn records a verdict only when its quote is in the reply of the turn it points at; otherwise it runs
  as a plain turn.
- A verdict's View check opens the earlier session that holds the check (after a continue), or says the check is
  no longer on the page, instead of doing nothing.
- An attached piped prompt that this terminal removed before it ran says so on stderr (still exit 1) instead of
  "the model gave an empty answer".
- A participant's key hint wraps to a second line in a narrow comment box instead of being cut after one.

Update with `chi update`.

## [0.127.0] - 2026-10-28

### Added

- chi web's header project chip opens a picker to switch projects without starting chi web in each one.

### Changed

- A participant's comment box sits in the same glass card as the owner's composer: the key hint above the text field,
  their usage as the card's footer and the grip on its top edge; folded, the card keeps the usage line.

### Fixed

- A new invite link opens in a browser that still holds an ended link's cookie (behind an auth proxy it showed
  'revoked').
- A Verify verdict push names an owner's verdict "You" when its author is empty or the owner's mark, not "A
  participant", on the phone and in the tab alike.
- A Verify fresh check's system prompt carries no participants line when the owner asked for it, and its
  requester's own (review or pair) when a participant did, instead of the parent session's.
- A Verify turn that fails fast and comes back into chi web's composer keeps its claim, so sending it again still
  puts a verdict card on the claim.

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`).

## [0.126.0] - 2026-10-27

### Added

- chi web places each completed Verify verdict on its source claim, links to the checking turn, and sends a phone
  notification with the verdict and a short reason (including for short turns).
- **Verify fresh** on an unclear verdict's card (owner or participant): a new agent checks the claim in the session's
  folder with none of its context; its verdict lands on the same card. A participant's runs under their own access
  and spend cap.

### Changed

- A pair participant's page header reads "<name> · pairing" instead of "<name>'s review", and its tools overview's
  disclosure triangle matches the text's size.

### Fixed

- The known-names hook lets through a protected name's CamelCase form (`CoffeeAssistant` or `coffeeAssistant` for a
  repo named `coffee_assistant`) instead of rejecting it as a misspelling; `coffee-assistant` and `coffeeassistant`
  are still caught.
- The known-names hook ignores separators at a word's start or end, so `grep coffee_assistant-` or
  `.coffee_assistant` is no longer rejected as a misspelling; `mode: correct` keeps those separators.

## [0.125.0] - 2026-10-27

### Added

- chi web links to a claim: selecting text in a turn shows **Copy link**, a link for a participant's browser that
  opens their page on that turn, scrolled to the quote and highlighted (no token: it opens where their review link
  was opened, one link per browser); with no one invited, a link on your own page, which takes the same anchor.
- A built-in **Verify** annotate preset on both pages, after `web.annotate_presets`: it quotes the selection and asks
  to verify the claim against the code, ending on `Verdict: confirmed|refuted|unclear — <reason>`.

### Changed

- `chi sessions restart` (and chi web's restart, its update's worker restarts) keeps a session's reminders: the
  leaving worker hands them to the new one, with their ids and schedules (one that came due meanwhile fires once),
  instead of refusing the restart. A stop, an idle exit, a crash and the TERM fallback for a worker that can't be
  asked still drop them; a worker from an older chi still refuses.

### Fixed

- `chi sessions stop` (and the web's stop, delete and archive, which stop the same way) stops a stopped (SIGSTOPped,
  Ctrl-Z) worker at once, instead of waiting out the stop's 10 s and leaving it running; a command or background task
  chi stops while it is stopped ends with its TERM, not the KILL after the grace.

Update from chi web's Update button (or `chi update`, then restart `chi web` and the session workers with
`chi sessions restart`). Workers on 0.124.0 still refuse a restart while they hold reminders: stop and resume those
once; from 0.125.0 on a restart keeps them.

## [0.124.0] - 2026-10-27

### Added

- The desktop helper's panel lists and sends to the sessions of the remotes `chi remote add` keeps: a section per
  remote ("on studio") after this Mac's rows, each row tagged with its machine, "→ studio" in the hint while one is
  ticked, one call per machine at once; a remote that doesn't answer within 4 s or refuses shows one line, and this
  Mac's rows don't wait for it. A remote with a session also gets a "New session on studio in <folder>" row, in its
  newest session's folder, on that remote's default model. The Everyone row, the model chooser and agents stay on
  this Mac.
- chi web updates chi from its page: the notice's **Update** installs the release it names in a progress sheet
  that lists kept edits, then offers **Restart workers** (each worker on an older chi; a busy one says what holds
  it) and **Restart chi web** (in place: same port, token, flags and Tailscale Serve). `chi update --to VERSION`
  installs an exact release; `--json` prints its rows as JSON.

Update with `chi update` (it rebuilds the desktop helper), then restart `chi web` and the session workers
(`chi sessions restart`). From the next release on, chi web's Update button does this from its page.

## [0.123.0] - 2026-10-27

### Added

- chi web checks RubyGems daily and shows the newest aged, stable release newer than both the running and installed
  chi, with its RubyGems page and a command to copy (`chi update`, or the blocker-specific command).
- chi web sends one 24-hour phone push per newly available chi; it skips the push when a chi web page is in front.
- `toolkit.suggest.mode: on` starts a new session on the kit System 1 suggests for its first prompt (or a later one
  after `undecided`), waiting at most System 1's timeout before the first request, with a
  `toolkit: NAME (suggested, p=…) · /toolkit to change` notice; anything uncertain keeps the default kit.
- Pair access for a shared working session: a participant invited to a working session (not a `chi review`
  session) while its worker runs pair turns gets turns that act with the session's tools under the owner's
  guardrails; the grant is stamped `mode: pair` only when the share warning said so. Existing grants, and any invited
  while the worker was older, stay read-only review participants until they are invited again. A pair turn's asks
  reach the owner's card naming who asks, with Allow once only, and System 1 never answers them; a write outside the
  project always asks, whatever the owner approved before. A new core check (`pair-boundary`) denies reading or
  writing secrets and chi's own files (keys, shell startup files, histories, credential files; by a file tool, a
  command, a glob, a variable or a script it hands a shell), running chi, backgrounding commands, reading the
  environment or the keychain, git settings that run commands, sweeping home with find/tar/cp/grep, the owner-voiced
  tools (delegate, reminders, notes, background tasks,
  forgetting outputs, loading tools, memories) and the model's own question. A pair turn stops mid-turn once the
  participant's cap is passed or their link is revoked or expires. A pair turn's commands run without
  secret-named environment variables and are killed at the execute limit, and one that writes outside the project
  asks the owner. Workers name a `pair_turns` feature.
- Participant turns show a one-line tools overview with expandable, names-only rows that update as a turn runs.

### Changed

- Sharing a working session warns what a participant's turns may do there (writes included, asks to you) instead of
  only how many tool outputs they can quote. Its participant messages carry a pair header, a `pair` badge and no
  Apply; review sessions, their messages and their headers are unchanged. The system prompt's participants line,
  the cap notice, the participant page's note and the participants panel follow the session's mode; the delivery
  line says "after their turn".

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`); a participant
invited before this release stays a review participant until invited again.

## [0.122.0] - 2026-10-27

### Added

- Toolkit kits accept an optional `description:` (config `toolkit.kits` and `chi.toolkit`): what the kit is for, read
  by the toolkit suggestion, never sent in a prompt.
- A memory named `toolkit_<name>` defines a kit (one YAML block with `base`, `add`, `remove`, `groups` and a required
  `description`); project memories win over system ones, config and bundle kits over both, and `/toolkit` shows the
  source. chi's memory guide says when to write one.
- Toolkit suggestion audit (`toolkit.suggest.mode: audit`, off by default): System 1 is asked which described kit fits
  a new session's first prompt, in the background, without changing the session or delaying its turn; `chi toolkit
  report` grades the suggestions against the tools each session then used.

### Fixed

- `chi sessions restart` on a stopped (SIGSTOPped, Ctrl-Z) worker refuses at once with its pid and `kill -CONT PID`,
  instead of ~70 s of silence before "didn't take the restart".
- `chi --remote NAME sessions restart` refusals keep their reasons (what the worker still has running) and name the
  remote `chi --remote NAME sessions stop` command.
- chi web's stream, and a remote terminal, say a running worker "didn't answer" instead of "no live worker".
- The model's hint about a same-named project's memory folder asks the user first instead of offering an `mv`.
- A participant's wait answers revoked (401) when their grant disappears mid-wait, not "chi web is stopping".
- A bad `web.start_dir` says it came from config.yml (not `--start-dir`), and a relative one resolves from home.
- A remote `chi note` whose reply has no status is a clear refusal instead of a crash.

Update with `chi update`, then restart `chi web` and the session workers (`chi sessions restart`).

## [0.121.1] - 2026-10-27

### Fixed

- `chi sessions restart` can recover an unreachable, secret-refusing, newer-protocol or stuck-start worker without a
  stop marker, but refuses when disk shows a running turn, pending question, queued input or running background task.
- chi web now opens a session stream before answering: a missing, leaving or unreachable worker gets 503, a Bridge
  refusal gets 502 instead of an empty 200 or SSE frame, and the opened socket closes when the stream ends. Remote
  stream retries distinguish 503 from a 502 `bridge_secret`, and `/stats` reports secret refusals consistently.
- A plugin's `ctx.sessions.fork` reports a child chi won't start as `Samagotchi::Plugin::Sessions::Error` with chi's
  own reason (the session's model is gone from the config, or its toolkit is a `toolkit.kits` kit with an invalid
  `groups:`) instead of handing the bundle the raw `Toolkit::Refused` or `ModelProfile::MissingModel`.
- A `toolkit.kits` kit whose `groups:` isn't a name or a list (a map such as `{chrome: true}`) no longer loads
  silently with its base's groups: chi, `chi send --new`, chi web and `delegate` refuse a new session on it, naming
  the kit and the reason, and a session already saved on it reaches no tool-index group until config.yml is fixed.
- A worker's liveness is one rule everywhere, the owner lock plus the sidecar's pid, with no port probe: after a
  `kill -9` whose port another session's Bridge took, `chi send`, `--attach` and chi web no longer take the dead
  worker for live (they wake a new one). A worker on a newer sidecar protocol is not driven by an older chi: a wake
  answers 409 `worker_newer`.
- System 1 no longer auto-allows a command that changes chi's own config through a spelling its check missed
  (`$XDG_CONFIG_HOME/samagotchi/config.yml`, `$HOME/.config/…`, `memories/../config.yml`, `cd ~/.config && …`): it
  refuses by the same test that makes an ask the user's alone, so such a call goes to the user. Memory files still
  can be auto-allowed.
- `chi guardrails replay` no longer judges an ask again that System 1 already judged live (audit or on mode), which
  counted each such decision twice and let a rule pass `min_record` early: a live label now carries the card's
  `question_id`, and a live line without one is matched by its session and call digest.
- Stopping a turn while System 1 judges one of its approvals no longer opens an approval card for the stopped turn
  (nor logs the cancel as a failed judgment): the call is denied with "The turn was stopped".
- A participant no longer reads a one-time link code (`chc_…`, as in an invite link a reply quotes) or a Bridge's
  `X-Chi-Bridge` secret: both are redacted like `chp_` tokens.
- An agent participant's `chi --remote … send --wait` goes on after chi web restarts: chi web reads whose turn it is
  from the claimed input file, the last turn or the refused turn's record, not only its memory (it answered 403).
- chi web's participants routes (list, invite, revoke, cap) answer a grants store chi can't write (unreadable, or a
  newer chi's) with 409 `grants_unwritable` and the store's own message, not a 500 with a backtrace on every refresh.
- A participant name or an annotate preset holding `\&`, `` \` `` or `\'` no longer breaks chi web's page: it was read
  as a backreference when the page's attributes went in.
- One push subscription with a `p256dh` key off the P-256 curve no longer stops every push: chi web refuses such a
  subscribe (400 `invalid_subscription`), and one already on disk fails that device alone, so the other devices still
  get the push, `POST /api/push/test` answers that device as failed instead of a 500, and `chi web push test` prints
  its failure instead of a backtrace.
- The notifications sheet's switches always show what chi web has: "this device" no longer stays on after iOS's
  Don't Allow, nor "Long turns done" moved after its change failed.
- Turning push off on a flaky connection no longer drops this phone's subscription while chi web keeps the device:
  chi web is told first, and a failure leaves the bell on with the error. The Home Screen app whose first `GET
  /api/push` failed (chi web restarting, a phone just woken) tries again when it comes back to the front instead of
  staying in tab mode until a reload.
- `chi --help` lists `chi guardrails replay` (seeding System 1's record), the one subcommand it left out.
- The participants panel's Cap form no longer sets a $0 cap when its field is cleared, nor sends a negative or
  over-$1000 one: it refuses as the Invite's cap field does ("A cap is dollars, 0 to 1000.").
- A double tap on the web's Stop no longer asks twice (two confirms, or two stops): a second Stop of the same session
  while the first one asks the worker what still runs, or stops it, does nothing.
- A participant's comment box keeps what they typed while their last comment was on its way (it was cleared when the
  comment was accepted), and an error under the box (a refusal, "Images can't go in a review comment yet") goes at
  their next edit or send instead of staying until a comment went through.
- An invite whose participants panel closed before chi web answered no longer loses its one-time link (the grant was
  made, so the owner had to revoke and invite again): a sticky toast names it with Copy link.
- A participant's thread no longer jumps when a read fails and again when it recovers: "Can't reach the session —
  retrying…" (and "This session is gone.") shows over the thread's top instead of as a new row in the header.
- A participant's wait on a turn whose worker died in it is no longer refused (403) after chi web restarts: the turn's
  canceled (`worker_stopped`) record keeps whose turn it was.
- claude-peer (0.4.5): `pair` run as `bash pair` or by zsh no longer refuses every call with its usage (only `sh
  pair` kept the id and the `--inbox-socket` path), and a carriage return or another control character in what it
  pushes (the cwd) is escaped, so chi's JSON read no longer refuses the push.
- codex-peer (0.3.4): a carriage return or another control character in what `pair` pushes (the cwd) is escaped, as
  claude-peer's is, so chi's JSON read no longer refuses the push.
- A toolkit's `groups:` match source groups in any case and with `{a,b}` braces, as the guardrails rules' `models:`
  do (`groups: [Chrome]` missed `chrome`), and a config kit's `groups:` that isn't a name or a list (a map) is refused
  with a line, the kit loading without it, instead of matching its stringified pairs.
- A plugin's `chi.toolkit(groups:)` that isn't a name, a list or `:all` (a map) is a load error ("toolkit NAME: groups
  must be a list of group names or globs"), as a config kit's is refused, instead of matching its stringified pairs.
- `chi bundle check`'s `requires-chi-floor` sees a keyword added later: `chi.toolkit(prompt:)` (0.72.0),
  `chi.toolkit(groups:)` (0.121.0), `ctx.ask_model(model:)` (0.80.0) and `ctx.sessions.send(delivery:)` (0.64.0).
- A remote `chi share` (or `share ls`/`cap`/`revoke`) whose chi web can't read its grants store prints the store's own
  line, as a local one does, instead of "… answered 409 grants_unwritable: …".
- `chi web push test`'s line for a push that failed before the push service answered reads "failed (12 ms)", not
  "failed  (12 ms)".

Update with `chi update` (claude-peer 0.4.5, codex-peer 0.3.4, github-pr 0.5.1), then restart `chi web` and
`chi sessions restart` the running sessions.

## [0.121.0] - 2026-10-26

### Added

- Toolkit kits pick the MCP servers their sessions reach: `groups: [chrome]` in `toolkit.kits` (names or globs; no
  key = the base's; the built-ins reach every server, `review` none). `/toolkit` switches them from the next turn
  (asking first: the cached prompt changes). A call into a server the kit doesn't reach is refused without starting
  it, naming a kit that reaches it; its deferred stub says why, `/mcp` marks such servers, and the web's toolkit chip
  lists a restricted kit's servers. Kits without `groups:` send the same request as before.

### Changed

- `ask_user_question`'s description asks the model, when it recommends one option, to put it first and end its
  label with " (Recommended)" (eval 0005: Flash Next and DeepSeek v4.1-flash mark it 5/5 on a decision question,
  0/5 before; an answer comes back with the suffix, so `chi answer --option` takes that exact label or the number).
- The recommended option shows as such: chi web's question card marks its row in the accent colour with a small
  "recommended" tag (the label shown, and the answered line, without the suffix; nothing is pre-checked), and the
  terminal's question paints its row bold. Approval and step-limit cards are unchanged.
- chi web's select boxes have one shape in every dialog: the Invite panel's person/agent and Expires now match the
  text fields beside them (flat box, same height and corners, one thin caret), as the Thinking and LLM context
  dialogs' selects already did, in place of the browser's own pill.

### Fixed

- claude-peer (0.4.4): `pair --inbox-socket PATH` says the remote socket is forwarded to this Claude's socket, not
  from it (`ssh -R`).
- An ended participant link forgets its comment history even when its first review read is refused.
- The participant review status stays idle when a live snapshot has no current turn and its status is stale.
- The participant usage row no longer says "0 queued" when no worker is running.
- The participant usage row counts link time down and shows its end while the page stays open.

Update with `chi update` (the mcp bundle 0.7.2, claude-peer 0.4.4, the dev profile 0.7.3).

## [0.120.0] - 2026-10-26

### Added

- `chi web --start-dir DIR` and `web.start_dir`: the folder chi web starts in, in place of the one you run it in
  (`~` and a relative path work; one that isn't a folder stops it, exit 1). Its page opens on that folder's project,
  and a new session from the all view starts there. A chi web already running in another folder keeps it and the
  second one says so: restart it to change it.
- Annotate on the participant page: selecting text in the Plan (the review's files) or the thread offers your
  `web.annotate_presets` and quotes the selection into the comment box (`From <path>:` / `From <name>'s comment:`),
  as on your own page.
- The participant page's comment box is the owner's composer: it grows with the text, its grip resizes or folds it
  (Annotate and typing open it again), it stays one row on a phone, and ↑/↓ recall the participant's own earlier
  comments from that browser (kept per review link, never your prompt history). No `/` list, delivery choices or
  images there yet; every comment is still a queued review turn. Your participant view has no comment box.
- The participant page shows the participant their own usage in one line under the comment box: what their
  comments have cost you of their cap (a running turn's too), their queued comments of their queue limit, when their
  link ends, and the session's model. Never another participant's spend, yours or the session's. It sits on a
  per-link exposure level (`own`, the only one so far), so a later tier can show more.
- Review links bound to one account: `chi share ID --name NAME --identity EMAIL` (and the Invite dialog's email field,
  behind an auth proxy that names the signed-in user: `web.public_url` with `web.proxy.identity_header`, or
  `chi web --tunnel tailscale`) makes a link that opens only through that proxy, signed in as EMAIL. A forwarded
  link opens for nobody else, and on the LAN or this machine for nobody. `--identity` without such a proxy is refused
  (the link could never open), and `chi share` warns when a link could be bound and isn't. `chi share ls` shows
  `alex@corp · bound`. Through `chi --remote`, `--identity` needs that chi web to be this version or newer (an older
  one would ignore it and make a link anyone could open).
- chi web trusts proxy headers (`X-Forwarded-*`, the identity header, the public Host) only from this machine
  (a loopback peer): the proxy must run where chi web runs. With `web.host: lan` and `web.public_url` together, a LAN
  device sending those headers is a LAN request, never one through the proxy. An identity header that isn't ASCII is
  refused.
- A bound link opened by another account, or not through the proxy, is refused with its own words (401
  `token_bound`: "this review link is for another account …", on the page too), and the refusal goes into the
  session's participants audit naming who tried. Its one-time code stays usable: the person it was sent to can still
  open it. Behind a proxy the audit's new-peer lines are per signed-in identity (every peer there is 127.0.0.1).

### Changed

- chi web's bare page (`/`: the LAN link and its QR code, the Home Screen app) opens on the project chi web starts in,
  as its printed link already did; outside a repo it shows every session as before. Every project's sessions are now
  `/?scope=all` (the header's `all`), and `chi web --scope=all` (or a `chi web` run outside a repo) prints that link.
- A pushed notification opens its session in that session's own project (the all view for a session outside a repo),
  not the project the app shows. The Home Screen app's notifications and badge still cover every project: on a
  project's page it tidies them from every session's events, where before a project's page (`?dir=`) left them as
  they were.
- The participants' grants store (`web-grants/grants.json`) carries a version: 2 once a grant is bound to an identity.
  chi keeps a grant's fields it doesn't know when it rewrites the store, and never writes over a store a newer chi
  wrote (its links still work; invite, cap and revoke say to update chi). A chi from before this one doesn't check.

### Fixed

- chi web's stage: on a phone its height follows the whole bottom dock (an info bar that wraps late after a reload
  no longer leaves it too tall), and the keyboard opening during a smooth scroll no longer leaves a question card
  out of sight.

### Security

- A session's worker answers only chi's own clients on its machine: its Bridge makes a random secret, written to the
  session's `bridge.json` (readable by you only), and refuses every request that doesn't name it (403
  `bridge_secret`). A proxy or tunnel that forwards every local port, or another account on the machine, reaches the
  port but no longer a session. **After updating chi, restart chi web, re-attach terminals** (`chi --attach ID`) **and
  restart older session workers** (`chi sessions restart ID...`): a chi web, attached terminal or session worker from
  before the update sends no secret, and a worker the new chi starts (a delegate child too) refuses it with a message
  saying so. Workers started before the update ask for no secret and answer both until they restart.

## [0.119.0] - 2026-10-26

### Added

- claude-peer (0.4.3): `pair --inbox-socket PATH` pairs both ways with chi on
  another machine through an `ssh -R` forward of Claude's socket
  ([docs/plugins.md](docs/plugins.md)); docs/cli.md: remote sessions through an
  SSH tunnel. Update with `chi update`.

## [0.118.0] - 2026-10-26

### Changed

- chi's icon (the browser tab and the Home Screen app) is flat: a system-blue χ on a graphite tile, no gradient. On a
  phone, remove the Home Screen app and add it again to see it: iOS keeps the old icon.
- chi web's blues match the icon: links, the active card and the Send button use Apple's system blue in both themes,
  and the page background keeps only its faint blue glow (the purple one is gone).

### Fixed

- chi web's session bar stops squeezing its meta row into a narrow column in a small window: the bar's own actions
  (continue, archive, stop session, delete) take a line of their own when they cannot sit beside the row, the folder
  takes at most a third of it and a chip at most 30% (cut with "…", the full text in the tooltip), so a session with a
  long model name and a long folder reads two lines at 760 px instead of five. Phones (≤ 600 px) scroll the row as
  before.

Update with `chi update` (the system bundle 0.118.0), then restart `chi web`.

## [0.117.0] - 2026-10-26

### Added

- `/exit` in an attached terminal **asks what to do with what still runs** when only things you can stop keep the
  worker up (reminders, a watched background task, a delegate with a live worker): keep running in the background,
  stop them and exit, or go back. Anything else that holds the worker (a running turn, queued prompts, another UI)
  still refuses as before, and a delegate never holds the idle exit. See [cli.md](docs/cli.md#sharing-a-session).
- The web's `stop session` asks the same first: a sheet (a bottom sheet on a phone) counts what still runs and offers
  **Stop all**, **Stop session only** (the stop as it was: background tasks and delegates keep running) or
  **Cancel**; with nothing to stop it is one tap as before. See [Sessions](docs/sessions.md).

### Fixed

- An unquoted `on`/`off` in `config.yml` now means that word for a setting that takes it
  (`guardrails.system_one.mode: on`, `session.task_wakes: off`) instead of silently falling back to the default
  (YAML 1.1 reads them as booleans). See [Configuration](docs/configuration.md).
- chi web's composer grip keeps the message box inside the window it is shown in: a height saved in a bigger window
  is held to half of a smaller one (a rotated phone, a resized window) and comes back whole when the room is back.

Update with `chi update` (the system bundle 0.117.0), then restart `chi web`.

## [0.116.0] - 2026-10-25

### Added

- System 1's judgment now sees more of the ask it is given: its state carries up to five of the user's **earlier
  answered asks** that look like this one (`SystemOne::Similar` — same rule and repository first, then the same rule,
  then the ask whose logged call shares the most words with this one, ties newest first), and a `memory_write` ask
  names the entry and its scope instead of only a path, with that entry's index description for a removal — the
  `memory-remove` ask was scoring flat because the judge could not tell which memory was going. The judgments log is
  read once per ask, shared by the examples and the record gate. See
  [Guardrails](docs/guardrails.md#system-1-experimental).
- `/guardrails wrong [N]` appends a `should_have_asked` label to this session's Nth newest unlabelled
  System 1 auto-allow (default 1), so its rule asks again until its record is rebuilt.
- `/guardrails` shows this session's recent System 1 auto-allows and each rule's record summary when System 1
  is enabled or has judgments.
- chi web's owner can flag an auto-allowed tool row as **should have asked**; the worker appends the label only
  for a judgment belonging to that session, and participants cannot reach the route; a flagged row stays marked
  after a reload.
- System 1's auto-allowed calls are marked on their tool row in the terminal (` · auto-allowed (System 1, p=0.97)`) and
  the web (an `auto-allowed · System 1` label, its rule and p on hover).
- **System 1 (experimental)**: `Samagotchi::SystemOne` talks the TypeSafe judgment API (`POST <host>/v1/systemone`) for
  the questions a guardrail ask would ask, with the new `guardrails.system_one.*` settings (`mode`, `host`, `model`,
  `rules`, `threshold`, `min_record`, `timeout_ms`) and `script/system-one-probe HOST [MODEL]`, which prints each
  question's probability and latency. In `audit` mode every approval a user is about to see is now judged
  first and written, with the answer they gave, to `guardrails/judgments.jsonl` beside the approvals store. See
  [Guardrails](docs/guardrails.md#system-1-experimental).
- `chi guardrails replay [--dry-run] [--threshold T] [--model M]` runs System 1 over the approvals this machine's
  sessions already answered — read from their `cards.json` sidecars — and writes each judgment and the user's answer
  to `guardrails/judgments.jsonl`, so a rule's record starts with the asks the user really decided on. It prints a
  per-rule table (asks, allowed, denied, auto at the threshold, false allows, no judgment) and skips unanswered
  asks, relay cards and question ids a previous replay logged; a parent agent's answer is not the user's, so only
  its deny is replayed, and only where the parent could have allowed. Exits 2 when `guardrails.system_one.mode`
  is off or no host is set. See [Guardrails](docs/guardrails.md#seeding-the-record-chi-guardrails-replay).
- **System 1 `on` mode answers for the user**: an ask is allowed once, without a question, when its rule is in
  `guardrails.system_one.rules`, the judgment's probability is at `guardrails.system_one.threshold` (0.8 now, was
  0.95), and that rule's record is clean — `guardrails.system_one.min_record` (5) asks at the threshold the user
  allowed, and no false allow among its last 20 labelled asks. Calls that write chi's own config.yml, hooks,
  installed bundles or the guardrails store are never auto-allowed, nor `chi-answer-piped`, `chi-answer-http` or
  `chi-broadcast`; memory files are fair game. Nothing is stored in `approvals.json`, no card is opened and no
  notification is sent, so the auto-allowed tool row is its only trace. See
  [Guardrails](docs/guardrails.md#answering-for-the-user-on-mode).

### Changed

- chi web's composer grip hides the message box with a click as well as a drag: a click on the expanded grip folds it
  250 ms after the press, so a second click inside that window is a double-click and resets the height instead (a
  drag, Enter or Space still act at once). A fold no longer forgets the height the grip set (`chi_composer_floor`):
  the box opens again at the height it had, and only a double-click forgets it. See [Sessions](docs/sessions.md).
- chi's icon (the browser tab and the Home Screen app) is a deeper blue to purple, so the white χ stands out on any
  wallpaper. On a phone, remove the Home Screen app and add it again to see it: iOS keeps the old icon.

## [0.115.0] - 2026-10-25

### Changed

- chi web's notifications — the browser's own and the phone's push — name a session just as its card does: with no
  title, the recap's first sentence now comes after the auto title and before the first message, instead of jumping
  straight to the first message.
- chi web on a touch screen: the Annotate bar docks just above the composer instead of under the selection, where iOS's
  own selection menu (Copy, Look Up…) was drawn over it; its pills are larger to tap and wrap to a second row.

### Fixed

- `/title` with no argument now says what the session's card shows: the auto title its recap saved (even when this
  session's recap is off), or the recap's first sentence when the recap has no title. Both said "shows the first
  message".

Update with `chi update` (the system bundle 0.115.0), then restart `chi web`.

## [0.114.0] - 2026-10-25

### Added

- Auto titles: the idle recap also writes a 2-6 word title for the session, in the same request, and a session
  without a `/title` is named by it on the web's cards, top bar, tab and notifications and in `chi sessions list`
  (json: `auto_title`). Later recaps keep it unless the focus moved; a hand title always wins.
- chi web tells you Markdown rendering exists: while `web.markdown` is off, a session shows a one-line tip (restart
  chi web with `--web-markdown`, or `web.markdown: true` in config.yml; plus `gem install commonmarker` when the gem
  is missing). Its × hides it for that browser.
- `chi bootstrap` on a terminal asks "Render answers as Markdown in chi web? [Y/n]": yes installs the commonmarker
  gem when it is missing and writes `web: markdown: true` into config.yml, its comments kept; a failed install says
  why in one line and writes nothing. Without a terminal, a new config's next steps name `chi web --web-markdown`.

### Fixed

- chi web's all sessions list: once it held more cards than fit, every card was cut to 72px whatever it held, so a
  two-line title's meta row ran over the card's border and a parent's "▸ N delegates" chip was drawn under the next
  card, out of reach.

Update with `chi update` (the system bundle 0.114.0), then restart `chi web`.

## [0.113.0] - 2026-10-25

### Added

- chi web: in the phone's Home Screen app the bell opens a notifications sheet: this device's switch, then every
  device chi web pushes to with its last delivery, a "Long turns done" switch each and Remove; devices from an
  earlier address are one line.
- `chi web push ls|rm ID|test [ID]`: list the phones chi web pushes to, remove one, or send a test notification,
  from the terminal (chi web need not run; never prints a push address or keys).

### Fixed

- chi web behind an auth proxy: a browser on this machine opening `127.0.0.1:<port>` got the token page with a paste
  box that cannot work there (loopback takes the token as `Authorization: Bearer` only, so no cookie is traded); the
  401 page now says chi web opens at its public address and links it, and the API's 401 detail says the same.
- `chi web --tunnel tailscale`: a Ctrl-C while it turned Tailscale Serve on left port 443 forwarding to chi web's port
  after it exited, and a second Ctrl-C during the teardown could cut it short with 443 still on: both now wait for the
  command and turn 443 off.
- `chi web --tunnel tailscale` turns Tailscale Serve on only once chi web has bound its port: a program that took the
  port between the free-port check and the bind was reachable from the tailnet until chi web gave up.

Update with `chi update` (the system bundle 0.113.0), then restart `chi web`.

## [0.112.0] - 2026-10-25

### Added

- chi web: the phone's push notifications now come for everything the tab notifies for: a step-limit question, a card
  that asks (check-in's Nudge / Keep going / Stop) and a failed turn, beside approvals and questions. Done turns are
  off by default, per device (the switch comes with the devices list).
- chi web: no push while a chi web page is in front and was touched in the last 2 minutes (you are looking); at most
  30 pushes an hour; a busy push service is tried once more; an approval asked while chi web was restarting is pushed
  once when it starts.

### Changed

- chi web: an untitled session's card, top bar and browser tab read its recap's first sentence (what the session is
  doing) instead of its first message, so long-lived sessions started the same way no longer look alike; the card
  then leaves out its recap line, and a session with no recap yet still reads its first message.

### Fixed

- chi web: tapping the composer (or any other text field) on an iPhone or iPad no longer zooms the page in. Text
  fields are 16px on phones and touch devices, the size under which iOS Safari zooms on focus (and the Home Screen
  app never zooms back); a mouse desktop keeps its sizes.
- chi web: the sessions list's cards on an iPhone show their whole preview, title and recap again instead of cutting
  them through the middle.

Update with `chi update` (the system bundle 0.112.0), then restart `chi web`.

## [0.111.1] - 2026-10-25

### Fixed

- `chi --remote NAME send --wait` with no message (and one whose message merged into the running turn) ends
  `canceled` (`worker_stopped`) when that turn's worker dies and the next worker settles it between two of chi web's
  30 s wait slices, as it does on this machine, instead of waiting until `--timeout`.
- chi web: turning the phone's bell off and on again now replaces a subscription iOS dropped silently, instead of
  keeping the dead one in `subscriptions.json`.
- chi web: a Home Screen app left open for days picks up a newer service worker (after `chi update`) when it comes
  back to the front.

Update with `chi update` (the system bundle 0.111.1), then restart `chi web`.

## [0.111.0] - 2026-10-24

### Added

- chi web: push notifications to a phone's Home Screen app (approvals and questions) over an https public URL
  (`chi web --tunnel tailscale`): add chi web to the Home Screen, tap the bell. An answered question's notification goes
  when the app opens (every push shows one: iOS drops an app that pushes silently). New settings `web.push.enabled` (default on) and `web.push.contact`. See
  docs/configuration.md (Phone notifications).

### Fixed

- `chi send --new --wait` now knows the id of the turn the new session's first prompt runs, so a `--timeout` or
  Ctrl-C there says `still running: chi send --wait --turn <T> <ID>` instead of the vaguer "waits again", and
  `chi send --wait --turn <T> <ID>` gets that turn's reply (`--format json` carries its `turn_id`). chi web's
  create answers the first turn's id as `first_turn_id`, so the same holds for `chi --remote … send --new --wait`.
- Web: a session's stream dropping mid-turn (a phone briefly offline) no longer shows "canceled (worker exited)"
  while the worker runs on; the page re-reads first and shows it only when no worker took the turn. A re-read that
  fails (the network still down) is retried with a backoff, and a stage that lets go of a turn clears its status row
  and chip, so it no longer reads "thinking · step 1" for a turn it stopped following.

Update with `chi update` (the system bundle 0.111.0), then restart `chi web`.

## [0.110.0] - 2026-10-24

### Added

- Experimental: `chi web --tunnel tailscale`: chi web on your phone anywhere on your tailnet over https (Tailscale
  Serve on this machine's `ts.net` name, never Funnel), with your Tailscale login as the owner (or
  `web.proxy.owner`), for this run only (nothing written to config.yml). It checks Tailscale, the certificate and
  what Serve already has on port 443 before it changes anything, adopts a serve left by an earlier run, refuses
  anything else on 443, prints the owner link's QR code, warns when Tailnet Lock is off, and turns the serve off on
  exit (only while 443 still serves exactly what it set). The proxied start line (`web.public_url`) also shows its
  link's QR code at a terminal now. See docs/configuration.md (Tailscale Serve).
- Sessions record when each message happened: prompts, lines merged into a turn, reminders, notes and the model's
  replies carry `at` in the session file (never sent to the model); plugins see it in `ctx.messages`.
- Reminders tell the model the local time they came due (`[SYSTEM: REMINDERS DUE 2026-10-24 14:32 local]`), so it
  can reason about how long ago something happened.
- Terminal (attached and the REPL): a dim `── 14:32 · 47 min later ──` divider before what comes after 10 minutes
  or more of quiet, a `── last activity 14:32 · 47 min ago ──` line when attaching after such a gap, and the recap's
  time in its head (`recap 14:32>`). See docs/cli.md (Time gaps).
- Web: a dim `── 14:32 · 47 min later ──` line in the history where 10 minutes or more of quiet passed between
  turns, notes or reminders (live and after a reload, the participant's review page too), each prompt, answer and
  note's full time on hover, and the recap's time in its label (`recap · 14:32`).

### Fixed

- `chi send --wait` with no message on a running turn that has no turn id (a session's first prompt, a reminder
  turn), and a `chi send --wait -m` whose message merged into the running turn, end `canceled` (`worker_stopped`)
  when that turn's worker dies and the next worker settles it, instead of waiting until `--timeout`.
- Attached TUI: joining an older session (one with no saved record of the call) shows a call the guardrails denied
  as `blocked`, not `error`.

Update with `chi update` (the system bundle 0.110.0), then restart `chi web`.

## [0.109.0] - 2026-10-24

### Added

- Experimental: `chi web` behind an auth proxy (oauth2-proxy, nginx `auth_request`, Caddy `forward_auth`, Cloudflare
  Access, Tailscale Serve, or a plain TLS proxy). `web.public_url` (an https origin) makes every request need the
  access token, this machine's too; `web.proxy.identity_header` + `web.proxy.owner` also check the signed-in email
  the proxy sends (owner = that identity AND the token; a repeated, comma, empty or underscore-twin header is
  refused). Through the proxy the cookie is `__Host-chi_token` (Secure), a `?token=` page isn't traded (the paste box's
  redirect is absolute from `web.public_url`), links (the start line, the web's and `chi share`'s invites) are `https://…/#code=…` with a
  one-time code, never a token, and on this machine a request takes the token as `Authorization: Bearer` only. See
  docs/configuration.md (Behind an auth proxy).
- Experimental, with `web.public_url`: a link's `#code=` is traded for the cookie by the page (`POST /api/token`;
  a page that already has a session asks first), and the 401 page's paste box posts the token, never puts it in the
  URL; the page notices a lost sign-in (the proxy's session or chi's token ended:
  a 401, a redirect to the sign-in page, the session list's stream giving up) and reloads once, then says "Signed out"
  with Reload instead of going quietly stale. The page's API calls ask for JSON (`Accept: application/json`).

### Changed

- chi web's HTML answers can't be framed by another page (`X-Frame-Options: DENY`, `frame-ancestors 'none'`), and a
  frame/embed/object load from another origin is refused (403 `framed`).
- A session's Bridge refuses any request that came through a proxy (`X-Forwarded-*`, `Forwarded`, `X-Real-IP`,
  `X-Auth-Request-*` and the like, underscore twins too: 403 `proxied`): an auth proxy that forwards every local port
  and adds such a header no longer reaches a worker's unauthenticated Bridge (a forward that adds none still does).
  chi's own clients never send these headers. A worker's `bridge.json` is now 0600.
- `chi share`'s LAN link names the LAN address the running chi web reports only if it is one of this machine's own
  addresses; else the link names 127.0.0.1 (whatever answers on chi web's port may be another user's listener).

Update with `chi update` (the system bundle 0.109.0), then restart `chi web`.

## [0.108.0] - 2026-10-24

### Added

- A project's memories copied from another machine or path (their folder keyed by the old path's hash) are no
  longer missing without a word: when this project's folder is missing or empty and one of the same name with
  another hash exists, chi warns at session start (`memory>`) and under a project `memory_read` miss, naming both
  folders and the `mv` that fixes it. See docs/memory.md (Moving memories to another machine).

### Changed

- `chi send --wait` and `chi answer` left with the turn still running (`--timeout`, Ctrl-C) offer the command that waits
  again: `chi send --wait --turn T ID`, or `chi send --wait ID` when the turn's id isn't known (with the attach that
  shows it); under `--remote NAME` both carry it.
- `chi send --wait` into a running turn is refused with what to do next: `--queue` runs the message after it,
  `chi send --wait ID` waits for it, `chi --attach ID` shows it (under `--remote NAME` the attach, no longer "open it
  in chi web").

### Fixed

- `chi -p … --non-interactive` prints the load warnings (a guardrail or plugin that failed to load, the orphaned
  project memory folder) on stderr as `<label>> …` lines; it used to drop them.
- cost-cap 0.2.3, work-cap 0.1.3: a session's state file that doesn't read (not JSON) no longer drops its `/cap` or
  `/workcap` cap silently: it is logged and you get one notice naming the file and the cap used instead (the
  config's), and the next `/cap`, `/workcap` or Continue that writes over it says so instead of replacing it silently.
- `chi send --wait -m` to an idle session (and `--new --wait`) waits for its message's own turn: a worker that dies
  in that turn ends the wait `canceled` (`worker_stopped`) once the next worker settles it, instead of sitting to
  the timeout; the `turn_id` it reports was already that turn's.
- A `delegate` follow-up's wait (or delegate report) to an idle child no longer takes the child's previous turn's
  reply for its own when it looks just as the follow-up's own turn starts.
- A scheduled job that dies of an error outside Ruby's StandardError (a stack overflow, a job calling `exit`) no
  longer cuts chi's shutdown short: the rest of it (plugin tasks, MCP servers) still stops.

Update with `chi update` (the system bundle 0.108.0, the cost-cap bundle 0.2.3, the work-cap bundle 0.1.3), then restart `chi web`.

## [0.107.0] - 2026-10-24

### Added

- Review sessions for participants (experimental). `chi review docs/plan.md …` starts a session made to be shared:
  its subjects are project files (a secret such as `.env` or a key, a file outside the project or chi's own is
  refused with one message), it starts idle, and it prints the `chi share` line to invite someone. `chi review --from
  ID` starts a review of a working session from its recap, never its transcript; that session keeps running,
  unarchived. Both work with `chi --remote NAME` (`--dir` there). On the web, the start page's `review…` chip takes
  the files, and the participants panel's **Start a review of it** starts a review of the session. Sharing a session that isn't a review
  session still works, with a warning naming how many tool outputs its history holds (`chi share`, the Invite
  dialog). Participants read the subjects as the **Plan**: rendered beside the thread on a wide screen, a Plan |
  Thread toggle on a phone, checked again on every read and redacted. Under each participant's review turn the owner
  gets **Apply**: it puts an owner's turn in the composer, not sent, that quotes the proposal line by line, so the
  participant's words never reach the model as the owner's instruction; sent while a turn runs, it queues as the
  owner's own turn (the delivery line says so; during the owner's own turn Esc steers it in instead), never merged into the running one. Plugins get `ctx.sessions.review(subjects:,
  seed:)`. The coordinator bundle (0.6.0) adds an experimental sprint review: `/coordinate review [handoff]` opens a
  review of the coordinator session seeded with its handoff, where a participant's new context gets a hand-off diff
  and the owner's Apply updates the handoff. See [docs/cli.md](docs/cli.md#review-sessions) and
  [docs/sessions.md](docs/sessions.md#review-sessions).

### Changed

- `chi`'s run flags take their whole name only, as the subcommands' flags always have: an abbreviation such as
  `--verb` or `--mem x` is now an invalid option (exit 1) instead of `--verbose` / `--memory x`. Under `chi --remote`,
  an abbreviated local-only flag could slip past the "runs on this machine only" check and be dropped silently.

### Fixed

- The owner's Continue on the step-limit offer of a participant whose turn is refused since (revoked, expired, at
  their cap) ends the offer as a Stop does, with a notice: no "resumed" for a turn that never runs, and idle exit,
  `/exit` and that participant's queued turns no longer wait on an offer nobody can answer.
- A participant's queued turn the worker refuses (revoked, expired, at their cap) ends their `chi send --wait` (and
  chi web's participant wait) at once: status `refused`, exit 1, `cancel_reason` `revoked` or `cap_reached`, instead
  of waiting to the timeout (none by default).
- The owner's input while a participant's review turn runs queues as the owner's own turn after it, from every
  client (the web, the attached TUI, `chi send` without `--queue`), never steered or cut into their read-only turn;
  each says it was queued (the web's delivery line, the TUI's note, `chi send`'s line), and `chi send --wait` waits
  for that turn's own answer.
- Participants: an agent participant's `chi send --wait` no longer reads its reply unfiltered: the reply is
  redacted as the page shows it (secret shapes, the owner's token, host paths, no thinking or tool calls), and a
  failed turn says "this turn failed: the session's owner can see why", never the error's own words.
- Participants: a secret on a long streamed line (`password: …`, an `Authorization:` header, an `sk-…` key, a
  private key's BEGIN line) is no longer sent unredacted when the participant's stream cuts the line at 400
  characters; a line with no space for 1600 characters ends in `[redacted]`. A private key block that begins on the
  line where another one ends is withheld too.
- Participants: a participant's link opened on chi web's own machine (or `chi share` on a chi web not on the LAN,
  whose link opens on that machine only) is the participant, no longer the owner: a `chp_` token is the participant's
  from any peer, an ended one is refused, and the owner's browser that opened a participant link is the owner's again
  once that link ends.
- Participants: each refusal has one wording wherever it is met: a participant's `chi --remote` refused an
  owner's command says "a participant can't do that: only the session's owner can", as chi web does, and an ended
  link's page says whether it was revoked or expired.
- Participants: chi web and `chi share` revoking (inviting, changing a cap) at the same moment can no longer leave
  `participants.json` reading a revoked participant as active, so the worker refuses their queued turns: the file
  is written under the grants store's lock.
- Participants: a grants store (`web-grants/grants.json`) that doesn't read is no longer overwritten by the next
  invite, which kept only the new grant and dropped every other link's; `chi share` (exit 1) and chi web refuse invite,
  ls, cap and revoke with one line naming the file, and a grant row without its digest or expiry no longer
  makes every participant request a 500.
- Participants: revoking a participant (or their link expiring) ends their `chi send --wait` already waiting at chi
  web, refused as their link's end, instead of handing them the reply that came within the next 30 s.
- Participants: an agent participant's `chi send --wait` no longer gets the owner's wait state from chi web (the
  owner's newest reply file, message count, pending question, running turn), only what waiting on its own turn needs.
- Participants: a reply that opens a private key block and never closes it is withheld to that turn's end, no
  longer hiding every later turn's reply from the participant's stream until they reload.
- Participants: two of a participant's turns sent at once while no worker runs the session can no longer both pass
  their queue limit.
- `chi --remote NAME` words a value the remote's chi web refuses (`sessions list --cwd rel/dir`, `note --source " "`)
  as one line naming the command, exit 2, instead of a Ruby backtrace; its other refusals are one line, exit 1.
- A remote whose address answers something other than HTTP (another server on that port, an SSH banner), or a
  request that can't be written in time, is the one "remote NAME (URL): …" failure line, exit 1 (`chi --remote`,
  `chi remote add`'s check; the attached TUI reads it as unreachable), instead of a Ruby backtrace.
- The attached TUI on a remote whose host went away (no answer at all, not a refused connection) gives up each
  stream reconnect after 5 s, so it ends within about two minutes instead of about seventeen.
- `chi --remote NAME context push` with a name that isn't a source's (`a/b`, `Bad Name`) gives the name rule, as
  it does locally, instead of "too old for this command … update chi there" or a URI error.
- A remote at an IPv6 address (`chi remote add box http://[::1]:4567`) connects: its commands and its attached
  TUI's stream used the bracketed host as a name to look up ("can't find host").
- Two `chi remote add` / `chi remote rm` at once keep each other's change: `remotes.yml` is rewritten under a lock.
- `chi --help` and `chi remote --help` list `review` (and `share`) among the commands `chi --remote NAME` runs, and
  `-p` says it stays in the session (the attached TUI by default, the REPL with `--no-shared`), not "in the REPL".
- The participant page sends a comment once: a second Enter (or Send) while it is being posted no longer sends it
  again as a second review turn.
- The participant page that can't reach chi web (a network blip, a 5xx) says "Can't reach the session — retrying…" and
  reads again with a backoff (3 s, doubling, at most 30 s), at open and after a turn boundary, instead of a blank or
  silently stale page; a comment that can't be sent says so and stays in the box.
- The participant page's live reply no longer loses the text that streams while the page re-reads the review (another
  participant's comment queuing mid-turn left a hole until the turn ended): it streams again from the re-read's
  cursor, and an older re-read answering last no longer overwrites a newer one.
- The participant page shows chi web's own words for a refused comment or take-back ("A participant can't do that:
  only the session's owner can.", too many turns, the spending cap) and for an ended link (revoked or expired),
  instead of its own second wording.
- The participant page keeps a tool list the reader opened or closed as they left it when the thread is read again or
  the reply streams, and no longer redraws the messages it already shows (a text selection in them stays).
- The participant page on a phone is the visible viewport's height (100dvh), so its composer sits above the browser's
  URL bar instead of under it.
- The participant page no longer adds the next turn's first words to the reply of the turn that just ended while it
  reads the review again (a queued turn starting): the live reply waits for the re-read, whose stream replays them.
- The web info bar's session clock, speed and ctx chips keep one width while a turn runs (tabular digits in a
  reserved width), and the speed and the clock show from the session's start as muted placeholders: a tick or the
  first generation's speed no longer widens the line and wraps a chip onto a new row.
- The participants panel drops an Invite, Cap or Revoke answered after it closed or another session opened: a
  one-time link no longer shows the next time a panel opens, under another session, and a failed list no longer
  keeps the previous session's working-session warning.
- The participants panel's **Start a review of it** closes the panel only once the review is made; a refusal stays in
  the open panel, said there, instead of the panel closing on a toast.
- The participants panel's Revoke asks first (`Revoke Alex's link? …`), as a delete does: it can't be undone, and on
  a phone's sheet it sat one tap away beside Cap.
- A participant's older prompt drawn before the participants list came (no name saved with it) no longer says
  "a participant" until the page is reloaded: its badge takes the name when the list comes.
- The start page's `review…` chip can name a file with a space in its path: in double quotes (`"docs/my plan.md"`);
  an unclosed quote is said in its form. A file Start refuses (a secret, outside the project) is said in that form,
  opened again at the files chosen, instead of a blocking alert.
- The participants panel no longer closes on its own Cap or Invite another (the button, redrawn away by its own
  click, read as a click outside the panel).

Update with `chi update` (the system bundle 0.107.0, the coordinator bundle 0.6.0, the dev profile 0.7.2), then restart `chi web`.

## [0.106.0] - 2026-10-23

### Added

- Participants (experimental) can now ask questions and comment: a participant's message through chi web is a
  review turn of its own, queued behind the running one, that the model answers read-only. It may read the session's
  project (never its secret files, `~/.ssh` or chi's own state and config) and project memories, and proposes
  changes as text for the owner to apply; writes, commands, fetches, notes, reminders, plugin and MCP tools are
  denied, never asked about, and every approval or question stays the owner's. A line starting `!` or `/` and images
  are refused. Each participant gets one running and 3 waiting turns (`web.participants.queue`) and a spending cap,
  `chi share --cap DOLLARS` (default $2, `web.participants.cap`); at the cap their next comment is refused and the
  owner gets a notice, and `chi share cap ID P DOLLARS` raises it. `/stats` shows each participant's spend, their
  turns and the side requests they caused. Hooks see `author:` on a participant's turn and plugins
  `ctx.turn_author`; a hook still runs with the owner's power. A participant now sees the conversation and comments
  from their page (desktop and phone): prompts and replies with who wrote each, one-line tool rows (the tool and a
  project file's path, never its arguments or output), the reply streaming in, their own queued comments (Take back),
  "waiting for the owner" while you answer a question, and every refusal in words. They never see tool output,
  thinking, approvals, questions, memories, notes, the working set, cost or host paths: one server-side filter covers
  their stream and reads, and redacts secret-shaped text as well. On your page, a participant's prompts carry their
  name, and the info bar's participants chip opens a panel to invite (a link to copy, share or scan), see each one's
  spend, turns and last visit, change a cap, revoke, and open the participant view: their page for this session, as
  they see it (an agent participant can wait on its turns' replies through chi web's API). The `review`
  toolkit is new and reserved: config's `toolkit.kits.review` is refused. A session whose worker predates this
  release takes no participant's turn until it is restarted. In the attached terminal a participant's message reads
  `Alex ▸ review> …`, a line says when someone is invited, revoked or expires, the status row counts them, and
  `/share` and `/participants` (list, revoke, cap) run `chi share` on the session there. See [docs/cli.md](docs/cli.md#participants) and
  [docs/guardrails.md](docs/guardrails.md#a-participants-review-boundary).

### Fixed

- Web, dark theme: the working set's rail (its rule and count), the list's header rows (`files · 2`) and its ops
  text and buttons (drop, pin, add) are easier to read.
- Web: `!rollback` (and a canceled continue) updates the working set at once; one that emptied it no longer leaves
  the dropped items in the rail and the list until the next turn.
- `chi share`'s link names the port the running chi web listens on (recorded in `$XDG_STATE_HOME/samagotchi/web.json`),
  not only config's `web.port`.
- A participant's `chi --remote NAME send -m` prints the review turn's id, and `send --wait -m` waits on it instead of
  being refused as busy; a participant's turn held for the owner reads `waiting_for_owner` (exit 3).
- `chi send --wait --format json`: a turn still running names the wait on its turn id.
- The attached terminal no longer announces your own `/share` or `/participants revoke` a second time.
- Web: the session bar's first line keeps one width through a turn: the status word takes the same room for idle and
  running, the working set's chip shows from the session's start (`set 0`), and every chip is one height. A short
  folder path no longer hops between the bar's rows mid-turn and moves the stage.

Update with `chi update`.

## [0.105.0] - 2026-10-23

### Changed

- Web: the stage view's **working set** is on by default (no longer experimental). Beside the running turn a rail
  shows the files, memories and URLs it brought into the model's context; each finished turn gets a footprint line;
  the session bar's `● set N` chip (in place of the mem chip) opens the session's list, where rows say whether the
  model still has them (stale, forgotten, dropped) and offer drop, pin, add and refresh. Turn it off with
  `web.working_set: false`, `chi web --no-web-working-set` or `?working_set=0` (the mem chip comes back). See
  [docs/cli.md](docs/cli.md#the-working-set).

### Fixed

- `chi --remote NAME sessions list` shows test sessions, marked `[test]`, as the local list does.
- The attached terminal echoes a command typed after `/unqueue`'s text (`fix it/unqueue`) as the command alone, not the
  whole line.
- Attaching to a session whose last turn was stopped or canceled shows the turn's canceled line, not the text it
  streamed before the stop as if it were the answer.

Update with `chi update`.

## [0.104.0] - 2026-10-23

### Added

- Remote attach: `chi --remote NAME --attach ID` (and `--resume ID`, `-p TEXT`, or `--dir DIR` for a new session
  there, that machine's absolute path) runs the attached TUI on another machine's session, through its chi web:
  the same lines and exit codes, every printed command spelled with `--remote NAME`, `@path` images from this
  machine, a "(reconnecting…)" / "(reconnected)" line for about a minute of reconnects, and the version line naming
  both machines. `--non-interactive`, `--verbose`, `--no-shared`, `--memory`, `--mute` and
  `--append-system-prompt` stay this machine's (exit 2). `--dir` without `--remote` exits 2. `/exit`,
  `/exit --delete`, `/archive`, `/stats` and `/recap` work through a remote as here, the status row counts the
  session's delegates there, and a join shows the steps' durations and a failed turn's line from that machine's
  saved records. See [docs/cli.md](docs/cli.md#remote-sessions).
- Participants (experimental: identity only, the review itself comes in a later release): `chi share ID --name NAME
  [--agent] [--expires 3d]` invites someone, or an agent, to review a session through chi web on the LAN with a link
  of their own, printed once with a QR code (chi keeps only a digest of its token). `chi share ls [ID]` lists
  participants and `chi share revoke ID [P] | --all` ends links; all three work through `--remote`. A link works for 7
  days (1 hour to 30 days), until it is revoked, or until the session is archived or deleted. For now it opens a page
  with the session's title and status; every other route answers it 403, and another session 404. chi web refuses to
  start when another user can read its grants store. Through `--remote`, a revoked, expired or participant's token
  gets its own message instead of "the token was refused". See [docs/cli.md](docs/cli.md#participants).
- The bundle test kit (experimental) waits with `wait_for(what) { … }`, which raises
  `Samagotchi::Testing::Waiting::TimedOut` naming what it waited for (and, with `seen:`, what it last saw), plus
  `join!` and `pop!` with the same message. Every helper deadline is multiplied by `SPEC_TIME_SCALE` (default 1).
  See [docs/plugins.md](docs/plugins.md#testing-a-bundle-experimental).

### Changed

- The bundle test kit's `wait_until!` is renamed `wait_for`, with no alias: a bundle spec that calls
  `wait_until!` changes the name (same arguments).

### Fixed

- `chi --attach ID` (and `--resume ID`, and `chi --remote NAME --attach ID`) right after `/exit`, while the leaving
  worker still writes its recap, waits for it with `(waiting for the session to finish its recap…)` (up to
  `recap.timeout` plus 5 s) and then attaches, instead of failing "did not start its Bridge in time". A Ctrl-C while
  an attach connects exits 130 without a backtrace.
- `/queue TEXT` (or `/cut TEXT`) with no turn running says `(nothing is running: sent now)` in the REPL and the
  attached terminal, instead of sending without a word.
- The ctx % no longer dips at the start of each turn on a chat host (`api: openai` / `anthropic`): the turn's first
  estimate, made before the host counts anything, left out the tool schemas; it now uses the last count's chars per
  token.
- Attached terminal: a command typed right after the text `/unqueue` put back in the input (`/unqueue` again,
  `/queue TEXT`) runs as the command, with the text kept in the input, instead of going out joined to the text as
  one prompt.
- `chi --remote NAME sessions stop` waits up to 10 s there for the worker to let go, as `chi sessions stop` does
  here (chi web waited 2 s, so a slow worker read "still shutting down" more often); the page's Stop still waits 2 s.
- The terminal's status line, cut to the terminal's width, ends at a word with `…` instead of mid-word (in a pipe
  too).

Update with `chi update`.

## [0.103.0] - 2026-10-23

### Added

- Remote sessions: `chi --remote NAME send|answer|note|context|sessions …` (or `CHI_REMOTE=NAME`) runs the session
  commands against another machine's sessions, through its `chi web --web-host lan`. `chi remote add NAME URL
  --token-file FILE` checks the address and token and saves the remote (`chi remote ls`, `chi remote rm`).
  `send --new` there needs `--dir`, a folder on that machine; what runs on this machine only (attach, `sessions
  stats`, `context mute`, `broadcast`, …) is refused with exit 2. The next-step commands it prints (`chi answer …`,
  `chi send --wait …`) carry `--remote NAME`; where chi points at `chi --attach` here it names that machine's chi web.
  See [docs/cli.md](docs/cli.md#remote-sessions).
- `/working-set pin KEY…` keeps an item from the model's `forget_outputs`: its reads, those to come too, stay
  whole until `/working-set unpin KEY…`. `/working-set add KEY…` brings an item in: the next turn's line asks the
  model to read it first (one tool call; what it reads is an ordinary read); `/working-set unadd KEY…` takes an
  add back before then. In the web's working set list (still experimental, `web.working_set: true`), rows offer
  `pin` / `unpin`, `+` adds an item, and a stale or forgotten row offers a refresh. See [docs/cli.md](docs/cli.md).

### Changed

- The guardrails bundle (0.9.3) asks for `chi --remote NAME context add --cmd …` and `chi --remote NAME broadcast`
  as it does without `--remote`. Update with `chi update`.
- claude-peer (0.4.2): `pair` through a remote (`CHI_REMOTE`, or `--remote NAME` in `CHI`) attaches only
  `claude-outbox` and says chi there can't send to that Claude. Update with `chi update`.
- codex-peer (0.3.3): the same for `pair` through a remote: it attaches only `codex-outbox`, says chi there can't
  send to that Codex, and when chi can't reach the remote names Codex's sandbox `network_access` setting as a
  possible cause. Update with `chi update`.
- chi web's `POST /api/sessions/:id/stop` also answers `released`; `DELETE /api/sessions/:id` takes `force` (the
  page sends it). Both are additive.

### Fixed

- The web's stage shrinks back when you close its steps list by hand, instead of keeping its grown height.
- `/working-set`: a `memory_read` of several names is dropped, pinned or added as a whole (the reply names the
  others); a quoted KEY keeps its spaces, in the TUI and the web; a file in the session's folder is shown by its
  relative path.
- The idle recap's summarize thread ends quietly, logged, on a failure.
- On Linux a worker stops at once (not ~0.5 s later), and its address is gone before its streams end, so an attached UI follows a restarted worker straight away.

## [0.102.0] - 2026-10-23

### Added

- `/working-set` lists the session's working set as the model has it: each file, memory and URL its turns read,
  edited or fetched, with its state (`stale`, `forgotten`, `dropped`) and its size as sent. `/working-set drop KEY…`
  takes an item out of what the model is sent (its reads go as a stub saying you dropped it, under any LLM context
  strategy); `/working-set undrop KEY…` sends it whole again. A change applies from the next turn. In the web's
  working set list (still experimental, `web.working_set: true`), rows offer `drop` / `undrop`; mid-turn they wait
  for the turn's end, with an `undo`. See [docs/cli.md](docs/cli.md).
- `--set` takes chi's own session settings too: `--set recap.enabled=false` or `--set recap.sentences=3` for this
  session, over config.yml. A bad value or a key no session sets is an error (exit 2). See
  [docs/configuration.md](docs/configuration.md#per-session-settings).
- `/recap on|off|default` turns the idle recap on or off for this session, at once and in any UI (mid-turn too);
  saved with the session.

### Changed

- `POST /api/sessions`: the field `bundle_settings` is now `settings` (it takes core keys too). No alias.
- An attached TUI started before this release treats `/recap off` as the plain `/recap`; restart it.

### Fixed

- The web's working set no longer keeps the last item when the set is emptied, and a reply to an older request can
  no longer overwrite a newer one.

## [0.101.0] - 2026-10-22

### Added

- Web (experimental, off by default): the stage view's **working set**, which shows what defines the model's
  context: the files it read or edited, the memories, the fetched URLs and the preloaded and muted memories. It
  shows when each one came in, folded into a few lines beside the stage. It replaces the mem chip with
  `● set N`, adds a footprint line under each finished turn, and opens a list whose step tags jump to the call.
  Items say whether the model still has them: **stale** (faded) when the file changed after the model last saw it,
  through `execute`, your editor or anything else (the model's own edits don't count); **forgotten** (struck)
  when the LLM context strategy no longer sends any of it. Each row shows its size in tokens. Turn it on with
  `web.working_set: true`, `chi web --web-working-set` or `?working_set=1`. See
  [docs/cli.md](docs/cli.md#the-working-set).

### Fixed

- macOS: reading a host's API key from the Keychain can no longer hang chi past its 5 s deadline when starting
  `security` stalls (a first run scanned by XProtect): chi warns and goes on without the key.

Update with `chi update`.

## [0.100.1] - 2026-10-22

### Fixed

- The web's `continue →` no longer takes a draft left over from another session (or the start page) as the new
  link's first message: the opener goes in, and the toast's **Restore draft** brings the draft back. A draft written
  in the continued session still stays.
- work-cap 0.1.1: a changed `bundles: work-cap:` setting reaches a running session (the caps are resolved again when the
  settings change; the state file still wins per meter), and an empty key (`tool_calls:` with no value) falls through to
  `child:` / `default:` instead of reading as "off"; `off`, `false` and `0` stay an explicit no cap.
- Web: a closed step's text in the history renders as markdown (with `web.markdown` on) and keeps its source refs,
  live and after a reload, as the answer does.
- A hook entry in config.yml's `hooks:` that isn't a mapping, or has no `path:`, warns naming it
  (`hooks.before_turn[0]`) instead of vanishing; the event's other entries still load.

## [0.100.0] - 2026-10-22

### Added

- Plugins can read the session's work so far with `ctx.usage`: turns, tool calls (by tool), steps and active time
  (generations plus tool calls, never a wait on a question), across workers, the same numbers `/stats` shows. The
  bundle test kit sets it with `bundle.set(usage: {...})`. See [docs/plugins.md](docs/plugins.md).
- The `work-cap` bundle (in the `core` profile; `chi update` installs it): an optional per-session cap on tool calls
  and active minutes across turns, the bound a session whose step-limit Continue keeps being answered otherwise
  lacks. At a cap the turn pauses on Continue / Stop, the question naming the session's totals; `/workcap` shows or
  sets it, `chi send --new --set work-cap.tool_calls=400` caps a child. Inert until a cap is set. See
  [docs/bundles.md](docs/bundles.md#the-work-cap-bundle).

### Fixed

- An empty `hooks:` key in config.yml no longer crashes chi, and a malformed `hooks:` section (or one event's
  entry) warns instead of being dropped without a word.

## [0.99.0] - 2026-10-22

### Added

- Sessions on Anthropic's Messages API (`api: anthropic`) can call a tool their toolkit leaves out by its own name:
  the reachable built-ins (`list_sessions` on `lean`) and the MCP servers' tools (`mcp_fs_read`) go in each request
  deferred (`defer_loading`), and a direct call runs under the same guardrails, approvals and rows as through
  `call_tool`. A `find_tools` hit loads its matches by reference, so the model calls them by name and the request
  after a load reads its whole prompt from the cache. Other hosts are unchanged. See
  [docs/configuration.md](docs/configuration.md#toolkits).
- Plugins can load tools for the model with `ctx.load_tools(names)` (built-ins, MCP tools): on an Anthropic host the
  model then calls them by name; elsewhere nothing is sent. A hint, not access: the guardrails stay. See
  [docs/plugins.md](docs/plugins.md).

### Changed

- An Anthropic session whose toolkit leaves tools out, or that has MCP tools, may read its prompt again once on its
  first turn after the upgrade (its request now carries the deferred tools).

## [0.98.0] - 2026-10-21

### Added

- A long question from the model gets room in the web stage: when its reply doesn't fit, the stage grows (up to 85%
  of the panel) for the turn, the reply reads from its start in one scroll, and an "Answer ↓" pill leads to the card
  while it is out of view. Approvals, the step limit and hooks' questions keep their layout.
- A new hook event, `:question_asked`, lets a plugin attach refs to the reply that asks a question or an approval
  (display only, never in the prompt); the web pairs them in the asking text, on the card and in the history step.
  A bundle manifest's hook can list `events: [...]` to run one hook for several events. See
  [docs/hooks.md](docs/hooks.md).
- source-links 0.6.0 links the issue keys and paths in a waiting question's reply too, not only in answers.

### Changed

- The web's rename ✎ moved from the info bar to the session's title: on the active card and next to the title in
  the top bar, with the input over the title.
- A model server's 404 that lists its models puts `did you mean …?` ahead of the (cut) list, and names up to three
  ids: every nearest typo on a tie, or the listed ids that contain the name asked for (`Qwen3.6-35B` →
  `mlx-community--Qwen3.6-35B-A3B-4bit` or `…-8bit`).

### Fixed

- A Gemma 4 step on the native loop no longer shows its tool call's body (`call:ask_user_question{…}`) as text in
  the web history after a reload.

Update with `chi update` (the system bundle 0.98.0, source-links 0.6.0, the dev profile 0.7.1), then restart `chi web`.

## [0.97.0] - 2026-10-21

### Added

- The terminal's status row (the REPL's and an attached one's) shows the session's title first when it has one, and
  follows `/title` from any client without a restart. See [docs/cli.md](docs/cli.md#status-line).
- A model server's 404 that lists the models it serves (oMLX's "Model 'X' not found. Available models: …") ends with
  `did you mean '<id>'?` when one listed id is close to the one asked for: the same name under a prefix
  (`mlx-community--…`, `vendor/…`), another case, or a typo. The listed ids are read past the message's cut.
- `chi memory ls` lists the memories of both scopes (or `--scope project|system`; `--format json`) with their size,
  date, bundle, description and model overlays, and `chi memory rm NAME [--scope …]` removes one as `memory_write`
  `remove: true` does: the file and its overlays go to the bundle trash, the index line is dropped, a bundle's memory
  is refused. A profile's "kept your own" line now points at `chi memory rm`. See
  [docs/memory.md](docs/memory.md#listing-and-removing-from-the-shell).

### Fixed

- `chi bundle try` exits 130 for a Ctrl-C in the child chi's first moments too (while its Ruby was still booting it
  exited 1).
- `chi bundle upgrade core --dry-run` (or `dev`) names the memory files of a member it would install that you already
  have, which the install keeps as yours (`model-notes: kept your own …`), as the real run does; it named none.

Update with `chi update` (the system bundle 0.97.0), then restart `chi web`.

## [0.96.0] - 2026-10-21

### Added

- Session titles: `/title Coordinator` names a session (`/title` shows it, `/title --clear` drops it), from any UI or
  `chi send`, mid-turn too. Every list, card, chain row, top bar, tab and notification shows it in place of the first
  message, `chi sessions list` too (json has `title`), and a continue's next link keeps it. The web's info bar has `✎`
  to rename the open session. See [docs/sessions.md](docs/sessions.md#session-titles).

Update with `chi update` (the system bundle 0.96.0), then restart `chi web`: a `chi web` or session worker from
before the update drops a session's title when it saves the session.

## [0.95.0] - 2026-10-21

### Removed

- chi's own `mlx` and `omlx` transports (`api:` / `transport:` on a host, `server.transport`,
  `SAMAGOTCHI_SERVER_TRANSPORT`): mlx_lm.server and oMLX are chat hosts now, `url: http://HOST:PORT/v1, api: openai`
  (on oMLX the chat endpoint matched or beat the native one, tool calls intact). llama.cpp is the only raw-prompt
  server. A config that still names `mlx` or `omlx` stops chi at start with one line: `Error: config.yml
  hosts.mac.api: omlx was removed; for mlx_lm.server or oMLX use url: http://HOST:PORT/v1, api: openai in a hosts:
  entry`. Name the model as the server's `/v1/models` lists it (oMLX's prefixed `mlx-community--…` id); the short
  selector oMLX's transport used to resolve now 404s. See
  [docs/configuration.md](docs/configuration.md#model-server-api).
- The transport setting: `server.transport`, a host's `transport:`, `SAMAGOTCHI_SERVER_TRANSPORT` and
  `--server-transport` (llama.cpp is the one raw-prompt server, and a host without `api:` talks it, as
  `api: llama_cpp`). A config or environment still setting one to `llama_cpp` warns at start and runs on:
  `Warning: config: 'server.transport' was removed: llama.cpp is chi's only raw-prompt transport (a hosts entry
  without api: is api: llama_cpp); remove it`; `mlx` or `omlx` stops chi as above. The flag is an invalid option.
- The Qwen turn preamble: a native `qwen36` prompt no longer asks the model to open its thinking with a `TURN:` line,
  and the `thinking.turn_preamble` setting goes with it (`--no-thinking-turn-preamble`,
  `SAMAGOTCHI_THINKING_TURN_PREAMBLE`). A config.yml that still sets it gets `Warning: config: unknown key
  'thinking.turn_preamble'` at start and runs on; the flag is an invalid option.

### Fixed

- Native Qwen3.6 on llama.cpp (`api: llama_cpp`, profile `qwen36`) thinks again: where the server's chat template
  opens a thought after the assistant cue (Qwen3.5 and later, read from the model's `/props`), chi's prompt ends with
  `<think>` and a newline as the template's does, at every level but `off`; before, the model wrote an empty thought
  and answered at once. Its reasoning streams as thinking and stays out of the answer. Turns take longer; `thinking:
  off` answers at once as before. An older Qwen3 or other template, or no template in `/props`, keeps the old prompt.
  `low`, `medium` and `high` think the same there, which the notice now says. A tool call the model writes inside a
  closed thought no longer runs. See [docs/configuration.md](docs/configuration.md#thinking).
- `chi bundle try` with a config chi stops at (e.g. a removed `api: omlx`) fails the install with that one line, not a
  backtrace.

Update with `chi update` (the system bundle 0.95.0), then restart `chi web`.

## [0.94.0] - 2026-10-20

### Added

- Bundle test kit: `sandbox.model_notes_for(model_id, small:)` lists the model notes chi would load for a model id
  (from the sandbox's memories, matched as chi matches them), and `sandbox.model_note_limits` the sizes chi warns
  over, so a bundle that ships model notes can test which models its `models:` globs catch.
- The `model-notes` bundle (0.1.0, in the `dev` profile, now 0.7.0): reviewed model notes, for now
  `model_notes_deepseek` for DeepSeek V4 / V4.1 (`models: *deepseek-v4*`). A same-name note you already have is
  skipped and keeps loading; to take the bundle's, remove yours and install again. See
  [docs/bundles.md](docs/bundles.md#the-model-notes-bundle).

### Changed

- A profile's install (`chi bundle install|upgrade core|dev`, `chi update`, `chi bootstrap`) names each memory file
  of a member it installs that you already had, which it leaves as yours: `model-notes: kept your own
  model_notes_deepseek.md (not the bundle's; to take the bundle's, remove yours with memory_write remove: true, then
  chi bundle install model-notes)`. Before, only `chi bundle install <member>` said so.

Update with `chi update` (the system bundle 0.94.0, dev 0.7.0 with the new model-notes 0.1.0), then restart `chi web`.

## [0.93.0] - 2026-10-20

### Changed

- A session open in a chi REPL is refused with one message everywhere: `session ID is open in a chi REPL; close it
  there first` (chi web's stop, restart, turn and command, `chi sessions stop|restart`, chi send). Before, some
  places said `owned by an interactive TUI`.
- Plugins: `ctx.http` turns only network, TLS and provider errors into `HttpError`; any other error (a bug in chi)
  is logged with its backtrace and raised as it is, instead of looking like a failed request. In the bundle test
  kit, `bundle.questions` entries are `Samagotchi::HookQuestion` values (same fields as before).

### Fixed

- Guardrail rules' `command:` keeps a `cat`/`tee` heredoc body after an `exec` that sends the shell's output to a
  file (`exec >run.sh; cat <<EOF …`, `exec 3>run.sh; cat <<EOF >&3 …`, also inside `{ }`, `if`, a function, or
  with `exec {fd}>file` / `3<>file`): the body may be run later, as with `cat <<EOF >run.sh`; before, it was left
  out as data.
- A config.yml that doesn't parse (saved mid-edit) no longer tells a worker or chi web that every start-only setting
  changed and needs a restart: it warns once that the file doesn't parse, and the settings are compared again once
  it does.
- A background delegate's relayed approval is reported to the parent's model as `approval relayed to your user:
  execute: git push → …`, as a waiting parent already got it; before, it read `hook question relayed…` with an
  empty label. A relayed question from a delegate's own delegate is named by its header (`Cost cap`), not the
  outer card's `delegate ab12 asks: Cost cap`.
- `chi send --wait` on a queued image message that is removed (unqueued) as the wait looks no longer returns the
  running turn's reply: the removal writes its tombstone before it takes the file, so the wait reads it as removed.

Update with `chi update` (the system bundle 0.93.0), then restart `chi web`.

## [0.92.0] - 2026-10-19

### Added

- A bundle's manifest can type its session settings (`session_settings: {cap: number}`: `number`, `boolean`,
  `string` or `any`); `--set` and `POST /api/sessions` refuse a value of another type (exit 2 / 400), and a
  `string` key keeps its text as given.

### Changed

- `--set BUNDLE.KEY=VALUE` (and `bundle_settings` strings in `POST /api/sessions`) type values as config.yml does:
  for a bundle that lists its keys plainly (or types them `any`), `yes`/`on` are now `true`, `no` is now `false`
  (any case: `No`, `ON`), and `.5`, `5.`, `1e3` are now numbers; before they reached the plugin as text. A bundle
  that wants the text types the key `string`.
- Test kit: `Samagotchi::Testing::Install.run(...).registered` is an `Install::Registered` value
  (`registered.commands`, `.tools`, `.hooks`, `.inits`, `.toolkits`, `.tool_sources`, `.peer_sources`), its commands
  and hooks `Install::Command` / `Install::Hook` values, not a Hash of arrays: a bundle spec reading
  `registered[:commands]` needs `registered.commands`.
- Test kit: `Install::Result#ok?` is gone; `result.failures.empty?` says the same.

### Fixed

- A Ctrl-C during a turn keeps what the turn did, as a Stop does: its finished tool calls and their results stay in
  the session with the cancel note (a call it cut short reads as interrupted), so the next turn knows what already
  ran and the note lists the background tasks the turn started. `chi bundle try --timeout` now shows that turn's
  tool calls with their arguments.
- `chi --help` lists `chi sessions restart`, `chi bundle trash` and the bundle authoring subcommands (`new`, `test`,
  `check`, `try`).
- Web: removing a queued message (its ×) and opening another session before the worker answered no longer puts the
  removed text into that session's composer; a toast names the session it came from and stays until
  dismissed, with Copy for the full text.
- Web: images added to the composer while a message with images was still uploading or sending stay after it is sent,
  instead of vanishing with the sent ones.
- Web: when the model list can't be read, the start page says so in a toast (a new session starts on the default
  model) instead of just leaving out the model picker.
- `--set cost-cap.cap=.5` and `=1e1` set a cap (they were read as text and turned the cap off); `--set
  cost-cap.cap=five` is refused (exit 2) instead of silently running without a cap. A `cap:`, `child:` or `default:`
  in config.yml that isn't a number (or is infinite, `1e400`) now warns once, and a bad `cap:`/`child:` falls back to
  the next one. Run `chi update` (cost-cap 0.2.1).
- An attached-context wake turn stopped before the model call keeps its note as a plain one and pauses wakes until
  you write, as delegate and task wake turns do; it left the note marked as a turn's start.
- A background task that finished just as the idle worker was about to exit still wakes the session (the worker
  stays up for its wake); one that finished before the worker left for another reason is a note for the next turn.
  A task whose turn you stopped no longer keeps the worker up or holds `/exit`.
- `chi send --wait` on a session command delivered as a file reads the command's real outcome (failed, or canceled
  when it was refused mid-turn or dropped), not always completed, and says so as the command's ("the command
  failed"), not a turn's.
- `chi bundle try` no longer signals its child's process group after the child exited (the group id may name
  another process by then), and no longer waits 0.1 s after every run. A `--timeout` stops the background tasks the
  turn started along with the child, and the delegate workers and tasks a run leaves behind are stopped before the
  sandbox is deleted.
- `chi bundle check` warns (`clash`) about an installed bundle of the same name whose record can't be read, instead
  of skipping the clash check without a word.

Update with `chi update` (the system bundle 0.92.0, cost-cap 0.2.1, core 0.3.4), then restart `chi web`.

## [0.91.0] - 2026-10-19

### Added

- A background task the model left running (`task_create`, an `execute` handed over at its limit) that finishes
  unseen wakes the idle session for a short turn opened by a `TASK FINISHED` note (exit code, duration, log tail).
  `session.task_wakes`: `wake` (default), `queue` (a note for the next turn) or `off`.

### Changed

- The bundle-authoring doc says `chi bundle try` is the live check; its `chi send` recipe for checking the installed
  copy is gone.

### Fixed

- `chi bundle try --json` reports always carry `timed_out`; a run cut by `--timeout` lists the tool calls it made
  (name, status and duration; their arguments aren't saved) instead of an empty `tools`.

Update with `chi update` (the system bundle 0.91.0), then restart `chi web`.

## [0.90.0] - 2026-10-19

### Changed

- SSE `tool_call_started` carries no `call`, `turn_completed` no `result`; read `tool`/`params`/`view` and
  `turn_summary.output`. `?raw=1` on the worker's stream shows them.
- docs/bundle-authoring.md (the guide chi reads to write a bundle) makes edit → `check --fix` → `test` → `try` the
  loop, with `install --dev .` while iterating and `try` as the live check; its test example runs as written.

### Fixed

- `chi -p` followed by one of chi's own flags (`chi -p --non-interactive "text"`, `-p -v`) now exits 2 with a usage
  error instead of taking the flag as the prompt.

Update with `chi update` (the system bundle 0.90.0), then restart `chi web`.

## [0.89.0] - 2026-10-19

### Added

- `chi bundle try PATH -p TEXT` runs one real model turn in an isolated sandbox with the bundle and shipped
  `guardrails` installed and a $1 cost cap; `--json` exposes an experimental machine-readable trace.
- `chi bundle install --dev PATH` installs a bundle you are writing as a link to its folder: edits to its plugin,
  hooks, rules and scripts apply at the next session with no re-install, and their sha256 isn't checked (that
  bundle only). Memories are copied; re-install with `--force` to pick up memory edits. A re-install from the same
  PATH prunes dropped hooks. It refuses chi-shipped bundles and profiles and warns when a linked script needs
  `chmod +x`. `upgrade` refuses it; `uninstall` never touches PATH. `chi bundle status` shows `dev → PATH (missing)`
  if the source is gone.

### Changed

- minitest is now a dependency of the gem, so `chi bundle test` runs a bundle's Minitest tests (and the one
  `chi bundle new` writes) on a slim or vendored install without `gem install minitest`.

## [0.88.0] - 2026-10-19

### Added

- A `delegate` child's hook question (the cost cap's Continue/Stop, a bundle's `ctx.ask_user`) now reaches its parent,
  in the background too: reported to the parent's model when it may pick something other than a deny under the
  child's `parent_answers` (so under the default `soft` a background parent may Continue its child's cost cap), else
  relayed to the parent's user as a card, as approvals are.

### Fixed

- A session file whose `parent_answers` isn't `hard`, `standard` or `soft` (a hand edit) now gets one warning when
  its worker loads it, instead of being read as `hard` silently.

## [0.87.0] - 2026-10-19

### Added

- A session's own `parent_answers`, tighten-only: `chi --parent-answers LEVEL` and `chi send --new --parent-answers
  LEVEL` save it in the new session (kept by respawns, forks and continues; a `delegate` child starts with its
  parent's), and what a parent agent may answer there is the stricter of it and config.yml's
  `guardrails.parent_answers`, in `chi answer`, the worker and the guidance. `/parent-answers` shows and sets it;
  anyone may tighten it, only you loosen it, at the REPL, an attached terminal or the web.

### Fixed

- The known-names hook treats `#` URL fragments as token boundaries, allowing exact protected names in URLs while
  still rejecting misspellings before a fragment.

## [0.86.0] - 2026-10-18

### Added

- `chi bundle new NAME`, `chi bundle check [PATH] [--fix]` and `chi bundle test [PATH]` for writing a bundle: a
  scaffold that checks clean and passes its test; a check that installs and loads the bundle in a sandbox and prints
  one finding per line with a fix hint (manifest, sha256 lines, load errors with file:line, `requires_chi` floor,
  trust, what it registers), `--fix` filling the sha lines; its tests run on chi's own Ruby and lib. `check` and
  `test` run the bundle's code in their process: run them on code you'd install. docs/bundle-authoring.md (shipped
  in the gem) is the first read.
- chi tells you when a changed config.yml setting applies only after a restart ("server.port changed — applies after
  a worker restart"; chi web's settings: after restarting chi web).
- The `ruby` bundle (`chi bundle install ruby`, or the `dev` profile): an `execute` that ran RSpec and found no
  examples at all (`0 examples, 0 failures`: a path, a `-e`/`--tag` filter or a `.rspec --pattern` that matched
  nothing) steers a hint into the turn instead of leaving the run looking green.
- A plugin's or a hook's `ask_user` takes `effects:` (option label => `:spend`, `:permit`, `:permit_wide`, `:deny`;
  untagged = `:answer`), so a parent agent's answer is held to `guardrails.parent_answers`. The bundle test kit
  records them (`bundle.questions.last.effects`). cost-cap 0.2.0 tags its Continue `:spend` and Stop `:deny`: under
  `hard` a parent may only Stop it.

### Changed

- **What a parent agent may answer is one setting, `guardrails.parent_answers`** (`hard`, `standard`, `soft`), by
  each option's effect, for every question: approvals, the step-limit Continue, relayed delegate approvals and plugin
  and hook questions. **The default `soft` lets a parent give "Allow once"** (before, a parent could only deny an
  approval); `standard` is the old default (deny, and Continue), `hard` lets a parent only deny, Stop or answer
  plainly. A wider scope and any allow on chi's own config stay the user's. `chi send --wait`, `chi answer` and
  `delegate_result` list what the parent may give. An invalid value warns and is `hard`. A parent's `/continue yes`
  (`chi send ID -m '/continue yes'`, a piped `chi --attach`) is held to it too, as chi answer's.
- SSE chunks carry chi's normalized `counts` instead of the provider's raw `payload` (and no `content`). An external
  SSE client reading them moves to `counts` / `text` / `thinking`; `?raw=1` on the worker's stream shows the raw form.
- At the top context bucket (no forget layer) the model's `[CONTEXT: …]` line asks for a short handoff note (state,
  next step) instead of "summarize aggressively": "context critical — write a short handoff note (state, next step),
  avoid large outputs, delegate broad work to subagents".
- `guardrails.parent_approvals` and `turn.parent_continue` are removed: config.yml warns about them and names
  `guardrails.parent_answers` (`parent_approvals: once` → `soft`; `turn.parent_continue: false` → `hard`). The old
  pair `parent_approvals: once` with `turn.parent_continue: false` (Allow once but no Continue) has no equivalent:
  the nearest is `hard`, which leaves both to the user.
- The Bridge's and the relay's 403 for a refused parent answer is `parent_answer_refused`, with its `reason`
  (was `parent_approval_refused` / `parent_continue_refused`).
- The guardrails bundle's asks before answering chi's questions around `chi answer` (`chi-answer-piped`: `chi
  --attach` or `chi -p` fed from a pipe or a file; `chi-answer-http`: `curl …/answer`) are the user's alone: a parent
  agent's Allow is refused, as on chi's own config (guardrails bundle 0.9.2: its comment says so).

### Fixed

- `chi send --wait` no longer times out when a fallback input file carries a session command: the command's completion is recorded as that input's terminal outcome.
- An image-only prompt sent from an attached terminal is no longer echoed again as an image line when its turn starts.
- `chi send --queue --wait` (and a wait for a turn by its id) no longer waits until its timeout when the worker dies
  in the middle of that turn: once the next worker settles it, the wait ends `canceled` with
  `cancel_reason: worker_stopped` ("its worker exited mid-turn"). Another send's wait is not ended by it.
- `chi web`'s end-of-turn re-read of the answer could keep a plugin's file ref outside the session's folder when
  neither the worker nor the session hub named the folder (an older worker): it now takes the folder from the session
  file, as a reload does, and drops the answer's file refs when no folder is known.

Update with `chi update` (the system bundle 0.86.0, core 0.3.3, guardrails 0.9.2, cost-cap 0.2.0, dev 0.6.0 with the new ruby
bundle 0.1.0), then restart `chi web`.

## [0.85.0] - 2026-10-18

### Added

- A message queued for after the running turn can be taken back before it runs: the × on its bubble in the web,
  `/unqueue` in an attached terminal (its newest queued line). Its text comes back into the input to change and send
  again. Every UI drops it, and a `chi send --queue --wait` on it ends with `removed` (exit 1). `/queue` is now listed
  in the attached terminal's Tab and `/help` too.

### Fixed

- On a phone, a queued message's text gets the bubble's full width, with its origin and after-turn badge above it.
- A plugin's `ctx.settings` reads a session's `--set` values again after a failed read, instead of keeping config.yml's
  alone until the worker restarts.
- A `before_generation` hook now runs before the generation starts (`:generation_started`) in both loops: a question
  it asks (the cost-cap's) no longer counts in the generation's time or leaves an empty generation on Stop.

Update with `chi update` (the system bundle 0.85.0), then restart `chi web`.

## [0.84.0] - 2026-10-18

### Added

- `--set BUNDLE.KEY=VALUE` on `chi` and `chi send --new`: a bundle setting for this session, saved with it and kept
  by forks and continued links. A bundle lists the keys a session may set in its manifest's `session_settings:`;
  its plugin reads them in `ctx.settings`, over config.yml's. `POST /api/sessions` takes `bundle_settings`.
- The cost-cap bundle takes a session's own cap: `chi send --new --set cost-cap.cap=3 -m "…"` (cost-cap 0.1.1).

## [0.83.0] - 2026-10-18

### Added

- Bundles: `ctx.cost` reads the session's spend so far (reported + estimated, side requests included).
- The cost-cap bundle (in the core profile): a per-session $ cap that pauses the turn with Continue / Stop, `/cap`
  to see or set it; config `bundles: cost-cap: default/child/warn_at`. Existing installs get it with `chi update`
  (core 0.3.2, + cost-cap).
- Docs: docs/configuration.md "When a change applies" says, per config.yml key, whether an edit applies on the
  next turn, at worker start, at session creation or at `chi web` start.

### Fixed

- A delegate reply already taken as a report isn't returned again by `delegate_result` in the same turn.
- `chi send --wait ID` with no message recognizes a finished turn's reply across time zones.

## [0.82.0] - 2026-10-18

### Added

- `chi send --wait --format json` names the turn it waited for (`turn_id`), and `chi send --wait --turn T ID` waits
  for exactly that turn: running, queued or the last one that ended. A parent waiting again after exit 3 or 4 uses it
  (docs/sub-agent.md).
- Bundles: the experimental test kit's `before_tool_call_event` builds the real guardrail event without firing
  bundle hooks.

### Fixed

- `chi send --wait ID` with no message, on an idle session whose last turn already ended, returns that turn (its
  reply, or its end when it left none) instead of timing out `running`.
- Web: a question or approval card arriving in the stage no longer snaps the stage to it; the stage eases it into
  view.
- Guardrails: `rm` and protected-path checks treat a `$(cat <<'EOF' … EOF)` commit or PR message as data; a
  substitution that runs, a piped message and a real command beside it are still checked.
- A late side request (an idle recap, `ctx.ask_model`) after the engine moved to another session no longer recreates
  the deleted old session's folder.
- HTTP: failed-request messages in the log are one short UTF-8 line.
- Bundles, test kit: one `HookFailed` names every hook that failed; the boundary scan catches a `require_relative`
  into chi's `lib/`; `before_tool_call_event` says when the guardrails didn't dispatch the event.

Update with `chi update` (the system bundle 0.82.0), then restart `chi web`.

## [0.81.0] - 2026-10-18

### Added

- Stats: side requests (the idle recap, `/btw` and plugins' `ctx.ask_model`) are counted on their own
  `side requests:` line in `/stats` and the web's ctx tooltip, with their tokens and cost; the session's totals stay
  its turns'.

### Fixed

- Guardrails: a `command:` rule no longer matches the text of a heredoc its command only reads as data
  (`git commit -F -`, `gh pr create --body-file -`, `cat` to stdout, a `"$(cat <<'EOF' …)"` commit message); a
  heredoc fed to a shell or an interpreter, or piped on (also from a `( … )` or `{ … }` group), is still
  matched. The bundle's `chi-answer-piped` (guardrails bundle 0.9.1) no longer asks about stdin from
  `/dev/null`.
- Guardrails: the `rm` and `touches` checks now see a heredoc that bash runs after all — piped on from a `( … )` or
  `{ … }` group, fed through `<( … )` / `>( … )`, or written with `&>` / `>& file` and then run — which they used to
  read as plain data.
- Plugins: a `chi.service` that starts lazily from a tool or hook handler runs its start block outside the handler,
  so Stop no longer cancels the service's startup `ctx.http` calls (as docs/plugins.md says).
- Bundles: the test kit's sandbox also points `XDG_DATA_HOME` and `XDG_CACHE_HOME` at its temp folder, so a bundle
  test no longer writes to your own data or cache home when you set them.
- `chi bootstrap`: re-running it against a server the config already has says so, without the misleading "saved as …"
  line before it.

Update with `chi update` (the system bundle 0.81.0, `guardrails` 0.9.1, `slow-commands` 0.2.3), then restart
`chi web`.

## [0.80.0] - 2026-10-17

### Added

- Web: the message box has an image button next to Start / Send that opens a file picker (on a phone, the camera or
  the photo library); the picked images are added like pasted ones. A message now takes at most 20 images of up to
  20 MB each as you add them, pasted, dropped or picked, and a toast names the files left out, instead of the send
  failing.
- Bundles: `samagotchi/testing` (experimental), a test kit for bundles: load a bundle in a sandbox, fire its hooks, run its commands and tools, record steers, notices and cards (RSpec `:bundle` groups or Minitest `Testing::Case`; docs/plugins.md "Testing a bundle"). The shipped bundles' specs now live in each bundle's own `spec/` and use it; a boundary spec keeps bundles on the stable surface.
- Plugins: `ctx.http`, an HTTP client for calling services (`get`, `post_json`, `request`): short default timeouts, one error type (`Samagotchi::Plugin::HttpError`), a 4xx/5xx returned as a Response, one INFO `http` log line per call without query, headers or body (`purpose=plugin`, `bundle=`), and a call made for the turn stops when the turn is stopped (docs/plugins.md "Calling services"; experimental until 1.0). The test kit fakes it: `bundle.http.stub(…)`, `requests`, `unmatched`, and a request no stub answered fails the test.
- `chi bootstrap` sets up Anthropic Messages hosts: a server that refuses the OpenAI model list but lists Anthropic's
  way (api.anthropic.com, a Messages-only gateway) is written as `api: anthropic` (the url without `/v1`, `auth: bearer`
  when only Bearer worked), with `dialect: fireworks` for Fireworks' host or model ids. `--api openai|anthropic` and
  `--dialect standard|fireworks` override the detection; direct Fireworks stays `api: openai` with a hint, and a test
  turn's 404 on `/chat/completions` hints `--api anthropic`. A hand-written urlless `api: anthropic` host counts as
  api.anthropic.com, so bootstrapping it again writes nothing.
- Plugins: `ctx.ask_model(model: "host:id")` asks a configured model (a host:id ref, an alias, or a model one of the hosts lists) instead of the session's; an unknown ref raises `ArgumentError`.

### Changed

- Web: the start page says "+ new session" (and "new session in …") instead of "+ new chat", matching the rest of the UI.
- Web: the latest-sessions strip hides and shows with the same edge grip as the composer's (a drag up hides it, a drag
  down or a click shows it, Enter/Space on the focused grip toggles, and the choice is remembered): the tile's `hide ▴`
  and the top bar's `▴ hide` are gone, and while the strip is hidden its pill — now only its status — opens All
  sessions in one click instead of showing the strip first.

Update with `chi update` (the system bundle 0.80.0), then restart `chi web`.

## [0.79.0] - 2026-10-17

### Fixed

- Web: a repeated toast cannot unstick a sticky error and make it time out.
- Anthropic: `api: anthropic` hosts on the Claude API now read their model list, including 1M-token windows and image
  input, so `chi models` and model validation work.
- Anthropic: on Claude 5.x models, which turn thinking off by `between_tools` and refuse `disabled`, recaps, side
  answers and `--thinking off` sessions now send `thinking: {type: "between_tools"}` after that 400 (a recap used to
  fall back to adaptive thinking at low effort, a `--thinking off` session to the provider's default thinking). Each
  side-answer client learns it once for itself.
- A host whose model list fails is asked again at most once a minute (it was asked on every context-window lookup).

## [0.78.0] - 2026-10-17

### Added

- Web: dragging the message box's top-edge grip down folds the box away for room to read; the info bar stays at the
  bottom, and the grip stays on its top edge as a handle. Pull the handle up or click it, or just type on the page, to
  bring the box back (a draft marks the handle in the accent, a session waiting on you in the attention colour), and
  Stop turn moves into the info bar while it is folded. The choice is remembered per browser, and an archived session
  opens folded.

### Changed

- Workers no longer load the terminal UI or Reline, saving about 50–100 ms and 2 MB per worker start; a plugin
  that uses Reline, StringIO, Forwardable or Tempfile must now require it itself.

### Fixed

- Claude 5.x on `api: anthropic`: a request whose earlier thinking the API refuses after the system prompt or tools
  changed (a resume or respawn after memory or AGENTS.md edits, `/model`, `/thinking`, `/toolkit`) no longer fails the
  turn. chi asks again with Anthropic's binding controls (or without those thinking blocks), drops that thinking from
  the session, and `/stats` counts it as `thinking dropped`.

Update with `chi update` (the system bundle 0.78.0), then restart `chi web`.

## [0.77.0] - 2026-10-17

### Changed

- A session's worker starts about 80 ms faster: it loads the HTML parser (Nokogiri) only when `web_fetch` first reads
  an HTML page.

### Fixed

- Web: toasts stack (up to three) instead of replacing one another, so a later notice no longer hides a sticky error
  such as "Can't send: …"; each one has its own timer and ✕.
- After `/model`, a session's card drops the old model's context % right away (the new window's %, or none while it
  is unknown), in every tab and after a reload, instead of keeping it until the next turn ends.
- Web: the context chip and its tooltip update as soon as a generation starts, not at its first chunk.
- Web: a model ref longer than 40 characters is cut in the middle in the ctx tooltip's per-model rows, so it no
  longer stretches the tooltip.
- REPL (`--no-shared`): the status row drops the old context % after `/model` when the new window is unknown.
- source-links: a URL in the terminal answer no longer takes in trailing punctuation (`.`, `,`, `)` …) or an unmatched
  `]`, the same as in the web.
- `chi bundle build` skips a symlinked memory (`notes.md is a symlink (not included)`) instead of copying the file it
  links to into the bundle.

Update with `chi update` (the system bundle 0.77.0, `source-links` 0.5.1), then restart `chi web`.

## [0.76.0] - 2026-10-17

### Security

- A bundle can no longer replace an installed one by taking its name. `chi bundle install` over a bundle from another
  source is refused (`--force` too): `chi bundle upgrade <new source>` switches the source and says
  `Source changes: <old> → <new>`. A name chi ships (`guardrails`, `samagotchi-system`, …, in any letter case)
  installs only from chi's own copy unless `--force`, and a name that differs from an installed one only in case is
  refused.
- A bundle's symlinked memory is no longer installed: a tar, zip or git repo whose `notes.md` linked to another file
  (`~/.ssh/…`, an API key) copied that file into the memories the model reads. It is skipped with
  `notes.md is a symlink (not installed)`; a linked hook or guardrail rule is skipped too, and a linked plugin or
  script fails the install.

### Added

- `/stats`, `chi sessions stats` and the web's ctx tooltip split tokens, cost and speed per model after a `/model`
  switch: a row per run of turns on one model, each switch's prefill under it, and a total.
- Docs: [chi-nah](https://github.com/dm1try/chi-nah), an external guard bundle, in docs/guardrails.md.

### Changed

- A bundle installed from a git URL is named by its manifest's `name:` (it took the repo's name), so a URL install and
  a local copy are one bundle. One installed by URL before this under a different repo name: `chi bundle uninstall
  <repo name>`, then install it again (chi says so).
- The `core` and `dev` profiles require the chi their members need (0.60.0 and 0.72.0).

### Fixed

- After `/model` the ctx % no longer shows the old model's window: it uses the new model's window at once, or shows
  `ctx ?` (tooltip `Context window unknown until the next request`) until the window is known. The same for a session
  resumed or woken on another model.
- `/stats` no longer counts a `/model` to the same model on another host as a re-prefill.
- Web: switching sessions while a command or a restored prompt re-reads no longer draws it in the session just
  opened; a command's answer no longer clears another session's draft; such failures are a toast, not an alert.
- `chi bundle install|upgrade`: an invalid or missing `manifest.yml` fails with one clear line (no backtrace, no
  "falling back to install"); a manifest `name:` that is a path is refused; a plain re-install keeps the record of
  files the bundle stopped shipping, so the upgrade it suggests trashes them; `chi bundle upgrade` with no source
  prints the full usage line.
- codex-peer: a send no longer hangs when `codex queue` exits but leaves a process holding its output; it stops
  after 10 s and says the message may already be queued.

Update with `chi update` (the system bundle 0.76.0, `core` 0.3.1, `dev` 0.5.1, `codex-peer` 0.3.2), then restart
`chi web`.

## [0.75.0] - 2026-10-17

### Changed

- Web: a session chain's links are numbered `#N` instead of `day N` (the chip `↩ #3`, `#2 of 3`; its popover's rows),
  since a chain may be continued several times a day. The info bar's ← / → show the neighbour's time (`← 09:12`) when
  it started on the open link's day, else its date, with its full start in the tooltip; a popover row adds its time
  when another link of the chain started the same day. The carry note names the previous link's start with its time
  (`This session continues 3fa2c1d0 (2026-10-17 09:12), …`).

### Fixed

- `chi bundle install` / `upgrade` no longer make a bundle repo's README, CHANGELOG, LICENSE, CONTRIBUTING,
  CODE_OF_CONDUCT or SECURITY file a memory, and a manifest whose `files:` lists memories installs only those (an
  unshipped name warns). An upgrade moves such a file an older install made a memory to the trash. Older chi still
  installs every top-level `*.md` (`requires_chi` doesn't gate memories): a bundle for it too names its readme
  `README.markdown`. `rake bundles:check` fails a shipped bundle's `*.md` that its `files:` doesn't list.

Update with `chi update` (the system bundle 0.75.0), then restart `chi web`.

## [0.74.0] - 2026-10-17

### Changed

- Web: a closed step's title and an answered question card's two-line copy of the reply that asked it show that
  reply's text without its markdown syntax ("## Decision needed", "**A**", `` `port` ``, `[text](url)` read as plain
  words); the step's body and the card's open copy stay as written.

### Fixed

- mcp bundle 0.7.1: an MCP server that ignores its stdin's EOF no longer outlives a chi killed with `kill -9` (or
  crashing past Ruby): a watchdog in the server's process group stops the group when chi's end of its pipe closes.
- A relative `XDG_STATE_HOME` or `XDG_CONFIG_HOME` is taken from the current directory: with a relative state dir,
  an `execute` still running at its limit was killed instead of handed over as a task.
- A worker started in a session's folder (by `chi`, `chi web` or `chi send`) gets the starter's `XDG_STATE_HOME` and
  `XDG_CONFIG_HOME` made absolute: a relative one no longer points it at another state or config dir.
- `chi desktop install` / `upgrade` bake a relative `XDG_STATE_HOME` or `XDG_CONFIG_HOME` into the helper's launch
  file made absolute: launchd starts the helper in `/`, where it pointed at `/<dir>`.
- `execute` and `task_create` pass a relative `XDG_STATE_HOME` or `XDG_CONFIG_HOME` on to their commands made
  absolute: a `chi send` run in another `cwd` no longer reads another state or config dir.

Update with `chi update` (the system bundle 0.74.0, mcp 0.7.1), then restart `chi web`.

## [0.73.0] - 2026-10-16

### Added

- Web: the stage's asking text (a question's or approval's reply) renders as markdown with clickable links when
  `web.markdown` is on, and so does a resolved question card's copy of it once the card is opened; their
  `path:line` refs are links with markdown off too.

### Changed

- Web: `continue →` fills the new link's composer with the previous link's own first message when that link was a
  continuation itself (else `Continue where we left off.`), so a chain's opener comes back on every link; a chain
  link's top bar and tab show its card's title whatever opener it was sent.
- Web: http(s) URLs in a hook's notice line (source-links' `sources:` line with markdown off) are links; they open
  in a new tab.

### Fixed

- A `task_create` task given a `cwd`, or running `cd`, recorded `failed` / `process_ended_without_exit_code` even
  when it succeeded (its exit code was written relative to the shell's directory); a task killed by a signal now
  records 128 + the signal.

Update with `chi update` (the system bundle 0.73.0), then restart `chi web`.

## [0.72.0] - 2026-10-16

### Added

- A toolkit can carry a prompt text (`toolkit.kits.<name>.prompt:`, `chi.toolkit … prompt:`): the sessions on it
  get it in their system prompt, others don't; `/toolkit`, `/stats` and the web's tools chip show it. `delegate`
  can start a child on a named toolkit (`toolkit:`). The coordinator bundle (0.5.0) declares a `coding` toolkit
  (`child`'s tools plus "Be concise in your responses" and "Show file paths clearly when working with files"),
  and its skill starts build and fix children on it.

### Removed

- `SAMAGOTCHI_HOSTS_JSON`: chi no longer reads it (workers stopped inheriting it in 0.64.0). Hosts come only from
  config.yml's `hosts:`; one still exported in your shell is ignored.

### Fixed

- Attached TUI: a turn of images alone sent from the web names each image once while you watch it start (or join
  it running), not twice.
- Attached TUI: joining a session shows a call the guardrails denied as `blocked`, as it showed live and as the
  web shows it, instead of `error`.
- Web: an answer's file ref outside the session's folder is dropped from the end-of-turn re-read of a running
  session too, as a reload drops it, instead of showing until the reload.
- Plugins: a turn no longer fails with "can't add a new key into hash during iteration" when a plugin's
  `replace_tools` registers a tool while a page reads the session's settings (no MCP server loaded).
- `call_tool` given the bare name of a tool the session declares (`read`) answers at once that it's declared and
  should be called directly, instead of first waiting for every MCP server still starting.
- Web: a `/model`, `!command` or chip change still in flight when you open another session no longer acts on
  that one: it no longer marks it as held by a terminal, puts the failure in its history or follows its worker,
  and a card's action button no longer follows it either; an after-turn hook's answer re-read no longer lands in it.
- Web: a stop the server refuses (the stop button in the session bar) now says why in a toast instead of nothing.
- Web: a failure the server explains (a refused `/model`, send, archive, attach…) shows its words alone, without an
  HTTP status after them (`a terminal chi holds it`, not `… (409)`); the status shows only when the server gave no words.
- Web: opening another session right as a finished turn slides into the history no longer shows that turn in the
  new session's history, and its "Loading…" line stays until the session is drawn.
- Web: opening a chip's popover (llm ctx, thinking, reasoning history, attached context) closes the one already
  open, instead of leaving both open.
- The empty-answer retry note asks the model to continue the task (its next tool call) or answer if it is done,
  instead of "answer the user's last message now, briefly", which made a mid-task model stop before its last steps.

Update with `chi update` (the system bundle 0.72.0, coordinator 0.5.0, claude-peer 0.4.1, codex-peer 0.3.1), then
restart `chi web`.

## [0.71.0] - 2026-10-15

### Changed

- Web: an `execute` row, and a `task_wait` row showing its log's last lines, now shows the end of its output (a
  test run's summary, a failing exit line) instead of the start, without the success `exit: 0` line or a lone
  `stdout:` label; the whole output stays on hover.
- `task_wait` on a task that finished now returns the last lines of its log too (`output_tail:`, `tail_lines` of
  them, 10 by default), as a timed-out wait does: a test run's summary or an error is there without reading the
  log; its web row shows them.
- Web: a page opened mid-turn (or reconnecting) gets each tool's output cut as a reload does (2000 characters),
  so a joined row matches the reloaded one and the snapshot is smaller.
- Web: a tool row whose call the guardrails corrected shows its output without the `ran as: …` line inline (it
  stays on hover).

### Fixed

- A command a signal ended (a segfault, an OOM kill: its result ends `exit: ` with no number) is read as finished:
  a long output's cut keeps its exit line apart and tells the model not to rerun it (the saved file is the whole
  output), and its web row shows the output's end as other failed commands' do.
- `chi sessions`: a `--days`, `--keep` or `--limit` that isn't a whole number (`--days=abc`) is now a usage error
  (exit 2) instead of being read as 0, which turned `prune`'s age limit off; the usage now lists `clean --all`.
- `full` with `--no-tool call_tool` (or `find_tools`) and no MCP server no longer adds a "Not loaded in this
  session" line to the system prompt nor a web toolkit chip: there call_tool reaches nothing, so nothing is left
  out.
- A `toolkit.kits` entry with a key other than `base:`, `add:` and `remove:` (a typo, a `tools:` list) now warns
  (once, as the toolkit's other config warnings) instead of being ignored silently; the kit still loads.
- Attached terminal: a session's reloaded tool rows read each result as the live row did: a command handed over
  as a task is no longer shown failed because its output so far had `exit: 1`, and a failed `execute`
  (`Error: …`) is no longer shown done.
- A `task_wait` row is marked stopped only by the wait's own status, not by a `status: stopped` line the task's
  log printed.
- A `task_wait` whose task failed (exited non-zero, or without an exit code) is now marked failed in the web and
  terminal rows and counted in the turn's "(N failed)", as a failing `execute` is.

Update with `chi update` (the system bundle 0.71.0), then restart `chi web`.

## [0.70.0] - 2026-10-15

### Added

- Peer bundles: the `/claude` and `/codex` status cards say when the peer's installed chi-peer skill differs from
  this bundle's (`install-skill`, Replace, then pair again).

### Changed

- Peer bundles (claude-peer, codex-peer): a peer's `VERDICT OK` answer now wakes chi once to close the round, so chi
  carries on with what waited on it (another peer, the next step) or tells you what was agreed, instead of waiting
  for your next message. That turn counts toward `session.max_wakes`, not `context.peer_turns`. Run `/claude
  install-skill` and `/codex install-skill` (Replace) after `chi update` for the matching skill text.
- Peer bundles: a peer's answers now come as `claude-outbox` / `codex-outbox` (were `claude-review` /
  `codex-review`), to pair with `claude-inbox` / `codex-inbox`. After `chi update`, run `/claude install-skill` and
  `/codex install-skill` (Replace), then pair again from Claude or Codex: until then a new pair loses the peer's
  answers, and an existing pair's answers don't wake chi as a peer's. Then remove the old source:
  `chi context rm claude-review <id>` / `chi context rm codex-review <id>`.
- A long `execute` result now keeps its last lines (where test summaries and errors are) as well as the first, and
  the whole output is saved in the session's folder (`tool_output/`, kept as long as the session, the newest 50); the
  model is told the file's path, so it reads that instead of running the command again. A long `task_wait` result
  keeps its end too and names the task's log, and a long reply from a delegated session keeps its conclusion and
  names the child's reply file. New setting
  `execute.cut_head_chars` (default 1000): how much of the start such a result keeps.

### Fixed

- Web: a long tool output's hover text after a reload (or a mid-turn reconnect) keeps its end too, not only its
  first 2000 chars, so an `execute`'s test summary and exit line stay visible; a `read` still shows its start.

Update with `chi update` (it upgrades the bundles too): the system bundle 0.70.0, claude-peer 0.4.0 and codex-peer
0.3.0. Then run `/claude install-skill` and `/codex install-skill` (Replace), pair again, and restart `chi web`.

## [0.69.0] - 2026-10-14

### Added

- Web: a new chain link (continue →) shows the model picker in its composer until its first turn, so the next link can
  start on another model or provider; the continue toast shows the fallback warning when the previous model's host is
  gone.
- Built-ins a session's toolkit leaves out are reachable: `find_tools` searches them (group `chi`) beside MCP
  servers' tools, and `call_tool` runs them through the usual guardrails as the real call. `remove:` /
  `--no-tool` / `/toolkit remove` stay hard.

### Changed

- find_tools' description and its `server` parameter (now `group`) changed: sessions with MCP servers read their
  prompt again once. So do sessions on `lean`, `child`, `coordinator` or a kit based on them: they now declare
  `find_tools` and `call_tool`, and their not-loaded line changed.
- A toolkit based on `lean` or `child` (a `toolkit.kits` entry, a bundle's `chi.toolkit`) no longer keeps the
  built-ins its base leaves out from the model: they're reachable through `find_tools` / `call_tool`, guarded as
  themselves. Name one under `remove:` to keep it out.
- Guardrail rules on `call_tool` no longer see calls of chi's own tools made through it; they match the tool's own
  name.
- Shipped bundles: a change that needs a newer chi marks the manifest `requires_chi_next` instead of raising
  `requires_chi`; `rake release:bump` raises it to the released version and `rake release:check` fails on a marker
  left over.
- `/toolkit remove X` on a tool the toolkit leaves out is saved (it makes X unreachable). `/toolkit add X` then
  `/toolkit remove X` now removes X (it used to go back to the kit's default), and a remove then an add declares X.
- The `child` toolkit also removes `delegate` and `delegate_result`: a child on it can't start children, even
  through call_tool.

### Fixed

- A TLS handshake blip on a gateway (`SSL_connect … unexpected eof`, a reset mid-handshake) is retried like other
  network errors instead of failing the turn at once; a certificate chi doesn't trust, a certificate for another
  name, or an `https://` base_url on a plain HTTP port fails at once, saying what to check (`SSL_CERT_FILE`, the
  host's base_url).
- A bundle tool named like an MCP tool (`mcp_fs_read`) no longer takes `call_tool` calls of that MCP tool out of
  `mcp_*` rules.
- Web: on a phone the start page's model, thinking and LLM context chips wrap instead of being cut short; a toast no
  longer covers a fresh link's open model panel; the family popover's status dots keep pulsing in step.

## [0.68.0] - 2026-10-14

### Changed

- Web: the settings popovers' selects (thinking level, LLM context strategy and apply) look the same in Safari, Chrome
  and Firefox: chi's own box and caret instead of each browser's native control.
- Web: the thinking chip comes before the LLM context chip, on the session bar (think, reasoning, llm ctx, tools) and
  beside the start page's model picker.

### Fixed

- `/model` while the web or another terminal read `/stats` no longer leaves the new model on the old model's prompt
  profile (its turns formatted for the wrong family until the next `/model`).
- Web: the sessions strip no longer blinks when a session updates: a card fades in only when it is new to the list,
  and a running or waiting card's dot keeps its pulse through the redraw. All sessions no longer re-fades on every
  update or search keystroke either.

Update with `chi update` (the system bundle 0.68.0), then restart `chi web`.

## [0.67.0] - 2026-10-14

### Added

- **Desktop helper: agents in tmux panes**: with `tmux.enabled: true` (then `chi update`) the panel lists agent CLIs
  running in tmux panes, in any terminal, beside kitty's, and pastes into them with or without Enter (a pane in copy
  mode is taken out of it first). `tmux.binary` defaults to the tmux on chi's PATH when the launch file is written;
  `chi update` warns when there is none. `ChiHelper --kitty` is now `--agents` (the helper's internal seam). See
  docs/desktop.md, "Agents in kitty and tmux".
- **Continue on another model**: `chi send --new --continues ID --model NAME` and the web API's `POST /api/sessions`
  with `continues` and `model` start the next link of a chain on that model (its host checked first, nothing
  archived on a refusal). See docs/sessions.md, "Session chains".
- **Host API keys from the macOS Keychain**: with the variable a host's `api_key_env:` names unset, chi reads the key
  from the login Keychain (service `chi`, account the variable's name), so the desktop helper's sessions and model
  list, launchd and cron reach keyed hosts. Store a key with `security add-generic-password -s chi -a VAR -w`.
  `chi self` says `VAR (keychain)`, `chi desktop status` has a `host keys` row, and install/upgrade warn about keys
  the helper won't get. `SAMAGOTCHI_KEYCHAIN=off` turns it off. See docs/configuration.md, "API keys from the Keychain".
- **The peer loop**: chi and a paired Claude Code or Codex session can go back and forth on a part. A peer's answer
  wakes chi up to `context.peer_turns` (default 3) turns in a row, within `session.max_wakes`; chi fixes what it
  flagged or replies with `claude_send`/`codex_send`; an answer whose verdict is `VERDICT OK` arrives as a note and
  ends the round; only a message typed in the web or a TUI starts the count again (not `chi send`). The wake note
  frames the answer as the peer's advice, within your task; every other source keeps its guard line. Plugins
  declare a peer's source with `chi.peer_source`. See docs/context.md, "Peer sources: the peer loop".

### Changed

- **claude-peer 0.3.0 and codex-peer 0.2.0** join the peer loop and need chi 0.67.0 (`chi update`, then `chi bundle
  upgrade claude-peer` / `codex-peer`, and `/claude install-skill` / `/codex install-skill` again for the peer's
  side). Both are now built on `Samagotchi::Plugin::Peer`, one shared base; their texts are unchanged but for the
  peer loop's.
- `session.max_wakes` caps every wake turn in a row (delegate reports, attached context, peers); the docs said
  delegate reports only.
- **MCP: `find_mcp_tools` and `mcp_call` are now `find_tools` and `call_tool`**, chi's own tool index's (the mcp
  bundle publishes its servers' tools into it: `chi.tool_source`, docs/plugins.md). Run `chi bundle upgrade mcp`
  (mcp 0.7.0) to get it; an older mcp bundle keeps its own two tools on this chi. Search, calls, lazy starts and
  `/mcp` work as before. Rename `tool: mcp_call` in guardrail rules and hooks, and `mcp_call` in loop-guard's or
  check-in's `ignore_tools` in config.yml, to `call_tool`; rules on `mcp_*` keep working (they match the MCP
  tool). Approvals saved for MCP tools (keyed `mcp_call>…`) no longer match: each MCP tool is asked about once
  more. The two tools' new names and place in the tool list re-prefill an MCP user's prompt once.
- A continue whose previous link's model names a host config.yml no longer has (or a disabled one) starts the new
  link on the default model with a warning (`chi send: warning: …`, the API's `model_warning`) instead of being
  refused.

### Fixed

- Web: a session opened (or switched to) shows its live worker's features at once: the queue link on the delivery
  line, the task-stop button, Alt+Enter's queue and the stale-worker badge with Restart no longer wait for the
  session's next change.
- Web: a switch starts the open session's page state over: a "copied ✓" on the info bar no longer carries into the
  next session, a Restart under way in one session no longer blocks Restart in another, and a worker woken after a
  failed load streams from its start, not from the previous session's cursor.
- Web: a send stays with the session it was sent from: switching sessions while its images upload no longer sends the
  prompt into the other session, and an image whose send failed in one session is uploaded again when it is sent to
  another (it was refused there as an unknown image).

Update with `chi update` (it upgrades the bundles too): mcp 0.7.0, claude-peer 0.3.0, codex-peer 0.2.0 and the
system bundle 0.67.0. Then restart `chi web` and run `chi desktop upgrade` for the tmux support.

## [0.66.0] - 2026-10-14

### Added

- **Plugin annotation actions** (web): `chi.annotation(label, command:, template:, send:)` adds a pill to the
  selection bar that prepares a command line of the plugin from the selected text (`{quote}`, `{text}`, `{source}`):
  it fills the composer (an earlier draft stays under the quote), or with `send: true` sends at once. Up to 3 inline,
  the rest behind `⋯`. See docs/plugins.md, `chi.annotation`.
- claude-peer 0.2.0: **Confirm with Claude** in the web's selection bar fills `/claude validate` with the quote;
  `/claude validate|context` titles a quote by its first quoted line, not its `From …:` label.
- The codex-peer bundle (in the dev profile): claude-peer for an OpenAI Codex CLI session. Codex pairs (its
  `chi-peer` skill, installed by `/codex install-skill`), the `codex_send` tool and `/codex validate|context|last`
  send it a part of the work with `codex queue` (killed after 10 s, never a hang), and Codex's answer comes back as
  the `codex-review` context; **Confirm with Codex** in the web's selection bar. Codex's sandbox needs chi's
  context folder in `writable_roots` (the install card shows the line). See docs/plugins.md, "The codex-peer bundle".
- **Toolkits**: a session's toolkit names the tools its prompts declare. chi ships `full` (every built-in, the
  default), `lean` (the file, shell, memory, task, question, `web_fetch` and `context_read` tools: ~1.4k tokens
  fewer) and `child` (`lean` with `send_note`, without `memory_write`); config's `toolkit.kits` and bundles
  (`chi.toolkit`) add their own. Pick one with `toolkit.default` / `toolkit.child`, `chi --toolkit NAME` (with
  `--tool` / `--no-tool`, also on `chi send --new`) or `/toolkit NAME | add TOOL | remove TOOL`. It is saved in the
  session when it is created and kept by continues and forks; a change applies at the next turn's start. A left-out
  tool is named in one prompt line, and a call to it is refused before the guardrails. The web shows a session not
  on `full` as a `tools` chip. See docs/configuration.md, "Toolkits".
- Plugins: `ctx.toolkit` and `ctx.use_toolkit(name)` (before the session's first reply). The coordinator bundle
  (0.4.0) declares the `coordinator` toolkit (`lean` + `delegate`, `delegate_result`, `list_sessions`), and
  `/coordinate` puts a fresh session on it.

### Changed

- A command's name may be followed by any whitespace, a newline too: `/foo` on its own line with text under it
  runs `/foo` with that text, in the terminals and the web (before, only a space did).
- Web: a command refused as busy mid-turn comes back into the composer (it was cleared when sent).
- A delegate child is told to report what should change (a wrong memory or skill, instructions that led it astray)
  in its reply instead of writing memories (`delegated.md`).

### Fixed

- `dialect: fireworks` hosts: the web's ctx meter no longer reads 0% while an answer streams (Fireworks' first stream
  event carries all-zero usage; its counts come at the end).

**Still open:** the Claude 5.x "bound to a different conversation" 400 on Anthropic Messages hosts (see 0.65.0); its
recovery comes in a later release.

Update with `chi update` (the system bundle moves with the gem; claude-peer 0.2.0, coordinator 0.4.0, and the dev
profile 0.5.0 with the new codex-peer 0.1.0).

## [0.65.0] - 2026-10-13

### Added

- **Anthropic Messages hosts** (`api: anthropic`): streamed text and thinking, native tool use, images, usage with
  cache reads and writes, thinking blocks replayed verbatim (also after `--resume`; `reasoning_history` defaults to
  `all` there). A new host key `auth: bearer|x-api-key` (any host) picks the header the key goes in. Thinking levels
  map to Messages' thinking (`off` disabled, `low`/`medium`/`high` adaptive at that effort, `default` nothing), with
  fallbacks when a host refuses a field. Recaps, `ctx.ask_model` and broadcast triage work there too. See
  docs/configuration.md, "Anthropic Messages hosts". **Known limit until the next release:** Claude 5.x models
  (Opus, Sonnet and Haiku 5.5, Fable 5.1) may stop a turn with a 400 "… bound to a different conversation" after the
  history changed under their thinking blocks; the next release adds the recovery.
- `dialect: fireworks` on an `api: anthropic` host, for Fireworks directly or behind a gateway: Bearer auth, no
  thinking `display`, no `cache_control`, and `x-session-affinity` for cache routing. `chi self` names it.
- A provider's refusal (Messages `stop_reason: refusal`, or an empty `content_filter` stop) ends the turn with
  `no answer: refused by the provider (category)` in every UI and isn't retried. A `content_filter` stop after some
  text keeps the text, marked `[cut off by the provider's content filter]`.
- Web composer: a row above the text field shows the keys while idle and, while a turn runs, where a message sent now
  goes in (after this thinking step, tool call or answer, with its clock), with `cut in now` and `queue for after the
  turn` links. Alt+Enter (Option+Enter) queues. See docs/cli.md, "Typing during a turn".
- Terminal: while a turn runs, the status row ends in `· typing goes in at the next step (/cut, /queue)`.

### Changed

- Web: a message queued for after the running turn sits below the running turn's card, not among its rows, also
  after a reload.
- A chat host that refuses a sampling field (`temperature`, `top_p`, `top_k`) gets the step again without it instead
  of the turn failing; on `api: openai` hosts such a 400 no longer turns reasoning off.
- A Splash or Fireworks model's vision comes from its model list instead of reading "unknown".

### Fixed

- A server error without a numeric code is classified by its type: an invalid request fails at once instead of being
  retried, an unknown model (404, `NOT_FOUND`) is no longer retried, a `timeout_error` is a 504.
- Anthropic's context-overflow 400s ("prompt is too long", "input length and `max_tokens` exceed context limit")
  roll the turn back and report it as too long for the context window, also through a gateway on the OpenAI path.

Update with `chi update` (the system bundle moves with the gem).

## [0.64.0] - 2026-10-13

### Added

- `/queue TEXT` during a running turn now works in an attached terminal and the web composer too, as it did in the
  plain REPL: TEXT runs as a turn of its own after the running one, instead of merging into it (`(queued: runs after
  this turn)`). A session whose worker is older than this says to restart it rather than steering the turn. See
  docs/cli.md, "Typing during a turn".
- `chi send --queue`: the message runs as a turn of its own after the running turn instead of merging into it, and
  `chi send --queue --wait` waits for that turn's own answer (a running turn no longer refuses it; the running turn's
  reply, end and questions are not the answer). Each turn's reply file now carries its message's id. See
  docs/sessions.md, "Sending a message", and docs/sub-agent.md.
- Plugins: `ctx.sessions.send(id, text, delivery: :queue)` runs the message as a turn of its own after the session's
  running turn; `delivery: :cut` raises (plugins never cut). See docs/plugins.md.

### Changed

- Plain REPL (`--no-shared`): the lines a turn left over (a steer it didn't merge, `/queue` lines, image lines, commands
  that wait) run in the order you sent them; before, an unmerged steer ran ahead of a `/queue` line typed earlier.
- A message with images sent during a running turn no longer holds back the text lines sent after it: they go in at
  the turn's next step as usual, and the image message still runs as a turn of its own after it.

### Fixed

- Stopping a session mid-turn (`chi sessions stop`, the web's stop, a parent stopping its delegate) cancels the turn
  with its own reason, `session_stopped`, instead of the user's Stop: the turn's line reads "canceled (session
  stopped)", a command it was running "stopped as the session was stopped" (slow-commands 0.2.2 counts it as
  stopped, not slow), and `chi send --wait --format json` reports `cancel_reason: session_stopped`.
- A delegate (and any worker a session's own commands start, such as `chi send --new`) reads `hosts:` from config.yml
  as it starts, so it sees a host added or changed after its parent's worker started; before, it got the parent's
  start-time hosts through `SAMAGOTCHI_HOSTS_JSON`, which workers no longer inherit (one set in your shell
  applies to that chi process only; put hosts in config.yml).
- Web: a step that only called plugin tools with a verb label is titled by the label ("echoing"), not "working
  with echoing"; among other tools such a call is named by its tool ("working with read, echo").
- Web: a send from a stale tab into a session deleted meanwhile goes back to the start page with a "was not
  found" notice, the line kept in the composer, instead of an alert.
- `chi send`, the web composer and a plugin's `ctx.sessions.send` now report a message the session's worker refuses
  (a 4xx answer such as a delivery it doesn't run) instead of writing it as an input file the worker would merge
  anyway; a body over the worker's size limit still goes in as a file, as before.
- `chi answer`, `chi send --wait ID` (no message) and `delegate_result` wait for the reply of the turn they are about
  (the answered turn, the running turn, the follow-up's turn), not a newer one queued behind it; a Continue of the
  step-limit question gets the continued turn's reply, and a Stop ends the wait as `not_continued`. Workers older
  than this keep the old behaviour.

## [0.63.0] - 2026-10-13

### Added

- The claude-peer bundle (in the dev profile): pair a chi session with a Claude Code session you work with, and
  the `claude_send` tool sends Claude a part of the work (a plan step, a diff, a finding) to validate, as context or
  with a question; Claude's answer comes back as the `claude-review` context. `/claude validate|context <text>` and
  `/claude last` send without the model, `/claude` shows whether a Claude is paired, and `/claude install-skill`
  installs Claude's `chi-peer` skill, which pairs ("pair with chi <id>"). See docs/plugins.md, "The claude-peer
  bundle".
- Plugins: `ctx.context.list` gives each source's last `summary:` too. See docs/plugins.md, "Attached context".

### Fixed

- Attached context: a source added with `chi context add NAME --push` now wakes an idle session when its first
  push asks to (`"wake": true`); before, only later pushes could.
- Plugins: `ctx.context.list` returns `[]` for a new session whose file isn't saved yet (a plugin command before
  the first turn) instead of raising "Session not found".
- An after_turn hook's file refs on the answer (`event[:refs]`) must be under the session's folder, as a plugin
  tool row's are: a file elsewhere is refused (and logged), and a stored one is dropped when the answer is shown.
- loop-guard (0.3.8): the card for a turn it stopped prints under the blocked call's row in the terminal, not
  before it.
- Attached TUI: joining a session whose last turn was images alone (sent from the web) names each image once, not
  twice.
- Attached TUI: text you had typed when the step-limit question opened comes back at the prompt once you answer
  it, instead of being lost.
- `chi -p … --non-interactive` says so on stderr and exits 1 when the iteration limit cuts the turn short, instead
  of exiting 0 with the partial text as if it were the answer.
- `chi --no-shared --resume` drops a question the session's last worker saved and died with, as an attached resume
  does, instead of keeping it in the session file.

## [0.62.0] - 2026-10-13

### Added

- Plugins: `chi.tool(…, refs: ->(args) { [...] })` gives a tool call's web row its refs (a ticket, a PR, a file
  under the session's folder) with their URL actions: the row's title opens the first, its `▾` menu offers the
  rest, on a phone too. Saved with the result, so a reload shows them. See docs/plugins.md, "Refs on a tool's
  row".

### Changed

- Web: the stage view no longer jumps: it keeps its height while a turn runs, its chip stays put when the answer
  arrives, and the finished turn slides away instead of collapsing. The stage floats above the composer (its rising at
  a turn's start moves nothing, and the history behind it glides instead of jumping); content changes inside it (the
  first words of a reply, an answered card, a short answer), so a card you answer stays where it is; it grows with a
  short ease when a card or the answer needs room; its chip is its footer (the steps open right above it); and when
  the turn moves into the history the stage slides away under the composer, then the turn appears there.
- Web: on a phone the top bar no longer gains a row mid-turn when the hidden strip's pill grows ("· 1 waiting"), which
  pushed the whole session down; the pill drops its session count while it says live or waiting.
- Web: while a question or approval waits in the stage view, the stage shows the whole text of the reply that asked
  it, not only its last sentence.
- Web: the model's question or its own approval, once answered, keeps the reply that asked it (a delegate's relayed
  approval, a hook's question and the step limit don't): two muted lines under its `question → answer` line, the
  whole text when the card is open, live and after a reload.
- Web: a finished turn's steps block shows its outline when its steps said something: open, one line per step that
  wrote text (a mid-turn note reads without a click), and each run of tool-only steps folded into one `· N steps`
  line that shows them. Live (both views) and after a reload; a turn whose steps said nothing collapses as before.
- Web: question and approval cards answer from the keyboard. Enter in the response box or on an option submits
  (never Deny or Dismiss), and a new card takes the focus when the message box is empty.
- github-pr 0.5.0: a `path:line` it links in an answer is also a file ref, so the web's ref menu offers the file in
  this checkout (editor, show in turn, copy) and a "PR diff" (or "File at head") action. Needs chi 0.61.0; run
  `chi update`.
- source-links 0.5.0: each ref it links in an answer gets an "Open in <source>" action in the web's ref menu; a
  source's new `kind:` key names its refs' kind (default `issue`). Needs chi 0.61.0; run `chi update`.
- Chat hosts (`api: openai`) keep the running turn's reasoning across a mid-turn steer under `reasoning_history:
  turn`, as native hosts do: a person's line, a plugin's nudge (check-in, agents-md) or a step-limit Continue's text no
  longer drops the reasoning of the replies before it, so the request after it extends the one before and the
  server's prompt cache holds. A `!cmd` run while the step-limit question stands still starts past itself. On a stock
  Qwen template (Splash) the benefit needs `chat_template_kwargs.preserve_thinking: true`; see
  [docs/configuration.md](docs/configuration.md#reasoning-history).

### Fixed

- A turn run in the REPL (`--no-shared`) keeps the answer's display and refs (source-links' and github-pr's links,
  a hook's `present`), so the web shows them when it opens the session; before, the save dropped them.
- A command a signal to chi stopped (a worker's TERM, HUP or INT mid-`execute`) says "stopped by a signal to chi",
  not "stopped by the user"; one it kept from starting says "not run, a signal to chi stopped the turn".
  slow-commands 0.2.1 doesn't count either as slow.
- A turn whose worker was killed (SIGKILL, a crash) keeps its tokens, speed and timings up to its last checkpoint:
  the session's stats count it as a canceled turn (`worker_stopped`); before, they lost it.
- Web: hovering a ref with a ▾ at the very end of a line no longer pushes it onto the next line.
- Web: a failed `+ URL` attach keeps the "why" you typed (it was emptied), and a context chip with the keyboard
  focus keeps it when the chips refresh.

Update with `chi update`: the system bundle 0.62.0, github-pr 0.5.0, source-links 0.5.0 and slow-commands 0.2.1.
Then restart `chi web`.

## [0.61.0] - 2026-10-12

### Added

- Hooks and plugins can attach refs to the answer: `event[:refs].call(match:, kind:, target:, label:, actions:)` on
  `:after_turn`, stored as `display_refs` on the answer (display only: the model never sees them). The web pairs them
  with the answer's links and text: their actions join the ref's menu, live and after a reload. Caps: 200 refs and
  256 KiB per answer; a refused ref is logged as `refs_rejected`. See
  [docs/hooks.md](docs/hooks.md#refs-on-the-answer-display-only).

### Changed

- A ref's values are capped (`Ref`, `RefAction`): a label at most 200 characters, at most 8 actions, a target id
  200 and a path 4,096 characters; an action's id 64 and label 100. An action URL with userinfo
  (`https://user:pass@host/`) is refused, and the web page refuses one too.

### Fixed

- A worker that gets TERM, HUP or INT (`chi sessions stop`, a closed terminal, a process-tree teardown) stops its
  running turn as a Stop with reason `signal` and saves it, then exits; before, the turn and its prompt were lost.
  A stopped session's worker now saves the turn it kept too.
- A worker killed mid-turn (SIGKILL, a crash) no longer loses the whole turn: the worker writes the turn so far to
  the session file with an `interrupted_turn` mark (the prompt as the turn starts, then its iteration boundaries,
  at most every 10 s), so it loses only what came after its last written boundary. The next worker (or a
  `--no-shared` REPL resuming the session) ends that turn as canceled with a note the model reads
  (`cancelled (worker-stopped)`), so the session is idle again.
- Workers outlive whoever spawned them: a worker leaves the spawner's process tree (forked again, `setsid`,
  reparented to init), so a tool tearing down a background `chi send --wait`, or a closing terminal, no longer
  kills it mid-turn (run #43 lost a 169-step turn that way).
- A card shown during a turn by a worker that has since exited comes back read-only: no buttons. A stale check-in
  card's Nudge steered the next worker's turn on every click. Cards shown between turns (github-pr's offer, btw,
  coordinator) keep their buttons.
- check-in nudges once per check-in: repeated Nudge clicks (or `/checkin nudge`) on the same check-in answer
  "check-in: already nudged at N tool calls" instead of steering the turn again. Run #43 got 12 identical nudges.
- Web: a ref's `▾` sits in room the ref makes on hover, never over the next words.

Update with `chi update`: the system bundle 0.61.0 and check-in 0.2.4 (nudges once per check-in). Then restart
`chi web`.

## [0.60.0] - 2026-10-11

### Added

- chi web has a favicon: χ on a blue-to-violet rounded square. Safari showed a "1" monogram before.
- `chi --append-system-prompt FILE` (repeatable) and a config.yml `append_system_prompt:` list: a file's text goes
  into the system prompt after AGENTS.md, in the cached part. A relative config entry is looked up where chi runs
  (`append_system_prompt: [CLAUDE.md]`); the flag's files are saved in the session and kept by forks and continues.
  `/stats` names the prompt's files on a `prompt files:` line.
- An analytics `resumed` mark on the turn record of a step-limit Continue (`resumed: true`; every other turn has
  `resumed: false`). `continue` also marks a reminder's and a wake's turn, so `script/model_notes_report` now counts
  Continues from `resumed`, falling back to `continue` record by record for older files. `:turn_started` and the
  `before_turn` hook payload carry `resumed` too.
- A hook's or plugin's notice can be marked `fallback_for: :editor`: a line naming a file the viewer could open from
  a ref. The web leaves it out for a viewer on this machine with `web.editor` set; a phone and the terminals show it.
- `ctx.prompt_files` for plugins: the files whose text is in the session's system prompt now — the AGENTS.md chain
  and the appended files — as absolute paths in prompt order.
- The `agents-md` bundle, in the `core` profile (core 0.3.0: `chi update` installs it for existing core users):
  a nested `AGENTS.md` of the session's checkout — one in a directory the session doesn't run in, which the
  system prompt never sees — is steered into the conversation the first time a tool (`read`, `write` or
  `edit`) touches a file under its directory, outermost first, once per session, and never re-injected after a
  resume or a woken worker. It never stops generation or thinking, and leaves the chain's and appended
  `AGENTS.md` files alone (`ctx.prompt_files`). Files in another repository, a nested repository or a
  submodule are ignored. Opt out with `skip_agents_md: true`, as with the chain; `bundles: agents-md:`
  settings: `tools`, `max_chars`. See "The agents-md bundle" in docs/plugins.md.

### Changed

- The default step limit (`turn.max_iterations`) is 300, up from 100: most long build turns now finish in one turn
  instead of stopping at the step-limit question. Loops are caught by the loop-guard bundle, and check-in's card
  (at 50 tool calls, then every 50) still says a turn is long without stopping it. `--no-interrupt` stays 1000.
- Started in a subdirectory, chi loads every `AGENTS.md` from the top of the git work tree down to the current
  directory, outermost first, instead of the subdirectory's replacing the root's. A further file is headed with its
  directory ("Project specific description for pkg/:"); a session with one `AGENTS.md` gets the same prompt as before.

### Fixed

- A step-limit Continue no longer drops the turn's reasoning: on a chat host (`reasoning_history: turn`) the
  continued turn sends the earlier replies' reasoning back as before the limit, and on a native host
  (`/completion`) the prompt keeps the run's thought blocks, those before a mid-turn steer too. The model keeps its
  thinking, and the first request after the Continue matches the last one before the limit (before the fix, a local
  27B read most of a 17k prompt again: 24.9 s to the first token instead of 4.0 s). Continue's text is a steer, and on a chat host still starts
  the reasoning afresh from it. After a `/model` change while the question stands, the Continue starts afresh.

Update with `chi update`: the system bundle 0.60.0, the core profile 0.3.0 (now with agents-md) and the new
agents-md 0.1.0 bundle.

## [0.59.0] - 2026-10-11

### Added

- `hosts.<name>.steer_cut_after` and `models.<key>.steer_cut_after`: how long a message sent as a cut waits, per host
  or model (`0` = never, e.g. a slow local thinker); `/model` shows the resolved one.

### Changed

- At its limit (`execute.timeout_sec`, 120 s), `execute` hands a command still running over as a background task
  instead of killing it: the result names its `task_id` and the output so far, and `task_wait` waits for the rest.
  The execute tool's description says so (the prompt changes once: a cached prompt prefix is rebuilt after the
  upgrade). `execute.on_timeout: kill` keeps the old kill. The `!cmd` bang still kills at the limit. Command output
  now goes through log files under the state dir, and the command's stdin is `/dev/null`. On Linux, a command that
  writes through `/dev/stdout` or `/dev/stderr` loses its earlier output (known gap).
- slow-commands bundle 0.2.0 (needs chi 0.59.0): a command `execute` handed over as a task at its limit counts as
  slow, and the "a finished task took …" advice also reads handed-over tasks. A command is now remembered without
  the `time` / `timeout N` wrappers and `env` a model adds (`timeout 300 rspec` and `rspec` are one entry), its
  `X=…` assignments sorted and `NO_COLOR`, `FORCE_COLOR` and `TERM` left out; `/slow-commands` shows each as last
  typed. With `execute.on_timeout: kill`, a `timeout N` past the execute limit is denied up front.
- chi reads a project's AGENTS.md (the name other agent tools read) instead of AGENT.md: rename yours. AGENT.md is no
  longer read. The setting that skips it is now `skip_agents_md` (env `SAMAGOTCHI_SKIP_AGENTS_MD`).

### Fixed

- A `timeout N cmd` (GNU coreutils) that moved to a process group of its own is now stopped with the command: by the
  user's Stop, at the execute limit and by `task_stop`. It used to run on, orphaned.
- A `task_create` the guardrails corrected (its result starts with a `ran as:` line) now counts as the session's own
  task: the turn-end and cancel notes list it, a worker doesn't idle-exit under it, and the web's stop-task button
  works for it.
- Web: a blank line in a read's numbered file lines is empty, not a space, so copying the lines keeps the file
  as it is.

Update with `chi update`: it updates slow-commands (0.2.0: hand-overs and command wrappers). Then restart `chi web`.
If your project has an AGENT.md, rename it to AGENTS.md.

## [0.58.0] - 2026-10-11

### Added

- Web: a ref's menu. A ref with more than one target shows a `▾` on hover (a tap on a touch screen, ↓ on a focused
  ref) with **Open in editor**, **Show in turn**, **Copy path** and, on github-pr's link, **PR diff**; the plain click
  stays the first. **Show in turn** scrolls to the row that touched the file, opens its diff at the line and flashes
  it. It needs no editor, so a phone on the LAN now gets an answer's refs too.

### Fixed

- A session with its own model resumes when the config names no default.model: `chi send`, attached, the plain REPL
  (`chi --resume ID --no-shared`) and `-p … --non-interactive` crashed with "no model configured". `/model clear`
  then says there is no default.
- Web: the LAN access token no longer shows when the web app or a stream proxy is inspected (an error message, a log
  line).

## [0.57.0] - 2026-10-11

### Added

- Web: more refs. An edit or write approval card's path opens the current file at the first line the dry run
  changes, and its diff lines open at theirs, so you can look at the real file before you approve. A read of a whole
  file or a range (not the head/tail preview of a big file) gets a closed `lines 40–60` under its output: opened, it
  shows the text as read with line numbers, and a click on a line opens the file there.
- Web: a `path:line` in an answer or a step's text opens that file in your editor too, when it names a file the
  session's tool rows touched (`app.js:12` names the one touched file ending in it). It links once the turn has ended
  and after a reload; code blocks, links (a PR link stays the PR's) and files the session didn't touch stay text.
- The `slow-commands` bundle, in the `core` profile: an `execute` that ran past its limit (or 80% of it) is remembered
  for the project, and the next identical `execute` is denied once a turn with advice to start it with `task_create`
  and wait with `task_wait` (with how long a finished task of it took, when there is one). `mode: notify` only warns;
  `/slow-commands` lists a project's entries, `/slow-commands forget <n|all>` drops them. See "The slow-commands
  bundle" in docs/plugins.md.
- `after_tool_call` hooks get `call:` (the call that ran), `elapsed_ms:` (the tool's run, nil for a denied call) and
  `result:` (the tool's own text, without the `[tool]` lead, the `ran as:` line or the cap).

### Fixed

- More of chi's internal objects (commands, bootstrap, gem update, the web token) no longer print the environment or
  the web token when inspected, e.g. in a failing spec's output or a debugger: they show every other instance variable
  but the ones holding the environment or token, which print `[redacted]`.
- The host registry and a plugin's `ctx` no longer print the environment (API keys included) when inspected, e.g.
  in a failing spec's output or a debugger: they show host names, addresses, key variable names and models.
- `chi --resume ID --thinking X` whose `/thinking` fails (or waits for the running turn) now says `--thinking`, not
  "could not set the --llm-context".
- The MCP bundle no longer prints a server's env values or command arguments (e.g. a token) when inspected; a failing
  spec or a debugger now shows only the server's state, the command's first word and the env's variable names.

Update with `chi update`: it installs slow-commands (new in `core`, core 0.2.0) and updates mcp (0.6.2: no env
values when inspected). Then restart `chi web`.

## [0.56.0] - 2026-10-11

### Added

- `reasoning_history` (`drop`, `turn`, `all`) on a `models:` or `hosts:` entry, and `SAMAGOTCHI_REASONING_HISTORY`
  for a whole process: which of its own reasoning a chat host's model gets back. `/model` names a configured level
  and `chi self` shows it.
- `/reasoning-history drop|turn|all|default` sets a session's own level (saved; continue and fork copy it); `/model`,
  `/stats` and the web's session bar (a `reasoning` chip, on chat hosts) show it with its source.
- `/thinking` and `/reasoning-history` ask before a change that makes the server read the conversation again (Gemma,
  hosted APIs, a change to or from `all`); `--yes` applies at once. The terminal puts the `--yes` line in the next
  input, the web's reply has an Apply button; `chi send`, `chi -p … --non-interactive` and piped lines apply directly.

### Changed

- A chat host (`api: openai`) now gets the running turn's reasoning back: each of the turn's earlier replies carries its
  reasoning as `reasoning_content`, as Qwen's, Gemma 4's and DeepSeek's templates and the hosted APIs expect
  (`reasoning_history: turn`, the default). A local Qwen thought ~8x less per request with it. `drop` sends none (as
  before), `all` sends every reply's, earlier turns too. A host that refuses it (a 400 about reasoning) gets the step
  again without it, and that model sends none from then on (a notice says so once). See "Reasoning history" in
  docs/configuration.md.
- `/thinking`'s cache note now tells a local chat server (only the tail; the whole prompt for a Gemma model) from a
  hosted one (the whole conversation). The web's thinking chip sends its level with `--yes`.

### Fixed

- A local llama.cpp turn whose connection dropped mid-answer now restarts that step (up to twice) instead of failing.

## [0.55.0] - 2026-10-10

### Added

- Web: refs. A file tool's row (read, edit, write) and the lines of its diff open the file in your editor: they look
  like text until hovered (a dotted underline and `↗`, a diff line's `↗ N`), and a click opens the current file at the
  line read or edited, the diff line's line or the hunk's start. Only a viewer on this machine gets them (a loopback
  request, or this machine on its LAN address); the phone sees plain text. `web.editor` picks the editor: `vscode`
  (the default), `vscode-insiders`, `cursor`, `zed`, `none`, or a URL template with `{path}` and `{line}`. The
  browser and VS Code each ask once to allow it.
- For development: `script/affected-specs`, the spec files to run for a change (changed specs, name matches,
  docs-reading specs, specs naming the changed class), ranked and capped. It isn't part of the gem. See
  [docs/testing.md](docs/testing.md).

### Fixed

- Web: a page that joins mid-turn (or reloads during one) keeps a grep that found nothing as a muted "no match" row,
  as it showed live; it used to lose the mark.

## [0.54.0] - 2026-10-10

### Changed

- Web: the ctx chip is always shown and updates on every request (it used to appear only once the context crossed
  20/40/60/80%): `ctx ?` before a session's first request, with a tooltip saying why, on session cards too. The
  attached TUI's status line gets the same fresh number each request; the model's own `[CONTEXT: …]` line still
  comes only on a rise into a guidance bucket.
- Web: a denied approval's summary line reads `<tool>: <command> → Denied`; the typed reason shows in full in the
  card body (expand the card) instead of being cut off in the summary.
- A grep-family search that found nothing (`grep`/`rg`/`ag`/`pgrep` exiting 1 with no stderr) is no longer a
  failed tool call: it doesn't count in the turn's "(N failed)", the session's tool errors or the skills bundle's
  "fix the skill" nudge, and the web row shows a done mark with a muted "no match". The model still sees
  `exit: 1 (no output)`. Turns saved before keep their "error". (skills bundle 0.1.7; run `chi update`.)

### Removed

- The `context.status_cadence` setting (config key, `--status-cadence` flag, `SAMAGOTCHI_CONTEXT_STATUS_CADENCE`):
  the context status now streams on every request, so nothing reads it. A config.yml that still lists it gets a
  startup warning (`config: unknown key 'context.status_cadence'`) and otherwise loads.

### Fixed

- `chi -p "/cut TEXT" --non-interactive` (and `/queue TEXT`) runs `TEXT` as the turn's prompt, the same as the idle
  REPL does, instead of feeding the model the literal `/cut` / `/queue` words; a bare `/cut` / `/queue` is still
  refused, as before.
- `chi bundle install` / `upgrade` no longer warns "Checksum mismatch for hook <file>: expected ..., got …" for a
  hook whose manifest entry declares no `sha256` (or a `hooks/*.rb` the manifest doesn't list); a declared sha256 that
  differs still warns. (Since 0.53.0.)

## [0.53.0] - 2026-10-10

### Changed

- Web: the `think` chip's level popover is a lit-html template (it was built as an HTML string); it looks and works
  as before.

### Fixed

- `/model X` (and `/model X --default`, `/model clear`, and a successful `/model X --alias NAME`) now carry the
  model's thinking level in the same place the plain `/model` reply does; a switch that fails to persist its alias
  is unchanged.
- `chi bundle build --name <profile>` (an installed profile such as `core`) is refused with a line saying why: it used
  to build a plain bundle of the scope's other memories under the profile's name, without its `includes:` and with
  its trust level, which reinstalled over the profile would lose its members.
- Web: Tab completion in the composer offers `/cut` (`/cu` + Tab); the terminals' own commands (`/stats`,
  `/exit` …) stay out of it.
- `chi -p /stats --non-interactive` (and `/exit`, `/recap` … — the terminals' own commands) is refused with a line
  on stderr, as `chi send` refuses them, instead of going to the model as a prompt; it exits 1 and makes no session.
- A turn that fails on its host under a model alias says what the alias became: `--model splash` (an alias with no
  host) failing on host `main` adds `(splash is an alias: gemma-x on host main)` to the error line.
- `chi sessions prune`, the lazy sweep and the TUI's discard-on-exit no longer crash on a session folder whose
  `analytics.json` or `cards.json` is broken (not JSON or the wrong shape): every caller now keeps that folder like any
  other not-empty one, so one corrupt file no longer stops the whole retention sweep.

## [0.52.0] - 2026-10-10

### Added

- `/thinking` shows the thinking level the next turn runs at and where it came from; `/thinking off|low|medium|high`
  sets the session's own level (saved with the session, first in the order), `/thinking default` unsets it. A change
  waits for the turn's end, and the reply says what it costs the prompt cache. `/model` and `/stats` show
  `low (session)`; a continue and a plugin's fork keep the level, a delegate starts without it.
- Web: a `think` chip in the session bar and on the start page shows the thinking level (`think low · session`); a
  click opens a level select that runs `/thinking` (the start page's choice is for the next new chat only).
- `chi send --new --thinking LEVEL` starts the session with its own thinking level (refused beside `--continues`,
  which takes the previous link's).

### Changed

- `chi --thinking LEVEL` on a run that starts or resumes a session sets that session's own level (saved, above
  `SAMAGOTCHI_THINKING_LEVEL`) instead of the process's; `default` unsets it. `chi web --thinking` stays a default for
  the workers it spawns, below a session's own.
- `llm_context.budget_tokens` (and a model's or host's `llm_context_budget_tokens`) takes `64k` and `off` like
  `/llm-context budget`, with the same range (4k to 10M); a budget out of range warns and is ignored.
- Web: a turn's step is one lit-html template for the live page and a reload (lit-html 3.3.3 vendored in
  `web/public/vendor/`, no build step). A live step no longer keeps an empty narration element, and a plain answer's
  thinking block is drawn fresh from the same template.

### Fixed

- Web: the info bar's session clock ticks during a session's first turn (a session started from the start page
  showed a frozen `session 0ms`).
- Web: `/cut TEXT` in the composer sends TEXT as a cut, as in a terminal and `chi send --cut` (it was refused as "not a
  session command"); with no turn running it is TEXT as a normal turn. `/queue TEXT` during a turn says it isn't
  available in the web yet, instead of that error.
- Web: command bubbles (`/help`, `/model`, `/llm-context` …) stay in place when a `!cmd` or `!rollback` redraws the
  conversation; a reload still drops them (only a `!cmd`'s output is saved).
- Web: a reloaded turn whose messages carry no parts keeps "(called as bash)" on its rows (from the tool records).
- A turn posted with `delivery: "queue"` (the Bridge's and the web's `POST …/turn`) is refused with 400
  `delivery_unavailable` until queueing is built, instead of being acked as queued and then merged at the running
  turn's next step. No chi client sends it.
- An attached terminal runs `/queue TEXT` at the open prompt (no turn running) as a turn, as the plain REPL and the
  docs say, instead of refusing it; it is refused only while a turn runs.
- A `hosts:` entry that fails while it is read is ignored on its own with a warning naming it, instead of every host
  silently dropping (in the process and in its workers); a failure outside the entries is logged.
- A `/thinking`, `/model` or `/llm-context` queued during a turn no longer lets the turn-end warm-up prefill a prompt
  the change then throws away.

## [0.51.0] - 2026-10-10

### Added

- `/cut TEXT` in a terminal (plain REPL and attached) and `chi send --cut` ask the running turn for a cut: a
  generation that has streamed only thinking for `steer.cut_after` seconds is cut (now, or once its thinking passes
  that) and the step starts again with the message. The terminal's dim line and `chi send`'s line say what happened
  (`cut in now`, `cuts in once the thinking passes 20 s`, `cutting is off; goes in at the next step`); `--format json`
  adds `delivery` and `cut`. The Bridge's 202 for a turn names its `delivery` and, for a cut, the `cut` outcome.
- `/queue TEXT` in the plain REPL runs TEXT as a turn of its own after the running one.
- A tool call named `bash` (any case) with `execute`'s arguments runs as `execute`; the logs keep the model's
  own spelling, and the tool row says "(called as bash)" (TUI and web, live and after a reload). `/stats` and
  `chi sessions stats` count such calls by that spelling (`called as: bash=N`, `tool_calls_aliased` in JSON).

### Changed

- A message sent during a running turn (typed in a terminal, from the web, `chi send`, a parent agent) goes in at the
  turn's next step and no longer cuts the model's thinking; only a message sent as a cut does. A line typed mid-turn
  says `(goes in at the next step)`, and `chi send` says `sent (goes in at the running turn's next step)`.
- A call for a tool that doesn't exist no longer gets its own wrong name quoted back (seeing it again made the
  model call it again): shell-like names (`bash`, `shell`, …) get `Error: no such tool. Shell commands run with
  execute (same arguments).` when `execute` is offered this turn, every other name the available-tools list; the
  UI's tool row and the logs still show what the model called.
- Web: the open session's title shows once: in its strip card, or in the top bar when the strip is hidden or the
  session has no card there (an older session, a folded delegate). The composer footer's first-message line and the
  banner that appeared at 20 % context are gone; the memory names stay in the footer's `mem N` chip and tooltip.
- Web: the browser tab names the open session (`<first message> · Chi · <project>`), so several chi tabs read apart.
- Web: the hidden strip's "▾ N sessions" pill counts sessions, the number the "All sessions →" tile shows (it
  counted cards, so a folded family made the two disagree).
- Web: the composer's "Cancel" reads "Stop turn" and the footer's "stop" reads "stop session", each saying what it
  ends.
- Web: a toast (the update notice, an archive's Undo) sits above the open session's composer card instead of over
  its footer, so it never covers the footer's controls (a worker badge's Restart); it follows the card as it grows.

### Fixed

- A bare model id, or an alias with a bare target (`splash: incoai/Qwen3.8-27B-Splash`), in a process that hasn't
  listed the hosts yet (`chi --model splash`, `chi send --new --model splash`, a delegate's worker) goes to the host
  whose saved list (`model_lists.json`, at most a week old) has it, instead of always the default host.
- `chi sessions stats ID --format json` for a session no worker runs lists its newest saved turn (and that turn's
  tool calls) in `turn_records` / `tool_records`, as a live worker's snapshot does, instead of empty lists.

## [0.50.0] - 2026-10-09

### Added

- `chi sessions stats ID [--format text|json]`: a session's cost, tokens and progress without running a model turn:
  a live worker's `GET stats` (waiting up to 3 s), else the snapshot its saved `analytics.json` rebuilds (never
  starting a worker); text prints the `/stats` report headed by `<id8>  <status>  <model>`, json one
  `{session_id, status, live, metrics}` object.

### Changed

- A turn record in `analytics.json` says whether the turn was a step-limit Continue (`continue: true`, else `false`),
  and the model-notes report counts Continues from that mark when the file has it, instead of the older guess (its
  turn records with no prompt of their own), which also counted reminder turns and prompts `!rollback` erased.

### Fixed

- TUI: a tool row whose output the runner cut says so with a dim `[cut]`, as the web's row already marks it.
- `/models` is listed as an anytime command (`mid-turn too`) in `/help` and the web's command list, not the
  per-line `depends` label it got while it always runs mid-turn.
- Web: a host added to `hosts:` (or a `hosts.<name>.models` context window changed) in config.yml while `chi web`
  runs now reaches the session cards' ctx % on their next refresh, not only after a restart; the hub's host registry
  is rebuilt when `hosts:` changes, as the model picker's already was.
- A host listing saved to the state dir when the registry was built with its own env (the spawn-time model check, the
  self report) writes under that env's state dir, not `ENV`'s.
- loop-guard: a dropped stream's step asked again (it streams from the start) no longer reads the dropped attempt's
  thinking as part of the new one — the model re-thinking the same opening after a restart could be cut or stopped
  as "thinking repeats itself". The first `:generation_progress` fire after such a restart carries `restarted: true`,
  and the loop-guard thinking watch starts over on it (loop-guard 0.3.7).
- Web: the live timing line counts up from the first second (tenths of a second while under 10 s, ticking every
  200 ms there) instead of reading "0ms" for the turn's first second.
- Web: the stage trail's items hover their whole text — a flash (a hook notice) its whole line, a call its full
  command when it has one, else its whole truncated text.
- Web: a `!cmd`'s output shows once, as a command bubble: the history renders the saved `!(<command>)` message as
  one (not a user bubble), and a live `command_ran` no longer adds a second bubble after the redraw.
- `chi send` refuses a UI-only command (`/stats`, `/exit`, `/recap`, …) instead of passing it to the worker, which
  doesn't run it, so the line reached the model as a prompt and cost a whole turn; the refusal names
  `chi sessions stats` for `/stats` and sends nothing (exit 1, also with `--new` before a session is created).

## [0.49.0] - 2026-10-09

### Added

- Native Gemma 4 on llama.cpp (with `--mmproj`) sees images: `@path`, `read` on an image and the web's pasted images
  reach it, as they do Qwen 3.6. Before, chi refused with "profile gemma4 has no image template yet".
- Plugins: `ctx.frontend` says what runs the session: `:repl` (the REPL, `-p` without `--non-interactive`),
  `:one_shot` (`-p --non-interactive`) or `:worker` (a session worker: the web, an attached TUI).

### Changed

- github-pr 0.4.0: line links read the PR's files (`gh api`) only in a session worker (the web, an attached chi), not
  in the REPL, `chi -p` or a scratch session, whose answers no web page shows while they run. `bundles: github-pr:
  line_links: always` reads in the REPL and `-p` too; `false` still turns it off. The PR lookup and attach are
  unchanged. See [Line links](docs/context.md#line-links).

### Fixed

- Web: a command queued mid-turn (`/model X`) shows its bubble after the turn's answer once it runs, not among the
  turn's rows above the answer.
- A background task whose process exited and whose pid another process reused since no longer reads as running in
  `task_list`, `task_get` and `task_wait` until a `task_stop`: each read checks the process's start time.
- A continue that died after noting its moved delegates no longer notes them again when the new link's worker
  finishes the move: `move.json` records who was told.
- An attached chi watching a `-p --non-interactive` run says a question there was dismissed because no one could
  answer it (`(dismissed: no one to answer in a non-interactive run)`), as the run itself does, not
  `(question cancelled)`.

Update with `chi update`: it updates github-pr (0.4.0: line links only where the web can show them). If you set
`line_links: true` to get links in the REPL, set `line_links: always` instead.

## [0.48.0] - 2026-10-09

### Changed

- Continuing a session moves its open delegates to the new link instead of refusing: running, waiting, live or with
  an unreported reply, at any depth below. They stay unarchived, fold under the new link, and their reports (one
  each, none lost or repeated) reach it; each gets a note naming its new parent. Only a delegate on an older chi's
  worker (restart it) or open in a chi REPL still refuses the continue. See
  [docs/sessions.md](docs/sessions.md#session-chains).
  - Web: the continue toast counts the delegates that moved (`1 open delegate moved`); `POST /api/sessions` with
    `continues` answers `moved: [ids]`.
  - CLI: `chi send --new --continues` prints `started (continues 3fa2c1d0; 2 delegates moved)`.

Update with `chi update` (no bundle changed), then restart `chi web`. A delegate whose worker started on an older
chi refuses to move until it is restarted.

## [0.47.0] - 2026-10-09

### Added

- Session chains: a session can be continued as the next link of its chain (a day's work after yesterday's, say).
  The next link starts in the same folder, on the same model and LLM context, with a visible note that carries the
  previous link's recap (asked for fresh from a live worker), and the previous link is archived with its delegates.
  A continue is refused while one of those delegates is still open, for a link continued already (no forks), and for
  a folder that's gone. See [docs/sessions.md](docs/sessions.md#session-chains).
  - Web: `continue →` in the info bar starts the next link and opens it with `Continue where we left off.` in the
    composer, not sent. A link continued already links to its neighbours (`← date` / `date →`), and a continue
    refused for open delegates names them, each a link. A chain is one card in the lists, the latest link's, whose
    `↩ day N` chip lists the earlier links (day, date, recap) in a popover; a link titled with the opener shows its
    chain's first title.
  - CLI: `chi send --new --continues (ID|PREFIX|last:ID) [-m TEXT]` (idle without a message); `last:ID` follows the
    chain to its latest link, for a script or a scheduled job.
  - API: `POST /api/sessions` takes `continues: <id>` (with `idle: true` or a `prompt`); a link continued already
    answers 409 `continued` with `next_id`, an open delegate 409 `open_children`. Sessions carry `continues`
    (`chi sessions list` ends such a row with `↪ <previous short id>`; `--format json` and the web summaries too).
- coordinator 0.3.0: `/coordinate end` ends the day. The model brings its `handoff_*` memory up to date (state per
  branch, decisions, verdicts, follow-ups, each open child's id, branch and worktree), keeps it OPEN unless everything
  is done, and gives a short end-of-day report that names the children still running and says
  `/coordinate resume <slug>` for next time. It starts, merges and stops nothing.

### Fixed

- A web message that ended (or began) with whitespace stayed in the composer after it was sent: one sent right
  after Annotate (its quote ends in a blank line), or with a trailing newline or space. The sent text is trimmed,
  and the composer was cleared only when it held exactly that text; it is now compared trimmed too.

Update with `chi update`: it updates coordinator (0.3.0: `/coordinate end`).

## [0.46.1] - 2026-10-09

### Changed

- The terminal and the web word a retry line the same: `↻ retrying (503) in 4.0s, 2/5`, why in parens (the HTTP
  status, the error's short name such as `ECONNREFUSED`, or `stream dropped`), the wait with one decimal, and the
  retry of all there will be. The terminal said `retrying (2/5 in 4.0s)`, the web `↻ retrying (503) in 4 s, 2/5`.

### Fixed

- A question the model asks in a `chi -p --non-interactive` run no longer tells the model the user dismissed it:
  it is told no one could answer (a non-interactive run). The question closes with reason `non_interactive`.
- The web's card for a question closed that way reads "No one could answer (non-interactive run)", not
  "Cancelled (non_interactive)".
- A delegate's report read by a turn that ended canceled is no longer brought a second time when the Engine's
  post-turn work then fails (a full disk, say).
- github-pr 0.3.3: a `path:line` into a vendored copy (`vendor/lib/foo.rb:21`, or `/abs/repo/vendor/lib/foo.rb:21`)
  is no longer linked to the PR's `lib/foo.rb` in the web: an absolute path's part before the PR path must be a
  worktree's root (a directory with `.git`), or no directory on this machine. An absolute path into a worktree, or
  one up from a subdir (`../lib/foo.rb`), still is.
- A step whose stream kept dropping now fails saying how many requests it made ("after 3 attempts"), not
  "after 1 attempts"; one attempt is said in the singular.
- A step that ends on another error after its stream dropped (a 503) counts the dropped requests in that
  error's attempts too, and a step asked again without thinking fields (a host refused them) keeps its count of
  stream drops: it no longer gets two more ask-agains of its own.
- A host that is down is named once in the models list's warning and in `/models` (`gw: connection refused`, not
  `gw: gw: connection refused`).
- A host whose model listing kept failing on network errors is named once too, in the models list's warning, the
  web's and `/models` (`gw: request failed after 3 attempts: …`, not `gw: gw request failed after …`).
- `/stats`' estimated cost names the host whose prices it used (`from hosts.gw.models prices`), not a literal
  `hosts.<name>.models`.
- The config warning for a model price's old `cached` key suggests `cache_read`, its new name.
- The web's ⚠ for a model the server served instead of the one asked now shows on a session opened with no
  worker running too (from its saved analytics), not only while its worker runs.
- A host whose `/v1/models` fails no longer drops the ids declared under `hosts.<name>.models` from `chi models`,
  `/models` and the web model picker: they stay, marked `host down` (greyed in the picker, still pickable;
  `unavailable: true` in the JSON), next to the host's warning. Ids only the host itself lists still drop out.

Update with `chi update`: it updates github-pr (0.3.3: no links from a vendored copy to the PR's file).

## [0.46.0] - 2026-10-09

### Added

- `hosts.<name>.models:` declares the model ids a host serves whatever its `/v1/models` lists (a gateway's
  round-robin ids), as a map of ids or a plain list. A declared `host:id` is never warned about or re-listed at
  `chi send --new` and delegate spawns, and a bare id routes to its declaring host as if listed, before any
  `/models` and in workers too. Two hosts declaring one id warn at start. See "Models a host serves but doesn't
  list" in [docs/configuration.md](docs/configuration.md).
- Declared `hosts.<name>.models` ids show first under their host in `/models` (as `rr/x (config)`, outside the 20
  per host, also on a host that lists nothing), `chi models` (plain names; `--format json` adds `configured: true`)
  and `GET /api/models` (`configured: true`). A host that doesn't answer shows none of them.
- `hosts.<name>.models.<id>.price: {input, output, cache_read?, cache_write?}` (USD per 1M tokens) estimates the
  cost of a generation whose provider reports none, or reports 0. A reported non-zero cost always wins. The estimate
  is saved apart (`cost_estimate` per turn, `cost_estimate_sum` in the totals). See "Prices" in
  [docs/configuration.md](docs/configuration.md).
- `hosts.<name>.models.<id>.served: [ids]` (or `any`) names the models a gateway may answer a round-robin id with.
  Those are no longer marked as served by another model (the web's `⚠`, the status line's `(served; asked …)`,
  `/model`'s `served:`, `/stats`' "(asked for …)"); one it doesn't name still is.
- An estimated cost shows with `~`: `/stats` (`$0.42 reported + ~$0.12 from hosts.<name>.models prices`) and the
  ctx tooltip on the info bar and the session cards (`cost: ~$0.54 ($0.42 reported, ~$0.12 estimated)`).
- The web model picker lists a host's declared ids first under it, noted `config` (the default model keeps
  `default`), with `served by config (hosts.<name>.models)` in the row's tooltip.

### Fixed

- A chat generation whose stream dropped mid-answer (a read timeout or a reset after deltas had shown) failed the
  whole turn: the chat loop now drops the partial reply and asks again for the same step, from the same
  conversation, at most twice, reporting each ask-again as `generation_retrying`, as the transport's retries do.
  A cancel, a provider error, a first-token timeout and a connection refused still fail as before, and a step whose
  retries run out fails the turn with the same error. Each ask-again waits the transport's backoff (`retry.*`),
  which a cancel cuts short, and `retry.max` caps the asks-again (`retry.max: 0` turns them off). Its
  `generation_retrying` carries `restarted: true`: the web's live step, the TUI's activity line, a reload in the
  middle of the turn and the stream hooks drop the partial reply, so the answer shows once.
- `task_stop` could signal an unrelated process group whose leader reused a finished task's pid. A task now records
  its process's start time, and a pid that started at another time is not signalled (the task ends as failed).
- A delegate's report merged into a reminder or continue turn was lost when the turn failed past its loop (the
  turn's own end, say): the turn kept only its start, yet the report counted as read. Its ring now stays, and the
  next turn brings it.
- A delegate wait that relayed a child's approval ran to its timeout when the child ended its turn with no reply
  while the answer was being posted; it now ends there.
- Chi Helper: a send that ended after the panel was reopened wrote its "sent"/"failed" line into the new panel, and
  a success could close it; like a broadcast, it now leaves the new open alone.
- `chi -p … --non-interactive` hung forever when the model asked a question (`ask_user_question`) while its stdin
  was a pipe that stayed open (`sleep 30 | chi -p …`, a parent holding stdin): it waited for an answer line. Nobody
  can answer there, as for an approval: the question is dismissed at once (one line on stderr), the model finishes
  its reply, and stdin is never read. Piped answers without `--non-interactive` (`printf '2\n' | chi --no-shared -p
  …`) work as before.

## [0.45.0] - 2026-10-08

### Added

- Plugins: `ctx.fork?` says whether the session is a fork (`ctx.sessions.fork`: it has a parent and isn't a
  delegate child). See [docs/plugins.md](docs/plugins.md).

### Changed

- Commands sent while a turn runs no longer all answer `busy`. Those that only show something answer at once
  (`/models`, and `/model`, `/llm-context` and `/guardrails` alone). Those that change something (`/model X`,
  `/llm-context strategy …`, `/guardrails revoke N`) and `!cmd` run after the turn, in the order sent with the
  prompts: the terminals say `(queued: runs after this turn)`, the web draws the command's bubble dashed until it
  ran (after a reload too), and the web's `llm ctx` chip can Set mid-turn. A `!cmd` waiting after a canceled or
  failed turn is dropped, so the turn's `!rollback` stays open, and one still waiting when the worker stops is
  answered `dropped`. `!rollback` and `/continue` stay refused (`busy: Ctrl-C the turn first, then !rollback`).
  `/archive` typed during a turn archives once it ends, in the REPL and an attached terminal. `chi --attach ID
  --model X` on a running turn waits for its end. See "Typing during a turn" in [docs/cli.md](docs/cli.md).

### Fixed

- `/stats`, `/model` and the web named no model notes for a fresh session (a REPL's before the first turn, a new
  web or worker session), though its first turn's prompt carries them; they now name the notes that prompt will
  load. A session whose prompt carried none keeps saying so.
- `chi self`'s `model notes` row resolved a note's model overlay from the process's `XDG_CONFIG_HOME` while it
  read the note itself from the env it was given, so the row could count no overlay (or another config's); it now
  reads both from the same env, and passes the fallback key the session's prompt does, so a model typed as an
  alias whose note overlay is keyed by the alias's name shows it — the row agrees with the notes the session's prompt loads.
- In the plain REPL a session command typed at a continue offer (other than `/continue`) was read as an invalid
  answer and lost; it now runs and the offer stays open, as in a worker.
- A session command sent as a message behind queued prompts (`chi send -m "/model x"` after `chi send -m "task"`)
  could be answered `busy` by the next queued prompt's turn instead of running before it; it now runs once its
  own message's turn comes.
- The web's ctx meter under an LLM context budget smaller than the window (`llm_context.budget_tokens`) read the
  percentage of the window after a reload (`ctx 12%`) where live it read the budget's (`ctx 25%`); it now counts
  against the budget both ways, as the `[CONTEXT: …]` line and the status line do, and a generation's final counts
  no longer flip it back to the window mid-turn. The ctx tooltip's context line says so: `context: ~16.0k of the
  64.0k budget, 128.0k window (server)`.
- The web's strip of latest sessions, back from All sessions with the pointer still on it, could keep a waiting
  family behind other cards until the pointer moved: an update that came while All sessions opened was drawn in
  the order held for the pointer.
- github-pr 0.3.1: in `auto_attach: offer` mode a forked session (`/btw keep`, a plugin's fork) now gets its
  `first_prompt` row in `offers.ndjson` (its first prompt after the conversation it started from), as a new
  session does; it got none.
- A resumed or attached session (`chi --resume`, `chi --attach`) drew a turn that failed with its steps kept as its
  prompt and tool rows followed by an earlier step's text, as if that were the answer; the join now draws the line
  the live view left (`✕ turn failed: HTTP 500: boom · 2.0s`, then `  partial progress kept; !rollback restores the
  pre-turn state` when the steps stayed) after the rows, with no answer text, as the web does.
- The web's stage trail: when the ✂ row of an applied LLM context edit landed in its step inside the
  closed cloud it was out of sight and, unlike a hook's notice, flashed nothing. It now flashes in the
  trail for a few seconds, as its row reads (`✂ forgot 2 outputs, stubbed 1 stale read · frees ~4.1k
  tokens (paid off)`), as a hook notice does.
- The web's stage trail: when a message cut a generation that was still thinking, its row (`↪ cut in
  for your message`, `… a message sent with chi send`, `… the parent agent's message`) landed in its
  step inside the closed cloud and, out of sight, flashed nothing. It now flashes in the trail for a
  few seconds, as its row reads, as the ✂ row and a hook notice do.
- `chi send --new --model` and `delegate` warned `host 'h' doesn't list model 'x'` for an id the host serves, when
  the on-disk model list still named the model a one-model server served before it was reloaded: a saved list
  older than 10 minutes that misses the id now re-lists that one host once (bounded at 5 s) and judges again
  against what it lists now, saving the fresh ids. A list from the last 10 minutes is taken at its word, so a host
  that serves ids it never lists (a gateway's round-robin aliases) is not asked on every launch; a re-list that
  fails, times out or lists nothing warns from the saved list.
- The session lists' `ctx %` (the web's session cards, `chi sessions list` and its `ctx 12%` column, the
  `list_sessions` tool's `ctx_pct`) and `/stats`' `context used:` still divided by the window when the session's
  LLM context budget (`llm_context.budget_tokens`) was smaller, where the live meter counts the smaller of the
  two; they now count the same way, and `/stats` says so: `context used:     16000 tokens (25.0% of the 64000
  budget)`.

## [0.44.0] - 2026-10-08

### Added

- LLM context edits are visible: each batch of stubs that reaches the prompt gets a ✂ row in its step, in the web
  and the terminal (`✂ forgot 2 outputs, stubbed 1 stale read · frees ~4.1k tokens (paid off)`), whose web hover
  lists the outputs, a stale stub's reason, a forget's note and kept lines, and the cost. After a reload a stubbed
  output's tool row carries a ✂ mark (`✂ stubbed: superseded by a later read · ~1.0k tokens`, `✂ forgotten: <note>`,
  `✂ forget staged`). The stream has a new event, `llm_context_edited`. See
  [docs/configuration.md](docs/configuration.md) ("LLM context: what you see (✂)").

### Fixed

- Under an `llm_context.budget_tokens` budget without the forget layer (strategy `none` or `stale`), the model's
  `[CONTEXT: …]` line said "of the context window" for a percentage of the budget; it now reads "about 62% of the
  context budget (64k tokens) is in use", and its top bucket no longer asks the model to "summarize aggressively"
  ("context budget critical — avoid large outputs and re-reads, delegate broad work to subagents").

## [0.43.0] - 2026-10-08

### Added

- A new web chat can start under its own LLM context: the start page has an `llm ctx` chip beside the model
  picker that shows the picked model's strategy, and its form (as the info bar's, titled "new chat") sets a
  strategy, apply rule and budget for that chat's first turn on (`llm ctx stale · new chat`). The choice is not
  remembered: it resets after a create, on a reload and when you open a session, and an untouched chip sends
  nothing. `POST /api/sessions` takes
  `llm_context` (`{strategy, apply, budget}` as `/llm-context` words them; anything else answers
  `400 invalid_llm_context`), and `GET /api/models` rows carry each model's `llm_context`. See
  [docs/configuration.md](docs/configuration.md) ("LLM context: a session's own strategy").
- The web's `ctx` chip shows the context window and where it came from: its tooltip gains `context: ~41.0k of
  128.0k tokens (server)`, and the chip reads `ctx ~12%` when the window is chi's 256k default, a guess no server,
  model list or setting gave (the tooltip says to set `window_tokens` for the model).
- github-pr 0.3.0: `bundles: github-pr: auto_attach:` says what happens to the branch's open PR when a worker
  starts: `attach` (the default, as before), `offer` (a card, "PR #42 for branch feat/x", with **Attach** and **Not
  here**, shown once per session; `/pr-attach 42` and `/pr-decline 42`) or `off` (nothing). In `offer` mode the
  offers, what you clicked and each session's first prompt go to a local log, `plugins/github-pr/offers.ndjson` in
  the state dir. See [docs/context.md](docs/context.md) ("Attach, offer or off").
- For plugins: `ctx.context.decline(url:|name:)`, `declined?(name, url:)`, `attach(…, force: true)` (the user's
  explicit choice, past a decline) and `mark_offered(name, hint)` / `offered(name)`, a per-session record that a
  plugin offered a source. See [docs/plugins.md](docs/plugins.md) ("Attached context").

Update with `chi update`: it updates github-pr (0.3.0: `auto_attach`; needs chi 0.43.0).

## [0.42.0] - 2026-10-08

### Added

- Which model notes a session's prompt carried: each prompt build (and `/model`) records them in the session file
  (`prompt_notes`: name, scope, size and a short digest), and they are shown in `/stats` (`model notes:
  model_notes_deepseek (system, 612 chars)`), at the end of `/model`'s line (`; notes: …`, after a switch the new
  model's), as a `notes: deepseek` chip in the web's info bar and as a `model notes` row in `chi self`. Nothing shows
  without notes. See [docs/memory.md](docs/memory.md) ("Model notes").
- For development: `script/model_notes_report.rb`, which groups stored sessions by model and by the model notes
  their prompt carried and compares the calls to the first edit and commit, commits per 100 steps, bare `&` in
  `execute`, the longest run without an edit and the Continues and steers each session needed (`--model`,
  `--since`, `--min-steps`, `--json`). It isn't part of the gem. See [docs/testing.md](docs/testing.md).

### Fixed

- The web showed no failure line after a reload for a failed turn whose steps stayed (new in 0.41.0), so the turn
  looked unfinished; it ends with the same `✕ turn failed: <why>; partial progress kept (!rollback restores the
  pre-turn state)` line as live (from the turn record, which keeps the failure now; a turn recorded before this
  shows none).
- A delegate report could reach the parent's model twice: a reminder or continue turn that failed before any
  progress kept the report it had read, and the next turn brought it again. A canceled continue turn's report was
  never delivered. A report's ring now goes only when the turn that read it stays in the conversation.
- `/llm-context` (the web's `llm ctx` chip, `--llm-context` on `--attach`) against a worker on an older chi answered
  `400 not a session command`; the web (`501 not_supported`) and the attached terminal say the worker runs an older
  chi, with the line that restarts it.

## [0.41.0] - 2026-10-08

### Added

- Model notes: a memory named `model_notes_<name>` whose first line is `models: <globs>|small` goes into the system
  prompt of every session on a matching model, in its own section after the identity memory (all matching notes,
  system scope then project). The habits of one model (or a family, or every small model) no longer ride on an
  identity overlay keyed to one provider's id. `--mute model_notes_<name>` drops one for a session; `memory_write`
  refuses a note without the `models:` line. See [docs/memory.md](docs/memory.md) ("Model notes").
- The guardrails bundle (0.9.0) asks, once at a time and only the user may allow it, before a model writes a memory
  that reaches the system prompt: the identity memory, a model note or an overlay of either, by `memory_write`,
  `write` or `edit`, through a symlink or in any case of the name (`prompt-memory-write`), or a model overlay of any
  memory (`model-overlay-write`). A rule's `memory:` takes `overlay` and `prompt`. Run `chi update` to get it.
- A session's own LLM context strategy, apply rule and budget, before the model's: `chi --llm-context stale,forget
  --llm-context-apply turn_end --llm-context-budget 64k` at start (also `chi send --new`, and `--resume`),
  `/llm-context` in the session (no arguments: each value and where it came from; `strategy`, `apply`, `budget`,
  `default` to unset one, `reset`), and the web's `llm ctx` chip in the info bar. Saved with the session (kept by
  `--resume` and forks, not by delegates); a change applies from the next turn's start, and its reply says what it
  costs (forget on or off re-reads the prompt once; stale turned on stages the reads already superseded as one
  batch; a layer turned off sends its stubs whole again). `/stats` and the turn log show the effective strategy and
  its source. See [docs/configuration.md](docs/configuration.md) ("LLM context: a session's own strategy").
- The memory indexes' size, which every prompt carries in full: `chi self` has a `memory index` row (`system ~2.0k
  tokens (54 lines), project ~1.4k tokens (35 lines)`), and `/stats` and the web's ctx tooltip show what the
  session's prompt holds (`memory index: ~3.4k tokens in this session's prompt (system 2.0k, project 1.4k)`). A
  `memory_write`, `write` or `edit` that takes a scope's index over `memory.index_warn_tokens` (new; default 2500 per
  scope, `0` off) gets one note asking the model to tighten long index descriptions when it has a moment, and not to
  remove or merge memories unless the user asks; a write while already over gets none. See
  [docs/memory.md](docs/memory.md) ("The index's size").

### Changed

- A guardrails rule's `models:` also takes a `|`-separated string (`"small|deepseek-*"`), as
  `guardrails.small_models` does.
- The system prompt's `Model:` line says guidance for this model goes in a model note (it said a memory overlay).
- `memory_write` refuses a memory name with a comma (`memory_read` reads a comma list of names).

### Fixed

- A turn that failed partway (out of credits, a server error, any provider error but a context overflow) after tool
  calls lost them: the saved session held only the failure note, and the prompt went back for a retry that would
  run the task again over files it had already changed. Such a turn now keeps its steps, as a cancel does: the model
  reads that it failed after N tool steps and that its work stays, the prompt is not handed back, and `!rollback`
  still erases the turn (`partial progress kept` in the terminal and on the web; `chi send --wait` and a delegating
  parent read `the turn failed after N tool steps: <why>; its work so far stays`). A turn that failed before it got
  anywhere, or on a context overflow (kept, the conversation would stay too long for the window), is rolled back and
  its prompt restored, as before. Since 0.2.0.
- On a case-insensitive disk a write to the memories' `INDEX.md` (any case) was taken for a memory and added a bogus
  line to the index.

Update with `chi update`: it updates guardrails (0.9.0: asks before a model writes a memory that reaches the system
prompt; needs chi 0.41.0).

## [0.40.0] - 2026-10-08

### Added

- Experimental: the `forget` layer of `llm_context.strategy` (`[stale, forget]`, per model or host as ever). That
  model gets a tool, `forget_outputs`, to forget its own tool outputs: each output shows an id (`[#t41]`), and a
  forget replaces the outputs named with a stub holding the model's note (required; the session keeps the outputs).
  `keep` keeps lines of an output, `restore` brings a non-read one back; outputs of the last `protect_steps` steps,
  and reads of files edited in them unless lines are kept, are refused. The stubs reach the prompt under
  `llm_context.apply`. `llm_context.policy` is the sentence the tool's description carries. Off, the tool list and the
  prompt are what they were. See [docs/configuration.md](docs/configuration.md) ("LLM context: the forget layer").
- `llm_context.budget_tokens` (and per model or host `llm_context_budget_tokens`), off by default: a soft context
  budget the `[CONTEXT: …]` lines count against instead of the window. Under `forget` those lines show
  `~N/M tokens in use` and offer the tool in tiers (a readout, then "tidy once", then "compact settled outputs now"),
  at a turn's start, mid-turn only in the top tier.
- The replay bench's `forget_outputs` strategy asks a model at chi's forget offer and scores its picks, call rate and
  notes (`--forget-model`, `--out`, `--budget`, `--max-cost`).

### Changed

- Web: session cards no longer show the "mem N" chip, leaving room for the delegate chip; the card's tooltip and the
  open session's info bar still list the memories used.

### Fixed

- Web: a session card's hover tooltip (id, update time, status, memories) was empty since 0.35.0.

Update with `chi update`: it updates loop-guard (0.3.6: ignores `forget_outputs`).

## [0.39.0] - 2026-10-07

### Added

- `llm_context.strategy` (default `none`), and per model or host `llm_context_strategy`. `stale` sends a file read
  that a later read of the same lines superseded as a one-line stub; the session keeps the output. With
  `llm_context.stale_edits: true` (opt-in, experimental) a read a later edit or write of the file superseded is
  stubbed too; on the replay bench these cost about 5x the tokens they free in re-prefill, and 26% were needed again
  (against a 6% base rate). No read of a file edited in the last `llm_context.protect_steps` (3) steps is stubbed.
  `llm_context.apply` (and per model or host `llm_context_apply`) says when stubs reach the prompt: `payoff` (the
  default) sends them at a request when they free at least the tail the server reads again, else at the end of a
  turn the model answered, which in practice is usually where they go; `next_request` and `turn_end` are the
  others. See [docs/configuration.md](docs/configuration.md).
- `/stats` shows the re-prefilled tokens for every session (what the server prefilled again of the previous
  request's prompt, 128 tokens or more), and the log's `generation_completed` line has them as `reprefill=`.
- For development: `script/llm_context_bench.rb`, a replay benchmark for the LLM context strategies over a folder of
  stored sessions (offline; `--live` asks a model, for picks). It isn't part of the gem. See
  [docs/internals/llm-context-bench.md](docs/internals/llm-context-bench.md).

### Fixed

- Answering a step-limit question with Continue and then sending a prompt runs the continue turn first, even when
  both arrive while the worker is between turns (the prompt could run first and drop the offer). A session started
  from another session's `execute` (`chi send`) no longer inherits that session's `SAMAGOTCHI_PARENT_SESSION` and
  `SAMAGOTCHI_SESSION_MODEL`, so your `!chi context add` there attaches to it, not to the other one. `context_read`
  pages within `max_tool_output_chars` whatever its header holds, so a page is never cut a second time behind its
  "Pass offset". The mcp bundle (0.6.1): `mcp_call` with a mistyped `<server>/<tool>` waits only for that server's
  start, and `find_mcp_tools` names a server with no `description:` or instructions by its tool count, not its first
  tool names (a model called those without searching).

Update with `chi update` (mcp 0.6.1).

## [0.38.0] - 2026-10-07

### Added

- The desktop helper's panel has an **Everyone it concerns** row (⌘B): ⌘⏎ there runs `chi broadcast` with the note
  (your line, then the selection; a first line like `shopfront/checkout` keeps it to that project), instead of a
  note to the sessions you pick. The panel shows "broadcasting…", then the summary line, and stays open; `chi
  broadcast log` has the details. It may take `broadcast.triage_deadline` + 10 s: after changing the deadline, run
  `chi update`. Rebuilt by `chi update`. See [docs/desktop.md](docs/desktop.md#everyone-it-concerns).

### Changed

- The mcp bundle (0.6.0) no longer declares every MCP tool to the model. It gets two fixed tools: `find_mcp_tools`
  searches the servers' tools by keywords and answers the best 5 with their schemas, and `mcp_call` calls one as
  `<server>/<tool>`. Requests get smaller (about half on a 30-tool server, in a spike on a local model), and the
  model's tools no longer change when a server starts, refreshes or fails, so the prompt cache keeps; a tool turn
  takes a few more steps (search, then call). A failed call answers the tool's schema, so a call can be fixed on the
  next step. A server's new optional `description:` names it in the search tool, else the first sentence of its
  instructions. Guardrail rules on `mcp_<server>_<tool>` names still match (`mcp_call` acts as that tool), and the
  question names `<server>: <tool>`; approvals stored under the old names don't carry over. Hooks and loop-guard's
  `ignore_tools` see `mcp_call`. `/mcp` lists the tools as `<server>/<tool>` and says what every request carries.
  Needs chi 0.37.0. See [docs/bundles.md](docs/bundles.md#the-mcp-bundle).

### Fixed

- `chi broadcast`'s triage ends at most a second after `broadcast.triage_deadline` (requests that ignore the cancel
  could hold it up to ~4 s past it), turns logprobs off for a host only when its 400 was about them, and two broadcasts
  at once no longer both rotate the triage log (one failed, or the old lines were lost). A scope card's folder is right
  under a symlinked path (`/tmp` on macOS read `../../../tmp/…`), and the summary line shortens a reason that quotes a
  setting (`3 unchecked: no triage model: broadcast.triage_host_ref`).
- `max_tool_output_chars` caps the tool outputs the model gets back on the native loop too (a host without
  `api: openai`): it fed each output whole, so one long result could fill the context. On both loops a cut output now
  ends with `[cut: N of M chars; read it in parts]`, so the model knows it didn't get it all (the chat loop cut it
  silently); the tool row shows the same text.

Update with `chi update` (mcp 0.6.0; it also rebuilds the desktop helper for the new row).

## [0.37.0] - 2026-10-07

### Added

- For plugin authors: a tool's `targets:` may return `acts_as:` (the tool a call stands for, like an MCP tool behind
  a dispatcher), `args:` (the arguments it acts with) and `label:` (the name the approval question shows). A guardrail
  rule's `tool:` then matches either name, and "allow this call" is keyed by both names and those arguments. It can't
  name one of chi's own tools or another bundle's (dropped and logged). See [docs/plugins.md](docs/plugins.md#guardrails).
- `chi broadcast` asks a small triage model about the sessions no tag matched, instead of skipping them: it reads the
  note and each session's scope card and answers yes or no ("model: yes (p 0.91)" when the host gives logprobs,
  graded by `broadcast.threshold`). The model is `broadcast.triage_model` (with `triage_host_ref` or
  `triage_base_url`), else the recap's, else `default.model`; a ~9B instruct model or larger works well. Up to
  `broadcast.triage_parallel` (4) requests run at once, all within `broadcast.triage_deadline` (20 s): a session not
  judged by then, or whose request failed, gets the note anyway, and the summary line counts it ("1 unchecked: triage
  deadline"). A first line naming one project ("shopfront/checkout") keeps the note to that project's sessions.
  `--dry-run` runs triage too. See [docs/broadcast.md](docs/broadcast.md#triage).
- `chi broadcast` prints the broadcast's id and logs each recipient's verdict (`~/.local/state/samagotchi/broadcast/log.jsonl`,
  rotated at 2 MiB). `chi broadcast log [--last N] [--format json]` shows the last broadcasts and who got them, and
  `chi broadcast deliver BROADCAST_ID ID...` gives one to sessions it skipped, after all. See
  [docs/broadcast.md](docs/broadcast.md#the-triage-log).

Update with `chi update` (mcp 0.5.1).

## [0.36.0] - 2026-10-07

### Added

- `memory_write` with `name`, `scope` and `description` but no `content` changes only that memory's index line and
  leaves its file as it is (see [docs/memory.md](docs/memory.md)).
- `memory_write` with `name`, `scope` and `remove: true` removes a memory: its file (and model overlays) move to the
  bundle trash, which `chi bundle trash` lists and empties, and its index line goes; a line left after the file was
  deleted by hand goes too. A memory a bundle installed is refused (`chi bundle uninstall` owns it).
- The coordinator bundle (0.2.0) keeps a project memory `handoff_<epic>` with what git and the session list can't
  rebuild (the split, your decisions, its verdicts, follow-ups), its status in the index description, and resumes
  from it in a new session after checking git and the session list; `/coordinate resume` picks up an open handoff.
  When the work is done it marks the handoff DONE and asks whether to remove it. See
  [docs/bundles.md](docs/bundles.md#the-coordinator-bundle).
- The guardrails bundle (0.8.0) asks before every memory removal (`memory-remove`, once at a time). Guardrail rules
  take `memory: remove`.
- In the web, a file reference in an answer (`lib/foo.rb:28`, `lib/foo.rb:28-34`, in inline code too) links to that
  line of the pull request the session reviews: the PR attached to it or named in your messages (a delegate child's
  task too). Inside a changed hunk it opens the PR's Files changed view at the line, highlighted; elsewhere the file
  at the PR's head. Display only; `bundles: github-pr: line_links: false` turns it off (github-pr 0.2.0; run
  `chi update`). See [docs/context.md](docs/context.md#line-links).
- `/mcp` shows roughly how many tokens each MCP server's tool definitions take in every request, and the total
  (mcp 0.5.0; run `chi update`). See [docs/bundles.md](docs/bundles.md#the-mcp-bundle).

### Fixed

- `memory_write` with a blank `description` keeps the stored one instead of wiping it; a multi-line description is
  written on one line (it left orphan lines in `index.md`), and one longer than 200 characters is refused.

Update with `chi update` (coordinator 0.2.0 and guardrails 0.8.0, which need chi 0.36.0; github-pr 0.2.0, mcp 0.5.0).

## [0.35.0] - 2026-10-06

### Added

- `chi broadcast -m TEXT` (or stdin) shares a note with every session it may concern, without picking them: your
  own sessions a worker or a chi REPL runs, or that ended a turn in the last 8 hours (`broadcast.active_hours`),
  delegate children and scratch sessions left out. One gets it when the note shares a tag with it: a ticket id
  (`broadcast.ticket_pattern`) in its branch or your prompts there, a pull request attached to it, a link. The rest
  are listed as skipped; `--all` reaches every one, `--dry-run` shows who would get it and why. The model mentions a
  broadcast briefly when it affects its current work and doesn't act on it unless asked. For you, not for an agent:
  refused inside a session, and the guardrails bundle's `chi-broadcast` rule asks. See
  [docs/broadcast.md](docs/broadcast.md).
- `chi sessions list --format json` has `delegate`: true for a child the `delegate` tool started, false for a fork.
- A parent session shows its delegate children at a glance: a `⑂ 3` chip in its web info bar (how many run, wait,
  are done or failed in the tooltip; the waiting ones in the attention colour; a click opens all sessions), and
  `⑂ 2 running · 1 waiting` in the terminal's status row.
- A hook's `event[:notify]` and a plugin's `ctx.notify` take `fallback_for: :display`: the line repeats what the
  answer's display (`event[:present]`) shows, so a UI that renders the display leaves it out. The web with markdown
  on does; the REPL, the attached TUI, `chi -p` and the web with markdown off still show it. See
  [docs/hooks.md](docs/hooks.md#what-a-hook-can-do-the-runtime).
- Web, all sessions: each card has an archive button (unarchive on an archived one), and Select picks many cards
  (click, Shift-click a range, "Select all shown") for Archive N / Unarchive M. A session with a running turn is
  skipped with the reason on its card; one toast at the end has Undo.

### Changed

- source-links 0.4.0 (needs chi 0.35.0; run `chi update`): with markdown on, the web no longer shows the
  `sources:` line under an answer that links every ref it names; it still shows when a ref is only in code or
  markdown is off, and the terminals print it as before.
- `chi note --source broadcast` is refused: that source is `chi broadcast`'s.
- Web: a parent's delegates fold into its card, on the strip and in all sessions, instead of being cards of their
  own. A `▸ 3 delegates · 1 live · 1 waiting` chip opens their list (in the card in all sessions, a popover on the
  strip); it opens by itself while one of them waits on you, and the card then wears the warning colour. A family
  takes one strip slot, a search finds a parent by its delegates, and select mode picks cards. A fork and a delegate
  whose parent isn't listed stay cards of their own.
- guardrails 0.7.0: the `chi-broadcast` rule asks before an agent runs `chi broadcast`.

### Fixed

- Web: a tool row shows how long the call took while you watch the turn, as it does after a reload.

Update with `chi update` (guardrails 0.7.0, source-links 0.4.0).

## [0.34.0] - 2026-10-06

### Added

- `delegate cwd:` starts a child in another folder of the session's repository: a worktree the model made with
  `git worktree add`, or a subfolder. Another repository is refused.
- Plugins: `ctx.sessions.children` lists the session's children (state, branch, last reply and whether the parent
  was given it), and `ctx.sessions.stop(id)` stops one of its own children.
- Bundles: a `files:` entry in `manifest.yml` may carry a `description:`, which the install writes into the
  memory's `index.md` line.
- The `coordinator` bundle: chi coordinates parallel work. `/coordinate <goal>` (or asking for it) has chi split
  the work into tasks, each in a child session in its own git worktree, check each report and ask you before each
  merge. `/children` shows the session's children: state, branch, last reply and whether it was reported, with a
  Stop button each.
- Guardrails: a delegate child asks before it changes anything outside its folder (its worktree): a write there,
  git that changes the main checkout or a sibling worktree, a command run from or naming one of them. It's built in,
  in every mode and without the guardrails bundle, and answered once or for the child's session.

### Changed

- The `delegate` and `delegate_result` tools tell the model to start a child with `wait: false` unless its turn
  can't go on without the reply, then end its turn or keep talking with you: the reply comes back by itself as a
  delegate report. `delegate_result` is only for a reply the turn needs now.

### Fixed

- A wake turn (a context source's change, a delegate's report) that fails no longer tells the model the user's
  message went unanswered: it says the wake wasn't answered, and that no other wake turn starts until you write.
  For a delegate's report it adds that the report comes again with your next message.
- A delegate wait that timed out or was canceled says the child's reply still comes as a delegate report, instead
  of steering the model into waiting again with `delegate_result`; so does a question's result.
- `delegate` with `wait: false` in a session that gets no delegate reports (a `--no-shared` REPL, `-p`) says
  `delegate_result` waits for the reply, instead of promising a report that never comes.
- In a linked git worktree the system prompt no longer names the repository's main checkout ("Project root"), which
  led a model to work and commit there: it names this checkout's top and says to work only in it. Project memories
  and session lists still follow the repository.
- `delegate` refused for too many running children tells a session that gets delegate reports to end its turn (a
  report frees a slot), instead of to wait with `delegate_result`.
- At a repository's root the system prompt names the checkout the project's commands run in, and calls the project
  memories folder your notes about the project, not its files: a model no longer goes looking for the repository
  in the memories folder.

Update with `chi update`: it installs the new `coordinator` bundle for the `dev` profile (dev 0.3.0) and updates mcp
(0.4.5: stops an MCP server through chi's own process-group handling).

## [0.33.0] - 2026-10-06

### Changed

- Input from a client chi doesn't know (a script calling the web API with its own id, say) is no longer taken
  for the user's: the model reads it as automatic input, not your message, and it never cuts in on a thinking
  model. The TUI and the web label a prompt by its sender: "chi send", "chi answer", "plugin", or "automatic";
  "user" is left for your own lines.

### Fixed

- `task_stop` no longer signals a process group chi didn't start: a missing or reused pid in a task record could
  stop chi or other processes.
- A delegate child that crashes still wakes its idle parent.
- `chi send <id> --wait` to a stopped session with attached context prints the answer instead of "no answer".
- `chi bundle build` keeps a bundle's `scripts:` and `context_providers:`, so a rebuilt bundle still attaches its URLs.
- A context source's wake is no longer lost when a later update that doesn't ask to wake comes in before the
  session reads it.
- A failed wake turn leaves a plain note in the conversation; a reload no longer draws an empty turn for it.
- Web: the info bar no longer swallows a click on "copy chi --attach" or Restart while a turn runs, and its
  tooltips stay up.
- Web: an image the server refuses shows why; a 409 that isn't "open in a chi REPL" no longer switches the page to
  the REPL notice.
- Web: an answer equal to an earlier turn's ("Done." twice) is shown.

Update with `chi update`.

## [0.32.0] - 2026-10-06

### Added

- Attached context: `chi context add NAME --cmd CMD` (or `--push`) attaches live external text to a session or,
  with `--project`, to every session of the repository. A session's worker runs the command every so often
  (`--every`, else the new setting `context.every_seconds`, 300) and leaves the model a short note when the text
  changes; the model reads it with the new `context_read` tool when the user's request is about it. A command may
  print plain text or JSON `{text, summary, wake, hint}`. Also `chi context push|ls|show|refresh|rm|mute|unmute`,
  `/context` in every UI, and chips in the web's session bar (name · age, a dot for a change the model hasn't read,
  red for a failing refresh) with a popover to read the text, detach or mute. Nothing reaches a session before its
  first turn. The guardrails protect the store: the file tools can't write it, the shell asks (`shell-touches-chi`),
  and the guardrails bundle (0.6.0) asks before each `chi context add --cmd` (`chi-context-cmd`, once at a time;
  only the user may answer it).
- Attached context, part 2. A source whose update says `"wake": true` starts a turn in a live, idle session
  (labelled "context <name> changed") that only tells the user what changed: the new setting `context.wake`
  (default on), one wake per source per 10 minutes, within `session.max_wakes`. `chi context add <URL>` and a
  "+ URL" chip in the web attach a URL through a bundle's provider (manifest `context_providers:` and `scripts:`);
  plugins attach with `ctx.context` and can check `ctx.scratch?` / `ctx.delegate?`. The new `github-pr` bundle (in
  `dev`; needs `gh`) attaches the branch's open PR when a session starts and wakes it for a review requesting
  changes, checks turning red, or the PR merged or closed; its summaries carry counts, authors and states, never
  comment text; a PR you detach stays detached until you add it again. See [docs/context.md](docs/context.md).

### Changed

- Web: in a session the composer is one compact row (the text field, then Cancel and Send); its box starts at one
  line and the placeholder carries the key hint. The session footer keeps the first message to one line and shows the
  end of a long path.

### Fixed

- `chi bootstrap --key-env VAR` with `VAR` unset printed a TypeError backtrace; it now exits 1 with just its message.
- Attached context: a fetch no longer writes back a source removed while it ran; `chi context push` takes the
  source's lock and refuses a command source; a project source runs in the session's folder when the project root
  is a bare git dir.

Update with `chi update` and restart `chi web`: it installs the new `github-pr` bundle for the `dev` profile (dev
0.2.0) and updates guardrails (0.6.0: asks before `chi context add --cmd`, protects attached context) and loop-guard
(0.3.5: ignores `context_read`).

## [0.31.0] - 2026-10-06

### Added

- Delegate reports: a child started with `delegate` (`wait: false`) brings its reply to its parent by itself when
  it ends its turn, fails or asks the parent something. A parent mid-turn gets it at the next step; an idle parent
  runs a turn for it and tells its user, waking its worker when that had exited. The report carries the reply, so
  the model doesn't poll with `delegate_result`. The web shows a "delegate report" bubble, the attached terminal
  `delegate report> <child> answered: …`, and the bell rings when such a turn ends. A stopped or archived parent
  isn't woken: its reports join its next turn. New settings `session.delegate_reports` (`wake`, `queue`, `off`) and
  `session.max_wakes` (default 10 turns in a row with no human input; then reports wait for your next message).

### Changed

- The parent's record of which delegate replies its model already had is kept on disk (`delegates.json`), so a
  restarted worker no longer hands the model a reply again; `delegate_result` asked again about a question it
  already reported waits for its answer instead of repeating it.
- A delegated child does only what its task asks: a question gets a report with the change it would make, not
  file edits; it edits files only when the task asks for a change, and then only the files that takes.
- `task_get`, `task_stop` and `task_wait` say they take a task id (from `task_create` or `task_list`, with an example),
  not a session id: models passed session ids to them.

### Fixed

- A message sent while a reminder turn ran was lost when that reminder turn was the session worker's first turn
  (a fresh or restarted worker): the turn took the message and dropped it. It now joins the turn as steering does.
- `chi -p … --non-interactive` (and a fresh REPL session's first turn without a worker) could not use the `delegate`
  tool: the session was not saved until its turn ended, so the child failed with "Session not found". A fresh
  session is now saved before its first turn.
- `task_get`, `task_stop` and `task_wait` given a session id say so: `task not found: <id> (that is a session id; task
  ids come from task_create, and task_list lists them)`.
- `task_get`, `task_stop` and `task_wait` take only an id shaped like task_create's (`20261005093000-1a2b3c4d`): an id
  such as `../x` could read a `task.json` outside `tmp/tasks`. Anything else is `task not found`.
- `task_wait` for an unknown task said `Error: Error: task not found: …`; it now says it once.
- A corrupt Gemma 4 generation on a llama.cpp host (a tool call never closed, or a fresh thought header after the
  answer text) was saved as the answer, and a delegate report passed it on to the parent. A poisoned llama.cpp prompt
  cache produced one with another session's answer in it (ggml-org/llama.cpp#27148). chi now logs
  `generation_malformed`, shows `↻ malformed answer, asking again (1/1)` and asks once more without the prompt cache;
  a second corrupt generation fails the turn ("malformed generation from host …"). The half tool call never runs.
- On llama.cpp, a parent's turn-end warm-up no longer waits behind a delegate child generating on the same slot, and
  its next turn no longer waits behind that warm-up: the warm-up is skipped when `/slots` says the slot is busy.

Update with `chi update` and restart `chi web`.

## [0.30.0] - 2026-10-05

### Added

- chi saves the model ids each host last listed (`~/.local/state/samagotchi/model_lists.json`), so a command that
  starts a session without listing the hosts itself knows what they serve.
- `chi send --new --model` and the `delegate` tool's `model:` warn about a model id the named host's saved list
  doesn't have: `host 'box' doesn't list model 'gemma-smal' (did you mean: gemma-small?); started it anyway`, on
  stderr / in the tool's result. The session still starts: some hosts serve ids they don't list (a one-model
  llama.cpp server takes any name, OpenRouter's `:nitro`). A name that names no host, a host with no saved list, and
  a list over a week old are not checked.

### Changed

- Web: an open step whose label is its narration's first line or its first call's title shows only its call count,
  so it doesn't repeat the words its body starts with; closed, the label is unchanged.
- Web stage: an answered turn says its step count once (in the cloud's chip) and its time once (in the status row).
- Web stage: `execute` and the task tools are blue in the running-tool row and the ticks, as in the tool rows under
  them; purple is thinking's colour only (other tools' ticks are a quieter blue-grey).
- Web stage: `edit` and `write` are blue in the running-tool row and the ticks too, as in the tool rows; green is a
  finished call's `✓` and an answered turn's only.

### Fixed

- A command the user's Stop killed (or kept from starting) is saved as `stopped`, not `error`: the web shows it with
  ■ and `stopped`, and the turn's `(N failed)` and the session's tool errors no longer count it.
- Web: the stop-task confirm names a task from an earlier turn by its command (the wait row's title), not its id.
- Web: a canceled turn's end line (the Stop, Ctrl-C, a hook, the session's stop) reads `■ canceled (stopped)` in the
  stopped calls' amber, live and after a reload, not as a red error; a worker that exited mid-turn stays red `✕`.
- Web stage: a call the Stop cut has an amber tick and an amber `■` in the trail, as its `■ STOPPED` row, instead of
  its tool kind's colour.
- A call still running when its turn is canceled is saved in the session's tool records as `stopped` (was
  `canceled`), the word its row uses; one cut by a failed turn stays `canceled`.
- A canceled turn's last step keeps the thinking it streamed, so reloading it shows the thought instead of an empty
  step (both loops).
- A plain REPL (`--no-shared`) keeps its session's `pending_card.json` as a worker does, so `chi web` marks a session
  waiting on an open card it showed.
- source-links: a ref that names its own repo (`other/repo#12`) takes `{host}` from the git remote only when the
  source's `remote_host:` lists that host, so it can't link to the local checkout's host.
- Web stage: the running-tool row no longer reads `thinking…` once the turn has ended (answered, canceled or
  failed): it is idle, with no word.
- The REPL and attached mode end a canceled turn with an amber `■` (`■ turn canceled (Ctrl-C)`, `■ turn stopped by
  loop-guard`), as the web does, instead of `✕`: a stop someone chose, not an error; a failed turn keeps `✕`.
- Web stage: a call a guardrail blocked has a red tick and a red `✕` in the trail, as its `✕ BLOCKED` row, instead
  of its tool kind's colour.
- A command step with more than one heredoc (`-f body="$(cat <<EOF …)" -f title="$(cat <<EOF …)"`) cuts every body
  out of its text, and its chip says so: `EOF · 3 lines +1`, with all of them on hover.
- A session worker survives a failed save between turns too (its first prompt, a command, taken notes, a dropped
  question): it logs it and keeps going; notes whose save failed are kept and saved on the next pass.

Update with `chi update` (source-links 0.3.4, mcp 0.4.4) and restart `chi web`.

## [0.29.0] - 2026-10-05

### Added

- Web: a session card shows `looped` when loop-guard stopped its last turn (`stopped by <name>` for another hook),
  like `chi sessions list`'s `[looped]`; the all-sessions search finds them by those words.
- `chi bundle install` warns when a bundle needs a newer chi and its guardrail rules won't load (it already warned
  about its hooks and plugin).

### Changed

- Web: a tool row shows its status as a mark (✓, ✕, ■, a spinner while it runs) instead of the word, so its command,
  output and diff start right under the tool name; error, stopped and blocked calls keep their word after the title.
  An open step's body sits indented under its summary.
- Web: a step with a failed call says so in its collapsed label, `3 tool calls (1 failed)`, with a red chevron; the
  turn's summary counts failed calls below 3 calls too.
- Web: a `task_wait`, `task_get` or `task_stop` row names its task by the task's command instead of its id, a wait with
  how long it waits (`bundle exec rspec · up to 600s`), also for a task started in an earlier turn; the id line stays
  on hover.

### Fixed

- Guardrails: `> /tmp/x cat <<EOF` (a redirection written with a space before the command) is read as a heredoc of
  data like `cat > /tmp/x <<EOF`, and a `)` inside quotes or a heredoc body no longer ends a `$(…)` early.
- `!cmd` no longer hands a `--model` worker's model to a chi it runs as the default model.
- A session worker survives a failed save at the end of a turn (it logs it) instead of crashing.
- A turn that ends with an empty answer removes only its own retry note, not an earlier turn's cancel or failure note.
- Web: streamed chunks from llama.cpp no longer carry its whole echoed prompt to every web client.

## [0.28.0] - 2026-10-04

### Added

- Desktop: the panel's footer says where its text and images came from, "from clipboard" (the hotkey) or "from
  selection" (Send to chi); run `chi desktop upgrade`.
- `cache.ttl: 1h` keeps a Claude model's prompt-cache breakpoints for an hour instead of 5 minutes (a write costs 2×
  the input price instead of 1.25×; off by default), and `cache.key: session` sends the session id as
  `prompt_cache_key` to OpenAI's API and OpenRouter (off by default).
- `chi sessions list` marks a session whose last turn loop-guard stopped with `[looped]` (another hook:
  `[stopped by <name>]`); `--format json` carries `stopped_by`.

### Changed

- Past `image.max_per_request` images, the oldest are left out in batches of half the limit instead of one per new
  image, so the earlier conversation stays a cacheable prefix; the placeholder reads "an older image (chi sends up
  to the newest N)".
- After loop-guard cuts a runaway reply, chi's retry note tells the model to continue the task with its next tool
  call (or answer if it's done) instead of "answer briefly", which made models wrap up in the middle of a task.

### Fixed

- REPL: a line typed ahead during a turn no longer starts a turn-end warm-up that the next turn throws away.
- Web: when one of a task's stop buttons is clicked, the other one (the stage's step list) disables too.
- Desktop: `chi desktop install` starts the helper with a bare env, so `SAMAGOTCHI_*` settings (and anything else)
  from the install shell no longer stick to the helper and the chi it runs until a relaunch; run `chi desktop upgrade`.
- Desktop: ⌘⏎ on the panel's "New session" row says "A note needs a session" instead of only beeping, and the Note
  button is off on that row; run `chi desktop upgrade`.
- Desktop: the panel lists live sessions in the order they started, so ⌘1…⌘9 no longer shift when a session runs a
  turn (a new session comes last); run `chi desktop upgrade`.

Update with `chi update`, then `chi desktop upgrade` if you use the desktop helper.

## [0.27.0] - 2026-10-04

### Added

- Web: a "stop task" button on a running `task_wait` stops the background task; the turn goes on and the model is
  told the user stopped it (Cancel still cancels the turn and leaves the task running).

### Changed

- `/mcp` lists each server's tools alphabetically, not in the order the server sent them (mcp bundle 0.4.3).

### Fixed

- A stopped background task ends as `stopped`, not `failed`, and records who stopped it (the user or the model).
- Code blocks in the web follow the light theme too: their highlighting comes from the page's palette instead of one
  fixed dark theme.

Update with `chi update` (mcp 0.4.3).

## [0.26.0] - 2026-10-04

### Added

- The web has a light theme: with the system set to light it follows (`prefers-color-scheme`). There is no
  in-page switch yet. Native radios, inputs and scrollbars now follow the theme, so they are dark in dark mode.
- On a local llama.cpp host, the next turn starts faster: when a turn ends, chi sends the next turn's prompt (up to
  your next message) in the background, so the server has it ready while you read. `cache.warmup: off` turns it
  off; remote and paid hosts never get it.

### Changed

- `execute`'s `description` parameter now says it is shown to the user as the step's title and asks for it on
  every call (still optional), so models, Sonnet in particular, now label execute steps.
- loop-guard (bundle 0.3.4) words a loop its short run or its window found by the different sentences it held,
  `12 different sentences in 48`, instead of `12 sentences ×4`, which read as a cycle of 12.
- `sampling:` can't set llama.cpp's `id_slot` (pinning a session to a slot made the next turn re-read the whole
  prompt).

### Fixed

- `thinking_tails.jsonl` names the plugin that stopped a turn instead of "hook".

Update with `chi update` (loop-guard 0.3.4).

## [0.25.0] - 2026-10-04

### Added

- The web shows an `execute` command as the steps a person reads: `cd X &&` becomes an "in X" tag, `| head -20` a
  chip, `echo "=== x ==="` a label, a heredoc a collapsed "EOF · N lines" chip; the collapsed row's title is the
  first step `+N`. A `raw` toggle shows the whole command; anything the parser can't read shows as before.
- `execute` takes an optional `description` ("what the command does, in a few words"), written by the model; it
  becomes the tool row's title in the web and replaces the cut command in the terminal's tool line. Turn it off
  with `execute.description: false`.
- Every generation logs its prompt-cache counts (`prompt=`, `cached=`, `cache_write=`), and `/stats` shows cache
  writes next to cached tokens.
- A generation cut mid-thinking (loop-guard, a plugin's stop, a steer) or ended at the provider's output cap keeps
  the last 20k chars of its thinking in the session's folder, `thinking_tails.jsonl`, so an archived session holds
  the loop it was archived for. The model never sees it.
- Turn records count `cuts` (generations a plugin cut) and `capped` (generations that hit the output cap), and
  `/stats` shows them as "thinking cuts" and "output cap hits": `retries` counts network retries only.

### Changed

- On macOS, `execute`, `task_create` and `!cmd` run commands in `/bin/zsh` emulating sh (with bash's `{1..3}`,
  `[[ =~ ]]` groups and echo escapes kept) instead of `/bin/sh`, which is bash 3.2 there and failed on an apostrophe
  in a heredoc inside `"$( )"`: `git commit -m "$(cat <<'EOF' … it's … EOF )"` now works. Linux keeps
  `/bin/sh`; see [background tasks](docs/internals/background-tasks.md).
- loop-guard's cut notice (bundle 0.3.3) quotes the looping sentence: `thinking repeats itself ("Let me write the
  tool call.", one sentence ×8, 33k chars, 63 s): cut`.
- The system prompt puts what every session shares first and the per-session lines (model, working directory,
  session) last, and plugin tools come in a fixed order, so a new session reuses the server's prompt cache: on a
  local llama.cpp or Splash server its first answer starts in about 0.5 s instead of 4–6 s, and on Claude via
  OpenRouter a new session reads the shared part from the cache (about 7× cheaper to start).
- Chat hosts (`api: openai`) are no longer asked for `temperature: 0.0`: chi sends no temperature unless one is
  configured, so each model runs at its provider's default (as native llama.cpp hosts already did). Greedy decoding
  made DeepSeek v4.1-flash loop in its thinking. The idle recap and `/btw` follow suit. Set `sampling: {temperature:
  …}` on a `hosts:` or `models:` entry to pin one; the empty-answer retry still runs at 0.6 unless one is set.

### Fixed

- loop-guard (bundle 0.3.3) cuts thinking that loops in a cycle of 7 or 8 short sentences, or with a longer
  sentence ("I'll write the spec file now.") in the cycle: 48 sentences in a row with 12 or fewer different ones are
  a loop. New settings `thinking.window_sentences` (48) and `thinking.window_distinct` (12).
- A steer row names chi's senders in words: the web's row and trail flash and the terminal's nudged line say
  `parent agent`, `chi send` and `plugin` instead of the raw `parent_agent` / `chi_send` / `plugin_send`.
- Thinking off on Gemma 4 no longer warns that off wasn't honoured: its empty thought (whitespace alone) is not
  counted as thinking.
- An OpenRouter 402 whose `metadata.reason` is `weight_exceeds_budget` (the request alone is larger than the
  key's credit budget) fails at once as `request too large for the credit budget on host <name>: …; lower
  max_tokens (default.max_tokens) or raise the key's credit limit`, instead of being retried as credit held by
  in-flight requests. Other 402s are unchanged.

Update with `chi update`: loop-guard moves to 0.3.3 (the window rule and the quoted cut notice). Restart `chi web`
and running sessions afterwards (`chi sessions restart ID`).

## [0.24.0] - 2026-10-04

### Added

- `steer.cut_after` (default 20 s, `0` = never): a message for a running turn from you, `chi send` or a parent
  agent cuts a generation that has streamed only thinking for that long (counted from its first thinking token;
  a message that came earlier cuts once the thinking gets there).
  The model starts the step again with the message, and a `↪ cut in for your message` row marks it. Plugins'
  steers never cut. Only the cut thinking is lost (llama.cpp re-reads the few tokens after its cached prompt).

### Changed

- The web shows an `execute` / `task_create` call's full command: an expanded tool row has it as a block above the
  output (whitespace kept, a copy button, `in <cwd>` when the call gave one), and the row's and the stage's hovers
  show the whole command instead of the 80-character `command="…"` line. The terminal is unchanged.
- A message that joins a running turn (a line typed in the terminal or the web, `chi send -m`, a delegate's
  follow-up, `chi answer --option Continue --text`, a plugin's `ctx.steer`) reaches the model with a one-line
  header naming its sender and asking it to follow the message, or carry on if it asks for nothing, so the model
  can tell who is steering it. Sessions keep the raw text.
- The `generation_stopped` log line names who cut the generation as `by=` (was `bundle=`), as a message can cut
  it now too.

### Fixed

- Guardrails read heredocs (`cat <<'EOF' … EOF`): a heredoc's body no longer asks needlessly (an `rm -rf` or
  `git push` written into a file by `cat`/`tee`), and an apostrophe in a body no longer hides the commands after it
  from the strict-mode check for git outside the repo. A body fed to `bash`, `sh` and the like still counts.
- A `chi send -m` or delegate follow-up merged into a running turn is saved with its sender (`source: chi_send` /
  `parent_agent`) instead of reading as the user's own words.
- The idle recap keeps the text of a `chi answer --option Continue --text` (or a continue card answered with
  text); it was dropped as a plugin's prod.
- check-in no longer says a nudge was not sent when a user line was merged after it (bundle check-in 0.2.3).
- A plugin's cut of a generation (loop-guard) with a message or a plugin's steer waiting now delivers it even after
  `retry.empty_answer`'s budget is spent; the turn used to end cancelled and drop a waiting plugin steer.

Update with `chi update`: check-in moves to 0.2.3 (the nudge-not-sent fix). Restart `chi web` and running sessions
afterwards (`chi sessions restart ID`).

## [0.23.0] - 2026-10-04

### Changed

- chi no longer strips the blank lines Splash before 1.2.0 put at the start of an answer (incoai/splash#254, fixed
  in Splash 1.2.0): upgrade Splash with `brew upgrade incoai/tap/splash`.
- Requests to OpenRouter send `max_tokens: 32768` (a request's own limit, as a recap's, still wins). OpenRouter
  holds each running request's estimated cost against the balance, counting the output `max_tokens` allows (a
  fixed per-request cap without one), so concurrent requests hit "would exceed your available credits given your
  current in-flight requests" (402) sooner without a limit. `default.max_tokens` raises or lowers that limit.
- `default.n_predict` is renamed `default.max_tokens` (env `SAMAGOTCHI_DEFAULT_MAX_TOKENS`, flag
  `--default-max-tokens`), with no alias: an old `n_predict:` in config.yml warns as an unknown key. It now
  limits chat turns on OpenAI-compatible hosts too, sent as `max_tokens` on any host; it was used only by native
  hosts (where it is still sent as llama.cpp's `n_predict`).

### Fixed

- A Ctrl-C (or SIGTERM) while chi loads bundle hooks and plugins stops chi again; before, it was logged as a
  failed hook and chi carried on. A hook's or plugin's own error, `exit` or syntax error is still only reported.
- A continue turn that fails before it begins (its session save, say) asks the step-limit question again
  instead of crashing the session's worker.
- Native Gemma 4 prompts follow Gemma 4's chat template: turns end with `<turn|>` (not Gemma 3's
  `<end_of_turn>`, which Gemma 4 reads as plain text), so the stop sequence matches; tool results stay
  inside the model's turn as `response:NAME{value:…}` blocks, one per call; tools are declared in the
  template's compact form at the end of the system turn; an answer's thought is dropped once the next
  user turn starts; and thinking off prefills Gemma's empty thought channel.

Update with `chi update`: btw 0.1.2, check-in 0.2.2, known-names 0.1.5, loop-guard 0.3.2, mcp 0.4.2, skills 0.1.6 and
source-links 0.3.3 move (code style only, no behaviour change). If your config.yml has `default: n_predict:`, rename it
to `max_tokens:`. Restart `chi web` and running sessions afterwards (`chi sessions restart ID`).

## [0.22.0] - 2026-10-04

### Added

- Claude models on OpenAI-compatible hosts (OpenRouter) use Anthropic's prompt cache: chat requests mark the
  system message and the last message with `cache_control`, so each step reads the earlier prompt from the
  cache (about a tenth of the price) instead of paying for all of it again. The log line shows `cache=on`.

### Changed

- An HTTP 402 is no longer a "rejected the request" bad request. OpenRouter's "would exceed your available
  credits given your current in-flight requests" (credit reserved by another running request) is retried like a
  429, 20s apart (about 100s with the default `retry.max`), instead of failing the turn at once; any other 402
  fails as `out of credits on host <name>: …; add credits, then send again`, with `error_kind` `credits`.
- `chi answer --option Continue --text "…"` is accepted: the text joins the continued turn as a steer (marked as the parent agent's for `chi answer`), instead of being refused.
- The Continue answer's text keeps its line breaks in the continued turn's steer, and it is dropped (logged
  `steer_dropped why=not_begun`) when the continue turn fails before it begins or a typed `/continue no` answered
  the offer first, instead of joining whatever turn ran next.
- `chi answer --format json` says `"answered_here": false` when the question was no longer open (answered
  elsewhere, or another one waits now): it still waits for what comes next, but the JSON no longer reads as if
  the given answer went in.
- `chi send --wait` and `chi answer` with `--format json` say why a turn stopped: a failed turn adds `error_kind`
  (the provider error's kind, e.g. `credits`, `server`) and `retryable`, a canceled one `cancel_reason` (`user`,
  `hook`, `ctrl_c`, `manual`) and `stopped_by` (the hook, e.g. `loop-guard`), when known. The session's
  `last_turn` records them.

Update with `chi update` (no bundle versions moved). Restart `chi web` and running sessions afterwards (`chi sessions restart ID`).

## [0.21.0] - 2026-10-04

### Added

- The debug log's generation_completed line names the OpenRouter provider that served it (provider=).

### Fixed

- loop-guard cuts thinking that loops in short sentences ("I'll write it. Go. OK. Writing."),
  which it skipped before: such a loop ran for minutes to the provider's output cap. New settings
  `thinking.short_run` (24) and `thinking.short_distinct` (6).
- loop-guard's thinking watch no longer goes blind for the rest of a generation after an empty thinking
  chunk (a FrozenError, logged as `plugin_hook_failed`), so it now sees every generation's thinking.
- loop-guard no longer stops a whole turn for a thinking loop that comes long after the model recovered from
  its first one: after `thinking.forget_after` (10) steps with no loop, the next loop is cut and retried again.
- A turn a plugin stopped now says who did it, `✕ turn stopped by loop-guard` (the web: `✕ stopped by
  loop-guard`), instead of `✕ canceled (by a hook)`, also after a reload of the web page.
- An attached `/exit` the worker reads only after the TUI stopped waiting (a frozen or sleeping worker) no
  longer stops it later: the request is dropped, as late turns and commands are.
- The attached `/exit` (and `/exit --delete`, `/archive`) in an empty session no longer claims the session is
  already gone: a note arriving before the worker stops keeps it, so it says it will be discarded if nothing
  arrives.
- Archiving a session (`/archive`, `chi sessions archive`, the web) with a prompt still queued or a step-limit
  question open is refused with a message saying so, instead of stopping the worker and leaving the queued
  prompt to run on the next resume.
- `/exit` right after a `/detach` and `chi --attach` no longer says "another UI is attached" and leaves the worker
  up: the worker notices a closed stream at once instead of at its next 15-second heartbeat.
- Leaving chi's terminal UI (`/exit`, `/detach`, Ctrl-D) no longer can leave a stray cursor report such as
  `^[[12;1R` at the shell prompt: input nobody read is dropped before the terminal is handed back.
- Joining a running turn (web or `chi --attach`) while the model is holding before its first token now shows
  the step it's on, as a live view does, instead of the previous step still live.
- Web: sending into a session whose worker was already up (but the page didn't know) no longer draws
  that worker's earlier turns a second time: the page re-reads the session instead.
- Web without the session events stream (fetched list): a re-fetched list now badges and notifies like the
  live list does.
- Web: a session deleted while the page had lost the session events stream (or between two fetches of the
  list) no longer keeps its question or card counted in the tab title's badge until the tab comes to front.
- Web on a phone: the session footer's archive, stop and delete buttons are icons (the words stay as their
  accessible names and tooltips), so the status and `mem N` chips beside them are in sight again.
- Web: with several chi tabs in the background, a session that needs you shows one OS notification, not one
  per tab (every tab still counts it in its title).
- chi web: a session stream whose worker took the connection and froze before answering no longer holds the
  request forever; it gives up after 5 s per attempt.

Update with `chi update`: loop-guard moves to 0.3.1 (short-sentence loops, forget_after, the blind-watch fix). Restart `chi web` and running sessions afterwards (`chi sessions restart ID`).

## [0.20.0] - 2026-10-03

### Added

- `guardrails.mode` (config.yml only): `auto`, the new default, or `strict`. Rules can be tagged `modes: [strict]`
  to vote only in strict mode; a rule without `modes:` (every rule you wrote in config.yml) votes in both.
  `/guardrails` shows the mode and marks the rules it leaves out `(strict only)`. See docs/guardrails.md#modes.
- New guardrail rule keys: `skip_read_only: true` (a shell command that only reads, such as `ls`, `cat`, `rg`,
  `sed -n` or `git log`, doesn't match), `touches: chi_dirs` (a shell command names a path in chi's real config,
  hooks, approvals or bundles dir, or a `.git/hooks`) and `rm: outside_tmp` (an `rm -rf` reaches outside the tmp
  dirs). A config.yml rule that uses one fails closed on an older chi.
- Model speed and token stats. `/stats` has a speed line (the last generation's decode speed and the
  session's average: exact from llama.cpp, estimated and marked `~` elsewhere), cached and reasoning
  tokens, and the cost when the provider reports it (OpenRouter). The web's info bar shows the speed
  next to `ctx`, updated after each generation, and the `ctx` tooltip there and on session cards lists
  tokens in / cached / out (+ reasoning) and the cost, for that session only.

### Changed

- [BEHAVIOUR] Guardrails ask less by default (auto mode). The guardrails bundle (0.5.0) no longer asks before
  `git rebase`, writes outside the session's repo (`write-outside-repo`) or git in another checkout
  (`git-outside-repo`); `guardrails: { mode: strict }` in config.yml brings those back. Everything else still asks
  in both modes, as do the small-model rules and chi's own protected paths.
- [BEHAVIOUR] `shell-touches-chi` matches chi's real folders instead of text, and lets read-only commands through:
  `ls ~/.config/samagotchi`, `rg samagotchi/hooks lib` and a scratch copy under `/tmp` no longer ask; `echo x >>
  <config dir>/config.yml` and `cp hook .git/hooks/pre-commit` still do. A word it can't resolve falls back to the
  old text match.
- [BEHAVIOUR] `rm-rf-wide` no longer asks when every `rm -rf` target is inside a tmp dir (`rm -rf /tmp/x`);
  `/tmp` itself, `/tmp/*`, a `$VAR` and a link out of tmp still ask.
- [BEHAVIOUR] "Allow … in this repo" approvals hold for the whole repository, in every worktree of it, and the
  ask names the repository (`in this repo (samagotchi)`) instead of the worktree folder. Approvals stored
  before keep matching their exact folder.
- `chi bundle status` shows a bundle whose recorded scope this chi doesn't know (one a newer chi wrote, or a hand
  edit) as `scope=team (unknown)`, counted as one issue, instead of checking its files in the system memories;
  the shipped-bundle update skips it (upgrade chi or reinstall), and `chi bundle diff` refuses it with a one-line
  error instead of a stack trace.
- The web model picker shows a model's configured sampling (`temperature=0.6 (hosts.work)`) as its row's tooltip;
  `GET /api/models` has it as `sampling` on the models that have some.
- The web shows a plugin card that is only a notice (info level, no buttons, one short line, such as check-in's
  "Nudged the model at 105 tool calls.") as a one-line row, `▸ check-in: Nudged …`, that opens on a click, like the
  tool rows and resolved questions; warn cards, cards with buttons and longer ones stay framed cards.
- On a phone (a window under 900 px wide) the sessions strip's `hide` is in the top bar, where the `▾ N sessions`
  pill comes back, with a finger-sized target, instead of the last column of the sideways-scrolling strip.
- On a phone the web info bar shows `mem N` (the memories the session used; their names in the tooltip) after the
  session's status, since the `mem: …` line is hidden there.
- The web info bar's chips (model, ctx, speed, session time) are tinted over the card's glass instead of solid, and
  the empty-history cover is see-through like the session panel.

### Fixed

- An MCP server that exits without a wait status no longer raises `NoMethodError`; its waiting calls fail with
  "the server exited" instead of hanging.
- A hook that raises is now logged (`hook_failed`) instead of being swallowed silently; the turn still goes on.
- A hook's card (check-in, skills) now prints under its tool call's row: `tool_call_completed` is emitted before
  `after_tool_call` fires.
- When a hook corrects a tool call (known-names), the model is told what actually ran with a leading
  `ran as: <tool> <args>` line.
- MCP image content is described with a neutral `[image N: …]` line instead of claiming it was attached, which
  was wrong for a model that can't see images.
- An MCP `resource` block carrying an image `blob` is now attached like an `image` block instead of being
  dropped to its URI text.
- check-in's `nudge` mode no longer says "nudged" when the steer was dropped later; it says "nudge not sent" at
  the turn's end.
- A session started with an annotation (a web quote) is previewed by the note typed under the quote, not
  `From your thinking: > …`; a quote with no note previews by its words.
- A session that has only context notes so far (`chi note`, `send_note`) is previewed on its card and in the
  lists as `note: …` instead of `—`, until a message is typed.
- A web turn of images alone names each image once in the transcript a recap is written from, not twice.
- `chi bootstrap` no longer says "loading the model?" for a slow test on a remote provider (OpenRouter and the
  like); the hint is for a local server, where a slow answer is a model loading.
- `chi bootstrap` says why it saved a host as `name-2` when the derived name is already taken (or a model id
  starts with it), instead of silently picking another name.
- `chi bundle upgrade` reports a hook or plugin file that is byte-identical to the installed one as "already up
  to date" instead of "Updated".
- `chi bundle upgrade --agent` from a git/zip/tar source no longer hands the agent an `incoming:` path that was
  already deleted: the extracted source is kept until the agent step is done, then cleaned up.
- `chi self` now checks a local `api: openai` host's reachability (a `GET <base>/models` with the same short
  probe timeouts) and reports up/down with the ids it serves, instead of always saying "reported per turn".

Update with `chi update`: guardrails moves to 0.5.0 (auto mode and the new rule keys; it needs chi 0.20.0), mcp to 0.4.1 (exit status, image lines, image blobs) and check-in to 0.2.1 (a dropped nudge says so). Restart `chi web` and running sessions afterwards (`chi sessions restart ID`).

## [0.19.0] - 2026-10-03

### Changed

- A new or woken session worker runs the newest chi installed, whoever starts it: a `chi web`, `chi send` or
  terminal left on an older chi no longer starts workers on its own version. A worker already running keeps its
  version until it is restarted.

### Added

- `chi web` notices a newer chi installed (`chi update`, `gem update`, a `git pull` in a checkout) and says to
  restart it, in its terminal and once in each open page.
- The web's info bar marks a session whose worker runs an older chi than the newest installed, with a Restart button
  (or, for a worker from before restarts, the `chi sessions stop ID` to run); the page and the draft in the
  composer stay as they are and follow the new worker.
- An attached terminal says in one line when the session's worker or the terminal itself runs an older chi than
  the newest installed, and how to move each (`chi sessions restart ID`; `/detach`, then `chi --attach ID`). When
  the worker restarts, the terminal stays attached and says so.
- `chi sessions restart ID...` moves a running session to a new worker on the newest chi installed, keeping its
  attached terminal and web tabs on it; it is refused, with the reason, while a turn, a question, reminders or
  background tasks would be lost.
- A bundle can ship per-model memory overlays (`tips.<model-key>.md` beside `tips.md`): they load only for that
  model, as a `memory_write current_model_only` overlay does, and `chi bundle build tips.md` brings them along.

### Fixed

- `chi update` no longer says running sessions move to the new chi "at idle exit (30 min)": a worker keeps its chi
  until restarted, and idles out only with nothing attached, after `session.idle_exit_minutes` (never with 0). The
  workers row names `chi sessions restart ID` (or `stop` for a worker from before restarts).
- `chi web` no longer leaves exited session workers behind as zombie processes.
- The web's model picker lists a host added to (or changed in) `hosts:` while `chi web` runs, instead of the hosts
  it started with.
- A bundle's model overlay no longer gets an `index.md` line of its own after `chi bundle install`, which showed it
  to every model as a memory to read; `chi bundle status` reads it `ok (model overlay)`, uninstall no longer re-adds
  its line, and an overlay whose base is nowhere, or only among your installed memories, installs with a warning. A
  line an earlier install wrote goes with the bundle's next upgrade.
- source-links (0.3.2): a `case_insensitive: true` source no longer lists a ref in its `sources:` note when the ref
  is a markdown link's label whose target names it in another case (`[jira-1](…/JIRA-1)`). Run `chi update` to get it.
- An `@path` image in a prompt takes backslash escapes, as a Finder drag into the terminal types them:
  `@my\ shot.png` and `@a\ \(1\).png` attach the file instead of stopping at the first space.
- An `http` host named by a public name (`gpu.example.com`) counts as a remote provider (120-second first-token
  limit, no llama.cpp `/props`), as a public IP address already did. Names without a dot and local suffixes
  (`.local`, `.lan`, `.home.arpa`, `.internal`, `.ts.net`, `fritz.box`, …) stay local; `hosts.<name>.remote` decides
  either way.
- `chi web` no longer logs `ERROR HTTPRequest#fixup: WEBrick::HTTPStatus::LengthRequired occurred.` after a POST
  without a body.
- The web's delete confirm no longer promises a running worker from a stale list: it says the worker is stopped
  first if it is still running.
- The web's scope links (`all`, `← project`) keep the page's `?view=stage|turn`.
- An approval card's verdict (`Allowed (scope)` / `Denied`) reads above the command it decided, so it no longer
  looks like part of the tool call when the card's details are expanded.
- Answering or dismissing a question no longer says "Session is not running" when the worker is live but failed the
  request: the server answers 502 with the worker's detail and the card shows it. 503 stays for a session with no
  live worker.
- A turn that failed to send no longer leaves its prompt waiting to be restored into the composer later; and text
  typed while a fast-failed turn's prompt was coming back is kept, with the restored prompt going under it.
- A worker that dies between a turn's end and its after-turn display no longer leaves the turn's answer bubble
  waiting: the page stops waiting when the worker goes away, or after 20 s.
- A first web message the page answers itself (`/stats`, `/exit` …) or that is a typo of a command (`/modle`) no
  longer leaves an empty session behind.
- A question card reopened after a reload shows its result once, in the collapsed summary, not twice.
- After a mid-turn reload, this tab's own prompt is still recognized as its own instead of being labelled `web`.
- A `chi scratch` session no longer offers `send_note`, so it leaves no note behind in another session.
- A `chi scratch` session's tool approvals offer only "Allow once" and "for the session", and keep a session
  approval in memory: no "in this repo" or rule approval from it stays in the approvals store.
- A message sent (web, `chi send`, a delegate) to a session whose worker is slow to start no longer starts a second
  worker beside it.
- The note a cancelled turn leaves for the model says "the reply above ends where it was cut off", not "the
  answer", so narration cut off before a tool call isn't taken for an answer.
- A session worker that wakes again shows the model the server last said it served (`/stats`, the status row,
  the web's info bar) right away, instead of none until its first generation.
- A tool call still running when its turn is cancelled (or fails) is saved in the session's analytics as
  `canceled`, so the session's tool totals (`/stats`) count it as the turn did instead of dropping it.
- A session's `analytics.json` `session_duration_ms` runs from the session's `started_at`, not from when its current
  worker started.
- A session started with `chi --model X` no longer hands X to the commands it runs as the default model: a `chi
  self` (or other chi) run there reports and uses the configured default, with X as this session's model. A
  `SAMAGOTCHI_DEFAULT_MODEL` you export yourself still passes.
- A preloaded memory that can't be loaded is warned about once, not again each time the prompt is rebuilt (another
  thinking level, a `/model` switch).

Update with `chi update`: source-links moves to 0.3.2 (case-insensitive link targets). Restart `chi web` afterwards; from now on it tells you when a newer chi is installed.

## [0.18.1] - 2026-10-03

### Fixed

- The `execute` tool no longer hangs when a command leaves a process in the background (`server &`, or
  `cd DIR && nohup server > log 2>&1 &`) that keeps its output open: after a short grace it stops that process and
  returns the output, with a note to start servers and long jobs with `task_create`. Stop and
  `execute.timeout_sec` work during the wait too.
- A running session no longer denies every tool call after an installed bundle's rules are upgraded to a version
  that needs a newer chi (`requires_chi`): it keeps the rules it loaded before and says once to restart the session
  (`chi sessions stop ID`, then `chi --resume ID`).
- `chi -p … --non-interactive` keeps stdout for the answer alone: the `Session:` (or `Resumed session:`) line goes
  to stderr, before the turn. A failed turn now says after its error that the session is kept with the prompt and
  how to continue it (`chi --resume ID`).
- Ctrl-C in `chi -p … --non-interactive` keeps the session: the prompt and a cancel note are saved, so
  `chi --resume ID` has them, and stderr says so instead of a Ruby backtrace. The exit status stays 130.
- `chi -p` shows the after_turn hooks' notices (source-links' `sources:`, any notifier), which it lost: with
  `--non-interactive` on stderr after the answer; attached (input from a pipe) it waits for them and shows them
  before it detaches.
- `chi -p … --non-interactive` prints the retry lines on stderr (`↻ empty answer, asking again (1/1)`, `retrying
  (1/5 in 0.5s): …`), as the REPL shows them, instead of nothing.
- A native llama.cpp turn sends `GET /props` once, not twice.
- After a failed `/props` probe, a server that then answers is probed again at the next turn, instead of the
  failure being reused for 30 s.
- A request to a model server is sent only as many times as chi's own retries say: Ruby's hidden extra retry is off.
- The served-model notice no longer treats `gpt-4` and `gpt-4o` as the same model: a served name counts as the
  asked one only when what follows starts with `:`, `-`, `@` or `/` (`qwen3` = `qwen3:latest`).
- A Gemma thought channel (`<|channel>thought` … `<channel|>`) is stripped as a whole block, so the model's
  reasoning no longer shows up in the answer.
- An unknown model profile name falls back to `qwen36`, the same default as everywhere else, instead of `gemma4`.

Update with `gem update samagotchi` (or `chi update`); no bundle changed.

## [0.18.0] - 2026-10-03

### Added

- The guardrails bundle (0.4.0) asks before git that changes another checkout: `cd ../main && git commit`,
  `git -C ../main add .`, an `execute` with `cwd:` there (commit, add, reset, checkout, switch, rebase, merge, push,
  stash, rm, mv, cherry-pick, revert, pull, restore, am). Read-only git and tests there still run unasked. Its card
  offers once, this session, or "rule in this repo" (stored, so later sessions there don't ask); switch it off with
  `guardrails.disable: [git-outside-repo]`. Run `chi update` (or `chi bundle upgrade guardrails`) to get it.
- Web: a tab left open across a `chi web` upgrade says so: when its event stream reconnects to a newer chi, a toast
  `chi was updated to X` offers a Reload button (it never reloads by itself; ✕ dismisses it).
- `chi bundle trash` lists the bundle trash (moved files from uninstalls/upgrades) oldest first, with file count,
  size, and age; `--empty` deletes all folders, `--older-than DAYS` keeps only recent ones, `--dry-run` previews.
- A turn that runs out of iterations now waits as a question (kind `continue`, the step-limit question):
  `chi send --wait` exits 3 with it, `chi answer --option Continue|Stop` answers it, and the web badge and bell show
  it. The web draws it as a card with Continue, Stop and a reason for Stop; `chi --attach` reads the continue words
  at its prompt (Enter continues). A parent agent may Continue unless `turn.parent_continue: false` (config.yml only);
  a delegate's goes back to the parent model.
- `turn.max_iterations` (default 100, env `SAMAGOTCHI_TURN_MAX_ITERATIONS`) sets the per-turn step limit;
  `--no-interrupt` turns get the larger of 1000 and it.

### Changed

- `write-outside-repo` and any `path: outside_repo` rule measure from the session's repo (not a plugin call's own
  `cwd:`), with symlinks resolved: `/tmp/x` and `/private/tmp/x` are the same
  folder, and a link in the repo that points elsewhere counts as outside. Writes into tmp folders (`$TMPDIR`, `/tmp`)
  no longer ask, unless the session itself lives there. Hook events' `targets` gain `git_dirs`.
- A one-word `/word` that no command answers (`/modle`) is no longer sent to the model as a prompt: every UI
  (the REPL, the attached TUI, the web composer) prints `Unknown command /modle. Did you mean /model? /help lists
  the commands.` instead, with the "Did you mean" part only when a command name is close. Lines that are prompts
  (`/foo bar`, `/usr/bin/env is missing`) still go to the model.
- `chi send --wait` reports `limit` instead of `no_answer` when a turn ran out of iterations and nobody can answer
  (an older worker), with how to continue it.
- Stop at the step limit (`/continue no`) keeps the turn's work, with a note for the model, instead of erasing the
  prompt and everything the turn did; `!rollback` still erases it. Reminder turns follow `turn.max_iterations`.
- The web page's end-of-turn and card re-reads fetch only what they show: the session's state, the last answer,
  that turn's timings and the cards, from a new light worker read (`GET /session/:id/tail`) instead of the
  whole conversation and timing history, so they stay the same size however long the session runs.
- `execute` gives a command 120 s by default (was 30 s) before it is killed; `execute.timeout_sec` /
  `SAMAGOTCHI_EXECUTE_TIMEOUT_SEC` still set it.
- An `execute` command killed at its time limit says how to run a long one: a second line
  `(killed at the limit; for a long command use task_create, then task_wait)` follows `Error: command timed out after Ns`.
- `read` with only `end_line` reads from line 1 instead of failing with "start_line must be provided". A range
  `edit` with only `end_line` still refuses (it would overwrite the top of the file) and now says what to pass:
  `pass start_line too (1-based, the first line to replace)`.
- In a worktree or subfolder, the system prompt's "Project root" line now says it is only where shared project
  memories come from, and to read, edit, run and commit in the current working directory; a model took the root for
  its workspace and committed to the main checkout.

### Fixed

- Web: a session waiting on a plugin card (check-in's Nudge / Keep going / Stop) shows its "needs you" badge as a
  pill on its session card again; it was drawn as a large empty circle over the card.
- Web: with a prompt queued behind a turn, the next turn's live timing line no longer freezes or takes the
  previous turn's number when the previous turn's re-read lands late.
- `chi sessions list` shows the first message of a session that has no turn yet, such as one started with
  `chi send --new -m "/model x"` or from the web start page; its row was blank.
- Web: a terminal-only command (`/stats`, `/exit`, `/recap` …) typed as the start page's first message is answered on
  the start page; it no longer starts a session just to show that reply.

Update with `chi update`: the guardrails bundle moves to 0.4.0 (the `git-outside-repo` rule; it needs chi 0.18.0).

## [0.17.0] - 2026-10-03

### Added

- The system prompt names the model the session runs on: `Model: this session runs on box:gemma-small (host box,
  box.test:8080; model key gemma-small).`, plus a line to answer "which model are you" from it, not from training
  (a fine-tune often knows only its base model's name), and that model-only guidance goes in
  `memory_write current_model_only: true` overlays. A local llama.cpp host whose `/props` names another model adds
  `; the server says it serves <name>`. The line changes only with `/model`.
- `execute` and `task_create` export `SAMAGOTCHI_SESSION_MODEL`, the session's model ref (it follows `/model`; the
  model's `env` can't set it).
- Plugins: `ctx.model` (the session's model ref, right after `/model` too) and `ctx.model_key` (its memory overlay
  key).
- `chi self` has a `model key` row: the memory overlay key of the model it reports.

### Changed

- `chi self` run by a session's `execute` reports **that session's** model, and its host, loop, profile, thinking and
  served model: `model  splash:… (this session abcd1234; default main:…)`. Before, it showed the config default
  (or the `--model` the worker started with), wrong after `/model`, for web-picker and `chi send --new --model`
  sessions and delegate children. Elsewhere the row reads `main:… (default)`. `chi self --model` is still the default.
- The identity memory and the preloaded memories (`--memory`, config `memories:`) get their model overlays
  (`<name>.<key>.md`) in the system prompt, as `memory_read` gives them.
- A session's live state (what the web and an attached terminal read from its worker) no longer carries every turn's
  and tool call's timing record, only the newest turn's: reads stay the same size however long the session runs. The
  full history stays in the session's `analytics.json`.
- A memory a bundle installed says so in its `index.md` line, and so in the prompt's memory index:
  `- **memory_guide** · system · 2026-10-03 · 5120 · from samagotchi-system — …`. `memory_write` and `write`/`edit`
  keep the tag; a same-name memory the install skipped gets none. Bundles installed earlier get it on their next
  install or upgrade (the system bundle: with the next chi version).
- `chi bundle uninstall` (and an upgrade dropping a file the new version no longer ships) moves the bundle's memory
  files to `<memories>/.bundles/.trash/<bundle>-<time>/` instead of deleting them, and says where:
  `Moved to the trash: notes.md (…/.trash/notes-bundle-20261003-120000)`. Nothing empties the trash; delete it by hand.
- `chi bundle build` leaves out the memories an installed bundle owns (the system bundle's `identity.md`, a shipped
  bundle's memory), one line each: `Left out identity.md: installed by bundle samagotchi-system (name it to include
  it)`; naming a file in `FILES...` includes it. It now prints the builder's warnings.
- An `index.md` line a bundle install, upgrade or uninstall couldn't write or remove is now a warning
  (`index.md: line for notes not updated (…)`) instead of passing silently; `chi bundle uninstall` of a profile
  prints its bundles' warnings too.
- Web: a composer line is a command only when it names one of the session's commands (or is `!…`); an unknown
  `/word` (a path like `/usr/bin/env …`, a typo) goes to the model as a prompt, as in a terminal, instead of being
  refused with `not a session command`.
- Web: a window under 700 px tall hides the latest-sessions strip by itself (the `▾ N sessions` pill shows it again
  until the window is tall), so a question or approval card in the turn's stage has room for its choices and
  buttons. Taller windows and phones are unchanged.

### Fixed

- `chi self`'s `served model` row for a chat host (`api: openai`), or a server without `/props`, says
  `reported per turn (the server has no /props)`; it said `unknown (no answer from the server's /props)`, which a
  model took to mean the server never said what it served.
- `chi bundle uninstall` no longer deletes a memory the user had before the install. A bundle now records (and
  so upgrades and removes) only the files it wrote; a same-name file that was already there is reported
  `Skipped` and stays the user's, on install, re-install and upgrade. Before, it was recorded with the user's
  content as its base, so uninstall removed it without `--force`: a third-party bundle shipping `notes.md`, or
  `chi bundle build` then installing the result on the same machine. An upgrade no longer reports such a file as
  a conflict (or `chi update --dry-run` as kept). Bundles installed before this fix may still list such a file;
  uninstall now moves it to the trash (below) rather than deleting it.
- A memory file two installed bundles list (one an older install adopted, like `identity.md` under both
  `samagotchi-system` and a `chi bundle build` of your memories) stays when one of them is uninstalled, or drops it
  in an upgrade: `Kept identity.md: bundle samagotchi-system has it too`. It goes with the last one.
- Web: after a reload, a turn with an empty retry mid-turn shows each tool row's own duration; the rows took their
  records by iteration, so every call after the retry showed the wrong one, or none.
- Attached TUI: `/detach` typed at a question's `?` prompt detaches (the question stays open), as Ctrl-D does; it
  was read as an answer and refused as an unknown option.
- Attached TUI: joining a turn while a tool call runs (a long `delegate`, a slow command), its row's duration counts
  from the call's start, not from the join.
- Web: in a short window a question or approval card that opens in the turn's stage is scrolled into view (its
  choices and buttons); it sat below the prompt and headline, out of sight.
- A session command sent as a message runs as the command, as typed in a terminal: `chi send -m "/model x" ID`,
  `chi send --new -m "/model x"`, `chi -p "/model x"` (attached and `--non-interactive`) and the web start page's
  first message went to the model as a prompt. `chi send` says `sent as a session command`; with `--wait` there is
  no reply to wait for (exit 0, `--format json` status `command`). An unknown `/word` still goes to the model.
- macOS 26: a dead worker's leftover `bridge.json` no longer counts as a live worker. Ruby's `Socket.tcp` with a
  connect timeout returns the socket of a refused connect there, so the check said live: clients tried its port
  first, `chi update` listed the dead worker as running, and an approval relay kept watching a parent that was gone.
- REPL with piped input: when the input ends at a question or approval, no bare `? ` line is left above its
  `(denied)` / `(cancelled)` summary.
- Web: an approval from a delegate its parent isn't waiting on directly rings once (the parent's relayed card), not
  twice: a child's approval now waits 3.5 s (was 1.5 s) for the relay before it notifies on its own. Only delegated
  children's approvals wait; one nobody relays rings that much later.

Update with `chi update` (no bundle changes; the system bundle upgrades itself with chi).

## [0.16.0] - 2026-10-03

### Added

- A delegated child's guardrail approvals go to the parent session's user (the approval relay): while the parent
  waits (`delegate`, `delegate_result`), the child's approval opens as the parent's own approval, in the parent's web
  page and attached terminal, with the same facts and diff and a line naming the delegate (linked) and its task. The
  user answers once there; the parent's model sees only an outcome line in the tool's result (`approval relayed to
  your user: execute: git push → allowed once`). The child verifies each answer with the parent's own worker before
  taking it, and holds a parent agent's answer to its own `guardrails.parent_approvals`. The child's card stays
  answerable (first answer wins) and says it waits in the parent too; `chi sessions list` shows it as
  `waiting (in parent ab12)` (json `relayed_to`), and the web's bell rings once, for the parent's card. The other
  running children's approvals are relayed during a wait too, one card at a time (`+1 more delegate waiting`), and a
  grandchild's hop by hop. The time a card is open doesn't count against the wait's timeout.
- For other parents (`chi send --wait`, `chi answer`), an approval's question block also offers to leave it open for
  the user: `chi send --wait --format json ID` waits until they answer it in chi.

### Changed

- A turn that ends with no answer (the empty-answer retries used up) saves the same shape from both loops: the hidden
  turn note alone. The native loop no longer saves the empty thinking-only reply and a literal `[No response]` (the
  next prompt had two assistant turns in a row), and the chat loop's `(the model returned an empty answer)` is no
  longer the answer text (`chi send --wait` saw it as an answer). The note carries a marker the UIs draw from, never
  sent to the model. Older sessions keep their `[No response]`.
- A parent agent's answer (`chi answer`, a marked `chi --attach`) no longer brings an archived session back to the
  lists; only a human's does.

### Fixed

- A turn with no answer shows one muted line in the attached TUI and the REPL,
  `no answer: the model returned nothing (after 1 retry)`, like the retry row, and so does `chi --resume` when it was
  the last turn (it showed `[No response]` or an earlier step's text as the answer, or nothing).
- The web shows a turn with no answer as the same muted notice where the answer would go, before the timing line,
  live and after a reload; the reload keeps the turn's steps (both thinkings, the retry row inside them). Live it
  showed nothing (native hosts) or an answer bubble below the timing line (`api: openai`); a reload showed
  `[No response]` as the answer with one step fewer, or lost the steps and turned the retry row into a bubble of
  its own.
- Attached `chi -p` from a script exits 1 with `chi: the model gave an empty answer` on stderr when its turn ends with
  no answer, as `chi -p --non-interactive` does; it exited 0 with a blank line (native hosts) or the placeholder text
  (`api: openai`) as the answer. `chi send --wait` reports such a turn as `no_answer` from both kinds of host (an
  `api: openai` host's placeholder was reported as the answer).
- `chi --resume` and `--attach` give the last exchange's replayed tool rows their durations, as the live rows show
  them (`ok (1.3s)`), from the session's saved tool records; a session from before turn ids keeps them bare.
- The web stage's status row reads `∅ no answer` (muted, with a warn edge) for a turn that ended with no answer; it
  said `✓ answered`.

Update with `chi update` (no bundle changes).

## [0.15.0] - 2026-10-02

### Added

- The hidden session strip's pill counts the sessions that wait for you (`▾ 5 sessions · 1 live · 1 waiting`, in the
  warn colour).
- The all-sessions search finds the sessions that wait for you: `waiting`, `question`, `approval` or `needs you`.

### Fixed

- `chi --resume ID` (and `--attach`) shows the last exchange's tool calls as the live tool rows
  (`tool> running command (execute command="true"): ok`) between the prompt and the answer, not the prompt and the
  answer alone.
- A `--no-shared` REPL keeps the session's `cards.json` as a worker does: its turns count, so the cards and notices an
  earlier worker showed stay where they were in the web, and the REPL's own are saved too.
- A deleted, discarded or retention-pruned session takes its plugins' state with it: a bundle's
  `plugins/<bundle>/sessions/<id>.json` (or `<id>/`) under the state dir, such as check-in's `/checkin` settings, no
  longer stays behind.
- `chi self`'s context window row shows the current model's configured window: its `models.<key>.window_tokens`, else
  its host's `hosts.<name>.window_tokens`, else `context.window_tokens` or the default, and says which.
- The web pairs each prompt with its own turn's timing: a failed turn (its prompt went back to you) no longer shifts
  the timing lines and turn numbers of the turns after it. chi saves a turn id on each prompt; prompts saved before
  this still pair by their place.

Update with `chi update` (no bundle changes).

## [0.14.0] - 2026-10-02

### Added

- The web marks a session that waits for you: its card gets a warn border, a pulsing dot and a `question`,
  `approval` or `needs you` badge, and it moves to the top of the strip and the all-sessions view until answered
  (the order holds while the pointer is over the list).
- `models.<key>.window_tokens` and `hosts.<name>.window_tokens` in config.yml set a model's or a host's context window
  for when the server and its model list report none (the model's wins over the host's, and both over
  `context.window_tokens`); the server's `n_ctx` still wins over all of them.

### Fixed

- chi starts under `LC_ALL=C` (or another US-ASCII locale): `chi -p` crashed with `Encoding::CompatibilityError` while
  building the system prompt from a memory index with non-ASCII text. chi and its workers read their files as UTF-8
  whatever the locale.
- The `mcp` bundle (0.4.0, `chi update`) attaches an image an MCP tool names inside its text
  (`Saved screenshot to /tmp/shot.png.`), not only a text that is the bare path; the same checks apply (an image by
  its bytes, under the temp dir or the server's `cwd`).
- An MCP server that sends `notifications/tools/list_changed` has its tools listed again (`mcp` 0.4.0): its saved list
  and the model's tools are replaced from the next turn on. They were only logged.
- An MCP server that exits mid-session starts again on its next call (`mcp` 0.4.0), up to 3 times a session; its tools
  failed until chi restarted.
- A burst of plugin notices no longer pushes cards and questions out of what a reloaded web page or a joining
  `chi --attach` shows: the worker keeps the last 20 of each apart, and never drops a question still waiting for its
  answer.
- `/checkin off`, `/checkin mode …` and `/checkin 30` last for the session across a worker's restart (an idle exit,
  `chi send` waking it): the `check-in` bundle (0.2.0, `chi update`) saves them per session and reads them back.
- `printf '2\n' | chi --attach ID` on a session already waiting on a question answers it: the piped line could be read
  before the question arrived and go in as a new prompt, and the attach then hung.
- A REPL reading its answers from a pipe shows each answer line once (`? 2`), not `? ? 2`, above why it was refused
  or invalid.
- A plugin's cards and a turn's hook notices (loop-guard's "stopped the turn" card and its `loop: … denied` rows,
  check-in's, any bundle's) stay after the worker goes: the worker saves them in the session's folder
  (`cards.json`, the same last-20 caps), the web shows them in place for a stopped session, and a later worker starts
  from them. They used to vanish with an idle exit, a restart or `chi sessions stop`.
- The web marks a tool call a guardrail denied (loop-guard, the `guardrails` bundle, a parent's or the user's Deny)
  `blocked` in red, as the TUI does, live and after a reload; it showed a green `done`.

### Changed

- A host is remote by its address, not by its API key: an `https` url or a public IP address. A llama.cpp on the LAN
  started with `--api-key` (`api_key_env:`) is now local again: chi asks its `/props` for the context window and the
  served model, keeps its model list for 60 s, and gives it no first-token limit. `hosts.<name>.remote: true|false`
  decides it for a host chi gets wrong (an http host named by a public DNS name counts as local).
- Codex CLI counts as a parent agent: an answer typed into `chi --attach` or the REPL from a command Codex runs
  (`CODEX_THREAD_ID` set) is held to `guardrails.parent_approvals`, as one from Claude Code is.
- `delegate` and `delegate_result` report a child's wait with the status words of `chi send --wait --format json`:
  `answered` (was `done`), `question` (was `waiting_for_answer`), `failed`, `canceled` or `no_answer` (was `no_reply`),
  and `running` when the parent's turn is canceled (was `canceled`).

Update with `chi update` (bundles: mcp 0.4.0, check-in 0.2.0).

## [0.13.0] - 2026-10-02

### Added

- `chi send --wait --format json` prints one JSON object on stdout however the wait ends: the reply, a question with its
  options and the `chi answer` command for it, or the status and a detail line, for scripts and parent agents.
- `chi answer ID --question QID --option N` (or `--text`, `--dismiss`) answers the question a session waits on and
  waits for what comes next, as `chi send --wait` does, so an agent running chi as a sub-agent can answer chi's
  questions itself. `chi send --wait -m` to a session waiting for an answer is refused with the `chi answer` command
  for it.
- An approval answered with `chi answer` can be denied, not allowed: allowing is the user's (the web, `chi --attach`).
  `guardrails.parent_approvals: once` in config.yml (no environment variable) lets "Allow
  once" through, never a wider scope, and never on a call that changes chi's own config, hooks or guardrail rules; an approval whose offered scopes are missing lets only Deny through. The worker
  checks it again with its own config (`chi answer` marks its answers); the web and `chi --attach` keep every scope.
- `chi sessions list` shows a session waiting for an answer as `waiting`; `--format json` has `waiting` (`question`,
  `approval` or `hook`) and `waiting_id`, the question's id for `chi answer --question`.
- docs/sub-agent.md: running chi as another agent's sub-agent, with instructions to paste into its `CLAUDE.md` /
  `AGENTS.md`.

### Changed

- The `guardrails` bundle (0.3.0) asks before answering chi's questions around `chi answer`: `chi --attach` / `chi -p`
  with stdin from a pipe, a here-string or a file, and `curl`/`wget` to a session's `/answer` route.
- An answer typed into `chi --attach` or the REPL counts as a parent agent's, held to `guardrails.parent_approvals`,
  when stdin isn't a terminal or `CLAUDECODE`, `AI_AGENT` or `SAMAGOTCHI_PARENT_SESSION` is set: a piped `y` no
  longer allows an approval at any scope. chi's `execute` and `task_create` export `SAMAGOTCHI_PARENT_SESSION` (the
  session's id) into the commands they run, and the model's `task_create` env can't set it.
- `guardrails.enabled` and `guardrails.small_models` are config.yml only: `SAMAGOTCHI_GUARDRAILS_ENABLED=false` no
  longer switches guardrails off, and a worker unsets every `SAMAGOTCHI_GUARDRAILS_*` it inherits, so a parent agent
  starting or waking a session can't switch its guardrails off. `XDG_CONFIG_HOME` still picks the config dir.
- `chi send --wait` exits 4 (not 1) when `--timeout` passes with the turn still running.
- Attached `chi -p` from a script exits 3 (not 1) when it leaves a question or an approval waiting for an answer,
  and prints the whole question on stderr with the `chi answer` command for it, as `chi send --wait` does.
- For an approval, the question block, `answer_with` and the refusal tell a parent agent to deny it and tell its
  user (`--option Deny --text WHY`), not `--option N` or `chi --attach`; other questions keep their wording.
- `chi send --wait`'s exit 3 prints the whole question on stderr: its text, numbered options and how to answer it.
- `delegate` / `delegate_result` on a child waiting for an answer give the whole question: its text, numbered options
  and the `chi answer` command for it.
- `chi send --image` with a missing file or one that isn't an image exits 1 (not 2, which is for usage errors), and
  with `--wait --format json` prints the JSON error line.

### Fixed

- The web no longer notifies about, or draws, a question a chi REPL is asking: the web can't answer it there.
- `delegate_result` on a child whose worker died says `worker_gone` instead of waiting for, or reporting, a question
  nobody can answer; `chi send --wait` and `chi answer` no longer report such a question as waiting either.
- Answers from Splash no longer start with two blank lines (a workaround until Splash drops them itself).
- An error in chi's work after a turn's answer no longer also reports the answered turn as failed.
- A Stop while a turn is still starting (chi asking the model server about the model) now ends the turn there: no before-turn hooks run and a due reminder stays due.
- `recap.model` set to a model id without a host no longer turns the recap off: it asks the host a bare `--model` goes to.
- AGENT.md is found at the top of the git work tree when chi runs in a subdirectory (one in the current directory still wins).
- `execute.timeout_sec` in config.yml (or `--execute-timeout-sec`) sets how long an `execute` command may run, like `SAMAGOTCHI_EXECUTE_TIMEOUT_SEC`; it no longer warns as an unknown key.
- A bundle's `requires_chi` now applies to its hooks too, not only its plugin: on a too-old chi they don't load, with a notice.
- `chi bundle install` and `chi bundle status` say when a bundle's hooks won't load because chi is older than its `requires_chi`, also for a bundle without a plugin.
- A model named with a disabled host's prefix (`box:model` where `hosts.box` has `enabled: false`) is refused with "host 'box' is disabled" instead of going to the default host as a model id.
- A Stop while a turn is still starting no longer uses up the warning about guardrails or plugins that failed to load: the next turn shows it.
- A plugin or MCP tool call reads the same in logs, rows and hooks' `content` whatever the model format or Ruby version: its arguments as JSON (Qwen calls showed Ruby's Hash#inspect, which changed in Ruby 3.4). A plugin tool returning a Hash or Array gives the model JSON too.

Update with `chi update` (bundles: guardrails 0.3.0).

## [0.12.0] - 2026-10-02

### Added

- `chi models [--format json] [--timeout S] [TEXT]` lists the names `--model` takes from every host (default first,
  then `host:id`, then aliases), waiting at most 4 s for the hosts; exit 1 when no host listed.
- The desktop helper chooses the model for a new session: ⌘M (or a click on the new row's model) opens a searchable
  chooser of every host's models and aliases; the pick and five recent ones are remembered. Run `chi desktop upgrade`.

### Changed

- `chi self --model` prints an alias default as the ref it resolves to (`box:gemma-small`, not `small`).

### Fixed

- A failed turn's messages and its `turn_failed` event reach a joining client together (a snapshot taken in between
  could show one without the other).
- A Ctrl-C while an `after_turn` or `session_end` hook runs no longer cancels the turn that already answered: the
  answer stays in the session (it was replaced with a cancel note and a second end event).
- A web Stop sent right as a turn starts (while chi asks the model server for its settings, a first turn's /props
  probe) cancels the turn at once; it used to answer "not running" and the turn ran on. A failed probe there now ends
  the turn as failed instead of leaving the session marked running.
- Reminders keep firing on their own while a session is idle. A reminder that a prompt's turn delivered just as the
  idle check found it due, or a reminder turn that failed before it started, could stop them until the next prompt.

Update with `chi update` (no bundle changes); run `chi desktop upgrade` for the desktop helper's model chooser.

## [0.11.0] - 2026-10-01

### Added

- The web composer has the TUI's prompt history: ↑/↓ walk the prompts typed in either (↑ with the caret on the first
  line; ↓ past the newest brings your draft back). A running TUI picks up lines typed in the web, or in another
  terminal, without a restart.
- Hooks and plugins: `:after_tool_call` carries the call's `status` (`ok`, `error`, `blocked` or `stopped`), the one its
  activity line shows, worked out from the full output (`output:` is capped).
- The `skills` bundle (0.1.5) tells a failed step by that `status` instead of matching the output's wording: an
  execute killed by a signal now counts as failed, and an `Error:` line in the output of a command that exited 0 no
  longer does. It needs this chi.

### Changed

- The prompt history keeps 100 entries (was 20), is written under a lock and replaced whole (no lost lines when two
  chi processes write at once), and is now mode 0600.
- With an OpenAI-compatible chat host (`api: openai`), the context value in the REPL's status line and the web's ctx
  meter now moves during a turn, before each request, and the model gets the same short `[CONTEXT: …]` line the
  llama.cpp loop gives it once usage rises past 40 % (`context.status_thresholds`). Before the host reports its first
  token counts, the value is an estimate.
- Model aliases apply once (an alias pointing to another alias sends that name as written; chi warns at start), and a
  session stores the resolved model (`box:gemma-small` for `tiny`) plus the name it was typed as (`model_typed`), so a
  resumed session keeps its model when an alias is retargeted. With a `default.model` alias, memory overlays and the
  guardrails' `models:` rules now go by the alias's target (an overlay saved under the alias is still read).
- Breaking: only `:` names a host in a model ref. `/` is part of the id, so `openai/gpt-4o` (an OpenRouter id) goes to
  the default host as written even when a host is named `openai`. chi always wrote `host:`; a hand-written
  `host/model` in `default.model`, an alias or a saved session warns at start (fix it with `host:model`).
- `/models` shows a `host:model` alias only under its own host.
- Breaking: an unqualified model name is routed by exact id only. It goes to the default host when that host lists it,
  else to the first host in `hosts:` order that does (it was whichever host answered `/models` first), else to the
  default host; substring routing is gone (`/model gemma` no longer picks a local host listing `gemma-…`: use
  `box:gemma` or the exact id). chi warns at start about a host named like a model family (`qwen3`, `llama`, …).
- `recap.model` is a model ref like any other: an alias is applied, and `recap: {model: box:x}` with no `host_ref` recaps
  on `box` (it turned recap off). Breaking: `recap: {host_ref: a, model: b:x}` now warns and turns recap off instead of
  silently asking `a` for `x`.

### Fixed

- `recap: {host_ref: openrouter, model: openai/gpt-4o}` sent `gpt-4o`.
- An alias in `default.model`, the web's new-session model, `chi send --new --model` or a plugin fork was sent to the
  server as the alias, not its target; `chi self` named a different model than the worker sent.
- `/model box:tiny` (an alias for `box:gemma-small`) sent `box:gemma-small` to box; `/model openrouter:tiny` is now
  refused (the alias names host `box`), in the TUI and as a web 400.
- `models: {small: …}` now applies after `chi --model small` and after resuming such a session.
- A TUI already waiting at `>` shows a prompt just typed in the web (or another terminal) at the first ↑, instead of
  only from the next prompt on.
- The `known-names` bundle checks the name in `~name` (that user's home folder): `ls ~myname` is no longer rejected
  as a near miss of `myname`, and `ls ~mynmae` is caught.
- `chi sessions` usage errors exit 2, as every other command's: an unknown subcommand, `stop` with no ids, a bad
  `list --format` or `--scope`, and now also an unknown flag or a flag missing its value for `list`, `prune` and
  `clean` (they were ignored). Each prints what was wrong and the usage on stderr. A session that is unknown or
  refused still exits 1.
- With a llama.cpp, mlx or oMLX server (no `api: openai`), an empty answer cut short because the context is full
  (90 % or more) is no longer asked again, as `retry.empty_answer` documents and as with OpenAI-compatible chat
  hosts; a thinking loop cut by the output cap still is. These loops' `generation_completed` events and log lines now
  carry the `finish_reason` too.
- With an OpenAI-compatible chat host, an answer of only whitespace is an empty answer, as with llama.cpp: asked again
  (`retry.empty_answer`) instead of saved, and with no retry left the turn says the model returned an empty answer.
- `--no-interrupt` (and `no_interrupt: true`) now raises the tool-call limit to 1000 in the in-process REPL with an
  OpenAI-compatible chat host too; it only applied to llama.cpp, mlx and oMLX hosts there.

Update with `chi update` (bundles: known-names 0.1.4, skills 0.1.5).

## [0.10.1] - 2026-10-01

### Fixed

- The `known-names` bundle no longer rejects a shell glob of a known name, such as `ls -d myrepo*` in a repo named
  `myrepo`: a token with `*?[]{}` is not checked.
- The `skills` bundle no longer counts a call that a guardrail or the user denied as a failed skill step, so it
  doesn't steer the model to fix the skill or say "a step failed" at the turn's end.

Update with `chi update` (bundles: known-names 0.1.3, skills 0.1.4).

## [0.10.0] - 2026-10-01

### Changed

- Built-in tool calls are built the same way for every model format (Gemma and Qwen native, OpenAI-style chat), so
  they no longer differ by format. As part of that:
  - `edit` takes the old and new text as two fields (`old_text`, `new_text`), so old text that contains `</old>` is
    no longer cut short; `edit` without `new_text` is an error (it deleted the matched text; pass `""` to delete).
  - `write` without `content` is an error with every model format (Gemma and Qwen emptied the file).
  - `register_reminder` from a Qwen model without an interval no longer always fails.
- Plugins: `ctx.notify`, `ctx.ask_user`, `ctx.steer`, `ctx.stop_turn` and `ctx.stop_generation` are the one way a plugin
  acts; inside a `chi.on` block they act for that event as `event[:x]` does (`ctx.stop_turn` in `:before_tool_call`
  denies the call, `ctx.steer` from `:after_turn` is false), and as before anywhere else (commands, your own threads).
  Plain hook files keep `event[:x]`.
- Attaching to a session mid-turn (`chi --attach`) shows the turn's finished tool calls as they looked live, with
  what each did and how long it took (`tool> running command (execute …): ok (1.3s)`), when the worker runs this chi.
- `chi bundle` usage errors (unknown subcommand or flag, a missing argument) exit 2 like every other command, not 1.
- A config hook with `on_error: log` warns as `[samagotchi:hooks] <file> (config) failed: <error>`, the same shape as a
  bundle hook's warning; a fail-closed bundle guardrail's deny reason reads `... (bundle <name>) raised <error>`.
- Bundles (`chi update`):
  - known-names 0.1.2: corrects a near-miss name only in paths, `cwd` and commands, no longer inside text being
    written to a file (`write`/`memory_write` content, `edit`'s old and new text, where a correction could stop the
    edit matching).
  - loop-guard 0.2.2: tells repeated `edit` calls apart by their old and new text; acts through `ctx`.
  - skills 0.1.3 and mcp 0.3.2 (mcp now needs chi 0.8.0): write a skill's history and the MCP tool cache through a
    unique temporary file, so two workers saving at once no longer collide.
  - check-in 0.1.3 acts through `ctx`; source-links 0.3.1 drops dead code. They behave as before.

### Fixed

- Web: a Gemma model on a native llama.cpp host streams its answer into the reply as it writes (it showed only when the
  turn ended), with its thoughts in the thinking block; the attached terminal shows them as thinking and the answer as
  writing.
- `execute` with a `cwd` now runs in that directory with Gemma and Qwen native tool calls too (the directory was
  dropped and the command ran in the project root).
- `/model … --default` and `/model … --alias` keep the comments and layout of `config.yml`: they change one line
  (or add one) instead of rewriting the whole file.
- `chi sessions stop` marks the session with a `stopped` file in its folder instead of rewriting its session file, so
  a worker saving at that moment can no longer undo the stop (or lose its own save); a resume removes the file.
- The web's answer, dismiss, command and cancel calls fail the same way: a worker that doesn't answer in time is
  504 ("did not answer, so ... was not ..."; cancel said "not running"), a worker running an older chi is 501 with
  how to restart it (an answer said "not running").
- A web page joining (or re-syncing with) a live session gets its status and pending question as of the same moment
  as the messages; they could be a step newer.
- The web's `POST /api/sessions/:id/turn` refuses more than 20 images in one message, as a live worker already did.
- Web: switching sessions no longer briefly shows the previous session's "delegated by" link in the info bar.
- The terminal's "retrying (1/3 …)" line counts retries as the web does (it said "1/4", counting the first try).
- `chi self`'s thinking line finds a `models:` entry under the model an alias points at, as a turn does.
- A `required: true` config hook that raises something other than a StandardError (e.g. `NotImplementedError`) denies
  the tool call like any other raise, instead of escaping the guardrail check.

Update with `chi update` (bundles: known-names 0.1.2, loop-guard 0.2.2, skills 0.1.3, mcp 0.3.2, check-in 0.1.3,
source-links 0.3.1).

## [0.9.0] - 2026-10-01

### Changed

- A small change to a memory or skill can go through `edit` on its file instead of rewriting it all with
  `memory_write`; the prompt, the memory guide and the nudge below say so. `write`/`edit` on a memory's file
  refresh its line in `index.md` (date, size; the description is kept), and the default guardrails no longer ask
  before them as "writes outside the repository".
- The system prompt no longer tells the model to keep `index.md` updated (`memory_write` does it); its result
  says "Index line refreshed automatically." instead of naming the index file.
- `skills` bundle 0.1.1 (`chi update`; needs chi 0.9.0): a skill changed some other way (an `execute` running `sed`) counts as
  updated: you get the usual "skill X updated" line, `/skill diff` has the old text, and the nudge and the turn-end
  "wasn't updated" line no longer fire for it. The nudge asks to `edit` the changed step rather than rewrite the
  whole skill.

### Fixed

- `chi bundle install` of a bundle that's already installed no longer says "Skipped X (already exists; use --force
  to overwrite)" for a file that's the same as the bundle's; it skips it quietly and says once that
  `chi bundle upgrade NAME` updates the bundle and keeps local edits. A file skipped for a local edit no longer
  also reports a checksum mismatch.
- `chi bundle install` and `upgrade` no longer list a bundle's unchanged guardrail rule files as "Installed"; they
  are skipped as already up to date like its memory files.
- A memory file you edited, then `chi bundle install` of its bundle again (skipped for the edit), no longer gets
  overwritten by the next `chi bundle upgrade`: the re-install kept your edit as the bundle's base, so the upgrade
  took it as unedited.
- `chi sessions list --sort/--order` is no longer ignored with `--live`, `--cwd` or `--format`.
- A tool's time in the web's turn timing and the debug log's `tool_call_completed ms:` no longer counts the wait for
  a guardrail approval; the log line shows the wait as `waited_ms:`.

Update with `chi update` (bundles: `skills` 0.1.1).

## [0.8.1] - 2026-10-01

### Added

- Guardrail rules can name the models they apply to (`models: small`, or globs on the model name). The guardrails
  bundle (0.2.0, `chi update`; needs chi 0.8.1) adds two asks only small models get: `git checkout -- <file>` /
  `git restore` (discards uncommitted changes) and `git stash drop`/`clear`. Small is `guardrails.small_models`:
  `auto` (the default: 32B or less by the size in the model's name, an MoE's active size counting), a list of
  globs, or `[]` for none. A chi older than 0.8.1 that shares the bundles dir (a checkout next to the gem, or a
  worker still running after a gem update) doesn't know `models:` and denies every tool call until it is
  restarted on the new chi.

### Fixed

- A tool row's time in the REPL and the attached TUI no longer counts the wait for a guardrail approval
  (`blocked (2m 54s)` for a call denied at once).
- docs/guardrails.md: rules are read again on the next tool call after config.yml or a bundle's rules change, with
  no restart.

## [0.8.0] - 2026-10-01

### Added

- Bundle profiles: `core` (loop-guard, check-in, guardrails) and `dev` (known-names, mcp, btw, skills,
  source-links) install a set of the shipped bundles, `chi bundle install core`. A bundle you uninstall stays
  out when the profile is installed or upgraded again, and `chi update` installs a bundle a new chi adds to a
  profile you have. `chi bundle uninstall core` removes its bundles, `chi bundle list` and `status` show them.
- `chi bootstrap` installs the system bundle and the `core` bundles, and on a terminal offers `dev`. Existing
  installs get neither by themselves.

### Changed

- Dismissing a question (Esc, an empty answer, or no one to answer in `-p`) now tells the model not to do what it
  asked about, or anything else that changes files or state, and to wait, instead of "go on with your best
  judgement".
- The system bundle tells chi to stop and ask on anything unexpected while following a skill (a failing check,
  output that differs from a step, a warning the skill doesn't mention) instead of improvising a fix.
- `chi bundle list` and `chi update`'s footer list the shipped bundles that aren't installed under their
  profile (`core (…)`, `dev (…)`).
- `chi bundle status` without a name lists a bundle whose `manifest.json` doesn't parse as unreadable instead of
  failing.
- The web stage view flashes a plugin's nudge ("↪ check-in nudged the model") and a hook's info notice in its
  trail for about 4 s, as it already did a warn notice, so they are seen while the turn runs with the block
  closed. chi's own "asking again" row does not flash (the status line says it).
- A turn a hook stops (loop-guard, check-in's Stop) tells the model which hook stopped it and why.
- With custom `context.status_thresholds`, the context guidance follows them (the top bucket reads critical)
  instead of calling every bucket healthy.

### Removed

- `POST /api/sessions/:id/answer` no longer takes the unused aliases `question_id`, `selection`, `other` or
  a nested `answer` object: only `id`, `selected` and `freeform`, as the web page sends them.
- Sessions no longer write plain-text input for a worker from before 2026-09-23 (one that advertises no input
  format) or refuse images to one that predates them (`images_unsupported`), and a worker no longer reads
  `input/*.txt`: every chi since then writes and reads JSON input. A worker that old never exits by itself;
  restart it (`chi sessions stop ID`, then send to it) before upgrading.
- A worker from before the owner lock (2026-09-22) no longer counts as a session's owner through its pid file:
  only the lock holder does, so a stale pid file whose pid was reused no longer makes a session look busy.

### Fixed

- A hook or plugin that fails while watching the stream is logged once a minute instead of on every batch
  (it printed to stderr on every fire).
- The web stage view's headline skips lines inside a code fence.
- A question left open when a session's worker died no longer stays pending: the web and the hub stop showing
  it (and the "needs you" badge) at once, and the next worker drops it.

### Security

- Session ids from outside (the worker's Bridge, the web routes, `chi send` / `note` / `sessions`,
  `--resume` / `--attach`, the delegate and send_note tools) are checked in one place, so an id such as
  `../x` can no longer reach a path outside the sessions folder. The Bridge answers 400, the web 404.

Update with `chi update`. New bundles: `core` 0.1.0 and `dev` 0.1.0 (install with `chi bundle install core`,
`chi bundle install dev`); existing installs don't get them by themselves.

## [0.7.0] - 2026-09-30

### Added

- The desktop helper also sends to agent CLIs (claude, codex, …) in kitty windows: with `kitty.listen_on` copied
  from kitty.conf (and `chi desktop upgrade`), the panel lists them in a "kitty" group next to the sessions; ⏎
  pastes the quote, message and image paths and presses Enter, the new ⌥⏎ only pastes (so several screenshots
  can pile up), and one send can go to chi sessions and kitty windows together. ⌥⏎ no longer inserts a newline
  in the panel (⇧⏎ does). See docs/desktop.md "Agents in kitty".

Update with `chi update`. No bundle versions changed.

## [0.6.0] - 2026-09-30

### Added

- Plugins can watch a response while it streams: the `:generation_progress`
  hook gets the new thinking and text in batches (2000 chars or a second),
  and `event[:stop_generation]` / `ctx.stop_generation` cut the generation
  while the turn goes on: the model is asked again (`↻ cut by <bundle>,
  asking again (1/1)`), using the `retry.empty_answer` budget. See
  docs/hooks.md, "Watching the stream".
- loop-guard 0.2.0 watches the model's thinking while it streams: thinking
  that goes round in the same few sentences is cut and the model asked
  again; if the retry loops too, the turn stops with a card. On by default
  (`bundles: loop-guard: thinking: watch: false` turns it off); upgrade the
  bundle with `chi bundle upgrade loop-guard`.
- The desktop helper shows the model a new session will use, next to "New
  session" (from the new `chi self --model`, which prints the resolved default
  model).

### Changed

- `chi web` draws turns with the stage view by default (`web.view: stage`:
  the running turn pinned above the composer). `web.view: turn`
  (`--web-view turn`, `?view=turn`) brings back one block per turn in the
  history.
- In the stage view, a plugin card with buttons (check-in's Nudge / Keep going
  / Stop) sets the status to "waiting for you" while it's unanswered, and the
  headline shows plain text while the answer streams (no `|`, `**` or `#`).
- On a phone, the session footer hides the "copy chi --attach" chip.
- `delegate` and `delegate_result` with `timeout: 0` look once and return at
  once (a negative timeout counts as 0) instead of waiting 600 s.

### Removed

- The web chat view (`web.view: chat`, `--web-view chat`, `?view=chat`): the
  stage and turn views draw every turn. A config that still says
  `web.view: chat` warns about the invalid value and uses the default;
  `?view=chat` in a page URL is ignored.

### Fixed

- A reload of the web page, or joining a running turn, shows the turn's own
  rows where they were live: the "↻ empty answer / cut by <bundle>, asking
  again" row (also when `chi --attach` joins), an answered or dismissed
  question card, and a line sent while the turn ran (a "steered" bubble in
  that turn; it no longer splits the turn in two, which shifted the timing
  lines of later turns). A guardrail or plugin load warning comes back above
  the turns after it instead of at the end, and a canceled turn's timing
  line says "· canceled" live too. Rows and cards of finished turns last as
  long as the session's worker.
- A cancel racing a web page's refresh while a question was open could
  freeze the session's worker (a lock-order deadlock).
- `chi bundle upgrade --dry-run` on a bundle that isn't installed wrote the
  files anyway; it now writes nothing.
- `chi bundle install` / `upgrade` with a source that doesn't exist says
  "Install failed: source does not exist: …" instead of a Ruby backtrace.
- `chi sessions prune --keep N` counts only the sessions that stay: a
  leftover scratch session as the newest one no longer makes `--keep 1`
  delete every session.

Update with `chi update` (loop-guard 0.2.0: the thinking watch).

## [0.5.1] - 2026-09-30

### Fixed

- `chi desktop install` / `upgrade` builds the helper again on Macs whose
  Command Line Tools lack SwiftUI's macro plugin ("plugin for module
  'SwiftUIMacros' not found", since 0.5.0's image thumbnails).
- After updating chi and restarting `chi web`, the browser loads the new page
  code on the next reload instead of running the old one for up to an hour.
- A plugin's warning card stays in sight when its step closes while the turn
  goes on.
- Sessions on OpenAI-compatible hosts no longer fail to send a request when a
  message with an image also carries text with broken UTF-8 bytes.
- `delegate` and `delegate_result` return as soon as a delegated session's
  turn fails, instead of waiting out the 10-minute timeout when it failed
  quickly.

Update with `chi update`. No bundle versions changed.

## [0.5.0] - 2026-09-30

### Security

- `chi web` and the worker Bridge refuse requests from other websites. Before,
  a page open in your browser could start a session that runs commands, or
  read your sessions and their output. Please update if you run `chi web`.

### Added

- Skills: a memory named `skill_<name>` holds the steps of a task you did with
  chi. Say "let's memorize this" and chi saves it; next time it reads and
  follows it, and fixes a step that turned out different in the same turn
  (docs/memory.md, Skills). The system bundle's identity and memory guide
  teach it.
- The `skills` bundle (`chi bundle install skills`): `/skill save [name]
  [--system]`, `/skill list`, `/skill show`, `/skill diff`; older versions of
  each skill kept (`history_keep`) with a one-line diff after every update;
  a nudge when a followed skill's step fails and the model goes on without
  fixing it (docs/plugins.md, The skills bundle).
- `chi web --web-host lan` (`web.host: lan`, or one of this machine's IPv4
  addresses): the web UI on your phone. chi web also listens on the LAN
  address and prints a link with an access token and its QR code; every
  request from another machine needs the token, which the page keeps in a
  cookie. `chi web --new-token` replaces it; `chi self` says when chi web runs
  on the LAN. Plain http: for a home network only. New runtime dependency:
  `rqrcode_core`.
- A third web view, `web.view: stage` (`--web-view stage`): the running turn
  sits above the composer, its tool calls in an expandable cloud, and hands
  off smoothly into the history when it ends. `web.view: turn | stage | chat`
  replaces `web.turn_view` (turn stays the default).
- The start page's model picker is searchable: models grouped by host, your
  last 5 picks first, every typed word matched ("deepseek4.1 fla" finds
  `openrouter · deepseek/deepseek-v4.1-flash`), arrow keys, Enter and Esc.

### Changed

- config.yml edits apply without restarting `chi web`: new sessions read the
  file, and running ones pick up settings they read each time (retries,
  limits, log level). Old flat `UPPER_CASE` keys and `backend:` are no longer
  read; they warn as unknown keys.
- The terminal REPL (`chi --no-shared`, `chi scratch`) shows turns the way
  the attached terminal does, and all three UIs end a turn with the same
  words ("✕ turn canceled (Ctrl-C) · 3.1s", "✕ turn failed: …"); a provider
  retry shows as a dim line. The REPL-only settings `thinking.ui`,
  `thinking.render_interval` and `status.width_mode` / `max_width` /
  `fixed_width` are gone.
- `session.keep_status` defaults to none: a session left "running" by a
  crashed worker is cleaned up like any other; a session with a live worker
  is never removed.
- `chi send --image` to a model that can't take images is refused before
  anything is sent, with the reason, instead of failing in the session.
- A low/medium/high thinking level on a llama.cpp chat host whose template
  ignores it says so once.
- The web answers `/stats`, `/recap` and `/detach` itself (they're terminal
  commands) instead of showing a worker error.
- Piped input to an attached chi (`echo "do X" | chi`, `chi -p X` with no
  terminal) waits for its turns to end and exits 1 if one failed, instead of
  detaching at once.

### Fixed

- OpenRouter's "overloaded" error sent inside an HTTP 200 is retried like a
  503 instead of failing the turn.
- The context line the model sees during a long tool loop counts the tool
  output added since the last request, so the model knows when to wrap up.
- `chi send --wait` no longer hangs when the turn fails very fast (for
  example right after an earlier failure); it says the turn failed and why.
- On Linux the system prompt now gets the "prefer rg" hint when rg is
  installed (the check only worked on macOS).
- `chi sessions list --live` shows the test sessions of a test run.
- `chi -p` with no terminal (stdin from a pipe or /dev/null) sends its prompt
  once: a failed turn re-sent it in a loop (hundreds of requests a second),
  and an attached `chi -p` didn't send it at all.

Update with `chi update`. Bundle added: skills 0.1.0 (`chi bundle install
skills`).

## [0.4.0] - 2026-09-30

### Added

- `chi update`: brings an installed chi up to date in one command: the gem
  from rubygems, then the system bundle, the shipped bundles you installed and
  the desktop helper (rebuilt only when its sources changed), shown in one
  table. Your edits to bundle files are kept and reported, running workers and
  an old `chi web` are only reported, `--dry-run` shows the plan, and
  `--no-gem` / `--no-bundles` / `--no-desktop` (or `update.*` in config.yml)
  skip parts. The first start of a new chi version says in one line when
  something can be updated.
- A thinking level per model, host or run: `thinking: off | low | medium |
  high | default` (`models.<key>.thinking`, `hosts.<name>.thinking`,
  `thinking.level`, `--thinking LEVEL`). Chat hosts get the matching request
  fields; native Qwen and Gemma turn thinking off. chi says once when a level
  can't work on a host, and a host that refuses the thinking fields (gpt-oss
  on OpenRouter) is asked again without them. `/model` and `chi self` show
  the level.
- Edit previews: an edit/write approval shows the diff it would make, in the
  web card and in the terminal, and every edit/write row gets a
  "diff +3 −1" that opens to the change (live, after a reload and on a join).
- `chi send --image PATH` (repeatable, up to 20): images go with the message
  as attachments, the same as the web composer's chips; converted and
  downscaled once, then copied into each session. Works with `--new` (the
  session starts idle, then gets the message with its images) and `--wait`.
  A missing file or a non-image stops the send before anything goes out.
- The desktop helper takes images: a clipboard screenshot, image files from
  Finder's Send to chi, other apps' image data, or a drop on the panel; they
  show as thumbnails and go with the message.
- source-links 0.3.0: `#12` links to the current project's repo (from its git
  remote) and `owner/repo#12` to that repo; `url:` templates take `{1}`,
  `{name}`, `{repo}` and `{host}`, with `remote:` and `remote_host:` per
  source, and the note lists each link once.
- The web shows when the provider is asked again after an error ("↻ retrying
  (503) in 3 s, 1/2") or a turn waits for a plugin's setup.

### Changed

- A model named with a host that isn't configured (`nosuch:org/model`, or a
  provider's name like `openrouter:x`) is an error that names the host and
  lists the configured ones, in the CLI, `chi send --new`, the web and
  `/model`, instead of going to the default host.
- The terminal no longer rewrites `#word` into a memory reference: "PR #1"
  and "#ff0000" reach the model as typed (Tab still completes `#name`).
- A question you dismiss reaches the model as dismissed, not as a tool
  error, so it keeps asking when it should.
- `/quit` works in the REPL like `/exit`, and the web answers it too;
  `/stats` and `/recap` take trailing words in both terminals.
- A delegated session gets reworded rules: the answer first, then evidence,
  then what's unverified; follow-up messages arrive as new turns.

### Fixed

- A llama.cpp server started with `--api-key` works: the key in
  `api_key_env` is sent on every request (it got 401). A 401/403 from any host
  now says which variable to check or to set `api_key_env`.
- A bundle upgrade that keeps your edited file no longer disables the
  bundle's plugin, and the system bundle stops warning about the same edit on
  every start.
- One bundle with a broken manifest.json no longer stops the hooks of the
  bundles after it from loading.
- A long-running worker picks up edited guardrail rules.
- `write` without content fails instead of emptying the file.
- Per-model `vision:` follows a model alias, like `profile:` and `sampling:`.
- A timeout of 0 in config means the default on llama.cpp hosts too (it was a
  0-second timeout).
- A reminder turn drops a pending continue offer, so a later "no" can't roll
  the reminder back.
- More than 8 options in `ask_user_question` is always an error (one path
  silently used the first 8).
- A memory read with a comma list counts each name in the REPL and the web.
- `/archive` or `/quit` typed during a REPL turn no longer goes to the model
  as text; `EXIT --DELETE` works in any case in an attached terminal.
- `chi bundle status` finds index lines again (it said "no-index" for every
  file).

Update with `chi update` (new in this version: from 0.3.0, run
`gem install samagotchi` once, then `chi update`). Bundle moved:
source-links 0.3.0.

## [0.3.0] - 2026-09-29

### Added

- `chi bootstrap [HOST[:PORT]|URL]`: the first setup in one command. It finds
  out whether the server is llama.cpp or OpenAI-compatible (with no target, it
  looks on localhost's usual ports), picks the model, sends a test request and
  writes config.yml; an existing config gets a `hosts:` entry added after a
  backup, its other lines untouched. `--key-env VAR` for a server that wants a
  key, `--model`, `--name`, `--no-test`, `--dry-run`. The first-run "no model
  configured" line points at it.
- Web notifications: a session that needs you (a question or approval, a
  failed turn, a turn done after 10 s or more) while the tab is in the
  background counts in the page title, `(N) Chi`, and with the new bell in the
  top bar on, shows an OS notification that opens the session.
- `chi scratch`: a one-time session in the terminal that leaves nothing behind.
  It is deleted however it ends, saves no memories and starts no other
  sessions; one left by a killed process goes at the next sweep or
  `chi sessions clean`.
- Archiving a session: `chi sessions archive ID`, `/archive` in a terminal or
  `archive` in the web's info bar hides it (and its delegates) from every list
  and keeps it for good; `chi sessions list --archived` and "include archived"
  in the web's all sessions find it, and a message you send to it brings it
  back.
- `chi send --new` starts a session with the message, the way the web does, so
  it shows in the web at once (`--dir`, `--model`); `chi send --wait` (new or
  one existing session) blocks and prints the answer, exit 3 when the turn
  waits for your answer.
- The `check-in` bundle (`chi bundle install check-in`): after 50 tool calls
  in one turn with no answer (then every 50 more) a card asks you to nudge
  the model, let it keep going or stop the turn; `mode: nudge` nudges it by
  itself. `/checkin` shows and changes it for the session.
- Plugins can steer the running turn: `ctx.steer(text)` and a hook's
  `event[:steer]` put text into the turn as its own message at the loop's
  next step, shown as `<bundle>> nudged: …`; `ctx.stop_turn(reason)` stops it.
- The `source-links` bundle (`chi bundle install source-links`): refs like
  `JIRA-123` or `GH-45` in an answer become links in the web, and a one-line
  `sources:` note follows the turn in the terminal. Sources are patterns in
  `bundles: source-links:`.
- Plugins can change how an answer is shown without changing what the model
  sees: an after_turn hook's `event[:present]` sets a display version of the
  answer, which the web renders (and keeps after a reload).
- Annotate presets: selecting text in an answer offers quick replies next to
  Annotate (default "Agreed" and "Could you please elaborate?"); a pill puts
  the quote and the text in the composer without sending.
  `web.annotate_presets` (`|`-separated or a YAML list; `""` turns them off).
- `sampling:` on a `hosts:` or `models:` entry (temperature, top_p, top_k,
  min_p, penalties, …) is sent with every request to that host or model;
  `temperature: null` sends none, so the provider's default applies.
- `retry.empty_answer` (default 1): when the model returns an empty answer
  (or runs out of tokens while thinking), chi asks again once in the same
  turn; the terminal and the web show "↻ empty answer, asking again".
- The context fill is saved with the session: `chi sessions list` and the web
  list show it (`ctx 12%`), and `/stats`, the status line and the web meter
  show it right after a restart or a reload. Token totals now cover the whole
  session across worker restarts.
- `chi send --wait ID` with no message waits for the session's next reply
  without sending anything (also on a running session), e.g. after `--wait`
  exited 3 for a question.
- The desktop panel has a "New session in <folder>" row (⏎ starts a session
  with the selection there).
- Web notifications also cover a check-in card waiting for you, and a chi tab
  in front keeps the tabs behind it from notifying twice.

### Changed

- Stop ends a turn that is waiting in `task_wait` or running `execute` within
  about a second, and a Stop right after a turn starts ends it at once. A
  background task keeps running: the model is told it's still running and how
  to continue or stop it, and the cancel note lists the session's tasks still
  running. A stopped wait shows as "stopped".
- config.yml: a nested key now wins over its legacy flat `SAMAGOTCHI_*` key
  (one warning names both); an unknown key warns with a did-you-mean;
  top-level keys like `max_tool_output_chars` no longer warn; `no_interrupt`
  and `no_default_input` work from config and env.
- A refused connection to a host fails at once with "can't reach host … — is
  the server running?" instead of retrying for half a minute.
- A host whose `/props` doesn't answer costs one probe per 30 s, not a wait
  at every turn.
- `chi -p … --non-interactive` with an empty answer says so on stderr and
  exits 1.
- docs/configuration.md uses nested keys throughout and lists every setting;
  the README starts with `chi bootstrap`.

### Removed

- The unused config keys `bridge.enable` and `thinking.preview_lines` (they
  now warn as unknown).

### Fixed

- The web keeps a failed turn's prompt and reason after a reload, and a failed
  turn's prompt comes back to the composer, also for a first message from the
  start page.
- Web answer links appear with the answer instead of being swapped in after it.
- The title badge clears when you switch to the tab in Safari, and drops a
  question answered from another tab or client.
- `/archive` and `/exit` typed in the web composer get a short reply instead
  of an error.
- An approval card for a tool without a command or path shows its arguments.
- A hook notice from before the turn stays in its step after a reload.
- Card actions (check-in's Nudge, …) no longer leave a command bubble or line.
- A 404 from a native (llama.cpp) host hints at `api: openai`.
- A config `memories:` entry that can't be loaded is no longer called `--memory`.
- `chi --resume`/`--attach` refuse a leftover scratch session.
- `chi sessions list --live/--cwd/--format` show `[scratch]` too.
- The legacy-key warning names the right nested key.

### Bundles

- New: `check-in` 0.1.1 (`chi bundle install check-in`, needs chi 0.3.0) and
  `source-links` 0.2.0 (`chi bundle install source-links`). No other bundle
  changed since 0.2.0.

## [0.2.0] - 2026-09-27

The first public release. chi is an agent harness for local models
(llama.cpp, mlx-lm, oMLX) and OpenAI-compatible servers, built around memory
and long-lived sessions.

### Added

- One session, three UIs: the terminal REPL, an attached terminal and a web UI
  (`chi web`) join the same session and see the same turn live; a session keeps
  running in a background worker when you detach (`chi --attach ID` comes back).
- Saved sessions (`chi sessions list`, `chi --resume ID`) and a short recap of
  what happened when you come back to one.
- Memory in plain Markdown files, per project and system-wide, with
  model-specific overlays; memory bundles to share and upgrade them
  (`chi bundle install`, `chi bundle list`, `chi bundle upgrade`).
- Plugins (commands, tools, cards, hooks) and an MCP bundle that brings in the
  tools of MCP servers; shipped plugins: `btw` (a side question mid-turn),
  `loop-guard` and `mcp`.
- Guardrails: every tool call can be allowed, denied or asked about first, with
  approvals per session, repo or rule; `chi bundle install guardrails` adds a
  default set.
- `delegate`: the model hands a task to a child session that runs in parallel
  and reports back.
- Images: `@shot.png` in a prompt, or a pasted or dropped image in the web UI,
  for models that can see them.
- `chi note` (background context for a session, no turn) and `chi send` (a
  message into a session, which wakes it if it was stopped).
- A macOS desktop helper (`chi desktop install`): a "Send to chi" Service and a
  hotkey panel that send selected text or the clipboard to your sessions.

[Unreleased]: https://github.com/dm1try/samagotchi/compare/v0.232.0...HEAD
[0.232.0]: https://github.com/dm1try/samagotchi/compare/v0.231.0...v0.232.0
[0.231.0]: https://github.com/dm1try/samagotchi/compare/v0.230.0...v0.231.0
[0.230.0]: https://github.com/dm1try/samagotchi/compare/v0.229.0...v0.230.0
[0.229.0]: https://github.com/dm1try/samagotchi/compare/v0.228.0...v0.229.0
[0.228.0]: https://github.com/dm1try/samagotchi/compare/v0.227.0...v0.228.0
[0.227.0]: https://github.com/dm1try/samagotchi/compare/v0.226.0...v0.227.0
[0.226.0]: https://github.com/dm1try/samagotchi/compare/v0.225.0...v0.226.0
[0.225.0]: https://github.com/dm1try/samagotchi/compare/v0.224.0...v0.225.0
[0.224.0]: https://github.com/dm1try/samagotchi/compare/v0.223.0...v0.224.0
[0.223.0]: https://github.com/dm1try/samagotchi/compare/v0.222.0...v0.223.0
[0.222.0]: https://github.com/dm1try/samagotchi/compare/v0.221.0...v0.222.0
[0.221.0]: https://github.com/dm1try/samagotchi/compare/v0.220.0...v0.221.0
[0.220.0]: https://github.com/dm1try/samagotchi/compare/v0.219.0...v0.220.0
[0.219.0]: https://github.com/dm1try/samagotchi/compare/v0.218.0...v0.219.0
[0.218.0]: https://github.com/dm1try/samagotchi/compare/v0.217.0...v0.218.0
[0.217.0]: https://github.com/dm1try/samagotchi/compare/v0.216.0...v0.217.0
[0.216.0]: https://github.com/dm1try/samagotchi/compare/v0.215.0...v0.216.0
[0.215.0]: https://github.com/dm1try/samagotchi/compare/v0.214.0...v0.215.0
[0.214.0]: https://github.com/dm1try/samagotchi/compare/v0.213.0...v0.214.0
[0.213.0]: https://github.com/dm1try/samagotchi/compare/v0.212.0...v0.213.0
[0.212.0]: https://github.com/dm1try/samagotchi/compare/v0.211.0...v0.212.0
[0.211.0]: https://github.com/dm1try/samagotchi/compare/v0.210.0...v0.211.0
[0.210.0]: https://github.com/dm1try/samagotchi/compare/v0.209.0...v0.210.0
[0.209.0]: https://github.com/dm1try/samagotchi/compare/v0.208.0...v0.209.0
[0.208.0]: https://github.com/dm1try/samagotchi/compare/v0.207.1...v0.208.0
[0.207.1]: https://github.com/dm1try/samagotchi/compare/v0.207.0...v0.207.1
[0.207.0]: https://github.com/dm1try/samagotchi/compare/v0.206.0...v0.207.0
[0.206.0]: https://github.com/dm1try/samagotchi/compare/v0.205.0...v0.206.0
[0.205.0]: https://github.com/dm1try/samagotchi/compare/v0.204.0...v0.205.0
[0.204.0]: https://github.com/dm1try/samagotchi/compare/v0.203.0...v0.204.0
[0.203.0]: https://github.com/dm1try/samagotchi/compare/v0.202.0...v0.203.0
[0.202.0]: https://github.com/dm1try/samagotchi/compare/v0.201.0...v0.202.0
[0.201.0]: https://github.com/dm1try/samagotchi/compare/v0.200.0...v0.201.0
[0.200.0]: https://github.com/dm1try/samagotchi/compare/v0.199.0...v0.200.0
[0.199.0]: https://github.com/dm1try/samagotchi/compare/v0.198.0...v0.199.0
[0.198.0]: https://github.com/dm1try/samagotchi/compare/v0.197.0...v0.198.0
[0.197.0]: https://github.com/dm1try/samagotchi/compare/v0.196.0...v0.197.0
[0.196.0]: https://github.com/dm1try/samagotchi/compare/v0.195.0...v0.196.0
[0.195.0]: https://github.com/dm1try/samagotchi/compare/v0.194.0...v0.195.0
[0.194.0]: https://github.com/dm1try/samagotchi/compare/v0.193.0...v0.194.0
[0.193.0]: https://github.com/dm1try/samagotchi/compare/v0.192.0...v0.193.0
[0.192.0]: https://github.com/dm1try/samagotchi/compare/v0.191.0...v0.192.0
[0.191.0]: https://github.com/dm1try/samagotchi/compare/v0.190.1...v0.191.0
[0.190.1]: https://github.com/dm1try/samagotchi/compare/v0.190.0...v0.190.1
[0.190.0]: https://github.com/dm1try/samagotchi/compare/v0.189.0...v0.190.0
[0.189.0]: https://github.com/dm1try/samagotchi/compare/v0.188.0...v0.189.0
[0.188.0]: https://github.com/dm1try/samagotchi/compare/v0.187.0...v0.188.0
[0.187.0]: https://github.com/dm1try/samagotchi/compare/v0.186.0...v0.187.0
[0.186.0]: https://github.com/dm1try/samagotchi/compare/v0.185.0...v0.186.0
[0.185.0]: https://github.com/dm1try/samagotchi/compare/v0.184.0...v0.185.0
[0.184.0]: https://github.com/dm1try/samagotchi/compare/v0.183.0...v0.184.0
[0.183.0]: https://github.com/dm1try/samagotchi/compare/v0.182.0...v0.183.0
[0.182.0]: https://github.com/dm1try/samagotchi/compare/v0.181.0...v0.182.0
[0.181.0]: https://github.com/dm1try/samagotchi/compare/v0.180.0...v0.181.0
[0.180.0]: https://github.com/dm1try/samagotchi/compare/v0.179.0...v0.180.0
[0.179.0]: https://github.com/dm1try/samagotchi/compare/v0.178.0...v0.179.0
[0.178.0]: https://github.com/dm1try/samagotchi/compare/v0.177.1...v0.178.0
[0.177.1]: https://github.com/dm1try/samagotchi/compare/v0.177.0...v0.177.1
[0.177.0]: https://github.com/dm1try/samagotchi/compare/v0.176.0...v0.177.0
[0.176.0]: https://github.com/dm1try/samagotchi/compare/v0.175.0...v0.176.0
[0.175.0]: https://github.com/dm1try/samagotchi/compare/v0.174.0...v0.175.0
[0.174.0]: https://github.com/dm1try/samagotchi/compare/v0.173.0...v0.174.0
[0.173.0]: https://github.com/dm1try/samagotchi/compare/v0.172.1...v0.173.0
[0.172.1]: https://github.com/dm1try/samagotchi/compare/v0.172.0...v0.172.1
[0.172.0]: https://github.com/dm1try/samagotchi/compare/v0.171.0...v0.172.0
[0.171.0]: https://github.com/dm1try/samagotchi/compare/v0.170.0...v0.171.0
[0.170.0]: https://github.com/dm1try/samagotchi/compare/v0.169.0...v0.170.0
[0.169.0]: https://github.com/dm1try/samagotchi/compare/v0.168.0...v0.169.0
[0.168.0]: https://github.com/dm1try/samagotchi/compare/v0.167.0...v0.168.0
[0.167.0]: https://github.com/dm1try/samagotchi/compare/v0.166.0...v0.167.0
[0.166.0]: https://github.com/dm1try/samagotchi/compare/v0.165.0...v0.166.0
[0.165.0]: https://github.com/dm1try/samagotchi/compare/v0.164.0...v0.165.0
[0.164.0]: https://github.com/dm1try/samagotchi/compare/v0.163.0...v0.164.0
[0.163.0]: https://github.com/dm1try/samagotchi/compare/v0.162.0...v0.163.0
[0.162.0]: https://github.com/dm1try/samagotchi/compare/v0.161.0...v0.162.0
[0.161.0]: https://github.com/dm1try/samagotchi/compare/v0.160.0...v0.161.0
[0.160.0]: https://github.com/dm1try/samagotchi/compare/v0.159.0...v0.160.0
[0.159.0]: https://github.com/dm1try/samagotchi/compare/v0.158.0...v0.159.0
[0.158.0]: https://github.com/dm1try/samagotchi/compare/v0.157.0...v0.158.0
[0.157.0]: https://github.com/dm1try/samagotchi/compare/v0.156.0...v0.157.0
[0.156.0]: https://github.com/dm1try/samagotchi/compare/v0.155.0...v0.156.0
[0.155.0]: https://github.com/dm1try/samagotchi/compare/v0.154.1...v0.155.0
[0.154.1]: https://github.com/dm1try/samagotchi/compare/v0.154.0...v0.154.1
[0.154.0]: https://github.com/dm1try/samagotchi/compare/v0.153.0...v0.154.0
[0.153.0]: https://github.com/dm1try/samagotchi/compare/v0.152.0...v0.153.0
[0.152.0]: https://github.com/dm1try/samagotchi/compare/v0.151.0...v0.152.0
[0.151.0]: https://github.com/dm1try/samagotchi/compare/v0.150.0...v0.151.0
[0.150.0]: https://github.com/dm1try/samagotchi/compare/v0.149.0...v0.150.0
[0.149.0]: https://github.com/dm1try/samagotchi/compare/v0.148.0...v0.149.0
[0.148.0]: https://github.com/dm1try/samagotchi/compare/v0.147.0...v0.148.0
[0.147.0]: https://github.com/dm1try/samagotchi/compare/v0.146.0...v0.147.0
[0.146.0]: https://github.com/dm1try/samagotchi/compare/v0.145.0...v0.146.0
[0.145.0]: https://github.com/dm1try/samagotchi/compare/v0.144.0...v0.145.0
[0.144.0]: https://github.com/dm1try/samagotchi/compare/v0.143.0...v0.144.0
[0.143.0]: https://github.com/dm1try/samagotchi/compare/v0.142.0...v0.143.0
[0.142.0]: https://github.com/dm1try/samagotchi/compare/v0.141.0...v0.142.0
[0.141.0]: https://github.com/dm1try/samagotchi/compare/v0.140.0...v0.141.0
[0.140.0]: https://github.com/dm1try/samagotchi/compare/v0.139.1...v0.140.0
[0.139.1]: https://github.com/dm1try/samagotchi/compare/v0.139.0...v0.139.1
[0.139.0]: https://github.com/dm1try/samagotchi/compare/v0.138.0...v0.139.0
[0.138.0]: https://github.com/dm1try/samagotchi/compare/v0.137.0...v0.138.0
[0.137.0]: https://github.com/dm1try/samagotchi/compare/v0.136.1...v0.137.0
[0.136.1]: https://github.com/dm1try/samagotchi/compare/v0.136.0...v0.136.1
[0.136.0]: https://github.com/dm1try/samagotchi/compare/v0.135.0...v0.136.0
[0.135.0]: https://github.com/dm1try/samagotchi/compare/v0.134.0...v0.135.0
[0.134.0]: https://github.com/dm1try/samagotchi/compare/v0.133.0...v0.134.0
[0.133.0]: https://github.com/dm1try/samagotchi/compare/v0.132.0...v0.133.0
[0.132.0]: https://github.com/dm1try/samagotchi/compare/v0.131.0...v0.132.0
[0.131.0]: https://github.com/dm1try/samagotchi/compare/v0.130.1...v0.131.0
[0.130.1]: https://github.com/dm1try/samagotchi/compare/v0.130.0...v0.130.1
[0.130.0]: https://github.com/dm1try/samagotchi/compare/v0.129.0...v0.130.0
[0.129.0]: https://github.com/dm1try/samagotchi/compare/v0.128.0...v0.129.0
[0.128.0]: https://github.com/dm1try/samagotchi/compare/v0.127.0...v0.128.0
[0.127.0]: https://github.com/dm1try/samagotchi/compare/v0.126.0...v0.127.0
[0.126.0]: https://github.com/dm1try/samagotchi/compare/v0.125.0...v0.126.0
[0.125.0]: https://github.com/dm1try/samagotchi/compare/v0.124.0...v0.125.0
[0.124.0]: https://github.com/dm1try/samagotchi/compare/v0.123.0...v0.124.0
[0.123.0]: https://github.com/dm1try/samagotchi/compare/v0.122.0...v0.123.0
[0.122.0]: https://github.com/dm1try/samagotchi/compare/v0.121.1...v0.122.0
[0.121.1]: https://github.com/dm1try/samagotchi/compare/v0.121.0...v0.121.1
[0.121.0]: https://github.com/dm1try/samagotchi/compare/v0.120.0...v0.121.0
[0.120.0]: https://github.com/dm1try/samagotchi/compare/v0.119.0...v0.120.0
[0.119.0]: https://github.com/dm1try/samagotchi/compare/v0.118.0...v0.119.0
[0.118.0]: https://github.com/dm1try/samagotchi/compare/v0.117.0...v0.118.0
[0.117.0]: https://github.com/dm1try/samagotchi/compare/v0.116.0...v0.117.0
[0.116.0]: https://github.com/dm1try/samagotchi/compare/v0.115.0...v0.116.0
[0.115.0]: https://github.com/dm1try/samagotchi/compare/v0.114.0...v0.115.0
[0.114.0]: https://github.com/dm1try/samagotchi/compare/v0.113.0...v0.114.0
[0.113.0]: https://github.com/dm1try/samagotchi/compare/v0.112.0...v0.113.0
[0.112.0]: https://github.com/dm1try/samagotchi/compare/v0.111.1...v0.112.0
[0.111.1]: https://github.com/dm1try/samagotchi/compare/v0.111.0...v0.111.1
[0.111.0]: https://github.com/dm1try/samagotchi/compare/v0.110.0...v0.111.0
[0.110.0]: https://github.com/dm1try/samagotchi/compare/v0.109.0...v0.110.0
[0.109.0]: https://github.com/dm1try/samagotchi/compare/v0.108.0...v0.109.0
[0.108.0]: https://github.com/dm1try/samagotchi/compare/v0.107.0...v0.108.0
[0.107.0]: https://github.com/dm1try/samagotchi/compare/v0.106.0...v0.107.0
[0.106.0]: https://github.com/dm1try/samagotchi/compare/v0.105.0...v0.106.0
[0.105.0]: https://github.com/dm1try/samagotchi/compare/v0.104.0...v0.105.0
[0.104.0]: https://github.com/dm1try/samagotchi/compare/v0.103.0...v0.104.0
[0.103.0]: https://github.com/dm1try/samagotchi/compare/v0.102.0...v0.103.0
[0.102.0]: https://github.com/dm1try/samagotchi/compare/v0.101.0...v0.102.0
[0.101.0]: https://github.com/dm1try/samagotchi/compare/v0.100.1...v0.101.0
[0.100.1]: https://github.com/dm1try/samagotchi/compare/v0.100.0...v0.100.1
[0.100.0]: https://github.com/dm1try/samagotchi/compare/v0.99.0...v0.100.0
[0.99.0]: https://github.com/dm1try/samagotchi/compare/v0.98.0...v0.99.0
[0.98.0]: https://github.com/dm1try/samagotchi/compare/v0.97.0...v0.98.0
[0.97.0]: https://github.com/dm1try/samagotchi/compare/v0.96.0...v0.97.0
[0.96.0]: https://github.com/dm1try/samagotchi/compare/v0.95.0...v0.96.0
[0.95.0]: https://github.com/dm1try/samagotchi/compare/v0.94.0...v0.95.0
[0.94.0]: https://github.com/dm1try/samagotchi/compare/v0.93.0...v0.94.0
[0.93.0]: https://github.com/dm1try/samagotchi/compare/v0.92.0...v0.93.0
[0.92.0]: https://github.com/dm1try/samagotchi/compare/v0.91.0...v0.92.0
[0.91.0]: https://github.com/dm1try/samagotchi/compare/v0.90.0...v0.91.0
[0.90.0]: https://github.com/dm1try/samagotchi/compare/v0.89.0...v0.90.0
[0.89.0]: https://github.com/dm1try/samagotchi/compare/v0.88.0...v0.89.0
[0.88.0]: https://github.com/dm1try/samagotchi/compare/v0.87.0...v0.88.0
[0.87.0]: https://github.com/dm1try/samagotchi/compare/v0.86.0...v0.87.0
[0.86.0]: https://github.com/dm1try/samagotchi/compare/v0.85.0...v0.86.0
[0.85.0]: https://github.com/dm1try/samagotchi/compare/v0.84.0...v0.85.0
[0.84.0]: https://github.com/dm1try/samagotchi/compare/v0.83.0...v0.84.0
[0.83.0]: https://github.com/dm1try/samagotchi/compare/v0.82.0...v0.83.0
[0.82.0]: https://github.com/dm1try/samagotchi/compare/v0.81.0...v0.82.0
[0.81.0]: https://github.com/dm1try/samagotchi/compare/v0.80.0...v0.81.0
[0.80.0]: https://github.com/dm1try/samagotchi/compare/v0.79.0...v0.80.0
[0.79.0]: https://github.com/dm1try/samagotchi/compare/v0.78.0...v0.79.0
[0.78.0]: https://github.com/dm1try/samagotchi/compare/v0.77.0...v0.78.0
[0.77.0]: https://github.com/dm1try/samagotchi/compare/v0.76.0...v0.77.0
[0.76.0]: https://github.com/dm1try/samagotchi/compare/v0.75.0...v0.76.0
[0.75.0]: https://github.com/dm1try/samagotchi/compare/v0.74.0...v0.75.0
[0.74.0]: https://github.com/dm1try/samagotchi/compare/v0.73.0...v0.74.0
[0.73.0]: https://github.com/dm1try/samagotchi/compare/v0.72.0...v0.73.0
[0.72.0]: https://github.com/dm1try/samagotchi/compare/v0.71.0...v0.72.0
[0.71.0]: https://github.com/dm1try/samagotchi/compare/v0.70.0...v0.71.0
[0.70.0]: https://github.com/dm1try/samagotchi/compare/v0.69.0...v0.70.0
[0.69.0]: https://github.com/dm1try/samagotchi/compare/v0.68.0...v0.69.0
[0.68.0]: https://github.com/dm1try/samagotchi/compare/v0.67.0...v0.68.0
[0.67.0]: https://github.com/dm1try/samagotchi/compare/v0.66.0...v0.67.0
[0.66.0]: https://github.com/dm1try/samagotchi/compare/v0.65.0...v0.66.0
[0.65.0]: https://github.com/dm1try/samagotchi/compare/v0.64.0...v0.65.0
[0.64.0]: https://github.com/dm1try/samagotchi/compare/v0.63.0...v0.64.0
[0.63.0]: https://github.com/dm1try/samagotchi/compare/v0.62.0...v0.63.0
[0.62.0]: https://github.com/dm1try/samagotchi/compare/v0.61.0...v0.62.0
[0.61.0]: https://github.com/dm1try/samagotchi/compare/v0.60.0...v0.61.0
[0.60.0]: https://github.com/dm1try/samagotchi/compare/v0.59.0...v0.60.0
[0.59.0]: https://github.com/dm1try/samagotchi/compare/v0.58.0...v0.59.0
[0.58.0]: https://github.com/dm1try/samagotchi/compare/v0.57.0...v0.58.0
[0.57.0]: https://github.com/dm1try/samagotchi/compare/v0.56.0...v0.57.0
[0.56.0]: https://github.com/dm1try/samagotchi/compare/v0.55.0...v0.56.0
[0.55.0]: https://github.com/dm1try/samagotchi/compare/v0.54.0...v0.55.0
[0.54.0]: https://github.com/dm1try/samagotchi/compare/v0.53.0...v0.54.0
[0.53.0]: https://github.com/dm1try/samagotchi/compare/v0.52.0...v0.53.0
[0.52.0]: https://github.com/dm1try/samagotchi/compare/v0.51.0...v0.52.0
[0.51.0]: https://github.com/dm1try/samagotchi/compare/v0.50.0...v0.51.0
[0.50.0]: https://github.com/dm1try/samagotchi/compare/v0.49.0...v0.50.0
[0.49.0]: https://github.com/dm1try/samagotchi/compare/v0.48.0...v0.49.0
[0.48.0]: https://github.com/dm1try/samagotchi/compare/v0.47.0...v0.48.0
[0.47.0]: https://github.com/dm1try/samagotchi/compare/v0.46.1...v0.47.0
[0.46.1]: https://github.com/dm1try/samagotchi/compare/v0.46.0...v0.46.1
[0.46.0]: https://github.com/dm1try/samagotchi/compare/v0.45.0...v0.46.0
[0.45.0]: https://github.com/dm1try/samagotchi/compare/v0.44.0...v0.45.0
[0.44.0]: https://github.com/dm1try/samagotchi/compare/v0.43.0...v0.44.0
[0.43.0]: https://github.com/dm1try/samagotchi/compare/v0.42.0...v0.43.0
[0.42.0]: https://github.com/dm1try/samagotchi/compare/v0.41.0...v0.42.0
[0.41.0]: https://github.com/dm1try/samagotchi/compare/v0.40.0...v0.41.0
[0.40.0]: https://github.com/dm1try/samagotchi/compare/v0.39.0...v0.40.0
[0.39.0]: https://github.com/dm1try/samagotchi/compare/v0.38.0...v0.39.0
[0.38.0]: https://github.com/dm1try/samagotchi/compare/v0.37.0...v0.38.0
[0.37.0]: https://github.com/dm1try/samagotchi/compare/v0.36.0...v0.37.0
[0.36.0]: https://github.com/dm1try/samagotchi/compare/v0.35.0...v0.36.0
[0.35.0]: https://github.com/dm1try/samagotchi/compare/v0.34.0...v0.35.0
[0.34.0]: https://github.com/dm1try/samagotchi/compare/v0.33.0...v0.34.0
[0.33.0]: https://github.com/dm1try/samagotchi/compare/v0.32.0...v0.33.0
[0.32.0]: https://github.com/dm1try/samagotchi/compare/v0.31.0...v0.32.0
[0.31.0]: https://github.com/dm1try/samagotchi/compare/v0.30.0...v0.31.0
[0.30.0]: https://github.com/dm1try/samagotchi/compare/v0.29.0...v0.30.0
[0.29.0]: https://github.com/dm1try/samagotchi/compare/v0.28.0...v0.29.0
[0.28.0]: https://github.com/dm1try/samagotchi/compare/v0.27.0...v0.28.0
[0.27.0]: https://github.com/dm1try/samagotchi/compare/v0.26.0...v0.27.0
[0.26.0]: https://github.com/dm1try/samagotchi/compare/v0.25.0...v0.26.0
[0.25.0]: https://github.com/dm1try/samagotchi/compare/v0.24.0...v0.25.0
[0.24.0]: https://github.com/dm1try/samagotchi/compare/v0.23.0...v0.24.0
[0.23.0]: https://github.com/dm1try/samagotchi/compare/v0.22.0...v0.23.0
[0.22.0]: https://github.com/dm1try/samagotchi/compare/v0.21.0...v0.22.0
[0.21.0]: https://github.com/dm1try/samagotchi/compare/v0.20.0...v0.21.0
[0.20.0]: https://github.com/dm1try/samagotchi/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/dm1try/samagotchi/compare/v0.18.1...v0.19.0
[0.18.1]: https://github.com/dm1try/samagotchi/compare/v0.18.0...v0.18.1
[0.18.0]: https://github.com/dm1try/samagotchi/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/dm1try/samagotchi/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/dm1try/samagotchi/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/dm1try/samagotchi/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/dm1try/samagotchi/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/dm1try/samagotchi/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/dm1try/samagotchi/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/dm1try/samagotchi/compare/v0.10.1...v0.11.0
[0.10.1]: https://github.com/dm1try/samagotchi/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/dm1try/samagotchi/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/dm1try/samagotchi/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/dm1try/samagotchi/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/dm1try/samagotchi/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/dm1try/samagotchi/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/dm1try/samagotchi/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/dm1try/samagotchi/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/dm1try/samagotchi/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/dm1try/samagotchi/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/dm1try/samagotchi/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/dm1try/samagotchi/releases/tag/v0.2.0
