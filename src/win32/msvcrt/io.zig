//! MSVCRT stream-based I/O implementation.
//!
//! This module implements the C standard library's FILE* stream functions and
//! the underlying MSVC CRT internal file descriptor table structures required
//! for formatted I/O and low-level descriptor validation.

const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const platform = @import("../../platform.zig");
const state = @import("state.zig");
const host_io = @import("../host_io.zig");

/// MSVCRT FILE._flag bits for stream error indicators. The guest reads these
/// through ferror/feof, so a host read or write failure has to set _IOERR
/// rather than look like a clean end of file.
const FLAG_IOEOF: i32 = 0x0010;
const FLAG_IOERR: i32 = 0x0020;

const FILE = state.File;

/// Sets an error indicator on a guest FILE and reports the failure to the log.
pub fn setStreamError(f: ?*anyopaque, comptime op: []const u8, err: anyerror) void {
    if (f) |stream| flagsOf(stream).* |= FLAG_IOERR;
    log.err("MSVCRT_IO: {s} failed, stream error indicator set: {t}", .{ op, err });
}

/// Sets the end-of-file indicator on a guest FILE.
fn setStreamEof(f: ?*anyopaque) void {
    if (f) |stream| flagsOf(stream).* |= FLAG_IOEOF;
}

fn flagsOf(stream: *anyopaque) *align(1) i32 {
    return &@as(*align(1) FILE, @ptrCast(stream)).flag;
}

const max_files = 64;
var file_handles: [max_files]?std.Io.File = @as([max_files]?std.Io.File, @splat(null));
var file_ptrs: [max_files]usize = @as([max_files]usize, @splat(0));

/// Recycled FILE structs. raw_alloc never frees, and a guest that
/// fopen/fclose-cycles (logs, temp files, response files) would otherwise
/// grow the heap by @sizeOf(FILE) per cycle forever. fopen pops from
/// here before allocating; the struct is fully reinitialized on reuse.
var file_ptr_free_list: [max_files]usize = @as([max_files]usize, @splat(0));
var file_ptr_free_count: usize = 0;

/// Guards the two tables and the free list above. Every guest thread reaches
/// fopen/fclose, and both allocateFileSlot (scan for a free index) and
/// takeFileSlotPtr (pop the free list) are check-then-act: two threads opening
/// files at once were handed the same slot and the same FILE struct, so one
/// fclose closed the other's stream and both wrote into one struct. Sections
/// hold nothing but table edits and a close/raw_alloc call, and nothing
/// re-enters this module while one is held.
var file_table_mutex: runtime.Mutex = .{};

/// Per-stream read-ahead for fgetc/fgets. Both used to issue one read
/// syscall per byte: a guest scanning a file a byte at a time paid a
/// syscall (and a table lock + 64-slot scan) per byte. One fill now serves
/// up to `stream_buf_size` bytes; fseek/rewind/fclose/fopen clear the
/// slot, fread drains it first, and ftell subtracts the unconsumed tail.
/// Indexed like the streams: dynamic slots 0..max_files, then the three
/// _iob streams. A fill runs outside `file_table_mutex` (a spinlock must
/// not wait on a syscall); concurrent use of one FILE* from two threads is
/// guest UB, as in C, so the owner thread fills its own slot.
const stream_buf_size = 4096;
const StreamReadBuf = struct {
    data: [stream_buf_size]u8 = undefined,
    len: usize = 0,
    pos: usize = 0,
    eof: bool = false,
    /// Reads CR LF as LF. fread alone returns the file's own bytes.
    text: bool = true,

    /// Drops the read-ahead. The bytes stay: only the cursor makes them valid.
    fn clear(self: *StreamReadBuf) void {
        self.len = 0;
        self.pos = 0;
        self.eof = false;
    }
};
var stream_read_bufs: [max_files + 3]StreamReadBuf = @as([max_files + 3]StreamReadBuf, @splat(.{}));

/// The buffered bytes of an open stream. Characters scanf's last field did not
/// take stay in the buffer for the next read of any kind.
pub const StreamSource = struct {
    stream: ?*anyopaque,
    file: std.Io.File,
    buffer: *StreamReadBuf,
    taken: usize = 0,

    pub fn open(f: ?*anyopaque) ?StreamSource {
        const resolved = getFileAndBufIndex(f) orelse return null;
        return .{ .stream = f, .file = resolved.file, .buffer = &stream_read_bufs[resolved.buf_idx] };
    }

    /// The next byte, now read.
    fn next(self: *StreamSource) ?u8 {
        const sb = self.buffer;
        const c = if (sb.pos < sb.len and sb.data[sb.pos] != '\r') sb.data[sb.pos] else self.at(0) orelse return null;
        sb.pos += 1;
        return c;
    }

    /// Reads buffered characters up to a CR or LF; returns their number.
    fn nextRun(self: *StreamSource, out: []u8) usize {
        const sb = self.buffer;
        const count = @min(out.len, sb.len - sb.pos);
        const taken = for (sb.data[sb.pos..][0..count], out[0..count], 0..) |c, *to, i| {
            if (c == '\r' or c == '\n') break i;
            to.* = c;
        } else count;
        sb.pos += taken;
        return taken;
    }

    /// The byte `ahead` places past the next one. Null at the end of the
    /// stream or after a failed read, either of which sets its indicator, and
    /// past what the buffer holds.
    pub fn at(self: *StreamSource, ahead: usize) ?u8 {
        const c = self.peek(ahead) orelse {
            if (self.buffer.eof) setStreamEof(self.stream);
            return null;
        };
        if (c == '\r' and ahead == 0 and self.buffer.text and self.peek(1) == '\n') {
            self.buffer.pos += 1;
            return '\n';
        }
        return c;
    }

    fn peek(self: *StreamSource, ahead: usize) ?u8 {
        const sb = self.buffer;
        while (sb.len - sb.pos <= ahead) {
            if (!sb.eof) {
                @memmove(sb.data[0 .. sb.len - sb.pos], sb.data[sb.pos..sb.len]);
                sb.len -= sb.pos;
                sb.pos = 0;
                if (sb.len == sb.data.len) return null;
                const n = host_io.readFromFile(self.file, sb.data[sb.len..]) catch |err| {
                    setStreamError(self.stream, "read", err);
                    return null;
                };
                sb.len += n;
                sb.eof = n == 0;
            }
            if (sb.eof) return null;
        }
        return sb.data[sb.pos + ahead];
    }

    pub fn skip(self: *StreamSource, count: usize) void {
        self.buffer.pos += count;
        self.taken += count;
    }
};

/// The guest's stdin, stdout or stderr, as a host pointer.
pub fn standardStream(fd: usize) ?*anyopaque {
    return &state.liveGlobals().iob[fd];
}

