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

/// Registered WebSocket client stream + `client N` log correlation id.
const ClientEntry = struct {
    stream: std.Io.net.Stream,
    client_id: u64,
};

var clients: if (platform.is_native) std.ArrayList(ClientEntry) else struct {} = if (platform.is_native) .empty else .{};
var clients_mutex: if (platform.is_native) runtime.Mutex else struct {
    pub fn lock(_: *@This()) void {}
    pub fn unlock(_: *@This()) void {}
} = .{};
/// Serializes frame writes to client fds shared by handler (`sendError`) and
/// `broadcast` (separate header/payload writes would otherwise interleave).
/// Lock order: `clients_mutex` -> `ws_write_mutex` (`sendError` takes only `ws_write_mutex`).
var ws_write_mutex: runtime.Mutex = .{};

/// Cap on concurrent WS clients (1 thread each); excess upgrades refused.
const max_ws_clients = 8;

/// Cap on concurrent HTTP/WS handler threads (bounds slow-loris / connect floods).
const max_ws_handlers = 16;
var active_handlers: std.atomic.Value(u32) = .init(0);

var g_allocator: std.mem.Allocator = undefined;

/// Last BGRA frame held by all clients (avoids resending identical synthetic
/// WM_PAINT frames every 16 ms). Lazily allocated to `w * h * 4` on first
/// connected client; owned exclusively by `frameSenderLoop`.
var sent_frame: []u8 = &.{};
var sent_frame_len: usize = 0;
/// Scratch RGBA payload buffer for dirty-rect encoding; lazily allocated and
/// owned exclusively by `frameSenderLoop`.
var rgba_buf: []u8 = &.{};
/// Reusable RGBA scratch buffer for initial `/ws` handshake snapshots so
/// swizzling runs outside `clients_mutex` without per-connect mmap churn.
var connect_rgba_mutex: runtime.Mutex = .{};
var connect_rgba_buf: []u8 = &.{};

/// Active connected client count for lock-free early exit in `pushFrame`.
var client_count: std.atomic.Value(u32) = .init(0);
/// Monotonic counter bumped by `pushFrame` / `forgetSentFrame` to wake `frameSenderLoop`.
var frame_seq: std.atomic.Value(u32) = .init(0);
/// Forces `frameSenderLoop` to emit a full frame on its next pass.
var frame_reset: std.atomic.Value(bool) = .init(false);
/// True while `frameSenderLoop` is parked on `frame_cond`.
var sender_waiting: std.atomic.Value(bool) = .init(false);
var frame_mutex: runtime.Mutex = .{};
var frame_cond: runtime.Condition = .{};

/// Binary frame header prefix (`FRM\0` + little-endian u16 x, y, w, h) followed
/// by packed `w * h * 4` RGBA bytes.
const frame_magic = [4]u8{ 'F', 'R', 'M', 0 };
const frame_header_len: usize = 12;

/// Per-process client id sequence for log correlation (u32 because 32-bit targets
/// reject 64-bit `std.atomic.Value.fetchAdd`).
var next_client_id: std.atomic.Value(u32) = .init(0);

fn nextClientId() u32 {
    return next_client_id.fetchAdd(1, .monotonic) + 1;
}

/// Initializes the Web UI backend.
pub fn init() !void {
    if (comptime !platform.is_native) return;
    // Use page allocator for internal web UI data to avoid alignment issues
    // with the game's custom HeapAlloc-based allocator. `sent_frame` and
    // `rgba_buf` are allocated lazily on first connected client to avoid
    // reserving 8 MiB when no browser attaches.
    g_allocator = std.heap.page_allocator;
    clients = .empty;

    if (comptime platform.is_native) {
        const sender = try std.Thread.spawn(.{}, frameSenderLoop, .{});
        sender.detach();
        const thread = try std.Thread.spawn(.{}, serverLoop, .{});
        thread.detach();
    }
}

/// Ensures `prev` and `scratch` each hold at least `needed` bytes (bounded by
/// `renderer.framebuf_bytes`). Returns `true` when buffers grew (caller must
/// force a full frame because `prev` contents are uninitialized).
fn ensureFrameBuffers(
    allocator: std.mem.Allocator,
    prev: *[]u8,
    scratch: *[]u8,
    needed: usize,
) error{ OutOfMemory, FrameTooLarge }!bool {
    if (needed == 0 or needed > renderer.framebuf_bytes) return error.FrameTooLarge;
    if (prev.len >= needed and scratch.len >= needed) return false;
    const new_prev = try allocator.alloc(u8, needed);
    errdefer allocator.free(new_prev);
    const new_scratch = try allocator.alloc(u8, needed);
    if (prev.len > 0) allocator.free(prev.*);
    if (scratch.len > 0) allocator.free(scratch.*);
    prev.* = new_prev;
    scratch.* = new_scratch;
    return true;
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

    var out_buf: [16384]u8 = undefined;
    var i: usize = 0;
    while (i < clients.items.len) {
        const stream = clients.items[i].stream;
        var w = std.Io.net.Stream.writer(stream, runtime.io(), &out_buf);
        var ws: std.http.Server.WebSocket = .{
            .input = undefined,
            .output = &w.interface,
            .key = "",
        };

        if (ws.writeMessageVec(bufs[0..parts.len], op)) {
            i += 1;
        } else |write_err| {
            // Log the drop under the client's own id, so it joins the handshake
            // and read records the handler thread logs for the same connection.
            // An operator can check the socket handle against /proc/net/tcp or
            // lsof; bytes/opcode say what was lost.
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
            // match after its read fails, so it finds no entry and its second
            // close races the recycle window here. Keep the close under
            // clients_mutex so deregister-then-close stays atomic against this
            // removal (handlers close after deregistering).
            const dead = clients.swapRemove(i);
            client_count.store(@intCast(clients.items.len), .release);
            dead.stream.close(runtime.io());
        }
    }
}

const DirtyFrame = struct {
    header: [frame_header_len]u8,
    payload: []const u8,
};

/// Upper bound on disjoint horizontal dirty bands emitted for one frame.
const max_dirty_rects: usize = 8;
/// Clean-row gap required before starting a new dirty band (avoids fragmenting
/// dense text/scrolling updates into many small WebSocket messages).
const dirty_band_gap_rows: u32 = 16;

const DirtyBatch = struct {
    headers: [max_dirty_rects][frame_header_len]u8 = undefined,
    payloads: [max_dirty_rects][]const u8 = undefined,
    count: usize = 0,
};

const DirtyBand = struct {
    min_y: u32,
    max_y: u32,
    min_x: u32,
    max_x: u32,
};

fn buildFrameHeader(x: u16, y: u16, w: u16, h: u16) [frame_header_len]u8 {
    var header: [frame_header_len]u8 = undefined;
    header[0..4].* = frame_magic;
    std.mem.writeInt(u16, header[4..6], x, .little);
    std.mem.writeInt(u16, header[6..8], y, .little);
    std.mem.writeInt(u16, header[8..10], w, .little);
    std.mem.writeInt(u16, header[10..12], h, .little);
    return header;
}

/// Converts packed BGRA pixels to RGBA using 8-pixel SIMD vectors on little-endian
/// SIMD-capable hosts (pentium x86 disables SSE and keeps the scalar loop).
fn swizzleBgraToRgba(src: []const u8, dst_rgba: []u8) void {
    const len = src.len;
    std.debug.assert(dst_rgba.len == len and (len & 3) == 0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little and builtin.cpu.arch != .x86) {
        const Vec = @Vector(8, u32);
        const mask_ga: Vec = @splat(0xFF00FF00);
        const mask_b: Vec = @splat(0x000000FF);
        const mask_r: Vec = @splat(0x00FF0000);
        const shift16: @Vector(8, u5) = @splat(16);
        while (i + 32 <= len) : (i += 32) {
            const chunk: [32]u8 = src[i..][0..32].*;
            const v: Vec = @bitCast(chunk);
            const swizzled: Vec = (v & mask_ga) | ((v & mask_b) << shift16) | ((v & mask_r) >> shift16);
            dst_rgba[i..][0..32].* = @bitCast(swizzled);
        }
    }
    while (i < len) : (i += 4) {
        dst_rgba[i] = src[i + 2];
        dst_rgba[i + 1] = src[i + 1];
        dst_rgba[i + 2] = src[i];
        dst_rgba[i + 3] = src[i + 3];
    }
}

/// Single-pass copy of BGRA pixels into `dst_bgra` and swizzle into `dst_rgba`.
/// Reading each pixel once keeps `dst_bgra` identical to what `dst_rgba` sends
/// even while the guest thread concurrently draws into the framebuffer.
fn copyAndSwizzleBgraToRgba(src: []const u8, dst_bgra: []u8, dst_rgba: []u8) void {
    const len = src.len;
    std.debug.assert(dst_bgra.len == len and dst_rgba.len == len and (len & 3) == 0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little and builtin.cpu.arch != .x86) {
        const Vec = @Vector(8, u32);
        const mask_ga: Vec = @splat(0xFF00FF00);
        const mask_b: Vec = @splat(0x000000FF);
        const mask_r: Vec = @splat(0x00FF0000);
        const shift16: @Vector(8, u5) = @splat(16);
        while (i + 32 <= len) : (i += 32) {
            const chunk: [32]u8 = src[i..][0..32].*;
            dst_bgra[i..][0..32].* = chunk;
            const v: Vec = @bitCast(chunk);
            const swizzled: Vec = (v & mask_ga) | ((v & mask_b) << shift16) | ((v & mask_r) >> shift16);
            dst_rgba[i..][0..32].* = @bitCast(swizzled);
        }
    }
    while (i < len) : (i += 4) {
        const b = src[i];
        const g = src[i + 1];
        const r = src[i + 2];
        const a = src[i + 3];
        dst_bgra[i] = b;
        dst_bgra[i + 1] = g;
        dst_bgra[i + 2] = r;
        dst_bgra[i + 3] = a;
        dst_rgba[i] = r;
        dst_rgba[i + 1] = g;
        dst_rgba[i + 2] = b;
        dst_rgba[i + 3] = a;
    }
}

/// First differing pixel index in `[0, limit_px)`, using std SIMD `findDiff`.
fn firstDiffPixel(src_row: []const u8, prev_row: []const u8, limit_px: u32) ?u32 {
    if (limit_px == 0) return null;
    const limit_bytes: usize = @as(usize, limit_px) * 4;
    const byte_idx = std.mem.findDiff(u8, src_row[0..limit_bytes], prev_row[0..limit_bytes]) orelse return null;
    return @intCast(byte_idx >> 2);
}

