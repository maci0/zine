/*
 * Runs Win32 programs. Each one is a Guest: zine.wasm32.wasm in its own worker
 * (wasi_worker.js), a window for its screen, and a ring of input events in
 * shared memory.
 */
import * as terminal from "./console.js";
import { menuBar } from "./menu.js";
import { byId, clamp, coarse, glyph, h, icon16, image, plural, prefs } from "./ui.js";
import { unzip } from "./unzip.js";
import { area, createWindow, isSmall, messageBox } from "./wm.js";

const SITE = "site/";
const MAX_GUESTS = 4;
const MAX_GUESTS_SMALL = 2;

// The input ring; wasi_worker.js reads the other end.
const SAB_WRITE_HEAD = 0;
const SAB_READ_HEAD = 1;
const SAB_SLEEP_LOCK = 2;
const SAB_STOP_FLAG = 3;
const SAB_RING_BASE = 4;
const SAB_RING_MASK = 127;
const SAB_HIDDEN_FLAG = 516; // first i32 past the ring
const EVENT_KEY = 1;
const EVENT_MOUSE = 2;

const WM_MOUSEMOVE = 0x0200;
const WM_DOWN = [0x0201, 0x0207, 0x0204]; // left, middle, right
const WM_UP = [0x0202, 0x0208, 0x0205];
const LONG_PRESS = 450;

// A screen that stopped changing is fetched a few times a second, not at full rate. The guest runs on.
const STILL_FRAMES = 30;
const STILL_PAUSE = 100;

export const guests = new Set<Guest>();
/** Fires "change" when a program starts, stops, or reports a new frame rate. */
export const guestEvents = new EventTarget();
const changed = () => guestEvents.dispatchEvent(new Event("change"));
let serial = 0;

export const hasInput = () => typeof SharedArrayBuffer !== "undefined" && window.crossOriginIsolated;

export const settings = { trace: false };

function setStatus(text) {
  byId("status-message").textContent = text;
}

/* --- Files of the site --- */

let wasmModule = null;
const assets = new Map();

function ensureWasmModule() {
  wasmModule ??= loadWasm();
  wasmModule.catch(() => {
    wasmModule = null;
  });
  return wasmModule;
}

async function loadWasm() {
  terminal.print("Loading site/zine.wasm32.wasm...\n", "meta");
  const resp = await fetch(`${SITE}zine.wasm32.wasm`);
  if (!resp.ok) {
    throw new Error(
      `site/zine.wasm32.wasm not found (HTTP ${resp.status}). GitHub Pages builds it; for a local copy run: zig build -Darch=wasm32 -Dbrowser_ui=true -Doptimize=safe`,
    );
  }
  const bytes = await resp.arrayBuffer();
  const module = await WebAssembly.compile(bytes);
  terminal.print(`Loaded zine.wasm32.wasm (${(bytes.byteLength / 1048576).toFixed(2)} MiB).\n`, "meta");
  return module;
}

/* Fetches a file of the site once; `unpack` caches the members of a ZIP. */
function siteAsset(name, unpack) {
  if (!assets.has(name)) {
    const load = async () => {
      const resp = await fetch(SITE + name);
      if (!resp.ok) throw new Error(`${name} not found (HTTP ${resp.status}). The GitHub Pages workflow provides it.`);
      const bytes = new Uint8Array(await resp.arrayBuffer());
      return unpack ? unzip(bytes) : bytes;
    };
    const pending = load();
    assets.set(name, pending);
    pending.catch(() => assets.delete(name));
  }
  return assets.get(name);
}

/* --- Sound --- */

