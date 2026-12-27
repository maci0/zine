/**
 * Displays `data-tooltip` text under `root` on hover delay or immediately on
 * keyboard focus (Escape hides) and links it as the element's accessible description.
 */
export declare function tooltips(root?: HTMLElement, { signal }?: {
    signal?: AbortSignal;
}): void;
