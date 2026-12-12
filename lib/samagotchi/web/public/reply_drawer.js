// A command's reply, drawn in a chip's popover (chip_popover.js): its rows
// (a dot, a note, one line under the title, the row's buttons), the groups
// folded under "<group> (<n>)", the error line, the warning, a value shown
// once (Copy, Share…, its QR code), the forms its actions ask with, and its
// other buttons. The reply is a command's answer on the wire: {title, body,
// body_html, warn, warn_html, rows: [{title, note, sub, dot: "on" | "off" |
// null, state: "ok" | "warn" | "error" | null, group}], secret: {text, label,
// note, qr_svg}, actions: [{label, row, primary, confirm, open, command, private,
// values, ask: [field], url}]}; a field is {name, type: "string" | "number" |
// "boolean", input: "email" | null, label, placeholder, help, description,
// required, max, choices: [[value, label]], value}. A field's description is
// behind an ⓘ after its control (its title on hover, a note under the field
// on a tap: ui.about).
//
// It knows nothing of what the rows are: an action goes back to the caller
// (onAction), whose answer is a new reply or an error naming a field.
// replyTemplate is pure; createReplyDrawer keeps the little state around it.
//
// A form's inputs are named by their place (chi-f0, chi-f1…), never by the
// field's name, with autocomplete off: an input named like a contact field
// makes iOS offer the owner's own card on the page's later fields too
// (no_contact_fill.js).

import { html, nothing, render } from "./vendor/lit-html.js";
import { unsafeHTML } from "./vendor/directives/unsafe-html.js";

// A secret's field's name when the reply gives it no label.
export const SHOWN_ONCE = "Shown once";

