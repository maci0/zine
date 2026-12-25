/** Tabs that switch pages, with arrow keys. */

/**
 * Runs a `.win2k-tabs` with `role="tablist"`. Each tab names its page with
 * `aria-controls`; the pages of the other tabs get `hidden`. Fires
 * `win2k:change` on the list, with the tab as `detail.tab`.
 * @param {HTMLElement} list @param {{ signal?: AbortSignal }} [options]
 */
export function tabs(list, { signal } = {}) {
  const all = () =>
    /** @type {HTMLElement[]} */ ([...list.querySelectorAll('[role="tab"]:not(:disabled, [aria-disabled="true"])')]);

  /** @param {HTMLElement | undefined} tab @param {boolean} [focus] */
  const select = (tab, focus = false) => {
    if (!tab) return;
    const changed = tab.getAttribute("aria-selected") !== "true";
    for (const other of /** @type {NodeListOf<HTMLElement>} */ (list.querySelectorAll('[role="tab"]'))) {
      const on = other === tab;
      other.setAttribute("aria-selected", String(on));
      other.tabIndex = on ? 0 : -1;
      const page = document.getElementById(other.getAttribute("aria-controls") ?? "");
      if (page) page.hidden = !on;
    }
    if (focus) tab.focus();
    if (changed) list.dispatchEvent(new CustomEvent("win2k:change", { bubbles: true, detail: { tab } }));
  };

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
