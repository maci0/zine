# FLTK GUI Backend: Renderer Abstraction & Native Pipeline

> **Status: Phases 1, 2, 4, and 5 complete; Phase 3 (widget mapping) complete
> except FLTK audio playback, which is a no-op stub.** Checked against
> `src/gui/` on 2026-09-27; the bridge-coverage table below carries its own
> 2026-08 date. Current state lives in [`STATUS.md`](STATUS.md) and
> [`TODO.md`](TODO.md).

## Goal

Create a native GUI alternative to the WebSocket-based web UI by:
1. Abstracting `renderer.zig` into a proper backend interface
2. Building an FLTK backend that maps all Win32 GUI elements into native FLTK widgets

This gives Zine a **zero-dependency native GUI** — no browser needed, lower latency, and direct framebuffer blitting via FLTK's `Fl_Image`.

---

## Current Architecture

```mermaid
graph TD
    subgraph "Win32 Stubs (callers)"
        U32["user32 (window, dialog, menu, message, input)"]
        COM["comdlg32 (file/font dialogs)"]
        CTL["comctl32 (status bar, image lists)"]
        DD["ddraw / d3d8 (framebuffer blit)"]
        DS["dsound / winmm (audio)"]
        DI["dinput (keyboard state)"]
        SH["shell32 (about dialog)"]
    end

    R["renderer.zig<br/>Backend dispatch<br/>(63 pub fns, 15 input callbacks)"]

    WEB["web_ui.zig<br/>WebSocket server → browser"]
    FLTK_UI["fltk_ui.zig<br/>Thread-safe cmd queue → FLTK"]
    FLTK_BRIDGE["fltk_bridge.cpp<br/>C++ bridge to FLTK 1.3"]
    NONE["none backend<br/>(no-op)"]

    U32 --> R
    COM --> R
    CTL --> R
    DD --> R
    DS --> R
    DI --> R
    SH --> R
    R --> WEB
    R --> FLTK_UI
    R --> NONE
    FLTK_UI --> FLTK_BRIDGE
```

### Key design points

- **`renderer.zig`** owns all shared state: framebuffer, keyboard state, edit text buffer, clipboard, cached JSON for reconnection, and input callback function pointers.
- **`web_ui.zig`** serializes everything to JSON and pushes over WebSocket.
- **`fltk_ui.zig`** uses a thread-safe command queue to forward calls to the FLTK event loop thread.
- **`fltk_bridge.cpp`** is a C++ bridge (2328 lines) providing C-callable wrappers around FLTK 1.3 widgets.
- **Backend switching** is a `switch (active_backend)` in every output function (`.web_ui`, `.fltk`, `.none`).
- **Input callbacks** (`on_command`, `on_resize`, `on_key_event`, `on_close`, etc.) are set by Win32 stubs at init time. Backends call these when user input arrives.

---

## Implementation Status

### Phase 1: Renderer Abstraction ✅ COMPLETE

- `Backend` enum has `.web_ui`, `.fltk`, `.none` variants
- All output functions have a 3-way switch dispatch
- JSON building only runs on `.web_ui` path

### Phase 2: FLTK Bindings ✅ COMPLETE

**Decision: Hand-rolled C++ bridge** instead of zfltk.

Rationale: System FLTK 1.3 shared libs are present (CI pins 1.3.8; the exact version found is read from the headers at configure), but zfltk requires cfltk (targeting FLTK 1.4) built via CMake. A C++ bridge (`fltk_bridge.cpp`, 2328 lines) compiled directly by Zig's build system is simpler and avoids the cfltk dependency chain.

#### Files

| File | Purpose |
|---|---|
| [`fltk_bridge.h`](../src/gui/fltk_bridge.h) | C header — 54 `fltk_*` function declarations, 13 `FLTK_EVT_` event type constants |
| [`fltk_bridge.cpp`](../src/gui/fltk_bridge.cpp) | C++ implementation: `ZineWindow` subclass, `Fl_RGB_Image` framebuffer, JSON menu parser, Win2K colors, keyboard→VK mapping |
| [`fltk_ui.zig`](../src/gui/fltk_ui.zig) | Zig backend: conditional `@cImport`, thread-safe command queue, event callback dispatch |

#### Build system (`build.zig`)

```bash
zig build -Darch=x86_64 -Dfltk=true
```

