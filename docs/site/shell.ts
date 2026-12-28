/* The desktop around the windows: icons, taskbar, Start menu, tray and the system dialogs. */
import { openConsole, runLine, runVersion } from "./console.js";
import { openEditor } from "./editor.js";
import { openExplorer, openFind } from "./explorer.js";
import {
  addFiles,
  bin,
  emptyBin,
  fileEvents,
  files,
  openBin,
  openFiles,
  pickFiles,
  removeFile,
  start,
} from "./files.js";
import { guestEvents, guests, hasInput, inputIcon, reloadForInput, sound } from "./guest.js";
import { openHelp, openWelcome } from "./help.js";
import { closeMenus, menuIsOpen, openMenu } from "./menu.js";
import { desktopFileItem, PROGRAMS, programForFile } from "./programs.js";
import { startSaver } from "./saver.js";
import { openTaskManager } from "./taskmgr.js";
import {
  BLOB,
  byId,
  checkbox,
  coarse,
  cssUrl,
  fileSize,
  glyph,
  h,
  icon16,
  icon32,
  image,
  plural,
  prefs,
  REPO,
  select,
  tabs,
  tool,
} from "./ui.js";
import { calendar } from "./win2kcss/js/calendar.js";
import { combo } from "./win2kcss/js/combo.js";
import { clock as startClock } from "./win2kcss/js/desktop.js";
import { type SaverKind, screenSaver } from "./win2kcss/js/screensaver.js";
import { taskbar as wireTaskbar } from "./win2kcss/js/taskbar.js";
import { volume as wireVolume } from "./win2kcss/js/volume.js";
import { area, createWindow, deactivateAll, events, findWindow, isSmall, messageBox, windows } from "./wm.js";

const CELL = 75;
let pitch = CELL; // the width of a column of icons
const DOCS = [
  ["User guide", "docs/USER_GUIDE.md"],
  ["Architecture", "docs/ARCHITECTURE.md"],
  ["API coverage", "docs/API_COVERAGE.md"],
  ["Implementation status", "docs/STATUS.md"],
  ["Memory layout", "docs/MEMORY_LAYOUT.md"],
  ["Threat model", "docs/THREAT_MODEL.md"],
  ["All documents", "docs/README.md"],
  ["Changelog", "CHANGELOG.md"],
];

/* --- Desktop icons --- */

const layer = byId("icons");
const spots = new Map(); // icon id to the cell it was dragged to
const desktopFiles = new Set<string>(); // non-runnable files explicitly dropped on the desktop
let icons = [];
let order = "";

const SYSTEM = [
  { id: "welcome", label: "Zine", icon: "zine", open: (from) => openWelcome("start", from) },
  { id: "api", label: "Win32 API", icon: "computer", open: (from) => openExplorer({}, from) },
  { id: "files", label: "My programs", icon: "folder", open: (from) => openFiles(from) },
  { id: "architecture", label: "Architecture", icon: "architecture", open: (from) => openHelp("architecture", from) },
  { id: "platforms", label: "Platforms", icon: "platforms", open: (from) => openHelp("platforms", from) },
  { id: "bin", label: "Recycle bin", icon: "bin", open: (from) => openBin(from) },
];

function iconList() {
  const own = [...files.keys()]
    .sort()
    .filter((path) => programForFile(path) || desktopFiles.has(path))
    .map(desktopFileItem);
  const programs = [...PROGRAMS, ...own].map((program) => ({
    id: program.id,
    label: program.label,
    icon: program.icon,
    program,
    open: (from) => start(program, from),
  }));
  const list = [...SYSTEM, ...programs];
  if (order === "name") list.sort((a, b) => a.label.localeCompare(b.label));
  if (order === "type") list.sort((a, b) => a.icon.localeCompare(b.icon) || a.label.localeCompare(b.label));
  return list;
}

function drawIcons() {
  const chosen = new Set(icons.filter((i) => i.el.getAttribute("aria-selected") === "true").map((i) => i.id));
  const focused = icons.find((i) => i.el === document.activeElement)?.id;
  icons = iconList().map((icon) => {
    const el = h(
      "button.icon",
      { role: "option", "aria-selected": String(chosen.has(icon.id)), tabindex: -1 },
      h("span.icon-img"),
      h("span.icon-label", { text: icon.label }),
    );
    el.style.setProperty("--icon", cssUrl(icon32(icon.icon)));
    return { ...icon, el };
  });
  layer.replaceChildren(...icons.map((i) => i.el));
  (icons.find((i) => i.id === focused) ?? icons[0]).el.tabIndex = 0;
  if (focused) icons.find((i) => i.id === focused)?.el.focus();
  placeIcons();
}