/// Puts one character back in front of the next read.
/// Implementation status: Partially implemented
pub fn ungetc(c: i32, f: ?*anyopaque) callconv(.c) i32 {
    const resolved = getFileAndBufIndex(f) orelse return -1;
    if (c == -1) return -1; // EOF
    const sb = &stream_read_bufs[resolved.buf_idx];
    if (sb.pos == 0) {
        if (sb.len == sb.data.len) return -1;
        @memmove(sb.data[1..][0..sb.len], sb.data[0..sb.len]);
        sb.len += 1;
    } else sb.pos -= 1;
    const byte: u8 = @truncate(@as(u32, @bitCast(c)));
    sb.data[sb.pos] = byte;
    flagsOf(f.?).* &= ~FLAG_IOEOF;
    return byte;
}

fn takeFileSlotPtr() usize {
    if (file_ptr_free_count > 0) {
        file_ptr_free_count -= 1;
        return file_ptr_free_list[file_ptr_free_count];
    }
    const ptr_opaque = @import("../shared.zig").raw_alloc(@sizeOf(FILE)) orelse return 0;
    return @intFromPtr(ptr_opaque);
}

fn recycleFileSlotPtr(ptr: usize) void {
    if (ptr == 0 or file_ptr_free_count >= file_ptr_free_list.len) return;
    file_ptr_free_list[file_ptr_free_count] = ptr;
    file_ptr_free_count += 1;
}

const ResolvedStream = struct {
    file: std.Io.File,
    buf_idx: usize,
};

/// Resolve both the host `File` and read-ahead buffer index for a FILE*
/// under a single `file_table_mutex` acquisition.
fn getFileAndBufIndex(ptr: ?*anyopaque) ?ResolvedStream {
    const p = ptr orelse return null;
    const ptr_val = @intFromPtr(p);
    const iob_start = @intFromPtr(&state.liveGlobals().iob);
    if (ptr_val >= iob_start and ptr_val < iob_start + 3 * @sizeOf(FILE)) {
        // _iob index is the descriptor: 0 stdin, 1 stdout, 2 stderr.
        const std_idx = (ptr_val - iob_start) / @sizeOf(FILE);
        return .{ .file = host_io.fileFromFd(@intCast(std_idx)), .buf_idx = max_files + std_idx };
    }
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    // Not findScalar: most guests have few streams open, in the first slots.
    for (&file_ptrs, &file_handles, 0..) |slot, handle, idx| {
        if (slot == ptr_val) return .{ .file = handle orelse return null, .buf_idx = idx };
    }
    return null;
}

/// Map FILE pointers to Zig File handles.
/// Implementation status: Partially implemented
pub fn getFile(ptr: ?*anyopaque) ?std.Io.File {
    const resolved = getFileAndBufIndex(ptr) orelse return null;
    return resolved.file;
}

/// _setmode mode bits (MSVC <fcntl.h>): text, binary, and the
/// no-translation and no-inherit modifiers _setmode accepts.
const O_BINARY: i32 = 0x8000;
const O_TEXT: i32 = 0x4000;
const O_NOINHERIT: i32 = 0x0080;

/// Per-fd translation mode selected by _setmode, keyed by fd (fds past the
/// table read back as text, the CRT default). Set only on a successful _setmode: a failed call must not
/// change what a later _setmode reports as the previous mode.
var fd_translation_mode: [64]i32 = @as([64]i32, @splat(O_TEXT));

/// Guards the check-and-set in _setmode: two threads setting the same fd
/// both read the same previous mode, corrupting saved-mode logic. Leaf
/// lock: wraps only the table RMW, never a syscall,
/// taken before file_table_mutex (fopen takes only the latter).
var fd_mode_mutex: runtime.Mutex = .{};

/// Set file translation mode. Returns the previous mode, or -1 with
/// errno EBADF/EINVAL on failure (MSDN contract).
/// Implementation status: Partially implemented (mode recorded per fd;
/// raw host reads/writes are not translated, so CRLF conversion stays
/// the caller's responsibility on this layer)
pub fn setmode(fd: i32, mode: i32) callconv(.c) i32 {
    if (trace.enable_tracing) trace.print("MSVCRT: _setmode(fd={d}, mode={x})\n", .{ fd, mode });
    // A descriptor this process never opened has no mode to change:
    // silently reporting success (previous mode 0) made the guest's
    // mode check pass on a bad fd, and every later read assumed a
    // translation that was never established.
    // Guest descriptors are host descriptors, from _open as from fopen.
    if (fd < 0 or host_io.statFile(host_io.fileFromFd(fd)) == null) {
        state.setErrno(9); // EBADF
        return -1;
    }
    // Only the documented modes are accepted; both bits set is a
    // contradiction, and any other value names no mode at all.
    const is_text = (mode & O_TEXT) != 0;
    const is_binary = (mode & O_BINARY) != 0;
    if (is_text == is_binary) {
        state.setErrno(22); // EINVAL
        return -1;
    }
    if ((mode & ~(O_BINARY | O_TEXT | O_NOINHERIT)) != 0) {
        state.setErrno(22); // EINVAL
        return -1;
    }
    if (fd >= fd_translation_mode.len) return O_TEXT;
    const slot: usize = @intCast(fd);
    fd_mode_mutex.lock();
    defer fd_mode_mutex.unlock();
    const prev = fd_translation_mode[slot];
    fd_translation_mode[slot] = mode;
    // The stream over the descriptor reads in that mode too.
    if (fd < 3) stream_read_bufs[max_files + slot].text = is_text;
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    for (file_handles, stream_read_bufs[0..max_files]) |handle, *buffer| {
        if (handle) |file| if (file.handle == host_io.fileFromFd(fd).handle) {
            buffer.text = is_text;
        };
    }
    return prev;
}

/// Opens a file with shared access.
/// Implementation status: Partially implemented
pub fn fsopen(filename_ptr: usize, mode_ptr: usize, shflag: i32) callconv(.c) ?*anyopaque {
    _ = shflag;
    return fopen(filename_ptr, mode_ptr);
}

/// Opens a file.
/// Implementation status: Partially implemented
pub fn fopen(filename_ptr: usize, mode_ptr: usize) callconv(.c) ?*anyopaque {
    if (filename_ptr == 0 or mode_ptr == 0) return failOpen(22); // EINVAL
    const mode = trace.c_span(mode_ptr);
    const file = openForMode(trace.c_span(filename_ptr), mode) orelse return null;
    return openStream(file, mode) orelse {
        host_io.closeFile(file);
        return null;
    };
}

/// _fdopen. Opens a stream over an open descriptor, which stays open on failure.
/// Implementation status: Partially implemented
pub fn fdopen(fd: i32, mode_ptr: usize) callconv(.c) ?*anyopaque {
    if (mode_ptr == 0) return failOpen(22); // EINVAL
    if (fd < 0 or host_io.statFile(host_io.fileFromFd(fd)) == null) return failOpen(9); // EBADF
    return openStream(host_io.fileFromFd(fd), trace.c_span(mode_ptr));
}

