// What a ⚙ panel change costs the prompt cache, in the words of the
// confirm a typed change gets (CacheConfirm, lib/samagotchi/cache_confirm.rb):
// the change itself costs nothing, the next turn pays. The panel sends its
// line with --yes, so it says the cost here instead of asking
// (docs/internals/prompt-caching.md, rule 6). One sentence per setting.
//
// A new module: the page's modules are cached at unversioned URLs
// (docs/internals/web-frontend.md); thinking_chip.js and
// reasoning_history_chip.js keep their CONFIG.cost, read from here.

export const CACHE_COST = Object.freeze({
  thinking: "A thinking change on Gemma or a hosted API: the next turn starts without a prompt cache and reads the whole conversation again.",
  reasoningHistory: "A reasoning history change to or from all: the next turn reads the conversation again from the first changed reply.",
  llmContext: "Turning forget on or off: the next turn reads the whole prompt again.",
});