/* System icons and programs start in columns of their own; phones fill rows. */
function placeIcons() {
  pitch = isSmall()
    ? Math.max(CELL, Math.floor((area.clientWidth - 8) / Math.floor((area.clientWidth - 8) / 84)))
    : coarse
      ? 92
      : CELL;
  const down = Math.max(1, Math.floor((area.clientHeight - 4) / CELL));
  const across = Math.max(1, Math.floor((area.clientWidth - 8) / pitch));
  const taken = new Set();
  const free = (x, y) => !taken.has(`${x},${y}`);
  const rows = area.clientWidth < 600;
  let n = 0;
  for (const icon of icons) {
    let spot = spots.get(icon.id);
    if (!spot || spot.x >= across || spot.y >= down || !free(spot.x, spot.y)) {
      if (!order && !rows && down > SYSTEM.length && icon.program && n < down) n = down;
      do {
        spot = rows ? { x: n % across, y: Math.floor(n / across) } : { x: Math.floor(n / down), y: n % down };
        n++;
      } while (!free(spot.x, spot.y));
    }
    taken.add(`${spot.x},${spot.y}`);
    icon.spot = spot;
    icon.el.style.left = `${4 + spot.x * pitch + Math.floor((pitch - CELL) / 2)}px`;
    icon.el.style.top = `${4 + spot.y * CELL}px`;
  }
}

const iconAt = (target) => icons.find((i) => i.el === target.closest?.(".icon"));
const isChosen = (icon) => icon.el.getAttribute("aria-selected") === "true";
function choose(list) {
  for (const icon of icons) icon.el.setAttribute("aria-selected", String(list.includes(icon)));
}
function focusIcon(icon) {
  for (const other of icons) other.el.tabIndex = other === icon ? 0 : -1;
  icon.el.focus({ preventScroll: true });
}
const openIcon = (icon) => icon.open(icon.el.querySelector(".icon-img").getBoundingClientRect());

function iconMenu(icon, at) {
  const { program } = icon;
  const own = program?.user;
  openMenu(
    [
      { label: "&Open", bold: true, run: () => openIcon(icon) },
      ...(program?.sources ? [{ label: "&Edit source", run: () => openEditor(program, false) }] : []),
      ...(icon.id === "bin" ? [{ label: "Empty &bin", disabled: !bin.size, run: emptyBin }] : []),
      ...(own ? [null, { label: "&Delete", key: "Del", run: () => removeFile(program.path) }] : []),
      ...(program ? [null, { label: "P&roperties", run: () => programProperties(program) }] : []),
    ],
    { ...at, label: icon.label, back: icon.el },
  );
}

function programProperties(program) {
  const bytes = program.user && files.get(program.path);
  const rows = [
    ...(program.args ? [["Command", h("code", { text: `zine ${program.args.join(" ")}` })]] : []),
    ["Uses", program.user ? `Your file, ${fileSize(bytes.length)}` : program.blurb],
    [
      "Files",
      [
        ...Object.keys(program.assets ?? {}),
        ...(program.zips ?? []),
        ...(program.user ? [program.path.replace("/drive_c/", "C:\\")] : []),
      ].join(", "),
    ],
  ];
  findWindow("program-properties")?.close();
  const win = createWindow({
    id: "program-properties",
    title: `${program.label} properties`,
    icon: program.icon,
    dialog: true,
    width: 360,
    body: h(
      "div.dialog-body",
      null,
      h("div.facts-head", null, image(icon32(program.icon), 32), h("strong", { text: program.label })),
      h("hr.win2k-etched.etched"),
      h("dl.facts", null, ...rows.flatMap(([dt, dd]) => [h("dt", { text: `${dt}:` }), h("dd", null, dd)])),
      h(
        "div.win2k-buttons.dialog-buttons",
        null,
        program.user ? null : h("button.win2k-button.btn", { text: "License", onclick: () => openHelp("credits") }),
        h("button.win2k-button.win2k-default.btn.default", { text: "Close", onclick: () => win.close() }),
      ),
    ),
  });
  win.open();
}

function desktopMenu(at) {
  const arrange = (how) => {
    order = how;
    spots.clear();
    drawIcons();
  };
  openMenu(
    [
      {
        label: "Arrange &icons",
        items: [
          { label: "By &name", checked: order === "name", radio: true, run: () => arrange("name") },
          { label: "By &type", checked: order === "type", radio: true, run: () => arrange("type") },
          { label: "&As delivered", checked: order === "", radio: true, run: () => arrange("") },
        ],
      },
      {
        label: "&Line up icons",
        run: () => {
          spots.clear();
          placeIcons();
        },
      },
      null,
      { label: "&Add files...", icon: icon16("upload"), run: pickFiles },
      { label: "&Command Prompt", icon: icon16("console"), run: () => openConsole() },
      null,
      { label: "P&roperties", run: openDisplay },
    ],
    { ...at, label: "Desktop" },
  );
}