/// The stream over `file`, or null with errno set.
fn openStream(file: std.Io.File, mode: []const u8) ?*anyopaque {
    // The slot scan, the FILE* acquisition, and the struct init are one
    // critical section, so a second fopen cannot claim the same slot or the
    // same struct while this one is still filling it in.
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    const idx = std.mem.findScalar(usize, &file_ptrs, 0) orelse return failOpen(24); // EMFILE
    const ptr = takeFileSlotPtr();
    if (ptr == 0) return failOpen(12); // ENOMEM
    file_handles[idx] = file;
    file_ptrs[idx] = ptr;
    stream_read_bufs[idx].clear();
    stream_read_bufs[idx].text = !hasMode(mode, 'b') and state.liveGlobals().fmode & O_BINARY == 0;
    // A host pointer, which the thunks map to the guest's.
    const stream: *FILE = @ptrFromInt(ptr);
    stream.* = .{ .flag = streamFlags(mode), .file = @intCast(file.handle) };
    return stream;
}

fn failOpen(errno: i32) ?*anyopaque {
    state.setErrno(errno);
    return null;
}

/// `_IOREAD` and `_IOWRT` for a mode string.
fn streamFlags(mode: []const u8) i32 {
    return if (hasMode(mode, '+')) 3 else if (hasMode(mode, 'r')) 1 else 2;
}

/// Opens a file as fopen's mode string asks, or sets errno.
fn openForMode(filename: []const u8, mode: []const u8) ?std.Io.File {
    // "x" is C11 exclusive create: fail when the file exists instead of
    // truncating it, so a rerun cannot destroy the first run's output.
    // Combined "wx"/"xw"/"x+" spellings take the same exclusive path.
    // "r+" opens an existing file for update: no create, no truncate.
    const flags = if (hasMode(mode, 'x'))
        host_io.O_CREAT | host_io.O_EXCL | host_io.O_RDWR
    else if (hasMode(mode, 'w'))
        host_io.O_CREAT | host_io.O_RDWR | host_io.O_TRUNC
    else if (hasMode(mode, 'a'))
        host_io.O_CREAT | host_io.O_RDWR | host_io.O_APPEND
    else if (hasMode(mode, '+'))
        host_io.O_RDWR
    else
        host_io.O_RDONLY;
    const fd = host_io.open(filename, flags, 0o666);
    if (trace.enable_tracing) trace.print("MSVCRT_IO: fopen {s} (mode: {s}) -> {d}\n", .{ filename, mode, fd });
    if (fd >= 0) return host_io.fileFromFd(fd);
    // ENOENT, EEXIST or EACCES
    state.setErrno(if (host_io.stat(filename) == null) 2 else if (flags & host_io.O_EXCL != 0) 17 else 13);
    return null;
}

fn hasMode(mode: []const u8, letter: u8) bool {
    return std.mem.findScalar(u8, mode, letter) != null;
}

/// Frees a stream slot whose descriptor is closed. Caller holds `file_table_mutex`.
fn releaseSlot(idx: usize) void {
    file_handles[idx] = null;
    stream_read_bufs[idx].clear();
    recycleFileSlotPtr(file_ptrs[idx]);
    file_ptrs[idx] = 0;
}

/// Closes a file.
/// Implementation status: Partially implemented
pub fn fclose(f: ?*anyopaque) callconv(.c) i32 {
    trace.print("MSVCRT_IO: fclose\n", .{});
    const resolved = getFileAndBufIndex(f) orelse return -1;
    if (resolved.buf_idx >= max_files) return 0; // a standard stream stays open
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    // A failed close loses data silently; report EOF and keep the slot so
    // the caller can retry instead of believing success.
    if (!host_io.closeFileChecked(resolved.file)) {
        state.setErrno(5); // EIO
        return -1;
    }
    releaseSlot(resolved.buf_idx);
    return 0;
}

/// Flushes a stream (or all streams when stream is null).
/// Writes are unbuffered (direct fd), so flushing is an fsync: it surfaces
/// delayed writeback errors (full disk, quota) the guest would otherwise
/// only discover on a later write, after believing fflush succeeded.
pub fn fflush(f: ?*anyopaque) callconv(.c) i32 {
    if (f == null) {
        // flushall reports the open-stream count, not a sync result; sync
        // the standard streams so a NULL-flush failure is not silent.
        var failed = false;
        for ([_]i32{ 0, 1, 2 }) |fd| {
            const file = host_io.fileFromFd(fd);
            if (syncFile(file)) |err| {
                log.err("MSVCRT_IO: fflush(null) sync of fd {d} failed: {t}", .{ fd, err });
                failed = true;
            }
        }
        _ = flushall();
        return if (failed) -1 else 0;
    }
    if (getFile(f)) |file| {
        if (syncFile(file)) |err| {
            setStreamError(f, "fflush", err);
            return -1; // EOF
        }
        return 0;
    }
    return -1; // EOF
}

/// Only a failed write-back is an error. A pipe, a console or a closed
/// descriptor has nothing to sync, which hosts report with different codes.
fn syncFile(file: std.Io.File) ?anyerror {
    const os = comptime @import("builtin").target.os.tag;
    if (os == .windows) {
        file.sync(runtime.io()) catch |err| return err;
        return null;
    }
    while (true) {
        const err = if (os == .wasi)
            std.os.wasi.fd_sync(file.handle)
        else
            std.posix.errno(std.posix.system.fsync(file.handle));
        switch (err) {
            .INTR => continue,
            .IO, .NOSPC, .DQUOT => return error.WriteFailed,
            else => return null,
        }
    }
}

/// Flushes all streams; returns the number of streams open.
pub fn flushall() callconv(.c) i32 {
    var n: i32 = 3; // stdin/stdout/stderr always open
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    for (0..max_files) |idx| {
        if (file_handles[idx] != null) n += 1;
    }
    return n;
}

/// Sets the buffering mode/size of a stream. Buffering is a no-op here
/// (writes go straight to the fd); accept and return 0.
pub fn setvbuf(stream: ?*anyopaque, buffer: ?*anyopaque, mode: i32, size: usize) callconv(.c) i32 {
    _ = .{ stream, buffer, mode, size };
    return 0;
}

/// Closes all open streams (except the standard streams); returns the count.
/// A failed close drops that stream's buffered data: the slot is still
/// freed (the fd state is unknown after a failed close, so keeping it
/// would invite a double-close of a recycled fd), but the failure is
/// logged and the stream is not counted as closed, so the caller does
/// not mistake a partial close-all for a clean one.
pub fn fcloseall() callconv(.c) i32 {
    var closed: i32 = 0;
    var failed: i32 = 0;
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    for (0..max_files) |idx| {
        if (file_handles[idx]) |file| {
            const close_failed = !host_io.closeFileChecked(file);
            releaseSlot(idx);
            if (close_failed) failed += 1 else closed += 1;
        }
    }
    if (failed > 0) log.err("MSVCRT_IO: fcloseall: {d} stream(s) closed with errors, {d} closed cleanly", .{ failed, closed });
    return closed;
}

