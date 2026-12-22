/*
 * Minimal cross-origin isolation service worker for GitHub Pages.
 * Injects COOP/COEP headers on same-origin responses so SharedArrayBuffer
 * (live keyboard/mouse input + Atomics.wait frame pacing) works without
 * server-side header configuration.
 */

self.addEventListener("install", () => {
  self.skipWaiting();
});

self.addEventListener("activate", (event) => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.cache === "only-if-cached" && req.mode !== "same-origin") {
    return;
  }
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) {
    return;
  }

  event.respondWith(
    fetch(req)
      .then((resp) => {
        if (resp.status === 0) return resp;
        const headers = new Headers(resp.headers);
        headers.set("Cross-Origin-Embedder-Policy", "require-corp");
        headers.set("Cross-Origin-Opener-Policy", "same-origin");
        return new Response(resp.body, {
          status: resp.status,
          statusText: resp.statusText,
          headers,
        });
      })
      .catch((err) => {
        throw err;
      })
  );
});
