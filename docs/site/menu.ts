/*
 * Popup menus: context menus, the Start menu, menu bars and their submenus.
 * An item is null for a separator, or { label, icon, key, run, href, items,
 * checked, radio, disabled, bold }; `label` marks its access key with "&".
 */
import { accessKey, clamp, h, image, plainLabel, reducedMotion } from "./ui.js";
import { menuLabel } from "./win2kcss/js/menu.js";

const open = []; // the open chain, outermost first
let restore = null; // where the focus goes when the chain closes
let onClosed = null;

export const menuIsOpen = () => open.length > 0;

function closeFrom(level) {
  for (const menu of open.splice(level)) {
    clearTimeout(menu.timer);
    menu.opener?.setAttribute("aria-expanded", "false");
    menu.el.remove();
  }
}

export function closeMenus(focusBack = false) {
  if (!open.length) return;
  closeFrom(0);
  const back = restore;
  const done = onClosed;
  restore = onClosed = null;
  done?.();
  if (focusBack) back?.focus();
}

function activate(item, level, row) {
  if (item.disabled) return;
  if (item.items) {
    openSub(item, level, row, true);
    return;
  }
  // The focus is back in the window before the command moves it on.
  closeMenus(true);
  item.run?.();
}

function openSub(item, level, row, focusFirst) {
  if (open[level + 1]?.opener !== row) {
    closeFrom(level + 1);
    row.setAttribute("aria-expanded", "true");
    const box = row.getBoundingClientRect();
    build(item.items, {
      level: level + 1,
      opener: row,
      label: plainLabel(item.label),
      icons: item.icons,
      x: box.right - 3,
      flipX: box.left + 3,
      y: box.top - 3,
      flipY: box.bottom + 3,
    });
  }
  if (focusFirst) rowsOf(open[level + 1].el)[0]?.focus();
}

const rowsOf = (el) => [...el.querySelectorAll(".win2k-menu-item, .menu-item")];

function build(source, at) {
  const items = typeof source === "function" ? source() : source;
  const list = h("div.menu-items");
  const el = h("div.win2k-menu.menu", { role: "menu", "aria-label": at.label });
  if (at.icons) el.classList.add(`icons${at.icons}`);
  if (at.banner) el.append(h("div.win2k-start-banner.menu-banner", { "aria-hidden": "true" }));
  el.append(list);
  const menu = { el, opener: at.opener, timer: 0 };
  const level = at.level;

  for (const item of items) {
    if (!item) {
      list.append(h("div.win2k-separator.menu-sep", { role: "separator" }));
      continue;
    }
    const role = item.checked === undefined ? "menuitem" : item.radio ? "menuitemradio" : "menuitemcheckbox";
    const row = h(item.href ? "a.win2k-menu-item.menu-item" : "button.win2k-menu-item.menu-item", {
      role,
      tabindex: -1,
      href: item.href,
      target: item.href?.startsWith("http") ? "_blank" : null,
      rel: item.href ? "noopener noreferrer" : null,
      "aria-checked": item.checked === undefined ? null : String(item.checked),
      "aria-disabled": item.disabled ? "true" : null,
      "aria-haspopup": item.items ? "menu" : null,
      "aria-expanded": item.items ? "false" : null,
      "data-access": accessKey(item.label),
    });
    if (item.bold) row.classList.add("win2k-default", "default");
    if (item.icon) row.append(image(item.icon, at.icons === 32 ? 32 : 16));
    row.append(h("span", null, menuLabel(item.label)));
    if (item.key) row.append(h("span.win2k-menu-shortcut.menu-key", { text: item.key }));
    row.addEventListener("click", (ev) => {
      if (item.href && !item.run) {
        // The browser follows the link itself.
        queueMicrotask(() => closeMenus(false));
        return;
      }
      ev.preventDefault();
      activate(item, level, row);
    });
    row.addEventListener("pointerenter", (ev) => {
      if (ev.pointerType !== "mouse") return;
      row.focus({ preventScroll: true });
      if (item.items) openSub(item, level, row, false);
      else closeFrom(level + 1);
    });
    row.item = item;
    list.append(row);
  }

  el.addEventListener("contextmenu", (ev) => ev.preventDefault());
  document.body.append(el);
  open[level] = menu;
  place(el, at);
  if (level === 0) el.querySelector(".menu-item")?.scrollIntoView({ block: "nearest" });
  return el;
}

/* Opens to the right and down, or to the other side where there is no room. */
function place(el, at) {
  if (at.above) el.style.maxHeight = `${at.y}px`;
  const { width, height } = el.getBoundingClientRect();
  let x = at.x;
  if (x + width > innerWidth) x = (at.flipX ?? at.x) - width;
  let y = at.y;
  let up = Boolean(at.above);
  if (up) y = at.y - height;
  else if (y + height > innerHeight) {
    y = (at.flipY ?? innerHeight) - height;
    up = true;
  }
  el.style.left = `${clamp(Math.round(x), 0, Math.max(0, innerWidth - width))}px`;
  el.style.top = `${clamp(Math.round(y), 0, Math.max(0, innerHeight - height))}px`;
  if (reducedMotion()) return;
  el.style.setProperty(up ? "--from-top" : "--from-bottom", "100%");
  el.style.setProperty(up ? "--from-bottom" : "--from-top", "0");
  el.classList.add("slide");
}

/** Opens a menu; `at` is { x, y } or { x, y, above: true } in client pixels. */
export function openMenu(items, at) {
  closeMenus(false);
  restore = at.back ?? document.activeElement;
  onClosed = at.onClosed ?? null;
  const el = build(items, { ...at, level: 0 });
  if (at.focusFirst !== false) rowsOf(el)[0]?.focus({ preventScroll: true });
  return el;
}