/// Last differing pixel index in `[min_px, w)`, scanning backwards in 8-byte
/// (2-pixel) words before inspecting the differing word.
fn lastDiffPixel(src_row: []const u8, prev_row: []const u8, min_px: u32, w: u32) ?u32 {
    if (min_px >= w) return null;
    const min_byte: usize = @as(usize, min_px) * 4;
    var byte_end: usize = @as(usize, w) * 4;
    while (byte_end >= min_byte + 8) {
        const off = byte_end - 8;
        const a = std.mem.readInt(u64, src_row[off..][0..8], .little);
        const b = std.mem.readInt(u64, prev_row[off..][0..8], .little);
        if (a != b) {
            const hi_off = off + 4;
            if (std.mem.readInt(u32, src_row[hi_off..][0..4], .little) !=
                std.mem.readInt(u32, prev_row[hi_off..][0..4], .little))
            {
                return @intCast(hi_off >> 2);
            }
            return @intCast(off >> 2);
        }
        byte_end = off;
    }
    while (byte_end >= min_byte + 4) {
        const off = byte_end - 4;
        if (std.mem.readInt(u32, src_row[off..][0..4], .little) !=
            std.mem.readInt(u32, prev_row[off..][0..4], .little))
        {
            return @intCast(off >> 2);
        }
        byte_end = off;
    }
    return null;
}

/// Copies and swizzles `band` from `src` into `prev` and `out_rgba[out_pos..]`.
fn packDirtyBand(
    src: []const u8,
    prev: []u8,
    out_rgba: []u8,
    out_pos: *usize,
    stride: usize,
    band: DirtyBand,
) DirtyFrame {
    const rect_w: u32 = band.max_x - band.min_x + 1;
    const rect_h: u32 = band.max_y - band.min_y + 1;
    const row_bytes: usize = @as(usize, rect_w) * 4;
    const start_pos = out_pos.*;
    for (band.min_y..band.max_y + 1) |y_idx| {
        const off = y_idx * stride + @as(usize, band.min_x) * 4;
        copyAndSwizzleBgraToRgba(
            src[off .. off + row_bytes],
            prev[off .. off + row_bytes],
            out_rgba[out_pos.* .. out_pos.* + row_bytes],
        );
        out_pos.* += row_bytes;
    }
    return .{
        .header = buildFrameHeader(@intCast(band.min_x), @intCast(band.min_y), @intCast(rect_w), @intCast(rect_h)),
        .payload = out_rgba[start_pos..out_pos.*],
    };
}

/// Diffs `src` (BGRA) against `prev` (BGRA), updates `prev` for the dirty
/// regions, and writes packed RGBA payloads into `out_rgba`. Splits into up to
/// `max_dirty_rects` disjoint horizontal bands when the global bounding box
/// would exceed 2x the sum of band areas; otherwise coalesces to one rect.
fn encodeDirtyFrames(
    src: []const u8,
    prev: []u8,
    out_rgba: []u8,
    w: u32,
    h: u32,
    force_full: bool,
) DirtyBatch {
    var batch: DirtyBatch = .{};
    if (w == 0 or h == 0 or w > std.math.maxInt(u16) or h > std.math.maxInt(u16)) return batch;
    const total_u64: u64 = @as(u64, w) * @as(u64, h) * 4;
    if (total_u64 > src.len or total_u64 > prev.len or total_u64 > out_rgba.len) return batch;
    const stride: usize = @as(usize, w) * 4;
    const total_bytes: usize = @intCast(total_u64);

    if (force_full) {
        copyAndSwizzleBgraToRgba(src[0..total_bytes], prev[0..total_bytes], out_rgba[0..total_bytes]);
        batch.headers[0] = buildFrameHeader(0, 0, @intCast(w), @intCast(h));
        batch.payloads[0] = out_rgba[0..total_bytes];
        batch.count = 1;
        return batch;
    }

    var bands: [max_dirty_rects]DirtyBand = undefined;
    var band_count: usize = 0;

    for (0..h) |y_idx| {
        const y: u32 = @intCast(y_idx);
        const row_off = y_idx * stride;
        const src_row = src[row_off .. row_off + stride];
        const prev_row = prev[row_off .. row_off + stride];
        const first_px = firstDiffPixel(src_row, prev_row, w) orelse continue;
        const last_px = lastDiffPixel(src_row, prev_row, first_px, w) orelse first_px;

        if (band_count > 0 and y - bands[band_count - 1].max_y <= dirty_band_gap_rows) {
            const cur = &bands[band_count - 1];
            cur.max_y = y;
            if (first_px < cur.min_x) cur.min_x = first_px;
            if (last_px > cur.max_x) cur.max_x = last_px;
        } else if (band_count < max_dirty_rects) {
            bands[band_count] = .{
                .min_y = y,
                .max_y = y,
                .min_x = first_px,
                .max_x = last_px,
            };
            band_count += 1;
        } else {
            const cur = &bands[band_count - 1];
            cur.max_y = y;
            if (first_px < cur.min_x) cur.min_x = first_px;
            if (last_px > cur.max_x) cur.max_x = last_px;
        }
    }

    if (band_count == 0) return batch;

    var g_min_x: u32 = bands[0].min_x;
    var g_max_x: u32 = bands[0].max_x;
    const g_min_y: u32 = bands[0].min_y;
    const g_max_y: u32 = bands[band_count - 1].max_y;
    var sum_area: u64 = 0;
    for (bands[0..band_count]) |b| {
        if (b.min_x < g_min_x) g_min_x = b.min_x;
        if (b.max_x > g_max_x) g_max_x = b.max_x;
        sum_area += @as(u64, b.max_x - b.min_x + 1) * @as(u64, b.max_y - b.min_y + 1);
    }
    const bbox_area: u64 = @as(u64, g_max_x - g_min_x + 1) * @as(u64, g_max_y - g_min_y + 1);

    var out_pos: usize = 0;
    if (band_count > 1 and bbox_area > sum_area * 2) {
        for (bands[0..band_count], 0..) |b, idx| {
            const frame = packDirtyBand(src, prev, out_rgba, &out_pos, stride, b);
            batch.headers[idx] = frame.header;
            batch.payloads[idx] = frame.payload;
        }
        batch.count = band_count;
    } else {
        const frame = packDirtyBand(src, prev, out_rgba, &out_pos, stride, .{
            .min_y = g_min_y,
            .max_y = g_max_y,
            .min_x = g_min_x,
            .max_x = g_max_x,
        });
        batch.headers[0] = frame.header;
        batch.payloads[0] = frame.payload;
        batch.count = 1;
    }
    return batch;
}

/// Diffs `src` (BGRA) against `prev` (BGRA), updates `prev` for the minimal
/// dirty bounding box, and writes packed RGBA pixels into `out_rgba`.
/// Returns `null` when dimensions are invalid or no pixels changed.
fn encodeDirtyFrame(
    src: []const u8,
    prev: []u8,
    out_rgba: []u8,
    w: u32,
    h: u32,
    force_full: bool,
) ?DirtyFrame {
    if (w == 0 or h == 0 or w > std.math.maxInt(u16) or h > std.math.maxInt(u16)) return null;
    const total_u64: u64 = @as(u64, w) * @as(u64, h) * 4;
    if (total_u64 > src.len or total_u64 > prev.len or total_u64 > out_rgba.len) return null;
    const stride: usize = @as(usize, w) * 4;
    const total_bytes: usize = @intCast(total_u64);

    if (force_full) {
        copyAndSwizzleBgraToRgba(src[0..total_bytes], prev[0..total_bytes], out_rgba[0..total_bytes]);
        return .{
            .header = buildFrameHeader(0, 0, @intCast(w), @intCast(h)),
            .payload = out_rgba[0..total_bytes],
        };
    }

    var min_y: u32 = h;
    var max_y: u32 = 0;
    var min_x: u32 = w;
    var max_x: u32 = 0;

    for (0..h) |y_idx| {
        const y: u32 = @intCast(y_idx);
        const row_off = y_idx * stride;
        const src_row = src[row_off .. row_off + stride];
        const prev_row = prev[row_off .. row_off + stride];
        if (std.mem.eql(u8, src_row, prev_row)) continue;

        if (min_y == h) min_y = y;
        max_y = y;

        // Narrow left bound only while a pixel earlier than `min_x` can exist.
        if (min_x > 0) {
            if (firstDiffPixel(src_row, prev_row, min_x)) |px| min_x = px;
        }
        // Narrow right bound only while a pixel past `max_x` can exist.
        if (max_x + 1 < w) {
            if (lastDiffPixel(src_row, prev_row, max_x + 1, w)) |px| max_x = px;
        }
    }

    if (min_y == h) return null;
    // Concurrent guest writes between row-eql and pixel scan could revert a row;
    // fall back to full row span if bounds did not converge.
    if (min_x > max_x) {
        min_x = 0;
        max_x = w - 1;
    }

    var out_pos: usize = 0;
    return packDirtyBand(src, prev, out_rgba, &out_pos, stride, .{
        .min_y = min_y,
        .max_y = max_y,
        .min_x = min_x,
        .max_x = max_x,
    });
}

/// Dedicated background thread that diffs, swizzles, and broadcasts frames so
/// `pushFrame` never stalls the guest thread on memory scans or socket writes.
fn frameSenderLoop() void {
    var last_seq: u32 = 0;
    var sent_w: u32 = 0;
    var sent_h: u32 = 0;
    while (true) {
        const seq = frame_seq.load(.seq_cst);
        if (seq == last_seq) {
            frame_mutex.lock();
            sender_waiting.store(true, .seq_cst);
            if (frame_seq.load(.seq_cst) == last_seq) {
                frame_cond.wait(&frame_mutex, null);
            }
            sender_waiting.store(false, .release);
            frame_mutex.unlock();
            continue;
        }
        last_seq = seq;

        if (client_count.load(.acquire) == 0) continue;

        const w = renderer.frameWidth();
        const h = renderer.frameHeight();
        const needed_u64 = @as(u64, w) * @as(u64, h) * 4;
        if (needed_u64 == 0 or needed_u64 > renderer.global_framebuf.len) continue;
        const needed: usize = @intCast(needed_u64);
        const grew = ensureFrameBuffers(g_allocator, &sent_frame, &rgba_buf, needed) catch continue;
        if (grew) sent_frame_len = 0;

        const force_full = frame_reset.swap(false, .acq_rel) or (w != sent_w) or (h != sent_h) or (sent_frame_len == 0);
        const batch = encodeDirtyFrames(renderer.global_framebuf, sent_frame, rgba_buf, w, h, force_full);
        if (batch.count == 0) continue;
        sent_w = w;
        sent_h = h;
        sent_frame_len = needed;

        clients_mutex.lock();
        if (clients.items.len > 0) {
            for (0..batch.count) |r| {
                broadcastLocked(&.{ &batch.headers[r], batch.payloads[r] }, .binary);
            }
        }
        clients_mutex.unlock();
    }
}

