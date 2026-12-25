/** Dragging, for the other modules. Not part of the API. */

/** SM_CXDRAG: how far a pointer goes before it drags. */
const THRESHOLD = 4;

/**
 * Follows a pointer from `pointerdown` until it is released, or Escape or the
 * browser cancels it. `move` gets the distance from the start, from the first
 * `THRESHOLD` pixels on.
 * @param {HTMLElement} target @param {PointerEvent} down
 * @param {(dx: number, dy: number) => void} move @param {(keep: boolean) => void} done
 */
export function track(target, down, move, done) {
  const ended = new AbortController();
  const options = { signal: ended.signal };
  let moved = false;
  const end = (/** @type {boolean} */ keep) => {
    ended.abort();
    done(keep);
  };
  // WebKit would select the text the pointer passes, and the next press would
  // drag that text instead of the window.
  const pressed = new AbortController();
  for (const name of ["selectstart", "dragstart"]) {
    document.addEventListener(name, (event) => event.preventDefault(), { signal: pressed.signal });
  }
  target.addEventListener("lostpointercapture", () => pressed.abort(), { signal: pressed.signal });
  target.setPointerCapture(down.pointerId);
  target.addEventListener(
    "pointermove",
    (event) => {
      if (event.pointerId !== down.pointerId) return;
      // The release got lost, for example over a browser dialog.
      if (event.buttons === 0) {
        target.releasePointerCapture(event.pointerId);
        return end(true);
      }
      const [dx, dy] = [event.clientX - down.clientX, event.clientY - down.clientY];
      moved ||= Math.hypot(dx, dy) >= THRESHOLD;
      if (moved) move(dx, dy);
    },
    options,
  );
  target.addEventListener("pointercancel", () => end(false), options);
  target.addEventListener("lostpointercapture", () => end(true), options);
  window.addEventListener(
    "keydown",
    (event) => {
      if (event.key !== "Escape") return;
      event.preventDefault(); // It must not also close a dialog.
      event.stopImmediatePropagation();
      end(false);
    },
    { ...options, capture: true },
  );
}
