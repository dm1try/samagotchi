import { choiceWords } from "./llm_context_chip.js";
import { MODEL_KEY, modelRows, modelsFailedText } from "./model_pick.js";
import { createModelPicker } from "./model_picker.js";
import { chainNeighbours } from "./chains.js";
import { freshLinkPick, modelSwitchable, registerPick } from "./model_switch.js";
import { readStored } from "./storage.js";
import { createStartSettings, overrides, settingsLabel } from "./start_settings.js";
import { createStartToolkit, toolkitLabel, toolkitOverride } from "./start_toolkit.js";

// ── The start page's model picker ──────────────────────────────────────────
// The hosts' models from GET /api/models, the choice this browser made last
// preselected while it is still offered (else the server's default). Hidden
// until the list is in, and in a session (its model is in the info bar),
// but a fresh chain link's (model_switch.js freshLinkPick): there it shows the link's
// model and a pick runs /model in the link, remembered neither as this
// browser's choice nor in Recent. A host that failed is the picker's
// tooltip; a route that fails leaves the picker hidden and the server's
// default in charge. The search list itself is model_picker.js'; a pick
// sends the focus to the message box.
//
// Beside it, the start page's ⚙ panel (start_settings.js): thinking and LLM
// context, each a choice for the next new session only
// (sent with its create, then dropped; never remembered: a reload or opening
// a session drops it too, a failed create keeps it). What is set shows as
// override chips on the row, each opening the panel (a dot on ⚙ on a phone).
// And its 🧰 list (start_toolkit.js): the new session's toolkit, the same
// kind of choice (Auto, nothing sent, by default), with its own override
// chip and dot; hidden without GET /api/models' toolkits.
export const START_PICK_TITLE = "The model the new session starts on";
// On <body> while the list is open from the bar's name (index.html shows the panel then).
const SWITCH_CLASS = "model-switch";