/// Signals `frameSenderLoop` to push the current framebuffer to connected clients.
/// Non-blocking on the guest thread: takes no socket I/O or full-buffer lock.
pub fn pushFrame() void {
    if (comptime !platform.is_native) return;
    if (client_count.load(.acquire) == 0) return;
    _ = frame_seq.fetchAdd(1, .seq_cst);
    if (sender_waiting.load(.seq_cst)) {
        frame_mutex.lock();
        frame_cond.signal();
        frame_mutex.unlock();
    }
}

fn visibleFrame() []const u8 {
    const len: u64 = @min(
        @as(u64, renderer.frameWidth()) * @as(u64, renderer.frameHeight()) * 4,
        renderer.global_framebuf.len,
    );
    return renderer.global_framebuf[0..@intCast(len)];
}

/// Makes the next `pushFrame` send a full frame. A `set_resolution` message
/// clears every client's canvas, so the pixels they held are gone.
pub fn forgetSentFrame() void {
    if (comptime !platform.is_native) return;
    frame_reset.store(true, .release);
    if (client_count.load(.acquire) != 0) {
        _ = frame_seq.fetchAdd(1, .seq_cst);
        if (sender_waiting.load(.seq_cst)) {
            frame_mutex.lock();
            frame_cond.signal();
            frame_mutex.unlock();
        }
    }
}

/// Sends a JSON-encoded message to all connected Web UI clients.
pub fn pushMessage(json: []const u8) void {
    // No socket liveness check before broadcast: std has no liveness query, so
    // dead clients are only dropped when a send fails (see `broadcast`).
    broadcast(&.{json}, .text);
}

/// Sends PCM audio data to all connected Web UI clients.
pub fn pushAudio(data: []const u8) void {
    if (comptime !platform.is_native) return;

    const prefix = [4]u8{ 'A', 'U', 'D', 0 };
    broadcast(&.{ &prefix, data }, .binary);
}

/// Replays the guest thread's cached UI state to `ws`, a client that just
/// connected; the others have it already, and a second copy would reopen a
/// dialog or clear their canvas. Everything is copied under `cache_mutex` and
/// sent after the lock is released: the send blocks on a socket write, and
/// `cache_mutex` is a plain spinlock the guest thread also needs to refill
/// these strings, so sending under it would stall the emulator on one slow
/// browser. `arena` holds the copies.
fn replayCachedState(ws: *std.http.Server.WebSocket, arena: std.mem.Allocator) !void {
    var records: std.ArrayList([]const u8) = .empty;
    {
        renderer.cache_mutex.lock();
        defer renderer.cache_mutex.unlock();
        inline for (.{
            &renderer.last_resolution_json,
            &renderer.dynamic_menu_json,
            &renderer.icon_json,
            &renderer.desktop_icons_json,
            &renderer.active_dialog,
            &renderer.last_window_pos_json,
            &renderer.last_title_json,
            &renderer.last_edit_control_json,
            &renderer.last_audio_format_json,
            &renderer.last_controls_json,
        }) |field| if (field.*) |json| try records.append(arena, try arena.dupe(u8, json));
        for (renderer.cached_control_text_updates.items) |json| try records.append(arena, try arena.dupe(u8, json));
        // These can cover the controls the updates are for.
        inline for (.{
            &renderer.active_common_dialog,
            &renderer.active_find_dialog,
            &renderer.active_message_box,
        }) |field| if (field.*) |json| try records.append(arena, try arena.dupe(u8, json));
    }
    // Without its text the user would type into an empty field, and the first
    // text_sync would erase what the guest has.
    if (renderer.last_edit_control_json != null) {
        const text = json_escape.escaped(renderer.copyEditText(arena));
        try records.append(arena, try arena.print("{{\"type\":\"set_edit_text\",\"text\":\"{f}\"}}", .{text}));
    }
    for (records.items) |json| try ws.writeMessage(json, .text);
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
    // second banner here would print under --quiet.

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
    // 0 is "no failure yet" to the caller, never a retry count; without the
    // saturating subtraction it would wrap to u32 max.
    const shift: u5 = @intCast(@min(consecutive_failures -| 1, 8));
    return @min(@as(i64, accept_retry_base_delay_ms) << shift, accept_retry_max_delay_ms);
}

fn handleClient(stream: std.Io.net.Stream) void {
    defer _ = active_handlers.fetchSub(1, .monotonic);
    current_client_id = nextClientId();
    // handleClientInner closes the stream on its success paths. On an error
    // return (failed respond, handshake, or file read) nothing else owns the
    // fd: close it here or every failed request leaks one until exit.
    handleClientInner(stream) catch |err| {
        log.err("WebUI: client {d}: request failed: {}", .{ current_client_id, err });
        stream.close(runtime.io());
    };
}

/// Upper bound on one error message: a rejection reason, never client text.
const max_error_message_len = 256;

/// The `{"type":"error","message":...}` frame. A message names the field that
/// failed, so it carries quotes and is escaped: an unescaped quote would leave
/// the client with a frame it cannot parse.
fn errorFrame(msg: []const u8, buf: *[max_error_message_len * 6 + 64]u8) []const u8 {
    std.debug.assert(msg.len <= max_error_message_len);
    return std.mem.print(buf, "{{\"type\":\"error\",\"message\":\"{f}\"}}", .{json_escape.escaped(msg)}) catch unreachable;
}

/// The client a `sendError` warning names. Threadlocal: set by the
/// connection handler for the life of one connection (`handleClient`),
/// so a rejection joins that client's handshake/read records. Zero outside a
/// connection (the fuzz entry point), where no id exists. One handler thread
/// serves one connection, and `sendError` only runs on that thread, so no
/// synchronization is needed.
threadlocal var current_client_id: u64 = 0;

/// Warns under the connection's own id when there is one.
fn warnClient(comptime fmt: []const u8, args: anytype) void {
    if (current_client_id != 0) {
        log.warn("WebUI: client {d}: " ++ fmt, .{current_client_id} ++ args);
    } else {
        log.warn("WebUI: " ++ fmt, args);
    }
}

fn sendError(ws: *std.http.Server.WebSocket, msg: []const u8) void {
    // Every rejection message reaches the operator log as well as the client,
    // so a stale or buggy client is visible host-side. Name the client so the
    // rejection joins its `WebSocket connected`/`disconnected` records.
    warnClient("rejected client message: {s}", .{msg});
    var buf: [max_error_message_len * 6 + 64]u8 = undefined;
    const json = errorFrame(msg, &buf);
    ws_write_mutex.lock();
    defer ws_write_mutex.unlock();
    ws.writeMessage(json, .text) catch |err| warnClient("failed to send error frame ('{s}'): {}", .{ msg, err });
}

/// What the status bar shows after a desktop icon or a Start menu entry is
/// activated and nothing can start it. A session runs a single program, so
/// the only handler that ever answers a launch is the open common file
/// dialog's; outside one the caller reports this.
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
/// must exceed the payload limits above: a client that sends too much text has
/// to get a rejection it can act on, not a dropped connection.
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
    const message_type = "print_chosen";
    const required = "print_chosen requires integer fields \"from\" and \"to\"";
    const from = jsonInt(object, "from") orelse return reject(reason, required);
    const from_page = try narrow(i32, from, message_type, "from", reason);
    const to = jsonInt(object, "to") orelse return reject(reason, required);
    const to_page = try narrow(i32, to, message_type, "to", reason);
    if (from_page < 1 or to_page < 1) {
        return reject(reason, "print_chosen fields \"from\" and \"to\" must be positive");
    }
    // `copies` defaults to one only when it is absent. A present value of
    // the wrong type or outside the callback's i32 is refused by name,
    // like `from`/`to`: answering a request for four copies (or a count
    // the callback cannot hold) with one would print a different run than
    // the client asked for, where `page_setup_chosen` refuses the same
    // shape instead of substituting its default.
    const copies = try optionalInt(i32, object, "copies", 1, message_type, reason);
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
    const message_type = "font_chosen";
    const required = "font_chosen requires a string field \"face\" and an integer field \"size\"";
    const face = jsonStr(object, "face") orelse return reject(reason, required);
    const size = jsonInt(object, "size") orelse return reject(reason, required);
    const pt_size = try narrow(i32, size, message_type, "size", reason);
    if (pt_size < 1) return reject(reason, "font_chosen field \"size\" must be positive");
    // `bold` and `italic` default to off only when absent. A present value of
    // the wrong type is refused by name, like `copies` in `parsePrintRequest`,
    // rather than answered with the style off.
    return .{
        .face = face,
        .size = pt_size,
        .bold = try optionalBool(object, "bold", false, message_type, reason),
        .italic = try optionalBool(object, "italic", false, message_type, reason),
    };
}

/// A page-setup dialog's answer, in the unit the dialog announced.
const PageSetupRequest = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    paper_w: i32,
    paper_h: i32,
    orientation: i32,
};

/// Paper size the guest gets when the client names none: US Letter in
/// thousandths of an inch, the dialog's default unit.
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
    const paper_w = try optionalInt(i32, object, "paperW", default_paper_width, "page_setup_chosen", reason);
    const paper_h = try optionalInt(i32, object, "paperH", default_paper_height, "page_setup_chosen", reason);
    const orientation = try optionalInt(i32, object, "orientation", 0, "page_setup_chosen", reason);
    // A paper size of zero or less has no page, and an orientation other than
    // portrait or landscape is not a setup the guest dialog can apply.
    if (paper_w <= 0 or paper_h <= 0) {
        return reject(reason, "page_setup_chosen fields \"paperW\" and \"paperH\" must be positive");
    }
    if (orientation != 0 and orientation != 1) {
        return reject(reason, "page_setup_chosen field \"orientation\" must be 0 or 1");
    }
    return .{
        .left = try narrow(i32, left, "page_setup_chosen", "left", reason),
        .top = try narrow(i32, top, "page_setup_chosen", "top", reason),
        .right = try optionalInt(i32, object, "right", 0, "page_setup_chosen", reason),
        .bottom = try optionalInt(i32, object, "bottom", 0, "page_setup_chosen", reason),
        .paper_w = paper_w,
        .paper_h = paper_h,
        .orientation = orientation,
    };
}

/// Narrows a client's integer to the type its handler takes. Truncating would
/// answer with a different number than the client sent, so a value that does
/// not fit is refused by name.
fn narrow(comptime T: type, raw: i64, message_type: []const u8, key: []const u8, reason: []u8) error{Malformed}!T {
    return std.math.cast(T, raw) orelse rejectField(reason, message_type, key, "is out of range");
}

/// A field with a default: only an absent field takes the default. A present
/// value of the wrong type is refused by name; one too large for `T` is refused
/// by `narrow`.
fn optionalInt(
    comptime T: type,
    object: std.json.ObjectMap,
    key: []const u8,
    default: T,
    message_type: []const u8,
    reason: []u8,
) error{Malformed}!T {
    if (object.get(key) == null) return default;
    const raw = jsonInt(object, key) orelse return rejectField(reason, message_type, key, "must be an integer");
    return narrow(T, raw, message_type, key, reason);
}