/// Points a stream at another file. Without a name only the mode changes,
/// which a standard stream alone supports.
/// Implementation status: Partially implemented (no standard stream on WASM)
pub fn freopen(filename_ptr: usize, mode_ptr: usize, f: ?*anyopaque) callconv(.c) ?*anyopaque {
    const resolved = getFileAndBufIndex(f) orelse return failOpen(9); // EBADF
    if (mode_ptr == 0) return failOpen(22); // EINVAL
    const mode = trace.c_span(mode_ptr);
    if (resolved.buf_idx < max_files) {
        // A failed close leaves the descriptor owned by neither this call nor
        // the stream table, so the reopen would leak it.
        if (fclose(f) != 0) return null;
        return fopen(filename_ptr, mode_ptr); // reuses the FILE just freed
    }
    // The guest and its children know a standard stream by its descriptor.
    const fd: i32 = @intCast(resolved.buf_idx - max_files);
    if (filename_ptr != 0) {
        const file = openForMode(trace.c_span(filename_ptr), mode) orelse return null;
        defer host_io.closeFile(file);
        if (@import("file.zig").dup2(@intCast(file.handle), fd) != 0) return null;
    }
    const buffer = &stream_read_bufs[resolved.buf_idx];
    buffer.clear();
    buffer.text = !hasMode(mode, 'b');
    flagsOf(f.?).* = streamFlags(mode);
    return f;
}

/// Reads data from a stream.
/// Implementation status: Partially implemented
pub fn fread(buffer: [*]u8, size: usize, count: usize, f: ?*anyopaque) callconv(.c) usize {
    if (getFileAndBufIndex(f)) |resolved| {
        const file = resolved.file;
        // size and count are guest u32s. On the x86 target usize is u32, so
        // fread(buf, 0x10000, 0x10000) would overflow the product.
        if (size != 0 and count > std.math.maxInt(usize) / size) {
            setStreamError(f, "read", error.Overflow);
            return 0;
        }
        const bytes_to_read = size * count;
        if (bytes_to_read == 0) return 0;
        // Drain any fgetc/fgets read-ahead first, or those bytes would be
        // skipped once the fd position has run past them.
        const sb = &stream_read_bufs[resolved.buf_idx];
        const avail = sb.len - sb.pos;
        const drained = @min(avail, bytes_to_read);
        if (drained > 0) {
            @memcpy(buffer[0..drained], sb.data[sb.pos..][0..drained]);
            sb.pos += drained;
        }
        const extra = if (drained < bytes_to_read)
            (host_io.readFromFile(file, buffer[drained..bytes_to_read]) catch |err| {
                // A failed read is not EOF: report it through _IOERR so the guest's
                // ferror() sees it. Returning 0 alone makes the guest stop reading
                // a stream that still has data.
                setStreamError(f, "read", err);
                return 0;
            })
        else
            0;
        const read_bytes = drained + extra;
        const ret_count = read_bytes / size;
        if (read_bytes < bytes_to_read) setStreamEof(f);
        trace.print("MSVCRT_IO: fread (size: {d}, count: {d}) -> returned {d}\n", .{ size, count, ret_count });
        if (read_bytes > 0 and read_bytes < 100) {
            trace.print("  Read bytes: {s} (ptr=0x{x})\n", .{ buffer[0..read_bytes], @intFromPtr(buffer) });
        }
        return ret_count;
    }
    trace.print("MSVCRT_IO: fread (size: {d}, count: {d}) -> failed (null file)\n", .{ size, count });
    return 0;
}

/// Writes data to a stream.
/// Implementation status: Partially implemented
pub fn fwrite(buffer: [*]const u8, size: usize, count: usize, f: ?*anyopaque) callconv(.c) usize {
    // Same checked product as fread: on the 32-bit guest target a wrapping
    // `size *% count` silently shrinks (or zeroes) the write, reporting a
    // short write for data the guest never under-counted.
    if (size != 0 and count > std.math.maxInt(usize) / size) {
        setStreamError(f, "write", error.Overflow);
        return 0;
    }
    const bytes_to_write = size * count;
    trace.print("MSVCRT_IO: fwrite (size: {d}, count: {d}, total: {d})\n", .{ size, count, bytes_to_write });
    // A size > 256MB is almost certainly a sign-extension bug in the guest, and
    // the allocation it implies would take the emulator down. Refusing it
    // silently would read as a short write, so the stream error indicator
    // records that the data never left the buffer.
    const max_write_bytes = 256 * 1024 * 1024;
    if (bytes_to_write > max_write_bytes or bytes_to_write == 0) {
        if (bytes_to_write > 0) {
            const preview = buffer[0..@min(256, bytes_to_write)];
            log.err("MSVCRT_IO: fwrite rejected {d} bytes (limit {d}), preview: {s}", .{ bytes_to_write, max_write_bytes, preview });
            setStreamError(f, "write", error.WriteRejected);
        }
        return 0;
    }
    if (getFile(f)) |file| {
        host_io.writeAllToFile(file, buffer[0..bytes_to_write]) catch |err| {
            // 0 items is the correct failure return, but without _IOERR the
            // guest cannot tell a full disk from a valid short write.
            setStreamError(f, "write", err);
            return 0;
        };
        return count;
    }
    return 0;
}

/// Moves the file pointer to a specified location.
/// Implementation status: Partially implemented
pub fn fseek(f: ?*anyopaque, offset: i32, origin: i32) callconv(.c) i32 {
    trace.print("MSVCRT_IO: fseek(offset={d}, origin={d})\n", .{ offset, origin });
    if (origin < 0 or origin > 2) return -1;
    if (getFileAndBufIndex(f)) |resolved| {
        const sb = &stream_read_bufs[resolved.buf_idx];
        // The descriptor is past the read-ahead the guest has not consumed.
        const unread: i64 = if (origin == 1) @intCast(sb.len - sb.pos) else 0;
        if (platform.lseek(resolved.file.handle, offset - unread, @intCast(origin)) < 0) {
            state.setErrno(22); // EINVAL
            return -1;
        }
        sb.clear();
        flagsOf(f.?).* &= ~FLAG_IOEOF;
        return 0;
    }
    return -1;
}

/// Repositions the file pointer to the beginning of a stream and clears its
/// error indicators. Equivalent to fseek(f, 0, SEEK_SET) plus clearing
/// _IOEOF/_IOERR. MSVC c1/c2 use this to re-read their intermediate files;
/// a no-op here left the file position past the written data, so re-reads
/// came back empty/truncated ("compiler limit: out of keys" in P2).
pub fn rewind(f: ?*anyopaque) callconv(.c) void {
    trace.print("MSVCRT_IO: rewind\n", .{});
    if (f == null) return;
    _ = fseek(f, 0, 0);
    // Clear the _IOEOF and _IOERR flags in the guest FILE struct.
    // f is a host pointer (translated by the thunk layer).
    flagsOf(f.?).* &= ~(FLAG_IOEOF | FLAG_IOERR);
}