function bindIcons() {
  let touched = false;
  let drag = null;
  let rubber = null;

  area.addEventListener("pointerdown", (ev) => {
    if (ev.target.closest(".window, .outline")) return;
    touched = ev.pointerType !== "mouse";
    deactivateAll();
    const icon = iconAt(ev.target);
    if (icon) {
      if (ev.ctrlKey) icon.el.setAttribute("aria-selected", String(!isChosen(icon)));
      else if (!isChosen(icon)) choose([icon]);
      focusIcon(icon);
      if (ev.button === 0 && !touched) drag = { icon, x: ev.clientX, y: ev.clientY, on: false };
    } else if (ev.button === 0) {
      choose([]);
      const base = area.getBoundingClientRect();
      if (!touched) rubber = { x: ev.clientX - base.left, y: ev.clientY - base.top, el: null };
      icons.find((i) => i.el.tabIndex === 0)?.el.blur();
    }
  });
  addEventListener("pointermove", (ev) => {
    if (drag) {
      const dx = ev.clientX - drag.x;
      const dy = ev.clientY - drag.y;
      if (!drag.on && Math.hypot(dx, dy) < 4) return;
      if (!drag.on) {
        drag.on = true;
        drag.ghosts = icons.filter(isChosen).map((icon) => {
          const ghost = icon.el.cloneNode(true);
          ghost.classList.add("drop-ghost");
          ghost.removeAttribute("role");
          ghost.setAttribute("aria-hidden", "true");
          layer.append(ghost);
          return { icon, ghost, x: icon.el.offsetLeft, y: icon.el.offsetTop };
        });
      }
      for (const g of drag.ghosts) {
        g.ghost.style.left = `${g.x + dx}px`;
        g.ghost.style.top = `${g.y + dy}px`;
      }
    } else if (rubber) {
      const base = area.getBoundingClientRect();
      const x = ev.clientX - base.left;
      const y = ev.clientY - base.top;
      if (!rubber.el) {
        if (Math.hypot(x - rubber.x, y - rubber.y) < 4) return;
        rubber.el = h("div.rubber");
        layer.append(rubber.el);
      }
      const box = {
        left: Math.min(x, rubber.x),
        top: Math.min(y, rubber.y),
        right: Math.max(x, rubber.x),
        bottom: Math.max(y, rubber.y),
      };
      rubber.el.style.cssText = `left:${box.left}px;top:${box.top}px;width:${box.right - box.left}px;height:${box.bottom - box.top}px`;
      choose(
        icons.filter(
          ({ el }) =>
            el.offsetLeft < box.right &&
            el.offsetLeft + CELL > box.left &&
            el.offsetTop < box.bottom &&
            el.offsetTop + 60 > box.top,
        ),
      );
    }
  });
  const drop = (ev) => {
    if (drag?.on) {
      const dx = Math.round((ev.clientX - drag.x) / pitch);
      const dy = Math.round((ev.clientY - drag.y) / CELL);
      const overBin = document
        .elementsFromPoint(ev.clientX, ev.clientY)
        .some((el) => icons.find((i) => i.id === "bin").el.contains(el));
      for (const { icon, ghost } of drag.ghosts) {
        ghost.remove();
        if (overBin && icon.program?.user) removeFile(icon.program.path);
        else {
          const spot = { x: Math.max(0, icon.spot.x + dx), y: Math.max(0, icon.spot.y + dy) };
          const other = icons.find(
            (i) => i !== icon && i.spot.x === spot.x && i.spot.y === spot.y && !drag.ghosts.some((g) => g.icon === i),
          );
          if (!other) spots.set(icon.id, spot);
        }
      }
      // The others keep the cells they are in.
      for (const icon of icons) if (!spots.has(icon.id)) spots.set(icon.id, icon.spot);
      placeIcons();
    }
    drag = null;
    rubber?.el?.remove();
    rubber = null;
  };
  addEventListener("pointerup", drop);
  addEventListener("pointercancel", drop);

  // One tap, or Enter, opens an icon; a mouse needs the double click.
  layer.addEventListener("click", (ev) => {
    const icon = iconAt(ev.target);
    if (icon && (touched || ev.detail === 0)) openIcon(icon);
  });
  layer.addEventListener("dblclick", (ev) => {
    const icon = iconAt(ev.target);
    if (icon && !touched) openIcon(icon);
  });
  area.addEventListener("contextmenu", (ev) => {
    if (ev.target.closest(".window")) return;
    ev.preventDefault();
    const icon = iconAt(ev.target);
    if (!icon) {
      desktopMenu({ x: ev.clientX, y: ev.clientY });
      return;
    }
    const box = icon.el.getBoundingClientRect();
    iconMenu(icon, ev.button === 2 ? { x: ev.clientX, y: ev.clientY } : { x: box.left + 40, y: box.top + 30 });
  });
  layer.addEventListener("focusin", (ev) => {
    const icon = iconAt(ev.target);
    if (!icon) return;
    deactivateAll();
    for (const other of icons) other.el.tabIndex = other === icon ? 0 : -1;
    if (!isChosen(icon) && ev.target.matches(":focus-visible")) choose([icon]);
  });
  layer.addEventListener("keydown", (ev) => {
    const icon = iconAt(ev.target);
    if (!icon) return;
    const way = { ArrowRight: [1, 0], ArrowLeft: [-1, 0], ArrowDown: [0, 1], ArrowUp: [0, -1] }[ev.key];
    let next = null;
    if (way) {
      const [dx, dy] = way;
      // The nearest icon in that direction, one column or row off counting double.
      const cost = (i) =>
        Math.abs(i.spot.x - icon.spot.x) * (dx ? 1 : 3) + Math.abs(i.spot.y - icon.spot.y) * (dy ? 1 : 3);
      next = icons
        .filter((i) => (dx ? (i.spot.x - icon.spot.x) * dx : (i.spot.y - icon.spot.y) * dy) > 0)
        .sort((a, b) => cost(a) - cost(b))[0];
    } else if (ev.key === "Home") next = icons[0];
    else if (ev.key === "End") next = icons.at(-1);
    else if (ev.key === "Delete") {
      for (const i of icons.filter(isChosen)) if (i.program?.user) removeFile(i.program.path);
    } else if (ev.key === "a" && ev.ctrlKey) choose(icons);
    else if (/^[a-z0-9]$/i.test(ev.key) && !ev.ctrlKey && !ev.metaKey) {
      const at = icons.indexOf(icon);
      next = [...icons.slice(at + 1), ...icons.slice(0, at)].find((i) =>
        i.label.toLowerCase().startsWith(ev.key.toLowerCase()),
      );
    } else return;
    ev.preventDefault();
    if (next) {
      choose([next]);
      focusIcon(next);
    }
  });

  let dragDepth = 0;
  document.addEventListener("dragenter", (ev) => {
    if (!ev.dataTransfer?.types.includes("Files")) return;
    dragDepth++;
    area.classList.add("drop-target");
  });
  document.addEventListener("dragleave", () => {
    if (--dragDepth <= 0) {
      dragDepth = 0;
      area.classList.remove("drop-target");
    }
  });
  document.addEventListener("dragover", (ev) => {
    if (!ev.dataTransfer?.types.includes("Files")) return;
    ev.preventDefault();
    ev.dataTransfer.dropEffect = "copy";
  });
  document.addEventListener("drop", async (ev) => {
    dragDepth = 0;
    area.classList.remove("drop-target");
    if (!ev.dataTransfer?.files.length) return;
    ev.preventDefault();
    const inFiles = Boolean((ev.target as Element | null)?.closest?.("#win-files"));
    const added = await addFiles([...ev.dataTransfer.files], { open: inFiles });
    if (!inFiles && added.length) {
      const showAll = added.length <= 8;
      const items = (showAll ? added : added.filter(programForFile)).map(desktopFileItem);
      if (items.length) {
        if (showAll) {
          for (const path of added) desktopFiles.add(path);
        }
        const rect = area.getBoundingClientRect();
        const baseX = Math.max(0, Math.floor((ev.clientX - rect.left - 4) / pitch));
        const baseY = Math.max(0, Math.floor((ev.clientY - rect.top - 4) / CELL));
        items.forEach((item, i) => {
          spots.set(item.id, { x: baseX, y: baseY + i });
        });
        drawIcons();
        const dropped = items.map((p) => icons.find((i) => i.id === p.id)).filter(Boolean);
        if (dropped.length) {
          choose(dropped);
          focusIcon(dropped[0]);
        }
      } else {
        openFiles();
      }
    }
  });
  fileEvents.addEventListener("change", drawIcons);
  new ResizeObserver(() => {
    // The Z of the wallpaper is 300 by 250 pixels in its 480 by 360.
    const scale = Math.floor(Math.min(area.clientWidth / 340, area.clientHeight / 256));
    byId("wallpaper").style.setProperty("--wall", Math.max(1, scale));
    placeIcons();
  }).observe(area);
}

