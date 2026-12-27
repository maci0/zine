/* The Welcome wizard and the Help window, whose text is in index.html, and the About box. */
import { pickFiles, start } from "./files.js";
import { hasInput } from "./guest.js";
import { PROGRAMS, programById } from "./programs.js";
import { accessLabel, BLOB, byId, external, glyph, h, icon32, image, prefs, REPO, tabs, tool } from "./ui.js";
import { adoptWindow, createWindow, findWindow, isSmall } from "./wm.js";

/* --- Welcome --- */

const PLATFORMS = [
  { id: "linux-x86_64", label: "Linux, 64-bit (x86_64)", file: "linux-x86_64-static", check: "sha256sum" },
  { id: "linux-x86", label: "Linux, 32-bit (x86)", file: "linux-x86-static", check: "sha256sum" },
  { id: "linux-aarch64", label: "Linux, 64-bit (aarch64)", file: "linux-aarch64-static", check: "sha256sum" },
  { id: "macos-aarch64", label: "macOS, Apple silicon", file: "macos-aarch64-static", check: "shasum -a 256" },
  { id: "macos-x86_64", label: "macOS, Intel", file: "macos-x86_64-static", check: "shasum -a 256" },
];

const version = () => byId("version-badge").textContent.replace(/^v/, "");
const archive = (platform) => `zine-${version()}-${platform.file}.tar.gz`;
const archiveUrl = (platform) => `${REPO}/releases/download/v${version()}/${archive(platform)}`;

/* A guess from what the browser says; the visitor can pick another. */
function guessPlatform() {
  const agent = navigator.userAgent;
  if (/Mac/.test(agent)) return "macos-aarch64";
  if (/aarch64|arm64/i.test(agent)) return "linux-aarch64";
  return /i686|i386/.test(agent) ? "linux-x86" : "linux-x86_64";
}

let welcome = null;

/** Opens the wizard at the page `name`: start, programs, download or finish. */
export function openWelcome(name = "start", from?: any) {
  welcome ??= buildWelcome();
  welcome.show(name);
  welcome.win.open(from);
  return welcome.win;
}

function buildWelcome() {
  const el = byId("win-welcome");
  const pages = [...el.querySelectorAll(".wizard-page")];
  const names = pages.map((page) => page.dataset.page);
  const back = byId("wizard-back");
  const next = byId("wizard-next");
  const close = byId("wizard-close");
  const again = byId("wizard-startup");
  let at = 0;

  const win = adoptWindow(el, {
    id: "welcome",
    title: "Welcome to Zine",
    icon: "zine",
    width: 640,
    minWidth: 612,
    resizable: true,
    place: (box, w, height) => composed(box, w, height).welcome,
    focus: () => pages[at].querySelector("h1, h2"),
  });

  function show(name) {
    at = Math.max(0, names.indexOf(name));
    pages.forEach((page, i) => {
      page.hidden = i !== at;
    });
    back.disabled = at === 0;
    const last = at === pages.length - 1;
    next.replaceChildren(h("span", null, ...accessLabel(last ? "&Finish" : "&Next >")));
    close.disabled = last;
    if (name === "download") drawCommands();
    if (isSmall()) pages[at].scrollTop = 0;
  }
  function move(step) {
    if (at + step >= pages.length) {
      win.close();
      return;
    }
    show(names[at + step]);
    pages[at].querySelector("h1, h2").focus({ preventScroll: true });
  }
  back.addEventListener("click", () => move(-1));
  next.addEventListener("click", () => move(1));
  close.addEventListener("click", () => win.close());
  again.checked = prefs.get("welcome", "1") === "1";
  again.addEventListener("change", () => prefs.set("welcome", again.checked ? "1" : "0"));
  el.addEventListener("keydown", (ev) => {
    if (ev.key === "Escape") win.close();
  });

  el.addEventListener("click", (ev) => {
    const run = ev.target.closest("[data-run]");
    if (run) start(programById(run.dataset.run), run.getBoundingClientRect());
    const page = ev.target.closest("[data-goto]");
    if (page) show(page.dataset.goto);
  });

  byId("choices").append(
    ...PROGRAMS.map((p) =>
      h(
        "button.choice",
        { "data-run": p.id },
        image(icon32(p.icon), 32),
        h("strong", { text: p.label }),
        h("span.blurb", { text: p.blurb }),
      ),
    ),
  );
  byId("wizard-add").addEventListener("click", pickFiles);

  /* Downloads: a file of the current release per platform. */
  const radios = byId("download-choices");
  const commands = byId("download-commands");
  const link = byId("download-link");
  commands.tabIndex = 0;
  const guess = guessPlatform();
  for (const p of PLATFORMS) {
    const input = h("input", {
      type: "radio",
      name: "platform",
      value: p.id,
      checked: p.id === guess,
      onchange: drawCommands,
    });
    radios.append(h("label.check", null, input, h("span", { text: p.label })));
  }
  function drawCommands() {
    const chosen = PLATFORMS.find((p) => p.id === radios.querySelector(":checked").value);
    const file = archive(chosen);
    commands.textContent = `${chosen.check} --check --ignore-missing SHA256SUMS &&\n  tar -xzf ${file} &&\n  ./${file.replace(".tar.gz", "")}/bin/zine --version`;
    link.href = archiveUrl(chosen);
  }
  byId("download-copy").addEventListener("click", (ev) => {
    navigator.clipboard?.writeText(commands.textContent).then(
      () => {
        ev.target.textContent = "Copied";
        setTimeout(() => {
          ev.target.textContent = "Copy";
        }, 1500);
      },
      () => getSelection().selectAllChildren(commands),
    );
  });
  drawCommands();
  show("start");
  return { win, show, drawCommands };
}

