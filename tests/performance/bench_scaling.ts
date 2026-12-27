#!/usr/bin/env bun
/**
 * 12-point logarithmic scaling harness (10^0 .. 10^11) for Zine core subsystems.
 *
 * Compiles a Zig ReleaseSafe harness against any checkout/worktree without mutating
 * tracked source files, measures direct points (M) up to explicit time/memory/format
 * budgets with a CountingAllocator, validates complexity fits on held-out points,
 * and labels every power of ten M, P, or N/A.
 */

import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";

const DESCRIPTION =
  "12-point logarithmic scaling harness (10^0 .. 10^11) for Zine core subsystems.\n\n" +
  "Compiles a Zig ReleaseSafe harness against any checkout/worktree without mutating\n" +
  "tracked source files, measures direct points (M) up to explicit time/memory/format\n" +
  "budgets with a CountingAllocator, validates complexity fits on held-out points,\n" +
  "and labels every power of ten M, P, or N/A.";

const REPO_ROOT = resolve(import.meta.dir, "..", "..");
const POWERS = Array.from({ length: 12 }, (_, p) => 10 ** p); // 1 .. 100_000_000_000

const ZIG_HARNESS = String.raw`
const std = @import("std");
const runtime = @import("runtime.zig");
const x86_cpu = @import("x86/cpu.zig");
const x86_mem = @import("x86/memory.zig");
const x86_exec = @import("x86/execute.zig");
const gdi_draw = @import("win32/gdi32/drawing.zig");
const d3d7_rast = @import("win32/d3d7/rasterizer.zig");
const d3d7_state = @import("win32/d3d7/state.zig");
const display_surface = @import("win32/display_surface.zig");
const renderer = @import("gui/renderer.zig");
const unicase = @import("unicase.zig");
const text_utils = @import("text_utils.zig");
const json_escape = @import("json_escape.zig");
const dialog_parser = @import("loader/dialog_parser.zig");
const menu_parser = @import("loader/menu_parser.zig");
const bat = @import("bat.zig");
const jit_compiler = @import("jit/compiler.zig");
const web_ui = @import("gui/web_ui.zig");
const pe_icon = @import("gui/pe_icon.zig");
const msvcrt_str = @import("win32/msvcrt/string.zig");

const CountingAllocator = struct {
    child: std.mem.Allocator,
    alloc_count: u64 = 0,
    alloc_bytes: u64 = 0,
    live_bytes: u64 = 0,
    peak_live_bytes: u64 = 0,

    fn reset(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.alloc_bytes = 0;
        self.live_bytes = 0;
        self.peak_live_bytes = 0;
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawAlloc(len, alignment, ret_addr);
        if (res != null) {
            self.alloc_count += 1;
            self.alloc_bytes += len;
            self.live_bytes += len;
            if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        }
        return res;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            if (new_len > memory.len) {
                const diff = new_len - memory.len;
                self.alloc_bytes += diff;
                self.live_bytes += diff;
                if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ok;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (res != null) {
            if (new_len > memory.len) {
                const diff = new_len - memory.len;
                self.alloc_count += 1;
                self.alloc_bytes += diff;
                self.live_bytes += diff;
                if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return res;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn emitRow(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    bench: []const u8,
    unit: []const u8,
    n: u64,
    ns_samples: []const u64,
    alloc_count: u64,
    alloc_bytes: u64,
    peak_live: u64,
    checksum: u64,
) !void {
    try out.print(gpa, "{{\"bench\":\"{s}\",\"unit\":\"{s}\",\"n\":{d},\"ns\":[", .{ bench, unit, n });
    for (ns_samples, 0..) |v, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.print(gpa, "{d}", .{v});
    }
    try out.print(gpa, "],\"alloc_count\":{d},\"alloc_bytes\":{d},\"peak_live_bytes\":{d},\"checksum\":{d}}}\n", .{
        alloc_count, alloc_bytes, peak_live, checksum,
    });
}

fn benchX86Alu(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    // 5 instructions per loop iteration (10 bytes total):
    //   add eax, ebx   (01 D8)     [2B]
    //   xor eax, ecx   (31 C8)     [2B]
    //   add ebx, 7     (83 C3 07)  [3B]
    //   dec edx        (4A)        [1B]
    //   jnz -10        (75 F6)     [2B]
    //   hlt            (F4)
    const code = [_]u8{ 0x01, 0xD8, 0x31, 0xC8, 0x83, 0xC3, 0x07, 0x4A, 0x75, 0xF6, 0xF4 };
    var guest_buf: [65536]u8 = @splat(0);
    @memcpy(guest_buf[0x1000 .. 0x1000 + code.len], &code);

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000 };
    for (scales) |n| {
        const iters: u32 = @max(@as(u32, 1), @as(u32, @intCast(@max(n / 5, 1))));
        const reps: usize = if (n <= 10_000) 7 else 5;
        const inner_batch: usize = if (n <= 100) 200 else if (n <= 10_000) 10 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        // warmup
        {
            var cpu = x86_cpu.Cpu{};
            cpu.memory = .{ .base = &guest_buf, .base_addr = 0x400000 };
            cpu.eax = 13; cpu.ebx = 7; cpu.ecx = 31; cpu.edx = iters;
            cpu.eip = 0x401000; cpu.esp = 0x40F000;
            x86_exec.run(&cpu);
            chk = cpu.eax;
        }
        for (0..reps) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                var cpu = x86_cpu.Cpu{};
                cpu.memory = .{ .base = &guest_buf, .base_addr = 0x400000 };
                cpu.eax = 13; cpu.ebx = 7; cpu.ecx = 31; cpu.edx = iters;
                cpu.eip = 0x401000; cpu.esp = 0x40F000;
                x86_exec.run(&cpu);
                acc ^= cpu.eax;
            }
            const dt = nowNs() - t0;
            samples[r] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "x86_interp_alu", "guest_insns", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchX86RepMovsb(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    // cld; rep movsb; hlt
    const code = [_]u8{ 0xFC, 0xF3, 0xA4, 0xF4 };
    const buf_size: usize = 32 * 1024 * 1024; // 32 MiB guest buffer (16 MiB src + 16 MiB dst)
    const guest_buf = try gpa.alloc(u8, buf_size);
    defer gpa.free(guest_buf);
    @memset(guest_buf[0..4096], 0);
    @memcpy(guest_buf[0x100 .. 0x100 + code.len], &code);
    for (0..10_000_000) |i| guest_buf[0x10000 + i] = @truncate(i *% 37);

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000 };
    for (scales) |n| {
        const reps: usize = if (n <= 100_000) 7 else 5;
        const inner_batch: usize = if (n <= 1000) 50 else if (n <= 100_000) 5 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                var cpu = x86_cpu.Cpu{};
                cpu.memory = .{ .base = guest_buf, .base_addr = 0x400000 };
                cpu.esi = 0x410000;
                cpu.edi = 0x410000 + 16 * 1024 * 1024;
                cpu.ecx = @intCast(n);
                cpu.eip = 0x400100;
                cpu.esp = 0x408000;
                x86_exec.run(&cpu);
                acc +%= guest_buf[0x10000 + 16 * 1024 * 1024 + @as(usize, @intCast(n - 1))];
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "x86_rep_movsb", "bytes", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchX86RepStosd(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    // cld; rep stosd; hlt
    const code = [_]u8{ 0xFC, 0xF3, 0xAB, 0xF4 };
    const buf_size: usize = 20 * 1024 * 1024;
    const guest_buf = try gpa.alloc(u8, buf_size);
    defer gpa.free(guest_buf);
    @memset(guest_buf[0..4096], 0);
    @memcpy(guest_buf[0x100 .. 0x100 + code.len], &code);

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000 };
    for (scales) |n| {
        const dwords: u32 = @max(@as(u32, 1), @as(u32, @intCast((n + 3) / 4)));
        const reps: usize = if (n <= 100_000) 7 else 5;
        const inner_batch: usize = if (n <= 1000) 50 else if (n <= 100_000) 5 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                var cpu = x86_cpu.Cpu{};
                cpu.memory = .{ .base = guest_buf, .base_addr = 0x400000 };
                cpu.edi = 0x410000;
                cpu.eax = 0x5A5A5A5A;
                cpu.ecx = dwords;
                cpu.eip = 0x400100;
                cpu.esp = 0x408000;
                x86_exec.run(&cpu);
                acc +%= guest_buf[0x10000 + @as(usize, dwords) * 4 - 1];
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "x86_rep_stosd", "bytes", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchGdiBlitScaled(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    // Stretch 2x (src = side/2 x side/2 -> dst = side x side) for 1 .. 10M output pixels
    const max_side: u32 = 3163; // ~10M pixels
    const src_side_max: u32 = 1600;
    const dst_buf = try gpa.alloc(u8, @as(usize, max_side) * @as(usize, max_side) * 4);
    defer gpa.free(dst_buf);
    const src_buf = try gpa.alloc(u8, @as(usize, src_side_max) * @as(usize, src_side_max) * 4);
    defer gpa.free(src_buf);
    for (src_buf, 0..) |*b, i| b.* = @truncate(i *% 29 + 7);

    var bmi: [40]u8 align(4) = @splat(0);
    std.mem.writeInt(u32, bmi[0..4], 40, .little);
    std.mem.writeInt(u16, bmi[12..14], 1, .little);
    std.mem.writeInt(u16, bmi[14..16], 32, .little);

    const dims = [_]struct { n: u64, sw: u32, sh: u32, dw: u32, dh: u32 }{
        .{ .n = 1, .sw = 1, .sh = 1, .dw = 1, .dh = 1 },
        .{ .n = 10, .sw = 2, .sh = 2, .dw = 5, .dh = 2 },
        .{ .n = 100, .sw = 5, .sh = 5, .dw = 10, .dh = 10 },
        .{ .n = 1_000, .sw = 16, .sh = 16, .dw = 40, .dh = 25 },
        .{ .n = 10_000, .sw = 50, .sh = 50, .dw = 100, .dh = 100 },
        .{ .n = 100_000, .sw = 160, .sh = 156, .dw = 320, .dh = 313 },
        .{ .n = 1_000_000, .sw = 500, .sh = 500, .dw = 1000, .dh = 1000 },
        .{ .n = 10_000_000, .sw = 1581, .sh = 1581, .dw = 3162, .dh = 3162 },
    };
    for (dims) |d| {
        std.mem.writeInt(i32, bmi[4..8], @intCast(d.sw), .little);
        std.mem.writeInt(i32, bmi[8..12], -@as(i32, @intCast(d.sh)), .little);
        const reps: usize = if (d.n <= 100_000) 7 else 5;
        const inner_batch: usize = if (d.n <= 1000) 200 else if (d.n <= 10_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        const slice = dst_buf[0 .. @as(usize, d.dw) * @as(usize, d.dh) * 4];
        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                gdi_draw.blitDIBScaled(
                    @intFromPtr(src_buf.ptr),
                    @intFromPtr(&bmi),
                    slice,
                    d.dw,
                    d.dh,
                    0, 0, 0, 0,
                    d.sw, d.sh,
                    null,
                    0x00CC0020,
                    .{ .w = d.dw, .h = d.dh },
                );
                acc +%= slice[0] +% slice[slice.len - 2];
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "gdi_blit_dib_scaled", "output_pixels", d.n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchD3d7Rasterize(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    // D3DTLVERTEX: x, y, z, rhw, diffuse, specular, tu, tv = 32 bytes (D3DFVF_XYZRHW=0x04 | D3DFVF_DIFFUSE=0x40 = 0x44)
    const TLVertex = extern struct { x: f32, y: f32, z: f32, rhw: f32, diffuse: u32, specular: u32 = 0, tu: f32 = 0, tv: f32 = 0 };
    const saved_fb = renderer.global_framebuf;
    const saved_w = renderer.frameWidth();
    const saved_h = renderer.frameHeight();
    defer {
        renderer.global_framebuf = saved_fb;
        renderer.setResolution(saved_w, saved_h);
    }
    const fb = try gpa.alloc(u8, 1024 * 1024 * 4);
    defer gpa.free(fb);
    @memset(fb, 0);
    renderer.global_framebuf = fb;
    renderer.setResolution(1024, 1024);
    display_surface.buffer = fb;
    display_surface.width = 1024;
    display_surface.height = 1024;
    display_surface.bpp = 32;
    d3d7_state.render_states[7] = 1; // ZENABLE
    d3d7_state.render_states[9] = 2; // GOURAUD
    d3d7_state.render_states[14] = 1; // ZWRITEENABLE
    d3d7_state.render_states[22] = 1; // CULL_NONE
    d3d7_state.render_states[23] = 4; // LESSEQUAL
    d3d7_state.render_states[27] = 0; // ALPHABLENDENABLE = off

    // Right triangle covering ~side*side/2 pixels; repeat draws for 1M / 10M pixels
    const configs = [_]struct { n: u64, side: f32, draws: usize }{
        .{ .n = 1, .side = 2.0, .draws = 1 },
        .{ .n = 10, .side = 5.0, .draws = 1 },
        .{ .n = 100, .side = 15.0, .draws = 1 },
        .{ .n = 1_000, .side = 45.0, .draws = 1 },
        .{ .n = 10_000, .side = 142.0, .draws = 1 },
        .{ .n = 100_000, .side = 448.0, .draws = 1 },
        .{ .n = 1_000_000, .side = 1000.0, .draws = 2 },
        .{ .n = 10_000_000, .side = 1000.0, .draws = 20 },
    };
    for (configs) |cfg| {
        const verts = [3]TLVertex{
            .{ .x = 0.0, .y = 0.0, .z = 0.25, .rhw = 1.0, .diffuse = 0xFFFF2030 },
            .{ .x = cfg.side, .y = 0.0, .z = 0.50, .rhw = 1.0, .diffuse = 0xFF20FF40 },
            .{ .x = 0.0, .y = cfg.side, .z = 0.75, .rhw = 1.0, .diffuse = 0xFF3040FF },
        };
        const reps: usize = if (cfg.n <= 100_000) 7 else 5;
        const inner_batch: usize = if (cfg.n <= 1000) 100 else if (cfg.n <= 10_000) 10 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            d3d7_rast.clearZBuffer(1024, 1024, 0, 0, 1024, 1024, 1.0);
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                for (0..cfg.draws) |_| {
                    _ = d3d7_rast.impl_DrawPrimitive(0, 4, 0x44, @intFromPtr(&verts), 3, 0);
                }
                acc +%= fb[0] +% fb[1] +% fb[2] +% fb[4096];
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "d3d7_rasterize_tri", "rasterized_pixels", cfg.n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchDisplayUnpack32(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_px: usize = 10_000_000;
    const src = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(src);
    const dst = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(dst);
    for (src, 0..) |*b, i| b.* = @truncate(i *% 13 + 3);

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000 };
    for (scales) |n| {
        const reps: usize = if (n <= 100_000) 7 else 5;
        const inner_batch: usize = if (n <= 1000) 500 else if (n <= 100_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                display_surface.unpack32Block(src.ptr, dst.ptr, @intCast(n));
                acc +%= dst[@as(usize, @intCast(n)) * 4 - 1] +% dst[0];
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "display_unpack32", "pixels", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchUnicaseAnsiLower(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_n: usize = 10_000_000;
    const data = try gpa.alloc(u8, max_n);
    defer gpa.free(data);
    const sample_str = "C:\\Program Files\\Microsoft Visual Studio\\VC98\\Bin\\KERNEL32.DLL ";
    for (data, 0..) |*b, i| b.* = sample_str[i % sample_str.len];

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000 };
    for (scales) |n| {
        const reps: usize = if (n <= 100_000) 7 else 5;
        const inner_batch: usize = if (n <= 1000) 500 else if (n <= 100_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                for (data[0..@intCast(n)]) |c| acc +%= unicase.toLowerAnsiByte(c);
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "unicase_ansi_lower", "bytes", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchTextEqlWideCi(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_n: usize = 1_000_000;
    const a = try gpa.alloc(u16, max_n);
    defer gpa.free(a);
    const b = try gpa.alloc(u16, max_n);
    defer gpa.free(b);
    for (0..max_n) |i| {
        const ch: u16 = @intCast('A' + (i % 26));
        a[i] = ch;
        b[i] = ch + 32;
    }

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000 };
    for (scales) |n| {
        const reps: usize = if (n <= 10_000) 7 else 5;
        const inner_batch: usize = if (n <= 100) 500 else if (n <= 10_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                const cmp = text_utils.eqlWideIgnoreCase(a[0..@intCast(n)], b[0..@intCast(n)]);
                acc +%= @as(u64, @bitCast(@as(i64, cmp)));
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "text_eql_wide_ci", "utf16_units", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchJsonEscape(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_n: usize = 10_000_000;
    const text = try gpa.alloc(u8, max_n);
    defer gpa.free(text);
    const pat = "Hello Win32 Window Title - C:\\drive_c\\app.exe \"quote\" line\n";
    for (text, 0..) |*b, i| b.* = pat[i % pat.len];

    var ca = CountingAllocator{ .child = gpa };
    const alloc = ca.allocator();

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000 };
    for (scales) |n| {
        const reps: usize = if (n <= 100_000) 7 else 5;
        const inner_batch: usize = if (n <= 1000) 200 else if (n <= 10_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        var ac: u64 = 0;
        var ab: u64 = 0;
        var pk: u64 = 0;

        for (0..reps + 1) |r| {
            ca.reset();
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                var list: std.ArrayList(u8) = .empty;
                try json_escape.jsonEscapeAppend(alloc, &list, text[0..@intCast(n)]);
                acc +%= list.items.len;
                list.deinit(alloc);
            }
            const dt = nowNs() - t0;
            if (r > 0) {
                samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
                ac = ca.alloc_count / inner_batch;
                ab = ca.alloc_bytes / inner_batch;
                pk = ca.peak_live_bytes;
            }
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "json_escape", "bytes", n, samples[0..reps], ac, ab, pk, chk);
    }
}

fn buildDialogFixture(gpa: std.mem.Allocator, item_count: u16) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    // Standard DLGTEMPLATE header (18 bytes) + menu(0) + class(0) + title("D\0")
    var hdr: [18]u8 = @splat(0);
    std.mem.writeInt(u32, hdr[0..4], 0x90C80080, .little); // style
    std.mem.writeInt(u16, hdr[8..10], item_count, .little); // cdit
    std.mem.writeInt(i16, hdr[14..16], 200, .little); // cx
    std.mem.writeInt(i16, hdr[16..18], 120, .little); // cy
    try buf.appendSlice(gpa, &hdr);
    try buf.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0, 'D', 0, 0, 0 }); // menu=0, class=0, title="D"
    for (0..item_count) |idx| {
        while (buf.items.len % 4 != 0) try buf.append(gpa, 0);
        var ihdr: [18]u8 = @splat(0);
        std.mem.writeInt(u32, ihdr[0..4], 0x50010000, .little);
        std.mem.writeInt(i16, ihdr[8..10], @intCast(idx % 100), .little);
        std.mem.writeInt(i16, ihdr[10..12], @intCast((idx / 100) % 100), .little);
        std.mem.writeInt(i16, ihdr[12..14], 40, .little);
        std.mem.writeInt(i16, ihdr[14..16], 14, .little);
        std.mem.writeInt(u16, ihdr[16..18], @intCast(100 + (idx % 50000)), .little);
        try buf.appendSlice(gpa, &ihdr);
        // class ordinal 0xFFFF 0x0080 (Button), text "OK\0", extra=0
        try buf.appendSlice(gpa, &[_]u8{ 0xFF, 0xFF, 0x80, 0x00, 'O', 0, 'K', 0, 0, 0, 0, 0 });
    }
    return try buf.toOwnedSlice(gpa);
}

fn benchDialogParser(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    var ca = CountingAllocator{ .child = gpa };
    const alloc = ca.allocator();
    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000 };
    for (scales) |n| {
        const raw = try buildDialogFixture(gpa, @intCast(n));
        defer gpa.free(raw);
        const reps: usize = if (n <= 1_000) 7 else 5;
        const inner_batch: usize = if (n <= 10) 100 else if (n <= 100) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        var ac: u64 = 0;
        var ab: u64 = 0;
        var pk: u64 = 0;

        for (0..reps + 1) |r| {
            ca.reset();
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                const json = (try dialog_parser.parseDialogData(alloc, raw)) orelse return error.ParseFailed;
                acc +%= json.len;
                alloc.free(json);
            }
            const dt = nowNs() - t0;
            if (r > 0) {
                samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
                ac = ca.alloc_count / inner_batch;
                ab = ca.alloc_bytes / inner_batch;
                pk = ca.peak_live_bytes;
            }
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "dialog_parser", "controls", n, samples[0..reps], ac, ab, pk, chk);
    }
}

fn buildMenuFixture(gpa: std.mem.Allocator, item_count: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    // MENUHEADER: version=0, offset=0
    try buf.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0 });
    for (0..item_count) |i| {
        const flags: u16 = if (i + 1 == item_count) 0x0080 else 0x0000; // MF_END on last
        var fbytes: [4]u8 = undefined;
        std.mem.writeInt(u16, fbytes[0..2], flags, .little);
        std.mem.writeInt(u16, fbytes[2..4], @truncate(1000 + i), .little);
        try buf.appendSlice(gpa, &fbytes);
        try buf.appendSlice(gpa, &[_]u8{ 'I', 0, 't', 0, 'e', 0, 'm', 0, 0, 0 });
    }
    return try buf.toOwnedSlice(gpa);
}

fn benchMenuParser(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    var ca = CountingAllocator{ .child = gpa };
    const alloc = ca.allocator();
    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000 };
    for (scales) |n| {
        const raw = try buildMenuFixture(gpa, @intCast(n));
        defer gpa.free(raw);
        const reps: usize = if (n <= 1_000) 7 else 5;
        const inner_batch: usize = if (n <= 10) 100 else if (n <= 100) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        var ac: u64 = 0;
        var ab: u64 = 0;
        var pk: u64 = 0;

        for (0..reps + 1) |r| {
            ca.reset();
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                const json = try menu_parser.parseMenuResource(alloc, raw);
                acc +%= json.len;
                alloc.free(json);
            }
            const dt = nowNs() - t0;
            if (r > 0) {
                samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
                ac = ca.alloc_count / inner_batch;
                ab = ca.alloc_bytes / inner_batch;
                pk = ca.peak_live_bytes;
            }
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "menu_parser", "menu_items", n, samples[0..reps], ac, ab, pk, chk);
    }
}

fn benchBatEnv(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    var ca = CountingAllocator{ .child = gpa };
    const alloc = ca.allocator();
    // Build scripts setting N distinct variables and expanding them
    const scales = [_]u64{ 1, 10, 100, 1_000 };
    for (scales) |n| {
        var script: std.ArrayList(u8) = .empty;
        defer script.deinit(gpa);
        for (0..@intCast(n)) |i| {
            try script.print(gpa, "SET VAR_{d}=val_{d}\r\n", .{ i, i });
        }
        try script.print(gpa, "echo %VAR_{d}% %VAR_0%\r\n", .{n - 1});

        const reps: usize = if (n <= 100) 7 else 5;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        var ac: u64 = 0;
        var ab: u64 = 0;
        var pk: u64 = 0;

        for (0..reps + 1) |r| {
            ca.reset();
            const t0 = nowNs();
            var env = try bat.BatEnv.init(alloc);
            var empty_args = [_][]const u8{};
            const cmd = try env.runScript(script.items, ".", &empty_args);
            const dt = nowNs() - t0;
            var acc: u64 = 0;
            if (cmd) |tokens| {
                for (tokens) |tok| {
                    acc +%= tok.len;
                    alloc.free(tok);
                }
                alloc.free(tokens);
            }
            env.deinit();
            if (r > 0) {
                samples[r - 1] = @max(@as(u64, 1), dt);
                ac = ca.alloc_count;
                ab = ca.alloc_bytes;
                pk = ca.peak_live_bytes;
            }
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "bat_env_expand", "variables", n, samples[0..reps], ac, ab, pk, chk);
    }
}

fn benchJitCompile(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    // 10 straight-line x86 instructions (21 bytes) + ret (0xC3)
    const block = [_]u8{
        0x01, 0xD8, // add eax, ebx
        0x31, 0xC8, // xor eax, ecx
        0x83, 0xC3, 0x07, // add ebx, 7
        0x29, 0xD0, // sub eax, edx
        0x09, 0xC8, // or eax, ecx
        0x21, 0xD8, // and eax, ebx
        0x40, // inc eax
        0x4A, // dec edx
        0x89, 0xC1, // mov ecx, eax
        0x83, 0xE8, 0x03, // sub eax, 3
        0xC3, // ret
    };
    var ca = CountingAllocator{ .child = gpa };
    const alloc = ca.allocator();

    const scales = [_]u64{ 10, 100, 1_000, 10_000, 100_000 };
    for (scales) |n| {
        const blocks: usize = @intCast(n / 10);
        const reps: usize = if (n <= 10_000) 7 else 5;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        var ac: u64 = 0;
        var ab: u64 = 0;
        var pk: u64 = 0;

        for (0..reps + 1) |r| {
            ca.reset();
            const t0 = nowNs();
            var acc: u64 = 0;
            var jit = jit_compiler.JitCompiler.init(alloc, 0x10000);
            defer jit.deinit();
            for (0..blocks) |b| {
                if (comptime !@hasDecl(@import("jit/emitter.zig").WasmModule, "reset")) {
                    jit.module.deinit();
                    jit.module = @import("jit/emitter.zig").WasmModule.init(alloc);
                }
                if (comptime @hasDecl(jit_compiler.JitCompiler, "compileBorrowed")) {
                    const wasm_bytes = try jit.compileBorrowed(@intCast(0x401000 + b * 32), &block);
                    acc +%= wasm_bytes.len;
                } else {
                    const wasm_bytes = try jit.compile(@intCast(0x401000 + b * 32), &block);
                    acc +%= wasm_bytes.len;
                    alloc.free(wasm_bytes);
                }
            }
            const dt = nowNs() - t0;
            if (r > 0) {
                samples[r - 1] = @max(@as(u64, 1), dt);
                ac = ca.alloc_count;
                ab = ca.alloc_bytes;
                pk = ca.peak_live_bytes;
            }
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "jit_compile_block", "x86_insns", n, samples[0..reps], ac, ab, pk, chk);
    }
}

fn scalarBgraToRgba(src: []const u8, dst: []u8) void {
    var i: usize = 0;
    while (i + 4 <= src.len) : (i += 4) {
        dst[i] = src[i + 2];
        dst[i + 1] = src[i + 1];
        dst[i + 2] = src[i];
        dst[i + 3] = src[i + 3];
    }
}

fn benchWebUiDirtyRect(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_px: usize = 3162 * 3162;
    const src = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(src);
    const prev = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(prev);
    const out_rgba = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(out_rgba);
    for (src, 0..) |*b, i| b.* = @truncate(i *% 17 + 5);
    @memcpy(prev, src);

    const dims = [_]struct { n: u64, w: u32, h: u32 }{
        .{ .n = 1, .w = 1, .h = 1 },
        .{ .n = 10, .w = 5, .h = 2 },
        .{ .n = 100, .w = 10, .h = 10 },
        .{ .n = 1_000, .w = 40, .h = 25 },
        .{ .n = 10_000, .w = 100, .h = 100 },
        .{ .n = 100_000, .w = 320, .h = 313 },
        .{ .n = 1_000_000, .w = 1000, .h = 1000 },
        .{ .n = 10_000_000, .w = 3162, .h = 3162 },
    };
    for (dims) |d| {
        const total = @as(usize, d.w) * @as(usize, d.h) * 4;
        const rx0: u32 = d.w / 3;
        const ry0: u32 = d.h / 3;
        const rw: u32 = @max(@as(u32, 1), d.w / 3);
        const rh: u32 = @max(@as(u32, 1), d.h / 3);
        const reps: usize = if (d.n <= 100_000) 7 else 5;
        const inner_batch: usize = if (d.n <= 100) 500 else if (d.n <= 10_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            @memcpy(prev[0..total], src[0..total]);
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |iter| {
                const mask: u8 = @truncate((iter & 1) + 1);
                const stride = @as(usize, d.w) * 4;
                // Flip a localized ~10% rect (rows ry0..ry0+rh, cols rx0..rx0+rw)
                var y: u32 = ry0;
                while (y < ry0 + rh and y < d.h) : (y += 1) {
                    const row_off = @as(usize, y) * stride + @as(usize, rx0) * 4;
                    src[row_off] ^= mask;
                    src[row_off + @as(usize, rw - 1) * 4] ^= mask;
                }
                if (comptime @hasDecl(web_ui, "encodeDirtyFrames")) {
                    const batch = web_ui.encodeDirtyFrames(src[0..total], prev[0..total], out_rgba[0..total], d.w, d.h, false);
                    for (0..batch.count) |bi| {
                        const p = batch.payloads[bi];
                        acc +%= p.len;
                        if (p.len > 0) acc +%= p[0];
                    }
                } else if (comptime @hasDecl(web_ui, "encodeDirtyFrame")) {
                    if (web_ui.encodeDirtyFrame(src[0..total], prev[0..total], out_rgba[0..total], d.w, d.h, false)) |dirty| {
                        acc +%= dirty.payload.len +% dirty.payload[0];
                    }
                } else {
                    if (!std.mem.eql(u8, src[0..total], prev[0..total])) {
                        @memcpy(prev[0..total], src[0..total]);
                        scalarBgraToRgba(src[0..total], out_rgba[0..total]);
                        acc +%= total +% out_rgba[0];
                    }
                }
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "web_ui_dirty_rect", "pixels", d.n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchWebUiDirtySplit(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_px: usize = 3162 * 3162;
    const src = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(src);
    const prev = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(prev);
    const out_rgba = try gpa.alloc(u8, max_px * 4);
    defer gpa.free(out_rgba);
    for (src, 0..) |*b, i| b.* = @truncate(i *% 23 + 11);
    @memcpy(prev, src);

    const dims = [_]struct { n: u64, w: u32, h: u32 }{
        .{ .n = 100, .w = 10, .h = 10 },
        .{ .n = 1_000, .w = 40, .h = 25 },
        .{ .n = 10_000, .w = 100, .h = 100 },
        .{ .n = 100_000, .w = 320, .h = 313 },
        .{ .n = 1_000_000, .w = 1000, .h = 1000 },
        .{ .n = 10_000_000, .w = 3162, .h = 3162 },
    };
    for (dims) |d| {
        const total = @as(usize, d.w) * @as(usize, d.h) * 4;
        const reps: usize = if (d.n <= 100_000) 7 else 5;
        const inner_batch: usize = if (d.n <= 1000) 200 else if (d.n <= 10_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            @memcpy(prev[0..total], src[0..total]);
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |iter| {
                const mask: u8 = @truncate((iter & 1) + 1);
                // Mutate top-left and bottom-right corners (worst case for single bbox)
                src[0] ^= mask;
                src[total - 4] ^= mask;
                if (comptime @hasDecl(web_ui, "encodeDirtyFrames")) {
                    const batch = web_ui.encodeDirtyFrames(src[0..total], prev[0..total], out_rgba[0..total], d.w, d.h, false);
                    for (0..batch.count) |bi| {
                        const p = batch.payloads[bi];
                        acc +%= p.len;
                        if (p.len > 0) acc +%= p[0];
                    }
                } else if (comptime @hasDecl(web_ui, "encodeDirtyFrame")) {
                    if (web_ui.encodeDirtyFrame(src[0..total], prev[0..total], out_rgba[0..total], d.w, d.h, false)) |dirty| {
                        acc +%= dirty.payload.len +% dirty.payload[0];
                    }
                } else {
                    if (!std.mem.eql(u8, src[0..total], prev[0..total])) {
                        @memcpy(prev[0..total], src[0..total]);
                        scalarBgraToRgba(src[0..total], out_rgba[0..total]);
                        acc +%= total +% out_rgba[0];
                    }
                }
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "web_ui_dirty_split", "pixels", d.n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn buildPeWithIcon(gpa: std.mem.Allocator, icon_len: usize) ![]u8 {
    const rsrc_offset: usize = 512;
    const rsrc_rva: u32 = 0x2000;
    const rsrc_len: usize = 180 + icon_len;
    const buf = try gpa.alloc(u8, rsrc_offset + rsrc_len);
    @memset(buf, 0);
    // DOS header
    buf[0] = 'M';
    buf[1] = 'Z';
    std.mem.writeInt(u32, buf[0x3C..0x40], 64, .little);
    // PE signature + COFF header (at 64)
    buf[64..68].* = .{ 'P', 'E', 0, 0 };
    std.mem.writeInt(u16, buf[68 + 2 ..][0..2], 1, .little); // num_sections
    std.mem.writeInt(u16, buf[68 + 16 ..][0..2], 224, .little); // optional_header_size
    // Optional header resource data dir (opt_start=88, +96 + 2*8 = 200)
    std.mem.writeInt(u32, buf[200..204], rsrc_rva, .little);
    std.mem.writeInt(u32, buf[204..208], @intCast(rsrc_len), .little);
    // Section 0 (.rsrc) at 88 + 224 = 312
    std.mem.writeInt(u32, buf[312 + 8 ..][0..4], @intCast(rsrc_len), .little);
    std.mem.writeInt(u32, buf[312 + 12 ..][0..4], rsrc_rva, .little);
    std.mem.writeInt(u32, buf[312 + 20 ..][0..4], @intCast(rsrc_offset), .little);

    const sub: u32 = 0x80000000;
    const r = buf[rsrc_offset..];
    // Root directory (+0): 2 id entries (RT_ICON=3, RT_GROUP_ICON=14)
    std.mem.writeInt(u16, r[14..16], 2, .little);
    std.mem.writeInt(u32, r[16..20], 3, .little);
    std.mem.writeInt(u32, r[20..24], sub | 32, .little);
    std.mem.writeInt(u32, r[24..28], 14, .little);
    std.mem.writeInt(u32, r[28..32], sub | 80, .little);
    // RT_ICON name dir (+32) -> id 1 -> lang dir (+56) -> data entry (+128)
    std.mem.writeInt(u16, r[32 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[48..52], 1, .little);
    std.mem.writeInt(u32, r[52..56], sub | 56, .little);
    std.mem.writeInt(u16, r[56 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[72..76], 0x0409, .little);
    std.mem.writeInt(u32, r[76..80], 128, .little);
    // RT_GROUP_ICON name dir (+80) -> id 1 -> lang dir (+104) -> data entry (+144)
    std.mem.writeInt(u16, r[80 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[96..100], 1, .little);
    std.mem.writeInt(u32, r[100..104], sub | 104, .little);
    std.mem.writeInt(u16, r[104 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[120..124], 0x0409, .little);
    std.mem.writeInt(u32, r[124..128], 144, .little);
    // Data entries (+128 icon, +144 group)
    std.mem.writeInt(u32, r[128..132], rsrc_rva + 180, .little);
    std.mem.writeInt(u32, r[132..136], @intCast(icon_len), .little);
    std.mem.writeInt(u32, r[144..148], rsrc_rva + 160, .little);
    std.mem.writeInt(u32, r[148..152], 20, .little);
    // GRPICONDIR (+160, 20 bytes)
    std.mem.writeInt(u16, r[160 + 2 ..][0..2], 1, .little); // idType = 1 (icon)
    std.mem.writeInt(u16, r[160 + 4 ..][0..2], 1, .little); // idCount = 1
    r[160 + 6] = 32;
    r[160 + 7] = 32;
    std.mem.writeInt(u16, r[160 + 18 ..][0..2], 1, .little); // nId = 1
    // Icon payload (+180)
    for (0..icon_len) |i| r[180 + i] = @truncate(i *% 31 + 7);
    return buf;
}

fn benchPeIconExtract(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    var ca = CountingAllocator{ .child = gpa };
    const alloc = ca.allocator();
    const scales = [_]u64{ 10, 100, 1_000, 10_000 };
    for (scales) |n| {
        const pe = try buildPeWithIcon(gpa, @intCast(n));
        defer gpa.free(pe);
        const reps: usize = 7;
        const inner_batch: usize = if (n <= 100) 200 else if (n <= 1_000) 50 else 10;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;
        var ac: u64 = 0;
        var ab: u64 = 0;
        var pk: u64 = 0;

        for (0..reps + 1) |r| {
            ca.reset();
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                const b64 = pe_icon.extractIconBase64(alloc, pe) orelse return error.IconExtractFailed;
                acc +%= b64.len +% b64[0];
                alloc.free(b64);
            }
            const dt = nowNs() - t0;
            if (r > 0) {
                samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
                ac = ca.alloc_count / inner_batch;
                ab = ca.alloc_bytes / inner_batch;
                pk = ca.peak_live_bytes;
            }
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "pe_icon_extract", "icon_bytes", n, samples[0..reps], ac, ab, pk, chk);
    }
}

fn benchMsvcrtStrchr(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_n: usize = 100_000;
    const buf = try gpa.alloc(u8, max_n + 1);
    defer gpa.free(buf);
    for (0..max_n) |i| buf[i] = if ((i % 16) == 15) '\n' else @intCast('a' + (i % 26));

    const scales = [_]u64{ 10, 100, 1_000, 10_000, 100_000 };
    for (scales) |n| {
        const len: usize = @intCast(n);
        const saved = buf[len];
        buf[len] = 0;
        defer buf[len] = saved;
        const reps: usize = if (n <= 10_000) 7 else 5;
        const inner_batch: usize = if (n <= 100) 200 else if (n <= 1_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                var p: [*:0]const u8 = @ptrCast(buf.ptr);
                while (msvcrt_str.strchr(p, '\n')) |hit| {
                    acc +%= 1;
                    p = @ptrCast(hit + 1);
                }
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "msvcrt_strchr_lines", "bytes", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchMsvcrtStrpbrk(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_n: usize = 100_000;
    const buf = try gpa.alloc(u8, max_n + 1);
    defer gpa.free(buf);
    const delims = ",;:\t\n =()[]{}";
    for (0..max_n) |i| buf[i] = if ((i % 16) == 15) delims[(i / 16) % delims.len] else @intCast('a' + (i % 26));

    const scales = [_]u64{ 10, 100, 1_000, 10_000, 100_000 };
    for (scales) |n| {
        const len: usize = @intCast(n);
        const saved = buf[len];
        buf[len] = 0;
        defer buf[len] = saved;
        const reps: usize = if (n <= 10_000) 7 else 5;
        const inner_batch: usize = if (n <= 100) 200 else if (n <= 1_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                var p: [*:0]const u8 = @ptrCast(buf.ptr);
                while (msvcrt_str.strpbrk(p, ",;:\t\n =()[]{}")) |hit| {
                    acc +%= hit[0];
                    p = @ptrCast(hit + 1);
                }
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "msvcrt_strpbrk_tokens", "bytes", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchMsvcrtStrtod(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_n: usize = 100_000;
    const buf = try gpa.alloc(u8, max_n + 1);
    defer gpa.free(buf);
    const tok = "3.14159 ";
    for (0..max_n) |i| buf[i] = tok[i % tok.len];

    const scales = [_]u64{ 10, 100, 1_000, 10_000, 100_000 };
    for (scales) |n| {
        const len: usize = @intCast(n);
        const saved = buf[len];
        buf[len] = 0;
        defer buf[len] = saved;
        const reps: usize = if (n <= 10_000) 7 else 5;
        const inner_batch: usize = if (n <= 100) 100 else if (n <= 1_000) 10 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var sum: f64 = 0;
            for (0..inner_batch) |_| {
                var off: usize = 0;
                while (off + 8 <= len) : (off += 8) {
                    sum += msvcrt_str.strtod(@ptrCast(buf.ptr + off), null);
                }
            }
            const dt = nowNs() - t0;
            var acc: u64 = @bitCast(sum);
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "msvcrt_strtod_csv", "bytes", n, samples[0..reps], 0, 0, 0, chk);
    }
}

fn benchTextEqlIgnoreCaseName(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const max_n: usize = 1_000_000;
    const a = try gpa.alloc(u8, max_n);
    defer gpa.free(a);
    const b = try gpa.alloc(u8, max_n);
    defer gpa.free(b);
    for (0..max_n) |i| {
        const ch: u8 = @intCast('A' + (i % 26));
        a[i] = ch;
        b[i] = ch + 32;
    }

    const scales = [_]u64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000 };
    for (scales) |n| {
        const len: usize = @intCast(n);
        const reps: usize = if (n <= 10_000) 7 else 5;
        const inner_batch: usize = if (n <= 100) 500 else if (n <= 10_000) 20 else 1;
        var samples: [7]u64 = undefined;
        var chk: u64 = 0;

        for (0..reps + 1) |r| {
            const t0 = nowNs();
            var acc: u64 = 0;
            for (0..inner_batch) |_| {
                // Mix of equal-length case-fold match + same-prefix length-mismatch
                if (text_utils.eqlIgnoreCaseName(a[0..len], b[0..len])) acc +%= 1;
                if (len > 1 and text_utils.eqlIgnoreCaseName(a[0..len], b[0 .. len - 1])) acc +%= 2;
            }
            const dt = nowNs() - t0;
            if (r > 0) samples[r - 1] = @max(@as(u64, 1), dt / inner_batch);
            std.mem.doNotOptimizeAway(&acc);
            chk = acc;
        }
        try emitRow(out, gpa, "text_eql_ignore_case_name", "bytes", n, samples[0..reps], 0, 0, 0, chk);
    }
}

pub fn main(init: std.process.Init) !void {
    runtime.init(init.io, std.heap.page_allocator, init.minimal.environ);
    const gpa = std.heap.smp_allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try benchX86Alu(&out, gpa);
    try benchX86RepMovsb(&out, gpa);
    try benchX86RepStosd(&out, gpa);
    try benchGdiBlitScaled(&out, gpa);
    try benchD3d7Rasterize(&out, gpa);
    try benchDisplayUnpack32(&out, gpa);
    try benchUnicaseAnsiLower(&out, gpa);
    try benchTextEqlWideCi(&out, gpa);
    try benchJsonEscape(&out, gpa);
    try benchDialogParser(&out, gpa);
    try benchMenuParser(&out, gpa);
    try benchBatEnv(&out, gpa);
    try benchJitCompile(&out, gpa);
    try benchWebUiDirtyRect(&out, gpa);
    try benchWebUiDirtySplit(&out, gpa);
    try benchPeIconExtract(&out, gpa);
    try benchMsvcrtStrchr(&out, gpa);
    try benchMsvcrtStrpbrk(&out, gpa);
    try benchMsvcrtStrtod(&out, gpa);
    try benchTextEqlIgnoreCaseName(&out, gpa);

    var stdout_buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &stdout_buf);
    try w.interface.writeAll(out.items);
    try w.interface.flush();
}
`;

