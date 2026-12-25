/**
 * Moving, sizing and maximizing `.win2k-window` elements.
 *
 * Geometry is written as inline left, top, width and height through the CSSOM,
 * which a `style-src 'self'` policy allows. A window moves within its offset
 * parent, or within the viewport when it is fixed or a modal dialog.
 */
import { track } from "./drag.js";

/** @typedef {{ left: number, top: number, width: number, height: number }} Rect */
/**
 * @typedef {object} DragOptions
 * @property {AbortSignal} [signal] Removes every listener the call added.
 * @property {boolean | (() => boolean)} [outline] Drag a dotted frame and move the
 * window when it is released, as Windows does with "Show window contents while
 * dragging" off. A function is asked at the start of each drag.
 */

/** SM_CXMINTRACK and SM_CYMINTRACK: the smallest size Windows lets you drag to. */
const MIN_WIDTH = 112;
const MIN_HEIGHT = 27;

/** Pixels of title bar that stay reachable at the sides. */
const KEEP = 48;

const EDGES = ["n", "s", "e", "w", "nw", "ne", "sw", "se"];

/** Where a window was before it was maximized. @type {WeakMap<HTMLElement, string>} */
const normal = new WeakMap();

/** @param {HTMLElement} win */
const titlebar = (win) => /** @type {HTMLElement | null} */ (win.querySelector(":scope > .win2k-titlebar"));

/**
 * The area a window lives in, in the coordinates `left` and `top` use.
 * @param {HTMLElement} win
 */
function area(win) {
  const parent = win.offsetParent;
  const page = document.documentElement;
  if (!parent || getComputedStyle(win).position === "fixed") {
    return { x: 0, y: 0, width: page.clientWidth, height: window.innerHeight };
  }
  // offsetParent also names a body that positions nothing.
  if (parent === document.body && getComputedStyle(parent).position === "static") {
    return { x: -window.scrollX, y: -window.scrollY, width: page.clientWidth, height: page.scrollHeight };
  }
  const box = parent.getBoundingClientRect();
  return {
    x: box.left + parent.clientLeft - parent.scrollLeft,
    y: box.top + parent.clientTop - parent.scrollTop,
    width: parent.clientWidth,
    height: parent.clientHeight,
  };
}

/** @param {HTMLElement} win @returns {Rect} */
function rectOf(win) {
  const box = win.getBoundingClientRect();
  const { x, y } = area(win);
  return { left: box.left - x, top: box.top - y, width: box.width, height: box.height };
}

/** @param {HTMLElement} win @param {Partial<Rect>} rect */
function place(win, rect) {
  const { style } = win;
  // A centered dialog has auto margins and opposite insets, which would fight left and top.
  style.margin = "0";
  style.right = "auto";
  style.bottom = "auto";
  for (const [name, value] of Object.entries(rect)) style.setProperty(name, `${Math.round(value)}px`);
}

/** The nearest position that keeps the title bar in reach. @param {HTMLElement} win @param {number} left @param {number} top */
function reachable(win, left, top) {
  const bounds = area(win);
  const bar = titlebar(win)?.offsetHeight ?? 18;
  return {
    left: Math.min(Math.max(left, KEEP - win.offsetWidth), bounds.width - KEEP),
    top: Math.min(Math.max(top, 0), Math.max(0, bounds.height - bar)),
  };
}

/** @param {HTMLElement} win @param {string} name @param {unknown} [detail] */
const emit = (win, name, detail) =>
  win.dispatchEvent(new CustomEvent(`win2k:${name}`, { bubbles: true, cancelable: true, detail }));

/**
 * Brings a window back inside its area, for when the area shrank.
 * @param {HTMLElement} win
 */
export function clamp(win) {
  if (isMaximized(win) || win.hidden) return;
  const { left, top } = rectOf(win);
  place(win, reachable(win, left, top));
}

/** The dotted frame of an outline drag, over everything the window is over. @param {HTMLElement} win */
function frameOf(win) {
  const frame = document.createElement("div");
  frame.className = "win2k-drag-frame";
  frame.style.position = getComputedStyle(win).position;
  if (win.matches(":modal")) {
    frame.popover = "manual";
    document.body.append(frame);
    frame.showPopover();
  } else win.after(frame);
  return frame;
}

/**
 * One change of place or size, shown on the window or on a frame until it is
 * kept or undone. Keeping it fires the event `name`.
 * @param {HTMLElement} win @param {"move" | "resize"} name @param {DragOptions["outline"]} outline
 */
function change(win, name, outline) {
  const before = win.style.cssText;
  const start = rectOf(win);
  const framed = typeof outline === "function" ? outline() : outline;
  /** @type {HTMLElement | undefined} */
  let frame;
  /** @type {Partial<Rect> | undefined} */
  let rect;
  return {
    start,
    current: () => ({ ...start, ...rect }),
    /** @param {Partial<Rect>} next */
    show(next) {
      rect = next;
      if (framed) {
        frame ??= frameOf(win);
        place(frame, { ...start, ...rect });
      } else place(win, rect);
    },
    /** @param {boolean} keep */
    end(keep) {
      frame?.remove();
      if (!rect) return;
      if (!keep) win.style.cssText = before;
      else {
        place(win, rect);
        emit(win, name);
      }
    },
  };
}

/**
 * Lets the title bar move the window, and a double click on it maximize. Escape
 * puts the window back. Fires `win2k:move` when it has moved.
 * @param {HTMLElement} win Positioned `absolute` or `fixed`. @param {DragOptions} [options]
 */
