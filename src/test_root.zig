//! Unified test root: imports all modules that contain embedded tests.
//! This avoids "import of file outside module path" errors that occur
//! when running zig test on individual files under subdirectories.

comptime {
    _ = @import("win32/ole32/com.zig");
    _ = @import("win32/ole32/wmi.zig");
    _ = @import("win32/d3d8.zig");
    _ = @import("win32/dinput.zig");
    _ = @import("win32/shared.zig");
    _ = @import("win32/user32/message.zig");
    _ = @import("win32/user32/window.zig");
    _ = @import("win32/kernel32/mem.zig");
    _ = @import("./calling_convention.zig");
    _ = @import("win32/user32/format.zig");
    _ = @import("win32/user32/input.zig");
    _ = @import("x86/compat_abi.zig");
    _ = @import("x86/compat_thunks.zig");
    // x86 interpreter tests
    _ = @import("x86/flags.zig");
    _ = @import("x86/memory.zig");
    _ = @import("x86/fpu.zig");
    _ = @import("x86/host_math.zig");
    _ = @import("x86/cpu.zig");
    _ = @import("x86/decoder.zig");
    _ = @import("x86/decode_cache.zig");
    _ = @import("x86/block_cache/tests.zig");
    _ = @import("x86/native_jit/tests.zig");
    _ = @import("x86/aarch64_jit/tests.zig");
    _ = @import("x86/exception.zig");
    _ = @import("x86/execute.zig");
    _ = @import("x86/sse.zig");
    _ = @import("x86/thunks.zig");

    // JIT compiler tests
    _ = @import("jit/compiler.zig");
    _ = @import("jit/host.zig");
    _ = @import("jit/lowering_test.zig");

    // Loader tests
    _ = @import("loader/json_utils.zig");
    _ = @import("loader/menu_parser.zig");
    _ = @import("loader/dialog_parser.zig");
    _ = @import("loader/module.zig");
    _ = @import("loader/registry.zig");
    _ = @import("loader/loader.zig");
    _ = @import("loader/env.zig");
    _ = @import("loader/icon_parser.zig");
    _ = @import("win32/gdi32/state.zig");

    // Profiler tests
    _ = @import("profiler.zig");

    // Fuzz harness regression tests (seed corpus + mutation replay)
    _ = @import("fuzz/replay.zig");
    _ = @import("fuzz/pool.zig");
    _ = @import("fuzz/seed.zig");

    // Core utility tests
    _ = @import("clispec.zig");
    _ = @import("update.zig");
    _ = @import("patch_macos_lowmem.zig");
    _ = @import("fuzz/update.zig");
    _ = @import("config.zig");
    _ = @import("sandbox.zig");
    _ = @import("trace.zig");
    _ = @import("runtime.zig");
    _ = @import("log.zig");
    _ = @import("path_utils.zig");
    _ = @import("text_utils.zig");
    _ = @import("nfd.zig");
    _ = @import("bat.zig");
    _ = @import("pe.zig");
    _ = @import("runner.zig");
    _ = @import("gui/fltk_ui.zig");
    _ = @import("gui/font_sheet.zig");
    _ = @import("gui/web_ui.zig");
    _ = @import("gui/browser_ui.zig");

    // Core + Win32 stub tests
    _ = @import("ansi.zig");
    _ = @import("unicase.zig");
    _ = @import("win32/user32.zig");
    _ = @import("win32/host_io.zig");
    _ = @import("win32/comdlg32/dialogs.zig");
    _ = @import("win32/comdlg32/file_browser.zig");
    _ = @import("win32/cards.zig");
    _ = @import("win32/civil_time.zig");
    _ = @import("win32/kernel32.zig");
    _ = @import("win32/kernel32/error.zig");
    _ = @import("win32/kernel32/resource.zig");
    _ = @import("win32/kernel32/time.zig");
    _ = @import("win32/kernel32/locale.zig");
    _ = @import("win32/kernel32/file.zig");
    _ = @import("win32/msvcrt/file.zig");
    _ = @import("win32/posix_fs.zig");
    _ = @import("win32/msvcrt/path.zig");
    _ = @import("win32/kernel32/sync.zig");
    _ = @import("win32/kernel32/sysinfo.zig");
    _ = @import("win32/kernel32/process.zig");
    _ = @import("win32/winmm/multimedia.zig");
    _ = @import("win32/rcdll.zig");
    _ = @import("win32/msvcrt/io.zig");
    _ = @import("win32/msvcrt/string.zig");
    _ = @import("win32/msvcrt/misc.zig");
    _ = @import("win32/msvcrt/fmt.zig");
    _ = @import("win32/msvcrt.zig");
    _ = @import("win32/shell32.zig");
    _ = @import("win32/msvcrt/cxxeh.zig");
    _ = @import("win32/msvcrt/except.zig");
    _ = @import("win32/msvcrt/time.zig");
    _ = @import("win32/msvcp60/string.zig");
    _ = @import("win32/msvcp60/strstream.zig");
    _ = @import("win32/imagehlp.zig");
    _ = @import("win32/msacm32.zig");
    _ = @import("win32/msimg32.zig");
    _ = @import("win32/kernel32/console.zig");
    _ = @import("win32/user32/clipboard.zig");
    _ = @import("win32/user32/dde.zig");
    _ = @import("win32/user32/desktop.zig");
    _ = @import("win32/user32/keys.zig");
    _ = @import("win32/user32/display.zig");
    _ = @import("win32/ntdll/ntapi.zig");
    _ = @import("win32/ntdll/system.zig");
    _ = @import("win32/advapi32/registry.zig");
    _ = @import("win32/advapi32/registry_config.zig");
    _ = @import("win32/advapi32/services.zig");
    _ = @import("win32/advapi32/security.zig");
    _ = @import("win32/gdi32/drawing.zig");
    _ = @import("win32/gdi32/font.zig");
    _ = @import("win32/gdi32/object.zig");
    _ = @import("win32/gdi32/surface.zig");
    _ = @import("win32/gdi32/region.zig");
    _ = @import("win32/gdi32/shape.zig");
    _ = @import("win32/gdi32/clipping.zig");
    _ = @import("win32/gdi32/dc.zig");
    _ = @import("win32/gdi32.zig");
    _ = @import("win32/ws2_32/winsock.zig");
    _ = @import("win32/rpcrt4.zig");
    _ = @import("win32/ordinals.zig");
    _ = @import("win32/shlwapi.zig");
    _ = @import("win32/shell32/browse.zig");
    _ = @import("win32/shell32/extract.zig");
    _ = @import("win32/shell32/run.zig");
    _ = @import("win32/shell32/icons.zig");
    _ = @import("win32/shell32/shell.zig");
    _ = @import("win32/d3d7/rasterizer.zig");
    _ = @import("win32/d3d7/state.zig");

    // Tests whose files are also reached transitively from the imports
    // above. Naming them here keeps their `test` blocks running if the
    // importing module stops referencing them (the AGENTS.md rule for files
    // with test blocks).
    _ = @import("gui/renderer.zig");
    _ = @import("gui/desktop_icons.zig");
    _ = @import("jit/translate.zig");
    _ = @import("platform/native.zig");
    _ = @import("platform/macos.zig");
    _ = @import("win32/gdi32/font5x7.zig");
    _ = @import("win32/msvcrt/process.zig");
    _ = @import("win32/msvcrt/state.zig");
    _ = @import("win32/user32/class.zig");
    _ = @import("win32/user32/resource.zig");
    _ = @import("win32/winmm.zig");
    // Test-bearing files reached only transitively, mostly through a
    // conditional import (runner.zig's `if (embed_stubs) @import(...) else
    // void`): check_tests counts a textual import as reach even when the
    // branch taken at comptime never pulls the file into the test binary, so
    // naming them here makes their tests run.
    _ = @import("win32/dsound.zig");
    _ = @import("win32/kernel32/path.zig");
    _ = @import("win32/kernel32/profile.zig");
    _ = @import("win32/msvcrt/mem.zig");
    _ = @import("win32/msvcrt/math.zig");
    _ = @import("win32/user32/char.zig");
    _ = @import("win32/user32/combo_ex.zig");
    _ = @import("win32/user32/dialog.zig");
    _ = @import("win32/user32/menu.zig");
    _ = @import("win32/user32/owner_draw.zig");
    _ = @import("win32/user32/rows.zig");
    _ = @import("win32/user32/scroll.zig");
    _ = @import("win32/user32/spin.zig");
    _ = @import("win32/user32/edit.zig");
    _ = @import("win32/user32/date.zig");
    _ = @import("win32/user32/hotkey.zig");
    _ = @import("win32/user32/accelerator.zig");
    _ = @import("win32/user32/tabs.zig");
    _ = @import("win32/user32/tips.zig");
    _ = @import("win32/user32/ctl_color.zig");
    _ = @import("win32/user32/cursor.zig");
    _ = @import("win32/user32/frame_control.zig");
    _ = @import("win32/user32/mdi.zig");
    _ = @import("win32/user32/toolbar.zig");
    _ = @import("win32/user32/icon.zig");
    _ = @import("win32/comctl32/controls.zig");
    _ = @import("win32/comctl32/propsheet.zig");
    // Reached transitively through win32/d3d7/rasterizer.zig; naming it here
    // keeps its two tests if that importer is ever refactored.
    _ = @import("win32/display_surface.zig");
    _ = @import("win32/ddraw.zig");
    _ = @import("win32/d3d7/d3d7.zig");
}
