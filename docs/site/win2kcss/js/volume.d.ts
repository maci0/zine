/** The volume control of the tray. */
/**
 * Toggles a `.win2k-flyout` containing a `.win2k-trackbar` and optional mute
 * check box from its tray button; closes on second click, Escape, or outside press.
 *
 * Fires `win2k:change` on the flyout (`detail.volume` in 0..1, `detail.muted`),
 * including while dragging.
 */
export declare function volume(button: HTMLElement, flyout: HTMLElement, { signal }?: {
    signal?: AbortSignal;
}): {
    /** Shows a state that came from elsewhere. Fires nothing. */
    set: ({ volume: level, muted }: {
        volume?: number;
        muted?: boolean;
    }) => void;
} | undefined;
