'use strict';
const gid = (id) => document.getElementById(id);
// A failed chunk must say so instead of leaving a blank window: if van.min.js
// fails, this script never runs and the handler below it never attaches, so
// register for both scripts before anything dereferences `van`. The status
// line is in the document, so it is reachable here; `statusEl` is not yet.
// watchdog.js, deferred ahead of this script, covers the case where this
// script itself is the one that fails to load.
for (const id of ['asset-van', 'asset-app']) {
    const el = gid(id);
    if (el) el.addEventListener('error', () => {
        const status = gid('status');
        if (status) {
            status.textContent = 'Failed to load ' + el.dataset.name + '. Reload the page to try again.';
            status.classList.add('error');
            status.style.display = 'block';
        }
    });
}
const {div, span, button, input, select, option, label, fieldset, legend,
       p, u, textarea, img} = van.tags;
// Disarm the watchdog now that this script's own chunk handlers are
// attached and `van` is live; a missing watchdog.js (the test harness
// loads van/app directly) leaves the flag unset, harmlessly.
window.__zineAppReady = true;
const canvas = gid('screen');
const ctx = canvas.getContext('2d');
const statusEl = gid('status');
const menuBar = gid('menu-bar');
const dialogOverlay = gid('dialog-overlay');
const mainWindow = gid('main-window');
// Chrome wiring lives here, not in inline handlers, so CSP can drop unsafe-inline.
gid('minimize-button').addEventListener('click', () => minimizeWindow());
gid('maximize-button').addEventListener('click', () => maximizeWindow());
gid('close-button').addEventListener('click', () => closeWindow());
gid('dialog-close-button').addEventListener('click', () => dismissDialog());
gid('tray-volume').addEventListener('click', (e) => toggleVolumePopup(e));
gid('volume-slider').addEventListener('input', (e) => onVolumeSliderChange(e.target.value));
gid('volume-mute').addEventListener('change', (e) => onMuteToggle(e.target.checked));
// The host status line has no window of its own, so a message that only
// matters for a moment goes away on a timer. That timer must not outlive its
// own text: a disconnect or a load failure replaces the message, and a
// pending timer would take the newer message down with the old one.
let statusHideTimer = null;
function setStatus(text, isError, autoHideMs) {
    if (statusHideTimer !== null) { clearTimeout(statusHideTimer); statusHideTimer = null; }
    statusEl.textContent = text;
    statusEl.style.display = 'block';
    statusEl.classList.toggle('error', !!isError);
    if (autoHideMs) {
        statusHideTimer = setTimeout(() => {
            statusHideTimer = null;
            if (statusEl.textContent === text) statusEl.style.display = 'none';
        }, autoHideMs);
    }
}
// Canvas input while disconnected used to vanish with no word: the guards
// below dropped the stroke before it could say why nothing happened. One
// shared notice, throttled the way the launch notice is, so a drag does not
// rewrite the status line per event.
let lastDisconnectedNotice = 0;
function noteDisconnected(action) {
    // Elapsed-time throttle: performance.now() is monotonic, so a wall-clock
    // step (NTP, manual change, DST handled by the OS) cannot make the
    // interval negative (notice suppressed forever) or huge (suppression lapses).
    const now = performance.now();
    if (now - lastDisconnectedNotice < 2000) return;
    lastDisconnectedNotice = now;
    reportDisconnected(action);
}
// A failed send while a modal dialog is up must be announced inside the
// dialog: the host status line sits in the inert background, so a message
// written only there never reaches a screen reader and is hidden behind
// the dialog for sighted users too (WCAG 4.1.3). The in-dialog alert is
// created empty by showDialog, so setting its text here is a live-region
// change that announces without moving focus off the control that failed.
function reportDisconnected(action) {
    const text = 'Not connected. ' + action;
    if (dialogOverlay.style.display !== 'none' &&
        dialogOverlay.contains(document.activeElement)) {
        const alertEl = dialogOverlay.querySelector('[data-host-alert]');
        if (alertEl) {
            alertEl.textContent = text;
            alertEl.style.display = 'block';
            return;
        }
    }
    setStatus(text, true);
}
function clearStatus() {
    if (statusHideTimer !== null) { clearTimeout(statusHideTimer); statusHideTimer = null; }
    statusEl.style.display = 'none';
    statusEl.classList.remove('error');
}
let ws;
let currentRenderWidth = 1;
let currentRenderHeight = 1;
// One frame buffer, reused across messages and rebuilt when the guest
// changes the resolution.
let frameImage = null;
// The host pushes a frame per emulated frame, faster than the display paints,
// so only the newest is blitted, once per animation frame. The view aliases
// the socket buffer, which the next message reuses, so that frame is copied
// out of it and one already waiting is overwritten in place.
let framePending = null;
let framePaintQueued = false;
// Host byte order, probed once: the word-wise BGRA->RGBA swap below
// reads byte 0 as the low lane, which holds only on little-endian.
const littleEndian = new Uint8Array(new Uint32Array([1]).buffer)[0] === 1;
function queueFrame(bytes) {
    // Copy into the reusable ImageData, not a fresh slice: the old path
    // copied every frame twice (socket buffer -> slice, slice -> ImageData)
    // and allocated a full-resolution buffer per frame. Writing straight
    // into frameImage.data is one copy, and the stale-frame check below
    // still drops a frame queued for the old resolution (the ImageData is
    // rebuilt on resolution change and its length no longer matches).
    if (!frameImage || frameImage.width !== currentRenderWidth || frameImage.height !== currentRenderHeight) {
        frameImage = new ImageData(currentRenderWidth, currentRenderHeight);
    }
    if (bytes.length !== frameImage.data.length) return;
    frameImage.data.set(bytes);
    framePending = frameImage;
    if (framePaintQueued) return;
    framePaintQueued = true;
    requestAnimationFrame(() => {
        framePaintQueued = false;
        const pending = framePending;
        framePending = null;
        if (!pending || pending.length !== currentRenderWidth * currentRenderHeight * 4) return;
        // Host framebuffer is BGRA; ImageData is RGBA. Swap R/B in place
        // on the one frame being painted, so guest red draws red
        // (matching the FLTK path swap). A frame that replaces a queued
        // one before the paint never pays the swap: the host pushes per
        // emulated frame, faster than the display, so swapping at copy
        // time in onmessage burned a full-resolution pass on frames
        // nobody saw and blocked input handling behind it. Word-wise
        // on little-endian hosts (every supported browser target:
        // x86/x86_64/arm64/wasm are LE) -- one 32-bit load/store per
        // pixel, alpha preserved -- with the byte loop as the
        // big-endian fallback, where the word lanes run the other way.
        // Safe to redo in place because the next frame overwrites every
        // pixel via data.set above before it is swapped: a second swap
        // of the same bytes would restore BGRA, but no path paints a
        // frame twice without a fresh copy in between.
        if (littleEndian) {
            const words = new Uint32Array(pending.data.buffer, pending.data.byteOffset, pending.data.length >> 2);
            for (let i = 0; i < words.length; i++) {
                const v = words[i];
                words[i] = ((v >> 16) & 0xff) | ((v & 0xff) << 16) | (v & 0xff00ff00);
            }
        } else {
            const data = pending.data;
            for (let i = 0; i < data.length; i += 4) {
                const tmp = data[i];
                data[i] = data[i + 2];
                data[i + 2] = tmp;
            }
        }
        ctx.putImageData(pending, 0, 0);
    });
}
const appIconUrl = van.state("");
// Stock icons, named once: the file dialog and desktop draw the same folder and file.
const fileIconSrc = "data:image/svg+xml;utf8,<svg viewBox='0 0 16 16' width='16' height='16' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <path d='M4 1h5l3 3v11H4z' fill='%23FFFFFF' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M9 1v3h3z' fill='%23D4D0C8' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M6 7h4M6 9h4M6 11h3' stroke='%23404040' stroke-width='1'/> <path d='M6 12h4v1H6z' fill='%23808080'/></svg>";
const folderIconSrc = "data:image/svg+xml;utf8,<svg viewBox='0 0 16 16' width='16' height='16' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <path d='M1 2h5l2 2h7v9H1z' fill='%23D4D0C8' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M1 5h14v1H1z' fill='%23FFFFFF'/> <path d='M2 6h12v6H2z' fill='%23FFFFFF' stroke='%23808080' stroke-width='1'/> <path d='M2 6h12v1H2z' fill='%23D4D0C8'/> <path d='M1 12h14v1H1z' fill='%23808080'/></svg>";
const hasEditControl = van.state(false);
// Progress-bar state per control id: {value, min, max} -> fill width.
const controlRanges = {};
// Controls the guest addresses by id, so a message finds its element instead
// of scanning every data-id in the document. A checkbox keeps its id on the
// input inside its label, so the element and its contents are both recorded.
const controlsById = new Map();
let currentMenuData = null;
function rememberControl(el) {
    if (!el || !el.querySelectorAll) return;
    if (el.dataset && el.dataset.id !== undefined) controlsById.set(String(el.dataset.id), el);
    el.querySelectorAll('[data-id]').forEach(node => controlsById.set(String(node.dataset.id), node));
}
function controlById(id) {
    const el = controlsById.get(String(id));
    if (el && el.isConnected) return el;
    if (el) controlsById.delete(String(id));
    return null;
}
let audioCtx = null;
let audioProcessor = null;
let audioGainNode = null;
let audioSampleRate = 44100;
let audioChannels = 2;
let audioBitsPerSample = 16;
const audioVolume = van.state(1.0);
const audioMuted = van.state(false);
const AUDIO_RING_SIZE = 131072;
let audioRing = new Float32Array(AUDIO_RING_SIZE);
let audioRingW = 0;
let audioRingR = 0;
function setupAudio(sampleRate, channels, bitsPerSample) {
    audioSampleRate = sampleRate;
    audioChannels = channels;
    audioBitsPerSample = bitsPerSample;
    if (audioCtx) { audioCtx.close(); audioCtx = null; }
    audioCtx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate: sampleRate });
    audioGainNode = audioCtx.createGain();
    audioGainNode.gain.value = audioMuted.val ? 0.0 : audioVolume.val;
    audioProcessor = audioCtx.createScriptProcessor(4096, 0, channels);
    audioProcessor.onaudioprocess = function(e) {
        var nch = e.outputBuffer.numberOfChannels;
        var len = e.outputBuffer.getChannelData(0).length;
        var needed = len * nch;
        var avail = (audioRingW - audioRingR + AUDIO_RING_SIZE) % AUDIO_RING_SIZE;
        if (avail < needed) {
            for (var ch = 0; ch < nch; ch++) e.outputBuffer.getChannelData(ch).fill(0);
            return;
        }
        for (var i = 0; i < len; i++) {
            for (var ch = 0; ch < nch; ch++) {
                e.outputBuffer.getChannelData(ch)[i] = audioRing[audioRingR];
                audioRingR = (audioRingR + 1) % AUDIO_RING_SIZE;
            }
        }
    };
    audioProcessor.connect(audioGainNode);
    audioGainNode.connect(audioCtx.destination);
    audioCtx.resume().catch(function(){});
}
function handleAudioData(data) {
    if (!audioCtx) return;
    if (audioBitsPerSample === 16) {
        var view = new DataView(data.buffer, data.byteOffset, data.byteLength);
        var count = Math.floor(data.byteLength / 2);
        for (var i = 0; i < count; i++) {
            audioRing[audioRingW] = view.getInt16(i * 2, true) / 32768.0;
            audioRingW = (audioRingW + 1) % AUDIO_RING_SIZE;
        }
    } else if (audioBitsPerSample === 8) {
        for (var i = 0; i < data.byteLength; i++) {
            audioRing[audioRingW] = (data[i] - 128) / 128.0;
            audioRingW = (audioRingW + 1) % AUDIO_RING_SIZE;
        }
    }
}
function resumeAudio() {
    if (audioCtx && audioCtx.state === 'suspended') audioCtx.resume();
}
document.addEventListener('click', resumeAudio);
document.addEventListener('keydown', resumeAudio);
function updateClock() {
    const now = new Date();
    gid('taskbar-clock').textContent =
        now.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    const msToNextMinute = (60 - now.getSeconds()) * 1000 - now.getMilliseconds();
    setTimeout(updateClock, msToNextMinute + 50);
}
updateClock();
// The titlebar is the only handle that moves a window, so a window dragged
// past the edge of the page can be lost for good. Keep this much of it, and
// the whole title bar, on screen.
const TITLEBAR_ON_SCREEN = 120;
function clampWindowPosition(x, y, width) {
    const keep = Math.min(TITLEBAR_ON_SCREEN, width, window.innerWidth);
    return {
        x: Math.min(Math.max(x, keep - width), window.innerWidth - keep),
        y: Math.max(0, y),
    };
}
function makeDraggable(titlebar, windowElement) {
    let dragId = null;
    let dragOffsetX = 0;
    let dragOffsetY = 0;
    // Width the clamp needs on every move. Read on pointerdown, not per
    // move: a move handler that reads layout after writing style pays a
    // synchronous layout per event, and the size cannot change mid-drag.
    let dragWidth = 0;
    // Pointer events: a finger drag fires no mousemove.
    titlebar.addEventListener('pointerdown', (e) => {
        if (e.target.closest('.win2k-titlebar-btn')) return;
        if (e.pointerType === 'mouse' && e.button !== 0) return;
        dragId = e.pointerId;
        const rect = windowElement.getBoundingClientRect();
        dragWidth = rect.width;
        windowElement.style.transform = 'none';
        windowElement.style.left = rect.left + 'px';
        windowElement.style.top = rect.top + 'px';
        dragOffsetX = e.clientX - rect.left;
        dragOffsetY = e.clientY - rect.top;
        e.preventDefault();
    });
    // Coalesce to one position write per frame: pointermove fires faster
    // than refresh, and a style write per event invalidates layout each
    // time only for the next event to replace it. Final position is the
    // last event's, applied in the frame.
    let dragPending = null;
    let dragQueued = false;
    document.addEventListener('pointermove', (e) => {
        if (dragId === null || e.pointerId !== dragId) return;
        dragPending = { x: e.clientX - dragOffsetX, y: e.clientY - dragOffsetY };
        if (dragQueued) return;
        dragQueued = true;
        requestAnimationFrame(() => {
            dragQueued = false;
            if (dragId === null || !dragPending) return;
            const pos = clampWindowPosition(dragPending.x, dragPending.y, dragWidth);
            windowElement.style.left = pos.x + 'px';
            windowElement.style.top = pos.y + 'px';
            dragPending = null;
        });
    });
    const endDrag = (e) => { if (e.pointerId === dragId) dragId = null; };
    document.addEventListener('pointerup', endDrag);
    document.addEventListener('pointercancel', endDrag);
}
makeDraggable(gid('main-titlebar'), mainWindow);
makeDraggable(gid('dialog-titlebar'), dialogOverlay);
/** Fit canvas into game-container preserving aspect ratio */
function fitCanvasNow() {
    // Read the container before writing the canvas. The old zero-size write
    // first forced the read to measure an emptied canvas, and flashed a
    // collapsed frame.
    const container = gid('game-container');
    const maxW = container.clientWidth - 4;
    const maxH = container.clientHeight - 4;
    if (maxW <= 0 || maxH <= 0) return;
    const gameW = currentRenderWidth || 1;
    const gameH = currentRenderHeight || 1;
    const scale = Math.min(maxW / gameW, maxH / gameH);
    const w = Math.round(gameW * scale);
    const h = Math.round(gameH * scale);
    canvas.style.width = w + 'px';
    canvas.style.height = h + 'px';
}
// Pointermove and resize fire faster than a frame, and every pass read two
// layout sizes after invalidating them. One fit per frame carries the same
// final size; a caller that reads the canvas size right after must flush.
let fitQueued = false;
function fitCanvasToContainer() {
    if (fitQueued) return;
    fitQueued = true;
    requestAnimationFrame(() => {
        fitQueued = false;
        fitCanvasNow();
    });
}
function flushFitCanvas() {
    if (!fitQueued) return;
    fitQueued = false;
    fitCanvasNow();
}
(function() {
    let resizeId = null;
    let resizeDir = '';
    let startX, startY, startRect;
    const MIN_W = 112;  // SM_CXMINTRACK
    const MIN_H = 27;   // SM_CYMINTRACK
    mainWindow.querySelectorAll('.resize-handle').forEach(handle => {
        // Pointer events: 6px handles need touch + wider CSS hit area.
        handle.addEventListener('pointerdown', (e) => {
            if (isMaximized) return;
            if (e.pointerType === 'mouse' && e.button !== 0) return;
            resizeId = e.pointerId;
            resizeDir = handle.dataset.dir;
            startX = e.clientX;
            startY = e.clientY;
            const r = mainWindow.getBoundingClientRect();
            mainWindow.style.transform = 'none';
            mainWindow.style.left = r.left + 'px';
            mainWindow.style.top = r.top + 'px';
            mainWindow.style.width = r.width + 'px';
            mainWindow.style.height = r.height + 'px';
            startRect = { x: r.left, y: r.top, w: r.width, h: r.height };
            e.preventDefault();
            e.stopPropagation();
        });
    });
    // One resize application per frame (see drag coalescing above):
    // per-event width/height writes force layout for a size the next
    // event replaces, and fitCanvasToContainer already defers its read.
    let resizePending = null;
    let resizeMoveQueued = false;
    function applyResize(clientX, clientY) {
        const dx = clientX - startX;
        const dy = clientY - startY;
        let x = startRect.x, y = startRect.y, w = startRect.w, h = startRect.h;
        if (resizeDir.includes('e')) { w = Math.max(MIN_W, startRect.w + dx); }
        if (resizeDir.includes('s')) { h = Math.max(MIN_H, startRect.h + dy); }
        if (resizeDir.includes('w')) {
            const nw = Math.max(MIN_W, startRect.w - dx);
            x = startRect.x + startRect.w - nw;
            w = nw;
        }
        if (resizeDir.includes('n')) {
            const nh = Math.max(MIN_H, startRect.h - dy);
            y = startRect.y + startRect.h - nh;
            h = nh;
        }
        // A drag of the top or left edge past the page would put the titlebar
        // out of reach, so the window stays where it can be grabbed again.
        const pos = clampWindowPosition(x, y, w);
        x = pos.x;
        y = pos.y;
        mainWindow.style.left = x + 'px';
        mainWindow.style.top = y + 'px';
        mainWindow.style.width = w + 'px';
        mainWindow.style.height = h + 'px';
        fitCanvasToContainer();
    }
    document.addEventListener('pointermove', (e) => {
        if (resizeId === null || e.pointerId !== resizeId) return;
        resizePending = { x: e.clientX, y: e.clientY };
        if (resizeMoveQueued) return;
        resizeMoveQueued = true;
        requestAnimationFrame(() => {
            resizeMoveQueued = false;
            if (resizeId === null || !resizePending) return;
            applyResize(resizePending.x, resizePending.y);
            resizePending = null;
        });
    });
    const endResize = (e) => {
        if (resizeId === null || e.pointerId !== resizeId) return;
        resizeId = null;
        // Apply the last frame-coalesced size before reporting it, or the
        // guest is sized to the previous frame's window.
        if (resizePending) { applyResize(resizePending.x, resizePending.y); resizePending = null; }
        // The last coalesced fit may still be queued; apply it now so the
        // size sent to the guest is the size on screen.
        flushFitCanvas();
        const cw = parseInt(canvas.style.width) || canvas.width;
        const ch = parseInt(canvas.style.height) || canvas.height;
        if (cw > 0 && ch > 0) sendWmSize(cw, ch, 0);
    };
    document.addEventListener('pointerup', endResize);
    document.addEventListener('pointercancel', endResize);
})();
// Dialog width is clamped to the viewport (phones in portrait).
const DIALOG_VIEWPORT_MARGIN = 16;
const DIALOG_MIN_WIDTH = 240;
let dialogPreferredWidth = 0;
// Modeless guest dialogs get a close report; modal ones a cancel.
let dialogCancel = null;
// Focus held before the dialog opened, restored on close.
let dialogReturnFocus = null;
function setDialogWidth(px) {
    dialogPreferredWidth = px;
    const available = Math.max(DIALOG_MIN_WIDTH, window.innerWidth - DIALOG_VIEWPORT_MARGIN);
    dialogOverlay.style.width = Math.min(px, available) + 'px';
}
// Modal background stays out of tab order and the AT tree (WCAG 2.4.3).
function inertBackground(on) {
    for (const el of [mainWindow, gid('taskbar'), gid('desktop-area'), gid('status')]) {
        if (el) el.inert = on;
    }
}

