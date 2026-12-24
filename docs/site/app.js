(function () {
  "use strict";

  const PAGE_SIZE = 100;
  let DATA = null;
  let ALL_FUNCTIONS = [];
  let activeCategory = "All";
  let activeDll = null;
  let fnPage = 1;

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

  function makeElement(tag, className, text) {
    const el = document.createElement(tag);
    if (className) el.className = className;
    el.textContent = text;
    return el;
  }

  function makeButton(className, text, onClick) {
    const btn = makeElement("button", className, text);
    btn.type = "button";
    btn.addEventListener("click", onClick);
    return btn;
  }

  function makeDllButton(name, stem) {
    return makeButton("dll-btn", name, (ev) => {
      // Overview rows navigate on click too.
      ev.stopPropagation();
      navigate("#dll/" + stem);
    });
  }

  /** Appends a table cell holding `content`, a string or an element. */
  function addCell(tr, content, className) {
    const td = makeElement("td", className, "");
    td.append(content);
    tr.appendChild(td);
  }

  function makeStatusPill(status) {
    return makeElement("span", "status-pill " + statusClass(status), status);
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
    link.appendChild(makeElement("code", "", line ? file + ":" + line : file));
    td.appendChild(link);
    if (target) {
      td.appendChild(document.createTextNode(" "));
      td.appendChild(makeElement("span", "kind-tag", "(" + target + ")"));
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
      const btn = makeButton("win2k-btn", cat, () => {
        activeCategory = cat;
        renderCategoryFilters();
        renderOverviewTable();
      });
      btn.setAttribute("aria-pressed", cat === activeCategory ? "true" : "false");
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

      addCell(tr, makeDllButton(d.name, d.stem));
      addCell(tr, d.category);
      addCell(tr, String(d.counts.total), "num");
      addCell(tr, makeStackBar(d.counts));
      for (const val of [d.counts.full, d.counts.partial, d.counts.stub]) {
        addCell(tr, String(val), "num");
      }
      addCell(tr, d.standalone ? "Yes" : "No");
      addCell(tr, d.notes);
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
      meta.appendChild(makeElement("span", "meta-chip", text));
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

      addCell(tr, makeElement("code", "", e[0]));
      addCell(tr, makeElement("span", "kind-tag", e[1]));
      addCell(tr, makeStatusPill(e[2]));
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

      addCell(tr, makeDllButton(f.dllName, f.dllStem));
      addCell(tr, makeElement("code", "", f.name));
      addCell(tr, makeElement("span", "kind-tag", f.kind));
      addCell(tr, makeStatusPill(f.status));
      tr.appendChild(makeSourceCell(f.file, f.line, f.target));
      tbody.appendChild(tr);
    }

    const pager = $("fn-pagination");
    pager.textContent = "";
    if (totalPages > 1) {
      const pageButton = (label, step, disabled) => {
        const btn = makeButton("win2k-btn", label, () => {
          fnPage += step;
          renderFunctionsTable();
          window.scrollTo({ top: 0, behavior: "smooth" });
        });
        btn.disabled = disabled;
        return btn;
      };
      pager.append(
        pageButton("< Previous", -1, fnPage <= 1),
        makeElement("span", "result-count", "Page " + fnPage + " / " + totalPages),
        pageButton("Next >", 1, fnPage >= totalPages)
      );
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

    for (const [id, event] of [["fn-search", "input"], ["fn-status", "change"], ["fn-kind", "change"]]) {
      $(id).addEventListener(event, () => {
        fnPage = 1;
        renderFunctionsTable();
      });
    }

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
