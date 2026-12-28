const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const ansi = @import("../ansi.zig");
const unicase = @import("../unicase.zig");
const text_utils = @import("../text_utils.zig");
const w32cc = @import("../calling_convention.zig");

const MAX_WINDOWS = 128;

// Sub-modules
const window = @import("user32/window.zig");
const mdi = @import("user32/mdi.zig");
const hook = @import("user32/hook.zig");
const message = @import("user32/message.zig");
const dialog = @import("user32/dialog.zig");
const resource = @import("user32/resource.zig");
const icon = @import("user32/icon.zig");
const cursor = @import("user32/cursor.zig");
const accelerator = @import("user32/accelerator.zig");
const menu = @import("user32/menu.zig");
const scroll = @import("user32/scroll.zig");
const input = @import("user32/input.zig");
const char = @import("user32/char.zig");
const display = @import("user32/display.zig");
const class = @import("user32/class.zig");
const format = @import("user32/format.zig");
const clipboard = @import("user32/clipboard.zig");
const dde = @import("user32/dde.zig");
const desktop = @import("user32/desktop.zig");
const keys = @import("user32/keys.zig");
const w32 = @import("constants.zig");

/// Wires renderer input callbacks without materializing the USER32 export table.
pub fn initHooks() void {
    const renderer = @import("../gui/renderer.zig");
    renderer.on_command = &handleCommand;
    renderer.on_click = &message.clicked;
    renderer.on_listbox_select = &message.setListboxCursor;
    renderer.on_column = &message.columnTouched;
    renderer.on_branch = &message.branchToggled;
    renderer.on_row_open = &message.rowOpened;
    renderer.on_right_click = &message.rightClicked;
    renderer.on_row_check = &message.rowChecked;
    renderer.on_row_select = &message.rowSelected;
    renderer.on_row_hit = &message.rowHit;
    renderer.on_focus = &message.focusTaken;
    renderer.on_menu_button = &mdi.menuButton;
    renderer.on_tool = &@import("user32/toolbar.zig").clicked;
    renderer.on_pointer_rest = &@import("user32/tips.zig").pointerRests;
    renderer.on_scroll = &scroll.moved;
    renderer.on_edit_selection = &message.editSelected;
    renderer.on_menu_open = &menu.barOpens;
    renderer.on_combo = &message.comboActed;
    renderer.on_control_text = &message.setTypedText;
    renderer.on_context_menu_chosen = &handleContextMenuChosen;
    renderer.on_resize = &handleExternalResize;
    renderer.on_key_event = &handleKeyEvent;
    renderer.on_mouse_event = &handleMouseEvent;
    renderer.on_wheel_event = &handleWheelEvent;
    renderer.on_close = &handleClose;
}