/**
 * Where the first windows go: the wizard beside a running program, both a
 * little above the middle, or stacked where there is no room for a pair.
 */
export function composed(box, w = 640, height = 440, guest = { w: 336, h: 478 }) {
  const icons = box.w > 900 ? 156 : 84;
  const gap = 20;
  const room = box.w - icons;
  const left = icons + Math.max(0, (room - w - gap - guest.w) / 2);
  const top = Math.max(0, (box.h - Math.max(height, guest.h)) * 0.4);
  if (room >= w + guest.w + gap) {
    return { welcome: { x: left, y: top }, guest: { x: left + w + gap, y: top + 32 } };
  }
  return {
    welcome: { x: Math.min(icons, Math.max(0, box.w - w)), y: Math.min(24, Math.max(0, box.h - height)) },
    guest: { x: box.w - guest.w - 12, y: box.h - guest.h - 12 },
  };
}

/** The archives belong to a release, whose number app.js reads from the data. */
export function refreshDownloads() {
  welcome?.drawCommands();
  for (const a of byId("win-welcome").querySelectorAll("[data-download]")) {
    a.href = archiveUrl(PLATFORMS.find((p) => p.id === a.dataset.download));
  }
}

/* --- Help --- */

let help = null;

/** Opens Help at the topic with the id `id`. */
export function openHelp(id = "start", from?: any) {
  help ??= buildHelp();
  help.win.open(from);
  help.go(id);
  return help.win;
}

