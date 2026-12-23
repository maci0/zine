//! Web-based graphical user interface.

const std = @import("std");
const text_utils = @import("../text_utils.zig");
const config = @import("../config.zig");
const runtime = @import("../runtime.zig");
const platform = @import("../platform.zig");
const path_utils = @import("../path_utils.zig");
const renderer = @import("renderer.zig");
const json_escape = @import("../json_escape.zig");
const log = @import("../log.zig");
const builtin = @import("builtin");

/// One registered WebSocket client: the stream broadcasts write to, and the
/// `client N` id its handler thread stamps into every log record, so a
/// broadcast drop joins the handshake/read records for the same connection
/// instead of naming only a raw socket handle.
const ClientEntry = struct {
    stream: std.Io.net.Stream,
    client_id: u64,
};

var clients: if (platform.is_native) std.ArrayList(ClientEntry) else struct {} = if (platform.is_native) .empty else .{};
var clients_mutex: if (platform.is_native) runtime.Mutex else struct {
    pub fn lock(_: *@This()) void {}
    pub fn unlock(_: *@This()) void {}
} = .{};
/// Serializes every WebSocket frame write to a client stream. Two writers
/// share each fd: the per-connection handler thread (`sendError` replies on
/// its own `WebSocket` + 8 KiB writer) and any thread broadcasting
/// (`broadcast` builds a fresh `WebSocket` + 4 KiB writer over the same fd).
/// `writeMessageVec` emits header and payload as separate writes and flushes
/// after, so unsynchronized writers interleave header/payload bytes and the
/// client receives corrupt frames. Acquisition order is always
/// `clients_mutex` -> `ws_write_mutex` (broadcast); `sendError` takes only
/// `ws_write_mutex` and never reaches for `clients_mutex` while holding it,
/// so no lock-order inversion is possible.
var ws_write_mutex: runtime.Mutex = .{};

/// Concurrent WebSocket clients. One thread serves each connection, so an
/// unbounded count is a thread/fd exhaustion path for any peer that can
/// reach the bind address; past the cap the upgrade is refused.
const max_ws_clients = 8;

/// Concurrent handler threads. The WS cap bounds long-lived upgrades, but a
/// peer can also hold static-request threads open (slow-loris) or connect
/// faster than handlers drain; past this cap the connection is closed
/// unserved instead of spawning another thread.
const max_ws_handlers = 16;
var active_handlers: std.atomic.Value(u32) = .init(0);

var g_allocator: std.mem.Allocator = undefined;

/// Copy of the last frame every client holds, so a guest that repaints the
/// same pixels costs no transfer: GetMessage hands an idle guest a synthetic
/// WM_PAINT every 16 ms, and each one used to resend the whole surface.
/// `sent_frame_len` is 0 when some client may hold something else. Both are
/// guarded by `clients_mutex`; `init` allocates the buffer.
var sent_frame: []u8 = &.{};
var sent_frame_len: usize = 0;

/// Connection ids, handed out one per accepted client and stamped into every
/// log record that client produces, so an operator can follow one connection
/// through its handshake, requests and frames. The server is a local,
/// single-operator UI, not a distributed system, so a per-process sequence
/// is the whole correlation story: there is no upstream traceparent to
/// propagate and no second process to join.
// u32, not u64: std.atomic.Value.fetchAdd rejects 64-bit operands on
// 32-bit targets (x86 host build), and a per-process connection sequence
// cannot wrap in practice. Widen the counter, not the atomic.
var next_client_id: std.atomic.Value(u32) = .init(0);

fn nextClientId() u32 {
    return next_client_id.fetchAdd(1, .monotonic) + 1;
}

/// Initializes the Web UI backend.
pub fn init() !void {
    if (comptime !platform.is_native) return;
    // Use page allocator for internal web UI data to avoid alignment issues
    // with the game's custom HeapAlloc-based allocator
    g_allocator = std.heap.page_allocator;
    clients = .empty;
    sent_frame = try g_allocator.alloc(u8, renderer.framebuf_bytes);

    // Clear buffer to black (BGRA pixel order: B=0, G=0, R=0, A=255). One
    // pixel seeded, then doubling memcopies — the renderer.fillBtnface
    // shape — instead of 1M strided single-byte stores the compiler cannot
    // vectorize (stride 4 defeats auto-vectorization). Runs once at init,
    // so this is size, not rate: 4 MiB either way.
    const fb = renderer.global_framebuf[0..renderer.framebuf_bytes];
    if (fb.len >= 4) {
        @memcpy(fb[0..4], &[4]u8{ 0, 0, 0, 255 });
        var filled: usize = 4;
        while (filled < fb.len) {
            const n = @min(filled, fb.len - filled);
            @memcpy(fb[filled..][0..n], fb[0..n]);
            filled += n;
        }
    }

    if (comptime platform.is_native) {
        const thread = try std.Thread.spawn(.{}, serverLoop, .{});
        thread.detach();
    }
}

/// A broadcast message is at most a one-frame prefix plus the payload, which
/// is what the audio channel's "AUD\0" marker needs.
const max_message_parts = 2;

fn socketHandleInt(handle: anytype) i64 {
    // fd_t is i32 on Linux but *anyopaque on Windows; the log line only
    // needs a stable integer identity for the socket.
    return switch (@typeInfo(@TypeOf(handle))) {
        .pointer => @as(i64, @intCast(@intFromPtr(handle))),
        .int => @as(i64, handle),
        else => 0,
    };
}

/// Sends one WebSocket message to every connected client, dropping the
/// clients whose write fails.
fn broadcast(parts: []const []const u8, op: std.http.Server.WebSocket.Opcode) void {
    if (comptime !platform.is_native) return;
    clients_mutex.lock();
    defer clients_mutex.unlock();
    broadcastLocked(parts, op);
}

/// `broadcast` with `clients_mutex` already held.
fn broadcastLocked(parts: []const []const u8, op: std.http.Server.WebSocket.Opcode) void {
    std.debug.assert(parts.len <= max_message_parts);
    ws_write_mutex.lock();
    defer ws_write_mutex.unlock();

    var bufs: [max_message_parts][]const u8 = undefined;
    for (parts, 0..) |part, n| bufs[n] = part;

    var i: usize = 0;
    while (i < clients.items.len) {
        const stream = clients.items[i].stream;
        var out_buf: [65536]u8 = undefined;
        var w = std.Io.net.Stream.writer(stream, runtime.io(), &out_buf);
        var ws: std.http.Server.WebSocket = .{
            .input = undefined,
            .output = &w.interface,
            .key = "",
        };

        if (ws.writeMessageVec(bufs[0..parts.len], op)) {
            i += 1;
        } else |write_err| {
            // Name the drop under the client's own id, so it joins the
            // handshake and read records the handler thread logs for the
            // same connection; the socket handle stays as the key an
            // operator can check against /proc/net/tcp or lsof, and
            // bytes/opcode say what was lost.
            var payload_len: usize = 0;
            for (bufs[0..parts.len]) |part| payload_len += part.len;
            log.warn("WebUI: client {d}: dropped broadcast socket={d} opcode={s} bytes={d}: {}", .{
                clients.items[i].client_id, socketHandleInt(stream.socket.handle), @tagName(op), payload_len, write_err,
            });
            // Close before dropping the entry: a swap-removed stream still
            // owns its fd, and the handler thread blocks reading it. Without
            // the close every dead browser tab leaks one fd plus its handler
            // thread until process exit, and the handler's own close then
            // double-closes a recycled fd. The handler deregisters by fd
            // match after its read fails, so it finds no entry and its
            // second close races the recycle window here — keep the close
            // under clients_mutex so deregister-then-close stays atomic
            // against this removal (handlers close after deregistering).
            const dead = clients.swapRemove(i);
            dead.stream.close(runtime.io());
        }
    }
}

/// Pushes the current framebuffer to all connected Web UI clients, unless it
/// is the frame they already hold.
pub fn pushFrame() void {
    if (comptime !platform.is_native) return;

    const payload = visibleFrame();
    clients_mutex.lock();
    defer clients_mutex.unlock();
    if (clients.items.len == 0) return;
    if (std.mem.eql(u8, payload, sent_frame[0..sent_frame_len])) return;
    // Send the copy: the guest can still draw into the framebuffer, and what
    // the next push compares against has to be what the clients received.
    sent_frame_len = payload.len;
    const frame = sent_frame[0..sent_frame_len];
    @memcpy(frame, payload);
    broadcastLocked(&.{frame}, .binary);
}

fn visibleFrame() []const u8 {
    const len: u64 = @min(
        @as(u64, renderer.frameWidth()) * @as(u64, renderer.frameHeight()) * 4,
        renderer.global_framebuf.len,
    );
    return renderer.global_framebuf[0..@intCast(len)];
}

/// Makes the next `pushFrame` send whatever it holds. A `set_resolution`
/// message clears every client's canvas, so the frame they had is gone.
pub fn forgetSentFrame() void {
    if (comptime !platform.is_native) return;
    clients_mutex.lock();
    defer clients_mutex.unlock();
    sent_frame_len = 0;
}

/// Sends a JSON-encoded message to all connected Web UI clients.
pub fn pushMessage(json: []const u8) void {
    // No socket liveness check before broadcast: `std.posix.getsockopt` was
    // removed and the replacement has no liveness query, so dead clients are
    // only dropped when a send fails (see `broadcast`).
    broadcast(&.{json}, .text);
}

/// Sends PCM audio data to all connected Web UI clients.
pub fn pushAudio(data: []const u8) void {
    if (comptime !platform.is_native) return;

    const prefix = [4]u8{ 'A', 'U', 'D', 0 };
    broadcast(&.{ &prefix, data }, .binary);
}

/// Copies one cached JSON string out from under `renderer.cache_mutex` into
/// the caller-owned `allocator`. The guest thread free-and-replaces these
/// strings, so a copy is what keeps a client from observing freed memory; the
/// copy also gets the send out of the spinlock's critical section.
fn copyCached(allocator: std.mem.Allocator, field: *const ?[]const u8) ?[]const u8 {
    renderer.cache_mutex.lock();
    defer renderer.cache_mutex.unlock();
    const json = field.* orelse return null;
    return allocator.dupe(u8, json) catch null;
}

/// Replays the guest thread's cached UI state to a client that just
/// connected. Each field is copied under `cache_mutex` and sent after the
/// lock is released: a `pushMessage` blocks on a socket write, and
/// `cache_mutex` is a plain spinlock the guest thread also needs to refill
/// these strings, so sending under it would stall the emulator on one slow
/// browser.
fn replayCachedState(allocator: std.mem.Allocator) void {
    inline for (.{
        &renderer.last_resolution_json,
        &renderer.dynamic_menu_json,
        &renderer.icon_json,
        &renderer.desktop_icons_json,
        &renderer.active_dialog,
        &renderer.active_find_dialog,
        &renderer.active_message_box,
        &renderer.last_window_pos_json,
        &renderer.last_title_json,
        &renderer.last_edit_control_json,
        &renderer.last_audio_format_json,
        &renderer.last_controls_json,
        &renderer.last_color_dialog_json,
    }) |field| {
        // copyCached dupes into the connection arena, which lives until
        // disconnect; free each copy after sending or every reconnect
        // strands one copy of every cached field for that connection's life.
        if (copyCached(allocator, field)) |json| {
            pushMessage(json);
            allocator.free(json);
        }
    }

    // The replay list is capped, so one lock for the whole batch costs less
    // than one per entry and still leaves the sends outside the critical
    // section.
    var updates: std.ArrayList([]const u8) = .empty;
    defer updates.deinit(allocator);
    // The replay list is capped in renderer; reserve for it once instead of
    // growing one append at a time. On failure the list has less capacity
    // than the cap, so entries beyond it are dropped below rather than
    // appended past the allocation.
    if (updates.ensureUnusedCapacity(allocator, renderer.MAX_CACHED_CONTROL_UPDATES)) |_| {} else |err| {
        log.warn("WebUI: replay cache reservation failed: {}", .{err});
    }
    renderer.cache_mutex.lock();
    var dropped_replay: usize = 0;
    for (renderer.cached_control_text_updates.items) |owned| {
        const copy = allocator.dupe(u8, owned) catch {
            dropped_replay += 1;
            continue;
        };
        // The arena is out of room; drop this entry rather than send a
        // truncated message. Likewise drop it when the reservation failed
        // and the list is full: appendAssumeCapacity past capacity
        // corrupts the heap.
        if (updates.items.len >= updates.capacity) {
            allocator.free(copy);
            dropped_replay += 1;
            continue;
        }
        updates.appendAssumeCapacity(copy);
    }
    renderer.cache_mutex.unlock();
    if (dropped_replay > 0) {
        log.warn("WebUI: replay dropped {d} cached control update(s)", .{dropped_replay});
    }

    for (updates.items) |json| {
        pushMessage(json);
        allocator.free(json);
    }
}

fn serverLoop() void {
    const io = runtime.io();
    const web = config.web_server;
    var url_buf: [config.max_url_len]u8 = undefined;
    const address: std.Io.net.IpAddress = std.Io.net.IpAddress.parse(web.host(), web.port) catch |err| {
        log.err("WebUI: failed to parse address: {}", .{err});
        return;
    };
    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        log.err("WebUI: failed to listen on {s}: {}", .{ web.url(&url_buf), err });
        return;
    };
    defer server.deinit(io);

    // The URL is announced by the startup line, which honors the log level; a
    // second banner here would print it again on a path --quiet promises to
    // stay silent.

    var consecutive_failures: u32 = 0;
    while (true) {
        const stream = server.accept(io) catch |err| {
            // A failed accept on a live listening socket is resource
            // exhaustion (EMFILE, ENFILE, ENOBUFS, ENOMEM), and it is usually
            // transient. Retrying it with no delay spins a core for as long as
            // the condition lasts, so each failure waits a little longer, and
            // a run of failures long enough to mean the listener is not coming
            // back ends the loop instead of hanging on it.
            consecutive_failures += 1;
            if (consecutive_failures == 1) {
                log.warn("WebUI: accept failed: {}", .{err});
            }
            if (consecutive_failures >= max_consecutive_accept_failures) {
                log.err("WebUI: stopped listening on {s} after {d} consecutive accept failures (last: {})", .{
                    web.url(&url_buf), consecutive_failures, err,
                });
                return;
            }
            std.Io.sleep(io, .fromMilliseconds(acceptRetryDelayMs(consecutive_failures)), .awake) catch |sleep_err| {
                log.warn("WebUI: accept retry backoff interrupted: {}", .{sleep_err});
            };
            continue;
        };
        if (consecutive_failures > 0) {
            log.info("WebUI: accept recovered after {d} consecutive failure(s)", .{consecutive_failures});
        }
        consecutive_failures = 0;

        if (active_handlers.load(.monotonic) >= max_ws_handlers) {
            log.warn("WebUI: dropping connection, {d} handler threads already active", .{max_ws_handlers});
            stream.close(io);
            continue;
        }
        _ = active_handlers.fetchAdd(1, .monotonic);
        const client_thread = std.Thread.spawn(.{}, handleClient, .{stream}) catch |err| {
            _ = active_handlers.fetchSub(1, .monotonic);
            log.warn("WebUI: dropping connection, cannot spawn a client thread: {}", .{err});
            stream.close(io);
            continue;
        };
        client_thread.detach();
    }
}

/// Consecutive `accept` failures tolerated before `serverLoop` stops. Sized so
/// the growing delays between failures add up to under half a second of
/// retrying before the listener gives up.
const max_consecutive_accept_failures = 12;

/// First retry delay after a failed `accept`, in milliseconds.
const accept_retry_base_delay_ms = 1;

/// Ceiling for the doubling retry delay, in milliseconds. Caps the cost of a
/// persistent failure at 16 accept attempts per second instead of a busy loop.
const accept_retry_max_delay_ms = 60;

/// Doubles the retry delay per consecutive failure up to
/// `accept_retry_max_delay_ms`, so a blip retries at once and an exhausted
/// process backs off.
fn acceptRetryDelayMs(consecutive_failures: u32) i64 {
    // 0 is "no failure yet" to the caller, never a retry count: saturating
    // subtraction keeps the helper total instead of wrapping to u32 max
    // (2^31-shift trap in safe builds, base delay in release).
    const shift: u5 = @intCast(@min(consecutive_failures -| 1, 8));
    return @min(@as(i64, accept_retry_base_delay_ms) << shift, accept_retry_max_delay_ms);
}

fn handleClient(stream: std.Io.net.Stream) void {
    defer _ = active_handlers.fetchSub(1, .monotonic);
    const client_id = nextClientId();
    // handleClientInner closes the stream on its success paths. On an error
    // return (failed respond, handshake, or file read) nothing else owns the
    // fd: close it here or every failed request leaks one until exit.
    handleClientInner(stream, client_id) catch |err| {
        log.err("WebUI: client {d}: request failed: {}", .{ client_id, err });
        stream.close(runtime.io());
    };
}

/// Upper bound on one error message. The longest is a static literal, so the
/// escape buffer only has to hold a rejection reason, not client text.
const max_error_message_len = 256;

/// Builds the `{"type":"error","message":...}` frame payload. A message names
/// the field that failed, so it carries quotes and is escaped before it is
/// embedded: an unescaped quote leaves the client with a frame it cannot
/// parse, which is the one thing this envelope exists to prevent. Returns
/// null when `buf` cannot hold the escaped form.
fn errorFrame(msg: []const u8, buf: []u8) ?[]const u8 {
    var escaped: [max_error_message_len]u8 = undefined;
    const esc_len = json_escape.jsonEscape(msg, &escaped);
    return std.mem.print(buf, "{{\"type\":\"error\",\"message\":\"{s}\"}}", .{escaped[0..esc_len]}) catch null;
}

