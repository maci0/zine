/** A list view with columns for any number of rows: only those in view exist. */
import { closest, el, emit } from "./dom.js";
import { track } from "./drag.js";
import { typeahead } from "./list.js";

/** Rows kept above and below the visible ones. */
const OVERSCAN = 8;
/** Below this width a list with `compact` shows two lines per row. */
const NARROW = 460;
const MIN_COLUMN = 24;

/**
 * @template T
 * @typedef {object} Column
 * @property {string} id
 * @property {string} label
 * @property {number} width Pixels. Dragging the edge of the header changes it; a double click there fits the rows in view.
 * @property {(item: T) => string | Node} cell The content. In the first column it is the name, and typing finds it.
 * @property {(a: T, b: T) => number} [compare] Makes the column sort on a click.
 * @property {boolean} [descending] Sorts from the top the first time.
 * @property {boolean} [numeric] Aligns to the end.
 */
/**
 * @template T
 * @typedef {object} ListViewOptions
 * @property {Column<T>[]} columns
 * @property {{ id: string, descending?: boolean }} [sort] The first order.
 * @property {(item: T) => string} [icon] URL of a 16px picture in front of the name.
 * @property {(item: T) => { text: string | Node, side?: string | Node }} [compact] The second line and the end of a row in a narrow list.
 * @property {string} [empty] What an empty list says.
 * @property {AbortSignal} [signal] Removes every listener and element.
 */

/**
 * Populates an empty `.win2k-listview` (requires `aria-label` and `listview.css`).
 * Supports single selection via pointer, arrows, Home/End, Page Up/Down, and
 * typeahead; switches to two-line `compact` rows below 460 px.
 *
 * Fires `win2k:change` (`detail.items`), `win2k:activate` (`detail.item`) on
 * Enter/double-click/tap, and `win2k:resize` (`detail.id`, `detail.width`) on column resize.
 * @template T
 * @param {HTMLElement} box @param {ListViewOptions<T>} options
 */
