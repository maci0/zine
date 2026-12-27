/*
 * Files the visitor adds: they stay in this page, as C:\ of the programs. A
 * deleted file waits in the bin until that is emptied.
 */

import { openEditor } from "./editor.js";
import { launch, settings } from "./guest.js";
import { menuBar, openMenu } from "./menu.js";
import { programForFile } from "./programs.js";
import { button, checkbox, clamp, cssUrl, fileSize, h, icon16, icon32, plural } from "./ui.js";
import { unzip } from "./unzip.js";
import { createWindow, findWindow, messageBox } from "./wm.js";

const PE_I386 = 0x14c;

export const files: any = new Map(); // guest path to bytes
export const bin: any = new Map();
files.forGuest = () => Object.fromEntries(files);
const argumentsOf = new Map(); // guest path to what was typed as its arguments

/** Fires "change" when a file is added, deleted or restored. */
export const fileEvents = new EventTarget();
const changed = () => fileEvents.dispatchEvent(new Event("change"));
const shortName = (path) => path.slice(path.lastIndexOf("/") + 1);
const dosName = (path) => `C:\\${path.replace("/drive_c/", "").replaceAll("/", "\\")}`;
const total = (map) => [...map.values()].reduce((sum, bytes) => sum + bytes.length, 0);

const picker = h("input", { type: "file", multiple: true, hidden: true, "aria-label": "Files to add" });
picker.addEventListener("change", async () => {
  await addFiles([...picker.files]);
  picker.value = "";
});
document.body.append(picker);
export const pickFiles = () => picker.click();

/** Adds files of the visitor; a ZIP archive is unpacked. */
export async function addFiles(list, { open = true } = {}) {
  if (!list.length) return [];
  const added = [];
  const problems = [];
  for (const file of list) {
    try {
      const bytes = new Uint8Array(await file.arrayBuffer());
      if (/\.zip$/i.test(file.name)) {
        for (const [member, data] of await unzip(bytes)) {
          const path = `/drive_c/${member}`;
          files.set(path, data);
          added.push(path);
        }
      } else {
        const path = `/drive_c/${file.name}`;
        files.set(path, bytes);
        added.push(path);
      }
    } catch (err) {
      problems.push(`${file.name}: ${err?.message ?? err}`);
    }
  }
  changed();
  if (open) openFiles();
  if (problems.length)
    messageBox({ title: "Add files", icon: "warning", text: problems.join("\n"), owner: findWindow("files") });
  return added;
}

export function removeFile(path) {
  if (!files.has(path)) return;
  bin.set(path, files.get(path));
  files.delete(path);
  changed();
}

function restoreFile(path) {
  files.set(path, bin.get(path));
  bin.delete(path);
  changed();
}

export async function emptyBin() {
  if (!bin.size) return;
  const answer = await messageBox({
    title: "Empty bin",
    icon: "warning",
    text: `Delete ${plural(bin.size, "file")} from this page for good?`,
    buttons: ["Yes", "No"],
    owner: findWindow("bin"),
  });
  if (answer !== "Yes") return;
  bin.clear();
  changed();
}

/* The machine type of a PE file, or 0 for anything else. */
function peMachine(bytes) {
  if (bytes.length < 64 || bytes[0] !== 0x4d || bytes[1] !== 0x5a) return 0;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const at = view.getUint32(60, true);
  return at + 6 <= bytes.length && view.getUint32(at, true) === 0x4550 ? view.getUint16(at + 4, true) : 0;
}

export function runFile(path: string, from?: any) {
  const program = programForFile(path);
  if (!program) {
    showFile(path);
    return;
  }
  if (program.icon === "exe" && peMachine(files.get(path)) !== PE_I386) {
    messageBox({
      title: program.label,
      icon: "stop",
      text: `${program.label} is not a 32-bit x86 Windows program. Zine runs no 16-bit, 64-bit or ARM programs.`,
    });
    return;
  }
  const args = (argumentsOf.get(path) ?? "").trim().split(/\s+/).filter(Boolean);
  launch(program, { files: files.forGuest(), args, from });
}