/// The client a `sendError` warning names. Threadlocal: set by the
/// connection handler for the life of one connection (`handleClientInner`),
/// so a rejection joins that client's handshake/read records instead of
/// standing alone. Zero outside a connection (the fuzz entry point),
/// where no id exists. One handler thread serves one connection, and
/// `sendError` only runs on that thread, so no synchronization is needed.
threadlocal var current_client_id: u64 = 0;

fn sendError(ws: *std.http.Server.WebSocket, msg: []const u8) void {
    const client_id = current_client_id;
    // Every rejection message reaches the operator log as well as the
    // client: before this, the dozens of validation failures below
    // (bad field, out of range, oversize payload) were visible only to
    // the browser tab, so a stale or buggy client was indistinguishable
    // host-side from a silent drop. Name the client so the rejection
    // joins its `WebSocket connected`/`disconnected` records.
    if (client_id != 0) {
        log.warn("WebUI: client {d}: rejected client message: {s}", .{ client_id, msg });
    } else {
        log.warn("WebUI: rejected client message: {s}", .{msg});
    }
    var buf: [max_error_message_len * 6 + 64]u8 = undefined;
    const json = errorFrame(msg, &buf) orelse {
        if (client_id != 0) {
            log.warn("WebUI: client {d}: error frame for '{s}' did not fit its buffer", .{ client_id, msg });
        } else {
            log.warn("WebUI: error frame for '{s}' did not fit its buffer", .{msg});
        }
        return;
    };
    ws_write_mutex.lock();
    defer ws_write_mutex.unlock();
    ws.writeMessage(json, .text) catch |err| {
        if (client_id != 0) {
            log.warn("WebUI: client {d}: failed to send error frame ('{s}'): {}", .{ client_id, msg, err });
        } else {
            log.warn("WebUI: failed to send error frame ('{s}'): {}", .{ msg, err });
        }
    };
}

/// What the status bar shows after a desktop icon or a Start menu entry is
/// activated and nothing can start it. A session runs a single program, so
/// the only handler that ever answers a launch is the open common file
/// dialog's; outside one the caller reports this instead of dropping the
/// click without a trace.
const launch_without_handler_message =
    "Zine runs one program at a time, so the browser cannot start this one. Run it on the host instead.";

/// Hands a resolved launch path to the waiting handler. Returns false when
/// nothing is waiting, which is the case the caller reports to the client.
fn deliverLaunch(resolved_path: []const u8) bool {
    const cb = renderer.on_file_uploaded orelse return false;
    cb(resolved_path);
    return true;
}

/// Sends the rejection reason a parse helper wrote. The buffer is a stack
/// array, so a reason that did not fit (`reject` refuses to write it) is not
/// NUL-terminated and is dropped rather than read as uninitialized bytes.
fn sendReason(ws: *std.http.Server.WebSocket, reason: []const u8) void {
    const end = std.mem.findScalar(u8, reason, 0) orelse return;
    sendError(ws, reason[0..end]);
}

/// Methods the static branch serves. Anything else is a client mistake, not
/// a missing resource, so it gets 405 with `Allow` rather than a body.
const static_allowed_methods = "GET, HEAD";
/// The WebSocket endpoint exists only as a GET upgrade.
const websocket_allowed_methods = "GET";

/// True when `method` is named in a comma-separated `Allow` list. The same
/// list drives the 405 and its `Allow` header, so the two cannot drift.
fn methodAllowed(method: std.http.Method, allowed: []const u8) bool {
    var rest = allowed;
    while (std.mem.findScalar(u8, rest, ',')) |i| {
        if (std.mem.eql(u8, std.mem.trim(u8, rest[0..i], " \t"), @tagName(method))) return true;
        rest = rest[i + 1 ..];
    }
    return std.mem.eql(u8, std.mem.trim(u8, rest, " \t"), @tagName(method));
}

/// Single body for every non-file response: a plain-text reason carrying the
/// `Content-Type` a client needs to read it. `Allow` is set on 405.
const security_headers = [_]std.http.Header{
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "x-frame-options", .value = "DENY" },
    .{ .name = "referrer-policy", .value = "no-referrer" },
    .{ .name = "content-security-policy", .value = "default-src 'none'; sandbox" },
};

fn respondStatus(
    req: *std.http.Server.Request,
    status: std.http.Status,
    body: []const u8,
    allow: ?[]const u8,
) !void {
    var headers: [6]std.http.Header = undefined;
    var count: usize = 1;
    headers[0] = .{ .name = "content-type", .value = "text/plain; charset=utf-8" };
    for (security_headers) |h| {
        headers[count] = h;
        count += 1;
    }
    if (allow) |methods| {
        headers[count] = .{ .name = "allow", .value = methods };
        count += 1;
    }
    try req.respond(body, .{ .status = status, .extra_headers = headers[0..count] });
}

/// Content type for a static asset, or null when the extension is unknown and
/// the caller should fall back to `application/octet-stream`.
fn contentTypeForPath(req_path: []const u8) ?[]const u8 {
    const table = .{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".js", "application/javascript; charset=utf-8" },
        .{ ".json", "application/json; charset=utf-8" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
        .{ ".ico", "image/vnd.microsoft.icon" },
        .{ ".wav", "audio/wav" },
    };
    inline for (table) |entry| {
        if (std.mem.endsWith(u8, req_path, entry[0])) return entry[1];
    }
    return null;
}

/// Upper bound on one text_sync payload. The guest edit control is
/// page-sized; anything larger is a client bug and is rejected before it
/// reaches the cached strings.
const max_sync_text_len = 65536;

/// Largest color a client may report from a color dialog, `0xRRGGBB`.
const max_dialog_color = 0xFFFFFF;

/// Slack around a maximum-length payload for the JSON envelope carrying it.
/// A client that escapes a payload's control characters expands it as it
/// writes, so the frame that carries a full-length `text_sync` is longer than
/// the payload.
const max_message_envelope_len = 1024;

/// Largest frame the WebSocket reader accepts. std refuses a frame larger than
/// the read buffer with `MessageOversize`, which ends the connection, so this
/// is what bounds the payload limits above: a client that sends the full
/// `max_sync_text_len` has to get a rejection it can act on, not a dropped
/// connection.
const max_ws_message_len = max_sync_text_len + max_message_envelope_len;

/// Actions the find and replace dialogs answer with. An unlisted value would
/// otherwise reach the guest as a find-next request, because the handler
/// treats everything it does not recognize as find-next.
fn isFindAction(action: []const u8) bool {
    return std.mem.eql(u8, action, "find_next") or
        std.mem.eql(u8, action, "replace") or
        std.mem.eql(u8, action, "replace_all") or
        std.mem.eql(u8, action, "close");
}

// A message field is either present with the right JSON type or it is not:
// `null` covers a missing key and a wrong-typed value alike, so every handler
// reports the same rejection for both.
fn jsonInt(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    if (value != .integer) return null;
    return value.integer;
}

fn jsonStr(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

/// The context menu item a client selected, or null when `id` is missing, is
/// not an integer, or does not fit the guest's u32 result.
fn contextMenuId(object: std.json.ObjectMap) ?u32 {
    const id = jsonInt(object, "id") orelse return null;
    return std.math.cast(u32, id);
}

/// A print dialog's answer, once the client's numbers are known to be usable.
const PrintRequest = struct {
    from: i32,
    to: i32,
    copies: i32,
};

/// Reads `{ from, to, copies }`. Pages are 1-based and `copies` is a count, so
/// a value below 1 is a client bug rather than a request and is refused the
/// way the other handlers refuse a field that does not fit the callback's
/// type. On failure the rejection reason is written to `reason` as a
/// NUL-terminated string, which is what the caller reports to the client.
fn parsePrintRequest(object: std.json.ObjectMap, reason: []u8) error{Malformed}!PrintRequest {
    const from_page = std.math.cast(i32, jsonInt(object, "from") orelse return reject(
        reason,
        "print_chosen requires integer fields \"from\" and \"to\"",
    )) orelse return reject(reason, "print_chosen field \"from\" is out of range");
    const to_page = std.math.cast(i32, jsonInt(object, "to") orelse return reject(
        reason,
        "print_chosen requires integer fields \"from\" and \"to\"",
    )) orelse return reject(reason, "print_chosen field \"to\" is out of range");
    if (from_page < 1 or to_page < 1) {
        return reject(reason, "print_chosen fields \"from\" and \"to\" must be positive");
    }
    // `copies` defaults to one only when it is absent. A present value of
    // the wrong type or outside the callback's i32 is refused by name,
    // like `from`/`to`: answering a request for four copies (or a count
    // the callback cannot hold) with one would print a different run than
    // the client asked for, where `page_setup_chosen` refuses the same
    // shape instead of substituting its default.
    const copies: i32 = blk: {
        if (object.get("copies")) |_| {
            const raw = jsonInt(object, "copies") orelse return reject(
                reason,
                "print_chosen field \"copies\" must be an integer",
            );
            break :blk std.math.cast(i32, raw) orelse return reject(
                reason,
                "print_chosen field \"copies\" is out of range",
            );
        }
        break :blk 1;
    };
    if (copies < 1) {
        return reject(reason, "print_chosen field \"copies\" must be positive");
    }
    return .{ .from = from_page, .to = to_page, .copies = copies };
}

/// A font dialog's answer. A point size of 0 or less would reach the guest as
/// a zero or wrapped height, so it is refused the way a print page below 1 is.
const FontRequest = struct {
    face: []const u8,
    size: i32,
    bold: bool,
    italic: bool,
};

/// Reads `{ face, size, bold, italic }`. `face` and `size` are required; the
/// styles default to off, as the dialog shows them.
fn parseFontRequest(object: std.json.ObjectMap, reason: []u8) error{Malformed}!FontRequest {
    const face = jsonStr(object, "face") orelse return reject(
        reason,
        "font_chosen requires a string field \"face\" and an integer field \"size\"",
    );
    const pt_size = std.math.cast(i32, jsonInt(object, "size") orelse return reject(
        reason,
        "font_chosen requires a string field \"face\" and an integer field \"size\"",
    )) orelse return reject(reason, "font_chosen field \"size\" is out of range");
    if (pt_size < 1) return reject(reason, "font_chosen field \"size\" must be positive");
    // `bold` and `italic` default to off only when absent. A present value of
    // the wrong type is refused by name, like `copies` in `parsePrintRequest`,
    // rather than silently answering with the style off.
    const bold = try optionalBool(object, "bold", false, "font_chosen", reason);
    const italic = try optionalBool(object, "italic", false, "font_chosen", reason);
    return .{
        .face = face,
        .size = pt_size,
        .bold = bold,
        .italic = italic,
    };
}

/// A page-setup dialog's answer. The units are the guest's, tenths of a
/// millimetre for the paper and whatever margin unit the dialog announced.
const PageSetupRequest = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    paper_w: i32,
    paper_h: i32,
    orientation: i32,
};

/// Paper size the guest gets when the client names none, in tenths of a
/// millimetre: US Letter at the dialog's fixed point.
const default_paper_width = 8500;
const default_paper_height = 11000;

/// Reads `{ left, top, right, bottom, paperW, paperH, orientation }`. `left`
/// and `top` are required; the rest fall back to the defaults above, the way
/// `print_chosen` falls back to one copy. A value the callback cannot hold is
/// refused rather than replaced by a default, which would lay the page out
/// with a margin or a paper size the client never chose.
fn parsePageSetupRequest(object: std.json.ObjectMap, reason: []u8) error{Malformed}!PageSetupRequest {
    const required = "page_setup_chosen requires integer fields \"left\" and \"top\"";
    const left = jsonInt(object, "left") orelse return reject(reason, required);
    const top = jsonInt(object, "top") orelse return reject(reason, required);
    const paper_w = try optionalI32(object, "paperW", default_paper_width, "page_setup_chosen", reason);
    const paper_h = try optionalI32(object, "paperH", default_paper_height, "page_setup_chosen", reason);
    const orientation = try optionalI32(object, "orientation", 0, "page_setup_chosen", reason);
    // A paper size of zero or less has no page, and an orientation other than
    // portrait or landscape is not a setup the guest dialog can apply.
    if (paper_w <= 0 or paper_h <= 0) {
        return reject(reason, "page_setup_chosen fields \"paperW\" and \"paperH\" must be positive");
    }
    if (orientation != 0 and orientation != 1) {
        return reject(reason, "page_setup_chosen field \"orientation\" must be 0 or 1");
    }
    return .{
        .left = try narrowToI32(left, "page_setup_chosen", "left", reason),
        .top = try narrowToI32(top, "page_setup_chosen", "top", reason),
        .right = try optionalI32(object, "right", 0, "page_setup_chosen", reason),
        .bottom = try optionalI32(object, "bottom", 0, "page_setup_chosen", reason),
        .paper_w = paper_w,
        .paper_h = paper_h,
        .orientation = orientation,
    };
}

/// Narrows a client's integer to the i32 a dialog callback takes. Truncating
/// would answer with a different number than the client sent, so a value that
/// does not fit is refused by name.
fn narrowToI32(raw: i64, message_type: []const u8, key: []const u8, reason: []u8) error{Malformed}!i32 {
    return std.math.cast(i32, raw) orelse blk: {
        var msg_buf: [128]u8 = undefined;
        const msg = std.mem.print(&msg_buf, "{s} field \"{s}\" is out of range", .{ message_type, key }) catch
            "field is out of range";
        break :blk reject(reason, msg);
    };
}

/// A field with a default: only an absent field takes the default. A present
/// value of the wrong type is refused by name, as `copies` in
/// `parsePrintRequest` is, rather than answered with a margin or paper size
/// the client never chose; a value too large for the callback is refused by
/// `narrowToI32`.
fn optionalI32(
    object: std.json.ObjectMap,
    key: []const u8,
    default: i32,
    message_type: []const u8,
    reason: []u8,
) error{Malformed}!i32 {
    if (object.get(key) == null) return default;
    const raw = jsonInt(object, key) orelse {
        var msg_buf: [128]u8 = undefined;
        const msg = std.mem.print(&msg_buf, "{s} field \"{s}\" must be an integer", .{ message_type, key }) catch
            "field must be an integer";
        return reject(reason, msg);
    };
    return narrowToI32(raw, message_type, key, reason);
}

/// A boolean field with a default: only an absent field takes the default. A
/// present value of the wrong type is refused by name, as `copies` in
/// `parsePrintRequest` is.
fn optionalBool(
    object: std.json.ObjectMap,
    key: []const u8,
    default: bool,
    message_type: []const u8,
    reason: []u8,
) error{Malformed}!bool {
    const value = object.get(key) orelse return default;
    if (value != .bool) {
        var msg_buf: [128]u8 = undefined;
        const msg = std.mem.print(&msg_buf, "{s} field \"{s}\" must be a boolean", .{ message_type, key }) catch
            "field must be a boolean";
        return reject(reason, msg);
    }
    return value.bool;
}

/// Writes `msg` to `reason` and fails, so a rejection reason lives next to the
/// check that produces it.
fn reject(reason: []u8, msg: []const u8) error{Malformed} {
    if (reason.len < msg.len + 1) return error.Malformed;
    @memcpy(reason[0..msg.len], msg);
    reason[msg.len] = 0;
    return error.Malformed;
}

/// True if the request may talk to this UI. Browsers always send an Origin
/// header on WebSocket handshakes and on cross-site fetches; without this
/// check any webpage the user visits could open the UI's WebSocket, receive
/// the emulator's screen frames, and drive the guest with synthetic input
/// (cross-site WebSocket hijacking / DNS rebinding). Non-browser clients
/// (curl, tests) omit Origin and are allowed. The accepted origins follow
/// the configured bind address and port, not a hardcoded one.
fn originAllowed(req: *const std.http.Server.Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            return config.web_server.originAllowed(header.value);
        }
    }
    return true;
}

/// True only if the request carries a `Host` header naming this server.
/// A DNS-rebinding page reaches loopback under the attacker's name, so its
/// `Host` is that name even though the peer is local. A missing header is
/// refused: HTTP/1.1 requires `Host` on every request, and every real
/// WebSocket client (browser, curl, websocat) sends one, so accepting its
/// absence would let a header-stripping client sidestep the rebinding
/// check entirely while adding no legitimate client. `Origin` keeps its
/// absent-is-allowed rule above because non-browser clients legitimately
/// omit it and browsers always send it on a handshake.
fn hostAllowed(req: *const std.http.Server.Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            return config.web_server.hostAllowed(header.value);
        }
    }
    return false;
}

