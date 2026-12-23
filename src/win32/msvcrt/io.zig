//! MSVCRT stream-based I/O implementation.
//!
//! This module implements the C standard library's FILE* stream functions and
//! the underlying MSVC CRT internal file descriptor table structures required
//! for formatted I/O and low-level descriptor validation.

const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const platform_mod = @import("../../platform.zig");
const ansi = @import("../../ansi.zig");
const state = @import("state.zig");
const host_io = @import("../host_io.zig");

/// MSVCRT FILE._flag bits for stream error indicators. The guest reads these
/// through ferror/feof, so a host read or write failure has to set _IOERR
/// rather than look like a clean end of file.
const FLAG_IOEOF: i32 = 0x0010;
const FLAG_IOERR: i32 = 0x0020;

/// Sets an error indicator on a guest FILE and reports the failure to the log.
pub fn setStreamError(f: ?*anyopaque, comptime op: []const u8, err: anyerror) void {
    if (f) |ptr| {
        const ms_file = @as(*MSVCRT_FILE, @ptrCast(@alignCast(ptr)));
        ms_file._flag |= FLAG_IOERR;
    }
    log.err("MSVCRT_IO: {s} failed, stream error indicator set: {t}", .{ op, err });
}

/// Sets the end-of-file indicator on a guest FILE.
fn setStreamEof(f: ?*anyopaque) void {
    const ms_file = @as(*MSVCRT_FILE, @ptrCast(@alignCast(f orelse return)));
    ms_file._flag |= FLAG_IOEOF;
}

/// MSVC CRT FILE structure (32-bit).
pub const MSVCRT_FILE = extern struct {
    _ptr: u32,
    _cnt: i32,
    _base: u32,
    _flag: i32,
    _file: i32,
    _charbuf: i32,
    _bufsiz: i32,
    _tmpfname: u32,
};

comptime {
    std.debug.assert(@sizeOf(MSVCRT_FILE) == 32);
}

/// Standard I/O stream table (stdin, stdout, stderr).
pub var msvcrt_iob: [3]MSVCRT_FILE = [_]MSVCRT_FILE{
    // stdin:  _IOREAD, bufsiz=512
    MSVCRT_FILE{ ._ptr = 0, ._cnt = 0, ._base = 0, ._flag = 0x0001, ._file = 0, ._charbuf = 0, ._bufsiz = 512, ._tmpfname = 0 },
    // stdout: _IOWRT, bufsiz=512
    MSVCRT_FILE{ ._ptr = 0, ._cnt = 0, ._base = 0, ._flag = 0x0002, ._file = 1, ._charbuf = 0, ._bufsiz = 512, ._tmpfname = 0 },
    // stderr: _IOWRT | _IONBF, bufsiz=2 (unbuffered, per MSVC CRT convention)
    MSVCRT_FILE{ ._ptr = 0, ._cnt = 0, ._base = 0, ._flag = 0x0006, ._file = 2, ._charbuf = 0, ._bufsiz = 2, ._tmpfname = 0 },
};

/// On WASM, _iob is allocated in guest memory at this virtual address.
pub var iob_guest_addr: usize = 0;

/// Guards lazy publication of `iob_guest_addr` (and `pioinfo_guest_addr`):
/// two threads racing first use both alloc'd a copy at different address,
/// guest observed torn _iob pointers. Lock order: this lock held only
/// while doing raw_alloc + copy; never held together with
/// `file_table_mutex` (get_iob_guest_addr callers never hold it, and the
/// lazy getters acquire it standalone).
var iob_init_mutex: runtime.Mutex = .{};

