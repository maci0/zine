/*
 * The window manager. A window is a <section class="window"> in #windows, from
 * the page or built by createWindow(). It is closed ([hidden]), minimized
 * (.min), maximized (.max) or normal; on small screens every resizable window
 * is maximized.
 */
import { menuIsOpen, openMenu } from "./menu.js";
import { byId, clamp, cssUrl, h, icon16, icon32, image, prefs, reducedMotion } from "./ui.js";

export const area = byId("main-content");
const layer = byId("windows");
const small = matchMedia("(max-width: 640px), (max-height: 480px)");
export const isSmall = () => small.matches;

/**
 * Fires "change" whenever a window opens, closes, moves in the order or is
 * renamed, and "close" with the id of the window as its detail.
 */
export const events = new EventTarget();
const changed = () => events.dispatchEvent(new Event("change"));

export const windows = []; // every open window, the frontmost last
const all = new Map();
export const findWindow = (id) => all.get(id);
export const activeWindow = () => windows.find((w) => w.el.classList.contains("active"));

let depth = 10;
const THRESHOLD = 3;
const ICONS = 160; // the width the desktop icons take
const GAP = 12;
const KEEP = 80; // pixels of a caption that always stay reachable

export class Window {
  /**
   * `opts`: id, title, icon, body (elements), width, height, minWidth,
   * minHeight, place(area) for a first position, dialog (fixed size, no
   * taskbar button of its own), owner, modal, minimize, taskbar, focus()
   * returning what gets the focus, onClose() (false keeps it open), onSize(),
   * keep (closing hides it for the next open()).
   */
  constructor(opts, el) {
    this.opts = opts;
    this.id = opts.id;
    this.resizable = !opts.dialog && opts.resizable !== false;
    this.moved = false;
    this.rect = { x: 0, y: 0, w: opts.width, h: opts.height };
    this.el = el ?? h("section.window");
    this.build(opts);
    all.set(this.id, this);
  }

  build(opts) {
    const { el } = this;
    el.hidden = true;
    el.classList.add("managed");
    el.tabIndex = -1;
    el.id ||= `win-${opts.id}`;
    let bar = el.querySelector(":scope > .caption");
    if (!bar) {
      bar = h("header.caption", null, h("h2.caption-text", { id: `${el.id}-title` }));
      el.prepend(bar);
    }
    this.caption = bar;
    this.titleEl = bar.querySelector(".caption-text");
    this.titleEl.id ||= `${el.id}-title`;
    el.setAttribute("aria-labelledby", this.titleEl.id);
    if (opts.dialog) {
      el.setAttribute("role", "dialog");
      el.classList.add("dialog", "fixed");
      if (opts.modal) el.setAttribute("aria-modal", "true");
    }
    if (!this.resizable) el.classList.add("fixed");
    if (!opts.dialog) {
      this.sys = h("button.caption-icon", {
        "aria-label": "System menu",
        "aria-haspopup": "menu",
        "data-menu-owner": true,
        onclick: () => this.systemMenu(),
        ondblclick: () => this.close(),
      });
      bar.prepend(this.sys);
    }
    const buttons = h("span.caption-buttons");
    const add = (act, label, run) =>
      buttons.append(h("button.cap-btn", { "data-act": act, "aria-label": label, tabindex: -1, onclick: run }));
    if (!opts.dialog && opts.minimize !== false) add("min", "Minimize", () => this.minimize());
    if (this.resizable) add("max", "Maximize", () => this.toggleMax());
    add("close", "Close", () => this.close());
    bar.append(buttons);

    let body = el.querySelector(":scope > .window-body");
    if (!body) {
      body = h("div.window-body");
      el.append(body);
    }
    this.body = body;
    if (opts.body) body.append(...[opts.body].flat());
    if (this.resizable) for (const dir of ["n", "s", "w", "e", "nw", "ne", "sw", "se"]) this.bindGrab(dir);

    this.setTitle(opts.title);
    this.setIcon(opts.icon);
    this.bindCaption();
    el.addEventListener("pointerdown", () => this.activate(), true);
    el.addEventListener("focusin", (ev) => {
      if (ev.target === el) this.focusInside();
      else {
        if (!this.caption.contains(ev.target)) this.lastFocus = ev.target;
        this.activate();
      }
    });
    el.addEventListener("keydown", (ev) => {
      if (ev.key === "Escape" && opts.dialog && !ev.defaultPrevented) {
        ev.preventDefault();
        this.close();
      } else if (ev.key === "Enter" && opts.dialog && ev.target.matches("input, select")) {
        ev.preventDefault(); // or the same key press works the button that gets the focus next
        el.querySelector(".btn.default:not(:disabled)")?.click();
      } else if (ev.key === "F10" && !ev.shiftKey) {
        const menu = el.querySelector(".menubar");
        if (!menu) return;
        ev.preventDefault();
        menu.focusFirst();
      } else if (ev.key === "Tab" && opts.dialog) this.trapTab(ev);
    });
    if (!el.isConnected) layer.append(el);
  }

