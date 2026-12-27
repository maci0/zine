/*
 * The Win32 API as an Explorer window: categories and DLLs in the tree, DLLs or
 * exports in the list; the Find window over all exports; property sheets. The
 * data is site/data.json, loaded by app.js.
 */
import { ListView } from "./listview.js";
import { menuBar, openMenu } from "./menu.js";
import { BLOB, coarse, external, glyph, h, icon16, icon32, image, plural, select, tabs, tool } from "./ui.js";
import { splitter as wireSplitter } from "./win2kcss/js/splitter.js";
import { createWindow, findWindow, isSmall } from "./wm.js";

const STATUSES = ["Fully implemented", "Partially implemented", "Stub", "No-op fallback", "Data export"];
const KINDS = ["stdcall", "cdecl", "thiscall", "variadic (cdecl)", "data"];
const STATUS_CLASS = {
  "Fully implemented": "st-full",
  "Partially implemented": "st-partial",
  "Data export": "st-data",
};
const ROOT = "Win32 API";
// The COM interfaces docs/DX_VTABLES.md lists; the others are only in the source.
const IN_VTABLES_DOC = new Set(["ddraw"]);

let data = null;
let functions = [];
let categories = [];

export function setData(loaded) {
  data = loaded;
  categories = [...new Set(data.dlls.map((d) => d.category))].sort();
  functions = data.dlls.flatMap((dll) =>
    dll.exports.map(([name, kind, status, file, lineNo, target]) => ({
      dll,
      name,
      kind,
      status,
      file,
      line: lineNo,
      target,
      hay: `${name}\n${dll.name}\n${target}`.toLowerCase(),
    })),
  );
}

const number = new Intl.NumberFormat("en-US");
const byText = (key) => (a, b) => key(a).localeCompare(key(b));
const share = (c) => (c.full + c.partial) / (c.total || 1);
const statusClass = (status) => STATUS_CLASS[status] ?? "st-stub";
const sourceUrl = (fn) => BLOB + fn.file + (fn.line ? `#L${fn.line}` : "");

const swatch = (cls) => h(`span.st.${cls}`, { "aria-hidden": "true" });
const statusText = (status) => h("span", null, swatch(statusClass(status)), status);

function sourceLink(fn) {
  const link = external(sourceUrl(fn), fn.file.replace("src/win32/", "") + (fn.line ? `:${fn.line}` : ""));
  link.tabIndex = -1;
  return link;
}

function bar(counts) {
  const words = [
    ["full", "fully implemented"],
    ["partial", "partial"],
    ["stub", "stub or no-op"],
    ["data", "data"],
  ];
  const label = words
    .filter(([key]) => counts[key])
    .map(([key, word]) => `${counts[key]} ${word}`)
    .join(", ");
  const el = h("span.bar", { role: "img", "aria-label": label, "data-tooltip": label });
  for (const [key] of words) {
    if (!counts[key]) continue;
    const part = h(`i.st-${key}`);
    part.style.width = `${(counts[key] / counts.total) * 100}%`;
    el.append(part);
  }
  return el;
}

/* --- Lists --- */

const functionColumns = [
  { id: "name", label: "Name", width: 210, cell: (f) => f.name, sort: byText((f) => f.name) },
  { id: "dll", label: "In", width: 90, cell: (f) => f.dll.name, sort: byText((f) => f.dll.name) },
  { id: "kind", label: "Kind", width: 90, cell: (f) => f.kind, sort: byText((f) => f.kind) },
  {
    id: "status",
    label: "Status",
    width: 146,
    cell: (f) => statusText(f.status),
    sort: (a, b) => STATUSES.indexOf(a.status) - STATUSES.indexOf(b.status),
  },
  {
    id: "source",
    label: "Source",
    width: 210,
    cell: sourceLink,
    sort: (a, b) => a.file.localeCompare(b.file) || a.line - b.line,
  },
];