pub fn get_iob_guest_addr() usize {
    if (@atomicLoad(usize, &iob_guest_addr, .acquire) != 0) return iob_guest_addr;
    iob_init_mutex.lock();
    defer iob_init_mutex.unlock();
    if (iob_guest_addr == 0) {
        if (comptime platform_mod.is_native) {
            const shared = @import("../shared.zig");
            if (shared.raw_alloc(@sizeOf([3]MSVCRT_FILE))) |addr_ptr| {
                const ptr = @as(*[3]MSVCRT_FILE, @ptrCast(@alignCast(addr_ptr)));
                ptr.* = msvcrt_iob;
                @atomicStore(usize, &iob_guest_addr, @intFromPtr(addr_ptr), .release);
            }
        } else if (comptime platform_mod.is_x86_64) {
            const compat = @import("../../x86/compat_thunks.zig");
            if (compat.allocData(@ptrCast(&msvcrt_iob), @sizeOf([3]MSVCRT_FILE))) |addr32| {
                @atomicStore(usize, &iob_guest_addr, addr32, .release);
            }
        }
    }
    return if (iob_guest_addr != 0) iob_guest_addr else @intFromPtr(&msvcrt_iob);
}

const IOINFO_SIZE = 8; // sizeof(ioinfo) on x86
const IOINFO_TABLE_SIZE = 32; // entries per __pioinfo slot

// _osfile flag bits
const FOPEN: u8 = 0x01;
const FTEXT: u8 = 0x80;
const FDEV: u8 = 0x40;

/// Pre-initialized ioinfo table for fd 0-31.
/// Layout: [osfhnd: i32, osfile: u8, pipech: u8, pad: u16] × 32
pub var ioinfo_table0: [IOINFO_TABLE_SIZE * IOINFO_SIZE]u8 = init_ioinfo: {
    var buf: [IOINFO_TABLE_SIZE * IOINFO_SIZE]u8 = @as([(IOINFO_TABLE_SIZE * IOINFO_SIZE)]u8, @splat(0));
    // fd 0 (stdin):  osfhnd=0, osfile=FOPEN|FTEXT|FDEV
    buf[4] = FOPEN | FTEXT | FDEV; // osfile
    // fd 1 (stdout): osfhnd=1, osfile=FOPEN|FTEXT|FDEV
    buf[8] = 1; // osfhnd = 1
    buf[12] = FOPEN | FTEXT | FDEV; // osfile
    // fd 2 (stderr): osfhnd=2, osfile=FOPEN|FTEXT|FDEV
    buf[16] = 2; // osfhnd = 2
    buf[20] = FOPEN | FTEXT | FDEV; // osfile
    break :init_ioinfo buf;
};

/// __pioinfo: array of 64 pointers to ioinfo tables.
pub var pioinfo: [64]usize = @as([64]usize, @splat(0));
pub var pioinfo_guest_addr: usize = 0;

pub fn get_pioinfo_guest_addr() usize {
    if (@atomicLoad(usize, &pioinfo_guest_addr, .acquire) != 0) return pioinfo_guest_addr;
    iob_init_mutex.lock();
    defer iob_init_mutex.unlock();
    if (pioinfo_guest_addr == 0) {
        if (comptime platform_mod.is_native) {
            const shared = @import("../shared.zig");
            if (shared.raw_alloc(@sizeOf([64]usize))) |addr_ptr| {
                if (pioinfo[0] == 0) initPioinfo();
                if (shared.raw_alloc(@sizeOf(@TypeOf(ioinfo_table0)))) |table0_ptr| {
                    const table0_addr = @intFromPtr(table0_ptr);
                    const t0_ptr = @as(*@TypeOf(ioinfo_table0), @ptrCast(@alignCast(table0_ptr)));
                    t0_ptr.* = ioinfo_table0;

                    const ptr = @as(*[64]usize, @ptrCast(@alignCast(addr_ptr)));
                    ptr.* = @as([64]usize, @splat(0));
                    ptr[0] = table0_addr;
                }
                @atomicStore(usize, &pioinfo_guest_addr, @intFromPtr(addr_ptr), .release);
            }
        }
    }
    return if (pioinfo_guest_addr != 0) pioinfo_guest_addr else @intFromPtr(&pioinfo);
}

/// Initialize __pioinfo[0] to point to ioinfo_table0.
/// Implementation status: Partially implemented
pub fn initPioinfo() void {
    pioinfo[0] = @intFromPtr(&ioinfo_table0);
}

/// MSVCRT _nhandle. The handle table below holds only max_files entries, so
/// this over-reports: a guest that sizes its fd array from it works, but can
/// never reach EMFILE here.
pub var nhandle: i32 = 256;

