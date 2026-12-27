import { el, emit } from "./dom.js";
export function screenSaver(canvas, {
  kind = "starfield",
  text = "Windows 2000",
  color = "#ffffff",
  background = "#000080",
  signal
} = {}) {
  let mode = kind;
  let banner = text;
  const fg = color;
  const bg = background;
  let running = false;
  let raf = 0;
  const reduced = () => matchMedia("(prefers-reduced-motion: reduce)").matches;
  function createRenderer(target, saverKind) {
    const ctx = target.getContext("2d");
    if (!ctx)
      return () => {};
    let seed = 1337;
    const rand = () => {
      seed = seed * 1664525 + 1013904223 >>> 0;
      return seed / 4294967296;
    };
    const w = target.width || 152;
    const h = target.height || 112;
    if (saverKind === "none") {
      return () => {
        ctx.fillStyle = "#3a6ea5";
        ctx.fillRect(0, 0, w, h);
      };
    }
    if (saverKind === "starfield") {
      const stars = Array.from({ length: 90 }, () => ({
        x: (rand() - 0.5) * 2,
        y: (rand() - 0.5) * 2,
        z: rand()
      }));
      return (dt) => {
        ctx.fillStyle = "#000";
        ctx.fillRect(0, 0, w, h);
        const cx = w / 2;
        const cy = h / 2;
        const scale = Math.min(w, h) * 0.65;
        for (const s of stars) {
          s.z -= dt * 0.35;
          if (s.z <= 0.02) {
            s.x = (rand() - 0.5) * 2;
            s.y = (rand() - 0.5) * 2;
            s.z = 1;
          }
          const px = cx + s.x / s.z * scale;
          const py = cy + s.y / s.z * scale;
          if (px < 0 || px >= w || py < 0 || py >= h)
            continue;
          const shade = s.z < 0.35 ? "#fff" : s.z < 0.7 ? "#c0c0c0" : "#808080";
          const sz = s.z < 0.25 && w > 240 ? 2 : 1;
          ctx.fillStyle = shade;
          ctx.fillRect(Math.round(px), Math.round(py), sz, sz);
        }
      };
    }
    if (saverKind === "marquee") {
      let x = w;
      return (dt) => {
        ctx.fillStyle = bg;
        ctx.fillRect(0, 0, w, h);
        const fontSize = Math.max(12, Math.round(h * 0.22));
        ctx.font = `700 ${fontSize}px Tahoma, sans-serif`;
        ctx.textBaseline = "middle";
        ctx.fillStyle = fg;
        const width = ctx.measureText(banner).width;
        x -= dt * Math.max(40, w * 0.35);
        if (x < -width)
          x = w;
        ctx.fillText(banner, dt === 0 ? Math.max(6, (w - width) / 2) : x, h / 2);
      };
    }
    const palette = ["#d02020", "#20b030", "#2860e0", "#d8b820", "#c030c0", "#20b0b0"];
    const dirs = [
      [1, 0, 0],
      [-1, 0, 0],
      [0, 1, 0],
      [0, -1, 0],
      [0, 0, 1],
      [0, 0, -1]
    ];
    const G = 9;
    const used = new Set;
    let cur = [4, 4, 4];
    let dir = dirs[0] ?? [1, 0, 0];
    let pipeColor = palette[0] ?? "#20b030";
    let steps = 0;
    let accum = 0;
    let fresh = true;
    const project = (p) => {
      const [gx = 0, gy = 0, gz = 0] = p;
      const dx = gx - G / 2;
      const dy = gy - G / 2;
      const dz = gz - G / 2;
      const unit = Math.min(w, h) / (G * 1.45);
      return [w / 2 + (dx - dz) * unit * 0.85, h / 2 + (dx + dz) * unit * 0.42 - dy * unit * 0.85];
    };
    const key = (p) => `${p[0]},${p[1]},${p[2]}`;
    const resetPipe = () => {
      cur = [Math.floor(rand() * G), Math.floor(rand() * G), Math.floor(rand() * G)];
      dir = dirs[Math.floor(rand() * dirs.length)] ?? [1, 0, 0];
      pipeColor = palette[Math.floor(rand() * palette.length)] ?? "#20b030";
      used.add(key(cur));
    };
    const drawSegment = (a, b, joint) => {
      const [ax = 0, ay = 0] = project(a);
      const [bx = 0, by = 0] = project(b);
      const radius = Math.max(2.5, Math.min(w, h) / 42);
      ctx.lineCap = "round";
      ctx.strokeStyle = "#111";
      ctx.lineWidth = radius * 2 + 1.5;
      ctx.beginPath();
      ctx.moveTo(ax, ay);
      ctx.lineTo(bx, by);
      ctx.stroke();
      ctx.strokeStyle = pipeColor;
      ctx.lineWidth = radius * 2;
      ctx.beginPath();
      ctx.moveTo(ax, ay);
      ctx.lineTo(bx, by);
      ctx.stroke();
      ctx.strokeStyle = "rgba(255,255,255,0.45)";
      ctx.lineWidth = Math.max(1, radius * 0.55);
      ctx.beginPath();
      ctx.moveTo(ax - radius * 0.25, ay - radius * 0.25);
      ctx.lineTo(bx - radius * 0.25, by - radius * 0.25);
      ctx.stroke();
      if (joint) {
        ctx.fillStyle = pipeColor;
        ctx.beginPath();
        ctx.arc(ax, ay, radius * 1.3, 0, Math.PI * 2);
        ctx.fill();
        ctx.fillStyle = "rgba(255,255,255,0.55)";
        ctx.beginPath();
        ctx.arc(ax - radius * 0.35, ay - radius * 0.35, radius * 0.45, 0, Math.PI * 2);
        ctx.fill();
      }
    };
    const stepPipe = () => {
      if (steps > 110) {
        ctx.fillStyle = "#000";
        ctx.fillRect(0, 0, w, h);
        used.clear();
        steps = 0;
        resetPipe();
        return;
      }
      const next = [(cur[0] ?? 0) + (dir[0] ?? 0), (cur[1] ?? 0) + (dir[1] ?? 0), (cur[2] ?? 0) + (dir[2] ?? 0)];
      const valid = (p) => (p[0] ?? -1) >= 0 && (p[0] ?? G) < G && (p[1] ?? -1) >= 0 && (p[1] ?? G) < G && (p[2] ?? -1) >= 0 && (p[2] ?? G) < G && !used.has(key(p));
      let turned = false;
      if (!valid(next) || rand() < 0.32) {
        const choices = dirs.filter((d) => valid([(cur[0] ?? 0) + (d[0] ?? 0), (cur[1] ?? 0) + (d[1] ?? 0), (cur[2] ?? 0) + (d[2] ?? 0)]));
        if (!choices.length) {
          resetPipe();
          return;
        }
        dir = choices[Math.floor(rand() * choices.length)] ?? dir;
        turned = true;
      }
      const dest = [(cur[0] ?? 0) + (dir[0] ?? 0), (cur[1] ?? 0) + (dir[1] ?? 0), (cur[2] ?? 0) + (dir[2] ?? 0)];
      used.add(key(dest));
      drawSegment(cur, dest, turned);
      cur = dest;
      steps++;
    };
    return (dt) => {
      if (fresh) {
        fresh = false;
        ctx.fillStyle = "#000";
        ctx.fillRect(0, 0, w, h);
        resetPipe();
        for (let i = 0;i < (dt === 0 ? 36 : 8); i++)
          stepPipe();
      }
      if (dt === 0)
        return;
      accum += dt;
      while (accum >= 0.08) {
        accum -= 0.08;
        stepPipe();
      }
    };
  }
  let draw = createRenderer(canvas, mode);
  let last = 0;
  const stop = () => {
    running = false;
    cancelAnimationFrame(raf);
  };
  const loop = (now) => {
    if (!running)
      return;
    const dt = last ? Math.min(0.1, (now - last) / 1000) : 0.016;
    last = now;
    draw(dt);
    raf = requestAnimationFrame(loop);
  };
  const start = () => {
    stop();
    if (signal?.aborted)
      return;
    draw = createRenderer(canvas, mode);
    last = 0;
    draw(0);
    if (reduced() || mode === "none")
      return;
    running = true;
    raf = requestAnimationFrame(loop);
  };
  let previewing = false;
  const preview = () => {
    if (mode === "none" || signal?.aborted || previewing)
      return;
    previewing = true;
    const full = el("canvas", {
      class: "win2k-screensaver",
      width: window.innerWidth,
      height: window.innerHeight,
      "aria-label": "Screen saver preview"
    });
    full.popover = "manual";
    document.body.append(full);
    try {
      full.showPopover();
    } catch {}
    const ac = new AbortController;
    const renderFull = createRenderer(full, mode);
    let fullRaf = 0;
    let prevTime = 0;
    const tick = (t) => {
      if (ac.signal.aborted)
        return;
      const dt = prevTime ? Math.min(0.1, (t - prevTime) / 1000) : 0.016;
      prevTime = t;
      renderFull(dt);
      fullRaf = requestAnimationFrame(tick);
    };
    if (reduced())
      renderFull(0);
    else
      fullRaf = requestAnimationFrame(tick);
    let startX = -1;
    let startY = -1;
    let armTimer = 0;
    const close = () => {
      if (ac.signal.aborted)
        return;
      ac.abort();
      previewing = false;
      clearTimeout(armTimer);
      cancelAnimationFrame(fullRaf);
      full.remove();
      emit(canvas, "close", { kind: mode });
    };
    const dismiss = (event) => {
      event.preventDefault();
      event.stopImmediatePropagation();
      close();
    };
    armTimer = window.setTimeout(() => {
      window.addEventListener("pointermove", (event) => {
        if (startX < 0) {
          startX = event.clientX;
          startY = event.clientY;
          return;
        }
        if (Math.hypot(event.clientX - startX, event.clientY - startY) > 6)
          close();
      }, { signal: ac.signal });
      window.addEventListener("pointerdown", dismiss, { signal: ac.signal, capture: true });
      window.addEventListener("keydown", dismiss, { signal: ac.signal, capture: true });
    }, 150);
    signal?.addEventListener("abort", close, { signal: ac.signal });
    emit(canvas, "open", { kind: mode });
  };
  if (!signal?.aborted)
    start();
  signal?.addEventListener("abort", stop);
  return {
    setKind: (next) => {
      mode = next;
      start();
    },
    setText: (next) => {
      banner = next;
      if (mode === "marquee")
        start();
    },
    start,
    stop,
    preview
  };
}
