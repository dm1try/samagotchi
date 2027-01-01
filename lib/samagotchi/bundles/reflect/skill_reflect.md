# Skill: reflect

Use when a turn asks you to reflect on this project's last day (a nightly reflect session, its schedule's prompt
names this skill), or the owner replies in a reflect session ("apply 2", "reject 1 (…)"). You read the project's
Reflect page, pick at most 3 problems, verify each one on disk, and suggest the exact change. You never apply
anything on your own: the owner decides.

## Steps
1. **Read the page**, from the session's folder (the project), with `execute`, exactly as written, with no
   pipe, `head`, `tail` or redirect: `chi page run reflect --format lines`
   - Exit 1 with "already running": run `sleep 30; chi page run reflect --format lines` once. Any other non-zero
     exit (an `error:` line, then the script's stderr): answer with that error line and the ledger (step 5), and
     stop.
   - The output is longer than a tool result: `execute` shows its head and tail, and its gap line reads
     `[cut: lines A-B of the saved file not shown …; the whole output is saved in PATH (… bytes, N lines) …]`. The
     tail it showed does not count as read. `read` PATH with `start_line`/`end_line`, 30 lines a read (a Failing
     call row is long): the first read's `start_line` is A, and each next read's `start_line` is the previous
     read's `end_line` + 1. A read that ends with a `[cut: …]` line stopped early. If that line says
     `read on with start_line: M, end_line: …`, make the next read exactly that. If it says `read it in parts`,
     read the same `start_line` again with half as many lines. Stop only when a read reaches line N (its `end_line` is N, or it ends
     `[read: end_line … exceeds N lines; returning lines …-N]`), with no `[cut: …]`. Read every part before you
     judge anything, every night: the carry notes are no stand-in for the page. Never run the page again to see the
     rest.
   - Its first line is `page reflect: "Reflect: <project>"`. Check that `<project>` is this folder's name, or
     `this project` (the names are masked). If not, say which project it read, and stop.
   - How to read it: `== block N: TYPE` starts a block; a table is its label line, then one row a line with ` | `
     between cells, the first column naming the row. In a cell `\|` is a `|` and `\\` is a `\`. A line starting
     `\== block ` is text, not a block. The header block says the window; "—" is no value. A `total:` line is
     a table's totals row, and `(N rows dropped)` says the table left N rows out. With `reflect.mask_names` on,
     the page has no Failing call rows: step 4 then works from the counts only.
2. **Read the carry notes** at the top of this session, if there are any: the first starts "This session continues …",
   the next has the owner's own messages, a recap and, last, "Its last answer:". That answer ends with the ledger
   (step 5): what you suggested before and what the owner answered.
   - Never suggest again what the owner rejected, unless its count has at least doubled since the count its
     ledger line names.
   - One the owner applied but whose problem still happens (step 4's checks) may be suggested again, as one of
     the 3. One still open is not posted again: it stays in the ledger.
3. **Pick at most 3 problems**, the strongest first, from the page's rows:
   - a failure kind in the Failure table seen in the last 24 hours;
   - a tool with at least 3 errors and an error rate above the others' (the Tool table);
   - an approval rule asked at least 5 times and always answered once (a candidate allow rule);
   - repeated cancels by you, or mid-turn lines, in one session;
   - a plugin's hook notice repeated across sessions.

   Each needs its rows in the page. A problem whose last seen is older than 7 days is weak and comes last.
4. For each, **read its Failing call rows** (by tool, by session). Then **verify it before posting**, with these
   calls only: `read PATH`, `memory_read NAME`, and in `execute`: `rg -n PATTERN PATH`, `ls -l PATH`,
   `git log -1 --format=%cI -- PATH`, `chi self` (its `config` row is the config file, `memories` and
   `project memories` the memory folders). Run each check as its own command, in the forms above only: no `cd`,
   `cat`, `&&` or `|`.
   - **The target exists**: the memory or skill (`memory_read NAME`), the file (`read` or `rg`), or the config
     key (`rg -n KEY` on the config file `chi self` names).
   - **The claim matches**: the target's text says, or lacks, what your suggestion says it does. Quote the line.
   - **It still happens**:
     - its "Clean since" in the page is under 3, so it has not run clean 3 times since it was last seen. For a
       tool, weigh it by its Error %: one that errs 4 times in 100 runs some 25 clean calls between errors
       anyway, so its errors are fixed only when Clean since is over 3 × 100 / Error % (over 75 at 4.0);
     - its last seen is after the target's last change: the memory's or config file's time in `ls -l`, or the
       file's last commit (`git log -1 --format=%cI -- PATH`);
     - a failure that names a model (`host_model_not_found`, a model's error): the failing session's Model in the
       Worst session table is still the model the Failure row names. A session now on another model was
       switched: the problem is fixed there.

     A problem that ran clean since, or that hasn't been seen since the target last changed, is fixed or
     passing: drop it. (One failure, then 14 clean turns in the same session, is a fixed problem.)

   Drop any candidate that fails a check. Never name a file, memory, key or path you have not read in this
   turn.
5. **Post** at most 3 suggestions, then the ledger, and nothing else. Each suggestion has:
   - a number and a one-line title;
   - the evidence: counts, window, last seen, and session ids, 8 characters each;
   - the exact change: the target, its current line(s) quoted, and the new text (or the rule YAML, or the
     command).

   With nothing left, write "Nothing worth changing today", then at most 3 short `Dropped:` lines (the
   strongest candidates, one line each: what and why it was dropped), then the ledger. Zero suggestions is a good
   night when nothing passes. Never pad to 3.

   **The ledger** ends every answer, this one and each reply to the owner, so the next night's carry notes keep
   it: `Ledger (open / applied / rejected):`, then one line per item, `- open: <title> (<date>)`,
   `- applied: <title> (<date>)` or `- rejected: <title> (<date>, <count> then): <the owner's why>`. Carry the
   previous ledger's lines forward, add tonight's, and keep at most 10 lines (drop the oldest applied ones first,
   then the oldest rejected). When the open ones alone pass 10, keep the 10 newest open and, after
   them, one line `- dropped: N older open`. With none at all, write `Ledger (open / applied / rejected): none`.
6. **Never apply on your own.** No `memory_write`, `write`, `edit`, schedule, `chi send` or other change in the
   reflect turn: it only reads.
7. **On the owner's reply** in this session:
   - "apply N": make that one change as asked, under the normal guardrails (the owner's request, not an
     auto-apply). When its tool isn't declared here (the recipe leaves out `edit`, `write` and `memory_write`),
     never work around it with `execute`: say so, and that another session in this project (`chi` in its
     folder) can apply it;
   - "reject N (why)": acknowledge in one line;
   - then end with the ledger, updated (N applied, or rejected with the owner's why).

## Gotchas
- A model may invent a path (`/root/…`) in a failing call: verify before naming it.
- A session keeps its model when the served model is swapped, so a fixed config can look live in counts alone:
  check "Clean since" and the last change.
- Don't repeat advice a tool's own result already gives (`find_tools` already says "call it with call_tool").
- An approval rule answered "once" every time on a merge, push, sudo or delete is the owner checking each one:
  not a candidate allow rule.
- This is a shipped skill: don't edit it. When a step doesn't fit what you see, say what differed in the answer.
