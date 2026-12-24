/*
 * The WASM demo: a Windows 2000 style desktop whose icons run Win32 programs
 * in zine.wasm32.wasm, one at a time, in a Web Worker (wasi_worker.js).
 */
import { unzip } from "./unzip.js";

const SITE = "site/";
const PRIMES_C = `#include <stdio.h>

int main(void)
{
    int n, d, found = 0;

    for (n = 2; found < 25; n++) {
        for (d = 2; d * d <= n; d++)
            if (n % d == 0) break;
        if (d * d > n) {
            printf("%5d", n);
            if (++found % 5 == 0) printf("\\n");
        }
    }
    return 0;
}
`;
const WINDOW_C = `#include <windows.h>

int x = 20, y = 30, dx = 3, dy = 2;

LRESULT CALLBACK WndProc(HWND w, UINT msg, WPARAM wp, LPARAM lp)
{
    RECT r;
    PAINTSTRUCT ps;
    HDC dc;
    HBRUSH red;

    GetClientRect(w, &r);
    switch (msg) {
    case WM_TIMER:
        x += dx;
        y += dy;
        if (x < 0 || x + 40 > r.right) dx = -dx;
        if (y < 0 || y + 40 > r.bottom) dy = -dy;
        InvalidateRect(w, NULL, TRUE);
        return 0;
    case WM_LBUTTONDOWN:
        x = LOWORD(lp) - 20;
        y = HIWORD(lp) - 20;
        return 0;
    case WM_PAINT:
        dc = BeginPaint(w, &ps);
        FillRect(dc, &r, (HBRUSH)GetStockObject(WHITE_BRUSH));
        red = CreateSolidBrush(RGB(200, 30, 30));
        SelectObject(dc, red);
        Ellipse(dc, x, y, x + 40, y + 40);
        SelectObject(dc, GetStockObject(BLACK_BRUSH));
        DeleteObject(red);
        DrawTextA(dc, "Compiled by TCC in your browser", -1, &r, DT_CENTER);
        EndPaint(w, &ps);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcA(w, msg, wp, lp);
}

int WINAPI WinMain(HINSTANCE inst, HINSTANCE prev, LPSTR cmd, int show)
{
    WNDCLASSA wc = {0};
    MSG msg;
    HWND w;

    wc.lpfnWndProc = WndProc;
    wc.hInstance = inst;
    wc.lpszClassName = "Ball";
    RegisterClassA(&wc);
    w = CreateWindowA("Ball", "Ball", WS_POPUP | WS_VISIBLE,
                      0, 0, 240, 160, NULL, NULL, inst, NULL);
    SetTimer(w, 1, 30, NULL);
    while (GetMessage(&msg, NULL, 0, 0) > 0)
        DispatchMessage(&msg);
    return 0;
}
`;
const QUERY_SQL = `CREATE TABLE release(name TEXT, year INT, bits INT);
INSERT INTO release VALUES
  ('Windows 3.1', 1992, 16),
  ('Windows NT 4.0', 1996, 32),
  ('Windows 98', 1998, 32),
  ('Windows 2000', 2000, 32);

.headers on
.mode column
.width 16 6 6
SELECT * FROM release WHERE bits = 32 ORDER BY year;
SELECT sqlite_version() AS sqlite, count(*) AS n FROM release;
`;

const gameBoy = (rom, label) => ({
  label,
  icon: "gb",
  window: true,
  pad: true,
  assets: { "gbemu.exe": "gbemu.exe", [rom]: rom },
  args: ["gbemu.exe", "C:\\" + rom],
});

/*
 * `assets` maps a guest name to a file of the site, `zips` lists archives to
 * unpack into C:\, `sources` are editable files, of which one is written to
 * C:\ as `sourceName` for the run.
 */