  get isOpen() {
    return !this.el.hidden;
  }
  get isMin() {
    return this.el.classList.contains("min");
  }
  get isMax() {
    return this.el.classList.contains("max");
  }
  get isActive() {
    return this.el.classList.contains("active");
  }

  setTitle(title) {
    if (this.title === title) return;
    this.title = title;
    this.titleEl.textContent = title;
    this.lightText();
    changed();
  }

  setIcon(name) {
    if (this.icon === name) return;
    this.icon = name;
    this.sys?.style.setProperty("--icon", cssUrl(icon16(name)));
    changed();
  }

  /* The caption stays dark behind its text, which is white. */
  lightText() {
    if (!this.isOpen || this.isMin) return;
    this.caption.style.setProperty("--lit", `${this.titleEl.offsetLeft + this.titleEl.offsetWidth}px`);
  }

  open(from) {
    const fresh = !this.isOpen;
    if (fresh) {
      this.el.hidden = false;
      windows.push(this);
      this.lastFocus = null;
      this.returnFocus = document.activeElement;
      if (this.opts.owner) {
        this.opts.owner.dialogs = [...(this.opts.owner.dialogs ?? []), this];
        if (this.opts.modal) this.opts.owner.el.inert = true;
      }
      this.fitMode();
      this.arrange();
      if (from) zoom(from, this.caption.getBoundingClientRect());
    } else if (this.isMin) this.restoreFromTask();
    this.activate();
    this.focusInside();
    this.lightText();
    return this;
  }

  /* Gives the window its first position, or keeps the one it had. */
  arrange() {
    const box = { w: area.clientWidth, h: area.clientHeight };
    if (!this.moved) {
      const { rect, opts } = this;
      rect.w = opts.width ? Math.min(opts.width, box.w) : 0;
      rect.h = opts.height ? Math.min(opts.height, box.h) : 0;
      this.apply();
      const w = rect.w || this.el.offsetWidth;
      const hh = rect.h || this.el.offsetHeight;
      let at = opts.place?.(box, w, hh);
      if (!at && (opts.dialog || opts.center)) {
        const over = opts.owner && !isSmall() ? opts.owner.el : area;
        at = {
          x: (over === area ? 0 : over.offsetLeft) + (over.offsetWidth - w) / 2,
          y: (over === area ? 0 : over.offsetTop) + (over.offsetHeight - hh) / 2,
        };
      }
      at ??= this.freeSpot(box, w, hh);
      if (at.w) rect.w = at.w;
      if (at.h) rect.h = at.h;
      rect.x = Math.round(clamp(at.x, 0, Math.max(0, box.w - w)));
      rect.y = Math.round(clamp(at.y, 0, Math.max(0, box.h - hh)));
    }
    this.apply();
  }