function buildHelp() {
  const el = byId("win-help");
  const topics = [...el.querySelectorAll(".topic")];
  const pane = byId("topics");
  pane.tabIndex = 0;
  const past = [];
  const ahead = [];
  let now = null;

  /* Contents: the topics below their books. */
  const tree = h("div.tree", { role: "tree", "aria-label": "Contents" });
  const books = [];
  for (const topic of topics) {
    const { book } = topic.dataset;
    let entry = books.find((b) => b.name === book);
    if (!entry) {
      entry = { name: book, topics: [], open: true };
      books.push(entry);
    }
    entry.topics.push(topic);
  }
  const titleOf = (topic) => topic.dataset.title ?? topic.querySelector("h2").textContent;

  function drawTree() {
    const hadFocus = tree.contains(document.activeElement) ? (document.activeElement as any).key : null;
    const rows = [];
    const row = (depth, text, icon, key, props) => {
      const item = h(
        "div.tree-row.plain",
        { role: "treeitem", "aria-level": depth + 1, tabindex: -1, style: `--depth:${depth}`, ...props },
        image(icon),
        h("span.tree-label", { text }),
      );
      item.key = key;
      rows.push(item);
    };
    for (const book of books) {
      row(0, book.name, book.open ? "site/icons/book-16.svg" : "site/icons/help-16.svg", book, {
        "aria-expanded": String(book.open),
      });
      if (book.open)
        for (const topic of book.topics)
          row(1, titleOf(topic), "site/icons/document-16.svg", topic, { "aria-selected": String(topic === now) });
    }
    tree.replaceChildren(...rows);
    const stop = rows.find((r) => r.key === (hadFocus ?? now)) ?? rows[0];
    stop.tabIndex = 0;
    if (hadFocus) stop.focus({ preventScroll: true });
  }
  const pick = (item) => {
    if (item.key instanceof Element) visit(item.key.id);
    else {
      item.key.open = !item.key.open;
      drawTree();
    }
  };
  tree.addEventListener("click", (ev) => {
    const item = ev.target.closest(".tree-row");
    if (!item) return;
    item.focus({ preventScroll: true });
    pick(item);
    if (isSmall() && item.key instanceof Element) showSide(false);
  });
  tree.addEventListener("keydown", (ev) => {
    const rows = [...tree.children];
    const at = rows.indexOf(ev.target);
    if (at < 0) return;
    const { key } = rows[at];
    let next = { ArrowDown: at + 1, ArrowUp: at - 1, Home: 0, End: rows.length - 1 }[ev.key];
    if (ev.key === "Enter" || ev.key === " ") pick(rows[at]);
    else if (ev.key === "ArrowRight" && key.open === false) pick(rows[at]);
    else if (ev.key === "ArrowRight" && key.open) next = at + 1;
    else if (ev.key === "ArrowLeft" && key.open) pick(rows[at]);
    else if (ev.key === "ArrowLeft") next = rows.findLastIndex((r, i) => i < at && !(r.key instanceof Element));
    else if (next === undefined) return;
    ev.preventDefault();
    if (next >= 0 && next < rows.length) tree.children[next].focus();
  });

  /* Index and Search. */
  const words = topics
    .flatMap((t) => (t.dataset.keys ?? "").split(",").map((word) => [word.trim(), t.id]))
    .filter(([word]) => word)
    .sort((a, b) => a[0].localeCompare(b[0]));
  const indexList = h("div.index-list");
  const indexField = h("input.win2k-edit.field", {
    type: "text",
    id: "help-index",
    autocomplete: "off",
    spellcheck: "false",
  });
  const wordButton = ([word, id]) => h("button.entry", { text: word, tabindex: -1, onclick: () => visit(id) });
  indexList.append(...words.map(wordButton));
  indexField.addEventListener("input", () => {
    const hit = words.findIndex(([word]) => word.toLowerCase().startsWith(indexField.value.trim().toLowerCase()));
    indexList.children[hit]?.scrollIntoView({ block: "nearest" });
    for (const [i, el] of [...indexList.children].entries())
      el.classList.toggle("hit", i === hit && indexField.value !== "");
  });
  const hits = h("div.hits");
  const searchField = h("input.win2k-edit.field", {
    type: "search",
    id: "help-search",
    autocomplete: "off",
    spellcheck: "false",
  });
  const search = () => {
    const q = searchField.value.trim().toLowerCase();
    const found = q ? topics.filter((t) => t.textContent.toLowerCase().includes(q)) : [];
    hits.replaceChildren(
      ...found.map((t) => h("button.entry", { text: titleOf(t), tabindex: -1, onclick: () => visit(t.id) })),
    );
    if (q && !found.length) hits.append(h("p.lv-empty", { text: "No topic contains that." }));
  };
  searchField.addEventListener("input", search);
  for (const [field, list] of [
    [indexField, indexList],
    [searchField, hits],
  ]) {
    field.addEventListener("keydown", (ev) => {
      if (ev.key === "ArrowDown") (list.querySelector(".hit") ?? list.querySelector("button"))?.focus();
      else if (ev.key === "Enter") (list.querySelector(".hit") ?? list.querySelector("button"))?.click();
      else return;
      ev.preventDefault();
    });
    list.addEventListener("keydown", (ev) => {
      const to = { ArrowDown: "nextElementSibling", ArrowUp: "previousElementSibling" }[ev.key];
      if (!to) return;
      ev.preventDefault();
      (document.activeElement[to] ?? (ev.key === "ArrowUp" ? field : null))?.focus();
    });
  }
  const column = (id, label, field, list) =>
    h(
      "div.sheet-page",
      null,
      h("label", { for: id, text: label }),
      field,
      h("div.win2k-sunken.sunken", { style: "flex:1" }, list),
    );
  const side = tabs("Help", [
    ["Contents", h("div.sheet-page", null, h("div.win2k-sunken.sunken", { style: "flex:1" }, tree))],
    ["Index", column("help-index", "Type the keyword to find:", indexField, indexList)],
    ["Search", column("help-search", "Type the word to look for:", searchField, hits)],
  ]);
  const sidePane = h("div.pane.help-side", null, side.list, side.holder);
  byId("help-panes").prepend(sidePane);

  function showSide(on) {
    sidePane.hidden = !on;
    hide.lastChild.textContent = on ? "Hide" : "Show";
    hide.setAttribute("aria-label", on ? "Hide" : "Show");
  }
  const hide = tool({ glyph: glyph("pane"), text: "Hide", tip: "Hide", onclick: () => showSide(sidePane.hidden) });
  const back = tool({ glyph: glyph("back"), text: "Back", tip: "Back", onclick: () => step(past, ahead) });
  const forward = tool({ glyph: glyph("forward"), text: "Forward", tip: "Forward", onclick: () => step(ahead, past) });
  byId("help-tools").append(
    hide,
    back,
    forward,
    tool({ glyph: glyph("home"), text: "Home", tip: "Home", onclick: () => visit("start") }),
    tool({ glyph: glyph("print"), text: "Print", tip: "Print", onclick: () => window.print() }),
  );

  function step(from, to) {
    if (!from.length) return;
    to.push(now.id);
    show(from.pop());
  }
  function visit(id) {
    if (now && now.id !== id) {
      past.push(now.id);
      ahead.length = 0;
    }
    show(id);
  }
  function show(id) {
    now = topics.find((t) => t.id === id) ?? topics[0];
    for (const topic of topics) topic.hidden = topic !== now;
    pane.scrollTop = 0;
    pane.scrollLeft = 0;
    back.disabled = !past.length;
    forward.disabled = !ahead.length;
    drawTree();
    if (location.hash !== `#${now.id}`) history.replaceState(null, "", `#${now.id}`);
  }

  const win = adoptWindow(el, {
    id: "help",
    title: "Zine Help",
    icon: "help",
    width: 1116,
    height: 700,
    minWidth: 320,
    minHeight: 220,
    focus: () =>
      tree.querySelector('[tabindex="0"]')?.getClientRects().length ? tree.querySelector('[tabindex="0"]') : pane,
    place: (box, w, height) => ({ x: (box.w - w) * 0.7, y: (box.h - height) * 0.3 }),
  });
  if (isSmall() || innerWidth < 760) showSide(false);
  return { win, go: visit };
}

