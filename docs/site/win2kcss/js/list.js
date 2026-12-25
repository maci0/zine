/**
 * Selection with the pointer and the keyboard: list boxes, list views and
 * desktop icons.
 */

/** @typedef {{ signal?: AbortSignal }} Options Aborting `signal` removes every listener the call added. */

let ids = 0;
/** @param {Element} el */
const idOf = (el) => {
  el.id ||= `win2k-${++ids}`;
  return el.id;
};

/** How long typed letters count as one word. */
const TYPING = 1000;

/**
 * Finds the next item that starts with the letters typed so far.
 * @template {{ textContent: string | null }} [T=HTMLElement]
 * @returns {(key: string, items: T[], from: number) => T | undefined}
 */
export function typeahead() {
  let typed = "";
  let at = 0;
  return (key, items, from) => {
    const now = performance.now();
    typed = now - at > TYPING ? key : typed + key;
    at = now;
    // One letter repeated steps through the items that start with it.
    const same = [...typed].every((c) => c === typed[0]);
    const want = (same ? key : typed).toLowerCase();
    const start = same ? from + 1 : from;
    const order = [...items.slice(start), ...items.slice(0, start)];
    return order.find((item) => item.textContent?.trim().toLowerCase().startsWith(want));
  };
}

/**
 * Runs a `.win2k-listbox` (`role="listbox"`) or table `.win2k-listview`. Manages
 * focus via `aria-activedescendant` and selection via `aria-selected` (Ctrl/Shift
 * multi-select when `aria-multiselectable="true"`).
 *
 * Fires `win2k:change` on selection change and `win2k:activate` on the row for
 * Enter/double-click. Rows are queried dynamically so DOM updates work anytime.
 * @param {HTMLElement} box @param {Options} [options]
 */
export function listbox(box, { signal } = {}) {
  const items = () =>
    /** @type {HTMLElement[]} */ ([...box.querySelectorAll('[role="option"], tbody > tr')]).filter(
      (item) => !item.hidden && item.getAttribute("aria-disabled") !== "true",
    );
  const current = () => items().find((item) => item.id !== "" && item.id === box.getAttribute("aria-activedescendant"));
  const selected = () => items().filter((item) => item.getAttribute("aria-selected") === "true");
  const multiple = () => box.getAttribute("aria-multiselectable") === "true";
  const find = typeahead();
  /** Where a Shift selection starts. @type {HTMLElement | undefined} */
  let anchor;

  /**
   * @param {HTMLElement | undefined} item
   * @param {"only" | "toggle" | "range" | "none"} [mode]
   */
  const select = (item, mode = "only") => {
    if (!item) return;
    const all = items();
    const before = selected();
    box.setAttribute("aria-activedescendant", idOf(item));
    item.scrollIntoView({ block: "nearest" });
    if (mode === "range" && multiple()) {
      const ends = [all.indexOf(anchor ?? item), all.indexOf(item)].sort((a, b) => a - b);
      all.forEach((other, i) => {
        other.setAttribute("aria-selected", String(i >= (ends[0] ?? 0) && i <= (ends[1] ?? 0)));
      });
    } else if (mode === "toggle" && multiple()) {
      item.setAttribute("aria-selected", String(item.getAttribute("aria-selected") !== "true"));
      anchor = item;
    } else if (mode !== "none" || !multiple()) {
      for (const other of all) other.setAttribute("aria-selected", String(other === item));
      anchor = item;
    }
    const after = selected();
    if (after.length !== before.length || after.some((other, i) => other !== before[i])) {
      box.dispatchEvent(new CustomEvent("win2k:change", { bubbles: true, detail: { items: after } }));
    }
  };
  const activate = (/** @type {HTMLElement | undefined} */ item) =>
    item?.dispatchEvent(new CustomEvent("win2k:activate", { bubbles: true }));

  /** @param {Event} event */
  const hit = (event) => {
    const target = event.target;
    return target instanceof Element ? items().find((item) => item.contains(target)) : undefined;
  };

  if (!box.hasAttribute("tabindex")) box.tabIndex = 0;
  box.addEventListener(
    "click",
    (event) => select(hit(event), event.shiftKey ? "range" : event.ctrlKey || event.metaKey ? "toggle" : "only"),
    { signal },
  );
  box.addEventListener("dblclick", (event) => activate(hit(event)), { signal });
  box.addEventListener(
    "focus",
    () => {
      if (!current()) select(selected()[0] ?? items()[0], selected().length ? "none" : "only");
    },
    { signal },
  );
  box.addEventListener(
    "keydown",
    (event) => {
      if (event.target !== box || event.altKey) return;
      const all = items();
      const now = current();
      const at = now ? all.indexOf(now) : -1;
      const page = Math.max(1, Math.floor(box.clientHeight / (all[0]?.offsetHeight || 16)) - 1);
      const last = all.length - 1;
      const { key } = event;
      const to = {
        ArrowDown: Math.min(at + 1, last),
        ArrowUp: Math.max(at - 1, 0),
        Home: 0,
        End: last,
        PageDown: Math.min(at + page, last),
        PageUp: Math.max(at - page, 0),
      }[key];
      if (to !== undefined) select(all[to], event.shiftKey ? "range" : event.ctrlKey ? "none" : "only");
      else if (key === " ") select(now, multiple() ? "toggle" : "only");
      else if (key === "Enter") {
        if (!now) return;
        activate(now);
      } else if (key === "a" && event.ctrlKey && multiple()) {
        anchor = all[0];
        select(all[last], "range");
      } else if (key.length === 1 && !event.ctrlKey && !event.metaKey) select(find(key, all, at));
      else return;
      event.preventDefault();
    },
    { signal },
  );

  return { select, selected };
}

