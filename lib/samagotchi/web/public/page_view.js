// The page view, #/p/NAME (docs/pages.md, docs/internals/pages.md): in
// place of the session area, a page's header (Back, the title, when it ran
// and how long it took, Refresh, ⋯ with Delete) and its blocks. A page a
// bundle ships (+bundle+ in its JSON) has no ⋯: it can't be deleted, only
// its bundle uninstalled (Pages::FromBundle). Opening
// reads the stored page (GET /api/pages/NAME) and runs nothing; Refresh
// runs the script (POST …/run, answered when the run ended) and redraws
// from its answer. A failed run keeps the last result, dimmed, under the
// failure line; a script changed since the result says so. Nothing is
// live: a run from a terminal shows after the next open.
//
// A page whose script declares params (Pages::Params) shows a line per
// param under the header, its choices as buttons, the one that made the
// result pressed. A tap on another runs the page through the same run as
// Refresh, with every shown value and that one changed; Refresh asks for
// the values shown. While a run goes every choice is disabled and the
// tapped one has the pending look; a failure the view's own run asked for
// names the choices (+asked+, the view's memory, never stored). A good run
// whose answer no longer has a choice it was asked for (the script changed:
// the run is lenient, Pages::Params) toasts what ran instead.
//
// Made only with the pages capability (pages_wiring.js; the null-control rule).
// +root+: #pageView. +api+: data.js api. +toast(text)+, +copyText(text)+:
// the page's. +back()+: Back (views.js closePage). +gone()+: the page was
// removed (a Delete, or a Refresh answered "no such page"): views.js leaves
// for the Pages list. +backLabel()+: what Back says ("Pages", "Back", or
// "Sessions" from All sessions).
// +phone()+: the page's phone width now (the table's phone form). The view
// keeps each table's sort and opened rows (page_table.js) until another
// page opens.
import { html, nothing, render } from "./vendor/lit-html.js";
import { createLatest } from "./latest.js";
import { cantText } from "./format.js";
import { blocksTemplate, drawWalks } from "./page_blocks.js";
import { tableTemplate } from "./page_table.js";
import { nextSort } from "./page_table_model.js";
import { changedText, errorCopy, failureParts, keptAfterFailure, metaText } from "./page_model.js";
import { askedText, pageParams, shownValues } from "./page_params.js";

// Mirrors Pages::NAME (lib/samagotchi/pages.rb); pinned by spec/pages_name_sync_spec.rb.
const PAGE_NAME = /^[a-z0-9][a-z0-9-]{0,39}$/;