  /* The place that covers the least of the other windows, close to the middle. */
  freeSpot(box, w, hh) {
    const others = windows.filter((o) => o !== this && !o.isMin && !o.isMax).map((o) => o.startRect());
    const left = box.w - w > ICONS ? ICONS : 0;
    const mid = { x: (left + box.w - w) / 2, y: (box.h - hh) * 0.35 };
    const xs = [mid.x, left, box.w - w, ...others.flatMap((o) => [o.x + o.w + GAP, o.x - w - GAP, o.x + GAP * 2])];
    const ys = [mid.y, 0, box.h - hh, ...others.flatMap((o) => [o.y, o.y + o.h + GAP, o.y - hh - GAP, o.y + GAP * 2])];
    let best = null;
    for (const x of xs) {
      for (const y of ys) {
        const inside = x >= 0 && y >= 0 && x + w <= box.w && y + hh <= box.h;
        if (!inside && best) continue;
        const covered = others.reduce((n, o) => n + Math.max(0, Math.min(x + w, o.x + o.w) - Math.max(x, o.x)) * Math.max(0, Math.min(y + hh, o.y + o.h) - Math.max(y, o.y)), 0);
        // A caption of another window under this one counts far more than its content.
        const captions = others.reduce((n, o) => n + (y <= o.y + 10 && y + hh > o.y && x < o.x + o.w && x + w > o.x ? 1 : 0), 0);
        const cost = covered + captions * 40000 + Math.hypot(x - mid.x, y - mid.y) * 40;
        if (!best || cost < best.cost) best = { x, y, cost };
      }
    }
    return best;
  }

  apply() {
    const { x, y, w, h: height } = this.rect;
    const { style } = this.el;
    style.setProperty("--x", `${x}px`);
    style.setProperty("--y", `${y}px`);
    style.setProperty("--w", w ? `${w}px` : "auto");
    style.setProperty("--h", height ? `${height}px` : "auto");
  }

  setRect(rect) {
    Object.assign(this.rect, rect);
    this.moved = true;
    this.apply();
    this.opts.onSize?.();
    this.lightText();
  }

  /* Small screens show resizable windows maximized and nothing else. */
  fitMode() {
    if (!this.resizable) return;
    this.el.classList.toggle("max", isSmall() || Boolean(this.wantsMax));
    const label = this.isMax ? "Restore" : "Maximize";
    this.caption.querySelector('[data-act="max"]').setAttribute("aria-label", label);
  }

  toggleMax() {
    if (!this.resizable || isSmall()) return;
    const from = this.caption.getBoundingClientRect();
    this.wantsMax = !this.isMax;
    this.fitMode();
    zoom(from, this.caption.getBoundingClientRect());
    this.opts.onSize?.();
    this.lightText();
    changed();
  }

  minimize() {
    const from = this.caption.getBoundingClientRect();
    this.el.classList.add("min");
    zoom(from, this.taskButton?.getBoundingClientRect());
    this.opts.onHide?.();
    this.deactivate();
    activateNext();
    changed();
  }

  restoreFromTask() {
    this.el.classList.remove("min");
    this.opts.onShow?.();
    zoom(this.taskButton?.getBoundingClientRect(), this.caption.getBoundingClientRect());
  }

  close() {
    if (!this.isOpen || this.opts.onClose?.() === false) return;
    if (!this.isOpen) return; // onClose() ended a program, which closed its window
    for (const dialog of [...(this.dialogs ?? [])]) dialog.close();
    const wasActive = this.isActive;
    this.deactivate();
    this.el.hidden = true;
    this.el.classList.remove("min");
    windows.splice(windows.indexOf(this), 1);
    const { owner } = this.opts;
    if (owner) {
      owner.dialogs = owner.dialogs.filter((d) => d !== this);
      if (!owner.dialogs.some((d) => d.opts.modal)) owner.el.inert = false;
    }
    if (!this.opts.keep) {
      this.el.remove();
      all.delete(this.id);
    }
    if (wasActive || owner) {
      if (owner?.isOpen && !owner.isMin) {
        owner.activate();
        owner.focusInside();
      } else if (!activateNext() && this.returnFocus?.isConnected) this.returnFocus.focus();
    }
    events.dispatchEvent(new CustomEvent("close", { detail: this.id }));
    changed();
  }

