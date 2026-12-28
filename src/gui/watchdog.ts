// Reports UI load failures before app.js starts (deferred ahead of van.min.js/app.js;
// separate file because CSP forbids inline scripts). Cleared once app.js sets __zineAppReady.
window.__zineAppReady = false;
function zineChunkFailed() {
  if (window.__zineAppReady) return;
  const part = (id: string): any => document.getElementById(id);
  part("status-box").className = "win2k-window error";
  part("status-icon").src =
    "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32' shape-rendering='crispEdges'%3E%3Cpath d='M10 1h12l9 9v12l-9 9H10l-9-9V10z'/%3E%3Cpath fill='%23d02010' d='M10 2h12l8 8v11l-8 9H10l-8-9V10z'/%3E%3Cpath stroke='%23fff' stroke-width='4' d='m10 10 12 12m0-12L10 22'/%3E%3C/svg%3E";
  part("status-button").textContent = "Reload";
  part("status-button").onclick = () => location.reload();
  part("status").textContent = "Zine could not load its interface.\nReload the page to try again.";
}
for (const id of ["asset-van", "asset-app"]) {
  document.getElementById(id)?.addEventListener("error", zineChunkFailed);
}
// A server that takes the request and never answers causes no error event.
setTimeout(zineChunkFailed, 15000);
