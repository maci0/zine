/** Tabs that switch pages, with arrow keys. */

/**
 * Runs `.win2k-tabs` (`role="tablist"`): toggles `hidden` on panels linked via
 * `aria-controls`, moves the selected row beside the page when tabs wrap, and
 * emits `win2k:change` (`detail.tab`) on the list.
 * @param {HTMLElement} list @param {{ signal?: AbortSignal }} [options]
 */
export function tabs(list, { signal } = {}) {
  const every = () => /** @type {HTMLElement[]} */ ([...list.querySelectorAll('[role="tab"]')]);
  const all = () => every().filter((tab) => !tab.matches(':disabled, [aria-disabled="true"]'));
  const clear = () => {
    for (const tab of every()) tab.style.order = tab.style.flexBasis = tab.style.flexGrow = "";
  };

  let width = -1;
  /** Places the selected row at the bottom (under `wrap-reverse`) and justifies wrapped rows. */
  const layout = () => {
    width = list.clientWidth;
    const items = every();
    clear();
    if (items.length < 2 || !width) return;
    /** @type {{ tab: HTMLElement, w: number }[][]} */
    const rows = [];
    let last = Number.NaN;
    for (const tab of items) {
      const y = tab.offsetTop;
      const w = Math.max(1, tab.getBoundingClientRect().width - (tab.getAttribute("aria-selected") === "true" ? 4 : 0));
      if (!rows.length || Math.abs(y - last) > 4) {
        rows.push([{ tab, w }]);
        last = y;
      } else rows.at(-1)?.push({ tab, w });
    }
    if (rows.length < 2) return;
    const active = rows.findIndex((row) => row.some((entry) => entry.tab.getAttribute("aria-selected") === "true"));
    const ordered = active > 0 ? [rows[active], ...rows.filter((_, i) => i !== active)] : rows;
    ordered.forEach((row, i) => {
      if (!row) return;
      const total = row.reduce((sum, entry) => sum + entry.w, 0) || 1;
      for (const { tab, w } of row) {
        tab.style.order = String(i);
        tab.style.flexGrow = "1";
        tab.style.flexBasis = `${((w / total) * 99.9).toFixed(3)}%`;
      }
    });
  };

  /** @param {HTMLElement | undefined} tab @param {boolean} [focus] */
  const select = (tab, focus = false) => {
    if (!tab) return;
    const changed = tab.getAttribute("aria-selected") !== "true";
    for (const other of every()) {
      const on = other === tab;
      other.setAttribute("aria-selected", String(on));
      other.tabIndex = on ? 0 : -1;
      const page = document.getElementById(other.getAttribute("aria-controls") ?? "");
      if (page) page.hidden = !on;
    }
    layout();
    if (focus) tab.focus();
    if (changed) list.dispatchEvent(new CustomEvent("win2k:change", { bubbles: true, detail: { tab } }));
  };

  const observer = new ResizeObserver(() => {
    if (list.clientWidth !== width) layout();
  });
  observer.observe(list);
  signal?.addEventListener("abort", () => {
    observer.disconnect();
    clear();
  });

  select(all().find((tab) => tab.getAttribute("aria-selected") === "true") ?? all()[0]);
  list.addEventListener(
    "click",
    (event) => {
      const target = event.target;
      if (target instanceof Element) select(all().find((tab) => tab.contains(target)));
    },
    { signal },
  );
  list.addEventListener(
    "keydown",
    (event) => {
      const tabs = all();
      const at = tabs.indexOf(/** @type {HTMLElement} */ (document.activeElement));
      if (at < 0) return;
      const to = {
        ArrowRight: (at + 1) % tabs.length,
        ArrowLeft: at - 1,
        Home: 0,
        End: -1,
      }[event.key];
      if (to === undefined) return;
      select(tabs.at(to), true);
      event.preventDefault();
    },
    { signal },
  );
  return { select };
}
