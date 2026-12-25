/**
 * Menu bars, menu buttons and context menus, with the keys Windows gives them.
 *
 * A trigger is an element with `aria-haspopup`, followed by its `.win2k-menu`:
 *
 *     <li role="none">
 *       <button class="win2k-menubar-item" role="menuitem" aria-haspopup="menu" aria-expanded="false">File</button>
 *       <ul class="win2k-menu" role="menu">...</ul>
 *     </li>
 *
 * Choosing an item closes the menu, puts focus back where it was, changes the
 * check mark if the item has one, and then clicks the item, so a plain click
 * listener works. `win2k:select` follows, and bubbles.
 */

/**
 * Where focus goes when a menu closes: nowhere, to the menu's title, or to what
 * had it before.
 * @typedef {"stay" | "title" | "back"} Refocus
 */
/** @typedef {{ signal?: AbortSignal }} Options Aborting `signal` removes every listener the call added. */

/**
 * @typedef {object} MenuEntry
 * @property {string} label `&` marks the access key, `&&` is an ampersand, and text after a tab is the shortcut.
 * @property {() => void} [action] Runs when the item is chosen.
 * @property {boolean} [checked] Present on items with a check mark.
 * @property {boolean} [radio] The mark is a dot, and the items around it lose theirs.
 * @property {string} [icon] URL of a 16 pixel image.
 * @property {string} [href] Makes the item a link.
 * @property {boolean} [default] Bold: what a double click would do.
 * @property {boolean} [disabled]
 * @property {MenuList} [items] A submenu.
 */
/** @typedef {(MenuEntry | "-")[]} MenuList `"-"` is a separator. */

/** MenuShowDelay: how long a pointer rests before a submenu opens. */
const DELAY = 400;

const TRIGGER = "[aria-haspopup]";

/** @param {Element} trigger */
const menuOf = (trigger) =>
  /** @type {HTMLElement | null} */ (
    trigger.nextElementSibling?.matches(".win2k-menu")
      ? trigger.nextElementSibling
      : trigger.querySelector(":scope > .win2k-menu")
  );

/** @param {Element} menu */
const triggerOf = (menu) =>
  /** @type {HTMLElement | null} */ (
    menu.previousElementSibling?.matches(TRIGGER)
      ? menu.previousElementSibling
      : (menu.parentElement?.closest(`${TRIGGER}:not(.win2k-menu)`) ?? null)
  );

/** @param {Element} menu */
const itemsOf = (menu) =>
  /** @type {HTMLElement[]} */ (
    [...menu.querySelectorAll(".win2k-menu-item")].filter((item) => item.closest(".win2k-menu") === menu)
  );

/** @param {Element} el */
const isOpen = (el) => el.getAttribute("aria-expanded") === "true";
/** @param {Element} el */
const isDisabled = (el) => el.matches(':disabled, [aria-disabled="true"]');

/** Moves a menu back inside the viewport. @param {HTMLElement} menu */
function fit(menu) {
  menu.style.translate = "";
  menu.classList.remove("win2k-flip");
  const nested = menu.parentElement?.closest(".win2k-menu") !== null;
  let box = menu.getBoundingClientRect();
  const { clientWidth, clientHeight } = document.documentElement;
  if (nested && box.right > clientWidth) {
    menu.classList.add("win2k-flip");
    if (menu.getBoundingClientRect().left < 0) menu.classList.remove("win2k-flip");
    box = menu.getBoundingClientRect();
  }
  const dx = Math.min(0, clientWidth - box.right) || Math.max(0, -box.left);
  const dy = Math.min(0, clientHeight - box.bottom) || Math.max(0, -box.top);
  if (dx || dy) menu.style.translate = `${Math.max(dx, -box.left)}px ${Math.max(dy, -box.top)}px`;
}

/** @param {HTMLElement} trigger */
function collapse(trigger) {
  const menu = menuOf(trigger);
  for (const inner of menu?.querySelectorAll('[aria-expanded="true"]') ?? [])
    inner.setAttribute("aria-expanded", "false");
  trigger.setAttribute("aria-expanded", "false");
}

