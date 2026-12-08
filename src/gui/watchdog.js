'use strict';
// Chunk-failure watchdog. app.js registers error handlers for the van and
// app script elements, but that registration itself only runs when app.js
// loads: if the app chunk fails, the handler that would say so never
// attaches and the page sits on "Zine is connecting..." forever. This
// script is deferred first, so it runs before both chunks whatever happens
// to them, and reports a missing chunk (or one that loads but never starts
// the UI) in the status line instead. app.js sets __zineAppReady once its
// handlers are attached, which disarms the timer. Served under
// script-src 'self', so the watchdog is a file, not an inline block.
window.__zineAppReady = false;
function zineChunkFailed() {
    if (window.__zineAppReady) return;
    const status = document.getElementById('status');
    if (!status) return;
    status.textContent = 'Failed to load the Zine interface. Reload the page to try again.';
    status.classList.add('error');
    status.style.display = 'block';
}
for (const id of ['asset-van', 'asset-app']) {
    const el = document.getElementById(id);
    if (el) el.addEventListener('error', zineChunkFailed);
}
// A chunk that neither errors nor runs (a server that accepts the request
// and never answers) blocks DOMContentLoaded behind the deferred scripts,
// so this timer is the only thing that can still fire.
setTimeout(zineChunkFailed, 15000);
