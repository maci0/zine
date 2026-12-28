// Deferred Win2K desktop extensions: Display Properties, Date/Time flyout,
// Performance Monitor, desktop menu, screensaver preview, and PNG export.
window.__zineExtrasReady = false;

const EXTRA_SCHEMES: [string, string, string][] = [
  ["standard", "Windows Standard", "#0a246a"],
  ["rainy", "Rainy Day", "#4f657d"],
  ["spruce", "Spruce", "#3a6b4c"],
  ["pumpkin", "Pumpkin", "#9e4b16"],
  ["plum", "Plum", "#483f63"],
  ["desert", "Desert", "#a28d68"],
  ["dark", "High Contrast Dark", "#000000"],
  ["accessible", "Accessible", "#2f5d8a"],
];

const EXTRA_WALLPAPERS: [string, string][] = [
  ["zine", "Zine Blocks"],
  ["teal", "Classic Teal"],
  ["dither", "Retro Dither"],
  ["grid", "Blueprint Grid"],
  ["bricks", "Classic Bricks"],
];

const EXTRA_SAVERS: [string, string][] = [
  ["starfield", "Starfield"],
  ["pipes", "3D Pipes"],
  ["marquee", "3D Marquee"],
];

const EXTRA_CRTS: [string, string][] = [
  ["none", "Crisp Pixel"],
  ["scanlines", "CRT Scanlines"],
  ["phosphor", "Phosphor Green"],
  ["amber", "Amber CRT"],
];

function svgNode(tag: string, attrs?: Record<string, string>) {
  const el = document.createElementNS("http://www.w3.org/2000/svg", tag);
  if (attrs) {
    for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v);
  }
  return el;
}

function saveGuestScreenshot() {
  a({ href: canvas.toDataURL("image/png"), download: "zine-screenshot.png" }).click();
  setStatus("Saved zine-screenshot.png", false, 3000);
}

DIALOG_BUILDERS.set("screenshot", saveGuestScreenshot);

DIALOG_BUILDERS.set("preview_saver", () => {
  const cv = Object.assign(document.createElement("canvas"), { width: 152, height: 112 });
  const sc = globalThis.win2k?.screenSaver?.(cv, {
    kind: window.ZineUI?.prefs?.saver || "starfield",
    text: "Zine Win32",
  });
  sc?.stop?.();
  sc?.preview?.();
});

DIALOG_BUILDERS.set("open_desktop_menu", (msg) => {
  const ui = window.ZineUI;
  closeStartMenu();
  closeAllMenus();
  windowMenuOpener = gid("desktop-area");
  const crtOn = ui.prefs.crt === "scanlines";
  windowMenu.replaceChildren(
    HostItem(null, "CRT Scanlines", () => ui.apply({ crt: crtOn ? "none" : "scanlines" }, true), false, crtOn),
    HostItem(null, "Screen Saver Preview", () => DIALOG_BUILDERS.get("preview_saver")()),
    HostItem(null, "Performance Monitor…", () => DIALOG_BUILDERS.get("open_perf_monitor")()),
    HostItem(null, "Save Screenshot (PNG)", saveGuestScreenshot),
    separator(),
    HostItem(null, "Properties…", () => DIALOG_BUILDERS.get("open_display_props")()),
  );
  windowMenu.style.display = "block";
  const { width, height } = windowMenu.getBoundingClientRect();
  moveTo(
    windowMenu,
    Math.max(0, Math.min(msg.x, window.innerWidth - width - 2)),
    Math.max(0, Math.min(msg.y, window.innerHeight - TASKBAR_HEIGHT - height - 2)),
  );
  focusFirstItem(windowMenu);
});

