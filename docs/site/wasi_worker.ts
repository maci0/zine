/*
 * Self-contained WASI preview1 + zine_ui browser bridge runner for
 * zine.wasm32.wasm in a Web Worker.
 * Implements the 32 wasi_snapshot_preview1 imports and the 7 optional
 * zine_ui imports (framebuffer, window title, audio PCM, input ring, sleep).
 */

const ERRNO_SUCCESS = 0;
const ERRNO_BADF = 8;
const ERRNO_EXIST = 20;
const ERRNO_INVAL = 28;
const ERRNO_ISDIR = 31;
const ERRNO_NOENT = 44;
const ERRNO_NOSYS = 52;
const ERRNO_NOTDIR = 54;
const ERRNO_NOTEMPTY = 55;

const FILETYPE_CHARACTER_DEVICE = 2;
const FILETYPE_DIRECTORY = 3;
const FILETYPE_REGULAR_FILE = 4;

const OFLAG_CREAT = 1;
const OFLAG_DIRECTORY = 2;
const OFLAG_EXCL = 4;
const OFLAG_TRUNC = 8;

const SAB_WRITE_HEAD = 0;
const SAB_READ_HEAD = 1;
const SAB_SLEEP_LOCK = 2;
const SAB_STOP_FLAG = 3;
const SAB_RING_BASE = 4;
const SAB_RING_MASK = 127; // 128 slots x 4 i32s

const SAB_HIDDEN_FLAG = 516; // first i32 past the ring

const EVENT_NONE = 0;
const EVENT_CLOSE = 3;

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: false });

class ProcExit extends Error {
  code: number;
  constructor(code: number) {
    super("proc_exit(" + code + ")");
    this.code = code;
  }
}

function normPath(base, rel) {
  const raw = rel.startsWith("/") ? rel : base === "/" ? "/" + rel : base + "/" + rel;
  const parts = [];
  for (const p of raw.split("/")) {
    if (!p || p === ".") continue;
    if (p === "..") {
      parts.pop();
    } else {
      parts.push(p);
    }
  }
  return "/" + parts.join("/");
}

/**
 * Returns `data` extended to at least `size` bytes, zero-filled. Growth doubles
 * the backing buffer, so a guest appending small records does not copy the
 * whole file on every write. Bytes past a view's end are always zero: files
 * only shrink by moving to a fresh buffer.
 */
function growFile(data, size) {
  if (size <= data.length) return data;
  if (size <= data.buffer.byteLength) return new Uint8Array(data.buffer, 0, size);
  const next = new Uint8Array(new ArrayBuffer(Math.max(size, data.length * 2)), 0, size);
  next.set(data);
  return next;
}

/** What every path below directory `dir` starts with. */
function childPrefix(dir) {
  return dir === "/" ? "/" : dir + "/";
}

function createVfs(initialFiles) {
  const files = new Map();
  const dirs = new Set([
    "/",
    "/drive_c",
    "/drive_c/AppData",
    "/drive_c/TEMP",
    "/drive_c/WINDOWS",
    "/drive_c/Users",
    "/drive_c/Users/User",
  ]);

  function ensureParentDirs(path) {
    const parts = path.split("/").filter(Boolean);
    let cur = "";
    for (let i = 0; i < parts.length - 1; i++) {
      cur += "/" + parts[i];
      dirs.add(cur);
    }
  }

  for (const [rawPath, bytes] of Object.entries<any>(initialFiles || {})) {
    const p = normPath("/", rawPath);
    ensureParentDirs(p);
    // Owned copy: writes go to the stored bytes in place.
    files.set(p, new Uint8Array(bytes));
  }

  function isEmptyDir(path) {
    const prefix = childPrefix(path);
    return ![...files.keys(), ...dirs].some((p) => p !== path && p.startsWith(prefix));
  }

  return { files, dirs, ensureParentDirs, isEmptyDir };
}