const savedVolume = Number(prefs.get("volume", "1"));
export const sound = {
  muted: prefs.get("muted", "") === "1",
  volume: Number.isFinite(savedVolume) ? clamp(savedVolume, 0, 1) : 1,
  setMuted(muted) {
    this.muted = Boolean(muted);
    prefs.set("muted", this.muted ? "1" : "");
    if (gain) gain.gain.value = this.muted ? 0 : this.volume;
    if (!this.muted) ensureAudio();
  },
  setVolume(level) {
    this.volume = clamp(Number(level) || 0, 0, 1);
    prefs.set("volume", String(this.volume));
    if (gain) gain.gain.value = this.muted ? 0 : this.volume;
    if (!this.muted && this.volume > 0) ensureAudio();
  },
  wake() {
    ensureAudio();
  },
};
let audio = null;
let gain = null;
let audioIdle = 0;

/* A page may only start sound after a click or a key press. */
function ensureAudio() {
  if (!audio) {
    if (typeof AudioContext === "undefined" || !navigator.userActivation?.hasBeenActive) return;
    audio = new AudioContext();
    gain = audio.createGain();
    gain.gain.value = sound.muted ? 0 : sound.volume;
    gain.connect(audio.destination);
  }
  clearTimeout(audioIdle);
  if (audio.state === "suspended") audio.resume().catch(() => {});
}

/* A running context wakes the audio threads even in silence: suspend it once no program is left. */
function rest() {
  if (!audio || guests.size) return;
  clearTimeout(audioIdle);
  audioIdle = setTimeout(() => audio.suspend().catch(() => {}), 500);
}

/* --- Keys --- */

const NAMED_KEYS = {
  ArrowLeft: 0x25,
  ArrowUp: 0x26,
  ArrowRight: 0x27,
  ArrowDown: 0x28,
  Enter: 0x0d,
  NumpadEnter: 0x0d,
  ShiftLeft: 0x10,
  ShiftRight: 0x10,
  ControlLeft: 0x11,
  ControlRight: 0x11,
  AltLeft: 0x12,
  AltRight: 0x12,
  Space: 0x20,
  Backspace: 0x08,
  Tab: 0x09,
  Escape: 0x1b,
  Comma: 0xbc,
  Period: 0xbe,
  Minus: 0xbd,
  Equal: 0xbb,
};

function virtualKey(ev) {
  const code = ev.code || "";
  if (Object.hasOwn(NAMED_KEYS, code)) return NAMED_KEYS[code];
  if (/^Key[A-Z]$/.test(code)) return code.charCodeAt(3);
  if (/^Digit\d$/.test(code)) return code.charCodeAt(5);
  return ev.keyCode || 0;
}

/** A program that runs, or is being loaded. */
export class Guest {
  program: any;
  options: any;
  id: string;
  title: string;
  width: number;
  height: number;
  scale: number;
  fps: number;
  frames: number;
  history: number[];
  started: number;
  held: Set<number>;
  rate: number;
  channels: number;
  bits: number;
  audioAt: number;
  canvas: any;
  context: any;
  note: any;
  screen: any;
  sizePane: any;
  ratePane: any;
  inputPane: any;
  pad: any;
  win: any;
  worker: any;
  ctrl: any;
  ring: any;
  image: any;
  rgba: any;
  paused = false;
  resting = false;
  closed = false;
  exited = false;
  exitCode: any;
  audio: any;
  gain: any;
  [key: string]: any;

  constructor(program: any, options: any = {}) {
    this.program = program;
    this.options = options;
    this.id = `guest-${++serial}`;
    this.title = program.label;
    this.width = 0;
    this.height = 0;
    this.scale = program.scale ?? 0; // 0 picks the largest whole scale that fits
    this.fps = 0;
    this.frames = 0;
    this.history = [];
    this.started = performance.now();
    this.held = new Set();
    this.rate = 44100;
    this.channels = 2;
    this.bits = 16;
    this.audioAt = 0;
    guests.add(this);
    if (program.window) this.openWindow();
    changed();
  }

  /* --- The window --- */

