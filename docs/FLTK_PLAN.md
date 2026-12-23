# FLTK GUI Backend: Renderer Abstraction & Native Pipeline

> **Status: complete except audio playback, which has no FLTK backend.**
> Checked against `src/gui/` on 2026-12-23. Current state lives in
> [`STATUS.md`](STATUS.md) and [`TODO.md`](TODO.md).

## Goal

Provide a native alternative to the WebSocket UI. Use `renderer.zig` as
the backend interface and map all Win32 GUI elements to native FLTK widgets.

No browser is needed, and the framebuffer goes to the screen as an FLTK `Fl_RGB_Image`.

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

    R["renderer.zig<br/>Backend dispatch"]

    WEB["web_ui.zig<br/>WebSocket server → browser"]
    FLTK_UI["fltk_ui.zig<br/>Thread-safe cmd queue → FLTK"]
    FLTK_BRIDGE["fltk_bridge.cpp<br/>C++ bridge to FLTK 1.4"]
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
- **`fltk_ui.zig`** has one entry, `send(Command)`: it copies the command's strings and queues it for the FLTK event loop thread.
- **`fltk_bridge.cpp`** is a C++ bridge providing C-callable wrappers around FLTK 1.4 widgets.
- **Backend dispatch**: an output function in `renderer.zig` calls `pushRecord` (JSON for the web clients) and `toFltk` (a `Command`); each does nothing for another backend.
- **Input callbacks** (`on_command`, `on_resize`, `on_key_event`, `on_close`, etc.) are set by Win32 stubs. Backends call these when user input arrives.

---

## Implementation

### Bindings

A hand-rolled C++ bridge instead of zfltk, which needs cfltk built via CMake:
Zig's build system compiles the one file directly.

| File | Purpose |
|---|---|
| [`fltk_bridge.h`](../src/gui/fltk_bridge.h) | C header: the `fltk_*` functions, the `FLTK_EVT_*` events, and `fltk_callbacks`, handed to `fltk_init` |
| [`fltk_bridge.cpp`](../src/gui/fltk_bridge.cpp) | `ZineWindow` (guest input), `ZineDialog` (every dialog), controls, menus, Win2K colors, key code → VK mapping |
| [`fltk_ui.zig`](../src/gui/fltk_ui.zig) | `Command` queue, JSON records (menus, dialogs, icon, file filters) → bridge calls, event dispatch |

`zig build -Dfltk` compiles the bridge against the system FLTK 1.4 headers and
links the shared libraries; supported hosts and packages are in
[`USER_GUIDE.md`](USER_GUIDE.md). `--fltk` selects the backend and must precede
the target:

```bash
zig build -Darch=x86_64 -Dfltk
zig-out/bin/zine.x86_64 --fltk path/to/gui_app.exe
```

### Win32 → FLTK Widget Mapping

| Feature | FLTK widget | Bridge calls |
|---|---|---|
| Main window | `Fl_Double_Window`, `Fl_Menu_Bar`, `Fl_Box` canvas | `fltk_init`, `fltk_set_title`, `fltk_resize_window`, `fltk_set_framebuf` |
| Window icon | `Fl_ICO_Image` | `fltk_set_icon` |
| Menu bar, context menu | one `Fl_Menu_Item` array | `fltk_menu_item`, `fltk_menu_submenu`, `fltk_menu_show_bar`, `fltk_menu_popup` |
| Controls | `Fl_Button`, `Fl_Input`, `Fl_Hold_Browser`, `Fl_Choice`, `Fl_Tabs`, `Fl_Progress`, `Fl_Slider`, `Fl_Spinner`, `Fl_Box` | `fltk_add_control`, `fltk_update_control_*`, `fltk_set_listbox_items` |
| Status bar | `Fl_Box` with N pane boxes on it | `fltk_statusbar_set_parts`, `fltk_statusbar_set_text` |
| Edit control | `Fl_Input` / `Fl_Multiline_Input` | `fltk_edit_*` |
| Message box, guest dialogs | `ZineDialog` | `fltk_message_box`, `fltk_show_dialog`, `fltk_add_dialog_item` |
| File dialog | `Fl_Native_File_Chooser` | `fltk_open_file_dialog` |
| Color, font, print, page setup, find/replace dialogs | `ZineDialog` | `fltk_open_*_dialog` |
| Clipboard (guest → host) | `Fl::copy()` | `fltk_set_clipboard` |
| Audio | Needs an external library (miniaudio, PortAudio) | none |

### Event Loop Integration

```
Main thread:    fltk_init() + fltk_show_window() while host TLS is still
                  valid (renderer.init runs before setupFS), then spawns
                  the FLTK thread

Guest thread:   x86 execution calls renderer functions
                  → fltk_ui.send queues a Command in the ring buffer
                  → no Fl::awake(): host TLS is corrupted in this context
                    (FS = guest TEB); a raw eventfd write wakes the loop

FLTK thread:    Fl::wait() until an X event or the eventfd, then drainQueue()
                  → applies widget mutations from queue
                  → forwards FLTK events to renderer callbacks
```

macOS runs the loop on the main thread, which Cocoa requires, and polls every
1 ms. A command that finds the queue full is dropped with a warning; a message
box or context menu the guest waits for is then answered with its default.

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
| `--sys-gray-text` (`FL_INACTIVE_COLOR`) | `#595959` | ✅ Set |

Uses `Fl::scheme("none")` for the classic look closest to Win2K.

### Future Theming Work

| Element | Approach |
|---|---|
| Custom 3D box types | `Fl::set_boxtype()` with custom draw functions |
| Title bar gradient | Custom `draw()` override with interpolated RGB |
| Caption button glyphs | Custom `Fl_Button` subclass |
| Font: MS Sans Serif/Tahoma | `Fl::set_font(FL_HELVETICA, "Tahoma")` |

---

## Verification

`tests/fltk_smoke.sh` runs self-exiting apps under Xvfb; results are in
[`STATUS.md`](STATUS.md). `bash tests/check.sh check_cxx` compiles the bridge
without linking it.