const PROGRAMS = [
  { label: "Minesweeper", icon: "mines", window: true, pad: true, assets: { "mines.exe": "mines.exe" }, args: ["mines.exe"] },
  { label: "Plasma", icon: "plasma", window: true, assets: { "plasma.exe": "plasma.exe" }, args: ["plasma.exe"] },
  gameBoy("2048.gb", "2048"),
  gameBoy("tobu.gb", "Tobu Tobu Girl"),
  gameBoy("libbet.gb", "Libbet"),
  {
    label: "Tiny C Compiler",
    icon: "tcc",
    zips: ["tcc-0.9.27-win32-bin.zip"],
    args: ["tcc/tcc.exe", "-run", "C:\\main.c"],
    sourceName: "main.c",
    sources: { "primes.c (console)": PRIMES_C, "ball.c (window)": WINDOW_C },
  },
  {
    label: "SQLite",
    icon: "sqlite",
    zips: ["sqlite-shell-win32-x86-3071700.zip"],
    args: ["sqlite3.exe", "-batch", "-init", "C:\\query.sql", ":memory:", ".exit"],
    sourceName: "query.sql",
    sources: { "query.sql": QUERY_SQL },
  },
  { label: "Console demo", icon: "console", assets: { "demo.exe": "demo.exe" }, args: ["demo.exe"] },
];

let cachedWasmModule = null;
const cachedAssets = new Map();
let activeWorker = null;
let activeInputView = null;
let launches = 0;
let displayScale = 0; // 0 picks the largest whole scale that fits
let guestWidth = 160;
let guestHeight = 144;
let fpsCount = 0;
let fpsStamp = 0;
let lastFps = 0;
let audioCtx = null;
let audioRate = 44100;
let audioChannels = 2;
let audioBits = 16;
let audioNextTime = 0;
let audioIdleTimer = 0;
const userFiles = new Map(); // guest path to bytes
let sourceProgram = null;
const editedSources = new Map(); // source title to edited text
let frontmost = 0;

const SAB_WRITE_HEAD = 0;
const SAB_READ_HEAD = 1;
const SAB_SLEEP_LOCK = 2;
const SAB_STOP_FLAG = 3;
const SAB_RING_BASE = 4;
const SAB_RING_MASK = 127;
const SAB_HIDDEN_FLAG = 516; // first i32 past the ring
const EVENT_KEY = 1;
const EVENT_MOUSE = 2;

const $ = (id) => document.getElementById(id);

function setStatus(msg) {
  $("status-message").textContent = msg;
}

function makeElement(tag, className, text) {
  const el = document.createElement(tag);
  if (className) el.className = className;
  if (text) el.textContent = text;
  return el;
}

// --- Windows ---

const windowOf = (name) => $("win-" + name);
const taskOf = (name) => document.querySelector('.task-btn[data-window="' + name + '"]');

/* Taskbar buttons follow the windows: hidden means closed, "minimized" keeps its button. */
function syncTasks() {
  document.querySelectorAll(".desk-window").forEach((win) => {
    const task = taskOf(win.dataset.window);
    const shown = !win.hidden && !win.classList.contains("minimized");
    task.hidden = win.hidden;
    task.setAttribute("aria-pressed", String(shown && win.classList.contains("active")));
  });
}

function raiseWindow(name) {
  const win = windowOf(name);
  document.querySelectorAll(".desk-window").forEach((w) => {
    w.classList.toggle("active", w === win);
  });
  win.style.zIndex = String(++frontmost);
  syncTasks();
}

function openWindow(name) {
  const win = windowOf(name);
  win.hidden = false;
  win.classList.remove("minimized");
  raiseWindow(name);
  // Stacked windows (narrow screens) may open below the fold.
  if (getComputedStyle(win).position !== "absolute") win.scrollIntoView({ block: "nearest" });
}

function hideWindow(name, minimize) {
  const win = windowOf(name);
  win.classList.remove("active");
  if (minimize) win.classList.add("minimized");
  else win.hidden = true;
  if (name === "guest" && !minimize) stopDemoWorker();
  syncTasks();
}

