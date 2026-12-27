const GRID = 12;
const KEPT = 2000;
export function graph(box, {
  max = 100,
  step = 2,
  signal
} = {}) {
  if (signal?.aborted)
    return { push: () => {} };
  const top = Number.isFinite(max) && max > 0 ? max : 100;
  const dx = Number.isFinite(step) && step > 0 ? step : 2;
  const svg = box.querySelector("svg");
  const lines = [...box.querySelectorAll("polyline")].map((line) => ({
    line,
    values: []
  }));
  let count = 0;
  const draw = () => {
    const width = box.clientWidth;
    if (!count || !width)
      return;
    svg?.setAttribute("viewBox", `${0.5 - width} 0 ${width} ${top}`);
    svg?.setAttribute("preserveAspectRatio", "none");
    for (const { line, values } of lines) {
      const shown = values.slice(-Math.ceil(width / dx) - 1);
      line.setAttribute("points", shown.map((y, i) => `${(i + 1 - shown.length) * dx},${top - y}`).join(" "));
    }
    box.style.setProperty("--_shift", `${count * dx % GRID}px`);
  };
  const observer = new ResizeObserver(draw);
  observer.observe(box);
  signal?.addEventListener("abort", () => observer.disconnect());
  return {
    push: (...next) => {
      count++;
      lines.forEach(({ values }, i) => {
        const v = next[i];
        values.push(Number.isFinite(v) ? Math.min(top, Math.max(0, v)) : 0);
        if (values.length > KEPT)
          values.shift();
      });
      draw();
    }
  };
}