interface BenchSpec {
  title: string;
  unit: string;
  project_up_to: number;
  na_reason: string | null;
  model_family: "linear" | "auto";
}

interface RawHarnessRow {
  bench: string;
  unit: string;
  n: number;
  ns: number[];
  alloc_count: number;
  alloc_bytes: number;
  peak_live_bytes: number;
  checksum: number;
}

interface MeasuredMetrics {
  samples: number;
  min_ns: number;
  p50_ns: number;
  max_ns: number;
  iqr_ns: number;
  ns_per_op: number;
  ops_per_sec: number;
  alloc_count: number;
  alloc_bytes: number;
  peak_live_bytes: number;
  checksum: number;
}

interface MeasuredOutputRow extends MeasuredMetrics {
  n: number;
  label: "M";
}

interface ProjectedOutputRow {
  n: number;
  label: "P";
  p50_ns: number;
  ns_per_op: number;
  ops_per_sec: number;
}

interface NaOutputRow {
  n: number;
  label: "N/A";
  reason: string;
}

type ScalingRow = MeasuredOutputRow | ProjectedOutputRow | NaOutputRow;

interface FitInfo {
  model: string;
  exponent: number;
  fit_range: [number, number];
  holdout_rel_err_pct: number | null;
  assumptions: string;
}