const functionList = (label, columns, extra) =>
  new ListView({
    label,
    columns: columns.map((c) => ({ ...c })),
    icon: () => icon16("function"),
    sort: { id: "name", desc: false },
    empty: "No function matches.",
    compact: (f) => ({
      text: h("span", null, swatch(statusClass(f.status)), `${f.status}, ${f.kind}`),
      side: columns.length > 4 ? f.dll.stem : "",
    }),
    onOpen: (f) => functionProperties(f),
    onContext: (f, at) =>
      openMenu(
        [
          { label: "&Properties", bold: true, run: () => functionProperties(f) },
          { label: "&Open source on GitHub", href: sourceUrl(f) },
          { label: `&Show in ${f.dll.name}`, run: () => showFunction(f) },
          null,
          { label: "&Copy link", run: () => copy(linkTo(`#dll/${f.dll.stem}/${f.name}`)) },
        ],
        { ...at, label: f.name },
      ),
    ...extra,
  });

const numeric = (id, label, width) => ({
  id,
  label,
  width,
  num: true,
  desc: true,
  cell: (d) => number.format(d.counts[id]),
  sort: (a, b) => a.counts[id] - b.counts[id],
});

const dllList = (onOpen, onSelect) =>
  new ListView({
    label: "DLLs",
    columns: [
      { id: "name", label: "Name", width: 116, cell: (d) => d.name, sort: byText((d) => d.name) },
      { id: "category", label: "Category", width: 100, cell: (d) => d.category, sort: byText((d) => d.category) },
      { ...numeric("total", "Exports", 68) },
      {
        id: "share",
        label: "Coverage",
        width: 120,
        desc: true,
        cell: (d) => bar(d.counts),
        sort: (a, b) => share(a.counts) - share(b.counts) || a.counts.total - b.counts.total,
      },
      numeric("full", "Full", 46),
      numeric("partial", "Partial", 54),
      numeric("stub", "Stub", 46),
      {
        id: "standalone",
        label: "Standalone",
        width: 82,
        cell: (d) => (d.standalone ? "Yes" : "No"),
        sort: (a, b) => Number(Boolean(b.standalone)) - Number(Boolean(a.standalone)),
      },
      { id: "notes", label: "Notes", width: 420, cell: (d) => d.notes, sort: byText((d) => d.notes) },
    ],
    icon: () => icon16("dll"),
    sort: { id: "total", desc: true },
    compact: (d) => ({
      text: `${plural(d.counts.total, "export")}, ${Math.round(share(d.counts) * 100)}% full or partial`,
      side: h("span", { style: "display:block;width:64px" }, bar(d.counts)),
    }),
    onOpen,
    onSelect,
    onContext: (d, at) =>
      openMenu(
        [
          { label: "&Open", bold: true, run: () => onOpen(d) },
          { label: "&Find a function in it...", run: () => openFind({ dll: d.stem }) },
          { label: "&Documentation page", href: `${BLOB}docs/dlls/${d.stem}.md` },
          { label: "Module &source", href: BLOB + d.module },
          null,
          { label: "&Properties", run: () => dllProperties(d) },
        ],
        { ...at, label: d.name },
      ),
  });

/* --- Links to a place in the API --- */

const linkTo = (hash) => location.origin + location.pathname + hash;
const copy = (text) => navigator.clipboard?.writeText(text).catch(() => {});

function remember(hash) {
  if (location.hash !== hash) history.replaceState(null, "", hash);
}

/* --- The Explorer window --- */

let explorer = null;

/** Opens the Explorer at `place`: { dll: stem }, { category } or the root. */
export function openExplorer(place: any = {}, from?: any) {
  explorer ??= buildExplorer();
  explorer.win.open(from);
  explorer.go(place);
  return explorer;
}

function showFunction(fn) {
  const view = openExplorer({ dll: fn.dll.stem });
  view.reveal(fn);
}