  openWindow() {
    const { program } = this;
    this.canvas = h("canvas", {
      width: 1,
      height: 1,
      tabindex: 0,
      role: "application",
      "aria-label": `${program.label}, program display`,
      "aria-describedby": "guest-keys-hint",
    });
    this.context = this.canvas.getContext("2d");
    this.note = h(
      "div.screen-note",
      { role: "status" },
      h("p", { text: `Loading Zine and ${program.label}...` }),
      h("div.progress.wait", null, h("i.blocks")),
    );
    this.screen = h("div.screen", { style: program.back && `--back:${program.back}` }, this.canvas, this.note);
    this.sizePane = h("span");
    this.ratePane = h("span");
    this.inputPane = h("span");
    this.showInput();
    this.pad = program.pad ? this.makePad() : null;
    this.win = createWindow({
      id: this.id,
      title: this.title,
      icon: program.icon,
      minWidth: 180,
      minHeight: 160,
      place: this.options.place,
      focus: () => this.canvas,
      onSize: () => this.layout(),
      onHide: () => this.syncHidden(),
      onShow: () => this.syncHidden(),
      onClose: () => this.stop(),
      body: [
        this.makeMenu(),
        this.screen,
        this.pad,
        h("div.win2k-statusbar.status", null, this.sizePane, this.ratePane, this.inputPane),
      ].filter(Boolean),
    });
    this.win.el.classList.add("guest");
    this.win.guest = this;
    this.bindInput();
    if (this.options.behind) {
      const front = this.options.behind;
      this.win.open();
      front.activate();
      front.focusInside();
    } else this.win.open(this.options.from);
    if (program.size) this.setSize(program.size[0], program.size[1]);
  }

  makeMenu() {
    const { program } = this;
    const menus = [];
    if (program.menu) {
      menus.push({
        label: program.menu.label,
        items: () =>
          program.menu.items.map((item) => {
            if (!item) return null;
            const [label, key, code, state] = item;
            const checked = state === undefined ? undefined : program.menu.state(this.width) === state;
            return { label, key, checked, radio: true, disabled: !this.view, run: () => this.press(code) };
          }),
      });
    }
    menus.push(
      {
        label: "&View",
        items: () => [
          { label: "&Fit to window", checked: this.scale === 0, radio: true, run: () => this.setScale(0) },
          ...[1, 2, 3, 4].map((n) => ({
            label: `&${n}x`,
            checked: this.scale === n,
            radio: true,
            run: () => this.setScale(n),
          })),
          null,
          ...(this.pad ? [{ label: "&Keypad", checked: !this.pad.hidden, run: () => this.togglePad() }] : []),
          {
            label: "F&ull screen",
            disabled: !document.fullscreenEnabled,
            run: () => this.canvas.requestFullscreen().catch(() => {}),
          },
        ],
      },
      {
        label: "&Program",
        items: () => [
          { label: "&Run again", run: () => launch(program, { ...this.options, replace: this, behind: undefined }) },
          { label: "&Stop", run: () => this.win.close() },
          null,
          { label: "&Output", run: () => terminal.openConsole() },
          { label: "&Keys and controls", href: "#keys" },
        ],
      },
    );
    return menuBar(menus, program.label);
  }

  makePad() {
    const key = (vk: number, label: string, name?: string) => {
      const btn = h("button.pad-btn", {
        "data-vk": vk,
        "aria-label": name ?? null,
        "aria-pressed": "false",
        tabindex: -1,
        text: label,
      });
      const set = (down) => (ev) => {
        ev.preventDefault();
        if (down) btn.setPointerCapture(ev.pointerId);
        btn.setAttribute("aria-pressed", String(down));
        this.key(vk, down);
      };
      btn.addEventListener("pointerdown", set(true));
      btn.addEventListener("pointerup", set(false));
      btn.addEventListener("pointercancel", set(false));
      btn.addEventListener("contextmenu", (ev) => ev.preventDefault());
      return btn;
    };
    const mines = this.program.keys === "mines";
    const pad = h(
      "div.pad",
      { role: "group", "aria-label": "Keypad" },
      h("div.pad-cross", null, key(38, "", "Up"), key(37, "", "Left"), key(39, "", "Right"), key(40, "", "Down")),
      h("div.pad-mid", null, mines ? null : key(16, "Select"), key(13, mines ? "New" : "Start")),
      h("div.pad-ab", null, key(88, mines ? "Flag" : "B"), key(90, mines ? "Dig" : "A")),
    );
    pad.hidden = !coarse;
    return pad;
  }

