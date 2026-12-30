#!/usr/bin/env bun
/**
 * Gate validator for the shipped macOS executables; runs on any host.
 * Usage: bun tests/scripts/check_macho.ts <aarch64|x86_64> <executable>
 *
 * Requires a thin 64-bit executable of the named architecture that loads only
 * libSystem and runs on macOS 15.0. aarch64 needs an ad-hoc signature whose page
 * hashes match, or the kernel kills it. x86_64 must be unsigned:
 * src/patch_macos_lowmem.zig edits its header after the link.
 */

const LIBSYSTEM = "/usr/lib/libSystem.B.dylib";
const MIN_MACOS = "15.0";
const CPU_TYPES: Record<string, number> = { aarch64: 0x0100000c, x86_64: 0x01000007 };

const MH_MAGIC_64 = 0xfeedfacf;
const MH_EXECUTE = 2;
const LC_CODE_SIGNATURE = 0x1d;
const LC_BUILD_VERSION = 0x32;
const PLATFORM_MACOS = 1;
// LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB
const DYLIB_COMMANDS = new Set([0x0c, 0x80000018, 0x8000001f, 0x20, 0x80000023]);

const CS_MAGIC_EMBEDDED_SIGNATURE = 0xfade0cc0;
const CS_MAGIC_CODEDIRECTORY = 0xfade0c02;
const CS_ADHOC = 0x2;
const CS_HASHTYPE_SHA256 = 2;

const [arch = "", path = ""] = Bun.argv.slice(2);
const cpuType = CPU_TYPES[arch];
if (cpuType === undefined || !path) {
  console.error("usage: check_macho.ts <aarch64|x86_64> <executable>");
  process.exit(2);
}

function fail(message: string): never {
  console.error(`check_macho: ${path}: ${message}`);
  process.exit(1);
}

const file = Buffer.from(await Bun.file(path).arrayBuffer());

function cString(bytes: Buffer): string {
  const end = bytes.indexOf(0);
  return bytes.toString("latin1", 0, end < 0 ? bytes.length : end);
}

function checkSignature(offset: number, size: number): number {
  const blob = file.subarray(offset, offset + size);
  if (blob.length !== size) fail("code signature runs past the end of the file");
  if (blob.readUInt32BE(0) !== CS_MAGIC_EMBEDDED_SIGNATURE) fail("code signature has the wrong magic");
  // Slot 0 of the index is the code directory.
  if (blob.readUInt32BE(8) < 1 || blob.readUInt32BE(12) !== 0) fail("code signature has no code directory");
  const dir = blob.subarray(blob.readUInt32BE(16));
  if (dir.readUInt32BE(0) !== CS_MAGIC_CODEDIRECTORY) fail("code directory has the wrong magic");
  const flags = dir.readUInt32BE(12);
  if ((flags & CS_ADHOC) === 0) fail(`signature is not ad-hoc (flags 0x${flags.toString(16)})`);
  const hashOffset = dir.readUInt32BE(16);
  const pages = dir.readUInt32BE(28);
  const codeLimit = dir.readUInt32BE(32);
  const hashSize = dir.readUInt8(36);
  const pageSize = 2 ** dir.readUInt8(39);
  if (dir.readUInt8(37) !== CS_HASHTYPE_SHA256 || hashSize !== 32) fail("page hashes are not SHA-256");
  if (codeLimit !== offset) fail(`signature covers ${codeLimit} bytes, expected ${offset}`);
  if (pages !== Math.ceil(codeLimit / pageSize)) fail(`signature holds ${pages} page hashes for ${codeLimit} bytes`);
  for (let page = 0; page < pages; page++) {
    const code = file.subarray(page * pageSize, Math.min((page + 1) * pageSize, codeLimit));
    const actual = Buffer.from(new Bun.CryptoHasher("sha256").update(code).digest());
    const start = hashOffset + page * hashSize;
    if (!actual.equals(dir.subarray(start, start + hashSize))) fail(`page ${page} does not match its signed hash`);
  }
  return pages;
}

function check(): string {
  if (file.readUInt32LE(0) !== MH_MAGIC_64) fail("not a thin 64-bit Mach-O file");
  const cpu = file.readUInt32LE(4);
  if (cpu !== cpuType) fail(`CPU type 0x${cpu.toString(16)} is not ${arch}`);
  if (file.readUInt32LE(12) !== MH_EXECUTE) fail("not an executable");

  const dylibs: string[] = [];
  let minimum = "";
  let signedPages = 0;
  let offset = 32;
  for (let left = file.readUInt32LE(16); left > 0; left--) {
    const command = file.readUInt32LE(offset);
    const size = file.readUInt32LE(offset + 4);
    if (size < 8) fail("malformed load command");
    const body = file.subarray(offset, offset + size);
    if (DYLIB_COMMANDS.has(command)) {
      dylibs.push(cString(body.subarray(body.readUInt32LE(8))));
    } else if (command === LC_BUILD_VERSION) {
      if (body.readUInt32LE(8) !== PLATFORM_MACOS) fail("not built for macOS");
      const version = body.readUInt32LE(12);
      minimum = `${version >>> 16}.${(version >>> 8) & 0xff}`;
    } else if (command === LC_CODE_SIGNATURE) {
      signedPages = checkSignature(body.readUInt32LE(8), body.readUInt32LE(12));
    }
    offset += size;
  }

  if (dylibs.length !== 1 || dylibs[0] !== LIBSYSTEM) {
    fail(`loads [${dylibs.join(", ")}], expected only ${LIBSYSTEM}`);
  }
  if (minimum !== MIN_MACOS) fail(`minimum macOS is ${minimum || "unstated"}, expected ${MIN_MACOS}`);
  if (arch === "aarch64" && signedPages === 0) fail("not signed");
  if (arch === "x86_64" && signedPages !== 0) fail("signed, but the low-memory patch invalidates signatures");
  return signedPages > 0 ? `ad-hoc signature over ${signedPages} pages` : "unsigned";
}

let signature = "";
try {
  signature = check();
} catch (error) {
  // Buffer reads throw a RangeError past the end of a truncated file.
  if (error instanceof RangeError) fail("truncated or malformed Mach-O file");
  throw error;
}
console.log(`check_macho: ${path}: ${arch}, libSystem only, macOS ${MIN_MACOS} or later, ${signature}`);
