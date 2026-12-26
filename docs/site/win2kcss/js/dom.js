export function el(tag, props, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props ?? {})) {
    if (value === undefined || value === false)
      continue;
    if (key === "class")
      node.className = String(value);
    else if (key === "text")
      node.textContent = String(value);
    else if (key !== "role" && !key.includes("-") && key in node) {
      node[key] = value;
    } else
      node.setAttribute(key, value === true ? "" : String(value));
  }
  for (const child of children)
    if (child !== false && child != null)
      node.append(child);
  return node;
}
let ids = 0;
export const idOf = (node) => {
  node.id ||= `win2k-${++ids}`;
  return node.id;
};
export const emit = (target, name, detail, cancelable = false) => target.dispatchEvent(new CustomEvent(`win2k:${name}`, { bubbles: true, cancelable, detail }));
export const closest = (event, selector) => event.target instanceof Element ? event.target.closest(selector) : null;