  togglePad() {
    this.pad.hidden = !this.pad.hidden;
    this.layout();
  }

  setTitle(title) {
    this.title = title || this.program.label;
    this.win?.setTitle(this.title);
    changed();
  }

  setScale(scale) {
    this.scale = scale;
    if (this.win.isMax) {
      this.layout();
      return;
    }
    // The window goes back to the size of its content.
    this.win.rect.w = this.win.rect.h = 0;
    this.win.apply();
    this.layout();
    this.win.arrange();
  }

  /* Whole device pixels per guest pixel, unless that wastes much of the room. */
  static fit(width, height, w, h2) {
    const dpr = window.devicePixelRatio || 1;
    const room = Math.min(width / w, height / h2);
    const whole = Math.floor(room * dpr + 0.001) / dpr;
    return whole > room * 0.7 ? whole : room;
  }

  layout() {
    if (!this.win?.isOpen || !this.width) return;
    const { win, canvas, screen, width, height } = this;
    let scale = this.scale;
    const sized = win.isMax || win.rect.w > 0;
    if (!scale) {
      if (sized) {
        canvas.style.width = canvas.style.height = "1px";
        scale = Guest.fit(screen.clientWidth, screen.clientHeight, width, height);
      } else {
        // Fit inside the work area when the guest window is larger; otherwise scale up crisply.
        const maxW = Math.max(160, area.clientWidth - 24);
        const maxH = Math.max(160, area.clientHeight - 90);
        if (width > maxW || height > maxH) {
          scale = Math.min(maxW / width, maxH / height);
        } else {
          const high = Math.min(430, maxH);
          scale = Math.max(1, Math.floor(Math.min(480 / width, high / height)));
        }
      }
    }
    canvas.style.width = `${width * scale}px`;
    canvas.style.height = `${height * scale}px`;
    const pixels = scale * (window.devicePixelRatio || 1);
    canvas.classList.toggle("smooth", pixels < 3 && Math.abs(pixels - Math.round(pixels)) > 0.01);
    screen.style.overflow = this.scale && sized ? "auto" : "";
    this.sizePane.textContent = `${width} x ${height}${scale === 1 ? "" : `, ${Math.round(scale * 100)}%`}`;
  }

  setSize(w, height) {
    if (!w || !height || (this.width === w && this.height === height)) return;
    if (!this.win) this.openWindow();
    this.width = w;
    this.height = height;
    this.canvas.width = w;
    this.canvas.height = height;
    this.pixels = new ImageData(w, height);
    this.out = new Uint32Array(this.pixels.data.buffer);
    this.drawn = false;
    this.layout();
    // A window of the size of its content stays on the desktop when that grows.
    if (!this.win.moved) this.win.arrange();
  }

  showInput() {
    this.inputPane.replaceChildren(
      hasInput()
        ? h("span", { "data-tooltip": "Keyboard and mouse reach the program", text: "Input ready" })
        : h("button.linklike", {
            text: "Reload for input",
            "data-tooltip": "Keyboard and mouse need one reload of the page",
            onclick: reloadForInput,
          }),
    );
  }

  showRate() {
    const text = this.resting ? "Idle" : this.fps ? `${this.fps} FPS` : "";
    if (this.ratePane.textContent !== text) this.ratePane.textContent = text;
  }

  /* --- Frames --- */

  /* Frames arrive as RGBA from the worker (unchanged frames are skipped off-thread). */
  paint(buffer, w, height, rgba) {
    this.setSize(w, height);
    this.frames++;
    this.count();
    if (this.resting) this.wake();
    this.still = 0;
    this.drawn = true;
    if (!this.note.hidden) this.note.hidden = true;
    if (!rgba) {
      const u32 = new Uint32Array(buffer);
      for (let i = 0; i < u32.length; i++) {
        const p = u32[i];
        u32[i] = (p & 0xff00ff00) | ((p >>> 16) & 0xff) | ((p & 0xff) << 16);
      }
    }
    this.context.putImageData(new ImageData(new Uint8ClampedArray(buffer), w, height), 0, 0);
  }