/** @param {HTMLElement} trigger @param {"first" | "last" | "none"} [focus] */
function expand(trigger, focus = "none") {
  const menu = menuOf(trigger);
  if (!menu || isDisabled(trigger)) return;
  const level = trigger.closest(".win2k-menu, .win2k-menubar");
  for (const other of level?.querySelectorAll('[aria-expanded="true"]') ?? []) {
    if (other !== trigger && other instanceof HTMLElement) collapse(other);
  }
  trigger.setAttribute("aria-expanded", "true");
  fit(menu);
  const items = itemsOf(menu);
  if (focus !== "none") items.at(focus === "first" ? 0 : -1)?.focus();
}

/** The access key of an item: its underlined letter, or its first. @param {Element} item */
const accessKey = (item) =>
  (item.querySelector("u")?.textContent ?? item.textContent?.trim().charAt(0) ?? "").toLowerCase();

/** @param {HTMLElement} item */
function check(item) {
  const role = item.getAttribute("role");
  if (role === "menuitemcheckbox") {
    item.setAttribute("aria-checked", String(item.getAttribute("aria-checked") !== "true"));
  } else if (role === "menuitemradio") {
    const group = item.closest('[role="group"], .win2k-menu');
    for (const other of group?.querySelectorAll('[role="menuitemradio"]') ?? []) {
      other.setAttribute("aria-checked", String(other === item));
    }
  }
}

/**
 * Keys, pointer and dismissal for the menus below `root`.
 * @param {HTMLElement} root The menu bar, or a single menu.
 * @param {object} host
 * @param {AbortSignal} [host.signal]
 * @param {HTMLElement} [host.button] The button outside `root` that opens it.
 * @param {() => boolean} host.open Whether any menu is open.
 * @param {(refocus: Refocus) => void} host.close Closes everything.
 * @param {(event: KeyboardEvent, trigger: HTMLElement) => void} [host.onEdge] Left or Right pressed past the outermost menu.
 */
function behave(root, { signal, button, open, close, onEdge }) {
  let timer = 0;
  const later = (/** @type {() => void} */ run) => {
    clearTimeout(timer);
    timer = window.setTimeout(run, DELAY);
  };

  root.addEventListener(
    "keydown",
    (event) => {
      const item = event.target instanceof Element ? event.target.closest(".win2k-menu-item") : null;
      const menu = item?.closest(".win2k-menu");
      if (!(item instanceof HTMLElement) || !menu || event.ctrlKey || event.metaKey) return;
      const items = itemsOf(menu);
      const at = items.indexOf(item);
      const parent = triggerOf(menu);
      const nested = parent?.closest(".win2k-menu") != null;
      const { key } = event;

      if (key === "ArrowDown") items[(at + 1) % items.length]?.focus();
      else if (key === "ArrowUp") items.at(at - 1)?.focus();
      else if (key === "Home") items[0]?.focus();
      else if (key === "End") items.at(-1)?.focus();
      else if (key === "ArrowRight" && item.matches(TRIGGER)) expand(item, "first");
      else if (key === "ArrowLeft" && nested && parent) {
        collapse(parent);
        parent.focus();
      } else if (key === "ArrowRight" || key === "ArrowLeft") {
        if (parent) onEdge?.(event, parent);
      } else if (key === "Escape") {
        if (nested && parent) {
          collapse(parent);
          parent.focus();
        } else close("title");
      } else if (key === "Tab") {
        close("title");
        return;
      } else if ((key === "Enter" || key === " ") && item.matches(TRIGGER)) expand(item, "first");
      else if (key.length === 1 && key !== " ") {
        const after = [...items.slice(at + 1), ...items.slice(0, at + 1)];
        const hits = after.filter((other) => accessKey(other) === key.toLowerCase());
        hits[0]?.focus();
        if (hits.length === 1) hits[0]?.click();
      } else return;
      event.preventDefault();
      event.stopPropagation();
    },
    { signal },
  );

  // In the capture phase, so the menu is gone and focus is back by the time the
  // item's own listeners run: they may open a window that takes focus.
  root.addEventListener(
    "click",
    (event) => {
      const item = event.target instanceof Element ? event.target.closest(".win2k-menu-item") : null;
      if (!(item instanceof HTMLElement)) return;
      if (isDisabled(item)) {
        event.preventDefault();
        event.stopImmediatePropagation();
      } else if (item.matches(TRIGGER)) {
        expand(item, event.detail === 0 ? "first" : "none");
      } else {
        close("back");
        check(item);
      }
    },
    { signal, capture: true },
  );
  root.addEventListener(
    "click",
    (event) => {
      const item = event.target instanceof Element ? event.target.closest(".win2k-menu-item") : null;
      if (item && !item.matches(TRIGGER)) item.dispatchEvent(new CustomEvent("win2k:select", { bubbles: true }));
    },
    { signal },
  );

  root.addEventListener(
    "pointerover",
    (event) => {
      const item = event.target instanceof Element ? event.target.closest(".win2k-menu-item") : null;
      if (!(item instanceof HTMLElement) || event.pointerType === "touch" || item === document.activeElement) return;
      item.focus({ preventScroll: true });
      const menu = item.closest(".win2k-menu");
      later(() => {
        if (!open()) return;
        if (item.matches(TRIGGER)) expand(item);
        else
          for (const other of menu?.querySelectorAll('[aria-expanded="true"]') ?? [])
            collapse(/** @type {HTMLElement} */ (other));
      });
    },
    { signal },
  );

  document.addEventListener(
    "pointerdown",
    (event) => {
      if (!open() || !(event.target instanceof Node)) return;
      if (!root.contains(event.target) && !button?.contains(event.target)) close("stay");
    },
    { signal, capture: true },
  );
  window.addEventListener("blur", () => open() && close("stay"), { signal });
}