// Fourth argument: id of the content element that states the dialog's
// question, so the dialog announces it as its description (WCAG 4.1.2)
// instead of making the reader hunt the body after the title. When it
// names a real description the box is an alertdialog: a message box is a
// prompt the reader must hear before answering, which plain dialog does
// not convey (WCAG 4.1.2).
function showDialog(title, content, host = false, describedById = null) {
    dialogOverlay.setAttribute('role', describedById ? 'alertdialog' : 'dialog');
    dialogReturnFocus = document.activeElement;
    inertBackground(true);
    const dialogContent = gid('dialog-content');
    // The empty alert slot for reportDisconnected: created and left hidden
    // before focus moves in, so filling it later is a live-region change
    // that announces without moving focus off the control that failed.
    const hostAlert = van.tags.div({id: 'dialog-host-alert', class: 'dlg-error',
        'data-host-alert': '', role: 'alert', style: 'display:none;'});
    setGuestText(gid('dialog-title'), title);
    // A dialog with no description of its own (every host dialog except a
    // message box) describes itself by the alert slot, so a failed send is
    // part of what a reader hears about the dialog, not a stray line.
    if (describedById) dialogOverlay.setAttribute('aria-describedby', describedById);
    else dialogOverlay.setAttribute('aria-describedby', 'dialog-host-alert');
    gid('dialog-titlebar').classList.toggle('host', !!host);
    dialogOverlay.classList.toggle('host', !!host);

    // A string becomes a text node, never innerHTML: guest text must not parse as markup.
    dialogContent.innerHTML = '';
    if (typeof content === 'string') {
        dialogContent.appendChild(document.createTextNode(content));
    } else {
        dialogContent.appendChild(content);
    }
    dialogContent.appendChild(hostAlert);
    indexControls(dialogContent);
    dialogOverlay.style.display = 'flex';
    dialogOverlay.style.transform = 'translate(-50%, -50%)';
    dialogOverlay.style.left = '50%';
    dialogOverlay.style.top = '50%';
    dialogOverlay.style.width = '';
    dialogPreferredWidth = 0;
    dialogCancel = null;
    dialogOverlay.style.zIndex = 3000;
    gid('main-titlebar').classList.add('inactive');
    // Trap focus, and let Enter in a text field run the dialog's action
    // button, the way a Win32 dialog does. The button marks itself with
    // data-dialog-default; a dialog without one ignores Enter.
    dialogOverlay.onkeydown = (e) => {
        if (e.key === 'Enter' && !e.shiftKey && !e.ctrlKey && !e.altKey &&
            !e.target.closest('textarea')) {
            const def = dialogOverlay.querySelector('[data-dialog-default]');
            if (def && !def.contains(e.target)) {
                e.preventDefault();
                def.click();
                return;
            }
        }
        if (e.key === 'Tab') {
            const els = dialogFocusables();
            if (els.length === 0) {
                e.preventDefault();
                return;
            }
            const first = els[0];
            const last = els[els.length - 1];
            if (e.shiftKey && document.activeElement === first) {
                e.preventDefault();
                last.focus();
            } else if (!e.shiftKey && document.activeElement === last) {
                e.preventDefault();
                first.focus();
            }
        }
    };
    requestAnimationFrame(() => {
        // Land on the default button (WCAG 2.4.3), not the titlebar close
        // button that leads the trap: Enter must answer the prompt asked.
        const def = dialogOverlay.querySelector('[data-dialog-default]:not([disabled])');
        if (def) { def.focus(); return; }
        const focusables = dialogFocusables().filter(el => el !== gid('dialog-close-button'));
        if (focusables.length > 0) focusables[0].focus();
        else gid('dialog-close-button').focus();
    });
}
// What Tab cycles through while a dialog is up. A disabled control and a
// control the author took out of the tab order are not among them, and the
// titlebar close button is, so the trap has a way out.
function dialogFocusables() {
    return [...dialogOverlay.querySelectorAll(
        'button, input, select, textarea, [tabindex]:not([tabindex="-1"])')]
        .filter(el => !el.disabled && el.getAttribute('aria-disabled') !== 'true' &&
            el.tabIndex >= 0);
}
function hideDialog() {
    dialogOverlay.style.display = 'none';
    dialogOverlay.classList.remove('host');
    dialogOverlay.removeAttribute('aria-describedby');
    dialogOverlay.onkeydown = null;
    inertBackground(false);
    gid('main-titlebar').classList.remove('inactive');
    window._fileDialogUpdate = null; // Clean up file dialog navigation handler
    dialogCancel = null;
    // Focus left the dialog when it closed; put it back where it was taken from.
    const restore = dialogReturnFocus;
    dialogReturnFocus = null;
    if (restore && document.body.contains(restore)) restore.focus();
}
function closeDialog(suppressBackend = false) {
    if (suppressBackend) { hideDialog(); return; }
    if (!ws || ws.readyState !== WebSocket.OPEN) {
        // Keep the dialog up: hiding first made Cancel/Escape/X look like
        // they answered while the guest stayed blocked, and the only way
        // back was the silent server replay. Every sibling answer path
        // (message box, color, find close, guest button) already stays
        // put and says so; Cancel must match them.
        reportDisconnected('The dialog was not closed.');
        return;
    }
    hideDialog();
    ws.send(JSON.stringify({ type: 'cancel_dialog' }));
}
// The Escape key and the titlebar close button dismiss the same dialog, so
// they must reach the guest the same way the dialog's own buttons do.
function dismissDialog() {
    if (dialogCancel) {
        const cancel = dialogCancel;
        dialogCancel = null;
        cancel();
        return;
    }
    closeDialog();
}
let isMinimized = false;
let isMaximized = false;
let restoreRect = null;
function minimizeWindow() {
    if (!isMinimized) {
        isMinimized = true;
        mainWindow.style.display = 'none';
        const appBtn = gid('taskbar-app-btn');
        appBtn.classList.remove('active');
        appBtn.setAttribute('aria-pressed', 'false');
        // Focus was inside the hidden window; strand it on the taskbar
        // button that now owns the app (WCAG 2.4.3).
        if (mainWindow.contains(document.activeElement)) appBtn.focus();
    }
}
function sendWmSize(clientW, clientH, sizeType) {
    if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'resize', clientW, clientH, sizeType }));
    }
}
// The caption button keeps saying "Maximize" after the window is maximized, so
// the next click is a surprise. Its glyph and label follow the state.
function updateMaximizeButton() {
    const btn = gid('maximize-button');
    if (!btn) return;
    const glyph = btn.querySelector('.btn-glyph');
    if (glyph) {
        glyph.classList.toggle('btn-restore', isMaximized);
        glyph.classList.toggle('btn-maximize', !isMaximized);
    }
    btn.setAttribute('aria-label', isMaximized ? 'Restore' : 'Maximize');
    // aria-expanded is what a screen reader offers for the state change;
    // the label flip alone reads as two different buttons.
    btn.setAttribute('aria-expanded', isMaximized ? 'true' : 'false');
}
function maximizeWindow() {
    if (isMaximized) {
        if (restoreRect) {
            mainWindow.style.transform = 'none';
            mainWindow.style.left = restoreRect.x + 'px';
            mainWindow.style.top = restoreRect.y + 'px';
            mainWindow.style.width = restoreRect.w + 'px';
            mainWindow.style.height = restoreRect.h + 'px';
            canvas.style.width = restoreRect.clientW + 'px';
            canvas.style.height = restoreRect.clientH + 'px';
            sendWmSize(restoreRect.clientW, restoreRect.clientH, 0);
        }
        isMaximized = false;
    } else {
        const rect = mainWindow.getBoundingClientRect();
        const cw = parseInt(canvas.style.width) || canvas.width;
        const ch = parseInt(canvas.style.height) || canvas.height;
        restoreRect = { x: rect.left, y: rect.top, w: rect.width, h: rect.height, clientW: cw, clientH: ch };
        mainWindow.style.transform = 'none';
        mainWindow.style.left = '0px';
        mainWindow.style.top = '0px';
        mainWindow.style.width = '100vw';
        // dvh tracks mobile browser chrome; the vh fallback rides inside it.
        mainWindow.style.height = 'calc(100vh - 30px)';
        mainWindow.style.height = 'calc(100dvh - 30px)';
        isMaximized = true;
        requestAnimationFrame(() => {
            // Already inside a frame: fit synchronously, then read it back.
            fitCanvasNow();
            const cw = parseInt(canvas.style.width) || canvas.width;
            const ch = parseInt(canvas.style.height) || canvas.height;
            if (cw > 0 && ch > 0) sendWmSize(cw, ch, 2);
        });
    }
    updateMaximizeButton();
}
function closeWindow() {
    if (!ws || ws.readyState !== WebSocket.OPEN) {
        reportDisconnected('The window was not closed.');
        return;
    }
    ws.send(JSON.stringify({ type: 'close' }));
    // The guest may ignore WM_CLOSE (or be busy answering it), so silence
    // after the click read as a dead button. Say what was asked for, on
    // the same bounded timer as a launch, so doing nothing still ends.
    setStatus('Closing program…', false, 3000);
}
gid('taskbar-app-btn').addEventListener('click', () => {
    const appBtn = gid('taskbar-app-btn');
    // The taskbar button toggles: a click on a visible window minimizes it,
    // the way Win2K does, instead of doing nothing until the caption button
    // has been used.
    if (!isMinimized && mainWindow.style.display !== 'none') {
        minimizeWindow();
        return;
    }
    isMinimized = false;
    mainWindow.style.display = 'flex';
    appBtn.classList.add('active');
    appBtn.setAttribute('aria-pressed', 'true');
});
// Lists the launchable programs on the virtual Desktop so a guest can be
// started without double-clicking a desktop icon.
const startButton = gid('start-button');
const startMenu = gid('start-menu');
const LAUNCHABLE_EXTENSIONS = ['exe', 'com', 'bat', 'cmd'];
let desktopItems = [];
// The listing arrives once after connecting, and not at all when the guest has
// no Desktop directory, so the wait for it is bounded rather than open ended.
const DESKTOP_LISTING_GRACE_MS = 2000;
let desktopItemsLoaded = false;
let desktopItemsWaitStart = 0;
function launchDesktopItem(name) {
    if (!ws || ws.readyState !== WebSocket.OPEN) {
        reportDisconnected('The program was not started.');
        return;
    }
    ws.send(JSON.stringify({type: 'launch', path: 'Desktop/' + name}));
    // No success is promised yet: outside an open file dialog the host
    // cannot start a second program and answers with an error that replaces
    // this line. Showing "Starting…" first reads as a hang when it lands.
    setStatus('Opening ' + name + '…', false, 3000);
}
let lastLaunchAt = 0;
let lastLaunchPath = '';
// The click that selects and the dblclick that follows a double-click both
// reach launchDesktopItem, so one activation must not send the launch twice.
function launchDesktopItemOnce(name) {
    const path = 'Desktop/' + name;
    // Double-click debounce is an elapsed interval: monotonic clock, not wall.
    const now = performance.now();
    if (path === lastLaunchPath && now - lastLaunchAt < 500) return;
    lastLaunchAt = now;
    lastLaunchPath = path;
    launchDesktopItem(name);
}
function closeStartMenu() {
    const wasOpen = startMenu.style.display === 'block';
    startMenu.style.display = 'none';
    startButton.setAttribute('aria-expanded', 'false');
    // A keyboard opened it, so the keyboard needs somewhere to land when it closes.
    if (wasOpen) startButton.focus();
}
function renderStartMenu() {
    startMenu.innerHTML = '';
    const programs = desktopItems.filter(item =>
        !item.is_dir && LAUNCHABLE_EXTENSIONS.includes((item.ext || '').toLowerCase()));
    const listingPending = !desktopItemsLoaded &&
        performance.now() - desktopItemsWaitStart < DESKTOP_LISTING_GRACE_MS;
    van.add(startMenu, div({class: 'popup-header', role: 'presentation'}, 'Programs'));
    if (listingPending) {
        van.add(startMenu, div({class: 'popup-item disabled', role: 'menuitem', 'aria-disabled': 'true'}, 'Please wait…'));
    } else if (programs.length === 0) {
        van.add(startMenu, div({class: 'popup-item disabled', role: 'menuitem', 'aria-disabled': 'true'},
            'No programs on the Desktop'));
    } else {
        programs.forEach(p => {
            van.add(startMenu, div({class: 'popup-item', role: 'menuitem', tabindex: '-1', dir: 'auto', onclick: () => {
                closeStartMenu();
                launchDesktopItemOnce(p.name);
            }}, p.name));
        });
    }
    van.add(startMenu, div({class: 'popup-separator', role: 'separator'}));
    van.add(startMenu, div({class: 'popup-item', role: 'menuitem', tabindex: '-1', onclick: closeStartMenu}, 'Cancel'));
}
startButton.addEventListener('click', (e) => {
    e.stopPropagation();
    if (startMenu.style.display === 'block') {
        closeStartMenu();
        return;
    }
    renderStartMenu();
    startMenu.style.display = 'block';
    startButton.setAttribute('aria-expanded', 'true');
    focusMenuItem(startMenu, 0);
});
// Placeholder for an escaped "&&" while the accelerator markers are split out.
const AMPERSAND = '\u0000';
/** Parse "&File" → DOM fragment with <u>F</u>ile */
function menuLabel(name) {
    const frag = document.createDocumentFragment();
    // Win32 puts the accelerator marker before any character, not just A-Z, and
    // escapes a literal ampersand as "&&". A guest localized in a non-Latin
    // script marks its accelerators with its own letters, so a pattern limited
    // to ASCII leaves a stray "&" in front of them.
    const parts = String(name).replace(/&&/g, AMPERSAND).split(/&([^\s&])/);
    for (let i = 0; i < parts.length; i++) {
        if (i % 2 === 0) {
            const text = parts[i].split(AMPERSAND).join('&');
            if (text) frag.appendChild(document.createTextNode(text));
        } else {
            frag.appendChild(u(parts[i]));
        }
    }
    return frag;
}
/** Put guest text in an element, letting the browser pick the paragraph
 * direction from the first strong character of the text itself. */
function setGuestText(el, text) {
    el.textContent = text.normalize('NFC');
    el.setAttribute('dir', 'auto');
}
/** The caption of the Static that sits immediately left of a control, which is
 * the only name a guest dialog gives an edit box or a combo box. */
function siblingCaption(item, allItems) {
    let s = null;
    for (const o of allItems) if (o.class === 'Static' && o.text && Math.abs(o.y - item.y) < 10 && o.x < item.x && (!s || o.x > s.x)) s = o;
    return s ? s.text.replace(/&/g, '') : '';
}
/** Mark the row or tab the user just chose and clear the previous one,
 * so a list shows which entry is current instead of only reporting it.
 * The class is the painted mark; aria-selected is what a screen reader reads. */
function markChosenRow(row) {
    const parent = row.parentElement;
    if (!parent) return;
    parent.querySelectorAll('.selected, .active').forEach(el => {
        el.classList.remove('selected', 'active');
        if (el.hasAttribute('aria-selected')) el.setAttribute('aria-selected', 'false');
        if (el.getAttribute('role') === 'tab') el.tabIndex = -1;
    });
    const isTab = row.classList.contains('win2k-tab');
    row.classList.add(isTab ? 'active' : 'selected');
    if (row.hasAttribute('aria-selected')) row.setAttribute('aria-selected', 'true');
    if (isTab) row.tabIndex = 0;
}
/** Choose a list, tree or tab row and tell the guest which one. A pointer and
 * the keyboard share this path, so both move the painted mark and the
 * aria-selected state together. Picking a tab also re-names its panel:
 * aria-controls already points at the panel, so the name follows the tab. */
function chooseListRow(row, id, index) {
    markChosenRow(row);
    if (row.getAttribute('role') === 'tab') {
        const panelId = row.getAttribute('aria-controls');
        const panel = panelId ? document.getElementById(panelId) : null;
        if (panel) {
            // Name it by the tab itself, in step with aria-selected,
            // rather than a copy of the caption that can drift.
            if (row.id) { panel.setAttribute('aria-labelledby', row.id); panel.removeAttribute('aria-label'); }
            else panel.setAttribute('aria-label', row.textContent.trim() || 'Tab panel');
        }
    }
    row.focus();
    sendCommand(id);
    if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({type: 'listbox_select', id, index}));
    }
}
/** Arrow keys walk the rows of a list, tree or tab strip, and Enter or Space
 * chooses the row under focus. The rows sit at tabindex -1, so without this a
 * keyboard can reach the list and no further. */
function onListKey(e) {
    const list = e.target.closest('[role="listbox"], [role="tree"], [role="tablist"]');
    // A text field drawn inside the list owns its own keys.
    if (!list || e.target !== list && !e.target.matches('[role="option"], [role="treeitem"], [role="tab"]')) return;
    const rows = [...list.querySelectorAll('[role="option"], [role="treeitem"], [role="tab"]')];
    if (rows.length === 0) return;
    // Listboxes that keep focus on the container and track the active row
    // with aria-activedescendant (the font dialog lists) are driven by
    // makeListboxKey; this roving-focus path owns the rest.
    if (list.hasAttribute('aria-activedescendant')) return;
    const at = rows.indexOf(document.activeElement);
    if (e.key === 'ArrowDown' || e.key === 'ArrowRight' || e.key === 'ArrowUp' || e.key === 'ArrowLeft') {
        e.preventDefault();
        const down = e.key === 'ArrowDown' || e.key === 'ArrowRight';
        // APG tabs wrap; listboxes clamp at the ends.
        const next = list.getAttribute('role') === 'tablist'
            ? rows[(at + (down ? 1 : -1) + rows.length) % rows.length]
            : (at < 0 ? rows[0] : rows[Math.max(0, Math.min(rows.length - 1, at + (down ? 1 : -1)))]);
        if (list.getAttribute('role') === 'tablist') next.click();
        else next.focus();
    } else if ((e.key === 'Enter' || e.key === ' ') && rows.includes(e.target)) {
        e.preventDefault();
        e.target.click();
    } else if (e.key === 'Home' || e.key === 'End') {
        // APG listbox/tab pattern: Home and End jump to the ends. Without
        // them a long list (font names, files) is one arrow press per row.
        e.preventDefault();
        const next = e.key === 'Home' ? rows[0] : rows[rows.length - 1];
        if (list.getAttribute('role') === 'tablist') next.click();
        else next.focus();
    }
}
/** Send a WM_COMMAND; while disconnected say so, not a dead click. */
function sendCommand(id) {
    if (!ws || ws.readyState !== WebSocket.OPEN) {
        reportDisconnected('The command was not sent.');
        return;
    }
    ws.send(JSON.stringify({ type: 'command', id }));
}
/**
 * Build a keyboard handler for a listbox that keeps focus on the container
 * and moves the active row with aria-activedescendant (the APG single-select
 * listbox pattern). Rows already carry the selected mark from the pointer
 * handlers; arrows move the descendant and the highlighted row with it,
 * Enter/Space chooses. onPick runs with the chosen row element.
 */
