import { closest, el, emit } from "./dom.js";
import { contextMenu, createMenu } from "./menu.js";
import { clamp, draggable, isMaximized, moveWithKeys, resizable, toggleMaximize, zoomTitle } from "./window.js";
const titleBar = (win) => win.querySelector(":scope > .win2k-titlebar");
const inTitle = (win, selector) => titleBar(win)?.querySelector(selector) ?? null;
const BAR = 160;
export function desktop(root, { signal, tasks, outline } = {}) {
  if (signal?.aborted) {
    const noop = () => {};
    return { open: noop, close: noop, minimize: noop, raise: noop, adopt: noop, windows: () => [] };
  }
  const stack = [];
  const buttons = new Map;
  const minimized = new WeakSet;
  const bars = new Map;
  const keepsBars = root.matches(".win2k-mdi");
  const visible = () => stack.filter((win) => !win.hidden);
  let idle = false;
  const setBar = (win, on) => {
    const button = on ? inTitle(win, ".win2k-minimize") : bars.get(win)?.button ?? inTitle(win, ".win2k-restore");
    if (on) {
      const taken = [...bars.values()].map(({ slot }) => slot);
      const slot = Array.from({ length: taken.length + 1 }, (_, i) => i).find((i) => !taken.includes(i)) ?? 0;
      const row = Math.max(1, Math.floor(root.clientWidth / BAR));
      bars.set(win, { css: win.style.cssText, slot, button });
      win.classList.add("win2k-minimized");
      win.style.cssText = `inset: auto auto 0 ${slot % row * BAR}px; width: ${BAR}px; height: auto`;
      win.style.bottom = `${Math.floor(slot / row) * win.offsetHeight}px`;
    } else {
      win.style.cssText = bars.get(win)?.css ?? "";
      bars.delete(win);
      win.classList.remove("win2k-minimized");
    }
    button?.classList.toggle("win2k-minimize", !on);
    button?.classList.toggle("win2k-restore", on);
    button?.setAttribute("aria-label", on ? "Restore" : "Minimize");
  };
  const paint = () => {
    const top = idle ? undefined : visible().at(-1);
    stack.forEach((win, i) => {
      win.style.zIndex = String(i + 1);
      win.classList.toggle("win2k-inactive", win !== top);
      const button = buttons.get(win);
      if (!button)
        return;
      button.hidden = win.hidden && !minimized.has(win);
      button.setAttribute("aria-pressed", String(win === top));
    });
    tasks?.style.setProperty("--_n", String([...buttons.values()].filter((button) => !button.hidden).length));
  };
  const raise = (win) => {
    const i = stack.indexOf(win);
    if (i < 0 || i === stack.length - 1 && !win.classList.contains("win2k-inactive"))
      return;
    idle = false;
    stack.push(...stack.splice(i, 1));
    paint();
  };
  const open = (win) => {
    adopt(win);
    const shown = win.hidden;
    const small = bars.has(win) ? titleBar(win) : minimized.has(win) ? buttons.get(win) : undefined;
    const from = small?.getBoundingClientRect();
    if (bars.has(win))
      setBar(win, false);
    minimized.delete(win);
    win.hidden = false;
    raise(win);
    paint();
    clamp(win);
    zoomTitle(from, titleBar(win)?.getBoundingClientRect());
    if (!win.contains(document.activeElement))
      win.focus({ preventScroll: true });
    if (shown)
      emit(win, "open");
  };
  const hide = (win) => {
    const hadFocus = win.contains(document.activeElement);
    win.hidden = true;
    paint();
    if (hadFocus)
      visible().at(-1)?.focus({ preventScroll: true });
  };
  const minimize = (win) => {
    const idx = stack.indexOf(win);
    if (idx < 0)
      return;
    const from = titleBar(win)?.getBoundingClientRect();
    if (keepsBars) {
      if (bars.has(win))
        return;
      const hadFocus = win.contains(document.activeElement);
      setBar(win, true);
      stack.unshift(...stack.splice(idx, 1));
      paint();
      if (hadFocus)
        visible().at(-1)?.focus({ preventScroll: true });
    } else {
      minimized.add(win);
      hide(win);
    }
    zoomTitle(from, (keepsBars ? titleBar(win) : buttons.get(win))?.getBoundingClientRect());
  };
  const close = (win) => {
    if (!emit(win, "close", undefined, true))
      return;
    if (bars.has(win))
      setBar(win, false);
    minimized.delete(win);
    hide(win);
  };
  const maximize = (win) => {
    if (bars.has(win) || win.hidden)
      open(win);
    toggleMaximize(win, true);
  };
  const systemMenu = (win) => {
    const sizes = inTitle(win, ":is(.win2k-maximize, .win2k-restore)") !== null;
    const menu = createMenu([
      {
        label: "&Restore",
        action: () => bars.has(win) || minimized.has(win) ? open(win) : toggleMaximize(win, false)
      },
      { label: "&Move", action: () => void moveWithKeys(win, "move", { outline, signal }) },
      { label: "&Size", action: () => void moveWithKeys(win, "size", { outline, signal }) },
      { label: "Mi&nimize", action: () => minimize(win) },
      { label: "Ma&ximize", action: () => maximize(win) },
      "-",
      { label: "&Close", action: () => close(win) }
    ]);
    menu.setAttribute("aria-label", "System");
    const items = [...menu.querySelectorAll(".win2k-menu-item")];
    const update = () => {
      const min = bars.has(win) || minimized.has(win);
      const max = isMaximized(win) && !min;
      const off = [
        !max && !min,
        max || win.hidden,
        max || min || win.hidden || !sizes,
        min || !inTitle(win, ".win2k-minimize"),
        max || !sizes,
        false
      ];
      items.forEach((item, i) => {
        item.setAttribute("aria-disabled", String(off[i]));
      });
    };
    const targets = [titleBar(win), buttons.get(win)].filter((el) => el instanceof HTMLElement);
    for (const target of targets)
      target.addEventListener("contextmenu", update, { signal });
    contextMenu(targets, menu, { signal });
    signal?.addEventListener("abort", () => menu.remove());
  };
  const taskButton = (win) => {
    const label = win.dataset.title ?? inTitle(win, ".win2k-titlebar-text")?.textContent ?? "";
    const button = el("button", { type: "button", class: "win2k-button win2k-task", title: label }, win.dataset.icon ? el("img", { src: win.dataset.icon, alt: "" }) : false, el("span", { text: label }));
    button.addEventListener("click", () => {
      if (!win.hidden && !win.classList.contains("win2k-inactive"))
        minimize(win);
      else
        open(win);
    });
    signal?.addEventListener("abort", () => button.remove());
    return button;
  };
  const adopt = (win) => {
    if (stack.includes(win))
      return;
    stack.push(win);
    win.tabIndex = -1;
    if (!win.hasAttribute("role"))
      win.setAttribute("role", "region");
    draggable(win, { signal, outline });
    if (inTitle(win, ":is(.win2k-maximize, .win2k-restore)"))
      resizable(win, { signal, outline });
    win.addEventListener("pointerdown", () => raise(win), { signal, capture: true });
    win.addEventListener("focusin", () => raise(win), { signal });
    win.addEventListener("click", (event) => {
      const button = closest(event, ".win2k-titlebar-btn");
      if (!button || button.closest(".win2k-window") !== win)
        return;
      if (button.matches(".win2k-close"))
        close(win);
      else if (bars.has(win))
        button === bars.get(win)?.button ? open(win) : maximize(win);
      else if (button.matches(".win2k-minimize"))
        minimize(win);
      else if (button.matches(".win2k-maximize, .win2k-restore"))
        toggleMaximize(win);
    }, { signal });
    win.addEventListener("dblclick", (event) => {
      if (!bars.has(win) || closest(event, "button"))
        return;
      event.stopPropagation();
      open(win);
    }, { signal, capture: true });
    if (tasks) {
      const button = taskButton(win);
      buttons.set(win, button);
      tasks.append(button);
    }
    systemMenu(win);
    paint();
  };
  for (const win of root.querySelectorAll(":scope > .win2k-window:not(dialog)"))
    adopt(win);
  const leave = (event) => {
    if (idle || closest(event, ".win2k-window"))
      return;
    idle = true;
    paint();
  };
  root.addEventListener("pointerdown", leave, { signal });
  root.addEventListener("focusin", leave, { signal });
  window.addEventListener("resize", () => {
    for (const win of visible())
      if (!bars.has(win))
        clamp(win);
  }, { signal });
  return {
    open,
    close,
    minimize,
    raise,
    adopt,
    windows: () => stack.filter((win) => !win.hidden || minimized.has(win))
  };
}
export function clock(el, { signal } = {}) {
  if (signal?.aborted)
    return;
  let timer = 0;
  const tick = () => {
    const now = new Date;
    el.textContent = now.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
    el.title = now.toLocaleDateString([], { dateStyle: "full" });
    timer = window.setTimeout(tick, 60000 - now.getTime() % 60000);
  };
  tick();
  signal?.addEventListener("abort", () => clearTimeout(timer));
}