DIALOG_BUILDERS.set("open_display_props", () => {
  const ui = window.ZineUI;
  const saved = { saver: "starfield", ...ui.prefs };
  const draft = { ...saved };
  const ac = new AbortController();
  let committed = false;

  const saverCv = Object.assign(document.createElement("canvas"), { width: 152, height: 112, hidden: true });
  const miniDesk = div(
    { class: "disp-mini-desk" },
    div({ class: "disp-mini-win disp-mini-inactive" }, div({ class: "disp-mini-title" }, "Inactive")),
    div(
      { class: "disp-mini-win" },
      div({ class: "disp-mini-title" }, "Active Window"),
      div({ class: "disp-mini-body" }),
    ),
    div({ class: "disp-mini-bar" }),
  );
  const preview = div({ class: "disp-preview" }, miniDesk, saverCv);
  const saverCtrl = globalThis.win2k?.screenSaver?.(saverCv, {
    kind: draft.saver,
    text: "Zine Win32",
    signal: ac.signal,
  });
  saverCtrl?.stop?.();

  function syncPreview() {
    preview.dataset.scheme = draft.scheme;
    preview.dataset.wallpaper = draft.wallpaper;
    preview.dataset.crt = draft.crt;
    preview.classList.toggle("win2k-dark", draft.scheme === "dark");
    preview.classList.toggle("win2k-accessible", draft.scheme === "accessible");
    if (!saverCv.hidden) saverCtrl?.setKind?.(draft.saver);
    ui.apply(draft, false);
  }

  const makeSelect = (id: string, items: [string, string, ...string[]][], key: string) =>
    select(
      {
        id,
        class: "win2k-select win2k-edit",
        onchange: (e) => {
          draft[key] = e.target.value;
          syncPreview();
        },
      },
      items.map(([val, text]) => option({ value: val, selected: draft[key] === val }, text)),
    );

  const schemeSel = makeSelect("disp-scheme", EXTRA_SCHEMES, "scheme");
  const wallSel = makeSelect("disp-wallpaper", EXTRA_WALLPAPERS, "wallpaper");
  const saverSel = makeSelect("disp-saver", EXTRA_SAVERS, "saver");
  const crtSel = makeSelect("disp-crt", EXTRA_CRTS, "crt");

  const tabsData: [string, string, any[]][] = [
    [
      "app",
      "Appearance",
      [
        div({ class: "disp-row" }, label({ for: "disp-scheme" }, "Color scheme:"), schemeSel),
        div(
          { class: "win2k-swatches disp-swatches" },
          EXTRA_SCHEMES.map(([val, text, hex]) =>
            button({
              type: "button",
              class: "win2k-swatch",
              title: text,
              "aria-label": text,
              style: `background-color:${hex}`,
              onclick: () => {
                draft.scheme = val;
                schemeSel.value = val;
                syncPreview();
              },
            }),
          ),
        ),
      ],
    ],
    ["bg", "Background", [div({ class: "disp-row" }, label({ for: "disp-wallpaper" }, "Wallpaper:"), wallSel)]],
    [
      "ss",
      "Screen Saver & CRT",
      [
        div(
          { class: "disp-row" },
          label({ for: "disp-saver" }, "Screen saver:"),
          saverSel,
          pushButton("Preview", () => saverCtrl?.preview?.()),
        ),
        div({ class: "disp-row" }, label({ for: "disp-crt" }, "Display filter:"), crtSel),
      ],
    ],
  ];

  const tabList = div(
    { class: "win2k-tabs disp-tabs", role: "tablist", "aria-label": "Display Properties" },
    tabsData.map(([id, text], i) =>
      button(
        {
          type: "button",
          class: "win2k-tab",
          role: "tab",
          id: `disp-tab-${id}`,
          "aria-controls": `disp-pane-${id}`,
          "aria-selected": String(i === 0),
        },
        text,
      ),
    ),
  );
  const panes = tabsData.map(([id, , kids], i) =>
    div(
      {
        class: "win2k-tab-page",
        role: "tabpanel",
        id: `disp-pane-${id}`,
        "aria-labelledby": `disp-tab-${id}`,
        hidden: i > 0,
      },
      kids,
    ),
  );

  tabList.addEventListener("win2k:change", (e: any) => {
    const onSs = e.detail?.tab?.id === "disp-tab-ss";
    saverCv.hidden = !onSs;
    miniDesk.hidden = onSs;
    if (onSs) saverCtrl?.setKind?.(draft.saver);
    else saverCtrl?.stop?.();
  });

  const applySave = () => {
    Object.assign(saved, draft);
    ui.apply(saved, true);
  };
  const cancel = () => {
    ui.apply(saved, false);
    hideDialog();
  };

  showOwnDialog(
    "Display Properties",
    div(
      { class: "disp-dialog" },
      div(
        { class: "disp-monitor", "aria-hidden": "true" },
        div({ class: "disp-bezel" }, preview, div({ class: "disp-led" })),
        div({ class: "disp-stand" }),
      ),
      tabList,
      panes,
      buttonRow(
        defaultButton("OK", () => {
          committed = true;
          applySave();
          hideDialog();
        }),
        pushButton("Cancel", cancel),
        pushButton("Apply", applySave),
      ),
    ),
  );
  dialogCancel = cancel;
  ui.onDialogClose = () => {
    ac.abort();
    if (!committed) ui.apply(saved, false);
  };
  globalThis.win2k?.tabs?.(tabList, { signal: ac.signal });
  syncPreview();
});