fn handleClientInner(stream: std.Io.net.Stream, client_id: u64) !void {
    // Name this connection's rejections in `sendError` (see its comment):
    // one handler thread serves one connection, so the threadlocal holds
    // exactly this client's id for every frame it dispatches.
    current_client_id = client_id;
    // Each client handler gets its own arena to avoid thread-safety issues
    // with the shared ArenaAllocator from main.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var in_buf: [max_ws_message_len]u8 = undefined;
    var out_buf: [8192]u8 = undefined;
    var r = std.Io.net.Stream.reader(stream, runtime.io(), &in_buf);
    var w = std.Io.net.Stream.writer(stream, runtime.io(), &out_buf);

    var server = std.http.Server.init(&r.interface, &w.interface);

    // One connection serves every asset the page asks for: the document, the
    // stylesheet and both scripts. A WebSocket upgrade ends the connection, and
    // so does any error response (std emits `connection: close` for those), so
    // the loop only continues on a well-formed static reply.
    while (true) {
        var req = server.receiveHead() catch |err| {
            if (err != error.EndOfStream and err != error.ConnectionResetByPeer) {
                log.warn("WebUI: client {d}: HTTP receiveHead error: {}", .{ client_id, err });
            }
            break;
        };

        const target = req.head.target;
        const query_start = std.mem.findScalar(u8, target, '?') orelse target.len;
        const req_path = target[0..query_start];

        if (std.mem.eql(u8, req_path, "/ws")) {
            if (!hostAllowed(&req)) {
                log.warn("WebUI: client {d}: WebSocket upgrade refused, host not allowed", .{client_id});
                try respondStatus(&req, .forbidden, "Forbidden", null);
                return stream.close(runtime.io());
            }
            if (!originAllowed(&req)) {
                log.warn("WebUI: client {d}: WebSocket upgrade refused, origin not allowed", .{client_id});
                try respondStatus(&req, .forbidden, "Forbidden", null);
                return stream.close(runtime.io());
            }
            if (!methodAllowed(req.head.method, websocket_allowed_methods)) {
                log.warn("WebUI: client {d}: WebSocket upgrade refused, method {s} not allowed", .{ client_id, @tagName(req.head.method) });
                try respondStatus(&req, .method_not_allowed, "Method not allowed", websocket_allowed_methods);
                return stream.close(runtime.io());
            }
            const upgrade = req.upgradeRequested();
            if (upgrade != .websocket) {
                log.warn("WebUI: client {d}: WebSocket upgrade refused, no upgrade requested", .{client_id});
                try respondStatus(&req, .bad_request, "Expected websocket upgrade", null);
                return stream.close(runtime.io());
            }

            clients_mutex.lock();
            if (clients.items.len >= max_ws_clients) {
                clients_mutex.unlock();
                log.warn("WebUI: client {d}: WebSocket upgrade refused, {d} clients already registered", .{ client_id, max_ws_clients });
                try respondStatus(&req, .service_unavailable, "Too many clients", null);
                return stream.close(runtime.io());
            }
            clients.append(g_allocator, .{ .stream = stream, .client_id = client_id }) catch |err| {
                // Registration failed, so broadcasts will never reach this
                // client; log it instead of silently dropping the socket from
                // every later frame. The client is still served by its
                // handler thread, so this is a warn, not a close.
                log.warn("WebUI: client {d}: cannot register for broadcasts: {}", .{ client_id, err });
            };
            clients_mutex.unlock();

            var ws = req.respondWebSocket(.{ .key = upgrade.websocket.? }) catch |err| {
                // Registered above, but the handshake failed: deregister or
                // the entry occupies one of max_ws_clients slots forever and
                // broadcasts keep writing to the closing fd. handleClient
                // closes the stream on this error return.
                clients_mutex.lock();
                for (clients.items, 0..) |entry, idx| {
                    if (entry.stream.socket.handle == stream.socket.handle) {
                        _ = clients.swapRemove(idx);
                        break;
                    }
                }
                clients_mutex.unlock();
                return err;
            };
            ws.flush() catch |err| {
                log.warn("WebUI: client {d}: WebSocket handshake flush failed: {}", .{ client_id, err });
            };
            // The connection is live for broadcasts now; this record is the
            // join point between the HTTP handshake and the frame records.
            log.info("WebUI: client {d}: WebSocket connected", .{client_id});

            // Frame last: the replayed set_resolution clears the canvas, and
            // a client drops a frame that does not fit the size it knows. The
            // guest may be mid-paint, so this frame is sent without being
            // remembered: its next push goes out even if the pixels match.
            replayCachedState(allocator);
            clients_mutex.lock();
            sent_frame_len = 0;
            broadcastLocked(&.{visibleFrame()}, .binary);
            clients_mutex.unlock();

            // Per-message arena reset with retained capacity so long-lived
            // connections (mouse/key streams) never leak JSON parse trees.
            var msg_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer msg_arena.deinit();

            while (true) {
                const msg = ws.readSmallMessage() catch |err| {
                    switch (err) {
                        // The frame's bytes are still unread, so the stream
                        // cannot be resynchronized and the connection ends
                        // either way; the client is told the limit first.
                        error.MessageOversize => sendError(&ws, "message exceeds the maximum frame size"),
                        error.ConnectionClose, error.EndOfStream => {},
                        else => log.warn("WebUI: client {d}: WebSocket read error: {}", .{ client_id, err }),
                    }
                    break;
                };
                // A frame the server cannot act on is answered with the error
                // envelope, like a text frame it cannot read.
                if (msg.opcode == .text) {
                    dispatchSocketMessage(&ws, msg_arena.allocator(), msg, client_id);
                    _ = msg_arena.reset(.retain_capacity);
                } else {
                    log.warn("WebUI: client {d}: rejected non-text WebSocket message (opcode={s})", .{ client_id, @tagName(msg.opcode) });
                    sendError(&ws, "only text messages are accepted");
                }
            }
            // Deregister BEFORE closing the socket: pushFrame/pushMessage run on
            // other threads and must never touch this fd again. After close() the
            // OS can recycle the descriptor for a freshly accepted connection (or
            // a file opened by the guest), and frames would be written into that
            // unrelated stream.
            // A broadcast that already dropped this client closed the fd
            // under clients_mutex; re-closing here would double-close a
            // recycled descriptor. The still-registered case (normal exit)
            // owns the close instead, under the same lock.
            clients_mutex.lock();
            var still_registered = false;
            for (clients.items, 0..) |entry, i| {
                if (entry.stream.socket.handle == stream.socket.handle) {
                    _ = clients.swapRemove(i);
                    still_registered = true;
                    break;
                }
            }
            if (still_registered) stream.close(runtime.io());
            clients_mutex.unlock();
            log.info("WebUI: client {d}: WebSocket disconnected", .{client_id});
        } else {
            // Static assets carry the same Host gate as the upgrade above.
            // A rebinding page that fetches the document under its own name
            // gets the UI script same-origin to that name, and the script's
            // WebSocket then opens to `window.location.host` — the
            // attacker's loopback name — which `hostAllowed` on `/ws` alone
            // would not stop once the page is already script-running under
            // the rebound origin. Every real browser request carries Host
            // (HTTP/1.1), so refusing absence costs no legitimate client.
            if (!hostAllowed(&req)) {
                log.warn("WebUI: client {d}: static request refused, host not allowed", .{client_id});
                try respondStatus(&req, .forbidden, "Forbidden", null);
                return stream.close(runtime.io());
            }
            if (!methodAllowed(req.head.method, static_allowed_methods)) {
                log.warn("WebUI: client {d}: static request refused, method {s} not allowed for {s}", .{ client_id, @tagName(req.head.method), req_path });
                try respondStatus(&req, .method_not_allowed, "Method not allowed", static_allowed_methods);
                return stream.close(runtime.io());
            }

            var file_path_buf: [256]u8 = undefined;
            var asset_path = req_path;
            if (std.mem.eql(u8, asset_path, "/")) asset_path = "/index.html";

            // The document and the favicon are served from the build, not
            // from disk: the document names the assets by digest, and only
            // this build knows those digests. Both keep stable URLs.
            if (std.mem.eql(u8, asset_path, "/index.html")) {
                const assets = @import("web_assets");
                try respondStaticContent(&req, assets.index_html, contentTypeForPath(asset_path).?);
                continue;
            }
            if (std.mem.eql(u8, asset_path, "/assets/favicon.svg")) {
                const assets = @import("web_assets");
                try respondStaticContent(&req, @field(assets, "assets/favicon.svg"), contentTypeForPath(asset_path).?);
                continue;
            }
            if (std.mem.eql(u8, asset_path, "/assets/og.png")) {
                const assets = @import("web_assets");
                try respondStaticContent(&req, @field(assets, "assets/og.png"), contentTypeForPath(asset_path).?);
                continue;
            }

            // The digested assets the document names exist only inside this
            // build: no file on disk carries those names, so they resolve here
            // or not at all. The content is what the digest covers, so the
            // response's own digest check still holds and the client is told
            // the asset cannot change.
            if (urlDigest(asset_path)) |digest| {
                const content = embeddedContent(digest) orelse {
                    log.warn("WebUI: client {d}: digested asset not embedded: {s}", .{ client_id, asset_path });
                    try respondStatus(&req, .not_found, "Not found", null);
                    return stream.close(runtime.io());
                };
                try respondStaticContent(&req, content, contentTypeForPath(asset_path).?);
                continue;
            }

            // The traversal/encoding refusal and the declared-asset lookup
            // are one gate (`staticPathGate`): rejecting ".." only keeps the
            // request inside `src/gui/`, which also holds the server's own
            // source, so the path is a lookup in the declared list rather
            // than a read of whatever the directory happens to hold.
            switch (staticPathGate(asset_path)) {
                .refused => {
                    log.warn("WebUI: client {d}: static request refused, path escapes asset root: {s}", .{ client_id, asset_path });
                    try respondStatus(&req, .forbidden, "Forbidden", null);
                    return stream.close(runtime.io());
                },
                .undeclared => {
                    log.warn("WebUI: client {d}: static request refused, asset not declared: {s}", .{ client_id, asset_path });
                    try respondStatus(&req, .not_found, "Not found", null);
                    return stream.close(runtime.io());
                },
                .allowed => {},
            }

            const full_path = std.mem.print(&file_path_buf, "src/gui{s}", .{asset_path}) catch {
                // Buffer overflow on a 256-byte path: a 500, or the close
                // alone leaves the operator unable to tell a client bug
                // from a dead storage path. Named so a run of these is
                // visible as one failure mode, not a dropped socket.
                log.err("WebUI: client {d}: asset path too long for buffer: {s}", .{ client_id, asset_path });
                try respondStatus(&req, .internal_server_error, "Internal server error", null);
                return stream.close(runtime.io());
            };

            // A declared asset requested by its plain name is served from
            // the build when the disk copy is the unedited source, so the
            // plain URL negotiates the same precompressed variant the
            // digested URL does instead of transferring the source
            // uncompressed (~100 KiB for app.js against ~24 KiB gzip).
            // The embedded copy is comment-stripped, so byte equality
            // with the source never holds for a stripped asset: the
            // comparison is the source digest the build embeds beside
            // each asset, hashed over the disk bytes. An edited file
            // (or a missing one) falls through to the disk read below
            // and revalidates on its own bytes, exactly as before.
            var served_embedded = false;
            if (embeddedByPath(asset_path)) |embedded| {
                if (std.Io.Dir.cwd().readFileAlloc(runtime.io(), full_path, std.heap.page_allocator, .limited(max_static_file_size))) |disk_bytes| {
                    defer std.heap.page_allocator.free(disk_bytes);
                    var disk_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(disk_bytes, &disk_digest, .{});
                    if (sourceDigestForPath(asset_path)) |source_digest| {
                        if (std.mem.eql(u8, &disk_digest, &source_digest)) {
                            try respondStaticContent(&req, embedded, contentTypeForPath(asset_path) orelse "application/octet-stream");
                            served_embedded = true;
                        }
                    }
                } else |_| {}
            }
            if (served_embedded) continue;

            if (try respondAssetFromDisk(&req, asset_path, full_path, client_id) == .close_connection) {
                return stream.close(runtime.io());
            }
        }
    }
    stream.close(runtime.io());
}

/// What serving one request leaves for the connection.
const ConnectionOutcome = enum {
    /// The reply is complete and the connection can take the next request.
    keep_serving,
    /// The reply was the last one on this connection.
    close_connection,
};

/// Serves one asset read from `src/gui/` on disk. The descriptor is opened
/// here and closed before returning on every path: the caller's connection loop
/// serves request after request, and a `defer` in that loop body would hold one
/// descriptor per request until the client happened to disconnect.
fn respondAssetFromDisk(
    req: *std.http.Server.Request,
    asset_path: []const u8,
    full_path: []const u8,
    client_id: u64,
) !ConnectionOutcome {
    var file = std.Io.Dir.cwd().openFile(runtime.io(), full_path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            try respondStatus(req, .not_found, "Not found", null);
        } else {
            try respondStatus(req, .internal_server_error, "Internal server error", null);
        }
        if (err != error.FileNotFound) {
            log.err("WebUI: client {d}: cannot open {s}: {s}, ending the connection", .{ client_id, full_path, @errorName(err) });
        }
        return .close_connection;
    };
    defer file.close(runtime.io());

    // Opening a directory succeeds on Linux, and reading it fails with
    // IsDir, so the request would end in a dropped connection instead of
    // a status the client can act on. A directory is not an asset.
    const stat = file.stat(runtime.io()) catch |err| {
        try respondStatus(req, .internal_server_error, "Internal server error", null);
        log.err("WebUI: client {d}: cannot stat {s}: {s}, ending the connection", .{ client_id, full_path, @errorName(err) });
        return .close_connection;
    };
    if (stat.kind != .file) {
        try respondStatus(req, .not_found, "Not found", null);
        return .close_connection;
    }

    const content_type = contentTypeForPath(asset_path) orelse "application/octet-stream";

    const file_size = stat.size;
    if (file_size > max_static_file_size) {
        try respondStatus(req, .payload_too_large, "File too large", null);
        return .close_connection;
    }
    // The connection arena lives for the socket, so a per-request page
    // buffer must not come from it: one keep-alive connection serving
    // asset after asset would retain every buffer until disconnect.
    var buffer = std.heap.page_allocator.alloc(u8, @intCast(file_size)) catch {
        log.err("WebUI: client {d}: cannot allocate {d} bytes for {s}", .{ client_id, file_size, full_path });
        try respondStatus(req, .internal_server_error, "Out of memory", null);
        return .close_connection;
    };
    defer std.heap.page_allocator.free(buffer);
    const bytes_read = file.readPositionalAll(runtime.io(), buffer, 0) catch |err| {
        try respondStatus(req, .internal_server_error, "Internal server error", null);
        log.err("WebUI: client {d}: cannot read {s}: {s}, ending the connection", .{ client_id, full_path, @errorName(err) });
        return .close_connection;
    };
    try respondStaticContent(req, buffer[0..bytes_read], content_type);
    return .keep_serving;
}

/// Fuzz entry point: drives one client frame through the real dispatch with
/// an in-memory writer and no guest backend attached. The renderer callbacks
/// stay null (the caller installs its own recorders) and the backend is
/// forced to `.none` for the call, so `text_sync`/`clipboard_sync` update the
/// edit cache instead of broadcasting to sockets that do not exist. Returns
/// the bytes written to `out` (WebSocket framing included).
pub fn handleSocketMessageForFuzz(allocator: std.mem.Allocator, data: []const u8, out: []u8) []const u8 {
    const saved_backend = renderer.active_backend;
    renderer.active_backend = .none;
    defer renderer.active_backend = saved_backend;
    var w: std.Io.Writer = .fixed(out);
    var ws: std.http.Server.WebSocket = .{ .input = undefined, .output = &w, .key = "" };
    // SmallMessage.data is []u8 (the read buffer it points into); copy so
    // const fuzzer input is never cast mutable.
    const copy = allocator.dupe(u8, data) catch return out[0..0];
    defer allocator.free(copy);
    const msg: std.http.Server.WebSocket.SmallMessage = .{ .data = copy, .opcode = .text };
    dispatchSocketMessage(&ws, allocator, msg, 0);
    return out[0..w.end];
}

