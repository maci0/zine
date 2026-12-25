//! Shared manifest for build-time asset digests and compression and server
//! routing. Every embedded or document-referenced asset has a route.
//!
//! List dependencies first: the build rewrites references using earlier
//! assets' digests. The document comes last because it references the script.
//!
//! `precompress` enables gzip for the document, styles, scripts, and favicon,
//! which every visit transfers before paint or script execution or fetches by
//! URL. Favicon sizes are 961 B raw, 457 B gzip from source, and ~270 B gzip
//! embedded after stripping. The already-compressed `assets/og.png` relies
//! on palette encoding for savings.
//!
//! Paint icons are a few hundred bytes each and inlined in
//! the document or script. This adds ~2.5 KiB compressed on the critical
//! path and removes one request per icon on both first and later paints.
//! The URL-fetched favicon is listed and served under its document-supplied
//! digest, so repeat visits skip revalidation. Crawlers that skip the
//! document can still fetch `/assets/favicon.svg` with revalidation.
//! The 1200x630 social card uses the same digested route via `og:image`,
//! giving link-preview crawlers the full card instead of the 16px favicon.
//!
//! `/win2kcss/...` routes referenced by `index.html` and `app.js` will be
//! mounted from the `win2kcss` package's `win2kcss.zig` once its release tag
//! is pinned in `build.zig.zon`.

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
