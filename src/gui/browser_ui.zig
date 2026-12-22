//! Browser WASM UI bridge (`-Dbrowser_ui=true` on wasm32/wasm64).
//!
//! Declares lightweight `extern "zine_ui"` host imports only when compiled for
//! WASM with `-Dbrowser_ui=true`. Plain WASI CLI builds (`wasmtime`) and native
//! builds keep zero extra imports; every function becomes a no-op at comptime.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const renderer = @import("renderer.zig");

pub const enabled: bool = builtin.target.cpu.arch.isWasm() and
    @hasDecl(build_options, "enable_browser_ui") and
    build_options.enable_browser_ui;

const Host = if (enabled) struct {
    extern "zine_ui" fn zine_ui_set_resolution(w: u32, h: u32) void;
    extern "zine_ui" fn zine_ui_present_frame(ptr: [*]const u8, w: u32, h: u32) void;
    extern "zine_ui" fn zine_ui_set_title(ptr: [*]const u8, len: u32) void;
    extern "zine_ui" fn zine_ui_set_audio_format(rate: u32, channels: u32, bits: u32) void;
    extern "zine_ui" fn zine_ui_push_audio(ptr: [*]const u8, len: u32) void;
    extern "zine_ui" fn zine_ui_poll_event(out: [*]i32) u32;
    extern "zine_ui" fn zine_ui_sleep_ms(ms: u32) void;
} else struct {};

/// Event kinds returned by `zine_ui_poll_event`.
pub const EVENT_NONE: u32 = 0;
pub const EVENT_KEY: u32 = 1; // out[0] = vk, out[1] = is_down (0/1)
pub const EVENT_MOUSE: u32 = 2; // out[0] = msg_id, out[1] = x, out[2] = y
pub const EVENT_CLOSE: u32 = 3;

pub fn init() void {}

pub fn setResolution(w: u32, h: u32) void {
    if (comptime !enabled) return;
    Host.zine_ui_set_resolution(w, h);
}

pub fn pushFrame() void {
    if (comptime !enabled) return;
    const w = renderer.frameWidth();
    const h = renderer.frameHeight();
    const needed = @as(usize, w) * @as(usize, h) * 4;
    if (w == 0 or h == 0 or needed > renderer.global_framebuf.len) return;
    Host.zine_ui_present_frame(renderer.global_framebuf.ptr, w, h);
}

pub fn setTitle(title: []const u8) void {
    if (comptime !enabled) return;
    Host.zine_ui_set_title(title.ptr, @intCast(title.len));
}

pub fn setAudioFormat(sample_rate: u32, channels: u16, bits_per_sample: u16) void {
    if (comptime !enabled) return;
    Host.zine_ui_set_audio_format(sample_rate, channels, bits_per_sample);
}

pub fn pushAudio(data: []const u8) void {
    if (comptime !enabled) return;
    if (data.len == 0) return;
    Host.zine_ui_push_audio(data.ptr, @intCast(data.len));
}

/// Drains queued input events from the browser host and dispatches them into
/// `renderer`'s shared keyboard/mouse state and Win32 callbacks.
pub fn pollEvents() void {
    if (comptime !enabled) return;

    var ev: [4]i32 = .{ 0, 0, 0, 0 };
    var count: usize = 0;
    while (count < 64) : (count += 1) {
        const kind = Host.zine_ui_poll_event(&ev);
        if (kind == EVENT_NONE) break;
        dispatchEvent(kind, ev);
    }
}

pub fn dispatchEvent(kind: u32, ev: [4]i32) void {
    switch (kind) {
        EVENT_KEY => {
            const vk: usize = @intCast(@as(u32, @bitCast(ev[0])) & 0xFF);
            const is_down = ev[1] != 0;
            renderer.input_mutex.lock();
            renderer.keyboard_state[vk] = if (is_down) 0x80 else 0x00;
            renderer.input_mutex.unlock();
            if (renderer.on_key_event) |cb| cb(vk, is_down);
        },
        EVENT_MOUSE => {
            const msg_id: u32 = @bitCast(ev[0]);
            const x = ev[1];
            const y = ev[2];
            renderer.input_mutex.lock();
            renderer.last_mouse_x = x;
            renderer.last_mouse_y = y;
            renderer.input_mutex.unlock();
            if (renderer.on_mouse_event) |cb| cb(msg_id, x, y);
        },
        EVENT_CLOSE => {
            if (renderer.on_close) |cb| cb();
        },
        else => {},
    }
}

pub fn sleepMs(ms: u32) void {
    if (comptime !enabled) return;
    Host.zine_ui_sleep_ms(ms);
}

test "browser_ui dispatchEvent updates keyboard_state and last_mouse coordinates" {
    const prev_vk = renderer.keyboard_state[0x41];
    const prev_x = renderer.last_mouse_x;
    const prev_y = renderer.last_mouse_y;
    const prev_key_cb = renderer.on_key_event;
    const prev_mouse_cb = renderer.on_mouse_event;
    defer {
        renderer.keyboard_state[0x41] = prev_vk;
        renderer.last_mouse_x = prev_x;
        renderer.last_mouse_y = prev_y;
        renderer.on_key_event = prev_key_cb;
        renderer.on_mouse_event = prev_mouse_cb;
    }

    renderer.on_key_event = null;
    renderer.on_mouse_event = null;

    dispatchEvent(EVENT_KEY, .{ 0x41, 1, 0, 0 });
    try std.testing.expectEqual(@as(u8, 0x80), renderer.keyboard_state[0x41]);
    dispatchEvent(EVENT_KEY, .{ 0x41, 0, 0, 0 });
    try std.testing.expectEqual(@as(u8, 0x00), renderer.keyboard_state[0x41]);

    dispatchEvent(EVENT_MOUSE, .{ 0x0200, 123, 456, 0 });
    try std.testing.expectEqual(@as(i32, 123), renderer.last_mouse_x);
    try std.testing.expectEqual(@as(i32, 456), renderer.last_mouse_y);
}
