# `user32.dll` API Coverage

- **Registration module:** `src/win32/user32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/user32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 409 (Full: 2, Partial: 235, Stub / No-op: 172, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `CharNextA` | stdcall | Partially implemented | `src/win32/user32/char.zig:7` (`char.CharNextA`) |
| `CharPrevA` | stdcall | Partially implemented | `src/win32/user32/char.zig:12` (`char.CharPrevA`) |
| `CharToOemA` | stdcall | Partially implemented | `src/win32/user32/char.zig:49` (`char.CharToOemA`) |
| `OemToCharA` | stdcall | Partially implemented | `src/win32/user32/char.zig:61` (`char.OemToCharA`) |
| `wsprintfA` | variadic (cdecl) | Partially implemented | `src/win32/user32/format.zig:11` (`format.wsprintfA`) |
| `ChangeDisplaySettingsA` | stdcall | Stub | `src/win32/user32/display.zig:6` (`display.stub_ChangeDisplaySettingsA`) |
| `EnumDisplaySettingsA` | stdcall | Partially implemented | `src/win32/user32/display.zig:12` (`display.EnumDisplaySettingsA`) |
| `ShowCursor` | stdcall | Partially implemented | `src/win32/user32/display.zig:32` (`display.ShowCursor`) |
| `SetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:139` (`window.SetRect`) |
| `AdjustWindowRectEx` | stdcall | Partially implemented | `src/win32/user32/window.zig:148` (`window.AdjustWindowRectEx`) |
| `AdjustWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:158` (`window.AdjustWindowRect`) |
| `SystemParametersInfoA` | stdcall | Partially implemented | `src/win32/user32/window.zig:162` (`window.SystemParametersInfoA`) |
| `GetSystemMetrics` | stdcall | Partially implemented | `src/win32/user32/window.zig:200` (`window.GetSystemMetrics`) |
| `SetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:619` (`window.stub_SetWindowTextA`) |
| `RegisterClassA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2195` (`window.RegisterClassA`) |
| `CreateWindowExA` | stdcall | Partially implemented | `src/win32/user32/window.zig:560` (`window.CreateWindowExA`) |
| `ShowWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:906` (`window.stub_ShowWindow`) |
| `DestroyWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:953` (`window.stub_DestroyWindow`) |
| `EnableWindow` | stdcall | Stub | `src/win32/user32/window.zig:945` (`window.stub_EnableWindow`) |
| `IsWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1020` (`window.IsWindow`) |
| `GetClientRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:681` (`window.stub_GetClientRect`) |
| `GetWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:688` (`window.stub_GetWindowRect`) |
| `DefWindowProcA` | stdcall | Partially implemented | `src/win32/user32/window.zig:695` (`window.stub_DefWindowProcA`) |
| `GetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:762` (`window.stub_GetWindowLongA`) |
| `SetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:796` (`window.stub_SetWindowLongA`) |
| `SetWindowPos` | stdcall | Partially implemented | `src/win32/user32/window.zig:848` (`window.stub_SetWindowPos`) |
| `MoveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:901` (`window.stub_MoveWindow`) |
| `ClientToScreen` | stdcall | Partially implemented | `src/win32/user32/window.zig:1097` (`window.stub_ClientToScreen`) |
| `ScreenToClient` | stdcall | Partially implemented | `src/win32/user32/window.zig:1104` (`window.stub_ScreenToClient`) |
| `GetForegroundWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1032` (`window.stub_GetForegroundWindow`) |
| `SetForegroundWindow` | stdcall | Stub | `src/win32/user32/window.zig:1036` (`window.stub_SetForegroundWindow`) |
| `GetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:973` (`window.stub_GetActiveWindow`) |
| `GetDesktopWindow` | stdcall | Stub | `src/win32/user32/window.zig:1041` (`window.stub_GetDesktopWindow`) |
| `SetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:1045` (`window.stub_SetFocus`) |
| `GetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:1053` (`window.stub_GetFocus`) |
| `IsIconic` | stdcall | Stub | `src/win32/user32/window.zig:1058` (`window.stub_IsIconic`) |
| `UpdateWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1063` (`window.stub_UpdateWindow`) |
| `RedrawWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1078` (`window.stub_RedrawWindow`) |
| `InvalidateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1090` (`window.stub_InvalidateRect`) |
| `MapWindowPoints` | stdcall | Stub | `src/win32/user32/window.zig:1056` (`window.stub_MapWindowPoints`) |
| `FillRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1131` (`window.stub_FillRect`) |
| `GetDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:1151` (`window.stub_GetDC`) |
| `ReleaseDC` | stdcall | Stub | `src/win32/user32/window.zig:1157` (`window.stub_ReleaseDC`) |
| `BeginPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1163` (`window.stub_BeginPaint`) |
| `EndPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1187` (`window.stub_EndPaint`) |
| `PeekMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:37` (`message.PeekMessageA`) |
| `GetMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:255` (`message.GetMessageA`) |
| `TranslateMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:154` (`message.TranslateMessage`) |
| `DispatchMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:202` (`message.DispatchMessageA`) |
| `PostMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:298` (`message.PostMessageA`) |
| `PostQuitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:306` (`message.PostQuitMessage`) |
| `SendMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:312` (`message.SendMessageA`) |
| `MessageBoxA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:32` (`dialog.MessageBoxA`) |
| `DialogBoxParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:76` (`dialog.DialogBoxParamA`) |
| `EndDialog` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:408` (`dialog.EndDialog`) |
| `GetDlgItem` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:421` (`dialog.GetDlgItem`) |
| `SetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:441` (`dialog.SetDlgItemTextA`) |
| `GetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:451` (`dialog.GetDlgItemTextA`) |
| `SendDlgItemMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:461` (`dialog.SendDlgItemMessageA`) |
| `LoadIconA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:12` (`resource.LoadIconA`) |
| `LoadCursorA` | stdcall | Stub | `src/win32/user32/resource.zig:31` (`resource.stub_LoadCursorA`) |
| `LoadStringA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:247` (`resource.LoadStringA`) |
| `LoadMenuA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:346` (`resource.stub_LoadMenuA`) |
| `GetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:15` (`menu.stub_GetMenu`) |
| `DrawMenuBar` | stdcall | Stub | `src/win32/user32/menu.zig:29` (`menu.stub_DrawMenuBar`) |
| `SetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:35` (`menu.SetMenu`) |
| `DestroyMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:136` (`menu.stub_DestroyMenu`) |
| `GetSubMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:149` (`menu.GetSubMenu`) |
| `TrackPopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:292` (`menu.TrackPopupMenu`) |
| `AppendMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:281` (`menu.stub_AppendMenuA`) |
| `CheckMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:479` (`menu.CheckMenuItem`) |
| `GetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:6` (`input.GetKeyboardState`) |
| `GetKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:16` (`input.GetKeyState`) |
| `GetAsyncKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:16` (`input.GetKeyState`) |
| `SetCursor` | stdcall | Stub | `src/win32/user32/input.zig:25` (`input.stub_SetCursor`) |
| `GetCursorPos` | stdcall | Partially implemented | `src/win32/user32/input.zig:30` (`input.GetCursorPos`) |
| `GetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:46` (`input.GetCapture`) |
| `SetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:50` (`input.SetCapture`) |
| `ReleaseCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:56` (`input.ReleaseCapture`) |
| `SetTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:211` (`input.SetTimer`) |
| `KillTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:256` (`input.KillTimer`) |
| `GetQueueStatus` | stdcall | Stub | `src/win32/user32/input.zig:296` (`input.stub_GetQueueStatus`) |
| `MessageBeep` | stdcall | Stub | `src/win32/user32/input.zig:293` (`input.stub_MessageBeep`) |
| `SetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1705` (`window.stub_SetActiveWindow`) |
| `GetSysColor` | stdcall | Partially implemented | `src/win32/user32/display.zig:42` (`display.GetSysColor`) |
| `GetSysColorBrush` | stdcall | Partially implemented | `src/win32/user32/display.zig:79` (`display.GetSysColorBrush`) |
| `GetParent` | stdcall | Partially implemented | `src/win32/user32/window.zig:1712` (`window.GetParent`) |
| `FindWindowA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1718` (`window.stub_FindWindowA`) |
| `GetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1778` (`window.stub_GetWindowTextA`) |
| `GetWindowTextLengthA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1782` (`window.stub_GetWindowTextLengthA`) |
| `IsZoomed` | stdcall | Stub | `src/win32/user32/window.zig:1928` (`window.stub_IsZoomed`) |
| `RegisterWindowMessageA` | stdcall | Partially implemented | `src/win32/user32/class.zig:107` (`class.RegisterWindowMessageA`) |
| `GetSystemMenu` | stdcall | Stub | `src/win32/user32/window.zig:1933` (`window.stub_GetSystemMenu`) |
| `GetMessageTime` | stdcall | Partially implemented | `src/win32/user32/message.zig:1860` (`message.GetMessageTime`) |
| `IsDialogMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:702` (`dialog.IsDialogMessageA`) |
| `MsgWaitForMultipleObjects` | stdcall | Partially implemented | `src/win32/user32/message.zig:1871` (`message.MsgWaitForMultipleObjects`) |
| `GetWindowPlacement` | stdcall | Partially implemented | `src/win32/user32/window.zig:1941` (`window.GetWindowPlacement`) |
| `SetWindowPlacement` | stdcall | Stub | `src/win32/user32/window.zig:1952` (`window.stub_SetWindowPlacement`) |
| `WinHelpA` | stdcall | Stub | `src/win32/user32/dialog.zig:911` (`dialog.stub_WinHelpA`) |
| `DrawTextA` | stdcall | Partially implemented | `src/win32/user32/format.zig:57` (`format.DrawTextA`) |
| `DrawTextW` | stdcall | Partially implemented | `src/win32/user32/format.zig:64` (`format.DrawTextW`) |
| `CharLowerA` | stdcall | Partially implemented | `src/win32/user32/char.zig:76` (`char.CharLowerA`) |
| `CharUpperA` | stdcall | Partially implemented | `src/win32/user32/char.zig:80` (`char.CharUpperA`) |
| `CharUpperW` | stdcall | Partially implemented | `src/win32/user32/char.zig:101` (`char.CharUpperW`) |
| `CharLowerW` | stdcall | Partially implemented | `src/win32/user32/char.zig:105` (`char.CharLowerW`) |
| `GetKeyboardLayout` | stdcall | Stub | `src/win32/user32/input.zig:298` (`input.stub_GetKeyboardLayout`) |
| `GetKeyboardType` | stdcall | Fully implemented | `src/win32/user32/input.zig:404` (`input.GetKeyboardType`) |
| `GetKeyboardLayoutList` | stdcall | Fully implemented | `src/win32/user32/input.zig:426` (`input.GetKeyboardLayoutList`) |
| `GetDoubleClickTime` | stdcall | Stub | `src/win32/user32/input.zig:303` (`input.stub_GetDoubleClickTime`) |
| `GetCaretBlinkTime` | stdcall | Stub | `src/win32/user32/input.zig:307` (`input.stub_GetCaretBlinkTime`) |
| `EqualRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1581` (`window.EqualRect`) |
| `InflateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1587` (`window.InflateRect`) |
| `IntersectRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1599` (`window.IntersectRect`) |
| `MessageBoxIndirectA` | stdcall | Stub | `src/win32/user32/dialog.zig:849` (`dialog.stub_MessageBoxIndirectA`) |
| `SetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:311` (`input.SetKeyboardState`) |
| `ToAsciiEx` | stdcall | Stub | `src/win32/user32/input.zig:320` (`input.stub_ToAsciiEx`) |
| `FlashWindow` | stdcall | Stub | `src/win32/user32/display.zig:99` (`display.stub_FlashWindow`) |
| `SetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:198` (`class.SetClassLongA`) |
| `GetClassNameA` | stdcall | Partially implemented | `src/win32/user32/class.zig:236` (`class.GetClassNameA`) |
| `GetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:248` (`class.GetClassLongA`) |
| `GetUserObjectSecurity` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `DefDlgProcA` | stdcall | Stub | `src/win32/user32/dialog.zig:727` (`dialog.stub_DefDlgProcA`) |
| `MapDialogRect` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:741` (`dialog.stub_MapDialogRect`) |
| `RegisterClipboardFormatA` | stdcall | Partially implemented | `src/win32/user32/class.zig:119` (`class.RegisterClipboardFormatA`) |
| `CreateMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:527` (`menu.CreateMenu`) |
| `CreatePopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:495` (`menu.CreatePopupMenu`) |
| `EnableMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:535` (`menu.EnableMenuItem`) |
| `InsertMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:541` (`menu.stub_InsertMenuA`) |
| `InsertMenuItemA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:591` (`menu.stub_InsertMenuItemA`) |
| `DeleteMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:621` (`menu.stub_DeleteMenu`) |
| `GetMenuItemCount` | stdcall | Partially implemented | `src/win32/user32/menu.zig:641` (`menu.stub_GetMenuItemCount`) |
| `GetMenuState` | stdcall | Partially implemented | `src/win32/user32/menu.zig:660` (`menu.GetMenuState`) |
| `CheckMenuRadioItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:675` (`menu.CheckMenuRadioItem`) |
| `CheckDlgButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:488` (`dialog.stub_CheckDlgButton`) |
| `CheckRadioButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:495` (`dialog.stub_CheckRadioButton`) |
| `IsDlgButtonChecked` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:511` (`dialog.stub_IsDlgButtonChecked`) |
| `GetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:515` (`dialog.GetDlgItemInt`) |
| `SetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:567` (`dialog.SetDlgItemInt`) |
| `CreateDialogParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:554` (`dialog.CreateDialogParamA`) |
| `MessageBoxW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:37` (`dialog.MessageBoxW`) |
| `SetScrollInfo` | stdcall | Stub | `src/win32/user32/window.zig:1197` (`window.stub_SetScrollInfo`) |
| `GetScrollInfo` | stdcall | Stub | `src/win32/user32/window.zig:1205` (`window.stub_GetScrollInfo`) |
| `CopyImage` | stdcall | Partially implemented | `src/win32/user32/window.zig:1214` (`window.stub_CopyImage`) |
| `DrawEdge` | stdcall | Partially implemented | `src/win32/user32/window.zig:1236` (`window.stub_DrawEdge`) |
| `DrawFocusRect` | stdcall | Stub | `src/win32/user32/window.zig:1331` (`window.stub_DrawFocusRect`) |
| `FrameRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1337` (`window.stub_FrameRect`) |
| `EnumWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1421` (`window.EnumWindows`) |
| `IsChild` | stdcall | Partially implemented | `src/win32/user32/window.zig:1442` (`window.IsChild`) |
| `IsWindowEnabled` | stdcall | Stub | `src/win32/user32/window.zig:1454` (`window.stub_IsWindowEnabled`) |
| `GetIconInfo` | stdcall | Stub | `src/win32/user32/window.zig:1460` (`window.stub_GetIconInfo`) |
| `DestroyIcon` | stdcall | Stub | `src/win32/user32/window.zig:1466` (`window.stub_DestroyIcon`) |
| `DestroyCursor` | stdcall | Stub | `src/win32/user32/window.zig:1473` (`window.stub_DestroyCursor`) |
| `OpenClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1480` (`window.stub_OpenClipboard`) |
| `CloseClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1485` (`window.stub_CloseClipboard`) |
| `EmptyClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1489` (`window.stub_EmptyClipboard`) |
| `GetClipboardData` | stdcall | Stub | `src/win32/user32/window.zig:1493` (`window.stub_GetClipboardData`) |
| `SetClipboardData` | stdcall | Partially implemented | `src/win32/user32/window.zig:1498` (`window.stub_SetClipboardData`) |
| `IsClipboardFormatAvailable` | stdcall | Stub | `src/win32/user32/window.zig:1513` (`window.stub_IsClipboardFormatAvailable`) |
| `GetClipboardOwner` | stdcall | Stub | `src/win32/user32/window.zig:1518` (`window.stub_GetClipboardOwner`) |
| `CreateCaret` | stdcall | Stub | `src/win32/user32/window.zig:1524` (`window.stub_CreateCaret`) |
| `DestroyCaret` | stdcall | Stub | `src/win32/user32/window.zig:1532` (`window.stub_DestroyCaret`) |
| `SetCaretPos` | stdcall | Stub | `src/win32/user32/window.zig:1536` (`window.stub_SetCaretPos`) |
| `ShowCaret` | stdcall | Stub | `src/win32/user32/window.zig:1542` (`window.stub_ShowCaret`) |
| `HideCaret` | stdcall | Stub | `src/win32/user32/window.zig:1547` (`window.stub_HideCaret`) |
| `ValidateRect` | stdcall | Stub | `src/win32/user32/window.zig:1964` (`window.stub_ValidateRect`) |
| `UnregisterClassA` | stdcall | Partially implemented | `src/win32/user32/class.zig:126` (`class.stub_UnregisterClassA`) |
| `IsWindowVisible` | stdcall | Stub | `src/win32/user32/window.zig:1964` (`window.stub_IsWindowVisible`) |
| `CallNextHookEx` | stdcall | Partially implemented | `src/win32/user32/hook.zig:79` (`hook.CallNextHookEx`) |
| `MapVirtualKeyA` | stdcall | Partially implemented | `src/win32/user32/input.zig:340` (`input.stub_MapVirtualKeyA`) |
| `RegisterClassExA` | stdcall | Partially implemented | `src/win32/user32/class.zig:50` (`class.RegisterClassExA`) |
| `BringWindowToTop` | stdcall | Stub | `src/win32/user32/window.zig:1982` (`window.stub_BringWindowToTop`) |
| `VkKeyScanA` | stdcall | Partially implemented | `src/win32/user32/input.zig:345` (`input.stub_VkKeyScanA`) |
| `SetCursorPos` | stdcall | Stub | `src/win32/user32/input.zig:355` (`input.stub_SetCursorPos`) |
| `SetWindowsHookExA` | stdcall | Partially implemented | `src/win32/user32/hook.zig:36` (`hook.SetWindowsHookEx`) |
| `UnhookWindowsHookEx` | stdcall | Partially implemented | `src/win32/user32/hook.zig:65` (`hook.UnhookWindowsHookEx`) |
| `GetWindowThreadProcessId` | stdcall | Partially implemented | `src/win32/user32/window.zig:2020` (`window.GetWindowThreadProcessId`) |
| `GetWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1988` (`window.GetWindow`) |
| `GetTopWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:2015` (`window.GetTopWindow`) |
| `LoadAcceleratorsA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:291` (`resource.stub_LoadAcceleratorsA`) |
| `LoadImageA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:316` (`resource.stub_LoadImageA`) |
| `RegisterClassExW` | stdcall | Partially implemented | `src/win32/user32/class.zig:54` (`class.RegisterClassExW`) |
| `CreateWindowExW` | stdcall | Partially implemented | `src/win32/user32/window.zig:585` (`window.CreateWindowExW`) |
| `DefWindowProcW` | stdcall | Partially implemented | `src/win32/user32/window.zig:699` (`window.DefWindowProcW`) |
| `GetMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:255` (`message.GetMessageA`) |
| `PeekMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:37` (`message.PeekMessageA`) |
| `DispatchMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:202` (`message.DispatchMessageA`) |
| `SendMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:316` (`message.SendMessageW`) |
| `PostMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:298` (`message.PostMessageA`) |
| `TranslateAcceleratorW` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `LoadAcceleratorsW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:303` (`resource.stub_LoadAcceleratorsW`) |
| `LoadStringW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:271` (`resource.LoadStringW`) |
| `LoadCursorW` | stdcall | Stub | `src/win32/user32/resource.zig:31` (`resource.stub_LoadCursorA`) |
| `LoadIconW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:12` (`resource.LoadIconA`) |
| `LoadImageW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:331` (`resource.stub_LoadImageW`) |
| `GetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:762` (`window.stub_GetWindowLongA`) |
| `SetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:796` (`window.stub_SetWindowLongA`) |
| `SetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:623` (`window.stub_SetWindowTextW`) |
| `GetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1787` (`window.GetWindowTextW`) |
| `DialogBoxParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:80` (`dialog.DialogBoxParamW`) |
| `CreateDialogParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:558` (`dialog.CreateDialogParamW`) |
| `SetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:446` (`dialog.SetDlgItemTextW`) |
| `GetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:456` (`dialog.GetDlgItemTextW`) |
| `SendDlgItemMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:466` (`dialog.SendDlgItemMessageW`) |
| `IsDialogMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:702` (`dialog.IsDialogMessageA`) |
| `SetScrollPos` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `WinHelpW` | stdcall | Stub | `src/win32/user32/dialog.zig:911` (`dialog.stub_WinHelpA`) |
| `GetDlgCtrlID` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:471` (`dialog.GetDlgCtrlID`) |
| `ChildWindowFromPoint` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `CharNextW` | stdcall | Partially implemented | `src/win32/user32/char.zig:109` (`char.CharNextW`) |
| `DrawTextExW` | stdcall | Stub | `src/win32/user32.zig:508` (`stub_ret0_6`) |
| `wsprintfW` | variadic (cdecl) | Partially implemented | `src/win32/user32/format.zig:12` (`format.wsprintfW`) |
| `RegisterWindowMessageW` | stdcall | Partially implemented | `src/win32/user32/class.zig:114` (`class.RegisterWindowMessageW`) |
| `CopyRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1554` (`window.stub_CopyRect`) |
| `PtInRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1559` (`window.stub_PtInRect`) |
| `OffsetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1565` (`window.stub_OffsetRect`) |
| `SetRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:1570` (`window.stub_SetRectEmpty`) |
| `IsRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:1575` (`window.stub_IsRectEmpty`) |
| `UnionRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1608` (`window.stub_UnionRect`) |
| `SubtractRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1618` (`window.stub_SubtractRect`) |
| `FindWindowW` | stdcall | Stub | `src/win32/user32/window.zig:1670` (`window.stub_FindWindowW`) |
| `FindWindowExW` | stdcall | Stub | `src/win32/user32/window.zig:1677` (`window.stub_FindWindowExW`) |
| `GetClassInfoW` | stdcall | Stub | `src/win32/user32/window.zig:1648` (`window.stub_GetClassInfoW`) |
| `GetClassInfoExW` | stdcall | Stub | `src/win32/user32/window.zig:1656` (`window.stub_GetClassInfoExW`) |
| `SystemParametersInfoW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1663` (`window.stub_SystemParametersInfoW`) |
| `GetUpdateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1685` (`window.stub_GetUpdateRect`) |
| `GetWindowDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:1695` (`window.stub_GetWindowDC`) |
| `LoadMenuW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:346` (`resource.stub_LoadMenuA`) |
| `RegisterClassW` | stdcall | Partially implemented | `src/win32/user32/window.zig:2195` (`window.RegisterClassA`) |
| `LoadBitmapW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:438` (`resource.LoadBitmapW`) |
| `RegisterClipboardFormatW` | stdcall | Partially implemented | `src/win32/user32/class.zig:126` (`class.RegisterClipboardFormatW`) |
| `RemoveMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:621` (`menu.stub_DeleteMenu`) |
| `AppendMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:286` (`menu.AppendMenuW`) |
| `TrackPopupMenuEx` | stdcall | Partially implemented | `src/win32/user32/menu.zig:366` (`menu.TrackPopupMenuEx`) |
| `CountClipboardFormats` | stdcall | Stub | `src/win32/user32.zig:502` (`stub_ret0_0`) |
| `GetMessagePos` | stdcall | Stub | `src/win32/user32.zig:502` (`stub_ret0_0`) |
| `DrawIcon` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `OpenDesktopW` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `CloseDesktop` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `GetThreadDesktop` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `GetProcessWindowStation` | stdcall | Stub | `src/win32/user32.zig:502` (`stub_ret0_0`) |
| `SetThreadDesktop` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `OpenWindowStationW` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `SetProcessWindowStation` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `GetUserObjectInformationW` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `GrayStringA` | stdcall | Partially implemented | `src/win32/user32/format.zig:130` (`format.GrayStringA`) |
| `GrayStringW` | stdcall | Partially implemented | `src/win32/user32/format.zig:136` (`format.GrayStringW`) |
| `TabbedTextOutW` | stdcall | Stub | `src/win32/user32.zig:510` (`stub_ret0_8`) |
| `GetWindowTextLengthW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1792` (`window.GetWindowTextLengthW`) |
| `IsMenu` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `GetClassNameW` | stdcall | Partially implemented | `src/win32/user32/class.zig:240` (`class.GetClassNameW`) |
| `CharToOemBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:746` (`stub_CharToOemBuffA`) |
| `CallWindowProcW` | stdcall | Partially implemented | `src/win32/user32.zig:715` (`stub_CallWindowProcW`) |
| `GetMonitorInfoW` | stdcall | Partially implemented | `src/win32/user32.zig:678` (`stub_GetMonitorInfoW`) |
| `SendMessageTimeoutA` | stdcall | Partially implemented | `src/win32/user32/message.zig:1802` (`message.SendMessageTimeoutA`) |
| `SendMessageTimeoutW` | stdcall | Partially implemented | `src/win32/user32/message.zig:1807` (`message.SendMessageTimeoutW`) |
| `DdeUninitialize` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `DdeFreeStringHandle` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `TranslateAcceleratorA` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `TranslateMDISysAccel` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `SetClipboardViewer` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `DdeGetLastError` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `DdeCreateStringHandleA` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `DdeInitializeA` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `ShowScrollBar` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `DefMDIChildProcA` | stdcall | Partially implemented | `src/win32/user32.zig:734` (`stub_DefMDIChildProcA`) |
| `DefFrameProcA` | stdcall | Partially implemented | `src/win32/user32.zig:728` (`stub_DefFrameProcA`) |
| `DdeFreeDataHandle` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `DdeUnaccessData` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `DdeAccessData` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `DdeKeepStringHandle` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `GetMenuStringA` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `ChangeClipboardChain` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `DdeDisconnect` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `DdeSetUserHandle` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `DdeConnect` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `DdeClientTransaction` | stdcall | Stub | `src/win32/user32.zig:510` (`stub_ret0_8`) |
| `DdeGetData` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `SetScrollRange` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `EnumClipboardFormats` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `ScrollWindow` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `GetClipboardFormatNameA` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `GetScrollPos` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `GetScrollRange` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `LoadBitmapA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:427` (`resource.LoadBitmapA`) |
| `DdeQueryConvInfo` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `GetClipboardFormatNameW` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `SetProcessDefaultLayout` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `GetProcessDefaultLayout` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `RegisterHotKey` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `UnregisterHotKey` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `OpenInputDesktop` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `WindowFromPoint` | stdcall | Partially implemented | `src/win32/user32/window.zig:2171` (`window.WindowFromPoint`) |
| `GetCaretPos` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `SetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:198` (`class.SetClassLongA`) |
| `EnableScrollBar` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `wvsprintfW` | stdcall | Partially implemented | `src/win32/user32/format.zig:40` (`format.wvsprintfW`) |
| `RegisterDeviceNotificationW` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `SetPropW` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `RemovePropW` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `MonitorFromPoint` | stdcall | Partially implemented | `src/win32/user32.zig:669` (`stub_MonitorFromPoint`) |
| `CreateDialogIndirectParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:563` (`dialog.CreateDialogIndirectParam`) |
| `CreateDialogIndirectParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:563` (`dialog.CreateDialogIndirectParam`) |
| `UnhookWindowsHook` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `SetWindowsHookW` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `DefDlgProcW` | stdcall | Stub | `src/win32/user32/dialog.zig:727` (`dialog.stub_DefDlgProcA`) |
| `GetPropW` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `UnregisterDeviceNotification` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `InvertRect` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `PostThreadMessageW` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `CharLowerBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:155` (`char.CharLowerBuffW`) |
| `GetGuiResources` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `SetMenuDefaultItem` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `EnumWindowStationsW` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `GetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:248` (`class.GetClassLongA`) |
| `IsHungAppWindow` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `EnumDesktopsW` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `CloseWindowStation` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `InternalGetWindowText` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `EndTask` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `ShowWindowAsync` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `CascadeWindows` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `TileWindows` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `SwitchToThisWindow` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `GetLastActivePopup` | stdcall | Partially implemented | `src/win32/user32.zig:758` (`stub_GetLastActivePopup`) |
| `OpenIcon` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `GetShellWindow` | stdcall | Stub | `src/win32/user32.zig:502` (`stub_ret0_0`) |
| `BeginDeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:765` (`stub_BeginDeferWindowPos`) |
| `DeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:773` (`stub_DeferWindowPos`) |
| `EndDeferWindowPos` | stdcall | Stub | `src/win32/user32.zig:777` (`stub_EndDeferWindowPos`) |
| `GetMenuItemInfoW` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `GetDialogBaseUnits` | stdcall | Partially implemented | `src/win32/user32.zig:707` (`stub_GetDialogBaseUnits`) |
| `MonitorFromRect` | stdcall | Partially implemented | `src/win32/user32.zig:677` (`stub_MonitorFromRect`) |
| `GetUpdateRgn` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `GetDCEx` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `AllowSetForegroundWindow` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `GetMenuItemRect` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `MonitorFromWindow` | stdcall | Partially implemented | `src/win32/user32.zig:662` (`stub_MonitorFromWindow`) |
| `OemToCharBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:746` (`stub_CharToOemBuffA`) |
| `SetWindowsHookExW` | stdcall | Partially implemented | `src/win32/user32/hook.zig:36` (`hook.SetWindowsHookEx`) |
| `GetNextDlgTabItem` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:476` (`dialog.GetNextDlgTabItem`) |
| `CharPrevW` | stdcall | Partially implemented | `src/win32/user32/char.zig:31` (`char.CharPrevW`) |
| `CharUpperBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:161` (`char.CharUpperBuffW`) |
| `CreateIconIndirect` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `DialogBoxIndirectParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:85` (`dialog.DialogBoxIndirectParam`) |
| `DialogBoxIndirectParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:85` (`dialog.DialogBoxIndirectParam`) |
| `DrawAnimatedRects` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `GetMenuStringW` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `InsertMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:547` (`menu.stub_InsertMenuW`) |
| `IsCharAlphaNumericA` | stdcall | Partially implemented | `src/win32/user32.zig:877` (`stub_IsCharAlphaNumericA`) |
| `IsCharAlphaNumericW` | stdcall | Partially implemented | `src/win32/user32.zig:880` (`stub_IsCharAlphaNumericW`) |
| `IsCharLowerA` | stdcall | Partially implemented | `src/win32/user32.zig:889` (`stub_IsCharLowerA`) |
| `IsCharLowerW` | stdcall | Partially implemented | `src/win32/user32.zig:892` (`stub_IsCharLowerW`) |
| `IsCharUpperA` | stdcall | Partially implemented | `src/win32/user32.zig:895` (`stub_IsCharUpperA`) |
| `IsCharUpperW` | stdcall | Partially implemented | `src/win32/user32.zig:898` (`stub_IsCharUpperW`) |
| `IsWindowUnicode` | stdcall | Stub | `src/win32/user32/window.zig:2177` (`window.IsWindowUnicode`) |
| `MessageBoxExW` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `MessageBoxIndirectW` | stdcall | Stub | `src/win32/user32/dialog.zig:849` (`dialog.stub_MessageBoxIndirectA`) |
| `ShowOwnedPopups` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `UnregisterClassW` | stdcall | Partially implemented | `src/win32/user32/class.zig:126` (`class.stub_UnregisterClassA`) |
| `GetClassInfoA` | stdcall | Partially implemented | `src/win32/user32/class.zig:280` (`class.GetClassInfoA`) |
| `CallWindowProcA` | stdcall | Partially implemented | `src/win32/user32.zig:711` (`stub_CallWindowProcA`) |
| `WaitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:1820` (`message.WaitMessage`) |
| `WaitForInputIdle` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `SetWindowRgn` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `SetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2085` (`window.SetPropA`) |
| `RemovePropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2034` (`window.GetRemovePropA`) |
| `GetWindowRgn` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `GetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2034` (`window.GetRemovePropA`) |
| `GetKeyNameTextA` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `GetCursor` | stdcall | Stub | `src/win32/user32.zig:502` (`stub_ret0_0`) |
| `EnumThreadWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1431` (`window.EnumThreadWindows`) |
| `CreateIcon` | stdcall | Stub | `src/win32/user32.zig:509` (`stub_ret0_7`) |
| `wvsprintfA` | stdcall | Partially implemented | `src/win32/user32/format.zig:35` (`format.wvsprintfA`) |
| `mouse_event` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `keybd_event` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `ToUnicode` | stdcall | Stub | `src/win32/user32.zig:508` (`stub_ret0_6`) |
| `ToAscii` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `TabbedTextOutA` | stdcall | Stub | `src/win32/user32.zig:510` (`stub_ret0_8`) |
| `SetParent` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `SetMenuItemInfoW` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `SetMenuItemInfoA` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `SetMenuItemBitmaps` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `OpenDesktopA` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `ModifyMenuW` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `ModifyMenuA` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `MapVirtualKeyW` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `LookupIconIdFromDirectoryEx` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `LockWindowUpdate` | stdcall | Stub | `src/win32/user32.zig:503` (`stub_ret0_1`) |
| `LoadKeyboardLayoutA` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `IsCharAlphaA` | stdcall | Partially implemented | `src/win32/user32.zig:883` (`stub_IsCharAlphaA`) |
| `IsCharAlphaW` | stdcall | Partially implemented | `src/win32/user32.zig:886` (`stub_IsCharAlphaW`) |
| `InsertMenuItemW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:595` (`menu.InsertMenuItemW`) |
| `GetTabbedTextExtentW` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `GetTabbedTextExtentA` | stdcall | Stub | `src/win32/user32.zig:507` (`stub_ret0_5`) |
| `GetMenuItemInfoA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:704` (`menu.GetMenuItemInfoA`) |
| `GetMenuItemID` | stdcall | Partially implemented | `src/win32/user32/menu.zig:653` (`menu.GetMenuItemID`) |
| `FindWindowExA` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `EnumDesktopWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1425` (`window.EnumDesktopWindows`) |
| `EnumChildWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1437` (`window.EnumChildWindows`) |
| `DrawIconEx` | stdcall | Stub | `src/win32/user32.zig:511` (`stub_ret0_9`) |
| `DrawFrameControl` | stdcall | Stub | `src/win32/user32.zig:506` (`stub_ret0_4`) |
| `CreateIconFromResourceEx` | stdcall | Stub | `src/win32/user32.zig:509` (`stub_ret0_7`) |
| `CreateAcceleratorTableA` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
| `CharPrevExA` | stdcall | Partially implemented | `src/win32/user32/char.zig:26` (`char.CharPrevExA`) |
| `CharNextExA` | stdcall | Partially implemented | `src/win32/user32/char.zig:21` (`char.CharNextExA`) |
| `AttachThreadInput` | stdcall | Stub | `src/win32/user32.zig:505` (`stub_ret0_3`) |
| `CharLowerBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:123` (`char.CharLowerBuffA`) |
| `CharUpperBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:129` (`char.CharUpperBuffA`) |
| `ActivateKeyboardLayout` | stdcall | Stub | `src/win32/user32.zig:504` (`stub_ret0_2`) |