/// Tests the error indicator on a stream. Returns nonzero when a host read or
/// write has failed, so the guest can tell a real I/O fault from a clean EOF.
/// Implementation status: Fully implemented
pub fn ferror(f: ?*anyopaque) callconv(.c) i32 {
    return @intFromBool(flagsOf(f orelse return 1).* & FLAG_IOERR != 0);
}

/// Tests the end-of-file indicator on a stream. Returns nonzero only for a
/// genuine end of file, never for a failed read.
/// Implementation status: Fully implemented
pub fn feof(f: ?*anyopaque) callconv(.c) i32 {
    return @intFromBool(flagsOf(f orelse return 1).* & FLAG_IOEOF != 0);
}

/// Gets the current position of a file pointer.
/// Implementation status: Partially implemented
pub fn ftell(f: ?*anyopaque) callconv(.c) i32 {
    if (getFileAndBufIndex(f)) |resolved| {
        const pos = platform.lseek(resolved.file.handle, 0, 1);
        if (pos < 0) return -1;
        // The fd sits past the read-ahead tail the guest has not consumed.
        const sb = &stream_read_bufs[resolved.buf_idx];
        const logical = pos - @as(i64, @intCast(sb.len - sb.pos));
        trace.print("MSVCRT_IO: ftell -> {d}\n", .{logical});
        // 32-bit ftell: past INT32_MAX the position is unrepresentable,
        // so fail (-1) instead of trapping/wrapping a >2GiB stream offset
        // into a small or negative value the guest would seek by.
        if (logical > std.math.maxInt(i32)) return -1;
        return @intCast(logical);
    }
    trace.print("MSVCRT_IO: ftell -> failed\n", .{});
    return -1;
}

/// Gets a string from a stream.
/// Implementation status: Partially implemented
pub fn fgets(buf_ptr: usize, max_count: i32, f: ?*anyopaque) callconv(.c) usize {
    if (buf_ptr == 0 or max_count <= 0) return 0;
    var source = StreamSource.open(f) orelse return 0;
    // buf_ptr is a guest VA (usize param — not auto-translated). Without
    // translation the line was written to the raw guest VA in linear
    // memory, leaving the guest's buffer empty — LINK's response-file
    // (@file) expansion then saw no arguments → LNK4001/LNK1561.
    const buf = @as([*]u8, @ptrFromInt(trace.addr(buf_ptr)));
    const limit = @as(usize, @intCast(max_count - 1));
    var len: usize = 0;
    while (true) {
        len += source.nextRun(buf[len..limit]);
        if (len == limit) break;
        const c = source.next() orelse {
            // At the end of the file, and after a read error even within a line.
            if (len == 0 or !source.buffer.eof) return 0;
            break;
        };
        buf[len] = c;
        len += 1;
        if (c == '\n') break;
    }
    buf[len] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT_IO: fgets -> '{s}'\n", .{buf[0..len]});
    return buf_ptr;
}

/// Gets a character from a stream.
/// Implementation status: Partially implemented
pub fn fgetc(f: ?*anyopaque) callconv(.c) i32 {
    // -1 also after a failed read, which ferror() tells from the end of file.
    var source = StreamSource.open(f) orelse return -1;
    const c = source.next() orelse return -1;
    trace.print("MSVCRT_IO: fgetc -> {x:0>2}\n", .{c});
    return c;
}

/// Gets a character from stdin.
/// Implementation status: Partially implemented
pub fn getchar() callconv(.c) i32 {
    return fgetc(standardStream(0));
}

/// Writes a character to a stream.
/// Implementation status: Partially implemented
pub fn fputc(c: i32, f: ?*anyopaque) callconv(.c) i32 {
    if (getFile(f)) |file| {
        var buf: [1]u8 = undefined;
        buf[0] = @intCast(c & 0xFF);
        host_io.writeAllToFile(file, &buf) catch |err| {
            // -1 is the documented failure return, but it is also what a
            // character 0xFF would report as a successful unsigned char, so
            // the stream error indicator is the only unambiguous signal.
            setStreamError(f, "write", err);
            return -1;
        };
        // Don't trace every single character to avoid spam, or maybe just trace it if needed
        return buf[0];
    }
    return -1;
}

/// Writes a character to stdout.
/// Implementation status: Partially implemented
pub fn putchar(c: i32) callconv(.c) i32 {
    return fputc(c, standardStream(1));
}

// Tests

const fmt_mod = @import("fmt.zig");

test "fclose recycles FILE structs across fopen cycles" {
    const saved_handles = file_handles;
    const saved_ptrs = file_ptrs;
    const saved_free_count = file_ptr_free_count;
    defer {
        file_handles = saved_handles;
        file_ptrs = saved_ptrs;
        file_ptr_free_count = saved_free_count;
    }
    file_handles = @as([max_files]?std.Io.File, @splat(null));
    file_ptrs = @as([max_files]usize, @splat(0));
    file_ptr_free_count = 0;

    // A real file in a tmp dir rather than a host device node, so the test
    // needs no particular platform.
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const file_name = "fopen_cycle.txt";
    var path_buf: [std.fs.max_path_bytes + std.fs.max_path_bytes]u8 = undefined;
    try tmp_dir.dir.writeFile(runtime.io(), .{ .sub_path = file_name, .data = "x" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(runtime.io(), &dir_buf);
    const name_buf = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir_buf[0..dir_len], file_name }, 0);
    var mode_buf: [4]u8 = undefined;
    @memcpy(mode_buf[0..2], "r\x00");

    const f1 = fopen(@intFromPtr(name_buf.ptr), @intFromPtr(&mode_buf));
    try std.testing.expect(f1 != null);
    const p1 = @intFromPtr(f1.?);

    try std.testing.expectEqual(@as(i32, 0), fclose(f1));
    try std.testing.expectEqual(@as(usize, 0), file_ptrs[0]);

    // The second open must reuse the recycled struct instead of allocating.
    const f2 = fopen(@intFromPtr(name_buf.ptr), @intFromPtr(&mode_buf));
    try std.testing.expect(f2 != null);
    try std.testing.expectEqual(p1, @intFromPtr(f2.?));
    _ = fclose(f2);
}