function makeListboxKey(listEl, onPick) {
    return (e) => {
        const rows = [...listEl.querySelectorAll('[role="option"]')];
        if (rows.length === 0) return;
        const curId = listEl.getAttribute('aria-activedescendant');
        let at = rows.findIndex(el => el.id && el.id === curId);
        if (at < 0) at = rows.findIndex(el => el.classList.contains('selected'));
        if (e.key === 'ArrowDown' || e.key === 'ArrowRight') {
            e.preventDefault();
            at = at < 0 ? 0 : Math.min(rows.length - 1, at + 1);
        } else if (e.key === 'ArrowUp' || e.key === 'ArrowLeft') {
            e.preventDefault();
            at = at < 0 ? 0 : Math.max(0, at - 1);
        } else if (e.key === 'Home') {
            e.preventDefault();
            at = 0;
        } else if (e.key === 'End') {
            e.preventDefault();
            at = rows.length - 1;
        } else if ((e.key === 'Enter' || e.key === ' ') && at >= 0) {
            e.preventDefault();
            onPick(rows[at]);
            return;
        } else {
            return;
        }
        const next = rows[at];
        listEl.setAttribute('aria-activedescendant', next.id);
        rows.forEach(el => el.classList.toggle('selected', el === next));
        next.scrollIntoView({block: 'nearest'});
    };
}
/** Build a single popup menu item (VanJS node) */
function PopupItem(sub, onAfterClick) {
    if (!sub.name || sub.name === '') {
        return div({class: 'popup-separator', role: 'separator'});
    }
    const isChecked = (sub.flags & 0x0008) !== 0; // MF_CHECKED
    const isDisabled = (sub.flags & 0x0003) !== 0; // MF_GRAYED | MF_DISABLED
    return div({class: 'popup-item' + (isChecked ? ' checked' : '') + (isDisabled ? ' disabled' : ''), role: 'menuitemcheckbox', dir: 'auto', tabindex: '-1', 'aria-checked': isChecked ? 'true' : 'false', 'aria-disabled': isDisabled ? 'true' : 'false', 'data-cmd-id': sub.id, onclick: (e) => {
        e.stopPropagation();
        if (isDisabled) return;
        sendCommand(sub.id);
        if (onAfterClick) onAfterClick();
    }}, menuLabel(sub.name));
}
// A dropdown opens on :hover, which a finger never produces, so a tap opens
// it too and keeps it open once the finger lifts.
function closeOtherMenus(except) {
    let closed = 0;
    menuBar.querySelectorAll('.menu-item.open').forEach(el => {
        if (el === except) return;
        el.classList.remove('open');
        el.setAttribute('aria-expanded', 'false');
        // A keyboard opened it, so the keyboard needs to land back on the menu.
        if (el.contains(document.activeElement)) el.focus();
        closed++;
    });
    return closed;
}
function closeAllMenus() {
    return closeOtherMenus(null);
}
// The rows of a menu a keyboard can land on. Disabled rows stay listed so arrow
// keys move past them, and they are skipped when choosing where focus starts.
function menuRows(menu) {
    return [...menu.querySelectorAll(':scope > [role^="menuitem"]')];
}
function focusMenuItem(menu, index) {
    const rows = menuRows(menu);
    if (rows.length === 0) return;
    const enabled = rows.filter(r => r.getAttribute('aria-disabled') !== 'true');
    const pool = enabled.length > 0 ? enabled : rows;
    pool[((index % pool.length) + pool.length) % pool.length].focus();
}
function moveMenuFocus(menu, delta) {
    const enabled = menuRows(menu).filter(r => r.getAttribute('aria-disabled') !== 'true');
    if (enabled.length === 0) return;
    const at = enabled.indexOf(document.activeElement);
    focusMenuItem(menu, (at < 0 ? 0 : at) + delta);
}
// Arrow keys walk a menu, Enter and Space activate the row under focus, and
// Left and Right move between the menus of the menu bar. A menu that only
// opens on hover has no keyboard equivalent otherwise.
function onMenuKey(e) {
    const inBar = menuBar.contains(e.target);
    const inStart = startMenu.style.display === 'block' &&
        (startMenu.contains(e.target) || e.target === startButton);
    // The taskbar context menu opens from the same button as Start; give its
    // rows the same arrow/Enter handling or they are mouse-only.
    const inCtx = gid('taskbar-context-menu').style.display === 'block' && gid('taskbar-context-menu').contains(e.target);
    if (!inBar && !inStart && !inCtx) return;
    if (inCtx) {
        if (e.key === 'ArrowDown') { e.preventDefault(); moveMenuFocus(gid('taskbar-context-menu'), 1); }
        else if (e.key === 'ArrowUp') { e.preventDefault(); moveMenuFocus(gid('taskbar-context-menu'), -1); }
        else if (e.key === 'Home') { e.preventDefault(); focusMenuItem(gid('taskbar-context-menu'), 0); }
        else if (e.key === 'End') { e.preventDefault(); focusMenuItem(gid('taskbar-context-menu'), -1); }
        else if ((e.key === 'Enter' || e.key === ' ') && gid('taskbar-context-menu').contains(e.target)) {
            e.preventDefault();
            e.target.click();
        }
        return;
    }
    if (inStart) {
        if (e.key === 'ArrowDown') { e.preventDefault(); moveMenuFocus(startMenu, e.target === startButton ? 0 : 1); }
        else if (e.key === 'ArrowUp') { e.preventDefault(); moveMenuFocus(startMenu, -1); }
        else if (e.key === 'Home') { e.preventDefault(); focusMenuItem(startMenu, 0); }
        else if (e.key === 'End') { e.preventDefault(); focusMenuItem(startMenu, -1); }
        else if ((e.key === 'Enter' || e.key === ' ') && startMenu.contains(e.target)) {
            e.preventDefault();
            e.target.click();
        }
        return;
    }
    const top = e.target.closest('.menu-item');
    const tops = [...menuBar.querySelectorAll(':scope > .menu-item')];
    const popup = top ? top.querySelector(':scope > .popup-menu') : null;
    const open = top && top.classList.contains('open');
    if ((e.key === 'ArrowDown' || e.key === 'Enter' || e.key === ' ') && top && e.target === top) {
        e.preventDefault();
        if (popup) {
            closeOtherMenus(top);
            top.classList.add('open');
            top.setAttribute('aria-expanded', 'true');
            focusMenuItem(popup, 0);
        } else if (e.key !== 'ArrowDown') {
            top.click();
        }
    } else if (e.key === 'ArrowDown' && open) {
        e.preventDefault();
        moveMenuFocus(popup, 1);
    } else if (e.key === 'ArrowUp' && open) {
        e.preventDefault();
        moveMenuFocus(popup, -1);
    } else if (e.key === 'Home' && open) {
        e.preventDefault();
        focusMenuItem(popup, 0);
    } else if (e.key === 'End' && open) {
        e.preventDefault();
        focusMenuItem(popup, -1);
    } else if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
        e.preventDefault();
        if (tops.length === 0 || !top) return;
        const at = Math.max(0, tops.indexOf(top));
        const next = tops[(at + (e.key === 'ArrowRight' ? 1 : -1) + tops.length) % tops.length];
        closeAllMenus();
        next.focus();
        if (open && next.querySelector(':scope > .popup-menu')) next.click();
    } else if ((e.key === 'Enter' || e.key === ' ') && popup && popup.contains(e.target)) {
        e.preventDefault();
        e.target.click();
    }
}
function renderMenu(menuData) {
    currentMenuData = menuData;
    menuBar.innerHTML = '';
    menuData.forEach(item => {
        let menuItem;
        if (item.popup) {
            const popup = div({class: 'popup-menu', role: 'menu'},
                ...item.popup.map(sub => PopupItem(sub, () => {
                    closeAllMenus();
                    popup.style.display = 'none';
                    setTimeout(() => popup.style.display = '', 100);
                }))
            );
            menuItem = div({class: 'menu-item', role: 'menuitem', tabindex: '0', dir: 'auto',
                'aria-haspopup': 'menu', 'aria-expanded': 'false', onclick: (e) => {
                e.stopPropagation();
                const showing = window.getComputedStyle(popup).display !== 'none';
                closeOtherMenus(showing ? null : menuItem);
                menuItem.classList.toggle('open', !showing);
                menuItem.setAttribute('aria-expanded', showing ? 'false' : 'true');
            }}, menuLabel(item.name), popup);
        } else {
            menuItem = div({class: 'menu-item', role: 'menuitem', tabindex: '0', dir: 'auto', onclick: (e) => {
                e.stopPropagation();
                sendCommand(item.id);
            }}, menuLabel(item.name));
        }
        van.add(menuBar, menuItem);
    });
}
gid('taskbar-app-btn').addEventListener('contextmenu', (e) => {
    e.preventDefault();
    e.stopPropagation();
    if (!currentMenuData || currentMenuData.length === 0) return;
    const ctxMenu = gid('taskbar-context-menu');
    ctxMenu.innerHTML = '';
    currentMenuData.forEach((topItem, idx) => {
        if (idx > 0) van.add(ctxMenu, div({class: 'popup-separator', role: 'separator'}));
        if (topItem.popup && topItem.popup.length > 0) {
            van.add(ctxMenu, div({class: 'popup-header'}, menuLabel(topItem.name)));
            topItem.popup.forEach(sub => {
                van.add(ctxMenu, PopupItem(sub, () => ctxMenu.style.display = 'none'));
            });
        } else {
            van.add(ctxMenu, div({class: 'popup-item', role: 'menuitem', tabindex: '-1', onclick: () => {
                ctxMenu.style.display = 'none';
                sendCommand(topItem.id);
            }}, menuLabel(topItem.name)));
        }
    });
    ctxMenu.style.display = 'block';
    const btnRect = e.currentTarget.getBoundingClientRect();
    const menuRect = ctxMenu.getBoundingClientRect();
    let left = btnRect.left;
    if (left + menuRect.width > window.innerWidth) {
        left = window.innerWidth - menuRect.width - 2;
    }
    ctxMenu.style.left = Math.max(0, left) + 'px';
    ctxMenu.style.bottom = (window.innerHeight - btnRect.top + 2) + 'px';
    ctxMenu.style.top = 'auto';
    // Keyboard focus follows the menu it opened, as Start and the menu bar
    // do; Escape already returns focus to the taskbar button.
    focusMenuItem(ctxMenu, 0);
});
// Dismiss context menus on outside clicks
document.addEventListener('click', (e) => {
    // A dropdown a tap opened outlives the finger, so a click elsewhere closes it.
    if (!menuBar.contains(e.target)) closeAllMenus();
    if (startMenu.style.display === 'block' && !startMenu.contains(e.target) &&
        !startButton.contains(e.target)) {
        closeStartMenu();
    }
    const ctxMenu = gid('taskbar-context-menu');
    if (ctxMenu.style.display === 'block' && !ctxMenu.contains(e.target)) {
        ctxMenu.style.display = 'none';
    }
});
document.addEventListener('contextmenu', (e) => {
    const ctxMenu = gid('taskbar-context-menu');
    if (ctxMenu.style.display === 'block' && !ctxMenu.contains(e.target) &&
        !gid('taskbar-app-btn').contains(e.target)) {
        ctxMenu.style.display = 'none';
    }
});
// Escape dismisses the topmost transient surface, in stacking order.
document.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape') { onMenuKey(e); onListKey(e); return; }
    if (startMenu.style.display === 'block') {
        closeStartMenu();
        return;
    }
    const volumePopup = gid('volume-popup');
    if (volumePopup && volumePopup.style.display === 'flex') {
        volumePopup.style.display = 'none';
        const tray = gid('tray-volume');
        tray.setAttribute('aria-expanded', 'false');
        tray.focus();
        return;
    }
    const ctxMenu = gid('taskbar-context-menu');
    if (ctxMenu && ctxMenu.style.display === 'block') {
        ctxMenu.style.display = 'none';
        gid('taskbar-app-btn').focus();
        return;
    }
    const ctxOverlay = gid('context-menu-overlay');
    if (ctxOverlay) {
        // Offline the selection never reaches the blocked guest, so the
        // menu stays up for the reconnect instead of vanishing silently.
        if (!ws || ws.readyState !== WebSocket.OPEN) {
            noteDisconnected('The menu choice was not sent.');
            return;
        }
        ctxOverlay.remove();
        ws.send(JSON.stringify({ type: 'context_menu_select', id: 0 }));
        // Focus was inside the removed menu; land it on the canvas so the
        // guest keeps receiving keys instead of focus vanishing to <body>.
        canvas.focus();
        return;
    }
    // A dropdown a tap opened is the topmost transient surface too.
    if (closeAllMenus() > 0) return;
    const popups = document.querySelectorAll('.popup-menu');
    let closedMenu = false;
    popups.forEach(p => {
        if (window.getComputedStyle(p).display !== 'none') {
            p.style.display = 'none';
            closedMenu = true;
            // De-bounce the popup rendering bug
            setTimeout(() => p.style.display = '', 100);
        }
    });
    if (closedMenu) return;
    // Same dismissal path as the dialog's Cancel button.
    if (window.getComputedStyle(dialogOverlay).display === 'flex') {
        dismissDialog();
    }
});
// The name shared by the radio buttons of one group box. A button inside a
// group box joins that box; one inside none joins the dialog-wide group.
function radioGroupName(item, allItems) {
    const cx = item.cx || 0, cy = item.cy || 0;
    const midX = item.x + cx / 2, midY = item.y + cy / 2;
    let group = null;
    for (const other of allItems) {
        if ((other.class || '') !== 'Button' || ((other.style || 0) & 0xF) !== 7) continue;
        const gw = other.cx || 0, gh = other.cy || 0;
        if (midX < other.x || midY < other.y || midX > other.x + gw || midY > other.y + gh) continue;
        const area = gw * gh;
        if (!group || area < group.area) group = {id: other.id, area};
    }
    return group ? 'radio-group-' + group.id : 'radio-group';
}
function DialogControl(item, scaleX, scaleY, allItems = []) {
    const px = Math.round(item.x * scaleX);
    const py = Math.round(item.y * scaleY);
    const pcx = Math.round(item.cx * scaleX);
    const pcy = Math.round(item.cy * scaleY);
    const cls = item.class || '';
    const sty = item.style || 0;
    const absPos = `position:absolute; left:${px}px; top:${py}px; width:${pcx}px; height:${pcy}px;`;
    // Button
    if (cls === 'Button') {
        const bsType = sty & 0xF;
        if (bsType === 7) {
            // BS_GROUPBOX
            return fieldset({style: absPos + ' border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow); margin:0; padding:4px;'},
                legend({style: 'font-size:11px; padding:0 4px; color:var(--sys-text);', dir: 'auto'}, item.text)
            );
        }
        if (bsType === 2 || bsType === 3) {
            // BS_CHECKBOX / BS_AUTOCHECKBOX. The label is the target, so it
            // carries the 2.5.8 floor the 13px box alone falls short of.
            return label({style: absPos + ' display:flex; align-items:center; gap:4px; font-size:11px; overflow:hidden; white-space:nowrap; min-height:24px;'},
                input({type:'checkbox', class:'win2k-check', "data-id": item.id, style:'width:13px;height:13px;margin:0;flex:none;', onclick: (e) => { e.stopPropagation(); sendCommand(item.id); }}),
                span({style:'overflow:hidden;text-overflow:ellipsis;', dir: 'auto'}, (item.text||'').replace(/&([^&])/g,'$1').replace(/&&/g,'&'))
            );
        }
        if (bsType === 4 || bsType === 9) {
            // BS_RADIOBUTTON / BS_AUTORADIOBUTTON. Win32 radios are mutually
            // exclusive inside the group box that contains them, so every
            // button in one box shares a name. A name of the control's own id
            // left each button in a group of one, and clicking one could never
            // clear another.
            return label({style: absPos + ' display:flex; align-items:center; gap:4px; font-size:11px; overflow:hidden; white-space:nowrap; min-height:24px;'},
                input({type:'radio', class:'win2k-check', "data-id": item.id, name: radioGroupName(item, allItems), style:'width:13px;height:13px;margin:0;flex:none;', onclick: (e) => { e.stopPropagation(); sendCommand(item.id); }}),
                span({style:'overflow:hidden;text-overflow:ellipsis;', dir: 'auto'}, (item.text||'').replace(/&([^&])/g,'$1').replace(/&&/g,'&'))
            );
        }
        return button({class: 'win2k-button', style: absPos, dir: 'auto', "data-id": item.id, onclick: () => sendCommand(item.id)}, item.text);
    }
    // Static
    if (cls === 'Static') {
        const ssType = sty & 0x1F;
        if (ssType === 3 || ssType === 14 || ssType === 0xE) {
            if (ssType === 3 && appIconUrl.val !== "") {
                return div({style: absPos + ` background-image:url('${appIconUrl.val}'); background-size:contain; background-repeat:no-repeat; background-position:center;`});
            }
            return div({style: absPos + ' border-top:1px solid var(--sys-shadow); border-left:1px solid var(--sys-shadow); border-right:1px solid var(--sys-hilight); border-bottom:1px solid var(--sys-hilight); background:var(--sys-face);'});
        }
        if (ssType >= 0x10 && ssType <= 0x12) {
            return div({style: absPos + ' border-top:1px solid var(--sys-shadow); border-left:1px solid var(--sys-shadow); border-right:1px solid var(--sys-hilight); border-bottom:1px solid var(--sys-hilight);'});
        }
        const align = (ssType === 1) ? 'text-align:center;' : '';
        return div({style: absPos + ` ${align} white-space:pre-wrap; overflow:hidden; font-size:11px; line-height:1.3;`, dir: 'auto', "data-id": item.id}, item.text);
    }
    // Edit
    if (cls === 'Edit') {
        return input({type: 'text', class: 'win2k-edit', style: absPos, dir: 'auto', value: item.text,
            "aria-label": siblingCaption(item, allItems) || 'Text input', "data-id": item.id});
    }
    // ListBox
    if (cls === 'ListBox') {
        return div({class: 'win2k-listbox', role: 'listbox', tabindex: '0',
            'aria-label': siblingCaption(item, allItems) || 'List', style: absPos, "data-id": item.id});
    }
    // ComboBox. A bare select has no accessible name, so it borrows the caption
    // of the Static drawn beside it, the same way an edit box does.
    if (cls === 'ComboBox') {
        return select({class: 'win2k-combo', style: absPos, "data-id": item.id,
            'aria-label': siblingCaption(item, allItems) || 'List'});
    }
    // SysHeader32
    if (cls === 'SysHeader32') {
        return div({"data-id": item.id, class: 'win2k-header', style: absPos + ' display:flex; flex-direction:row; border-bottom:1px solid var(--sys-shadow); overflow:hidden;'});
    }
    // SysTabControl32. The panel is named for the active tab (WCAG 4.1.2):
    // a stock "Tab panel" left a reader on a panel with no idea which tab
    // it belonged to. chooseListRow re-syncs the name on every pick.
    if (cls === 'SysTabControl32') {
        return div({"data-id": item.id, class: 'win2k-tab-control', style: absPos},
            div({class: 'tab-header-row', role: 'tablist', 'aria-label': siblingCaption(item, allItems) || 'Tabs'}), div({class: 'tab-content', role: 'tabpanel', id: 'tab-panel-' + item.id, tabindex: '0', 'aria-label': 'Tab panel'}));
    }
    // SysListView32
    if (cls === 'SysListView32' || cls === 'SysListView') {
        return div({"data-id": item.id, class: 'win2k-listview', role: 'listbox', tabindex: '0',
            'aria-label': siblingCaption(item, allItems) || 'List', style: absPos});
    }
    // msctls_statusbar32
    if (cls === 'msctls_statusbar32') {
        const sbText = (item.text || '').replace(/&([^&])/g, '$1').replace(/&&/g, '&');
        // role="status": pane text is how the guest reports progress and
        // readiness, and a live status region is the one place a reader
        // announces it without the user hunting for the bar.
        return div({"data-id": item.id, class: 'win2k-statusbar', role: 'status',
            style: `position:absolute; left:0; bottom:0; right:0; height:${pcy || 20}px;`},
            div({class: 'win2k-statusbar-pane', dir: 'auto'}, sbText));
    }
    // msctls_progress32. Named from its caption, like the edit box beside
    // it: a bare "Progress" told a reader a bar existed, not whose it was
    // (WCAG 4.1.2). The update handler speaks the percentage as valuetext.
    if (cls === 'msctls_progress32') {
        return div({"data-id": item.id, class: 'win2k-progress', role: 'progressbar',
            'aria-valuemin': '0', 'aria-valuemax': '100', 'aria-valuenow': '0', 'aria-label': siblingCaption(item, allItems) || 'Progress', style: absPos},
            div({class: 'win2k-progress-fill'}));
    }
    // msctls_trackbar32. The wrapper carries the trackbar class so the
    // stylesheet's sunken track and raised thumb reach this slider the way
    // they already reach the volume slider; inline min-height stays for
    // the 24px target (WCAG 2.5.8).
    if (cls === 'msctls_trackbar32') {
        return div({"data-id": item.id, class: 'win2k-trackbar', style: absPos + ' display:flex; align-items:center; gap:4px;'},
            input({type: 'range', min: 0, max: 100, value: 0, 'aria-label': siblingCaption(item, allItems) || 'Slider', 'aria-valuetext': '0', style: 'flex:1; min-height:24px;', oninput: (e) => {
                e.target.setAttribute('aria-valuetext', e.target.value);
                const sibling = e.target.parentElement.querySelector('.win2k-trackbar-val');
                if (sibling) sibling.textContent = e.target.value;
                sendCommand(item.id);
            }}),
            span({class: 'win2k-trackbar-val', style: 'font-size:11px; min-width:24px; text-align:right;'}, '0'));
    }
    // msctls_updown32: focusable spinbutton (WCAG 2.1.1, 4.1.2).
    if (cls === 'msctls_updown32') {
        let spinVal = 0;
        const spinEl = span({class: 'win2k-updown-val', role: 'spinbutton', tabindex: '0',
            'aria-valuemin': '0', 'aria-valuemax': '100', 'aria-valuenow': '0',
            'aria-label': siblingCaption(item, allItems) || 'Value', style: 'font-size:11px;'}, '0');
        spinEl.addEventListener('keydown', (e) => {
            spinVal = spinEl._spinValue ?? spinVal;
            if (e.key !== 'ArrowUp' && e.key !== 'ArrowDown' &&
                e.key !== 'PageUp' && e.key !== 'PageDown' &&
                e.key !== 'Home' && e.key !== 'End') return;
            e.preventDefault();
            e.stopPropagation();
            const step = e.key === 'PageUp' ? 10 : e.key === 'PageDown' ? -10 : 1;
            if (e.key === 'Home') spinVal = 0;
            else if (e.key === 'End') spinVal = 100;
            else spinVal = Math.max(0, Math.min(100, spinVal + (e.key === 'ArrowDown' || e.key === 'PageDown' ? -step : step)));
            spinEl.textContent = String(spinVal);
            spinEl.setAttribute('aria-valuenow', String(spinVal));
            spinEl.setAttribute('aria-valuetext', String(spinVal));
            spinEl._spinValue = spinVal;
            sendCommand(item.id);
        });
        return div({"data-id": item.id, class: 'win2k-updown', style: absPos + ' display:flex; align-items:center; justify-content:center; border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow); background:var(--sys-window);'},
            spinEl);
    }
    // SysDateTimePick32. A native date input replaces the inert
    // role="textbox" span (WCAG 4.1.2): the span promised an editable text
    // field a keyboard could never reach or operate, while the native
    // control is focusable, named from the caption beside it, and steps
    // its value with the keyboard the platform already provides.
    if (cls === 'SysDateTimePick32') {
        const dtpValue = /^\d{4}-\d{2}-\d{2}$/.test(item.text || '') ? item.text : '2000-01-01';
        const dtpInput = input({type: 'date', class: 'win2k-edit', value: dtpValue,
            'aria-label': siblingCaption(item, allItems) || 'Date',
            'data-dtp-id': item.id,
            style: 'width:100%; height:100%; min-height:24px; font-size:11px;',
            onchange: (e) => { sendCommand(item.id); void e; }});
        return div({"data-id": item.id, class: 'win2k-dtp', style: absPos + ' display:flex; align-items:center; justify-content:center; border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow); background:var(--sys-window);'},
            dtpInput);
    }
    // SysTreeView32
    if (cls === 'SysTreeView32') {
        return div({"data-id": item.id, class: 'win2k-treeview', role: 'tree', tabindex: '0',
            'aria-label': siblingCaption(item, allItems) || 'Tree', style: absPos});
    }
    // Fallback
    if (item.text && item.text !== '') {
        // An item the parser could not classify is a button when the guest
        // gave it a control id. Matching the English caption ("OK", "Cancel")
        // left every localized dialog without clickable buttons.
        const isButton = cls === 'Button' || (cls === '' || cls === 'Unknown') && item.id !== 0;
        if (isButton) {
            const label = (item.text || '').replace(/&([^&])/g, '$1').replace(/&&/g, '&');
            return button({class: 'win2k-button', style: absPos, dir: 'auto', "data-id": item.id, onclick: () => {
                if (!ws || ws.readyState !== WebSocket.OPEN) {
                    reportDisconnected('The command was not sent.');
                    return;
                }
                closeDialog(true);
                sendCommand(item.id);
            }}, label);
        }
        return div({style: absPos + ' white-space:pre-wrap; overflow:hidden; font-size:11px; line-height:1.3;', dir: 'auto'}, item.text);
    }
    return div({style: absPos + ' border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow);', "data-id": item.id});
}
function toggleVolumePopup(e) {
    e.stopPropagation();
    var popup = gid('volume-popup');
    var open = popup.style.display !== 'flex';
    popup.style.display = open ? 'flex' : 'none';
    gid('tray-volume').setAttribute('aria-expanded', open ? 'true' : 'false');
    if (open) gid('volume-slider').focus();
    else gid('tray-volume').focus();
}
document.addEventListener('click', function(e) {
    var popup = gid('volume-popup');
    if (popup.style.display === 'flex' && !popup.contains(e.target) &&
        !gid('tray-volume').contains(e.target)) {
        popup.style.display = 'none';
        gid('tray-volume').setAttribute('aria-expanded', 'false');
        if (popup.contains(document.activeElement)) gid('tray-volume').focus();
    }
});
function updateVolumeIcon() {
    var muted = audioMuted.val || audioVolume.val === 0;
    gid('vol-wave1').style.display = (!muted && audioVolume.val > 0.1) ? '' : 'none';
    gid('vol-wave2').style.display = (!muted && audioVolume.val > 0.5) ? '' : 'none';
    gid('vol-mute-line').style.display = muted ? '' : 'none';
}
function applyVolume() {
    if (audioGainNode) {
        audioGainNode.gain.value = audioMuted.val ? 0.0 : audioVolume.val;
    }
    const slider = gid('volume-slider');
    if (slider) slider.setAttribute('aria-valuetext', audioMuted.val ? 'Muted' : Math.round(audioVolume.val * 100) + '%');
    updateVolumeIcon();
}
function onVolumeSliderChange(val) {
    audioVolume.val = parseInt(val) / 100.0;
    applyVolume();
    if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'set_volume', volume: parseInt(val) }));
    } else {
        noteDisconnected('The volume was not sent.');
    }
}
function onMuteToggle(checked) {
    audioMuted.val = checked;
    applyVolume();
    if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'set_volume', volume: checked ? 0 : Math.round(audioVolume.val * 100) }));
    } else {
        noteDisconnected('The volume was not sent.');
    }
}
// Record the controls a container holds, dropping the ones it replaced. A
// dialog and the in-window controls can both be on screen, so only this
// container's own entries go.
function indexControls(root) {
    for (const [key, el] of controlsById) {
        if (!el.isConnected || root && root.contains(el)) controlsById.delete(key);
    }
    if (root) rememberControl(root);
}
function getOrCreateControlsContainer() {
    canvas.style.display = 'none';
    let c = gid('controls-container');
    if (!c) {
        c = document.createElement('div');
        c.id = 'controls-container';
        c.style.position = 'relative';
        c.style.width = '100%';
        c.style.height = '100%';
        c.style.backgroundColor = 'var(--sys-face)';
        c.style.overflow = 'hidden';
        canvas.parentElement.appendChild(c);
    }
    return c;
}
// A disconnect retries forever at first, but a server that is gone for good
// would hammer it once a second and say the same word each time. Back off to
// a ceiling, name the attempt so progress is visible, and confirm the
// reconnection instead of silently clearing the notice.
const RECONNECT_BASE_MS = 1000;
const RECONNECT_MAX_MS = 15000;
let reconnectAttempts = 0;
let reconnectTimer = null;
let everConnected = false;
function connect() {
    if (reconnectTimer !== null) { clearTimeout(reconnectTimer); reconnectTimer = null; }
    if (ws) { ws.onclose = null; ws.close(); }
    ws = new WebSocket(`ws://${window.location.host}/ws`);
    ws.binaryType = 'arraybuffer';
    ws.onopen = () => {
        const reconnected = everConnected && reconnectAttempts > 0;
        everConnected = true;
        reconnectAttempts = 0;
        if (reconnectTimer !== null) { clearTimeout(reconnectTimer); reconnectTimer = null; }
        if (reconnected) setStatus('Reconnected.', false, 3000);
        else clearStatus();
        closeDialog(true);
        closeStartMenu();
        menuBar.innerHTML = '';
        currentMenuData = null;
        desktopItems = [];
        desktopItemsLoaded = false;
        desktopItemsWaitStart = performance.now();
        dialogOverlay.style.display = 'none';
        // Reset window title. The taskbar button names the running window,
        // so it falls back to the same word instead of sitting blank until
        // the guest's first title arrives.
        document.title = 'Zine';
        const titleEl = gid('window-title');
        if (titleEl) titleEl.textContent = '';
        const taskbarTitleEl = gid('taskbar-title');
        if (taskbarTitleEl) taskbarTitleEl.textContent = 'Zine';
        // Reset edit control
        if (hasEditControl.val) {
            hasEditControl.val = false;
        }
        const editCtrl = gid('edit-control');
        if (editCtrl) {
            editCtrl.value = '';
            editCtrl.style.fontFamily = '';
            editCtrl.style.fontSize = '';
            editCtrl.style.fontWeight = '';
            editCtrl.style.fontStyle = '';
            editCtrl.style.display = 'none';
        }
        // Clear in-place controls container
        const controlsContainer = gid('controls-container');
        if (controlsContainer) controlsContainer.remove();
        const dialogContent = gid('dialog-content');
        if (dialogContent) dialogContent.innerHTML = '';
        // Reset canvas inset sizing
        const inset = document.querySelector('.canvas-inset');
        if (inset) {
            inset.style.width = '';
            inset.style.height = '';
        }
        // Reset icon
        ['titlebar-icon', 'taskbar-icon'].forEach(id => {
            const iconEl = gid(id);
            if (iconEl) iconEl.style.display = 'none';
        });
        if (isMaximized) {
            const container = gid('game-container');
            const cw = container.clientWidth - 4;
            const ch = container.clientHeight - 4;
            if (cw > 0 && ch > 0) {
                sendWmSize(cw, ch, 2);
            }
        }
    };
    ws.onclose = () => {
        reconnectAttempts += 1;
        const attempt = reconnectAttempts === 1 ? '' : ` (attempt ${reconnectAttempts})`;
        setStatus(`Zine disconnected. Reconnecting${attempt}…`, true);
        const delay = Math.min(RECONNECT_BASE_MS * 2 ** (reconnectAttempts - 1), RECONNECT_MAX_MS);
        reconnectTimer = setTimeout(connect, delay);
    };
    ws.onmessage = (event) => {
        if (event.data instanceof ArrayBuffer) {
            const view = new Uint8Array(event.data);
            if (view.length >= 4 && view[0] === 0x41 && view[1] === 0x55 && view[2] === 0x44 && view[3] === 0x00) {
                handleAudioData(view.subarray(4));
            } else {
                const frameLen = currentRenderWidth * currentRenderHeight * 4;
                if (view.length !== frameLen) return;
                queueFrame(view);
            }
        } else {
            try {
                const msg = JSON.parse(event.data);
                if (msg.type === "error") {
                    console.error("Zine API Error:", msg.message);
                    // The host writes these for the person at the keyboard
                    // ("Zine runs one program at a time..."), so it is shown
                    // as it stands rather than behind a label about the
                    // transport it arrived on. A reason to act on stays until
                    // the next message replaces it, the way the disconnect
                    // notice does.
                    setStatus(msg.message, true);
                } else if (msg.type === "set_resolution") {
                    currentRenderWidth = msg.width;
                    currentRenderHeight = msg.height;
                    // The queued frame belongs to the old resolution.
                    framePending = null;
                    frameImage = null;
                    canvas.width = currentRenderWidth;
                    canvas.height = currentRenderHeight;
                    // Fit the new resolution into the window that is open
                    // instead of pinning the guest's pixel size on it: a
                    // 1024-wide guest on a phone viewport would push the
                    // window's right edge off-screen with no way back. The
                    // coalesced fit runs this frame; run it now so an
                    // empty container falls back to the pixel size below
                    // in the same turn instead of a frame later.
                    flushFitCanvas();
                    fitCanvasNow();
                    if (!canvas.style.width || canvas.style.width === '0px') {
                        canvas.style.width = currentRenderWidth + 'px';
                        canvas.style.height = currentRenderHeight + 'px';
                    }
                } else if (msg.type === "audio_format") {
                    setupAudio(msg.sampleRate, msg.channels, msg.bitsPerSample);
                } else if (msg.type === "menu") {
                    renderMenu(msg.menu);
                } else if (msg.type === "check_menu_item") {
                    // Toggle checkmark on a menu item by command ID
                    document.querySelectorAll('.popup-item').forEach(el => {
                        if (el.dataset.cmdId == msg.id) {
                            el.classList.toggle('checked', msg.checked);
                            // The painted tick alone is invisible to AT; the
                            // pressed state must move with it (WCAG 4.1.2).
                            el.setAttribute('aria-checked', msg.checked ? 'true' : 'false');
                        }
                    });
                    // Also update currentMenuData so reconnects show correct state
                    if (currentMenuData) {
                        currentMenuData.forEach(top => {
                            if (top.popup) {
                                top.popup.forEach(sub => {
                                    if (sub.id === msg.id) {
                                        if (msg.checked) sub.flags |= 0x0008;
                                        else sub.flags &= ~0x0008;
                                    }
                                });
                            }
                        });
                    }
                } else if (msg.type === "message_box") {
                    // A long guest message used to grow the dialog past the
                    // viewport, buttons included and unreachable. Cap the
                    // text block and scroll inside it instead; the buttons
                    // stay put.
                    const textEl = div({id: 'message-box-text', style: 'padding:8px 12px; margin:0 0 12px 0; max-height:min(50vh, 320px); overflow-y:auto; overflow-wrap:anywhere; white-space:pre-wrap;', dir: 'auto'});
                    // Safely render message text: escape HTML entities, then
                    // convert newlines to <br> elements to preserve formatting.
                    const rawText = msg.text || '';
                    rawText.split('\n').forEach((line, i) => {
                        if (i > 0) textEl.appendChild(document.createElement('br'));
                        textEl.appendChild(document.createTextNode(line));
                    });
                    // Typed boxes report the chosen id; Escape/X answer cancel.
                    const buttons = Array.isArray(msg.buttons) && msg.buttons.length > 0
                        ? msg.buttons : [{id: 1, label: 'OK'}];
                    // A disconnected answer keeps the box up (and returns
                    // false) so the question is not lost: hideDialog first
                    // made Escape/X look answered while the guest stayed
                    // blocked, and the server replay on reconnect was the
                    // only way back, with no cue that one was coming.
                    const answer = (id) => {
                        if (!ws || ws.readyState !== WebSocket.OPEN) {
                            reportDisconnected('Your answer was not sent.');
                            return false;
                        }
                        ws.send(JSON.stringify({type: 'message_box_select', id}));
                        hideDialog();
                        return true;
                    };
                    dialogCancel = null;
                    const btnRow = div({style: 'text-align:center; padding:0 8px 4px; display:flex; gap:6px; justify-content:center;'},
                        ...buttons.map(b => button({
                            class: 'win2k-button',
                            'data-dialog-default': b.id === msg.default ? '' : undefined,
                            onclick: () => answer(b.id),
                        }, b.label)));
                    showDialog(msg.title, div(textEl, btnRow), true, 'message-box-text');
                    if (Array.isArray(msg.buttons) && msg.buttons.length > 0) {
                        dialogCancel = () => answer(typeof msg.cancel === 'number' ? msg.cancel : buttons[0].id);
                    }
                    // Focus default, not the first focusable.
                    const defBtn = dialogOverlay.querySelector('[data-dialog-default]');
                    if (defBtn) defBtn.focus();
                } else if (msg.type === "custom_dialog") {
                    const scaleX = 1.75;
                    const scaleY = 1.875;
                    const dlgW = Math.round(msg.cx * scaleX);
                    const dlgH = Math.round(msg.cy * scaleY);
                    const container = div({style: `position:relative; width:${dlgW}px; height:${dlgH}px; background-color:var(--sys-face);`},
                        ...(msg.items || []).map(item => DialogControl(item, scaleX, scaleY, msg.items))
                    );
                    showDialog(msg.title, container);
                    setDialogWidth(dlgW + 14);
                } else if (msg.type === "show_controls") {
                    const scaleX = 1.75;
                    const scaleY = 1.875;
                    const dlgW = Math.round(msg.cx * scaleX);
                    const dlgH = Math.round(msg.cy * scaleY);
                    const ctrlContainer = getOrCreateControlsContainer();
                    ctrlContainer.style.width = dlgW + 'px';
                    ctrlContainer.style.height = dlgH + 'px';
                    ctrlContainer.innerHTML = '';
                    (msg.items || []).forEach(item => {
                        van.add(ctrlContainer, DialogControl(item, scaleX, scaleY, msg.items));
                    });
                    indexControls(ctrlContainer);
                    const inset = canvas.parentElement;
                    inset.style.width = dlgW + 'px';
                    inset.style.height = dlgH + 'px';
                    if (msg.title && msg.title.length > 0) {
                        document.title = msg.title;
                        setGuestText(gid('window-title'), msg.title);
                        setGuestText(gid('taskbar-title'), msg.title);
                    }
                } else if (msg.type === "add_control") {
                    const ctrlContainer = getOrCreateControlsContainer();
                    // Replays stack a duplicate per id; drop the live one.
                    const prior = controlById(msg.id);
                    if (prior) prior.remove();
                    const added = DialogControl({
                        id: msg.id, x: msg.x, y: msg.y, cx: msg.cx, cy: msg.cy,
                        style: msg.style, class: msg.class, text: msg.text || ''
                    }, 1, 1);
                    van.add(ctrlContainer, added);
                    rememberControl(added);
                } else if (msg.type === "update_control_text") {
                    const el = controlById(msg.id);
                    if (el) {
                        // Strip Win32 '&' accelerator prefix for display
                        const displayText = (msg.text || '').replace(/&([^&])/g, '$1').replace(/&&/g, '&');
                        // Status bar: text goes into its pane, not the container.
                        const sbPane = el.querySelector('.win2k-statusbar-pane');
                        if (sbPane) {
                            setGuestText(sbPane, displayText);
                        } else if (el.matches('input, textarea, select')) {
                            // A field's text is its value, not its name: an
                            // Edit/DTP/combo update must move the value and
                            // leave the sibling-caption name (WCAG 4.1.2)
                            // alone, or the field renames itself to its
                            // contents (the FLTK update_control_text twin
                            // routes the same way).
                            if (el.tagName === 'SELECT') { /* chosen entry: options carry it */ }
                            else el.value = displayText;
                        } else if (el.classList.contains('win2k-progress') ||
                                   el.classList.contains('win2k-trackbar') ||
                                   el.classList.contains('win2k-updown') ||
                                   el.classList.contains('win2k-dtp') ||
                                   el.getAttribute('role') === 'progressbar' ||
                                   el.getAttribute('role') === 'spinbutton') {
                            // Value control: the guest text is the current
                            // value. Speak it as the value (spinbutton /
                            // trackbar readout); never overwrite the
                            // accessible name or wipe the fill/readout, or
                            // the control renames itself to "40" (4.1.2).
                            const spinEl = el.querySelector('.win2k-updown-val');
                            if (spinEl && /^-?\d+$/.test(displayText.trim())) {
                                spinEl.textContent = displayText.trim();
                                spinEl.setAttribute('aria-valuenow', displayText.trim());
                                spinEl.setAttribute('aria-valuetext', displayText.trim());
                                spinEl._spinValue = parseInt(displayText, 10);
                            }
                            const rangeEl = el.querySelector('input[type=range]');
                            if (rangeEl && /^-?\d+$/.test(displayText.trim())) {
                                rangeEl.value = displayText.trim();
                                rangeEl.setAttribute('aria-valuetext', displayText.trim());
                                const valEl = el.querySelector('.win2k-trackbar-val');
                                if (valEl) valEl.textContent = displayText.trim();
                            }
                            const dtpEl = el.querySelector('input[type=date]');
                            if (dtpEl && /^\d{4}-\d{2}-\d{2}$/.test(displayText.trim())) dtpEl.value = displayText.trim();
                        } else if (displayText) {
                            // Caption controls (button/static/label): the
                            // text is the visible caption. An empty update
                            // keeps the caption: blanking textContent left
                            // the control unnamed for AT (WCAG 4.1.2), the
                            // same guard setGuestText applies to titles.
                            el.textContent = displayText;
                        }
                    }
                } else if (msg.type === "show_color_dialog") {
                    const init = msg.initial >>> 0;
                    const toHex = (v) => v.toString(16).padStart(2, '0');
                    const initial = '#' + toHex((init >> 16) & 0xFF) + toHex((init >> 8) & 0xFF) + toHex(init & 0xFF);
                    const colorInput = input({type: 'color', class: 'win2k-color', value: initial, 'aria-label': 'Color',
                        style: 'width:100%;'});
                    const cancelColor = () => {
                        if (!ws || ws.readyState !== WebSocket.OPEN) {
                            reportDisconnected('The color was not chosen.');
                            return false;
                        }
                        ws.send(JSON.stringify({type: 'color_selected', color: -1}));
                        hideDialog();
                        return true;
                    };
                    const sendColor = () => {
                        const v = colorInput.value;
                        const r = parseInt(v.substr(1, 2), 16), g = parseInt(v.substr(3, 2), 16), b = parseInt(v.substr(5, 2), 16);
                        if (!ws || ws.readyState !== WebSocket.OPEN) {
                            reportDisconnected('The color was not chosen.');
                            return;
                        }
                        ws.send(JSON.stringify({type: 'color_selected', color: (r << 16) | (g << 8) | b}));
                        hideDialog();
                    };
                    showDialog('Choose Color',
                        div({style: 'display:flex; flex-direction:column; gap:10px;'},
                            div({style: 'font-size:11px;'}, 'Color:'),
                            colorInput,
                            div({style: 'display:flex; justify-content:flex-end; gap:6px;'},
                                button({class: 'win2k-button', 'data-dialog-default': '', onclick: sendColor}, 'OK'),
                                button({class: 'win2k-button', onclick: cancelColor}, 'Cancel'))), true);
                    // X/Escape must cancel the chooser like its Cancel button:
                    // dismissDialog alone sent cancel_dialog, which the
                    // blocking ChooseColor also hears, but only while its
                    // handler is installed; routing both dismissals through
                    // color_selected keeps one answer path. A failed (offline)
                    // cancel leaves the dialog up so the choice is not lost.
                    dialogCancel = cancelColor;
                    setDialogWidth(260);
                } else if (msg.type === "set_control_color") {
                    // Background color from the parent's WM_CTLCOLOR handler.
                    const el = controlById(msg.id);
                    if (el) {
                        const c = msg.color >>> 0;
                        const r = (c >> 16) & 0xFF, g = (c >> 8) & 0xFF, b = c & 0xFF;
                        el.style.backgroundColor = 'rgb(' + r + ',' + g + ',' + b + ')';
                    }
                } else if (msg.type === "set_listbox_items") {
                    // Fill a listbox control with items (newline-joined string).
                    const el = controlById(msg.id);
                    if (el && el.classList.contains('win2k-listbox')) {
                        const items = (msg.items || '').split('\n');
                        el.innerHTML = '';
                        items.forEach((it, idx) => {
                            const d = div({class: 'win2k-listbox-item', role: 'option', tabindex: '-1', 'aria-selected': 'false', style: 'padding:1px 4px; font-size:11px; cursor:default; white-space:nowrap; overflow:hidden;', onclick: (e) => {
                                e.stopPropagation();
                                chooseListRow(d, msg.id, idx);
                            }}, it);
                            el.appendChild(d);
                        });
                    } else if (el && el.classList.contains('win2k-header')) {
                        const items = (msg.items || '').split('\n');
                        el.innerHTML = '';
                        items.forEach((it) => {
                            const d = div({class: 'win2k-header-item', style: 'padding:2px 8px; font-size:11px; font-weight:bold; border-right:1px solid var(--sys-shadow); white-space:nowrap; overflow:hidden;'}, it);
                            el.appendChild(d);
                        });
                    } else if (el && el.classList.contains('win2k-treeview')) {
                        const items = (msg.items || '').split('\n');
                        el.innerHTML = '';
                        items.forEach((it, idx) => {
                            const d = div({class: 'win2k-treeview-row', role: 'treeitem', tabindex: '-1', 'aria-selected': 'false', onclick: (e) => {
                                e.stopPropagation();
                                chooseListRow(d, msg.id, idx);
                            }}, it);
                            el.appendChild(d);
                        });
                    } else if (el && el.classList.contains('win2k-listview')) {
                        // ListView: render items as rows
                        const items = (msg.items || '').split('\n');
                        el.innerHTML = '';
                        items.forEach((it, idx) => {
                            const d = div({class: 'win2k-listview-row', role: 'option', tabindex: '-1', 'aria-selected': 'false', onclick: (e) => {
                                e.stopPropagation();
                                chooseListRow(d, msg.id, idx);
                            }}, it);
                            el.appendChild(d);
                        });
                    } else if (el && el.classList.contains('win2k-tab-control')) {
                        // Tab control: fill the header row with tab labels
                        const items = (msg.items || '').split('\n');
                        const header = el.querySelector('.tab-header-row');
                        if (header) {
                            header.innerHTML = '';
                            items.forEach((it, idx) => {
                                const t = div({class: 'win2k-tab' + (idx === 0 ? ' active' : ''), role: 'tab', tabindex: idx === 0 ? '0' : '-1', 'aria-selected': idx === 0 ? 'true' : 'false', 'aria-controls': el.dataset.id ? 'tab-panel-' + el.dataset.id : undefined, style: 'display:inline-block; padding:2px 10px; border:1px solid; border-color:var(--sys-hilight) var(--sys-shadow) var(--sys-shadow) var(--sys-hilight); font-size:11px; margin-right:2px; cursor:default; background:var(--sys-face);', onclick: (e) => {
                                    e.stopPropagation();
                                    chooseListRow(t, msg.id, idx);
                                }}, it);
                                header.appendChild(t);
                                // The panel opens on the first tab, so name it now.
                                // Give the tab the id the panel references, so
                                // aria-labelledby names the panel by the tab
                                // (WCAG 4.1.2) instead of a copied caption.
                                if (el.dataset.id) {
                                    t.id = 'tab-' + el.dataset.id + '-' + idx;
                                    t.setAttribute('aria-controls', 'tab-panel-' + el.dataset.id);
                                }
                                if (idx === 0 && el.dataset.id) {
                                    const panel = document.getElementById('tab-panel-' + el.dataset.id);
                                    if (panel) { panel.setAttribute('aria-labelledby', t.id); panel.removeAttribute('aria-label'); }
                                }
                            });
                        }
                    } else if (el && el.tagName === 'SELECT') {
                        // ComboBox: fill options
                        const items = (msg.items || '').split('\n');
                        el.innerHTML = '';
                        items.forEach((it, idx) => {
                            const o = document.createElement('option');
                            o.value = String(idx);
                            o.textContent = it;
                            el.appendChild(o);
                        });
                        el.onchange = (e) => {
                            sendCommand(msg.id);
                            if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({type: 'listbox_select', id: msg.id, index: parseInt(e.target.value, 10) || 0}));
                        };
                    }
                } else if (msg.type === "set_control_checked") {
                    // Checkbox/radio checked state pushed from the backend.
                    const el = controlById(msg.id);
                    if (el && (el.type === 'checkbox' || el.type === 'radio')) {
                        el.checked = !!msg.checked;
                    }
                } else if (msg.type === "update_control_value" || msg.type === "update_control_range") {
                    // Progress-bar state: value (position) + range (min/max) per
                    // control id; fill width = (value - min) / (max - min).
                    const st = (controlRanges[msg.id] = controlRanges[msg.id] || {value: 0, min: 0, max: 100});
                    if (msg.type === "update_control_value") st.value = msg.value;
                    if (msg.type === "update_control_range") { st.min = msg.min; st.max = msg.max; }
                    const el = controlById(msg.id);
                    if (el) {
                        const fill = el.querySelector('.win2k-progress-fill');
                        if (fill) {
                            const span = (st.max - st.min) > 0 ? (st.max - st.min) : 1;
                            const pct = Math.max(0, Math.min(100, (st.value - st.min) * 100 / span));
                            fill.style.width = pct + '%';
                            el.setAttribute('aria-valuemin', String(st.min));
                            el.setAttribute('aria-valuemax', String(st.max));
                            // aria-valuenow is in the control's own units
                            // (min..max), not percent: value 50 of a 0..200
                            // range is 25% filled but valuenow must be 50.
                            const clampedValue = Math.max(st.min, Math.min(st.max, st.value));
                            el.setAttribute('aria-valuenow', String(clampedValue));
                            // valuenow is in guest units; a reader speaks the
                            // percent, which is the number that means something.
                            el.setAttribute('aria-valuetext', Math.round(pct) + ' percent');
                        }
                        const rangeEl = el.querySelector('input[type=range]');
                        if (rangeEl) {
                            rangeEl.value = st.value;
                            rangeEl.setAttribute('aria-valuetext', String(st.value));
                            const valEl = el.querySelector('.win2k-trackbar-val');
                            if (valEl) valEl.textContent = String(st.value);
                        }
                        const spinEl = el.querySelector('.win2k-updown-val');
                        if (spinEl) {
                            spinEl.textContent = String(st.value);
                            spinEl.setAttribute('aria-valuenow', String(st.value));
                            spinEl.setAttribute('aria-valuetext', String(st.value));
                            spinEl._spinValue = st.value;
                        }
                    }
                } else if (msg.type === "open_file_dialog") {
                    const isSave = msg.mode === 'save';
                    const dlgTitle = isSave ? 'Save As' : 'Open';
                    const dlgAction = isSave ? 'Save' : 'Open';
                    let currentPath = msg.path || 'Desktop';
                    let pathHistory = [];
                    const filenameInput = input({type: 'text', id: 'dialog_filename', class: 'win2k-edit', dir: 'auto',
                        'aria-describedby': 'dialog-name-error', 'aria-invalid': 'false'});
                    const nameErrorEl = div({class: 'dlg-error', id: 'dialog-name-error', role: 'alert', style: 'display:none;'});
                    filenameInput.addEventListener('input', hideNameError);
                    function showNameError(text) {
                        nameErrorEl.textContent = text;
                        nameErrorEl.style.display = 'block';
                        filenameInput.setAttribute('aria-invalid', 'true');
                        filenameInput.focus();
                    }
                    function hideNameError() {
                        nameErrorEl.style.display = 'none';
                        filenameInput.setAttribute('aria-invalid', 'false');
                    }
                    const fileListEl = div({class: 'win2k-edit comdlg-file-list', role: 'listbox', tabindex: '0', 'aria-label': 'Files'});
                    // The folder name is shown as the "Look in" value; a
                    // status role announces it when navigation changes it,
                    // so a screen-reader user hears which folder arrived.
                    const lookInLabel = div({id: 'dialog-lookin', class: 'win2k-edit comdlg-lookin', dir: 'auto', role: 'status', 'aria-labelledby': 'dialog-lookin-label'});
                    // The guest sends filter descriptions ("Text files (*.txt)"),
                    // so the pattern lives in the label and narrows the list here.
                    const filterOptions = (msg.filters && msg.filters.length > 0)
                        ? msg.filters.map(f => option(f))
                        : [option('All Files (*.*)')];
                    const ftSel = select({id: 'dialog_filetype', class: 'win2k-edit'}, ...filterOptions);
                    let listFolders = msg.folders || [];
                    let listFiles = msg.files || [];
                    // A browse request is in flight: the list must not keep
                    // showing the previous folder's entries under the new name,
                    // or the user opens a file from the wrong directory.
                    let listingPending = false;
                    const backBtn = button({type: 'button', class: 'comdlg-toolbar-btn', title: 'Go To Last Folder Visited',
                        'aria-label': 'Go To Last Folder Visited', onclick: () => navigateBack()}, img({src: "data:image/svg+xml;utf8,<svg viewBox='0 0 16 16' width='16' height='16' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <path d='M10 1L4 8l6 7v-3L7 8l3-4z' fill='%23FFFFFF' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M10 4L7 8l3 4v-1L8 8l2-1z' fill='%23808080'/></svg>", alt: '', width: 16, height: 16}));
                    const upBtn = button({type: 'button', class: 'comdlg-toolbar-btn', title: 'Up One Level',
                        'aria-label': 'Up One Level', onclick: () => navigateUp()}, img({src: "data:image/svg+xml;utf8,<svg viewBox='0 0 16 16' width='16' height='16' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <path d='M8 1L2 8h4v7h4V8h4z' fill='%23FFFFFF' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M8 4L5 8h2v5h2V8h2z' fill='%23D4D0C8'/></svg>", alt: '', width: 16, height: 16}));

                    function updateLookIn() {
                        // Show just the last folder name, like Windows does
                        const parts = currentPath.split('/');
                        lookInLabel.textContent = parts[parts.length - 1] || currentPath;
                    }
                    function updateToolbarState() {
                        const canBack = pathHistory.length > 0;
                        backBtn.style.opacity = canBack ? '1' : '0.5';
                        backBtn.style.pointerEvents = canBack ? 'auto' : 'none';
                        // A pointer-events-disabled button stays in the tab
                        // order and fires on Enter/Space; disable it for real
                        // so keyboard and AT see the same state (WCAG 4.1.2).
                        backBtn.disabled = !canBack;
                        // Disable Up when at root "Desktop"
                        const atRoot = currentPath === 'Desktop';
                        upBtn.style.opacity = atRoot ? '0.5' : '1';
                        upBtn.style.pointerEvents = atRoot ? 'none' : 'auto';
                        upBtn.disabled = atRoot;
                    }
                    // The rendered item for each name, and the one carrying the
                    // selection. A directory listing can run to thousands of
                    // entries, so selecting walks the map rather than querying
                    // every row the list holds.
                    const itemEls = new Map();
                    let selectedItemEl = null;
                    function markSelected(el) {
                        if (selectedItemEl === el) return;
                        if (selectedItemEl) {
                            selectedItemEl.classList.remove('selected');
                            selectedItemEl.setAttribute('aria-selected', 'false');
                        }
                        selectedItemEl = el;
                        if (el) {
                            el.classList.add('selected');
                            el.setAttribute('aria-selected', 'true');
                        }
                    }
                    function selectFile(f) {
                        filenameInput.value = f;
                        hideNameError();
                        markSelected(itemEls.get(f));
                    }
                    let fileOpenSent = false;
                    function openSelectedFile() {
                        // A double-click's second click and its dblclick both
                        // land here; send the choice once, like a launch.
                        if (fileOpenSent) return;
                        const f = filenameInput.value.trim();
                        // An empty name has nothing to open and nothing to
                        // explain itself, so say why instead of doing nothing.
                        if (!f) { showNameError(isSave
                            ? 'Type a file name to save.'
                            : 'Type a file name to open.'); return; }
                        hideNameError();
                        if (!ws || ws.readyState !== WebSocket.OPEN) {
                            showNameError('Not connected. The file was not opened.');
                            return;
                        }
                        fileOpenSent = true;
                        ws.send(JSON.stringify({ type: 'open_file', filename: f, dir: currentPath }));
                        hideDialog();
                    }
                    function navigateTo(newPath, record = true) {
                        if (record) pathHistory.push(currentPath);
                        currentPath = newPath;
                        updateLookIn();
                        updateToolbarState();
                        updatePlaceState();
                        filenameInput.value = '';
                        hideNameError();
                        // Show the browse in progress instead of the folder just left.
                        listingPending = true;
                        listFolders = [];
                        listFiles = [];
                        renderFileList();
                        // Request listing; offline would wait forever.
                        if (!ws || ws.readyState !== WebSocket.OPEN) {
                            listingPending = false;
                            listFolders = [];
                            listFiles = [];
                            renderFileList();
                            reportDisconnected('The folder was not opened.');
                            return;
                        }
                        ws.send(JSON.stringify({ type: 'browse_directory', path: newPath }));
                    }
                    function navigateBack() {
                        if (pathHistory.length === 0) return;
                        navigateTo(pathHistory.pop(), false);
                    }
                    function navigateUp() {
                        const parts = currentPath.split('/');
                        if (parts.length <= 1) return; // Already at root
                        const parentPath = parts.slice(0, -1).join('/');
                        navigateTo(parentPath);
                    }
                    // The patterns depend only on the "Files of type" selection,
                    // so they are compiled when it changes instead of once per
                    // name. A directory of a few thousand files used to rebuild
                    // the same handful of expressions that many times on every
                    // filter change and every listing, on the main thread.
                    let filterSource = null;
                    let filterRegexps = [];
                    function activeFilter() {
                        const value = ftSel.value || '';
                        if (value === filterSource) return filterRegexps;
                        filterSource = value;
                        const paren = /\(([^)]*)\)/.exec(value);
                        filterRegexps = (paren ? paren[1].split(';').map(p => p.trim()).filter(Boolean) : [])
                            .map(p => new RegExp('^' + p.normalize('NFC').toLowerCase()
                                .replace(/[.+^${}()|[\]\\]/g, '\\$&')
                                .replace(/\*/g, '.*')
                                .replace(/\?/g, '.') + '$'));
                        return filterRegexps;
                    }
                    /** Does a name pass the active "Files of type" description?
                     * The pattern list is the parenthesized part, e.g.
                     * "Text files (*.txt;*.asc)". A description without one
                     * (or "*.*") shows everything. */
                    function filterMatches(name) {
                        const patterns = activeFilter();
                        if (patterns.length === 0) return true;
                        const lower = name.normalize('NFC').toLowerCase();
                        return patterns.some(re => re.test(lower));
                    }
                    function renderFileList() {
                        fileListEl.innerHTML = '';
                        itemEls.clear();
                        selectedItemEl = null;
                        if (listingPending) {
                            van.add(fileListEl, div({class: 'comdlg-empty'}, 'Please wait…'));
                            return;
                        }
                        const files = listFiles.filter(filterMatches);
                        if (listFolders.length === 0 && files.length === 0) {
                            // An empty folder and a filter that matches nothing are
                            // different situations, so they say so.
                            van.add(fileListEl, div({class: 'comdlg-empty'},
                                listFiles.length === 0
                                    ? 'This folder is empty.'
                                    : 'No files match the selected type.'));
                            return;
                        }
                        // Folders are places, not files, so a filter never hides them.
                        // Second click on selected row opens it.
                        listFolders.forEach(f => {
                            const item = div({
                                class: 'file-item',
                                role: 'option',
                                tabindex: '-1',
                                'aria-selected': 'false',
                                dir: 'auto',
                                'data-name': f,
                                'data-type': 'folder',
                                title: 'Select, then click again (or double-click) to open ' + f,
                                onclick: () => {
                                    if (selectedItemEl === item) { navigateTo(currentPath + '/' + f); return; }
                                    selectFile(f);
                                },
                                ondblclick: () => navigateTo(currentPath + '/' + f)
                            }, img({src: folderIconSrc, alt: '', width: 16, height: 16}), span({class: 'file-item-name'}, f));
                            van.add(fileListEl, item);
                            itemEls.set(f, item);
                        });
                        files.forEach(f => {
                            const item = div({
                                class: 'file-item',
                                role: 'option',
                                tabindex: '-1',
                                'aria-selected': 'false',
                                dir: 'auto',
                                'data-name': f,
                                'data-type': 'file',
                                title: 'Select, then click again (or double-click) to open ' + f,
                                onclick: () => {
                                    if (selectedItemEl === item) { selectFile(f); openSelectedFile(); return; }
                                    selectFile(f);
                                },
                                ondblclick: () => { selectFile(f); openSelectedFile(); }
                            }, img({src: fileIconSrc, alt: '', width: 16, height: 16}), span({class: 'file-item-name'}, f));
                            van.add(fileListEl, item);
                            itemEls.set(f, item);
                        });
                    }
                    ftSel.addEventListener('change', renderFileList);
                    window._fileDialogUpdate = function(folders, files, path) {
                        if (path !== undefined) currentPath = path;
                        listingPending = false;
                        listFolders = folders || [];
                        listFiles = files || [];
                        renderFileList();
                        updateLookIn();
                        updateToolbarState();
                        updatePlaceState();
                    };
                    renderFileList();
                    updateLookIn();
                    updateToolbarState();
                    // The guest browses drive_c/Desktop, so only that place has
                    // a backing path. The other Win2K places are not listed.
                    const placeItems = [];
                    function makePlace(title, iconSrc, targetPath) {
                        const el = button({type: 'button',
                            class: 'comdlg-place-item', title: title, dir: 'auto',
                            'aria-pressed': 'false',
                            onclick: () => { if (currentPath !== targetPath) navigateTo(targetPath); }
                        }, img({src: iconSrc, alt: '', width: 24, height: 24}), span(title));
                        placeItems.push({el: el, path: targetPath});
                        return el;
                    }
                    function updatePlaceState() {
                        placeItems.forEach(p => {
                            const here = currentPath === p.path;
                            p.el.classList.toggle('active', here);
                            p.el.setAttribute('aria-pressed', here ? 'true' : 'false');
                        });
                    }
                    showDialog(dlgTitle,
                        div({class: 'comdlg-body'},
                            div({class: 'comdlg-toolbar-row'},
                                label({for: 'dialog-lookin', id: 'dialog-lookin-label'}, 'Look ', u('i'), 'n:'),
                                lookInLabel,
                                div({class: 'comdlg-toolbar-btns'},
                                    backBtn,
                                    upBtn)),
                            div({class: 'comdlg-main'},
                                div({class: 'comdlg-places-bar'},
                                    makePlace('Desktop', "data:image/svg+xml;utf8,<svg viewBox='0 0 24 24' width='24' height='24' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <rect x='2' y='2' width='20' height='15' fill='%233A6EA5' stroke='%23404040' stroke-width='1'/> <rect x='3' y='3' width='18' height='11' fill='%230A246A'/> <rect x='3' y='3' width='18' height='1' fill='%232F5D8A'/> <rect x='5' y='6' width='8' height='2' fill='%238BAC0F'/> <path d='M10 17h4v2h-4z' fill='%23D4D0C8' stroke='%23404040' stroke-width='1'/> <path d='M6 20h12v1H6zM6 19h1v2H6zM17 19h1v2h-1z' fill='%23808080'/> <path d='M6 20h1v1H6zM17 20h1v1h-1z' fill='%23FFFFFF'/></svg>", 'Desktop')),
                                fileListEl),
                            div({class: 'comdlg-bottom-row'},
                                label({for: 'dialog_filename'}, 'File ', u('n'), 'ame:'),
                                filenameInput,
                                button({class: 'win2k-button', 'data-dialog-default': '', onclick: () => {
                                    // If a folder name is typed, navigate into it
                                    const val = filenameInput.value.trim();
                                    const folderItem = itemEls.get(val);
                                    if (folderItem && folderItem.dataset.type === 'folder') {
                                        navigateTo(currentPath + '/' + val);
                                        return;
                                    }
                                    openSelectedFile();
                                }}, dlgAction)),
                            nameErrorEl,
                            div({class: 'comdlg-bottom-row'},
                                label({for: 'dialog_filetype'}, isSave ? ['Save as ', u('t'), 'ype:'] : ['Files of ', u('t'), 'ype:']),
                                ftSel,
                                button({class: 'win2k-button', onclick: () => closeDialog()}, 'Cancel'))), true
                    );
                    setDialogWidth(475);
                    updatePlaceState();
                } else if (msg.type === "directory_listing") {
                    // Server response to browse_directory — update the file dialog
                    if (window._fileDialogUpdate) {
                        window._fileDialogUpdate(msg.folders, msg.files, msg.path);
                    }
                } else if (msg.type === "open_font_dialog") {
                    const fonts = [
                        'Arial', 'Arial Black', 'Comic Sans MS', 'Courier New',
                        'Fixedsys', 'Georgia', 'Impact', 'Lucida Console',
                        'Microsoft Sans Serif', 'MS Sans Serif', 'Palatino Linotype',
                        'System', 'Tahoma', 'Terminal', 'Times New Roman',
                        'Trebuchet MS', 'Verdana'
                    ];
                    const styles = ['Regular', 'Italic', 'Bold', 'Bold Italic'];
                    const sizes = [8, 9, 10, 11, 12, 14, 16, 18, 20, 22, 24, 26, 28, 36, 48, 72];
                    let selFont = msg.face || 'Lucida Console';
                    let selSize = msg.size || 10;
                    let selBold = msg.bold || false;
                    let selItalic = msg.italic || false;
                    function getStyleIdx() {
                        if (selBold && selItalic) return 3;
                        if (selBold) return 2;
                        if (selItalic) return 1;
                        return 0;
                    }
                    const fontErrorEl = div({class: 'dlg-error', id: 'font-error', role: 'alert', style: 'display:none;'}, '');
                    const fontInput = input({type: 'text', class: 'win2k-edit', id: 'fontdlg-font-input', value: selFont, 'aria-describedby': 'font-error', 'aria-invalid': 'false', style: 'width:160px; min-height:24px;'});
                    const styleInput = input({type: 'text', class: 'win2k-edit', id: 'fontdlg-style-input', value: styles[getStyleIdx()], style: 'width:100px; min-height:24px;'});
                    const sizeInput = input({type: 'text', class: 'win2k-edit', id: 'fontdlg-size-input', value: String(selSize), inputmode: 'numeric', 'aria-describedby': 'font-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
                    function showFontError(text, el) {
                        fontErrorEl.textContent = text;
                        fontErrorEl.style.display = 'block';
                        [fontInput, sizeInput].forEach(x => x.setAttribute('aria-invalid', x === el ? 'true' : 'false'));
                        el.focus();
                    }
                    function hideFontError() {
                        fontErrorEl.style.display = 'none';
                        fontInput.setAttribute('aria-invalid', 'false');
                        sizeInput.setAttribute('aria-invalid', 'false');
                    }
                    const previewEl = div({class: 'fontdlg-preview', style: 'min-height:60px;'}, 'AaBbYyZz');
                    function updatePreview() {
                        previewEl.style.fontFamily = "'" + selFont + "', sans-serif";
                        previewEl.style.fontSize = Math.min(selSize, 48) + 'pt';
                        previewEl.style.fontWeight = selBold ? 'bold' : 'normal';
                        previewEl.style.fontStyle = selItalic ? 'italic' : 'normal';
                    }
                    function selectListItem(listEl, value) {
                        listEl.querySelectorAll('.fontdlg-list-item').forEach(el => {
                            const on = el.textContent === String(value);
                            el.classList.toggle('selected', on);
                            el.setAttribute('aria-selected', on ? 'true' : 'false');
                            if (on) {
                                // Keep the activedescendant in step with the
                                // chosen row, from typing or pointer as well
                                // as arrows, so the next arrow starts there.
                                if (!el.id) el.id = 'fontdlg-opt-' + Math.random().toString(36).slice(2, 9) + '-' + [...listEl.children].indexOf(el);
                                listEl.setAttribute('aria-activedescendant', el.id);
                                el.scrollIntoView({block: 'nearest'});
                            }
                        });
                    }
                    // Font list. The options carry aria-activedescendant via
                    // the listbox container: keyboard focus stays on the
                    // listbox and arrows move the active descendant, which
                    // is the pattern the file list below uses through
                    // onListKey. Enter picks the option under the descendant.
                    const fontListEl = div({class: 'fontdlg-list', role: 'listbox', tabindex: '0', 'aria-label': 'Font', style: 'width:160px;'});
                    const fontListKey = makeListboxKey(fontListEl, (el) => {
                        const v = el.textContent;
                        selFont = v;
                        fontInput.value = v;
                        selectListItem(fontListEl, v);
                        updatePreview();
                    });
                    fontListEl.addEventListener('keydown', fontListKey);
                    fonts.forEach(f => {
                        van.add(fontListEl, div({id: 'fontdlg-font-' + f.replace(/[^A-Za-z0-9_-]/g, ''), class: 'fontdlg-list-item' + (f === selFont ? ' selected' : ''), role: 'option', tabindex: '-1', 'aria-selected': f === selFont ? 'true' : 'false', onclick: () => {
                            selFont = f;
                            fontInput.value = f;
                            selectListItem(fontListEl, f);
                            updatePreview();
                        }}, f));
                    });
                    // Style list
                    const styleListEl = div({class: 'fontdlg-list', role: 'listbox', tabindex: '0', 'aria-label': 'Font style', style: 'width:100px;'});
                    const styleListKey = makeListboxKey(styleListEl, (el) => {
                        const i = styles.indexOf(el.textContent);
                        if (i < 0) return;
                        selBold = (i === 2 || i === 3);
                        selItalic = (i === 1 || i === 3);
                        styleInput.value = styles[i];
                        selectListItem(styleListEl, styles[i]);
                        updatePreview();
                    });
                    styleListEl.addEventListener('keydown', styleListKey);
                    styles.forEach((s, i) => {
                        van.add(styleListEl, div({id: 'fontdlg-style-' + s.replace(/[^A-Za-z0-9_-]/g, ''), class: 'fontdlg-list-item' + (i === getStyleIdx() ? ' selected' : ''), role: 'option', tabindex: '-1', 'aria-selected': i === getStyleIdx() ? 'true' : 'false', onclick: () => {
                            selBold = (i === 2 || i === 3);
                            selItalic = (i === 1 || i === 3);
                            styleInput.value = s;
                            selectListItem(styleListEl, s);
                            updatePreview();
                        }}, s));
                    });
                    // Size list
                    const sizeListEl = div({class: 'fontdlg-list', role: 'listbox', tabindex: '0', 'aria-label': 'Size', style: 'width:50px;'});
                    const sizeListKey = makeListboxKey(sizeListEl, (el) => {
                        selSize = parseInt(el.textContent) || selSize;
                        sizeInput.value = String(selSize);
                        selectListItem(sizeListEl, String(selSize));
                        updatePreview();
                    });
                    sizeListEl.addEventListener('keydown', sizeListKey);
                    sizes.forEach(sz => {
                        van.add(sizeListEl, div({id: 'fontdlg-size-' + sz, class: 'fontdlg-list-item' + (sz === selSize ? ' selected' : ''), role: 'option', tabindex: '-1', 'aria-selected': sz === selSize ? 'true' : 'false', onclick: () => {
                            selSize = sz;
                            sizeInput.value = String(sz);
                            selectListItem(sizeListEl, String(sz));
                            updatePreview();
                        }}, String(sz)));
                    });
                    sizeInput.addEventListener('change', () => {
                        const raw = String(sizeInput.value).trim();
                        const v = /^[+-]?\d+$/.test(raw) ? parseInt(raw, 10) : NaN;
                        if (v >= 1 && v <= 72) {
                            selSize = v; hideFontError();
                            selectListItem(sizeListEl, String(v)); updatePreview();
                        } else {
                            // Name the fix instead of silently reverting:
                            // the typed text looked accepted until it vanished.
                            showFontError('Enter a size from 1 to 72.', sizeInput);
                            sizeInput.value = String(selSize);
                        }
                    });
                    sizeInput.addEventListener('input', hideFontError);
                    fontInput.addEventListener('change', () => {
                        if (!fontInput.value.trim()) {
                            fontInput.value = selFont;
                            showFontError('Type a font name.', fontInput);
                            return;
                        }
                        hideFontError();
                        selFont = fontInput.value.trim();
                        selectListItem(fontListEl, selFont);
                        updatePreview();
                    });
                    // The style box accepts the same four names the list offers;
                    // an unknown name reverts to the selection it came from.
                    styleInput.addEventListener('change', () => {
                        const i = styles.indexOf(styleInput.value.trim());
                        if (i < 0) { styleInput.value = styles[getStyleIdx()]; return; }
                        selBold = (i === 2 || i === 3);
                        selItalic = (i === 1 || i === 3);
                        selectListItem(styleListEl, styles[i]);
                        updatePreview();
                    });
                    function onOK() {
                        // Re-read the typed boxes: Enter on OK does not fire
                        // 'change' first, so the selection variables alone
                        // used to submit the previous font/size the user
                        // believed they had replaced.
                        const face = fontInput.value.trim();
                        if (!face) { showFontError('Type a font name.', fontInput); return; }
                        selFont = face;
                        const rawSize = String(sizeInput.value).trim();
                        const n = /^[+-]?\d+$/.test(rawSize) ? parseInt(rawSize, 10) : NaN;
                        if (!(n >= 1 && n <= 72)) {
                            sizeInput.value = String(selSize);
                            showFontError('Enter a size from 1 to 72.', sizeInput);
                            return;
                        }
                        selSize = n;
                        hideFontError();
                        const si = styles.indexOf(styleInput.value.trim());
                        if (si >= 0) {
                            selBold = (si === 2 || si === 3);
                            selItalic = (si === 1 || si === 3);
                        }
                        if (!ws || ws.readyState !== WebSocket.OPEN) {
                            reportDisconnected('The font was not chosen.');
                            return;
                        }
                        ws.send(JSON.stringify({ type: 'font_chosen', face: selFont, size: selSize, bold: selBold, italic: selItalic }));
                        hideDialog();
                    }
                    updatePreview();
                    showDialog('Font',
                        div({class: 'fontdlg-body'},
                            div({class: 'fontdlg-col-row'},
                                div({class: 'fontdlg-col', style: 'flex:1;'},
                                    label({for: 'fontdlg-font-input'}, 'Font:'), fontInput, fontListEl),
                                div({class: 'fontdlg-col'},
                                    label({for: 'fontdlg-style-input'}, 'Font st' + 'yle:'), styleInput, styleListEl),
                                div({class: 'fontdlg-col'},
                                    label({for: 'fontdlg-size-input'}, 'Size:'), sizeInput, sizeListEl)),
                            fontErrorEl,
                            div({style: 'display:flex; gap:8px; align-items:flex-start; margin-bottom:8px;'},
                                fieldset({style: 'border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow); margin:0; padding:4px 8px; flex:1;'},
                                    legend({style: 'font-size:11px; padding:0 4px;'}, 'Sample'),
                                    previewEl),
                                div({style: 'display:flex; flex-direction:column; gap:4px;'},
                                    button({class: 'win2k-button', style: 'min-width:73px;', 'data-dialog-default': '', onclick: onOK}, 'OK'),
                                    button({class: 'win2k-button', style: 'min-width:73px;', onclick: () => closeDialog()}, 'Cancel')))), true
                    );
                    setDialogWidth(440);
                    // Scroll to initial selections. This also seeds each
                    // listbox's aria-activedescendant, which must be set
                    // before the dialog takes focus, not 50ms after it.
                    selectListItem(fontListEl, selFont);
                    selectListItem(styleListEl, styles[getStyleIdx()]);
                    selectListItem(sizeListEl, String(selSize));
                } else if (msg.type === "show_print_dialog") {
                    let fromPage = msg.from || 1;
                    let toPage = msg.to || 1;
                    let copies = msg.copies || 1;
                    const minPage = msg.min || 1;
                    const maxPage = msg.max || 100;
                    const fromInput = input({type: 'text', class: 'win2k-edit', id: 'print-from-input', value: String(fromPage), inputmode: 'numeric', 'aria-describedby': 'print-range-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
                    const toInput = input({type: 'text', class: 'win2k-edit', id: 'print-to-input', value: String(toPage), inputmode: 'numeric', 'aria-describedby': 'print-range-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
                    const copiesInput = input({type: 'text', class: 'win2k-edit', id: 'print-copies-input', value: String(copies), inputmode: 'numeric', 'aria-describedby': 'print-range-error', 'aria-invalid': 'false', style: 'width:50px; min-height:24px;'});
                    const rangeError = div({class: 'dlg-error', id: 'print-range-error', role: 'alert', style: 'display:none;'}, 'The "To" page cannot be before the "From" page.');
                    // Whole-field parse: "2x" must not print from page 2 and
                    // "07" must print from 7, not parse as something else.
                    // The 'change' handlers below only preview; Print
                    // re-reads every field, so typing without leaving the
                    // field (Enter on the default button) cannot submit
                    // stale numbers the user never saw validated.
                    function parseWholeInt(raw) {
                        const t = String(raw).trim();
                        return /^[+-]?\d+$/.test(t) ? parseInt(t, 10) : NaN;
                    }
                    function refreshRangeError() {
                        const bad = fromPage > toPage;
                        rangeError.textContent = 'The "To" page cannot be before the "From" page.';
                        rangeError.style.display = bad ? 'block' : 'none';
                        fromInput.setAttribute('aria-invalid', bad ? 'true' : 'false');
                        toInput.setAttribute('aria-invalid', bad ? 'true' : 'false');
                        if (bad) fromInput.focus();
                        return bad;
                    }
                    function numField(el, label, fallback, lo, hi) {
                        const n = parseWholeInt(el.value);
                        if (isNaN(n)) {
                            rangeError.textContent = 'Enter a number for ' + label + '.';
                            rangeError.style.display = 'block';
                            el.setAttribute('aria-invalid', 'true');
                            el.value = String(fallback);
                            el.focus();
                            return null;
                        }
                        el.setAttribute('aria-invalid', 'false');
                        return Math.max(lo, Math.min(n, hi));
                    }
                    fromInput.addEventListener('change', () => { const v = numField(fromInput, 'From', fromPage, minPage, maxPage); if (v !== null) { fromPage = v; fromInput.value = String(v); refreshRangeError(); } });
                    toInput.addEventListener('change', () => { const v = numField(toInput, 'To', toPage, minPage, maxPage); if (v !== null) { toPage = v; toInput.value = String(v); refreshRangeError(); } });
                    copiesInput.addEventListener('change', () => { const v = numField(copiesInput, 'Copies', copies, 1, 999); if (v !== null) { copies = v; copiesInput.value = String(v); refreshRangeError(); } });
                    function readPrintFields() {
                        const f = numField(fromInput, 'From', fromPage, minPage, maxPage);
                        if (f !== null) { fromPage = f; fromInput.value = String(f); }
                        const t = numField(toInput, 'To', toPage, minPage, maxPage);
                        if (t !== null) { toPage = t; toInput.value = String(t); }
                        const c = numField(copiesInput, 'Copies', copies, 1, 999);
                        if (c !== null) { copies = c; copiesInput.value = String(c); }
                        return f !== null && t !== null && c !== null && !refreshRangeError();
                    }
                    showDialog('Print',
                        div({class: 'fontdlg-body'},
                            div({class: 'fontdlg-col-row', style: 'align-items:flex-end; gap:10px; padding:8px 0;'},
                                div({class: 'fontdlg-col'}, label({for: 'print-from-input'}, 'From:'), fromInput),
                                div({class: 'fontdlg-col'}, label({for: 'print-to-input'}, 'To:'), toInput),
                                div({class: 'fontdlg-col'}, label({for: 'print-copies-input'}, 'Copies:'), copiesInput)),
                            rangeError,
                            div({style: 'display:flex; justify-content:flex-end; gap:8px; margin-top:10px;'},
                                button({class: 'win2k-button', style: 'min-width:73px;', 'data-dialog-default': '', onclick: () => {
                                    if (!readPrintFields()) return;
                                    if (!ws || ws.readyState !== WebSocket.OPEN) {
                                        reportDisconnected('The print settings were not sent.');
                                        return;
                                    }
                                    ws.send(JSON.stringify({ type: 'print_chosen', from: fromPage, to: toPage, copies: copies }));
                                    hideDialog();
                                }}, 'Print'),
                                button({class: 'win2k-button', style: 'min-width:73px;', onclick: () => closeDialog()}, 'Cancel'))), true
                    );
                    setDialogWidth(360);
                } else if (msg.type === "show_page_setup_dialog") {
                    let left = msg.left || 1000;
                    let top = msg.top || 1000;
                    let right = msg.right || 1000;
                    let bottom = msg.bottom || 1000;
                    let paperW = msg.paperW || 8500;
                    let paperH = msg.paperH || 11000;
                    let orientation = msg.orientation || 0;
                    const units = msg.units || '0.001 in';
                    const marginError = div({class: 'dlg-error', id: 'ps-margin-error', role: 'alert', style: 'display:none;'}, '');
                    // Same inline-error pattern as the Print dialog's page
                    // fields: a non-number or negative margin names the
                    // field and restores it, instead of silently snapping
                    // back to the old value with no cue which box was wrong.
                    // Whole-field parse, re-run on OK just like Print: a
                    // margin typed straight into OK (Enter) never saw the
                    // 'change' preview and used to submit the stale value.
                    function marginField(el, label, fallback) {
                        const raw = String(el.value).trim();
                        const n = /^[+-]?\d+$/.test(raw) ? parseInt(raw, 10) : NaN;
                        if (isNaN(n) || n < 0) {
                            marginError.textContent = 'Enter a number 0 or more for ' + label + '.';
                            marginError.style.display = 'block';
                            el.setAttribute('aria-invalid', 'true');
                            el.value = String(fallback);
                            el.focus();
                            return null;
                        }
                        el.setAttribute('aria-invalid', 'false');
                        marginError.style.display = 'none';
                        return n;
                    }
                    function readMarginFields() {
                        // Sequential, not an array literal: a valid field
                        // after the bad one must not hide its error again.
                        const l = marginField(leftEl, 'Left', left);
                        if (l === null) return false;
                        const t = marginField(topEl, 'Top', top);
                        if (t === null) return false;
                        const r = marginField(rightEl, 'Right', right);
                        if (r === null) return false;
                        const b = marginField(bottomEl, 'Bottom', bottom);
                        if (b === null) return false;
                        left = l; top = t; right = r; bottom = b;
                        leftEl.value = String(left); topEl.value = String(top);
                        rightEl.value = String(right); bottomEl.value = String(bottom);
                        return true;
                    }
                    const leftEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-left-input', value: String(left), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
                    leftEl.addEventListener('change', () => { const v = marginField(leftEl, 'Left', left); if (v !== null) { left = v; leftEl.value = String(v); } });
                    const topEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-top-input', value: String(top), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
                    topEl.addEventListener('change', () => { const v = marginField(topEl, 'Top', top); if (v !== null) { top = v; topEl.value = String(v); } });
                    const rightEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-right-input', value: String(right), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
                    rightEl.addEventListener('change', () => { const v = marginField(rightEl, 'Right', right); if (v !== null) { right = v; rightEl.value = String(v); } });
                    const bottomEl = input({type: 'text', inputmode: 'numeric', class: 'win2k-edit', id: 'ps-bottom-input', value: String(bottom), 'aria-describedby': 'ps-margin-error', 'aria-invalid': 'false', style: 'width:70px; min-height:24px;'});
                    bottomEl.addEventListener('change', () => { const v = marginField(bottomEl, 'Bottom', bottom); if (v !== null) { bottom = v; bottomEl.value = String(v); } });
                    // Seeded from the dialog's own orientation, the way the
                    // margin fields are: unchecked always opened portrait,
                    // so a landscape setup reaching OK un-touched flipped
                    // back to portrait with nothing on screen saying so.
                    const landscapeChk = input({type: 'checkbox', id: 'ps-landscape', checked: orientation ? true : undefined, style: 'margin-right:4px;',
                        onchange: (e) => { orientation = e.target.checked ? 1 : 0; }});
                    showDialog('Page Setup',
                        div({class: 'fontdlg-body'},
                            div({style: 'font-size:11px; margin-bottom:6px;'}, 'Margins (' + units + '):'),
                            div({class: 'fontdlg-col-row', style: 'align-items:flex-end; gap:10px; margin-bottom:10px;'},
                                div({class: 'fontdlg-col'}, label({for: 'ps-left-input'}, 'Left:'), leftEl),
                                div({class: 'fontdlg-col'}, label({for: 'ps-top-input'}, 'Top:'), topEl),
                                div({class: 'fontdlg-col'}, label({for: 'ps-right-input'}, 'Right:'), rightEl),
                                div({class: 'fontdlg-col'}, label({for: 'ps-bottom-input'}, 'Bottom:'), bottomEl)),
                            marginError,
                            div({style: 'font-size:11px; margin-bottom:6px;'}, 'Orientation:'),
                            div({style: 'display:flex; align-items:center; gap:6px; margin-bottom:10px;'},
                                landscapeChk, label({for: 'ps-landscape'}, 'Landscape')),
                            div({style: 'display:flex; justify-content:flex-end; gap:8px;'},
                                button({class: 'win2k-button', style: 'min-width:73px;', 'data-dialog-default': '', onclick: () => {
                                    if (!readMarginFields()) return;
                                    if (!ws || ws.readyState !== WebSocket.OPEN) {
                                        reportDisconnected('The page setup was not sent.');
                                        return;
                                    }
                                    ws.send(JSON.stringify({ type: 'page_setup_chosen',
                                        left: left, top: top, right: right, bottom: bottom,
                                        paperW: paperW, paperH: paperH, orientation: orientation }));
                                    hideDialog();
                                }}, 'OK'),
                                button({class: 'win2k-button', style: 'min-width:73px;', onclick: () => closeDialog()}, 'Cancel'))), true
                    );
                    setDialogWidth(420);
                } else if (msg.type === "open_find_dialog") {
                    const isReplace = msg.mode === 'replace';
                    const dialogTitle = isReplace ? 'Replace' : 'Find';
                    let findText = msg.findText || '';
                    let replaceText = msg.replaceText || '';
                    let matchCase = false;
                    let searchDown = true;
                    // min-height matches every other host dialog field: the
                    // 20px default sat under the 24px target floor (WCAG 2.5.8).
                    const findInput = input({type: 'text', value: findText, style: 'width:100%; min-height:24px;', id: 'find-input',
                        oninput: (e) => { findText = e.target.value; }});
                    const replaceInput = input({type: 'text', value: replaceText, style: 'width:100%; min-height:24px;', id: 'replace-input',
                        oninput: (e) => { replaceText = e.target.value; }});
                    const matchCaseCheck = input({type: 'checkbox', id: 'find-match-case',
                        onchange: (e) => { matchCase = e.target.checked; }});
                    // An empty search used to POST anyway: "Find Next" with
                    // no text did nothing visible, so the user could not
                    // tell an empty field from a failed search. Name it in
                    // place, the way the file/print dialogs do, and keep
                    // focus there so typing the text is the next action.
                    const findError = div({class: 'dlg-error', id: 'find-error', role: 'alert', style: 'display:none;'}, 'Type text to find.');
                    findInput.setAttribute('aria-describedby', 'find-error');
                    findInput.addEventListener('input', () => {
                        findError.style.display = 'none';
                        findInput.setAttribute('aria-invalid', 'false');
                    });
                    function sendFindAction(action) {
                        if (action !== 'close' && findText.trim() === '') {
                            findError.style.display = 'block';
                            findInput.setAttribute('aria-invalid', 'true');
                            findInput.focus();
                            return false;
                        }
                        if (!ws || ws.readyState !== 1) {
                            reportDisconnected('The command was not sent.');
                            return false;
                        }
                        ws.send(JSON.stringify({
                            type: 'find_action', action: action,
                            findText: findText, replaceText: replaceText,
                            matchCase: matchCase, searchDown: searchDown
                        }));
                        return true;
                    }
                    // The find dialog is the guest's, so closing it reports a
                    // close the way its own Cancel button does.
                    function closeFindDialog() {
                        if (sendFindAction('close')) hideDialog();
                    }
                    const replaceRow = isReplace ? div({style: 'display:flex; align-items:center; gap:8px; margin-bottom:8px;'},
                        label({for: 'replace-input', style: 'min-width:80px;'}, 'Replace with:'), replaceInput) : null;
                    const replaceButtons = isReplace ? [
                        button({class: 'win2k-button', style: 'min-width:80px;', onclick: () => sendFindAction('replace')}, 'Replace'),
                        button({class: 'win2k-button', style: 'min-width:80px;', onclick: () => sendFindAction('replace_all')}, 'Replace All')
                    ] : [];
                    showDialog(dialogTitle,
                        div({style: 'display:flex; gap:12px;'},
                            div({style: 'flex:1;'},
                                div({style: 'display:flex; align-items:center; gap:8px; margin-bottom:8px;'},
                                    label({for: 'find-input', style: 'min-width:80px;'}, 'Find what:'), findInput),
                                findError,
                                replaceRow ? replaceRow : '',
                                div({style: 'display:flex; align-items:center; gap:16px; margin-top:4px;'},
                                    div({style: 'display:flex; align-items:center; gap:4px;'}, matchCaseCheck, label({for: 'find-match-case'}, 'Match case')),
                                    !isReplace ? fieldset({style: 'border:1px solid; border-color:var(--sys-shadow) var(--sys-hilight) var(--sys-hilight) var(--sys-shadow); margin:0; padding:4px 8px;'},
                                        legend({style: 'font-size:11px; padding:0 4px;'}, 'Direction'),
                                        div({style: 'display:flex; gap:12px;'},
                                            div({}, input({type: 'radio', name: 'find-dir', id: 'find-up',
                                                onchange: () => { searchDown = false; }}), label({for: 'find-up'}, 'Up')),
                                            div({}, input({type: 'radio', name: 'find-dir', id: 'find-down', checked: true,
                                                onchange: () => { searchDown = true; }}), label({for: 'find-down'}, 'Down'))
                                        )) : '')),
                            div({style: 'display:flex; flex-direction:column; gap:4px;'},
                                button({class: 'win2k-button', style: 'min-width:80px;', 'data-dialog-default': '', onclick: () => sendFindAction('find_next')}, 'Find Next'),
                                ...replaceButtons,
                                button({class: 'win2k-button', style: 'min-width:80px;', onclick: closeFindDialog}, 'Cancel'))), true
                    );
                    dialogCancel = closeFindDialog;
                    setDialogWidth(isReplace ? 420 : 380);
                } else if (msg.type === "close_dialog" || msg.type === "close_find_dialog") {
                    hideDialog();
                } else if (msg.type === "set_edit_font") {
                    // Apply font to a child control by hwnd, fallback to #edit-control
                    let el = Array.from(document.querySelectorAll('[data-hwnd]')).find(e => e.dataset.hwnd == msg.hwnd);
                    if (!el) el = gid('edit-control');
                    if (el) {
                        el.style.fontFamily = "'" + msg.face + "', monospace";
                        el.style.fontSize = msg.size + 'pt';
                        el.style.fontWeight = msg.bold ? 'bold' : 'normal';
                        el.style.fontStyle = msg.italic ? 'italic' : 'normal';
                    }
                } else if (msg.type === "edit_setsel") {
                    // EM_SETSEL: set textarea selection
                    const el = gid('edit-control');
                    if (el) {
                        const start = msg.start < 0 ? 0 : msg.start;
                        const end = msg.end < 0 ? el.value.length : Math.min(msg.end, el.value.length);
                        el.setSelectionRange(start, end);
                        el.focus();
                    }
                } else if (msg.type === "edit_replacesel") {
                    // EM_REPLACESEL: replace selected text
                    const el = gid('edit-control');
                    if (el) {
                        const start = el.selectionStart;
                        const end = el.selectionEnd;
                        const before = el.value.substring(0, start);
                        const after = el.value.substring(end);
                        const newText = msg.text || '';
                        el.value = before + newText + after;
                        el.setSelectionRange(start + newText.length, start + newText.length);
                    }
                } else if (msg.type === "edit_undo") {
                    const el = gid('edit-control');
                    if (el) {
                        el.focus();
                        document.execCommand('undo');
                    }
                } else if (msg.type === "edit_scrollcaret") {
                    const el = gid('edit-control');
                    if (el) {
                        // Scroll textarea to make caret visible
                        const pos = el.selectionEnd;
                        el.blur();
                        el.focus();
                        el.setSelectionRange(pos, pos);
                    }
                } else if (msg.type === "enable_menu_item") {
                    // EnableMenuItem: add/remove .disabled class from menu items
                    document.querySelectorAll('[data-cmd-id]').forEach(item => {
                        if (item.dataset.cmdId != msg.id) return;
                        if (msg.enabled) {
                            item.classList.remove('disabled');
                            item.setAttribute('aria-disabled', 'false');
                        } else {
                            item.classList.add('disabled');
                            item.setAttribute('aria-disabled', 'true');
                        }
                    });
                    // Also update currentMenuData for persistence
                    if (currentMenuData) {
                        function updateMenuEnabled(items, id, enabled) {
                            for (const item of items) {
                                if (item.id === id) {
                                    if (enabled) {
                                        item.flags = (item.flags || 0) & ~0x0003;
                                    } else {
                                        item.flags = (item.flags || 0) | 0x0001;
                                    }
                                }
                                if (item.popup) updateMenuEnabled(item.popup, id, enabled);
                            }
                        }
                        updateMenuEnabled(currentMenuData, msg.id, msg.enabled);
                    }
                } else if (msg.type === "set_statusbar_parts") {
                    // Create status bar panes
                    const sb = document.querySelector('.win2k-statusbar');
                    if (sb) {
                        // Remove existing panes except grip
                        const grip = sb.querySelector('.win2k-statusbar-grip');
                        sb.innerHTML = '';
                        for (let i = 0; i < msg.count; i++) {
                            const pane = document.createElement('div');
                            pane.className = 'win2k-statusbar-pane';
                            pane.dataset.paneIdx = i;
                            if (i < msg.count - 1) pane.style.flex = 'none';
                            sb.appendChild(pane);
                        }
                        if (grip) sb.appendChild(grip);
                    }
                } else if (msg.type === "set_statusbar_text") {
                    // Update status bar pane text
                    const sb = document.querySelector('.win2k-statusbar');
                    if (sb) {
                        const pane = Array.from(sb.querySelectorAll('[data-pane-idx]')).find(e => e.dataset.paneIdx == msg.part);
                        if (pane) {
                            setGuestText(pane, msg.text);
                        } else {
                            // Fallback: if no panes exist, set entire statusbar text
                            const firstPane = sb.querySelector('.win2k-statusbar-pane') || sb;
                            setGuestText(firstPane, msg.text);
                        }
                    }
                } else if (msg.type === "set_clipboard") {
                    // Backend → browser clipboard
                    if (navigator.clipboard && navigator.clipboard.writeText) {
                        // A blocked clipboard leaves the user pasting stale text.
                        navigator.clipboard.writeText(msg.text).catch(() => {
                            setStatus('The browser blocked clipboard access.', true);
                        });
                    } else {
                        // No Clipboard API (insecure origin, old browser):
                        // the copy landed nowhere, so say so instead of
                        // leaving the user to paste stale text.
                        setStatus('This browser cannot receive clipboard text.', true);
                    }
                } else if (msg.type === "set_edit_text") {
                    // Set textarea content from backend
                    const el = gid('edit-control');
                    if (el && msg.text !== undefined) {
                        el.value = msg.text.normalize('NFC');
                    }
                } else if (msg.type === "show_context_menu") {
                    // Render a context menu popup at (x, y) with items array.
                    // A keyboard/screen-reader user reaches this menu without
                    // a pointer (Shift+F10, Menu key), so it needs the menu
                    // role, named items and focus — the siblings in the menu
                    // bar and Start menu already have all three (WCAG 2.1.1).
                    let ctxOverlay = gid('context-menu-overlay');
                    if (!ctxOverlay) {
                        ctxOverlay = document.createElement('div');
                        ctxOverlay.id = 'context-menu-overlay';
                        ctxOverlay.style.cssText = 'position:fixed;top:0;left:0;width:100%;height:100%;z-index:9999;';
                        document.body.appendChild(ctxOverlay);
                    }
                    const menuDiv = document.createElement('div');
                    menuDiv.className = 'popup-menu';
                    menuDiv.setAttribute('role', 'menu');
                    menuDiv.setAttribute('aria-label', 'Context menu');
                    menuDiv.style.display = 'block';
                    menuDiv.style.position = 'absolute';
                    menuDiv.style.left = msg.x + 'px';
                    menuDiv.style.top = msg.y + 'px';
                    menuDiv.style.zIndex = '10000';
                    // A right-click near the right or bottom edge put the
                    // menu mostly off-screen with its items unreachable;
                    // clamp it back inside the viewport. The overlay is
                    // appended below and this div measured after attachment,
                    // there.
                    menuDiv._clampToViewport = () => {
                        const pad = 4;
                        const r = menuDiv.getBoundingClientRect();
                        const maxLeft = Math.max(pad, window.innerWidth - r.width - pad);
                        const maxTop = Math.max(pad, window.innerHeight - r.height - pad);
                        const left = Math.min(Math.max(msg.x, pad), maxLeft);
                        const top = Math.min(Math.max(msg.y, pad), maxTop);
                        if (left !== msg.x || top !== msg.y) {
                            menuDiv.style.left = left + 'px';
                            menuDiv.style.top = top + 'px';
                        }
                    };
                    const items = msg.items || [];
                    const ctxItems = [];
                    items.forEach(item => {
                        if (item.separator) {
                            const sep = document.createElement('div');
                            sep.className = 'popup-separator';
                            sep.setAttribute('role', 'separator');
                            menuDiv.appendChild(sep);
                        } else {
                            const mi = document.createElement('div');
                            mi.className = 'popup-item';
                            mi.setAttribute('role', 'menuitem');
                            mi.tabIndex = -1;
                            if (item.disabled) {
                                mi.classList.add('disabled');
                                mi.setAttribute('aria-disabled', 'true');
                            }
                            if (item.checked) {
                                mi.classList.add('checked');
                                mi.setAttribute('role', 'menuitemcheckbox');
                                mi.setAttribute('aria-checked', 'true');
                            }
                            setGuestText(mi, item.text || '');
                            mi.addEventListener('click', () => {
                                if (!ws || ws.readyState !== WebSocket.OPEN) {
                                    noteDisconnected('The menu choice was not sent.');
                                    return;
                                }
                                ctxOverlay.remove();
                                ws.send(JSON.stringify({ type: 'context_menu_select', id: item.id }));
                                canvas.focus();
                            });
                            menuDiv.appendChild(mi);
                            ctxItems.push(mi);
                        }
                    });
                    ctxOverlay.innerHTML = '';
                    ctxOverlay.appendChild(menuDiv);
                    if (menuDiv._clampToViewport) menuDiv._clampToViewport();
                    ctxOverlay.addEventListener('click', (e) => {
                        if (e.target === ctxOverlay) {
                            if (!ws || ws.readyState !== WebSocket.OPEN) {
                                noteDisconnected('The menu choice was not sent.');
                                return;
                            }
                            ctxOverlay.remove();
                            ws.send(JSON.stringify({ type: 'context_menu_select', id: 0 }));
                            canvas.focus();
                        }
                    });
                    // Arrow keys and Enter/Space walk the menu; Escape is
                    // handled by the document-level dismiss above. Replace
                    // any keyboard handler from a previous menu so a second
                    // context menu does not stack handlers.
                    if (menuDiv._ctxKeyHandler) menuDiv.removeEventListener('keydown', menuDiv._ctxKeyHandler);
                    menuDiv._ctxKeyHandler = (e) => {
                        const enabled = ctxItems.filter(el => el.getAttribute('aria-disabled') !== 'true');
                        if (enabled.length === 0) return;
                        const at = enabled.indexOf(document.activeElement);
                        if (e.key === 'ArrowDown') {
                            e.preventDefault();
                            enabled[(at + 1) % enabled.length].focus();
                        } else if (e.key === 'ArrowUp') {
                            e.preventDefault();
                            enabled[(at - 1 + enabled.length) % enabled.length].focus();
                        } else if (e.key === 'Home') {
                            e.preventDefault();
                            enabled[0].focus();
                        } else if (e.key === 'End') {
                            e.preventDefault();
                            enabled[enabled.length - 1].focus();
                        } else if ((e.key === 'Enter' || e.key === ' ') &&
                            enabled.includes(document.activeElement)) {
                            e.preventDefault();
                            document.activeElement.click();
                        }
                    };
                    menuDiv.addEventListener('keydown', menuDiv._ctxKeyHandler);
                    const firstEnabled = ctxItems.find(el => el.getAttribute('aria-disabled') !== 'true');
                    if (firstEnabled) firstEnabled.focus();
                } else if (msg.type === "set_title") {
                    document.title = msg.title;
                    setGuestText(gid('window-title'), msg.title);
                    setGuestText(gid('taskbar-title'), msg.title);
                } else if (msg.type === "set_window_pos") {
                    const clientWidth = msg.clientW || Math.max(1, msg.cx - 8);
                    const clientHeight = msg.clientH || Math.max(1, msg.cy - 46);
                    mainWindow.style.width = '';
                    const gameContainer = gid('game-container');
                    gameContainer.style.width = '';
                    gameContainer.style.height = '';
                    canvas.style.width = clientWidth + 'px';
                    canvas.style.height = clientHeight + 'px';
                    const inset = canvas.parentElement;
                    inset.style.width = clientWidth + 'px';
                    inset.style.height = clientHeight + 'px';
                } else if (msg.type === "set_volume") {
                    audioVolume.val = (msg.volume || 0) / 100.0;
                    gid('volume-slider').value = msg.volume || 0;
                    applyVolume();
                } else if (msg.type === "show_edit_control") {
                    hasEditControl.val = true;
                    const editEl = gid('edit-control');
                    const inset = editEl.parentElement;
                    editEl.style.display = 'block';
                    canvas.style.display = 'none';
                    if (!inset.style.width || inset.style.width === '') {
                        inset.style.width = '100%';
                        inset.style.height = '100%';
                    }
                    editEl.focus();
                    // Sync textarea content to backend on input (debounced)
                    // Remove previous listener to prevent duplicates
                    if (editEl._textSyncHandler) {
                        editEl.removeEventListener('input', editEl._textSyncHandler);
                    }
                    let textSyncTimer = null;
                    editEl._textSyncHandler = () => {
                        if (textSyncTimer) clearTimeout(textSyncTimer);
                        textSyncTimer = setTimeout(() => {
                            if (ws.readyState === WebSocket.OPEN) {
                                ws.send(JSON.stringify({ type: 'text_sync', text: editEl.value }));
                            }
                        }, 150);
                    };
                    editEl.addEventListener('input', editEl._textSyncHandler);
                } else if (msg.type === "resize_edit_control") {
                    const editEl = gid('edit-control');
                    if (editEl) {
                        editEl.style.width = msg.width + 'px';
                        editEl.style.height = msg.height + 'px';
                        editEl.style.left = msg.x + 'px';
                        editEl.style.top = msg.y + 'px';
                    }
                } else if (msg.type === "set_icon") {
                    const iconUrl = "data:image/x-icon;base64," + msg.base64;
                    appIconUrl.val = iconUrl;
                    gid('titlebar-icon').src = iconUrl;
                    gid('titlebar-icon').style.display = 'block';
                    gid('taskbar-icon').src = iconUrl;
                    gid('taskbar-icon').style.display = 'block';
                    let link = document.querySelector("link[rel~='icon']");
                    if (!link) {
                        link = document.createElement('link');
                        link.rel = 'icon';
                        document.getElementsByTagName('head')[0].appendChild(link);
                    }
                    link.href = iconUrl;
                } else if (msg.type === "desktop_icons") {
                    const desktop = gid('desktop-area');
                    // Replace the element to remove all old event listeners
                    const newDesktop = desktop.cloneNode(false);
                    desktop.parentNode.replaceChild(newDesktop, desktop);
                    desktopItems = msg.items || [];
                    desktopItemsLoaded = true;
                    // A Start menu opened during the grace wait shows only
                    // "Please wait" (or an empty listing read as final); the
                    // programs arriving must replace it in place, or the
                    // user is left with a dead menu and no next action but
                    // closing and reopening Start.
                    if (startMenu.style.display === 'block') {
                        const hadFocus = startMenu.contains(document.activeElement);
                        renderStartMenu();
                        if (hadFocus) focusMenuItem(startMenu, 0);
                    }
                    // The desktop shows the same small icons the file dialog and
                    // the Places bar use, so a folder looks like one folder.
                    const iconSrc = item => {
                        if (item.icon) return 'data:image/x-icon;base64,' + item.icon;
                        if (item.is_dir) return folderIconSrc;
                        const ext = (item.ext || '').toLowerCase();
                        if (ext === 'exe') return "data:image/svg+xml;utf8,<svg viewBox='0 0 32 32' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <rect x='4' y='2' width='24' height='28' fill='%23D4D0C8' stroke='%23404040' stroke-width='1'/> <path d='M5 3h22v1H5z' fill='%23FFFFFF'/> <rect x='6' y='5' width='20' height='10' fill='%230A246A'/> <path d='M6 5h20v1H6z' fill='%232F5D8A'/> <rect x='8' y='8' width='5' height='2' fill='%238BAC0F'/> <rect x='15' y='8' width='8' height='2' fill='%23FFFFFF'/> <rect x='8' y='17' width='16' height='1' fill='%23808080'/> <rect x='8' y='20' width='16' height='2' fill='%23D4D0C8'/> <rect x='8' y='20' width='16' height='1' fill='%23808080'/> <rect x='8' y='25' width='10' height='2' fill='%23D4D0C8'/> <rect x='8' y='25' width='10' height='1' fill='%23808080'/></svg>";
                        // exe/gb twins of assets/exe.svg and assets/gb.svg: colors are the sys tokens plus --zine-accent and --sys-cart-button (win2k.css), spelled as hex because a data URI cannot read a CSS variable.
                        if (ext === 'gb' || ext === 'gbc' || ext === 'mgb') return "data:image/svg+xml;utf8,<svg viewBox='0 0 32 32' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <rect x='6' y='1' width='20' height='30' fill='%23808080' stroke='%23404040' stroke-width='1'/> <path d='M7 2h18v1H7z' fill='%23D4D0C8'/> <rect x='9' y='4' width='14' height='12' fill='%238BAC0F' stroke='%23404040' stroke-width='1'/> <rect x='9' y='17' width='5' height='4' fill='%23404040'/> <rect x='11' y='19' width='1' height='9' fill='%23404040'/> <rect x='9' y='27' width='5' height='1' fill='%23404040'/> <circle cx='21' cy='21' r='3' fill='%23A00050'/> <circle cx='17' cy='25' r='2' fill='%23A00050'/></svg>";
                        return fileIconSrc;
                    };
                    let selectedIcon = null;
                    (msg.items || []).forEach(item => {
                        const iconEl = document.createElement('div');
                        iconEl.className = 'win2k-desktop-icon';
                        // Enter launches, so double-click is not the only route.
                        iconEl.tabIndex = 0;
                        iconEl.setAttribute('role', 'button');
                        iconEl.setAttribute('aria-label', item.name);
                        iconEl.setAttribute('aria-pressed', 'false');
                        const imgContainer = document.createElement('div');
                        const img = document.createElement('img');
                        img.src = iconSrc(item);
                        img.alt = '';
                        img.width = 32; img.height = 32;
                        img.style.imageRendering = 'pixelated';
                        imgContainer.appendChild(img);
                        iconEl.appendChild(imgContainer);
                        const lbl = document.createElement('div');
                        lbl.className = 'win2k-desktop-icon-label';
                        setGuestText(lbl, item.name);
                        iconEl.appendChild(lbl);
                        // Click selects; second click on it opens it.
                        iconEl.addEventListener('click', (e) => {
                            e.stopPropagation();
                            closeStartMenu();
                            if (selectedIcon === iconEl) {
                                launchDesktopItemOnce(item.name);
                                return;
                            }
                            if (selectedIcon) { selectedIcon.classList.remove('selected'); selectedIcon.setAttribute('aria-pressed', 'false'); }
                            iconEl.classList.add('selected');
                            iconEl.setAttribute('aria-pressed', 'true');
                            selectedIcon = iconEl;
                        });
                        // Enter launches; Space selects first, then launches
                        // on the already-selected icon, matching the click
                        // two-step so a keyboard user is not launched by a
                        // key that a pointer user only selects with.
                        iconEl.addEventListener('keydown', (e) => {
                            if (e.key !== 'Enter' && e.key !== ' ') return;
                            e.preventDefault();
                            e.stopPropagation();
                            if (e.key === ' ' && selectedIcon !== iconEl) {
                                iconEl.click();
                                return;
                            }
                            launchDesktopItemOnce(item.name);
                        });
                        iconEl.title = 'Double-click to open ' + item.name + ' (or click again once selected)';
                        // A double-click already launched on its second
                        // click; this covers a selected icon's second
                        // double-click without sending the launch twice.
                        iconEl.addEventListener('dblclick', () => {
                            launchDesktopItemOnce(item.name);
                        });
                        newDesktop.appendChild(iconEl);
                    });
                    // Click empty area to deselect
                    newDesktop.addEventListener('click', () => {
                        if (selectedIcon) { selectedIcon.classList.remove('selected'); selectedIcon.setAttribute('aria-pressed', 'false'); selectedIcon = null; }
                    });
                }
            } catch (e) {
                console.error("Failed to parse JSON", e);
            }
        }
    };
}
// Resize fires per pointer step while a window is dragged; coalesce to one
// pass per frame, as the canvas fits above. The dialog width is a write of
// the same value, so only the maximized send needs the frame.
let resizeQueued = false;
window.addEventListener('resize', () => {
    if (resizeQueued) return;
    resizeQueued = true;
    requestAnimationFrame(() => {
        resizeQueued = false;
        if (dialogPreferredWidth > 0) {
            setDialogWidth(dialogPreferredWidth);
        }
        if (isMaximized) {
            const container = gid('game-container');
            const cw = container.clientWidth - 4;
            const ch = container.clientHeight - 4;
            if (cw > 0 && ch > 0) {
                canvas.style.width = cw + 'px';
                canvas.style.height = ch + 'px';
                sendWmSize(cw, ch, 2);
            }
        }
    });
});
// Keystrokes aimed at a dialog control belong to that control, not the guest.
// A stroke aimed at any host chrome — a button, a menuitem, a listbox row, a
// spinbutton — belongs to the chrome too: forwarding it leaves the keyboard
// trapped there, since Tab and the arrows would reach the guest and never
// move focus (WCAG 2.1.1, 2.4.3). Only the canvas and the in-window guest
// surfaces forward keys, so every other element stops the forwarder.
function isUiInputTarget(t) {
    return t instanceof Element && !t.matches('#screen') &&
        !t.closest('.win2k-updown, .win2k-tab-control') &&
        (t.matches('input, textarea, select, [contenteditable="true"]') ||
         t.closest('#dialog-overlay, #menu-bar, #start-menu, #taskbar-context-menu, #taskbar, #desktop-area, #context-menu-overlay') ||
         t.matches('[role="menuitem"], [role="menuitemcheckbox"], [role="listbox"], [role="tree"], [role="tab"], [role="option"], [role="treeitem"], .win2k-desktop-icon, .win2k-titlebar-btn, button'));
}
window.addEventListener('keydown', (e) => {
    if (isUiInputTarget(e.target)) return;
    if (hasEditControl.val && document.activeElement === gid('edit-control')) {
        if (e.ctrlKey && !e.altKey) {
            if (ws && ws.readyState === WebSocket.OPEN) {
                ws.send(JSON.stringify({ type: 'keydown', key: e.code }));
            }
        }
        return;
    }
    if (e.altKey || e.code.startsWith('F') && !e.ctrlKey) e.preventDefault();
    if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'keydown', key: e.code }));
    } else if (!e.ctrlKey && !e.altKey && !e.metaKey) {
        noteDisconnected('The keystroke was not sent.');
    }
});
window.addEventListener('keyup', (e) => {
    if (isUiInputTarget(e.target)) return;
    if (hasEditControl.val && document.activeElement === gid('edit-control')) return;
    if (e.altKey || e.code.startsWith('F') && !e.ctrlKey) e.preventDefault();
    if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'keyup', key: e.code }));
    }
});
function getCanvasCoords(e) {
    const rect = canvas.getBoundingClientRect();
    // Scale from CSS pixels to actual canvas (framebuffer) pixels
    const scaleX = canvas.width / rect.width;
    const scaleY = canvas.height / rect.height;
    return {
        x: Math.round((e.clientX - rect.left) * scaleX),
        y: Math.round((e.clientY - rect.top) * scaleY)
    };
}
canvas.addEventListener('mousedown', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN) {
        const c = getCanvasCoords(e);
        ws.send(JSON.stringify({ type: 'mousedown', x: c.x, y: c.y, button: e.button }));
    } else {
        noteDisconnected('The click was not sent.');
    }
    e.preventDefault();
});
canvas.addEventListener('mouseup', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN) {
        const c = getCanvasCoords(e);
        ws.send(JSON.stringify({ type: 'mouseup', x: c.x, y: c.y, button: e.button }));
    } else {
        noteDisconnected('The click was not released.');
    }
    e.preventDefault();
});
// One pending mousemove per animation frame: browsers fire these faster
// than a display refresh, and every send forced a getBoundingClientRect
// (layout) plus a socket write for a position the next event replaced. The
// client point is kept raw and converted inside the frame, so replaced
// events never pay the layout read either.
let pendingMove = null;
let movePaintQueued = false;
function queueMousemove(clientX, clientY, button) {
    pendingMove = { x: clientX, y: clientY, button };
    if (movePaintQueued) return;
    movePaintQueued = true;
    requestAnimationFrame(() => {
        movePaintQueued = false;
        const move = pendingMove;
        pendingMove = null;
        if (!move || !ws || ws.readyState !== WebSocket.OPEN) return;
        const c = getCanvasCoords(move);
        ws.send(JSON.stringify({ type: 'mousemove', x: c.x, y: c.y, button: move.button }));
    });
}
canvas.addEventListener('mousemove', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN) {
        queueMousemove(e.clientX, e.clientY, e.button);
    }
});
canvas.addEventListener('contextmenu', (e) => e.preventDefault());
canvas.addEventListener('wheel', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN) {
        // Normalize the delta to Win32 wheel units (120 per notch).
        let delta = 0;
        if (e.deltaY !== 0) delta = e.deltaY > 0 ? -120 : 120;
        else if (e.deltaX !== 0) delta = e.deltaX > 0 ? 120 : -120;
        // WM_MOUSEWHEEL carries the pointer position, so the guest needs it.
        const c = getCanvasCoords(e);
        ws.send(JSON.stringify({ type: 'wheel', delta, x: c.x, y: c.y }));
    } else {
        noteDisconnected('Scrolling was not sent.');
    }
    e.preventDefault();
});
function getTouchCanvasCoords(touch) {
    const rect = canvas.getBoundingClientRect();
    const scaleX = canvas.width / rect.width;
    const scaleY = canvas.height / rect.height;
    return {
        x: Math.round((touch.clientX - rect.left) * scaleX),
        y: Math.round((touch.clientY - rect.top) * scaleY)
    };
}
canvas.addEventListener('touchstart', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN && e.touches.length > 0) {
        const c = getTouchCanvasCoords(e.touches[0]);
        ws.send(JSON.stringify({ type: 'mousedown', x: c.x, y: c.y, button: 0 }));
    } else if (e.touches.length > 0) {
        noteDisconnected('The touch was not sent.');
    }
    e.preventDefault();
}, { passive: false });
canvas.addEventListener('touchend', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN && e.changedTouches.length > 0) {
        const c = getTouchCanvasCoords(e.changedTouches[0]);
        ws.send(JSON.stringify({ type: 'mouseup', x: c.x, y: c.y, button: 0 }));
    } else if (e.changedTouches.length > 0) {
        noteDisconnected('The touch was not released.');
    }
    e.preventDefault();
}, { passive: false });
canvas.addEventListener('touchmove', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN && e.touches.length > 0) {
        const t = e.touches[0];
        queueMousemove(t.clientX, t.clientY, 0);
    } else if (e.touches.length > 0) {
        noteDisconnected('The touch was not sent.');
    }
    e.preventDefault();
}, { passive: false });
// An interrupted touch (OS gesture, incoming call, browser reclaiming the
// touch) fires touchcancel instead of touchend: without a release here the
// guest keeps its mouse button held down forever and the next taps drag.
canvas.addEventListener('touchcancel', (e) => {
    if (ws && ws.readyState === WebSocket.OPEN && e.changedTouches.length > 0) {
        const c = getTouchCanvasCoords(e.changedTouches[0]);
        ws.send(JSON.stringify({ type: 'mouseup', x: c.x, y: c.y, button: 0 }));
    } else if (e.changedTouches.length > 0) {
        noteDisconnected('The touch was not released.');
    }
    e.preventDefault();
}, { passive: false });
connect();