pub fn register(environment: *env.Environment) !void {
    initHooks();

    const m = "USER32.dll";

    // Character conversion (char.zig)
    try environment.addBuiltinExportComptime(m, "CharNextA", char.CharNextA);
    try environment.addBuiltinExportComptime(m, "CharPrevA", char.CharPrevA);
    try environment.addBuiltinExportComptime(m, "CharToOemA", char.CharToOemA);
    try environment.addBuiltinExportComptime(m, "OemToCharA", char.OemToCharA);

    // Text formatting (format.zig)
    try environment.addBuiltinExportComptimeVA(m, "wsprintfA", format.wsprintfA, 2);

    // Display/visual (display.zig)
    try environment.addBuiltinExportComptime(m, "ChangeDisplaySettingsA", display.stub_ChangeDisplaySettingsA);
    try environment.addBuiltinExportComptime(m, "EnumDisplaySettingsA", display.EnumDisplaySettingsA);
    try environment.addBuiltinExportComptime(m, "ShowCursor", cursor.ShowCursor);

    // Window Management (window.zig)
    try environment.addBuiltinExportComptime(m, "SetRect", window.SetRect);
    try environment.addBuiltinExportComptime(m, "AdjustWindowRectEx", window.AdjustWindowRectEx);
    try environment.addBuiltinExportComptime(m, "AdjustWindowRect", window.AdjustWindowRect);
    try environment.addBuiltinExportComptime(m, "SystemParametersInfoA", window.SystemParametersInfoA);
    try environment.addBuiltinExportComptime(m, "GetSystemMetrics", window.GetSystemMetrics);
    try environment.addBuiltinExportComptime(m, "SetWindowTextA", window.stub_SetWindowTextA);
    try environment.addBuiltinExportComptime(m, "RegisterClassA", class.RegisterClassA);
    try environment.addBuiltinExportComptime(m, "CreateWindowExA", window.CreateWindowExA);
    try environment.addBuiltinExportComptime(m, "ShowWindow", window.stub_ShowWindow);
    try environment.addBuiltinExportComptime(m, "DestroyWindow", window.stub_DestroyWindow);
    try environment.addBuiltinExportComptime(m, "EnableWindow", window.EnableWindow);
    try environment.addBuiltinExportComptime(m, "IsWindow", window.IsWindow);
    try environment.addBuiltinExportComptime(m, "GetClientRect", window.stub_GetClientRect);
    try environment.addBuiltinExportComptime(m, "GetWindowRect", window.stub_GetWindowRect);
    try environment.addBuiltinExportComptime(m, "DefWindowProcA", window.stub_DefWindowProcA);
    try environment.addBuiltinExportComptime(m, "GetWindowLongA", window.stub_GetWindowLongA);
    try environment.addBuiltinExportComptime(m, "SetWindowLongA", window.stub_SetWindowLongA);
    try environment.addBuiltinExportComptime(m, "SetWindowPos", window.stub_SetWindowPos);
    try environment.addBuiltinExportComptime(m, "MoveWindow", window.stub_MoveWindow);
    try environment.addBuiltinExportComptime(m, "ClientToScreen", window.stub_ClientToScreen);
    try environment.addBuiltinExportComptime(m, "ScreenToClient", window.stub_ScreenToClient);
    try environment.addBuiltinExportComptime(m, "GetForegroundWindow", window.stub_GetForegroundWindow);
    try environment.addBuiltinExportComptime(m, "SetForegroundWindow", window.stub_SetForegroundWindow);
    try environment.addBuiltinExportComptime(m, "GetActiveWindow", window.stub_GetForegroundWindow);
    try environment.addBuiltinExportComptime(m, "GetDesktopWindow", window.stub_GetDesktopWindow);
    try environment.addBuiltinExportComptime(m, "SetFocus", window.stub_SetFocus);
    try environment.addBuiltinExportComptime(m, "GetFocus", window.stub_GetFocus);
    try environment.addBuiltinExportComptime(m, "IsIconic", window.IsIconic);
    try environment.addBuiltinExportComptime(m, "UpdateWindow", window.stub_UpdateWindow);
    try environment.addBuiltinExportComptime(m, "RedrawWindow", window.stub_RedrawWindow);
    try environment.addBuiltinExportComptime(m, "InvalidateRect", window.stub_InvalidateRect);
    try environment.addBuiltinExportComptime(m, "MapWindowPoints", window.MapWindowPoints);
    try environment.addBuiltinExportComptime(m, "FillRect", window.stub_FillRect);
    try environment.addBuiltinExportComptime(m, "GetDC", window.stub_GetDC);
    try environment.addBuiltinExportComptime(m, "ReleaseDC", window.stub_ReleaseDC);
    try environment.addBuiltinExportComptime(m, "BeginPaint", window.stub_BeginPaint);
    try environment.addBuiltinExportComptime(m, "EndPaint", window.stub_EndPaint);

    // Messaging (message.zig)
    try environment.addBuiltinExportComptime(m, "PeekMessageA", message.PeekMessageA);
    try environment.addBuiltinExportComptime(m, "GetMessageA", message.GetMessageA);
    try environment.addBuiltinExportComptime(m, "TranslateMessage", message.TranslateMessage);
    try environment.addBuiltinExportComptime(m, "DispatchMessageA", message.DispatchMessageA);
    try environment.addBuiltinExportComptime(m, "PostMessageA", message.PostMessageA);
    try environment.addBuiltinExportComptime(m, "PostQuitMessage", message.PostQuitMessage);
    try environment.addBuiltinExportComptime(m, "SendMessageA", message.SendMessageA);

    // Dialog (dialog.zig)
    try environment.addBuiltinExportComptime(m, "MessageBoxA", dialog.MessageBoxA);
    try environment.addBuiltinExportComptime(m, "DialogBoxParamA", dialog.DialogBoxParamA);
    try environment.addBuiltinExportComptime(m, "EndDialog", dialog.EndDialog);
    try environment.addBuiltinExportComptime(m, "GetDlgItem", dialog.GetDlgItem);
    try environment.addBuiltinExportComptime(m, "SetDlgItemTextA", dialog.SetDlgItemTextA);
    try environment.addBuiltinExportComptime(m, "GetDlgItemTextA", dialog.GetDlgItemTextA);
    try environment.addBuiltinExportComptime(m, "SendDlgItemMessageA", dialog.SendDlgItemMessageA);

    // Resource Loading (resource.zig)
    try environment.addBuiltinExportComptime(m, "LoadIconA", resource.LoadIconA);
    try environment.addBuiltinExportComptime(m, "LoadCursorA", cursor.LoadCursorA);
    try environment.addBuiltinExportComptime(m, "LoadStringA", resource.LoadStringA);
    try environment.addBuiltinExportComptime(m, "LoadMenuA", menu.LoadMenuA);

    // Menu (menu.zig)
    try environment.addBuiltinExportComptime(m, "GetMenu", menu.GetMenu);
    try environment.addBuiltinExportComptime(m, "DrawMenuBar", menu.stub_DrawMenuBar);
    try environment.addBuiltinExportComptime(m, "SetMenu", menu.SetMenu);
    try environment.addBuiltinExportComptime(m, "DestroyMenu", menu.stub_DestroyMenu);
    try environment.addBuiltinExportComptime(m, "GetSubMenu", menu.GetSubMenu);
    try environment.addBuiltinExportComptime(m, "TrackPopupMenu", menu.TrackPopupMenu);
    try environment.addBuiltinExportComptime(m, "AppendMenuA", menu.stub_AppendMenuA);
    try environment.addBuiltinExportComptime(m, "CheckMenuItem", menu.CheckMenuItem);

    // Input (input.zig)
    try environment.addBuiltinExportComptime(m, "GetKeyboardState", input.GetKeyboardState);
    try environment.addBuiltinExportComptime(m, "GetKeyState", input.GetKeyState);
    try environment.addBuiltinExportComptime(m, "GetAsyncKeyState", input.GetKeyState);
    try environment.addBuiltinExportComptime(m, "SetCursor", cursor.SetCursor);
    try environment.addBuiltinExportComptime(m, "GetCursorPos", input.GetCursorPos);
    try environment.addBuiltinExportComptime(m, "GetCapture", input.GetCapture);
    try environment.addBuiltinExportComptime(m, "SetCapture", input.SetCapture);
    try environment.addBuiltinExportComptime(m, "ReleaseCapture", input.ReleaseCapture);
    try environment.addBuiltinExportComptime(m, "SetTimer", input.SetTimer);
    try environment.addBuiltinExportComptime(m, "KillTimer", input.KillTimer);
    try environment.addBuiltinExportComptime(m, "GetQueueStatus", input.GetQueueStatus);

    // Additional input / window
    try environment.addBuiltinExportComptime(m, "MessageBeep", input.stub_MessageBeep);
    try environment.addBuiltinExportComptime(m, "SetActiveWindow", window.stub_SetActiveWindow);
    try environment.addBuiltinExportComptime(m, "GetSysColor", display.GetSysColor);
    try environment.addBuiltinExportComptime(m, "GetSysColorBrush", display.GetSysColorBrush);
    try environment.addBuiltinExportComptime(m, "GetParent", window.GetParent);
    try environment.addBuiltinExportComptime(m, "FindWindowA", window.stub_FindWindowA);
    try environment.addBuiltinExportComptime(m, "GetWindowTextA", window.stub_GetWindowTextA);
    try environment.addBuiltinExportComptime(m, "GetWindowTextLengthA", window.stub_GetWindowTextLengthA);
    try environment.addBuiltinExportComptime(m, "IsZoomed", window.IsZoomed);
    try environment.addBuiltinExportComptime(m, "RegisterWindowMessageA", class.RegisterWindowMessageA);
    try environment.addBuiltinExportComptime(m, "GetSystemMenu", window.stub_GetSystemMenu);
    try environment.addBuiltinExportComptime(m, "GetMessageTime", message.GetMessageTime);
    try environment.addBuiltinExportComptime(m, "IsDialogMessageA", dialog.IsDialogMessageA);
    try environment.addBuiltinExportComptime(m, "MsgWaitForMultipleObjects", message.MsgWaitForMultipleObjects);
    try environment.addBuiltinExportComptime(m, "GetWindowPlacement", window.GetWindowPlacement);
    try environment.addBuiltinExportComptime(m, "SetWindowPlacement", window.SetWindowPlacement);
    try environment.addBuiltinExportComptime(m, "WinHelpA", dialog.stub_WinHelpA);
    try environment.addBuiltinExportComptime(m, "DrawTextA", format.DrawTextA);
    try environment.addBuiltinExportComptime(m, "DrawTextW", format.DrawTextW);
    try environment.addBuiltinExportComptime(m, "CharLowerA", char.CharLowerA);
    try environment.addBuiltinExportComptime(m, "CharUpperA", char.CharUpperA);
    try environment.addBuiltinExportComptime(m, "CharUpperW", char.CharUpperW);
    try environment.addBuiltinExportComptime(m, "CharLowerW", char.CharLowerW);
    try environment.addBuiltinExportComptime(m, "GetKeyboardLayout", input.stub_GetKeyboardLayout);
    try environment.addBuiltinExportComptime(m, "GetKeyboardType", input.GetKeyboardType);
    try environment.addBuiltinExportComptime(m, "GetKeyboardLayoutList", input.GetKeyboardLayoutList);
    try environment.addBuiltinExportComptime(m, "GetDoubleClickTime", input.stub_GetDoubleClickTime);
    try environment.addBuiltinExportComptime(m, "GetCaretBlinkTime", input.stub_GetCaretBlinkTime);
    try environment.addBuiltinExportComptime(m, "EqualRect", window.EqualRect);
    try environment.addBuiltinExportComptime(m, "InflateRect", window.InflateRect);
    try environment.addBuiltinExportComptime(m, "IntersectRect", window.IntersectRect);
    try environment.addBuiltinExportComptime(m, "MessageBoxIndirectA", dialog.MessageBoxIndirectA);
    try environment.addBuiltinExportComptime(m, "SetKeyboardState", input.SetKeyboardState);
    try environment.addBuiltinExportComptime(m, "ToUnicodeEx", keys.ToUnicodeEx);
    try environment.addBuiltinExportComptime(m, "GetKeyNameTextW", keys.GetKeyNameTextW);
    try environment.addBuiltinExportComptime(m, "MapVirtualKeyExA", keys.MapVirtualKeyEx);
    try environment.addBuiltinExportComptime(m, "MapVirtualKeyExW", keys.MapVirtualKeyEx);
    try environment.addBuiltinExportComptime(m, "VkKeyScanW", keys.VkKeyScanW);
    try environment.addBuiltinExportComptime(m, "SendInput", keys.SendInput);
    try environment.addBuiltinExportComptime(m, "ToAsciiEx", keys.ToAsciiEx);
    try environment.addBuiltinExportComptime(m, "FlashWindow", display.stub_FlashWindow);
    try environment.addBuiltinExportComptime(m, "SetClassLongA", class.SetClassLongA);
    try environment.addBuiltinExportComptime(m, "GetClassNameA", class.GetClassNameA);
    try environment.addBuiltinExportComptime(m, "GetClassLongA", class.GetClassLongA);
    try environment.addBuiltinExportComptime(m, "GetUserObjectSecurity", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "DefDlgProcA", dialog.DefDlgProcA);
    try environment.addBuiltinExportComptime(m, "MapDialogRect", dialog.stub_MapDialogRect);
    try environment.addBuiltinExportComptime(m, "RegisterClipboardFormatA", class.RegisterClipboardFormatA);

    // Additional menu
    try environment.addBuiltinExportComptime(m, "CreateMenu", menu.CreateMenu);
    try environment.addBuiltinExportComptime(m, "CreatePopupMenu", menu.CreateMenu);
    try environment.addBuiltinExportComptime(m, "EnableMenuItem", menu.EnableMenuItem);
    try environment.addBuiltinExportComptime(m, "InsertMenuA", menu.stub_InsertMenuA);
    try environment.addBuiltinExportComptime(m, "InsertMenuItemA", menu.stub_InsertMenuItemA);
    try environment.addBuiltinExportComptime(m, "DeleteMenu", menu.stub_DeleteMenu);
    try environment.addBuiltinExportComptime(m, "GetMenuItemCount", menu.GetMenuItemCount);
    try environment.addBuiltinExportComptime(m, "GetMenuState", menu.GetMenuState);
    try environment.addBuiltinExportComptime(m, "CheckMenuRadioItem", menu.CheckMenuRadioItem);

    // Additional dialog
    try environment.addBuiltinExportComptime(m, "CheckDlgButton", dialog.stub_CheckDlgButton);
    try environment.addBuiltinExportComptime(m, "CheckRadioButton", dialog.stub_CheckRadioButton);
    try environment.addBuiltinExportComptime(m, "IsDlgButtonChecked", dialog.stub_IsDlgButtonChecked);
    try environment.addBuiltinExportComptime(m, "GetDlgItemInt", dialog.GetDlgItemInt);
    try environment.addBuiltinExportComptime(m, "SetDlgItemInt", dialog.SetDlgItemInt);
    try environment.addBuiltinExportComptime(m, "CreateDialogParamA", dialog.CreateDialogParamA);
    try environment.addBuiltinExportComptime(m, "MessageBoxW", dialog.MessageBoxW);

    // Additional window
    try environment.addBuiltinExportComptime(m, "SetScrollInfo", scroll.SetScrollInfo);
    try environment.addBuiltinExportComptime(m, "GetScrollInfo", scroll.GetScrollInfo);
    try environment.addBuiltinExportComptime(m, "CopyImage", window.stub_CopyImage);
    try environment.addBuiltinExportComptime(m, "DrawEdge", window.stub_DrawEdge);
    try environment.addBuiltinExportComptime(m, "DrawFocusRect", window.stub_DrawFocusRect);
    try environment.addBuiltinExportComptime(m, "FrameRect", window.stub_FrameRect);
    try environment.addBuiltinExportComptime(m, "EnumWindows", window.EnumWindows);
    try environment.addBuiltinExportComptime(m, "IsChild", window.IsChild);
    try environment.addBuiltinExportComptime(m, "IsWindowEnabled", window.IsWindowEnabled);
    try environment.addBuiltinExportComptime(m, "GetIconInfo", cursor.GetIconInfo);
    try environment.addBuiltinExportComptime(m, "DestroyIcon", window.stub_DestroyIcon);
    try environment.addBuiltinExportComptime(m, "DestroyCursor", window.stub_DestroyCursor);

    // Clipboard
    try environment.addBuiltinModule(cursor.help_viewer);
    try environment.addBuiltinExportComptime(m, "OpenClipboard", clipboard.OpenClipboard);
    try environment.addBuiltinExportComptime(m, "CloseClipboard", clipboard.CloseClipboard);
    try environment.addBuiltinExportComptime(m, "EmptyClipboard", clipboard.EmptyClipboard);
    try environment.addBuiltinExportComptime(m, "GetClipboardData", clipboard.GetClipboardData);
    try environment.addBuiltinExportComptime(m, "SetClipboardData", clipboard.SetClipboardData);
    try environment.addBuiltinExportComptime(m, "IsClipboardFormatAvailable", clipboard.IsClipboardFormatAvailable);
    try environment.addBuiltinExportComptime(m, "GetClipboardOwner", clipboard.GetClipboardOwner);

    // Caret
    try environment.addBuiltinExportComptime(m, "CreateCaret", window.stub_CreateCaret);
    try environment.addBuiltinExportComptime(m, "DestroyCaret", window.stub_DestroyCaret);
    try environment.addBuiltinExportComptime(m, "SetCaretPos", window.stub_SetCaretPos);
    try environment.addBuiltinExportComptime(m, "ShowCaret", window.stub_ShowCaret);
    try environment.addBuiltinExportComptime(m, "HideCaret", window.stub_HideCaret);

    // Europa 1400 compatibility
    try environment.addBuiltinExportComptime(m, "ValidateRect", window.stub_ValidateRect);
    try environment.addBuiltinExportComptime(m, "UnregisterClassA", class.UnregisterClassA);
    try environment.addBuiltinExportComptime(m, "IsWindowVisible", window.IsWindowVisible);
    try environment.addBuiltinExportComptime(m, "CallNextHookEx", hook.CallNextHookEx);
    try environment.addBuiltinExportComptime(m, "MapVirtualKeyA", input.MapVirtualKey);
    try environment.addBuiltinExportComptime(m, "RegisterClassExA", class.RegisterClassExA);
    try environment.addBuiltinExportComptime(m, "BringWindowToTop", window.stub_BringWindowToTop);
    try environment.addBuiltinExportComptime(m, "VkKeyScanA", input.VkKeyScanA);
    try environment.addBuiltinExportComptime(m, "SetCursorPos", input.stub_SetCursorPos);
    try environment.addBuiltinExportComptime(m, "SetWindowsHookExA", hook.SetWindowsHookEx);
    try environment.addBuiltinExportComptime(m, "CallMsgFilterA", hook.CallMsgFilter);
    try environment.addBuiltinExportComptime(m, "CallMsgFilterW", hook.CallMsgFilter);
    try environment.addBuiltinExportComptime(m, "UnhookWindowsHookEx", hook.UnhookWindowsHookEx);
    try environment.addBuiltinExportComptime(m, "GetWindowThreadProcessId", window.GetWindowThreadProcessId);
    try environment.addBuiltinExportComptime(m, "GetWindow", window.GetWindow);
    try environment.addBuiltinExportComptime(m, "GetTopWindow", window.GetTopWindow);

    try environment.addBuiltinExportComptime(m, "LoadAcceleratorsA", accelerator.LoadAcceleratorsA);
    try environment.addBuiltinExportComptime(m, "LoadImageA", resource.stub_LoadImageA);

    // --- Wide (W) variants for Unicode apps ---
    try environment.addBuiltinExportComptime(m, "RegisterClassExW", class.RegisterClassExW);
    try environment.addBuiltinExportComptime(m, "CreateWindowExW", window.CreateWindowExW);
    try environment.addBuiltinExportComptime(m, "DefWindowProcW", window.DefWindowProcW);
    try environment.addBuiltinExportComptime(m, "GetMessageW", message.GetMessageA);
    try environment.addBuiltinExportComptime(m, "PeekMessageW", message.PeekMessageA);
    try environment.addBuiltinExportComptime(m, "DispatchMessageW", message.DispatchMessageA);
    try environment.addBuiltinExportComptime(m, "SendMessageW", message.SendMessageW);
    try environment.addBuiltinExportComptime(m, "PostMessageW", message.PostMessageA);
    try environment.addBuiltinExportComptime(m, "TranslateAcceleratorW", accelerator.TranslateAccelerator);
    try environment.addBuiltinExportComptime(m, "LoadAcceleratorsW", accelerator.LoadAcceleratorsW);
    try environment.addBuiltinExportComptime(m, "LoadStringW", resource.LoadStringW);
    try environment.addBuiltinExportComptime(m, "LoadCursorW", cursor.LoadCursorW);
    try environment.addBuiltinExportComptime(m, "LoadIconW", resource.LoadIconW);
    try environment.addBuiltinExportComptime(m, "LoadImageW", resource.stub_LoadImageW);
    try environment.addBuiltinExportComptime(m, "GetWindowLongW", window.GetWindowLongW);
    try environment.addBuiltinExportComptime(m, "SetWindowLongW", window.SetWindowLongW);
    try environment.addBuiltinExportComptime(m, "SetWindowTextW", window.stub_SetWindowTextW);
    try environment.addBuiltinExportComptime(m, "GetWindowTextW", window.GetWindowTextW);
    try environment.addBuiltinExportComptime(m, "DialogBoxParamW", dialog.DialogBoxParamW);
    try environment.addBuiltinExportComptime(m, "CreateDialogParamW", dialog.CreateDialogParamW);
    try environment.addBuiltinExportComptime(m, "SetDlgItemTextW", dialog.SetDlgItemTextW);
    try environment.addBuiltinExportComptime(m, "GetDlgItemTextW", dialog.GetDlgItemTextW);
    try environment.addBuiltinExportComptime(m, "SendDlgItemMessageW", dialog.SendDlgItemMessageW);
    try environment.addBuiltinExportComptime(m, "IsDialogMessageW", dialog.IsDialogMessageA);
    try environment.addBuiltinExportComptime(m, "SetScrollPos", scroll.SetScrollPos);
    try environment.addBuiltinExportComptime(m, "WinHelpW", dialog.stub_WinHelpA);
    try environment.addBuiltinExportComptime(m, "GetDlgCtrlID", dialog.GetDlgCtrlID);
    try environment.addBuiltinExportComptime(m, "ChildWindowFromPoint", window.ChildWindowFromPoint);
    try environment.addBuiltinExportComptime(m, "ChildWindowFromPointEx", window.ChildWindowFromPointEx);
    try environment.addBuiltinExportComptime(m, "CharNextW", char.CharNextW);
    try environment.addBuiltinExportComptime(m, "DrawTextExW", format.DrawTextExW);
    try environment.addBuiltinExportComptime(m, "DrawTextExA", format.DrawTextExA);
    try environment.addBuiltinExportComptimeVA(m, "wsprintfW", format.wsprintfW, 2);
    try environment.addBuiltinExportComptime(m, "RegisterWindowMessageW", class.RegisterWindowMessageW);

    // Rect utilities (win2k apps: 5-6x each)
    try environment.addBuiltinExportComptime(m, "CopyRect", window.stub_CopyRect);
    try environment.addBuiltinExportComptime(m, "PtInRect", window.stub_PtInRect);
    try environment.addBuiltinExportComptime(m, "OffsetRect", window.stub_OffsetRect);
    try environment.addBuiltinExportComptime(m, "SetRectEmpty", window.stub_SetRectEmpty);
    try environment.addBuiltinExportComptime(m, "IsRectEmpty", window.stub_IsRectEmpty);
    try environment.addBuiltinExportComptime(m, "UnionRect", window.stub_UnionRect);
    try environment.addBuiltinExportComptime(m, "SubtractRect", window.stub_SubtractRect);

    // Window/Class W variants (win2k apps: 3-6x each)
    try environment.addBuiltinExportComptime(m, "FindWindowW", window.stub_FindWindowW);
    try environment.addBuiltinExportComptime(m, "FindWindowExW", window.stub_FindWindowExW);
    try environment.addBuiltinExportComptime(m, "GetClassInfoW", class.GetClassInfoW);
    try environment.addBuiltinExportComptime(m, "GetClassInfoExA", class.GetClassInfoExA);
    try environment.addBuiltinExportComptime(m, "GetClassInfoExW", class.GetClassInfoExW);
    try environment.addBuiltinExportComptime(m, "SystemParametersInfoW", window.SystemParametersInfoW);
    try environment.addBuiltinExportComptime(m, "GetUpdateRect", window.stub_GetUpdateRect);
    try environment.addBuiltinExportComptime(m, "GetWindowDC", window.stub_GetWindowDC);

    // W variant aliases for resource/menu (win2k apps: 3-6x each)
    try environment.addBuiltinExportComptime(m, "LoadMenuW", menu.LoadMenuW);
    try environment.addBuiltinExportComptime(m, "RegisterClassW", class.RegisterClassW);
    try environment.addBuiltinExportComptime(m, "LoadBitmapW", resource.LoadBitmapW);
    try environment.addBuiltinExportComptime(m, "RegisterClipboardFormatW", class.RegisterClipboardFormatW);
    try environment.addBuiltinExportComptime(m, "RemoveMenu", menu.RemoveMenu);
    try environment.addBuiltinExportComptime(m, "AppendMenuW", menu.AppendMenuW);
    try environment.addBuiltinExportComptime(m, "TrackPopupMenuEx", menu.TrackPopupMenuEx);
    try environment.addBuiltinExportComptime(m, "CountClipboardFormats", clipboard.CountClipboardFormats);
    try environment.addBuiltinExportComptime(m, "GetMessagePos", input.GetMessagePos);
    try environment.addBuiltinExportComptime(m, "DrawIcon", icon.DrawIcon);
    try environment.addBuiltinExportComptime(m, "OpenDesktopW", desktop.OpenDesktopW);
    try environment.addBuiltinExportComptime(m, "CloseDesktop", desktop.CloseDesktop);
    try environment.addBuiltinExportComptime(m, "GetThreadDesktop", desktop.GetThreadDesktop);
    try environment.addBuiltinExportComptime(m, "GetProcessWindowStation", desktop.GetProcessWindowStation);
    try environment.addBuiltinExportComptime(m, "SetThreadDesktop", desktop.SetThreadDesktop);
    try environment.addBuiltinExportComptime(m, "OpenWindowStationW", desktop.OpenWindowStationW);
    try environment.addBuiltinExportComptime(m, "SetProcessWindowStation", desktop.SetProcessWindowStation);
    try environment.addBuiltinExportComptime(m, "GetUserObjectInformationW", desktop.GetUserObjectInformationW);
    try environment.addBuiltinExportComptime(m, "GetUserObjectInformationA", desktop.GetUserObjectInformationA);
    try environment.addBuiltinExportComptime(m, "OpenWindowStationA", desktop.OpenWindowStationA);
    try environment.addBuiltinExportComptime(m, "EnumWindowStationsA", desktop.EnumWindowStationsA);
    try environment.addBuiltinExportComptime(m, "EnumDesktopsA", desktop.EnumDesktopsA);
    try environment.addBuiltinExportComptime(m, "GrayStringA", format.GrayStringA);
    try environment.addBuiltinExportComptime(m, "GrayStringW", format.GrayStringW);
    try environment.addBuiltinExportComptime(m, "TabbedTextOutW", format.TabbedTextOutW);
    try environment.addBuiltinExportComptime(m, "GetWindowTextLengthW", window.GetWindowTextLengthW);
    try environment.addBuiltinExportComptime(m, "IsMenu", menu.IsMenu);
    try environment.addBuiltinExportComptime(m, "GetClassNameW", class.GetClassNameW);

    try environment.addBuiltinExportComptime(m, "CharToOemBuffA", stub_CharToOemBuffA);
    try environment.addBuiltinExportComptime(m, "CallWindowProcW", stub_CallWindowProcW);
    try environment.addBuiltinExportComptime(m, "GetMonitorInfoA", GetMonitorInfo);
    try environment.addBuiltinExportComptime(m, "GetMonitorInfoW", GetMonitorInfo);
    try environment.addBuiltinExportComptime(m, "SendMessageTimeoutA", message.SendMessageTimeoutA);
    try environment.addBuiltinExportComptime(m, "SendMessageTimeoutW", message.SendMessageTimeoutW);
    try environment.addBuiltinExportComptime(m, "DdeInitializeW", dde.DdeInitialize);
    try environment.addBuiltinExportComptime(m, "DdeCreateStringHandleW", dde.DdeCreateStringHandleW);
    try environment.addBuiltinExportComptime(m, "DdeQueryStringA", dde.DdeQueryStringA);
    try environment.addBuiltinExportComptime(m, "DdeQueryStringW", dde.DdeQueryStringW);
    try environment.addBuiltinExportComptime(m, "DdeCmpStringHandles", dde.DdeCmpStringHandles);
    try environment.addBuiltinExportComptime(m, "DdeNameService", dde.DdeNameService);
    try environment.addBuiltinExportComptime(m, "GetPriorityClipboardFormat", clipboard.GetPriorityClipboardFormat);
    try environment.addBuiltinExportComptime(m, "GetClipboardViewer", clipboard.GetClipboardViewer);
    try environment.addBuiltinExportComptime(m, "GetOpenClipboardWindow", clipboard.GetOpenClipboardWindow);
    try environment.addBuiltinExportComptime(m, "GetClipboardSequenceNumber", clipboard.GetClipboardSequenceNumber);
    try environment.addBuiltinExportComptime(m, "DdeUninitialize", dde.DdeUninitialize);
    try environment.addBuiltinExportComptime(m, "DdeFreeStringHandle", dde.DdeKeepStringHandle);
    try environment.addBuiltinExportComptime(m, "TranslateAcceleratorA", accelerator.TranslateAccelerator);
    try environment.addBuiltinExportComptime(m, "TranslateMDISysAccel", mdi.TranslateMDISysAccel);
    try environment.addBuiltinExportComptime(m, "CreateMDIWindowA", mdi.CreateMDIWindowA);
    try environment.addBuiltinExportComptime(m, "CreateMDIWindowW", mdi.CreateMDIWindowW);
    try environment.addBuiltinExportComptime(m, "SetClipboardViewer", clipboard.SetClipboardViewer);
    try environment.addBuiltinExportComptime(m, "DdeGetLastError", dde.DdeGetLastError);
    try environment.addBuiltinExportComptime(m, "DdeCreateStringHandleA", dde.DdeCreateStringHandleA);
    try environment.addBuiltinExportComptime(m, "DdeInitializeA", dde.DdeInitialize);
    try environment.addBuiltinExportComptime(m, "ShowScrollBar", scroll.ShowScrollBar);
    try environment.addBuiltinExportComptime(m, "DefMDIChildProcA", mdi.DefMDIChildProcA);
    try environment.addBuiltinExportComptime(m, "DefFrameProcA", mdi.DefFrameProcA);
    try environment.addBuiltinExportComptime(m, "DefFrameProcW", mdi.DefFrameProcW);
    try environment.addBuiltinExportComptime(m, "DefMDIChildProcW", mdi.DefMDIChildProcW);
    try environment.addBuiltinExportComptime(m, "DdeFreeDataHandle", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeUnaccessData", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeAccessData", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "DdeKeepStringHandle", dde.DdeKeepStringHandle);
    try environment.addBuiltinExportComptime(m, "GetMenuStringA", menu.GetMenuStringA);
    try environment.addBuiltinExportComptime(m, "ChangeClipboardChain", clipboard.ChangeClipboardChain);
    try environment.addBuiltinExportComptime(m, "DdeDisconnect", dde.DdeDisconnect);
    try environment.addBuiltinExportComptime(m, "DdeSetUserHandle", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "DdeConnect", dde.DdeConnect);
    try environment.addBuiltinExportComptime(m, "DdeClientTransaction", dde.DdeClientTransaction);
    try environment.addBuiltinExportComptime(m, "DdeGetData", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "SetScrollRange", scroll.SetScrollRange);
    try environment.addBuiltinExportComptime(m, "EnumClipboardFormats", clipboard.EnumClipboardFormats);
    try environment.addBuiltinExportComptime(m, "ScrollWindow", scroll.ScrollWindow);
    try environment.addBuiltinExportComptime(m, "ScrollWindowEx", scroll.ScrollWindowEx);
    try environment.addBuiltinExportComptime(m, "GetClipboardFormatNameA", clipboard.GetClipboardFormatNameA);
    try environment.addBuiltinExportComptime(m, "GetScrollPos", scroll.GetScrollPos);
    try environment.addBuiltinExportComptime(m, "GetScrollRange", scroll.GetScrollRange);
    try environment.addBuiltinExportComptime(m, "LoadBitmapA", resource.LoadBitmapA);
    try environment.addBuiltinExportComptime(m, "DdeQueryConvInfo", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "GetClipboardFormatNameW", clipboard.GetClipboardFormatNameW);
    try environment.addBuiltinExportComptime(m, "SetProcessDefaultLayout", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetProcessDefaultLayout", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "RegisterHotKey", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "UnregisterHotKey", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "OpenInputDesktop", desktop.OpenInputDesktop);
    try environment.addBuiltinExportComptime(m, "WindowFromPoint", window.WindowFromPoint);
    try environment.addBuiltinExportComptime(m, "GetCaretPos", window.GetCaretPos);
    try environment.addBuiltinExportComptime(m, "SetClassLongW", class.SetClassLongA);
    try environment.addBuiltinExportComptime(m, "EnableScrollBar", scroll.EnableScrollBar);
    try environment.addBuiltinExportComptime(m, "wvsprintfW", format.wvsprintfW);
    try environment.addBuiltinExportComptime(m, "RegisterDeviceNotificationW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "SetPropW", window.SetPropW);
    try environment.addBuiltinExportComptime(m, "RemovePropW", window.RemovePropW);
    try environment.addBuiltinExportComptime(m, "MonitorFromPoint", stub_MonitorFromPoint);
    try environment.addBuiltinExportComptime(m, "CreateDialogIndirectParamA", dialog.CreateDialogIndirectParam);
    try environment.addBuiltinExportComptime(m, "CreateDialogIndirectParamW", dialog.CreateDialogIndirectParam);
    try environment.addBuiltinExportComptime(m, "UnhookWindowsHook", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetWindowsHookW", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "DefDlgProcW", dialog.DefDlgProcW);
    try environment.addBuiltinExportComptime(m, "GetPropW", window.GetPropW);
    try environment.addBuiltinExportComptime(m, "UnregisterDeviceNotification", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "InvertRect", window.InvertRect);
    try environment.addBuiltinExportComptime(m, "PostThreadMessageW", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "CharLowerBuffW", char.CharLowerBuffW);
    try environment.addBuiltinExportComptime(m, "GetGuiResources", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetMenuDefaultItem", menu.SetMenuDefaultItem);
    try environment.addBuiltinExportComptime(m, "GetMenuDefaultItem", menu.GetMenuDefaultItem);
    try environment.addBuiltinExportComptime(m, "EnumWindowStationsW", desktop.EnumWindowStationsW);
    try environment.addBuiltinExportComptime(m, "GetClassLongW", class.GetClassLongA);
    try environment.addBuiltinExportComptime(m, "IsHungAppWindow", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "EnumDesktopsW", desktop.EnumDesktopsW);
    try environment.addBuiltinExportComptime(m, "CloseWindowStation", desktop.CloseWindowStation);
    try environment.addBuiltinExportComptime(m, "InternalGetWindowText", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "EndTask", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "ShowWindowAsync", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "CascadeWindows", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "TileWindows", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "SwitchToThisWindow", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "GetLastActivePopup", stub_GetLastActivePopup);
    try environment.addBuiltinExportComptime(m, "OpenIcon", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetShellWindow", stub_ret0_0);
    try environment.addBuiltinExportComptime(m, "BeginDeferWindowPos", stub_BeginDeferWindowPos);
    try environment.addBuiltinExportComptime(m, "DeferWindowPos", stub_DeferWindowPos);
    try environment.addBuiltinExportComptime(m, "EndDeferWindowPos", stub_EndDeferWindowPos);
    try environment.addBuiltinExportComptime(m, "GetMenuItemInfoW", menu.GetMenuItemInfoW);
    try environment.addBuiltinExportComptime(m, "GetDialogBaseUnits", stub_GetDialogBaseUnits);
    try environment.addBuiltinExportComptime(m, "MonitorFromRect", stub_MonitorFromRect);
    try environment.addBuiltinExportComptime(m, "GetUpdateRgn", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "GetDCEx", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "AllowSetForegroundWindow", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetMenuItemRect", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "MonitorFromWindow", stub_MonitorFromWindow);
    try environment.addBuiltinExportComptime(m, "OemToCharBuffA", stub_CharToOemBuffA);
    try environment.addBuiltinExportComptime(m, "SetWindowsHookExW", hook.SetWindowsHookEx);
    try environment.addBuiltinExportComptime(m, "GetNextDlgTabItem", dialog.GetNextDlgTabItem);

    // --- Unicode (W) USER32 stubs ---
    try environment.addBuiltinExportComptime(m, "CharPrevW", char.CharPrevW);
    try environment.addBuiltinExportComptime(m, "CharUpperBuffW", char.CharUpperBuffW);
    try environment.addBuiltinExportComptime(m, "CreateIconIndirect", cursor.CreateIconIndirect);
    try environment.addBuiltinExportComptime(m, "DialogBoxIndirectParamA", dialog.DialogBoxIndirectParam);
    try environment.addBuiltinExportComptime(m, "DialogBoxIndirectParamW", dialog.DialogBoxIndirectParam);
    try environment.addBuiltinExportComptime(m, "DrawAnimatedRects", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "GetMenuStringW", menu.GetMenuStringW);
    try environment.addBuiltinExportComptime(m, "InsertMenuW", menu.stub_InsertMenuW);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaNumericA", stub_IsCharAlphaNumericA);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaNumericW", stub_IsCharAlphaNumericW);
    try environment.addBuiltinExportComptime(m, "IsCharLowerA", stub_IsCharLowerA);
    try environment.addBuiltinExportComptime(m, "IsCharLowerW", stub_IsCharLowerW);
    try environment.addBuiltinExportComptime(m, "IsCharUpperA", stub_IsCharUpperA);
    try environment.addBuiltinExportComptime(m, "IsCharUpperW", stub_IsCharUpperW);
    try environment.addBuiltinExportComptime(m, "IsWindowUnicode", window.IsWindowUnicode);
    try environment.addBuiltinExportComptime(m, "MessageBoxExA", dialog.MessageBoxExA);
    try environment.addBuiltinExportComptime(m, "MessageBoxExW", dialog.MessageBoxExW);
    try environment.addBuiltinExportComptime(m, "MessageBoxIndirectW", dialog.MessageBoxIndirectW);
    try environment.addBuiltinExportComptime(m, "ShowOwnedPopups", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "UnregisterClassW", class.UnregisterClassW);

    // --- hgb.exe USER32 stubs ---
    try environment.addBuiltinExportComptime(m, "GetClassInfoA", class.GetClassInfoA);
    try class.registerSystemProcs(environment, m);
    try environment.addBuiltinExportComptime(m, "CallWindowProcA", stub_CallWindowProcA);
    try environment.addBuiltinExportComptime(m, "WaitMessage", message.WaitMessage);
    try environment.addBuiltinExportComptime(m, "WaitForInputIdle", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetWindowRgn", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "SetPropA", window.SetPropA);
    try environment.addBuiltinExportComptime(m, "RemovePropA", window.RemovePropA);
    try environment.addBuiltinExportComptime(m, "GetWindowRgn", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "GetPropA", window.GetPropA);
    try environment.addBuiltinExportComptime(m, "GetKeyNameTextA", keys.GetKeyNameTextA);
    try environment.addBuiltinExportComptime(m, "GetCursor", cursor.GetCursor);
    try environment.addBuiltinExportComptime(m, "GetCursorInfo", cursor.GetCursorInfo);
    try environment.addBuiltinExportComptime(m, "CreateCursor", cursor.CreateCursor);
    try environment.addBuiltinExportComptime(m, "CopyIcon", cursor.CopyIcon);
    try environment.addBuiltinExportComptime(m, "EnumThreadWindows", window.EnumThreadWindows);
    try environment.addBuiltinExportComptime(m, "CreateIcon", cursor.CreateIcon);

    try environment.addBuiltinExportComptime(m, "wvsprintfA", format.wvsprintfA);
    try environment.addBuiltinExportComptime(m, "mouse_event", keys.mouse_event);
    try environment.addBuiltinExportComptime(m, "keybd_event", keys.keybd_event);
    try environment.addBuiltinExportComptime(m, "ToUnicode", keys.ToUnicode);
    try environment.addBuiltinExportComptime(m, "ToAscii", keys.ToAscii);
    try environment.addBuiltinExportComptime(m, "TabbedTextOutA", format.TabbedTextOutA);
    try environment.addBuiltinExportComptime(m, "SetParent", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetMenuItemInfoW", menu.SetMenuItemInfoW);
    try environment.addBuiltinExportComptime(m, "SetMenuItemInfoA", menu.SetMenuItemInfoA);
    try environment.addBuiltinExportComptime(m, "SetMenuItemBitmaps", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "OpenDesktopA", desktop.OpenDesktopA);
    try environment.addBuiltinExportComptime(m, "ModifyMenuW", menu.ModifyMenuW);
    try environment.addBuiltinExportComptime(m, "ModifyMenuA", menu.ModifyMenuA);
    try environment.addBuiltinExportComptime(m, "MapVirtualKeyW", input.MapVirtualKey);
    try environment.addBuiltinExportComptime(m, "LookupIconIdFromDirectoryEx", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "LockWindowUpdate", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "LoadKeyboardLayoutA", input.onlyKeyboardLayout);
    try environment.addBuiltinExportComptime(m, "LoadKeyboardLayoutW", input.onlyKeyboardLayout);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaA", stub_IsCharAlphaA);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaW", stub_IsCharAlphaW);
    try environment.addBuiltinExportComptime(m, "InsertMenuItemW", menu.InsertMenuItemW);
    try environment.addBuiltinExportComptime(m, "GetTabbedTextExtentW", format.GetTabbedTextExtentW);
    try environment.addBuiltinExportComptime(m, "GetTabbedTextExtentA", format.GetTabbedTextExtentA);
    try environment.addBuiltinExportComptime(m, "GetMenuItemInfoA", menu.GetMenuItemInfoA);
    try environment.addBuiltinExportComptime(m, "GetMenuItemID", menu.GetMenuItemID);
    try environment.addBuiltinExportComptime(m, "FindWindowExA", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "EnumDesktopWindows", desktop.EnumDesktopWindows);
    try environment.addBuiltinExportComptime(m, "EnumChildWindows", window.EnumChildWindows);
    try environment.addBuiltinExportComptime(m, "DrawIconEx", icon.DrawIconEx);
    try environment.addBuiltinExportComptime(m, "DrawFrameControl", @import("user32/frame_control.zig").DrawFrameControl);
    try environment.addBuiltinExportComptime(m, "CreateIconFromResourceEx", cursor.CreateIconFromResourceEx);
    try environment.addBuiltinExportComptime(m, "CreateIconFromResource", cursor.CreateIconFromResource);
    try environment.addBuiltinExportComptime(m, "CreateAcceleratorTableA", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "CharPrevExA", char.CharPrevExA);
    try environment.addBuiltinExportComptime(m, "CharNextExA", char.CharNextExA);
    try environment.addBuiltinExportComptime(m, "AttachThreadInput", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "CharLowerBuffA", char.CharLowerBuffA);
    try environment.addBuiltinExportComptime(m, "CharUpperBuffA", char.CharUpperBuffA);
    try environment.addBuiltinExportComptime(m, "ActivateKeyboardLayout", input.onlyKeyboardLayout);
}

// --- Generic stubs (imported from stub_common) ---

const stub_common = @import("shared.zig");
const stub_ret0_0 = stub_common.stub_args(0);
const stub_ret0_1 = stub_common.stub_args(1);

const stub_ret0_2 = stub_common.stub_args(2);
const stub_ret0_3 = stub_common.stub_args(3);
const stub_ret0_4 = stub_common.stub_args(4);
const stub_ret0_5 = stub_common.stub_args(5);
const stub_ret0_6 = stub_common.stub_args(6);
const stub_ret0_7 = stub_common.stub_args(7);
const stub_ret0_8 = stub_common.stub_args(8);
const stub_ret0_9 = stub_common.stub_args(9);
// --- Shared Types ---

/// Shared types/state live in user32/state.zig so submodules read them
/// without importing this facade (which imports them).
const state = @import("user32/state.zig");

// --- Renderer Input Callbacks ---

fn handleCommand(id: u32) void {
    // Auto checkboxes/radios toggle their state on click before the
    // WM_COMMAND is delivered (real button-class behavior).
    const msg_mod = @import("user32/message.zig");
    msg_mod.toggleAutoButton(id);
    state.postCommand(id);
}

fn handleContextMenuChosen() void {
    state.wakeQueue();
}

fn handleClose() void {
    state.postGenericMessage(w32.WM_CLOSE, 0, 0);
}

fn handleExternalResize(clientW: i32, clientH: i32, sizeType: usize) void {
    if (clientW <= 0 or clientH <= 0) return;

    const adj = state.calcFrameAdjustments(state.getWindowStyle(), state.getWindowHasMenu(), state.getWindowExStyle());
    state.setCurrentClientWidth(clientW);
    state.setCurrentClientHeight(clientH);
    state.setWindowWidth(clientW + adj.left + adj.right);
    state.setWindowHeight(clientH + adj.top + adj.bottom);

    const w: u32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(clientW)))));
    const h: u32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(clientH)))));
    window.placeScrollBars(state.activeTargetHwnd());
    state.postGenericMessage(w32.WM_SIZE, sizeType, @as(isize, @intCast((h << 16) | w)));
}