function buildExplorer() {
  const back = [];
  const ahead = [];
  let place = null;
  let filter = { status: "", kind: "" };

  const dlls = dllList(
    (d) => go({ dll: d.stem }),
    (d) => note(d.notes),
  );
  const exports = functionList(
    "Exports",
    functionColumns.filter((c) => c.id !== "dll"),
    { onSelect: (f) => note(`${f.file + (f.line ? `:${f.line}` : "")} (${f.target})`) },
  );
  const views = h("div.pane", { style: "flex:1;min-width:0" }, dlls.el, exports.el);

  const title = h("span");
  const second = h("span");
  const third = h("span");
  const note = (text) => {
    title.textContent = text;
  };

  /* Tree */
  const tree = h("div.tree", { role: "tree", "aria-label": "Folders" });
  const treePane = h(
    "div.pane.tree-pane",
    null,
    h("div.pane-head", null, "Folders", tool({ tip: "Close", onclick: () => showTree(false) })),
    h("div.win2k-sunken.sunken", { style: "flex:1" }, tree),
  );
  const splitter = h("div.win2k-splitter");
  const openCats = new Set();
  let rootOpen = true;

  function treeRow(depth, text, icon, at, expanded, rails) {
    const chosen = samePlace(at, place);
    const row = h("div.tree-row", {
      role: "treeitem",
      "aria-level": depth + 1,
      "aria-selected": String(chosen),
      "aria-expanded": expanded === undefined ? null : String(expanded),
      tabindex: chosen ? 0 : -1,
      style: `--depth:${depth}`,
    });
    for (const [i, cls] of rails)
      row.append(h(`span.rail${cls ? `.${cls}` : ""}`, { style: `--i:${i}`, "aria-hidden": "true" }));
    if (expanded !== undefined) row.append(h("span.tree-box", { "aria-hidden": "true" }));
    row.append(image(icon), h("span.tree-label", { text }));
    row.place = at;
    return row;
  }

  function drawTree() {
    const rows = [treeRow(0, ROOT, icon16("computer"), {}, rootOpen, [])];
    if (rootOpen) {
      categories.forEach((category, c) => {
        const lastCat = c === categories.length - 1;
        const members = data.dlls.filter((d) => d.category === category).toSorted(byText((d) => d.name));
        const isOpen = openCats.has(category);
        rows.push(
          treeRow(1, category, icon16(isOpen ? "folder-open" : "folder"), { category }, isOpen, [
            [1, lastCat ? "last" : ""],
          ]),
        );
        if (!isOpen) return;
        members.forEach((d, i) => {
          const rails = [[2, i === members.length - 1 ? "last" : ""]];
          if (!lastCat) rails.unshift([1, ""]);
          rows.push(treeRow(2, d.name, icon16("dll"), { dll: d.stem }, undefined, rails));
        });
      });
    }
    const hadFocus = tree.contains(document.activeElement);
    tree.replaceChildren(...rows);
    const chosen = rows.find((r) => r.tabIndex === 0) ?? rows[0];
    chosen.tabIndex = 0;
    if (hadFocus) chosen.focus({ preventScroll: true });
    chosen.scrollIntoView({ block: "nearest", inline: "nearest" });
  }

  function toggle(at) {
    if (at.category) openCats[openCats.has(at.category) ? "delete" : "add"](at.category);
    else if (!at.dll) rootOpen = !rootOpen;
    drawTree();
  }
  tree.addEventListener("click", (ev) => {
    const row = ev.target.closest(".tree-row");
    if (!row) return;
    if (ev.target.closest(".tree-box")) toggle(row.place);
    else {
      go(row.place);
      if (isSmall() && row.place.dll) showTree(false);
    }
  });
  tree.addEventListener("dblclick", (ev) => {
    const row = ev.target.closest(".tree-row");
    if (row && !row.place.dll && !ev.target.closest(".tree-box")) toggle(row.place);
  });
  tree.addEventListener("pointerdown", (ev) => ev.target.closest(".tree-row")?.focus({ preventScroll: true }));
  tree.addEventListener("keydown", (ev) => {
    const rows = [...tree.children];
    const at = rows.indexOf(ev.target);
    if (at < 0 || ev.ctrlKey || ev.metaKey || ev.altKey) return;
    const row = rows[at];
    const isOpen = row.getAttribute("aria-expanded");
    let next = { ArrowDown: at + 1, ArrowUp: at - 1, Home: 0, End: rows.length - 1 }[ev.key];
    if (ev.key === "ArrowRight" && isOpen === "false") toggle(row.place);
    else if (ev.key === "ArrowRight" && isOpen === "true") next = at + 1;
    else if (ev.key === "ArrowLeft" && isOpen === "true") toggle(row.place);
    else if (ev.key === "ArrowLeft") next = rows.findLastIndex((r, i) => i < at && r.ariaLevel < row.ariaLevel);
    else if (ev.key === "Enter") (row.place.dll ? exports : dlls).scroll.focus();
    else if (/^[a-z0-9]$/i.test(ev.key))
      next = [...rows.keys()]
        .map((i) => (at + 1 + i) % rows.length)
        .find((i) => rows[i].textContent.toLowerCase().startsWith(ev.key.toLowerCase()));
    else if (next === undefined) return;
    ev.preventDefault();
    if (next >= 0 && next < rows.length) {
      tree.children[next].focus({ preventScroll: true });
      go(tree.children[next].place);
    }
  });

  function showTree(on) {
    treePane.hidden = splitter.hidden = !on;
    folders.setAttribute("aria-pressed", String(on));
  }

  /* Address bar and toolbars */
  const address = h("input.win2k-edit.field", {
    type: "text",
    "aria-label": "Address",
    spellcheck: "false",
    autocomplete: "off",
  });
  const goTo = () => {
    const text = address.value.trim().replace(/^.*\\/, "");
    const wanted = text.toLowerCase();
    const dll = data.dlls.find((d) => d.stem === wanted || d.name.toLowerCase() === wanted);
    const category = categories.find((c) => c.toLowerCase() === wanted);
    if (dll) go({ dll: dll.stem });
    else if (category) go({ category });
    else if (!wanted || wanted === ROOT.toLowerCase()) go({});
    else openFind({ q: text });
  };
  address.addEventListener("keydown", (ev) => {
    if (ev.key === "Enter") {
      ev.preventDefault();
      goTo();
    }
    if (ev.key === "Escape") address.value = addressOf(place);
  });
  address.addEventListener("focus", () => address.select());
  const backTool = tool({ glyph: glyph("back"), text: "Back", tip: "Back", onclick: () => step(back, ahead) });
  const aheadTool = tool({ glyph: glyph("forward"), tip: "Forward", onclick: () => step(ahead, back) });
  const upTool = tool({ glyph: glyph("up"), tip: "Up", onclick: up });
  const folders = tool({
    glyph: glyph("tree"),
    text: "Folders",
    tip: "Folders",
    pressed: "true",
    onclick: () => showTree(treePane.hidden),
  });
  const callout = h("p.callout", { hidden: true });
  const panes = h("div.win2k-panes.panes", null, treePane, splitter, views);
  wireSplitter(splitter);

  function up() {
    const dll = place.dll && data.dlls.find((d) => d.stem === place.dll);
    go(dll ? { category: dll.category } : {});
  }
  function step(from, to) {
    if (!from.length) return;
    to.push(place);
    show(from.pop());
  }
  function go(to) {
    if (samePlace(to, place)) {
      show(to);
      return;
    }
    if (place) back.push(place);
    ahead.length = 0;
    filter = { status: "", kind: "" };
    show(to);
  }

  /* Shows a place without touching the history. */
  function show(to) {
    place = to;
    const dll = to.dll && data.dlls.find((d) => d.stem === to.dll);
    if (to.dll && !dll) {
      show({});
      return;
    }
    if (dll) openCats.add(dll.category);
    const listFocused = views.contains(document.activeElement);
    dlls.el.hidden = Boolean(dll);
    exports.el.hidden = !dll;
    if (listFocused) current().scroll.focus({ preventScroll: true });
    drawTree();
    address.value = addressOf(to);
    backTool.disabled = !back.length;
    aheadTool.disabled = !ahead.length;
    upTool.disabled = !dll && !to.category;
    win.setTitle(dll ? dll.name : (to.category ?? ROOT));
    win.setIcon(dll ? "dll" : to.category ? "folder-open" : "computer");
    callout.hidden = !dll?.comVtables;
    if (dll) {
      if (dll.comVtables) callout.replaceChildren(...comNote(dll));
      showExports(dll);
      remember(`#dll/${dll.stem}`);
    } else {
      const items = data.dlls.filter((d) => !to.category || d.category === to.category);
      dlls.setItems(items);
      const sum = (key) => items.reduce((n, d) => n + d.counts[key], 0);
      note(`${plural(items.length, "DLL")}, ${plural(sum("total"), "export")}`);
      second.replaceChildren(
        ...counts({ full: sum("full"), partial: sum("partial"), stub: sum("stub"), data: sum("data") }),
      );
      third.textContent = `${Math.round((100 * (sum("full") + sum("partial"))) / sum("total"))}% full or partial`;
      remember("#overview");
    }
  }

  function showExports(dll) {
    const all = functions.filter((f) => f.dll === dll);
    const items = all.filter(
      (f) => (!filter.status || f.status === filter.status) && (!filter.kind || f.kind === filter.kind),
    );
    exports.setItems(items);
    note(
      items.length === all.length
        ? plural(all.length, "export")
        : `${number.format(items.length)} of ${plural(all.length, "export")} (filtered in View)`,
    );
    second.replaceChildren(...counts(dll.counts));
    third.textContent = dll.standalone ? "Also a standalone DLL" : "Embedded only";
  }

  const current = () => (exports.el.hidden ? dlls : exports);
  const properties = () => {
    const item = current().selected;
    if (item?.dll) functionProperties(item);
    else if (item) dllProperties(item);
    else if (place.dll) dllProperties(data.dlls.find((d) => d.stem === place.dll));
    else totalProperties();
  };
  const radio = (label, checked, run) => ({ label, checked, radio: true, run });
  const setFilter = (key, value) => {
    filter[key] = value;
    show(place);
  };

  const menus = menuBar(
    [
      {
        label: "&File",
        items: () => [
          { label: "&Open", disabled: !current().selected, run: () => current().open() },
          { label: "P&roperties", run: properties },
          { label: "Copy &link", run: () => copy(location.href) },
          null,
          { label: "&Close", run: () => win.close() },
        ],
      },
      {
        label: "&View",
        items: () => [
          { label: "&Folders", checked: !treePane.hidden, run: () => showTree(treePane.hidden) },
          {
            label: "&Sort by",
            items: () =>
              current().columns.map((c) => radio(c.label, current().sortBy.id === c.id, () => current().sortOn(c.id))),
          },
          null,
          {
            label: "S&tatus",
            disabled: !place.dll,
            items: place.dll
              ? [
                  radio("&All", !filter.status, () => setFilter("status", "")),
                  ...STATUSES.map((s) => radio(s, filter.status === s, () => setFilter("status", s))),
                ]
              : undefined,
          },
          {
            label: "&Kind",
            disabled: !place.dll,
            items: place.dll
              ? [
                  radio("&All", !filter.kind, () => setFilter("kind", "")),
                  ...KINDS.map((k) => radio(k, filter.kind === k, () => setFilter("kind", k))),
                ]
              : undefined,
          },
        ],
      },
      {
        label: "&Go",
        items: () => [
          { label: "&Back", disabled: !back.length, run: () => step(back, ahead) },
          { label: "&Forward", disabled: !ahead.length, run: () => step(ahead, back) },
          { label: "&Up one level", disabled: upTool.disabled, run: up },
          null,
          { label: "&All DLLs", run: () => go({}) },
          { label: "All fun&ctions", run: () => openFind({}) },
        ],
      },
      {
        label: "&Tools",
        items: () => [{ label: "&Find...", key: "/", run: () => openFind(place.dll ? { dll: place.dll } : {}) }],
      },
      {
        label: "&Help",
        items: () => [
          { label: "What the &status means", href: "#coverage" },
          { label: "API coverage as &Markdown", href: `${BLOB}docs/API_COVERAGE.md` },
          null,
          { label: "&About Zine", href: "#about" },
        ],
      },
    ],
    "Explorer",
  );

  const win = createWindow({
    id: "explorer",
    title: ROOT,
    icon: "computer",
    width: 880,
    height: 560,
    minWidth: 320,
    minHeight: 220,
    keep: true,
    focus: () => current().scroll,
    place: (box, w, height) => ({ x: (box.w - w) * 0.6, y: (box.h - height) * 0.35 }),
    body: [
      menus,
      h(
        "div.win2k-toolbar.toolbar",
        { role: "toolbar", "aria-label": "Explorer" },
        backTool,
        aheadTool,
        upTool,
        h("span.win2k-separator.tool-sep"),
        tool({
          glyph: icon16("search"),
          text: "Find",
          tip: "Find",
          onclick: () => openFind(place.dll ? { dll: place.dll } : {}),
        }),
        folders,
        h("span.win2k-separator.tool-sep"),
        tool({ glyph: glyph("props"), tip: "Properties", onclick: properties }),
      ),
      h(
        "div.win2k-toolbar.toolbar.address",
        null,
        h("label", { text: "Address", "aria-hidden": "true" }),
        address,
        tool({ glyph: glyph("forward"), text: "Go", tip: "Go", onclick: goTo }),
      ),
      callout,
      panes,
      h("div.win2k-statusbar.status", null, title, second, third),
    ],
  });
  if (isSmall()) showTree(false);

  win.el.addEventListener("keydown", (ev) => {
    if (ev.key === "Backspace" && !(ev.target as Element | null)?.matches("input")) {
      ev.preventDefault();
      if (back.length) step(back, ahead);
      else if (!upTool.disabled) up();
    }
  });
  return {
    win,
    go,
    reveal(fn) {
      exports.select(exports.items.indexOf(fn));
      exports.scroll.focus({ preventScroll: true });
    },
  };
}