const max_files = 64;
var file_handles: [max_files]?std.Io.File = @as([max_files]?std.Io.File, @splat(null));
var file_ptrs: [max_files]usize = @as([max_files]usize, @splat(0));

/// Recycled FILE structs. raw_alloc never frees, and a guest that
/// fopen/fclose-cycles (logs, temp files, response files) would otherwise
/// grow the heap by @sizeOf(MSVCRT_FILE) per cycle forever. fopen pops from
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

    /// Drops the read-ahead. The bytes stay: only the cursor makes them valid.
    fn clear(self: *StreamReadBuf) void {
        self.len = 0;
        self.pos = 0;
        self.eof = false;
    }
};
var stream_read_bufs: [max_files + 3]StreamReadBuf = @as([max_files + 3]StreamReadBuf, @splat(.{}));

/// Next byte from a stream's read-ahead buffer, refilling with one read
/// when empty. Null is EOF (sticky until the buffer is cleared).
fn streamGetByte(idx: usize, file: std.Io.File) error{ReadFailed}!?u8 {
    const sb = &stream_read_bufs[idx];
    if (sb.pos >= sb.len) {
        if (sb.eof) return null;
        const n = host_io.readFromFile(file, &sb.data) catch return error.ReadFailed;
        sb.len = n;
        sb.pos = 0;
        if (n == 0) {
            sb.eof = true;
            return null;
        }
    }
    const c = sb.data[sb.pos];
    sb.pos += 1;
    return c;
}

/// A stream as the scanf family reads it: characters its last field did not
/// take stay in the read-ahead buffer for the next read of any kind.
pub const StreamSource = struct {
    stream: ?*anyopaque,
    file: std.Io.File,
    buffer: *StreamReadBuf,
    taken: usize = 0,

    pub fn open(f: ?*anyopaque) ?StreamSource {
        const resolved = getFileAndBufIndex(f) orelse return null;
        return .{ .stream = f, .file = resolved.file, .buffer = &stream_read_bufs[resolved.buf_idx] };
    }

    /// The byte `ahead` places past the next one. Null at the end of the
    /// stream or after a failed read, either of which sets its indicator, and
    /// past what the buffer holds.
    pub fn at(self: *StreamSource, ahead: usize) ?u8 {
        const c = self.peek(ahead) orelse return null;
        // Text mode reads CR LF as LF, as fgets does.
        if (c == '\r' and ahead == 0 and self.peek(1) == '\n') {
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
            if (sb.eof) {
                setStreamEof(self.stream);
                return null;
            }
        }
        return sb.data[sb.pos + ahead];
    }

    pub fn skip(self: *StreamSource, count: usize) void {
        self.buffer.pos += count;
        self.taken += count;
    }
};

/// The guest's stdin, as a host pointer.
pub fn stdinStream() ?*anyopaque {
    return @ptrFromInt(iobAddr());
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
    @as(*MSVCRT_FILE, @ptrCast(@alignCast(f.?)))._flag &= ~FLAG_IOEOF;
    return byte;
}

fn takeFileSlotPtr() usize {
    if (file_ptr_free_count > 0) {
        file_ptr_free_count -= 1;
        return file_ptr_free_list[file_ptr_free_count];
    }
    const ptr_opaque = @import("../shared.zig").raw_alloc(@sizeOf(MSVCRT_FILE)) orelse return 0;
    return @intFromPtr(ptr_opaque);
}

fn recycleFileSlotPtr(ptr: usize) void {
    if (ptr == 0 or file_ptr_free_count >= file_ptr_free_list.len) return;
    file_ptr_free_list[file_ptr_free_count] = ptr;
    file_ptr_free_count += 1;
}

