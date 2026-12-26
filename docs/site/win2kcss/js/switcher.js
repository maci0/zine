/** The window that Alt+Tab shows. */
import { el } from "./dom.js";

/**
 * Cycles windows via Ctrl and the backtick key (and Alt+Tab when permitted).
 * Shift reverses; releasing Ctrl/Alt activates the window; Escape cancels.
 * Reads optional `data-icon` and `data-title` from windows. Needs `extras.css`.
 * @param {{ windows: () => HTMLElement[], open: (win: HTMLElement) => void }} desktop
 *   From `desktop()` or custom, ordered bottom-to-top.
 * @param {{ signal?: AbortSignal }} [options]
 */
export function switcher(desktop, { signal } = {}) {
  /** @type {HTMLElement[]} */
  let list = [];
  let at = 0;
  /** @type {HTMLElement | undefined} */
  let panel;

  /** @param {HTMLElement} win */
  const nameOf = (win) =>
    win.dataset.title ?? win.querySelector(":scope > .win2k-titlebar .win2k-titlebar-text")?.textContent?.trim() ?? "";

  const show = () => {
    list = desktop.windows().toReversed();
    if (list.length === 0) return;
    // From an active window the first step goes to the one below it.
    at = list[0]?.hidden || list[0]?.classList.contains("win2k-inactive") ? -1 : 0;
    panel = el(
      "div",
      { class: "win2k-switcher", popover: "manual" },
      el(
        "div",
        { class: "win2k-switcher-icons" },
        ...list.map((win) => el("span", {}, win.dataset.icon ? el("img", { src: win.dataset.icon, alt: "" }) : false)),
      ),
      el("div", { class: "win2k-switcher-name", role: "status" }),
    );
    document.body.append(panel);
    panel.showPopover();
  };

  /** @param {number} by */
  const step = (by) => {
    if (!panel) show();
    if (!panel) return;
    at = at < 0 && by < 0 ? list.length - 1 : (at + by + list.length) % list.length;
    const [icons, name] = panel.children;
    [...(icons?.children ?? [])].forEach((cell, i) => {
      if (i === at) cell.setAttribute("aria-current", "true");
      else cell.removeAttribute("aria-current");
    });
    if (name) name.textContent = nameOf(/** @type {HTMLElement} */ (list[at]));
  };

  /** @param {boolean} choose */
  const end = (choose) => {
    if (!panel) return;
    panel.remove();
    panel = undefined;
    const win = list[at];
    if (choose && win?.isConnected) desktop.open(win);
  };

  const options = { capture: true, signal };
  window.addEventListener(
    "keydown",
    (event) => {
      if ((event.code === "Backquote" && event.ctrlKey) || (event.key === "Tab" && event.altKey)) {
        step(event.shiftKey ? -1 : 1);
      } else if (panel && event.key === "Escape") end(false);
      else return;
      event.preventDefault();
      event.stopImmediatePropagation();
    },
    options,
  );
  window.addEventListener("keyup", (event) => (event.key === "Control" || event.key === "Alt") && end(true), options);
  window.addEventListener("blur", () => end(false), { signal });
  signal?.addEventListener("abort", () => end(false));
}
