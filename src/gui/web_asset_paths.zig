//! Build-time asset manifest for digests, gzip precompression, and server routing.
//!
//! Order dependencies first so later assets rewrite earlier digested URLs; `index.html`
//! comes last. `precompress` gzips text/SVG assets on the critical path (`assets/og.png`
//! is already palette-compressed). Small paint icons are inlined (~2.5 KiB gzip) to avoid
//! per-icon requests; `/assets/favicon.svg` and the 1200x630 `og:image` use digested URLs
//! (while bare `/assets/favicon.svg` remains fetchable for crawlers). `/win2kcss/...`
//! routes come from the `win2kcss` package.

pub const Asset = struct {
    /// Path under `src/gui`, and the name the build's options module carries
    /// the bytes and the digest under.
    path: []const u8,
    /// Whether the server may offer a gzip variant, precompressed here.
    precompress: bool,
    /// Whether the document names this asset by digest. The document itself
    /// cannot: it is what names the others.
    digested_url: bool,
};

pub const assets = [_]Asset{
    // watchdog.js carries a gzip variant like the other scripts:
    // precompressed at build time and served directly when negotiated. Served
    // stripped it is ~0.5 KiB, and gzip saves about 200 bytes of it per first
    // visit.
    .{ .path = "watchdog.js", .precompress = true, .digested_url = true },
    // dialogs.js holds the common-dialog builders app.js loads on first use.
    // Precompressed like the other scripts: the visit that opens a dialog
    // pays its gzip bytes once, and the digested URL makes every later
    // dialog open a cache hit. Listed before app.js because app.js names
    // the bare `/dialogs.js` route it loads, and a reference is only
    // rewritten with the digests of assets already listed.
    .{ .path = "dialogs.js", .precompress = true, .digested_url = true },
    // dialogs.css holds the common-dialog rules app.js loads with dialogs.js on
    // first use (see queueDialogMessage there). Precompressed and digested like
    // win2k.css, so later opens fetch nothing. Listed before app.js for the
    // same rewrite reason as dialogs.js.
    .{ .path = "dialogs.css", .precompress = true, .digested_url = true },
    // controls.css holds the guest-control rules. Nothing on the first paint
    // uses them, so they stay out of the render-blocking win2k.css; app.js
    // appends the sheet on the first custom_dialog / show_controls /
    // add_control message and waits for it before building the controls.
    // Precompressed and digested like dialogs.css. Listed before app.js
    // for the same rewrite reason.
    .{ .path = "controls.css", .precompress = true, .digested_url = true },
    .{ .path = "app.js", .precompress = true, .digested_url = true },
    .{ .path = "win2k.css", .precompress = true, .digested_url = true },
    .{ .path = "van.min.js", .precompress = true, .digested_url = true },
    // Gzip takes the SVG favicon from 598 to about 319 bytes; crawlers sending
    // Accept-Encoding: gzip get the variant, identity clients the source.
    .{ .path = "assets/favicon.svg", .precompress = true, .digested_url = true },
    // og.png stays identity: it is already-compressed image data, and the
    // negotiation keys the variant by content digest, so gzipping it here
    // would double-compress. Its palette encoding is the size win.
    .{ .path = "assets/og.png", .precompress = false, .digested_url = true },
    .{ .path = "index.html", .precompress = true, .digested_url = false },
};