  slowDown() {
    if (!this.view) return;
    this.resting = true;
    this.syncHidden();
    clearTimeout(this.restTimer);
    this.restTimer = setTimeout(() => this.setHidden(document.hidden || this.win.isMin), STILL_PAUSE);
    this.showRate();
  }

  wake() {
    clearTimeout(this.restTimer);
    this.resting = false;
    this.still = 0;
    this.syncHidden();
  }

  count() {
    this.counted = (this.counted ?? 0) + 1;
    const now = performance.now();
    this.stamp ??= now;
    const passed = now - this.stamp;
    if (passed < 1000) return;
    this.fps = Math.round((this.counted * 1000) / passed);
    this.counted = 0;
    this.stamp = now;
    this.showRate();
    changed();
  }

  /* The worker holds frames back while the flag is set and delivers the latest once it clears. */
  setHidden(hidden) {
    if (!this.view) return;
    Atomics.store(this.view, SAB_HIDDEN_FLAG, hidden ? 1 : 0);
    Atomics.notify(this.view, SAB_SLEEP_LOCK, 1);
  }

  syncHidden() {
    this.setHidden(document.hidden || Boolean(this.win?.isMin) || Boolean(this.resting));
  }

  /* --- Input --- */

  push(kind, a, b, c) {
    const view: Int32Array | null = this.view;
    if (!view) return;
    if (this.resting) this.wake();
    const w = Atomics.load(view, SAB_WRITE_HEAD);
    if (w - Atomics.load(view, SAB_READ_HEAD) >= 120) return;
    const slot = SAB_RING_BASE + (w & SAB_RING_MASK) * 4;
    view[slot] = kind;
    view[slot + 1] = a;
    view[slot + 2] = b;
    view[slot + 3] = c;
    Atomics.store(view, SAB_WRITE_HEAD, w + 1);
    Atomics.notify(view, SAB_SLEEP_LOCK, 1);
  }

  key(vk, down) {
    if (down) this.held.add(vk);
    else this.held.delete(vk);
    this.push(EVENT_KEY, vk, down ? 1 : 0, 0);
  }

  /* One key press from a menu: long enough for programs that poll the keyboard. */
  press(vk) {
    this.key(vk, true);
    setTimeout(() => this.key(vk, false), 60);
  }