function bindWindow(win) {
  const name = win.dataset.window;
  const bar = win.querySelector(".desk-titlebar");
  win.addEventListener("pointerdown", () => raiseWindow(name));
  win.querySelector("[data-act=min]").addEventListener("click", () => hideWindow(name, true));
  win.querySelector("[data-act=close]").addEventListener("click", () => hideWindow(name, false));

  let grab = null;
  bar.addEventListener("pointerdown", (ev) => {
    // Stacked windows (narrow screens) do not move.
    if (ev.button !== 0 || ev.target.closest("button") || getComputedStyle(win).position !== "absolute") return;
    grab = { x: ev.clientX - win.offsetLeft, y: ev.clientY - win.offsetTop };
    bar.setPointerCapture(ev.pointerId);
  });
  bar.addEventListener("pointermove", (ev) => {
    if (!grab) return;
    const desk = $("desk-area");
    // A strip of the title bar always stays reachable.
    const x = Math.max(80 - win.offsetWidth, Math.min(desk.clientWidth - 80, ev.clientX - grab.x));
    const y = Math.max(0, Math.min(desk.clientHeight - bar.offsetHeight, ev.clientY - grab.y));
    win.style.left = x + "px";
    win.style.top = y + "px";
  });
  const drop = () => {
    grab = null;
  };
  bar.addEventListener("pointerup", drop);
  bar.addEventListener("pointercancel", drop);
}

// --- Console ---

let consoleScrollPending = false;

function appendConsole(text, cls) {
  const el = $("demo-console");
  el.append(cls ? makeElement("span", cls, text) : text);
  // Reading scrollHeight lays the page out; once per frame is enough for a
  // guest that prints a line at a time.
  if (consoleScrollPending) return;
  consoleScrollPending = true;
  requestAnimationFrame(() => {
    consoleScrollPending = false;
    el.scrollTop = el.scrollHeight;
  });
}

function updateInputBadge() {
  const badge = $("demo-input-badge");
  const reloadBtn = $("demo-enable-input");
  if (!badge || !reloadBtn) return;
  if (typeof SharedArrayBuffer !== "undefined" && window.crossOriginIsolated) {
    badge.textContent = "Input Ready (SAB)";
    reloadBtn.classList.add("hidden");
  } else {
    badge.textContent = "Display Only (No SAB)";
    reloadBtn.classList.remove("hidden");
  }
}

async function initCrossOriginIsolation() {
  updateInputBadge();
  if (window.crossOriginIsolated) return;
  if (!("serviceWorker" in navigator)) return;
  try {
    const reg = await navigator.serviceWorker.register("./coi-sw.js");
    const tryReloadOnce = () => {
      if (window.crossOriginIsolated) return;
      if (sessionStorage.getItem("zine_coi_reloaded") === "1") return;
      sessionStorage.setItem("zine_coi_reloaded", "1");
      window.location.reload();
    };
    if (reg.active && !navigator.serviceWorker.controller) {
      tryReloadOnce();
    }
    reg.addEventListener("updatefound", () => {
      const sw = reg.installing;
      if (!sw) return;
      sw.addEventListener("statechange", () => {
        if (sw.state === "activated") {
          tryReloadOnce();
        }
      });
    });
  } catch (_err) {
    // Service workers are unavailable on file:// or restricted contexts; display still works.
  }
}

function pushInputEvent(kind, a, b, c) {
  if (!activeInputView) return;
  const w = Atomics.load(activeInputView, SAB_WRITE_HEAD);
  const r = Atomics.load(activeInputView, SAB_READ_HEAD);
  if (w - r >= 120) return;
  const slot = SAB_RING_BASE + (w & SAB_RING_MASK) * 4;
  activeInputView[slot] = kind;
  activeInputView[slot + 1] = a;
  activeInputView[slot + 2] = b;
  activeInputView[slot + 3] = c;
  Atomics.store(activeInputView, SAB_WRITE_HEAD, w + 1);
  Atomics.notify(activeInputView, SAB_SLEEP_LOCK, 1);
}

// The worker holds frames back while the tab is hidden. The wake lets a
// sleeping guest deliver the held one as soon as the tab is shown again.
function syncHiddenFlag() {
  if (!activeInputView) return;
  Atomics.store(activeInputView, SAB_HIDDEN_FLAG, document.hidden ? 1 : 0);
  Atomics.notify(activeInputView, SAB_SLEEP_LOCK, 1);
}

