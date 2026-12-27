export interface Column<T> {
    id: string;
    label: string;
    /** Pixels. Dragging the edge of the header changes it; a double click there fits the rows in view. */
    width: number;
    /** The content. In the first column it is the name, and typing finds it. */
    cell: (item: T) => string | Node;
    /** Makes the column sort on a click. */
    compare?: (a: T, b: T) => number;
    /** Sorts from the top the first time. */
    descending?: boolean;
    /** Aligns to the end. */
    numeric?: boolean;
}
export interface ListViewOptions<T> {
    columns: Column<T>[];
    /** The first order. */
    sort?: {
        id: string;
        descending?: boolean;
    };
    /** URL of a 16px picture in front of the name. */
    icon?: (item: T) => string;
    /** The second line and the end of a row in a narrow list. */
    compact?: (item: T) => {
        text: string | Node;
        side?: string | Node;
    };
    /** What an empty list says. */
    empty?: string;
    /** Removes every listener and element. */
    signal?: AbortSignal;
}
/**
 * Populates an empty `.win2k-listview` (requires `aria-label` and `listview.css`).
 * Supports single selection via pointer, arrows, Home/End, Page Up/Down, and
 * typeahead; switches to two-line `compact` rows below 460 px.
 *
 * Fires `win2k:change` (`detail.items`), `win2k:activate` (`detail.item`) on
 * Enter/double-click/tap, and `win2k:resize` (`detail.id`, `detail.width`) on column resize.
 */
export declare function listview<T>(box: HTMLElement, { columns, sort, icon, compact, empty, signal }: ListViewOptions<T>): {
    setItems: (next: T[]) => void;
    sort: (id: string, descending?: boolean) => void;
    /** Selects an item and scrolls to it. */
    select: (item: T) => void;
    /** @returns {T | undefined} */
    selected: () => T | undefined;
};