interface BenchmarkReport {
  title: string;
  unit: string;
  fit: FitInfo;
  rows: ScalingRow[];
}

// Metadata per benchmark: scaling limits & explicit N/A reasons above cap
const BENCH_SPECS: Record<string, BenchSpec> = {
  x86_interp_alu: {
    title: "x86 Interpreter ALU + Branch Loop",
    unit: "guest_insns",
    project_up_to: 10 ** 11,
    na_reason: null,
    model_family: "linear",
  },
  x86_rep_movsb: {
    title: "x86 Interpreter REP MOVSB",
    unit: "bytes",
    project_up_to: 10 ** 9,
    na_reason: "Exceeds 32-bit guest 4 GiB virtual address space (src + dst)",
    model_family: "linear",
  },
  x86_rep_stosd: {
    title: "x86 Interpreter REP STOSD",
    unit: "bytes",
    project_up_to: 10 ** 9,
    na_reason: "Exceeds 32-bit guest 4 GiB virtual address space",
    model_family: "linear",
  },
  gdi_blit_dib_scaled: {
    title: "GDI blitDIBScaled (32bpp 2x Scale)",
    unit: "output_pixels",
    project_up_to: 10 ** 11,
    na_reason: null,
    model_family: "auto", // baseline is O(H^2 + W*H) -> linear in pixels
  },
  d3d7_rasterize_tri: {
    title: "D3D7 Software Triangle Rasterizer (Gouraud + Z)",
    unit: "rasterized_pixels",
    project_up_to: 10 ** 11,
    na_reason: null,
    model_family: "linear",
  },
  display_unpack32: {
    title: "Display Surface unpack32Block (BGRA->Opaque)",
    unit: "pixels",
    project_up_to: 10 ** 11,
    na_reason: null,
    model_family: "linear",
  },
  unicase_ansi_lower: {
    title: "CP1252 Case Folding (toLowerAnsiByte)",
    unit: "bytes",
    project_up_to: 10 ** 11,
    na_reason: null,
    model_family: "linear",
  },
  text_eql_wide_ci: {
    title: "UTF-16 Case-Insensitive Compare (eqlWideIgnoreCase)",
    unit: "utf16_units",
    project_up_to: 10 ** 11,
    na_reason: null,
    model_family: "linear",
  },
  json_escape: {
    title: "JSON String Escaping (jsonEscapeAppend)",
    unit: "bytes",
    project_up_to: 10 ** 9,
    na_reason: "Single output string exceeds 4 GiB working-memory cap",
    model_family: "linear",
  },
  dialog_parser: {
    title: "PE DLGTEMPLATE Parser (parseDialogData)",
    unit: "controls",
    project_up_to: 10 ** 4,
    na_reason: "Win32 DLGTEMPLATE cdit field is u16 (max 65,535 controls)",
    model_family: "linear",
  },
  menu_parser: {
    title: "PE Menu Resource Parser (parseMenuResource)",
    unit: "menu_items",
    project_up_to: 10 ** 8,
    na_reason: "Exceeds practical PE resource section / JSON output memory limit",
    model_family: "linear",
  },
  bat_env_expand: {
    title: "Batch Env Init & Variable Expansion (BatEnv)",
    unit: "variables",
    project_up_to: 10 ** 6,
    na_reason: "Exceeds OS/Win32 environment block size limits above 10^6 variables",
    model_family: "auto", // detects O(N^2) vs O(N)
  },
  jit_compile_block: {
    title: "x86-to-WASM JIT Block Compiler",
    unit: "x86_insns",
    project_up_to: 10 ** 11,
    na_reason: null,
    model_family: "linear",
  },
  web_ui_dirty_rect: {
    title: "Web UI Dirty-Rect Frame Diff + Swizzle (10% rect)",
    unit: "pixels",
    project_up_to: 10 ** 9,
    na_reason: "Single 32-bit BGRA framebuffer exceeds 4 GiB cap above 10^9 pixels",
    model_family: "linear",
  },
  web_ui_dirty_split: {
    title: "Web UI Dirty-Rect Frame Diff (2-Corner Split)",
    unit: "pixels",
    project_up_to: 10 ** 9,
    na_reason: "Single 32-bit BGRA framebuffer exceeds 4 GiB cap above 10^9 pixels",
    model_family: "linear",
  },
  pe_icon_extract: {
    title: "PE Desktop Icon Extraction (extractIconBase64)",
    unit: "icon_bytes",
    project_up_to: 10 ** 4,
    na_reason: "Capped at max_desktop_icon_bytes (64 KiB) by security budget",
    model_family: "linear",
  },
  msvcrt_strchr_lines: {
    title: "MSVCRT strchr Line Scan Loop",
    unit: "bytes",
    project_up_to: 10 ** 9,
    na_reason: "Exceeds 32-bit guest 4 GiB virtual address space",
    model_family: "auto",
  },
  msvcrt_strpbrk_tokens: {
    title: "MSVCRT strpbrk Delimiter Token Scan",
    unit: "bytes",
    project_up_to: 10 ** 9,
    na_reason: "Exceeds 32-bit guest 4 GiB virtual address space",
    model_family: "auto",
  },
  msvcrt_strtod_csv: {
    title: "MSVCRT strtod Numeric Prefix Loop",
    unit: "bytes",
    project_up_to: 10 ** 9,
    na_reason: "Exceeds 32-bit guest 4 GiB virtual address space",
    model_family: "auto",
  },
  text_eql_ignore_case_name: {
    title: "Filename Case-Insensitive Compare (eqlIgnoreCaseName)",
    unit: "bytes",
    project_up_to: 10 ** 9,
    na_reason: "Single filename/string exceeds 4 GiB working-memory cap",
    model_family: "linear",
  },
};

