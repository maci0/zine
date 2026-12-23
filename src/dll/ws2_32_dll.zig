//! WS2_32.dll export definitions

const w32cc = @import("win32").calling_convention;

comptime {
    _ = @import("winsock_common.zig");

    @export(&inet_addr, .{ .name = "inet_addr" });
}

fn inet_addr(cp: usize) callconv(w32cc.WINAPI) u32 {
    if (cp == 0) return 0xFFFFFFFF; // INADDR_NONE
    const str = @as([*:0]const u8, @ptrFromInt(cp));
    var result: u32 = 0;
    var octet: u32 = 0;
    var dots: u32 = 0;
    var i: usize = 0;
    while (str[i] != 0) : (i += 1) {
        if (str[i] == '.') {
            if (dots >= 3 or octet > 255) return 0xFFFFFFFF;
            result |= octet << @intCast(dots * 8);
            octet = 0;
            dots += 1;
        } else if (str[i] >= '0' and str[i] <= '9') {
            octet = octet * 10 + (str[i] - '0');
        } else return 0xFFFFFFFF;
    }
    if (dots != 3 or octet > 255) return 0xFFFFFFFF;
    result |= octet << 24;
    return result;
}