/* --- About --- */

export function openAbout() {
  const version = byId("version-badge").textContent;
  const win =
    findWindow("about") ??
    createWindow({
      id: "about",
      title: "About Zine",
      icon: "zine",
      dialog: true,
      width: 421,
      focus: () => win.el.querySelector(".btn"),
      body: [
        h("img.about-banner", { src: "site/art/about-banner.svg", alt: "", width: 413, height: 77 }),
        h(
          "div.about",
          null,
          image(icon32("zine"), 32),
          h(
            "div",
            null,
            h("p", { text: `Zine ${version}` }),
            h("p", { text: "Runs Win98 and Win2K programs without Windows or Wine." }),
            h(
              "p",
              null,
              "Copyright (c) 2026 Marcel W. Wysocki and Zine contributors. ",
              external(`${BLOB}LICENSE`, "MIT License"),
              ".",
            ),
            h("p", null, "The demo programs have ", h("a", { href: "#credits", text: "their own licenses" }), "."),
            h("hr.win2k-etched.etched"),
            h("p", {
              text: `This page uses WebAssembly, Web Workers and ${hasInput() ? "shared memory" : "no shared memory"}. It is not affiliated with Microsoft.`,
            }),
            h(
              "div.win2k-buttons.dialog-buttons",
              null,
              h("button.win2k-button.win2k-default.btn.default", { text: "OK", onclick: () => win.close() }),
            ),
          ),
        ),
      ],
    });
  win.open();
}