// Used by app.js. Elements: +pickEl+ (the picker's button), +panelEl+,
// +searchEl+, +listEl+, +composerEl+, +centerEl+ (model_picker.js'),
// +settingsEl+ (⚙), +thinkingEl+ / +llmContextEl+ (the override chips),
// +toolkitBtnEl+ (🧰) and
// +toolkitEl+ (its override chip; both optional).
// Hooks: +selected()+ the open session's id or null; +state()+ the open
// session's fields (session_state.js: model, continues…); +running()+ a turn
// runs; +sessions()+ the list; +run(line)+ a session command from a control
// (resolves true once the worker took it); +focusPrompt()+; +fitPrompt()+ the
// message box's height again (a fresh link's box has another width); +toast(text)+;
// +listModels()+ GET /api/models (data.js). +win+: the page's unload events.
export function createStartPage({
  pickEl, panelEl, searchEl, listEl, composerEl, centerEl, settingsEl, llmContextEl, thinkingEl,
  toolkitBtnEl = null, toolkitEl = null,
  selected, state, running, sessions, run, focusPrompt, toast, listModels,
  onModels = () => {}, fitPrompt = () => {},
  doc = globalThis.document, win = globalThis.window,
}) {
  // The new session's own choices (null: follow the picked model's).
  let newChatLlmContext = null;
  let newChatThinking = null;
  // The kit the new session starts on (null: Auto, nothing sent), and the
  // models payload's toolkits (null: no 🧰).
  let newChatToolkit = null;
  let toolkits = null;
  let startPickTitle = START_PICK_TITLE;
  // The fresh link the picker shows (null: the start page, or a session it
  // is hidden in), and a link pick's /model still in flight (a send waits).
  let pickLinkId = null;
  let pickSelected = null;
  let pendingPick = null;
  let pendingPickId = null;
  // A command_ran came while the pick was in flight (its sync was skipped):
  // the ack syncs then.
  let pickRanEarly = false;
  // A reload cuts the fetch: its error is no news (modelsFailedText).
  let pageLeaving = false;

  const newChatLlmSummary = () => (selected() || pickEl.hidden ? null : modelPicker.chosenRow()?.llm_context || null);
  const newChatThinkingSummary = () => (selected() || pickEl.hidden ? null : modelPicker.chosenRow()?.thinking || null);
  // A pick in the panel keeps the focus there (it stays open; the prompt's
  // focus would raise a phone's keyboard behind the sheet).
  const settings = createStartSettings({
    el: settingsEl,
    button: settingsEl,
    openers: [settingsEl, thinkingEl, llmContextEl].map((e) => `#${e.id}`).join(", "),
    thinking: {
      summary: newChatThinkingSummary,
      choice: () => newChatThinking,
      choose: (next) => { newChatThinking = next; renderOverrides(); },
    },
    llmContext: {
      summary: newChatLlmSummary,
      choice: () => newChatLlmContext,
      choose: (next) => { newChatLlmContext = next; renderOverrides(); },
    },
    doc,
    win,
  });
  thinkingEl.addEventListener("click", () => settings.toggle(thinkingEl));
  llmContextEl.addEventListener("click", () => settings.toggle(llmContextEl));
  const toolkitList = toolkitBtnEl ? createStartToolkit({
    el: toolkitBtnEl,
    button: toolkitBtnEl,
    openers: [toolkitBtnEl, toolkitEl].filter(Boolean).map((e) => `#${e.id}`).join(", "),
    toolkits: () => toolkits,
    choice: () => newChatToolkit,
    choose: (next) => { newChatToolkit = next; renderOverrides(); },
    doc,
    win,
  }) : null;
  toolkitEl?.addEventListener("click", () => toolkitList?.toggle(toolkitEl));
  // The override chips (only what is set) and ⚙: its dot and label say
  // what is set; hidden with nothing to show (no model values).
  function renderOverrides() {
    const thinkingSummary = newChatThinkingSummary();
    const llmContextSummary = newChatLlmSummary();
    const over = overrides({ thinking: newChatThinking, llmContext: newChatLlmContext, thinkingSummary, llmContextSummary });
    const paint = (chipEl, chip) => {
      if (!chipEl) return;
      chipEl.hidden = !chip;
      chipEl.textContent = chip?.text || "";
      chipEl.title = chip?.title || "";
    };
    paint(thinkingEl, over.thinking);
    paint(llmContextEl, over.llmContext);
    const label = settingsLabel(over);
    settingsEl.hidden = !(thinkingSummary || llmContextSummary || label.set);
    settingsEl.classList.toggle("set", label.set);
    settingsEl.title = label.label;
    settingsEl.setAttribute("aria-label", label.label);
    if (settingsEl.hidden) settings.close();
    else settings.refresh();
    if (!toolkitBtnEl) return;
    // 🧰 needs the list; a kit picked before it went (a failed reload of
    // the models) still shows as its chip, and is still sent.
    const kit = toolkitLabel(newChatToolkit);
    paint(toolkitEl, toolkitOverride(newChatToolkit));
    toolkitBtnEl.hidden = !toolkits;
    toolkitBtnEl.classList.toggle("set", kit.set);
    toolkitBtnEl.title = kit.label;
    toolkitBtnEl.setAttribute("aria-label", kit.label);
    if (toolkitBtnEl.hidden) toolkitList.close();
    else toolkitList.refresh();
  }

  const modelPicker = createModelPicker({
    button: pickEl,
    panel: panelEl,
    input: searchEl,
    list: listEl,
    composer: composerEl,
    center: centerEl,
    remember: () => !selected(),
    onPick: (name) => {
      // The session's own model again: nothing to switch.
      if (selected() && name === state().model) return focusPrompt();
      if (selected()) pickForSession(name);
      else {
        renderOverrides();
        syncStartPickLabel();
      }
      focusPrompt();
    },
  });
  // A pick in a session (a fresh link's): /model in its worker (its command
  // bubble and the info bar follow from command_ran); refused, the button
  // goes back to the session's model, if the page is still on it.
  function pickForSession(name) {
    const id = selected();
    // Before it goes: its command_ran may come before the POST's answer (D9 B).
    registerPick(id, `/model ${name}`);
    const ran = run(`/model ${name}`).then((ok) => {
      const ranEarly = pendingPick === ran && pickRanEarly;
      if (pendingPick === ran) {
        pendingPick = null;
        pendingPickId = null;
        pickRanEarly = false;
      }
      if ((!ok || ranEarly) && selected() === id) syncModelPick();
      return ok;
    });
    pendingPick = ran;
    pendingPickId = id;
    pickRanEarly = false;
  }
  function syncStartPickLabel() {
    const fullName = modelPicker.chosen() || "";
    pickEl.title = fullName ? `${startPickTitle} · ${fullName}` : startPickTitle;
    pickEl.setAttribute("aria-label", fullName
      ? `Model for the new session: ${fullName}` : "Model for the new session");
  }
  // The button's name, tooltip and label for what the page shows: a fresh
  // link's model, else the start page's (whose choice stays as it is).
  // Toggles the fresh-link class (the CSS shows the button in a session
  // only with it); the panel closes when the link changes or stops being fresh.
  function syncModelPick() {
    const open = selected();
    const current = state();
    // The list walk only for a link that is fresh otherwise (the info bar
    // calls this every second while a turn runs).
    const fresh = !!open && freshLinkPick(current, { running: running() })
      && !chainNeighbours(sessions(), open, { continues: current.continues }).next;
    const wasFresh = doc.body.classList.contains("fresh-link");
    doc.body.classList.toggle("fresh-link", fresh);
    if (fresh !== wasFresh) fitPrompt();
    const linkId = fresh ? open : null;
    // Another session (or the start page), or the link stopped being fresh:
    // a panel left open would come back open where it no longer belongs.
    if (open !== pickSelected || linkId !== pickLinkId) modelPicker.close();
    // Opened from the bar's name: closed once the session can't switch (a
    // turn started, a terminal took it, it was continued).
    else if (doc.body.classList.contains(SWITCH_CLASS) && !sessionSwitchable(open, current)) modelPicker.close();
    pickSelected = open;
    pickLinkId = linkId;
    if (fresh) {
      // A pick in flight keeps its name until its /model is taken (its
      // command_ran syncs again then).
      if (!(pendingPick && pendingPickId === open)) modelPicker.show(current.modelAlias || current.model);
      pickEl.title = "The model this link starts on";
      pickEl.setAttribute("aria-label", "Model this link starts on");
    } else {
      if (open) {
        pickEl.title = startPickTitle;
        pickEl.setAttribute("aria-label", "Model for the new session");
      } else {
        syncStartPickLabel();
      }
    }
  }
  // The open session may switch from a control (model_switch.js), as the
  // bar's rule reads it.
  function sessionSwitchable(open, current) {
    const archived = !!sessions().find((s) => s.id === open)?.archived;
    const hasNext = !!chainNeighbours(sessions(), open, { continues: current.continues }).next;
    return modelSwitchable(current, { running: running(), hasNext, archived });
  }
  // The bar's model name opens the list for the open session (+from+: the
  // name's selector, the picker's opener): its model chosen, a pick runs
  // /model there (pickForSession); a click while open closes it.
  // body.model-switch shows the panel in a session that isn't a fresh link.
  function openForSession(from) {
    if (modelPicker.isOpen()) return modelPicker.close();
    const open = selected();
    if (!open || pickEl.hidden || !sessionSwitchable(open, state())) return undefined;
    modelPicker.show(state().modelAlias || state().model);
    doc.body.classList.add(SWITCH_CLASS);
    return modelPicker.open({ from, onClose: () => doc.body.classList.remove(SWITCH_CLASS) });
  }
  // A command_ran with a model (stream_handlers.js): while a pick is in
  // flight its ack syncs again.
  function commandRan() {
    if (pendingPick) pickRanEarly = true;
    syncModelPick();
  }
  // Leaving a session: the start page's remembered model again (no fetch).
  function restoreStartPick() {
    modelPicker.restore(readStored(MODEL_KEY));
    syncStartPickLabel();
    renderOverrides();
  }
  win.addEventListener("beforeunload", () => { pageLeaving = true; });
  win.addEventListener("pagehide", () => { pageLeaving = true; });
  win.addEventListener("pageshow", () => { pageLeaving = false; }); // back from the bfcache
  // +asked+: + new session's load, for the start page it opens.
  async function loadModels({ asked = false } = {}) {
    let payload;
    try {
      payload = await listModels();
    } catch (e) {
      const text = modelsFailedText(e, { startPage: !selected(), asked, leaving: pageLeaving });
      if (text) toast(text);
      // ⚙ without the model's rows, no 🧰.
      toolkits = null;
      renderOverrides();
      return;
    }
    toolkits = payload?.toolkits?.kits?.length ? payload.toolkits : null;
    onModels(modelRows(payload));
    const stored = readStored(MODEL_KEY);
    if (!modelPicker.setModels(payload, stored)) return renderOverrides();
    startPickTitle = payload.warning ? `${START_PICK_TITLE} · ${payload.warning}` : START_PICK_TITLE;
    pickEl.hidden = false;
    // A fresh link open meanwhile shows its own model again, not the stored one.
    syncModelPick();
    renderOverrides();
  }
  // The picker's choice for a create request; nothing (the server's default)
  // while the list is not in.
  function chosenModel() {
    return pickEl.hidden ? undefined : modelPicker.chosen() || undefined;
  }
  // The create request's own choices (the ⚙ panel's).
  function newChoices() {
    return { llm_context: choiceWords(newChatLlmContext), thinking: newChatThinking || undefined,
             toolkit: newChatToolkit || undefined };
  }
  // The choices were for that new session only: a create took them.
  function clearChoices() {
    newChatLlmContext = null;
    newChatThinking = null;
    newChatToolkit = null;
    renderOverrides();
  }
  // A session opened: the start page's choices were for a new session, they go.
  function dropChoices() {
    settings.close();
    toolkitList?.close();
    clearChoices();
  }

  return {
    syncModelPick, commandRan, restoreStartPick, loadModels, chosenModel, newChoices, clearChoices, dropChoices,
    openForSession,
    // The models list is in: the bar's name may open it (info_bar_model.js sessionBar's modelSwitch).
    // (An older cached model_picker.js has no open: the name stays plain text.) Remove after 0.202.0.
    modelsLoaded: () => !pickEl.hidden && typeof modelPicker.open === "function",
    // A fresh link's /model still in flight (a send waits for it), or null.
    pendingPick: () => pendingPick,
    // Start refused the picked kit (400 toolkit_refused): said in the 🧰
    // list, opened again. Without a pick it is config.yml's default that
    // is broken: @return false (the caller's alert).
    toolkitRefused: (message) => {
      if (!toolkitList || !newChatToolkit || !toolkits) return false;
      toolkitList.refuse(message);
      return true;
    },
  };
}