/// Keys whose last event was a press. Some frontends update `keyboard_state`
/// before they report the key, so that does not tell a repeat.
var held_keys: [256]bool = @splat(false);

fn handleKeyEvent(vk_code: usize, is_down: bool) void {
    const renderer = @import("../gui/renderer.zig");
    const dinput = @import("dinput.zig");
    const vk: u8 = @intCast(vk_code & 0xFF);

    // Store the key and read the Alt bit as one step: a GUI thread handling
    // Alt concurrently could otherwise rewrite the keyboard map this event is
    // classified from.
    renderer.input_mutex.lock();
    renderer.keyboard_state[vk] = if (is_down) 0x80 else 0;
    // Alt key (VK_MENU=0x12) held → use WM_SYSKEYDOWN/WM_SYSKEYUP (0x0104/0x0105)
    // Alt key itself also gets WM_SYSKEYDOWN
    const alt_held = (renderer.keyboard_state[0x12] & 0x80) != 0;
    renderer.input_mutex.unlock();
    const is_alt_key = (vk == 0x12);
    const is_sys = alt_held or is_alt_key;

    // Push into DirectInput keyboard event buffer (VK → DIK scancode)
    const scancode: u32 = dinput.vkToDIK(vk_code);
    if (scancode != 0) {
        dinput.pushKeyEvent(@intCast(scancode), is_down);
    }

    const msg_id: u32 = if (is_sys)
        (if (is_down) w32.WM_SYSKEYDOWN else w32.WM_SYSKEYUP)
    else
        (if (is_down) w32.WM_KEYDOWN else w32.WM_KEYUP);

    const was_down = @atomicRmw(bool, &held_keys[vk], .Xchg, is_down, .monotonic);
    // Repeat count 1, the scan code, and the flags of the key.
    var lp: u32 = 1 | (scancode & 0x7F) << 16;
    if (scancode & 0x80 != 0) lp |= 1 << 24; // extended key
    if (alt_held) lp |= 1 << 29; // Alt context code
    if (was_down) lp |= 1 << 30; // previous state: a repeat, or a release
    if (!is_down) lp |= 1 << 31; // transition state

    // Real Win32 routes keyboard messages to the FOCUSED window. If a child
    // control has focus (SetFocus / IsDialogMessage Tab), deliver there so
    // WM_KEYDOWN → TranslateMessage → WM_CHAR reaches the edit control etc.
    const focused = state.getFocusedHwnd();
    const target_hwnd = if (focused != 0) focused else state.getGlobalHwnd();
    state.postMessageTo(target_hwnd, msg_id, vk_code, @as(isize, @intCast(@as(i32, @bitCast(lp)))));
}

