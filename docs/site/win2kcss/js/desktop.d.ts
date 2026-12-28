export interface DesktopOptions {
    /** Removes every listener, taskbar button and system menu. */
    signal?: AbortSignal;
    /** A `.win2k-tasks` box that gets one button per window. */
    tasks?: HTMLElement | null;
    /** Drag a dotted frame instead of the window. */
    outline?: boolean | (() => boolean);
}
/**
 * Manages child `.win2k-window` elements of `root`: dragging, stacking, sizing
 * (when a maximize button exists), and `win2k-inactive` on background windows,
 * or on all of them after a click on `root` itself.
 *
 * Fires `win2k:open` on show and cancelable `win2k:close` before hide. Title
 * bars animate to/from taskbar buttons over `--win2k-zoom`. Optional `data-icon`
 * and `data-title` customize the taskbar button.
 *
 * In a `.win2k-mdi`, minimized windows stay as title bars at the bottom.
 */
export declare function desktop(root: HTMLElement, { signal, tasks, outline }?: DesktopOptions): {
    open: (win: HTMLElement) => void;
    close: (win: HTMLElement) => void;
    minimize: (win: HTMLElement) => void;
    raise: (win: HTMLElement) => void;
    adopt: (win: HTMLElement) => void;
    windows: () => HTMLElement[];
};
/** Keeps the time of day in an element, in the reader's own format. */
export declare function clock(el: HTMLElement, { signal }?: {
    signal?: AbortSignal;
}): void;
