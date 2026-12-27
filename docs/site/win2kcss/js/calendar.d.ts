/**
 * Fills a `.win2k-calendar` with a month. Arrow keys, Home and End move the
 * selection; Page Up and Page Down go by month, with Ctrl by year.
 *
 * Fires `win2k:change` with the new `value` whenever it moves, and
 * `win2k:activate` when a click or Enter chooses it.
 * @returns An object whose `value`, `min` and `max` can be read and set.
 */
export declare function calendar(box: HTMLElement, { value, min, max, signal, }?: {
    /** The selected day, if there is one. */ value?: string;
    min?: string;
    max?: string;
    signal?: AbortSignal;
}): {
    value: string;
    min: string;
    max: string;
    focus: () => void;
};
/**
 * Runs a `.win2k-datefield`: an `<input type="date" class="win2k-edit">` followed by
 * a `<button>`. The button, Alt+Down and F4 drop a calendar within the `min`
 * and `max` of the input, which fires its own `input` and `change`.
 */
export declare function dateField(root: HTMLElement, { signal }?: {
    signal?: AbortSignal;
}): void;