/**
 * Runs a `.win2k-icon` grid (e.g. `.win2k-icons`). Click selects; double-click,
 * Enter, or tap emits `win2k:activate` (and follows links). Arrow keys move to
 * the nearest icon in that direction.
 * @param {HTMLElement} root @param {Options} [options]
 */
export function icons(root, { signal } = {}) {
  const all = () => /** @type {HTMLElement[]} */ ([...root.querySelectorAll(".win2k-icon")]);
  const find = typeahead();
  /** @param {Event} event */
  const hit = (event) =>
    /** @type {HTMLElement | null} */ (event.target instanceof Element ? event.target.closest(".win2k-icon") : null);
  const activate = (/** @type {Element | null} */ icon) =>
    icon?.dispatchEvent(new CustomEvent("win2k:activate", { bubbles: true }));

  /** @param {HTMLElement | null | undefined} icon */
  const go = (icon) => {
    if (!icon) return;
    for (const other of all()) other.tabIndex = other === icon ? 0 : -1;
    icon.focus();
  };

  all().forEach((icon, i) => {
    icon.tabIndex = i === 0 ? 0 : -1;
    // The mask for the dither of a selected icon.
    const { src } = icon.querySelector("img") ?? {};
    if (src) icon.style.setProperty("--win2k-icon", `url("${CSS.escape(src)}")`);
  });
  root.addEventListener(
    "click",
    (event) => {
      const icon = hit(event);
      go(icon);
      const touch = event instanceof PointerEvent && event.pointerType === "touch";
      if (touch || event.detail === 0) activate(icon);
      else if (icon) event.preventDefault(); // An icon may be a link, which a single click must not follow.
    },
    { signal },
  );
  root.addEventListener("dblclick", (event) => hit(event)?.click(), { signal });
  root.addEventListener(
    "keydown",
    (event) => {
      const icon = hit(event);
      if (!icon || event.ctrlKey || event.metaKey || event.altKey) return;
      const [x, y] = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] }[event.key] ?? [];
      if (x !== undefined && y !== undefined) go(nearest(icon, all(), x, y));
      else if (event.key === "Home") go(all()[0]);
      else if (event.key === "End") go(all().at(-1));
      else if (event.key.length === 1 && event.key !== " ") go(find(event.key, all(), all().indexOf(icon)));
      else return;
      event.preventDefault();
    },
    { signal },
  );
}

/** @param {HTMLElement} from @param {HTMLElement[]} all @param {number} x @param {number} y */
function nearest(from, all, x, y) {
  const a = from.getBoundingClientRect();
  let best;
  let distance = Number.POSITIVE_INFINITY;
  for (const icon of all) {
    const b = icon.getBoundingClientRect();
    const along = (b.left - a.left) * x + (b.top - a.top) * y;
    const across = Math.abs((b.left - a.left) * y) + Math.abs((b.top - a.top) * x);
    if (along > 1 && along + 3 * across < distance) {
      best = icon;
      distance = along + 3 * across;
    }
  }
  return best;
}