/// `optionalInt` for a boolean field.
fn optionalBool(
    object: std.json.ObjectMap,
    key: []const u8,
    default: bool,
    message_type: []const u8,
    reason: []u8,
) error{Malformed}!bool {
    const value = object.get(key) orelse return default;
    return if (value == .bool) value.bool else rejectField(reason, message_type, key, "must be a boolean");
}

/// `optionalInt` for a string field.
fn optionalStr(
    object: std.json.ObjectMap,
    key: []const u8,
    default: []const u8,
    message_type: []const u8,
    reason: []u8,
) error{Malformed}![]const u8 {
    if (object.get(key) == null) return default;
    return jsonStr(object, key) orelse rejectField(reason, message_type, key, "must be a string");
}

/// `reject` with a message naming the field at fault.
fn rejectField(reason: []u8, message_type: []const u8, key: []const u8, comptime problem: []const u8) error{Malformed} {
    var msg_buf: [128]u8 = undefined;
    return reject(reason, std.mem.print(&msg_buf, "{s} field \"{s}\" " ++ problem, .{ message_type, key }) catch
        "field " ++ problem);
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
/// absence would let a header-stripping client sidestep the rebinding check.
/// `Origin` keeps its absent-is-allowed rule above because non-browser clients
/// legitimately omit it and browsers always send it on a handshake.
fn hostAllowed(req: *const std.http.Server.Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            return config.web_server.hostAllowed(header.value);
        }
    }
    return false;
}

/// Answers a request the server will not serve, for the logged reason `why`, and
/// ends its connection.
fn refuse(
    stream: std.Io.net.Stream,
    req: *std.http.Server.Request,
    comptime why: []const u8,
    why_args: anytype,
    status: std.http.Status,
    body: []const u8,
    allow: ?[]const u8,
) !void {
    warnClient(why, why_args);
    try respondStatus(req, status, body, allow);
    stream.close(runtime.io());
}

/// Drops `stream` from the broadcast list; false when a failed broadcast
/// already did, and closed it. Call with `clients_mutex` held.
fn deregister(stream: std.Io.net.Stream) bool {
    for (clients.items, 0..) |entry, i| {
        if (entry.stream.socket.handle != stream.socket.handle) continue;
        _ = clients.swapRemove(i);
        client_count.store(@intCast(clients.items.len), .release);
        return true;
    }
    return false;
}

/// Disables Nagle's algorithm so small dirty-rect frames leave immediately
/// instead of waiting for TCP delayed ACK. Ignored on non-TCP sockets (tests).
fn setTcpNoDelay(stream: std.Io.net.Stream) void {
    const one: i32 = 1;
    if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.setsockopt(
            stream.socket.handle,
            std.os.linux.IPPROTO.TCP,
            std.os.linux.TCP.NODELAY,
            std.mem.asBytes(&one),
            @sizeOf(i32),
        );
    } else if (comptime builtin.os.tag == .macos) {
        _ = std.posix.system.setsockopt(
            stream.socket.handle,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            std.mem.asBytes(&one),
            @sizeOf(i32),
        );
    }
}

fn handleClientInner(stream: std.Io.net.Stream) !void {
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
                warnClient("HTTP receiveHead error: {}", .{err});
            }
            break;
        };

        const target = req.head.target;
        const query_start = std.mem.findScalar(u8, target, '?') orelse target.len;
        const req_path = target[0..query_start];

        if (std.mem.eql(u8, req_path, "/ws")) {
            if (!hostAllowed(&req)) {
                return refuse(stream, &req, "WebSocket upgrade refused, host not allowed", .{}, .forbidden, "Forbidden", null);
            }
            if (!originAllowed(&req)) {
                return refuse(stream, &req, "WebSocket upgrade refused, origin not allowed", .{}, .forbidden, "Forbidden", null);
            }
            if (!methodAllowed(req.head.method, websocket_allowed_methods)) {
                return refuse(stream, &req, "WebSocket upgrade refused, method {s} not allowed", .{@tagName(req.head.method)}, .method_not_allowed, "Method not allowed", websocket_allowed_methods);
            }
            const upgrade = req.upgradeRequested();
            if (upgrade != .websocket) {
                return refuse(stream, &req, "WebSocket upgrade refused, no upgrade requested", .{}, .bad_request, "Expected websocket upgrade", null);
            }

            if (client_count.load(.acquire) >= max_ws_clients) {
                return refuse(stream, &req, "WebSocket upgrade refused, {d} clients already registered", .{max_ws_clients}, .service_unavailable, "Too many clients", null);
            }
            // Complete the 101 handshake and swizzle the initial frame OUTSIDE
            // `clients_mutex` so a slow handshake or multi-MiB swizzle never
            // stalls live broadcasts. The stream is not in `clients` yet, so no
            // broadcast can reach it before its 101 response.
            setTcpNoDelay(stream);
            var ws = try req.respondWebSocket(.{ .key = upgrade.websocket.? });
            try ws.flush();

            // Scope `connect_rgba_mutex` strictly to the initial swizzle and
            // registration so the live read loop never blocks a 2nd client.
            var res_changed = false;
            {
                connect_rgba_mutex.lock();
                defer connect_rgba_mutex.unlock();

                const w_px = renderer.frameWidth();
                const h_px = renderer.frameHeight();
                const frame = visibleFrame();
                const expected_len = @as(u64, w_px) * @as(u64, h_px) * 4;
                const use_framed = frame.len > 0 and frame.len == expected_len and
                    frame.len <= renderer.framebuf_bytes and
                    w_px <= std.math.maxInt(u16) and h_px <= std.math.maxInt(u16);
                var init_header: [frame_header_len]u8 = undefined;
                if (use_framed) {
                    if (connect_rgba_buf.len < frame.len) {
                        const grown = try std.heap.page_allocator.alloc(u8, frame.len);
                        if (connect_rgba_buf.len > 0) std.heap.page_allocator.free(connect_rgba_buf);
                        connect_rgba_buf = grown;
                    }
                    swizzleBgraToRgba(frame, connect_rgba_buf[0..frame.len]);
                    init_header = buildFrameHeader(0, 0, @intCast(w_px), @intCast(h_px));
                }

                // Registered last under `clients_mutex`: a record cached during
                // replay waits for the lock to be pushed so none is lost.
                clients_mutex.lock();
                defer clients_mutex.unlock();
                if (clients.items.len >= max_ws_clients) {
                    warnClient("WebSocket upgrade closed, {d} clients already registered", .{max_ws_clients});
                    stream.close(runtime.io());
                    return;
                }
                {
                    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                    defer arena.deinit();
                    try replayCachedState(&ws, arena.allocator());
                }
                // Skip the pre-swizzled frame if resolution changed mid-connect;
                // `forgetSentFrame()` below wakes `frameSenderLoop` to resend.
                res_changed = renderer.frameWidth() != w_px or renderer.frameHeight() != h_px;
                if (!res_changed) {
                    if (use_framed) {
                        var parts = [2][]const u8{ &init_header, connect_rgba_buf[0..frame.len] };
                        try ws.writeMessageVec(&parts, .binary);
                    } else {
                        try ws.writeMessage(frame, .binary);
                    }
                }
                frame_reset.store(true, .release);
                clients.append(g_allocator, .{ .stream = stream, .client_id = current_client_id }) catch |err| {
                    // Broadcasts will never reach this client; it stays on its
                    // first frame. Its handler thread still serves it, so log a
                    // warning and keep the connection.
                    warnClient("cannot register for broadcasts: {}", .{err});
                };
                client_count.store(@intCast(clients.items.len), .release);
            }
            if (res_changed) forgetSentFrame();
            // The connection is live for broadcasts now; this record is the
            // join point between the HTTP handshake and the frame records.
            log.info("WebUI: client {d}: WebSocket connected", .{current_client_id});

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
                        else => warnClient("WebSocket read error: {}", .{err}),
                    }
                    break;
                };
                // A frame the server cannot act on is answered with the error
                // envelope, like a text frame it cannot read.
                if (msg.opcode == .text) {
                    dispatchSocketMessage(&ws, msg_arena.allocator(), msg);
                    _ = msg_arena.reset(.retain_capacity);
                } else {
                    warnClient("rejected non-text WebSocket message (opcode={s})", .{@tagName(msg.opcode)});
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
            if (deregister(stream)) stream.close(runtime.io());
            clients_mutex.unlock();
            log.info("WebUI: client {d}: WebSocket disconnected", .{current_client_id});
            // Not the next request: the descriptor is closed, and may already
            // belong to another connection or a guest file.
            return;
        } else {
            // Static assets carry the same Host gate as the upgrade above.
            // A rebinding page that fetches the document under its own name
            // gets the UI script same-origin to that name, and the script's
            // WebSocket then opens to `window.location.host`, the attacker's
            // name for loopback. Every browser request carries Host (HTTP/1.1),
            // so refusing its absence costs no legitimate client.
            if (!hostAllowed(&req)) {
                return refuse(stream, &req, "static request refused, host not allowed", .{}, .forbidden, "Forbidden", null);
            }
            if (!methodAllowed(req.head.method, static_allowed_methods)) {
                return refuse(stream, &req, "static request refused, method {s} not allowed for {s}", .{ @tagName(req.head.method), req_path }, .method_not_allowed, "Method not allowed", static_allowed_methods);
            }

            var asset_path = req_path;
            if (std.mem.eql(u8, asset_path, "/")) asset_path = "/index.html";

            // The document, favicon and social card are served from the build,
            // not from disk: the document names the assets by digest, and only
            // this build knows those digests. All keep stable URLs.
            if (std.mem.eql(u8, asset_path, "/index.html") or
                std.mem.eql(u8, asset_path, "/assets/favicon.svg") or
                std.mem.eql(u8, asset_path, "/assets/og.png"))
            {
                try respondStaticContent(&req, assetByPath(asset_path).?.content, contentTypeForPath(asset_path).?);
                continue;
            }

            // The digested assets the document names exist only inside this
            // build: no file on disk carries those names, so they resolve here
            // or not at all. The digest covers the content, so the response's
            // digest check holds and the client is told the asset cannot
            // change.
            if (urlDigest(asset_path)) |digest| {
                const asset = assetByDigest(digest) orelse {
                    return refuse(stream, &req, "digested asset not embedded: {s}", .{asset_path}, .not_found, "Not found", null);
                };
                try respondStaticContent(&req, asset.content, contentTypeForPath(asset_path).?);
                continue;
            }

            // The traversal/encoding refusal and the declared-asset lookup
            // are one gate (`staticPathGate`): rejecting ".." only keeps the
            // request inside `src/gui/`, which also holds the server's own
            // source, so the path must also be in the declared list.
            if (win2kcssFile(asset_path)) |file| {
                try respondStaticContent(&req, file.bytes, file.content_type);
                continue;
            }
            switch (staticPathGate(asset_path)) {
                .refused => {
                    return refuse(stream, &req, "static request refused, path escapes asset root: {s}", .{asset_path}, .forbidden, "Forbidden", null);
                },
                .undeclared => {
                    return refuse(stream, &req, "static request refused, asset not declared: {s}", .{asset_path}, .not_found, "Not found", null);
                },
                .allowed => {},
            }

            if (try respondAssetFromDisk(&req, assetByPath(asset_path).?) == .close_connection) break;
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

/// Serves a declared asset requested by its plain name: the copy in `src/gui/`
/// when someone edited it, and otherwise the embedded one, which negotiates the
/// same precompressed variant as the digested URL. The embedded copy is stripped
/// of comments, so the digest of its source tells the two apart.
fn respondAssetFromDisk(req: *std.http.Server.Request, asset: *const EmbeddedAsset) !ConnectionOutcome {
    const bytes = std.Io.Dir.cwd().readFileAlloc(runtime.io(), asset.disk_path, std.heap.page_allocator, .limited(max_static_file_size)) catch |err| {
        switch (err) {
            // A directory is not an asset.
            error.FileNotFound, error.IsDir => try respondStatus(req, .not_found, "Not found", null),
            error.StreamTooLong => try respondStatus(req, .payload_too_large, "File too large", null),
            else => {
                log.err("WebUI: client {d}: cannot read {s}: {t}, ending the connection", .{ current_client_id, asset.disk_path, err });
                try respondStatus(req, .internal_server_error, "Internal server error", null);
            },
        }
        return .close_connection;
    };
    defer std.heap.page_allocator.free(bytes);
    const content = if (std.mem.eql(u8, &sha256(bytes), &asset.source_digest)) asset.content else bytes;
    try respondStaticContent(req, content, contentTypeForPath(asset.path) orelse "application/octet-stream");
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
    dispatchSocketMessage(&ws, allocator, msg);
    return out[0..w.end];
}

/// Dispatches one text frame to the renderer callbacks. A message the server
/// cannot read or does not recognize is answered with the `{"type":"error"}`
/// envelope and the frame is dropped, so a bad send never desynchronizes the
/// connection. `allocator` is the connection arena, which owns the parse tree
/// for the life of the connection.
fn dispatchSocketMessage(ws: *std.http.Server.WebSocket, allocator: std.mem.Allocator, msg: std.http.Server.WebSocket.SmallMessage) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, msg.data, .{}) catch {
        warnClient("malformed JSON message (len={d})", .{msg.data.len});
        sendError(ws, "malformed JSON message");
        return;
    };
    defer parsed.deinit();
    const root = parsed.value;

    // A message the server cannot read is answered with the same
    // {"type":"error",...} envelope as a message whose fields fail
    // validation, so a client learns of every failed send the same way.
    if (root != .object) {
        warnClient("message is not a JSON object (len={d})", .{msg.data.len});
        sendError(ws, "message must be a JSON object");
        return;
    }
    const type_val = root.object.get("type") orelse {
        warnClient("message without a type field (len={d})", .{msg.data.len});
        sendError(ws, "missing string field \"type\"");
        return;
    };
    if (type_val != .string) {
        warnClient("message type field is not a string (len={d})", .{msg.data.len});
        sendError(ws, "field \"type\" must be a string");
        return;
    }
    var reason: [max_error_message_len]u8 = undefined;
    handleMessage(root.object, type_val.string, &reason) catch |err| switch (err) {
        error.Malformed => sendReason(ws, &reason),
        error.UnknownType => {
            // Log the refused type for an operator debugging a stale or newer
            // tab. Quote the type prefix only: the frame is
            // client-controlled and log.emit neutralizes control characters.
            warnClient("unknown message type '{s}' (len={d})", .{ type_val.string[0..text_utils.truncateUtf8(type_val.string, 64).len], msg.data.len });
            sendError(ws, "unknown message type");
        },
    };
}