/// Host address of the `_iob` array the guest sees: its guest-heap copy once
/// published, the host table before that.
fn iobAddr() usize {
    return if (iob_guest_addr != 0) trace.addr(iob_guest_addr) else @intFromPtr(&msvcrt_iob);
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
    const iob_start = iobAddr();
    if (ptr_val >= iob_start and ptr_val < iob_start + @sizeOf(@TypeOf(msvcrt_iob))) {
        // _iob index is the descriptor: 0 stdin, 1 stdout, 2 stderr.
        const std_idx = (ptr_val - iob_start) / @sizeOf(MSVCRT_FILE);
        return .{ .file = host_io.fileFromFd(@intCast(std_idx)), .buf_idx = max_files + std_idx };
    }
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    for (0..max_files) |idx| {
        if (file_ptrs[idx] == ptr_val) {
            if (file_handles[idx]) |file| return .{ .file = file, .buf_idx = idx };
        }
    }
    return null;
}

/// Map MSVCRT_FILE pointers to Zig File handles.
/// Implementation status: Partially implemented
pub fn getFile(ptr: ?*anyopaque) ?std.Io.File {
    const resolved = getFileAndBufIndex(ptr) orelse return null;
    return resolved.file;
}

/// Finds a free slot index. The caller claims it under `file_table_mutex`
/// before the next thread can scan: returning an index is not a claim.
fn allocateFileSlot() ?usize {
    for (0..max_files) |i| {
        if (file_handles[i] == null) {
            return i;
        }
    }
    return null;
}

/// Retrieves the base address of the standard I/O stream table.
/// Implementation status: Partially implemented
pub fn p_iob() callconv(.c) usize {
    // On WASM, return the guest VA so the x86 interpreter can correctly
    // access the FILE structs through its guest memory translation.
    // On native, return the host address (interpreter uses native_linear mode).
    if (iob_guest_addr != 0) return iob_guest_addr;
    return @intFromPtr(&msvcrt_iob);
}

/// Initialize guest-memory _iob with pre-allocated stdout/stderr buffers.
/// Implementation status: Partially implemented
pub fn initGuestIob(gmem: anytype, combined_buf: []u8, base_addr: u32, guest_va: u32) void {
    iob_guest_addr = guest_va;
    const iob_offset = guest_va - base_addr;

    // MSVC6 CRT BUFSIZ
    const BUFSIZ: u32 = 4096;
    const stdout_buf_va = gmem.guestAlloc(BUFSIZ);
    const stderr_buf_va = gmem.guestAlloc(BUFSIZ);

    // _iob[1] = stdout: buffered write
    if (stdout_buf_va != 0) {
        const stdout_iob = @as(*MSVCRT_FILE, @ptrCast(@alignCast(
            combined_buf[iob_offset + @sizeOf(MSVCRT_FILE) ..].ptr,
        )));
        stdout_iob._base = stdout_buf_va;
        stdout_iob._ptr = stdout_buf_va;
        stdout_iob._cnt = @intCast(BUFSIZ);
        stdout_iob._bufsiz = @intCast(BUFSIZ);
        stdout_iob._flag = 0x0082; // _IOWRT | _IOFLRTN
    }

    // _iob[2] = stderr: unbuffered write
    if (stderr_buf_va != 0) {
        const stderr_iob = @as(*MSVCRT_FILE, @ptrCast(@alignCast(
            combined_buf[iob_offset + 2 * @sizeOf(MSVCRT_FILE) ..].ptr,
        )));
        stderr_iob._base = stderr_buf_va;
        stderr_iob._ptr = stderr_buf_va;
        stderr_iob._cnt = @intCast(BUFSIZ);
        stderr_iob._bufsiz = @intCast(BUFSIZ);
        stderr_iob._flag = 0x0006; // _IOWRT | _IONBF
    }

    // Also update the host msvcrt_iob so __p__iob() returns correct flags.
    // On WASM the CRT may access _iob via either the data export (guest copy)
    // or via __p__iob() (host copy) — both must agree.
    msvcrt_iob[1]._flag = 0x0082; // _IOWRT | _IORW
    msvcrt_iob[1]._bufsiz = @intCast(BUFSIZ);
    msvcrt_iob[2]._flag = 0x0006; // _IOWRT | _IONBF
    msvcrt_iob[2]._bufsiz = 2;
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
/// never held while taking file_table_mutex (fopen takes only the latter).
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
    return prev;
}