function runZineWasi(wasmModule, args, envMap, initialFiles, onOutput, uiCallbacks, inputSab) {
  const vfs = createVfs(initialFiles);
  let memory = null;
  let view = null;
  let u8 = null;
  const sab = inputSab ? new Int32Array(inputSab) : null;
  let lastFramePost = 0;
  let sleepCell = sab;

  // Arguments of the latest frame not posted yet, because the tab is hidden or
  // the previous frame went out under 14 ms ago.
  let heldFrame = null;
  let lastPixels = null;
  let lastW = 0;
  let lastH = 0;

  function presentFrame(ptr, width, height) {
    const now = performance.now();
    if (now - lastFramePost < 14 || (sab && Atomics.load(sab, SAB_HIDDEN_FLAG) !== 0)) {
      heldFrame = [ptr, width, height];
      return;
    }
    heldFrame = null;
    lastFramePost = now;
    refreshMem();
    const count = width * height;
    const src =
      (ptr & 3) === 0
        ? new Uint32Array(memory.buffer, ptr, count)
        : new Uint32Array(u8.slice(ptr, ptr + count * 4).buffer);
    if (lastPixels && lastW === width && lastH === height) {
      let i = 0;
      while (i < count && src[i] === lastPixels[i]) i++;
      if (i === count) return;
    }
    if (!lastPixels || lastPixels.length !== count) {
      lastPixels = new Uint32Array(count);
      lastW = width;
      lastH = height;
    }
    lastPixels.set(src);
    const rgba = new Uint32Array(count);
    for (let i = 0; i < count; i++) {
      const p = src[i];
      rgba[i] = (p & 0xff00ff00) | ((p >>> 16) & 0xff) | ((p & 0xff) << 16);
    }
    uiCallbacks.onFrame(width, height, new Uint8Array(rgba.buffer));
  }

  function refreshMem() {
    if (!u8 || u8.buffer !== memory.buffer) {
      u8 = new Uint8Array(memory.buffer);
      view = new DataView(memory.buffer);
    }
  }

  const fds = new Map();
  fds.set(0, { type: "stdin", offset: 0 });
  fds.set(1, { type: "stdout", offset: 0 });
  fds.set(2, { type: "stderr", offset: 0 });
  fds.set(3, { type: "preopen", path: "/" });
  let nextFd = 4;

  const argBytes = args.map((s) => encoder.encode(s + "\0"));
  const envEntries = Object.entries(envMap || {}).map(([k, v]) => encoder.encode(k + "=" + v + "\0"));

  function writeFilestat(ptr, isDir, size) {
    refreshMem();
    view.setBigUint64(ptr, 1n, true);
    view.setBigUint64(ptr + 8, 1n, true);
    view.setUint8(ptr + 16, isDir ? FILETYPE_DIRECTORY : FILETYPE_REGULAR_FILE);
    view.setBigUint64(ptr + 24, 1n, true);
    view.setBigUint64(ptr + 32, BigInt(size), true);
    const now = BigInt(Date.now()) * 1000000n;
    view.setBigUint64(ptr + 40, now, true);
    view.setBigUint64(ptr + 48, now, true);
    view.setBigUint64(ptr + 56, now, true);
  }

  function readStr(ptr, len) {
    refreshMem();
    return decoder.decode(u8.subarray(ptr, ptr + len));
  }

  function stringSizes(strings, countPtr, sizePtr) {
    refreshMem();
    view.setUint32(countPtr, strings.length, true);
    view.setUint32(
      sizePtr,
      strings.reduce((sum, s) => sum + s.length, 0),
      true,
    );
    return ERRNO_SUCCESS;
  }

  /** Stores `strings` one after another at `buf` and their addresses at `ptrs`. */
  function stringTable(strings, ptrs, buf) {
    refreshMem();
    strings.forEach((s, i) => {
      view.setUint32(ptrs + i * 4, buf, true);
      u8.set(s, buf);
      buf += s.length;
    });
    return ERRNO_SUCCESS;
  }

  /** Runs fd_read or fd_write at `offset` and leaves the file position alone. */
  function atOffset(call, fd, iovsPtr, iovsLen, offset, countPtr) {
    const entry = fds.get(fd);
    if (!entry || entry.type !== "file") return ERRNO_BADF;
    const saved = entry.offset;
    entry.offset = Number(offset);
    const rc = wasi[call](fd, iovsPtr, iovsLen, countPtr);
    entry.offset = saved;
    return rc;
  }

  /** The absolute form of a path argument, or null when `dirFd` is not open. */
  function readPath(dirFd, ptr, len) {
    const base = fds.get(dirFd);
    return base && (base.type === "preopen" || base.type === "dir") ? normPath(base.path, readStr(ptr, len)) : null;
  }

  const wasi = {
    args_sizes_get: (countPtr, sizePtr) => stringSizes(argBytes, countPtr, sizePtr),
    args_get: (ptrs, buf) => stringTable(argBytes, ptrs, buf),
    environ_sizes_get: (countPtr, sizePtr) => stringSizes(envEntries, countPtr, sizePtr),
    environ_get: (ptrs, buf) => stringTable(envEntries, ptrs, buf),
    clock_res_get(_id, resPtr) {
      refreshMem();
      view.setBigUint64(resPtr, 1000000n, true);
      return ERRNO_SUCCESS;
    },
    clock_time_get(id, _precision, timePtr) {
      refreshMem();
      const ns = id === 1 ? BigInt(Math.floor(performance.now() * 1e6)) : BigInt(Date.now()) * 1000000n;
      view.setBigUint64(timePtr, ns, true);
      return ERRNO_SUCCESS;
    },
    random_get(bufPtr, bufLen) {
      refreshMem();
      const slice = u8.subarray(bufPtr, bufPtr + bufLen);
      for (let off = 0; off < slice.length; off += 65536) {
        crypto.getRandomValues(slice.subarray(off, Math.min(off + 65536, slice.length)));
      }
      return ERRNO_SUCCESS;
    },
    poll_oneoff(_inPtr, _outPtr, _nsub, neventsPtr) {
      refreshMem();
      view.setUint32(neventsPtr, 0, true);
      return ERRNO_SUCCESS;
    },
    proc_exit(code) {
      throw new ProcExit(code >>> 0);
    },
    fd_prestat_get(fd, bufPtr) {
      const entry = fds.get(fd);
      if (!entry || entry.type !== "preopen") return ERRNO_BADF;
      refreshMem();
      view.setUint8(bufPtr, 0);
      view.setUint32(bufPtr + 4, encoder.encode(entry.path).length, true);
      return ERRNO_SUCCESS;
    },
    fd_prestat_dir_name(fd, pathPtr, pathLen) {
      const entry = fds.get(fd);
      if (!entry || entry.type !== "preopen") return ERRNO_BADF;
      refreshMem();
      const bytes = encoder.encode(entry.path);
      u8.set(bytes.subarray(0, pathLen), pathPtr);
      return ERRNO_SUCCESS;
    },
    fd_fdstat_get(fd, statPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      refreshMem();
      let ft = FILETYPE_REGULAR_FILE;
      if (entry.type === "stdin" || entry.type === "stdout" || entry.type === "stderr") ft = FILETYPE_CHARACTER_DEVICE;
      if (entry.type === "preopen" || entry.type === "dir") ft = FILETYPE_DIRECTORY;
      view.setUint8(statPtr, ft);
      view.setUint16(statPtr + 2, 0, true);
      view.setBigUint64(statPtr + 8, 0xffffffffffffffffn, true);
      view.setBigUint64(statPtr + 16, 0xffffffffffffffffn, true);
      return ERRNO_SUCCESS;
    },
    fd_close(fd) {
      if (!fds.has(fd)) return ERRNO_BADF;
      if (fd > 3) fds.delete(fd);
      return ERRNO_SUCCESS;
    },
    fd_sync(_fd) {
      return ERRNO_SUCCESS;
    },
    fd_filestat_set_times(_fd, _atim, _mtim, _fstFlags) {
      return ERRNO_SUCCESS;
    },
    fd_filestat_set_size(fd, size) {
      const entry = fds.get(fd);
      if (!entry || entry.type !== "file") return ERRNO_BADF;
      const cur = vfs.files.get(entry.path) || new Uint8Array(0);
      const next = new Uint8Array(Number(size));
      next.set(cur.subarray(0, Math.min(cur.length, next.length)));
      vfs.files.set(entry.path, next);
      return ERRNO_SUCCESS;
    },
    fd_filestat_get(fd, bufPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const data = entry.type === "file" && vfs.files.get(entry.path);
      writeFilestat(bufPtr, entry.type === "preopen" || entry.type === "dir", data ? data.length : 0);
      return ERRNO_SUCCESS;
    },
    fd_seek(fd, offsetBig, whence, newOffPtr) {
      const entry = fds.get(fd);
      if (!entry || entry.type !== "file") return ERRNO_BADF;
      const data = vfs.files.get(entry.path) || new Uint8Array(0);
      const off = Number(offsetBig);
      let next = entry.offset;
      if (whence === 0) next = off;
      else if (whence === 1) next = entry.offset + off;
      else if (whence === 2) next = data.length + off;
      else return ERRNO_INVAL;
      if (next < 0) return ERRNO_INVAL;
      entry.offset = next;
      refreshMem();
      view.setBigUint64(newOffPtr, BigInt(next), true);
      return ERRNO_SUCCESS;
    },
    fd_read(fd, iovsPtr, iovsLen, nreadPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      refreshMem();
      if (entry.type !== "file") {
        view.setUint32(nreadPtr, 0, true);
        return ERRNO_SUCCESS;
      }
      const data = vfs.files.get(entry.path) || new Uint8Array(0);
      let total = 0;
      for (let i = 0; i < iovsLen; i++) {
        const ptr = view.getUint32(iovsPtr + i * 8, true);
        const len = view.getUint32(iovsPtr + i * 8 + 4, true);
        const avail = Math.max(0, data.length - entry.offset);
        const take = Math.min(len, avail);
        if (take > 0) {
          u8.set(data.subarray(entry.offset, entry.offset + take), ptr);
          entry.offset += take;
          total += take;
        }
      }
      view.setUint32(nreadPtr, total, true);
      return ERRNO_SUCCESS;
    },
    fd_pread: (fd, iovsPtr, iovsLen, offset, nreadPtr) => atOffset("fd_read", fd, iovsPtr, iovsLen, offset, nreadPtr),
    fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      refreshMem();
      let total = 0;
      const chunks = []; // views; every consumer below copies out of them
      for (let i = 0; i < iovsLen; i++) {
        const ptr = view.getUint32(iovsPtr + i * 8, true);
        const len = view.getUint32(iovsPtr + i * 8 + 4, true);
        if (len > 0) {
          chunks.push(u8.subarray(ptr, ptr + len));
          total += len;
        }
      }
      const merged = new Uint8Array(total);
      let off = 0;
      for (const c of chunks) {
        merged.set(c, off);
        off += c.length;
      }
      if (entry.type === "stdout" || entry.type === "stderr") {
        if (total > 0 && onOutput) {
          onOutput(entry.type, decoder.decode(merged));
        }
      } else if (entry.type === "file") {
        const endPos = entry.offset + total;
        const data = growFile(vfs.files.get(entry.path) || new Uint8Array(0), endPos);
        data.set(merged, entry.offset);
        vfs.files.set(entry.path, data);
        entry.offset = endPos;
      }
      view.setUint32(nwrittenPtr, total, true);
      return ERRNO_SUCCESS;
    },
    fd_pwrite: (fd, iovsPtr, iovsLen, offset, nwrittenPtr) =>
      atOffset("fd_write", fd, iovsPtr, iovsLen, offset, nwrittenPtr),
    fd_readdir(fd, bufPtr, bufLen, cookieBig, bufUsedPtr) {
      const entry = fds.get(fd);
      if (!entry || (entry.type !== "dir" && entry.type !== "preopen")) return ERRNO_BADF;
      const prefix = childPrefix(entry.path);
      const children = new Map();
      for (const d of vfs.dirs) {
        if (d === entry.path || !d.startsWith(prefix)) continue;
        const rest = d.slice(prefix.length);
        if (!rest.includes("/")) children.set(rest, FILETYPE_DIRECTORY);
      }
      for (const f of vfs.files.keys()) {
        if (!f.startsWith(prefix)) continue;
        const rest = f.slice(prefix.length);
        if (!rest.includes("/")) children.set(rest, FILETYPE_REGULAR_FILE);
      }
      const list = Array.from(children.entries()).sort((a, b) => a[0].localeCompare(b[0]));
      refreshMem();
      let used = 0;
      let idx = Number(cookieBig);
      while (idx < list.length) {
        const [name, ft] = list[idx];
        const nb = encoder.encode(name);
        const recSize = 24 + nb.length;
        if (used + recSize > bufLen) {
          used = bufLen;
          break;
        }
        view.setBigUint64(bufPtr + used, BigInt(idx + 1), true);
        view.setBigUint64(bufPtr + used + 8, BigInt(idx + 1), true);
        view.setUint32(bufPtr + used + 16, nb.length, true);
        view.setUint8(bufPtr + used + 20, ft);
        u8.set(nb, bufPtr + used + 24);
        used += recSize;
        idx++;
      }
      view.setUint32(bufUsedPtr, used, true);
      return ERRNO_SUCCESS;
    },
    path_open(dirFd, _dirFlags, pathPtr, pathLen, oflags, _rightsBase, _rightsInh, _fdFlags, openedFdPtr) {
      const full = readPath(dirFd, pathPtr, pathLen);
      if (!full) return ERRNO_BADF;
      const isDir = vfs.dirs.has(full);
      const existsFile = vfs.files.has(full);

      const openFd = (entry) => {
        const newFd = nextFd++;
        fds.set(newFd, entry);
        refreshMem();
        view.setUint32(openedFdPtr, newFd, true);
        return ERRNO_SUCCESS;
      };

      if (isDir) return openFd({ type: "dir", path: full });
      if ((oflags & OFLAG_DIRECTORY) !== 0) return existsFile ? ERRNO_NOTDIR : ERRNO_NOENT;
      if (!existsFile) {
        if ((oflags & OFLAG_CREAT) === 0) return ERRNO_NOENT;
        vfs.ensureParentDirs(full);
        vfs.files.set(full, new Uint8Array(0));
      } else if ((oflags & OFLAG_EXCL) !== 0 && (oflags & OFLAG_CREAT) !== 0) {
        return ERRNO_EXIST;
      } else if ((oflags & OFLAG_TRUNC) !== 0) {
        vfs.files.set(full, new Uint8Array(0));
      }
      return openFd({ type: "file", path: full, offset: 0 });
    },
    path_filestat_get(dirFd, _flags, pathPtr, pathLen, bufPtr) {
      const full = readPath(dirFd, pathPtr, pathLen);
      if (!full) return ERRNO_BADF;
      if (vfs.dirs.has(full)) {
        writeFilestat(bufPtr, true, 0);
        return ERRNO_SUCCESS;
      }
      if (vfs.files.has(full)) {
        writeFilestat(bufPtr, false, vfs.files.get(full).length);
        return ERRNO_SUCCESS;
      }
      return ERRNO_NOENT;
    },
    path_create_directory(dirFd, pathPtr, pathLen) {
      const full = readPath(dirFd, pathPtr, pathLen);
      if (!full) return ERRNO_BADF;
      if (vfs.dirs.has(full) || vfs.files.has(full)) return ERRNO_EXIST;
      vfs.ensureParentDirs(full);
      vfs.dirs.add(full);
      return ERRNO_SUCCESS;
    },
    path_unlink_file(dirFd, pathPtr, pathLen) {
      const full = readPath(dirFd, pathPtr, pathLen);
      if (!full) return ERRNO_BADF;
      if (vfs.dirs.has(full)) return ERRNO_ISDIR;
      if (!vfs.files.delete(full)) return ERRNO_NOENT;
      return ERRNO_SUCCESS;
    },
    path_remove_directory(dirFd, pathPtr, pathLen) {
      const full = readPath(dirFd, pathPtr, pathLen);
      if (!full) return ERRNO_BADF;
      if (!vfs.dirs.has(full)) return vfs.files.has(full) ? ERRNO_NOTDIR : ERRNO_NOENT;
      if (!vfs.isEmptyDir(full)) return ERRNO_NOTEMPTY;
      vfs.dirs.delete(full);
      return ERRNO_SUCCESS;
    },
    path_rename(oldFd, oldPtr, oldLen, newFd, newPtr, newLen) {
      const src = readPath(oldFd, oldPtr, oldLen);
      const dst = readPath(newFd, newPtr, newLen);
      if (!src || !dst) return ERRNO_BADF;
      const isDir = vfs.dirs.has(src);
      if (!isDir && !vfs.files.has(src)) return ERRNO_NOENT;
      if (src === dst) return ERRNO_SUCCESS;
      if (isDir) {
        if (dst.startsWith(childPrefix(src))) return ERRNO_INVAL;
        if (vfs.files.has(dst)) return ERRNO_NOTDIR;
        if (vfs.dirs.has(dst) && !vfs.isEmptyDir(dst)) return ERRNO_NOTEMPTY;
      } else if (vfs.dirs.has(dst)) {
        return ERRNO_ISDIR;
      }
      vfs.ensureParentDirs(dst);
      const moves = (path) => path === src || (isDir && path.startsWith(childPrefix(src)));
      const moved = (path) => dst + path.slice(src.length);
      for (const [path, bytes] of [...vfs.files]) {
        if (!moves(path)) continue;
        vfs.files.delete(path);
        vfs.files.set(moved(path), bytes);
      }
      for (const path of [...vfs.dirs]) {
        if (!moves(path)) continue;
        vfs.dirs.delete(path);
        vfs.dirs.add(moved(path));
      }
      // Open handles follow the file they were opened on.
      for (const entry of fds.values()) {
        if (entry.path !== undefined && moves(entry.path)) entry.path = moved(entry.path);
      }
      return ERRNO_SUCCESS;
    },
    path_link() {
      return ERRNO_NOSYS;
    },
    path_symlink() {
      return ERRNO_NOSYS;
    },
    path_readlink() {
      return ERRNO_NOSYS;
    },
  };

  /** Stores an event's three arguments at `ptr` and returns its kind. */
  function writeEvent(ptr, [kind, a, b, c]) {
    refreshMem();
    view.setInt32(ptr, a || 0, true);
    view.setInt32(ptr + 4, b || 0, true);
    view.setInt32(ptr + 8, c || 0, true);
    view.setInt32(ptr + 12, 0, true);
    return (kind || 0) >>> 0;
  }

  const zineUi = {
    zine_ui_set_resolution(w, h) {
      heldFrame = null;
      if (uiCallbacks && uiCallbacks.onResolution) {
        uiCallbacks.onResolution(w >>> 0, h >>> 0);
      }
    },
    zine_ui_present_frame(ptr, w, h) {
      const width = w >>> 0;
      const height = h >>> 0;
      if (!width || !height || !uiCallbacks || !uiCallbacks.onFrame) return;
      presentFrame(ptr >>> 0, width, height);
    },
    zine_ui_set_title(ptr, len) {
      if (!uiCallbacks || !uiCallbacks.onTitle) return;
      uiCallbacks.onTitle(readStr(ptr >>> 0, len >>> 0));
    },
    zine_ui_set_audio_format(rate, channels, bits) {
      if (uiCallbacks && uiCallbacks.onAudioFormat) {
        uiCallbacks.onAudioFormat(rate >>> 0, channels >>> 0, bits >>> 0);
      }
    },
    zine_ui_push_audio(ptr, len) {
      if (!uiCallbacks || !uiCallbacks.onAudio || len === 0) return;
      refreshMem();
      const copy = u8.slice(ptr >>> 0, (ptr >>> 0) + (len >>> 0));
      uiCallbacks.onAudio(copy);
    },
    zine_ui_poll_event(outPtr) {
      if (heldFrame) presentFrame(heldFrame[0], heldFrame[1], heldFrame[2]);
      if (sab) {
        if (Atomics.load(sab, SAB_STOP_FLAG) !== 0) {
          Atomics.store(sab, SAB_STOP_FLAG, 0);
          return EVENT_CLOSE;
        }
        const r = Atomics.load(sab, SAB_READ_HEAD);
        const w = Atomics.load(sab, SAB_WRITE_HEAD);
        if (r === w) return EVENT_NONE;
        const slot = SAB_RING_BASE + (r & SAB_RING_MASK) * 4;
        const event = sab.slice(slot, slot + 4);
        Atomics.store(sab, SAB_READ_HEAD, r + 1);
        return writeEvent(outPtr >>> 0, event as any);
      }
      const event = uiCallbacks && uiCallbacks.onPollEvent && uiCallbacks.onPollEvent();
      return event ? writeEvent(outPtr >>> 0, event) : EVENT_NONE;
    },
    zine_ui_sleep_ms(ms) {
      const dur = Math.min(Math.max(ms >>> 0, 1), 1000);
      if (!sleepCell && uiCallbacks && uiCallbacks.onSleep) {
        uiCallbacks.onSleep(dur);
        return;
      }
      // A page without cross-origin isolation has no SharedArrayBuffer to
      // send, but a shared WebAssembly.Memory still backs a timed wait here.
      // Returning at once would leave the guest's frame loop spinning.
      sleepCell ??= new Int32Array(new WebAssembly.Memory({ initial: 1, maximum: 1, shared: true }).buffer);
      Atomics.wait(sleepCell, SAB_SLEEP_LOCK, 0, dur);
    },
  };

  const inst = new WebAssembly.Instance(wasmModule, {
    wasi_snapshot_preview1: wasi,
    zine_ui: zineUi,
  });
  memory = inst.exports.memory;
  refreshMem();

  let exitCode = 0;
  try {
    (inst.exports._start as () => void)();
  } catch (err) {
    if (err instanceof ProcExit) {
      exitCode = err.code;
    } else {
      throw err;
    }
  }
  return exitCode;
}

