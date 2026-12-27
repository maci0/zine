/* Element helpers, stored settings and shared controls backed by win2kcss. */
import { tabs as win2kTabs } from "./win2kcss/js/tabs.js";
import { tooltips } from "./win2kcss/js/tooltip.js";

export const REPO = "https://github.com/maci0/zine";
export const BLOB = `${REPO}/blob/main/`;

export const byId = (id: string): any => document.getElementById(id);
export const icon16 = (name) => `site/icons/${name}-16.svg`;
export const icon32 = (name) => `site/icons/${name}.svg`;
/* A stylesheet resolves relative URLs in custom properties against itself. */
export const cssUrl = (src) => `url("${new URL(src, document.baseURI).href}")`;
export const glyph = (name) => `site/ui/${name}.svg`;
/** Fingers get larger text and rows, see the end of styles.css. */
export const coarse = matchMedia("(pointer: coarse)").matches;
export const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;

/**
 * Builds an element. `spec` is "tag.class.class"; `props` holds attributes,
 * "on..." listeners and the properties `text`, `value`, `checked`, `disabled`.
 */
export function h(spec: string, props?: Record<string, any> | null, ...children: any[]): any {
  const [tag, ...classes] = spec.split(".");
  const el: any = document.createElement(tag);
  if (classes.length) el.className = classes.join(" ");
  if (tag === "button") el.type = "button";
  for (const [name, value] of Object.entries(props ?? {})) {
    if (value === undefined || value === null || value === false) continue;
    if (name === "text") el.textContent = value;
    else if (name.startsWith("on")) el.addEventListener(name.slice(2), value);
    else if (name === "value" || name === "checked" || name === "disabled") el[name] = value;
    else el.setAttribute(name, value === true ? "" : String(value));
  }
  el.append(...children.filter((c) => c !== null && c !== undefined && c !== false));
  return el;
}

export const image = (src, size = 16) => h("img", { src, alt: "", width: size, height: size, draggable: "false" });

/** A link that leaves the page. */
export const external = (href, text) => h("a", { href, target: "_blank", rel: "noopener noreferrer" }, text);

/** Splits "&File" into its text and an underlined access key. */
export function accessLabel(label) {
  const at = label.indexOf("&");
  if (at < 0) return [label];
  return [label.slice(0, at), h("u", { text: label[at + 1] }), label.slice(at + 2)];
}
export const plainLabel = (label) => label.replace("&", "");
export const accessKey = (label) => {
  const at = label.indexOf("&");
  return at < 0 ? "" : label[at + 1].toLowerCase();
};

export const clamp = (value, low, high) => Math.max(low, Math.min(high, value));
export const plural = (n, noun) => `${n.toLocaleString("en-US")} ${noun}${n === 1 ? "" : "s"}`;
export function fileSize(bytes) {
  if (bytes < 1024) return `${bytes} bytes`;
  if (bytes < 1048576) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / 1048576).toFixed(2)} MB`;
}

/* Settings of the visitor. Storage may be blocked; the page works without. */
export const prefs = {
  get(key, fallback) {
    try {
      return localStorage.getItem(`zine.${key}`) ?? fallback;
    } catch {
      return fallback;
    }
  },
  set(key, value) {
    try {
      localStorage.setItem(`zine.${key}`, value);
    } catch {
      // Private mode: the setting lasts until the page is closed.
    }
  },
};

export function button(label, onclick, extra = {}) {
  return h("button.win2k-button.btn", { onclick, ...extra }, h("span", null, ...accessLabel(label)));
}

/** A flat toolbar button. `text` is optional; `tip` always names the button. */
export function tool({
  glyph: src,
  text,
  tip,
  onclick,
  pressed,
  disabled,
}: {
  glyph?: string;
  text?: string;
  tip?: string;
  onclick?: any;
  pressed?: string | boolean;
  disabled?: boolean;
}) {
  return h(
    "button.win2k-tool.tool",
    { "aria-label": tip, "data-tooltip": text === tip ? null : tip, "aria-pressed": pressed, onclick, disabled },
    src && image(src),
    text && h("span", { text }),
  );
}

export function checkbox(
  label: string,
  checked: boolean,
  onchange?: (v: boolean) => void,
  type = "checkbox",
  extra: Record<string, any> = {},
) {
  const inputCls = type === "radio" ? "input.win2k-radio" : "input.win2k-checkbox";
  const input = h(inputCls, { type, checked, onchange: () => onchange?.(input.checked), ...extra });
  const el = h("label.win2k-label.check", null, input, h("span", null, ...accessLabel(label)));
  el.input = input;
  return el;
}

export const select = (
  options: any[],
  value?: any,
  onchange?: (v: string) => void,
  extra: Record<string, any> = {},
) => {
  const el = h("select.win2k-select.field", { onchange: () => onchange?.(el.value), ...extra });
  for (const [key, text] of options) el.append(new Option(text, key));
  if (value !== undefined) el.value = value;
  return el;
};

/** Tabs after the ARIA pattern: arrows move, one tab stop. `pages` is [label, element][]. */
export function tabs(label: string, pages: any[], onchange?: (idx: number) => void) {
  const list = h("div.win2k-tabs.tabs", { role: "tablist", "aria-label": label });
  const holder = h("div.win2k-tab-page.tab-page");
  const id = `tabs-${++tabCount}`;
  const buttons = pages.map(([text, page], i) => {
    page.setAttribute("role", "tabpanel");
    page.id = `${id}-${i}`;
    page.hidden = i !== 0;
    const btn = h("button.win2k-tab.tab", { role: "tab", id: `${page.id}-tab`, "aria-controls": page.id, text });
    page.setAttribute("aria-labelledby", btn.id);
    list.append(btn);
    holder.append(page);
    return btn;
  });
  const api = win2kTabs(list);
  if (onchange) list.addEventListener("win2k:change", (ev: CustomEvent) => onchange(buttons.indexOf(ev.detail.tab)));
  return { list, holder, show: (at: number) => api.select(buttons[at]) };
}
let tabCount = 0;

/* --- Tooltips --- */

export function installTooltips() {
  tooltips(document.body);
}
