export function volume(button, flyout, { signal } = {}) {
  const track = flyout.querySelector('input[type="range"]');
  const mute = flyout.querySelector('input[type="checkbox"]');
  if (!track || signal?.aborted)
    return;
  const bounds = () => {
    const min = track.min === "" ? 0 : Number(track.min);
    const max = track.max === "" ? 100 : Number(track.max);
    return { min, span: max - min || 100 };
  };
  const show = (open) => {
    const inside = flyout.contains(document.activeElement);
    flyout.hidden = !open;
    button.setAttribute("aria-expanded", String(open));
    if (open)
      track.focus();
    else if (inside)
      button.focus();
  };
  const state = () => {
    const { min, span } = bounds();
    return { volume: (track.valueAsNumber - min) / span, muted: mute?.checked ?? false };
  };
  const describe = () => {
    const { volume: level, muted } = state();
    track.setAttribute("aria-valuetext", muted ? "Muted" : `${Math.round(level * 100)}%`);
  };
  button.addEventListener("click", () => show(flyout.hidden === true), { signal });
  flyout.addEventListener("input", () => {
    describe();
    flyout.dispatchEvent(new CustomEvent("win2k:change", { bubbles: true, detail: state() }));
  }, { signal });
  flyout.addEventListener("focusout", (event) => {
    const next = event.relatedTarget;
    if (!flyout.hidden && !(next instanceof Node && (flyout.contains(next) || button.contains(next))))
      show(false);
  }, { signal });
  document.addEventListener("pointerdown", (event) => {
    const at = event.target;
    if (!flyout.hidden && at instanceof Node && !flyout.contains(at) && !button.contains(at))
      show(false);
  }, { signal, capture: true });
  for (const el of [button, flyout]) {
    el.addEventListener("keydown", (event) => {
      if (event.key !== "Escape" || flyout.hidden)
        return;
      event.stopPropagation();
      show(false);
      button.focus();
    }, { signal });
  }
  flyout.hidden = true;
  button.setAttribute("aria-expanded", "false");
  describe();
  return {
    set: ({ volume: level, muted }) => {
      const { min, span } = bounds();
      if (level !== undefined)
        track.valueAsNumber = min + level * span;
      if (muted !== undefined && mute)
        mute.checked = muted;
      describe();
    }
  };
}
