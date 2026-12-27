import { closest, el, emit } from "./dom.js";
import { track } from "./drag.js";
const MIN_WIDTH = 112;
const MIN_HEIGHT = 27;
const KEEP = 48;
const EDGES = ["n", "s", "e", "w", "nw", "ne", "sw", "se"];
const normal = new WeakMap;
const titlebar = (win) => win.querySelector(":scope > .win2k-titlebar");
export function area(win) {
  const parent = win.offsetParent;
  const page = document.documentElement;
  if (!parent || getComputedStyle(win).position === "fixed") {
    return { x: 0, y: 0, width: page.clientWidth, height: window.innerHeight };
  }
  if (parent === document.body && getComputedStyle(parent).position === "static") {
    return { x: -window.scrollX, y: -window.scrollY, width: page.clientWidth, height: page.scrollHeight };
  }
  const box = parent.getBoundingClientRect();
  return {
    x: box.left + parent.clientLeft - parent.scrollLeft,
    y: box.top + parent.clientTop - parent.scrollTop,
    width: parent.clientWidth,
    height: parent.clientHeight
  };
}
function rectOf(win) {
  const box = win.getBoundingClientRect();
  const { x, y } = area(win);
  return { left: box.left - x, top: box.top - y, width: box.width, height: box.height };
}
export function place(win, rect) {
  const { style } = win;
  style.margin = "0";
  style.right = "auto";
  style.bottom = "auto";
  for (const [name, value] of Object.entries(rect))
    style.setProperty(name, `${Math.round(value)}px`);
}
function reachable(win, left, top, bounds = area(win), width = win.offsetWidth, bar = titlebar(win)?.offsetHeight ?? 18) {
  return {
    left: Math.min(Math.max(left, KEEP - width), bounds.width - KEEP),
    top: Math.min(Math.max(top, 0), Math.max(0, bounds.height - bar))
  };
}
export function clamp(win) {
  if (isMaximized(win) || win.hidden)
    return;
  const { left, top } = rectOf(win);
  place(win, reachable(win, left, top));
}
function frameOf(win) {
  const frame = el("div", { class: "win2k-drag-frame" });
  frame.style.position = getComputedStyle(win).position;
  if (win.matches(":modal")) {
    frame.popover = "manual";
    document.body.append(frame);
    frame.showPopover();
  } else
    win.after(frame);
  return frame;
}
function change(win, name, outline) {
  const before = win.style.cssText;
  const start = rectOf(win);
  const framed = typeof outline === "function" ? outline() : outline;
  let frame;
  let rect;
  return {
    start,
    current: () => ({ ...start, ...rect }),
    show(next) {
      rect = next;
      if (framed) {
        frame ??= frameOf(win);
        place(frame, { ...start, ...rect });
      } else
        place(win, rect);
    },
    end(keep) {
      frame?.remove();
      if (!rect)
        return;
      if (!keep) {
        const z = win.style.zIndex;
        win.style.cssText = before;
        if (z)
          win.style.zIndex = z;
      } else {
        place(win, rect);
        emit(win, name);
      }
    }
  };
}
export function draggable(win, { signal, outline } = {}) {
  const bar = titlebar(win);
  if (!bar || signal?.aborted)
    return;
  bar.style.touchAction = "none";
  signal?.addEventListener("abort", () => bar.style.removeProperty("touch-action"));
  bar.addEventListener("pointerdown", (event) => {
    if (event.button !== 0 || isMaximized(win) && !win.classList.contains("win2k-minimized") || onButton(event)) {
      return;
    }
    const { start, show, end } = change(win, "move", outline);
    const bounds = area(win);
    const width = win.offsetWidth;
    const barH = bar.offsetHeight || 18;
    track(bar, event, (dx, dy) => show(reachable(win, start.left + dx, start.top + dy, bounds, width, barH)), end, signal);
  }, { signal });
  bar.addEventListener("dblclick", (event) => {
    if (!onButton(event) && win.querySelector(":scope > .win2k-titlebar :is(.win2k-maximize, .win2k-restore)")) {
      toggleMaximize(win);
    }
  }, { signal });
}
const onButton = (event) => closest(event, "button, input, select, a") !== null;
export function resizable(win, { signal, outline } = {}) {
  if (signal?.aborted)
    return;
  const handles = EDGES.map((edge) => {
    const handle = el("div", { class: "win2k-resize", "data-edge": edge });
    handle.addEventListener("pointerdown", (event) => {
      if (event.button !== 0 || isMaximized(win))
        return;
      const { start, show, end } = change(win, "resize", outline);
      track(handle, event, (dx, dy) => show(sized(start, edge, dx, dy)), end, signal);
    });
    return handle;
  });
  win.append(...handles);
  signal?.addEventListener("abort", () => {
    for (const handle of handles)
      handle.remove();
  });
}
function sized(start, edge, dx, dy) {
  const rect = { ...start };
  if (edge.includes("e"))
    rect.width = Math.max(MIN_WIDTH, start.width + dx);
  if (edge.includes("s"))
    rect.height = Math.max(MIN_HEIGHT, start.height + dy);
  if (edge.includes("w")) {
    rect.width = Math.max(MIN_WIDTH, start.width - dx);
    rect.left = start.left + start.width - rect.width;
  }
  if (edge.includes("n")) {
    const height = Math.min(start.height - dy, start.top + start.height);
    rect.height = Math.max(MIN_HEIGHT, height);
    rect.top = start.top + start.height - rect.height;
  }
  return rect;
}
export function zoomTitle(from, to) {
  if (!from?.width || !to?.width)
    return;
  const bar = el("div", { class: "win2k-zoom" });
  document.body.append(bar);
  const duration = Number.parseFloat(getComputedStyle(bar).animationDuration) * 1000;
  if (!duration)
    return bar.remove();
  const frames = [from, to].map(({ left, top, width }) => ({
    left: `${left}px`,
    top: `${top}px`,
    width: `${width}px`
  }));
  bar.animate(frames, { duration, easing: "steps(10, end)" }).onfinish = () => bar.remove();
}
export function isMaximized(win) {
  return normal.has(win);
}
export function toggleMaximize(win, on = !isMaximized(win)) {
  if (on === isMaximized(win))
    return;
  const from = titlebar(win)?.getBoundingClientRect();
  if (on) {
    normal.set(win, win.style.cssText);
    place(win, { left: -4, top: -4 });
    win.style.width = "calc(100% + 8px)";
    win.style.height = "calc(100% + 8px)";
    win.style.maxWidth = "none";
    win.style.maxHeight = "none";
  } else {
    const z = win.style.zIndex;
    win.style.cssText = normal.get(win) ?? "";
    if (z)
      win.style.zIndex = z;
    normal.delete(win);
  }
  for (const button of win.querySelectorAll(":scope > .win2k-titlebar :is(.win2k-maximize, .win2k-restore)")) {
    button.classList.toggle("win2k-maximize", !on);
    button.classList.toggle("win2k-restore", on);
    button.setAttribute("aria-label", on ? "Restore" : "Maximize");
  }
  zoomTitle(from, titlebar(win)?.getBoundingClientRect());
  emit(win, "resize");
}
export function moveWithKeys(win, mode, { outline, signal } = {}) {
  if (signal?.aborted)
    return Promise.resolve();
  return new Promise((resolve) => {
    const { current, show, end } = change(win, mode === "move" ? "move" : "resize", outline);
    const done = new AbortController;
    const finish = (keep) => {
      done.abort();
      end(keep);
      resolve();
    };
    signal?.addEventListener("abort", () => finish(false), { signal: done.signal });
    document.addEventListener("keydown", (event) => {
      const step = event.ctrlKey ? 1 : 10;
      const dx = { ArrowLeft: -step, ArrowRight: step }[event.key] ?? 0;
      const dy = { ArrowUp: -step, ArrowDown: step }[event.key] ?? 0;
      if (dx || dy) {
        const rect = current();
        show(mode === "move" ? reachable(win, rect.left + dx, rect.top + dy) : sized(rect, "se", dx, dy));
      } else if (event.key === "Enter" || event.key === "Tab")
        finish(true);
      else if (event.key === "Escape")
        finish(false);
      else
        return;
      event.preventDefault();
      event.stopImmediatePropagation();
    }, { capture: true, signal: done.signal });
    document.addEventListener("pointerdown", () => finish(true), { capture: true, signal: done.signal });
  });
}
