/** Shared DOM and event helpers for internal modules. Not part of the API. */
/** Creates an element, assigns attributes/properties, and appends children. */
export declare function el<K extends keyof HTMLElementTagNameMap>(tag: K, props?: Record<string, unknown>, ...children: (Node | string | false | null | undefined)[]): HTMLElementTagNameMap[K];
/** The id of an element, which gets one if it has none. */
export declare const idOf: (node: Element) => string;
/** Dispatches a bubbling `win2k:*` CustomEvent. */
export declare const emit: (target: EventTarget, name: string, detail?: unknown, cancelable?: boolean) => boolean;
/** Finds the closest ancestor matching `selector` from an event's target. */
export declare const closest: (event: Event, selector: string) => Element | null;