const samePlace = (a, b) => Boolean(a && b) && a.dll === b.dll && a.category === b.category;

function addressOf(place) {
  const dll = place.dll && data.dlls.find((d) => d.stem === place.dll);
  const category = place.category ?? dll?.category;
  return [ROOT, category, dll?.name].filter(Boolean).join("\\");
}

const counts = (c) =>
  [
    ["full", "full"],
    ["partial", "partial"],
    ["stub", "stub"],
    ["data", "data"],
  ]
    .filter(([key]) => c[key])
    .map(([key, word], i) =>
      h("span", { style: i ? "margin-left:8px" : null }, swatch(`st-${key}`), `${number.format(c[key])} ${word}`),
    );

/* Most of a DirectX DLL is behind COM interfaces, which its exports do not show. */
function comNote(dll) {
  const listed = IN_VTABLES_DOC.has(dll.stem);
  const where = listed ? "docs/DX_VTABLES.md" : dll.exports[0][3];
  return [
    image(icon16("info")),
    h(
      "span",
      null,
      `Programs reach most of ${dll.name} through COM interfaces, which are no exports. Their methods are in `,
      external(BLOB + where, where.replace("docs/", "")),
      ".",
    ),
  ];
}

/* --- Find --- */

let finder = null;

/** Opens the Find window; `wanted` may set q, dll, status and kind. */
export function openFind(wanted: any = {}, from?: any) {
  finder ??= buildFinder();
  finder.win.open(from);
  finder.set(wanted);
}