function applyCanvasScale() {
  const canvas = $("demo-canvas");
  let scale = displayScale;
  if (!scale) {
    scale = Math.max(1, Math.min(4, Math.floor(480 / guestWidth), Math.floor(440 / guestHeight)));
  }
  canvas.style.width = guestWidth * scale + "px";
  canvas.style.aspectRatio = guestWidth + " / " + guestHeight;
  document.querySelectorAll(".demo-scale-btn").forEach((btn) => {
    btn.setAttribute("aria-pressed", String(Number(btn.dataset.scale) === scale));
  });
}

function setGuestSize(w, h) {
  const canvas = $("demo-canvas");
  if (canvas.width === w && canvas.height === h && guestWidth === w && guestHeight === h) return;
  guestWidth = w;
  guestHeight = h;
  canvas.width = w;
  canvas.height = h;
  applyCanvasScale();
  updateGuestStats();
}

/* The guest's surface is BGRA and ImageData is RGBA. */
function paintFrame(ctx, buffer, w, h) {
  const data = new Uint8ClampedArray(buffer);
  for (let i = 0; i < data.length; i += 4) {
    const blue = data[i];
    data[i] = data[i + 2];
    data[i + 2] = blue;
  }
  ctx.putImageData(new ImageData(data, w, h), 0, 0);
}

function updateGuestStats() {
  const el = $("demo-win-stats");
  el.textContent = guestWidth + "x" + guestHeight + (lastFps > 0 ? " | " + lastFps + " FPS" : "");
}

function ensureAudioContext() {
  if (!audioCtx && typeof AudioContext !== "undefined") {
    audioCtx = new AudioContext();
    audioNextTime = audioCtx.currentTime;
  }
  if (audioCtx) {
    clearTimeout(audioIdleTimer);
    audioCtx.resume().catch(() => {});
  }
}

// A running AudioContext wakes the audio threads for every render quantum,
// even with nothing to play. Suspend it once the queued samples are out.
function suspendAudioWhenDrained() {
  if (!audioCtx) return;
  clearTimeout(audioIdleTimer);
  const queuedMs = Math.max(0, audioNextTime - audioCtx.currentTime) * 1000;
  audioIdleTimer = setTimeout(() => audioCtx.suspend().catch(() => {}), queuedMs);
}

function playPcmChunk(arrayBuffer) {
  if (!audioCtx || audioCtx.state !== "running") return;
  const ch = Math.max(1, Math.min(audioChannels, 2));
  const bps = audioBits === 8 ? 1 : 2;
  const bytes = new Uint8Array(arrayBuffer);
  const frames = Math.floor(bytes.length / (ch * bps));
  if (frames <= 0) return;

  const buf = audioCtx.createBuffer(ch, frames, audioRate || 44100);
  const samples = bps === 2 ? new Int16Array(arrayBuffer, 0, frames * ch) : bytes;
  const [zero, scale] = bps === 2 ? [0, 32768] : [128, 128];
  for (let c = 0; c < ch; c++) {
    const out = buf.getChannelData(c);
    for (let i = 0; i < frames; i++) out[i] = (samples[i * ch + c] - zero) / scale;
  }

  const src = audioCtx.createBufferSource();
  src.buffer = buf;
  src.connect(audioCtx.destination);
  const now = audioCtx.currentTime;
  if (audioNextTime < now) audioNextTime = now + 0.02;
  src.start(audioNextTime);
  audioNextTime += buf.duration;
}

function releaseWorker(worker) {
  worker.terminate();
  if (activeWorker === worker) {
    activeWorker = null;
    activeInputView = null;
    suspendAudioWhenDrained();
  }
  $("demo-stop").disabled = true;
}

function stopDemoWorker() {
  if (activeWorker) {
    if (activeInputView) {
      Atomics.store(activeInputView, SAB_STOP_FLAG, 1);
      Atomics.notify(activeInputView, SAB_SLEEP_LOCK, 1);
    }
    releaseWorker(activeWorker);
    lastFps = 0;
    updateGuestStats();
    appendConsole("\n[Worker terminated by user]\n", "console-err");
    setStatus("WASM worker stopped");
  }
}