// Stack buffers, not statics: two guest threads opening files at once
// interleaved the memcpy into these shared statics, so fopen could open
// a torn mix of both names/modes. Locals cost nothing here (the slices
// are consumed before fopen returns).

/// Opens a file with shared access.
/// Implementation status: Partially implemented
pub fn fsopen(filename_ptr: usize, mode_ptr: usize, shflag: i32) callconv(.c) ?*anyopaque {
    _ = shflag;
    return fopen(filename_ptr, mode_ptr);
}

/// Opens a file.
/// Implementation status: Partially implemented
pub fn fopen(filename_ptr: usize, mode_ptr: usize) callconv(.c) ?*anyopaque {
    if (filename_ptr == 0 or mode_ptr == 0) return null;

    const filename = trace.c_span(filename_ptr);
    const mode = trace.c_span(mode_ptr);

    const len = @min(filename.len, 4095);
    var name_buf: [4096]u8 = undefined;
    const name_slice = name_buf[0..len];
    @memcpy(name_slice, filename[0..len]);

    // Convert backslashes to forward slashes for Linux
    std.mem.replaceScalar(u8, name_slice, '\\', '/');

    const mode_slice = mode[0..@min(mode.len, 31)];

    trace.print("MSVCRT_IO: fopen {s} (mode: {s})\n", .{ name_slice, mode_slice });

    name_buf[@min(len, 1023)] = 0;

    // "x" is C11 exclusive create: fail when the file exists instead of
    // truncating it, so a rerun cannot destroy the first run's output.
    // Combined "wx"/"xw"/"x+" spellings take the same exclusive path.
    // "r+" opens an existing file for update: no create, no truncate.
    const posix_fs = @import("../posix_fs.zig");
    const plus_mode = hasMode(mode_slice, '+');
    const flags: u32, const what: []const u8 = if (hasMode(mode_slice, 'x'))
        .{ posix_fs.O_CREAT | posix_fs.O_EXCL | posix_fs.O_RDWR, "exclusive create" }
    else if (hasMode(mode_slice, 'w'))
        .{ posix_fs.O_CREAT | posix_fs.O_RDWR | posix_fs.O_TRUNC, "createFile" }
    else if (hasMode(mode_slice, 'a'))
        .{ posix_fs.O_CREAT | posix_fs.O_RDWR | posix_fs.O_APPEND, "openFile (append)" }
    else if (plus_mode)
        .{ posix_fs.O_RDWR, "openFile (r+)" }
    else
        .{ posix_fs.O_RDONLY, "openFile" };
    const rc = posix_fs.open(@ptrCast(&name_buf), flags, 0o666);
    if (rc < 0) {
        trace.print("MSVCRT_IO: fopen {s} failed\n", .{what});
        return null;
    }
    const file = host_io.fileFromFd(@intCast(rc));

    // The slot scan, the FILE* acquisition, and the struct init are one
    // critical section, so a second fopen cannot claim the same slot or the
    // same struct while this one is still filling it in.
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    if (allocateFileSlot()) |idx| {
        file_handles[idx] = file;
        stream_read_bufs[idx].clear();

        const ptr = takeFileSlotPtr();
        if (ptr == 0) {
            host_io.closeFile(file);
            file_handles[idx] = null;
            return null;
        }
        file_ptrs[idx] = ptr;

        // raw_alloc already returns a HOST pointer. Do NOT run it through
        // trace.addr again — on WASM a host pointer can numerically fall
        // inside the guest address range, and the second translation would
        // corrupt the address. The guest FILE* must translate back to this
        // exact host address in getFile() for fwrite/fread to match.
        var ms_file = @as(*MSVCRT_FILE, @ptrFromInt(ptr));
        ms_file._ptr = 0;
        ms_file._cnt = 0;
        ms_file._base = 0;
        ms_file._charbuf = 0;
        ms_file._bufsiz = 0;
        ms_file._tmpfname = 0;

        // _flag: 1 (read), 2 (write), 3 (read/write)
        if (plus_mode) {
            ms_file._flag = 0x0003; // _IOREAD | _IOWRT
        } else if (hasMode(mode_slice, 'r')) {
            ms_file._flag = 0x0001; // _IOREAD
        } else {
            ms_file._flag = 0x0002; // _IOWRT
        }

        ms_file._file = @intCast(file.handle); // Store raw fd just in case
        return @ptrCast(ms_file); // Returns the guest pointer (from raw_alloc) mapped down by the thunks
    } else {
        host_io.closeFile(file);
        return null;
    }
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
    if (getFile(f)) |file| {
        const ptr_val = @intFromPtr(f.?);
        // getFile took and released the table lock; the scan below mutates it,
        // so the claim of this slot and its release are one section.
        file_table_mutex.lock();
        defer file_table_mutex.unlock();
        for (0..max_files) |idx| {
            if (file_ptrs[idx] == ptr_val) {
                // A failed close flushes nothing and loses buffered
                // data silently; report EOF (-1) and keep the slot so
                // the caller can retry instead of believing success.
                if (!host_io.closeFileChecked(file)) {
                    state.setErrno(5); // EIO
                    return -1;
                }
                releaseSlot(idx);
                return 0;
            }
        }
        return 0;
    }
    return -1;
}