test "fgetc/fgets read-ahead stays coherent with fread, ftell and fseek" {
    const saved_handles = file_handles;
    const saved_ptrs = file_ptrs;
    const saved_free_count = file_ptr_free_count;
    defer {
        file_handles = saved_handles;
        file_ptrs = saved_ptrs;
        file_ptr_free_count = saved_free_count;
    }
    file_handles = @as([max_files]?std.Io.File, @splat(null));
    file_ptrs = @as([max_files]usize, @splat(0));
    file_ptr_free_count = 0;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const file_name = "read_ahead.txt";
    try tmp_dir.dir.writeFile(runtime.io(), .{ .sub_path = file_name, .data = "ab\ncdef\ngh" });
    var path_buf: [std.fs.max_path_bytes + std.fs.max_path_bytes]u8 = undefined;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(runtime.io(), &dir_buf);
    const name_buf = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir_buf[0..dir_len], file_name }, 0);
    var mode_buf: [4]u8 = undefined;
    @memcpy(mode_buf[0..2], "r\x00");

    const f = fopen(@intFromPtr(name_buf.ptr), @intFromPtr(&mode_buf)) orelse return error.TestUnexpectedResult;
    defer _ = fclose(f);

    try std.testing.expectEqual(@as(i32, 'a'), fgetc(f));
    var line_buf: [16]u8 = undefined;
    try std.testing.expectEqual(@intFromPtr(&line_buf), fgets(@intFromPtr(&line_buf), @intCast(line_buf.len), f));
    try std.testing.expectEqualStrings("b\n", line_buf[0..2]);
    try std.testing.expectEqual(@as(i32, 3), ftell(f));
    var chunk: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), fread(&chunk, chunk.len, 1, f));
    try std.testing.expectEqualStrings("cde", &chunk);
    try std.testing.expectEqual(@as(i32, 6), ftell(f));
    try std.testing.expectEqual(@as(i32, 0), fseek(f, 1, 0));
    try std.testing.expectEqual(@as(i32, 'b'), fgetc(f));
    try std.testing.expectEqual(@as(i32, 0), fseek(f, 0, 2));
    try std.testing.expectEqual(@as(i32, -1), fgetc(f));
    // feof/ferror return exactly 1 when set (see their @intFromBool), not
    // merely "non-zero": a regression returning e.g. the raw flag bits
    // (0x20 for EOF) still satisfies != 0 yet breaks the guest's == checks.
    try std.testing.expectEqual(@as(i32, 1), feof(f));
    try std.testing.expectEqual(@as(i32, 0), ferror(f));
}

test "fwrite rejects a wrapping size*count instead of writing the wrapped length" {
    // On the 32-bit guest target usize is u32: 0x10000 * 0x10000 wraps to 0
    // under `*%`, which read as a clean zero-length write with no error.
    // The reject must also set _IOERR so ferror() reports it.
    const saved_handles = file_handles;
    const saved_ptrs = file_ptrs;
    const saved_free_count = file_ptr_free_count;
    defer {
        file_handles = saved_handles;
        file_ptrs = saved_ptrs;
        file_ptr_free_count = saved_free_count;
    }
    file_handles = @as([max_files]?std.Io.File, @splat(null));
    file_ptrs = @as([max_files]usize, @splat(0));
    file_ptr_free_count = 0;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const file_name = "fwrite_overflow.txt";
    try tmp_dir.dir.writeFile(runtime.io(), .{ .sub_path = file_name, .data = "" });
    var path_buf: [std.fs.max_path_bytes + std.fs.max_path_bytes]u8 = undefined;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(runtime.io(), &dir_buf);
    const name_buf = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir_buf[0..dir_len], file_name }, 0);
    var mode_buf: [4]u8 = undefined;
    @memcpy(mode_buf[0..2], "a\x00");

    const f = fopen(@intFromPtr(name_buf.ptr), @intFromPtr(&mode_buf)) orelse return error.TestUnexpectedResult;
    defer _ = fclose(f);

    const data = [_]u8{'x'};
    // Only overflows where usize is 32-bit (the guest target); on a 64-bit
    // host the product fits and the 256MB cap rejects it the same way.
    try std.testing.expectEqual(@as(usize, 0), fwrite(&data, 0x10000, 0x10000, f));
    try std.testing.expectEqual(@as(i32, 1), ferror(f));
    try std.testing.expectEqual(@as(i32, 0), feof(f));
    // Null-stream guards return the error value, not the flag: pin them so
    // feof(null)/ferror(null) cannot drift to 0 (a guest would read a bad
    // stream as clean).
    try std.testing.expectEqual(@as(i32, 1), feof(null));
    try std.testing.expectEqual(@as(i32, 1), ferror(null));
}

test "fopen x mode refuses a rerun and preserves the first file" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const file_name = "only_once.txt";
    try tmp_dir.dir.writeFile(runtime.io(), .{ .sub_path = file_name, .data = "first" });
    var path_buf: [std.fs.max_path_bytes + std.fs.max_path_bytes]u8 = undefined;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(runtime.io(), &dir_buf);
    const name_buf = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir_buf[0..dir_len], file_name }, 0);
    var mode_buf: [4]u8 = undefined;
    @memcpy(mode_buf[0..2], "x\x00");
    try std.testing.expect(fopen(@intFromPtr(name_buf.ptr), @intFromPtr(&mode_buf)) == null);
    const got = try tmp_dir.dir.readFileAlloc(runtime.io(), file_name, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("first", got);
    // A missing name still creates exclusively.
    const fresh_name = "fresh_once.txt";
    var path2: [std.fs.max_path_bytes + std.fs.max_path_bytes]u8 = undefined;
    const name2 = try std.mem.printSentinel(&path2, "{s}/{s}", .{ dir_buf[0..dir_len], fresh_name }, 0);
    const f2 = fopen(@intFromPtr(name2.ptr), @intFromPtr(&mode_buf)) orelse return error.TestUnexpectedResult;
    defer _ = fclose(f2);
}

test "_setmode records the mode, returns the previous, and rejects bad input" {
    // fd 1 (stdout) always exists; its default mode is text.
    try std.testing.expectEqual(@as(i32, O_TEXT), setmode(1, O_BINARY));
    try std.testing.expectEqual(@as(i32, O_BINARY), setmode(1, O_TEXT | O_NOINHERIT));
    try std.testing.expectEqual(@as(i32, O_TEXT | O_NOINHERIT), setmode(1, O_TEXT));

    // Bad fd: -1/EBADF, and the stored mode is unchanged.
    try std.testing.expectEqual(@as(i32, -1), setmode(-1, O_BINARY));
    try std.testing.expectEqual(@as(i32, 9), state.getErrno());
    try std.testing.expectEqual(@as(i32, -1), setmode(9999, O_BINARY));
    try std.testing.expectEqual(@as(i32, 9), state.getErrno());

    // Both/neither mode bits, and unknown bits: -1/EINVAL, mode unchanged.
    try std.testing.expectEqual(@as(i32, -1), setmode(1, O_TEXT | O_BINARY));
    try std.testing.expectEqual(@as(i32, 22), state.getErrno());
    try std.testing.expectEqual(@as(i32, -1), setmode(1, 0));
    try std.testing.expectEqual(@as(i32, 22), state.getErrno());
    try std.testing.expectEqual(@as(i32, -1), setmode(1, O_BINARY | 0x0001));
    try std.testing.expectEqual(@as(i32, 22), state.getErrno());
    try std.testing.expectEqual(@as(i32, O_TEXT), setmode(1, O_BINARY));
}

/// Points fd `fd` at `file` until `restore`.
const RedirectedFd = struct {
    fd: i32,
    saved: i32,

    fn init(fd: i32, file: std.Io.File) RedirectedFd {
        const saved: i32 = @intCast(std.os.linux.dup(fd));
        _ = std.os.linux.dup2(file.handle, fd);
        return .{ .fd = fd, .saved = saved };
    }

    fn restore(self: RedirectedFd) void {
        _ = std.os.linux.dup2(self.saved, self.fd);
        _ = std.os.linux.close(self.saved);
    }
};