/**
 * Remembers what had focus before it entered `root`, to go back there.
 * @param {HTMLElement} root @param {AbortSignal} [signal]
 */
function focusMemory(root, signal) {
  /** @type {EventTarget | null} */
  let last = null;
  root.addEventListener(
    "focusin",
    ({ relatedTarget }) => {
      if (!(relatedTarget instanceof Node && root.contains(relatedTarget))) last = relatedTarget;
    },
    { signal },
  );
  return () => {
    if (last instanceof HTMLElement && last.isConnected) last.focus({ preventScroll: true });
    else if (document.activeElement instanceof HTMLElement && root.contains(document.activeElement)) {
      document.activeElement.blur();
    }
  };
}

/** @param {Element} menu */
function prepare(menu) {
  for (const item of menu.querySelectorAll(".win2k-menu-item")) /** @type {HTMLElement} */ (item).tabIndex = -1;
  for (const trigger of menu.querySelectorAll(TRIGGER)) {
    if (!trigger.hasAttribute("aria-expanded")) trigger.setAttribute("aria-expanded", "false");
  }
}

/**
 * Runs a `.win2k-menubar`.
 * @param {HTMLElement} bar @param {Options} [options]
 */
export function menubar(bar, { signal } = {}) {
  const titles = () => /** @type {HTMLElement[]} */ ([...bar.querySelectorAll(".win2k-menubar-item")]);
  const back = focusMemory(bar, signal);
  const open = () => titles().some(isOpen);
  const close = (/** @type {Refocus} */ refocus) => {
    const current = titles().find(isOpen);
    for (const title of titles()) if (title.matches(TRIGGER)) collapse(title);
    if (refocus === "title") current?.focus();
    else if (refocus === "back") back();
  };

  /** @param {HTMLElement | undefined} title @param {boolean} show @param {"first" | "last" | "none"} [focus] */
  const go = (title, show, focus = "first") => {
    if (!title) return;
    for (const other of titles()) other.tabIndex = other === title ? 0 : -1;
    title.focus();
    if (show) expand(title, focus);
  };
  /** @param {HTMLElement} from @param {number} step */
  const beside = (from, step) => {
    const all = titles();
    return all.at((all.indexOf(from) + step) % all.length);
  };

  prepare(bar);
  titles().forEach((title, i) => {
    title.tabIndex = i === 0 ? 0 : -1;
  });

  bar.addEventListener(
    "pointerdown",
    (event) => {
      const title = event.target instanceof Element ? event.target.closest(".win2k-menubar-item") : null;
      if (!(title instanceof HTMLElement) || event.button !== 0) return;
      event.preventDefault(); // go() moves focus, once.
      if (isOpen(title)) close("back");
      else go(title, true, "none");
    },
    { signal },
  );
  bar.addEventListener(
    "pointerover",
    (event) => {
      const title = event.target instanceof Element ? event.target.closest(".win2k-menubar-item") : null;
      if (title instanceof HTMLElement && open() && !isOpen(title)) go(title, true, "none");
    },
    { signal },
  );
  bar.addEventListener(
    "click",
    (event) => {
      // A click without a pointer comes from Enter, Space or a screen reader.
      const title = event.target instanceof Element ? event.target.closest(".win2k-menubar-item") : null;
      if (title instanceof HTMLElement && event.detail === 0 && title.matches(TRIGGER)) go(title, true);
    },
    { signal },
  );
  bar.addEventListener(
    "keydown",
    (event) => {
      const title = event.target instanceof Element ? event.target.closest(".win2k-menubar-item") : null;
      if (!(title instanceof HTMLElement) || event.ctrlKey || event.metaKey) return;
      const { key } = event;
      if (key === "ArrowRight") go(beside(title, 1), open());
      else if (key === "ArrowLeft") go(beside(title, -1), open());
      else if (key === "ArrowDown") go(title, true);
      else if (key === "ArrowUp") go(title, true, "last");
      else if (key === "Home") go(titles()[0], open());
      else if (key === "End") go(titles().at(-1), open());
      else if (key === "Escape") {
        if (open()) close("title");
        else back();
      } else if (key.length === 1 && key !== " " && !event.altKey) {
        go(
          titles().find((other) => accessKey(other) === key.toLowerCase()),
          true,
        );
      } else return;
      event.preventDefault();
      event.stopPropagation();
    },
    { signal },
  );

  behave(bar, {
    signal,
    open,
    close,
    onEdge: (event, title) => go(beside(title, event.key === "ArrowRight" ? 1 : -1), true),
  });
}