  activate() {
    if (this.isActive && windows.at(-1) === this) return;
    for (const other of windows) if (other !== this) other.deactivate();
    if (!this.isOpen) return;
    this.el.classList.add("active");
    this.el.style.zIndex = String(++depth);
    windows.splice(windows.indexOf(this), 1);
    windows.push(this);
    // A dialog stays above its owner.
    for (const dialog of this.dialogs ?? []) dialog.el.style.zIndex = String(++depth);
    this.opts.onActivate?.();
    changed();
  }

  deactivate() {
    if (!this.isActive) return;
    this.el.classList.remove("active");
    this.opts.onDeactivate?.();
    changed();
  }

  focusInside() {
    const modal = this.dialogs?.find((d) => d.opts.modal);
    if (modal) {
      modal.activate();
      modal.focusInside();
      return;
    }
    const kept = this.lastFocus?.isConnected && this.lastFocus.getClientRects().length ? this.lastFocus : null;
    const target = kept ?? this.opts.focus?.() ?? focusable(this.body)[0] ?? this.sys ?? focusable(this.el)[0];
    target?.focus({ preventScroll: true });
  }

  trapTab(ev) {
    const stops = focusable(this.el);
    const first = stops[0];
    const last = stops.at(-1);
    if (ev.shiftKey ? document.activeElement === first : document.activeElement === last) {
      ev.preventDefault();
      (ev.shiftKey ? last : first).focus();
    }
  }

  systemMenu(at) {
    const box = this.sys.getBoundingClientRect();
    const fixed = this.isMax || isSmall();
    openMenu(
      [
        { label: "&Restore", run: () => this.toggleMax(), disabled: !this.isMax || isSmall() },
        { label: "&Move", run: () => this.byKeys("move"), disabled: fixed },
        { label: "&Size", run: () => this.byKeys("se"), disabled: fixed || !this.resizable },
        { label: "Mi&nimize", run: () => this.minimize(), disabled: this.opts.minimize === false },
        { label: "Ma&ximize", run: () => this.toggleMax(), disabled: fixed || !this.resizable },
        null,
        { label: "&Close", run: () => this.close(), bold: true },
      ],
      { ...(at ?? { x: box.left - 2, y: box.bottom + 2 }), label: this.title, back: this.sys }
    );
  }

  /* --- Moving and sizing --- */

  /** The rectangle after a drag of `dx`, `dy` on the edge or corner `dir`. */
  dragged(start, dir, dx, dy) {
    const r = { ...start };
    if (dir === "move") {
      r.x = clamp(start.x + dx, KEEP - start.w, area.clientWidth - KEEP);
      r.y = clamp(start.y + dy, 0, area.clientHeight - 24);
      return r;
    }
    const minW = this.opts.minWidth ?? 160;
    const minH = this.opts.minHeight ?? 100;
    if (dir.includes("e")) r.w = Math.max(minW, start.w + dx);
    if (dir.includes("s")) r.h = Math.max(minH, start.h + dy);
    if (dir.includes("w")) {
      r.w = Math.max(minW, start.w - dx);
      r.x = start.x + start.w - r.w;
    }
    if (dir.includes("n")) {
      r.h = clamp(start.h - dy, minH, start.y + start.h);
      r.y = start.y + start.h - r.h;
    }
    return r;
  }

  fitsArea() {
    const { x, y, w, h: height } = this.startRect();
    return x >= 0 && y >= 0 && x + w <= area.clientWidth && y + height <= area.clientHeight;
  }

  startRect() {
    return { x: this.el.offsetLeft, y: this.el.offsetTop, w: this.el.offsetWidth, h: this.el.offsetHeight };
  }

  /* A move keeps a content-sized window content-sized. */
  commit(rect, dir) {
    if (dir === "move") this.setRect({ x: rect.x, y: rect.y });
    else this.setRect(rect);
  }