// What a phone's share sheet gets for a secret: its label as the title and
// text, and the value as the url when it is an http(s) link, else as the
// text. +title+: the panel's, for a secret with no label.
export function shareData(secret, title) {
  const value = String(secret?.text ?? "");
  const label = secret?.label || null;
  if (/^https?:\/\//i.test(value)) return { title: label || title, ...(label ? { text: label } : {}), url: value };
  return { title: label || title, text: value };
}

// An in-place form's submit.
export const SET_LABEL = "Set";

// An action's identity across replies: its command, values and row, not its
// place in the list (an open in-place form survives a new reply).
export function actionKey(action) {
  return JSON.stringify([action?.command ?? null, action?.values ?? {}, action?.row ?? null]);
}

const asked = (action) => (Array.isArray(action?.ask) ? action.ask.filter(Boolean) : []);
const named = (field) => field.label || field.placeholder || field.name;
// Whether +field+ of the form of +action+ is the one the error is about.
const isBad = (ui, action, field) => !!ui.field && ui.field.action === actionKey(action) && ui.field.name === field.name;
// A field's ⓘ's key in ui.about: its action's identity and its name.
const aboutKey = (action, field) => JSON.stringify([actionKey(action), field.name]);
const described = (field) => typeof field.description === "string" && field.description.trim() !== "";
const isAbout = (ui, action, field) => described(field) && !!ui.about?.has?.(aboutKey(action, field));

// A field's ⓘ: its description as the title (hover), a tap shows or hides it
// as a note under the field (data-act "i<action>.<field>"). None without one.
function info(field, at, i, open) {
  if (!described(field)) return nothing;
  return html`<button type="button" class="field-info" data-act=${`i${at}.${i}`} aria-label=${`About ${named(field)}`}
    aria-expanded=${open ? "true" : "false"} title=${field.description}>ⓘ</button>`;
}

const aboutNote = (field) => html`<div class="ctx-pop-meta pp-bind-note">${field.description}</div>`;

// A field's control: a select for choices, a checkbox for a boolean, else a
// text input (inputmode decimal for a number; for input "email" the email
// keyboard, no capitals, no spelling marks). +i+: its place in the form.
function control(field, i, { bad, inline }) {
  const label = named(field);
  const invalid = bad ? "true" : nothing;
  if (Array.isArray(field.choices) && field.choices.length) {
    const picked = field.value == null ? null : String(field.value);
    return html`<span class="select-wrap"><select name=${`chi-f${i}`} aria-label=${inline || !field.label ? label : nothing}
      aria-invalid=${invalid}>${field.choices.map(([value, text]) => html`<option value=${String(value)}
      ?selected=${String(value) === picked}>${text ?? value}</option>`)}</select></span>`;
  }
  if (field.type === "boolean") {
    return html`<input type="checkbox" name=${`chi-f${i}`} aria-label=${label} aria-invalid=${invalid} .checked=${!!field.value}>`;
  }
  const email = field.input === "email";
  return html`<input type="text" name="chi-f${i}" autocomplete="off" placeholder=${field.placeholder || nothing}
    aria-label=${label} aria-invalid=${invalid} inputmode=${field.type === "number" ? "decimal" : email ? "email" : nothing}
    autocapitalize=${email ? "off" : nothing} spellcheck=${email ? "false" : nothing}
    .value=${field.value == null ? "" : String(field.value)}>`;
}

// An action that opens as a form: the fields with no label each on a row of
// their own (their help under them), the labelled ones on the last row with
// the submit at its end.
function openForm(action, at, ui) {
  const fields = asked(action).map((field, i) => ({ field, i }));
  const open = (field) => isAbout(ui, action, field);
  const rowOf = ({ field, i }) => html`<div class="pp-invite-row">${control(field, i, { bad: isBad(ui, action, field) })}${
    info(field, at, i, open(field))}</div>${open(field) ? aboutNote(field) : nothing}${
    field.help ? html`<div class="ctx-pop-meta pp-bind-note">${field.help}</div>` : nothing}`;
  const labelled = ({ field, i }) => html`<label>${field.label} ${control(field, i, { bad: isBad(ui, action, field) })}</label>${
    info(field, at, i, open(field))}`;
  const last = fields.filter(({ field }) => field.label);
  return html`<form class="pp-invite" data-action=${at}>
    ${fields.filter(({ field }) => !field.label).map(rowOf)}
    <div class="pp-invite-row">${last.map(labelled)}<button type="submit"
      class="pp-invite-btn" ?disabled=${!!ui.busy}>${action.label}</button></div>${
      last.filter(({ field }) => open(field)).map(({ field }) => aboutNote(field))}</form>`;
}

// A row's action that asks, opened in place of its button: one line.
// A field's description shown (its ⓘ tapped) goes under the line.
function inlineForm(action, at, ui) {
  const fields = asked(action);
  return html`<form class="pp-cap-form" data-action=${at}>${fields.map((field, i) => html`${control(field, i,
    { bad: isBad(ui, action, field), inline: true })}${info(field, at, i, isAbout(ui, action, field))}`)}<button
    type="submit">${SET_LABEL}</button>${fields.filter((field) => isAbout(ui, action, field)).map(aboutNote)}</form>`;
}

function button(action, at, title) {
  return html`<button type="button" class=${action.confirm ? "pp-revoke" : nothing} data-act=${`a${at}`}
    aria-label=${title ? `${action.label} ${title}` : nothing}>${action.label}</button>`;
}

function rowTemplate(row, i, acts, ui, ended) {
  const dot = row.dot === "on" || row.dot === "off"
    ? html`<span class=${`pp-dot${row.dot === "on" ? " present" : ""}`} aria-hidden="true"></span>` : nothing;
  return html`<li class=${`pp-row${ended ? " ended" : ""}`}>
    <div class="pp-who">${dot}<b>${row.title}</b>${row.note ? html`<span class="pp-state">${row.note}</span>` : nothing}</div>${
      row.sub ? html`<div class=${`pp-meta${row.state === "warn" ? " pp-capped" : ""}`}>${row.sub}</div>` : nothing}${
      acts.length ? html`<span class="pp-actions">${acts.map(({ action, at }) => (
        asked(action).length && !action.open && ui.openFor === actionKey(action)
          ? inlineForm(action, at, ui) : button(action, at, row.title)))}</span>` : nothing}</li>`;
}

function secretTemplate(secret, ui) {
  return html`<div class="pp-invite-done">
    ${secret.note ? html`<div class="ctx-pop-meta">${secret.note}</div>` : nothing}
    <div class="pp-link"><input readonly .value=${String(secret.text ?? "")} aria-label=${secret.label || SHOWN_ONCE} @focus=${(e) => e.target.select()}><button
      type="button" data-act="copy">${ui.copied ? "Copied ✓" : "Copy"}</button>${ui.canShare
      ? html`<button type="button" data-act="share">Share…</button>` : nothing}</div>
    ${secret.qr_svg ? html`<div class="pp-qr" .innerHTML=${secret.qr_svg}></div>` : nothing}</div>`;
}

// The reply in one fixed order: the head, ui.before, the body, the rows,
// the groups, the error line, the warning, the secret, the open forms, the
// other buttons, ui.after. +ui+: what the screen holds: {title (the head's
// word, over the reply's), before, after, error, field ({action, name}: the
// field the error is about, by actionKey), openFor (the actionKey of the
// row action open in place), about (a Set of aboutKey: the fields whose
// description is shown), busy, copied, canShare}.
export function replyTemplate(reply, ui = {}) {
  const r = reply || {};
  const rows = Array.isArray(r.rows) ? r.rows : [];
  const actions = (Array.isArray(r.actions) ? r.actions : []).map((action, at) => ({ action, at }));
  const actsOf = (i) => actions.filter(({ action }) => action.row === i);
  const plain = rows.map((row, i) => ({ row, i })).filter(({ row }) => !row.group);
  const groups = [...new Set(rows.filter((row) => row.group).map((row) => row.group))]
    .map((group) => ({ group, members: rows.map((row, i) => ({ row, i })).filter(({ row }) => row.group === group) }));
  const free = actions.filter(({ action }) => action.row == null);
  const forms = free.filter(({ action }) => action.open && asked(action).length);
  const foot = free.filter(({ action }) => !(action.open && asked(action).length));
  const body = r.body_html ? html`<div class="ctx-pop-meta">${unsafeHTML(r.body_html)}</div>`
    : r.body ? html`<div class="ctx-pop-meta">${r.body}</div>` : nothing;
  const warn = r.warn_html ? html`<div class="pp-warning" role="note">${unsafeHTML(r.warn_html)}</div>`
    : r.warn ? html`<div class="pp-warning" role="note">${r.warn}</div>` : nothing;
  return html`<div class="ctx-pop-head"><strong>${ui.title || r.title || ""}</strong><span class="ctx-pop-kind">this session</span
    ><button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div>${ui.before ?? nothing}
    ${body}
    ${plain.length ? html`<ul class="pp-list">${plain.map(({ row, i }) => rowTemplate(row, i, actsOf(i), ui, false))}</ul>` : nothing}
    ${groups.map(({ group, members }) => html`<details class="pp-ended"><summary>${group} (${members.length})</summary><ul class="pp-list">${
      members.map(({ row, i }) => rowTemplate(row, i, actsOf(i), ui, true))}</ul></details>`)}
    <div class="ctx-pop-error" role="alert" ?hidden=${!ui.error}>${ui.error || ""}</div>
    ${warn}
    ${r.secret ? secretTemplate(r.secret, ui) : nothing}
    ${forms.map(({ action, at }) => openForm(action, at, ui))}
    ${foot.length ? html`<div class="ctx-pop-actions pp-foot">${foot.map(({ action, at }) => button(action, at, null))}</div>` : nothing}${
      ui.after ?? nothing}`;
}

// A form's values by place against its action's asked fields: each text as typed (trimmed), a number's too; an empty
// field is left out, a required one refused here. Every other check (a number, max) is the server's
// (Commands::Params): its answer's error names the field, which the form outlines.
// @return {{values}|{error, name}}
export function formValues(action, form) {
  const values = { ...(action.values || {}) };
  const fields = asked(action);
  for (let i = 0; i < fields.length; i++) {
    const field = fields[i];
    const input = form.elements?.[`chi-f${i}`] || form.querySelector?.(`[name="chi-f${i}"]`);
    if (!input) continue;
    if (field.type === "boolean") {
      values[field.name] = !!input.checked;
      continue;
    }
    const text = String(input.value ?? "").trim();
    if (!text) {
      if (field.required) return { error: `${named(field)}: needed.`, name: field.name };
      delete values[field.name];
      continue;
    }
    values[field.name] = text;
  }
  return { values };
}

// The field an answer's error is about, in the form of +action+: the one it
// names, else the form's only field, else none (the words alone).
function errorField(action, name) {
  const fields = asked(action);
  const hit = fields.find((field) => field.name === name) || (fields.length === 1 ? fields[0] : null);
  return hit ? { action: actionKey(action), name: hit.name } : null;
}

// The drawer: draw(reply, frame) draws a reply into shell.pop (frame:
// {title, before, after}); the shell's onSubmit(form) and onAct(name) go to
// submit and act; reset() when the shell closes. onAction(action, values) →
// a promise of {reply} (the new reply), {error, field}, or null (an answer
// the caller dropped: its panel closed meanwhile). toast(text): Copy's
// failure.
// @return {draw, submit, act, reset, reply}
export function createReplyDrawer({ shell, onAction, toast = () => {}, win = window }) {
  let reply = null;
  let frame = {};
  let openFor = null;
  let error = null;
  let field = null;
  let busy = false;
  let copied = null;
  // The fields whose ⓘ was tapped open (aboutKey): view only, kept across replies.
  const about = new Set();

  function paint() {
    if (!reply) return;
    const canShare = typeof win.navigator?.share === "function";
    render(replyTemplate(reply, { ...frame, error, field, openFor, about, busy, canShare,
                                  copied: !!reply.secret && copied === reply.secret.text }), shell.pop);
    shell.replace?.();
  }

  const actionsOf = () => (Array.isArray(reply?.actions) ? reply.actions : []);

  function draw(next, nextFrame = frame) {
    reply = next;
    frame = nextFrame || {};
    if (openFor && !actionsOf().some((action) => actionKey(action) === openFor)) openFor = null;
    paint();
  }

  function reset() {
    reply = null;
    openFor = null;
    error = null;
    field = null;
    busy = false;
    copied = null;
    about.clear();
  }

  async function run(action, values) {
    busy = true;
    paint();
    let answer;
    try {
      answer = await onAction(action, values);
    } catch (err) {
      answer = { error: err?.message || String(err) };
    } finally {
      busy = false;
    }
    if (!answer || !shell.isOpen()) return;
    if (answer.error) {
      error = answer.error;
      field = errorField(action, answer.field);
    } else {
      error = null;
      field = null;
      if (openFor === actionKey(action)) openFor = null;
      if (answer.reply) reply = answer.reply;
    }
    paint();
  }

  function submit(form) {
    const action = actionsOf()[Number(form.dataset.action)];
    if (!action) return undefined;
    const checked = formValues(action, form);
    if (checked.error) {
      error = checked.error;
      field = { action: actionKey(action), name: checked.name };
      return paint();
    }
    // A form's action that asks first (confirm:) asks at its submit, as a button does.
    if (action.confirm && !win.confirm(action.confirm)) return undefined;
    return run(action, checked.values);
  }

  async function act(name) {
    const tap = /^i(\d+)\.(\d+)$/.exec(name);
    if (tap) {
      const action = actionsOf()[Number(tap[1])];
      const asks = asked(action);
      const one = asks[Number(tap[2])];
      if (!one) return undefined;
      const key = aboutKey(action, one);
      if (about.has(key)) about.delete(key);
      else about.add(key);
      return paint();
    }
    const at = /^a(\d+)$/.exec(name);
    if (at) {
      const action = actionsOf()[Number(at[1])];
      if (!action) return undefined;
      if (asked(action).length && !action.open) {
        openFor = actionKey(action);
        paint();
        shell.pop.querySelector(".pp-cap-form input, .pp-cap-form select")?.focus();
        return undefined;
      }
      if (action.confirm && !win.confirm(action.confirm)) return undefined;
      return run(action, { ...(action.values || {}) });
    }
    const text = reply?.secret?.text;
    if (name === "copy" && text) {
      try {
        await win.navigator.clipboard.writeText(text);
        copied = text;
      } catch {
        toast("Couldn't copy: select the link and copy it");
      }
      return paint();
    }
    if (name === "share" && text) {
      try {
        await win.navigator.share(shareData(reply.secret, frame.title || reply.title || "chi"));
      } catch {
        // dismissed
      }
    }
    return undefined;
  }

  return { draw, submit, act, reset, reply: () => reply };
}
