# Where each note comes from

This folder is not installed. A person approves the final text of every note.

## model_notes_deepseek

- **Models:** `*deepseek-v4*`. A wider pattern also caught models that only have "deepseek" in their name, such as a Qwen distill.
- **Why:** a run of about 100 steps ended without a commit.
- **Evidence:** DeepSeek V4.1 Flash, 11 sessions each, medians in tool calls. The dates and tasks differ, so this is a hint, not an A/B test. The measured text was longer and had the same habits.

  | | first edit | first commit |
  |---|---|---|
  | without the note | 47.5 | 81.5 |
  | with the note | 12 | 25 |

## model_notes_tone

- **Models:** all. It adds to a model family's own note.
- **Why:** answers were long, with openings and summaries nobody needed.
- **Evidence:** 5 tasks on a local Qwen3.8 Flash Next, one run each: 19% fewer characters, 4 of 5 answers shorter, nothing needed was lost. A direction, not a measurement.