test "standard streams resolve through the _iob the guest sees" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const copy = &state.liveGlobals().iob;
    const saved = .{ copy.*, stream_read_bufs[max_files] };
    defer copy.*, stream_read_bufs[max_files] = saved;
    stream_read_bufs[max_files].clear();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "std", .{ .read = true });
    defer file.close(std.testing.io);

    // vfprintf(stderr) must reach fd 2, not fall back to stdout.
    const args = [_]u32{7};
    {
        const err_fd = RedirectedFd.init(2, file);
        defer err_fd.restore();
        try std.testing.expectEqual(@as(i32, 2), fmt_mod.vfprintf(@ptrCast(&copy[2]), "%d\n", &args));
        const wide_format = std.unicode.utf8ToUtf16LeStringLiteral("\u{20ac}%d");
        const wide_args = [_]u32{8};
        try std.testing.expectEqual(@as(i32, 2), fmt_mod.fwprintf(@ptrCast(&copy[2]), wide_format, if (platform.is_x86) @as(u32, 8) else @intFromPtr(&wide_args)));
    }
    var text: [8]u8 = undefined;
    const n = try host_io.readPositional(file, &text, 0);
    try std.testing.expectEqualStrings("7\n\x808", text[0..n]);

    _ = std.os.linux.lseek(file.handle, 0, 0);
    const in_fd = RedirectedFd.init(0, file);
    defer in_fd.restore();
    for ("7\n\x808") |c| try std.testing.expectEqual(@as(i32, c), getchar());
    try std.testing.expectEqual(@as(i32, -1), getchar());
    // The end-of-file indicator lands in the FILE the guest tests.
    try std.testing.expect(feof(@ptrCast(&copy[0])) != 0);
}

test "printf to a stream writes output longer than its buffer" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "long", .{ .read = true });
    defer file.close(std.testing.io);
    const text = try std.testing.allocator.alloc(u8, 10001);
    defer std.testing.allocator.free(text);
    for ([_]usize{ 4095, 4096, 10000 }) |len| {
        const args = [_]u32{ @intCast(len), 7 };
        @memset(text[0..len], 'l');
        text[len] = 0;
        const line = text[0..len :0];
        const wide_format = std.unicode.utf8ToUtf16LeStringLiteral("%*d");
        {
            const out_fd = RedirectedFd.init(1, file);
            defer out_fd.restore();
            const stdout = standardStream(1);
            const returned = [_]i32{
                fmt_mod.vprintf("%*d", &args),
                fmt_mod.vfprintf(stdout, "%*d", &args),
                if (comptime platform.is_x86) fmt_mod.printf("%*d", args[0], args[1]) else fmt_mod.printf("%*d", @intFromPtr(&args)),
                if (comptime platform.is_x86) fmt_mod.fprintf(stdout, "%*d", args[0], args[1]) else fmt_mod.fprintf(stdout, "%*d", @intFromPtr(&args)),
                if (comptime platform.is_x86) fmt_mod.fwprintf(stdout, wide_format, args[0], args[1]) else fmt_mod.fwprintf(stdout, wide_format, @intFromPtr(&args)),
            };
            for (returned) |length| try std.testing.expectEqual(@as(i32, @intCast(len)), length);
            try std.testing.expectEqual(0, fmt_mod.fputs(line, stdout));
            try std.testing.expectEqual(0, fmt_mod.puts(line));
        }
        try std.testing.expectEqual(7 * len + 1, (try file.stat(std.testing.io)).size);
        for (0..5) |i| {
            try std.testing.expectEqual(len, try host_io.readPositional(file, text[0..len], i * len));
            try std.testing.expect(std.mem.allEqual(u8, text[0 .. len - 1], ' ') and text[len - 1] == '7');
        }
        try std.testing.expectEqual(len + 1, try host_io.readPositional(file, text[0 .. len + 1], 6 * len));
        try std.testing.expect(std.mem.allEqual(u8, text[0..len], 'l') and text[len] == '\n');
        _ = std.os.linux.ftruncate(file.handle, 0);
        _ = std.os.linux.lseek(file.handle, 0, 0);
    }
}

test "fgets keeps a carriage return no line feed follows" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const saved_buf = stream_read_bufs[max_files];
    defer stream_read_bufs[max_files] = saved_buf;
    stream_read_bufs[max_files].clear();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "cr", .{ .read = true });
    defer file.close(std.testing.io);
    try host_io.writeAllToFile(file, "a\r\nb\rc\n\r");
    _ = std.os.linux.lseek(file.handle, 0, 0);
    const in_fd = RedirectedFd.init(0, file);
    defer in_fd.restore();

    const stdin = standardStream(0);
    var line: [16]u8 = undefined;
    for ([_][]const u8{ "a\n", "b\rc\n", "\r" }) |want| {
        try std.testing.expectEqual(@intFromPtr(&line), fgets(@intFromPtr(&line), line.len, stdin));
        try std.testing.expectEqualStrings(want, std.mem.sliceTo(&line, 0));
    }
    try std.testing.expectEqual(@as(usize, 0), fgets(@intFromPtr(&line), line.len, stdin));
}

test "_setmode accepts any open descriptor and no closed one" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "mode", .{});
    // As _open returns it: no FILE names this descriptor.
    const fd: i32 = @intCast(file.handle);
    _ = setmode(fd, O_TEXT);
    try std.testing.expectEqual(@as(i32, O_TEXT), setmode(fd, O_BINARY));
    try std.testing.expectEqual(@as(i32, O_BINARY), setmode(fd, O_TEXT));
    file.close(std.testing.io);
    try std.testing.expectEqual(@as(i32, -1), setmode(fd, O_BINARY));
    try std.testing.expectEqual(@as(i32, 9), state.getErrno());
}

