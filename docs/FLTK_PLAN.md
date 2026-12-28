# FLTK GUI backend: renderer abstraction and native pipeline

> Status: complete except audio playback, which has no FLTK backend. Checked against
> `src/gui/` on 2026-12-28. Current state lives in
> [`STATUS.md`](STATUS.md) and [`TODO.md`](TODO.md).

## Goal

The FLTK backend is a native alternative to the WebSocket UI. `renderer.zig`
dispatches Win32 GUI elements to native FLTK widgets and renders the framebuffer via
`Fl_RGB_Image`.

## Current architecture

```mermaid
graph TD
    subgraph "Win32 Stubs (callers)"
        U32["user32 (window, dialog, menu, message, input)"]
        COM["comdlg32 (common dialogs)"]
        CTL["comctl32 (status bar, toolbars, image lists)"]
        GDI["gdi32 (text in host fonts)"]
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
    GDI --> R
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

- `renderer.zig` owns all shared state: framebuffer, keyboard state, edit text buffer, clipboard, cached JSON for reconnection, and input callback function pointers.
- `web_ui.zig` serializes everything to JSON and pushes it over WebSocket.
- `fltk_ui.zig` has one entry point, `send(Command)`, which copies the command's strings and queues it for the FLTK event loop thread.
- `fltk_bridge.cpp` is a C++ bridge with C-callable wrappers around FLTK 1.4 widgets.
- Only the FLTK backend places controls where the guest wants them (`renderer.placesControls()`). Such calls use `toFltk` alone, and the web page keeps its own layout.
- GDI text comes from a font sheet: the FLTK thread draws the 224 characters of a font once (`fltk_draw_font`), and [`font_sheet.zig`](../src/gui/font_sheet.zig) keeps their coverage for the guest's thread.
- An output function in `renderer.zig` calls both `pushRecord` (JSON for the web clients) and `toFltk` (a `Command`). Each does nothing when another backend is active.
- Win32 stubs set the input callbacks (`on_command`, `on_resize`, `on_key_event`, `on_close`, etc.), and the backends call them when user input arrives.

## Implementation

### Bindings

The bindings are a hand-written C++ bridge rather than zfltk, because zfltk needs cfltk
built with CMake, while Zig's build system compiles this one file directly.

| File | Purpose |
|---|---|
| [`fltk_bridge.h`](../src/gui/fltk_bridge.h) | C header: the `fltk_*` functions, the `FLTK_EVT_*` events, and `fltk_callbacks`, handed to `fltk_init` |
| [`fltk_bridge.cpp`](../src/gui/fltk_bridge.cpp) | `ZineWindow` (guest input), `ZineDialog` (every dialog), controls, menus, Win2K look, key code → VK mapping |
| [`fltk_ui.zig`](../src/gui/fltk_ui.zig) | `Command` queue, JSON records (menus, dialogs, icon) → bridge calls, event dispatch |

`zig build -Dfltk` compiles the bridge against the system FLTK 1.4 headers and
links the shared libraries. [`USER_GUIDE.md`](USER_GUIDE.md) lists the supported
hosts and packages. `--fltk` selects the backend and must come before the target:

```bash
zig build -Darch=x86_64 -Dfltk
zig-out/bin/zine.x86_64 --fltk path/to/gui_app.exe
```

### Win32 to FLTK widget mapping

The `Zine*` classes derive from the FLTK widget named after them and draw it as Windows 2000 does.

| Feature | Widget | Bridge calls |
|---|---|---|
| Main window | `ZineWindow` (`Fl_Double_Window`), `ZineMenuBar`, `ZineCanvas` | `fltk_init`, `fltk_set_title`, `fltk_resize_window`, `fltk_set_window_margins`, `fltk_set_framebuf` |
| Window icon | `Fl_ICO_Image` with the mask FLTK leaves out | `fltk_set_icon` |
| Menu bar, context menu | one `Fl_Menu_Item` array, in the main window or a dialog | `fltk_menu_item`, `fltk_menu_submenu`, `fltk_menu_show_bar`, `fltk_menu_popup` |
| Button, check box, radio button, group box | `ZineButton`, `ZineCheck`, `ZineGroup` | `fltk_add_control`, `fltk_set_control_pictures` (owner-drawn, bitmaps, icons) |
| Static, link, unknown class | `ZineText`, `ZineLink` | `fltk_update_control_text` |
| Edit | `ZineField` (`Fl_Input`), `ZineEditor` (`Fl_Text_Editor`) | `fltk_edit_*` for the main window's, `fltk_select_control_text`, `fltk_set_control_limit` |
| List box, list view, tree view | `ZineList` (`Fl_Hold_Browser`) | `fltk_set_listbox_items`, `fltk_set_list_columns`, `fltk_set_list_pictures` |
| Combo box | `ZineChoice` for a list alone, `ZineCombo` with a field | `fltk_set_listbox_items` |
| Toolbar, rebar | `ZineToolbar`, `Fl_Box` | `fltk_set_toolbar` |
| Scroll bar, trackbar, up-down | `ZineScrollBar`, `ZineTrackbar`, `ZineSpinner` | `fltk_set_scroll`, `fltk_set_track_steps`, `fltk_set_spin_buddy` |
| Tabs, progress bar, header, status bar with size grip | `ZineTabs`, `ZineProgress`, `ZineHeader`, `ZineStatusBar` | `fltk_update_control_*`, `fltk_statusbar_*` |
| Calendar, hot key, date | `ZineCalendar`, `ZineHotkey`, `ZineText` | `fltk_update_control_text` |
| Font, style, order and place of a control | any | `fltk_set_control_font`, `fltk_set_control_style`, `fltk_place_control` |
| Message box, guest dialogs | `ZineDialog`, one over the other | `fltk_message_box`, `fltk_show_dialog`, `fltk_add_dialog_item` |
| File dialog | `ZineFileDialog`; [`file_browser.zig`](../src/win32/comdlg32/file_browser.zig) lists the folders | `fltk_open_file_dialog`, `fltk_add_file` |
| Color, font, print, page setup, find/replace dialogs | `ZineDialog` | `fltk_open_*_dialog` |
| Clipboard (guest → host) | `Fl::copy()` | `fltk_set_clipboard` |
| Audio | Needs an external library (miniaudio, PortAudio) | none |

Before a menu opens, `FLTK_EVT_MENU_OPEN` lets the guest answer `WM_INITMENU` for up to 100 ms.
A key that the focused control does not use goes to the guest, for its accelerators.

### Event loop integration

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

On macOS the loop runs on the main thread, as Cocoa requires, and polls every 1 ms. A
command that finds the queue full is dropped with a warning. If it was a message box or
context menu that the guest waits for, the guest gets its default answer.

## Win2K theming strategy

FLTK's visual model was designed around the same Win95/2000-era 3D border system that
`win2k.css` replicates. The bridge runs `Fl::scheme("none")` and replaces the box types,
label types and colors (`set_look`):

| Element | Source |
|---|---|
| System colors | the `sys_*` constants, from the `--sys-*` variables of `win2k.css` |
| Disabled text | `#808080` over a white copy one pixel down and right |
| 3D edges | box types that draw `DrawEdge`'s lines |
| Font | the first of Tahoma, DejaVu Sans Condensed and Verdana that the host has, at 11 pixels |
| Icons | `src/gui/win2kcss/icons/*.svg`, and `src/win32/shell32/icons.bin` made by `scripts/shell-icons.ts` |

The window manager draws the title bar and its buttons.

FLTK sets these limits: a separator in a menu is as high as an entry, the last entry is a
pixel short, the caret is two pixels wide, a scroll bar shorter than three times its width
has no arrows, and an unfocused text editor dims its selection.

## Verification

`tests/fltk_smoke.sh` runs self-exiting apps under Xvfb. The results are in
[`STATUS.md`](STATUS.md). `bash tests/check.sh check_cxx` compiles the bridge
without linking it.
