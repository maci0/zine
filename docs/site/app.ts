/*
 * Starts the page: cross-origin isolation, the API data and the version, and
 * the window or the first scene that the address asks for.
 */
import { functionNamed, functionProperties, openExplorer, openFind, setData } from "./explorer.js";
import { start } from "./files.js";
import { guests, launch } from "./guest.js";
import { composed, openAbout, openHelp, openWelcome, refreshDownloads } from "./help.js";
import { programById } from "./programs.js";
import { startShell } from "./shell.js";
import { byId, installTooltips, prefs } from "./ui.js";
import { activeWindow, area, events, isSmall, messageBox } from "./wm.js";

const ISOLATION_WAIT = 2500;

let touched = false; // the visitor did something, so nothing opens or reloads by itself
for (const type of ["pointerdown", "keydown"]) {
  addEventListener(
    type,
    () => {
      touched = true;
      byId("splash")?.remove();
    },
    { capture: true, once: true },
  );
}

const session = {
  get: (key) => {
    try {
      return sessionStorage.getItem(key);
    } catch {
      return "1";
    }
  },
  set: (key) => {
    try {
      sessionStorage.setItem(key, "1");
    } catch {
      // Without storage the page never reloads by itself.
    }
  },
  clear: (key) => {
    try {
      sessionStorage.removeItem(key);
    } catch {
      // Ignore storage errors.
    }
  },
};

/*
 * GitHub Pages sends no isolation headers, so coi-sw.js adds them, from the
 * second load on. Reloads once for that, and only while the page is untouched.
 * Clearing the marker once isolated lets a later hard reload (which bypasses
 * the service worker) re-isolate automatically without looping on failure.
 * Resolves when programs can start.
 */
async function isolate() {
  if (window.crossOriginIsolated) {
    session.clear("zine_coi_reloaded");
    return;
  }
  if (!("serviceWorker" in navigator)) return;
  try {
    const registration = await navigator.serviceWorker.register("./coi-sw.js");
    if (session.get("zine_coi_reloaded") === "1") return;
    if (!registration.active) {
      await Promise.race([navigator.serviceWorker.ready, new Promise((done) => setTimeout(done, ISOLATION_WAIT))]);
    }
    if (!registration.active || touched) return;
    session.set("zine_coi_reloaded");
    location.reload();
    await new Promise(() => {}); // nothing starts in a page that is going away
  } catch {
    // Service workers are off here: programs draw, and get no input.
  }
}

/* --- Data --- */

async function loadData() {
  const resp = await fetch("site/data.json");
  if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
  const data = await resp.json();
  byId("version-badge").textContent = `v${data.version}`;
  setData(data);
  for (const el of document.querySelectorAll<HTMLElement>("[data-total]")) {
    const value = data.totals[el.dataset.total!];
    if (value !== undefined) el.textContent = value.toLocaleString("en-US");
  }
  refreshDownloads();
}
const dataReady = loadData();
dataReady.catch((err) =>
  messageBox({ title: "Zine", icon: "warning", text: `The API list did not load (site/data.json: ${err.message}).` }),
);

async function withData(run) {
  try {
    await dataReady;
  } catch {
    return; // said above
  }
  run();
}

/* --- Addresses --- */

const TOPIC_ALIASES = { help: "start" };

/** Opens what the part of the address after "#" names; "" is the first scene. */
function route() {
  const [raw, query = ""] = location.hash.slice(1).split("?");
  let path = raw;
  try {
    path = decodeURIComponent(raw);
  } catch {
    // Not an address this page made: it matches nothing below.
  }
  if (path === "" || path === "main-content") return false;
  if (path === "overview") withData(() => openExplorer({}));
  else if (path === "functions") withData(() => openFind(Object.fromEntries(new URLSearchParams(query))));
  else if (path.startsWith("dll/")) {
    const [, stem, ...name] = path.split("/");
    withData(() => {
      const view = openExplorer({ dll: stem });
      const fn = name.length && functionNamed(stem, name.join("/"));
      if (!fn) return;
      view.reveal(fn);
      functionProperties(fn);
    });
  } else if (path === "demo") openWelcome("programs");
  else if (path === "download") openWelcome("download");
  else if (path === "welcome") openWelcome("start");
  else if (path === "about") openAbout();
  else if (path.startsWith("run/")) {
    const program = programById(path.slice(4));
    if (!program) return false;
    start(program);
  } else {
    const id = TOPIC_ALIASES[path] ?? path;
    if (!document.querySelector(`.topic#${CSS.escape(id)}`)) return false;
    openHelp(id);
  }
  return true;
}
addEventListener("hashchange", route);

/* A window takes its address along when it closes, so a reload does not bring it back. */
function windowOf(path) {
  if (/^(overview$|dll\/)/.test(path)) return "explorer";
  if (/^functions(\?|$)/.test(path)) return "find";
  if (/^(welcome|demo|download)$/.test(path)) return "welcome";
  return path === "about" ? "about" : "help";
}
events.addEventListener("close", (ev: Event) => {
  const id = (ev as CustomEvent).detail;
  const path = location.hash.slice(1);
  if (path && !path.startsWith("run/") && windowOf(path) === id)
    history.replaceState(null, "", location.pathname + location.search);
});

/* A link to an address of the page opens its window, also when the address is there already. */
document.addEventListener("click", (ev) => {
  const link = (ev.target as Element | null)?.closest?.('a[href^="#"]') as HTMLAnchorElement | null;
  if (!link || ev.ctrlKey || ev.metaKey || ev.shiftKey || ev.defaultPrevented) return;
  ev.preventDefault();
  if (location.hash !== link.hash) history.pushState(null, "", link.hash);
  route();
});

/* --- The first scene: the wizard, and Minesweeper running beside it --- */

function openMinesweeper(front) {
  const place = (box, w, height) => composed(box, front.el.offsetWidth, front.el.offsetHeight, { w, h: height }).guest;
  launch(programById("mines"), { place, behind: front });
}

async function begin() {
  document.documentElement.classList.add("ready");
  installTooltips();
  startShell();
  const routed = route();
  // Loading a page at "#topic" ends with the browser moving the focus to the body.
  addEventListener("load", () =>
    setTimeout(() => {
      if (document.activeElement === document.body) activeWindow()?.focusInside();
    }),
  );
  const demo = location.hash === "#demo";
  const welcome = !routed && prefs.get("welcome", "1") === "1" ? openWelcome("start") : null;
  await isolate();
  byId("splash")?.remove();
  session.set("zine_booted");
  const front = welcome ?? (demo ? openWelcome("programs") : null);
  if (
    front?.isOpen &&
    !isSmall() &&
    area.clientWidth > 700 &&
    !(navigator as any).connection?.saveData &&
    guests.size === 0
  )
    openMinesweeper(front);
}
begin();
