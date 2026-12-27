/**
 * Selection with the pointer and the keyboard: list boxes, list views and
 * desktop icons.
 */
export type Options = {
    signal?: AbortSignal;
};
/** Finds the next item that starts with the letters typed so far. */
export declare function typeahead<T = HTMLElement>(textOf?: (item: T) => string | null | undefined): (key: string, items: readonly T[], from: number) => T | undefined;
/**
 * Runs a `.win2k-listbox` (`role="listbox"`) or table `.win2k-listview`. Manages
 * focus via `aria-activedescendant` and selection via `aria-selected` (Ctrl/Shift
 * multi-select when `aria-multiselectable="true"`).
 *
 * Fires `win2k:change` on selection change and `win2k:activate` on the row for
 * Enter/double-click. Rows are queried dynamically so DOM updates work anytime.
 *
 * Options with `aria-checked` have a check box: Space or a click on it changes the
 * attribute and fires `win2k:check`. In a table, Space clicks the
 * `<input type="checkbox" tabindex="-1">` of the row, which fires its own `change`.
 */
export declare function listbox(box: HTMLElement, { signal }?: Options): {
    select: (item: HTMLElement | undefined, mode?: "only" | "toggle" | "range" | "none") => void;
    selected: () => HTMLElement[];
};
/**
 * Runs a `.win2k-icon` or `.win2k-thumb` grid (e.g. `.win2k-icons`, `.win2k-thumbs`).
 * Click selects; double-click, Enter, or tap emits `win2k:activate` (and follows links).
 * Arrow keys move to the nearest item in that direction. On `.win2k-thumbs`, selection
 * updates `aria-selected` and emits `win2k:change`.
 */
export declare function icons(root: HTMLElement, { signal }?: Options): void;
