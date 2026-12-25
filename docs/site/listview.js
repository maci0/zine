/*
 * A report-style list view: raised headers that sort and resize, one selected
 * row, type-ahead. Only the rows in view exist, so 2,084 of them cost no more
 * than 40. Narrow lists show two lines per row instead of columns.
 */
import { clamp, coarse, h, image } from "./ui.js";

const OVERSCAN = 8;
const NARROW = 460;
const TYPE_PAUSE = 800;
let lists = 0;

export class ListView {
  /**
   * `columns`: { id, label, width, num, cell(item), sort(a, b), desc }[], the
   * first of which leads with `icon(item)`. `compact(item)` returns the second
   * line of a narrow row as { text, side }.
   */
  constructor({ label, columns, icon, sort, compact, empty = "", onOpen, onSelect, onContext }) {
    Object.assign(this, { columns, icon, compact, empty, onOpen, onSelect, onContext });
    this.sortBy = sort;
    this.items = [];
    this.at = -1;
    this.rows = new Map();
    this.id = `lv-${++lists}`;
    this.typed = "";

    this.head = h("div.lv-head", { role: "row", "aria-rowindex": 1 });
    this.body = h("div.lv-body", { role: "rowgroup" });
    this.scroll = h("div.lv-scroll", { role: "grid", tabindex: 0, "aria-label": label, "aria-readonly": "true" }, h("div", { role: "rowgroup", style: "display:contents" }, this.head), this.body);
    this.el = h("div.lv.sunken", null, this.scroll);
    for (const col of columns) {
      if (coarse) col.width = Math.round(col.width * 1.2);
      this.addHeader(col);
    }
    this.applyWidths();

    this.scroll.addEventListener("scroll", () => this.draw(), { passive: true });
    this.scroll.addEventListener("keydown", (ev) => this.onKey(ev));
    this.body.addEventListener("pointerdown", (ev) => {
      const at = this.indexAt(ev);
      if (at >= 0) this.select(at);
    });
    this.body.addEventListener("click", (ev) => {
      // One tap opens; a mouse needs the double click.
      if (ev.target.closest("a") || this.indexAt(ev) < 0) return;
      if (this.touch) this.open();
    });
    this.scroll.addEventListener("pointerdown", (ev) => {
      this.touch = ev.pointerType !== "mouse";
    }, true);
    this.body.addEventListener("dblclick", (ev) => {
      if (!this.touch && !ev.target.closest("a") && this.indexAt(ev) >= 0) this.open();
    });
    this.scroll.addEventListener("contextmenu", (ev) => {
      if (!this.selected || ev.target.closest("a") || !this.onContext) return;
      ev.preventDefault();
      const byMouse = ev.button === 2 && this.indexAt(ev) >= 0;
      const row = this.rows.get(this.at)?.getBoundingClientRect();
      this.onContext(this.selected, byMouse || !row ? { x: ev.clientX, y: ev.clientY } : { x: row.left + 20, y: row.bottom });
    });
    new ResizeObserver(() => this.measure()).observe(this.scroll);
  }

  addHeader(col) {
    const btn = h("button", { text: col.label, tabindex: -1, onclick: () => this.sortOn(col.id) });
    const cell = h(col.num ? "div.lv-col.num" : "div.lv-col", { role: "columnheader" }, btn);
    const size = h("span.lv-size", { "aria-hidden": "true" });
    let grab = null;
    size.addEventListener("pointerdown", (ev) => {
      grab = { x: ev.clientX, w: col.width };
      size.setPointerCapture(ev.pointerId);
      ev.preventDefault();
    });
    size.addEventListener("pointermove", (ev) => {
      if (!grab) return;
      col.width = Math.max(24, grab.w + ev.clientX - grab.x);
      this.applyWidths();
    });
    size.addEventListener("pointerup", () => {
      grab = null;
    });
    size.addEventListener("dblclick", () => {
      const cells = [...this.rows.values()].map((r) => r.children[this.columns.indexOf(col)]);
      col.width = Math.max(40, ...cells.map((c) => c.scrollWidth + 4));
      this.applyWidths();
    });
    cell.append(size);
    col.head = cell;
    this.head.append(cell);
  }

  applyWidths() {
    this.scroll.style.setProperty("--cols", this.columns.map((c) => `${c.width}px`).join(" "));
  }

  sortOn(id, desc) {
    const col = this.columns.find((c) => c.id === id);
    const same = this.sortBy.id === id;
    this.sortBy = { id, desc: desc ?? (same ? !this.sortBy.desc : Boolean(col.desc)) };
    this.setItems(this.items, { keep: true });
  }

  /** Shows `items`; `keep` holds on to the selected item where it is still there. */
  setItems(items, { keep = false } = {}) {
    const old = keep ? this.selected : null;
    const { id, desc } = this.sortBy;
    const col = this.columns.find((c) => c.id === id);
    this.items = items.toSorted((a, b) => (desc ? -1 : 1) * col.sort(a, b) || this.columns[0].sort(a, b));
    for (const c of this.columns) {
      c.head.removeAttribute("aria-sort");
      if (c === col) c.head.setAttribute("aria-sort", desc ? "descending" : "ascending");
    }
    this.scroll.setAttribute("aria-rowcount", String(items.length + 1));
    this.clear();
    this.at = old ? this.items.indexOf(old) : -1;
    if (!keep) this.scroll.scrollTop = 0;
    this.measure();
    if (this.at >= 0) this.reveal(this.at);
    if (!items.length) this.body.append(h("p.lv-empty", { text: this.empty }));
  }