/// Dispatches one text frame to the renderer callbacks. A message the server
/// cannot read or does not recognize is answered with the `{"type":"error"}`
/// envelope and the frame is dropped, so a bad send never desynchronizes the
/// connection. `allocator` is the connection arena, which owns the parse tree
/// for the life of the connection.
fn dispatchSocketMessage(ws: *std.http.Server.WebSocket, allocator: std.mem.Allocator, msg: std.http.Server.WebSocket.SmallMessage, client_id: u64) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, msg.data, .{}) catch {
        log.warn("WebSocket: client {d}: malformed JSON message (len={d})", .{ client_id, msg.data.len });
        sendError(ws, "malformed JSON message");
        return;
    };
    defer parsed.deinit();
    const root = parsed.value;

    // A message the server cannot read is answered with the same
    // {"type":"error",...} envelope as a message whose fields fail
    // validation, so a client has one way to learn a send failed.
    if (root != .object) {
        log.warn("WebUI: client {d}: message is not a JSON object (len={d})", .{ client_id, msg.data.len });
        sendError(ws, "message must be a JSON object");
        return;
    }
    const type_val = root.object.get("type") orelse {
        log.warn("WebUI: client {d}: message without a type field (len={d})", .{ client_id, msg.data.len });
        sendError(ws, "missing string field \"type\"");
        return;
    };
    if (type_val != .string) {
        log.warn("WebUI: client {d}: message type field is not a string (len={d})", .{ client_id, msg.data.len });
        sendError(ws, "field \"type\" must be a string");
        return;
    }
    if (std.mem.eql(u8, type_val.string, "command")) {
        if (jsonInt(root.object, "id")) |id| {
            if (std.math.cast(u32, id)) |cmd_id| {
                if (renderer.on_command) |cb| cb(cmd_id);
            } else {
                sendError(ws, "command field \"id\" is out of range");
            }
        } else {
            sendError(ws, "command requires an integer field \"id\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "open_file")) {
        if (jsonStr(root.object, "filename")) |file_val| {
            // `dir` defaults to Desktop only when it is absent. A present
            // value of the wrong type is refused by name, like `copies` in
            // `parsePrintRequest`, rather than opening a file from a
            // directory the client did not name.
            const dir_path: []const u8 = blk: {
                if (root.object.get("dir")) |_| {
                    break :blk jsonStr(root.object, "dir") orelse {
                        sendError(ws, "open_file field \"dir\" must be a string");
                        return;
                    };
                }
                break :blk "Desktop";
            };

            var rel_buf: [1024]u8 = undefined;
            const rel = std.mem.print(&rel_buf, "{s}/{s}", .{ dir_path, file_val }) catch {
                sendError(ws, "Path too long");
                return;
            };
            // Reject anything that resolves outside drive_c/
            // (absolute, drive-qualified, "..", NUL).
            var path_buf: [1024]u8 = undefined;
            const resolved = path_utils.virtualPathToDriveC(rel, &path_buf);
            if (resolved == 0) {
                sendError(ws, "Invalid path");
            } else if (!deliverLaunch(path_buf[0..resolved])) {
                sendError(ws, launch_without_handler_message);
            }
        } else {
            sendError(ws, "open_file requires a string field \"filename\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "browse_directory")) {
        // Client requests directory listing for navigation
        if (jsonStr(root.object, "path")) |path_val| {
            // Listing stays inside drive_c/; listDirectory
            // resolves and rejects escaping paths itself.
            renderer.listDirectory(path_val);
        } else {
            sendError(ws, "browse_directory requires a string field \"path\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "launch")) {
        // Desktop icon double-click: launch a file from drive_c/
        if (jsonStr(root.object, "path")) |path_val| {
            var path_buf: [1024]u8 = undefined;
            const resolved = path_utils.virtualPathToDriveC(path_val, &path_buf);
            if (resolved != 0) {
                if (!deliverLaunch(path_buf[0..resolved])) {
                    sendError(ws, launch_without_handler_message);
                }
            } else {
                sendError(ws, "Invalid path");
            }
        } else {
            sendError(ws, "launch requires a string field \"path\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "resize")) {
        const client_w = jsonInt(root.object, "clientW") orelse {
            sendError(ws, "resize requires integer fields \"clientW\" and \"clientH\"");
            return;
        };
        const client_h = jsonInt(root.object, "clientH") orelse {
            sendError(ws, "resize requires integer fields \"clientW\" and \"clientH\"");
            return;
        };
        const new_cw = std.math.cast(i32, client_w) orelse {
            sendError(ws, "resize field \"clientW\" is out of range");
            return;
        };
        const new_ch = std.math.cast(i32, client_h) orelse {
            sendError(ws, "resize field \"clientH\" is out of range");
            return;
        };
        // A non-positive client size reaches the guest as a zero or
        // wrapped window dimension, so it is refused here rather
        // than dropped without telling the client.
        if (new_cw <= 0 or new_ch <= 0) {
            sendError(ws, "resize fields \"clientW\" and \"clientH\" must be positive");
            return;
        }
        // The callback takes a usize, which is 32 bits wide on
        // wasm32: a client value above that narrows and panics. A present
        // value of the wrong type is refused by name, like `copies`, rather
        // than answered with the absent-field default; a negative value
        // keeps the documented clamp to 0.
        const size_type: usize = blk: {
            if (root.object.get("sizeType")) |_| {
                const raw = jsonInt(root.object, "sizeType") orelse {
                    sendError(ws, "resize field \"sizeType\" must be an integer");
                    return;
                };
                break :blk std.math.cast(usize, @max(raw, 0)) orelse {
                    sendError(ws, "resize field \"sizeType\" is out of range");
                    return;
                };
            }
            break :blk 0;
        };
        if (renderer.on_resize) |cb| cb(new_cw, new_ch, size_type);
    } else if (std.mem.eql(u8, type_val.string, "close")) {
        if (renderer.on_close) |cb| cb();
    } else if (std.mem.eql(u8, type_val.string, "font_chosen")) {
        var reason: [128]u8 = undefined;
        const request = parseFontRequest(root.object, &reason) catch {
            sendReason(ws, &reason);
            return;
        };
        if (renderer.on_font_chosen) |cb| cb(request.face, request.size, request.bold, request.italic);
    } else if (std.mem.eql(u8, type_val.string, "print_chosen")) {
        var reason: [128]u8 = undefined;
        const request = parsePrintRequest(root.object, &reason) catch {
            sendReason(ws, &reason);
            return;
        };
        if (renderer.on_print_chosen) |cb| cb(request.from, request.to, request.copies);
    } else if (std.mem.eql(u8, type_val.string, "page_setup_chosen")) {
        var reason: [128]u8 = undefined;
        const request = parsePageSetupRequest(root.object, &reason) catch {
            sendReason(ws, &reason);
            return;
        };
        if (renderer.on_page_setup_chosen) |cb| {
            cb(
                request.left,
                request.top,
                request.right,
                request.bottom,
                request.paper_w,
                request.paper_h,
                request.orientation,
            );
        }
    } else if (std.mem.eql(u8, type_val.string, "cancel_dialog")) {
        if (renderer.on_cancel_dialog) |cb| cb();
    } else if (std.mem.eql(u8, type_val.string, "message_box_select")) {
        const raw_id = jsonInt(root.object, "id") orelse {
            sendError(ws, "message_box_select requires an integer field \"id\"");
            return;
        };
        const chosen_id = std.math.cast(i32, raw_id) orelse {
            sendError(ws, "message_box_select field \"id\" is out of range");
            return;
        };
        // Result first, so a guest that observes chosen==true sees the id.
        renderer.message_box_result.store(chosen_id, .release);
        renderer.message_box_chosen.store(true, .release);
    } else if (std.mem.eql(u8, type_val.string, "find_action")) {
        // Parse: { action: "find_next"|"replace"|"replace_all"|"close",
        //          findText: "...", replaceText: "...",
        //          matchCase: bool, searchDown: bool }
        const action = jsonStr(root.object, "action") orelse {
            sendError(ws, "find_action requires string fields \"action\" and \"findText\"");
            return;
        };
        const find_text = jsonStr(root.object, "findText") orelse {
            sendError(ws, "find_action requires string fields \"action\" and \"findText\"");
            return;
        };
        // `replaceText` defaults to empty only when it is absent. A present
        // value of the wrong type is refused by name, like `matchCase`
        // below, rather than replacing with empty text.
        const replace_str: []const u8 = blk: {
            if (root.object.get("replaceText")) |_| {
                break :blk jsonStr(root.object, "replaceText") orelse {
                    sendError(ws, "find_action field \"replaceText\" must be a string");
                    return;
                };
            }
            break :blk "";
        };
        // `matchCase` and `searchDown` default only when absent. A present
        // value of the wrong type is refused by name, like `copies` in
        // `parsePrintRequest`, rather than silently searching a different
        // way than the client asked for.
        var find_reason: [128]u8 = undefined;
        const match_case = optionalBool(root.object, "matchCase", false, "find_action", &find_reason) catch {
            sendReason(ws, &find_reason);
            return;
        };
        const search_down = optionalBool(root.object, "searchDown", true, "find_action", &find_reason) catch {
            sendReason(ws, &find_reason);
            return;
        };
        if (!isFindAction(action)) {
            sendError(ws, "find_action field \"action\" must be \"find_next\", \"replace\", \"replace_all\", or \"close\"");
            return;
        }
        if (renderer.on_find_action) |cb| cb(action, find_text, replace_str, match_case, search_down);
    } else if (std.mem.eql(u8, type_val.string, "text_sync")) {
        // Frontend syncs textarea content to backend cache
        if (jsonStr(root.object, "text")) |text| {
            if (text.len > max_sync_text_len) {
                sendError(ws, "Text payload exceeds maximum size");
                return;
            }
            renderer.setEditTextFromSlice(text);
        } else {
            sendError(ws, "text_sync requires a string field \"text\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "clipboard_sync")) {
        // Browser clipboard → backend clipboard buffer
        if (jsonStr(root.object, "text")) |text| {
            if (text.len > max_sync_text_len) {
                sendError(ws, "Clipboard payload exceeds maximum size");
                return;
            }
            renderer.setClipboard(text);
        } else {
            sendError(ws, "clipboard_sync requires a string field \"text\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "color_selected")) {
        // Color dialog result: { color: 0xRRGGBB } (negative = cancel)
        if (jsonInt(root.object, "color")) |color| {
            if (color < 0) {
                if (renderer.on_cancel_dialog) |cb| cb();
            } else if (color > max_dialog_color) {
                sendError(ws, "color_selected field \"color\" is out of range");
            } else if (renderer.on_color_selected) |cb| {
                cb(@intCast(@as(u64, @bitCast(color)) & 0xFFFFFF));
            }
        } else {
            sendError(ws, "color_selected requires an integer field \"color\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "listbox_select")) {
        // Listbox item clicked: (id, index). Both fields narrow
        // to the callback's types, so an out-of-range value is
        // refused rather than narrowing, which panics and takes
        // the whole emulator down.
        const raw_id = jsonInt(root.object, "id") orelse {
            sendError(ws, "listbox_select requires integer fields \"id\" and \"index\"");
            return;
        };
        const raw_index = jsonInt(root.object, "index") orelse {
            sendError(ws, "listbox_select requires integer fields \"id\" and \"index\"");
            return;
        };
        const cb_id = std.math.cast(u32, raw_id) orelse {
            sendError(ws, "listbox_select field \"id\" is out of range");
            return;
        };
        const cb_index = std.math.cast(i32, raw_index) orelse {
            sendError(ws, "listbox_select field \"index\" is out of range");
            return;
        };
        if (renderer.on_listbox_select) |cb| {
            cb(cb_id, cb_index);
        }
    } else if (std.mem.eql(u8, type_val.string, "context_menu_select")) {
        // Context menu item selected. An id outside the callback's range is
        // refused rather than truncated, which would select a different item
        // than the client asked for, matching the check `command` and
        // `listbox_select` apply.
        if (contextMenuId(root.object)) |menu_id| {
            // Result first so a guest that observes
            // chosen==true also observes the result.
            renderer.context_menu_result.store(menu_id, .release);
            renderer.context_menu_chosen.store(true, .release);
        } else {
            sendError(ws, "context_menu_select requires an integer field \"id\" in u32 range");
        }
    } else if (std.mem.eql(u8, type_val.string, "set_volume")) {
        if (jsonInt(root.object, "volume")) |pct| {
            const linear = std.math.clamp(@as(f32, @floatFromInt(pct)) / 100.0, 0.0, 1.0);
            if (renderer.on_volume_change) |cb| cb(linear);
        } else {
            sendError(ws, "set_volume requires an integer field \"volume\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "keydown") or std.mem.eql(u8, type_val.string, "keyup")) {
        const is_down = std.mem.eql(u8, type_val.string, "keydown");
        if (jsonStr(root.object, "key")) |key| {
            // A key with no Win32 equivalent is not an
            // error: browsers report many more keys than
            // the guest window can use.
            const vk_code = mapBrowserKey(key);
            if (vk_code != 0) {
                if (renderer.on_key_event) |cb| cb(vk_code, is_down);
            }
        } else {
            sendError(ws, "key event requires a string field \"key\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "wheel")) {
        if (jsonInt(root.object, "delta")) |raw_delta| {
            const delta = std.math.cast(i32, raw_delta) orelse {
                sendError(ws, "wheel field \"delta\" is out of range");
                return;
            };
            // WM_MOUSEWHEEL carries the pointer position. A client that omits
            // x and y wheels at the window origin, which is where a wheel
            // arrives when the host UI has no pointer to report. A present
            // value of the wrong type or one that does not fit i32 is
            // refused by name, like `button` on a press, rather than
            // landing at a point the client did not send.
            const wheel_x: i32 = blk: {
                if (root.object.get("x")) |_| {
                    const raw = jsonInt(root.object, "x") orelse {
                        sendError(ws, "wheel field \"x\" must be an integer");
                        return;
                    };
                    break :blk std.math.cast(i32, raw) orelse {
                        sendError(ws, "wheel field \"x\" is out of range");
                        return;
                    };
                }
                break :blk 0;
            };
            const wheel_y: i32 = blk: {
                if (root.object.get("y")) |_| {
                    const raw = jsonInt(root.object, "y") orelse {
                        sendError(ws, "wheel field \"y\" must be an integer");
                        return;
                    };
                    break :blk std.math.cast(i32, raw) orelse {
                        sendError(ws, "wheel field \"y\" is out of range");
                        return;
                    };
                }
                break :blk 0;
            };
            if (renderer.on_wheel_event) |cb| cb(delta, wheel_x, wheel_y);
        } else {
            sendError(ws, "wheel requires an integer field \"delta\"");
        }
    } else if (std.mem.eql(u8, type_val.string, "mousedown") or
        std.mem.eql(u8, type_val.string, "mouseup") or
        std.mem.eql(u8, type_val.string, "mousemove"))
    {
        const x = std.math.cast(i32, jsonInt(root.object, "x") orelse {
            sendError(ws, "mouse event requires integer fields \"x\" and \"y\"");
            return;
        }) orelse {
            sendError(ws, "mouse event field \"x\" is out of range");
            return;
        };
        const y = std.math.cast(i32, jsonInt(root.object, "y") orelse {
            sendError(ws, "mouse event requires integer fields \"x\" and \"y\"");
            return;
        }) orelse {
            sendError(ws, "mouse event field \"y\" is out of range");
            return;
        };
        const is_move = std.mem.eql(u8, type_val.string, "mousemove");
        // `button` defaults to the primary button only when it is absent.
        // A present value of the wrong type or outside i32 must not fall
        // back to that default on a press: it would deliver a left click
        // for an event the client never described as one, where the
        // integer values with no Win32 equivalent (the middle button)
        // are dropped below. A move carries no button to act on, so it
        // ignores the field entirely, as the protocol documents.
        const button: i32 = blk: {
            if (is_move) break :blk 0;
            if (root.object.get("button")) |_| {
                const raw = jsonInt(root.object, "button") orelse {
                    sendError(ws, "mouse event field \"button\" must be an integer");
                    return;
                };
                break :blk std.math.cast(i32, raw) orelse {
                    sendError(ws, "mouse event field \"button\" is out of range");
                    return;
                };
            }
            break :blk 0;
        };
        const w32 = @import("../win32/constants.zig");
        // A browser reports the middle button as 1, and the guest window has
        // no use for it. Delivering it as the primary button would click
        // wherever the user scrolled, so a button with no Win32 equivalent is
        // dropped, the same way a key with no Win32 equivalent is.
        if (!is_move and button != 0 and button != 2) return;
        var msg_id: u32 = w32.WM_MOUSEMOVE;
        if (!is_move) {
            if (std.mem.eql(u8, type_val.string, "mousedown")) {
                msg_id = if (button == 2) w32.WM_RBUTTONDOWN else w32.WM_LBUTTONDOWN;
            } else {
                msg_id = if (button == 2) w32.WM_RBUTTONUP else w32.WM_LBUTTONUP;
            }
        }
        if (renderer.on_mouse_event) |cb| cb(msg_id, x, y);
    } else {
        // The client is told, but an operator debugging a stale or
        // forward-versioned tab otherwise cannot see which type the
        // server refused. Quote the type prefix only: the frame is
        // client-controlled and log.emit neutralizes control characters.
        log.warn("WebUI: client {d}: unknown message type '{s}' (len={d})", .{ client_id, type_val.string[0..text_utils.truncateUtf8(type_val.string, 64).len], msg.data.len });
        sendError(ws, "unknown message type");
    }
}

/// Largest asset the static branch reads into memory. Matches the
/// uncompressed size one desktop asset can plausibly reach.
const max_static_file_size = 10 * 1024 * 1024;

fn staticContentNotModified(req: *const std.http.Server.Request, etag: []const u8) bool {
    if (req.head.method != .GET and req.head.method != .HEAD) return false;
    var headers = req.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "if-none-match")) continue;
        var tags = std.mem.splitScalar(u8, header.value, ',');
        while (tags.next()) |value| {
            var tag = std.mem.trim(u8, value, " \t");
            if (std.mem.eql(u8, tag, "*")) return true;
            if (std.mem.startsWith(u8, tag, "W/")) tag = tag[2..];
            if (std.mem.eql(u8, tag, etag)) return true;
        }
    }
    return false;
}

fn acceptsGzip(req: *const std.http.Server.Request) bool {
    var gzip_quality: ?f32 = null;
    var wildcard_quality: f32 = 0;
    var identity_quality: f32 = 0;
    var headers = req.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "accept-encoding")) continue;
        var codings = std.mem.splitScalar(u8, header.value, ',');
        while (codings.next()) |coding| {
            var parts = std.mem.splitScalar(u8, coding, ';');
            const name = std.mem.trim(u8, parts.next().?, " \t");
            var quality: f32 = 1;
            while (parts.next()) |parameter| {
                const param = std.mem.trim(u8, parameter, " \t");
                if (std.mem.startsWith(u8, param, "q=")) {
                    quality = std.fmt.parseFloat(f32, param[2..]) catch 0;
                    if (!std.math.isFinite(quality) or quality < 0 or quality > 1) quality = 0;
                }
            }
            if (std.ascii.eqlIgnoreCase(name, "gzip")) {
                gzip_quality = quality;
            } else if (std.mem.eql(u8, name, "*")) {
                wildcard_quality = quality;
            } else if (std.ascii.eqlIgnoreCase(name, "identity")) {
                identity_quality = quality;
            }
        }
    }
    const quality = gzip_quality orelse wildcard_quality;
    return quality > 0 and quality >= identity_quality;
}

/// Whether `asset_path` ("/app.js") is one of the assets the build embeds.
/// The disk branch reads out of `src/gui/`, which also holds the server's own
/// source, so the request path has to be a lookup in that list.
fn isDeclaredAsset(asset_path: []const u8) bool {
    const list = @import("web_asset_paths.zig");
    if (asset_path.len == 0 or asset_path[0] != '/') return false;
    const name = asset_path[1..];
    for (list.assets) |asset| {
        if (std.mem.eql(u8, name, asset.path)) return true;
    }
    return false;
}

/// Verdict of the static-path gate on one request target (query already
/// split off by the caller): allowed names a declared asset the disk
/// branch may serve; refused carries a traversal, encoded-dot, encoded-
/// NUL or raw-NUL shape; undeclared is anything else.
pub const StaticPathGate = union(enum) {
    allowed: []const u8,
    refused: void,
    undeclared: void,
};

/// The static-path gate behind the disk branch: reject traversal
/// sequences, encoded variants and null bytes, then require a leading
/// `/` and a declared asset name. A digested URL resolves earlier in
/// the handler and never reaches this gate.
fn staticPathGate(req_path: []const u8) StaticPathGate {
    var asset_path = req_path;
    if (std.mem.eql(u8, asset_path, "/")) asset_path = "/index.html";
    if (std.mem.find(u8, asset_path, "..") != null or
        std.mem.find(u8, asset_path, "%2e") != null or
        std.mem.find(u8, asset_path, "%2E") != null or
        std.mem.find(u8, asset_path, "%00") != null or
        std.mem.findScalar(u8, asset_path, 0) != null)
    {
        return .refused;
    }
    if (asset_path.len == 0 or asset_path[0] != '/') return .refused;
    if (!isDeclaredAsset(asset_path)) return .undeclared;
    return .{ .allowed = asset_path };
}

/// Fuzz entry point: the static-path gate over raw request-target bytes.
pub const staticPathGateForFuzz = staticPathGate;

/// Fuzz entry point: the declared-asset lookup the gate ends with.
pub const isDeclaredAssetForFuzz = isDeclaredAsset;

/// Fuzz entry point: the digested-URL parse the handler tries first.
pub const urlDigestForFuzz = urlDigest;

/// The embedded content of the declared asset named by its plain path
/// ("/app.js"), or null when no embedded asset carries that name. The
/// document and favicon are already served this way by name; this is the
/// same lookup keyed by path for the plain-name branch in the handler.
fn embeddedByPath(asset_path: []const u8) ?[]const u8 {
    const assets = @import("web_assets");
    const list = @import("web_asset_paths.zig");
    if (asset_path.len == 0 or asset_path[0] != '/') return null;
    const name = asset_path[1..];
    inline for (list.assets) |asset| {
        if (std.mem.eql(u8, name, asset.path)) {
            if (std.mem.eql(u8, asset.path, "index.html")) return assets.index_html;
            return @field(assets, asset.path);
        }
    }
    return null;
}

/// The digest of the on-disk source an asset was embedded from, keyed by
/// plain path like `embeddedByPath`. The embedded bytes are the
/// comment-stripped copy, so only this digest can tell the server that a
/// disk file is the unedited source the embedded copy was stripped from.
fn sourceDigestForPath(asset_path: []const u8) ?[std.crypto.hash.sha2.Sha256.digest_length]u8 {
    const assets = @import("web_assets");
    const list = @import("web_asset_paths.zig");
    if (asset_path.len == 0 or asset_path[0] != '/') return null;
    const name = asset_path[1..];
    inline for (list.assets) |asset| {
        if (std.mem.eql(u8, name, asset.path)) {
            return @field(assets, asset.path ++ "_source_digest");
        }
    }
    return null;
}

/// The content of the embedded asset `digest` names, or null when no embedded
/// asset has that digest.
fn embeddedContent(digest: [32]u8) ?[]const u8 {
    const assets = @import("web_assets");
    const list = @import("web_asset_paths.zig");
    inline for (list.assets) |asset| {
        if (std.mem.eql(u8, &digest, &@field(assets, asset.path ++ "_digest"))) return @field(assets, asset.path);
    }
    return null;
}

/// The gzip variant of the content `digest` names, or null when no embedded
/// asset has that digest or none of them carries a compressed variant. Every
/// embedded asset carries one; the icons are not embedded at all, but inlined
/// as `data:` URIs in the document and script that draw them.
fn precompressedContent(digest: [32]u8) ?[]const u8 {
    const assets = @import("web_assets");
    const list = @import("web_asset_paths.zig");
    inline for (list.assets) |asset| {
        if (!asset.precompress) continue;
        if (std.mem.eql(u8, &digest, &@field(assets, asset.path ++ "_digest"))) return @field(assets, asset.path ++ "_gzip");
    }
    return null;
}

/// The digest an asset URL carries, as "/win2k-<64 hex>.css" is the name the
/// build gives `/win2k.css`. Null for any other path, including an asset that
/// is not embedded, so the digest never invents cacheability.
fn urlDigest(target: []const u8) ?[std.crypto.hash.sha2.Sha256.digest_length]u8 {
    const query_start = std.mem.findScalar(u8, target, '?') orelse target.len;
    const req_path = target[0..query_start];
    if (req_path.len == 0 or req_path[0] != '/') return null;
    const name = req_path[1..];
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    const dash = std.mem.findScalarLast(u8, name[0..dot], '-') orelse return null;
    const hex = name[dash + 1 .. dot];
    if (hex.len != 64) return null;
    const stem = name[0..dash];
    if (!isEmbeddedName(stem, name[dot..])) return null;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, hex) catch return null;
    return digest;
}

/// Whether `{s}{s}` names one of the embedded assets, with `stem` the path
/// minus its extension.
fn isEmbeddedName(stem: []const u8, ext: []const u8) bool {
    const list = @import("web_asset_paths.zig");
    inline for (list.assets) |asset| {
        const asset_ext = std.fs.path.extension(asset.path);
        if (std.mem.eql(u8, stem, asset.path[0 .. asset.path.len - asset_ext.len]) and std.mem.eql(u8, ext, asset_ext)) return true;
    }
    return false;
}

fn staticCsp(buf: []u8) []const u8 {
    var ws_buf: [config.max_url_len]u8 = undefined;
    return std.mem.print(buf, "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' {s}; object-src 'none'; base-uri 'none'; frame-ancestors 'none'", .{config.web_server.wsUrl(&ws_buf)}) catch "default-src 'self'; script-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'";
}

/// Returns the build-time SHA-256 digest when `content` is an embedded asset
/// slice, avoiding per-request re-hashing of immutable assets.
fn embeddedContentDigest(content: []const u8) ?[std.crypto.hash.sha2.Sha256.digest_length]u8 {
    const assets = @import("web_assets");
    const list = @import("web_asset_paths.zig");
    inline for (list.assets) |asset| {
        const bytes: []const u8 = if (std.mem.eql(u8, asset.path, "index.html"))
            assets.index_html
        else
            @field(assets, asset.path);
        if (content.ptr == bytes.ptr and content.len == bytes.len) {
            return @field(assets, asset.path ++ "_digest");
        }
    }
    return null;
}

fn respondStaticContent(req: *std.http.Server.Request, content: []const u8, content_type: []const u8) !void {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    if (embeddedContentDigest(content)) |known| {
        digest = known;
    } else {
        std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    }
    const content_digest = digest;
    // A digested URL promises the bytes it names. One that does not match is a
    // stale name, and serving it would pin a different asset in a cache entry
    // the client is told never to revalidate.
    const cache_control = if (urlDigest(req.head.target)) |url_digest| blk: {
        if (!std.mem.eql(u8, &url_digest, &content_digest)) {
            try respondStatus(req, .not_found, "Not found", null);
            return;
        }
        break :blk "public, max-age=31536000, immutable";
    } else "private, no-cache";
    const candidate = if (acceptsGzip(req)) precompressedContent(content_digest) else null;
    const compressed = if (candidate) |bytes| (if (bytes.len < content.len) bytes else null) else null;
    const body = compressed orelse content;
    if (compressed != null) std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    var etag_buf: [digest.len * 2 + 2]u8 = undefined;
    const etag = try std.mem.print(&etag_buf, "\"{s}\"", .{std.fmt.bytesToHex(digest, .lower)});

    var csp_buf: [512]u8 = undefined;
    const csp = staticCsp(&csp_buf);
    if (staticContentNotModified(req, etag)) {
        // A 304 has to describe the representation it revalidated, so a
        // client that negotiated gzip sees the same Content-Encoding it would
        // have seen on the 200. It also has to leave the connection open:
        // Request.respond can omit content-length only by forcing the
        // connection closed, and that would cost a new handshake for the next
        // asset on the page.
        try respondNotModified(req, etag, cache_control, compressed != null, csp);
        return;
    }

    const response_headers = [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "etag", .value = etag },
        .{ .name = "cache-control", .value = cache_control },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "x-frame-options", .value = "DENY" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        .{ .name = "content-security-policy", .value = csp },
        .{ .name = "vary", .value = "Accept-Encoding" },
        .{ .name = "content-encoding", .value = "gzip" },
    };
    try req.respond(body, .{ .keep_alive = true, .extra_headers = response_headers[0 .. response_headers.len - @intFromBool(compressed == null)] });
}

/// Writes a 304 without `content-length` and without closing the connection.
/// `Request.respond` can leave content-length off a bodyless response only by
/// taking `transfer_encoding = .none`, which also marks the connection for
/// closing, so every revalidated asset would cost a fresh handshake. Reached
/// for GET and HEAD, which carry no request body, so the reader is ready for
/// the next head. The security headers are repeated so a client that treats
/// the 304 as a full header replacement does not drop them.
fn respondNotModified(req: *std.http.Server.Request, etag: []const u8, cache_control: []const u8, compressed: bool, csp: []const u8) !void {
    const keep_alive = req.head.keep_alive;
    req.server.reader.state = if (keep_alive) .ready else .closing;
    const out = req.server.out;
    try out.writeAll("HTTP/1.1 304 Not Modified\r\n");
    try out.writeAll("etag: ");
    try out.writeAll(etag);
    try out.writeAll("\r\ncache-control: ");
    try out.writeAll(cache_control);
    try out.writeAll("\r\nx-content-type-options: nosniff\r\nx-frame-options: DENY\r\nreferrer-policy: no-referrer\r\nvary: Accept-Encoding\r\ncontent-security-policy: ");
    try out.writeAll(csp);
    try out.writeAll("\r\n");
    if (compressed) try out.writeAll("content-encoding: gzip\r\n");
    if (!keep_alive) try out.writeAll("connection: close\r\n");
    try out.writeAll("\r\n");
    try out.flush();
}

test "the error envelope stays parseable when the message names a field" {
    const messages = [_][]const u8{
        "field \"type\" must be a string",
        "resize requires integer fields \"clientW\" and \"clientH\"",
        "Path too long",
        "a\\b",
    };
    for (messages) |message| {
        var buf: [max_error_message_len * 6 + 64]u8 = undefined;
        const frame = errorFrame(message, &buf).?;
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("error", parsed.value.object.get("type").?.string);
        try std.testing.expectEqualStrings(message, parsed.value.object.get("message").?.string);
    }
}

const launch_recorder = struct {
    var last: []const u8 = "";

    fn record(path: []const u8) void {
        last = path;
    }
};

test "a desktop launch with no waiting handler is reported, not dropped" {
    const previous = renderer.on_file_uploaded;
    defer renderer.on_file_uploaded = previous;

    renderer.on_file_uploaded = null;
    try std.testing.expect(!deliverLaunch("drive_c/Desktop/game.exe"));

    launch_recorder.last = "";
    renderer.on_file_uploaded = &launch_recorder.record;
    try std.testing.expect(deliverLaunch("drive_c/Desktop/game.exe"));
    try std.testing.expectEqualStrings("drive_c/Desktop/game.exe", launch_recorder.last);
}

test "accept retries back off from the base delay and stop at the ceiling" {
    // 0 wraps `failures - 1` without the saturating subtraction.
    try std.testing.expectEqual(accept_retry_base_delay_ms, acceptRetryDelayMs(0));
    try std.testing.expectEqual(accept_retry_base_delay_ms, acceptRetryDelayMs(1));
    try std.testing.expectEqual(@as(i64, 2), acceptRetryDelayMs(2));
    try std.testing.expectEqual(@as(i64, 4), acceptRetryDelayMs(3));
    // A long run of failures must keep the delay bounded, not double forever.
    for (1..1000) |failures| {
        try std.testing.expect(acceptRetryDelayMs(@intCast(failures)) <= accept_retry_max_delay_ms);
    }
    try std.testing.expectEqual(accept_retry_max_delay_ms, acceptRetryDelayMs(1000));
}

test "only the dialog's find actions are accepted" {
    for ([_][]const u8{ "find_next", "replace", "replace_all", "close" }) |action| {
        try std.testing.expect(isFindAction(action));
    }
    for ([_][]const u8{ "", "next", "findnext", "replaceall", "Find_Next", "close " }) |action| {
        try std.testing.expect(!isFindAction(action));
    }
}

test "the print dialog answer is validated before it reaches the guest" {
    const cases = [_]struct { body: []const u8, expected: ?PrintRequest }{
        .{ .body = "{\"type\":\"print_chosen\",\"from\":1,\"to\":3}", .expected = .{ .from = 1, .to = 3, .copies = 1 } },
        .{ .body = "{\"from\":1,\"to\":2,\"copies\":4}", .expected = .{ .from = 1, .to = 2, .copies = 4 } },
        // A missing or wrong-typed page is a malformed request, a page or copy
        // count below 1 is out of range, and both name the field.
        .{ .body = "{\"type\":\"print_chosen\",\"to\":2}", .expected = null },
        .{ .body = "{\"type\":\"print_chosen\",\"from\":\"1\",\"to\":2}", .expected = null },
        .{ .body = "{\"type\":\"print_chosen\",\"from\":0,\"to\":2}", .expected = null },
        .{ .body = "{\"type\":\"print_chosen\",\"from\":1,\"to\":-1}", .expected = null },
        .{ .body = "{\"type\":\"print_chosen\",\"from\":1,\"to\":2,\"copies\":0}", .expected = null },
        // A present copies value the callback cannot hold is refused by
        // name, like `from`/`to`, rather than answered with one copy.
        .{ .body = "{\"type\":\"print_chosen\",\"from\":1,\"to\":2,\"copies\":4294967296}", .expected = null },
        .{ .body = "{\"type\":\"print_chosen\",\"from\":1,\"to\":2,\"copies\":\"4\"}", .expected = null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.body, .{});
        defer parsed.deinit();
        var reason: [128]u8 = undefined;
        const request = parsePrintRequest(parsed.value.object, &reason) catch |err| {
            try std.testing.expectEqual(error.Malformed, err);
            try std.testing.expect(case.expected == null);
            const message = reason[0 .. std.mem.findScalar(u8, &reason, 0) orelse return error.TestUnexpectedResult];
            try std.testing.expect(std.mem.startsWith(u8, message, "print_chosen"));
            continue;
        };
        try std.testing.expect(case.expected != null);
        try std.testing.expectEqual(case.expected.?, request);
    }
}

test "the frame limit covers the largest payload the protocol documents" {
    // A client that sends a full-length text_sync or clipboard_sync has to
    // reach the handler that reports the payload as too long, not the frame
    // reader, which ends the connection without reading the frame.
    // Pin the arithmetic, not just >: max_ws_message_len is declared as
    // payload + envelope, and a 1-byte envelope would still satisfy > while
    // dropping a maximal escaped payload at the frame reader.
    try std.testing.expectEqual(@as(usize, 1024), max_message_envelope_len);
    try std.testing.expectEqual(max_sync_text_len + max_message_envelope_len, max_ws_message_len);
    try std.testing.expect(max_ws_message_len > max_sync_text_len);
}

test "a page setup answer is validated before it reaches the guest" {
    const cases = [_]struct { body: []const u8, expected: ?PageSetupRequest }{
        .{
            .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440}",
            .expected = .{ .left = 720, .top = 1440, .right = 0, .bottom = 0, .paper_w = default_paper_width, .paper_h = default_paper_height, .orientation = 0 },
        },
        .{
            .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"right\":360,\"bottom\":360,\"paperW\":11900,\"paperH\":16840,\"orientation\":1}",
            .expected = .{ .left = 720, .top = 1440, .right = 360, .bottom = 360, .paper_w = 11900, .paper_h = 16840, .orientation = 1 },
        },
        // A missing margin is malformed, and a value too large for the
        // callback is refused rather than answered with a default margin the
        // client never chose.
        .{ .body = "{\"type\":\"page_setup_chosen\",\"top\":1440}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":\"720\",\"top\":1440}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":4294967296,\"top\":1440}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"paperH\":4294967296}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"paperW\":0}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"paperH\":-1}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"orientation\":2}", .expected = null },
        // An optional field of the wrong type is refused by name rather than
        // answered with a default margin or paper size; an absent one still
        // takes its default (first case above).
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"right\":\"360\"}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"paperW\":null}", .expected = null },
        .{ .body = "{\"type\":\"page_setup_chosen\",\"left\":720,\"top\":1440,\"orientation\":true}", .expected = null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.body, .{});
        defer parsed.deinit();
        var reason: [128]u8 = undefined;
        const request = parsePageSetupRequest(parsed.value.object, &reason) catch |err| {
            try std.testing.expectEqual(error.Malformed, err);
            try std.testing.expect(case.expected == null);
            const message = reason[0 .. std.mem.findScalar(u8, &reason, 0) orelse return error.TestUnexpectedResult];
            try std.testing.expect(std.mem.startsWith(u8, message, "page_setup_chosen"));
            continue;
        };
        try std.testing.expect(case.expected != null);
        try std.testing.expectEqual(case.expected.?, request);
    }
}

test "a font answer is validated before it reaches the guest" {
    const cases = [_]struct { body: []const u8, expected: ?FontRequest }{
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\",\"size\":12}", .expected = .{ .face = "Arial", .size = 12, .bold = false, .italic = false } },
        .{
            .body = "{\"type\":\"font_chosen\",\"face\":\"Times New Roman\",\"size\":9,\"bold\":true,\"italic\":true}",
            .expected = .{ .face = "Times New Roman", .size = 9, .bold = true, .italic = true },
        },
        .{ .body = "{\"type\":\"font_chosen\",\"size\":12}", .expected = null },
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\"}", .expected = null },
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\",\"size\":\"12\"}", .expected = null },
        // A point size below 1 reaches the guest as a zero or wrapped height.
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\",\"size\":0}", .expected = null },
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\",\"size\":-12}", .expected = null },
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\",\"size\":4294967296}", .expected = null },
        // A style of the wrong type is refused by name rather than silently
        // answered with the style off; an absent style still defaults off.
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\",\"size\":12,\"bold\":\"yes\"}", .expected = null },
        .{ .body = "{\"type\":\"font_chosen\",\"face\":\"Arial\",\"size\":12,\"italic\":null}", .expected = null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.body, .{});
        defer parsed.deinit();
        var reason: [128]u8 = undefined;
        const request = parseFontRequest(parsed.value.object, &reason) catch |err| {
            try std.testing.expectEqual(error.Malformed, err);
            try std.testing.expect(case.expected == null);
            const message = reason[0 .. std.mem.findScalar(u8, &reason, 0) orelse return error.TestUnexpectedResult];
            try std.testing.expect(std.mem.startsWith(u8, message, "font_chosen"));
            continue;
        };
        try std.testing.expect(case.expected != null);
        try std.testing.expectEqualStrings(case.expected.?.face, request.face);
        try std.testing.expectEqual(case.expected.?.size, request.size);
        try std.testing.expectEqual(case.expected.?.bold, request.bold);
        try std.testing.expectEqual(case.expected.?.italic, request.italic);
    }
}