/// Resolves a path the client named and hands it to the waiting launch
/// handler. Anything that resolves outside drive_c/ (absolute,
/// drive-qualified, "..", NUL) is refused.
fn launchPath(path: []const u8, reason: []u8) error{Malformed}!void {
    var path_buf: [1024]u8 = undefined;
    const resolved = path_utils.virtualPathToDriveC(path, &path_buf);
    if (resolved == 0) return reject(reason, "Invalid path");
    if (!deliverLaunch(path_buf[0..resolved])) return reject(reason, launch_without_handler_message);
}

/// The `text` payload of a sync message, refused past `max_sync_text_len`.
fn syncText(object: std.json.ObjectMap, comptime message_type: []const u8, comptime oversize: []const u8, reason: []u8) error{Malformed}![]const u8 {
    const text = jsonStr(object, "text") orelse return reject(reason, message_type ++ " requires a string field \"text\"");
    return if (text.len > max_sync_text_len) reject(reason, oversize) else text;
}

/// Applies one message of type `kind` through the renderer callbacks. A
/// message whose fields cannot be used fails with the text for the client in
/// `reason`. Out-of-range integers are refused by name: narrowing one panics,
/// and truncating it would act on a value the client never sent.
fn handleMessage(object: std.json.ObjectMap, kind: []const u8, reason: []u8) error{ Malformed, UnknownType }!void {
    if (std.mem.eql(u8, kind, "command")) {
        const id = jsonInt(object, "id") orelse return reject(reason, "command requires an integer field \"id\"");
        const cmd_id = try narrow(u32, id, kind, "id", reason);
        if (renderer.on_command) |cb| cb(cmd_id);
    } else if (std.mem.eql(u8, kind, "open_file")) {
        const file = jsonStr(object, "filename") orelse return reject(reason, "open_file requires a string field \"filename\"");
        const dir = try optionalStr(object, "dir", "Desktop", kind, reason);
        var rel_buf: [1024]u8 = undefined;
        const rel = std.mem.print(&rel_buf, "{s}/{s}", .{ dir, file }) catch return reject(reason, "Path too long");
        try launchPath(rel, reason);
    } else if (std.mem.eql(u8, kind, "browse_directory")) {
        // Listing stays inside drive_c/; listDirectory resolves and rejects
        // escaping paths itself.
        renderer.listDirectory(jsonStr(object, "path") orelse
            return reject(reason, "browse_directory requires a string field \"path\""));
    } else if (std.mem.eql(u8, kind, "launch")) {
        // Desktop icon double-click: launch a file from drive_c/
        try launchPath(jsonStr(object, "path") orelse
            return reject(reason, "launch requires a string field \"path\""), reason);
    } else if (std.mem.eql(u8, kind, "resize")) {
        const required = "resize requires integer fields \"clientW\" and \"clientH\"";
        const client_w = jsonInt(object, "clientW") orelse return reject(reason, required);
        const client_h = jsonInt(object, "clientH") orelse return reject(reason, required);
        const new_cw = try narrow(i32, client_w, kind, "clientW", reason);
        const new_ch = try narrow(i32, client_h, kind, "clientH", reason);
        // A non-positive client size reaches the guest as a zero or
        // wrapped window dimension, so it is refused here rather
        // than dropped without telling the client.
        if (new_cw <= 0 or new_ch <= 0) {
            return reject(reason, "resize fields \"clientW\" and \"clientH\" must be positive");
        }
        // The callback takes a usize, which is 32 bits wide on wasm32. A
        // negative value keeps the documented clamp to 0.
        const raw_size_type = try optionalInt(i64, object, "sizeType", 0, kind, reason);
        const size_type = try narrow(usize, @max(raw_size_type, 0), kind, "sizeType", reason);
        if (renderer.on_resize) |cb| cb(new_cw, new_ch, size_type);
    } else if (std.mem.eql(u8, kind, "close")) {
        if (renderer.on_close) |cb| cb();
    } else if (std.mem.eql(u8, kind, "font_chosen")) {
        const request = try parseFontRequest(object, reason);
        if (renderer.on_font_chosen) |cb| cb(request.face, request.size, request.bold, request.italic);
    } else if (std.mem.eql(u8, kind, "print_chosen")) {
        const request = try parsePrintRequest(object, reason);
        if (renderer.on_print_chosen) |cb| cb(request.from, request.to, request.copies);
    } else if (std.mem.eql(u8, kind, "page_setup_chosen")) {
        const request = try parsePageSetupRequest(object, reason);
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
    } else if (std.mem.eql(u8, kind, "cancel_dialog")) {
        if (renderer.on_cancel_dialog) |cb| cb();
    } else if (std.mem.eql(u8, kind, "message_box_select")) {
        const id = jsonInt(object, "id") orelse return reject(reason, "message_box_select requires an integer field \"id\"");
        // Result first, so a guest that observes chosen==true sees the id.
        renderer.answerMessageBox(try narrow(i32, id, kind, "id", reason));
    } else if (std.mem.eql(u8, kind, "find_action")) {
        // { action: "find_next"|"replace"|"replace_all"|"close",
        //   findText: "...", replaceText: "...",
        //   matchCase: bool, searchDown: bool }
        const required = "find_action requires string fields \"action\" and \"findText\"";
        const action = jsonStr(object, "action") orelse return reject(reason, required);
        const find_text = jsonStr(object, "findText") orelse return reject(reason, required);
        const replace_text = try optionalStr(object, "replaceText", "", kind, reason);
        const match_case = try optionalBool(object, "matchCase", false, kind, reason);
        const search_down = try optionalBool(object, "searchDown", true, kind, reason);
        if (!isFindAction(action)) {
            return reject(reason, "find_action field \"action\" must be \"find_next\", \"replace\", \"replace_all\", or \"close\"");
        }
        if (renderer.on_find_action) |cb| cb(action, find_text, replace_text, match_case, search_down);
    } else if (std.mem.eql(u8, kind, "text_sync")) {
        // Frontend syncs textarea content to backend cache
        renderer.setEditTextFromUi(try syncText(object, "text_sync", "Text payload exceeds maximum size", reason));
    } else if (std.mem.eql(u8, kind, "clipboard_sync")) {
        // Browser clipboard → backend clipboard buffer
        renderer.setClipboard(try syncText(object, "clipboard_sync", "Clipboard payload exceeds maximum size", reason));
    } else if (std.mem.eql(u8, kind, "color_selected")) {
        // Color dialog result: { color: 0xRRGGBB } (negative = cancel)
        const color = jsonInt(object, "color") orelse return reject(reason, "color_selected requires an integer field \"color\"");
        if (color < 0) {
            if (renderer.on_cancel_dialog) |cb| cb();
        } else if (color > max_dialog_color) {
            return rejectField(reason, kind, "color", "is out of range");
        } else if (renderer.on_color_selected) |cb| {
            cb(@intCast(color));
        }
    } else if (std.mem.eql(u8, kind, "listbox_select")) {
        const required = "listbox_select requires integer fields \"id\" and \"index\"";
        const raw_id = jsonInt(object, "id") orelse return reject(reason, required);
        const raw_index = jsonInt(object, "index") orelse return reject(reason, required);
        const id = try narrow(u32, raw_id, kind, "id", reason);
        const index = try narrow(i32, raw_index, kind, "index", reason);
        if (renderer.on_listbox_select) |cb| cb(id, index);
    } else if (std.mem.eql(u8, kind, "control_text")) {
        // Text of a dialog's edit control after each change by the user.
        const raw_id = jsonInt(object, "id") orelse return reject(reason, "control_text requires an integer field \"id\"");
        const id = try narrow(u32, raw_id, kind, "id", reason);
        const text = try syncText(object, "control_text", "Control text exceeds maximum size", reason);
        if (renderer.on_control_text) |cb| cb(id, text);
    } else if (std.mem.eql(u8, kind, "context_menu_select")) {
        const menu_id = contextMenuId(object) orelse
            return reject(reason, "context_menu_select requires an integer field \"id\" in u32 range");
        renderer.chooseContextMenu(menu_id);
    } else if (std.mem.eql(u8, kind, "set_volume")) {
        const pct = jsonInt(object, "volume") orelse return reject(reason, "set_volume requires an integer field \"volume\"");
        const linear = std.math.clamp(@as(f32, @floatFromInt(pct)) / 100.0, 0.0, 1.0);
        if (renderer.on_volume_change) |cb| cb(linear);
    } else if (std.mem.eql(u8, kind, "keydown") or std.mem.eql(u8, kind, "keyup")) {
        const key = jsonStr(object, "key") orelse return reject(reason, "key event requires a string field \"key\"");
        // A key with no Win32 equivalent is not an
        // error: browsers report many more keys than
        // the guest window can use.
        const vk_code = mapBrowserKey(key);
        if (vk_code == 0) return;
        if (renderer.on_key_event) |cb| cb(vk_code, std.mem.eql(u8, kind, "keydown"));
    } else if (std.mem.eql(u8, kind, "wheel")) {
        const raw_delta = jsonInt(object, "delta") orelse return reject(reason, "wheel requires an integer field \"delta\"");
        const delta = try narrow(i32, raw_delta, kind, "delta", reason);
        // WM_MOUSEWHEEL carries the pointer position. A client that omits
        // x and y wheels at the window origin, which is where a wheel
        // arrives when the host UI has no pointer to report.
        const x = try optionalInt(i32, object, "x", 0, kind, reason);
        const y = try optionalInt(i32, object, "y", 0, kind, reason);
        if (renderer.on_wheel_event) |cb| cb(delta, x, y);
    } else if (std.mem.eql(u8, kind, "mousedown") or
        std.mem.eql(u8, kind, "mouseup") or
        std.mem.eql(u8, kind, "mousemove"))
    {
        const name = "mouse event";
        const required = "mouse event requires integer fields \"x\" and \"y\"";
        const x = try narrow(i32, jsonInt(object, "x") orelse return reject(reason, required), name, "x", reason);
        const y = try narrow(i32, jsonInt(object, "y") orelse return reject(reason, required), name, "y", reason);
        const w32 = @import("../win32/constants.zig");
        var msg_id: u32 = w32.WM_MOUSEMOVE;
        // A move carries no button to act on, so it ignores the field
        // entirely, as the protocol documents.
        if (!std.mem.eql(u8, kind, "mousemove")) {
            const button = try optionalInt(i32, object, "button", 0, name, reason);
            const is_down = std.mem.eql(u8, kind, "mousedown");
            // A browser reports the middle button as 1, and the guest window has
            // no use for it. Delivering it as the primary button would click
            // wherever the user scrolled, so it is dropped, like a key with no
            // Win32 equivalent.
            msg_id = switch (button) {
                0 => if (is_down) w32.WM_LBUTTONDOWN else w32.WM_LBUTTONUP,
                2 => if (is_down) w32.WM_RBUTTONDOWN else w32.WM_RBUTTONUP,
                else => return,
            };
        }
        if (renderer.on_mouse_event) |cb| cb(msg_id, x, y);
    } else {
        return error.UnknownType;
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

const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

fn sha256(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

/// One asset the build embeds.
const EmbeddedAsset = struct {
    /// "/app.js"
    path: []const u8,
    disk_path: []const u8,
    /// What the server sends: the source without its comments, with every asset
    /// it names under the digested URL.
    content: []const u8,
    digest: Digest,
    source_digest: Digest,
    gzip: ?[]const u8,
};

const embedded_assets = blk: {
    const built = @import("web_assets");
    const list = @import("web_asset_paths.zig").assets;
    var table: [list.len]EmbeddedAsset = undefined;
    for (list, &table) |asset, *entry| entry.* = .{
        .path = "/" ++ asset.path,
        .disk_path = "src/gui/" ++ asset.path,
        .content = @field(built, asset.path),
        .digest = @field(built, asset.path ++ "_digest"),
        .source_digest = @field(built, asset.path ++ "_source_digest"),
        .gzip = if (asset.precompress) @field(built, asset.path ++ "_gzip") else null,
    };
    break :blk table;
};

const win2kcss = @import("win2kcss");

/// Exact lookup in the embedded `win2kcss` release table for `/win2kcss/*`.
fn win2kcssFile(asset_path: []const u8) ?win2kcss.File {
    const prefix = "/win2kcss/";
    if (!std.mem.startsWith(u8, asset_path, prefix)) return null;
    const rel = asset_path[prefix.len..];
    for (win2kcss.files) |file| {
        if (std.mem.eql(u8, rel, file.path)) return file;
    }
    return null;
}

/// The asset named by its plain path, or null. `src/gui/` also holds the
/// server's own source, so what may be read there is a lookup in this table.
fn assetByPath(path: []const u8) ?*const EmbeddedAsset {
    for (&embedded_assets) |*asset| if (std.mem.eql(u8, path, asset.path)) return asset;
    return null;
}

fn assetByDigest(digest: Digest) ?*const EmbeddedAsset {
    for (&embedded_assets) |*asset| if (std.mem.eql(u8, &digest, &asset.digest)) return asset;
    return null;
}

/// The asset whose embedded bytes `content` is, which spares hashing them.
fn assetByContent(content: []const u8) ?*const EmbeddedAsset {
    for (&embedded_assets) |*asset| if (content.ptr == asset.content.ptr and content.len == asset.content.len) return asset;
    return null;
}

fn isDeclaredAsset(asset_path: []const u8) bool {
    return assetByPath(asset_path) != null;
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

/// The digest an asset URL carries, as "/win2k-<64 hex>.css" is the name the
/// build gives `/win2k.css`. Null for any other path, including an asset that
/// is not embedded, so the digest never invents cacheability.
fn urlDigest(target: []const u8) ?Digest {
    const query_start = std.mem.findScalar(u8, target, '?') orelse target.len;
    const req_path = target[0..query_start];
    if (req_path.len == 0 or req_path[0] != '/') return null;
    const name = req_path[1..];
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    const dash = std.mem.findScalarLast(u8, name[0..dot], '-') orelse return null;
    const hex = name[dash + 1 .. dot];
    if (hex.len != 64) return null;
    for (embedded_assets) |asset| {
        const ext = std.fs.path.extension(asset.path);
        if (std.mem.eql(u8, name[dot..], ext) and std.mem.eql(u8, req_path[0 .. dash + 1], asset.path[0 .. asset.path.len - ext.len])) break;
    } else return null;
    var digest: Digest = undefined;
    _ = std.fmt.hexToBytes(&digest, hex) catch return null;
    return digest;
}

fn staticCsp(buf: []u8) []const u8 {
    var ws_buf: [config.max_url_len]u8 = undefined;
    return std.mem.print(buf, "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' {s}; object-src 'none'; base-uri 'none'; frame-ancestors 'none'", .{config.web_server.wsUrl(&ws_buf)}) catch "default-src 'self'; script-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'";
}

fn respondStaticContent(req: *std.http.Server.Request, content: []const u8, content_type: []const u8) !void {
    const asset = assetByContent(content);
    const content_digest = if (asset) |a| a.digest else sha256(content);
    // A digested URL promises the bytes it names. One that does not match is a
    // stale name, and serving it would pin a different asset in an immutable
    // cache entry.
    const cache_control = if (urlDigest(req.head.target)) |url_digest| blk: {
        if (!std.mem.eql(u8, &url_digest, &content_digest)) {
            try respondStatus(req, .not_found, "Not found", null);
            return;
        }
        break :blk "public, max-age=31536000, immutable";
    } else "private, no-cache";
    var compressed: ?[]const u8 = null;
    if (asset) |a| if (a.gzip) |gzip| if (gzip.len < content.len and acceptsGzip(req)) {
        compressed = gzip;
    };
    const body = compressed orelse content;
    const digest = if (compressed != null) sha256(body) else content_digest;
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
        const frame = errorFrame(message, &buf);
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
    // Pin the arithmetic too: max_ws_message_len is declared as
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
        // A style of the wrong type is refused by name rather than answered
        // with the style off; an absent style still defaults off.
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
    // The rejection must reach the operator log as well as the client.
    // `current_client_id` is the threadlocal `sendError` reads; set it
    // for this thread, drive a refusal through the real dispatch, and
    // check the error frame still comes back (the log line itself goes
    // to stderr at .fatal minimum in tests, so the test asserts only the
    // frame).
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
    dispatchSocketMessage(&ws, std.testing.allocator, msg);
    try std.testing.expect(w.end > 0);
    try std.testing.expect(std.mem.indexOf(u8, out_buf[0..w.end], "unknown message type") != null);
}

/// Drives one text frame through the real dispatch, with an in-memory writer for
/// the error frame: writing a closed fd panics in the threaded Io backend.
fn drive(body: []const u8) void {
    var out: [8192]u8 = undefined;
    _ = handleSocketMessageForFuzz(std.testing.allocator, body, &out);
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
    var buf: [128]u8 = undefined;
    var last: []const u8 = "";

    /// The path is freed when the callback returns.
    fn record(path: []const u8) void {
        calls += 1;
        last = buf[0..path.len];
        @memcpy(buf[0..path.len], path);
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
/// directory handle that counts them is open in both readings, so the two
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
            const asset: EmbeddedAsset = .{ .path = "/menu.json", .disk_path = "src/gui/menu.json", .content = "", .digest = @splat(0), .source_digest = @splat(0), .gzip = null };
            const outcome = try respondAssetFromDisk(&req, &asset);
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
    // Optional fields with defaults are read by optionalInt/optionalBool,
    // which default only when absent and refuse a present wrong-typed or
    // out-of-range value; a default for a wrong type would be a number the
    // client never chose (see parsePrintRequest).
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
/// transfer-budget test so the two cannot drift apart. The sizes are the gzip
/// bytes this build embeds, without comments, indentation and blank lines
/// (`strippedAsset` in `build.zig`). A limit is the next whole KiB over the
/// measured size; past it is weight every first visit transfers.
///
/// Measured before the page is interactive: index.html 2485, win2k.css 8483,
/// app.js 25091, van.min.js 1078, watchdog.js 534, together 37671 bytes. On first
/// use of a common dialog or a guest control: dialogs.js 8236, dialogs.css
/// 2130, controls.css 1951.
///
/// Pictures are inside these files, because each request for one would cost
/// more than its bytes: app.js holds its icons as rows of pixels, about 1.8 KiB
/// of its size, and win2k.css its cursors, edges and glyphs as data URLs.
const budget_document: usize = 3 * 1024;
const budget_stylesheet: usize = 9 * 1024;
const budget_script: usize = 25 * 1024;
const budget_dialogs: usize = 9 * 1024;
const budget_dialogs_css: usize = 3 * 1024;
const budget_controls_css: usize = 2 * 1024;
const budget_van: usize = 2 * 1024;
const budget_watchdog: usize = 1 * 1024;
/// Ceiling on what a first visit transfers before the UI is interactive:
/// document, stylesheet, app.js, van and watchdog. dialogs.js,
/// dialogs.css and controls.css transfer only on first dialog or guest
/// control use, so they are ceilinged separately and not counted here.
const budget_total: usize = 37 * 1024;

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
// The deferred sheet must carry the guest-control rules (checked by a marker
// rule) and the critical sheet must not.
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
        try std.testing.expectEqualStrings(@field(assets, asset.path), assetByDigest(urlDigest(url).?).?.content);
        if (asset.precompress) {
            try std.testing.expectEqualStrings(@field(assets, asset.path ++ "_gzip"), assetByDigest(digest).?.gzip.?);
        } else {
            try std.testing.expect(assetByDigest(digest).?.gzip == null);
        }
        // Whoever names the asset names the digested form. The document loads
        // the scripts and the stylesheet, and it is digested last, so the names
        // it carries are part of its own content. The icons are
        // inlined as data: URIs, so no asset is named for them.
        const namer = if (std.mem.find(u8, @embedFile("index.html"), "/" ++ asset.path) != null) assets.index_html else @field(assets, "app.js");
        try std.testing.expect(std.mem.find(u8, namer, url) != null);
    }
    // A digest no build produced resolves to nothing, so the request is a
    // miss rather than a 200 that would pin bytes under an immutable URL.
    const absent: [std.crypto.hash.sha2.Sha256.digest_length]u8 = @as([32]u8, @splat(0));
    try std.testing.expect(assetByDigest(absent) == null);
    // The document itself keeps a stable URL: it names the assets.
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
        try std.testing.expectEqualStrings(expected, assetByPath(plain).?.content);
    }
    try std.testing.expect(assetByPath("/web_ui.zig") == null);
    try std.testing.expect(assetByPath("app.js") == null);
    try std.testing.expect(assetByPath("") == null);
    // The source digest lets the plain-name branch recognize an unedited disk
    // file: the embedded copy is comment-stripped, so its bytes differ from the
    // source for every stripped asset, and a byte comparison there would never
    // serve the gzip variant by plain name.
    inline for (list.assets) |asset| {
        const plain = try std.testing.allocator.print("/{s}", .{asset.path});
        defer std.testing.allocator.free(plain);
        const source_digest = assetByPath(plain).?.source_digest;
        var disk_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile(asset.path), &disk_digest, .{});
        try std.testing.expectEqual(disk_digest, source_digest);
    }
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

fn mapBrowserKey(code: []const u8) usize {
    // The families whose virtual keys follow each other.
    if (code.len == 4 and std.mem.startsWith(u8, code, "Key")) return if (std.ascii.isUpper(code[3])) code[3] else 0;
    if (code.len == 6 and std.mem.startsWith(u8, code, "Digit")) return if (std.ascii.isDigit(code[5])) code[5] else 0;
    if (code.len == 7 and std.mem.startsWith(u8, code, "Numpad")) return if (std.ascii.isDigit(code[6])) 0x60 + (code[6] - '0') else 0;
    if (code.len <= 3 and std.mem.startsWith(u8, code, "F")) {
        const n = std.fmt.parseInt(u8, code[1..], 10) catch return 0;
        return if (n >= 1 and n <= 24) @as(usize, 0x70) + n - 1 else 0;
    }
    return browser_keys.get(code) orelse 0;
}
const browser_keys: std.StaticStringMap(u8) = .initComptime(.{
    .{ "Backspace", 0x08 },     .{ "Tab", 0x09 },            .{ "Enter", 0x0D },       .{ "NumpadEnter", 0x0D },
    .{ "ShiftLeft", 0x10 },     .{ "ShiftRight", 0x10 },     .{ "ControlLeft", 0x11 }, .{ "ControlRight", 0x11 },
    .{ "AltLeft", 0x12 },       .{ "AltRight", 0x12 },       .{ "Pause", 0x13 },       .{ "CapsLock", 0x14 },
    .{ "Escape", 0x1B },        .{ "Space", 0x20 },          .{ "PageUp", 0x21 },      .{ "PageDown", 0x22 },
    .{ "End", 0x23 },           .{ "Home", 0x24 },           .{ "ArrowLeft", 0x25 },   .{ "ArrowUp", 0x26 },
    .{ "ArrowRight", 0x27 },    .{ "ArrowDown", 0x28 },      .{ "Insert", 0x2D },      .{ "Delete", 0x2E },
    .{ "ContextMenu", 0x5D },   .{ "NumpadMultiply", 0x6A }, .{ "NumpadAdd", 0x6B },   .{ "NumpadSubtract", 0x6D },
    .{ "NumpadDecimal", 0x6E }, .{ "NumpadDivide", 0x6F },   .{ "NumLock", 0x90 },     .{ "ScrollLock", 0x91 },
    // The VK_OEM_* keys of a US layout.
    .{ "Semicolon", 0xBA },     .{ "Equal", 0xBB },          .{ "Comma", 0xBC },       .{ "Minus", 0xBD },
    .{ "Period", 0xBE },        .{ "Slash", 0xBF },          .{ "Backquote", 0xC0 },   .{ "BracketLeft", 0xDB },
    .{ "Backslash", 0xDC },     .{ "BracketRight", 0xDD },   .{ "Quote", 0xDE },
});

test "every key of a US keyboard has its Win32 virtual key" {
    const cases = [_]struct { []const u8, usize }{
        .{ "KeyA", 'A' },    .{ "KeyQ", 'Q' },   .{ "Digit0", '0' },   .{ "Digit9", '9' }, .{ "Numpad5", 0x65 },
        .{ "F1", 0x70 },     .{ "F12", 0x7B },   .{ "F24", 0x87 },     .{ "Space", 0x20 }, .{ "Home", 0x24 },
        .{ "Period", 0xBE }, .{ "Quote", 0xDE }, .{ "ArrowUp", 0x26 },
        // No Win32 key, or no key at all.
        .{ "F0", 0 },       .{ "F25", 0 },
        .{ "Fn", 0 },
        .{ "KeyÄ", 0 },
        .{ "Keya", 0 },      .{ "NumpadX", 0 },  .{ "", 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], mapBrowserKey(case[0]));
}

/// One end of a socket pair as a client stream, the other as the browser's fd.
const TestClient = struct {
    stream: std.Io.net.Stream,
    peer: i32,

    fn open() !TestClient {
        if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
        const linux = std.os.linux;
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds)) != .SUCCESS) return error.SkipZigTest;
        return .{ .stream = .{ .socket = .{ .handle = fds[0], .address = try .parse("127.0.0.1", 0) } }, .peer = fds[1] };
    }

    /// Sends the upgrade request, ends the connection, and serves it.
    fn connect(client: TestClient) !void {
        const linux = std.os.linux;
        const request = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:1995\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" ++
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
        _ = linux.write(client.peer, request, request.len);
        _ = linux.shutdown(client.peer, linux.SHUT.WR);
        try handleClientInner(client.stream);
    }

    /// The bytes waiting on the browser's side.
    fn received(client: TestClient, buf: []u8) []const u8 {
        const n = std.os.linux.recvfrom(client.peer, buf.ptr, buf.len, std.os.linux.MSG.DONTWAIT, null, null);
        return if (std.os.linux.errno(n) == .SUCCESS) buf[0..n] else buf[0..0];
    }
};

