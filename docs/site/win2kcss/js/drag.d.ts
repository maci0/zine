/** Dragging, for the other modules. Not part of the API. */
/**
 * Tracks a pointer from `pointerdown` until release, Escape, or browser cancel;
 * invokes `move(dx, dy)` once movement passes `THRESHOLD`.
 */
export declare function track(target: HTMLElement, down: PointerEvent, move: (dx: number, dy: number) => void, done: (keep: boolean) => void, signal?: AbortSignal): void;
