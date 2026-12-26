/* The Task Manager: open windows, running programs, and their frame rates. */
import { guestEvents, guests, launch } from "./guest.js";
import { ListView } from "./listview.js";
import { menuBar } from "./menu.js";
import { h, icon16, plural, tabs } from "./ui.js";
import { createWindow, events, findWindow, windows } from "./wm.js";

const SAMPLES = 60;
const TICK = 1000;
let timer = 0;

const seconds = (ms) => {
  const s = Math.floor(ms / 1000);
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
};

export function openTaskManager(from) {
  return (findWindow("tasks") ?? build()).open(from);
}

function build() {
  const text = (key) => (a, b) => String(key(a)).localeCompare(String(key(b)));
  const end = h("button.win2k-button.btn", { text: "End task", onclick: () => apps.selected?.close() });
  const go = h("button.win2k-button.btn", { text: "Switch to", onclick: () => apps.selected?.open() });
  const apps = new ListView({
    label: "Open windows",
    columns: [
      { id: "task", label: "Task", width: 236, cell: (w) => w.title, sort: text((w) => w.title) },
      { id: "state", label: "Status", width: 90, cell: (w) => (w.isMin ? "Minimized" : "Running"), sort: text((w) => w.isMin) },
    ],
    icon: (w) => icon16(w.icon),
    sort: { id: "task" },
    empty: "No window is open.",
    onOpen: (w) => w.open(),
    onSelect: drawButtons,
  });
  const kill = h("button.win2k-button.btn", { text: "End process", onclick: () => processes.selected?.stop() });
  const again = h("button.win2k-button.btn", { text: "Run again", onclick: () => {
    const guest = processes.selected;
    if (guest) launch(guest.program, { ...guest.options, replace: guest });
  } });
  const processes = new ListView({
    label: "Programs",
    columns: [
      { id: "name", label: "Image name", width: 126, cell: (g) => g.program.label, sort: text((g) => g.program.label) },
      { id: "time", label: "Time", width: 48, num: true, cell: (g) => seconds(performance.now() - g.started), sort: (a, b) => b.started - a.started },
      { id: "fps", label: "FPS", width: 40, num: true, cell: (g) => (g.resting ? "idle" : String(g.fps)), sort: (a, b) => a.fps - b.fps },
      { id: "frames", label: "Frames", width: 60, num: true, cell: (g) => g.frames.toLocaleString("en-US"), sort: (a, b) => a.frames - b.frames },
      { id: "size", label: "Screen", width: 62, cell: (g) => (g.width ? `${g.width}x${g.height}` : "console"), sort: (a, b) => a.width - b.width },
    ],
    icon: (g) => icon16(g.program.icon),
    sort: { id: "name" },
    empty: "No program is running.",
    onOpen: (g) => g.win?.open(),
    onSelect: drawButtons,
  });
  const graph = h("canvas.graph", { width: 320, height: 120, role: "img", "aria-label": "Frames per second of all programs over the last minute" });
  const now = h("dd.num");
  const best = h("dd.num");
  const count = h("dd.num");
  const history = [];

  function drawButtons() {
    end.disabled = go.disabled = !apps.selected;
    kill.disabled = again.disabled = !processes.selected;
  }
  const left = h("span");
  const right = h("span");
  function draw() {
    apps.setItems(windows.filter((w) => !w.opts.dialog && w.id !== "tasks"), { keep: true });
    processes.setItems([...guests], { keep: true });
    left.textContent = `Programs: ${guests.size}`;
    right.textContent = `Frames per second: ${rate()}`;
    drawButtons();
  }
  const rate = () => [...guests].reduce((sum, g) => sum + (g.resting ? 0 : g.fps), 0);

  function drawGraph() {
    const width = graph.clientWidth;
    const height = graph.clientHeight;
    if (!width) return;
    if (graph.width !== width || graph.height !== height) Object.assign(graph, { width, height });
    const ctx = graph.getContext("2d");
    const top = Math.max(60, Math.ceil(Math.max(0, ...history) / 60) * 60);
    ctx.fillStyle = "#000";
    ctx.fillRect(0, 0, width, height);
    ctx.fillStyle = "#008040";
    const shift = (history.moved ?? 0) % 12;
    for (let x = width - 1 - shift; x >= 0; x -= 12) ctx.fillRect(x, 0, 1, height);
    for (let y = height - 1; y >= 0; y -= 12) ctx.fillRect(0, y, width, 1);
    ctx.fillStyle = "#00ff00";
    const step = width / SAMPLES;
    const yOf = (value) => Math.round((height - 3) * (1 - value / top)) + 1;
    history.forEach((value, i) => {
      const x = Math.round(width - (history.length - i) * step);
      const y = yOf(value);
      const next = yOf(history[i + 1] ?? value);
      ctx.fillRect(x, y, Math.ceil(step), 1);
      ctx.fillRect(Math.round(x + step) - 1, Math.min(y, next), 1, Math.abs(next - y) + 1);
    });
    now.textContent = String(history.at(-1) ?? 0);
    best.textContent = String(Math.max(0, ...history));
    count.textContent = plural(guests.size, "program");
  }

  function tick() {
    history.push(rate());
    history.moved = (history.moved ?? 0) + 5;
    if (history.length > SAMPLES) history.shift();
    if (!document.hidden && !win.isMin) {
      draw();
      drawGraph();
    }
  }

  const pages = [
    ["Applications", h("div.sheet-page", null, apps.el, h("div.win2k-buttons.dialog-buttons", null, end, go))],
    ["Processes", h("div.sheet-page", null, processes.el, h("div.win2k-buttons.dialog-buttons", null, again, kill))],
    ["Performance", h("div.sheet-page", null, h("fieldset.win2k-groupbox.group.grows", null, h("legend", { text: "Frames per second" }), graph), h("fieldset.win2k-groupbox.group", null, h("legend", { text: "Totals" }), h("dl.facts", null, h("dt", { text: "Now:" }), now, h("dt", { text: "Highest in the last minute:" }), best, h("dt", { text: "Running:" }), count)))],
  ];
  const { list, holder } = tabs("Task Manager", pages, () => {
    draw();
    drawGraph();
  });
  const win = createWindow({
    id: "tasks",
    title: "Task Manager",
    icon: "taskmgr",
    width: 396,
    height: 400,
    minWidth: 300,
    minHeight: 280,
    keep: true,
    focus: () => list.querySelector('[aria-selected="true"]'),
    place: (box, w, height) => ({ x: box.w - w - 24, y: box.h - height - 24 }),
    onSize: drawGraph,
    onClose: () => {
      clearInterval(timer);
      timer = 0;
    },
    onActivate: () => {
      timer ||= setInterval(tick, TICK);
    },
    body: [
      menuBar(
        [
          { label: "&File", items: () => [{ label: "&Close", run: () => win.close() }] },
          { label: "&Windows", items: () => [{ label: "&Minimize all", run: minimizeAll }, { label: "&End all programs", disabled: !guests.size, run: endAll }] },
          { label: "&Help", items: () => [{ label: "&About Zine", href: "#about" }] },
        ],
        "Task Manager"
      ),
      h("div.tabbed.roomy", null, list, holder),
      h("div.win2k-statusbar.status", null, left, right),
    ],
  });
  function minimizeAll() {
    for (const w of [...windows]) if (w !== win && !w.isMin && !w.opts.dialog) w.minimize();
  }
  function endAll() {
    for (const guest of [...guests]) guest.stop();
  }
  const refresh = () => {
    if (win.isOpen && !win.isMin) draw();
  };
  events.addEventListener("change", refresh);
  guestEvents.addEventListener("change", refresh);
  drawGraph();
  drawButtons();
  return win;
}
