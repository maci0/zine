/*
 * The window manager. Uses win2kcss/js/window.js for dragging, resizing,
 * keyboard move/size, clamping and title-bar zoom, and win2kcss/js/switcher.js
 * for Ctrl+` / Alt+Tab window switching.
 */
import { menuIsOpen, openMenu } from "./menu.js";
import { byId, clamp, cssUrl, h, icon16, icon32, image, prefs } from "./ui.js";
import { switcher } from "./win2kcss/js/switcher.js";
import { clamp as clampWindow, draggable, moveWithKeys, resizable, zoomTitle } from "./win2kcss/js/window.js";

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

export const windows: Window[] = []; // every open window, the frontmost last
const all = new Map<string, Window>();
export const findWindow = (id: string) => all.get(id);
export const activeWindow = () => windows.find((w) => w.el.classList.contains("active"));

let depth = 10;
const ICONS = 160; // the width the desktop icons take
const GAP = 12;
const outlineDrag = () => prefs.get("fulldrag", "") !== "1";

export class Window {
  opts: any;
  id: string;
  title = "";
  icon = "";
  resizable: boolean;
  moved: boolean;
  rect: { x: number; y: number; w?: number; h?: number };
  el: HTMLElement;
  caption: any;
  titleEl: any;
  sys: any;
  body: any;
  saved: any = null;
  guest: any = null;
  lastFocus: any = null;
  modalBg: any = null;
  [key: string]: any;

  /**
   * `opts`: id, title, icon, body (elements), width, height, minWidth,
   * minHeight, place(area) for a first position, dialog (fixed size, no
   * taskbar button of its own), owner, modal, minimize, taskbar, focus()
   * returning what gets the focus, onClose() (false keeps it open), onSize(),
   * keep (closing hides it for the next open()).
   */
  constructor(opts: any, el?: HTMLElement) {
    this.opts = opts;
    this.id = opts.id;
    this.resizable = !opts.dialog && opts.resizable !== false;
    this.moved = false;
    this.rect = { x: 0, y: 0, w: opts.width, h: opts.height };
    this.el = el ?? h("section.win2k-window.window");
    this.build(opts);
    all.set(this.id, this);
  }

