/**
 * A window manager for the `.win2k-window` elements in a `.win2k-desktop`:
 * stacking, title bar buttons, the system menu and the taskbar.
 */
import { contextMenu, createMenu } from "./menu.js";
import { clamp, draggable, isMaximized, moveWithKeys, resizable, toggleMaximize, zoomTitle } from "./window.js";

/**
 * @typedef {object} DesktopOptions
 * @property {AbortSignal} [signal] Removes every listener, taskbar button and system menu.
 * @property {HTMLElement | null} [tasks] A `.win2k-tasks` box that gets one button per window.
 * @property {boolean | (() => boolean)} [outline] Drag a dotted frame instead of the window.
 */

/** @param {HTMLElement} win @param {string} selector */
const inTitle = (win, selector) => win.querySelector(`:scope > .win2k-titlebar ${selector}`);

/** @param {HTMLElement} win */
const titleRect = (win) => win.querySelector(":scope > .win2k-titlebar")?.getBoundingClientRect();

/** @param {HTMLElement} win @param {string} name */
const emit = (win, name) => win.dispatchEvent(new CustomEvent(`win2k:${name}`, { bubbles: true, cancelable: true }));

/**
 * Manages the windows that are children of `root`. Each one drags and stacks,
 * and sizes if it has a maximize button. All but the top one are `win2k-inactive`.
 *
 * A window fires `win2k:open` when it is shown and a cancelable `win2k:close`
 * before it is hidden. Its title bar flies to its taskbar button and back, for the
 * time in `--win2k-zoom`. `data-icon` on a window is the image URL for its taskbar
 * button, `data-title` a shorter text for it.
 * @param {HTMLElement} root @param {DesktopOptions} [options]
 */