export function createPageView({
  root, api, toast = () => {}, copyText = async () => false, back = () => {}, gone = () => {},
  backLabel = () => "Sessions", phone = () => false, doc = document, win = window, now = () => Date.now(),
}) {
  // The page open now: {name, status: "loading" | "ready" | "missing" |
  // "error", page, error, running, asked, stderr, menu: "closed" | "open" |
  // "confirm", deleting, sorts: {block index: {index, dir}}, opened: {block
  // index: Set of rows}}; null while closed. +asked+: the values this
  // view's run asked for, {name: value} (null: none, or a page with no
  // params), kept after a failed run until the next run or another page.
  let view = null;
  const runs = new Map();
  const latest = createLatest(() => view?.name ?? null);
  const path = (name) => `/api/pages/${encodeURIComponent(name)}`;

  function draw() {
    if (!view) {
      render(nothing, root);
      return;
    }
    render(template(view), root);
    drawWalks(root, { doc, win });
  }

  function set(fields) {
    view = { ...view, ...fields };
    draw();
  }

  async function open(name) {
    if (view?.name === name) return;
    const run = runs.get(name);
    const valid = PAGE_NAME.test(name);
    view = { name, status: valid ? "loading" : "missing", page: null, error: null, running: !!run, asked: null, stderr: "", menu: "closed",
             deleting: false, sorts: {}, opened: {} };
    draw();
    if (!valid) return;
    const fresh = latest.begin();
    try {
      const page = await api(path(name));
      if (!fresh() || run?.answered) return;
      set({ status: "ready", page });
    } catch (error) {
      if (!fresh()) return;
      set(error.code === "page_missing" ? { status: "missing" } : { status: "error", error });
    }
  }

  function close() {
    latest.drop();
    view = null;
    draw();
  }

  // What ran instead of a choice the script no longer has: the run is
  // lenient (Pages::Params), the param took its default, and the toast names
  // both sides in the pages' words: "Period: 7 days: 90 days is no longer a
  // choice" (the asked one as the result before the run named it).
  function ranInstead(before, page, asked) {
    const shownBefore = pageParams(before);
    return pageParams(page)
      .filter((param) => Object.hasOwn(asked, param.name) && asked[param.name] !== param.value)
      .map((param) => {
        const kept = param.choices.find((choice) => choice?.value === param.value);
        const wanted = shownBefore.find((row) => row.name === param.name);
        const choice = wanted?.choices.find((row) => row?.value === asked[param.name]);
        return `${param.label || param.name}: ${kept?.label ?? param.value}: ${choice?.label ?? asked[param.name]}`
          + " is no longer a choice";
      })
      .join(", ");
  }

  // One run of the open page (Refresh and a tapped choice): +values+
  // {name: value}, the values shown when not given. A page with no params
  // posts no body.
  async function runPage(values = shownValues(view?.page)) {
    if (!view || view.running || view.status !== "ready") return;
    const name = view.name;
    const before = view.page; // the result on screen before the run (the toast's asked words)
    const run = { answered: false };
    runs.set(name, run);
    const asked = pageParams(view.page).length ? values : null;
    set({ running: true, asked, menu: "closed" });
    const still = () => view?.name === name;
    try {
      const opts = asked ? { method: "POST", body: JSON.stringify({ params: asked }) } : { method: "POST" };
      const page = await api(`${path(name)}/run`, opts);
      run.answered = true;
      if (runs.get(name) === run) runs.delete(name);
      if (!still()) return;
      // A good answer whose params differ from what was asked: a choice the
      // script no longer has ran as the default; the toast says so (a failed
      // run's line names the asked choices instead).
      if (page.state !== "failed" && asked && askedText(page, asked)) toast(`Ran ${ranInstead(before, page, asked)}`);
      const sorts = Object.fromEntries(Object.entries(view.sorts).filter(([index]) => {
        const cols = view.page?.blocks?.[index]?.columns;
        const after = page.blocks?.[index]?.columns;
        return Array.isArray(cols) && Array.isArray(after) && cols.length === after.length;
      }));
      set({ status: "ready", running: false, asked: page.state === "failed" ? view.asked : null, page,
            stderr: page.stderr || "", sorts, opened: {} });
    } catch (error) {
      if (runs.get(name) === run) runs.delete(name);
      if (!still()) return;
      set({ running: false, asked: null });
      if (error.code === "page_missing") {
        toast(error.message);
        gone();
      } else if (error.code === "page_busy" || error.code === "server_stopping") {
        toast(error.message);
      } else {
        toast(cantText("refresh the page", error));
      }
    }
  }

  // A tap on a choice: a run with it, the other params as shown; none for
  // the pressed one or while a run goes.
  function choose(param, value) {
    if (view?.running || value === param.value) return;
    runPage({ ...shownValues(view.page), [param.name]: value });
  }

  async function remove() {
    if (!view || view.deleting) return;
    const name = view.name;
    const title = view.page?.title || name;
    set({ deleting: true });
    try {
      await api(path(name), { method: "DELETE" });
      if (view?.name !== name) return;
      toast(`Deleted the page ${title}`);
      gone();
    } catch (error) {
      if (view?.name !== name) return;
      set({ deleting: false, menu: "closed" });
      if (error.code === "page_missing") gone();
      toast(error.code === "page_busy" ? error.message : cantText("delete the page", error));
    }
  }

  // What the failure line names: the view's asked values, none while a run
  // goes (the line on screen is the earlier failure's). Copy says the same.
  const failedAsked = (v) => (v.running ? null : v.asked);

  async function copyError() {
    const ok = await copyText(errorCopy(view.page, view.stderr, failedAsked(view)));
    toast(ok ? "Copied the error" : "Can't copy here");
  }

  function menuTemplate(v) {
    if (v.menu === "closed") return nothing;
    if (v.menu === "confirm") {
      return html`<div class="pg-menu" role="menu">
        <span class="pg-confirm">Delete this page?</span>
        <button type="button" class="pg-delete danger" role="menuitem" ?disabled=${v.deleting} @click=${remove}>${v.deleting ? "Deleting…" : "Delete"}</button>
        <button type="button" class="ghost" role="menuitem" @click=${() => set({ menu: "closed" })}>Cancel</button>
      </div>`;
    }
    return html`<div class="pg-menu" role="menu">
      <button type="button" class="pg-delete-ask" role="menuitem" @click=${() => set({ menu: "confirm" })}>Delete</button>
    </div>`;
  }

  function headTemplate(v, page) {
    const meta = page ? metaText(page, now()) : null;
    const title = page?.title || v.name;
    const ready = v.status === "ready";
    return html`<div class="pg-head">
      <button type="button" class="pg-back ghost" @click=${back}>← ${backLabel()}</button>
      <h1 class="pg-title">${title}</h1>
      ${meta ? html`<span class="pg-meta">${meta}</span>` : nothing}
      ${ready ? html`<span class="pg-actions">
        <button type="button" class="pg-refresh primary" ?disabled=${v.running} @click=${() => runPage()}>${v.running ? "Running…" : "Refresh"}</button>
        ${page.bundle ? nothing : html`<span class="pg-more">
          <button type="button" class="pg-menu-btn ghost" aria-label="More" title="More" aria-haspopup="menu"
            aria-expanded=${v.menu === "closed" ? "false" : "true"}
            @click=${() => set({ menu: v.menu === "closed" ? "open" : "closed" })}>⋯</button>
          ${menuTemplate(v)}
        </span>`}
      </span>` : nothing}
    </div>`;
  }

  // A line per param: its label, then a button per choice, the stored value
  // pressed. Only for a page that ran and has params.
  function paramsTemplate(v, page) {
    const params = pageParams(page);
    if (!params.length) return nothing;
    const pending = (param, value) => v.running && !!v.asked && v.asked[param.name] === value && value !== param.value;
    return html`<div class="pg-params">${params.map((param) => html`<div class="pg-param" role="group" aria-label=${param.label || param.name}>
      <span class="pg-param-label">${param.label || param.name}</span>
      ${param.choices.map((choice) => html`<button type="button" class="pg-choice ${pending(param, choice.value) ? "pending" : ""}"
        aria-pressed=${choice.value === param.value ? "true" : "false"} ?disabled=${v.running}
        @click=${() => choose(param, choice.value)}>${choice.label ?? choice.value}</button>`)}
    </div>`)}</div>`;
  }

  function linesTemplate(v, page) {
    const failed = failureParts(page, failedAsked(v));
    const changed = changedText(page, now());
    return html`${failed ? html`<div class="pg-line pg-failed" role="status">
        ${failed.lead}<code>${failed.message}</code>.${failed.tail}
        <button type="button" class="pg-copy ghost" @click=${copyError}>Copy the error</button>
      </div>` : nothing}
      ${changed ? html`<div class="pg-line pg-changed" role="status">${changed}</div>` : nothing}`;
  }

  function bodyTemplate(v) {
    if (v.status === "loading") return html`<div class="pg-note">Loading…</div>`;
    if (v.status === "missing") return html`<div class="pg-note">There is no page called ${v.name}.</div>`;
    if (v.status === "error") return html`<div class="pg-note">${cantText("read the page", v.error)}</div>`;
    const page = v.page;
    const kept = keptAfterFailure(page);
    const table = (block, index) => tableTemplate(block, {
      phone: phone(),
      sort: v.sorts[index] || null,
      onSort: (column, numeric) => set({ sorts: { ...v.sorts, [index]: nextSort(v.sorts[index], column, numeric) } }),
      opened: v.opened[index] || new Set(),
      onToggle: (row) => {
        const opened = new Set(view.opened[index] || []);
        if (opened.has(row)) opened.delete(row);
        else opened.add(row);
        set({ opened: { ...view.opened, [index]: opened } });
      },
    });
    const blocks = page.ran_at ? blocksTemplate(page.blocks, { table }) : nothing;
    return html`${paramsTemplate(v, page)}${linesTemplate(v, page)}
      ${page.ran_at ? html`<div class="pg-blocks ${kept ? "pg-kept" : ""}">${blocks}</div>`
        : html`<div class="pg-note">No result yet${page.state === "failed" ? "" : ": Refresh runs the script"}.</div>`}`;
  }

  function template(v) {
    return html`${headTemplate(v, v.status === "ready" ? v.page : null)}${bodyTemplate(v)}`;
  }

  // A click outside the open menu closes it (one inside it that redrew it
  // has a target no longer in the page: not outside).
  doc.addEventListener("click", (e) => {
    if (!view || view.menu === "closed" || !e.target?.isConnected || e.target.closest?.(".pg-more")) return;
    set({ menu: "closed" });
  });
  // The phone's table form follows the width.
  win.matchMedia?.("(max-width: 600px)")?.addEventListener?.("change", () => view && draw());

  // Refresh from outside: never handed an event, always the shown values.
  return { open, close, refresh: () => runPage(), name: () => view?.name ?? null };
}