test "a context menu id outside u32 is refused rather than truncated" {
    const cases = [_]struct { body: []const u8, expected: ?u32 }{
        .{ .body = "{\"id\":0}", .expected = 0 },
        .{ .body = "{\"id\":7}", .expected = 7 },
        .{ .body = "{\"id\":4294967295}", .expected = 4294967295 },
        // Truncating this to 32 bits would select a different menu item than
        // the client asked for.
        .{ .body = "{\"id\":4294967296}", .expected = null },
        .{ .body = "{\"id\":-1}", .expected = null },
        .{ .body = "{\"id\":\"7\"}", .expected = null },
        .{ .body = "{}", .expected = null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, contextMenuId(parsed.value.object));
    }
}

test "endpoints answer an unsupported method with 405 and their Allow list" {
    try std.testing.expect(methodAllowed(.GET, static_allowed_methods));
    try std.testing.expect(methodAllowed(.HEAD, static_allowed_methods));
    try std.testing.expect(!methodAllowed(.POST, static_allowed_methods));
    try std.testing.expect(!methodAllowed(.PUT, static_allowed_methods));
    try std.testing.expect(!methodAllowed(.DELETE, static_allowed_methods));
    try std.testing.expect(methodAllowed(.GET, websocket_allowed_methods));
    try std.testing.expect(!methodAllowed(.HEAD, websocket_allowed_methods));
    try std.testing.expect(!methodAllowed(.POST, websocket_allowed_methods));

    var input = std.Io.Reader.fixed("POST /app.js HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var server = std.http.Server.init(&input, &output.writer);
    var req = try server.receiveHead();
    try std.testing.expect(!methodAllowed(req.head.method, static_allowed_methods));
    try respondStatus(&req, .method_not_allowed, "Method not allowed", static_allowed_methods);
    const response = output.written();
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 405 Method Not Allowed\r\n"));
    try std.testing.expect(std.mem.find(u8, response, "\r\nallow: GET, HEAD\r\n") != null);
    try std.testing.expect(std.mem.find(u8, response, "\r\ncontent-type: text/plain; charset=utf-8\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "\r\n\r\nMethod not allowed"));
}

test "a rejected client message is logged with its client id, not only answered" {
    // The rejection must reach the operator log as well as the client:
    // a stale tab's bad frame was previously visible only in the browser.
    // `current_client_id` is the threadlocal `sendError` reads; set it
    // for this thread, drive a refusal through the real dispatch, and
    // check the error frame still comes back (the log line itself goes
    // to stderr at .fatal minimum in tests, so it is not asserted here —
    // the frame and the absence of a crash are what this pins).
    const saved = current_client_id;
    defer current_client_id = saved;
    current_client_id = 4242;

    var out_buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    var ws: std.http.Server.WebSocket = .{
        .input = undefined,
        .output = &w,
        .key = "",
    };
    // An unknown type is refused and answered, never delivered.
    const body = "{\"type\":\"no_such_type\"}";
    const msg: std.http.Server.WebSocket.SmallMessage = .{
        .data = @constCast(body),
        .opcode = .text,
    };
    dispatchSocketMessage(&ws, std.testing.allocator, msg, 4242);
    try std.testing.expect(w.end > 0);
    try std.testing.expect(std.mem.indexOf(u8, out_buf[0..w.end], "unknown message type") != null);
}

const mouse_recorder = struct {
    var calls: usize = 0;
    var last_msg: u32 = 0;

    fn record(msg_id: u32, _: i32, _: i32) void {
        calls += 1;
        last_msg = msg_id;
    }
};

test "a mouse press with an unusable button is refused, not delivered as a left click" {
    const previous = renderer.on_mouse_event;
    defer renderer.on_mouse_event = previous;
    renderer.on_mouse_event = &mouse_recorder.record;

    const w32 = @import("../win32/constants.zig");

    // Drives one text frame through the real dispatch. The WebSocket is
    // never opened: `dispatchSocketMessage` needs only a writer for the
    // error frame, and the recorder is the assertion that matters.
    const drive = struct {
        fn drive(body_in: []const u8) void {
            var body_buf: [128]u8 = undefined;
            @memcpy(body_buf[0..body_in.len], body_in);
            const body = body_buf[0..body_in.len];
            var out_buf: [8192]u8 = undefined;
            // An in-memory writer, not a socket with handle -1: `sendError`
            // flushes through it, and writing a closed fd panics in the
            // threaded Io backend instead of returning an error to drop.
            // The recorder is the assertion; the frame bytes are discarded.
            var w: std.Io.Writer = .fixed(&out_buf);
            var ws: std.http.Server.WebSocket = .{
                .input = undefined,
                .output = &w,
                .key = "",
            };
            const msg: std.http.Server.WebSocket.SmallMessage = .{
                .data = body,
                .opcode = .text,
            };
            dispatchSocketMessage(&ws, std.testing.allocator, msg, 0);
        }
    }.drive;

    const refused = [_][]const u8{
        "{\"type\":\"mousedown\",\"x\":1,\"y\":2,\"button\":\"2\"}",
        "{\"type\":\"mousedown\",\"x\":1,\"y\":2,\"button\":4294967296}",
        "{\"type\":\"mouseup\",\"x\":1,\"y\":2,\"button\":-4294967296}",
    };
    for (refused) |body| {
        mouse_recorder.calls = 0;
        drive(body);
        try std.testing.expectEqual(@as(usize, 0), mouse_recorder.calls);
    }

    // An absent button keeps the documented default (the primary button),
    // and a middle-button integer keeps the documented drop.
    mouse_recorder.calls = 0;
    drive("{\"type\":\"mousedown\",\"x\":1,\"y\":2}");
    try std.testing.expectEqual(@as(usize, 1), mouse_recorder.calls);
    try std.testing.expectEqual(w32.WM_LBUTTONDOWN, mouse_recorder.last_msg);

    mouse_recorder.calls = 0;
    drive("{\"type\":\"mousedown\",\"x\":1,\"y\":2,\"button\":1}");
    try std.testing.expectEqual(@as(usize, 0), mouse_recorder.calls);

    // A move is delivered whatever `button` holds, including a value a
    // press would refuse: it carries no button to act on.
    mouse_recorder.calls = 0;
    drive("{\"type\":\"mousemove\",\"x\":1,\"y\":2,\"button\":\"0\"}");
    try std.testing.expectEqual(@as(usize, 1), mouse_recorder.calls);
    try std.testing.expectEqual(w32.WM_MOUSEMOVE, mouse_recorder.last_msg);
}

const find_recorder = struct {
    var calls: usize = 0;
    var last_match_case: bool = false;
    var last_search_down: bool = false;

    fn record(_: []const u8, _: []const u8, _: []const u8, match_case: bool, search_down: bool) void {
        calls += 1;
        last_match_case = match_case;
        last_search_down = search_down;
    }
};

test "a find action with a wrong-typed style flag is refused, not searched differently" {
    const previous = renderer.on_find_action;
    defer renderer.on_find_action = previous;
    renderer.on_find_action = &find_recorder.record;

    const drive = struct {
        fn drive(body: []const u8) void {
            var out_buf: [8192]u8 = undefined;
            var w: std.Io.Writer = .fixed(&out_buf);
            var ws: std.http.Server.WebSocket = .{
                .input = undefined,
                .output = &w,
                .key = "",
            };
            const msg: std.http.Server.WebSocket.SmallMessage = .{
                .data = @constCast(body),
                .opcode = .text,
            };
            dispatchSocketMessage(&ws, std.testing.allocator, msg, 0);
        }
    }.drive;

    find_recorder.calls = 0;
    drive("{\"type\":\"find_action\",\"action\":\"find_next\",\"findText\":\"x\",\"matchCase\":\"yes\"}");
    try std.testing.expectEqual(@as(usize, 0), find_recorder.calls);

    find_recorder.calls = 0;
    drive("{\"type\":\"find_action\",\"action\":\"find_next\",\"findText\":\"x\",\"searchDown\":null}");
    try std.testing.expectEqual(@as(usize, 0), find_recorder.calls);

    // Absent flags keep their defaults: no match-case, search down.
    find_recorder.calls = 0;
    drive("{\"type\":\"find_action\",\"action\":\"find_next\",\"findText\":\"x\"}");
    try std.testing.expectEqual(@as(usize, 1), find_recorder.calls);
    try std.testing.expect(!find_recorder.last_match_case);
    try std.testing.expect(find_recorder.last_search_down);
}

const file_recorder = struct {
    var calls: usize = 0;
    var last: []const u8 = "";

    fn record(path: []const u8) void {
        calls += 1;
        last = path;
    }
};

const resize_recorder = struct {
    var calls: usize = 0;

    fn record(_: i32, _: i32, _: usize) void {
        calls += 1;
    }
};

const wheel_recorder = struct {
    var calls: usize = 0;
    var last_x: i32 = 0;
    var last_y: i32 = 0;

    fn record(_: i32, x: i32, y: i32) void {
        calls += 1;
        last_x = x;
        last_y = y;
    }
};

test "a present optional field of the wrong type is refused, not defaulted" {
    const previous_file = renderer.on_file_uploaded;
    const previous_resize = renderer.on_resize;
    const previous_wheel = renderer.on_wheel_event;
    const previous_find = renderer.on_find_action;
    defer {
        renderer.on_file_uploaded = previous_file;
        renderer.on_resize = previous_resize;
        renderer.on_wheel_event = previous_wheel;
        renderer.on_find_action = previous_find;
    }
    renderer.on_file_uploaded = &file_recorder.record;
    renderer.on_resize = &resize_recorder.record;
    renderer.on_wheel_event = &wheel_recorder.record;
    renderer.on_find_action = &find_recorder.record;

    const drive = struct {
        fn drive(body: []const u8) void {
            var out_buf: [8192]u8 = undefined;
            var w: std.Io.Writer = .fixed(&out_buf);
            var ws: std.http.Server.WebSocket = .{
                .input = undefined,
                .output = &w,
                .key = "",
            };
            const msg: std.http.Server.WebSocket.SmallMessage = .{
                .data = @constCast(body),
                .opcode = .text,
            };
            dispatchSocketMessage(&ws, std.testing.allocator, msg, 0);
        }
    }.drive;

    // `dir` present but not a string is refused instead of opening the
    // file from Desktop.
    file_recorder.calls = 0;
    drive("{\"type\":\"open_file\",\"filename\":\"game.exe\",\"dir\":7}");
    try std.testing.expectEqual(@as(usize, 0), file_recorder.calls);

    // An absent `dir` keeps its documented default.
    file_recorder.calls = 0;
    drive("{\"type\":\"open_file\",\"filename\":\"game.exe\"}");
    try std.testing.expectEqual(@as(usize, 1), file_recorder.calls);
    try std.testing.expectEqualStrings("drive_c/Desktop/game.exe", file_recorder.last);

    // `sizeType` present but not an integer is refused instead of
    // answered with the absent-field default.
    resize_recorder.calls = 0;
    drive("{\"type\":\"resize\",\"clientW\":800,\"clientH\":600,\"sizeType\":\"1\"}");
    try std.testing.expectEqual(@as(usize, 0), resize_recorder.calls);

    // `replaceText` present but not a string is refused instead of
    // replacing with empty text.
    find_recorder.calls = 0;
    drive("{\"type\":\"find_action\",\"action\":\"replace\",\"findText\":\"x\",\"replaceText\":7}");
    try std.testing.expectEqual(@as(usize, 0), find_recorder.calls);

    // `wheel` x/y present but not integers are refused instead of
    // wheeling at the window origin.
    wheel_recorder.calls = 0;
    drive("{\"type\":\"wheel\",\"delta\":120,\"x\":\"5\"}");
    try std.testing.expectEqual(@as(usize, 0), wheel_recorder.calls);
    wheel_recorder.calls = 0;
    drive("{\"type\":\"wheel\",\"delta\":120,\"y\":null}");
    try std.testing.expectEqual(@as(usize, 0), wheel_recorder.calls);

    // Absent wheel coordinates keep the documented origin default.
    wheel_recorder.calls = 0;
    drive("{\"type\":\"wheel\",\"delta\":120}");
    try std.testing.expectEqual(@as(usize, 1), wheel_recorder.calls);
    try std.testing.expectEqual(@as(i32, 0), wheel_recorder.last_x);
    try std.testing.expectEqual(@as(i32, 0), wheel_recorder.last_y);
}

test "error responses share one plain-text envelope" {
    const cases = [_]struct { status: std.http.Status, body: []const u8 }{
        .{ .status = .forbidden, .body = "Forbidden" },
        .{ .status = .not_found, .body = "Not found" },
        .{ .status = .internal_server_error, .body = "Internal server error" },
        .{ .status = .payload_too_large, .body = "File too large" },
    };
    for (cases) |case| {
        var input = std.Io.Reader.fixed("GET /missing HTTP/1.1\r\nHost: localhost\r\n\r\n");
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var req = try server.receiveHead();
        try respondStatus(&req, case.status, case.body, null);
        const response = output.written();
        try std.testing.expect(std.mem.find(u8, response, "\r\ncontent-type: text/plain; charset=utf-8\r\n") != null);
        try std.testing.expect(std.mem.find(u8, response, "\r\nallow:") == null);
        try std.testing.expect(std.mem.endsWith(u8, response, case.body));
    }
}

test "static assets map their extension to a content type" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", contentTypeForPath("/index.html").?);
    try std.testing.expectEqualStrings("text/css; charset=utf-8", contentTypeForPath("/win2k.css").?);
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", contentTypeForPath("/app.js").?);
    try std.testing.expectEqualStrings("application/json; charset=utf-8", contentTypeForPath("/menu.json").?);
    try std.testing.expectEqualStrings("image/svg+xml", contentTypeForPath("/assets/back.svg").?);
    try std.testing.expectEqualStrings("image/png", contentTypeForPath("/assets/wall.png").?);
    try std.testing.expectEqualStrings("image/vnd.microsoft.icon", contentTypeForPath("/favicon.ico").?);
    try std.testing.expect(contentTypeForPath("/drive_c/game.exe") == null);
}

/// Descriptors this process holds open, counted through `/proc/self/fd`. The
/// directory handle used to count them is open in both readings, so the two
/// counts are comparable.
fn openFdCount() ?usize {
    var dir = std.Io.Dir.openDirAbsolute(runtime.io(), "/proc/self/fd", .{ .iterate = true }) catch return null;
    defer dir.close(runtime.io());
    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(runtime.io()) catch null) |_| count += 1;
    return count;
}

test "serving an asset from disk releases its descriptor" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    // The test runs from the repository root, where the static branch reads
    // its assets; a run from anywhere else has nothing to serve.
    if (std.Io.Dir.cwd().openFile(runtime.io(), "src/gui/menu.json", .{})) |probe| {
        probe.close(runtime.io());
    } else |_| return error.SkipZigTest;

    // The connection loop serves request after request on one socket, so a
    // descriptor that outlives a request is one per request the client makes.
    const before = openFdCount() orelse return error.SkipZigTest;
    for (0..8) |_| {
        var input = std.Io.Reader.fixed("GET /menu.json HTTP/1.1\r\nHost: localhost\r\n\r\n");
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        // Scoped so the buffer is released per request rather than at the end
        // of the test, which would hide the descriptor count it takes.
        {
            defer output.deinit();
            var server = std.http.Server.init(&input, &output.writer);
            var req = try server.receiveHead();
            const outcome = try respondAssetFromDisk(&req, "/menu.json", "src/gui/menu.json", 0);
            try std.testing.expectEqual(ConnectionOutcome.keep_serving, outcome);
            try std.testing.expect(std.mem.startsWith(u8, output.written(), "HTTP/1.1 200 OK\r\n"));
        }
    }
    const after = openFdCount() orelse return error.SkipZigTest;
    try std.testing.expectEqual(before, after);
}