export function desktop(root, { signal, tasks, outline } = {}) {
  /** Bottom to top. @type {HTMLElement[]} */
  const stack = [];
  /** @type {Map<HTMLElement, HTMLButtonElement>} */
  const buttons = new Map();
  /** @type {WeakSet<HTMLElement>} */
  const minimized = new WeakSet();

  const visible = () => stack.filter((win) => !win.hidden);

  const paint = () => {
    const top = visible().at(-1);
    stack.forEach((win, i) => {
      win.style.zIndex = String(i + 1);
      win.classList.toggle("win2k-inactive", win !== top);
      const button = buttons.get(win);
      if (!button) return;
      button.hidden = win.hidden && !minimized.has(win);
      button.setAttribute("aria-pressed", String(win === top));
    });
  };

  /** @param {HTMLElement} win */
  const raise = (win) => {
    const i = stack.indexOf(win);
    if (i < 0 || (i === stack.length - 1 && !win.classList.contains("win2k-inactive"))) return;
    stack.push(...stack.splice(i, 1));
    paint();
  };

  /** Shows a window on top and moves focus to it. @param {HTMLElement} win */
  const open = (win) => {
    adopt(win);
    const shown = win.hidden;
    const from = minimized.has(win) ? buttons.get(win)?.getBoundingClientRect() : undefined;
    minimized.delete(win);
    win.hidden = false;
    raise(win);
    paint();
    clamp(win);
    zoomTitle(from, titleRect(win));
    if (!win.contains(document.activeElement)) win.focus({ preventScroll: true });
    if (shown) emit(win, "open");
  };

  /** @param {HTMLElement} win */
  const hide = (win) => {
    const hadFocus = win.contains(document.activeElement);
    win.hidden = true;
    paint();
    if (hadFocus) visible().at(-1)?.focus({ preventScroll: true });
  };

  /** Hides a window and keeps its taskbar button. @param {HTMLElement} win */
  const minimize = (win) => {
    const from = titleRect(win);
    minimized.add(win);
    hide(win);
    zoomTitle(from, buttons.get(win)?.getBoundingClientRect());
  };

  /** Hides a window, unless a `win2k:close` listener prevents it. @param {HTMLElement} win */
  const close = (win) => {
    if (!emit(win, "close")) return;
    minimized.delete(win);
    hide(win);
  };

  /** Restore, Move, Size and the rest: the way to do it all without dragging. @param {HTMLElement} win */
  const systemMenu = (win) => {
    const sizes = inTitle(win, ":is(.win2k-maximize, .win2k-restore)") !== null;
    const menu = createMenu([
      { label: "&Restore", action: () => toggleMaximize(win, false) },
      { label: "&Move", action: () => void moveWithKeys(win, "move", { outline }) },
      { label: "&Size", action: () => void moveWithKeys(win, "size", { outline }) },
      { label: "Mi&nimize", action: () => minimize(win) },
      { label: "Ma&ximize", action: () => toggleMaximize(win, true) },
      "-",
      { label: "&Close", action: () => close(win) },
    ]);
    menu.setAttribute("aria-label", "System");
    const items = [...menu.querySelectorAll(".win2k-menu-item")];
    const update = () => {
      const max = isMaximized(win);
      const off = [!max, max, max || !sizes, !inTitle(win, ".win2k-minimize"), max || !sizes, false];
      items.forEach((item, i) => {
        item.setAttribute("aria-disabled", String(off[i]));
      });
    };
    const bar = win.querySelector(":scope > .win2k-titlebar");
    const targets = [bar, buttons.get(win)].filter((el) => el instanceof HTMLElement);
    for (const target of targets) target.addEventListener("contextmenu", update, { signal });
    contextMenu(targets, menu, { signal });
    signal?.addEventListener("abort", () => menu.remove());
  };

  /** @param {HTMLElement} win */
  const taskButton = (win) => {
    const button = document.createElement("button");
    const text = document.createElement("span");
    button.type = "button";
    button.className = "win2k-button win2k-task";
    text.textContent = win.dataset.title ?? inTitle(win, ".win2k-titlebar-text")?.textContent ?? "";
    if (win.dataset.icon) {
      const icon = document.createElement("img");
      icon.src = win.dataset.icon;
      icon.alt = "";
      button.append(icon);
    }
    button.append(text);
    button.title = text.textContent;
    button.addEventListener("click", () => {
      if (!win.hidden && visible().at(-1) === win) minimize(win);
      else open(win);
    });
    signal?.addEventListener("abort", () => button.remove());
    return button;
  };

  /** Starts managing a window that was added later. @param {HTMLElement} win */
  const adopt = (win) => {
    if (stack.includes(win)) return;
    stack.push(win);
    win.tabIndex = -1;
    if (!win.hasAttribute("role")) win.setAttribute("role", "region");
    draggable(win, { signal, outline });
    if (inTitle(win, ".win2k-maximize")) resizable(win, { signal, outline });
    win.addEventListener("pointerdown", () => raise(win), { signal, capture: true });
    win.addEventListener("focusin", () => raise(win), { signal });
    win.addEventListener(
      "click",
      (event) => {
        const button = event.target instanceof Element ? event.target.closest(".win2k-titlebar-btn") : null;
        if (!button || button.closest(".win2k-window") !== win) return;
        if (button.matches(".win2k-close")) close(win);
        else if (button.matches(".win2k-minimize")) minimize(win);
        else if (button.matches(".win2k-maximize, .win2k-restore")) toggleMaximize(win);
      },
      { signal },
    );
    if (tasks) {
      const button = taskButton(win);
      buttons.set(win, button);
      tasks.append(button);
    }
    systemMenu(win);
    paint();
  };

  for (const win of root.querySelectorAll(":scope > .win2k-window:not(dialog)"))
    adopt(/** @type {HTMLElement} */ (win));
  window.addEventListener("resize", () => visible().forEach(clamp), { signal });

  return {
    open,
    close,
    minimize,
    raise,
    adopt,
    windows: () => stack.filter((win) => !win.hidden || minimized.has(win)),
  };
}

/**
 * Keeps the time of day in an element, in the reader's own format.
 * @param {HTMLElement} el @param {{ signal?: AbortSignal }} [options]
 */
export function clock(el, { signal } = {}) {
  let timer = 0;
  const tick = () => {
    const now = new Date();
    el.textContent = now.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
    el.title = now.toLocaleDateString([], { dateStyle: "full" });
    timer = window.setTimeout(tick, 60_000 - (now.getTime() % 60_000));
  };
  tick();
  signal?.addEventListener("abort", () => clearTimeout(timer));
}
