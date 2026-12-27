/**
 * Resizes the pane before a `.win2k-splitter` inside `.win2k-panes` via drag or
 * arrow/Home/End keys (Escape cancels drag). Fires `win2k:resize` on the bar (`detail.width`).
 */
export declare function splitter(bar: HTMLElement, { signal }?: {
    signal?: AbortSignal;
}): void;
