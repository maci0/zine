#!/usr/bin/env bun
/**
 * WebSocket dialog test helper for tests/test_msvc_cli.sh.
 * Connects to Zine's web UI server, waits for the expected dialog event type,
 * sends the JSON reply, and closes.
 */

const argv = Bun.argv.slice(2);
let expectType = "";
let replyJson = "";
let url = "ws://127.0.0.1:1995/ws";
let timeoutMs = 12_000;

for (let i = 0; i < argv.length; i += 1) {
  const arg = argv[i]!;
  if (arg === "--expect" && i + 1 < argv.length) {
    expectType = argv[++i]!;
  } else if (arg === "--reply" && i + 1 < argv.length) {
    replyJson = argv[++i]!;
  } else if (arg === "--url" && i + 1 < argv.length) {
    url = argv[++i]!;
  } else if (arg === "--timeout-ms" && i + 1 < argv.length) {
    timeoutMs = Number(argv[++i]!);
  }
}

if (!expectType || !replyJson) {
  console.error("Usage: bun tests/scripts/ws_dialog.ts --expect <type> --reply <json> [--url <ws-url>] [--timeout-ms <ms>]");
  process.exit(2);
}

const ws = new WebSocket(url);
const timer = setTimeout(() => {
  ws.close();
  process.exit(0);
}, timeoutMs);

let sent = false;

ws.onmessage = (ev) => {
  const raw =
    typeof ev.data === "string"
      ? ev.data
      : new TextDecoder().decode(ev.data as ArrayBuffer);
  const text = raw.startsWith("AUD\0") ? raw.slice(4) : raw;
  let obj: { type?: string };
  try {
    obj = JSON.parse(text) as { type?: string };
  } catch {
    return;
  }
  if (obj.type === expectType && !sent) {
    sent = true;
    ws.send(replyJson);
    clearTimeout(timer);
    ws.close();
  }
};

ws.onerror = () => {
  clearTimeout(timer);
  process.exit(0);
};

ws.onclose = () => {
  clearTimeout(timer);
};
