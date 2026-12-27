/* The screen saver: blocks fall out of a night sky and build a Z, somewhere else each time. */
import { h, prefs, reducedMotion } from "./ui.js";
import { type SaverKind, screenSaver } from "./win2kcss/js/screensaver.js";

const PIXEL = 3; // screen pixels per pixel of the picture
const BLOCK = 14;
const FRAME = 50;
const HOLD = 60; // frames a finished Z stays
const SHAPE = ["XXXXXX", "...XX.", "..XX..", ".XX...", "XXXXXX"];
const CHECK = 5000;

let running = false;
let lastInput = performance.now();

export function startSaver(kind = prefs.get("saverKind", "blocks")) {
  if (kind === "starfield" || kind === "marquee" || kind === "pipes") {
    const canvas = h("canvas", { width: 114, height: 84 });
    screenSaver(canvas, { kind: kind as SaverKind, text: "Zine Win32" }).preview();
    return;
  }
  if (running) return;
  running = true;
  const canvas = h("canvas", { width: Math.ceil(innerWidth / PIXEL), height: Math.ceil(innerHeight / PIXEL) });
  const layer = h(
    "div.off",
    { role: "img", "aria-label": "Screen saver. Press any key to return.", tabindex: -1 },
    canvas,
  );
  const before = document.activeElement;
  document.body.append(layer);
  layer.focus();
  const ctx = canvas.getContext("2d");
  const { width, height } = canvas;
  const random = (n) => Math.floor(Math.random() * n);
  const stars = Array.from({ length: Math.round((width * height) / 900) }, () => [
    random(width),
    random(height),
    random(40),
  ]);
  let blocks = [];
  let clock = 0;
  let until = 0;

  function build() {
    const left = random(Math.max(1, width - 6 * BLOCK - 4));
    const top = Math.floor(height / 5) + random(Math.max(1, Math.floor(height * 0.8) - 5 * BLOCK - 4));
    blocks = SHAPE.flatMap((row, y) =>
      [...row].flatMap((c, x) => (c === "X" ? [{ x: left + x * BLOCK, end: top + y * BLOCK, y: 0, wait: 0 }] : [])),
    );
    // The lowest rows land first.
    blocks.sort((a, b) => b.end - a.end || Math.random() - 0.5);
    blocks.forEach((b, i) => {
      b.wait = i * 5;
      b.y = -BLOCK - random(20);
      b.speed = 2;
    });
    until = 0;
  }

  function block(x, y) {
    ctx.fillStyle = "#263600";
    ctx.fillRect(x + 2, y + 2, BLOCK, BLOCK);
    ctx.fillStyle = "#64800a";
    ctx.fillRect(x, y, BLOCK, BLOCK);
    ctx.fillStyle = "#ecf8a0";
    ctx.fillRect(x, y, BLOCK, 1);
    ctx.fillRect(x, y, 1, BLOCK);
    ctx.fillStyle = "#8bac0f";
    ctx.fillRect(x + 1, y + 1, BLOCK - 3, BLOCK - 3);
  }

  function draw() {
    clock++;
    ctx.fillStyle = "#000";
    ctx.fillRect(0, 0, width, height);
    for (const [x, y, phase] of stars) {
      const light = (clock + phase) % 40;
      ctx.fillStyle = light < 3 ? "#fff" : light < 20 ? "#6a9ccf" : "#1e4284";
      ctx.fillRect(x, y, 1, 1);
    }
    let landed = 0;
    for (const b of blocks) {
      if (b.wait > 0) b.wait--;
      else if (b.y < b.end) {
        b.speed += 0.6;
        b.y = Math.min(b.end, b.y + b.speed);
      } else landed++;
      block(b.x, Math.round(b.y));
    }
    if (landed === blocks.length) until++;
    if (until > HOLD) build();
  }

  build();
  draw();
  const timer = reducedMotion() ? 0 : setInterval(draw, FRAME);
  let from = null;
  const stop = (ev) => {
    if (ev.type === "pointermove") {
      from ??= [ev.clientX, ev.clientY];
      if (Math.hypot(ev.clientX - from[0], ev.clientY - from[1]) < 12) return;
    }
    ev.preventDefault();
    ev.stopPropagation();
    clearInterval(timer);
    for (const type of WAKE) removeEventListener(type, stop, true);
    layer.remove();
    running = false;
    (before as HTMLElement | null)?.focus();
  };
  for (const type of WAKE) addEventListener(type, stop, { capture: true, passive: false });
}

const WAKE = ["pointermove", "pointerdown", "keydown", "wheel"];
for (const type of WAKE) {
  addEventListener(
    type,
    () => {
      lastInput = performance.now();
    },
    { capture: true, passive: true },
  );
}

setInterval(() => {
  const minutes = Number(prefs.get("saver", "0"));
  if (!minutes || running || document.hidden || reducedMotion()) return;
  if (performance.now() - lastInput > minutes * 60000) startSaver();
}, CHECK);
