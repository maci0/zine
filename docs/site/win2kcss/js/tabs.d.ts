/** Tabs that switch pages, with arrow keys. */
/**
 * Runs `.win2k-tabs` (`role="tablist"`): toggles `hidden` on panels linked via
 * `aria-controls`, moves the selected row beside the page when tabs wrap, and
 * emits `win2k:change` (`detail.tab`) on the list.
 */
export declare function tabs(list: HTMLElement, { signal }?: {
    signal?: AbortSignal;
}): {
    select: (tab: HTMLElement | undefined, focus?: boolean) => void;
};