fn handleWheelEvent(delta: i32, x: i32, y: i32) void {
    // WM_MOUSEWHEEL: wParam = (delta << 16) | key flags, lParam = screen coords
    const w: u32 = @bitCast(@as(i32, delta) << 16);
    const area = window.clientArea(0);
    const lp: i32 = ((area.top +% y & 0xFFFF) << 16) | (area.left +% x & 0xFFFF);
    state.postGenericMessage(w32.WM_MOUSEWHEEL, w, @intCast(lp));
}

fn handleMouseEvent(msg_id: u32, x: i32, y: i32) void {
    // Track last known mouse position for GetCursorPos
    const rend = @import("../gui/renderer.zig");
    const dinput = @import("dinput.zig");

    // Accumulate position, deltas and button state under the input lock so
    // two GUI threads reporting the same pointer cannot lose a delta. The
    // DirectInput events are recorded here and replayed after the lock is
    // dropped, so dinput's own buffer is never touched with it held.
    rend.input_mutex.lock();
    const dx = x - rend.last_mouse_x;
    const dy = y - rend.last_mouse_y;
    rend.mouse_dx += dx;
    rend.mouse_dy += dy;
    rend.last_mouse_x = x;
    rend.last_mouse_y = y;

    // Button state for DirectInput mouse (0x80 = pressed). The buttons are
    // numbered as in `mouse_buttons`, and DIMOFS_BUTTON0 = 12.
    const button: ?struct { index: u8, pressed: u8 } = switch (msg_id) {
        w32.WM_LBUTTONDOWN => .{ .index = 0, .pressed = 0x80 },
        w32.WM_LBUTTONUP => .{ .index = 0, .pressed = 0 },
        w32.WM_RBUTTONDOWN => .{ .index = 1, .pressed = 0x80 },
        w32.WM_RBUTTONUP => .{ .index = 1, .pressed = 0 },
        w32.WM_MBUTTONDOWN => .{ .index = 2, .pressed = 0x80 },
        w32.WM_MBUTTONUP => .{ .index = 2, .pressed = 0 },
        else => null,
    };
    if (button) |b| rend.mouse_buttons[b.index] = b.pressed;
    // The buttons and keys that are down with this event: MK_*.
    var wParam: usize = 0;
    for (rend.mouse_buttons[0..3], [_]usize{ w32.MK_LBUTTON, w32.MK_RBUTTON, 0x10 }) |state_byte, flag| if (state_byte != 0) {
        wParam |= flag;
    };
    if (rend.keyboard_state[0x10] & 0x80 != 0) wParam |= 0x4; // MK_SHIFT
    if (rend.keyboard_state[0x11] & 0x80 != 0) wParam |= 0x8; // MK_CONTROL
    rend.input_mutex.unlock();

    if (dx != 0) dinput.pushMouseEvent(0, @bitCast(dx)); // DIMOFS_X = 0
    if (dy != 0) dinput.pushMouseEvent(4, @bitCast(dy)); // DIMOFS_Y = 4
    if (button) |b| dinput.pushMouseEvent(12 + b.index, b.pressed);

    const target = window.hitTestMouse(window.frontWindow(), x, y);
    // The frame of a window: WM_NC* has the numbers of WM_MOUSE* less this.
    const id = second(msg_id, target.hwnd, target.part != 1, x, y) - @as(u32, if (target.part != 1) 0x160 else 0);
    if (target.part != 1) wParam = target.part;
    // lParam = MAKELPARAM(x, y) = (y << 16) | (x & 0xFFFF)
    const lx: u32 = @as(u32, @bitCast(target.x)) & 0xFFFF;
    const ly: u32 = @as(u32, @bitCast(target.y)) & 0xFFFF;
    const lParam: isize = @intCast(@as(i32, @bitCast((ly << 16) | lx)));

    state.postMessageTo(target.hwnd, id, wParam, lParam);
}

