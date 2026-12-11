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
const message = @import("user32/message.zig");
const dialog = @import("user32/dialog.zig");
const resource = @import("user32/resource.zig");
const menu = @import("user32/menu.zig");
const input = @import("user32/input.zig");
const char = @import("user32/char.zig");
const display = @import("user32/display.zig");
const class = @import("user32/class.zig");
const format = @import("user32/format.zig");
const w32 = @import("constants.zig");

pub fn register(environment: *env.Environment) !void {
    // Wire up renderer input callbacks
    const renderer = @import("../gui/renderer.zig");
    renderer.on_command = &handleCommand;
    renderer.on_listbox_select = &handleListboxSelect;
    renderer.on_resize = &handleExternalResize;
    renderer.on_key_event = &handleKeyEvent;
    renderer.on_mouse_event = &handleMouseEvent;
    renderer.on_wheel_event = &handleWheelEvent;
    renderer.on_close = &handleClose;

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
    try environment.addBuiltinExportComptime(m, "ShowCursor", display.ShowCursor);

    // Window Management (window.zig)
    try environment.addBuiltinExportComptime(m, "SetRect", window.SetRect);
    try environment.addBuiltinExportComptime(m, "AdjustWindowRectEx", window.AdjustWindowRectEx);
    try environment.addBuiltinExportComptime(m, "AdjustWindowRect", window.AdjustWindowRect);
    try environment.addBuiltinExportComptime(m, "SystemParametersInfoA", window.SystemParametersInfoA);
    try environment.addBuiltinExportComptime(m, "GetSystemMetrics", window.GetSystemMetrics);
    try environment.addBuiltinExportComptime(m, "SetWindowTextA", window.stub_SetWindowTextA);
    try environment.addBuiltinExportComptime(m, "RegisterClassA", window.RegisterClassA);
    try environment.addBuiltinExportComptime(m, "CreateWindowExA", window.CreateWindowExA);
    try environment.addBuiltinExportComptime(m, "ShowWindow", window.stub_ShowWindow);
    try environment.addBuiltinExportComptime(m, "DestroyWindow", window.stub_DestroyWindow);
    try environment.addBuiltinExportComptime(m, "EnableWindow", window.stub_EnableWindow);
    try environment.addBuiltinExportComptime(m, "IsWindow", window.stub_IsWindow);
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
    try environment.addBuiltinExportComptime(m, "GetActiveWindow", window.stub_GetActiveWindow);
    try environment.addBuiltinExportComptime(m, "GetDesktopWindow", window.stub_GetDesktopWindow);
    try environment.addBuiltinExportComptime(m, "SetFocus", window.stub_SetFocus);
    try environment.addBuiltinExportComptime(m, "GetFocus", window.stub_GetFocus);
    try environment.addBuiltinExportComptime(m, "IsIconic", window.stub_IsIconic);
    try environment.addBuiltinExportComptime(m, "UpdateWindow", window.stub_UpdateWindow);
    try environment.addBuiltinExportComptime(m, "RedrawWindow", window.stub_RedrawWindow);
    try environment.addBuiltinExportComptime(m, "InvalidateRect", window.stub_InvalidateRect);
    try environment.addBuiltinExportComptime(m, "MapWindowPoints", window.stub_MapWindowPoints);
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
    try environment.addBuiltinExportComptime(m, "SendDlgItemMessageA", dialog.stub_SendDlgItemMessageA);

    // Resource Loading (resource.zig)
    try environment.addBuiltinExportComptime(m, "LoadIconA", resource.LoadIconA);
    try environment.addBuiltinExportComptime(m, "LoadCursorA", resource.stub_LoadCursorA);
    try environment.addBuiltinExportComptime(m, "LoadStringA", resource.LoadStringA);
    try environment.addBuiltinExportComptime(m, "LoadMenuA", resource.stub_LoadMenuA);

    // Menu (menu.zig)
    try environment.addBuiltinExportComptime(m, "GetMenu", menu.stub_GetMenu);
    try environment.addBuiltinExportComptime(m, "DrawMenuBar", menu.stub_DrawMenuBar);
    try environment.addBuiltinExportComptime(m, "SetMenu", menu.SetMenu);
    try environment.addBuiltinExportComptime(m, "DestroyMenu", menu.stub_DestroyMenu);
    try environment.addBuiltinExportComptime(m, "GetSubMenu", menu.stub_GetSubMenu);
    try environment.addBuiltinExportComptime(m, "TrackPopupMenu", menu.stub_TrackPopupMenu);
    try environment.addBuiltinExportComptime(m, "AppendMenuA", menu.stub_AppendMenuA);
    try environment.addBuiltinExportComptime(m, "CheckMenuItem", menu.CheckMenuItem);

    // Input (input.zig)
    try environment.addBuiltinExportComptime(m, "GetKeyboardState", input.GetKeyboardState);
    try environment.addBuiltinExportComptime(m, "GetKeyState", input.GetKeyState);
    try environment.addBuiltinExportComptime(m, "GetAsyncKeyState", input.GetKeyState);
    try environment.addBuiltinExportComptime(m, "SetCursor", input.stub_SetCursor);
    try environment.addBuiltinExportComptime(m, "GetCursorPos", input.GetCursorPos);
    try environment.addBuiltinExportComptime(m, "GetCapture", input.GetCapture);
    try environment.addBuiltinExportComptime(m, "SetCapture", input.SetCapture);
    try environment.addBuiltinExportComptime(m, "ReleaseCapture", input.ReleaseCapture);
    try environment.addBuiltinExportComptime(m, "SetTimer", input.SetTimer);
    try environment.addBuiltinExportComptime(m, "KillTimer", input.KillTimer);
    try environment.addBuiltinExportComptime(m, "GetQueueStatus", input.stub_GetQueueStatus);

    // Additional input / window
    try environment.addBuiltinExportComptime(m, "MessageBeep", input.stub_MessageBeep);
    try environment.addBuiltinExportComptime(m, "SetActiveWindow", window.stub_SetActiveWindow);
    try environment.addBuiltinExportComptime(m, "GetSysColor", display.GetSysColor);
    try environment.addBuiltinExportComptime(m, "GetSysColorBrush", display.GetSysColorBrush);
    try environment.addBuiltinExportComptime(m, "GetParent", window.stub_GetParent);
    try environment.addBuiltinExportComptime(m, "FindWindowA", window.stub_FindWindowA);
    try environment.addBuiltinExportComptime(m, "GetWindowTextA", window.stub_GetWindowTextA);
    try environment.addBuiltinExportComptime(m, "GetWindowTextLengthA", window.stub_GetWindowTextLengthA);
    try environment.addBuiltinExportComptime(m, "IsZoomed", window.stub_IsZoomed);
    try environment.addBuiltinExportComptime(m, "RegisterWindowMessageA", class.RegisterWindowMessageA);
    try environment.addBuiltinExportComptime(m, "GetSystemMenu", window.stub_GetSystemMenu);
    try environment.addBuiltinExportComptime(m, "GetMessageTime", message.GetMessageTime);
    try environment.addBuiltinExportComptime(m, "IsDialogMessageA", dialog.IsDialogMessageA);
    try environment.addBuiltinExportComptime(m, "MsgWaitForMultipleObjects", message.stub_MsgWaitForMultipleObjects);
    try environment.addBuiltinExportComptime(m, "GetWindowPlacement", window.GetWindowPlacement);
    try environment.addBuiltinExportComptime(m, "SetWindowPlacement", window.stub_SetWindowPlacement);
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
    try environment.addBuiltinExportComptime(m, "MessageBoxIndirectA", dialog.stub_MessageBoxIndirectA);
    try environment.addBuiltinExportComptime(m, "SetKeyboardState", input.SetKeyboardState);
    try environment.addBuiltinExportComptime(m, "ToAsciiEx", input.stub_ToAsciiEx);
    try environment.addBuiltinExportComptime(m, "FlashWindow", display.stub_FlashWindow);
    try environment.addBuiltinExportComptime(m, "SetClassLongA", class.SetClassLongA);
    try environment.addBuiltinExportComptime(m, "GetClassNameA", class.GetClassNameA);
    try environment.addBuiltinExportComptime(m, "GetClassLongA", class.GetClassLongA);
    try environment.addBuiltinExportComptime(m, "GetUserObjectSecurity", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "DefDlgProcA", dialog.stub_DefDlgProcA);
    try environment.addBuiltinExportComptime(m, "MapDialogRect", dialog.stub_MapDialogRect);
    try environment.addBuiltinExportComptime(m, "RegisterClipboardFormatA", class.RegisterClipboardFormatA);

    // Additional menu
    try environment.addBuiltinExportComptime(m, "CreateMenu", menu.CreateMenu);
    try environment.addBuiltinExportComptime(m, "CreatePopupMenu", menu.CreatePopupMenu);
    try environment.addBuiltinExportComptime(m, "EnableMenuItem", menu.EnableMenuItem);
    try environment.addBuiltinExportComptime(m, "InsertMenuA", menu.stub_InsertMenuA);
    try environment.addBuiltinExportComptime(m, "InsertMenuItemA", menu.stub_InsertMenuItemA);
    try environment.addBuiltinExportComptime(m, "DeleteMenu", menu.stub_DeleteMenu);
    try environment.addBuiltinExportComptime(m, "GetMenuItemCount", menu.stub_GetMenuItemCount);
    try environment.addBuiltinExportComptime(m, "GetMenuState", menu.GetMenuState);
    try environment.addBuiltinExportComptime(m, "CheckMenuRadioItem", menu.stub_CheckMenuRadioItem);

    // Additional dialog
    try environment.addBuiltinExportComptime(m, "CheckDlgButton", dialog.stub_CheckDlgButton);
    try environment.addBuiltinExportComptime(m, "CheckRadioButton", dialog.stub_CheckRadioButton);
    try environment.addBuiltinExportComptime(m, "IsDlgButtonChecked", dialog.stub_IsDlgButtonChecked);
    try environment.addBuiltinExportComptime(m, "GetDlgItemInt", dialog.GetDlgItemInt);
    try environment.addBuiltinExportComptime(m, "SetDlgItemInt", dialog.SetDlgItemInt);
    try environment.addBuiltinExportComptime(m, "CreateDialogParamA", dialog.CreateDialogParamA);
    try environment.addBuiltinExportComptime(m, "MessageBoxW", dialog.MessageBoxW);

    // Additional window
    try environment.addBuiltinExportComptime(m, "SetScrollInfo", window.stub_SetScrollInfo);
    try environment.addBuiltinExportComptime(m, "GetScrollInfo", window.stub_GetScrollInfo);
    try environment.addBuiltinExportComptime(m, "CopyImage", window.stub_CopyImage);
    try environment.addBuiltinExportComptime(m, "DrawEdge", window.stub_DrawEdge);
    try environment.addBuiltinExportComptime(m, "DrawFocusRect", window.stub_DrawFocusRect);
    try environment.addBuiltinExportComptime(m, "FrameRect", window.stub_FrameRect);
    try environment.addBuiltinExportComptime(m, "EnumWindows", window.stub_EnumWindows);
    try environment.addBuiltinExportComptime(m, "IsChild", window.stub_IsChild);
    try environment.addBuiltinExportComptime(m, "IsWindowEnabled", window.stub_IsWindowEnabled);
    try environment.addBuiltinExportComptime(m, "GetIconInfo", window.stub_GetIconInfo);
    try environment.addBuiltinExportComptime(m, "DestroyIcon", window.stub_DestroyIcon);
    try environment.addBuiltinExportComptime(m, "DestroyCursor", window.stub_DestroyCursor);

    // Clipboard
    try environment.addBuiltinExportComptime(m, "OpenClipboard", window.stub_OpenClipboard);
    try environment.addBuiltinExportComptime(m, "CloseClipboard", window.stub_CloseClipboard);
    try environment.addBuiltinExportComptime(m, "EmptyClipboard", window.stub_EmptyClipboard);
    try environment.addBuiltinExportComptime(m, "GetClipboardData", window.stub_GetClipboardData);
    try environment.addBuiltinExportComptime(m, "SetClipboardData", window.stub_SetClipboardData);
    try environment.addBuiltinExportComptime(m, "IsClipboardFormatAvailable", window.stub_IsClipboardFormatAvailable);
    try environment.addBuiltinExportComptime(m, "GetClipboardOwner", window.stub_GetClipboardOwner);

    // Caret
    try environment.addBuiltinExportComptime(m, "CreateCaret", window.stub_CreateCaret);
    try environment.addBuiltinExportComptime(m, "DestroyCaret", window.stub_DestroyCaret);
    try environment.addBuiltinExportComptime(m, "SetCaretPos", window.stub_SetCaretPos);
    try environment.addBuiltinExportComptime(m, "ShowCaret", window.stub_ShowCaret);
    try environment.addBuiltinExportComptime(m, "HideCaret", window.stub_HideCaret);

    // Europa 1400 compatibility
    try environment.addBuiltinExportComptime(m, "ValidateRect", window.stub_ValidateRect);
    try environment.addBuiltinExportComptime(m, "UnregisterClassA", class.stub_UnregisterClassA);
    try environment.addBuiltinExportComptime(m, "IsWindowVisible", window.stub_IsWindowVisible);
    try environment.addBuiltinExportComptime(m, "CallNextHookEx", message.stub_CallNextHookEx);
    try environment.addBuiltinExportComptime(m, "MapVirtualKeyA", input.stub_MapVirtualKeyA);
    try environment.addBuiltinExportComptime(m, "RegisterClassExA", class.RegisterClassExA);
    try environment.addBuiltinExportComptime(m, "BringWindowToTop", window.stub_BringWindowToTop);
    try environment.addBuiltinExportComptime(m, "VkKeyScanA", input.stub_VkKeyScanA);
    try environment.addBuiltinExportComptime(m, "SetCursorPos", input.stub_SetCursorPos);
    try environment.addBuiltinExportComptime(m, "SetWindowsHookExA", message.stub_SetWindowsHookExA);
    try environment.addBuiltinExportComptime(m, "UnhookWindowsHookEx", message.stub_UnhookWindowsHookEx);
    try environment.addBuiltinExportComptime(m, "GetWindowThreadProcessId", window.GetWindowThreadProcessId);
    try environment.addBuiltinExportComptime(m, "GetWindow", window.stub_GetWindow);
    try environment.addBuiltinExportComptime(m, "GetTopWindow", window.stub_GetTopWindow);

    try environment.addBuiltinExportComptime(m, "LoadAcceleratorsA", resource.stub_LoadAcceleratorsA);
    try environment.addBuiltinExportComptime(m, "LoadImageA", resource.stub_LoadImageA);

    // --- Wide (W) variants for Unicode apps ---
    try environment.addBuiltinExportComptime(m, "RegisterClassExW", class.RegisterClassExW);
    try environment.addBuiltinExportComptime(m, "CreateWindowExW", window.CreateWindowExW);
    try environment.addBuiltinExportComptime(m, "DefWindowProcW", window.stub_DefWindowProcA);
    try environment.addBuiltinExportComptime(m, "GetMessageW", message.GetMessageA);
    try environment.addBuiltinExportComptime(m, "PeekMessageW", message.PeekMessageA);
    try environment.addBuiltinExportComptime(m, "DispatchMessageW", message.DispatchMessageA);
    try environment.addBuiltinExportComptime(m, "SendMessageW", message.SendMessageA);
    try environment.addBuiltinExportComptime(m, "PostMessageW", message.PostMessageA);
    try environment.addBuiltinExportComptime(m, "TranslateAcceleratorW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "LoadAcceleratorsW", resource.stub_LoadAcceleratorsW);
    try environment.addBuiltinExportComptime(m, "LoadStringW", resource.LoadStringW);
    try environment.addBuiltinExportComptime(m, "LoadCursorW", resource.stub_LoadCursorA);
    try environment.addBuiltinExportComptime(m, "LoadIconW", resource.LoadIconA);
    try environment.addBuiltinExportComptime(m, "LoadImageW", resource.stub_LoadImageW);
    try environment.addBuiltinExportComptime(m, "GetWindowLongW", window.stub_GetWindowLongA);
    try environment.addBuiltinExportComptime(m, "SetWindowLongW", window.stub_SetWindowLongA);
    try environment.addBuiltinExportComptime(m, "SetWindowTextW", window.stub_SetWindowTextW);
    try environment.addBuiltinExportComptime(m, "GetWindowTextW", window.GetWindowTextW);
    try environment.addBuiltinExportComptime(m, "DialogBoxParamW", dialog.DialogBoxParamA);
    try environment.addBuiltinExportComptime(m, "CreateDialogParamW", dialog.CreateDialogParamA);
    try environment.addBuiltinExportComptime(m, "SetDlgItemTextW", dialog.SetDlgItemTextW);
    try environment.addBuiltinExportComptime(m, "GetDlgItemTextW", dialog.GetDlgItemTextW);
    try environment.addBuiltinExportComptime(m, "SendDlgItemMessageW", dialog.stub_SendDlgItemMessageA);
    try environment.addBuiltinExportComptime(m, "IsDialogMessageW", dialog.IsDialogMessageA);
    try environment.addBuiltinExportComptime(m, "SetScrollPos", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "WinHelpW", dialog.stub_WinHelpA);
    try environment.addBuiltinExportComptime(m, "GetDlgCtrlID", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "ChildWindowFromPoint", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "CharNextW", char.CharNextW);
    try environment.addBuiltinExportComptime(m, "DrawTextExW", stub_ret0_6);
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
    try environment.addBuiltinExportComptime(m, "GetClassInfoW", window.stub_GetClassInfoW);
    try environment.addBuiltinExportComptime(m, "GetClassInfoExW", window.stub_GetClassInfoExW);
    try environment.addBuiltinExportComptime(m, "SystemParametersInfoW", window.stub_SystemParametersInfoW);
    try environment.addBuiltinExportComptime(m, "GetUpdateRect", window.stub_GetUpdateRect);
    try environment.addBuiltinExportComptime(m, "GetWindowDC", window.stub_GetWindowDC);

    // W variant aliases for resource/menu (win2k apps: 3-6x each)
    try environment.addBuiltinExportComptime(m, "LoadMenuW", resource.stub_LoadMenuA);
    try environment.addBuiltinExportComptime(m, "RegisterClassW", window.RegisterClassA);
    try environment.addBuiltinExportComptime(m, "LoadBitmapW", resource.LoadBitmapW);
    try environment.addBuiltinExportComptime(m, "RegisterClipboardFormatW", class.RegisterClipboardFormatW);
    try environment.addBuiltinExportComptime(m, "RemoveMenu", menu.stub_DeleteMenu);
    try environment.addBuiltinExportComptime(m, "AppendMenuW", menu.AppendMenuW);
    try environment.addBuiltinExportComptime(m, "TrackPopupMenuEx", stub_ret0_6);
    try environment.addBuiltinExportComptime(m, "CountClipboardFormats", stub_ret0_0);
    try environment.addBuiltinExportComptime(m, "GetMessagePos", stub_ret0_0);
    try environment.addBuiltinExportComptime(m, "DrawIcon", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "OpenDesktopW", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "CloseDesktop", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetThreadDesktop", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetProcessWindowStation", stub_ret0_0);
    try environment.addBuiltinExportComptime(m, "SetThreadDesktop", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "OpenWindowStationW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "SetProcessWindowStation", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetUserObjectInformationW", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "GrayStringW", stub_ret0_6);
    try environment.addBuiltinExportComptime(m, "TabbedTextOutW", stub_ret0_6);
    try environment.addBuiltinExportComptime(m, "GetWindowTextLengthW", window.GetWindowTextLengthW);
    try environment.addBuiltinExportComptime(m, "IsMenu", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetClassNameW", class.GetClassNameW);

    // --- Remaining USER32 stubs for 100% win2k coverage ---
    try environment.addBuiltinExportComptime(m, "CharToOemBuffA", stub_CharToOemBuffA);
    try environment.addBuiltinExportComptime(m, "CallWindowProcW", stub_CallWindowProcW);
    try environment.addBuiltinExportComptime(m, "GetMonitorInfoW", stub_GetMonitorInfoW);
    try environment.addBuiltinExportComptime(m, "SendMessageTimeoutA", message.SendMessageTimeoutA);
    try environment.addBuiltinExportComptime(m, "SendMessageTimeoutW", stub_ret0_6);
    try environment.addBuiltinExportComptime(m, "DdeUninitialize", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeFreeStringHandle", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "TranslateAcceleratorA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "TranslateMDISysAccel", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetClipboardViewer", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeGetLastError", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeCreateStringHandleA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "DdeInitializeA", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "ShowScrollBar", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "DefMDIChildProcA", stub_DefMDIChildProcA);
    try environment.addBuiltinExportComptime(m, "DefFrameProcA", stub_DefFrameProcA);
    try environment.addBuiltinExportComptime(m, "DdeFreeDataHandle", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeUnaccessData", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeAccessData", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "DdeKeepStringHandle", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "GetMenuStringA", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "ChangeClipboardChain", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "DdeDisconnect", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DdeSetUserHandle", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "DdeConnect", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "DdeClientTransaction", stub_ret0_8);
    try environment.addBuiltinExportComptime(m, "DdeGetData", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "SetScrollRange", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "EnumClipboardFormats", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "ScrollWindow", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "GetClipboardFormatNameA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "GetScrollPos", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "GetScrollRange", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "LoadBitmapA", resource.LoadBitmapA);
    try environment.addBuiltinExportComptime(m, "DdeQueryConvInfo", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "GetClipboardFormatNameW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "SetProcessDefaultLayout", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetProcessDefaultLayout", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "RegisterHotKey", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "UnregisterHotKey", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "OpenInputDesktop", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "WindowFromPoint", window.WindowFromPoint);
    try environment.addBuiltinExportComptime(m, "GetCaretPos", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "SetClassLongW", class.SetClassLongA);
    try environment.addBuiltinExportComptime(m, "EnableScrollBar", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "wvsprintfW", format.wvsprintfW);
    try environment.addBuiltinExportComptime(m, "RegisterDeviceNotificationW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "SetPropW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "RemovePropW", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "MonitorFromPoint", stub_MonitorFromPoint);
    try environment.addBuiltinExportComptime(m, "CreateDialogIndirectParamW", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "UnhookWindowsHook", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetWindowsHookW", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "DefDlgProcW", dialog.stub_DefDlgProcA);
    try environment.addBuiltinExportComptime(m, "GetPropW", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "UnregisterDeviceNotification", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "InvertRect", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "PostThreadMessageW", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "CharLowerBuffW", char.CharLowerBuffW);
    try environment.addBuiltinExportComptime(m, "GetGuiResources", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetMenuDefaultItem", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "EnumWindowStationsW", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "GetClassLongW", class.GetClassLongA);
    try environment.addBuiltinExportComptime(m, "IsHungAppWindow", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "EnumDesktopsW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "CloseWindowStation", stub_ret0_1);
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
    try environment.addBuiltinExportComptime(m, "GetMenuItemInfoW", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "GetDialogBaseUnits", stub_GetDialogBaseUnits);
    try environment.addBuiltinExportComptime(m, "MonitorFromRect", stub_MonitorFromRect);
    try environment.addBuiltinExportComptime(m, "GetUpdateRgn", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "GetDCEx", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "AllowSetForegroundWindow", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "GetMenuItemRect", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "MonitorFromWindow", stub_MonitorFromWindow);
    try environment.addBuiltinExportComptime(m, "OemToCharBuffA", stub_OemToCharBuffA);
    try environment.addBuiltinExportComptime(m, "SetWindowsHookExW", message.stub_SetWindowsHookExA);
    try environment.addBuiltinExportComptime(m, "GetNextDlgTabItem", stub_ret0_3);

    // --- Unicode (W) USER32 stubs ---
    try environment.addBuiltinExportComptime(m, "CharPrevW", char.CharPrevW);
    try environment.addBuiltinExportComptime(m, "CharUpperBuffW", char.CharUpperBuffW);
    try environment.addBuiltinExportComptime(m, "CreateIconIndirect", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "DialogBoxIndirectParamW", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "DrawAnimatedRects", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "GetMenuStringW", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "InsertMenuW", menu.stub_InsertMenuW);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaNumericA", stub_IsCharAlphaNumericA);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaNumericW", stub_IsCharAlphaNumericW);
    try environment.addBuiltinExportComptime(m, "IsCharLowerA", stub_IsCharLowerA);
    try environment.addBuiltinExportComptime(m, "IsCharLowerW", stub_IsCharLowerW);
    try environment.addBuiltinExportComptime(m, "IsCharUpperA", stub_IsCharUpperA);
    try environment.addBuiltinExportComptime(m, "IsCharUpperW", stub_IsCharUpperW);
    try environment.addBuiltinExportComptime(m, "IsWindowUnicode", window.IsWindowUnicode);
    try environment.addBuiltinExportComptime(m, "MessageBoxExW", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "MessageBoxIndirectW", dialog.stub_MessageBoxIndirectA);
    try environment.addBuiltinExportComptime(m, "ShowOwnedPopups", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "UnregisterClassW", class.stub_UnregisterClassA);

    // --- hgb.exe USER32 stubs ---
    try environment.addBuiltinExportComptime(m, "GetClassInfoA", class.GetClassInfoA);
    try environment.addBuiltinExportComptime(m, "CallWindowProcA", stub_CallWindowProcA);
    try environment.addBuiltinExportComptime(m, "WaitMessage", message.WaitMessage);
    try environment.addBuiltinExportComptime(m, "WaitForInputIdle", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetWindowRgn", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "SetPropA", window.SetPropA);
    try environment.addBuiltinExportComptime(m, "RemovePropA", window.GetRemovePropA);
    try environment.addBuiltinExportComptime(m, "GetWindowRgn", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "GetPropA", window.GetRemovePropA);
    try environment.addBuiltinExportComptime(m, "GetKeyNameTextA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "GetCursor", stub_ret0_0);
    try environment.addBuiltinExportComptime(m, "EnumThreadWindows", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "CreateIcon", stub_ret0_7);

    // --- Additional USER32 stubs ---
    try environment.addBuiltinExportComptime(m, "wvsprintfA", format.wvsprintfA);
    try environment.addBuiltinExportComptime(m, "mouse_event", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "keybd_event", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "ToUnicode", stub_ret0_7);
    try environment.addBuiltinExportComptime(m, "ToAscii", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "TabbedTextOutA", stub_ret0_8);
    try environment.addBuiltinExportComptime(m, "SetParent", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "SetMenuItemInfoW", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "SetMenuItemInfoA", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "SetMenuItemBitmaps", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "OpenDesktopA", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "ModifyMenuW", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "ModifyMenuA", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "MapVirtualKeyW", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "LookupIconIdFromDirectoryEx", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "LockWindowUpdate", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "LoadKeyboardLayoutA", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaA", stub_IsCharAlphaA);
    try environment.addBuiltinExportComptime(m, "IsCharAlphaW", stub_IsCharAlphaW);
    try environment.addBuiltinExportComptime(m, "InsertMenuItemW", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "GetTabbedTextExtentW", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "GetTabbedTextExtentA", stub_ret0_5);
    try environment.addBuiltinExportComptime(m, "GetMenuItemInfoA", menu.GetMenuItemInfoA);
    try environment.addBuiltinExportComptime(m, "GetMenuItemID", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "FindWindowExA", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "EnumDesktopWindows", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "EnumChildWindows", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "DrawIconEx", stub_ret0_9);
    try environment.addBuiltinExportComptime(m, "DrawFrameControl", stub_ret0_4);
    try environment.addBuiltinExportComptime(m, "CreateIconFromResourceEx", stub_ret0_7);
    try environment.addBuiltinExportComptime(m, "CreateAcceleratorTableA", stub_ret0_2);
    try environment.addBuiltinExportComptime(m, "CharPrevExA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "CharNextExA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "AttachThreadInput", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "CharLowerBuffA", char.CharLowerBuffA);
    try environment.addBuiltinExportComptime(m, "CharUpperBuffA", char.CharUpperBuffA);
    try environment.addBuiltinExportComptime(m, "ActivateKeyboardLayout", stub_ret0_2);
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
/// without importing this facade (which imports them). Re-exported here
/// for the entry points and other DLLs that already name them through us.
pub const state = @import("user32/state.zig");
pub const RECT = state.RECT;
pub const MSG = state.MSG;
pub const SM_CXBORDER = state.SM_CXBORDER;
pub const SM_CYBORDER = state.SM_CYBORDER;
pub const SM_CXFRAME = state.SM_CXFRAME;
pub const SM_CYFRAME = state.SM_CYFRAME;
pub const SM_CXDLGFRAME = state.SM_CXDLGFRAME;
pub const SM_CYDLGFRAME = state.SM_CYDLGFRAME;
pub const SM_CYCAPTION = state.SM_CYCAPTION;
pub const SM_CYMENU = state.SM_CYMENU;
pub const SM_CXEDGE = state.SM_CXEDGE;
pub const SM_CYEDGE = state.SM_CYEDGE;
pub const WS_BORDER = state.WS_BORDER;
pub const WS_CAPTION = state.WS_CAPTION;
pub const WS_DLGFRAME = state.WS_DLGFRAME;
pub const WS_THICKFRAME = state.WS_THICKFRAME;
pub const WS_VSCROLL = state.WS_VSCROLL;
pub const WS_HSCROLL = state.WS_HSCROLL;
pub const WS_EX_CLIENTEDGE = state.WS_EX_CLIENTEDGE;
pub const WS_EX_WINDOWEDGE = state.WS_EX_WINDOWEDGE;
pub const WS_EX_STATICEDGE = state.WS_EX_STATICEDGE;
pub const getGlobalWndproc = state.getGlobalWndproc;
pub const setGlobalWndproc = state.setGlobalWndproc;
pub const getGlobalHwnd = state.getGlobalHwnd;
pub const setGlobalHwnd = state.setGlobalHwnd;
pub const getMainFormCreated = state.getMainFormCreated;
pub const setMainFormCreated = state.setMainFormCreated;
pub const getNeedsPaint = state.getNeedsPaint;
pub const setNeedsPaint = state.setNeedsPaint;
pub const getWndclassBgBrush = state.getWndclassBgBrush;
pub const setWndclassBgBrush = state.setWndclassBgBrush;
pub const getBgNeedsErase = state.getBgNeedsErase;
pub const setBgNeedsErase = state.setBgNeedsErase;
pub const getFocusedHwnd = state.getFocusedHwnd;
pub const setFocusedHwnd = state.setFocusedHwnd;
pub const main_window_title = &state.main_window_title;
pub const main_window_title_len = &state.main_window_title_len;
pub const copyAnsiToGuest = state.copyAnsiToGuest;
pub const ansiLen = state.ansiLen;
pub const window_table_mutex = &state.window_table_mutex;
pub const setMainWindowTitle = state.setMainWindowTitle;
pub const copyMainWindowTitle = state.copyMainWindowTitle;
pub const WindowInfo = state.WindowInfo;
pub const window_info_table = &state.window_info_table;
pub const window_info_count = &state.window_info_count;
pub const window_info_mutex = &state.window_info_mutex;
pub const findWindowInfoLocked = state.findWindowInfoLocked;
pub const getWindowInfoLocked = state.getWindowInfoLocked;
pub const getWindowInfo = state.getWindowInfo;
pub const snapshotWindowInfo = state.snapshotWindowInfo;
pub const snapshotAllWindowInfo = state.snapshotAllWindowInfo;
pub const findWindowInfo = state.findWindowInfo;
pub const removeWindowInfo = state.removeWindowInfo;
pub const setWndProc = state.setWndProc;
pub const getWndProc = state.getWndProc;
pub const updateWindowInfo = state.updateWindowInfo;
pub const getEditHwnd = state.getEditHwnd;
pub const setEditHwnd = state.setEditHwnd;
pub const getRichEditHwnd = state.getRichEditHwnd;
pub const setRichEditHwnd = state.setRichEditHwnd;
pub const getEditSelStart = state.getEditSelStart;
pub const setEditSelStart = state.setEditSelStart;
pub const getEditSelEnd = state.getEditSelEnd;
pub const setEditSelEnd = state.setEditSelEnd;
pub const HwndText = state.HwndText;
pub const hwnd_texts = &state.hwnd_texts;
pub const hwnd_text_count = &state.hwnd_text_count;
pub const hwnd_text_mutex = &state.hwnd_text_mutex;
pub const setHwndText = state.setHwndText;
pub const copyHwndText = state.copyHwndText;
pub const getHwndText = state.getHwndText;
pub const removeHwndText = state.removeHwndText;
pub const getWindowStyle = state.getWindowStyle;
pub const setWindowStyle = state.setWindowStyle;
pub const getWindowExStyle = state.getWindowExStyle;
pub const setWindowExStyle = state.setWindowExStyle;
pub const getWindowX = state.getWindowX;
pub const setWindowX = state.setWindowX;
pub const getWindowY = state.getWindowY;
pub const setWindowY = state.setWindowY;
pub const getWindowWidth = state.getWindowWidth;
pub const setWindowWidth = state.setWindowWidth;
pub const getWindowHeight = state.getWindowHeight;
pub const setWindowHeight = state.setWindowHeight;
pub const getWindowHasMenu = state.getWindowHasMenu;
pub const setWindowHasMenu = state.setWindowHasMenu;
pub const getCurrentClientWidth = state.getCurrentClientWidth;
pub const setCurrentClientWidth = state.setCurrentClientWidth;
pub const getCurrentClientHeight = state.getCurrentClientHeight;
pub const setCurrentClientHeight = state.setCurrentClientHeight;
pub const getHasActivated = state.getHasActivated;
pub const setHasActivated = state.setHasActivated;
pub const pending_command = &state.pending_command;
pub const pending_command_mutex = &state.pending_command_mutex;
pub const pending_messages = &state.pending_messages;
pub const pending_messages_head = &state.pending_messages_head;
pub const pending_messages_tail = &state.pending_messages_tail;
pub const enqueuePendingMessage = state.enqueuePendingMessage;
pub const calcFrameAdjustments = state.calcFrameAdjustments;
pub const msgTime = state.msgTime;
pub const postCommand = state.postCommand;
pub const postGenericMessage = state.postGenericMessage;
pub const callWndProcSafe = state.callWndProcSafe;

// --- Renderer Input Callbacks ---

fn handleCommand(id: u32) void {
    // Auto checkboxes/radios toggle their state on click before the
    // WM_COMMAND is delivered (real button-class behavior).
    const msg_mod = @import("user32/message.zig");
    msg_mod.toggleAutoButton(id);
    postCommand(id);
}

fn handleListboxSelect(id: u32, index: i32) void {
    const msg_mod = @import("user32/message.zig");
    msg_mod.setListboxCursor(id, index);
}

fn handleClose() void {
    postGenericMessage(w32.WM_CLOSE, 0, 0);
}

fn handleExternalResize(clientW: i32, clientH: i32, sizeType: usize) void {
    if (clientW <= 0 or clientH <= 0) return;

    const adj = calcFrameAdjustments(state.getWindowStyle(), state.getWindowHasMenu(), state.getWindowExStyle());
    state.setCurrentClientWidth(clientW);
    state.setCurrentClientHeight(clientH);
    state.setWindowWidth(clientW + adj.left + adj.right);
    state.setWindowHeight(clientH + adj.top + adj.bottom);

    const w: u32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(clientW)))));
    const h: u32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(clientH)))));
    postGenericMessage(w32.WM_SIZE, sizeType, @as(isize, @intCast((h << 16) | w)));
}

fn handleKeyEvent(vk_code: usize, is_down: bool) void {
    const renderer = @import("../gui/renderer.zig");
    const dinput = @import("dinput.zig");
    const vk: u8 = @intCast(vk_code & 0xFF);

    // Store the key and read the Alt bit as one step: a GUI thread handling
    // Alt concurrently would otherwise let this event classify itself from a
    // keyboard map the other thread was in the middle of rewriting.
    renderer.input_mutex.lock();
    renderer.keyboard_state[vk] = if (is_down) 0x80 else 0;
    // Alt key (VK_MENU=0x12) held → use WM_SYSKEYDOWN/WM_SYSKEYUP (0x0104/0x0105)
    // Alt key itself also gets WM_SYSKEYDOWN
    const alt_held = (renderer.keyboard_state[0x12] & 0x80) != 0;
    renderer.input_mutex.unlock();
    const is_alt_key = (vk == 0x12);
    const is_sys = alt_held or is_alt_key;

    // Push into DirectInput keyboard event buffer (VK → DIK scancode)
    const scancode = dinput.vkToDIK(vk_code);
    if (scancode != 0) {
        dinput.pushKeyEvent(scancode, is_down);
    }

    const msg_id: u32 = if (is_sys)
        (if (is_down) w32.WM_SYSKEYDOWN else w32.WM_SYSKEYUP)
    else
        (if (is_down) w32.WM_KEYDOWN else w32.WM_KEYUP);

    // lParam bit 29 = context code (1 if Alt held during SYSKEYDOWN)
    var lp: u32 = 0;
    if (!is_down) lp |= (1 << 31); // transition state
    if (is_sys and is_down) lp |= (1 << 29); // Alt context code

    // Real Win32 routes keyboard messages to the FOCUSED window. If a child
    // control has focus (SetFocus / IsDialogMessage Tab), deliver there so
    // WM_KEYDOWN → TranslateMessage → WM_CHAR reaches the edit control etc.
    const focused = state.getFocusedHwnd();
    const target_hwnd = if (focused != 0 and focused != state.getGlobalHwnd())
        focused
    else
        state.getGlobalHwnd();
    const msg_mod = @import("user32/message.zig");
    msg_mod.postMessageTo(target_hwnd, msg_id, vk_code, @as(isize, @intCast(@as(i32, @bitCast(lp)))));
}

fn handleWheelEvent(delta: i32, x: i32, y: i32) void {
    // WM_MOUSEWHEEL: wParam = (delta << 16) | key flags, lParam = screen coords
    const w: u32 = @bitCast(@as(i32, delta) << 16);
    const lp: i32 = ((y & 0xFFFF) << 16) | (x & 0xFFFF);
    postGenericMessage(w32.WM_MOUSEWHEEL, w, @intCast(lp));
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

    // Button state for DirectInput mouse (0x80 = pressed), paired with the
    // DIMOFS offset to report.
    const button: ?struct { offset: u8, pressed: u8 } = switch (msg_id) {
        w32.WM_LBUTTONDOWN => blk: {
            rend.mouse_buttons[0] = 0x80;
            break :blk .{ .offset = 12, .pressed = 0x80 };
        },
        w32.WM_LBUTTONUP => blk: {
            rend.mouse_buttons[0] = 0;
            break :blk .{ .offset = 12, .pressed = 0x00 };
        },
        w32.WM_RBUTTONDOWN => blk: {
            rend.mouse_buttons[1] = 0x80;
            break :blk .{ .offset = 13, .pressed = 0x80 };
        },
        w32.WM_RBUTTONUP => blk: {
            rend.mouse_buttons[1] = 0;
            break :blk .{ .offset = 13, .pressed = 0x00 };
        },
        w32.WM_MBUTTONDOWN => blk: {
            rend.mouse_buttons[2] = 0x80;
            break :blk .{ .offset = 14, .pressed = 0x80 };
        },
        w32.WM_MBUTTONUP => blk: {
            rend.mouse_buttons[2] = 0;
            break :blk .{ .offset = 14, .pressed = 0x00 };
        },
        else => null,
    };
    rend.input_mutex.unlock();

    if (dx != 0) dinput.pushMouseEvent(0, @bitCast(dx)); // DIMOFS_X = 0
    if (dy != 0) dinput.pushMouseEvent(4, @bitCast(dy)); // DIMOFS_Y = 4
    if (button) |b| dinput.pushMouseEvent(b.offset, b.pressed);

    // lParam = MAKELPARAM(x, y) = (y << 16) | (x & 0xFFFF)
    const lx: u32 = @as(u32, @bitCast(x)) & 0xFFFF;
    const ly: u32 = @as(u32, @bitCast(y)) & 0xFFFF;
    const lParam: isize = @intCast(@as(i32, @bitCast((ly << 16) | lx)));

    // wParam = key flags (MK_LBUTTON / MK_RBUTTON)
    var wParam: usize = 0;
    if (msg_id == w32.WM_LBUTTONDOWN or msg_id == w32.WM_MOUSEMOVE) {
        // Set MK_LBUTTON if this is a down event or if left mouse is held during move
        if (msg_id == w32.WM_LBUTTONDOWN) wParam |= w32.MK_LBUTTON;
    }
    if (msg_id == w32.WM_RBUTTONDOWN) wParam |= w32.MK_RBUTTON;

    postGenericMessage(msg_id, wParam, lParam);
}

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

// BOOL GetMonitorInfoW(HMONITOR hMonitor, LPMONITORINFO lpmi)
// MONITORINFO: { cbSize(4), rcMonitor(RECT=16), rcWork(RECT=16), dwFlags(4) } = 40 bytes total
fn stub_GetMonitorInfoW(hMonitor: usize, lpmi: usize) callconv(w32cc.WINAPI) i32 {
    _ = hMonitor;
    if (lpmi == 0) return 0;

    const cbSize = @as(*align(1) const u32, @ptrFromInt(lpmi)).*;
    if (cbSize < 40) return 0;

    const mi = @as(*w32.MONITORINFO, @ptrFromInt(lpmi));
    mi.rcMonitor = .{ .left = 0, .top = 0, .right = 800, .bottom = 600 };
    mi.rcWork = .{ .left = 0, .top = 0, .right = 800, .bottom = 600 };
    mi.dwFlags = w32.MONITORINFOF_PRIMARY;

    if (trace.enable_tracing) trace.print("USER32: GetMonitorInfoW -> 800x600 primary\n", .{});
    return 1; // TRUE
}

// --- GetDialogBaseUnits ---
// Returns MAKELONG(baseX, baseY) where baseX is average char width and
// baseY is char height of the system font. A dialog unit is baseX/4 by
// baseY/8 pixels, so these values define the guest-visible conversion:
// (7, 15) makes MapDialogRect and the host renderers (gui/app.js and
// gui/fltk_bridge.cpp DLG_SCALE, 1.75 x 1.875 exactly) agree. Reporting
// (8, 16) made a guest that mapped its own dialog with the documented
// formula place it 14% wide / 6% tall larger than the surface shown.
pub const dialog_base_units_x: u32 = 7;
pub const dialog_base_units_y: u32 = 15;
fn stub_GetDialogBaseUnits() callconv(w32cc.WINAPI) u32 {
    return dialog_base_units_x | (dialog_base_units_y << 16); // MAKELONG(7, 15)
}

// --- CallWindowProcW ---
// LRESULT CallWindowProcW(WNDPROC lpPrevWndFunc, HWND hWnd, UINT Msg, WPARAM wParam, LPARAM lParam)
// Must actually call the window proc!
fn stub_CallWindowProcW(lpPrevWndFunc: usize, hWnd: usize, msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    // If the old WndProc is 0, this might be a subclassed common control where we don't
    // have a real WndProc for it. Fall back to our common control message handler.
    if (lpPrevWndFunc == 0) {
        if (trace.enable_tracing) trace.print("USER32: CallWindowProcW(proc=0, msg={x}) -> fallback to common controls\n", .{msg});
        const message_mod = @import("user32/message.zig");
        return message_mod.handleCommonControlMsg(hWnd, msg, wParam, lParam);
    }

    if (trace.enable_tracing) trace.print("USER32: CallWindowProcW(proc={x}, msg={x})\n", .{ lpPrevWndFunc, msg });

    // Safety check - use callWndProcSafe to prevent SEH crashes if the old proc faults
    var err_flag: u32 = 0;
    return callWndProcSafe(lpPrevWndFunc, hWnd, msg, wParam, lParam, &err_flag);
}

// --- DefFrameProcA / DefMDIChildProcA ---
// Forward to DefWindowProcA for proper MDI message handling
fn stub_DefFrameProcA(hWnd: usize, hWndMDIClient: usize, uMsg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    _ = hWndMDIClient;
    if (trace.enable_tracing) trace.print("USER32: DefFrameProcA(msg={d})\n", .{uMsg});
    return window.stub_DefWindowProcA(hWnd, uMsg, wParam, lParam);
}

fn stub_DefMDIChildProcA(hWnd: usize, uMsg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    if (trace.enable_tracing) trace.print("USER32: DefMDIChildProcA(msg={d})\n", .{uMsg});
    return window.stub_DefWindowProcA(hWnd, uMsg, wParam, lParam);
}

// --- CharToOemBuffA / OemToCharBuffA ---
// For Latin-1 (Western European), these are identity copies. cchDstLength is
// the size of the destination in characters, so the copy stops at whichever
// comes first: the source terminator or the destination size. Copying the full
// destination length read past the end of the source and filled the caller's
// buffer with whatever followed it. Win32 returns the number of characters
// converted, not TRUE.
fn oemToCharBuff(lpszSrc: usize, lpszDst: usize, cchDstLength: u32) callconv(w32cc.WINAPI) i32 {
    if (lpszSrc == 0 or lpszDst == 0 or cchDstLength == 0) return 0;
    const src = @as([*]const u8, @ptrFromInt(trace.addr(lpszSrc)));
    const dst = @as([*]u8, @ptrFromInt(trace.addr(lpszDst)));
    var i: u32 = 0;
    while (i < cchDstLength and src[i] != 0) : (i += 1) dst[i] = src[i];
    return @intCast(i);
}

fn stub_CharToOemBuffA(lpszSrc: usize, lpszDst: usize, cchDstLength: u32) callconv(w32cc.WINAPI) i32 {
    return oemToCharBuff(lpszSrc, lpszDst, cchDstLength);
}

fn stub_OemToCharBuffA(lpszSrc: usize, lpszDst: usize, cchDstLength: u32) callconv(w32cc.WINAPI) i32 {
    return oemToCharBuff(lpszSrc, lpszDst, cchDstLength);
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

fn stub_DeferWindowPos(hWinPosInfo: usize, hWnd: usize, hWndInsertAfter: usize, x: i32, y: i32, cx: i32, cy: i32, uFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = hWnd;
    _ = hWndInsertAfter;
    _ = x;
    _ = y;
    _ = cx;
    _ = cy;
    _ = uFlags;
    return hWinPosInfo; // Return same handle (success)
}

fn stub_EndDeferWindowPos(hWinPosInfo: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWinPosInfo;
    return 1; // TRUE
}

// Tests

test "calcFrameAdjustments returns correct bounds" {
    // 1. Thick frame + Caption
    const adj1 = calcFrameAdjustments(WS_THICKFRAME | WS_CAPTION, false, 0);
    try std.testing.expectEqual(@as(i32, SM_CXFRAME), adj1.left);
    try std.testing.expectEqual(@as(i32, SM_CXFRAME), adj1.right);
    try std.testing.expectEqual(@as(i32, SM_CYFRAME + SM_CYCAPTION), adj1.top);
    try std.testing.expectEqual(@as(i32, SM_CYFRAME), adj1.bottom);

    // 2. Dialog frame + Menu
    const adj2 = calcFrameAdjustments(WS_DLGFRAME, true, 0);
    try std.testing.expectEqual(@as(i32, SM_CXDLGFRAME), adj2.left);
    try std.testing.expectEqual(@as(i32, SM_CXDLGFRAME), adj2.right);
    try std.testing.expectEqual(@as(i32, SM_CYDLGFRAME + SM_CYMENU), adj2.top);
    try std.testing.expectEqual(@as(i32, SM_CYDLGFRAME), adj2.bottom);

    // 3. Border + Client Edge
    const adj3 = calcFrameAdjustments(WS_BORDER, false, WS_EX_CLIENTEDGE);
    try std.testing.expectEqual(@as(i32, SM_CXBORDER + SM_CXEDGE), adj3.left);
    try std.testing.expectEqual(@as(i32, SM_CXBORDER + SM_CXEDGE), adj3.right);
    try std.testing.expectEqual(@as(i32, SM_CYBORDER + SM_CYEDGE), adj3.top);
    try std.testing.expectEqual(@as(i32, SM_CYBORDER + SM_CYEDGE), adj3.bottom);

    // 4. No frame, no caption, no menu: zero adjustments. A stray bit must
    // not invent a border a frameless guest window does not have.
    const adj0 = calcFrameAdjustments(0, false, 0);
    try std.testing.expectEqual(@as(i32, 0), adj0.left);
    try std.testing.expectEqual(@as(i32, 0), adj0.top);
    try std.testing.expectEqual(@as(i32, 0), adj0.right);
    try std.testing.expectEqual(@as(i32, 0), adj0.bottom);

    // 5. Scrollbars widen only right/bottom, caption adds only to top.
    // WS_CAPTION is both caption bits; a single caption bit adds nothing.
    const adj_scroll = calcFrameAdjustments(WS_VSCROLL | WS_HSCROLL, false, 0);
    try std.testing.expectEqual(@as(i32, 0), adj_scroll.left);
    try std.testing.expectEqual(@as(i32, 0), adj_scroll.top);
    try std.testing.expectEqual(@as(i32, 17), adj_scroll.right);
    try std.testing.expectEqual(@as(i32, 17), adj_scroll.bottom);
    const adj_half_caption = calcFrameAdjustments(WS_CAPTION & ~@as(u32, 0x00C00000), false, 0);
    try std.testing.expectEqual(@as(i32, 0), adj_half_caption.top);

    // 6. WindowEdge and StaticEdge ex-styles stack with ClientEdge widths.
    const adj_wedge = calcFrameAdjustments(0, false, WS_EX_WINDOWEDGE);
    try std.testing.expectEqual(@as(i32, SM_CXEDGE), adj_wedge.left);
    try std.testing.expectEqual(@as(i32, SM_CXEDGE), adj_wedge.right);
    try std.testing.expectEqual(@as(i32, SM_CYEDGE), adj_wedge.top);
    try std.testing.expectEqual(@as(i32, SM_CYEDGE), adj_wedge.bottom);
    const adj_sedge = calcFrameAdjustments(0, false, WS_EX_STATICEDGE);
    try std.testing.expectEqual(@as(i32, SM_CXBORDER), adj_sedge.left);
    try std.testing.expectEqual(@as(i32, SM_CYBORDER), adj_sedge.top);
    try std.testing.expectEqual(@as(i32, SM_CYBORDER), adj_sedge.bottom);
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

// CallWindowProcA: call a window procedure directly (used by subclassing)
fn stub_CallWindowProcA(lpPrevWndFunc: usize, hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    if (trace.enable_tracing) trace.print("USER32: CallWindowProcA(proc=0x{X}, hwnd=0x{X}, Msg=0x{X})\n", .{ lpPrevWndFunc, hWnd, Msg });
    if (lpPrevWndFunc == 0) return 0;
    var err_flag: u32 = 0;
    return callWndProcSafe(lpPrevWndFunc, hWnd, Msg, wParam, lParam, &err_flag);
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
    _ = getWindowInfo(0x1111).?;
    _ = getWindowInfo(0x2222).?;
    _ = getWindowInfo(0x3333).?;
    try std.testing.expectEqual(@as(usize, 3), state.window_info_count);

    setWndProc(0x1111, 0xBEEF);
    removeWindowInfo(0x2222);
    try std.testing.expectEqual(@as(usize, 2), state.window_info_count);
    for (state.window_info_table[0..state.window_info_count]) |*e| {
        try std.testing.expect(e.hwnd != 0x2222);
    }

    // Remaining lookups still resolve.
    try std.testing.expectEqual(@as(usize, 0xBEEF), getWndProc(0x1111).?);

    removeWindowInfo(0x1111);
    removeWindowInfo(0x3333);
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
    setWndProc(0x7777, 0xBEEF);
    try std.testing.expectEqual(@as(usize, 1), state.window_info_count);
    removeWindowInfo(0x7777);
    try std.testing.expectEqual(@as(usize, 0), state.window_info_count);
    try std.testing.expectEqual(@as(?usize, null), getWndProc(0x7777));
    try std.testing.expectEqual(@as(?*WindowInfo, null), findWindowInfo(0x7777));
    for (0..MAX_WINDOWS) |i| {
        _ = findWindowInfo(0x9000 + i);
    }
    try std.testing.expectEqual(@as(usize, 0), state.window_info_count);
}

test "removeHwndText drops destroyed windows" {
    const saved_texts = state.hwnd_texts;
    const saved_count = state.hwnd_text_count;
    defer {
        state.hwnd_texts = saved_texts;
        state.hwnd_text_count = saved_count;
    }

    state.hwnd_text_count = 0;
    setHwndText(0x4444, "hello");
    setHwndText(0x5555, "world");
    try std.testing.expectEqual(@as(usize, 2), state.hwnd_text_count);

    removeHwndText(0x4444);
    try std.testing.expectEqual(@as(usize, 1), state.hwnd_text_count);
    try std.testing.expectEqualStrings("world", getHwndText(0x5555));

    removeHwndText(0x4444); // unknown hwnd is a no-op
    try std.testing.expectEqual(@as(usize, 1), state.hwnd_text_count);
}
