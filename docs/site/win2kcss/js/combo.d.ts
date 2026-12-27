/**
 * Runs an `<input class="win2k-edit win2k-combo" list="...">` with a list like those of
 * Windows in place of the browser's. The options come from the `<datalist>`, which
 * may change at any time.
 *
 * Typing keeps the options that start with the text. Down, Alt+Down, F4 and the
 * arrow open the list; Enter and a click choose, and the input fires its own
 * `input` and `change`.
 */
export declare function combo(input: HTMLInputElement, { signal }?: {
    signal?: AbortSignal;
}): void;