if (typeof self !== "undefined" && typeof self.postMessage === "function") {
  const workerSelf: any = self;
  workerSelf.onmessage = async (ev: MessageEvent) => {
    const { wasmModule, args, env, files, inputSab } = ev.data;
    const t0 = performance.now();
    try {
      const uiCallbacks = {
        onResolution(w: number, h: number) {
          workerSelf.postMessage({ type: "resolution", w, h });
        },
        onFrame(w: number, h: number, rgba: Uint8ClampedArray) {
          workerSelf.postMessage({ type: "frame", w, h, rgba: true, buffer: rgba.buffer }, [rgba.buffer]);
        },
        onTitle(title: string) {
          workerSelf.postMessage({ type: "title", title });
        },
        onAudioFormat(rate: number, channels: number, bits: number) {
          workerSelf.postMessage({ type: "audioFormat", rate, channels, bits });
        },
        onAudio(bytes: Uint8Array) {
          workerSelf.postMessage({ type: "audio", buffer: bytes.buffer }, [bytes.buffer]);
        },
      };
      const exitCode = runZineWasi(
        wasmModule,
        args,
        env,
        files,
        (stream, text) => {
          self.postMessage({ type: "output", stream, text });
        },
        uiCallbacks,
        inputSab || null,
      );
      self.postMessage({
        type: "done",
        exitCode,
        elapsedMs: Math.round(performance.now() - t0),
      });
    } catch (err) {
      self.postMessage({
        type: "error",
        message: err && err.message ? err.message : String(err),
      });
    }
  };
}

if (typeof globalThis !== "undefined") {
  globalThis.__runZineWasi = runZineWasi;
}