  build(opts) {
    const { el } = this;
    el.hidden = true;
    el.classList.add("win2k-window", "window", "win2k-inactive", "managed");
    el.tabIndex = -1;
    el.id ||= `win-${opts.id}`;
    let bar = el.querySelector(":scope > .win2k-titlebar, :scope > .caption");
    if (!bar) {
      bar = h(
        "header.win2k-titlebar.caption",
        null,
        h("h2.win2k-titlebar-text.caption-text", { id: `${el.id}-title` }),
      );
      el.prepend(bar);
    } else {
      bar.classList.add("win2k-titlebar", "caption");
    }
    this.caption = bar;
    this.titleEl = bar.querySelector(".win2k-titlebar-text, .caption-text");
    this.titleEl.classList.add("win2k-titlebar-text", "caption-text");
    this.titleEl.id ||= `${el.id}-title`;
    el.setAttribute("aria-labelledby", this.titleEl.id);
    if (opts.dialog) {
      el.setAttribute("role", "dialog");
      el.classList.add("win2k-dialog", "dialog", "fixed");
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
    const buttons = h("span.win2k-titlebar-buttons.caption-buttons");
    const add = (cls, act, label, run) =>
      buttons.append(
        h(`button.win2k-titlebar-btn.${cls}.cap-btn`, {
          "data-act": act,
          "aria-label": label,
          tabindex: -1,
          onclick: run,
        }),
      );
    if (!opts.dialog && opts.minimize !== false) add("win2k-minimize", "min", "Minimize", () => this.minimize());
    if (this.resizable) add("win2k-maximize", "max", "Maximize", () => this.toggleMax());
    add("win2k-close", "close", "Close", () => this.close());
    bar.append(buttons);

    let body = el.querySelector(":scope > .win2k-content, :scope > .window-body");
    if (!body) {
      body = h("div.win2k-content.window-body");
      el.append(body);
    } else {
      body.classList.add("win2k-content", "window-body");
    }
    this.body = body;
    if (opts.body) body.append(...[opts.body].flat());
    if (opts.minWidth) el.style.minWidth = `${opts.minWidth}px`;
    if (opts.minHeight) el.style.minHeight = `${opts.minHeight}px`;

    this.setTitle(opts.title);
    this.setIcon(opts.icon);

    draggable(el, { outline: outlineDrag });
    if (this.resizable) resizable(el, { outline: outlineDrag });
    this.caption.addEventListener("contextmenu", (ev) => {
      ev.preventDefault();
      if (!this.opts.dialog) this.systemMenu({ x: ev.clientX, y: ev.clientY });
    });
    el.addEventListener("win2k:move", () => {
      this.syncRect();
      this.moved = true;
    });
    el.addEventListener("win2k:resize", () => {
      this.syncRect();
      this.moved = true;
      this.opts.onSize?.();
    });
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
      } else if (ev.key === "Enter" && opts.dialog && (ev.target as Element)?.matches("input, select")) {
        ev.preventDefault();
        (el.querySelector(".win2k-default:not(:disabled), .btn.default:not(:disabled)") as HTMLElement)?.click();
      } else if (ev.key === "F10" && !ev.shiftKey) {
        const menu: any = el.querySelector(".win2k-menubar, .menubar");
        if (!menu) return;
        ev.preventDefault();
        menu.focusFirst?.();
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

  syncRect() {
    this.rect.x = this.el.offsetLeft;
    this.rect.y = this.el.offsetTop;
    if (this.el.style.width && this.el.style.width !== "auto") this.rect.w = this.el.offsetWidth;
    if (this.el.style.height && this.el.style.height !== "auto") this.rect.h = this.el.offsetHeight;
  }

  setTitle(title) {
    if (this.title === title) return;
    this.title = title;
    this.titleEl.textContent = title;
    this.el.dataset.title = title;
    changed();
  }

  setIcon(name) {
    if (this.icon === name) return;
    this.icon = name;
    this.el.dataset.icon = icon32(name);
    this.sys?.style.setProperty("--icon", cssUrl(icon16(name)));
    changed();
  }

  open(from?: any) {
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
      if (from) zoomTitle(from, this.caption.getBoundingClientRect());
    } else if (this.isMin) this.restoreFromTask();
    this.activate();
    this.focusInside();
    return this;
  }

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
        const covered = others.reduce(
          (n, o) =>
            n +
            Math.max(0, Math.min(x + w, o.x + o.w) - Math.max(x, o.x)) *
              Math.max(0, Math.min(y + hh, o.y + o.h) - Math.max(y, o.y)),
          0,
        );
        const captions = others.reduce(
          (n, o) => n + (y <= o.y + 10 && y + hh > o.y && x < o.x + o.w && x + w > o.x ? 1 : 0),
          0,
        );
        const cost = covered + captions * 40000 + Math.hypot(x - mid.x, y - mid.y) * 40;
        if (!best || cost < best.cost) best = { x, y, cost };
      }
    }
    return best;
  }

  apply() {
    const { x, y, w, h: height } = this.rect;
    const { style } = this.el;
    if (this.isMax) {
      style.left = "";
      style.top = "";
      style.width = "";
      style.height = "";
      return;
    }
    style.left = `${x}px`;
    style.top = `${y}px`;
    style.width = w ? `${w}px` : "auto";
    style.height = height ? `${height}px` : "auto";
  }

  setRect(rect) {
    Object.assign(this.rect, rect);
    this.moved = true;
    this.apply();
    this.opts.onSize?.();
  }

  fitMode() {
    if (!this.resizable) return;
    const max = isSmall() || Boolean(this.wantsMax);
    this.el.classList.toggle("max", max);
    const btn = this.caption.querySelector('[data-act="max"]');
    if (btn) {
      btn.classList.toggle("win2k-maximize", !max);
      btn.classList.toggle("win2k-restore", max);
      btn.setAttribute("aria-label", max ? "Restore" : "Maximize");
    }
    this.apply();
  }

  toggleMax() {
    if (!this.resizable || isSmall()) return;
    const from = this.caption.getBoundingClientRect();
    this.wantsMax = !this.isMax;
    this.fitMode();
    zoomTitle(from, this.caption.getBoundingClientRect());
    this.opts.onSize?.();
    changed();
  }

  minimize() {
    const from = this.caption.getBoundingClientRect();
    this.el.classList.add("min");
    zoomTitle(from, this.taskButton?.getBoundingClientRect());
    this.opts.onHide?.();
    this.deactivate();
    activateNext();
    changed();
  }

  restoreFromTask() {
    this.el.classList.remove("min");
    this.opts.onShow?.();
    zoomTitle(this.taskButton?.getBoundingClientRect(), this.caption.getBoundingClientRect());
  }

  close() {
    if (!this.isOpen || this.opts.onClose?.() === false) return;
    if (!this.isOpen) return;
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
    this.el.classList.remove("win2k-inactive");
    this.el.style.zIndex = String(++depth);
    windows.splice(windows.indexOf(this), 1);
    windows.push(this);
    for (const dialog of this.dialogs ?? []) dialog.el.style.zIndex = String(++depth);
    this.opts.onActivate?.();
    changed();
  }

  deactivate() {
    if (!this.isActive) return;
    this.el.classList.remove("active");
    this.el.classList.add("win2k-inactive");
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

  systemMenu(at?: any) {
    const box = this.sys.getBoundingClientRect();
    const fixed = this.isMax || isSmall();
    openMenu(
      [
        { label: "&Restore", run: () => this.toggleMax(), disabled: !this.isMax || isSmall() },
        {
          label: "&Move",
          run: () => moveWithKeys(this.el, "move", { outline: outlineDrag }).then(() => this.focusInside()),
          disabled: fixed,
        },
        {
          label: "&Size",
          run: () => moveWithKeys(this.el, "size", { outline: outlineDrag }).then(() => this.focusInside()),
          disabled: fixed || !this.resizable,
        },
        { label: "Mi&nimize", run: () => this.minimize(), disabled: this.opts.minimize === false },
        { label: "Ma&ximize", run: () => this.toggleMax(), disabled: fixed || !this.resizable },
        null,
        { label: "&Close", run: () => this.close(), bold: true },
      ],
      { ...(at ?? { x: box.left - 2, y: box.bottom + 2 }), label: this.title, back: this.sys },
    );
  }

  fitsArea() {
    const { x, y, w, h: height } = this.startRect();
    return x >= 0 && y >= 0 && x + w <= area.clientWidth && y + height <= area.clientHeight;
  }

  startRect() {
    return { x: this.el.offsetLeft, y: this.el.offsetTop, w: this.el.offsetWidth, h: this.el.offsetHeight };
  }
}