function showFile(path) {
  const bytes = files.get(path);
  const text = new TextDecoder().decode(bytes.subarray(0, 4096));
  const binary = text.includes("\0") || text.includes("\ufffd");
  messageBox({
    title: shortName(path),
    icon: "document",
    text: binary
      ? `${dosName(path)} is ${fileSize(bytes.length)} of data. Programs you run can open it.`
      : text || "The file is empty.",
    owner: findWindow("files"),
  });
}

/** What double click, Enter or a tap does with a program of the desktop. */
export function start(program: any, from?: any) {
  if (program.user) runFile(program.path, from);
  else if (program.sources) openEditor(program, true, from);
  else launch(program, { from });
}

/* --- Folder windows: C:\ and the bin --- */

function folderWindow({ id, title, icon, map, side, actions, empty }) {
  const list = h("div.files", { role: "listbox", "aria-label": title, tabindex: 0 });
  const count = h("span");
  const size = h("span");
  let selected = null;

  function render() {
    const paths = [...map.keys()].sort();
    if (!paths.includes(selected)) selected = null;
    list.replaceChildren(...paths.map(item));
    if (!paths.length) list.append(h("p.lv-empty", { text: empty }));
    count.textContent = plural(paths.length, "object");
    size.textContent = fileSize(total(map));
    side.update(selected);
  }
  function item(path) {
    const program = programForFile(path);
    const el = h("div.icon", {
      role: "option",
      id: `${id}-${path}`,
      "aria-selected": String(path === selected),
      "data-tooltip": `${dosName(path)}\n${fileSize(map.get(path).length)}`,
    });
    el.style.setProperty("--icon", cssUrl(icon32(program?.icon ?? "document")));
    el.append(h("span.icon-img"), h("span.icon-label", { text: shortName(path) }));
    el.path = path;
    return el;
  }
  function choose(path) {
    selected = path;
    for (const el of list.children) {
      const on = el.path === path && path !== null;
      el.setAttribute("aria-selected", String(on));
      if (on) {
        list.setAttribute("aria-activedescendant", el.id);
        el.scrollIntoView({ block: "nearest" });
      }
    }
    side.update(selected);
  }
  const menu = (at) => openMenu(actions(selected), { ...at, label: title, back: list });

  let touch = false;
  list.addEventListener("pointerdown", (ev) => {
    touch = ev.pointerType !== "mouse";
    choose(ev.target.closest(".icon")?.path ?? null);
  });
  const run = () =>
    selected &&
    actions(selected)
      .find((a) => a?.bold)
      ?.run();
  list.addEventListener("click", (ev) => touch && ev.target.closest(".icon") && run());
  list.addEventListener("dblclick", (ev) => !touch && ev.target.closest(".icon") && run());
  list.addEventListener("contextmenu", (ev) => {
    ev.preventDefault();
    const box = list.querySelector('[aria-selected="true"]')?.getBoundingClientRect() ?? list.getBoundingClientRect();
    menu(ev.button === 2 ? { x: ev.clientX, y: ev.clientY } : { x: box.left + 20, y: box.top + 40 });
  });
  list.addEventListener("keydown", (ev) => {
    const paths = [...map.keys()].sort();
    const across = Math.max(1, Math.floor((list.clientWidth - 8) / 75));
    const step = { ArrowRight: 1, ArrowLeft: -1, ArrowDown: across, ArrowUp: -across }[ev.key];
    if (step && paths.length) choose(paths[clamp(paths.indexOf(selected) + step, 0, paths.length - 1)]);
    else if (ev.key === "Enter") run();
    else if (ev.key === "Delete" && selected)
      actions(selected)
        .find((a) => a?.key === "Del")
        ?.run();
    else return;
    ev.preventDefault();
  });
  fileEvents.addEventListener("change", render);

  const win = createWindow({
    id,
    title,
    icon,
    width: 520,
    height: 340,
    minWidth: 300,
    minHeight: 180,
    keep: true,
    focus: () => list,
    body: [
      menuBar(
        [
          { label: "&File", items: () => [...actions(selected), null, { label: "&Close", run: () => win.close() }] },
          {
            label: "&Help",
            items: () => [
              { label: "&Running your own programs", href: "#programs" },
              null,
              { label: "&About Zine", href: "#about" },
            ],
          },
        ],
        title,
      ),
      h("div.win2k-sunken.sunken.folder", { style: "flex:1" }, side.el, list),
      h("div.win2k-statusbar.status", null, count, size),
    ],
  });
  render();
  return win;
}