let clockFlyoutAc: AbortController | null = null;
DIALOG_BUILDERS.set("toggle_clock_flyout", () => {
  const clockBtn = gid("taskbar-clock");
  const close = () => {
    clockFlyoutAc?.abort();
    clockFlyoutAc = null;
    gid("clock-flyout")?.remove();
    clockBtn?.setAttribute("aria-expanded", "false");
    window.ZineUI.closeClock = null;
    return true;
  };
  if (gid("clock-flyout")) {
    close();
    return;
  }
  const ac = new AbortController();
  clockFlyoutAc = ac;
  const svg = svgNode("svg", { class: "clock-flyout-analog", width: "124", height: "124" });
  const timeEl = div({ class: "clock-flyout-time" });
  const calEl = div({ class: "win2k-calendar clock-flyout-cal" });
  const updateTime = () => {
    timeEl.textContent = new Date().toLocaleTimeString();
  };
  updateTime();
  const tid = window.setInterval(updateTime, 1000);
  ac.signal.addEventListener("abort", () => clearInterval(tid));
  document.body.appendChild(
    div(
      {
        id: "clock-flyout",
        class: "win2k-window win2k-flyout clock-flyout",
        role: "dialog",
        "aria-label": "Date and Time",
        onclick: (e) => e.stopPropagation(),
      },
      div({ class: "clock-flyout-side" }, svg, timeEl),
      calEl,
    ),
  );
  globalThis.win2k?.analogClock?.(svg, { live: true, signal: ac.signal });
  globalThis.win2k?.calendar?.(calEl, { signal: ac.signal });
  clockBtn?.setAttribute("aria-expanded", "true");
  window.ZineUI.closeClock = close;
});

DIALOG_BUILDERS.set("open_perf_monitor", () => {
  const ui = window.ZineUI;
  const ac = new AbortController();
  const makeGraph = (title: string) => {
    const svg = svgNode("svg");
    svg.appendChild(svgNode("polyline", { fill: "none", stroke: "#00ff00", "stroke-width": "1.2" }));
    const box = div({ class: "win2k-graph" }, svg);
    return { wrap: div(div({ class: "perf-graph-head" }, title), box), box };
  };
  const gFps = makeGraph("Frame Rate (0–60 FPS)");
  const gKb = makeGraph("Frame Traffic (0–512 KB/s)");
  const rows = ["FPS:", "Traffic:", "Frames:", "Display:", "Theme / CRT:"].map((k) => {
    const v = span({ class: "perf-stat-val" });
    return { el: div({ class: "perf-stat" }, span(k), v), v };
  });

  showOwnDialog(
    "Performance Monitor",
    div(
      { class: "perf-dialog" },
      div({ class: "perf-graphs" }, gFps.wrap, gKb.wrap),
      div(
        { class: "perf-stats" },
        rows.map((r) => r.el),
      ),
      buttonRow(pushButton("Save Screenshot (PNG)", saveGuestScreenshot), defaultButton("Close", hideDialog)),
    ),
  );

  const fpsPlot = globalThis.win2k?.graph?.(gFps.box, { max: 60, step: 3, signal: ac.signal });
  const kbPlot = globalThis.win2k?.graph?.(gKb.box, { max: 512, step: 3, signal: ac.signal });
  const push = (st: any) => {
    fpsPlot?.push?.(st.fps);
    kbPlot?.push?.(st.kbps);
    const values = [
      String(st.fps),
      `${st.kbps} KB/s`,
      String(st.frames),
      `${st.width ?? currentRenderWidth}×${st.height ?? currentRenderHeight}`,
      `${ui.prefs.scheme} / ${ui.prefs.crt}`,
    ];
    for (let i = 0; i < values.length; i++) rows[i].v.textContent = values[i];
  };
  ui.onPerf = push;
  ui.tick();
  ui.onDialogClose = () => {
    ac.abort();
    ui.onPerf = null;
  };
});

window.__zineExtrasReady = true;
if (window.__zineExtrasLoaded) window.__zineExtrasLoaded();