/// The last press of a button, for the next to make a double click with.
var last_press: struct { id: u32 = 0, hwnd: usize = 0, x: i32 = 0, y: i32 = 0, at: i64 = 0 } = .{};

/// `msg_id`, or that of a double click for the second press in a row on the same place, on
/// a frame or on a window whose class has CS_DBLCLKS. Only the frontend's thread calls it.
fn second(msg_id: u32, hwnd: usize, on_frame: bool, x: i32, y: i32) u32 {
    const CS_DBLCLKS = 0x8;
    const reach = 2; // SM_CXDOUBLECLK, SM_CYDOUBLECLK are 4 across.
    switch (msg_id) {
        w32.WM_LBUTTONDOWN, w32.WM_RBUTTONDOWN, w32.WM_MBUTTONDOWN => {},
        else => return msg_id,
    }
    const now = @import("../runtime.zig").monoMilliTimestamp();
    const before = last_press;
    last_press = .{ .id = msg_id, .hwnd = hwnd, .x = x, .y = y, .at = now };
    if (before.id != msg_id or before.hwnd != hwnd or now - before.at > double_click_ms or @abs(x -| before.x) > reach or @abs(y -| before.y) > reach) return msg_id;
    const of_class = if (window.classOf(hwnd)) |entry| entry.class.style & CS_DBLCLKS != 0 else false;
    if (!on_frame and !of_class) return msg_id;
    last_press = .{};
    return msg_id + 2;
}