export function openFiles(from?: any) {
  const win = findWindow("files") ?? filesWindow();
  return win.open(from);
}

function filesWindow() {
  const args = h("input.win2k-edit.field", { type: "text", id: "file-args", autocomplete: "off", spellcheck: "false" });
  const about = h(
    "div",
    { hidden: true },
    h("p", { id: "file-about" }),
    h("label", { for: "file-args", text: "Arguments:" }),
    args,
  );
  let path = null;
  args.addEventListener("input", () => argumentsOf.set(path, args.value));
  args.addEventListener("keydown", (ev) => {
    if (ev.key !== "Enter") return;
    ev.preventDefault();
    runFile(path);
  });
  const trace = checkbox("Log Win32 calls (ZINE_TRACE=1)", settings.trace, (on) => {
    settings.trace = on;
  });
  const side = {
    el: h(
      "div.web-view",
      null,
      h("h2", { text: "Your files" }),
      h("hr"),
      h("p", null, button("Add files...", pickFiles)),
      about,
      h("p", { text: "Add or drop .exe, .dll, .gb or .zip files. They stay in this page; nothing is uploaded." }),
      h("p", null, trace),
    ),
    update(selected) {
      path = selected;
      const program = selected && programForFile(selected);
      about.hidden = !program;
      if (!program) return;
      about.querySelector("#file-about").textContent =
        `${shortName(selected)}, ${fileSize(files.get(selected).length)}`;
      args.value = argumentsOf.get(selected) ?? "";
    },
  };
  return folderWindow({
    id: "files",
    title: "My programs (C:)",
    icon: "folder-open",
    map: files,
    side,
    empty: "No files of yours in C:\\ yet.",
    actions: (selected) => [
      ...(selected
        ? [
            { label: programForFile(selected) ? "&Run" : "&Open", bold: true, run: () => runFile(selected) },
            { label: "&Delete", key: "Del", run: () => removeFile(selected) },
            null,
          ]
        : []),
      { label: "&Add files...", icon: icon16("upload"), run: pickFiles },
      { label: "Delete a&ll", disabled: !files.size, run: () => [...files.keys()].forEach(removeFile) },
    ],
  });
}

export function openBin(from?: any) {
  const win = findWindow("bin") ?? binWindow();
  return win.open(from);
}

function binWindow() {
  const empty = button("Empty bin", emptyBin);
  const side = {
    el: h(
      "div.web-view",
      null,
      h("h2", { text: "Recycle bin" }),
      h("hr"),
      h("p", { text: "Files you deleted from C:\\. Double-click one to put it back." }),
      h("p", null, empty),
    ),
    update() {
      empty.disabled = !bin.size;
    },
  };
  return folderWindow({
    id: "bin",
    title: "Recycle bin",
    icon: "bin",
    map: bin,
    side,
    empty: "The bin is empty.",
    actions: (selected) => [
      ...(selected ? [{ label: "&Restore", bold: true, run: () => restoreFile(selected) }, null] : []),
      { label: "&Empty bin", disabled: !bin.size, run: emptyBin },
    ],
  });
}
