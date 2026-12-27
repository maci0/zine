/** History graphs that scroll like those of Task Manager. */
/**
 * Runs a `.win2k-graph`: the newest value enters at the right edge and pushes
 * the older ones and the grid to the left. Its `<svg>` needs one `<polyline>` per line.
 */
export declare function graph(box: HTMLElement, { max, step, signal, }?: {
    /** The value at the top. */ max?: number;
    step?: number;
    signal?: AbortSignal;
}): {
    /** Adds one value for each line, in their order, between 0 and `max`. */
    push: (...next: number[]) => void;
};