/// GetDoubleClickTime.
const double_click_ms = 500;

// --- SEH / WndProc Safe Call ---

const FAKE_HMONITOR: usize = 0xD0000001;

// --- Monitor functions ---
// All return a valid HMONITOR since we have a single virtual monitor
fn stub_MonitorFromWindow(hwnd: usize, dwFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = hwnd;
    _ = dwFlags;
    if (trace.enable_tracing) trace.print("USER32: MonitorFromWindow -> 0x{x}\n", .{FAKE_HMONITOR});
    return FAKE_HMONITOR;
}

fn stub_MonitorFromPoint(ptX: i32, ptY: i32, dwFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = ptX;
    _ = ptY;
    _ = dwFlags;
    if (trace.enable_tracing) trace.print("USER32: MonitorFromPoint -> 0x{x}\n", .{FAKE_HMONITOR});
    return FAKE_HMONITOR;
}

fn stub_MonitorFromRect(lprc: usize, dwFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = lprc;
    _ = dwFlags;
    if (trace.enable_tracing) trace.print("USER32: MonitorFromRect -> 0x{x}\n", .{FAKE_HMONITOR});
    return FAKE_HMONITOR;
}

/// MONITORINFO without the device name of MONITORINFOEX. The one monitor has the
/// size of SM_CXSCREEN and SM_CYSCREEN and the work area of SPI_GETWORKAREA.
fn GetMonitorInfo(hMonitor: usize, lpmi: usize) callconv(w32cc.WINAPI) i32 {
    _ = hMonitor;
    if (lpmi == 0) return 0;
    const mi: *align(1) w32.MONITORINFO = @ptrFromInt(trace.addr(lpmi));
    if (mi.cbSize < 40) return 0;
    mi.rcMonitor = .{ .left = 0, .top = 0, .right = 1024, .bottom = 768 };
    mi.rcWork = .{ .left = 0, .top = 0, .right = 1024, .bottom = 738 };
    mi.dwFlags = w32.MONITORINFOF_PRIMARY;
    return 1;
}

