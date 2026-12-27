import { closest, el, emit } from "./dom.js";
const TRIGGER = "[aria-haspopup]";
const menuOf = (trigger) => trigger.nextElementSibling?.matches(".win2k-menu") ? trigger.nextElementSibling : trigger.querySelector(":scope > .win2k-menu");
const triggerOf = (menu) => menu.previousElementSibling?.matches(TRIGGER) ? menu.previousElementSibling : menu.parentElement?.closest(`${TRIGGER}:not(.win2k-menu)`) ?? null;
const itemsOf = (menu) => {
  const expanded = menu.getAttribute("data-expanded") === "true";
  return [...menu.querySelectorAll(".win2k-menu-item")].filter((item) => {
    if (item.closest(".win2k-menu") !== menu || item.hidden || item.matches(":disabled"))
      return false;
    if (!expanded && item.hasAttribute("data-rare"))
      return false;
    if (expanded && item.classList.contains("win2k-menu-more"))
      return false;
    return true;
  });
};
const isOpen = (el) => el.getAttribute("aria-expanded") === "true";
const isDisabled = (el) => el.matches(':disabled, [aria-disabled="true"]');
function fit(menu) {
  menu.style.translate = "";
  menu.classList.remove("win2k-flip");
  const nested = menu.parentElement?.closest(".win2k-menu") !== null;
  let box = menu.getBoundingClientRect();
  const { clientWidth, clientHeight } = document.documentElement;
  if (nested && box.right > clientWidth) {
    menu.classList.add("win2k-flip");
    if (menu.getBoundingClientRect().left < 0)
      menu.classList.remove("win2k-flip");
    box = menu.getBoundingClientRect();
  }
  const dx = Math.min(0, clientWidth - box.right) || Math.max(0, -box.left);
  const dy = Math.min(0, clientHeight - box.bottom) || Math.max(0, -box.top);
  if (dx || dy)
    menu.style.translate = `${Math.max(dx, -box.left)}px ${Math.max(dy, -box.top)}px`;
}
let sliding;
function slide(menu) {
  const duration = Number.parseFloat(getComputedStyle(menu).animationDuration) * 1000;
  if (!duration)
    return;
  const flip = menu.classList.contains("win2k-flip");
  sliding = menu.animate([
    {
      transform: `translateX(${flip ? "" : "-"}100%)`,
      clipPath: flip ? "inset(0 100% -9px 0)" : "inset(0 -9px -9px 100%)"
    },
    { transform: "none", clipPath: "inset(0 -9px -9px 0)" }
  ], duration);
}
function collapseInside(container, self = true) {
  if (self && container instanceof HTMLElement)
    delete container.dataset.expanded;
  for (const menu of container?.querySelectorAll(".win2k-menu[data-expanded]") ?? []) {
    if (menu instanceof HTMLElement)
      delete menu.dataset.expanded;
  }
  for (const inner of container?.querySelectorAll('[aria-expanded="true"]') ?? []) {
    inner.setAttribute("aria-expanded", "false");
  }
}
function revealRare(menu, focusRare = false) {
  if (menu.dataset.expanded === "true")
    return;
  const firstRare = [...menu.querySelectorAll("[data-rare]")].find((item) => item.closest(".win2k-menu") === menu && !item.hidden && !item.matches(":disabled"));
  menu.dataset.expanded = "true";
  fit(menu);
  if (focusRare && firstRare)
    firstRare.focus();
}
function collapse(trigger) {
  collapseInside(menuOf(trigger));
  trigger.setAttribute("aria-expanded", "false");
}
function focusItem(item) {
  collapseInside(item?.closest(".win2k-menu"), false);
  item?.focus();
}
function expand(trigger, focus = "none") {
  const menu = menuOf(trigger);
  if (!menu || isDisabled(trigger))
    return;
  sliding?.finish();
  const opens = !isOpen(trigger);
  const level = trigger.closest(".win2k-menu, .win2k-menubar");
  for (const other of level?.querySelectorAll('[aria-expanded="true"]') ?? []) {
    if (other !== trigger && other instanceof HTMLElement)
      collapse(other);
  }
  trigger.setAttribute("aria-expanded", "true");
  fit(menu);
  if (opens && level?.matches(".win2k-menu"))
    slide(menu);
  const items = itemsOf(menu);
  if (focus !== "none")
    items.at(focus === "first" ? 0 : -1)?.focus();
}
const accessKey = (item) => (item.querySelector("u")?.textContent ?? item.textContent?.trim().charAt(0) ?? "").toLowerCase();
function check(item) {
  const role = item.getAttribute("role");
  if (role === "menuitemcheckbox") {
    item.setAttribute("aria-checked", String(item.getAttribute("aria-checked") !== "true"));
  } else if (role === "menuitemradio") {
    const group = item.closest('[role="group"], .win2k-menu');
    for (const other of group?.querySelectorAll('[role="menuitemradio"]') ?? []) {
      if (other.closest('[role="group"], .win2k-menu') === group) {
        other.setAttribute("aria-checked", String(other === item));
      }
    }
  }
}
function behave(root, {
  signal,
  button,
  open,
  close,
  onEdge
}) {
  let timer = 0;
  let x = 0;
  const later = (menu, run) => {
    clearTimeout(timer);
    const from = x;
    timer = window.setTimeout(() => {
      const next = menu.querySelector('[aria-expanded="true"] + .win2k-menu');
      if (next?.matches(":hover"))
        return;
      const nearer = next?.classList.contains("win2k-flip") ? from - x : x - from;
      if (next && nearer > 3)
        later(menu, run);
      else
        run();
    }, Number.parseFloat(getComputedStyle(menu).animationDelay) * 1000);
  };
  root.addEventListener("pointermove", (event) => {
    x = event.clientX;
  }, { signal });
  root.addEventListener("keydown", (event) => {
    const item = closest(event, ".win2k-menu-item");
    const menu = item?.closest(".win2k-menu");
    if (!(item instanceof HTMLElement) || !menu || event.ctrlKey || event.metaKey)
      return;
    const items = itemsOf(menu);
    const at = items.indexOf(item);
    const parent = triggerOf(menu);
    const nested = parent?.closest(".win2k-menu") != null;
    const { key } = event;
    clearTimeout(timer);
    if (key === "ArrowDown")
      focusItem(items[(at + 1) % items.length]);
    else if (key === "ArrowUp")
      focusItem(items.at(at - 1));
    else if (key === "Home")
      focusItem(items[0]);
    else if (key === "End")
      focusItem(items.at(-1));
    else if (key === "ArrowRight" && item.matches(TRIGGER))
      expand(item, "first");
    else if ((key === "ArrowLeft" || key === "Escape") && nested && parent) {
      collapse(parent);
      parent.focus();
    } else if (key === "ArrowRight" || key === "ArrowLeft") {
      if (parent)
        onEdge?.(event, parent);
    } else if (key === "Escape")
      close("title");
    else if (key === "Tab") {
      close("title");
      return;
    } else if ((key === "Enter" || key === " ") && item.matches(TRIGGER))
      expand(item, "first");
    else if (key.length === 1 && key !== " ") {
      const after = [...items.slice(at + 1), ...items.slice(0, at + 1)];
      const hits = after.filter((other) => accessKey(other) === key.toLowerCase());
      focusItem(hits[0]);
      if (hits.length === 1)
        hits[0]?.click();
    } else
      return;
    event.preventDefault();
    event.stopPropagation();
  }, { signal });
  root.addEventListener("click", (event) => {
    const item = closest(event, ".win2k-menu-item");
    if (!(item instanceof HTMLElement))
      return;
    if (isDisabled(item)) {
      event.preventDefault();
      event.stopImmediatePropagation();
    } else if (item.classList.contains("win2k-menu-more")) {
      event.preventDefault();
      event.stopImmediatePropagation();
      const menu = item.closest(".win2k-menu");
      if (menu instanceof HTMLElement)
        revealRare(menu, true);
    } else if (item.matches(TRIGGER)) {
      expand(item, event.detail === 0 ? "first" : "none");
    } else {
      close("back");
      check(item);
    }
  }, { signal, capture: true });
  root.addEventListener("click", (event) => {
    const item = closest(event, ".win2k-menu-item");
    if (item && !item.matches(TRIGGER))
      emit(item, "select");
  }, { signal });
  root.addEventListener("pointerover", (event) => {
    const item = closest(event, ".win2k-menu-item");
    if (!(item instanceof HTMLElement) || event.pointerType === "touch" || item === document.activeElement)
      return;
    item.focus({ preventScroll: true });
    x = event.clientX;
    const menu = item.closest(".win2k-menu") ?? root;
    later(menu, () => {
      if (!open())
        return;
      if (item.classList.contains("win2k-menu-more") && menu instanceof HTMLElement)
        revealRare(menu);
      else if (item.matches(TRIGGER))
        expand(item);
      else
        collapseInside(menu, false);
    });
  }, { signal });
  document.addEventListener("pointerdown", (event) => {
    if (!open() || !(event.target instanceof Node))
      return;
    if (!root.contains(event.target) && !button?.contains(event.target))
      close("stay");
  }, { signal, capture: true });
  window.addEventListener("blur", () => open() && close("stay"), { signal });
  signal?.addEventListener("abort", () => {
    clearTimeout(timer);
    if (open())
      close("stay");
  });
}
function focusMemory(root, signal) {
  let last = null;
  root.addEventListener("focusin", ({ relatedTarget }) => {
    if (!(relatedTarget instanceof Node && root.contains(relatedTarget)))
      last = relatedTarget;
  }, { signal });
  return () => {
    if (last instanceof HTMLElement && last.isConnected)
      last.focus({ preventScroll: true });
    else if (document.activeElement instanceof HTMLElement && root.contains(document.activeElement)) {
      document.activeElement.blur();
    }
  };
}
function prepare(menu) {
  for (const item of menu.querySelectorAll(".win2k-menu-item"))
    item.tabIndex = -1;
  for (const trigger of menu.querySelectorAll(TRIGGER)) {
    if (!trigger.hasAttribute("aria-expanded"))
      trigger.setAttribute("aria-expanded", "false");
  }
}
export function menubar(bar, { signal } = {}) {
  if (signal?.aborted)
    return;
  const titles = () => [...bar.querySelectorAll(".win2k-menubar-item")].filter((title) => !title.hidden && !title.matches(":disabled"));
  const back = focusMemory(bar, signal);
  const open = () => titles().some(isOpen);
  const close = (refocus) => {
    const current = titles().find(isOpen);
    for (const title of titles())
      if (title.matches(TRIGGER))
        collapse(title);
    if (refocus === "title")
      current?.focus();
    else if (refocus === "back")
      back();
  };
  const go = (title, show, focus = "first") => {
    if (!title)
      return;
    for (const other of titles())
      other.tabIndex = other === title ? 0 : -1;
    title.focus();
    if (show)
      expand(title, focus);
  };
  const beside = (from, step) => {
    const all = titles();
    return all.at((all.indexOf(from) + step) % all.length);
  };
  prepare(bar);
  titles().forEach((title, i) => {
    title.tabIndex = i === 0 ? 0 : -1;
  });
  bar.addEventListener("pointerdown", (event) => {
    const title = closest(event, ".win2k-menubar-item");
    if (!(title instanceof HTMLElement) || event.button !== 0)
      return;
    event.preventDefault();
    if (isOpen(title))
      close("back");
    else
      go(title, true, "none");
  }, { signal });
  bar.addEventListener("pointerover", (event) => {
    const title = closest(event, ".win2k-menubar-item");
    if (title instanceof HTMLElement && open() && !isOpen(title))
      go(title, true, "none");
  }, { signal });
  bar.addEventListener("click", (event) => {
    const title = closest(event, ".win2k-menubar-item");
    if (title instanceof HTMLElement && event.detail === 0 && title.matches(TRIGGER))
      go(title, true);
  }, { signal });
  bar.addEventListener("keydown", (event) => {
    const title = closest(event, ".win2k-menubar-item");
    if (!(title instanceof HTMLElement) || event.ctrlKey || event.metaKey)
      return;
    const { key } = event;
    if (key === "ArrowRight")
      go(beside(title, 1), open());
    else if (key === "ArrowLeft")
      go(beside(title, -1), open());
    else if (key === "ArrowDown")
      go(title, true);
    else if (key === "ArrowUp")
      go(title, true, "last");
    else if (key === "Home")
      go(titles()[0], open());
    else if (key === "End")
      go(titles().at(-1), open());
    else if (key === "Escape") {
      if (open())
        close("title");
      else
        back();
    } else if (key === "Tab") {
      if (open())
        close("stay");
      return;
    } else if (key.length === 1 && key !== " " && !event.altKey) {
      go(titles().find((other) => accessKey(other) === key.toLowerCase()), true);
    } else
      return;
    event.preventDefault();
    event.stopPropagation();
  }, { signal });
  behave(bar, {
    signal,
    open,
    close,
    onEdge: (event, title) => go(beside(title, event.key === "ArrowRight" ? 1 : -1), true)
  });
}
export function menuButton(button, { signal } = {}) {
  const menu = menuOf(button);
  if (!menu || signal?.aborted)
    return;
  prepare(menu);
  button.setAttribute("aria-expanded", "false");
  const close = (refocus) => {
    collapse(button);
    if (refocus !== "stay")
      button.focus();
  };
  button.addEventListener("click", (event) => {
    if (isOpen(button))
      close("title");
    else
      expand(button, event.detail === 0 ? "first" : "none");
  }, { signal });
  button.addEventListener("keydown", (event) => {
    if (event.key === "ArrowDown" || event.key === "ArrowUp")
      expand(button, event.key === "ArrowDown" ? "first" : "last");
    else if (event.key === "Escape" && isOpen(button))
      close("title");
    else if (event.key === "Tab") {
      if (isOpen(button))
        close("stay");
      return;
    } else
      return;
    event.preventDefault();
    event.stopPropagation();
  }, { signal });
  behave(menu, { signal, button, open: () => isOpen(button), close });
}
export function contextMenu(targets, menu, { signal } = {}) {
  if (signal?.aborted)
    return;
  const all = [targets].flat();
  const back = focusMemory(menu, signal);
  const close = (refocus) => {
    menu.hidden = true;
    collapseInside(menu);
    if (refocus !== "stay")
      back();
  };
  prepare(menu);
  menu.hidden = true;
  menu.style.position = "fixed";
  (all[0]?.closest("dialog") ?? document.body).append(menu);
  for (const target of all) {
    target.addEventListener("contextmenu", (event) => {
      event.preventDefault();
      event.stopPropagation();
      collapseInside(menu);
      let { clientX: x, clientY: y } = event;
      if (event.button !== 2 && !(event.button === 0 && event.ctrlKey) && event.pointerType !== "touch") {
        const from = document.activeElement && target.contains(document.activeElement) ? document.activeElement : target;
        const box = from.getBoundingClientRect();
        x = box.left + 8;
        y = box.top + 8;
      }
      menu.style.left = `${x}px`;
      menu.style.top = `${y}px`;
      menu.hidden = false;
      if (y + menu.offsetHeight > window.innerHeight)
        menu.style.top = `${Math.max(0, y - menu.offsetHeight)}px`;
      fit(menu);
      itemsOf(menu)[0]?.focus({ preventScroll: true });
    }, { signal });
  }
  menu.addEventListener("contextmenu", (event) => event.preventDefault(), { signal });
  behave(menu, { signal, open: () => !menu.hidden, close });
}
export function menuLabel(label) {
  const [text = "", shortcut] = label.split("\t");
  const out = document.createDocumentFragment();
  const [, before = "", key, after = ""] = /^((?:[^&]|&&)*)&([^&])(.*)$/su.exec(text) ?? [undefined, text];
  const plain = (part) => part.replaceAll("&&", "&");
  out.append(el("span", {}, plain(before), key ? el("u", { text: key }) : false, key ? plain(after) : false));
  if (shortcut)
    out.append(el("span", { class: "win2k-menu-shortcut", text: shortcut }));
  return out;
}
export function createMenu(entries) {
  const hasRare = entries.some((entry) => entry !== "-" && entry.rare);
  return el("ul", { class: "win2k-menu", role: "menu" }, ...entries.map((entry) => {
    if (entry === "-")
      return el("li", { class: "win2k-separator", role: "separator" });
    const role = entry.checked === undefined ? "menuitem" : entry.radio ? "menuitemradio" : "menuitemcheckbox";
    const item = el(entry.href ? "a" : "button", {
      href: entry.href,
      type: entry.href ? undefined : "button",
      class: entry.default ? "win2k-menu-item win2k-default" : "win2k-menu-item",
      role,
      "aria-checked": entry.checked === undefined ? undefined : String(entry.checked),
      "aria-disabled": entry.disabled ? "true" : undefined,
      "aria-haspopup": entry.items ? "menu" : undefined,
      "aria-expanded": entry.items ? "false" : undefined,
      "data-rare": entry.rare ? "" : undefined
    }, entry.icon ? el("img", { src: entry.icon, alt: "" }) : false, menuLabel(entry.label));
    if (entry.action)
      item.addEventListener("win2k:select", entry.action);
    const sub = entry.items ? createMenu(entry.items) : false;
    if (sub)
      sub.setAttribute("aria-label", item.textContent ?? "");
    return el("li", { role: "none" }, item, sub);
  }), hasRare ? el("li", { role: "none" }, el("button", {
    type: "button",
    class: "win2k-menu-item win2k-menu-more",
    role: "menuitem",
    "aria-label": "Show more items"
  })) : false);
}
