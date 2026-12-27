/*
 * Reads a ZIP archive into a Map of file name to bytes, with the browser's own
 * inflate. Stored and deflated members only: no encryption, no ZIP64.
 */
const END_SIGNATURE = 0x06054b50;
const CENTRAL_SIGNATURE = 0x02014b50;
const LOCAL_SIGNATURE = 0x04034b50;
const MAX_TOTAL = 256 * 1024 * 1024;

async function inflate(bytes, size) {
  const reader = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("deflate-raw")).getReader();
  const out = new Uint8Array(size);
  let at = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (at + value.length > size) {
      await reader.cancel();
      throw new Error("ZIP member is larger than its directory entry says");
    }
    out.set(value, at);
    at += value.length;
  }
  if (at !== size) throw new Error("ZIP member is shorter than its directory entry says");
  return out;
}

export async function unzip(archive) {
  const view = new DataView(archive.buffer, archive.byteOffset, archive.byteLength);
  // The end record is last, behind a comment of at most 64 KiB.
  let end = archive.length - 22;
  const stop = Math.max(0, end - 0xffff);
  while (end >= stop && view.getUint32(end, true) !== END_SIGNATURE) end--;
  if (end < stop) throw new Error("not a ZIP archive");

  const files = new Map();
  const count = view.getUint16(end + 10, true);
  let entry = view.getUint32(end + 16, true);
  let total = 0;
  for (let i = 0; i < count; i++) {
    if (view.getUint32(entry, true) !== CENTRAL_SIGNATURE) throw new Error("damaged ZIP directory");
    const flags = view.getUint16(entry + 8, true);
    const method = view.getUint16(entry + 10, true);
    const packedSize = view.getUint32(entry + 20, true);
    const size = view.getUint32(entry + 24, true);
    const nameLength = view.getUint16(entry + 28, true);
    const local = view.getUint32(entry + 42, true);
    const name = new TextDecoder().decode(archive.subarray(entry + 46, entry + 46 + nameLength)).replaceAll("\\", "/");
    entry += 46 + nameLength + view.getUint16(entry + 30, true) + view.getUint16(entry + 32, true);
    if (name.endsWith("/")) continue;

    if (flags & 1) throw new Error(name + " is encrypted");
    if (method !== 0 && method !== 8) throw new Error(name + " uses an unsupported ZIP method");
    total += size;
    if (total > MAX_TOTAL) throw new Error("ZIP archive unpacks to more than 256 MiB");
    if (view.getUint32(local, true) !== LOCAL_SIGNATURE) throw new Error("damaged ZIP member " + name);
    const data = local + 30 + view.getUint16(local + 26, true) + view.getUint16(local + 28, true);
    const packed = archive.subarray(data, data + packedSize);
    if (packed.length !== packedSize) throw new Error("ZIP archive is cut short");
    files.set(name, method === 0 ? packed.slice() : await inflate(packed, size));
  }
  return files;
}
