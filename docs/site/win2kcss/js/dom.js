/** Shared DOM and event helpers for internal modules. Not part of the API. */

/**
 * Creates an element, assigns attributes/properties, and appends children.
 * @template {keyof HTMLElementTagNameMap} K
 * @param {K} tag
 * @param {Record<string, unknown>} [props]
 * @param {...(Node | string | false | null | undefined)} children
 * @returns {HTMLElementTagNameMap[K]}
 */
export function el(tag, props, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props ?? {})) {
    if (value === undefined || value === false) continue;
    if (key === "class") node.className = String(value);
    else if (key === "text") node.textContent = String(value);
    else if (key !== "role" && !key.includes("-") && key in node) {
      /** @type {Record<string, unknown>} */ (/** @type {unknown} */ (node))[key] = value;
    } else node.setAttribute(key, value === true ? "" : String(value));
  }
  for (const child of children) if (child !== false && child != null) node.append(child);
  return node;
}

/**
 * Dispatches a bubbling `win2k:*` CustomEvent.
 * @param {EventTarget} target @param {string} name @param {unknown} [detail] @param {boolean} [cancelable]
 */
export const emit = (target, name, detail, cancelable = false) =>
  target.dispatchEvent(new CustomEvent(`win2k:${name}`, { bubbles: true, cancelable, detail }));

/**
 * Finds the closest ancestor matching `selector` from an event's target.
 * @param {Event} event @param {string} selector
 */
export const closest = (event, selector) => (event.target instanceof Element ? event.target.closest(selector) : null);