  clear() {
    this.rows.clear();
    this.body.replaceChildren();
  }

  get selected() {
    return this.items[this.at] ?? null;
  }

  measure() {
    if (!this.scroll.clientWidth) return;
    const narrow = Boolean(this.compact) && this.scroll.clientWidth < NARROW;
    const row = narrow ? 44 : Number.parseInt(getComputedStyle(this.scroll).getPropertyValue("--row"), 10);
    if (row !== this.rowHeight || narrow !== this.narrow) {
      this.rowHeight = row;
      this.narrow = narrow;
      this.el.classList.toggle("lv-compact", narrow);
      if (this.items.length) this.clear();
    }
    this.headHeight = narrow ? 0 : this.head.offsetHeight;
    this.body.style.height = this.items.length ? `${this.items.length * row}px` : "";
    this.draw();
  }

  draw() {
    if (!this.rowHeight || !this.items.length) return;
    const top = this.scroll.scrollTop;
    const first = Math.max(0, Math.floor(top / this.rowHeight) - OVERSCAN);
    const last = Math.min(this.items.length - 1, Math.ceil((top + this.scroll.clientHeight) / this.rowHeight) + OVERSCAN);
    for (const [i, row] of this.rows) {
      if ((i < first || i > last) && i !== this.at) {
        row.remove();
        this.rows.delete(i);
      }
    }
    const fresh = document.createDocumentFragment();
    for (let i = first; i <= last; i++) if (!this.rows.has(i)) fresh.append(this.makeRow(i));
    if (this.at >= 0 && !this.rows.has(this.at)) fresh.append(this.makeRow(this.at));
    this.body.append(fresh);
  }

  makeRow(i) {
    const item = this.items[i];
    const row = h("div.lv-row", {
      role: "row",
      id: `${this.id}-${i}`,
      "aria-rowindex": i + 2,
      "aria-selected": String(i === this.at),
    });
    row.style.top = `${i * this.rowHeight}px`;
    row.at = i;
    if (this.narrow) {
      const { text, side } = this.compact(item);
      row.append(
        image(this.icon(item)),
        h("div.lv-main", { role: "gridcell" }, h("span.lv-name", { text: this.columns[0].cell(item) }), h("span", null, text)),
        h("div", { role: "gridcell" }, side ?? "")
      );
    } else {
      this.columns.forEach((col, c) => {
        const content = col.cell(item);
        const cell = h(c === 0 ? "div.lv-cell.lead" : col.num ? "div.lv-cell.num" : "div.lv-cell", { role: "gridcell" });
        if (c === 0) cell.append(image(this.icon(item)), h("span.lv-name", null, content));
        else cell.append(content);
        row.append(cell);
      });
    }
    this.rows.set(i, row);
    return row;
  }

  indexAt(ev) {
    return ev.target instanceof Element ? (ev.target.closest(".lv-row")?.at ?? -1) : -1;
  }

  select(at) {
    if (!this.items.length) return;
    const next = clamp(at, 0, this.items.length - 1);
    this.rows.get(this.at)?.setAttribute("aria-selected", "false");
    this.at = next;
    this.reveal(next);
    this.rows.get(next).setAttribute("aria-selected", "true");
    this.scroll.setAttribute("aria-activedescendant", `${this.id}-${next}`);
    this.onSelect?.(this.selected);
  }

  reveal(at) {
    const top = at * this.rowHeight;
    const view = this.scroll.clientHeight - this.headHeight;
    if (top < this.scroll.scrollTop) this.scroll.scrollTop = top;
    else if (top + this.rowHeight > this.scroll.scrollTop + view) this.scroll.scrollTop = top + this.rowHeight - view;
    this.draw();
  }

  open() {
    if (this.selected) this.onOpen?.(this.selected);
  }

  onKey(ev) {
    if (ev.target !== this.scroll || ev.ctrlKey || ev.metaKey || ev.altKey) return;
    const page = Math.max(1, Math.floor((this.scroll.clientHeight - this.headHeight) / this.rowHeight) - 1);
    const next = {
      ArrowDown: this.at + 1,
      ArrowUp: this.at < 0 ? 0 : this.at - 1,
      PageDown: this.at + page,
      PageUp: this.at - page,
      Home: 0,
      End: this.items.length - 1,
    }[ev.key];
    if (next !== undefined) this.select(next);
    else if (ev.key === "Enter") this.open();
    else if (ev.key.length === 1 && ev.key !== "/" && (ev.key !== " " || this.typed)) this.typeAhead(ev.key);
    else return;
    ev.preventDefault();
  }

  typeAhead(key) {
    clearTimeout(this.typeTimer);
    this.typeTimer = setTimeout(() => {
      this.typed = "";
    }, TYPE_PAUSE);
    this.typed += key.toLowerCase();
    const cell = this.columns[0].cell;
    const from = this.typed.length > 1 ? Math.max(0, this.at) : this.at + 1;
    for (let n = 0; n < this.items.length; n++) {
      const i = (from + n) % this.items.length;
      if (String(cell(this.items[i])).toLowerCase().startsWith(this.typed)) {
        this.select(i);
        return;
      }
    }
  }
}