function buildFinder() {
  const name = h("input.win2k-edit.field", {
    type: "search",
    id: "global-search",
    autocomplete: "off",
    autocapitalize: "off",
    spellcheck: "false",
    placeholder: "Example: CreateFile",
  });
  const where = select(
    [["", "All DLLs"], ...data.dlls.map((d) => [d.stem, d.name]).sort((a, b) => a[1].localeCompare(b[1]))],
    "",
    update,
    { id: "find-dll" },
  );
  const status = select([["", "Any status"], ...STATUSES.map((s) => [s, s])], "", update, { id: "find-status" });
  const kind = select([["", "Any kind"], ...KINDS.map((k) => [k, k])], "", update, { id: "find-kind" });
  const list = functionList("Functions found", functionColumns, {
    onSelect: (f) => {
      found.textContent = `${f.dll.name}, ${f.target}`;
    },
  });
  const found = h("span", { role: "status" });
  const field = (id, label, control) => [h("label", { for: id, text: label }), control];

  function update() {
    const q = name.value.trim().toLowerCase();
    const items = functions.filter(
      (f) =>
        (!q || f.hay.includes(q)) &&
        (!where.value || f.dll.stem === where.value) &&
        (!status.value || f.status === status.value) &&
        (!kind.value || f.kind === kind.value),
    );
    list.setItems(items);
    found.textContent = `${plural(items.length, "function")} found`;
    const state = new URLSearchParams();
    for (const [key, value] of [
      ["q", name.value.trim()],
      ["dll", where.value],
      ["status", status.value],
      ["kind", kind.value],
    ])
      if (value) state.set(key, value);
    remember(`#functions${state.size ? `?${state}` : ""}`);
  }
  function set({ q = "", dll = "", status: wantedStatus = "", kind: wantedKind = "" }) {
    name.value = q;
    where.value = dll;
    status.value = wantedStatus;
    kind.value = wantedKind;
    for (const el of [where, status, kind]) if (el.selectedIndex < 0) el.value = "";
    update();
  }
  name.addEventListener("input", update);
  name.addEventListener("keydown", (ev) => {
    if (ev.key === "Escape" && name.value) {
      name.value = "";
      update();
      ev.preventDefault();
    } else if (ev.key === "ArrowDown" || ev.key === "Enter") {
      ev.preventDefault();
      list.scroll.focus();
      if (list.at < 0) list.select(0);
    }
  });

  const win = createWindow({
    id: "find",
    title: "Find: Win32 functions",
    icon: "search",
    width: 780,
    height: 470,
    minWidth: 320,
    minHeight: 280,
    keep: true,
    focus: () => name,
    place: (box, w, height) => ({ x: (box.w - w) * 0.42, y: (box.h - height) * 0.45 }),
    body: [
      h(
        "div.find-form",
        { role: "search" },
        h(
          "div.find-fields",
          null,
          ...field("global-search", "Named:", name),
          ...field("find-dll", "Look in:", where),
          ...field("find-status", "Status:", status),
          ...field("find-kind", "Kind:", kind),
        ),
        h(
          "div.find-buttons",
          null,
          h("button.win2k-button.btn", {
            text: "New search",
            onclick: () => {
              set({});
              name.focus();
            },
          }),
          h("button.win2k-button.btn", {
            text: "Browse",
            onclick: () => openExplorer(where.value ? { dll: where.value } : {}),
          }),
        ),
      ),
      list.el,
      h(
        "div.win2k-statusbar.status",
        null,
        found,
        h("span", { text: `${coarse ? "Tap" : "Double-click"} a row for its properties` }),
      ),
    ],
  });
  return { win, set };
}

