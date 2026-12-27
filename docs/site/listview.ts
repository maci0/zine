/*
 * Adapter over win2kcss's virtualized report list view.
 * Keeps Zine's ListView API ({ label, columns, icon, sort, compact, empty,
 * onOpen, onSelect, onContext }) for explorer.js and taskmgr.js.
 */
import { coarse, h } from "./ui.js";
import { listview } from "./win2kcss/js/listview.js";

export class ListView {
  columns: any[];
  sortBy: any;
  onOpen: any;
  onSelect: any;
  onContext: any;
  el: any;
  scroll: any;
  inner: any;
  items: any[] = [];
  at = -1;

  constructor({
    label,
    columns,
    icon,
    sort,
    compact,
    empty = "",
    onOpen,
    onSelect,
    onContext,
  }: {
    label: string;
    columns: any[];
    icon?: any;
    sort?: any;
    compact?: any;
    empty?: string;
    onOpen?: any;
    onSelect?: any;
    onContext?: any;
  }) {
    this.columns = columns;
    this.sortBy = sort;
    this.onOpen = onOpen;
    this.onSelect = onSelect;
    this.onContext = onContext;

    const mapped = columns.map((col) => ({
      id: col.id,
      label: col.label,
      width: coarse ? Math.round(col.width * 1.2) : col.width,
      cell: col.cell,
      compare: col.sort,
      descending: Boolean(col.desc),
      numeric: Boolean(col.num),
    }));

    this.el = h("div.win2k-listview.win2k-sunken.lv", { "aria-label": label });
    this.scroll = this.el;
    this.inner = listview(this.el, {
      columns: mapped,
      sort: sort ? { id: sort.id, descending: Boolean(sort.desc) } : undefined,
      icon,
      compact,
      empty,
    });

    this.el.addEventListener("win2k:change", () => this.onSelect?.(this.selected));
    this.el.addEventListener("win2k:activate", (ev: CustomEvent) => this.onOpen?.(ev.detail.item));
    this.el.addEventListener("contextmenu", (ev: MouseEvent) => {
      const target = ev.target as Element | null;
      if (!this.selected || target?.closest?.("a") || !this.onContext) return;
      ev.preventDefault();
      const row = this.el.querySelector('.win2k-listview-row[aria-selected="true"]')?.getBoundingClientRect();
      const byMouse = ev.button === 2 && Boolean(target?.closest?.(".win2k-listview-row"));
      this.onContext(
        this.selected,
        byMouse || !row ? { x: ev.clientX, y: ev.clientY } : { x: row.left + 20, y: row.bottom },
      );
    });
  }

  get selected() {
    return this.inner.selected() ?? null;
  }

  select(item: any) {
    this.inner.select(item);
  }

  sortOn(id: string, desc?: boolean) {
    const col = this.columns.find((c) => c.id === id);
    const same = this.sortBy?.id === id;
    const descending = desc ?? (same ? !this.sortBy.desc : Boolean(col?.desc));
    this.sortBy = { id, desc: descending };
    this.inner.sort(id, descending);
  }

  setItems(items: any[], { keep = false } = {}) {
    this.items = items;
    const old = keep ? this.selected : null;
    this.inner.setItems(items);
    if (old && items.includes(old)) this.inner.select(old);
  }

  open() {
    if (this.selected) this.onOpen?.(this.selected);
  }
}
