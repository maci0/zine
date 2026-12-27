/* The source editor of the Tiny C Compiler and SQLite. */
import { openConsole } from "./console.js";
import { guests, launch } from "./guest.js";
import { menuBar } from "./menu.js";
import { glyph, h, icon16, select, tool } from "./ui.js";
import { createWindow, findWindow, isSmall } from "./wm.js";

const edited = new Map(); // program and source title to edited text
const keyOf = (program, title) => `${program.id}/${title}`;

/** Opens the editor of `program`; `run` starts the program right away. */
export function openEditor(program: any, run?: any, from?: any) {
  const id = `source-${program.id}`;
  const win = findWindow(id) ?? build(program, id);
  win.open(from);
  if (run) win.run();
  return win;
}

function build(program, id) {
  const titles = Object.keys(program.sources);
  let current = titles[0];
  const text = h("textarea.source", {
    "aria-label": "Source text",
    spellcheck: "false",
    autocomplete: "off",
    autocapitalize: "off",
    wrap: "off",
  });
  const place = h("span", { "aria-hidden": "true" });
  const pick = select(
    titles.map((t) => [t, t]),
    current,
    (title) => show(title),
    { "aria-label": "Sample" },
  );

  function show(title) {
    current = title;
    pick.value = title;
    text.value = edited.get(keyOf(program, title)) ?? program.sources[title];
    text.scrollTop = 0;
    position();
  }
  function reset() {
    edited.delete(keyOf(program, current));
    show(current);
  }
  function position() {
    const before = text.value.slice(0, text.selectionStart);
    place.textContent = `Ln ${before.split("\n").length}, Col ${before.length - before.lastIndexOf("\n")}`;
  }
  function run() {
    for (const guest of [...guests]) if (guest.program === program) guest.end();
    const console = openConsole();
    const files = { [`/drive_c/${program.sourceName}`]: new TextEncoder().encode(text.value) };
    launch(program, { files, place: beside });
    if (!isSmall()) win.activate();
    else console.activate();
  }
  /* The window of a compiled program opens to the right of the editor. */
  const beside = (box) => ({
    x: Math.min(win.el.offsetLeft + win.el.offsetWidth + 8, box.w - 260),
    y: win.el.offsetTop + 24,
  });

  text.addEventListener("input", () => {
    edited.set(keyOf(program, current), text.value);
    position();
  });
  for (const type of ["keyup", "click", "select"]) text.addEventListener(type, position);

  const win = createWindow({
    id,
    title: `${program.sourceName} - ${program.label}`,
    icon: program.icon,
    width: 560,
    height: 430,
    minWidth: 260,
    minHeight: 160,
    keep: true,
    focus: () => text,
    place: (box, w, height) => ({ x: (box.w - w) * 0.3, y: (box.h - height) * 0.25 }),
    body: [
      menuBar(
        [
          {
            label: "&File",
            items: () => [
              ...titles.map((t) => ({ label: t, checked: t === current, radio: true, run: () => show(t) })),
              null,
              { label: "&Reset to the sample", run: reset, disabled: !edited.has(keyOf(program, current)) },
              { label: "&Close", run: () => win.close() },
            ],
          },
          {
            label: "&Edit",
            items: () => [
              { label: "Select &all", key: "Ctrl+A", run: () => text.select() },
              { label: "&Copy all", run: () => navigator.clipboard?.writeText(text.value).catch(() => {}) },
            ],
          },
          {
            label: "&Run",
            items: () => [
              { label: "&Run", key: "Ctrl+Enter", run },
              { label: "&Output", run: () => openConsole() },
            ],
          },
          {
            label: "&Help",
            items: () => [
              { label: "&Credits and licenses", href: "#credits" },
              null,
              { label: "&About Zine", href: "#about" },
            ],
          },
        ],
        program.label,
      ),
      h(
        "div.win2k-toolbar.toolbar",
        null,
        tool({ glyph: icon16("run"), text: "Run", tip: "Run", onclick: run }),
        tool({ glyph: glyph("delete"), text: "Reset", tip: "Reset", onclick: reset }),
        h("span.win2k-separator.tool-sep"),
        pick,
      ),
      h("div.win2k-sunken.sunken", { style: "flex:1" }, text),
      h("div.win2k-statusbar.status", null, h("span", { text: program.note }), place),
    ],
  });
  win.el.addEventListener("keydown", (ev) => {
    if (ev.key === "Enter" && (ev.ctrlKey || ev.metaKey)) {
      ev.preventDefault();
      run();
    }
  });
  win.run = run;
  show(current);
  return win;
}