  bindDrag(handle, dir) {
    let grab = null;
    let frame = null;
    const full = () => prefs.get("fulldrag", "") === "1";
    const onKey = (ev) => {
      if (ev.key !== "Escape") return;
      ev.preventDefault();
      ev.stopImmediatePropagation();
      if (full() && grab?.rect) this.commit(grab.start, dir);
      end(false);
    };
    handle.addEventListener("pointerdown", (ev) => {
      if (ev.button !== 0 || ev.target.closest("button") || this.isMax) return;
      grab = { x: ev.clientX, y: ev.clientY, start: this.startRect(), rect: null };
      handle.setPointerCapture(ev.pointerId);
      addEventListener("keydown", onKey, true);
    });
    handle.addEventListener("pointermove", (ev) => {
      if (!grab) return;
      const dx = ev.clientX - grab.x;
      const dy = ev.clientY - grab.y;
      if (!grab.rect && Math.hypot(dx, dy) < THRESHOLD) return;
      grab.rect = this.dragged(grab.start, dir, dx, dy);
      if (full()) {
        this.commit(grab.rect, dir);
        return;
      }
      if (!frame) {
        frame = h("div.outline");
        this.el.parentNode.append(frame);
      }
      drawFrame(frame, grab.rect);
    });
    const end = (keep) => {
      removeEventListener("keydown", onKey, true);
      if (keep && grab?.rect && !full()) this.commit(grab.rect, dir);
      grab = null;
      frame?.remove();
      frame = null;
    };
    handle.addEventListener("pointerup", () => end(true));
    handle.addEventListener("pointercancel", () => end(false));
  }

  bindCaption() {
    this.bindDrag(this.caption, "move");
    this.caption.addEventListener("dblclick", (ev) => {
      if (!ev.target.closest("button")) this.toggleMax();
    });
    this.caption.addEventListener("contextmenu", (ev) => {
      ev.preventDefault();
      if (!this.opts.dialog) this.systemMenu({ x: ev.clientX, y: ev.clientY });
    });
  }

  bindGrab(dir) {
    const grab = h("div.grab", { "data-dir": dir });
    this.el.append(grab);
    this.bindDrag(grab, dir);
  }

  /* Move and Size of the system menu: arrow keys, Enter to keep, Esc to undo. */
  byKeys(dir) {
    const start = this.startRect();
    let dx = 0;
    let dy = 0;
    const frame = h("div.outline");
    this.el.parentNode.append(frame);
    drawFrame(frame, start);
    const stop = (keep) => {
      frame.remove();
      removeEventListener("keydown", onKey, true);
      removeEventListener("pointerdown", onPointer, true);
      if (keep) this.commit(this.dragged(start, dir, dx, dy), dir);
      this.focusInside();
    };
    const onPointer = () => stop(true);
    const onKey = (ev) => {
      const step = ev.ctrlKey ? 1 : 10;
      const by = { ArrowLeft: [-step, 0], ArrowRight: [step, 0], ArrowUp: [0, -step], ArrowDown: [0, step] }[ev.key];
      if (by) {
        dx += by[0];
        dy += by[1];
        drawFrame(frame, this.dragged(start, dir, dx, dy));
      } else if (ev.key === "Enter") stop(true);
      else if (ev.key === "Escape") stop(false);
      ev.preventDefault();
      ev.stopPropagation();
    };
    addEventListener("keydown", onKey, true);
    addEventListener("pointerdown", onPointer, true);
  }
}

function drawFrame(frame, r) {
  frame.style.cssText = `left:${r.x}px;top:${r.y}px;width:${r.w}px;height:${r.h}px`;
}

const FOCUSABLE = 'a[href], button:not(:disabled), input:not(:disabled), select:not(:disabled), textarea, [tabindex="0"]';
export const focusable = (root) =>
  [...root.querySelectorAll(FOCUSABLE)].filter((el) => el.tabIndex >= 0 && el.getClientRects().length && !el.closest("[inert]"));

function activateNext() {
  const next = windows.findLast((w) => !w.isMin);
  if (!next) return false;
  next.activate();
  next.focusInside();
  return true;
}

/** No window is active while the desktop or the taskbar has the focus. */
export function deactivateAll() {
  for (const w of windows) w.deactivate();
}

