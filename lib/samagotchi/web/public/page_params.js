// A page's params (Pages::Params, docs/pages.md "Parameters") as the page
// view reads them from the page's JSON: the stored list, the values shown,
// and the words naming what a run asked for. Pure; page_view.js draws the
// choices, page_model.js puts the words in the failure line.

// The page's parameters as stored (Pages::Stored#params): the last good
// run's, each {name, label, value, choices: [{value, label}]}; [] for a page
// with none, one that never ran, or an answer without the field (an older
// chi web).
export function pageParams(page) {
  if (!page?.ran_at || !Array.isArray(page.params)) return [];
  return page.params.filter((param) => param && typeof param.name === "string" && Array.isArray(param.choices));
}

// The values the page shows, {name: value}: what a Refresh asks for.
export function shownValues(page) {
  return Object.fromEntries(pageParams(page).map((param) => [param.name, param.value]));
}

// The choices a run was asked for that differ from the result kept on
// screen, in the page's words: "Period: 30 days, Group by: Day"; "" when
// none differ (or nothing was asked: +asked+ null).
export function askedText(page, asked) {
  if (!asked) return "";
  return pageParams(page)
    .filter((param) => Object.hasOwn(asked, param.name) && asked[param.name] !== param.value)
    .map((param) => {
      const value = asked[param.name];
      const choice = param.choices.find((c) => c?.value === value);
      return `${param.label || param.name}: ${choice?.label ?? value}`;
    })
    .join(", ");
}