/// The script the build serves, which is the source with every digested asset
/// it names rewritten to its content-addressed URL. The tests below answer
/// requests with it rather than with `@embedFile`, because it is the content
/// the server holds and the precompressed variant is keyed by its digest.
const served_app_js = @import("web_assets").@"app.js";

test "a 304 describes the gzip representation it revalidated" {
    const content = served_app_js;
    var input = std.Io.Reader.fixed("GET /app.js HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: gzip\r\n\r\n");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var server = std.http.Server.init(&input, &output.writer);
    var req = try server.receiveHead();
    try respondStaticContent(&req, content, "application/javascript; charset=utf-8");
    const response = output.written();
    const etag_start = (std.mem.find(u8, response, "\r\netag: ") orelse return error.TestUnexpectedResult) + "\r\netag: ".len;
    const etag_end = std.mem.findPos(u8, response, etag_start, "\r\n") orelse return error.TestUnexpectedResult;
    const etag = response[etag_start..etag_end];

    const conditional = try std.testing.allocator.print("GET /app.js HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: gzip\r\nIf-None-Match: {s}\r\n\r\n", .{etag});
    defer std.testing.allocator.free(conditional);
    var conditional_input = std.Io.Reader.fixed(conditional);
    var conditional_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer conditional_output.deinit();
    var conditional_server = std.http.Server.init(&conditional_input, &conditional_output.writer);
    var conditional_req = try conditional_server.receiveHead();
    try respondStaticContent(&conditional_req, content, "application/javascript; charset=utf-8");
    const revalidated = conditional_output.written();
    try std.testing.expect(std.mem.startsWith(u8, revalidated, "HTTP/1.1 304 Not Modified\r\n"));
    try std.testing.expect(std.mem.find(u8, revalidated, "\r\ncontent-encoding: gzip\r\n") != null);
    try std.testing.expect(std.mem.find(u8, revalidated, "\r\nvary: Accept-Encoding\r\n") != null);

    // An identity client revalidates a different ETag and must not be told
    // the resource is gzip encoded.
    const identity = try std.testing.allocator.print("GET /app.js HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: identity\r\nIf-None-Match: {s}\r\n\r\n", .{etag});
    defer std.testing.allocator.free(identity);
    var identity_input = std.Io.Reader.fixed(identity);
    var identity_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer identity_output.deinit();
    var identity_server = std.http.Server.init(&identity_input, &identity_output.writer);
    var identity_req = try identity_server.receiveHead();
    try respondStaticContent(&identity_req, content, "application/javascript; charset=utf-8");
    const identity_response = identity_output.written();
    try std.testing.expect(std.mem.startsWith(u8, identity_response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.find(u8, identity_response, "\r\ncontent-encoding: gzip\r\n") == null);
}

test "message fields are read by JSON type, missing and wrong-typed alike" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"id":7,"face":"Arial","size":"12","bold":true,"loud":"x","null_id":null}
    , .{});
    defer parsed.deinit();

    const object = parsed.value.object;
    try std.testing.expectEqual(@as(?i64, 7), jsonInt(object, "id"));
    try std.testing.expect(jsonInt(object, "size") == null);
    try std.testing.expect(jsonInt(object, "loud") == null);
    try std.testing.expect(jsonInt(object, "null_id") == null);
    try std.testing.expect(jsonInt(object, "absent") == null);
    try std.testing.expectEqualStrings("Arial", jsonStr(object, "face").?);
    try std.testing.expect(jsonStr(object, "id") == null);
    try std.testing.expect(jsonStr(object, "absent") == null);
    // Optional fields with defaults are read by optionalI32/optionalBool,
    // which default only when absent and refuse a present wrong-typed or
    // out-of-range value; a lenient default-on-wrong-type helper would
    // answer with a number the client never chose (see parsePrintRequest).
}