/// Flushes a stream (or all streams when stream is null).
/// Writes are unbuffered (direct fd), so flushing is an fsync: it surfaces
/// delayed writeback errors (full disk, quota) the guest would otherwise
/// only discover on a later write, after believing fflush succeeded.
pub fn fflush(f: ?*anyopaque) callconv(.c) i32 {
    if (f == null) {
        // _flushall reports the open-stream count, not a sync result; sync
        // the standard streams so a NULL-flush failure is not silent.
        var failed = false;
        for ([_]i32{ 0, 1, 2 }) |fd| {
            const file = host_io.fileFromFd(fd);
            if (syncFile(file)) |err| {
                log.err("MSVCRT_IO: fflush(null) sync of fd {d} failed: {t}", .{ fd, err });
                failed = true;
            }
        }
        _ = _flushall();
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
pub fn _flushall() callconv(.c) i32 {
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
pub fn _fcloseall() callconv(.c) i32 {
    var closed: i32 = 0;
    var failed: i32 = 0;
    file_table_mutex.lock();
    defer file_table_mutex.unlock();
    for (0..max_files) |idx| {
        if (file_handles[idx]) |file| {
            var close_failed = false;
            if (comptime @import("builtin").target.os.tag == .linux) {
                const rc = std.os.linux.close(file.handle);
                if (@as(isize, @bitCast(rc)) < 0) {
                    close_failed = true;
                    log.err("MSVCRT_IO: _fcloseall: closing fd {d} failed: {t}", .{ file.handle, std.os.linux.errno(rc) });
                }
            } else {
                file.close(runtime.io());
            }
            releaseSlot(idx);
            if (close_failed) failed += 1 else closed += 1;
        }
    }
    if (failed > 0) log.err("MSVCRT_IO: _fcloseall: {d} stream(s) closed with errors, {d} closed cleanly", .{ failed, closed });
    return closed;
}

/// Closes a stream and reopens it with a new path/mode. Returns the new
/// stream pointer (or null on failure).
pub fn freopen(filename_ptr: usize, mode_ptr: usize, f: ?*anyopaque) callconv(.c) ?*anyopaque {
    // A close that fails leaves the descriptor owned by neither this call nor
    // the stream table, so the reopen would leak it. Report the failure
    // instead of returning a fresh stream over a lost fd.
    if (fclose(f) != 0) {
        log.err("MSVCRT_IO: freopen could not close the old stream, the reopen is abandoned", .{});
        return null;
    }
    return fopen(filename_ptr, mode_ptr);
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
        const pos = @import("../../platform.zig").lseek(resolved.file.handle, offset, @intCast(origin));
        if (pos < 0) return -1;
        // Read-ahead bytes were read from the old position; drop them.
        stream_read_bufs[resolved.buf_idx].clear();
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
    const ms_file = @as(*MSVCRT_FILE, @ptrCast(@alignCast(f.?)));
    ms_file._flag &= ~(FLAG_IOEOF | FLAG_IOERR);
}

/// Tests the error indicator on a stream. Returns nonzero when a host read or
/// write has failed, so the guest can tell a real I/O fault from a clean EOF.
/// Implementation status: Fully implemented
pub fn ferror(f: ?*anyopaque) callconv(.c) i32 {
    if (f == null) return 1;
    const ms_file = @as(*MSVCRT_FILE, @ptrCast(@alignCast(f.?)));
    return @intFromBool(ms_file._flag & FLAG_IOERR != 0);
}

/// Tests the end-of-file indicator on a stream. Returns nonzero only for a
/// genuine end of file, never for a failed read.
/// Implementation status: Fully implemented
pub fn feof(f: ?*anyopaque) callconv(.c) i32 {
    if (f == null) return 1;
    const ms_file = @as(*MSVCRT_FILE, @ptrCast(@alignCast(f.?)));
    return @intFromBool(ms_file._flag & FLAG_IOEOF != 0);
}

/// Gets the current position of a file pointer.
/// Implementation status: Partially implemented
pub fn ftell(f: ?*anyopaque) callconv(.c) i32 {
    if (getFileAndBufIndex(f)) |resolved| {
        const pos = @import("../../platform.zig").lseek(resolved.file.handle, 0, 1);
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
    if (buf_ptr == 0 or max_count <= 1) return 0;
    if (getFileAndBufIndex(f)) |resolved| {
        const file = resolved.file;
        const bidx = resolved.buf_idx;
        // buf_ptr is a guest VA (usize param — not auto-translated). Without
        // translation the line was written to the raw guest VA in linear
        // memory, leaving the guest's buffer empty — LINK's response-file
        // (@file) expansion then saw no arguments → LNK4001/LNK1561.
        const buf = @as([*]u8, @ptrFromInt(trace.addr(buf_ptr)));
        const limit = @as(usize, @intCast(max_count - 1));
        var i: usize = 0;
        var hit_eof = false;
        while (i < limit) {
            // Buffered: one syscall per fill, not per byte. A read error
            // mid-line hands back nothing, as before.
            const c = streamGetByte(bidx, file) catch |err| {
                setStreamError(f, "read", err);
                return 0;
            } orelse {
                hit_eof = true;
                break;
            };
            // Text mode reads CR LF as LF; a CR before anything else stays.
            if (c == '\r') {
                const next = streamGetByte(bidx, file) catch null;
                if (next != null) stream_read_bufs[bidx].pos -= 1;
                if (next == '\n') continue;
            }
            buf[i] = c;
            i += 1;
            if (c == '\n') break;
        }
        if (hit_eof) setStreamEof(f);
        if (i == 0) return 0; // EOF
        buf[i] = 0;
        if (trace.enable_tracing) trace.print("MSVCRT_IO: fgets -> '{s}'\n", .{buf[0..i]});
        return buf_ptr;
    }
    return 0;
}

/// Gets a character from a stream.
/// Implementation status: Partially implemented
pub fn fgetc(f: ?*anyopaque) callconv(.c) i32 {
    if (getFileAndBufIndex(f)) |resolved| {
        const file = resolved.file;
        const bidx = resolved.buf_idx;
        // Buffered: one syscall per 4 KiB fill, not per byte.
        const c = streamGetByte(bidx, file) catch |err| {
            // -1 is also the EOF result, so the only way the guest can see a
            // failed read is the _IOERR indicator.
            setStreamError(f, "read", err);
            return -1;
        } orelse {
            setStreamEof(f);
            trace.print("MSVCRT_IO: fgetc -> EOF\n", .{});
            return -1; // EOF
        };
        trace.print("MSVCRT_IO: fgetc -> {x:0>2}\n", .{c});
        return c;
    }
    trace.print("MSVCRT_IO: fgetc -> failed (null file)\n", .{});
    return -1;
}

/// Gets a character from stdin.
/// Implementation status: Partially implemented
pub fn getchar() callconv(.c) i32 {
    return fgetc(stdinStream());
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
    var buf: [1]u8 = undefined;
    buf[0] = @intCast(c & 0xFF);
    const out_file = host_io.fileFromFd(1);
    host_io.writeAllToFile(out_file, &buf) catch |err| {
        log.err("MSVCRT_IO: putchar to stdout failed, character lost: {t}", .{err});
        return -1;
    };
    return buf[0];
}

const fmt_mod = @import("fmt.zig");

/// Prints formatted data to a stream.
/// Implementation status: Partially implemented
pub const fprintf = if (!platform_mod.is_x86) stub_fprintf_wasm else stub_fprintf_native;

// `format` is typed so the variadic registration path translates it. The
// blanket usize translation of that path would also catch a usize format
// pointer, leaving the stub to run trace.addr() a second time.
fn stub_fprintf_wasm(f: ?*anyopaque, format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return fprintf_impl(f, format, ap);
}

fn stub_fprintf_native(f: ?*anyopaque, format_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return fprintf_impl(f, @ptrFromInt(format_ptr), fmt_mod.va_list_to_usize(ap));
}

fn fprintf_impl(f: ?*anyopaque, format: [*:0]const u8, ap: usize) i32 {
    // Fall back to stdout when the FILE* can't be resolved (e.g. a child
    // process's _iob FILE* that doesn't match the recorded iob range) — the
    // vfprintf stub does the same. Without this, DUMPBIN/LIB diagnostics were
    // silently dropped (exit 0, no output).
    const file = getFile(f) orelse host_io.fileFromFd(1);
    if (@intFromPtr(format) != 0) {
        const fmt = format;
        var buf: [4096]u8 = undefined;
        const len = fmt_mod.x86_vsnprintf(&buf, 4096, fmt, ap);
        // A dropped write loses formatted output the guest will never see
        // again; name the stream and the reason before reporting failure.
        host_io.writeAllToFile(file, buf[0..len]) catch |err| {
            setStreamError(f, "write", err);
            return -1;
        };
        return @intCast(len);
    }
    return -1;
}

/// Writes formatted wide data to a stream, narrowed to the ANSI code page as
/// a text stream does. Returns the wide characters written.
/// Implementation status: Partially implemented
pub const fwprintf = if (!platform_mod.is_x86) fwprintf_impl else stub_fwprintf_native;

fn stub_fwprintf_native(f: ?*anyopaque, format_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return fwprintf_impl(f, @ptrFromInt(format_ptr), fmt_mod.va_list_to_usize(ap));
}

fn fwprintf_impl(f: ?*anyopaque, format: ?[*:0]const u16, ap: usize) callconv(.c) i32 {
    const file = getFile(f) orelse return -1;
    var wide: [4096]u16 = undefined;
    const len = fmt_mod.formatWide(&wide, wide.len, format orelse return -1, ap);
    var buf: [4096]u8 = undefined;
    host_io.writeAllToFile(file, ansi.wideToAnsi(wide[0..len], &buf)) catch |err| {
        setStreamError(f, "write", err);
        return -1;
    };
    return @intCast(len);
}

// Tests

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

test "standard streams resolve through the published _iob copy" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const saved_addr = iob_guest_addr;
    const saved_buf = stream_read_bufs[max_files];
    defer {
        iob_guest_addr = saved_addr;
        stream_read_bufs[max_files] = saved_buf;
    }
    var copy = msvcrt_iob;
    iob_guest_addr = @intFromPtr(&copy);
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
        try std.testing.expectEqual(@as(i32, 2), if (comptime platform_mod.is_x86)
            fwprintf(@ptrCast(&copy[2]), @intFromPtr(wide_format), @as(u32, 8))
        else
            fwprintf(@ptrCast(&copy[2]), wide_format, @intFromPtr(&wide_args)));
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

    const stdin: ?*anyopaque = @ptrFromInt(iobAddr());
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
    const saved = .{ iob_guest_addr, stream_read_bufs[max_files] };
    defer iob_guest_addr, stream_read_bufs[max_files] = saved;
    var copy = msvcrt_iob;
    iob_guest_addr = @intFromPtr(&copy);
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
    const page = try platform_mod.mmap(null, 4096, false, -1, 0, false, false);
    defer platform_mod.munmap(page);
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