export function draggable(win, { signal, outline } = {}) {
  const bar = titlebar(win);
  if (!bar) return;
  bar.addEventListener(
    "pointerdown",
    (event) => {
      if (event.button !== 0 || isMaximized(win) || onButton(event)) return;
      const { start, show, end } = change(win, "move", outline);
      track(bar, event, (dx, dy) => show(reachable(win, start.left + dx, start.top + dy)), end);
    },
    { signal },
  );
  bar.addEventListener(
    "dblclick",
    (event) => {
      if (!onButton(event) && win.querySelector(":scope > .win2k-titlebar :is(.win2k-maximize, .win2k-restore)")) {
        toggleMaximize(win);
      }
    },
    { signal },
  );
}

/** @param {Event} event */
const onButton = (event) =>
  event.target instanceof Element && event.target.closest("button, input, select, a") !== null;

/**
 * Adds the eight sizing handles. Escape puts the size back. Fires
 * `win2k:resize` when a drag has changed it.
 * @param {HTMLElement} win Positioned `absolute` or `fixed`. @param {DragOptions} [options]
 */
export function resizable(win, { signal, outline } = {}) {
  const handles = EDGES.map((edge) => {
    const handle = document.createElement("div");
    handle.className = "win2k-resize";
    handle.dataset.edge = edge;
    handle.addEventListener("pointerdown", (event) => {
      if (event.button !== 0 || isMaximized(win)) return;
      const { start, show, end } = change(win, "resize", outline);
      track(handle, event, (dx, dy) => show(sized(start, edge, dx, dy)), end);
    });
    return handle;
  });
  win.append(...handles);
  signal?.addEventListener("abort", () => {
    for (const handle of handles) handle.remove();
  });
}

/** `start` with one edge or corner moved. @param {Rect} start @param {string} edge @param {number} dx @param {number} dy */
function sized(start, edge, dx, dy) {
  const rect = { ...start };
  if (edge.includes("e")) rect.width = Math.max(MIN_WIDTH, start.width + dx);
  if (edge.includes("s")) rect.height = Math.max(MIN_HEIGHT, start.height + dy);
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

/**
 * Lets a title bar fly from one place to another, as Windows does when a window
 * is minimized, restored or maximized. `--win2k-zoom` is the time it takes; 0s
 * turns it off, and so does `prefers-reduced-motion`.
 * @param {DOMRect | undefined} from @param {DOMRect | undefined} to In the viewport.
 */
export function zoomTitle(from, to) {
  if (!from?.width || !to?.width) return;
  const bar = document.createElement("div");
  bar.className = "win2k-zoom";
  document.body.append(bar);
  // The sheet's time in seconds, whatever unit it was written in.
  const duration = Number.parseFloat(getComputedStyle(bar).animationDuration) * 1000;
  if (!duration) return bar.remove();
  const frames = [from, to].map(({ left, top, width }) => ({
    left: `${left}px`,
    top: `${top}px`,
    width: `${width}px`,
  }));
  bar.animate(frames, { duration, easing: "steps(10, end)" }).onfinish = () => bar.remove();
}

/** @param {HTMLElement} win */
export const isMaximized = (win) => normal.has(win);

/**
 * Fills the area with the window, or puts it back. The maximize button changes
 * its glyph and its `aria-label` with the state. Fires `win2k:resize`.
 * @param {HTMLElement} win @param {boolean} [on] Leave out to switch.
 */
export function toggleMaximize(win, on = !isMaximized(win)) {
  if (on === isMaximized(win)) return;
  const from = titlebar(win)?.getBoundingClientRect();
  if (on) {
    normal.set(win, win.style.cssText);
    // The frame hangs over the edges, as it does in Windows.
    place(win, { left: -4, top: -4 });
    win.style.width = "calc(100% + 8px)";
    win.style.height = "calc(100% + 8px)";
    win.style.maxWidth = "none";
    win.style.maxHeight = "none";
  } else {
    win.style.cssText = normal.get(win) ?? "";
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

/**
 * Moves or sizes a window from the keyboard, like Move and Size in a system
 * menu: arrow keys act, Enter keeps the result, Escape puts it back.
 * @param {HTMLElement} win @param {"move" | "size"} mode @param {Pick<DragOptions, "outline">} [options]
 * @returns {Promise<void>} Settles when the user is done.
 */
export function moveWithKeys(win, mode, { outline } = {}) {
  return new Promise((resolve) => {
    const { current, show, end } = change(win, mode === "move" ? "move" : "resize", outline);
    const done = new AbortController();
    const finish = (/** @type {boolean} */ keep) => {
      done.abort();
      end(keep);
      resolve();
    };
    document.addEventListener(
      "keydown",
      (event) => {
        const step = event.ctrlKey ? 1 : 10;
        const dx = { ArrowLeft: -step, ArrowRight: step }[event.key] ?? 0;
        const dy = { ArrowUp: -step, ArrowDown: step }[event.key] ?? 0;
        if (dx || dy) {
          const rect = current();
          show(mode === "move" ? reachable(win, rect.left + dx, rect.top + dy) : sized(rect, "se", dx, dy));
        } else if (event.key === "Enter" || event.key === "Tab") finish(true);
        else if (event.key === "Escape") finish(false);
        else return;
        event.preventDefault();
        event.stopImmediatePropagation();
      },
      { capture: true, signal: done.signal },
    );
    document.addEventListener("pointerdown", () => finish(true), { capture: true, signal: done.signal });
  });
}