// --- GetDialogBaseUnits ---
// Returns MAKELONG(baseX, baseY) where baseX is average char width and
// baseY is char height of the system font. A dialog unit is baseX/4 by
// baseY/8 pixels, so these values define the guest-visible conversion:
// (7, 15) makes MapDialogRect and the host renderers (gui/app.js and
// gui/fltk_bridge.cpp DLG_SCALE, 1.75 x 1.875 exactly) agree. With (8, 16) a
// guest that maps its own dialog with the documented formula would place it 14%
// wider and 6% taller than the surface shown.
pub const dialog_base_units_x: u32 = 7;
pub const dialog_base_units_y: u32 = 15;
fn stub_GetDialogBaseUnits() callconv(w32cc.WINAPI) u32 {
    return dialog_base_units_x | (dialog_base_units_y << 16); // MAKELONG(7, 15)
}

fn stub_CallWindowProcA(lpPrevWndFunc: usize, hWnd: usize, msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return callWindowProc(lpPrevWndFunc, hWnd, msg, wParam, lParam, false);
}

fn stub_CallWindowProcW(lpPrevWndFunc: usize, hWnd: usize, msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return callWindowProc(lpPrevWndFunc, hWnd, msg, wParam, lParam, true);
}

fn callWindowProc(proc: usize, hWnd: usize, msg: u32, wParam: usize, lParam: isize, wide: bool) isize {
    if (trace.enable_tracing) trace.print("USER32: CallWindowProc(proc={x}, hwnd={x}, msg={x})\n", .{ proc, hWnd, msg });
    if (proc == 0) return message.controlProc(hWnd, msg, wParam, lParam, wide);
    var err_flag: u32 = 0;
    return state.callWndProcSafe(proc, hWnd, msg, wParam, lParam, &err_flag);
}

// --- CharToOemBuffA / OemToCharBuffA ---
// For Latin-1 (Western European), these are identity copies. cchDstLength is
// the size of the destination in characters, so the copy stops at whichever
// comes first: the source terminator or the destination size. Win32 returns the
// number of characters converted, not TRUE.
fn stub_CharToOemBuffA(lpszSrc: usize, lpszDst: usize, cchDstLength: u32) callconv(w32cc.WINAPI) i32 {
    if (lpszSrc == 0 or lpszDst == 0 or cchDstLength == 0) return 0;
    const src = @as([*]const u8, @ptrFromInt(trace.addr(lpszSrc)));
    const dst = @as([*]u8, @ptrFromInt(trace.addr(lpszDst)));
    var i: u32 = 0;
    while (i < cchDstLength and src[i] != 0) : (i += 1) dst[i] = src[i];
    return @intCast(i);
}

// --- GetLastActivePopup ---
// Returns the most recently active popup window owned by hWnd.
// If hWnd has no popup, returns hWnd itself.
fn stub_GetLastActivePopup(hWnd: usize) callconv(w32cc.WINAPI) usize {
    return hWnd; // No popups → return hWnd itself
}

// --- DeferWindowPos API ---
var defer_wp_counter: usize = 0xDEFE0001;

fn stub_BeginDeferWindowPos(nNumWindows: i32) callconv(w32cc.WINAPI) usize {
    _ = nNumWindows;
    const handle = @atomicRmw(usize, &defer_wp_counter, .Add, 1, .monotonic);
    if (trace.enable_tracing) trace.print("USER32: BeginDeferWindowPos -> 0x{x}\n", .{handle});
    return handle;
}

/// Moves the window at once: nothing is shown in between anyway.
fn stub_DeferWindowPos(hWinPosInfo: usize, hWnd: usize, hWndInsertAfter: usize, x: i32, y: i32, cx: i32, cy: i32, uFlags: u32) callconv(w32cc.WINAPI) usize {
    return if (window.stub_SetWindowPos(hWnd, hWndInsertAfter, x, y, cx, cy, uFlags) != 0) hWinPosInfo else 0;
}

fn stub_EndDeferWindowPos(hWinPosInfo: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWinPosInfo;
    return 1; // TRUE
}

// Tests

test "key and mouse messages carry their state" {
    const renderer = @import("../gui/renderer.zig");
    const saved = .{ state.pending_messages_head, state.pending_messages_tail, renderer.last_mouse_x, renderer.last_mouse_y };
    defer {
        state.pending_messages_head, state.pending_messages_tail, renderer.last_mouse_x, renderer.last_mouse_y = saved;
    }
    const last = struct {
        fn f() state.MSG {
            return state.pending_messages[(state.pending_messages_head + state.pending_messages.len - 1) % state.pending_messages.len];
        }
    }.f;
    for ([_]bool{ true, true, false }, [_]u32{ 0x001E_0001, 0x401E_0001, 0xC01E_0001 }) |down, lParam| {
        handleKeyEvent('A', down);
        try std.testing.expectEqual(lParam, last().lParam);
    }
    for ([_]u32{ w32.WM_LBUTTONDOWN, w32.WM_MOUSEMOVE, w32.WM_LBUTTONUP }, [_]u32{ 1, 1, 0 }) |id, wParam| {
        handleMouseEvent(id, 5, 6);
        try std.testing.expectEqual([3]u32{ id, wParam, 6 << 16 | 5 }, [3]u32{ last().message, last().wParam, last().lParam });
    }
}