async function ensureWasmModule() {
  if (cachedWasmModule) return cachedWasmModule;
  setStatus("Downloading zine.wasm32.wasm...");
  appendConsole("Loading site/zine.wasm32.wasm...\n", "console-meta");
  const resp = await fetch(SITE + "zine.wasm32.wasm");
  if (!resp.ok) {
    throw new Error(
      "site/zine.wasm32.wasm not found (HTTP " +
        resp.status +
        "). Built automatically by GitHub Pages, or build locally with: zig build -Darch=wasm32 -Dbrowser_ui=true -Doptimize=safe"
    );
  }
  const bytes = await resp.arrayBuffer();
  cachedWasmModule = await WebAssembly.compile(bytes);
  appendConsole("Loaded zine.wasm32.wasm (" + (bytes.byteLength / 1048576).toFixed(2) + " MiB).\n", "console-meta");
  return cachedWasmModule;
}

/* Fetches a file of the site once; `unpack` caches the result of a ZIP. */
function siteAsset(name, unpack) {
  if (!cachedAssets.has(name)) {
    const load = async () => {
      const resp = await fetch(SITE + name);
      if (!resp.ok) throw new Error(name + " not found (HTTP " + resp.status + "). The GitHub Pages workflow provides it.");
      const bytes = new Uint8Array(await resp.arrayBuffer());
      return unpack ? unzip(bytes) : bytes;
    };
    const pending = load();
    cachedAssets.set(name, pending);
    pending.catch(() => cachedAssets.delete(name));
  }
  return cachedAssets.get(name);
}

async function runWasmCommand(args, files, program) {
  const launch = ++launches;
  stopDemoWorker();
  ensureAudioContext();
  $("demo-console").textContent = "";
  appendConsole("C:\\> " + args.slice(1).join(" ").replace("/drive_c/", "") + "\n", "console-meta");
  $("demo-pad").hidden = !program.pad;
  $("demo-win-title").textContent = program.label;
  openWindow("console");
  const canvas = $("demo-canvas");
  const ctx = canvas.getContext("2d");
  ctx.clearRect(0, 0, canvas.width, canvas.height);
  // A program built from the editor shows its window beside the editor.
  windowOf("guest").classList.toggle("beside", Boolean(program.sources));
  if (program.window) openWindow("guest");
  try {
    const wasmModule = await ensureWasmModule();
    const vfs = {};
    await Promise.all([
      ...Object.entries(program.assets || {}).map(async ([guest, name]) => {
        vfs["/drive_c/" + guest] = await siteAsset(name, false);
      }),
      ...(program.zips || []).map(async (name) => {
        for (const [member, bytes] of await siteAsset(name, true)) vfs["/drive_c/" + member] = bytes;
      }),
    ]);
    Object.assign(vfs, files);
    // Another program was started while this one was loading.
    if (launch !== launches) return;

    const env = { PATH: "/drive_c", ZINE_LOG_LEVEL: "error" };
    if ($("demo-trace").checked) Object.assign(env, { ZINE_TRACE: "1", ZINE_LOG_LEVEL: "warn" });
    setStatus("Running " + program.label + " in WebAssembly...");
    const worker = new Worker(SITE + "wasi_worker.js");
    activeWorker = worker;
    $("demo-stop").disabled = false;

    activeInputView = null;
    if (typeof SharedArrayBuffer !== "undefined" && window.crossOriginIsolated) {
      activeInputView = new Int32Array(new SharedArrayBuffer(4096));
      syncHiddenFlag();
    }
    fpsCount = 0;
    fpsStamp = performance.now();
    lastFps = 0;
    updateGuestStats();

    let drewFrame = false;
    worker.onmessage = (ev) => {
      const msg = ev.data;
      if (msg.type === "output") {
        appendConsole(msg.text, msg.stream === "stderr" ? "console-err" : null);
      } else if (msg.type === "resolution") {
        setGuestSize(msg.w || 160, msg.h || 144);
      } else if (msg.type === "title") {
        $("demo-win-title").textContent = msg.title || program.label;
      } else if (msg.type === "frame") {
        if (!drewFrame) {
          drewFrame = true;
          if (windowOf("guest").hidden) openWindow("guest");
        }
        setGuestSize(msg.w, msg.h);
        paintFrame(ctx, msg.buffer, msg.w, msg.h);
        fpsCount++;
        const now = performance.now();
        if (now - fpsStamp >= 1000) {
          lastFps = Math.round((fpsCount * 1000) / (now - fpsStamp));
          fpsCount = 0;
          fpsStamp = now;
          updateGuestStats();
        }
      } else if (msg.type === "audioFormat") {
        audioRate = msg.rate || 44100;
        audioChannels = msg.channels || 2;
        audioBits = msg.bits || 16;
      } else if (msg.type === "audio") {
        playPcmChunk(msg.buffer);
      } else if (msg.type === "done") {
        appendConsole("\n[Process exited with status " + msg.exitCode + " in " + msg.elapsedMs + " ms]\n", "console-meta");
        setStatus(program.label + " finished (exit " + msg.exitCode + ", " + msg.elapsedMs + " ms)");
        releaseWorker(worker);
        hideWindow("guest", false);
      } else if (msg.type === "error") {
        fail("WASM runtime error: " + msg.message, worker);
      }
    };
    worker.onerror = (ev) => fail("Worker error: " + ev.message, worker);
    worker.postMessage({ wasmModule, args, env, files: vfs, inputSab: activeInputView?.buffer });
    if (program.window) canvas.focus();
  } catch (err) {
    if (launch === launches) fail(err?.message ?? String(err), null);
  }
}

