//! The web UI assets the build embeds, and what the server does with each.
//!
//! One list, read by the build (which digests and compresses the bytes) and by
//! the server (which routes a digested URL back to them), so an asset cannot
//! be embedded without being served, or named by the document without a route
//! to it.
//!
//! The order is the order the bytes are produced in, and it is a dependency
//! order: the script and the document name the assets above them by digest, so
//! each asset's bytes are rewritten with the digests of the ones already
//! listed. The document is last because it names the script.
//!
//! `precompress` marks the assets worth a gzip variant. The document,
//! stylesheet, scripts and favicon qualify: they are the bytes every visit
//! transfers before it can paint or run, or that the browser requests by
//! URL on every visit (raw favicon 961 B, source gzip 457 B, embedded
//! stripped ~270 B gzip). The already-compressed social card (`assets/og.png`) does
//! not: gzipping a PNG buys nothing, and its palette encoding is the size
//! win. The icons under `assets/` that paint draws
//! are not listed: each is a few hundred bytes and is inlined as a `data:`
//! URI in the document or script that draws it, so a first paint needs no
//! icon request and a later one needs none either. Inlining costs about
//! 2.5 KiB more compressed on the critical path and removes a request per
//! icon. The favicon is the exception: the browser fetches it by URL and
//! link-preview crawlers need a fetchable image, so it is listed here and
//! served from the build like the document it names, under a digested URL
//! the document carries, so a repeat visit never revalidates a byte that
//! cannot change under that name. The plain `/assets/favicon.svg` name
//! keeps working for crawlers that do not read the document, revalidating
//! as before. The social card (`assets/og.png`, 1200x630) rides the same
//! digested route: the document names it in `og:image`, and crawlers that
//! resolve it get the card at preview size instead of the 16px favicon.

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
    // precompressed at build time and served directly when negotiated, it
    // costs a budget slot the total already absorbs. Served stripped it
    // is ~0.5 KiB, and gzip saves about 200 bytes of it per first visit.
    .{ .path = "watchdog.js", .precompress = true, .digested_url = true },
    // dialogs.js is the common-dialog builders app.js loads on first use.
    // Precompressed like the other scripts: the visit that opens a dialog
    // pays its gzip bytes once, and the digested URL makes every later
    // dialog open a cache hit. Listed before app.js because app.js names
    // the bare `/dialogs.js` route it loads, and a reference is only
    // rewritten with the digests of assets already listed.
    .{ .path = "dialogs.js", .precompress = true, .digested_url = true },
    // dialogs.css is the common-dialog rules app.js loads with dialogs.js
    // on first use (see queueDialogMessage there). Precompressed and
    // digested like the stylesheet it split from: the first dialog paints
    // styled from an immutable cache entry, later opens fetch nothing.
    // Listed before app.js for the same rewrite reason as dialogs.js.
    .{ .path = "dialogs.css", .precompress = true, .digested_url = true },
    // controls.css is the guest-control rules win2k.css used to carry
    // render-blocking. Nothing on the first paint uses them; app.js
    // appends the sheet on the first custom_dialog / show_controls /
    // add_control message and waits for it before building the controls.
    // Precompressed and digested like dialogs.css. Listed before app.js
    // for the same rewrite reason.
    .{ .path = "controls.css", .precompress = true, .digested_url = true },
    .{ .path = "app.js", .precompress = true, .digested_url = true },
    .{ .path = "win2k.css", .precompress = true, .digested_url = true },
    .{ .path = "van.min.js", .precompress = true, .digested_url = true },
    // The SVG favicon gzip-saves about half its 961 bytes; crawlers sending
    // Accept-Encoding: gzip get the variant, identity clients the source.
    // Its XML comment is stripped at embed time like the document's
    // (961 B -> 457 B gzip source, ~270 B gzip stripped).
    .{ .path = "assets/favicon.svg", .precompress = true, .digested_url = true },
    // og.png stays identity: it is already-compressed image data, and the
    // negotiation keys the variant by content digest, so gzipping it here
    // would double-compress. Its palette encoding is the size win.
    .{ .path = "assets/og.png", .precompress = false, .digested_url = true },
    .{ .path = "index.html", .precompress = true, .digested_url = false },
};

/// The document the server serves: the build's, with every digested asset it
/// names rewritten to its content-addressed URL. It has no digested URL of its
/// own, so it is served under this name rather than under `path`.
pub const document_option = "index_html";