/* --- Property sheets --- */

function sheet({ id, title, icon, body, buttons = [] }) {
  findWindow(id)?.close();
  const close = h("button.win2k-button.win2k-default.btn.default", { text: "Close", onclick: () => win.close() });
  const win = createWindow({
    id,
    title,
    icon,
    dialog: true,
    width: 380,
    focus: () => close,
    body: h("div.dialog-body", null, ...[body].flat(), h("div.win2k-buttons.dialog-buttons", null, ...buttons, close)),
  });
  return win.open();
}

const rule = () => h("hr.win2k-etched.etched");
const facts = (...rows) =>
  h(
    "dl.facts",
    null,
    ...rows.flatMap((row) => (row ? [h("dt", { text: `${row[0]}:` }), h("dd", null, row[1])] : [rule()])),
  );
const heading = (icon, text) => h("div.facts-head", null, image(icon32(icon), 32), h("strong", { text }));

export function functionProperties(fn) {
  const source = external(sourceUrl(fn), fn.file + (fn.line ? `:${fn.line}` : ""));
  const address = `#dll/${fn.dll.stem}/${fn.name}`;
  remember(address);
  const show = h("button.linklike", { text: fn.dll.name, onclick: () => showFunction(fn) });
  sheet({
    id: "function-properties",
    title: `${fn.name} properties`,
    icon: "function",
    body: [
      heading("function", fn.name),
      rule(),
      facts(
        ["Exported by", show],
        ["Kind", fn.kind],
        ["Status", statusText(fn.status)],
        null,
        ["Source", source],
        ["Handler", h("code", { text: fn.target })],
      ),
    ],
    buttons: [h("button.win2k-button.btn", { text: "Copy link", onclick: () => copy(linkTo(address)) })],
  });
}