function fail(message, worker) {
  appendConsole("\n[" + message + "]\n", "console-err");
  setStatus(message);
  if (worker) releaseWorker(worker);
  openWindow("console");
}

const NAMED_KEYS = {
  ArrowLeft: 0x25, ArrowUp: 0x26, ArrowRight: 0x27, ArrowDown: 0x28,
  Enter: 0x0D, NumpadEnter: 0x0D, ShiftLeft: 0x10, ShiftRight: 0x10,
  Space: 0x20, Backspace: 0x08, Tab: 0x09, Escape: 0x1B,
};

function mapKeyToVk(ev) {
  const code = ev.code || "";
  if (Object.hasOwn(NAMED_KEYS, code)) return NAMED_KEYS[code];
  if (code.startsWith("Key") && code.length === 4) {
    return code.charCodeAt(3);
  }
  if (code.startsWith("Digit") && code.length === 6) {
    return code.charCodeAt(5);
  }
  return ev.keyCode || 0;
}

// --- Programs ---

const baseName = (path) => path.slice(path.lastIndexOf("/") + 1);

/* What a file added by the visitor runs as, or null for a plain file. */
function userProgram(path) {
  const guest = path.replace("/drive_c/", "");
  if (/\.exe$/i.test(guest)) return { label: baseName(guest), icon: "exe", user: true, args: [guest] };
  if (/\.gbc?$/i.test(guest)) {
    const dosPath = "C:\\" + guest.replaceAll("/", "\\");
    return { label: baseName(guest), icon: "gb", user: true, window: true, pad: true, assets: { "gbemu.exe": "gbemu.exe" }, args: ["gbemu.exe", dosPath] };
  }
  return null;
}

function launchProgram(program) {
  closeStartMenu();
  if (program.sources && sourceProgram !== program) {
    showSources(program);
    return;
  }
  if (program.sources) openWindow("source");
  startProgram(program);
}

function startProgram(program) {
  const files = program.user ? Object.fromEntries(userFiles) : {};
  if (program.sources) {
    files["/drive_c/" + program.sourceName] = new TextEncoder().encode($("source-text").value);
  }
  const [exe, ...args] = program.args;
  if (program.user) args.push(...$("demo-args").value.trim().split(/\s+/).filter(Boolean));
  runWasmCommand(["zine", "/drive_c/" + exe, ...args], files, program);
}

