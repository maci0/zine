/**
 * Cycles windows via Ctrl and the backtick key (and Alt+Tab when permitted).
 * Shift reverses; releasing Ctrl/Alt activates the window; Escape cancels.
 * Reads optional `data-icon` and `data-title` from windows. Needs `extras.css`.
 */
export declare function switcher(desktop: {
    windows: () => HTMLElement[];
    open: (win: HTMLElement) => void;
}, { signal }?: {
    signal?: AbortSignal;
}): void;