test "fscanf and ungetc leave unread characters for the next read" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const copy = &state.liveGlobals().iob;
    const saved = .{ copy.*, stream_read_bufs[max_files] };
    defer copy.*, stream_read_bufs[max_files] = saved;
    const buffer = &stream_read_bufs[max_files];
    buffer.clear();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "in", .{ .read = true });
    defer file.close(std.testing.io);
    // The fields straddle the end of the first 4 KiB fill.
    const pad: [4090]u8 = @splat(' ');
    try host_io.writeAllToFile(file, pad ++ "12345678 12x\r\nrest\r\n");
    _ = std.os.linux.lseek(file.handle, 0, 0);
    const in_fd = RedirectedFd.init(0, file);
    defer in_fd.restore();

    const stdin: *anyopaque = @ptrCast(&copy[0]);
    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    const args = [_]u32{ base, base + 4, base + 8 };
    const out: [*]const u32 = @ptrCast(@alignCast(page.ptr));
    try std.testing.expectEqual(2, fmt_mod.stdio_common_vfscanf(0, stdin, "%d%d%n", 0, &args));
    try std.testing.expectEqualSlices(u32, &.{ 12345678, 12, 4090 + 11 }, out[0..3]);
    try std.testing.expectEqual('x', fgetc(stdin));
    try std.testing.expectEqual('y', ungetc('y', stdin));
    // The CR of a line end is not part of the line.
    try std.testing.expectEqual(2, fmt_mod.stdio_common_vfscanf(0, stdin, "%[^\n]%*c%s", 0, &args));
    try std.testing.expectEqualStrings("y\x00", page[0..2]);
    try std.testing.expectEqualStrings("rest\x00", page[4..9]);
    try std.testing.expectEqual(0, feof(stdin));
    try std.testing.expectEqual(-1, fmt_mod.stdio_common_vfscanf(0, stdin, "%d", 0, &args));
    try std.testing.expect(feof(stdin) != 0);
    // At the end of the file as well.
    try std.testing.expectEqual('z', ungetc('z', stdin));
    try std.testing.expectEqual(0, feof(stdin));
    try std.testing.expectEqual('z', fgetc(stdin));
    try std.testing.expectEqual(-1, ungetc(-1, stdin));
}

test "fseek from the current position counts from what the guest has read" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "a\r\nbcdef" });
    var host: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &host);
    _ = try std.mem.printSentinel(host[len..], "/f", .{}, 0);
    const name = @intFromPtr(&host);

    const binary = fopen(name, @intFromPtr("rb")).?;
    defer _ = fclose(binary);
    for ("a\r\nb") |c| try std.testing.expectEqual(@as(i32, c), fgetc(binary));
    try std.testing.expectEqual(0, fseek(binary, 1, 1));
    try std.testing.expectEqual(5, ftell(binary));
    try std.testing.expectEqual('d', fgetc(binary));
    try std.testing.expectEqual(0, fseek(binary, -2, 1));
    try std.testing.expectEqual('c', fgetc(binary));
    while (fgetc(binary) != -1) {}
    try std.testing.expect(feof(binary) != 0);
    try std.testing.expectEqual(0, fseek(binary, 0, 0));
    try std.testing.expectEqual(0, feof(binary));
    var line: [8]u8 = undefined;
    _ = fgets(@intFromPtr(&line), line.len, binary);
    try std.testing.expectEqualStrings("a\r\n", std.mem.sliceTo(&line, 0));

    const text = fopen(name, @intFromPtr("r")).?;
    defer _ = fclose(text);
    for ("a\nb") |c| try std.testing.expectEqual(@as(i32, c), fgetc(text));

    // A failure names its cause.
    try std.testing.expectEqual(null, fopen(@intFromPtr("no-such-file"), @intFromPtr("r")));
    try std.testing.expectEqual(2, state.getErrno());
    try std.testing.expectEqual(null, fopen(name, @intFromPtr("wx")));
    try std.testing.expectEqual(17, state.getErrno());
}

test "freopen redirects a standard stream in place" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const console = try tmp.dir.createFile(std.testing.io, "console", .{});
    defer console.close(std.testing.io);
    const out_fd = RedirectedFd.init(1, console);
    defer out_fd.restore();
    var host: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &host);
    _ = try std.mem.printSentinel(host[len..], "/log", .{}, 0);
    const stdout = standardStream(1).?;
    const saved = flagsOf(stdout).*;
    defer flagsOf(stdout).* = saved;
    try std.testing.expectEqual(stdout, freopen(@intFromPtr(&host), @intFromPtr("w"), stdout));
    try std.testing.expectEqual('x', putchar('x'));
    var text: [4]u8 = undefined;
    try std.testing.expectEqualStrings("x", try tmp.dir.readFile(std.testing.io, "log", &text));
}

/// msvcrt's inline `putc`: it stores the character itself while `_cnt` counts
/// room (-2 here), and calls the export otherwise.
fn inlinePutc(c: i32, stream: *align(1) FILE, flsbuf: *const @TypeOf(fputc)) i32 {
    stream.cnt -= 1;
    return if (stream.cnt >= 0) -2 else flsbuf(c, stream);
}

/// The matching `getc`.
fn inlineGetc(stream: *align(1) FILE, filbuf: *const @TypeOf(fgetc)) i32 {
    stream.cnt -= 1;
    return if (stream.cnt >= 0) -2 else filbuf(stream);
}

test "the inline putc and getc macros keep their order among printf and _write" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const iob = &state.liveGlobals().iob;
    const saved = .{ iob.*, stream_read_bufs[max_files] };
    defer iob.*, stream_read_bufs[max_files] = saved;
    iob.* = (state.Globals{}).iob;
    stream_read_bufs[max_files].clear();
    // The macros reach the CRT through these exports alone.
    var environment: @import("../../loader/env.zig").Environment = .init(std.testing.allocator);
    defer environment.deinit();
    try @import("../msvcrt.zig").register(&environment);
    for ([_][2][]const u8{ .{ "_flsbuf", "fputc" }, .{ "_filbuf", "fgetc" } }) |names| {
        try std.testing.expectEqual(environment.resolveExport("msvcrt.dll", names[1]).?.addr, environment.resolveExport("msvcrt.dll", names[0]).?.addr);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "mixed", .{ .read = true });
    defer file.close(std.testing.io);
    {
        const out_fd = RedirectedFd.init(1, file);
        defer out_fd.restore();
        const args = [_]u32{2};
        for (0..2) |_| {
            try std.testing.expectEqual('1', inlinePutc('1', &iob[1], fputc));
            try std.testing.expectEqual(1, fmt_mod.vprintf("%d", &args));
            try std.testing.expectEqual(1, @import("file.zig").write(1, @intFromPtr("3"), 1));
        }
        try std.testing.expectEqual('\n', inlinePutc('\n', &iob[1], fputc));
    }
    _ = std.os.linux.lseek(file.handle, 0, 0);
    const in_fd = RedirectedFd.init(0, file);
    defer in_fd.restore();
    for ("123123\n") |c| try std.testing.expectEqual(c, inlineGetc(&iob[0], fgetc));
    try std.testing.expectEqual(-1, inlineGetc(&iob[0], fgetc));
}

test "_fdopen reads from where its descriptor stands and refuses a closed one" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "abc" });
    const file = try tmp.dir.openFile(std.testing.io, "f", .{});
    const fd: i32 = @intCast(file.handle);
    var skipped: [1]u8 = undefined;
    _ = try file.readStreaming(std.testing.io, &.{&skipped});
    const stream = fdopen(fd, @intFromPtr("rb")).?;
    try std.testing.expectEqual('b', fgetc(stream));
    // The stream owns the descriptor.
    try std.testing.expectEqual(0, fclose(stream));
    try std.testing.expectEqual(null, fdopen(fd, @intFromPtr("r")));
    try std.testing.expectEqual(9, state.getErrno());
    try std.testing.expectEqual(null, fdopen(0, 0));
    try std.testing.expectEqual(22, state.getErrno());
}