function showSources(program) {
  sourceProgram = program;
  $("source-title").textContent = program.label;
  $("source-pick").replaceChildren(...Object.keys(program.sources).map((title) => new Option(title, title)));
  showSource();
  windowOf("guest").removeAttribute("style");
  openWindow("source");
  startProgram(program);
}

function showSource() {
  const title = $("source-pick").value;
  $("source-text").value = editedSources.get(title) ?? sourceProgram.sources[title];
}

function makeIcon(program) {
  const icon = makeElement("button", "desk-icon");
  icon.type = "button";
  const img = makeElement("img");
  img.src = SITE + "icons/" + program.icon + ".svg";
  img.alt = "";
  img.draggable = false;
  icon.append(img, makeElement("span", "", program.label));
  // One tap, or Enter, starts a program; a mouse needs the double click.
  let touched = false;
  icon.addEventListener("pointerdown", (ev) => {
    touched = ev.pointerType !== "mouse";
  });
  icon.addEventListener("click", (ev) => {
    if (touched || ev.detail === 0) launchProgram(program);
  });
  icon.addEventListener("dblclick", () => {
    if (!touched) launchProgram(program);
  });
  return icon;
}

function renderPrograms() {
  const added = [...userFiles.keys()].sort().map(userProgram).filter(Boolean);
  $("desk-icons").replaceChildren(...[...PROGRAMS, ...added].map(makeIcon));
  $("start-programs").replaceChildren(
    ...[...PROGRAMS, ...added].map((program) => {
      const item = makeElement("button", "start-item", program.label);
      item.type = "button";
      item.addEventListener("click", () => launchProgram(program));
      return item;
    })
  );
  $("demo-file-list").textContent = userFiles.size
    ? "In C:\\: " + [...userFiles.keys()].sort().slice(0, 40).map((p) => p.replace("/drive_c/", "")).join(", ") + (userFiles.size > 40 ? ", and " + (userFiles.size - 40) + " more" : "")
    : "No files of yours in C:\\ yet.";
}

function closeStartMenu() {
  $("start-menu").hidden = true;
  $("start-btn").setAttribute("aria-expanded", "false");
}

async function addUserFiles(list) {
  for (const file of list) {
    const bytes = new Uint8Array(await file.arrayBuffer());
    try {
      if (/\.zip$/i.test(file.name)) {
        for (const [member, data] of await unzip(bytes)) userFiles.set("/drive_c/" + member, data);
      } else {
        userFiles.set("/drive_c/" + file.name, bytes);
      }
      setStatus("Added " + file.name + " to C:\\. Double-click its icon to run it.");
    } catch (err) {
      openWindow("console");
      appendConsole("[" + file.name + ": " + err.message + "]\n", "console-err");
    }
  }
  renderPrograms();
}

// --- Bindings ---

