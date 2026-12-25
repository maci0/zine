/** The window that Alt+Tab shows. */

/**
 * Steps through windows with Ctrl+` (the key over Tab), and with Alt+Tab where
 * the system leaves it to the page. Shift goes back, releasing Ctrl or Alt opens
 * the window, Escape does not. `data-icon` on a window is the URL of its
 * picture, `data-title` a shorter name. Needs extras.css.
 * @param {{ windows: () => HTMLElement[], open: (win: HTMLElement) => void }} desktop
 *   What `desktop()` returns, or your own: the windows from bottom to top.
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
    panel = document.createElement("div");
    panel.className = "win2k-switcher";
    panel.popover = "manual";
    const icons = document.createElement("div");
    icons.className = "win2k-switcher-icons";
    for (const win of list) {
      const cell = document.createElement("span");
      if (win.dataset.icon) {
        const image = document.createElement("img");
        image.src = win.dataset.icon;
        image.alt = "";
        cell.append(image);
      }
      icons.append(cell);
    }
    const name = document.createElement("div");
    name.className = "win2k-switcher-name";
    name.setAttribute("role", "status");
    panel.append(icons, name);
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