function roundTo(value: number, digits: number): number {
  const factor = 10 ** digits;
  return Math.round(value * factor) / factor;
}

function fmean(values: number[]): number {
  let sum = 0;
  for (const v of values) sum += v;
  return sum / values.length;
}

function median(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  if (sorted.length % 2 === 1) {
    return sorted[mid];
  }
  return (sorted[mid - 1] + sorted[mid]) / 2;
}

/**
 * Build full 12-row 10^0..10^11 scaling table with M/P/N/A labels and validated complexity fit.
 */
function fitAndProject(measured: Map<number, MeasuredMetrics>, spec: BenchSpec): [ScalingRow[], FitInfo] {
  // Use the upper measured decade points (n >= 100) for asymptotic model fitting,
  // holding out the largest measured point to report true out-of-sample error.
  let pts: [number, number][] = Array.from(measured.entries())
    .filter(([n]) => n >= 100)
    .map(([n, row]): [number, number] => [n, Number(row.p50_ns)])
    .sort((a, b) => a[0] - b[0]);
  if (pts.length < 2) {
    pts = Array.from(measured.entries())
      .map(([n, row]): [number, number] => [n, Number(row.p50_ns)])
      .sort((a, b) => a[0] - b[0]);
  }

  // Fit log-log power law: log(t) = a + b * log(n) (where b ~ 1.0 => O(N), b ~ 2.0 => O(N^2))
  function fitPowerLaw(train: [number, number][]): [number, number] {
    const xs = train.map(([n]) => Math.log(n));
    const ys = train.map(([, t]) => Math.log(Math.max(t, 1.0)));
    const mx = fmean(xs);
    const my = fmean(ys);
    let denom = 0;
    for (const x of xs) denom += (x - mx) ** 2;
    if (denom === 0) {
      return [my, 1.0];
    }
    let numer = 0;
    for (let i = 0; i < xs.length; i++) {
      numer += (xs[i] - mx) * (ys[i] - my);
    }
    const b = numer / denom;
    const a = my - b * mx;
    return [a, b];
  }

  let holdoutErrPct: number | null = null;
  if (pts.length >= 3) {
    const [aTr, bTr] = fitPowerLaw(pts.slice(0, -1));
    const [nHo, yHo] = pts[pts.length - 1];
    const predHo = Math.exp(aTr + bTr * Math.log(nHo));
    holdoutErrPct = roundTo((Math.abs(predHo - yHo) / Math.max(yHo, 1.0)) * 100.0, 2);
  }

  // Final model anchored on the upper tail (last 3 measured points) so cache-resident
  // small points do not skew large-scale projections.
  const tail = pts.length >= 3 ? pts.slice(-3) : pts;
  const [aAll, bAll] = fitPowerLaw(tail);

  let predict: (n: number) => number;
  let modelDesc: string;

  if (spec.model_family === "linear") {
    // Anchor slope to exact O(N) using median ns/op of the last 2 measured points
    // unless exponent clearly exceeds 1.35 (nonlinear).
    if (bAll < 1.35) {
      const rate = median(tail.slice(-2).map(([n, y]) => y / n));
      predict = (n: number) => rate * n;
      modelDesc = `O(N): ${rate.toFixed(3)} ns/op (power-law exponent b=${bAll.toFixed(3)})`;
    } else {
      predict = (n: number) => Math.exp(aAll + bAll * Math.log(n));
      modelDesc = `O(N^${bAll.toFixed(2)}): exp(${aAll.toFixed(3)}) * N^${bAll.toFixed(3)}`;
    }
  } else {
    predict = (n: number) => Math.exp(aAll + bAll * Math.log(n));
    const complexity = bAll >= 1.7 ? "O(N^2)" : bAll >= 1.15 ? "O(N log N)" : "O(N)";
    modelDesc = `${complexity} fit: exp(${aAll.toFixed(3)}) * N^${bAll.toFixed(3)}`;
  }

  const maxProj = spec.project_up_to;
  const naReason = spec.na_reason;
  const minMeasured = Math.min(...measured.keys());
  const rows: ScalingRow[] = [];

  for (const n of POWERS) {
    const m = measured.get(n);
    if (m !== undefined) {
      rows.push({
        n,
        label: "M",
        ...m,
      });
    } else if (n < minMeasured) {
      rows.push({
        n,
        label: "N/A",
        reason: `Minimum block size is ${minMeasured} ${spec.unit}`,
      });
    } else if (n <= maxProj) {
      const predNs = predict(n);
      rows.push({
        n,
        label: "P",
        p50_ns: roundTo(predNs, 2),
        ns_per_op: roundTo(predNs / n, 4),
        ops_per_sec: roundTo((n * 1e9) / Math.max(predNs, 1.0), 2),
      });
    } else {
      rows.push({
        n,
        label: "N/A",
        reason: String(naReason ?? "Outside validated projection range"),
      });
    }
  }

  const fitInfo: FitInfo = {
    model: modelDesc,
    exponent: roundTo(bAll, 4),
    fit_range: [tail[0][0], tail[tail.length - 1][0]],
    holdout_rel_err_pct: holdoutErrPct,
    assumptions: "Steady-state throughput beyond L2/L3 cache transitions; single-threaded; ReleaseSafe.",
  };

  return [rows, fitInfo];
}