The `-Dfltk=true` option:
- Compiles `fltk_bridge.cpp` against the system FLTK 1.3 headers, found in `/usr/include/fltk1.3/FL` (Arch) or `/usr/include/FL` (Debian/Ubuntu)
- Links system FLTK 1.3 (from `/usr/lib/fltk1.3/` in the Arch layout) and X11 dependencies
- Passes `build_options.use_fltk` to Zig source for conditional compilation

> **Note:** FLTK requires a native x86_64 build. The build fails with the list of
> system packages to install when the headers are missing, and rejects
> `-Dfltk` on any other architecture. It is verified on the x86_64 target
> (`zig build -Darch=x86_64 -Dfltk`, exercised by `tests/fltk_smoke.sh` — see
> [`STATUS.md`](STATUS.md)). It is not available on wasm32.

#### CLI flag (`main.zig`)

```bash
zig-out/bin/zine.x86_64 --fltk path/to/gui_app.exe
```

`--fltk` must precede the target (option handling stops at the target).
`-i` / `--interpret` selects the software interpreter (see `src/main.zig`).

### Phase 3: Win32 → FLTK Widget Mapping — PARTIALLY COMPLETE

#### Implemented ✅

| Renderer function | FLTK bridge call |
|---|---|
| `init()` | `fltk_init()` — creates `Fl_Double_Window`, `Fl_Menu_Bar`, `Fl_Box` canvas; the Zig side then spawns the FLTK event thread |
| `setTitle(title)` | `fltk_set_title()` → `Fl_Window::copy_label()` |
| `setWindowPos(cx,cy,cW,cH)` | `fltk_resize_window()` → `Fl_Window::resize()` |
| `setResolution(w,h)` | `fltk_resize_window()` |
| `pushFrame()` | `fltk_set_framebuf()` → copy BGRA to `Fl_RGB_Image`, assign to canvas `Fl_Box` |
| `setMenu(json)` | `fltk_set_menu_json()` — state-machine JSON parser builds `Fl_Menu_Bar` items |
| `enableMenuItem(id, en)` | `fltk_enable_menu_item()` → `Fl_Menu_Bar::mode()` |
| `checkMenuItem(id, ck)` | `fltk_check_menu_item()` → `FL_MENU_TOGGLE`/`FL_MENU_VALUE` |
| `showMessageBox(title, text)` | `fltk_alert()` → `fl_message_title()` + `fl_alert()` |
| Keyboard events | `ZineWindow::handle()` maps FLTK key codes → Win32 VK codes, reports them through the `fltk_event_callback` → `renderer.on_key_event`, and updates the keyboard state table under `input_mutex` |
| Close event | `ZineWindow::handle(FL_CLOSE)` → event callback → `renderer.on_close()` |
| Resize event | `ZineWindow::resize()` → event callback → `renderer.on_resize()` |
| Menu clicks | `menu_cb()` → event callback → `renderer.on_command(id)` |

#### Bridge Coverage

Status as of 2026-08: most of this table shipped (see `src/gui/fltk_bridge.h` and
[`STATUS.md`](STATUS.md)); only audio remains a stub.

| Feature | FLTK approach | Status |
|---|---|---|
| Edit control | Single-line `Fl_Input`; the `fltk_edit_*` family exists but `fltk_edit_undo` is a no-op, since `Fl_Input` has no undo stack | 🟡 Partial |
| Status bar | `Fl_Group` with N `Fl_Box` children | ✅ Done (`msctls_statusbar32` handling) |
| File dialog | `Fl_Native_File_Chooser` | ✅ Done (`fltk_open_file_dialog`) |
| Font dialog | Custom `Fl_Window` (FLTK has no built-in) | ✅ Done (`fltk_open_font_dialog`) |
| Context menu | `Fl_Menu_Button` popup | ✅ Done (`fltk_show_context_menu`) |
| Custom dialogs | `Fl_Window` + parsed controls | ✅ Done (`fltk_show_dialog`/`fltk_add_dialog_item`/...) |
| Clipboard | `Fl::copy()` / `Fl::paste()` | ✅ Done (`fltk_set_clipboard`) |
| Window icon | `Fl_Window::icon()` with `Fl_RGB_Image` | ✅ Done (`fltk_set_icon`) |
| Print dialog | Custom `Fl_Window` form | ✅ Done (`fltk_open_print_dialog`) |
| Find/Replace dialog | Custom modeless `Fl_Window` | ✅ Done (`fltk_open_find_dialog`) |
| Page setup dialog | Custom `Fl_Window` form | ✅ Done (`fltk_open_page_setup_dialog`) |
| Color chooser | `Fl_Color_Chooser` | ✅ Done (`fltk_open_color_dialog`) |
| Audio | Needs external lib (miniaudio, PortAudio) | 🔲 Stub |