  bindInput() {
    const { canvas } = this;
    canvas.addEventListener("keydown", (ev) => {
      if (ev.ctrlKey || ev.metaKey || ev.altKey) return;
      const vk = virtualKey(ev);
      if (!vk || (ev.key === "Tab" && !this.program.tab)) return;
      ev.preventDefault();
      this.key(vk, true);
    });
    canvas.addEventListener("keyup", (ev) => {
      const vk = virtualKey(ev);
      if (vk && this.held.has(vk)) this.key(vk, false);
    });
    // Keys that are down while the focus leaves would stay down in the guest.
    canvas.addEventListener("blur", () => {
      for (const vk of [...this.held]) this.key(vk, false);
    });

    const at = (ev) => {
      const box = canvas.getBoundingClientRect();
      return [
        clamp(Math.floor(((ev.clientX - box.left) / (box.width || 1)) * this.width), 0, this.width - 1),
        clamp(Math.floor(((ev.clientY - box.top) / (box.height || 1)) * this.height), 0, this.height - 1),
      ];
    };
    const send = (message: number, ev: PointerEvent) => {
      const [x, y] = at(ev);
      this.push(EVENT_MOUSE, message, x, y);
    };
    let touch = null; // a finger that has not become a tap, a long press or a drag yet

    canvas.addEventListener("pointerdown", (ev) => {
      canvas.focus({ preventScroll: true });
      canvas.setPointerCapture(ev.pointerId);
      if (ev.pointerType === "mouse") {
        send(WM_DOWN[ev.button] ?? WM_DOWN[0], ev);
        return;
      }
      if (touch) return;
      touch = { x: ev.clientX, y: ev.clientY, ev, dragging: false };
      // A long press is the right button.
      touch.timer = setTimeout(() => {
        send(WM_DOWN[2], ev);
        send(WM_UP[2], ev);
        navigator.vibrate?.(10);
        touch = null;
      }, LONG_PRESS);
    });
    canvas.addEventListener("pointermove", (ev) => {
      if (ev.pointerType === "mouse" || touch?.dragging) {
        send(WM_MOUSEMOVE, ev);
        return;
      }
      if (!touch || Math.hypot(ev.clientX - touch.x, ev.clientY - touch.y) < 10) return;
      clearTimeout(touch.timer);
      touch.dragging = true;
      send(WM_DOWN[0], touch.ev);
      send(WM_MOUSEMOVE, ev);
    });
    const up = (ev) => {
      if (ev.pointerType === "mouse") {
        send(WM_UP[ev.button] ?? WM_UP[0], ev);
        return;
      }
      if (!touch) return;
      clearTimeout(touch.timer);
      if (!touch.dragging) {
        send(WM_MOUSEMOVE, ev);
        send(WM_DOWN[0], ev);
      }
      send(WM_UP[0], ev);
      touch = null;
    };
    canvas.addEventListener("pointerup", up);
    canvas.addEventListener("pointercancel", (ev) => {
      if (touch?.dragging) send(WM_UP[0], ev);
      clearTimeout(touch?.timer);
      touch = null;
    });
    canvas.addEventListener("contextmenu", (ev) => ev.preventDefault());
    canvas.addEventListener("dragstart", (ev) => ev.preventDefault());
  }

  /* --- Life cycle --- */

  async run(files) {
    const { program } = this;
    const [exe, ...args] = program.args;
    const extra = this.options.args ?? [];
    const command = ["zine", ...(program.host ? [exe] : [`/drive_c/${exe}`]), ...args, ...extra];
    terminal.print(`C:\\>${[exe, ...args, ...extra].join(" ")}\n`, "meta");
    try {
      const vfs = {};
      const [module] = await Promise.all([
        ensureWasmModule(),
        ...Object.entries(program.assets ?? {}).map(async ([guest, name]) => {
          vfs[`/drive_c/${guest}`] = await siteAsset(name, false);
        }),
        ...(program.zips ?? []).map(async (name) => {
          for (const [member, bytes] of await siteAsset(name, true)) vfs[`/drive_c/${member}`] = bytes;
        }),
      ]);
      Object.assign(vfs, files);
      if (!guests.has(this)) return; // closed while it was loading
      const env = { PATH: "/drive_c", ZINE_LOG_LEVEL: "error" };
      if (settings.trace) Object.assign(env, { ZINE_TRACE: "1", ZINE_LOG_LEVEL: "warn" });
      setStatus(`Running ${program.label}`);
      ensureAudio();
      this.worker = new Worker(`${SITE}wasi_worker.js?v=2`);
      if (hasInput()) this.view = new Int32Array(new SharedArrayBuffer(4096));
      this.syncHidden();
      this.started = performance.now();
      this.worker.onmessage = (ev) => this.receive(ev.data);
      this.worker.onerror = (ev) => this.fail(`Worker error: ${ev.message}`);
      this.worker.postMessage({ wasmModule: module, args: command, env, files: vfs, inputSab: this.view?.buffer });
      changed();
    } catch (err) {
      if (guests.has(this)) this.fail(err?.message ?? String(err));
    }
  }