/* --- Taskbar --- */

const tasks = byId("tasks");

function drawTasks() {
  const shown = windows.filter((w) => !w.opts.dialog || w.opts.taskbar);
  for (const btn of [...tasks.children]) {
    if (!shown.some((w) => w.taskButton === btn)) btn.remove();
  }
  for (const win of shown) {
    if (!win.taskButton) {
      win.taskButton = h(
        "button.win2k-button.win2k-task.task",
        { "data-task": true },
        image(icon16(win.icon)),
        h("span.task-name"),
      );
      win.taskButton.addEventListener("click", () => {
        if (win.isActive) win.minimize();
        else win.open();
      });
      win.taskButton.addEventListener("contextmenu", (ev) => {
        ev.preventDefault();
        win.systemMenu({ x: ev.clientX, y: ev.clientY });
      });
    }
    const btn = win.taskButton;
    if (!btn.isConnected) tasks.append(btn);
    const src = icon16(win.icon);
    if (!btn.firstChild.src.endsWith(src)) btn.firstChild.src = src;
    if (btn.lastChild.textContent !== win.title) {
      btn.lastChild.textContent = win.title;
      btn.title = win.title;
      btn.setAttribute("aria-label", win.title);
    }
    const front = win.isActive && !win.isMin;
    if (front && btn.getAttribute("aria-pressed") !== "true" && isSmall())
      requestAnimationFrame(() => btn.scrollIntoView({ block: "nearest", inline: "nearest" }));
    btn.setAttribute("aria-pressed", String(front));
  }
}

let shownBefore = null;
function showDesktop() {
  const open = windows.filter((w) => !w.isMin && !w.opts.dialog);
  if (open.length) {
    shownBefore = open;
    for (const w of open) w.minimize();
  } else {
    for (const w of shownBefore ?? []) if (w.isOpen) w.open();
    shownBefore = null;
  }
}

function programMenu() {
  const entry = (program) => ({ label: program.label, icon: icon16(program.icon), run: () => start(program) });
  const own = [...files.keys()].sort().map(programForFile).filter(Boolean);
  const group = (name) => PROGRAMS.filter((p) => p.group === name).map(entry);
  return [
    { label: "&Games", icon: icon16("folder"), icons: 16, items: group("Games") },
    { label: "&Demos", icon: icon16("folder"), icons: 16, items: group("Demos") },
    {
      label: "&Your programs",
      icon: icon16("folder"),
      icons: 16,
      items: own.length
        ? own.map(entry)
        : [
            { label: "(Empty)", disabled: true },
            { label: "&Add files...", icon: icon16("upload"), run: pickFiles },
          ],
    },
    ...group("Tools"),
    { label: "&Command Prompt", icon: icon16("console"), run: () => openConsole() },
    { label: "Task &Manager", icon: icon16("taskmgr"), run: () => openTaskManager() },
    { label: "zine --&version", icon: icon16("zine"), run: runVersion },
  ];
}

