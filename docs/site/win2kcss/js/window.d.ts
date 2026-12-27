export type Rect = {
    left: number;
    top: number;
    width: number;
    height: number;
};
export interface DragOptions {
    /** Removes added listeners. */
    signal?: AbortSignal;
    /** Drag a dotted frame and move the window on release (like disabling "Show window contents while dragging"); functions are called per drag. */
    outline?: boolean | (() => boolean);
}
/** The area a window lives in, in the coordinates `left` and `top` use. For tile.js. */
export declare function area(win: HTMLElement): {
    x: number;
    y: number;
    width: number;
    height: number;
};
/** For tile.js. */
export declare function place(win: HTMLElement, rect: Partial<Rect>): void;
/** Brings a window back inside its area, for when the area shrank. */
export declare function clamp(win: HTMLElement): void;
/**
 * Lets the title bar move the window, and a double click on it maximize. Escape
 * puts the window back. Fires `win2k:move` when it has moved.
 */
export declare function draggable(win: HTMLElement, { signal, outline }?: DragOptions): void;
/**
 * Adds the eight sizing handles. Escape puts the size back. Fires
 * `win2k:resize` when a drag has changed it.
 */
export declare function resizable(win: HTMLElement, { signal, outline }?: DragOptions): void;
/**
 * Animates a flying title bar between viewport rects (minimize, restore, maximize).
 * Duration comes from `--win2k-zoom`; `0s` or `prefers-reduced-motion` disables it.
 */
export declare function zoomTitle(from: DOMRect | undefined, to: DOMRect | undefined): void;
/** Whether the window fills its area. */
export declare function isMaximized(win: HTMLElement): boolean;
/**
 * Fills the area with the window, or puts it back. The maximize button changes
 * its glyph and its `aria-label` with the state. Fires `win2k:resize`.
 */
export declare function toggleMaximize(win: HTMLElement, on?: boolean): void;
/**
 * Moves or sizes a window via keyboard (system menu Move/Size): arrow keys adjust,
 * Enter commits, Escape cancels.
 * @returns A promise that settles when done.
 */
export declare function moveWithKeys(win: HTMLElement, mode: "move" | "size", { outline, signal }?: DragOptions): Promise<void>;