function bindDesktop() {
  document.querySelectorAll(".desk-window").forEach(bindWindow);
  document.querySelectorAll(".task-btn").forEach((task) => {
    const name = task.dataset.window;
    task.addEventListener("click", () => {
      const win = windowOf(name);
      if (win.classList.contains("active")) hideWindow(name, true);
      else openWindow(name);
    });
  });

  $("start-btn").addEventListener("click", () => {
    const menu = $("start-menu");
    menu.hidden = !menu.hidden;
    $("start-btn").setAttribute("aria-expanded", String(!menu.hidden));
  });
  document.addEventListener("pointerdown", (ev) => {
    if (!ev.target.closest("#start-menu, #start-btn")) closeStartMenu();
  });
  $("start-menu").addEventListener("keydown", (ev) => {
    if (ev.key !== "Escape") return;
    closeStartMenu();
    $("start-btn").focus();
  });
  $("demo-run-version").addEventListener("click", () => {
    closeStartMenu();
    runWasmCommand(["zine", "--version"], {}, { label: "zine --version" });
  });

  const tick = () => {
    $("desk-clock").textContent = new Date().toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  };
  tick();
  setInterval(tick, 10000);

  $("source-pick").addEventListener("change", showSource);
  $("source-text").addEventListener("input", () => editedSources.set($("source-pick").value, $("source-text").value));
  $("source-reset").addEventListener("click", () => {
    editedSources.delete($("source-pick").value);
    showSource();
  });
  $("source-run").addEventListener("click", () => startProgram(sourceProgram));

  $("demo-file-input").addEventListener("change", async (ev) => {
    await addUserFiles([...ev.target.files]);
    ev.target.value = "";
  });
  const desk = $("desk");
  desk.addEventListener("dragover", (ev) => ev.preventDefault());
  desk.addEventListener("drop", (ev) => {
    ev.preventDefault();
    addUserFiles([...ev.dataTransfer.files]);
  });
  $("demo-clear-files").addEventListener("click", () => {
    userFiles.clear();
    renderPrograms();
  });

  $("demo-stop").addEventListener("click", stopDemoWorker);
  $("demo-enable-input").addEventListener("click", () => {
    sessionStorage.removeItem("zine_coi_reloaded");
    window.location.reload();
  });
  document.querySelectorAll(".demo-scale-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      displayScale = Number(btn.dataset.scale);
      applyCanvasScale();
      $("demo-canvas").focus();
    });
  });
}

function bindGuestInput() {
  const canvas = $("demo-canvas");
  const handleKey = (isDown) => (ev) => {
    if (!activeWorker) return;
    // Keys belong to the guest unless a control of the page has the focus.
    const focused = document.activeElement;
    if (focused !== null && focused !== document.body && focused !== canvas) return;
    if ($("view-demo").classList.contains("hidden")) return;
    const vk = mapKeyToVk(ev);
    if (!vk) return;
    if ([0x25, 0x26, 0x27, 0x28, 0x20, 0x09].includes(vk)) {
      ev.preventDefault();
    }
    pushInputEvent(EVENT_KEY, vk, isDown ? 1 : 0, 0);
  };
  window.addEventListener("keydown", handleKey(true));
  window.addEventListener("keyup", handleKey(false));

  const mapMouse = (ev) => {
    const rect = canvas.getBoundingClientRect();
    const x = Math.max(0, Math.min(guestWidth - 1, Math.floor(((ev.clientX - rect.left) / (rect.width || 1)) * guestWidth)));
    const y = Math.max(0, Math.min(guestHeight - 1, Math.floor(((ev.clientY - rect.top) / (rect.height || 1)) * guestHeight)));
    return [x, y];
  };
  const sendMouse = (ev, msg) => {
    if (activeWorker) pushInputEvent(EVENT_MOUSE, msg, ...mapMouse(ev));
  };
  canvas.addEventListener("mousemove", (ev) => sendMouse(ev, 0x0200));
  canvas.addEventListener("mousedown", (ev) => {
    canvas.focus();
    sendMouse(ev, ev.button === 2 ? 0x0204 : 0x0201);
  });
  canvas.addEventListener("mouseup", (ev) => sendMouse(ev, ev.button === 2 ? 0x0205 : 0x0202));
  canvas.addEventListener("contextmenu", (ev) => ev.preventDefault());

  document.querySelectorAll(".pad-btn").forEach((btn) => {
    const vk = Number(btn.dataset.vk) || 0;
    const press = (ev) => {
      ev.preventDefault();
      btn.setAttribute("aria-pressed", "true");
      pushInputEvent(EVENT_KEY, vk, 1, 0);
    };
    const release = (ev) => {
      ev.preventDefault();
      btn.setAttribute("aria-pressed", "false");
      pushInputEvent(EVENT_KEY, vk, 0, 0);
    };
    btn.addEventListener("pointerdown", press);
    btn.addEventListener("pointerup", release);
    btn.addEventListener("pointerleave", release);
    btn.addEventListener("pointercancel", release);
  });
}

initCrossOriginIsolation();
document.addEventListener("visibilitychange", syncHiddenFlag);
bindDesktop();
bindGuestInput();
renderPrograms();
applyCanvasScale();
syncTasks();