test "static asset responses carry an etag and 304 on a matching If-None-Match" {
    const content = served_app_js;
    const content_type = "application/javascript";
    var input = std.Io.Reader.fixed("GET /app.js HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var server = std.http.Server.init(&input, &output.writer);
    var req = try server.receiveHead();
    try respondStaticContent(&req, content, content_type);
    const response = output.written();
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    const initial_body_start = (std.mem.find(u8, response, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4;
    try std.testing.expectEqualStrings(content, response[initial_body_start..]);
    try std.testing.expect(std.mem.find(u8, response, "\r\netag: \"") != null);
    try std.testing.expect(std.mem.find(u8, response, "\r\ncache-control: private, no-cache\r\n") != null);

    const etag_start = (std.mem.find(u8, response, "\r\netag: ") orelse return error.TestUnexpectedResult) + "\r\netag: ".len;
    const etag_end = std.mem.findPos(u8, response, etag_start, "\r\n") orelse return error.TestUnexpectedResult;
    const etag = response[etag_start..etag_end];
    const conditional = try std.testing.allocator.print("GET /app.js HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: {s}\r\n\r\nGET /win2k.css HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{etag});
    defer std.testing.allocator.free(conditional);
    var conditional_input = std.Io.Reader.fixed(conditional);
    var conditional_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer conditional_output.deinit();
    var conditional_server = std.http.Server.init(&conditional_input, &conditional_output.writer);
    var conditional_req = try conditional_server.receiveHead();
    try respondStaticContent(&conditional_req, content, content_type);
    const revalidated = conditional_output.written();
    try std.testing.expect(std.mem.startsWith(u8, revalidated, "HTTP/1.1 304 Not Modified\r\n"));
    const body_start = (std.mem.find(u8, revalidated, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4;
    try std.testing.expectEqual(@as(usize, 0), revalidated[body_start..].len);
    try std.testing.expect(std.mem.find(u8, revalidated, etag) != null);
    try std.testing.expect(std.mem.find(u8, revalidated, "\r\ncache-control: private, no-cache\r\n") != null);
    try std.testing.expect(std.mem.find(u8, revalidated, "\r\ncontent-length:") == null);
    try std.testing.expect(std.mem.find(u8, revalidated, "\r\nconnection: close\r\n") == null);
    try std.testing.expect(std.mem.find(u8, revalidated, "\r\nx-content-type-options: nosniff\r\n") != null);
    const next_req = try conditional_server.receiveHead();
    try std.testing.expectEqualStrings("/win2k.css", next_req.head.target);
    var changed_input = std.Io.Reader.fixed(conditional);
    var changed_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer changed_output.deinit();
    var changed_server = std.http.Server.init(&changed_input, &changed_output.writer);
    var changed_req = try changed_server.receiveHead();
    try respondStaticContent(&changed_req, "updated asset", content_type);
    const changed = changed_output.written();
    try std.testing.expect(std.mem.startsWith(u8, changed, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, changed, "\r\n\r\nupdated asset"));
    try std.testing.expect(std.mem.find(u8, changed, etag) == null);
}

/// Ceiling on each precompressed asset, shared by the negotiation test and the
/// transfer-budget test so the two cannot drift apart. Measured from the bytes
/// this build embeds, each transferred as gzip: the document, the stylesheet,
/// the script and the van. The document and the script also carry the inlined
/// icon markup (each icon is a few hundred bytes and is drawn without a
/// request); the stylesheet names no asset, so its bytes are the file's.
/// Each limit leaves about a KiB over the measured size, enough to absorb a
/// deflate encoder change. Past a limit is weight a reload re-transfers. The
/// stylesheet and script limits were remeasured for the WCAG 2.2 AA pass,
/// which added focus rings, 24px targets and keyboard handling the classic
/// theme had no room for, and again for the print dialog's numeric-field
/// validation (it now explains a non-number instead of clamping to page 1),
/// and again for the dialog HTML-sink closure and add_control dedupe
/// (28052a8, d704568), which left app.js 12 bytes over its limit,
/// and for frame-coalesced drag/resize writes in the script.
/// Then again for one shared disconnected-input notice on the canvas
/// handlers, which used to drop clicks and keys without a word.
/// And again for the guest trackbar slider's era track and thumb in the
/// stylesheet (also the script's wrapper class), which left the stylesheet
/// about 400 bytes over its limit.
/// And again for the skip link, text-spacing wrap, and forced-colors
/// selection fills in the stylesheet, about 100 bytes over its limit.
/// The embedded copies are served with their comments stripped (see
/// `strippedAsset` in `build.zig`), which is what remeasured every limit
/// below: the stylesheet's comments were about half its compressed size and
/// the script's about a quarter, so the ceilings fell with them rather than
/// keeping headroom measured against bytes no visitor executes. The same
/// pass then collapsed each line's leading indentation: the script's
/// 24 KiB, the stylesheet's 7 KiB and the van's 1 KiB are the measured
/// sizes after it (the document is unchanged at about 2.3 KiB), and the
/// limits below keep the same roughly-a-KiB headroom over them. Measured
/// total transfer before interactive is about 35 KiB. A later pass also
/// drops the whitespace-only lines the strippers leave where a comment
/// stood and collapses the document's indentation the same way (about
/// 0.5 KiB gzip across the five); the limits keep their headroom. The
/// common-dialog builders then moved to dialogs.js, loaded on first use:
/// app.js fell to 18855 bytes gzip and the deferred chunk measures 7564,
/// so the interactive total falls by the chunk's size while the dialogs
/// budget ceilings the lazy chunk on its own. Measure before interactive
/// is the five assets above; dialogs.js is not among them. The dialog
/// rules then split the same way: win2k.css falls by their ~1.2 KiB gzip
/// and dialogs.css carries its own ceiling beside dialogs.js, still out
/// of the interactive total. The guest-control rules split the same way
/// again: win2k.css falls by their ~1.0 KiB gzip (measured 5445 bytes
/// against 6492 before the split, node zlib level 9 on the embedded
/// bytes) and controls.css carries its own ceiling beside them, still
/// out of the interactive total.
const budget_document: usize = 3 * 1024;
const budget_stylesheet: usize = 7 * 1024;
/// Remeasured for the keyboard nested-menu pass (74e29f2): app.js gzip
/// is 20534 bytes against the old 20 KiB ceiling.
/// Raised 20 -> 21 KiB for the controls-build queue and the tray-volume
/// strip work; app.js measures 20684 bytes gzip after those land, inside
/// the new ceiling with headroom like the other assets.
const budget_script: usize = 21 * 1024;
const budget_dialogs: usize = 9 * 1024;
const budget_dialogs_css: usize = 2 * 1024;
const budget_controls_css: usize = 2 * 1024;
const budget_van: usize = 2 * 1024;
/// watchdog.js precompressed like the other scripts (comments stripped at
/// embed time); the limit leaves headroom over its measured gzip size like
/// the others.
const budget_watchdog: usize = 1 * 1024;
/// Ceiling on what a first visit transfers before the UI is interactive:
/// document, stylesheet, app.js, van and watchdog. dialogs.js,
/// dialogs.css and controls.css transfer only on first dialog or guest
/// control use, so they are ceilinged separately and not counted here.
const budget_total: usize = 32 * 1024;

test "static assets negotiate gzip without changing decoded content" {
    const built = @import("web_assets");
    const assets = .{
        // What the server holds is the build's asset, not the file on disk:
        // the script and the document name the other assets by digest.
        .{ @field(built, "app.js"), "application/javascript" },
        .{ @field(built, "dialogs.js"), "application/javascript" },
        .{ @field(built, "dialogs.css"), "text/css" },
        .{ @field(built, "controls.css"), "text/css" },
        .{ @field(built, "win2k.css"), "text/css" },
        .{ built.index_html, "text/html" },
        .{ @field(built, "van.min.js"), "application/javascript" },
    };
    inline for (assets) |asset| {
        var input = std.Io.Reader.fixed("GET /asset HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: br, gzip, zstd\r\n\r\n");
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var req = try server.receiveHead();
        try respondStaticContent(&req, asset[0], asset[1]);
        const response = output.written();
        try std.testing.expect(std.mem.find(u8, response, "\r\ncontent-encoding: gzip\r\n") != null);
        try std.testing.expect(std.mem.find(u8, response, "\r\nvary: Accept-Encoding\r\n") != null);
        // The transfer budget per asset belongs to the test that owns it, so
        // this one only checks that the served bytes decompress to the asset.
        const body_start = (std.mem.find(u8, response, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4;
        const body = response[body_start..];
        try std.testing.expect(body.len < asset[0].len);
        var compressed = std.Io.Reader.fixed(body);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decompressor = std.compress.flate.Decompress.init(&compressed, .gzip, &window);
        const decoded = try std.testing.allocator.alloc(u8, asset[0].len);
        defer std.testing.allocator.free(decoded);
        try decompressor.reader.readSliceAll(decoded);
        try std.testing.expectError(error.EndOfStream, decompressor.reader.takeByte());
        try std.testing.expectEqualStrings(asset[0], decoded);
        const length_header = try std.testing.allocator.print("\r\ncontent-length: {d}\r\n", .{body.len});
        defer std.testing.allocator.free(length_header);
        try std.testing.expect(std.mem.find(u8, response, length_header) != null);
    }
}

test "a static asset keeps the connection open, and closes it when the client asks" {
    const content = served_app_js;
    const cases = [_]struct { request: []const u8, closes: bool }{
        .{ .request = "GET /app.js HTTP/1.1\r\nHost: localhost\r\n\r\n", .closes = false },
        .{ .request = "GET /app.js HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .closes = true },
    };
    inline for (cases) |case| {
        var input = std.Io.Reader.fixed(case.request);
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var req = try server.receiveHead();
        try respondStaticContent(&req, content, "application/javascript; charset=utf-8");
        const response = output.written();
        const closes = std.mem.find(u8, response, "\r\nconnection: close\r\n") != null;
        try std.testing.expectEqual(case.closes, closes);
    }
}

test "precompressed assets stay inside their transfer budget" {
    const assets = @import("web_assets");
    // What every visitor downloads before the UI is interactive, as served.
    // Each entry is the compressed variant, which is what a client that
    // accepts gzip receives. The measured sizes are recorded beside the
    // limits; the icons are inlined in those bytes, so a reload transfers no
    // icon request at all.
    const budgets = [_]struct { name: []const u8, bytes: []const u8, limit: usize, deferred: bool }{
        .{ .name = "index.html", .bytes = assets.@"index.html_gzip", .limit = budget_document, .deferred = false },
        .{ .name = "win2k.css", .bytes = assets.@"win2k.css_gzip", .limit = budget_stylesheet, .deferred = false },
        .{ .name = "app.js", .bytes = assets.@"app.js_gzip", .limit = budget_script, .deferred = false },
        // dialogs.js loads on first dialog use, not before interactive, so
        // it carries its own ceiling and stays out of the total below.
        .{ .name = "dialogs.js", .bytes = assets.@"dialogs.js_gzip", .limit = budget_dialogs, .deferred = true },
        .{ .name = "dialogs.css", .bytes = assets.@"dialogs.css_gzip", .limit = budget_dialogs_css, .deferred = true },
        // controls.css loads on the first guest control, not before
        // interactive, so it carries its own ceiling outside the total.
        .{ .name = "controls.css", .bytes = assets.@"controls.css_gzip", .limit = budget_controls_css, .deferred = true },
        .{ .name = "van.min.js", .bytes = assets.@"van.min.js_gzip", .limit = budget_van, .deferred = false },
        // watchdog.js transferred as gzip like the other scripts; it still
        // counts toward the total every first visit transfers before the
        // UI is interactive.
        .{ .name = "watchdog.js", .bytes = assets.@"watchdog.js_gzip", .limit = budget_watchdog, .deferred = false },
    };
    var total: usize = 0;
    inline for (budgets) |budget| {
        std.testing.expect(budget.bytes.len <= budget.limit) catch |err| {
            std.debug.print("{s} is {d} bytes compressed, over its {d} byte budget\n", .{ budget.name, budget.bytes.len, budget.limit });
            return err;
        };
        if (!budget.deferred) total += budget.bytes.len;
    }
    try std.testing.expect(total <= budget_total);
}

// The deferred dialog chunk must not be fetched before first use. The
// document preloads the deferred scripts it needs before interactive
// (van, app, watchdog); `dialogs.css` is not one of them, so a preload
// for it would transfer its bytes on every visit whether or not a guest
// ever opens a common dialog. `app.js` appends it on first use instead.
// The digested form is rewritten by the build, so the check is over the
// served document: neither its plain nor its digested name may appear
// as a preload target there. The script, which appends the stylesheet,
// is the one place either name belongs.
test "the document does not preload the deferred dialog stylesheet" {
    const assets = @import("web_assets");
    const doc = assets.index_html;
    try std.testing.expect(std.mem.find(u8, doc, "rel=\"preload\" as=\"style\" href=\"/dialogs.css\"") == null);
    const digest = @field(assets, "dialogs.css_digest");
    const url = try std.testing.allocator.print("/dialogs-{s}.css", .{std.fmt.bytesToHex(digest, .lower)});
    defer std.testing.allocator.free(url);
    try std.testing.expect(std.mem.find(u8, doc, url) == null);
}

// Same contract for the guest-control stylesheet: win2k.css is
// render-blocking, so controls.css must not be preloaded or linked from
// the document either; app.js appends it on the first guest control.
// And the deferred sheet must actually carry the guest-control rules
// (a marker rule from the block that moved) while the critical sheet
// no longer does, so the split cannot silently invert.
test "the document does not preload the deferred controls stylesheet" {
    const assets = @import("web_assets");
    const doc = assets.index_html;
    try std.testing.expect(std.mem.find(u8, doc, "controls.css") == null);
    const digest = @field(assets, "controls.css_digest");
    const url = try std.testing.allocator.print("/controls-{s}.css", .{std.fmt.bytesToHex(digest, .lower)});
    defer std.testing.allocator.free(url);
    try std.testing.expect(std.mem.find(u8, doc, url) == null);
    try std.testing.expect(std.mem.find(u8, @field(assets, "controls.css"), ".win2k-listbox-item.selected") != null);
    // The marker's layout rule (sunken box) must not ride the critical
    // sheet; its forced-colors counterpart there is inert until a guest
    // control exists, by when controls.css has loaded.
    try std.testing.expect(std.mem.find(u8, @field(assets, "win2k.css"), ".win2k-listbox{") == null);
}

test "static asset encoding negotiation preserves identity and edited files" {
    const cases = [_]struct { encoding: []const u8, gzip: bool }{
        .{ .encoding = "", .gzip = false },
        .{ .encoding = "br, zstd", .gzip = false },
        .{ .encoding = "gzip;q=0", .gzip = false },
        .{ .encoding = "gzip;q=0, *;q=1", .gzip = false },
        .{ .encoding = "*;q=0", .gzip = false },
        .{ .encoding = "gzip;q=0.5, identity;q=1", .gzip = false },
        .{ .encoding = "gzip;q=invalid", .gzip = false },
        .{ .encoding = "gzip;q=NaN", .gzip = false },
        .{ .encoding = "gzip;q=2", .gzip = false },
        .{ .encoding = "GZip", .gzip = true },
        .{ .encoding = "br, gzip;q=0.5", .gzip = true },
        .{ .encoding = "*;q=0.5", .gzip = true },
    };
    // The body is named alongside whether it is the precompressed asset, so
    // the expectation does not come from comparing lengths.
    const bodies = [_]struct { content: []const u8, compressed: bool }{
        .{ .content = served_app_js, .compressed = true },
        .{ .content = "edited asset", .compressed = false },
        .{ .content = "", .compressed = false },
    };
    for (cases) |case| {
        const request = try std.testing.allocator.print("GET /app.js HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: {s}\r\n\r\n", .{case.encoding});
        defer std.testing.allocator.free(request);
        for (bodies) |body| {
            var input = std.Io.Reader.fixed(request);
            var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer output.deinit();
            var server = std.http.Server.init(&input, &output.writer);
            var req = try server.receiveHead();
            try respondStaticContent(&req, body.content, "application/javascript");
            const response = output.written();
            const encoded = case.gzip and body.compressed;
            try std.testing.expectEqual(encoded, std.mem.find(u8, response, "\r\ncontent-encoding: gzip\r\n") != null);
            try std.testing.expect(std.mem.find(u8, response, "\r\nvary: Accept-Encoding\r\n") != null);
            if (!encoded) {
                const body_start = (std.mem.find(u8, response, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4;
                try std.testing.expectEqualStrings(body.content, response[body_start..]);
            }
        }
    }
}

test "gzip asset validators distinguish representations and HEAD omits the body" {
    const content = served_app_js;
    var input = std.Io.Reader.fixed("GET /app.js HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: gzip\r\n\r\n");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var server = std.http.Server.init(&input, &output.writer);
    var req = try server.receiveHead();
    try respondStaticContent(&req, content, "application/javascript");
    const response = output.written();
    const etag_start = (std.mem.find(u8, response, "\r\netag: ") orelse return error.TestUnexpectedResult) + "\r\netag: ".len;
    const etag_end = std.mem.findPos(u8, response, etag_start, "\r\n") orelse return error.TestUnexpectedResult;
    const etag = response[etag_start..etag_end];
    const cases = .{
        .{ "GET", "gzip", etag, true, false },
        .{ "GET", "identity", etag, false, true },
        .{ "HEAD", "gzip", etag, true, false },
        .{ "HEAD", "gzip", "\"outdated\"", false, false },
    };
    inline for (cases) |case| {
        const request = try std.testing.allocator.print("{s} /app.js HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: {s}\r\nIf-None-Match: {s}\r\n\r\n", .{ case[0], case[1], case[2] });
        defer std.testing.allocator.free(request);
        var next_input = std.Io.Reader.fixed(request);
        var next_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer next_output.deinit();
        var next_server = std.http.Server.init(&next_input, &next_output.writer);
        var next_req = try next_server.receiveHead();
        try respondStaticContent(&next_req, content, "application/javascript");
        const next = next_output.written();
        try std.testing.expect(std.mem.startsWith(u8, next, if (case[3]) "HTTP/1.1 304" else "HTTP/1.1 200"));
        try std.testing.expect(std.mem.find(u8, next, "\r\nvary: Accept-Encoding\r\n") != null);
        const body_start = (std.mem.find(u8, next, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4;
        try std.testing.expectEqualStrings(if (case[4]) content else "", next[body_start..]);
        if (case[4]) try std.testing.expect(std.mem.find(u8, next, etag) == null);
    }
}

test "a digested asset URL is served immutable, and a stale one is a miss" {
    const content = served_app_js;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var stale_buf: [hex.len]u8 = undefined;
    _ = try std.mem.print(&stale_buf, "{s}", .{std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower)});

    const cases = [_]struct { url: []const u8, status: []const u8, cache_control: ?[]const u8 }{
        .{ .url = "/app.js", .status = "200", .cache_control = "private, no-cache" },
        .{ .url = "/app.js?v=1", .status = "200", .cache_control = "private, no-cache" },
        .{ .url = "/assets/start.svg", .status = "200", .cache_control = "private, no-cache" },
        .{ .url = "/win2k.css", .status = "200", .cache_control = "private, no-cache" },
        .{ .url = "/win2k-", .status = "200", .cache_control = "private, no-cache" },
    };
    for (cases) |case| {
        const request = try std.testing.allocator.print("GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{case.url});
        defer std.testing.allocator.free(request);
        var input = std.Io.Reader.fixed(request);
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var req = try server.receiveHead();
        try respondStaticContent(&req, content, "application/javascript");
        const response = output.written();
        const status_line = try std.testing.allocator.print("HTTP/1.1 {s} ", .{case.status});
        defer std.testing.allocator.free(status_line);
        try std.testing.expect(std.mem.startsWith(u8, response, status_line));
        const control = try std.testing.allocator.print("\r\ncache-control: {s}\r\n", .{case.cache_control.?});
        defer std.testing.allocator.free(control);
        try std.testing.expect(std.mem.find(u8, response, control) != null);
    }

    const digested = try std.testing.allocator.print("/app-{s}.js", .{hex});
    defer std.testing.allocator.free(digested);
    const stale = try std.testing.allocator.print("/app-{s}.js", .{stale_buf});
    defer std.testing.allocator.free(stale);
    for ([_][]const u8{ digested, stale }) |url| {
        const request = try std.testing.allocator.print("GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{url});
        defer std.testing.allocator.free(request);
        var input = std.Io.Reader.fixed(request);
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var req = try server.receiveHead();
        try respondStaticContent(&req, content, "application/javascript");
        const response = output.written();
        const matches = std.mem.eql(u8, url, digested);
        try std.testing.expect(std.mem.startsWith(u8, response, if (matches) "HTTP/1.1 200" else "HTTP/1.1 404"));
        if (matches) {
            try std.testing.expect(std.mem.find(u8, response, "\r\ncache-control: public, max-age=31536000, immutable\r\n") != null);
        }
    }
}

test "the document and the script name the digested assets the build embedded" {
    const assets = @import("web_assets");
    const list = @import("web_asset_paths.zig");
    inline for (list.assets) |asset| {
        if (!asset.digested_url) continue;
        const digest = @field(assets, asset.path ++ "_digest");
        const ext = std.fs.path.extension(asset.path);
        const url = try std.testing.allocator.print("/{s}-{s}{s}", .{
            asset.path[0 .. asset.path.len - ext.len],
            std.fmt.bytesToHex(digest, .lower),
            ext,
        });
        defer std.testing.allocator.free(url);
        // The digested URL has to resolve to the content its digest covers, or
        // the page would ask for bytes the server cannot send.
        try std.testing.expectEqual(digest, urlDigest(url).?);
        try std.testing.expectEqualStrings(@field(assets, asset.path), embeddedContent(urlDigest(url).?).?);
        if (asset.precompress) {
            try std.testing.expectEqualStrings(@field(assets, asset.path ++ "_gzip"), precompressedContent(digest).?);
        } else {
            try std.testing.expect(precompressedContent(digest) == null);
        }
        // Whoever names the asset names the digested form. The document loads
        // the scripts and the stylesheet, and it is digested last of the two
        // so the names it carries are part of its own content. The icons are
        // inlined as data: URIs, so no asset is named for them.
        const namer = if (std.mem.find(u8, @embedFile("index.html"), "/" ++ asset.path) != null) assets.index_html else @field(assets, "app.js");
        try std.testing.expect(std.mem.find(u8, namer, url) != null);
    }
    // A digest no build produced resolves to nothing, so the request is a
    // miss rather than a 200 that would pin bytes under an immutable URL.
    const absent: [std.crypto.hash.sha2.Sha256.digest_length]u8 = @as([32]u8, @splat(0));
    try std.testing.expect(embeddedContent(absent) == null);
    try std.testing.expect(precompressedContent(absent) == null);
    // The document itself keeps a stable URL: it is what names the assets.
    try std.testing.expect(urlDigest("/index.html") == null);
    try std.testing.expect(urlDigest("app.js") == null);
    try std.testing.expect(urlDigest("/start-0123456789abcdef.svg") == null);
    try std.testing.expect(urlDigest("/app-0000.js") == null);
    // The plain-name lookup the handler uses to serve a declared asset from
    // the build (negotiating its gzip variant) when disk matches it.
    inline for (list.assets) |asset| {
        const plain = try std.testing.allocator.print("/{s}", .{asset.path});
        defer std.testing.allocator.free(plain);
        const expected = if (std.mem.eql(u8, asset.path, "index.html")) assets.index_html else @field(assets, asset.path);
        try std.testing.expectEqualStrings(expected, embeddedByPath(plain).?);
    }
    try std.testing.expect(embeddedByPath("/web_ui.zig") == null);
    try std.testing.expect(embeddedByPath("app.js") == null);
    try std.testing.expect(embeddedByPath("") == null);
    // The source digest is what lets the plain-name branch recognize an
    // unedited disk file: the embedded copy is comment-stripped, so its
    // bytes differ from the source for every stripped asset, and a byte
    // comparison there would never serve the gzip variant by plain name.
    inline for (list.assets) |asset| {
        const plain = try std.testing.allocator.print("/{s}", .{asset.path});
        defer std.testing.allocator.free(plain);
        const source_digest = sourceDigestForPath(plain).?;
        var disk_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile(asset.path), &disk_digest, .{});
        try std.testing.expectEqual(disk_digest, source_digest);
    }
    try std.testing.expect(sourceDigestForPath("/web_ui.zig") == null);
    try std.testing.expect(sourceDigestForPath("app.js") == null);
    try std.testing.expect(sourceDigestForPath("") == null);
}

test "the disk branch serves the declared assets and nothing else" {
    const list = @import("web_asset_paths.zig");
    for (list.assets) |asset| {
        const url = try std.testing.allocator.print("/{s}", .{asset.path});
        defer std.testing.allocator.free(url);
        try std.testing.expect(isDeclaredAsset(url));
    }
    // `src/gui/` also holds the server's own source, the FLTK bridge and the
    // asset manifest. A request that reaches the disk must not read them.
    try std.testing.expect(!isDeclaredAsset("/web_ui.zig"));
    try std.testing.expect(!isDeclaredAsset("/web_asset_paths.zig"));
    try std.testing.expect(!isDeclaredAsset("/fltk_bridge.cpp"));
    try std.testing.expect(!isDeclaredAsset("/menu.json"));
    try std.testing.expect(!isDeclaredAsset("/../build.zig"));
    try std.testing.expect(!isDeclaredAsset("app.js"));
    try std.testing.expect(!isDeclaredAsset(""));
}

test "a digested asset URL answers the content it names" {
    const assets = @import("web_assets");
    const list = @import("web_asset_paths.zig");
    inline for (list.assets) |asset| {
        if (!asset.digested_url) continue;
        const content = @field(assets, asset.path);
        const digest = @field(assets, asset.path ++ "_digest");
        const ext = std.fs.path.extension(asset.path);
        const url = try std.testing.allocator.print("/{s}-{s}{s}", .{
            asset.path[0 .. asset.path.len - ext.len],
            std.fmt.bytesToHex(digest, .lower),
            ext,
        });
        defer std.testing.allocator.free(url);
        const request = try std.testing.allocator.print("GET {s} HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: gzip\r\n\r\n", .{url});
        defer std.testing.allocator.free(request);

        var input = std.Io.Reader.fixed(request);
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var req = try server.receiveHead();
        try respondStaticContent(&req, content, contentTypeForPath(url).?);
        const response = output.written();

        // The response carries the bytes the name promises, so the digest
        // check passes and the client is told the asset cannot change.
        try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
        try std.testing.expect(std.mem.find(u8, response, "\r\ncache-control: public, max-age=31536000, immutable\r\n") != null);
        const body_start = (std.mem.find(u8, response, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4;
        const expected = if (asset.precompress) @field(assets, asset.path ++ "_gzip") else content;
        try std.testing.expectEqualStrings(expected, response[body_start..]);
    }
}

test "static asset revalidation accepts weak tags and the * matcher" {
    const cases = [_]struct { header: []const u8, expect_304: bool }{
        .{ .header = "W/\"abcd\"", .expect_304 = true },
        .{ .header = "\"abcd\", \"ffff\"", .expect_304 = true },
        .{ .header = "*", .expect_304 = true },
        .{ .header = "\"beef\"", .expect_304 = false },
    };
    for (cases) |case| {
        var input_buf: [128]u8 = undefined;
        const request = try std.mem.print(&input_buf, "GET /app.js HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: {s}\r\n\r\n", .{case.header});
        var input = std.Io.Reader.fixed(request);
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        const req = try server.receiveHead();
        try std.testing.expectEqual(case.expect_304, staticContentNotModified(&req, "\"abcd\""));
    }
}

test "a WebSocket handshake without a Host header is refused" {
    // HTTP/1.1 makes Host mandatory and every WebSocket client sends one;
    // accepting its absence lets a header-stripping client sidestep the
    // DNS-rebinding check. The configured bind is the loopback default
    // unless an earlier test changed it, so pin the expectation to the
    // server's own verdict for the present-header cases.
    const present = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:1995\r\n\r\n";
    var present_input = std.Io.Reader.fixed(present);
    var present_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer present_output.deinit();
    var present_server = std.http.Server.init(&present_input, &present_output.writer);
    const present_req = try present_server.receiveHead();
    try std.testing.expectEqual(config.web_server.hostAllowed("127.0.0.1:1995"), hostAllowed(&present_req));

    const missing = "GET /ws HTTP/1.1\r\n\r\n";
    var missing_input = std.Io.Reader.fixed(missing);
    var missing_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer missing_output.deinit();
    var missing_server = std.http.Server.init(&missing_input, &missing_output.writer);
    const missing_req = try missing_server.receiveHead();
    try std.testing.expect(!hostAllowed(&missing_req));
}

test "a static request without a Host header is refused by the same gate" {
    // The static branch shares `hostAllowed` with the upgrade: a rebound
    // page must not obtain the document/script under its own name either.
    // `hostAllowed` itself is pinned above; here the missing-Host case on a
    // static target is the branch's contract.
    const missing = "GET /app.js HTTP/1.1\r\n\r\n";
    var missing_input = std.Io.Reader.fixed(missing);
    var missing_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer missing_output.deinit();
    var missing_server = std.http.Server.init(&missing_input, &missing_output.writer);
    const missing_req = try missing_server.receiveHead();
    try std.testing.expectEqualStrings("/app.js", missing_req.head.target);
    try std.testing.expect(!hostAllowed(&missing_req));
}

fn mapBrowserKey(key_str: []const u8) usize {
    if (std.mem.eql(u8, key_str, "ArrowUp")) return 0x26;
    if (std.mem.eql(u8, key_str, "ArrowDown")) return 0x28;
    if (std.mem.eql(u8, key_str, "ArrowLeft")) return 0x25;
    if (std.mem.eql(u8, key_str, "ArrowRight")) return 0x27;
    if (std.mem.eql(u8, key_str, "KeyZ")) return 0x5A;
    if (std.mem.eql(u8, key_str, "KeyX")) return 0x58;
    if (std.mem.eql(u8, key_str, "KeyA")) return 0x41;
    if (std.mem.eql(u8, key_str, "KeyS")) return 0x53;
    if (std.mem.eql(u8, key_str, "Enter")) return 0x0D;
    if (std.mem.eql(u8, key_str, "Space")) return 0x20;
    if (std.mem.eql(u8, key_str, "ShiftRight") or std.mem.eql(u8, key_str, "ShiftLeft")) return 0x10;
    if (std.mem.eql(u8, key_str, "AltLeft") or std.mem.eql(u8, key_str, "AltRight")) return 0x12; // VK_MENU
    if (std.mem.eql(u8, key_str, "ControlLeft") or std.mem.eql(u8, key_str, "ControlRight")) return 0x11; // VK_CONTROL
    if (std.mem.eql(u8, key_str, "Escape")) return 0x1B;
    if (std.mem.eql(u8, key_str, "Tab")) return 0x09;
    if (std.mem.eql(u8, key_str, "Backspace")) return 0x08;
    if (std.mem.eql(u8, key_str, "Delete")) return 0x2E;
    if (std.mem.eql(u8, key_str, "F1")) return 0x70;
    if (std.mem.eql(u8, key_str, "F2")) return 0x71;
    if (std.mem.eql(u8, key_str, "F3")) return 0x72;
    if (std.mem.eql(u8, key_str, "F4")) return 0x73;
    if (std.mem.eql(u8, key_str, "F5")) return 0x74;
    if (std.mem.eql(u8, key_str, "F6")) return 0x75;
    if (std.mem.eql(u8, key_str, "F7")) return 0x76;
    if (std.mem.eql(u8, key_str, "F8")) return 0x77;
    if (std.mem.eql(u8, key_str, "F9")) return 0x78;
    if (std.mem.eql(u8, key_str, "F10")) return 0x79;
    if (std.mem.eql(u8, key_str, "F11")) return 0x7A;
    if (std.mem.eql(u8, key_str, "F12")) return 0x7B;
    if (std.mem.eql(u8, key_str, "Digit1")) return 0x31;
    if (std.mem.eql(u8, key_str, "Digit2")) return 0x32;
    if (std.mem.eql(u8, key_str, "Digit3")) return 0x33;
    if (std.mem.eql(u8, key_str, "Digit4")) return 0x34;
    return 0;
}