/**
 * Runs a button with a menu after it, such as Start.
 * @param {HTMLElement} button @param {Options} [options]
 */
export function menuButton(button, { signal } = {}) {
  const menu = menuOf(button);
  if (!menu) return;
  prepare(menu);
  button.setAttribute("aria-expanded", "false");
  const close = (/** @type {Refocus} */ refocus) => {
    collapse(button);
    if (refocus !== "stay") button.focus();
  };
  button.addEventListener(
    "click",
    (event) => {
      if (isOpen(button)) close("title");
      else expand(button, event.detail === 0 ? "first" : "none");
    },
    { signal },
  );
  button.addEventListener(
    "keydown",
    (event) => {
      if (event.key === "ArrowDown" || event.key === "ArrowUp")
        expand(button, event.key === "ArrowDown" ? "first" : "last");
      else if (event.key === "Escape" && isOpen(button)) close("title");
      else return;
      event.preventDefault();
      event.stopPropagation();
    },
    { signal },
  );
  behave(menu, { signal, button, open: () => isOpen(button), close });
}

/**
 * Opens `menu` at the pointer when a target is right-clicked or long-pressed,
 * and at the focused element for the Menu key and Shift+F10. The menu is moved
 * to the end of the body, or of the dialog the target is in.
 * @param {HTMLElement | HTMLElement[]} targets @param {HTMLElement} menu A `.win2k-menu`. @param {Options} [options]
 */
