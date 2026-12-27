/**
 * Adds top-edge resizing (snapping to row multiples) and optional auto-hiding to
 * a `.win2k-taskbar`. Resizing emits bubbling `win2k:resize` with `{ rows, height }`.
 * @returns Controls for rows and auto-hide.
 */
export declare function taskbar(bar: HTMLElement, { autohide, resizable, maxRows, signal, }?: {
    autohide?: boolean;
    resizable?: boolean;
    maxRows?: number;
    signal?: AbortSignal;
}): {
    setAutoHide: (on: boolean) => void;
    setRows: (rows: number) => void;
    rows: () => number;
};
