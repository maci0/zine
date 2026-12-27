import { track } from "./drag.js";
const MIN = 40;
export function splitter(bar, { signal } = {}) {
  const pane = bar.previousElementSibling;
  const box = bar.parentElement;
  if (!(pane instanceof HTMLElement) || !box || signal?.aborted)
    return;
  const horizontal = bar.getAttribute("aria-orientation") === "horizontal";
  const prop = horizontal ? "height" : "width";
  const size = () => pane.getBoundingClientRect()[prop];
  const total = () => horizontal ? box.clientHeight : box.clientWidth;
  const barSize = () => horizontal ? bar.offsetHeight : bar.offsetWidth;
  const report = () => {
    const t = total();
    bar.setAttribute("aria-valuenow", String(t > 0 ? Math.round(100 * size() / t) : 0));
  };
  const set = (next) => {
    const max = Math.max(MIN, total() - barSize() - MIN);
    pane.style[prop] = `${Math.max(MIN, Math.min(next, max))}px`;
    report();
  };
  const done = () => bar.dispatchEvent(new CustomEvent("win2k:resize", {
    bubbles: true,
    detail: horizontal ? { height: Math.round(size()) } : { width: Math.round(size()) }
  }));
  bar.tabIndex = 0;
  bar.setAttribute("role", "separator");
  if (!bar.hasAttribute("aria-orientation"))
    bar.setAttribute("aria-orientation", "vertical");
  if (!bar.hasAttribute("aria-label"))
    bar.setAttribute("aria-label", "Resize panes");
  report();
  bar.addEventListener("pointerdown", (event) => {
    if (event.button !== 0)
      return;
    const [start, before] = [size(), pane.style[prop]];
    track(bar, event, (dx, dy) => set(start + (horizontal ? dy : dx)), (keep) => {
      if (keep)
        return done();
      pane.style[prop] = before;
      report();
    }, signal);
  }, { signal });
  bar.addEventListener("keydown", (event) => {
    if (event.altKey || event.metaKey)
      return;
    const step = event.ctrlKey ? 1 : 10;
    const cur = size();
    const next = horizontal ? { ArrowUp: cur - step, ArrowDown: cur + step, Home: 0, End: total() }[event.key] : { ArrowLeft: cur - step, ArrowRight: cur + step, Home: 0, End: total() }[event.key];
    if (next === undefined)
      return;
    event.preventDefault();
    set(next);
    done();
  }, { signal });
}
