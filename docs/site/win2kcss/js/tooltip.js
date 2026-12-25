/** Tooltips in the style of the period, for the pointer and for the keyboard. */

const DELAY = 500;

/**
 * Shows the `data-tooltip` text of any element below `root` after the pointer
 * rests on it, or at once when it gets keyboard focus. Escape hides it. The text
 * becomes the element's description for screen readers.
 * @param {HTMLElement} [root] @param {{ signal?: AbortSignal }} [options]
 */
export function tooltips(root = document.body, { signal } = {}) {
  const tip = document.createElement("div");
  tip.className = "win2k-tooltip";
  tip.id = "win2k-tooltip";
  tip.setAttribute("role", "tooltip");
  tip.hidden = true;
  tip.style.position = "fixed";
  tip.style.pointerEvents = "none";
  document.body.append(tip);
  let timer = 0;
  /** @type {Element | null} */
  let owner = null;

  const hide = () => {
    clearTimeout(timer);
    tip.hidden = true;
    owner?.removeAttribute("aria-describedby");
    owner = null;
  };
  /** @param {Element} el @param {number} x @param {number} y */
  const show = (el, x, y) => {
    hide();
    owner = el;
    tip.textContent = el.getAttribute("data-tooltip");
    (el.closest("dialog") ?? document.body).append(tip); // Above a modal dialog's page.
    tip.hidden = false;
    el.setAttribute("aria-describedby", tip.id);
    const { clientWidth, clientHeight } = document.documentElement;
    const top = y + tip.offsetHeight > clientHeight ? el.getBoundingClientRect().top - tip.offsetHeight - 2 : y;
    tip.style.left = `${Math.max(0, Math.min(x, clientWidth - tip.offsetWidth))}px`;
    tip.style.top = `${Math.max(0, top)}px`;
  };
  /** @param {Event} event */
  const target = (event) => (event.target instanceof Element ? event.target.closest("[data-tooltip]") : null);

  root.addEventListener(
    "pointerover",
    (event) => {
      const el = target(event);
      if (!el || el === owner || event.pointerType === "touch") return;
      hide();
      timer = window.setTimeout(() => show(el, event.clientX, event.clientY + 20), DELAY);
    },
    { signal },
  );
  root.addEventListener(
    "pointerout",
    (event) => {
      const el = target(event);
      if (el && !(event.relatedTarget instanceof Node && el.contains(event.relatedTarget))) hide();
    },
    { signal },
  );
  root.addEventListener(
    "focusin",
    (event) => {
      const el = target(event);
      if (!el?.matches(":focus-visible")) return;
      const box = el.getBoundingClientRect();
      show(el, box.left, box.bottom + 2);
    },
    { signal },
  );
  root.addEventListener("focusout", hide, { signal });
  root.addEventListener("pointerdown", hide, { signal });
  document.addEventListener("keydown", (event) => event.key === "Escape" && hide(), { signal });
  signal?.addEventListener("abort", () => {
    hide();
    tip.remove();
  });
}