function toggleStart(focusFirst = true) {
  const btn = byId("start-btn");
  if (btn.getAttribute("aria-expanded") === "true") {
    closeMenus(true);
    return;
  }
  const box = btn.getBoundingClientRect();
  btn.setAttribute("aria-expanded", "true");
  openMenu(
    [
      { label: "&Zine on GitHub", icon: icon32("network"), href: REPO },
      null,
      { label: "&Programs", icon: icon32("exe"), icons: 16, items: programMenu },
      {
        label: "&Documents",
        icon: icon32("document"),
        icons: 16,
        items: DOCS.map(([label, path]) => ({ label, icon: icon16("document"), href: BLOB + path })),
      },
      {
        label: "&Settings",
        icon: icon32("settings"),
        icons: 16,
        items: [
          { label: "&Display", icon: icon16("display"), run: openDisplay },
          { label: "&Welcome", icon: icon16("zine"), run: () => openWelcome("start") },
        ],
      },
      { label: "S&earch", icon: icon32("search"), run: () => openFind({}) },
      { label: "&Help", icon: icon32("help"), run: () => openHelp("start") },
      { label: "&Run...", icon: icon32("run"), run: openRun },
      null,
      { label: "Sh&ut Down...", icon: icon32("power"), run: openShutDown },
    ],
    {
      x: box.left,
      y: box.top - 1,
      above: true,
      icons: 32,
      banner: true,
      label: "Start",
      back: btn,
      focusFirst,
      onClosed: () => btn.setAttribute("aria-expanded", "false"),
    },
  );
}

function bindTaskbar() {
  const btn = byId("start-btn");
  btn.addEventListener("click", (ev) => toggleStart(ev.detail === 0));
  byId("quick").append(
    tool({ glyph: icon16("desktop"), tip: "Show desktop", onclick: showDesktop }),
    tool({ glyph: icon16("computer"), tip: "Win32 API", onclick: () => openExplorer() }),
    tool({ glyph: icon16("console"), tip: "Command Prompt", onclick: () => openConsole() }),
  );

  const speaker = h("button.win2k-tray-icon.tray-btn", {
    "aria-label": "Volume",
    "aria-haspopup": "dialog",
    "aria-expanded": "false",
    "aria-controls": "volume-flyout",
  });
  const volRange = h("input.win2k-trackbar.win2k-trackbar-vertical", {
    type: "range",
    min: "0",
    max: "100",
    value: String(Math.round(sound.volume * 100)),
    "aria-label": "Volume",
    "aria-orientation": "vertical",
  });
  const volMute = h("input.win2k-checkbox", { type: "checkbox", checked: sound.muted });
  const volFlyout = h(
    "div.win2k-window.win2k-flyout.win2k-volume",
    { id: "volume-flyout", role: "dialog", "aria-label": "Volume", hidden: true },
    h("div", { text: "Volume" }),
    h("div.win2k-volume-scale", null, volRange),
    h("label.win2k-label", null, volMute, "Mute"),
  );
  const drawSpeaker = () => {
    const off = sound.muted || sound.volume === 0;
    const pct = Math.round(sound.volume * 100);
    const text = off ? "Sound is off" : `Volume ${pct}%`;
    speaker.replaceChildren(image(icon16(off ? "mute" : "speaker")));
    speaker.dataset.tooltip = text;
  };
  volFlyout.addEventListener("win2k:change", (ev) => {
    sound.setVolume(ev.detail.volume);
    sound.setMuted(ev.detail.muted);
    drawSpeaker();
  });
  const volCtrl = wireVolume(speaker, volFlyout);
  volCtrl?.set({ volume: sound.volume, muted: sound.muted });
  drawSpeaker();
  // Unlock Web Audio on the first user gesture so running programs play immediately.
  const unlockAudio = () => sound.wake();
  window.addEventListener("pointerdown", unlockAudio, { passive: true });
  window.addEventListener("keydown", unlockAudio, { passive: true });
  const keys = h(
    "button.win2k-tray-icon.tray-btn",
    {
      "aria-label": hasInput() ? "Keyboard and mouse input is ready" : "No keyboard and mouse input",
      onclick: aboutInput,
    },
    inputIcon(),
  );
  keys.dataset.tooltip = hasInput() ? "Keyboard and mouse reach your programs" : "Programs get no input yet";
  const load = h(
    "button.win2k-tray-icon.tray-btn",
    { "aria-label": "Task Manager", onclick: () => openTaskManager() },
    image(icon16("taskmgr")),
  );
  const drawLoad = () => {
    load.dataset.tooltip = guests.size ? `${plural(guests.size, "program")} running` : "No program is running";
    load.hidden = !guests.size;
  };
  guestEvents.addEventListener("change", drawLoad);
  drawLoad();
  const clock = h("time.win2k-clock.clock");
  startClock(clock);
  const calEl = h("div.win2k-calendar");
  const calFlyout = h(
    "div.win2k-window.win2k-flyout.clock-flyout",
    { role: "dialog", "aria-label": "Calendar", hidden: true },
    calEl,
  );
  let calReady = false;
  const setCalOpen = (open) => {
    if (open && !calReady) {
      calendar(calEl);
      calReady = true;
    }
    calFlyout.hidden = !open;
    clockBtn.setAttribute("aria-expanded", String(open));
    if (open) calEl.querySelector('[tabindex="0"]')?.focus({ preventScroll: true });
  };
  const clockBtn = h(
    "button.clock-btn",
    {
      type: "button",
      "aria-haspopup": "dialog",
      "aria-expanded": "false",
      onclick: () => setCalOpen(calFlyout.hidden),
    },
    clock,
  );
  addEventListener("pointerdown", (ev) => {
    if (!calFlyout.hidden && !calFlyout.contains(ev.target) && !clockBtn.contains(ev.target)) setCalOpen(false);
  });
  calFlyout.addEventListener("keydown", (ev) => {
    if (ev.key === "Escape") {
      ev.stopPropagation();
      setCalOpen(false);
      clockBtn.focus();
    }
  });
  byId("tray").append(load, speaker, volFlyout, keys, clockBtn, calFlyout);

  const bar = byId("taskbar");
  let autoHide = prefs.get("autohide", "") === "1";
  const barCtrl = wireTaskbar(bar, { autohide: autoHide, resizable: true, maxRows: 3 });

  bar.addEventListener("contextmenu", (ev) => {
    if (ev.target.closest(".task")) return;
    ev.preventDefault();
    const open = windows.filter((w) => !w.isMin && !w.opts.dialog);
    openMenu(
      [
        { label: "&Cascade windows", disabled: !open.length || isSmall(), run: () => cascade(open) },
        { label: "Tile windows &horizontally", disabled: !open.length || isSmall(), run: () => tile(open, true) },
        { label: "Tile windows v&ertically", disabled: !open.length || isSmall(), run: () => tile(open, false) },
        { label: "&Minimize all windows", disabled: !open.length, run: showDesktop },
        null,
        {
          label: "Auto-&hide taskbar",
          checked: autoHide,
          run: () => {
            autoHide = !autoHide;
            prefs.set("autohide", autoHide ? "1" : "");
            barCtrl.setAutoHide(autoHide);
          },
        },
        null,
        { label: "&Task Manager", run: () => openTaskManager() },
      ],
      { x: ev.clientX, y: ev.clientY, above: true, label: "Taskbar" },
    );
  });
  tasks.addEventListener("keydown", (ev) => {
    const list = [...tasks.children];
    const step = { ArrowRight: 1, ArrowLeft: -1 }[ev.key];
    if (!step) return;
    list[(list.indexOf(ev.target) + step + list.length) % list.length]?.focus();
    ev.preventDefault();
  });
  events.addEventListener("change", drawTasks);
  drawTasks();
}