export function contextMenu(targets, menu, { signal } = {}) {
  const all = [targets].flat();
  const back = focusMemory(menu, signal);
  const close = (/** @type {Refocus} */ refocus) => {
    menu.hidden = true;
    for (const inner of menu.querySelectorAll('[aria-expanded="true"]')) inner.setAttribute("aria-expanded", "false");
    if (refocus !== "stay") back();
  };
  prepare(menu);
  menu.hidden = true;
  menu.style.position = "fixed";
  (all[0]?.closest("dialog") ?? document.body).append(menu);
  for (const target of all) {
    target.addEventListener(
      "contextmenu",
      (event) => {
        event.preventDefault();
        event.stopPropagation(); // The innermost target wins.
        let { clientX: x, clientY: y } = event;
        if (event.button !== 2 && event.pointerType !== "touch") {
          const box = (document.activeElement ?? target).getBoundingClientRect();
          x = box.left + 8;
          y = box.top + 8;
        }
        menu.style.left = `${x}px`;
        menu.style.top = `${y}px`;
        menu.hidden = false;
        // Without room below the pointer, it opens above.
        if (y + menu.offsetHeight > window.innerHeight) menu.style.top = `${Math.max(0, y - menu.offsetHeight)}px`;
        fit(menu);
        itemsOf(menu)[0]?.focus({ preventScroll: true });
      },
      { signal },
    );
  }
  menu.addEventListener("contextmenu", (event) => event.preventDefault(), { signal });
  behave(menu, { signal, open: () => !menu.hidden, close });
}

/**
 * Turns `"&New\tCtrl+N"` into an underlined access key and a shortcut.
 * @param {string} label
 */
export function menuLabel(label) {
  const [text = "", shortcut] = label.split("\t");
  const out = document.createDocumentFragment();
  const caption = document.createElement("span");
  const [, before = "", key, after = ""] = /^((?:[^&]|&&)*)&([^&])(.*)$/su.exec(text) ?? [undefined, text];
  const plain = (/** @type {string} */ part) => part.replaceAll("&&", "&");
  caption.append(plain(before));
  if (key) {
    const mark = document.createElement("u");
    mark.textContent = key;
    caption.append(mark, plain(after));
  }
  out.append(caption);
  if (shortcut) {
    const keys = document.createElement("span");
    keys.className = "win2k-menu-shortcut";
    keys.textContent = shortcut;
    out.append(keys);
  }
  return out;
}

/**
 * Builds a `.win2k-menu` from data.
 * @param {MenuList} entries
 */
export function createMenu(entries) {
  const menu = document.createElement("ul");
  menu.className = "win2k-menu";
  menu.setAttribute("role", "menu");
  for (const entry of entries) {
    const row = document.createElement("li");
    menu.append(row);
    if (entry === "-") {
      row.className = "win2k-separator";
      row.setAttribute("role", "separator");
      continue;
    }
    row.setAttribute("role", "none");
    const item = document.createElement(entry.href ? "a" : "button");
    if (item instanceof HTMLAnchorElement) item.href = entry.href ?? "";
    else item.type = "button";
    item.className = "win2k-menu-item";
    item.classList.toggle("win2k-default", entry.default === true);
    const mark = entry.radio ? "menuitemradio" : "menuitemcheckbox";
    item.setAttribute("role", entry.checked === undefined ? "menuitem" : mark);
    if (entry.checked !== undefined) item.setAttribute("aria-checked", String(entry.checked));
    if (entry.disabled) item.setAttribute("aria-disabled", "true");
    if (entry.icon) {
      const image = document.createElement("img");
      image.src = entry.icon;
      image.alt = "";
      item.append(image);
    }
    item.append(menuLabel(entry.label));
    row.append(item);
    if (entry.items) {
      item.setAttribute("aria-haspopup", "menu");
      item.setAttribute("aria-expanded", "false");
      const sub = createMenu(entry.items);
      sub.setAttribute("aria-label", item.textContent ?? "");
      row.append(sub);
    }
    if (entry.action) item.addEventListener("win2k:select", entry.action);
  }
  return menu;
}
