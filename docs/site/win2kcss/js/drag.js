const THRESHOLD = 4;
export function track(target, down, move, done) {
  const ended = new AbortController;
  const options = { signal: ended.signal };
  let moved = false;
  const end = (keep) => {
    ended.abort();
    done(keep);
  };
  const pressed = new AbortController;
  for (const name of ["selectstart", "dragstart"]) {
    document.addEventListener(name, (event) => event.preventDefault(), { signal: pressed.signal });
  }
  target.addEventListener("lostpointercapture", () => pressed.abort(), { signal: pressed.signal });
  target.setPointerCapture(down.pointerId);
  target.addEventListener("pointermove", (event) => {
    if (event.pointerId !== down.pointerId)
      return;
    if (event.buttons === 0) {
      target.releasePointerCapture(event.pointerId);
      return end(true);
    }
    const [dx, dy] = [event.clientX - down.clientX, event.clientY - down.clientY];
    moved ||= Math.hypot(dx, dy) >= THRESHOLD;
    if (moved)
      move(dx, dy);
  }, options);
  target.addEventListener("pointercancel", () => end(false), options);
  target.addEventListener("lostpointercapture", () => end(true), options);
  window.addEventListener("keydown", (event) => {
    if (event.key !== "Escape")
      return;
    event.preventDefault();
    event.stopImmediatePropagation();
    end(false);
  }, { ...options, capture: true });
}