function cascade(open) {
  open.forEach((w, i) => {
    if (w.isMax) w.toggleMax();
    w.setRect({ x: 160 + i * 26, y: i * 26 });
    w.activate();
  });
}

function tile(open, stacked) {
  const { clientWidth: width, clientHeight: height } = area;
  const n = open.length;
  open.forEach((w, i) => {
    if (w.isMax) w.toggleMax();
    if (!w.resizable) w.setRect({ x: stacked ? 0 : (i * width) / n, y: stacked ? (i * height) / n : 0 });
    else if (stacked) w.setRect({ x: 0, y: Math.round((i * height) / n), w: width, h: Math.floor(height / n) });
    else w.setRect({ x: Math.round((i * width) / n), y: 0, w: Math.floor(width / n), h: height });
  });
}

function aboutInput() {
  messageBox({
    title: "Input",
    icon: hasInput() ? "info" : "warning",
    text: hasInput()
      ? "Keyboard and mouse input reaches the programs through shared memory. Click a program to type into it. Ctrl+` switches windows."
      : "Programs draw but get no keyboard or mouse input: this page is not cross-origin isolated yet. A reload lets its service worker fix that, unless the browser blocks service workers.",
    buttons: hasInput() ? ["OK"] : ["Reload", "Cancel"],
  }).then((answer) => answer === "Reload" && reloadForInput());
}

/* --- Dialogs --- */

function openRun() {
  const existing = findWindow("run");
  if (existing) return existing.open();
  const input = h("input.win2k-edit.win2k-combo.field", {
    type: "text",
    id: "run-line",
    autocomplete: "off",
    spellcheck: "false",
    list: "run-names",
    placeholder: "mines",
  });
  const names = h(
    "datalist",
    { id: "run-names" },
    ...PROGRAMS.map((p) => new Option(p.label, p.id)),
    new Option("Version of the emulator", "zine --version"),
  );
  const go = () => {
    const text = input.value.trim();
    if (!text) return;
    win.close();
    if (!runLine(text))
      messageBox({
        title: "Run",
        icon: "stop",
        text: `There is no program '${text}' here. The Start menu lists what there is.`,
      });
  };
  const win = createWindow({
    id: "run",
    title: "Run",
    icon: "run",
    dialog: true,
    width: 347,
    focus: () => input,
    place: (box, _w, height) => (isSmall() ? undefined : { x: 4, y: box.h - height - 4 }),
    body: h(
      "div.dialog-body",
      null,
      h(
        "div.message",
        null,
        image(icon32("run"), 32),
        h("p", { text: "Type the name of a program, and arguments if it takes any." }),
      ),
      h("div.row", null, h("label", { for: "run-line", text: "Open:" }), input, names),
      h(
        "div.win2k-buttons.dialog-buttons",
        null,
        h("button.win2k-button.win2k-default.btn.default", { text: "OK", onclick: go }),
        h("button.win2k-button.btn", { text: "Cancel", onclick: () => win.close() }),
        h("button.win2k-button.btn", {
          text: "Browse...",
          onclick: () => {
            win.close();
            openFiles();
          },
        }),
      ),
    ),
  });
  win.open();
  combo(input);
}

