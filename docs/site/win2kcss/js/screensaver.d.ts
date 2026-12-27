export type SaverKind = "none" | "starfield" | "marquee" | "pipes";
/**
 * Draws a Windows 2000 style screen saver (`"starfield"`, `"marquee"`, `"pipes"`,
 * or `"none"`) onto `canvas`. Respects `prefers-reduced-motion` by rendering a
 * static frame instead of looping. `preview()` runs fullscreen until pointer
 * movement, click, or keypress.
 */
export declare function screenSaver(canvas: HTMLCanvasElement, { kind, text, color, background, signal, }?: {
    kind?: SaverKind;
    text?: string;
    color?: string;
    background?: string;
    signal?: AbortSignal;
}): {
    setKind: (next: SaverKind) => void;
    setText: (next: string) => void;
    start: () => void;
    stop: () => void;
    preview: () => void;
};
