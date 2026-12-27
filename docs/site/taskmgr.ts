/* The Task Manager: open windows, running programs, and their frame rates. */
import { guestEvents, guests, launch } from "./guest.js";
import { ListView } from "./listview.js";
import { menuBar } from "./menu.js";
import { h, icon16, plural, tabs } from "./ui.js";
import { graph as wireGraph } from "./win2kcss/js/graph.js";
import { createWindow, events, findWindow, windows } from "./wm.js";

const SAMPLES = 60;
const TICK = 1000;
let timer = 0;

const seconds = (ms) => {
  const s = Math.floor(ms / 1000);
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
};

export function openTaskManager(from?: any) {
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
      {
        id: "state",
        label: "Status",
        width: 90,
        cell: (w) => (w.isMin ? "Minimized" : "Running"),
        sort: text((w) => w.isMin),
      },
    ],
    icon: (w) => icon16(w.icon),
    sort: { id: "task" },
    empty: "No window is open.",
    onOpen: (w) => w.open(),
    onSelect: drawButtons,
  });
  const kill = h("button.win2k-button.btn", { text: "End process", onclick: () => processes.selected?.stop() });
  const again = h("button.win2k-button.btn", {
    text: "Run again",
    onclick: () => {
      const guest = processes.selected;
      if (guest) launch(guest.program, { ...guest.options, replace: guest });
    },
  });
  const processes = new ListView({
    label: "Programs",
    columns: [
      { id: "name", label: "Image name", width: 126, cell: (g) => g.program.label, sort: text((g) => g.program.label) },
      {
        id: "time",
        label: "Time",
        width: 48,
        num: true,
        cell: (g) => seconds(performance.now() - g.started),
        sort: (a, b) => b.started - a.started,
      },
      {
        id: "fps",
        label: "FPS",
        width: 40,
        num: true,
        cell: (g) => (g.resting ? "idle" : String(g.fps)),
        sort: (a, b) => a.fps - b.fps,
      },
      {
        id: "frames",
        label: "Frames",
        width: 60,
        num: true,
        cell: (g) => g.frames.toLocaleString("en-US"),
        sort: (a, b) => a.frames - b.frames,
      },
      {
        id: "size",
        label: "Screen",
        width: 62,
        cell: (g) => (g.width ? `${g.width}x${g.height}` : "console"),
        sort: (a, b) => a.width - b.width,
      },
    ],
    icon: (g) => icon16(g.program.icon),
    sort: { id: "name" },
    empty: "No program is running.",
    onOpen: (g) => g.win?.open(),
    onSelect: drawButtons,
  });
  const SVG = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(SVG, "svg");
  svg.setAttribute("role", "img");
  svg.setAttribute("aria-label", "Frames per second of all programs over the last minute");
  svg.append(document.createElementNS(SVG, "polyline"));
  const graphBox = h("div.win2k-graph.perf-graph", null, svg);
  const plot = wireGraph(graphBox, { max: 60, step: 4 });
  const meter = h("meter", { value: "0", max: "60", "aria-label": "Frames per second" }, "0 FPS");
  const gaugeText = h("span", { text: "0 FPS" });
  const gauge = h("div.win2k-gauge.perf-gauge", null, meter, gaugeText);
  const now = h("dd.num", { text: "0" });
  const best = h("dd.num", { text: "0" });
  const count = h("dd.num", { text: "0 programs" });
  const history = [];

  function drawButtons() {
    end.disabled = go.disabled = !apps.selected;
    kill.disabled = again.disabled = !processes.selected;
  }
  const left = h("span");
  const right = h("span");
  function draw() {
    apps.setItems(
      windows.filter((w) => !w.opts.dialog && w.id !== "tasks"),
      { keep: true },
    );
    processes.setItems([...guests], { keep: true });
    left.textContent = `Programs: ${guests.size}`;
    right.textContent = `Frames per second: ${rate()}`;
    drawButtons();
  }
  const rate = () => [...guests].reduce((sum, g) => sum + (g.resting ? 0 : g.fps), 0);

  function drawPerf() {
    const fps = history.at(-1) ?? rate();
    meter.value = Math.min(60, fps);
    meter.textContent = gaugeText.textContent = `${fps} FPS`;
    now.textContent = String(fps);
    best.textContent = String(Math.max(0, ...history, fps));
    count.textContent = plural(guests.size, "program");
  }

  function tick() {
    const fps = rate();
    history.push(fps);
    if (history.length > SAMPLES) history.shift();
    plot.push(fps);
    if (!document.hidden && !win.isMin) {
      draw();
      drawPerf();
    }
  }

  const pages = [
    ["Applications", h("div.sheet-page", null, apps.el, h("div.win2k-buttons.dialog-buttons", null, end, go))],
    ["Processes", h("div.sheet-page", null, processes.el, h("div.win2k-buttons.dialog-buttons", null, again, kill))],
    [
      "Performance",
      h(
        "div.sheet-page",
        null,
        h(
          "div.perf-row",
          null,
          h("fieldset.win2k-groupbox.group", null, h("legend", { text: "FPS" }), gauge),
          h("fieldset.win2k-groupbox.group.grows", null, h("legend", { text: "Frames per second history" }), graphBox),
        ),
        h(
          "fieldset.win2k-groupbox.group",
          null,
          h("legend", { text: "Totals" }),
          h(
            "dl.facts",
            null,
            h("dt", { text: "Now:" }),
            now,
            h("dt", { text: "Highest in the last minute:" }),
            best,
            h("dt", { text: "Running:" }),
            count,
          ),
        ),
      ),
    ],
  ];
  const { list, holder } = tabs("Task Manager", pages, () => {
    draw();
    drawPerf();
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
          {
            label: "&Windows",
            items: () => [
              { label: "&Minimize all", run: minimizeAll },
              { label: "&End all programs", disabled: !guests.size, run: endAll },
            ],
          },
          { label: "&Help", items: () => [{ label: "&About Zine", href: "#about" }] },
        ],
        "Task Manager",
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
    if (win.isOpen && !win.isMin) {
      draw();
      drawPerf();
    }
  };
  events.addEventListener("change", refresh);
  guestEvents.addEventListener("change", refresh);
  drawPerf();
  drawButtons();
  return win;
}
