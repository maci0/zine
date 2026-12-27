import { el, emit } from "./dom.js";
import { track } from "./drag.js";
const ROW = 24;
const PAD = 4;
export function taskbar(bar, {
  autohide = false,
  resizable = true,
  maxRows = 4,
  signal
} = {}) {
  let rowCount = Math.max(1, Number(bar.dataset.rows) || 1);
  if (signal?.aborted)
    return { setAutoHide: () => {}, setRows: () => {}, rows: () => rowCount };
  let auto = autohide || bar.hasAttribute("data-autohide");
  let hideTimer = 0;
  const setRows = (n, fire = false) => {
    const next = Math.max(1, Math.min(maxRows, Math.round(n)));
    rowCount = next;
    if (next > 1) {
      bar.dataset.rows = String(next);
      bar.style.setProperty("--win2k-taskbar-rows", String(next));
    } else {
      delete bar.dataset.rows;
      bar.style.removeProperty("--win2k-taskbar-rows");
    }
    if (fire)
      emit(bar, "resize", { rows: next, height: next * ROW + PAD });
  };
  const keepOpen = () => bar.matches(":hover") || bar.matches(":focus-within") || bar.querySelector('[aria-expanded="true"]') !== null;
  const show = () => {
    clearTimeout(hideTimer);
    delete bar.dataset.hidden;
  };
  const scheduleHide = () => {
    clearTimeout(hideTimer);
    if (!auto)
      return;
    hideTimer = window.setTimeout(() => {
      if (auto && !keepOpen())
        bar.dataset.hidden = "true";
    }, 350);
  };
  const setAutoHide = (on) => {
    auto = on;
    clearTimeout(hideTimer);
    if (on) {
      bar.setAttribute("data-autohide", "");
      scheduleHide();
    } else {
      bar.removeAttribute("data-autohide");
      delete bar.dataset.hidden;
    }
  };
  let handle = null;
  if (resizable) {
    handle = el("div", { class: "win2k-taskbar-handle", "aria-hidden": "true" });
    bar.prepend(handle);
    handle.addEventListener("pointerdown", (down) => {
      if (down.button !== 0)
        return;
      const startRows = rowCount;
      const startHeight = bar.offsetHeight;
      let current = startRows;
      track(handle, down, (_dx, dy) => {
        const desired = Math.max(ROW + PAD, startHeight - dy);
        const limit = Math.max(1, Math.min(maxRows, Math.floor((window.innerHeight / 2 - PAD) / ROW)));
        const snapped = Math.max(1, Math.min(limit, Math.round((desired - PAD) / ROW)));
        if (snapped !== current) {
          current = snapped;
          setRows(snapped, true);
        }
      }, (keep) => {
        if (!keep)
          setRows(startRows, true);
      }, signal);
    }, { signal });
  }
  bar.addEventListener("pointerenter", show, { signal });
  bar.addEventListener("pointerleave", scheduleHide, { signal });
  bar.addEventListener("focusin", show, { signal });
  bar.addEventListener("focusout", scheduleHide, { signal });
  document.addEventListener("pointermove", (event) => {
    if (!auto)
      return;
    if (event.clientY >= window.innerHeight - 4) {
      show();
      scheduleHide();
    }
  }, { signal, passive: true });
  setRows(rowCount, false);
  if (auto)
    setAutoHide(true);
  signal?.addEventListener("abort", () => {
    clearTimeout(hideTimer);
    handle?.remove();
    delete bar.dataset.hidden;
  });
  return {
    setAutoHide,
    setRows: (n) => setRows(n, true),
    rows: () => rowCount
  };
}
