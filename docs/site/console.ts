/*
 * The Command Prompt: the output of every program, and a prompt that starts
 * programs by name.
 */

import { openEditor } from "./editor.js";
import { files, removeFile } from "./files.js";
import { guests, launch, settings } from "./guest.js";
import { openAbout } from "./help.js";
import { closeMenus } from "./menu.js";
import { PROGRAMS, programById, programForFile } from "./programs.js";
import { h, plural } from "./ui.js";
import { createWindow, findWindow } from "./wm.js";

const MAX_PIECES = 4000;
const HISTORY = 50;

const output = h("pre", { role: "log", "aria-label": "Program output" });
const input = h("input.prompt", {
  type: "text",
  "aria-label": "Command",
  autocomplete: "off",
  autocapitalize: "off",
  spellcheck: "false",
  enterkeyhint: "go",
});
const line = h("div.console-line", null, h("span", { text: "C:\\>" }), input);
const pane = h("div.console", null, output, line);
const past = [];
let recall = 0;
let queue = [];

/** Appends text; `kind` is "err", "meta" or null for plain output. */
export function print(text: string, kind?: string) {
  const last = queue.at(-1);
  if (last && last.kind === kind) last.text += text;
  else queue.push({ text, kind });
  // One layout per frame is enough for a program that prints a line at a time.
  if (queue.length === 1 && last === undefined) requestAnimationFrame(flush);
}

function flush() {
  const pieces = queue;
  queue = [];
  output.append(...pieces.map(({ text, kind }) => (kind ? h(`span.${kind}`, { text }) : text)));
  while (output.childNodes.length > MAX_PIECES) output.firstChild.remove();
  pane.scrollTop = pane.scrollHeight;
}

export function openConsole(from?: any) {
  const win =
    findWindow("console") ??
    createWindow({
      id: "console",
      title: "Command Prompt",
      icon: "console",
      width: 560,
      height: 340,
      minWidth: 240,
      minHeight: 120,
      keep: true,
      place: (box, w, height) => ({ x: (box.w - w) * 0.72, y: (box.h - height) * 0.78 }),
      focus: () => input,
      body: h("div.win2k-sunken.sunken", { style: "flex:1" }, pane),
    });
  return win.open(from);
}

/** Whether the output is on the screen, so that a failure needs no new window. */
export function inView() {
  const win = findWindow("console");
  return Boolean(win?.isOpen && !win.isMin);
}

/* The prompt waits for programs without a window, as a real one does. */
const waiting = () => [...guests].some((g) => !g.program.window && !g.win);
export function busy() {
  line.hidden = waiting();
}
export function promptAgain() {
  if (line.hidden === waiting()) return;
  busy();
  requestAnimationFrame(() => {
    pane.scrollTop = pane.scrollHeight;
    if (findWindow("console")?.isActive) input.focus();
  });
}

const say = (text) => print(`${text}\n`, null);

function directory() {
  const rows = [
    ...PROGRAMS.map((p) => `${(`${p.id}.exe`).padEnd(24)}${p.label}`),
    ...[...files.keys()]
      .sort()
      .map(
        (path) =>
          `${path.replace("/drive_c/", "").replaceAll("/", "\\").padEnd(24)}${files.get(path).length.toLocaleString("en-US")} bytes`,
      ),
  ];
  say(` Directory of C:\\\n\n${rows.map((r) => `  ${r}`).join("\n")}\n`);
  say(`  ${plural(rows.length, "file")}`);
}

const COMMANDS = {
  help: () =>
    say(
      "  dir            list programs and files\n  <program>      run it; arguments follow the name\n  type <file>    print a file\n  del <file>     move a file of yours to the bin\n  trace on|off   log every Win32 call (ZINE_TRACE=1)\n  zine --version print the version of the emulator\n  cls            clear the screen\n  exit           close this window",
    ),
  dir: directory,
  ls: directory,
  cls: () => output.replaceChildren(),
  ver: () => runVersion(),
  exit: () => findWindow("console").close(),
  type(name) {
    const bytes = files.get(ownPath(name));
    if (bytes) say(new TextDecoder().decode(bytes.subarray(0, 65536)));
    else say("The system cannot find the file specified.");
  },
  del(name) {
    const path = ownPath(name);
    if (files.has(path)) removeFile(path);
    else say(`Could Not Find C:\\${name}`);
  },
  trace(value) {
    if (value === "on" || value === "off") settings.trace = value === "on";
    say(`ZINE_TRACE is ${settings.trace ? "1" : "not set"} for programs started from now on.`);
  },
};

function ownPath(name) {
  const wanted = `/drive_c/${name.replace(/^c:\\/i, "").replaceAll("\\", "/")}`;
  return [...files.keys()].find((p) => p.toLowerCase() === wanted.toLowerCase()) ?? wanted;
}

export const runVersion = () =>
  launch({ id: "version", label: "zine --version", icon: "zine", host: true, args: ["--version"] });

/** Runs what was typed at a prompt or in the Run box; says so when it is unknown. */
export function runLine(text) {
  const [name = "", ...args] =
    text
      .trim()
      .match(/"[^"]*"|\S+/g)
      ?.map((w) => w.replaceAll('"', "")) ?? [];
  const word = name.toLowerCase();
  if (!word) return true;
  if (word === "zine" && (args.length === 0 || args[0] === "--version")) runVersion();
  else if (word === "winver") openAbout();
  else {
    const program = programById(word.replace(/\.(exe|gb)$/, "")) ?? programForFile(ownPath(name));
    if (!program || (program.user && !files.has(program.path))) return false;
    if (program.sources) openEditor(program, true);
    else launch(program, { files: program.user ? files.forGuest() : {}, args });
  }
  return true;
}

input.addEventListener("keydown", (ev) => {
  if (ev.key === "Enter") {
    const text = input.value;
    input.value = "";
    ev.preventDefault();
    if (text.trim()) {
      past.push(text);
      if (past.length > HISTORY) past.shift();
    }
    recall = past.length;
    const [name = "", ...rest] = text.trim().split(/\s+/);
    const command = COMMANDS[name.toLowerCase()];
    if (command) {
      print(`C:\\>${text}\n`, null);
      command(rest.join(" "));
    } else if (!runLine(text)) {
      print(`C:\\>${text}\n`, null);
      say(`'${name}' is not recognized as a program here. Type help or dir.`);
    } else if (!name) print("C:\\>\n", null);
  } else if (ev.key === "ArrowUp" || ev.key === "ArrowDown") {
    recall = Math.max(0, Math.min(past.length, recall + (ev.key === "ArrowUp" ? -1 : 1)));
    input.value = past[recall] ?? "";
    ev.preventDefault();
  }
});
pane.addEventListener("click", () => {
  if (getSelection().isCollapsed) input.focus({ preventScroll: true });
});
pane.addEventListener("pointerdown", () => closeMenus());