function openShutDown() {
  const says = {
    off: "Stops every program and shows that it is safe to close the page.",
    restart: "Stops every program and loads the page again. Files you added are lost.",
    standby: "Shows a picture until you press a key. Programs keep running.",
  };
  const text = h("p", { id: "shutdown-text", text: says.off });
  const pick = select(
    [
      ["off", "Shut down"],
      ["restart", "Restart"],
      ["standby", "Stand by"],
    ],
    "off",
    (value) => {
      text.textContent = says[value];
    },
    { "aria-label": "What to do", "aria-describedby": "shutdown-text" },
  );
  const dimmer = h("div.dimmer");
  const behind = [area, byId("taskbar")];
  const go = () => {
    const what = pick.value;
    win.close();
    if (what === "restart") location.reload();
    else if (what === "standby") startSaver();
    else shutDown();
  };
  findWindow("shutdown")?.close();
  const win = createWindow({
    id: "shutdown",
    title: "Shut down Zine",
    icon: "power",
    dialog: true,
    modal: true,
    width: 421,
    focus: () => pick,
    onClose: () => {
      dimmer.remove();
      for (const el of behind) el.inert = false;
    },
    body: [
      h("img.about-banner", { src: "site/art/about-banner.svg", alt: "", width: 413, height: 77 }),
      h(
        "div.about",
        null,
        image(icon32("power"), 32),
        h("div", null, h("p", { text: "What do you want the computer to do?" }), pick, text),
      ),
      h(
        "div.dialog-body",
        null,
        h(
          "div.win2k-buttons.dialog-buttons",
          null,
          h("button.win2k-button.win2k-default.btn.default", { text: "OK", onclick: go }),
          h("button.win2k-button.btn", { text: "Cancel", onclick: () => win.close() }),
        ),
      ),
    ],
  });
  document.body.append(dimmer, win.el);
  win.open();
  for (const el of behind) el.inert = true;
}

function shutDown() {
  for (const guest of [...guests]) guest.stop();
  const again = h("button.win2k-button.win2k-default.btn.default", {
    text: "Restart",
    onclick: () => location.reload(),
  });
  const back = h("button.win2k-button.btn", { text: "Back to the desktop", onclick: () => leave() });
  const screen = h(
    "div.off.safe",
    { role: "alertdialog", "aria-modal": "true", "aria-label": "Zine is shut down" },
    h(
      "div.win2k-window.window.built.active",
      null,
      h("div.win2k-titlebar.caption", null, h("span.win2k-titlebar-text.caption-text", { text: "Shut down Zine" })),
      h(
        "div.dialog-body",
        null,
        h("div.message", null, image(icon32("power"), 32), h("p", { text: "It is now safe to close this page." })),
        h("div.win2k-buttons.dialog-buttons", null, again, back),
      ),
    ),
  );
  const main = [area, byId("taskbar")];
  const leave = () => {
    screen.remove();
    for (const el of main) el.inert = false;
    byId("start-btn").focus();
  };
  screen.addEventListener("keydown", (ev) => {
    if (ev.key === "Escape") leave();
    else if (ev.key === "Tab") {
      ev.preventDefault();
      (document.activeElement === again ? back : again).focus();
    }
  });
  for (const el of main) el.inert = true;
  document.body.append(screen);
  again.focus();
}

/* --- Display properties --- */

const PAPERS = [
  ["zine", "Zine"],
  ["tile", "Tiles"],
  ["none", "(None)"],
];
const COLORS = [
  ["#3a6ea5", "Blue"],
  ["#008080", "Teal"],
  ["#445c04", "Green"],
  ["#585858", "Gray"],
  ["#000000", "Black"],
];

export function applyDisplay() {
  byId("wallpaper").dataset.paper = prefs.get("paper", "zine");
  // The tiles are blue themselves, and the labels of the icons take the color of the desktop.
  const own = prefs.get("paper", "zine") === "tile" ? COLORS[0][0] : prefs.get("color", COLORS[0][0]);
  document.documentElement.style.setProperty("--desk", own);
  document.documentElement.style.setProperty("--sys-desktop", own);
  document.documentElement.style.setProperty("--win2k-zoom", prefs.get("animate", "") === "1" ? "0.2s" : "0s");
}