### Phase 4: Build System ✅ COMPLETE

See Phase 2 above — integrated into `build.zig`.

### Phase 5: Event Loop Integration ✅ COMPLETE

**Threading model:**

```
Main thread:    fltk_init() + fltk_show_window() while host TLS is still
                  valid (renderer.init runs before setupFS), then spawns
                  the FLTK thread and waits on init_ready

Guest thread:   x86 execution calls renderer functions
                  → fltk_ui enqueues Command into ring buffer
                  → no Fl::awake(): host TLS is corrupted in this context
                    (FS = guest TEB), so the 1 ms Fl::check() poll picks
                    commands up anyway

FLTK thread:    spawned in init(), runs Fl::check() + drainQueue() loop
                  → applies widget mutations from queue
                  → forwards FLTK events to renderer callbacks
```

The `Command` union covers window and framebuffer output (`set_title`,
`set_framebuf`, `resize_window`, `set_menu`, `set_resolution`, `redraw`,
`set_icon`, `set_clipboard`), guest controls (`add_control`, the
`update_control_*` family, `set_listbox_items`, `set_control_color`),
dialogs (`show_message_box`, `show_dialog`, `show_controls`, `close_dialog`,
`open_file_dialog`, `open_font_dialog`, `open_print_dialog`,
`open_find_dialog`, `open_page_setup_dialog`, `open_color_dialog`,
`show_context_menu`), and the whole `edit_*` family. See the union in
`fltk_ui.zig` for the payload of each.

---

## Win2K Theming Strategy

FLTK's visual model was designed around the same Win95/2000-era 3D border system
that `win2k.css` replicates. The bridge sets Win2K system colors at init:

| CSS variable | Hex | Status |
|---|---|---|
| `--sys-face` (`FL_BACKGROUND_COLOR`) | `#D4D0C8` | ✅ Set in `fltk_init()` |
| `--sys-window` (`FL_BACKGROUND2_COLOR`) | `#FFFFFF` | ✅ Set |
| `--sys-text` (`FL_FOREGROUND_COLOR`) | `#000000` | ✅ Set |
| `--sys-sel` (`FL_SELECTION_COLOR`) | `#0A246A` | ✅ Set |
| `--sys-shadow` (`FL_INACTIVE_COLOR`) | `#808080` | ✅ Set (the CSS `--sys-gray-text` is `#595959`; the bridge's `0x80` gray matches `--sys-shadow`, not the disabled-text token) |

Uses `Fl::scheme("none")` for the classic look closest to Win2K.

### Future Theming Work

| Element | Approach |
|---|---|
| Custom 3D box types | `Fl::set_boxtype()` with custom draw functions |
| Title bar gradient | Custom `draw()` override with interpolated RGB |
| Caption button glyphs | Custom `Fl_Button` subclass |
| Font: MS Sans Serif/Tahoma | `Fl::set_font(FL_HELVETICA, "Tahoma")` |

---

## Verification Results

| Check | Result |
|---|---|
| `zig build -Darch=x86_64 -Dfltk=true` | ✅ Clean build (the option requires `-Darch=x86_64`; plain `-Dfltk=true` on the default x86 target is not a supported configuration) |
| `zig build` (default x86, no FLTK) | ✅ No regressions |
| `zig build test` | ✅ All tests pass |
| GUI smoke suite (`tests/fltk_smoke.sh`, 20 self-exiting apps under Xvfb) | ✅ 20 PASS / 0 FAIL (see [`STATUS.md`](STATUS.md)) |

### Collateral Fixes

Two pre-existing x86_64 build issues were fixed:

1. **`msvcrt/math.zig:stub_ftol_x64`** — Invalid `fistpll` asm on x86_64. Replaced with plain Zig stub.
2. **`msvcrt/fmt.zig`** — `VaListX86_64` is a struct (not a pointer), so `@intFromPtr(ap)` failed. Added `va_list_to_usize()` helper in `fmt.zig` (used from `io.zig` and `fmt.zig`).