fn useTestClients() void {
    g_allocator = std.testing.allocator;
    clients = .empty;
    client_count.store(0, .release);
}

test "a new client gets the cached state, and the others get no second copy" {
    useTestClients();
    defer clients.clearAndFree(std.testing.allocator);
    const saved_title = renderer.last_title_json;
    defer renderer.last_title_json = saved_title;
    renderer.last_title_json = "{\"type\":\"set_title\",\"title\":\"cached\"}";
    const saved_edit = renderer.last_edit_control_json;
    defer renderer.last_edit_control_json = saved_edit;
    renderer.last_edit_control_json = "{\"type\":\"show_edit_control\",\"multiline\":true}";
    const saved_allocator = renderer.swapAllocatorForTest(std.testing.allocator);
    defer renderer.restoreAllocatorForTest(saved_allocator);
    defer renderer.clearEditText(std.testing.allocator);
    renderer.setEditTextFromSlice("typed \"before\"");

    const old = try TestClient.open();
    defer _ = std.os.linux.close(old.peer);
    defer old.stream.close(runtime.io());
    try clients.append(std.testing.allocator, .{ .stream = old.stream, .client_id = 1 });

    const new = try TestClient.open();
    defer _ = std.os.linux.close(new.peer);
    try new.connect();

    var buf: [4096]u8 = undefined;
    const got = new.received(&buf);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 101 "));
    try std.testing.expect(std.mem.find(u8, got, "cached") != null);
    const shown = std.mem.find(u8, got, "show_edit_control").?;
    try std.testing.expect(std.mem.findPos(u8, got, shown, "typed \\\"before\\\"") != null);
    try std.testing.expectEqual(@as(usize, 0), old.received(&buf).len);
    try std.testing.expectEqual(@as(usize, 1), clients.items.len);
}