  receive(msg) {
    if (!guests.has(this)) return;
    switch (msg.type) {
      case "output":
        terminal.print(msg.text, msg.stream === "stderr" ? "err" : null);
        break;
      case "resolution":
        // A console program reports one too; its window waits for a frame.
        if (this.win) this.setSize(msg.w, msg.h);
        break;
      case "title":
        this.setTitle(msg.title);
        break;
      case "frame":
        this.paint(msg.buffer, msg.w, msg.h, msg.rgba);
        break;
      case "audioFormat":
        this.rate = msg.rate || 44100;
        this.channels = msg.channels || 2;
        this.bits = msg.bits || 16;
        break;
      case "audio":
        this.play(msg.buffer);
        break;
      case "done":
        terminal.print(`\n[Process exited with status ${msg.exitCode} in ${msg.elapsedMs} ms]\n`, "meta");
        setStatus(`${this.program.label} finished (exit ${msg.exitCode}, ${msg.elapsedMs} ms)`);
        this.end();
        if (msg.exitCode !== 0 && !this.drawn && !terminal.inView()) terminal.openConsole();
        break;
      case "error":
        this.fail(`WASM runtime error: ${msg.message}`);
        break;
    }
  }

  play(buffer) {
    if (audio?.state !== "running") {
      ensureAudio();
      return;
    }
    if (this.audioAt > audio.currentTime + 0.25) return;
    const channels = clamp(this.channels, 1, 2);
    const wide = this.bits !== 8;
    const count = Math.floor(buffer.byteLength / (channels * (wide ? 2 : 1)));
    if (count <= 0) return;
    const chunk = audio.createBuffer(channels, count, this.rate);
    const samples = wide ? new Int16Array(buffer, 0, count * channels) : new Uint8Array(buffer);
    const [zero, scale] = wide ? [0, 32768] : [128, 128];
    for (let c = 0; c < channels; c++) {
      const out = chunk.getChannelData(c);
      for (let i = 0; i < count; i++) out[i] = (samples[i * channels + c] - zero) / scale;
    }
    const source = audio.createBufferSource();
    source.buffer = chunk;
    source.connect(gain);
    if (this.audioAt < audio.currentTime) this.audioAt = audio.currentTime + 0.02;
    source.start(this.audioAt);
    this.audioAt += chunk.duration;
  }

  /* The visitor closed the window or ended the task. */
  stop() {
    if (!guests.has(this)) return;
    if (this.view) {
      Atomics.store(this.view, SAB_STOP_FLAG, 1);
      Atomics.notify(this.view, SAB_SLEEP_LOCK, 1);
    }
    if (this.worker) terminal.print(`\n[${this.program.label} stopped]\n`, "err");
    setStatus(`${this.program.label} stopped`);
    this.end();
  }

  end() {
    guests.delete(this);
    clearTimeout(this.restTimer);
    this.worker?.terminate();
    this.worker = null;
    this.view = null;
    this.win?.close();
    rest();
    terminal.promptAgain();
    changed();
  }

  fail(message) {
    terminal.print(`\n[${message}]\n`, "err");
    setStatus(message);
    const { label } = this.program;
    this.end();
    messageBox({ title: label, icon: "stop", text: message });
  }
}

/**
 * Starts a program. `options`: files (guest path to bytes), args, place, from
 * (the rectangle its window grows out of), behind (a window that stays in
 * front), replace (a guest to end first).
 */
export function launch(program: any, options: any = {}) {
  options.replace?.end();
  const limit = isSmall() ? MAX_GUESTS_SMALL : MAX_GUESTS;
  if (guests.size >= limit) {
    messageBox({
      title: program.label,
      icon: "warning",
      text: `${plural(guests.size, "program")} are running, which is as many as this page keeps going at once. Close one of them first.`,
    });
    return null;
  }
  const guest = new Guest(program, options);
  if (!program.window) terminal.openConsole();
  terminal.busy();
  guest.run(options.files ?? {});
  return guest;
}

/* --- Cross-origin isolation --- */

export function reloadForInput() {
  try {
    sessionStorage.removeItem("zine_coi_reloaded");
  } catch {
    // Without session storage the page cannot tell that it reloaded already.
  }
  location.reload();
}

export const inputIcon = () => image(icon16(hasInput() ? "keyboard" : "warning"));

document.addEventListener("visibilitychange", () => {
  for (const guest of guests) guest.syncHidden();
});