async function compileAndRunScaling(sourceDir: string, outJson: string, label: string): Promise<void> {
  const scratchDir = join(REPO_ROOT, ".scratch");
  mkdirSync(scratchDir, { recursive: true });
  const tmp = mkdtempSync(join(scratchDir, "zine-scaling-"));

  try {
    const srcCopy = join(tmp, "src");
    cpSync(join(sourceDir, "src"), srcCopy, { recursive: true });
    // Expose internal web_ui frame diff helpers ONLY in the temp copy so the
    // harness benchmarks real production code without mutating tracked src/.
    const webUiCopy = join(srcCopy, "gui", "web_ui.zig");
    if (existsSync(webUiCopy)) {
      let webSrc = readFileSync(webUiCopy, "utf8");
      webSrc = webSrc.replace(/\nconst DirtyFrame = struct\b/, "\npub const DirtyFrame = struct");
      webSrc = webSrc.replace(/\nconst DirtyBatch = struct\b/, "\npub const DirtyBatch = struct");
      webSrc = webSrc.replace(/\nfn encodeDirtyFrames\(/, "\npub fn encodeDirtyFrames(");
      webSrc = webSrc.replace(/\nfn encodeDirtyFrame\(/, "\npub fn encodeDirtyFrame(");
      webSrc = webSrc.replace(/\nfn copyAndSwizzleBgraToRgba\(/, "\npub fn copyAndSwizzleBgraToRgba(");
      writeFileSync(webUiCopy, webSrc);
    }

    await Bun.write(join(srcCopy, "_bench_scaling.zig"), ZIG_HARNESS);
    // Provide minimal build_options module matching default native build
    await Bun.write(
      join(srcCopy, "_bench_opts.zig"),
      "pub const use_fltk = false;\n" +
        "pub const enable_browser_ui = false;\n" +
        "pub const embed_stubs = true;\n" +
        "pub const enable_jit_host = false;\n",
    );
    // Synthesize web_assets stub module matching web_asset_paths.zig entries
    let webAssetsStub = 'pub const index_html: []const u8 = "";\n';
    const assetPathsFile = join(srcCopy, "gui", "web_asset_paths.zig");
    if (existsSync(assetPathsFile)) {
      const assetSrc = readFileSync(assetPathsFile, "utf8");
      for (const m of assetSrc.matchAll(/\.path\s*=\s*"([^"]+)"/g)) {
        const p = m[1]!;
        webAssetsStub += `pub const @"${p}": []const u8 = "";\n`;
        webAssetsStub += `pub const @"${p}_digest": [32]u8 = @splat(0);\n`;
        webAssetsStub += `pub const @"${p}_source_digest": [32]u8 = @splat(0);\n`;
        webAssetsStub += `pub const @"${p}_gzip": []const u8 = "";\n`;
        webAssetsStub += `pub const @"${p}_gzip_digest": [32]u8 = @splat(0);\n`;
      }
    }
    await Bun.write(join(srcCopy, "_bench_web_assets.zig"), webAssetsStub);
    await Bun.write(
      join(srcCopy, "_bench_win2kcss.zig"),
      "pub const File = struct { path: []const u8, bytes: []const u8, content_type: []const u8 };\n" +
        "pub const files = [_]File{};\n",
    );

    const binPath = join(tmp, "bench_scaling");
    const cmd = [
      "zig",
      "build-exe",
      "-OReleaseSafe",
      "-lc",
      `-femit-bin=${binPath}`,
      "--dep",
      "build_options",
      "--dep",
      "web_assets",
      "--dep",
      "win2kcss",
      `-Mroot=${join(srcCopy, "_bench_scaling.zig")}`,
      `-Mbuild_options=${join(srcCopy, "_bench_opts.zig")}`,
      `-Mweb_assets=${join(srcCopy, "_bench_web_assets.zig")}`,
      `-Mwin2kcss=${join(srcCopy, "_bench_win2kcss.zig")}`,
    ];

    const buildProc = Bun.spawnSync(cmd, {
      cwd: REPO_ROOT,
      stdout: "inherit",
      stderr: "inherit",
    });
    if (buildProc.exitCode !== 0) {
      throw new Error(`Command failed with exit code ${buildProc.exitCode}: ${cmd.join(" ")}`);
    }

    const proc = Bun.spawnSync([binPath], {
      stdout: "pipe",
      stderr: "pipe",
      timeout: 300_000,
    });
    if (proc.exitCode !== 0) {
      const stderrText = proc.stderr.toString();
      throw new Error(`bench_scaling failed with exit code ${proc.exitCode}${stderrText ? `:\n${stderrText}` : ""}`);
    }

    const grouped = new Map<string, Map<number, MeasuredMetrics>>();
    for (const line of proc.stdout.toString().split(/\r?\n/)) {
      if (!line.trim()) continue;
      const row = JSON.parse(line) as RawHarnessRow;
      const nsVals = row.ns.map((x) => Math.trunc(x)).sort((a, b) => a - b);
      const p50 = median(nsVals);
      const n = Math.trunc(row.n);
      const q1 = nsVals[Math.floor(nsVals.length / 4)];
      const q3 = nsVals[Math.floor((nsVals.length * 3) / 4)];

      let benchMap = grouped.get(row.bench);
      if (!benchMap) {
        benchMap = new Map<number, MeasuredMetrics>();
        grouped.set(row.bench, benchMap);
      }
      benchMap.set(n, {
        samples: nsVals.length,
        min_ns: nsVals[0],
        p50_ns: roundTo(p50, 2),
        max_ns: nsVals[nsVals.length - 1],
        iqr_ns: roundTo(q3 - q1, 2),
        ns_per_op: roundTo(p50 / n, 4),
        ops_per_sec: roundTo((n * 1e9) / Math.max(p50, 1.0), 2),
        alloc_count: Math.trunc(row.alloc_count),
        alloc_bytes: Math.trunc(row.alloc_bytes),
        peak_live_bytes: Math.trunc(row.peak_live_bytes),
        checksum: Math.trunc(row.checksum),
      });
    }

    const benchmarks: Record<string, BenchmarkReport> = {};
    for (const [benchName, spec] of Object.entries(BENCH_SPECS)) {
      const benchData = grouped.get(benchName);
      if (!benchData) continue;
      const [rows, fit] = fitAndProject(benchData, spec);
      benchmarks[benchName] = {
        title: spec.title,
        unit: spec.unit,
        fit,
        rows,
      };
    }

    const revProc = Bun.spawnSync(["git", "rev-parse", "HEAD"], {
      cwd: sourceDir,
      stdout: "pipe",
      stderr: "pipe",
    });
    const rev = revProc.stdout.toString().trim();

    const report = {
      label,
      git_rev: rev,
      optimize: "ReleaseSafe",
      timestamp_utc: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"),
      benchmarks,
    };

    mkdirSync(dirname(outJson), { recursive: true });
    await Bun.write(outJson, JSON.stringify(report, null, 2) + "\n");

    console.log(`Wrote 12-point scaling report (${Object.keys(benchmarks).length} benchmarks) to ${outJson}`);
    for (const [name, b] of Object.entries(benchmarks)) {
      const mRows = b.rows.filter((r): r is MeasuredOutputRow => r.label === "M");
      const top = mRows[mRows.length - 1];
      const exp = Math.round(Math.log10(top.n)).toString().padStart(2, " ");
      const p50Ms = (top.p50_ns / 1e6).toFixed(3).padStart(8, " ");
      const nsPerOp = top.ns_per_op.toFixed(3).padStart(8, " ");
      const allocs = String(top.alloc_count).padStart(7, " ");
      console.log(
        `  ${name.padEnd(22, " ")} max_M=10^${exp}  p50=${p50Ms} ms  ns/op=${nsPerOp}  allocs=${allocs}  fit=${b.fit.model}`,
      );
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

function printHelp(): void {
  console.log(
    `usage: bench_scaling.ts [-h] [--source-dir SOURCE_DIR] --out OUT [--label LABEL]\n\n` +
      `${DESCRIPTION}\n\n` +
      `options:\n` +
      `  -h, --help            show this help message and exit\n` +
      `  --source-dir SOURCE_DIR\n` +
      `                        Repo or worktree containing src/ (default: ${REPO_ROOT})\n` +
      `  --out OUT             Output JSON path\n` +
      `  --label LABEL         Report label (default: baseline)`,
  );
}

interface CliArgs {
  sourceDir: string;
  out: string;
  label: string;
}

function parseCliArgs(argv: string[]): CliArgs {
  let sourceDir = REPO_ROOT;
  let out: string | undefined;
  let label = "baseline";

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "-h" || arg === "--help") {
      printHelp();
      process.exit(0);
    } else if (arg === "--source-dir") {
      if (i + 1 >= argv.length) {
        console.error("error: argument --source-dir: expected one argument");
        process.exit(2);
      }
      sourceDir = argv[++i];
    } else if (arg.startsWith("--source-dir=")) {
      sourceDir = arg.slice("--source-dir=".length);
    } else if (arg === "--out") {
      if (i + 1 >= argv.length) {
        console.error("error: argument --out: expected one argument");
        process.exit(2);
      }
      out = argv[++i];
    } else if (arg.startsWith("--out=")) {
      out = arg.slice("--out=".length);
    } else if (arg === "--label") {
      if (i + 1 >= argv.length) {
        console.error("error: argument --label: expected one argument");
        process.exit(2);
      }
      label = argv[++i];
    } else if (arg.startsWith("--label=")) {
      label = arg.slice("--label=".length);
    } else {
      console.error(`error: unrecognized argument: ${arg}`);
      process.exit(2);
    }
  }

  if (!out) {
    console.error("error: the following arguments are required: --out");
    process.exit(2);
  }

  return {
    sourceDir: resolve(sourceDir),
    out: resolve(out),
    label,
  };
}

async function main(): Promise<void> {
  const args = parseCliArgs(Bun.argv.slice(2));
  await compileAndRunScaling(args.sourceDir, args.out, args.label);
}

await main();