export function listview(box, { columns, sort, icon, compact, empty = "", signal }) {
  /** @type {T[]} */
  let items = [];
  /** @type {Map<number, HTMLElement>} */
  const rows = new Map();
  let at = -1;
  let height = 0;
  let narrow = false;
  let touch = false;
  let order = sort;
  const widths = columns.map((column) => column.width);
  /** @type {ReturnType<typeof typeahead<{ i: number, textContent: string | null }>>} */
  const find = typeahead();
  const base = `win2k-lv-${Math.random().toString(36).slice(2, 8)}`;

  const head = el("div", { class: "win2k-header", role: "row", "aria-rowindex": "1" });
  const body = el("div", { class: "win2k-listview-rows", role: "rowgroup" });

  const heads = columns.map((column, i) => {
    const button = column.compare ? el("button", { type: "button", text: column.label }) : false;
    if (button) button.addEventListener("click", () => sortBy(column.id));
    return el(
      "div",
      { class: column.numeric ? "win2k-header-item win2k-listview-number" : "win2k-header-item", role: "columnheader" },
      button || column.label,
      sizer(i),
    );
  });

  /** The handle on the end of a header. @param {number} i */
  function sizer(i) {
    const grip = el("span", { class: "win2k-header-grip" });
    /** @param {number} width */
    const size = (width) => {
      widths[i] = Math.max(MIN_COLUMN, Math.round(width));
      applyWidths();
    };
    const sized = () => emit(box, "resize", { id: columns[i]?.id, width: widths[i] });
    grip.addEventListener("pointerdown", (event) => {
      if (event.button !== 0) return;
      event.preventDefault();
      const before = widths[i] ?? 0;
      track(
        grip,
        event,
        (dx) => size(before + dx),
        (keep) => {
          if (!keep) size(before);
          else if (widths[i] !== before) sized();
        },
      );
    });
    grip.addEventListener("dblclick", () => {
      const cells = [...rows.values()].map((row) => /** @type {HTMLElement} */ (row.children[i]));
      box.style.setProperty("--_cols", widths.map((width, c) => (c === i ? "max-content" : `${width}px`)).join(" "));
      size(Math.max(...cells.map((cell) => cell.offsetWidth)));
      sized();
    });
    return grip;
  }

  const applyWidths = () => box.style.setProperty("--_cols", widths.map((width) => `${width}px`).join(" "));

  const clear = () => {
    rows.clear();
    body.replaceChildren();
  };

  /** @param {number} i */
  const makeRow = (i) => {
    const item = /** @type {T} */ (items[i]);
    const second = narrow ? compact?.(item) : undefined;
    const cells = (second ? columns.slice(0, 1) : columns).map((column, c) =>
      el(
        "div",
        {
          class: column.numeric && !second ? "win2k-listview-cell win2k-listview-number" : "win2k-listview-cell",
          role: "gridcell",
        },
        c === 0 && icon ? el("img", { src: icon(item), alt: "" }) : false,
        c === 0 ? el("span", { class: "win2k-listview-label" }, column.cell(item)) : column.cell(item),
      ),
    );
    if (second) {
      cells.push(
        ...[second.text, second.side ?? ""].map((content) =>
          el("div", { class: "win2k-listview-cell", role: "gridcell" }, content),
        ),
      );
    }
    const row = el(
      "div",
      {
        class: "win2k-listview-row",
        role: "row",
        id: `${base}-${i}`,
        "data-index": String(i),
        "aria-rowindex": String(i + 2),
        "aria-selected": String(i === at),
      },
      ...cells,
    );
    row.style.top = `${i * height}px`;
    rows.set(i, row);
    return row;
  };

  const headHeight = () => (narrow ? 0 : head.offsetHeight);

  const draw = () => {
    if (!height) return;
    const top = box.scrollTop;
    const first = Math.max(0, Math.floor(top / height) - OVERSCAN);
    const last = Math.min(items.length - 1, Math.ceil((top + box.clientHeight) / height) + OVERSCAN);
    for (const [i, row] of rows) {
      // aria-activedescendant names the selected row, so it stays.
      if ((i >= first && i <= last) || i === at) continue;
      row.remove();
      rows.delete(i);
    }
    for (let i = first; i <= last; i++) if (!rows.has(i)) body.append(makeRow(i));
    if (at >= 0 && !rows.has(at)) body.append(makeRow(at));
  };

  /** Reads the row height from the sheet and picks the layout. */
  const measure = () => {
    if (!box.clientWidth || !items.length) return;
    const small = compact !== undefined && box.clientWidth < NARROW;
    if (small !== narrow) {
      narrow = small;
      box.classList.toggle("win2k-listview-compact", narrow);
      clear();
    }
    const probe = rows.values().next().value ?? body.appendChild(makeRow(0));
    if (probe.offsetHeight !== height) {
      height = probe.offsetHeight;
      clear();
    }
    body.style.height = `${items.length * height}px`;
    draw();
  };

  /** Selects a row by its place and scrolls to it. @param {number} to */
  const go = (to) => {
    if (!items.length) return;
    const next = Math.min(Math.max(to, 0), items.length - 1);
    const changed = next !== at;
    rows.get(at)?.setAttribute("aria-selected", "false");
    at = next;
    const top = at * height;
    const view = box.clientHeight - headHeight();
    if (top < box.scrollTop) box.scrollTop = top;
    else if (top + height > box.scrollTop + view) box.scrollTop = top + height - view;
    draw();
    rows.get(at)?.setAttribute("aria-selected", "true");
    box.setAttribute("aria-activedescendant", `${base}-${at}`);
    if (changed) emit(box, "change", { items: [items[at]] });
  };

  const activate = () => {
    const row = rows.get(at);
    if (at >= 0 && row) emit(row, "activate", { item: items[at] });
  };

  /** Replaces items, preserving selection if still present. @param {T[]} next */
  const setItems = (next) => {
    const kept = items[at];
    const column = columns.find((c) => c.id === order?.id);
    const sign = order?.descending ? -1 : 1;
    const compare = column?.compare;
    const tie = columns[0]?.compare;
    items = compare ? next.toSorted((a, b) => sign * compare(a, b) || (tie?.(a, b) ?? 0)) : [...next];
    heads.forEach((cell, i) => {
      if (compare && columns[i] === column) {
        cell.setAttribute("aria-sort", order?.descending ? "descending" : "ascending");
      } else cell.removeAttribute("aria-sort");
    });
    box.setAttribute("aria-rowcount", String(items.length + 1));
    clear();
    at = kept === undefined ? -1 : items.indexOf(kept);
    body.style.height = "";
    if (at < 0) {
      box.removeAttribute("aria-activedescendant");
      box.scrollTop = 0;
      if (kept !== undefined) emit(box, "change", { items: [] });
    }
    if (items.length) {
      measure();
      if (at >= 0) go(at);
    } else if (empty) {
      body.append(
        el("div", { class: "win2k-listview-empty", role: "row" }, el("div", { role: "gridcell", text: empty })),
      );
    }
  };

  /** Sorts by a column; the same one again turns the order around. @param {string} id @param {boolean} [descending] */
  const sortBy = (id, descending) => {
    const first = columns.find((column) => column.id === id)?.descending ?? false;
    order = { id, descending: descending ?? (order?.id === id ? !order.descending : first) };
    setItems(items);
  };

  /** @param {Event} event */
  const indexAt = (event) => {
    const row = closest(event, ".win2k-listview-row");
    return row instanceof HTMLElement ? Number(row.dataset.index) : -1;
  };
  /** @param {Event} event */
  const onControl = (event) => closest(event, "a, button, input") !== null;

  body.addEventListener("pointerdown", (event) => {
    touch = event.pointerType === "touch";
    // A finger may be scrolling; its click selects.
    if (!touch && indexAt(event) >= 0) go(indexAt(event));
  });
  body.addEventListener("click", (event) => {
    if (indexAt(event) < 0 || onControl(event)) return;
    go(indexAt(event));
    if (touch) activate();
  });
  body.addEventListener("dblclick", (event) => {
    if (!touch && indexAt(event) >= 0 && !onControl(event)) activate();
  });
  box.addEventListener("scroll", draw, { passive: true, signal });
  box.addEventListener(
    "keydown",
    (event) => {
      if (event.target !== box || event.ctrlKey || event.metaKey || event.altKey) return;
      const { key } = event;
      const page = Math.max(1, Math.floor((box.clientHeight - headHeight()) / (height || 17)) - 1);
      const to = {
        ArrowDown: at + 1,
        ArrowUp: Math.max(at, 1) - 1,
        PageDown: at + page,
        PageUp: at - page,
        Home: 0,
        End: items.length - 1,
      }[key];
      if (to !== undefined) go(to);
      else if (key === "Enter") activate();
      else if (key.length === 1) {
        const names = items.map((item, i) => {
          const name = columns[0]?.cell(item) ?? "";
          return { i, textContent: typeof name === "string" ? name : name.textContent };
        });
        const found = find(key, names, at);
        if (found) go(found.i);
      } else return;
      event.preventDefault();
    },
    { signal },
  );

  const observer = new ResizeObserver(measure);
  observer.observe(box);
  signal?.addEventListener("abort", () => {
    observer.disconnect();
    head.remove();
    body.remove();
  });

  box.setAttribute("role", "grid");
  box.setAttribute("aria-readonly", "true");
  if (!box.hasAttribute("tabindex")) box.tabIndex = 0;
  applyWidths();
  head.append(...heads);
  box.append(head, body);
  setItems([]);

  return {
    setItems,
    sort: sortBy,
    /** Selects an item and scrolls to it. @param {T} item */
    select: (item) => {
      const i = items.indexOf(item);
      if (i >= 0) go(i);
    },
    /** @returns {T | undefined} */
    selected: () => items[at],
  };
}