test "calcFrameAdjustments returns correct bounds" {
    // 1. Thick frame + Caption
    const adj1 = state.calcFrameAdjustments(state.WS_THICKFRAME | state.WS_CAPTION, false, 0);
    try std.testing.expectEqual(@as(i32, state.SM_CXFRAME), adj1.left);
    try std.testing.expectEqual(@as(i32, state.SM_CXFRAME), adj1.right);
    try std.testing.expectEqual(@as(i32, state.SM_CYFRAME + state.SM_CYCAPTION), adj1.top);
    try std.testing.expectEqual(@as(i32, state.SM_CYFRAME), adj1.bottom);

    // 2. Dialog frame + Menu
    const adj2 = state.calcFrameAdjustments(state.WS_DLGFRAME, true, 0);
    try std.testing.expectEqual(@as(i32, state.SM_CXDLGFRAME), adj2.left);
    try std.testing.expectEqual(@as(i32, state.SM_CXDLGFRAME), adj2.right);
    try std.testing.expectEqual(@as(i32, state.SM_CYDLGFRAME + state.SM_CYMENU), adj2.top);
    try std.testing.expectEqual(@as(i32, state.SM_CYDLGFRAME), adj2.bottom);

    // 3. Border + Client Edge
    const adj3 = state.calcFrameAdjustments(state.WS_BORDER, false, state.WS_EX_CLIENTEDGE);
    try std.testing.expectEqual(@as(i32, state.SM_CXBORDER + state.SM_CXEDGE), adj3.left);
    try std.testing.expectEqual(@as(i32, state.SM_CXBORDER + state.SM_CXEDGE), adj3.right);
    try std.testing.expectEqual(@as(i32, state.SM_CYBORDER + state.SM_CYEDGE), adj3.top);
    try std.testing.expectEqual(@as(i32, state.SM_CYBORDER + state.SM_CYEDGE), adj3.bottom);

    // 4. No frame, no caption, no menu: zero adjustments. A stray bit must
    // not invent a border a frameless guest window does not have.
    const adj0 = state.calcFrameAdjustments(0, false, 0);
    try std.testing.expectEqual(@as(i32, 0), adj0.left);
    try std.testing.expectEqual(@as(i32, 0), adj0.top);
    try std.testing.expectEqual(@as(i32, 0), adj0.right);
    try std.testing.expectEqual(@as(i32, 0), adj0.bottom);

    // 5. Scrollbars widen only right/bottom, caption adds only to top.
    // WS_CAPTION is both caption bits; a single caption bit adds nothing.
    const adj_scroll = state.calcFrameAdjustments(state.WS_VSCROLL | state.WS_HSCROLL, false, 0);
    try std.testing.expectEqual(@as(i32, 0), adj_scroll.left);
    try std.testing.expectEqual(@as(i32, 0), adj_scroll.top);
    try std.testing.expectEqual(@as(i32, 16), adj_scroll.right);
    try std.testing.expectEqual(@as(i32, 16), adj_scroll.bottom);
    const adj_half_caption = state.calcFrameAdjustments(state.WS_CAPTION & ~@as(u32, 0x00C00000), false, 0);
    try std.testing.expectEqual(@as(i32, 0), adj_half_caption.top);

    // 6. WindowEdge and StaticEdge ex-styles stack with ClientEdge widths.
    const adj_wedge = state.calcFrameAdjustments(0, false, state.WS_EX_WINDOWEDGE);
    try std.testing.expectEqual(@as(i32, state.SM_CXEDGE), adj_wedge.left);
    try std.testing.expectEqual(@as(i32, state.SM_CXEDGE), adj_wedge.right);
    try std.testing.expectEqual(@as(i32, state.SM_CYEDGE), adj_wedge.top);
    try std.testing.expectEqual(@as(i32, state.SM_CYEDGE), adj_wedge.bottom);
    const adj_sedge = state.calcFrameAdjustments(0, false, state.WS_EX_STATICEDGE);
    try std.testing.expectEqual(@as(i32, state.SM_CXBORDER), adj_sedge.left);
    try std.testing.expectEqual(@as(i32, state.SM_CYBORDER), adj_sedge.top);
    try std.testing.expectEqual(@as(i32, state.SM_CYBORDER), adj_sedge.bottom);
}

// IsCharAlphaA/W, IsCharAlphaNumericA/W, IsCharLowerA/W, IsCharUpperA/W.
// The A variants take a CHAR in the ANSI code page, the W variants a WCHAR,
// so each test classifies the argument at the width and encoding the guest
// passed it with. Truncating a WCHAR to a byte to reuse the ASCII test would
// read the wrong character: U+0179 (Z acute, upper case) has 0x79 ('y') as
// its low byte.
fn isCharTestAnsi(comptime pred: fn (u16) bool, c: usize) i32 {
    return if (pred(@intCast(ansi.byteToCodepoint(@truncate(c))))) 1 else 0;
}

fn isCharTestWide(comptime pred: fn (u16) bool, c: usize) i32 {
    return if (pred(@truncate(c))) 1 else 0;
}

/// A letter or a decimal digit. The digits are the ASCII range; the non-ASCII
/// decimal digit blocks (Arabic-Indic, Devanagari) are not classified.
fn isAlphaNumeric(c: u16) bool {
    return unicase.isAlphabetic(c) or (c >= '0' and c <= '9');
}

fn stub_IsCharAlphaNumericA(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestAnsi(isAlphaNumeric, c);
}
fn stub_IsCharAlphaNumericW(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestWide(isAlphaNumeric, c);
}
fn stub_IsCharAlphaA(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestAnsi(unicase.isAlphabetic, c);
}
fn stub_IsCharAlphaW(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestWide(unicase.isAlphabetic, c);
}
fn stub_IsCharLowerA(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestAnsi(unicase.isLower, c);
}
fn stub_IsCharLowerW(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestWide(unicase.isLower, c);
}
fn stub_IsCharUpperA(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestAnsi(unicase.isUpper, c);
}
fn stub_IsCharUpperW(c: usize) callconv(w32cc.WINAPI) i32 {
    return isCharTestWide(unicase.isUpper, c);
}

test "IsCharAlpha/Lower/Upper classify the whole WCHAR, not its low byte" {
    // U+0179 is an upper-case Z with an acute; its low byte is 'y'.
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharUpperW(0x0179));
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharLowerW(0x0179));
    // U+00DF (sharp s) and U+0178 (Y diaeresis) are the reverse trap: the
    // mappings report them as the other case.
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharUpperW(0x00DF));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharLowerW(0x00DF));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharUpperW(0x0178));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharAlphaW(0x00DF));
    // Cyrillic and Greek, above the Latin-1 range.
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharUpperW(0x0416));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharLowerW(0x0436));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharLowerW(0x03B1));
    // ASCII keeps its answers, and a non-letter stays a non-letter.
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharUpperW('A'));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharLowerW('a'));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharAlphaNumericW('7'));
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharAlphaW('7'));
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharAlphaW(' '));
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharUpperW(0x4F60));
}

test "IsCharAlphaA classifies the ANSI code page" {
    // CP1252 0xE9 is e acute: a lower-case letter even though the byte is
    // outside ASCII, and 0x80 is the euro sign, which is not a letter.
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharLowerA(0xE9));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharUpperA(0xC9));
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharUpperA(0xE9));
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharAlphaA(0x80));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharAlphaA(0xDF));
    try std.testing.expectEqual(@as(i32, 1), stub_IsCharUpperA('Z'));
    try std.testing.expectEqual(@as(i32, 0), stub_IsCharLowerA('Z'));
}

// Window info / hwnd text registry lifecycle: entries must be removed on
// destroy so create/destroy cycles stay bounded.
test "removeWindowInfo drops destroyed windows" {
    const saved_table = state.window_info_table;
    const saved_count = state.window_info_count;
    defer {
        state.window_info_table = saved_table;
        state.window_info_count = saved_count;
    }

    state.window_info_count = 0;
    _ = state.getWindowInfo(0x1111).?;
    _ = state.getWindowInfo(0x2222).?;
    _ = state.getWindowInfo(0x3333).?;
    try std.testing.expectEqual(@as(usize, 3), state.window_info_count);

    state.setWndProc(0x1111, 0xBEEF);
    state.removeWindowInfo(0x2222);
    try std.testing.expectEqual(@as(usize, 2), state.window_info_count);
    for (state.window_info_table[0..state.window_info_count]) |*e| {
        try std.testing.expect(e.hwnd != 0x2222);
    }

    // Remaining lookups still resolve.
    try std.testing.expectEqual(@as(usize, 0xBEEF), state.getWndProc(0x1111).?);

    state.removeWindowInfo(0x1111);
    state.removeWindowInfo(0x3333);
    try std.testing.expectEqual(@as(usize, 0), state.window_info_count);
}

test "read-only probes neither allocate nor resurrect dead windows" {
    const saved_table = state.window_info_table;
    const saved_count = state.window_info_count;
    defer {
        state.window_info_table = saved_table;
        state.window_info_count = saved_count;
    }

    state.window_info_count = 0;
    state.setWndProc(0x7777, 0xBEEF);
    try std.testing.expectEqual(@as(usize, 1), state.window_info_count);
    state.removeWindowInfo(0x7777);
    try std.testing.expectEqual(@as(usize, 0), state.window_info_count);
    try std.testing.expectEqual(@as(?usize, null), state.getWndProc(0x7777));
    try std.testing.expectEqual(@as(?*state.WindowInfo, null), state.findWindowInfo(0x7777));
    for (0..MAX_WINDOWS) |i| {
        _ = state.findWindowInfo(0x9000 + i);
    }
    try std.testing.expectEqual(@as(usize, 0), state.window_info_count);
}

test "removing a window text drops destroyed windows" {
    const saved_texts = state.hwnd_texts;
    defer state.hwnd_texts = saved_texts;

    state.hwnd_texts.count = 0;
    state.hwnd_texts.set(0x4444, "hello");
    state.hwnd_texts.set(0x5555, "world");
    try std.testing.expectEqual(@as(usize, 2), state.hwnd_texts.count);

    state.hwnd_texts.remove(0x4444);
    try std.testing.expectEqual(@as(usize, 1), state.hwnd_texts.count);
    var text_buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("world", state.hwnd_texts.copy(0x5555, &text_buf));

    state.hwnd_texts.remove(0x4444); // unknown hwnd is a no-op
    try std.testing.expectEqual(@as(usize, 1), state.hwnd_texts.count);
}

test "exports pop the stack bytes their Win32 prototypes push" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    const exports = &environment.builtins.get("user32.dll").?.exports;
    for ([_]struct { []const u8, u32 }{
        .{ "CharNextExA", 12 },
        .{ "CharPrevExA", 16 },
        .{ "CreateDialogIndirectParamA", 20 },
        .{ "DialogBoxIndirectParamA", 20 },
        .{ "EnumChildWindows", 12 },
        .{ "EnumDesktopWindows", 12 },
        .{ "EnumThreadWindows", 12 },
        .{ "EnumWindows", 8 },
        .{ "GrayStringA", 36 },
        .{ "GrayStringW", 36 },
        .{ "SendMessageTimeoutA", 28 },
        .{ "SendMessageTimeoutW", 28 },
        .{ "TabbedTextOutA", 32 },
        .{ "TabbedTextOutW", 32 },
        .{ "ToUnicode", 24 },
    }) |case| try std.testing.expectEqual(case[1], exports.get(case[0]).?.param_bytes);
}
