// The bundles' own chips as a kind of the session bar's context chips (context_chips.js asks its kinds): the chips
// GET …/context's read brought (`chips`, drawn after the peer chips and the sources), their cards, and a button's
// command, sent as a card's button sends (POST …/command with card: true: its reply shows as a bubble, the typed line
// doesn't; no cache-confirm ask). A wrapper: the model and the card are plugin_chip.js. Its own module: new exports
// go in new modules. docs/internals/web-frontend.md, The plugin chips.

import { pluginChipModel, pluginChipOpens, pluginPopoverTemplate } from "./plugin_chip.js";
import { cantText } from "./format.js";

const SHAPE = Object.freeze({ width: 380, sheet: false, className: null });

// The plugin kind. +api+: {command(id, line)} (app.js: sendCommand with card: true, then the woken worker's stream
// followed); +sessionId+(): the open session; +toast+(text): a failed send.
// @return a chip kind (context_chips.js), with opens(key), onRead(data), reset() and act(name, target, {close})
export function createPluginChipKind({ api, sessionId, toast = () => {} }) {
  let chips = [];
  const chipOf = (key) => chips.find((chip) => chip.key === key) || null;

  return {
    chips: (now) => chips.map((chip) => pluginChipModel(chip, now)),
    owns: (key) => !!chipOf(key),
    // A label-only chip opens nothing.
    opens: (key) => pluginChipOpens(chipOf(key)),
    popover: (key, { now }) => pluginPopoverTemplate(chipOf(key), now),
    label: (key) => chipOf(key)?.name || key,
    shape: SHAPE,
    readText: () => null,
    onLoad() {},
    // A chip with a time ages.
    ticks: () => chips.some((chip) => chip.at),
    keyFor: (key) => key,
    // GET …/context's answer: its chips (none from an older chi web).
    onRead(data) {
      chips = (Array.isArray(data?.chips) ? data.chips : []).filter((chip) => chip && chip.key && chip.label);
    },
    reset() { chips = []; },
    // A button's command: the card closes, the session runs the line; a failure is a toast.
    act(name, target, { close }) {
      if (name !== "plugin-command") return false;
      const line = target.dataset.command;
      const id = sessionId();
      close();
      if (!line || !id || !api.command) return true;
      Promise.resolve().then(() => api.command(id, line)).catch((e) => toast(cantText(`run ${line}`, e)));
      return true;
    },
  };
}