function chart(c) {
  const rows = [
    ["full", "Fully implemented"],
    ["partial", "Partially implemented"],
    ["stub", "Stub or no-op"],
    ["data", "Data export"],
  ];
  return [
    h(
      "dl.facts.numbers",
      null,
      ...rows.flatMap(([key, label]) => [
        h("dt", null, swatch(`st-${key}`), `${label}:`),
        h("dd.num", { text: number.format(c[key]) }),
        h("dd.num", { text: c.total ? `${((100 * c[key]) / c.total).toFixed(1)}%` : "" }),
      ]),
      h("hr.win2k-etched.etched"),
      h("dt", { text: "Exports:" }),
      h("dd.num", { text: number.format(c.total) }),
      h("dd"),
    ),
    pie(rows.map(([key]) => [c[key], getComputedStyle(document.documentElement).getPropertyValue(`--pie-${key}`)])),
  ];
}

/* The tilted pie of a disk's property sheet, pixel by pixel. */
function pie(parts) {
  const rx = 74;
  const ry = 34;
  const depth = 11;
  const canvas = h("canvas.pie", { width: rx * 2 + 1, height: ry * 2 + depth + 1, "aria-hidden": "true" });
  const ctx = canvas.getContext("2d");
  const sum = parts.reduce((n, [value]) => n + value, 0) || 1;
  const colorAt = (x, y) => {
    const turn = (Math.atan2(y / ry, x / rx) / (2 * Math.PI) + 1) % 1;
    let end = 0;
    for (const [value, color] of parts) {
      end += value / sum;
      if (turn < end) return color;
    }
    return parts.findLast(([value]) => value)?.[1] ?? "#fff";
  };
  const inside = (x, y) => (x / rx) ** 2 + (y / ry) ** 2 <= 1;
  for (let y = -ry; y <= ry + depth; y++) {
    for (let x = -rx; x <= rx; x++) {
      const top = inside(x, y);
      if (!top) {
        // Below the front rim is the side of the disc, in the color of the rim above it.
        const rim = Math.round(ry * Math.sqrt(Math.max(0, 1 - (x / rx) ** 2)));
        if (y < 0 || y > rim + depth) continue;
        const edge = y === rim + depth || Math.abs(x) === rx;
        ctx.fillStyle = edge ? "#000" : colorAt(x, rim);
        ctx.fillRect(x + rx, y + ry, 1, 1);
        if (!edge) {
          ctx.fillStyle = "rgba(0,0,0,.4)";
          ctx.fillRect(x + rx, y + ry, 1, 1);
        }
        continue;
      }
      const edge = !inside(x - 1, y) || !inside(x + 1, y) || !inside(x, y - 1) || !inside(x, y + 1);
      ctx.fillStyle = edge ? "#000" : colorAt(x, y);
      ctx.fillRect(x + rx, y + ry, 1, 1);
    }
  }
  return canvas;
}