function openDisplay() {
  findWindow("display")?.close();
  const draft = {
    paper: prefs.get("paper", "zine"),
    color: prefs.get("color", COLORS[0][0]),
    saver: prefs.get("saver", "0"),
    saverKind: prefs.get("saverKind", "blocks"),
    fulldrag: prefs.get("fulldrag", ""),
    animate: prefs.get("animate", ""),
  };
  const preview = h("div.win2k-monitor-screen.paper-preview");
  const saverCanvas = h("canvas", { width: 152, height: 112 });
  const saverScreen = h("div.win2k-monitor-screen.night", null, saverCanvas);
  const monitor = (screen) =>
    h(
      "div.win2k-monitor",
      { "aria-hidden": "true" },
      h("div.win2k-monitor-bezel", null, screen),
      h("div.win2k-monitor-stand"),
      h("div.win2k-monitor-base"),
    );
  const saverAbort = new AbortController();
  const isWin2kSaver = (k: string): k is SaverKind => k === "starfield" || k === "marquee" || k === "pipes";
  const saverCtrl = screenSaver(saverCanvas, {
    kind: isWin2kSaver(draft.saverKind) ? draft.saverKind : "none",
    text: "Zine Win32",
    signal: saverAbort.signal,
  });
  const draw = () => {
    color.disabled = draft.paper === "tile";
    preview.dataset.paper = draft.paper;
    preview.style.backgroundColor = draft.color;
    saverCtrl.setKind(isWin2kSaver(draft.saverKind) ? draft.saverKind : "none");
  };
  const set = (key) => (value) => {
    draft[key] = value;
    draw();
  };
  const color = select(COLORS, draft.color, set("color"), { id: "display-color" });
  const flag = (key) => (on) => {
    draft[key] = on ? "1" : "";
  };
  const field = (id, label, control) => [h("label", { for: id, text: label }), control];
  const pages = [
    [
      "Background",
      h(
        "div.sheet-page",
        null,
        monitor(preview),
        h(
          "div.settings",
          null,
          ...field("display-paper", "Wallpaper:", select(PAPERS, draft.paper, set("paper"), { id: "display-paper" })),
          ...field("display-color", "Color:", color),
        ),
      ),
    ],
    [
      "Screen saver",
      h(
        "div.sheet-page",
        null,
        monitor(saverScreen),
        h(
          "div.settings",
          null,
          ...field(
            "display-saver-kind",
            "Screen saver:",
            select(
              [
                ["blocks", "Falling blocks"],
                ["starfield", "Starfield"],
                ["marquee", "3D Marquee"],
                ["pipes", "3D Pipes"],
              ],
              draft.saverKind,
              set("saverKind"),
              { id: "display-saver-kind" },
            ),
          ),
          ...field(
            "display-saver",
            "Wait:",
            select(
              [
                ["0", "Never"],
                ["2", "After 2 minutes"],
                ["10", "After 10 minutes"],
              ],
              draft.saver,
              set("saver"),
              { id: "display-saver" },
            ),
          ),
          h("span"),
          h(
            "div",
            null,
            h("button.win2k-button.btn", {
              text: "Preview",
              onclick: () => (isWin2kSaver(draft.saverKind) ? saverCtrl.preview() : startSaver()),
            }),
          ),
        ),
      ),
    ],
    [
      "Effects",
      h(
        "div.sheet-page",
        null,
        checkbox("Animate windows as they open and close", draft.animate === "1", flag("animate")),
        checkbox("Show window contents while dragging", draft.fulldrag === "1", flag("fulldrag")),
        h("p", { text: "Animations also stay off while your system asks for reduced motion." }),
      ),
    ],
  ];
  const { list, holder } = tabs("Display", pages, (idx) => {
    if (idx === 1 && isWin2kSaver(draft.saverKind)) saverCtrl.start();
    else saverCtrl.stop();
  });
  const save = () => {
    for (const [key, value] of Object.entries(draft)) prefs.set(key, value);
    applyDisplay();
  };
  const win = createWindow({
    id: "display",
    title: "Display properties",
    icon: "display",
    dialog: true,
    width: 360,
    onClose: () => saverAbort.abort(),
    body: h(
      "div.dialog-body",
      null,
      h("div.tabbed", null, list, holder),
      h(
        "div.win2k-buttons.dialog-buttons",
        null,
        h("button.win2k-button.win2k-default.btn.default", {
          text: "OK",
          onclick: () => {
            save();
            win.close();
          },
        }),
        h("button.win2k-button.btn", { text: "Cancel", onclick: () => win.close() }),
        h("button.win2k-button.btn", { text: "Apply", onclick: save }),
      ),
    ),
  });
  draw();
  win.open();
}

export function startShell() {
  applyDisplay();
  drawIcons();
  bindIcons();
  bindTaskbar();
  for (const name of [
    "folder",
    "tcc",
    "sqlite",
    "mines",
    "doom",
    "skifree",
    "game-2048",
    "tobu",
    "libbet",
    "plasma",
    "badapple",
    "tunnel",
    "voxel",
    "fire3d",
    "run",
    "display",
    "power",
    "document",
  ]) {
    new Image().src = icon16(name);
  }
  addEventListener("keydown", (ev) => {
    const typing = ev.target instanceof Element && ev.target.closest("input, textarea, select, canvas");
    if (ev.key === "/" && !typing && !ev.ctrlKey && !ev.metaKey && !menuIsOpen()) {
      ev.preventDefault();
      openFind({});
    } else if (ev.key === "Escape" && ev.ctrlKey) {
      ev.preventDefault();
      toggleStart();
    }
  });
}