document.addEventListener(
  "keydown",
  (ev) => {
    if (!open.length) return;
    const level = open.findIndex((menu) => menu.el.contains(document.activeElement));
    if (level < 0) {
      if (ev.key === "Escape") closeMenus(true);
      return;
    }
    const rows = rowsOf(open[level].el);
    const row = document.activeElement;
    const at = rows.indexOf(row);
    const go = (n) => rows[(n + rows.length) % rows.length].focus();
    let used = true;
    if (ev.key === "ArrowDown") go(at + 1);
    else if (ev.key === "ArrowUp") go(at - 1);
    else if (ev.key === "Home") go(0);
    else if (ev.key === "End") go(rows.length - 1);
    else if (ev.key === "Enter" || ev.key === " ") (row as HTMLElement).click();
    else if (ev.key === "ArrowRight" && (row as any).item.items) openSub((row as any).item, level, row, true);
    else if ((ev.key === "ArrowLeft" || ev.key === "Escape") && level > 0) {
      open[level].opener.focus();
      closeFrom(level);
    } else if (ev.key === "Escape") closeMenus(true);
    else if (ev.key === "ArrowLeft" || ev.key === "ArrowRight") barStep?.(ev.key === "ArrowRight" ? 1 : -1);
    else if (ev.key === "Tab") closeMenus(true);
    else if (ev.key.length === 1 && !ev.ctrlKey && !ev.metaKey) {
      const key = ev.key.toLowerCase();
      const hits = rows.filter((r) => (r.dataset.access || r.textContent.trim()[0]?.toLowerCase()) === key);
      const next = hits.find((r) => rows.indexOf(r) > at) ?? hits[0];
      next?.focus();
      if (hits.length === 1 && next.dataset.access) next.click();
    } else used = false;
    if (used) {
      ev.preventDefault();
      ev.stopPropagation();
    }
  },
  true,
);

document.addEventListener(
  "pointerdown",
  (ev) => {
    if (!open.length || !(ev.target instanceof Element)) return;
    if (ev.target.closest(".menu") || ev.target.closest("[data-menu-owner]")) return;
    closeMenus(false);
  },
  true,
);
addEventListener("resize", () => closeMenus(false));
addEventListener("blur", () => closeMenus(false));

/* --- Menu bars --- */

let barStep = null; // moves the open menu to a neighbour of its bar

/** `menus` is { label, items }[], where `items` may be a function. */
export function menuBar(menus, label) {
  const bar = h("div.win2k-menubar.menubar", { role: "menubar", "aria-label": label });
  let current = -1;

  const tops = menus.map((menu, i) => {
    const top = h(
      "button.win2k-menubar-item.menubar-item",
      {
        role: "menuitem",
        tabindex: i === 0 ? 0 : -1,
        "aria-haspopup": "menu",
        "aria-expanded": "false",
        "data-menu-owner": true,
        "data-access": accessKey(menu.label),
      },
      menuLabel(menu.label),
    );
    top.addEventListener("pointerdown", (ev) => {
      if (ev.button !== 0) return;
      ev.preventDefault();
      if (current === i) closeMenus(true);
      else show(i, false);
    });
    top.addEventListener("click", (ev) => {
      if (ev.detail === 0) show(i, true);
    });
    top.addEventListener("pointerenter", () => {
      if (current >= 0 && current !== i) show(i, false);
    });
    bar.append(top);
    return top;
  });

  function show(i, focusFirst) {
    const back = current >= 0 ? restore : outside();
    closeMenus(false);
    current = i;
    const top = tops[i];
    const box = top.getBoundingClientRect();
    top.setAttribute("aria-expanded", "true");
    openMenu(menus[i].items, {
      x: box.left,
      y: box.bottom,
      flipX: box.right,
      flipY: box.top,
      label: plainLabel(menus[i].label),
      back,
      focusFirst,
      onClosed: () => {
        top.setAttribute("aria-expanded", "false");
        current = -1;
        barStep = null;
      },
    });
    if (!focusFirst) top.focus({ preventScroll: true });
    barStep = (step) => show((current + step + tops.length) % tops.length, true);
  }

  // What had the focus before the bar took it; the bar itself is no place to return to.
  let before = null;
  const outside = () => (bar.contains(document.activeElement) ? before : document.activeElement);
  bar.addEventListener("focusin", (ev) => {
    if (ev.relatedTarget && !bar.contains(ev.relatedTarget) && !ev.relatedTarget.closest(".menu"))
      before = ev.relatedTarget;
  });

  bar.addEventListener("keydown", (ev) => {
    const at = tops.indexOf(document.activeElement);
    if (at < 0) return;
    const step = { ArrowRight: 1, ArrowLeft: -1 }[ev.key];
    if (step) {
      const next = (at + step + tops.length) % tops.length;
      if (current >= 0) show(next, false);
      else tops[next].focus();
    } else if (ev.key === "ArrowDown" || ev.key === "ArrowUp" || ev.key === "Enter" || ev.key === " ") show(at, true);
    else if (ev.key === "Escape" && current < 0) before?.focus();
    else {
      const hit = tops.findIndex((t) => t.dataset.access === ev.key.toLowerCase());
      if (hit < 0) return;
      show(hit, true);
    }
    ev.preventDefault();
    ev.stopPropagation();
  });
  bar.focusFirst = () => tops[0].focus();
  return bar;
}
