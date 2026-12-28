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
    // Precompressed and digested; listed before app.js so app.js rewrites its
    // `/dialogs.js`, `/extras.js`, `/dialogs.css`, and `/controls.css` references to digested URLs.
    .{ .path = "watchdog.js", .precompress = true, .digested_url = true },
    .{ .path = "dialogs.js", .precompress = true, .digested_url = true },
    .{ .path = "extras.js", .precompress = true, .digested_url = true },
    .{ .path = "dialogs.css", .precompress = true, .digested_url = true },
    .{ .path = "controls.css", .precompress = true, .digested_url = true },
    .{ .path = "app.js", .precompress = true, .digested_url = true },
    .{ .path = "win2k.css", .precompress = true, .digested_url = true },
    .{ .path = "van.min.js", .precompress = true, .digested_url = true },
    .{ .path = "assets/favicon.svg", .precompress = true, .digested_url = true },
    // Already palette-compressed PNG; skip gzip to avoid double-compression.
    .{ .path = "assets/og.png", .precompress = false, .digested_url = true },
    .{ .path = "index.html", .precompress = true, .digested_url = false },
};