test "no broadcast reaches a client before its 101 response" {
    useTestClients();
    defer clients.clearAndFree(std.testing.allocator);

    // The pusher sends a few messages per connection: nobody reads the socket
    // while it is served, and a full one would block the broadcast.
    var budget: std.atomic.Value(u32) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);
    const pusher = try std.Thread.spawn(.{}, struct {
        fn run(left: *std.atomic.Value(u32), flag: *std.atomic.Value(bool)) void {
            while (!flag.load(.acquire)) {
                if (left.load(.acquire) == 0) continue;
                pushMessage("{}");
                _ = left.fetchSub(1, .acq_rel);
            }
        }
    }.run, .{ &budget, &stop });
    defer pusher.join();
    defer stop.store(true, .release);

    for (0..500) |_| {
        const client = try TestClient.open();
        while (budget.load(.acquire) != 0) std.atomic.spinLoopHint();
        budget.store(100, .release);
        defer _ = std.os.linux.close(client.peer);
        try client.connect();
        var buf: [64]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, client.received(&buf), "HTTP/1.1 101 "));
    }
}

test "copyAndSwizzleBgraToRgba handles SIMD and scalar tail lengths" {
    const pixel_counts = [_]usize{ 1, 7, 8, 9, 17 };
    for (pixel_counts) |n| {
        const len = n * 4;
        var src: [17 * 4]u8 = undefined;
        var bgra: [17 * 4]u8 = undefined;
        var rgba: [17 * 4]u8 = undefined;
        for (0..n) |i| {
            src[i * 4 + 0] = @intCast((i * 3 + 1) & 0xff); // B
            src[i * 4 + 1] = @intCast((i * 5 + 2) & 0xff); // G
            src[i * 4 + 2] = @intCast((i * 7 + 3) & 0xff); // R
            src[i * 4 + 3] = 0xff; // A
        }
        copyAndSwizzleBgraToRgba(src[0..len], bgra[0..len], rgba[0..len]);
        try std.testing.expectEqualSlices(u8, src[0..len], bgra[0..len]);
        for (0..n) |i| {
            try std.testing.expectEqual(src[i * 4 + 2], rgba[i * 4 + 0]);
            try std.testing.expectEqual(src[i * 4 + 1], rgba[i * 4 + 1]);
            try std.testing.expectEqual(src[i * 4 + 0], rgba[i * 4 + 2]);
            try std.testing.expectEqual(src[i * 4 + 3], rgba[i * 4 + 3]);
        }
    }
}

