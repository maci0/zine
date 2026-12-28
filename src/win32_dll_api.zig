//! Re-export of win32 stub modules for DLL builds.
//! This file exists at the src/ level so Zig's module system can reach
//! all win32 submodules. DLL entry points in src/dll/ import this via
//! the named module "win32" configured in build.zig.

pub const msvcrt = struct {
    pub const string = @import("win32/msvcrt/string.zig");
    pub const mem = @import("win32/msvcrt/mem.zig");
    pub const path = @import("win32/msvcrt/path.zig");
    pub const time = @import("win32/msvcrt/time.zig");
    pub const misc = @import("win32/msvcrt/misc.zig");
};

pub const kernel32 = struct {
    pub const file = @import("win32/kernel32/file.zig");
    pub const console = @import("win32/kernel32/console.zig");
    pub const process = @import("win32/kernel32/process.zig");
    pub const sync = @import("win32/kernel32/sync.zig");
    pub const sysinfo = @import("win32/kernel32/sysinfo.zig");
    pub const path = @import("win32/kernel32/path.zig");
};

pub const advapi32 = @import("win32/advapi32.zig");

pub const user32 = struct {
    pub const class = @import("win32/user32/class.zig");
    pub const window = @import("win32/user32/window.zig");
    pub const message = @import("win32/user32/message.zig");
    pub const resource = @import("win32/user32/resource.zig");
};

pub const gdi32 = struct {
    pub const drawing = @import("win32/gdi32/drawing.zig");
    pub const object = @import("win32/gdi32/object.zig");
    pub const dc = @import("win32/gdi32/dc.zig");
    pub const shape = @import("win32/gdi32/shape.zig");
};

pub const shell32 = @import("win32/shell32.zig");

pub const ole32 = @import("win32/ole32.zig");

pub const winmm = struct {
    pub const multimedia = @import("win32/winmm/multimedia.zig");
};

pub const comctl32 = @import("win32/comctl32.zig");

pub const comdlg32 = @import("win32/comdlg32.zig");

pub const ntdll = @import("win32/ntdll.zig");

pub const mss32 = struct {
    pub const miles = @import("win32/mss32/miles.zig");
};

pub const cards = @import("win32/cards.zig");
pub const icmp = @import("win32/icmp.zig");
pub const imm32 = @import("win32/imm32.zig");
pub const mag_hook = @import("win32/mag_hook.zig");
pub const imagehlp = @import("win32/imagehlp.zig");
pub const msacm32 = @import("win32/msacm32.zig");
pub const msimg32 = @import("win32/msimg32.zig");
pub const msswch = @import("win32/msswch.zig");
pub const oleaut32 = @import("win32/oleaut32.zig");
pub const mspdb60 = @import("win32/mspdb60.zig");
pub const nddeapi = @import("win32/nddeapi.zig");
pub const rpcrt4 = @import("win32/rpcrt4.zig");
pub const setupapi = @import("win32/setupapi.zig");
pub const shlwapi = @import("win32/shlwapi.zig");
pub const vdmdbg = @import("win32/vdmdbg.zig");
pub const version = @import("win32/version.zig");
pub const winspool = @import("win32/winspool.zig");
pub const winsock = @import("win32/ws2_32/winsock.zig");

pub const calling_convention = @import("./calling_convention.zig");
pub const shared = @import("win32/shared.zig");
