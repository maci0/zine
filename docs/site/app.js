(function () {
  "use strict";

  const PAGE_SIZE = 100;
  let DATA = null;
  let ALL_FUNCTIONS = [];
  let activeCategory = "All";
  let activeDll = null;
  let fnPage = 1;
  let cachedWasmBytes = null;
  let cachedDemoExe = null;
  let cachedGbEmuExe = null;
  const cachedRoms = new Map();
  let activeWorker = null;
  let activeInputSab = null;
  let activeInputView = null;
  let displayScale = 3;
  let guestWidth = 160;
  let guestHeight = 144;
  let fpsCount = 0;
  let fpsStamp = 0;
  let lastFps = 0;
  let audioCtx = null;
  let audioRate = 44100;
  let audioChannels = 2;
  let audioBits = 16;
  let audioNextTime = 0;
  const userVfsFiles = new Map();
  let selectedCustomExe = null;
  let selectedCustomRom = null;

  const SAB_WRITE_HEAD = 0;
  const SAB_READ_HEAD = 1;
  const SAB_SLEEP_LOCK = 2;
  const SAB_STOP_FLAG = 3;
  const SAB_RING_BASE = 4;
  const SAB_RING_MASK = 127;
  const EVENT_KEY = 1;
  const EVENT_MOUSE = 2;

  const $ = (id) => document.getElementById(id);

  function setStatus(msg) {
    const el = $("status-message");
    if (el) el.textContent = msg;
  }

  function statusClass(status) {
    if (status === "Fully implemented") return "status-full";
    if (status === "Partially implemented") return "status-partial";
    if (status === "Data export") return "status-data";
    return "status-stub";
  }

  function makeStatusPill(status) {
    const span = document.createElement("span");
    span.className = "status-pill " + statusClass(status);
    span.textContent = status;
    return span;
  }

  function makeStackBar(counts) {
    const bar = document.createElement("div");
    bar.className = "stack-bar";
    const total = counts.total || 1;
    const segs = [
      ["stack-seg-full", counts.full, "Full: " + counts.full],
      ["stack-seg-partial", counts.partial, "Partial: " + counts.partial],
      ["stack-seg-stub", counts.stub, "Stub/No-op: " + counts.stub],
      ["stack-seg-data", counts.data, "Data: " + counts.data],
    ];
    for (const [cls, val, title] of segs) {
      if (val <= 0) continue;
      const seg = document.createElement("div");
      seg.className = cls;
      seg.style.width = ((val / total) * 100).toFixed(2) + "%";
      seg.title = title;
      bar.appendChild(seg);
    }
    return bar;
  }

  function makeSourceCell(file, line, target) {
    const td = document.createElement("td");
    const link = document.createElement("a");
    const url = DATA.repo + "/blob/main/" + file + (line ? "#L" + line : "");
    link.href = url;
    link.target = "_blank";
    link.rel = "noopener noreferrer";
    const code = document.createElement("code");
    code.textContent = line ? file + ":" + line : file;
    link.appendChild(code);
    td.appendChild(link);
    if (target) {
      td.appendChild(document.createTextNode(" "));
      const fnCode = document.createElement("span");
      fnCode.className = "kind-tag";
      fnCode.textContent = "(" + target + ")";
      td.appendChild(fnCode);
    }
    return td;
  }

  function setView(viewName, dllStem) {
    const views = ["overview", "detail", "functions", "demo", "architecture", "platforms"];
    for (const v of views) {
      const el = $("view-" + v);
      if (el) el.classList.toggle("hidden", v !== viewName);
    }
    const tabKey = viewName === "detail" ? "overview" : viewName;
    document.querySelectorAll(".win2k-tab").forEach((btn) => {
      btn.setAttribute("aria-selected", btn.dataset.view === tabKey ? "true" : "false");
    });

    if (viewName === "detail" && dllStem) {
      const found = DATA.dlls.find((d) => d.stem === dllStem);
      if (found) {
        activeDll = found;
        renderDetail();
        setStatus("Viewing " + found.name + " (" + found.counts.total + " exports)");
        return;
      }
      setView("overview");
      return;
    }
    if (viewName === "overview") {
      renderOverviewTable();
      setStatus("Ready — click any DLL row to inspect all exported functions");
    } else if (viewName === "functions") {
      renderFunctionsTable();
    } else if (viewName === "demo") {
      setStatus("Browser WASM sandbox ready — runs zine.wasm32.wasm in a Web Worker");
    } else if (viewName === "architecture") {
      setStatus("Viewing layered architecture and GuestMemory thunk diagrams");
    } else if (viewName === "platforms") {
      setStatus("Viewing Linux, macOS, and WASI platform parity matrix");
    }
  }

  function syncFromHash() {
    if (!DATA) return;
    const raw = (window.location.hash || "#overview").slice(1);
    if (raw.startsWith("dll/")) {
      setView("detail", raw.slice(4));
    } else if (raw === "functions" || raw === "demo" || raw === "architecture" || raw === "platforms") {
      setView(raw);
    } else {
      setView("overview");
    }
  }

  function navigate(hash) {
    if (window.location.hash === hash) {
      syncFromHash();
    } else {
      window.location.hash = hash;
    }
  }

  function renderKpis() {
    const t = DATA.totals;
    $("version-badge").textContent = "v" + DATA.version;
    $("kpi-dlls").textContent = String(t.dlls);
    $("kpi-exports").textContent = t.exports.toLocaleString();
    const impl = t.full + t.partial;
    $("kpi-impl").textContent = impl.toLocaleString();
    const pct = t.exports ? ((impl / t.exports) * 100).toFixed(1) : "0.0";
    $("kpi-impl-pct").textContent = pct + "% (" + t.full + " full, " + t.partial + " partial)";
    $("kpi-stubs").textContent = (t.stub + t.data).toLocaleString();
    $("kpi-standalone").textContent = t.standalone + " standalone DLL builds";
    $("status-totals").textContent = t.dlls + " DLLs / " + t.exports.toLocaleString() + " Exports";
  }

  function renderCategoryFilters() {
    const cats = ["All", ...Array.from(new Set(DATA.dlls.map((d) => d.category))).sort()];
    const wrap = $("category-filters");
    wrap.textContent = "";
    for (const cat of cats) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "win2k-btn";
      btn.textContent = cat;
      btn.setAttribute("aria-pressed", cat === activeCategory ? "true" : "false");
      btn.addEventListener("click", () => {
        activeCategory = cat;
        renderCategoryFilters();
        renderOverviewTable();
      });
      wrap.appendChild(btn);
    }
  }

  function renderOverviewTable() {
    const q = ($("global-search").value || "").trim().toLowerCase();
    const sortBy = $("dll-sort").value;
    const rows = DATA.dlls.filter((d) => {
      if (activeCategory !== "All" && d.category !== activeCategory) return false;
      if (!q) return true;
      return (
        d.name.toLowerCase().includes(q) ||
        d.category.toLowerCase().includes(q) ||
        d.notes.toLowerCase().includes(q)
      );
    });

    rows.sort((a, b) => {
      if (sortBy === "name-asc") return a.name.localeCompare(b.name);
      if (sortBy === "full-desc") return b.counts.full - a.counts.full || b.counts.total - a.counts.total;
      if (sortBy === "impl-desc") {
        const ra = (a.counts.full + a.counts.partial) / (a.counts.total || 1);
        const rb = (b.counts.full + b.counts.partial) / (b.counts.total || 1);
        return rb - ra || b.counts.total - a.counts.total;
      }
      return b.counts.total - a.counts.total || a.name.localeCompare(b.name);
    });

    const tbody = $("dll-tbody");
    tbody.textContent = "";

    if (rows.length === 0) {
      const tr = document.createElement("tr");
      const td = document.createElement("td");
      td.colSpan = 9;
      td.textContent = "No DLLs match this filter. Try switching to All Functions to search individual exports.";
      tr.appendChild(td);
      tbody.appendChild(tr);
      return;
    }

    for (const d of rows) {
      const tr = document.createElement("tr");
      tr.className = "clickable-row";
      tr.addEventListener("click", () => navigate("#dll/" + d.stem));

      const tdName = document.createElement("td");
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "dll-btn";
      btn.textContent = d.name;
      btn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        navigate("#dll/" + d.stem);
      });
      tdName.appendChild(btn);
      tr.appendChild(tdName);

      const tdCat = document.createElement("td");
      tdCat.textContent = d.category;
      tr.appendChild(tdCat);

      const tdTot = document.createElement("td");
      tdTot.className = "num";
      tdTot.textContent = String(d.counts.total);
      tr.appendChild(tdTot);

      const tdBar = document.createElement("td");
      tdBar.appendChild(makeStackBar(d.counts));
      tr.appendChild(tdBar);

      for (const val of [d.counts.full, d.counts.partial, d.counts.stub]) {
        const td = document.createElement("td");
        td.className = "num";
        td.textContent = String(val);
        tr.appendChild(td);
      }

      const tdStd = document.createElement("td");
      tdStd.textContent = d.standalone ? "Yes" : "No";
      tr.appendChild(tdStd);

      const tdNotes = document.createElement("td");
      tdNotes.textContent = d.notes;
      tr.appendChild(tdNotes);

      tbody.appendChild(tr);
    }
  }

  function renderDetail() {
    const d = activeDll;
    if (!d) return;

    $("detail-title").textContent = d.name;
    $("detail-notes").textContent = d.notes;

    const links = $("detail-links");
    links.textContent = "";
    const addLink = (href, label) => {
      const a = document.createElement("a");
      a.href = href;
      a.target = "_blank";
      a.rel = "noopener noreferrer";
      a.textContent = label;
      links.appendChild(a);
    };
    addLink(DATA.repo + "/blob/main/" + d.module, d.module);
    addLink(DATA.repo + "/blob/main/docs/dlls/" + d.stem + ".md", "Markdown doc");

    const meta = $("detail-meta");
    meta.textContent = "";
    const chips = [
      d.counts.total + " exports",
      d.counts.full + " full",
      d.counts.partial + " partial",
      d.counts.stub + " stub/no-op",
      d.standalone ? "Standalone DLL" : "Embedded only",
      d.wasmOnly ? "WASM only" : "Linux / macOS / WASI",
    ];
    for (const text of chips) {
      const span = document.createElement("span");
      span.className = "meta-chip";
      span.textContent = text;
      meta.appendChild(span);
    }

    $("detail-com-callout").classList.toggle("hidden", !d.comVtables);

    const barWrap = $("detail-bar-wrap");
    barWrap.textContent = "";
    barWrap.appendChild(makeStackBar(d.counts));

    renderDetailRows();
  }

  function renderDetailRows() {
    const d = activeDll;
    if (!d) return;
    const q = ($("detail-search").value || "").trim().toLowerCase();
    const st = $("detail-status").value;
    const kind = $("detail-kind").value;

    const filtered = d.exports.filter((e) => {
      if (st !== "all" && e[2] !== st) return false;
      if (kind !== "all" && e[1] !== kind) return false;
      if (q && !e[0].toLowerCase().includes(q) && !e[5].toLowerCase().includes(q)) return false;
      return true;
    });

    $("detail-count").textContent = "Showing " + filtered.length + " of " + d.exports.length;
    const tbody = $("detail-tbody");
    tbody.textContent = "";

    for (const e of filtered) {
      const tr = document.createElement("tr");

      const tdName = document.createElement("td");
      const code = document.createElement("code");
      code.textContent = e[0];
      tdName.appendChild(code);
      tr.appendChild(tdName);

      const tdKind = document.createElement("td");
      const kSpan = document.createElement("span");
      kSpan.className = "kind-tag";
      kSpan.textContent = e[1];
      tdKind.appendChild(kSpan);
      tr.appendChild(tdKind);

      const tdStatus = document.createElement("td");
      tdStatus.appendChild(makeStatusPill(e[2]));
      tr.appendChild(tdStatus);

      tr.appendChild(makeSourceCell(e[3], e[4], e[5]));
      tbody.appendChild(tr);
    }
  }

  function renderFunctionsTable() {
    const q = ($("fn-search").value || "").trim().toLowerCase();
    const st = $("fn-status").value;
    const kind = $("fn-kind").value;

    const filtered = ALL_FUNCTIONS.filter((f) => {
      if (st !== "all" && f.status !== st) return false;
      if (kind !== "all" && f.kind !== kind) return false;
      if (!q) return true;
      return (
        f.nameLower.includes(q) ||
        f.dllLower.includes(q) ||
        f.targetLower.includes(q)
      );
    });

    const totalPages = Math.max(1, Math.ceil(filtered.length / PAGE_SIZE));
    if (fnPage > totalPages) fnPage = totalPages;
    const start = (fnPage - 1) * PAGE_SIZE;
    const slice = filtered.slice(start, start + PAGE_SIZE);

    $("fn-count").textContent =
      filtered.length.toLocaleString() +
      " matches" +
      (filtered.length > PAGE_SIZE ? " (page " + fnPage + " of " + totalPages + ")" : "");
    setStatus("Showing " + filtered.length.toLocaleString() + " matching Win32 exports");

    const tbody = $("fn-tbody");
    tbody.textContent = "";

    for (const f of slice) {
      const tr = document.createElement("tr");

      const tdDll = document.createElement("td");
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "dll-btn";
      btn.textContent = f.dllName;
      btn.addEventListener("click", () => navigate("#dll/" + f.dllStem));
      tdDll.appendChild(btn);
      tr.appendChild(tdDll);

      const tdName = document.createElement("td");
      const code = document.createElement("code");
      code.textContent = f.name;
      tdName.appendChild(code);
      tr.appendChild(tdName);

      const tdKind = document.createElement("td");
      const kSpan = document.createElement("span");
      kSpan.className = "kind-tag";
      kSpan.textContent = f.kind;
      tdKind.appendChild(kSpan);
      tr.appendChild(tdKind);

      const tdStatus = document.createElement("td");
      tdStatus.appendChild(makeStatusPill(f.status));
      tr.appendChild(tdStatus);

      tr.appendChild(makeSourceCell(f.file, f.line, f.target));
      tbody.appendChild(tr);
    }

    const pager = $("fn-pagination");
    pager.textContent = "";
    if (totalPages > 1) {
      const prev = document.createElement("button");
      prev.type = "button";
      prev.className = "win2k-btn";
      prev.textContent = "< Previous";
      prev.disabled = fnPage <= 1;
      prev.addEventListener("click", () => {
        fnPage -= 1;
        renderFunctionsTable();
        window.scrollTo({ top: 0, behavior: "smooth" });
      });

      const info = document.createElement("span");
      info.className = "result-count";
      info.textContent = "Page " + fnPage + " / " + totalPages;

      const next = document.createElement("button");
      next.type = "button";
      next.className = "win2k-btn";
      next.textContent = "Next >";
      next.disabled = fnPage >= totalPages;
      next.addEventListener("click", () => {
        fnPage += 1;
        renderFunctionsTable();
        window.scrollTo({ top: 0, behavior: "smooth" });
      });

      pager.appendChild(prev);
      pager.appendChild(info);
      pager.appendChild(next);
    }
  }

  function bindEvents() {
    document.querySelectorAll(".win2k-tab").forEach((btn) => {
      btn.addEventListener("click", () => navigate("#" + btn.dataset.view));
    });

    $("back-to-overview").addEventListener("click", () => navigate("#overview"));
    $("dll-sort").addEventListener("change", renderOverviewTable);

    $("clear-search").addEventListener("click", () => {
      $("global-search").value = "";
      $("fn-search").value = "";
      fnPage = 1;
      syncFromHash();
    });

    $("global-search").addEventListener("input", () => {
      const q = $("global-search").value.trim();
      const currentHash = window.location.hash || "#overview";
      if (q.length >= 2 && currentHash !== "#functions") {
        const matchesDll = DATA.dlls.some((d) => d.name.toLowerCase().includes(q.toLowerCase()));
        if (!matchesDll) {
          $("fn-search").value = q;
          fnPage = 1;
          navigate("#functions");
          return;
        }
      }
      if (currentHash === "#functions") {
        $("fn-search").value = q;
        fnPage = 1;
        renderFunctionsTable();
      } else {
        renderOverviewTable();
      }
    });

    $("detail-search").addEventListener("input", renderDetailRows);
    $("detail-status").addEventListener("change", renderDetailRows);
    $("detail-kind").addEventListener("change", renderDetailRows);

    $("fn-search").addEventListener("input", () => {
      fnPage = 1;
      renderFunctionsTable();
    });
    $("fn-status").addEventListener("change", () => {
      fnPage = 1;
      renderFunctionsTable();
    });
    $("fn-kind").addEventListener("change", () => {
      fnPage = 1;
      renderFunctionsTable();
    });

    window.addEventListener("hashchange", syncFromHash);

    document.addEventListener("keydown", (ev) => {
      if (ev.key === "/" && document.activeElement.tagName !== "INPUT" && document.activeElement.tagName !== "SELECT") {
        ev.preventDefault();
        $("global-search").focus();
      }
      if (ev.key === "Escape" && document.activeElement === $("global-search")) {
        $("global-search").value = "";
        $("global-search").blur();
        renderOverviewTable();
      }
    });

    bindDemoControls();
  }

  function appendConsole(text, cls) {
    const el = $("demo-console");
    if (!el) return;
    if (cls) {
      const span = document.createElement("span");
      span.className = cls;
      span.textContent = text;
      el.appendChild(span);
    } else {
      el.appendChild(document.createTextNode(text));
    }
    el.scrollTop = el.scrollHeight;
  }

  function updateInputBadge() {
    const badge = $("demo-input-badge");
    const reloadBtn = $("demo-enable-input");
    if (!badge || !reloadBtn) return;
    if (typeof SharedArrayBuffer !== "undefined" && window.crossOriginIsolated) {
      badge.textContent = "Input Ready (SAB)";
      reloadBtn.classList.add("hidden");
    } else {
      badge.textContent = "Display Only (No SAB)";
      reloadBtn.classList.remove("hidden");
    }
  }

  async function initCrossOriginIsolation() {
    updateInputBadge();
    if (window.crossOriginIsolated) return;
    if (!("serviceWorker" in navigator)) return;
    try {
      const reg = await navigator.serviceWorker.register("./coi-sw.js");
      const tryReloadOnce = () => {
        if (window.crossOriginIsolated) return;
        if (sessionStorage.getItem("zine_coi_reloaded") === "1") return;
        sessionStorage.setItem("zine_coi_reloaded", "1");
        window.location.reload();
      };
      if (reg.active && !navigator.serviceWorker.controller) {
        tryReloadOnce();
      }
      reg.addEventListener("updatefound", () => {
        const sw = reg.installing;
        if (!sw) return;
        sw.addEventListener("statechange", () => {
          if (sw.state === "activated") {
            tryReloadOnce();
          }
        });
      });
    } catch (_err) {
      // Service workers are unavailable on file:// or restricted contexts; display still works.
    }
  }

  function pushInputEvent(kind, a, b, c) {
    if (!activeInputView) return;
    const w = Atomics.load(activeInputView, SAB_WRITE_HEAD);
    const r = Atomics.load(activeInputView, SAB_READ_HEAD);
    if (w - r >= 120) return;
    const slot = SAB_RING_BASE + (w & SAB_RING_MASK) * 4;
    activeInputView[slot] = kind;
    activeInputView[slot + 1] = a;
    activeInputView[slot + 2] = b;
    activeInputView[slot + 3] = c;
    Atomics.store(activeInputView, SAB_WRITE_HEAD, w + 1);
    Atomics.notify(activeInputView, SAB_SLEEP_LOCK, 1);
  }

  function applyCanvasScale() {
    const canvas = $("demo-canvas");
    if (!canvas) return;
    const targetW = Math.min(guestWidth * displayScale, 768);
    const ratio = guestHeight / (guestWidth || 1);
    canvas.style.width = targetW + "px";
    canvas.style.height = Math.round(targetW * ratio) + "px";
  }

  function updateGuestStats() {
    const el = $("demo-win-stats");
    if (!el) return;
    el.textContent = guestWidth + "x" + guestHeight + (lastFps > 0 ? " | " + lastFps + " FPS" : "");
  }

  function ensureAudioContext() {
    if (!audioCtx && typeof AudioContext !== "undefined") {
      audioCtx = new AudioContext();
      audioNextTime = audioCtx.currentTime;
    }
    if (audioCtx && audioCtx.state === "suspended") {
      audioCtx.resume().catch(() => {});
    }
  }

  function playPcmChunk(arrayBuffer) {
    if (!audioCtx || audioCtx.state !== "running") return;
    const ch = Math.max(1, Math.min(audioChannels, 2));
    const bps = audioBits === 8 ? 1 : 2;
    const bytes = new Uint8Array(arrayBuffer);
    const frames = Math.floor(bytes.length / (ch * bps));
    if (frames <= 0) return;

    const buf = audioCtx.createBuffer(ch, frames, audioRate || 44100);
    if (bps === 2) {
      const i16 = new Int16Array(arrayBuffer, 0, frames * ch);
      for (let c = 0; c < ch; c++) {
        const out = buf.getChannelData(c);
        for (let i = 0; i < frames; i++) {
          out[i] = i16[i * ch + c] / 32768;
        }
      }
    } else {
      for (let c = 0; c < ch; c++) {
        const out = buf.getChannelData(c);
        for (let i = 0; i < frames; i++) {
          out[i] = (bytes[i * ch + c] - 128) / 128;
        }
      }
    }

    const src = audioCtx.createBufferSource();
    src.buffer = buf;
    src.connect(audioCtx.destination);
    const now = audioCtx.currentTime;
    if (audioNextTime < now) audioNextTime = now + 0.02;
    src.start(audioNextTime);
    audioNextTime += buf.duration;
  }

  function stopDemoWorker() {
    if (activeWorker) {
      if (activeInputView) {
        Atomics.store(activeInputView, SAB_STOP_FLAG, 1);
        Atomics.notify(activeInputView, SAB_SLEEP_LOCK, 1);
      }
      activeWorker.terminate();
      activeWorker = null;
      activeInputSab = null;
      activeInputView = null;
      $("demo-stop").disabled = true;
      lastFps = 0;
      updateGuestStats();
      appendConsole("\n[Worker terminated by user]\n", "console-err");
      setStatus("WASM worker stopped");
    }
  }

  async function ensureWasmBinary() {
    if (cachedWasmBytes) return cachedWasmBytes;
    setStatus("Downloading zine.wasm32.wasm...");
    appendConsole("Loading site/zine.wasm32.wasm...\n", "console-meta");
    const resp = await fetch("site/zine.wasm32.wasm");
    if (!resp.ok) {
      throw new Error(
        "site/zine.wasm32.wasm not found (HTTP " +
          resp.status +
          "). Built automatically by GitHub Pages, or build locally with: zig build -Darch=wasm32 -Dbrowser_ui=true -Doptimize=safe"
      );
    }
    cachedWasmBytes = new Uint8Array(await resp.arrayBuffer());
    appendConsole("Loaded zine.wasm32.wasm (" + (cachedWasmBytes.length / 1048576).toFixed(2) + " MiB).\n", "console-meta");
    return cachedWasmBytes;
  }

  async function ensureSiteAsset(path, cacheTarget) {
    if (cacheTarget === "demo" && cachedDemoExe) return cachedDemoExe;
    if (cacheTarget === "gbemu" && cachedGbEmuExe) return cachedGbEmuExe;
    if (cachedRoms.has(path)) return cachedRoms.get(path);
    const resp = await fetch(path);
    if (!resp.ok) {
      throw new Error(path + " not found (HTTP " + resp.status + "). Built automatically by GitHub Pages workflow.");
    }
    const bytes = new Uint8Array(await resp.arrayBuffer());
    if (cacheTarget === "demo") cachedDemoExe = bytes;
    else if (cacheTarget === "gbemu") cachedGbEmuExe = bytes;
    else cachedRoms.set(path, bytes);
    return bytes;
  }

  async function runWasmCommand(args, vfsFiles, focusCanvas) {
    stopDemoWorker();
    ensureAudioContext();
    const cons = $("demo-console");
    cons.textContent = "";
    appendConsole("C:\\> " + args.join(" ") + "\n", "console-meta");
    try {
      const wasmBytes = await ensureWasmBinary();
      const env = { PATH: "/drive_c", ZINE_LOG_LEVEL: "warn" };
      if ($("demo-trace").checked) {
        env.ZINE_TRACE = "1";
      }
      setStatus("Running " + args.join(" ") + " in WebAssembly...");
      const worker = new Worker("site/wasi_worker.js");
      activeWorker = worker;
      $("demo-stop").disabled = false;

      activeInputSab = null;
      activeInputView = null;
      if (typeof SharedArrayBuffer !== "undefined" && window.crossOriginIsolated) {
        activeInputSab = new SharedArrayBuffer(4096);
        activeInputView = new Int32Array(activeInputSab);
      }

      const canvas = $("demo-canvas");
      const ctx = canvas ? canvas.getContext("2d") : null;
      fpsCount = 0;
      fpsStamp = performance.now();
      lastFps = 0;
      updateGuestStats();

      worker.onmessage = (ev) => {
        const msg = ev.data;
        if (msg.type === "output") {
          appendConsole(msg.text, msg.stream === "stderr" ? "console-err" : null);
        } else if (msg.type === "resolution") {
          guestWidth = msg.w || 160;
          guestHeight = msg.h || 144;
          if (canvas) {
            canvas.width = guestWidth;
            canvas.height = guestHeight;
            applyCanvasScale();
          }
          updateGuestStats();
        } else if (msg.type === "title") {
          const titleEl = $("demo-win-title");
          if (titleEl) titleEl.textContent = msg.title || "Win32 Guest";
        } else if (msg.type === "frame") {
          if (ctx && canvas) {
            if (canvas.width !== msg.w || canvas.height !== msg.h) {
              guestWidth = msg.w;
              guestHeight = msg.h;
              canvas.width = msg.w;
              canvas.height = msg.h;
              applyCanvasScale();
            }
            const imgData = new ImageData(new Uint8ClampedArray(msg.buffer), msg.w, msg.h);
            ctx.putImageData(imgData, 0, 0);
          }
          fpsCount++;
          const now = performance.now();
          if (now - fpsStamp >= 1000) {
            lastFps = Math.round((fpsCount * 1000) / (now - fpsStamp));
            fpsCount = 0;
            fpsStamp = now;
            updateGuestStats();
          }
        } else if (msg.type === "audioFormat") {
          audioRate = msg.rate || 44100;
          audioChannels = msg.channels || 2;
          audioBits = msg.bits || 16;
        } else if (msg.type === "audio") {
          playPcmChunk(msg.buffer);
        } else if (msg.type === "done") {
          appendConsole("\n[Process exited with status " + msg.exitCode + " in " + msg.elapsedMs + " ms]\n", "console-meta");
          setStatus("WASM run finished (exit " + msg.exitCode + ", " + msg.elapsedMs + " ms)");
          worker.terminate();
          if (activeWorker === worker) {
            activeWorker = null;
            activeInputSab = null;
            activeInputView = null;
          }
          $("demo-stop").disabled = true;
        } else if (msg.type === "error") {
          appendConsole("\n[WASM runtime error: " + msg.message + "]\n", "console-err");
          setStatus("WASM error: " + msg.message);
          worker.terminate();
          if (activeWorker === worker) {
            activeWorker = null;
            activeInputSab = null;
            activeInputView = null;
          }
          $("demo-stop").disabled = true;
        }
      };

      worker.onerror = (ev) => {
        appendConsole("\n[Worker error: " + ev.message + "]\n", "console-err");
        setStatus("Worker error");
        worker.terminate();
        if (activeWorker === worker) {
          activeWorker = null;
          activeInputSab = null;
          activeInputView = null;
        }
        $("demo-stop").disabled = true;
      };

      worker.postMessage({ wasmBytes, args, env, files: vfsFiles, inputSab: activeInputSab });
      if (focusCanvas && canvas) {
        canvas.focus();
      }
    } catch (err) {
      appendConsole("[Error] " + (err && err.message ? err.message : String(err)) + "\n", "console-err");
      setStatus("Demo error");
    }
  }

  function mapKeyToVk(ev) {
    const code = ev.code || "";
    if (code === "ArrowLeft") return 0x25;
    if (code === "ArrowUp") return 0x26;
    if (code === "ArrowRight") return 0x27;
    if (code === "ArrowDown") return 0x28;
    if (code === "Enter" || code === "NumpadEnter") return 0x0D;
    if (code === "ShiftLeft" || code === "ShiftRight") return 0x10;
    if (code === "Space") return 0x20;
    if (code === "Backspace") return 0x08;
    if (code === "Tab") return 0x09;
    if (code === "Escape") return 0x1B;
    if (code.startsWith("Key") && code.length === 4) {
      return code.charCodeAt(3);
    }
    if (code.startsWith("Digit") && code.length === 6) {
      return code.charCodeAt(5);
    }
    return ev.keyCode || 0;
  }

  function renderUserFileList() {
    const el = $("demo-file-list");
    if (userVfsFiles.size === 0) {
      el.textContent = "No custom files loaded in virtual /drive_c/.";
      $("demo-run-custom").disabled = true;
      $("demo-run-custom-rom").disabled = true;
      return;
    }
    const names = Array.from(userVfsFiles.keys()).sort();
    const parts = ["Loaded in virtual /drive_c/: " + names.join(", ")];
    if (selectedCustomExe) parts.push("Target .exe: " + selectedCustomExe);
    if (selectedCustomRom) parts.push("Target .gb: " + selectedCustomRom);
    el.textContent = parts.join("  |  ");
    $("demo-run-custom").disabled = !selectedCustomExe;
    $("demo-run-custom-rom").disabled = !selectedCustomRom;
  }

  async function launchBuiltinRom(romUrl, vfsRomName, label) {
    try {
      const [emuBytes, romBytes] = await Promise.all([
        ensureSiteAsset("site/gbemu.exe", "gbemu"),
        ensureSiteAsset(romUrl, null),
      ]);
      const titleEl = $("demo-win-title");
      if (titleEl) titleEl.textContent = "Starting " + label + "...";
      await runWasmCommand(
        ["zine", "/drive_c/gbemu.exe", "C:\\" + vfsRomName],
        {
          "/drive_c/gbemu.exe": emuBytes,
          ["/drive_c/" + vfsRomName]: romBytes,
        },
        true
      );
    } catch (err) {
      $("demo-console").textContent = "";
      appendConsole("[Error] " + err.message + "\n", "console-err");
    }
  }

  function bindDemoControls() {
    initCrossOriginIsolation();

    $("demo-run-2048").addEventListener("click", () => {
      launchBuiltinRom("site/2048.gb", "2048.gb", "2048 (Game Boy)");
    });

    $("demo-run-tobu").addEventListener("click", () => {
      launchBuiltinRom("site/tobu.gb", "tobu.gb", "Tobu Tobu Girl (Game Boy)");
    });

    $("demo-run-pe").addEventListener("click", async () => {
      try {
        const exeBytes = await ensureSiteAsset("site/demo.exe", "demo");
        await runWasmCommand(["zine", "/drive_c/demo.exe"], { "/drive_c/demo.exe": exeBytes }, false);
      } catch (err) {
        $("demo-console").textContent = "";
        appendConsole("[Error] " + err.message + "\n", "console-err");
      }
    });

    $("demo-run-version").addEventListener("click", () => {
      runWasmCommand(["zine", "--version"], {}, false);
    });

    $("demo-stop").addEventListener("click", stopDemoWorker);

    $("demo-enable-input").addEventListener("click", () => {
      sessionStorage.removeItem("zine_coi_reloaded");
      window.location.reload();
    });

    document.querySelectorAll(".demo-scale-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        displayScale = Number(btn.dataset.scale) || 3;
        document.querySelectorAll(".demo-scale-btn").forEach((b) => {
          b.setAttribute("aria-pressed", b === btn ? "true" : "false");
        });
        applyCanvasScale();
      });
    });

    const canvas = $("demo-canvas");
    if (canvas) {
      const handleKey = (isDown) => (ev) => {
        if (!activeWorker) return;
        const activeTag = document.activeElement ? document.activeElement.tagName : "";
        if (activeTag === "INPUT" || activeTag === "SELECT" || activeTag === "TEXTAREA") return;
        if ($("view-demo").classList.contains("hidden")) return;
        const vk = mapKeyToVk(ev);
        if (!vk) return;
        if ([0x25, 0x26, 0x27, 0x28, 0x20, 0x09].includes(vk)) {
          ev.preventDefault();
        }
        pushInputEvent(EVENT_KEY, vk, isDown ? 1 : 0, 0);
      };
      window.addEventListener("keydown", handleKey(true));
      window.addEventListener("keyup", handleKey(false));

      const mapMouse = (ev) => {
        const rect = canvas.getBoundingClientRect();
        const x = Math.max(0, Math.min(guestWidth - 1, Math.floor(((ev.clientX - rect.left) / (rect.width || 1)) * guestWidth)));
        const y = Math.max(0, Math.min(guestHeight - 1, Math.floor(((ev.clientY - rect.top) / (rect.height || 1)) * guestHeight)));
        return [x, y];
      };
      canvas.addEventListener("mousemove", (ev) => {
        if (!activeWorker) return;
        const [x, y] = mapMouse(ev);
        pushInputEvent(EVENT_MOUSE, 0x0200, x, y);
      });
      canvas.addEventListener("mousedown", (ev) => {
        canvas.focus();
        if (!activeWorker) return;
        const [x, y] = mapMouse(ev);
        const msg = ev.button === 2 ? 0x0204 : 0x0201;
        pushInputEvent(EVENT_MOUSE, msg, x, y);
      });
      canvas.addEventListener("mouseup", (ev) => {
        if (!activeWorker) return;
        const [x, y] = mapMouse(ev);
        const msg = ev.button === 2 ? 0x0205 : 0x0202;
        pushInputEvent(EVENT_MOUSE, msg, x, y);
      });
      canvas.addEventListener("contextmenu", (ev) => ev.preventDefault());
    }

    document.querySelectorAll(".pad-btn").forEach((btn) => {
      const vk = Number(btn.dataset.vk) || 0;
      const press = (ev) => {
        ev.preventDefault();
        btn.setAttribute("aria-pressed", "true");
        pushInputEvent(EVENT_KEY, vk, 1, 0);
      };
      const release = (ev) => {
        ev.preventDefault();
        btn.setAttribute("aria-pressed", "false");
        pushInputEvent(EVENT_KEY, vk, 0, 0);
      };
      btn.addEventListener("pointerdown", press);
      btn.addEventListener("pointerup", release);
      btn.addEventListener("pointerleave", release);
      btn.addEventListener("pointercancel", release);
    });

    $("demo-file-input").addEventListener("change", async (ev) => {
      const files = Array.from(ev.target.files || []);
      for (const f of files) {
        const buf = new Uint8Array(await f.arrayBuffer());
        const vpath = "/drive_c/" + f.name;
        userVfsFiles.set(vpath, buf);
        const lower = f.name.toLowerCase();
        if (lower.endsWith(".exe")) {
          selectedCustomExe = vpath;
        } else if (lower.endsWith(".gb") || lower.endsWith(".gbc")) {
          selectedCustomRom = vpath;
        }
      }
      ev.target.value = "";
      renderUserFileList();
    });

    $("demo-clear-files").addEventListener("click", () => {
      userVfsFiles.clear();
      selectedCustomExe = null;
      selectedCustomRom = null;
      renderUserFileList();
    });

    $("demo-run-custom").addEventListener("click", () => {
      if (!selectedCustomExe) return;
      const extraRaw = ($("demo-args").value || "").trim();
      const extra = extraRaw ? extraRaw.split(/\s+/) : [];
      const filesObj = {};
      for (const [k, v] of userVfsFiles.entries()) {
        filesObj[k] = v;
      }
      runWasmCommand(["zine", selectedCustomExe, ...extra], filesObj, true);
    });

    $("demo-run-custom-rom").addEventListener("click", async () => {
      if (!selectedCustomRom) return;
      try {
        const emuBytes = await ensureSiteAsset("site/gbemu.exe", "gbemu");
        const romName = selectedCustomRom.replace(/^\/drive_c\//, "");
        const filesObj = { "/drive_c/gbemu.exe": emuBytes };
        for (const [k, v] of userVfsFiles.entries()) {
          filesObj[k] = v;
        }
        await runWasmCommand(["zine", "/drive_c/gbemu.exe", "C:\\" + romName], filesObj, true);
      } catch (err) {
        $("demo-console").textContent = "";
        appendConsole("[Error] " + err.message + "\n", "console-err");
      }
    });
  }

  async function boot() {
    try {
      const resp = await fetch("site/data.json");
      if (!resp.ok) throw new Error("HTTP " + resp.status);
      DATA = await resp.json();
    } catch (err) {
      setStatus("Error loading site/data.json: " + err.message);
      return;
    }

    ALL_FUNCTIONS = [];
    for (const d of DATA.dlls) {
      for (const e of d.exports) {
        ALL_FUNCTIONS.push({
          dllStem: d.stem,
          dllName: d.name,
          dllLower: d.name.toLowerCase(),
          name: e[0],
          nameLower: e[0].toLowerCase(),
          kind: e[1],
          status: e[2],
          file: e[3],
          line: e[4],
          target: e[5],
          targetLower: e[5].toLowerCase(),
        });
      }
    }

    renderKpis();
    renderCategoryFilters();
    bindEvents();
    syncFromHash();
  }

  boot();
})();
