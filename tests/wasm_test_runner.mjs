// Run a wasm32-wasi `zig test` binary under Node's WASI preview1.
// The shipped-level step runs the D3D7 lane exactness tests compiled for
// wasm32 there: no wasmtime on the gate host is required, because Node is
// a gate preflight tool and its WASI runtime executes the same module a
// wasmtime host would. The test binary's exit status is propagated: a
// failing test, or a runner that never printed a verdict, fails the step.
import { WASI } from "node:wasi";
import fs from "node:fs";

const wasm_path = process.argv[2];
if (!wasm_path) {
  console.error("wasm_test_runner: usage: node tests/wasm_test_runner.mjs <test.wasm>");
  process.exit(2);
}

const wasi = new WASI({ version: "preview1", args: [wasm_path], env: {} });
const bytes = fs.readFileSync(wasm_path);
let instance;
try {
  const { instance: inst } = await WebAssembly.instantiate(bytes, {
    wasi_snapshot_preview1: wasi.wasiImport,
  });
  instance = inst;
} catch (err) {
  console.error(`wasm_test_runner: instantiate failed: ${err && err.message ? err.message : err}`);
  process.exit(1);
}

let exit_code = 0;
try {
  exit_code = wasi.start(instance);
} catch (err) {
  // A WASI proc_exit with a nonzero code surfaces here as an error object
  // carrying the code, not as a start() return; either way it is the
  // test binary's verdict, not a runner crash to hide.
  const code = err && typeof err.code === "number" ? err.code : 1;
  if (code !== 0) {
    console.error(`wasm_test_runner: test binary exited ${code}: ${err && err.message ? err.message : err}`);
  }
  exit_code = code;
}
process.exitCode = exit_code;