test "encodeDirtyFrame emits minimal RGBA dirty rect and skips unchanged frames" {
    const w: u32 = 16;
    const h: u32 = 12;
    const total = w * h * 4;
    var src: [total]u8 = @splat(0);
    var prev: [total]u8 = @splat(0);
    var out: [total]u8 = @splat(0);

    // Force full frame when empty buffers match.
    const full = encodeDirtyFrame(&src, &prev, &out, w, h, true).?;
    try std.testing.expectEqualSlices(u8, &frame_magic, full.header[0..4]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, full.header[4..6], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, full.header[6..8], .little));
    try std.testing.expectEqual(@as(u16, w), std.mem.readInt(u16, full.header[8..10], .little));
    try std.testing.expectEqual(@as(u16, h), std.mem.readInt(u16, full.header[10..12], .little));
    try std.testing.expectEqual(@as(usize, total), full.payload.len);

    // Unchanged frame returns null.
    try std.testing.expect(encodeDirtyFrame(&src, &prev, &out, w, h, false) == null);

    // Mutate a 3x2 rect at (5, 4) with BGRA (10, 20, 30, 255).
    for (4..6) |y| {
        for (5..8) |x| {
            const off = (y * w + x) * 4;
            src[off + 0] = 10;
            src[off + 1] = 20;
            src[off + 2] = 30;
            src[off + 3] = 255;
        }
    }
    const dirty = encodeDirtyFrame(&src, &prev, &out, w, h, false).?;
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, dirty.header[4..6], .little));
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, dirty.header[6..8], .little));
    try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, dirty.header[8..10], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, dirty.header[10..12], .little));
    try std.testing.expectEqual(@as(usize, 3 * 2 * 4), dirty.payload.len);
    // Verify RGBA order (30, 20, 10, 255).
    for (0..6) |p| {
        try std.testing.expectEqualSlices(u8, &.{ 30, 20, 10, 255 }, dirty.payload[p * 4 .. p * 4 + 4]);
    }
    // `prev` was updated, so a second pass sees no diff.
    try std.testing.expect(encodeDirtyFrame(&src, &prev, &out, w, h, false) == null);
    // Invalid dimensions return null (including 32-bit usize-overflowing u16*u16*4).
    try std.testing.expect(encodeDirtyFrame(&src, &prev, &out, 0, h, true) == null);
    try std.testing.expect(encodeDirtyFrame(&src, &prev, &out, w + 1, h, true) == null);
    try std.testing.expect(encodeDirtyFrame(&src, &prev, &out, 65535, 65535, false) == null);
    try std.testing.expectEqual(@as(usize, 0), encodeDirtyFrames(&src, &prev, &out, 65535, 65535, false).count);
}

test "second WebSocket client connects while first stays open" {
    useTestClients();
    defer {
        clients.clearAndFree(std.testing.allocator);
        client_count.store(0, .release);
    }

    const first = try TestClient.open();
    defer _ = std.os.linux.close(first.peer);

    const request = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:1995\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" ++
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    _ = std.os.linux.write(first.peer, request, request.len);

    // Leave `first.peer` open for writes so its handler parks in the read loop.
    var first_failed: std.atomic.Value(bool) = .init(false);
    const t1 = try std.Thread.spawn(.{}, struct {
        fn run(stream: std.Io.net.Stream, failed: *std.atomic.Value(bool)) void {
            handleClientInner(stream) catch {
                failed.store(true, .release);
            };
        }
    }.run, .{ first.stream, &first_failed });
    defer {
        _ = std.os.linux.shutdown(first.peer, std.os.linux.SHUT.WR);
        t1.join();
    }

    while (client_count.load(.acquire) < 1 and !first_failed.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expect(!first_failed.load(.acquire));

    // A second client must complete its handshake without blocking on client #1.
    const second = try TestClient.open();
    defer _ = std.os.linux.close(second.peer);
    try second.connect();

    var buf1: [64]u8 = undefined;
    var buf2: [64]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, first.received(&buf1), "HTTP/1.1 101 "));
    try std.testing.expect(std.mem.startsWith(u8, second.received(&buf2), "HTTP/1.1 101 "));
}

test "ensureFrameBuffers lazily allocates, reuses, and grows without leaking" {
    var prev: []u8 = &.{};
    var scratch: []u8 = &.{};
    defer if (prev.len > 0) std.testing.allocator.free(prev);
    defer if (scratch.len > 0) std.testing.allocator.free(scratch);

    try std.testing.expectError(error.FrameTooLarge, ensureFrameBuffers(std.testing.allocator, &prev, &scratch, 0));
    try std.testing.expectError(error.FrameTooLarge, ensureFrameBuffers(std.testing.allocator, &prev, &scratch, renderer.framebuf_bytes + 4));

    // First allocation grows from empty.
    try std.testing.expect(try ensureFrameBuffers(std.testing.allocator, &prev, &scratch, 1024));
    try std.testing.expectEqual(@as(usize, 1024), prev.len);
    try std.testing.expectEqual(@as(usize, 1024), scratch.len);
    const prev_ptr = prev.ptr;

    // Same or smaller size reuses existing allocations without realloc.
    try std.testing.expect(!(try ensureFrameBuffers(std.testing.allocator, &prev, &scratch, 512)));
    try std.testing.expectEqual(prev_ptr, prev.ptr);

    // Larger size frees old buffers and allocates new capacity.
    try std.testing.expect(try ensureFrameBuffers(std.testing.allocator, &prev, &scratch, 4096));
    try std.testing.expectEqual(@as(usize, 4096), prev.len);
    try std.testing.expectEqual(@as(usize, 4096), scratch.len);
}

test "encodeDirtyFrames splits disjoint corner bands and coalesces dense updates" {
    const w: u32 = 64;
    const h: u32 = 80;
    const total = w * h * 4;
    var src: [total]u8 = @splat(0);
    var prev: [total]u8 = @splat(0);
    var out: [total]u8 = @splat(0);

    // Unchanged frame emits 0 rects.
    try std.testing.expectEqual(@as(usize, 0), encodeDirtyFrames(&src, &prev, &out, w, h, false).count);

    // Mutate two disjoint 2x2 corners: top-left (0,0) and bottom-right (62,78).
    // Global bbox is 64x80 = 5120 px vs sum of band areas = 4 + 4 = 8 px (>2x).
    for ([_]u32{ 0, 1 }) |y| {
        for ([_]u32{ 0, 1 }) |x| {
            src[(y * w + x) * 4 ..][0..4].* = .{ 1, 2, 3, 255 };
        }
    }
    for ([_]u32{ 78, 79 }) |y| {
        for ([_]u32{ 62, 63 }) |x| {
            src[(y * w + x) * 4 ..][0..4].* = .{ 9, 8, 7, 255 };
        }
    }
    const split = encodeDirtyFrames(&src, &prev, &out, w, h, false);
    try std.testing.expectEqual(@as(usize, 2), split.count);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, split.headers[0][4..6], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, split.headers[0][6..8], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, split.headers[0][8..10], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, split.headers[0][10..12], .little));
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, split.payloads[0][0..4]);

    try std.testing.expectEqual(@as(u16, 62), std.mem.readInt(u16, split.headers[1][4..6], .little));
    try std.testing.expectEqual(@as(u16, 78), std.mem.readInt(u16, split.headers[1][6..8], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, split.headers[1][8..10], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, split.headers[1][10..12], .little));
    try std.testing.expectEqualSlices(u8, &.{ 7, 8, 9, 255 }, split.payloads[1][0..4]);
    try std.testing.expectEqualSlices(u8, &src, &prev);

    // Adjacent/nearby rows (gap <= dirty_band_gap_rows) coalesce into 1 rect.
    src[(10 * w + 5) * 4] ^= 0xFF;
    src[(20 * w + 12) * 4] ^= 0xFF;
    const dense = encodeDirtyFrames(&src, &prev, &out, w, h, false);
    try std.testing.expectEqual(@as(usize, 1), dense.count);
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, dense.headers[0][4..6], .little));
    try std.testing.expectEqual(@as(u16, 10), std.mem.readInt(u16, dense.headers[0][6..8], .little));
    try std.testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, dense.headers[0][8..10], .little));
    try std.testing.expectEqual(@as(u16, 11), std.mem.readInt(u16, dense.headers[0][10..12], .little));
    try std.testing.expectEqualSlices(u8, &src, &prev);

    // Odd-width horizontal diff bounds (firstDiffPixel / lastDiffPixel edge cases).
    var row_a: [9 * 4]u8 = @splat(0);
    var row_b: [9 * 4]u8 = @splat(0);
    try std.testing.expectEqual(@as(?u32, null), firstDiffPixel(&row_a, &row_b, 9));
    try std.testing.expectEqual(@as(?u32, null), lastDiffPixel(&row_a, &row_b, 0, 9));
    row_a[8 * 4 + 3] = 1; // last odd pixel
    try std.testing.expectEqual(@as(?u32, 8), firstDiffPixel(&row_a, &row_b, 9));
    try std.testing.expectEqual(@as(?u32, 8), lastDiffPixel(&row_a, &row_b, 0, 9));
    row_a[0] = 1; // first pixel
    try std.testing.expectEqual(@as(?u32, 0), firstDiffPixel(&row_a, &row_b, 9));
    try std.testing.expectEqual(@as(?u32, 8), lastDiffPixel(&row_a, &row_b, 0, 9));
}