const FOCUSABLE =
  'a[href], button:not(:disabled), input:not(:disabled), select:not(:disabled), textarea, [tabindex="0"]';
export const focusable = (root) =>
  [...root.querySelectorAll(FOCUSABLE)].filter(
    (el) => el.tabIndex >= 0 && el.getClientRects().length && !el.closest("[inert]"),
  );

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

export const createWindow = (opts: any) => new Window(opts);

/** Takes over a window whose markup is in the page. */
export const adoptWindow = (el: HTMLElement, opts: any) => new Window({ keep: true, ...opts }, el);

/** A message box; resolves to the label of the button that was pressed. */
export function messageBox({
  title,
  text,
  icon = "info",
  buttons = ["OK"],
  owner,
}: {
  title: string;
  text: string;
  icon?: string;
  buttons?: string[];
  owner?: Window;
}) {
  return new Promise((resolve) => {
    let answer = buttons.at(-1);
    const row = h("div.win2k-buttons.dialog-buttons");
    const box = createWindow({
      id: `message-${++messages}`,
      title,
      icon,
      dialog: true,
      modal: true,
      owner: owner?.isOpen ? owner : undefined,
      onClose: () => resolve(answer),
      body: h(
        "div.dialog-body",
        null,
        h("div.win2k-msgbox.message", null, image(icon32(icon), 32), h("p.win2k-msgbox-text.message-text", { text })),
        row,
      ),
    });
    buttons.forEach((label, i) => {
      const btn = h("button.win2k-button.btn", {
        text: label,
        onclick: () => {
          answer = label;
          box.close();
        },
      });
      if (i === 0) btn.classList.add("win2k-default", "default");
      row.append(btn);
    });
    box.el.setAttribute("role", "alertdialog");
    box.open();
  });
}
let messages = 0;

/* --- Ctrl+` / Alt+Tab window switcher from win2kcss --- */
switcher({
  windows: () => (menuIsOpen() ? [] : windows.filter((w) => !w.opts.owner).map((w) => w.el)),
  open: (el) => windows.find((w) => w.el === el)?.open(),
});

/* --- The browser window changed --- */

function refit() {
  for (const w of [...windows]) {
    w.fitMode();
    if (w.moved && !w.isMax) {
      clampWindow(w.el);
      w.syncRect();
    } else if (!w.isMax && (w.opts.place || w.opts.dialog || !w.fitsArea())) {
      w.arrange();
    }
    w.opts.onSize?.();
  }
}
new ResizeObserver(refit).observe(area);