/* The caption that flies between a window and its taskbar button. */
function zoom(from, to) {
  if (!from || !to || !from.width || !to.width || reducedMotion() || prefs.get("animate", "1") !== "1") return;
  const bar = h("div.zoom");
  document.body.append(bar);
  const key = (r) => ({ left: `${Math.round(r.left)}px`, top: `${Math.round(r.top)}px`, width: `${Math.round(r.width)}px` });
  bar.animate([key(from), key(to)], { duration: 200, easing: "steps(10, end)" }).onfinish = () => bar.remove();
}

export const createWindow = (opts) => new Window(opts);

/** Takes over a window whose markup is in the page. */
export const adoptWindow = (el, opts) => new Window({ keep: true, ...opts }, el);

/** A message box; resolves to the label of the button that was pressed. */
export function messageBox({ title, text, icon = "info", buttons = ["OK"], owner }) {
  return new Promise((resolve) => {
    let answer = buttons.at(-1);
    const row = h("div.dialog-buttons");
    const box = createWindow({
      id: `message-${++messages}`,
      title,
      icon,
      dialog: true,
      modal: true,
      owner: owner?.isOpen ? owner : undefined,
      onClose: () => resolve(answer),
      body: h("div.dialog-body", null, h("div.message", null, image(icon32(icon), 32), h("p.message-text", { text })), row),
    });
    buttons.forEach((label, i) => {
      const btn = h("button.btn", {
        text: label,
        onclick: () => {
          answer = label;
          box.close();
        },
      });
      if (i === 0) btn.classList.add("default");
      row.append(btn);
    });
    box.el.setAttribute("role", "alertdialog");
    box.open();
  });
}
let messages = 0;

/* --- Ctrl+` steps through the windows like Alt+Tab, which the browser never sees --- */

let switcher = null;

function stepSwitcher(back) {
  if (!switcher) {
    const list = windows.filter((w) => !w.opts.owner).toReversed();
    if (list.length === 0) return;
    const names = h("p", { "aria-live": "assertive" });
    const items = list.map((w) => h("li", { role: "option", "aria-label": w.title }, image(icon32(w.icon), 32)));
    const el = h("div.switcher", null, h("ul", { role: "listbox", "aria-label": "Windows" }, ...items), names);
    switcher = { list, items, names, el, at: activeWindow() ? 0 : -1 };
    document.body.append(el);
  }
  const { list, items, names } = switcher;
  switcher.at = (switcher.at + (back ? -1 : 1) + list.length) % list.length;
  for (const [i, item] of items.entries()) item.setAttribute("aria-selected", String(i === switcher.at));
  names.textContent = list[switcher.at].title;
}

function endSwitcher(choose) {
  if (!switcher) return;
  const target = switcher.list[switcher.at];
  switcher.el.remove();
  switcher = null;
  if (choose && target.isOpen) target.open();
}

addEventListener("keydown", (ev) => {
  const wanted = (ev.code === "Backquote" && ev.ctrlKey) || (ev.key === "Tab" && ev.altKey);
  if (wanted && !menuIsOpen()) {
    ev.preventDefault();
    ev.stopPropagation();
    stepSwitcher(ev.shiftKey);
  } else if (switcher && ev.key === "Escape") {
    ev.preventDefault();
    ev.stopPropagation();
    endSwitcher(false);
  }
}, true);
addEventListener("keyup", (ev) => {
  if (ev.key === "Control" || ev.key === "Alt") endSwitcher(true);
}, true);
addEventListener("blur", () => endSwitcher(false));

/* --- The browser window changed --- */

function refit() {
  for (const w of [...windows]) {
    w.fitMode();
    if (w.moved) {
      const { rect } = w;
      rect.x = clamp(rect.x, KEEP - (rect.w || w.el.offsetWidth), Math.max(0, area.clientWidth - KEEP));
      rect.y = clamp(rect.y, 0, Math.max(0, area.clientHeight - 24));
      w.apply();
    } else if (w.opts.place || w.opts.dialog || !w.fitsArea()) w.arrange();
    w.opts.onSize?.();
    w.lightText();
  }
}
new ResizeObserver(refit).observe(area);
