/** Lists and calendars that drop from a field. Not part of the API. */
/** Keeps an open `popover` below a field, or above it where that has more room. */
export declare function dropFrom(popup: HTMLElement, field: HTMLElement, { signal, indent }: {
    signal?: AbortSignal;
    indent?: number;
}): () => void;