export function dllProperties(dll) {
  const general = h(
    "div.sheet-page",
    null,
    heading("dll", dll.name),
    rule(),
    facts(
      ["Category", dll.category],
      ["Covers", dll.notes],
      ["Runs on", dll.wasmOnly ? "WASI only" : "Linux, macOS and WASI"],
      ["Standalone", dll.standalone ? external(BLOB + dll.standalone, dll.standalone) : "No"],
      null,
      ["Module", external(BLOB + dll.module, dll.module)],
      ["Document", external(`${BLOB}docs/dlls/${dll.stem}.md`, `docs/dlls/${dll.stem}.md`)],
    ),
    dll.comVtables && h("p.callout", null, ...comNote(dll)),
  );
  const { list, holder } = tabs(dll.name, [
    ["General", general],
    ["Coverage", h("div.sheet-page", null, ...chart(dll.counts))],
  ]);
  sheet({
    id: "dll-properties",
    title: `${dll.name} properties`,
    icon: "dll",
    body: h("div.tabbed", null, list, holder),
    buttons: [h("button.win2k-button.btn", { text: "Find...", onclick: () => openFind({ dll: dll.stem }) })],
  });
}

export function totalProperties() {
  const t = data.totals;
  const wasi = data.dlls.filter((d) => d.wasmOnly).map((d) => d.stem);
  sheet({
    id: "dll-properties",
    title: `${ROOT} properties`,
    icon: "computer",
    body: [
      heading("computer", plural(t.dlls, "embedded DLL")),
      rule(),
      h("p", {
        text: `${t.dlls - wasi.length} of them are in every build, ${wasi.join(", ")} in the WASI build only. ${t.standalone} also build as standalone DLLs.`,
      }),
      ...chart({ ...t, total: t.exports }),
    ],
  });
}

/** Finds an export for a link like #dll/kernel32/CreateFileA. */
export const functionNamed = (stem, name) => functions.find((f) => f.dll.stem === stem && f.name === name);
