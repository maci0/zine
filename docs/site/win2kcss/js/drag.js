const THRESHOLD = 4;
export function track(target, down, move, done, signal) {
  if (!down.isPrimary || signal?.aborted)
    return;
  try {
    target.setPointerCapture(down.pointerId);
  } catch {
    return;
  }
  const ended = new AbortController;
  const options = { signal: ended.signal };
  let moved = false;
  let finished = false;
  const end = (keep) => {
    if (finished)
      return;
    finished = true;
    ended.abort();
    done(keep);
  };
  const pressed = new AbortController;
  for (const name of ["selectstart", "dragstart"]) {
    document.addEventListener(name, (event) => event.preventDefault(), { signal: pressed.signal });
  }
  const release = (event) => {
    if (event.pointerId !== down.pointerId)
      return;
    pressed.abort();
    end(true);
  };
  document.addEventListener("lostpointercapture", release, { signal: pressed.signal });
  signal?.addEventListener("abort", () => {
    pressed.abort();
    end(false);
  }, options);
  target.addEventListener("pointermove", (event) => {
    if (event.pointerId !== down.pointerId)
      return;
    if (event.buttons === 0) {
      if (target.hasPointerCapture(event.pointerId))
        target.releasePointerCapture(event.pointerId);
      pressed.abort();
      return end(true);
    }
    const [dx, dy] = [event.clientX - down.clientX, event.clientY - down.clientY];
    moved ||= Math.hypot(dx, dy) >= THRESHOLD;
    if (moved)
      move(dx, dy);
  }, options);
  target.addEventListener("pointercancel", (event) => {
    if (event.pointerId !== down.pointerId)
      return;
    pressed.abort();
    end(false);
  }, options);
  window.addEventListener("keydown", (event) => {
    if (event.key !== "Escape")
      return;
    event.preventDefault();
    event.stopImmediatePropagation();
    end(false);
  }, { ...options, capture: true });
}
