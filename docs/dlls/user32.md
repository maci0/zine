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
| `SetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:125` (`window.SetRect`) |
| `AdjustWindowRectEx` | stdcall | Partially implemented | `src/win32/user32/window.zig:134` (`window.AdjustWindowRectEx`) |
| `AdjustWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:144` (`window.AdjustWindowRect`) |
| `SystemParametersInfoA` | stdcall | Partially implemented | `src/win32/user32/window.zig:148` (`window.SystemParametersInfoA`) |
| `GetSystemMetrics` | stdcall | Partially implemented | `src/win32/user32/window.zig:173` (`window.GetSystemMetrics`) |
| `SetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:619` (`window.stub_SetWindowTextA`) |
| `RegisterClassA` | stdcall | Partially implemented | `src/win32/user32/window.zig:235` (`window.RegisterClassA`) |
| `CreateWindowExA` | stdcall | Partially implemented | `src/win32/user32/window.zig:552` (`window.CreateWindowExA`) |
| `ShowWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:854` (`window.stub_ShowWindow`) |
| `DestroyWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:888` (`window.stub_DestroyWindow`) |
| `EnableWindow` | stdcall | Stub | `src/win32/user32/window.zig:945` (`window.stub_EnableWindow`) |
| `IsWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:953` (`window.IsWindow`) |
| `GetClientRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:654` (`window.stub_GetClientRect`) |
| `GetWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:664` (`window.stub_GetWindowRect`) |
| `DefWindowProcA` | stdcall | Partially implemented | `src/win32/user32/window.zig:674` (`window.stub_DefWindowProcA`) |
| `GetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:736` (`window.stub_GetWindowLongA`) |
| `SetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:769` (`window.stub_SetWindowLongA`) |
| `SetWindowPos` | stdcall | Partially implemented | `src/win32/user32/window.zig:820` (`window.stub_SetWindowPos`) |
| `MoveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:849` (`window.stub_MoveWindow`) |
| `ClientToScreen` | stdcall | Partially implemented | `src/win32/user32/window.zig:1034` (`window.stub_ClientToScreen`) |
| `ScreenToClient` | stdcall | Partially implemented | `src/win32/user32/window.zig:1045` (`window.stub_ScreenToClient`) |
| `GetForegroundWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:964` (`window.stub_GetForegroundWindow`) |
| `SetForegroundWindow` | stdcall | Stub | `src/win32/user32/window.zig:968` (`window.stub_SetForegroundWindow`) |
| `GetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:973` (`window.stub_GetActiveWindow`) |
| `GetDesktopWindow` | stdcall | Stub | `src/win32/user32/window.zig:977` (`window.stub_GetDesktopWindow`) |
| `SetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:981` (`window.stub_SetFocus`) |
| `GetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:989` (`window.stub_GetFocus`) |
| `IsIconic` | stdcall | Stub | `src/win32/user32/window.zig:994` (`window.stub_IsIconic`) |
| `UpdateWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:999` (`window.stub_UpdateWindow`) |
| `RedrawWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1014` (`window.stub_RedrawWindow`) |
| `InvalidateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1026` (`window.stub_InvalidateRect`) |
| `MapWindowPoints` | stdcall | Stub | `src/win32/user32/window.zig:1056` (`window.stub_MapWindowPoints`) |
| `FillRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1064` (`window.stub_FillRect`) |
| `GetDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:1122` (`window.stub_GetDC`) |
| `ReleaseDC` | stdcall | Stub | `src/win32/user32/window.zig:1128` (`window.stub_ReleaseDC`) |
| `BeginPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1134` (`window.stub_BeginPaint`) |
| `EndPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1172` (`window.stub_EndPaint`) |
| `PeekMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:19` (`message.PeekMessageA`) |
| `GetMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:268` (`message.GetMessageA`) |
| `TranslateMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:159` (`message.TranslateMessage`) |
| `DispatchMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:209` (`message.DispatchMessageA`) |
| `PostMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:309` (`message.PostMessageA`) |
| `PostQuitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:316` (`message.PostQuitMessage`) |
| `SendMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:322` (`message.SendMessageA`) |
| `MessageBoxA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:28` (`dialog.MessageBoxA`) |
| `DialogBoxParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:43` (`dialog.DialogBoxParamA`) |
| `EndDialog` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:333` (`dialog.EndDialog`) |
| `GetDlgItem` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:345` (`dialog.GetDlgItem`) |
| `SetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:385` (`dialog.SetDlgItemTextA`) |
| `GetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:406` (`dialog.GetDlgItemTextA`) |
| `SendDlgItemMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:418` (`dialog.SendDlgItemMessageA`) |
| `LoadIconA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:11` (`resource.LoadIconA`) |
| `LoadCursorA` | stdcall | Stub | `src/win32/user32/resource.zig:30` (`resource.stub_LoadCursorA`) |
| `LoadStringA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:246` (`resource.LoadStringA`) |
| `LoadMenuA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:346` (`resource.stub_LoadMenuA`) |
| `GetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:15` (`menu.stub_GetMenu`) |
| `DrawMenuBar` | stdcall | Stub | `src/win32/user32/menu.zig:21` (`menu.stub_DrawMenuBar`) |
| `SetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:27` (`menu.SetMenu`) |
| `DestroyMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:34` (`menu.stub_DestroyMenu`) |
| `GetSubMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:45` (`menu.GetSubMenu`) |
| `TrackPopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:258` (`menu.TrackPopupMenu`) |
| `AppendMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:247` (`menu.stub_AppendMenuA`) |
| `CheckMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:439` (`menu.CheckMenuItem`) |
| `GetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:6` (`input.GetKeyboardState`) |
| `GetKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:16` (`input.GetKeyState`) |
| `GetAsyncKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:16` (`input.GetKeyState`) |
| `SetCursor` | stdcall | Stub | `src/win32/user32/input.zig:26` (`input.stub_SetCursor`) |
| `GetCursorPos` | stdcall | Partially implemented | `src/win32/user32/input.zig:31` (`input.GetCursorPos`) |
| `GetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:47` (`input.GetCapture`) |
| `SetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:51` (`input.SetCapture`) |
| `ReleaseCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:57` (`input.ReleaseCapture`) |
| `SetTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:223` (`input.SetTimer`) |
| `KillTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:268` (`input.KillTimer`) |
| `GetQueueStatus` | stdcall | Stub | `src/win32/user32/input.zig:296` (`input.stub_GetQueueStatus`) |
| `MessageBeep` | stdcall | Stub | `src/win32/user32/input.zig:303` (`input.stub_MessageBeep`) |
| `SetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1709` (`window.stub_SetActiveWindow`) |
| `GetSysColor` | stdcall | Partially implemented | `src/win32/user32/display.zig:42` (`display.GetSysColor`) |
| `GetSysColorBrush` | stdcall | Partially implemented | `src/win32/user32/display.zig:79` (`display.GetSysColorBrush`) |
| `GetParent` | stdcall | Partially implemented | `src/win32/user32/window.zig:1716` (`window.GetParent`) |
| `FindWindowA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1722` (`window.stub_FindWindowA`) |
| `GetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1782` (`window.stub_GetWindowTextA`) |
| `GetWindowTextLengthA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1786` (`window.stub_GetWindowTextLengthA`) |
| `IsZoomed` | stdcall | Stub | `src/win32/user32/window.zig:1931` (`window.stub_IsZoomed`) |
| `RegisterWindowMessageA` | stdcall | Partially implemented | `src/win32/user32/class.zig:99` (`class.RegisterWindowMessageA`) |
| `GetSystemMenu` | stdcall | Stub | `src/win32/user32/window.zig:1936` (`window.stub_GetSystemMenu`) |
| `GetMessageTime` | stdcall | Partially implemented | `src/win32/user32/message.zig:1918` (`message.GetMessageTime`) |
| `IsDialogMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:679` (`dialog.IsDialogMessageA`) |
| `MsgWaitForMultipleObjects` | stdcall | Partially implemented | `src/win32/user32/message.zig:1929` (`message.MsgWaitForMultipleObjects`) |
| `GetWindowPlacement` | stdcall | Partially implemented | `src/win32/user32/window.zig:1943` (`window.GetWindowPlacement`) |
| `SetWindowPlacement` | stdcall | Stub | `src/win32/user32/window.zig:1952` (`window.stub_SetWindowPlacement`) |
| `WinHelpA` | stdcall | Stub | `src/win32/user32/dialog.zig:854` (`dialog.stub_WinHelpA`) |
| `DrawTextA` | stdcall | Partially implemented | `src/win32/user32/format.zig:56` (`format.DrawTextA`) |
| `DrawTextW` | stdcall | Partially implemented | `src/win32/user32/format.zig:63` (`format.DrawTextW`) |
| `CharLowerA` | stdcall | Partially implemented | `src/win32/user32/char.zig:76` (`char.CharLowerA`) |
| `CharUpperA` | stdcall | Partially implemented | `src/win32/user32/char.zig:80` (`char.CharUpperA`) |
| `CharUpperW` | stdcall | Partially implemented | `src/win32/user32/char.zig:101` (`char.CharUpperW`) |
| `CharLowerW` | stdcall | Partially implemented | `src/win32/user32/char.zig:105` (`char.CharLowerW`) |
| `GetKeyboardLayout` | stdcall | Stub | `src/win32/user32/input.zig:308` (`input.stub_GetKeyboardLayout`) |
| `GetKeyboardType` | stdcall | Fully implemented | `src/win32/user32/input.zig:399` (`input.GetKeyboardType`) |
| `GetKeyboardLayoutList` | stdcall | Fully implemented | `src/win32/user32/input.zig:421` (`input.GetKeyboardLayoutList`) |
| `GetDoubleClickTime` | stdcall | Stub | `src/win32/user32/input.zig:313` (`input.stub_GetDoubleClickTime`) |
| `GetCaretBlinkTime` | stdcall | Stub | `src/win32/user32/input.zig:317` (`input.stub_GetCaretBlinkTime`) |
| `EqualRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1585` (`window.EqualRect`) |
| `InflateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1591` (`window.InflateRect`) |
| `IntersectRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1599` (`window.IntersectRect`) |
| `MessageBoxIndirectA` | stdcall | Stub | `src/win32/user32/dialog.zig:849` (`dialog.stub_MessageBoxIndirectA`) |
| `SetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:321` (`input.SetKeyboardState`) |
| `ToAsciiEx` | stdcall | Stub | `src/win32/user32/input.zig:330` (`input.stub_ToAsciiEx`) |
| `FlashWindow` | stdcall | Stub | `src/win32/user32/display.zig:84` (`display.stub_FlashWindow`) |
| `SetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:182` (`class.SetClassLongA`) |
| `GetClassNameA` | stdcall | Partially implemented | `src/win32/user32/class.zig:213` (`class.GetClassNameA`) |
| `GetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:237` (`class.GetClassLongA`) |
| `GetUserObjectSecurity` | stdcall | Stub | `src/win32/user32.zig:178` (`stub_ret0_5`) |
| `DefDlgProcA` | stdcall | Stub | `src/win32/user32/dialog.zig:704` (`dialog.stub_DefDlgProcA`) |
| `MapDialogRect` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:721` (`dialog.stub_MapDialogRect`) |
| `RegisterClipboardFormatA` | stdcall | Partially implemented | `src/win32/user32/class.zig:111` (`class.RegisterClipboardFormatA`) |
| `CreateMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:487` (`menu.CreateMenu`) |
| `CreatePopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:495` (`menu.CreatePopupMenu`) |
| `EnableMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:503` (`menu.EnableMenuItem`) |
| `InsertMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:509` (`menu.stub_InsertMenuA`) |
| `InsertMenuItemA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:567` (`menu.stub_InsertMenuItemA`) |
| `DeleteMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:602` (`menu.stub_DeleteMenu`) |
| `GetMenuItemCount` | stdcall | Partially implemented | `src/win32/user32/menu.zig:641` (`menu.stub_GetMenuItemCount`) |
| `GetMenuState` | stdcall | Partially implemented | `src/win32/user32/menu.zig:668` (`menu.GetMenuState`) |
| `CheckMenuRadioItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:682` (`menu.CheckMenuRadioItem`) |
| `CheckDlgButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:445` (`dialog.stub_CheckDlgButton`) |
| `CheckRadioButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:452` (`dialog.stub_CheckRadioButton`) |
| `IsDlgButtonChecked` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:468` (`dialog.stub_IsDlgButtonChecked`) |
| `GetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:474` (`dialog.GetDlgItemInt`) |
| `SetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:526` (`dialog.SetDlgItemInt`) |
| `CreateDialogParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:513` (`dialog.CreateDialogParamA`) |
| `MessageBoxW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:538` (`dialog.MessageBoxW`) |
| `SetScrollInfo` | stdcall | Stub | `src/win32/user32/window.zig:1183` (`window.stub_SetScrollInfo`) |
| `GetScrollInfo` | stdcall | Stub | `src/win32/user32/window.zig:1191` (`window.stub_GetScrollInfo`) |
| `CopyImage` | stdcall | Partially implemented | `src/win32/user32/window.zig:1200` (`window.stub_CopyImage`) |
| `DrawEdge` | stdcall | Partially implemented | `src/win32/user32/window.zig:1222` (`window.stub_DrawEdge`) |
| `DrawFocusRect` | stdcall | Stub | `src/win32/user32/window.zig:1320` (`window.stub_DrawFocusRect`) |
| `FrameRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1326` (`window.stub_FrameRect`) |
| `EnumWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1421` (`window.EnumWindows`) |
| `IsChild` | stdcall | Partially implemented | `src/win32/user32/window.zig:1442` (`window.IsChild`) |
| `IsWindowEnabled` | stdcall | Stub | `src/win32/user32/window.zig:1454` (`window.stub_IsWindowEnabled`) |
| `GetIconInfo` | stdcall | Stub | `src/win32/user32/window.zig:1461` (`window.stub_GetIconInfo`) |
| `DestroyIcon` | stdcall | Stub | `src/win32/user32/window.zig:1467` (`window.stub_DestroyIcon`) |
| `DestroyCursor` | stdcall | Stub | `src/win32/user32/window.zig:1474` (`window.stub_DestroyCursor`) |
| `OpenClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1481` (`window.stub_OpenClipboard`) |
| `CloseClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1486` (`window.stub_CloseClipboard`) |
| `EmptyClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1490` (`window.stub_EmptyClipboard`) |
| `GetClipboardData` | stdcall | Stub | `src/win32/user32/window.zig:1494` (`window.stub_GetClipboardData`) |
| `SetClipboardData` | stdcall | Partially implemented | `src/win32/user32/window.zig:1499` (`window.stub_SetClipboardData`) |
| `IsClipboardFormatAvailable` | stdcall | Stub | `src/win32/user32/window.zig:1514` (`window.stub_IsClipboardFormatAvailable`) |
| `GetClipboardOwner` | stdcall | Stub | `src/win32/user32/window.zig:1519` (`window.stub_GetClipboardOwner`) |
| `CreateCaret` | stdcall | Stub | `src/win32/user32/window.zig:1525` (`window.stub_CreateCaret`) |
| `DestroyCaret` | stdcall | Stub | `src/win32/user32/window.zig:1533` (`window.stub_DestroyCaret`) |
| `SetCaretPos` | stdcall | Stub | `src/win32/user32/window.zig:1537` (`window.stub_SetCaretPos`) |
| `ShowCaret` | stdcall | Stub | `src/win32/user32/window.zig:1543` (`window.stub_ShowCaret`) |
| `HideCaret` | stdcall | Stub | `src/win32/user32/window.zig:1548` (`window.stub_HideCaret`) |
| `ValidateRect` | stdcall | Stub | `src/win32/user32/window.zig:1958` (`window.stub_ValidateRect`) |
| `UnregisterClassA` | stdcall | Partially implemented | `src/win32/user32/class.zig:126` (`class.stub_UnregisterClassA`) |
| `IsWindowVisible` | stdcall | Stub | `src/win32/user32/window.zig:1964` (`window.stub_IsWindowVisible`) |
| `CallNextHookEx` | stdcall | Partially implemented | `src/win32/user32/hook.zig:79` (`hook.CallNextHookEx`) |
| `MapVirtualKeyA` | stdcall | Partially implemented | `src/win32/user32/input.zig:340` (`input.stub_MapVirtualKeyA`) |
| `RegisterClassExA` | stdcall | Partially implemented | `src/win32/user32/class.zig:24` (`class.RegisterClassExA`) |
| `BringWindowToTop` | stdcall | Stub | `src/win32/user32/window.zig:1969` (`window.stub_BringWindowToTop`) |
| `VkKeyScanA` | stdcall | Partially implemented | `src/win32/user32/input.zig:345` (`input.stub_VkKeyScanA`) |
| `SetCursorPos` | stdcall | Stub | `src/win32/user32/input.zig:350` (`input.stub_SetCursorPos`) |
| `SetWindowsHookExA` | stdcall | Partially implemented | `src/win32/user32/hook.zig:36` (`hook.SetWindowsHookEx`) |
| `UnhookWindowsHookEx` | stdcall | Partially implemented | `src/win32/user32/hook.zig:65` (`hook.UnhookWindowsHookEx`) |
| `GetWindowThreadProcessId` | stdcall | Partially implemented | `src/win32/user32/window.zig:2007` (`window.GetWindowThreadProcessId`) |
| `GetWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1975` (`window.GetWindow`) |
| `GetTopWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:2002` (`window.GetTopWindow`) |
| `LoadAcceleratorsA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:290` (`resource.stub_LoadAcceleratorsA`) |
| `LoadImageA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:315` (`resource.stub_LoadImageA`) |
| `RegisterClassExW` | stdcall | Partially implemented | `src/win32/user32/class.zig:37` (`class.RegisterClassExW`) |
| `CreateWindowExW` | stdcall | Partially implemented | `src/win32/user32/window.zig:577` (`window.CreateWindowExW`) |
| `DefWindowProcW` | stdcall | Partially implemented | `src/win32/user32/window.zig:678` (`window.DefWindowProcW`) |
| `GetMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:268` (`message.GetMessageA`) |
| `PeekMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:19` (`message.PeekMessageA`) |
| `DispatchMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:209` (`message.DispatchMessageA`) |
| `SendMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:326` (`message.SendMessageW`) |
| `PostMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:309` (`message.PostMessageA`) |
| `TranslateAcceleratorW` | stdcall | Stub | `src/win32/user32.zig:261` (`stub_ret0_3`) |
| `LoadAcceleratorsW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:302` (`resource.stub_LoadAcceleratorsW`) |
| `LoadStringW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:270` (`resource.LoadStringW`) |
| `LoadCursorW` | stdcall | Stub | `src/win32/user32/resource.zig:30` (`resource.stub_LoadCursorA`) |
| `LoadIconW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:11` (`resource.LoadIconA`) |
| `LoadImageW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:330` (`resource.stub_LoadImageW`) |
| `GetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:736` (`window.stub_GetWindowLongA`) |
| `SetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:769` (`window.stub_SetWindowLongA`) |
| `SetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:623` (`window.stub_SetWindowTextW`) |
| `GetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1791` (`window.GetWindowTextW`) |
| `DialogBoxParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:47` (`dialog.DialogBoxParamW`) |
| `CreateDialogParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:517` (`dialog.CreateDialogParamW`) |
| `SetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:395` (`dialog.SetDlgItemTextW`) |
| `GetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:413` (`dialog.GetDlgItemTextW`) |
| `SendDlgItemMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:423` (`dialog.SendDlgItemMessageW`) |
| `IsDialogMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:679` (`dialog.IsDialogMessageA`) |
| `SetScrollPos` | stdcall | Stub | `src/win32/user32.zig:277` (`stub_ret0_4`) |
| `WinHelpW` | stdcall | Stub | `src/win32/user32/dialog.zig:854` (`dialog.stub_WinHelpA`) |
| `GetDlgCtrlID` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:428` (`dialog.GetDlgCtrlID`) |
| `ChildWindowFromPoint` | stdcall | Stub | `src/win32/user32.zig:280` (`stub_ret0_3`) |
| `CharNextW` | stdcall | Partially implemented | `src/win32/user32/char.zig:109` (`char.CharNextW`) |
| `DrawTextExW` | stdcall | Stub | `src/win32/user32.zig:282` (`stub_ret0_6`) |
| `wsprintfW` | variadic (cdecl) | Partially implemented | `src/win32/user32/format.zig:12` (`format.wsprintfW`) |
| `RegisterWindowMessageW` | stdcall | Partially implemented | `src/win32/user32/class.zig:106` (`class.RegisterWindowMessageW`) |
| `CopyRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1555` (`window.stub_CopyRect`) |
| `PtInRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1560` (`window.stub_PtInRect`) |
| `OffsetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1566` (`window.stub_OffsetRect`) |
| `SetRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:1574` (`window.stub_SetRectEmpty`) |
| `IsRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:1579` (`window.stub_IsRectEmpty`) |
| `UnionRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1615` (`window.stub_UnionRect`) |
| `SubtractRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1623` (`window.stub_SubtractRect`) |
| `FindWindowW` | stdcall | Stub | `src/win32/user32/window.zig:1633` (`window.stub_FindWindowW`) |
| `FindWindowExW` | stdcall | Stub | `src/win32/user32/window.zig:1640` (`window.stub_FindWindowExW`) |
| `GetClassInfoW` | stdcall | Stub | `src/win32/user32/window.zig:1648` (`window.stub_GetClassInfoW`) |
| `GetClassInfoExW` | stdcall | Stub | `src/win32/user32/window.zig:1656` (`window.stub_GetClassInfoExW`) |
| `SystemParametersInfoW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1663` (`window.stub_SystemParametersInfoW`) |
| `GetUpdateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1689` (`window.stub_GetUpdateRect`) |
| `GetWindowDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:1699` (`window.stub_GetWindowDC`) |
| `LoadMenuW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:346` (`resource.stub_LoadMenuA`) |
| `RegisterClassW` | stdcall | Partially implemented | `src/win32/user32/window.zig:235` (`window.RegisterClassA`) |
| `LoadBitmapW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:436` (`resource.LoadBitmapW`) |
| `RegisterClipboardFormatW` | stdcall | Partially implemented | `src/win32/user32/class.zig:118` (`class.RegisterClipboardFormatW`) |
| `RemoveMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:602` (`menu.stub_DeleteMenu`) |
| `AppendMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:252` (`menu.AppendMenuW`) |
| `TrackPopupMenuEx` | stdcall | Partially implemented | `src/win32/user32/menu.zig:330` (`menu.TrackPopupMenuEx`) |
| `CountClipboardFormats` | stdcall | Stub | `src/win32/user32.zig:312` (`stub_ret0_0`) |
| `GetMessagePos` | stdcall | Stub | `src/win32/user32.zig:313` (`stub_ret0_0`) |
| `DrawIcon` | stdcall | Stub | `src/win32/user32.zig:314` (`stub_ret0_4`) |
| `OpenDesktopW` | stdcall | Stub | `src/win32/user32.zig:315` (`stub_ret0_4`) |
| `CloseDesktop` | stdcall | Stub | `src/win32/user32.zig:316` (`stub_ret0_1`) |
| `GetThreadDesktop` | stdcall | Stub | `src/win32/user32.zig:317` (`stub_ret0_1`) |
| `GetProcessWindowStation` | stdcall | Stub | `src/win32/user32.zig:318` (`stub_ret0_0`) |
| `SetThreadDesktop` | stdcall | Stub | `src/win32/user32.zig:319` (`stub_ret0_1`) |
| `OpenWindowStationW` | stdcall | Stub | `src/win32/user32.zig:320` (`stub_ret0_3`) |
| `SetProcessWindowStation` | stdcall | Stub | `src/win32/user32.zig:321` (`stub_ret0_1`) |
| `GetUserObjectInformationW` | stdcall | Stub | `src/win32/user32.zig:322` (`stub_ret0_5`) |
| `GrayStringA` | stdcall | Partially implemented | `src/win32/user32/format.zig:97` (`format.GrayStringA`) |
| `GrayStringW` | stdcall | Partially implemented | `src/win32/user32/format.zig:103` (`format.GrayStringW`) |
| `TabbedTextOutW` | stdcall | Stub | `src/win32/user32.zig:325` (`stub_ret0_8`) |
| `GetWindowTextLengthW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1796` (`window.GetWindowTextLengthW`) |
| `IsMenu` | stdcall | Stub | `src/win32/user32.zig:327` (`stub_ret0_1`) |
| `GetClassNameW` | stdcall | Partially implemented | `src/win32/user32/class.zig:224` (`class.GetClassNameW`) |
| `CharToOemBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:747` (`stub_CharToOemBuffA`) |
| `CallWindowProcW` | stdcall | Partially implemented | `src/win32/user32.zig:711` (`stub_CallWindowProcW`) |
| `GetMonitorInfoW` | stdcall | Partially implemented | `src/win32/user32.zig:678` (`stub_GetMonitorInfoW`) |
| `SendMessageTimeoutA` | stdcall | Partially implemented | `src/win32/user32/message.zig:1860` (`message.SendMessageTimeoutA`) |
| `SendMessageTimeoutW` | stdcall | Partially implemented | `src/win32/user32/message.zig:1865` (`message.SendMessageTimeoutW`) |
| `DdeUninitialize` | stdcall | Stub | `src/win32/user32.zig:335` (`stub_ret0_1`) |
| `DdeFreeStringHandle` | stdcall | Stub | `src/win32/user32.zig:336` (`stub_ret0_2`) |
| `TranslateAcceleratorA` | stdcall | Stub | `src/win32/user32.zig:337` (`stub_ret0_3`) |
| `TranslateMDISysAccel` | stdcall | Stub | `src/win32/user32.zig:338` (`stub_ret0_2`) |
| `SetClipboardViewer` | stdcall | Stub | `src/win32/user32.zig:339` (`stub_ret0_1`) |
| `DdeGetLastError` | stdcall | Stub | `src/win32/user32.zig:340` (`stub_ret0_1`) |
| `DdeCreateStringHandleA` | stdcall | Stub | `src/win32/user32.zig:341` (`stub_ret0_3`) |
| `DdeInitializeA` | stdcall | Stub | `src/win32/user32.zig:342` (`stub_ret0_4`) |
| `ShowScrollBar` | stdcall | Stub | `src/win32/user32.zig:343` (`stub_ret0_3`) |
| `DefMDIChildProcA` | stdcall | Partially implemented | `src/win32/user32.zig:735` (`stub_DefMDIChildProcA`) |
| `DefFrameProcA` | stdcall | Partially implemented | `src/win32/user32.zig:729` (`stub_DefFrameProcA`) |
| `DdeFreeDataHandle` | stdcall | Stub | `src/win32/user32.zig:346` (`stub_ret0_1`) |
| `DdeUnaccessData` | stdcall | Stub | `src/win32/user32.zig:347` (`stub_ret0_1`) |
| `DdeAccessData` | stdcall | Stub | `src/win32/user32.zig:348` (`stub_ret0_2`) |
| `DdeKeepStringHandle` | stdcall | Stub | `src/win32/user32.zig:349` (`stub_ret0_2`) |
| `GetMenuStringA` | stdcall | Stub | `src/win32/user32.zig:350` (`stub_ret0_5`) |
| `ChangeClipboardChain` | stdcall | Stub | `src/win32/user32.zig:351` (`stub_ret0_2`) |
| `DdeDisconnect` | stdcall | Stub | `src/win32/user32.zig:352` (`stub_ret0_1`) |
| `DdeSetUserHandle` | stdcall | Stub | `src/win32/user32.zig:353` (`stub_ret0_3`) |
| `DdeConnect` | stdcall | Stub | `src/win32/user32.zig:354` (`stub_ret0_4`) |
| `DdeClientTransaction` | stdcall | Stub | `src/win32/user32.zig:355` (`stub_ret0_8`) |
| `DdeGetData` | stdcall | Stub | `src/win32/user32.zig:356` (`stub_ret0_4`) |
| `SetScrollRange` | stdcall | Stub | `src/win32/user32.zig:357` (`stub_ret0_5`) |
| `EnumClipboardFormats` | stdcall | Stub | `src/win32/user32.zig:358` (`stub_ret0_1`) |
| `ScrollWindow` | stdcall | Stub | `src/win32/user32.zig:359` (`stub_ret0_5`) |
| `GetClipboardFormatNameA` | stdcall | Stub | `src/win32/user32.zig:360` (`stub_ret0_3`) |
| `GetScrollPos` | stdcall | Stub | `src/win32/user32.zig:361` (`stub_ret0_2`) |
| `GetScrollRange` | stdcall | Stub | `src/win32/user32.zig:362` (`stub_ret0_4`) |
| `LoadBitmapA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:425` (`resource.LoadBitmapA`) |
| `DdeQueryConvInfo` | stdcall | Stub | `src/win32/user32.zig:364` (`stub_ret0_3`) |
| `GetClipboardFormatNameW` | stdcall | Stub | `src/win32/user32.zig:365` (`stub_ret0_3`) |
| `SetProcessDefaultLayout` | stdcall | Stub | `src/win32/user32.zig:366` (`stub_ret0_1`) |
| `GetProcessDefaultLayout` | stdcall | Stub | `src/win32/user32.zig:367` (`stub_ret0_1`) |
| `RegisterHotKey` | stdcall | Stub | `src/win32/user32.zig:368` (`stub_ret0_4`) |
| `UnregisterHotKey` | stdcall | Stub | `src/win32/user32.zig:369` (`stub_ret0_2`) |
| `OpenInputDesktop` | stdcall | Stub | `src/win32/user32.zig:370` (`stub_ret0_3`) |
| `WindowFromPoint` | stdcall | Partially implemented | `src/win32/user32/window.zig:2046` (`window.WindowFromPoint`) |
| `GetCaretPos` | stdcall | Stub | `src/win32/user32.zig:372` (`stub_ret0_1`) |
| `SetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:182` (`class.SetClassLongA`) |
| `EnableScrollBar` | stdcall | Stub | `src/win32/user32.zig:374` (`stub_ret0_3`) |
| `wvsprintfW` | stdcall | Partially implemented | `src/win32/user32/format.zig:40` (`format.wvsprintfW`) |
| `RegisterDeviceNotificationW` | stdcall | Stub | `src/win32/user32.zig:376` (`stub_ret0_3`) |
| `SetPropW` | stdcall | Stub | `src/win32/user32.zig:377` (`stub_ret0_3`) |
| `RemovePropW` | stdcall | Stub | `src/win32/user32.zig:378` (`stub_ret0_2`) |
| `MonitorFromPoint` | stdcall | Partially implemented | `src/win32/user32.zig:661` (`stub_MonitorFromPoint`) |
| `CreateDialogIndirectParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:522` (`dialog.CreateDialogIndirectParam`) |
| `CreateDialogIndirectParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:522` (`dialog.CreateDialogIndirectParam`) |
| `UnhookWindowsHook` | stdcall | Stub | `src/win32/user32.zig:382` (`stub_ret0_2`) |
| `SetWindowsHookW` | stdcall | Stub | `src/win32/user32.zig:383` (`stub_ret0_2`) |
| `DefDlgProcW` | stdcall | Stub | `src/win32/user32/dialog.zig:704` (`dialog.stub_DefDlgProcA`) |
| `GetPropW` | stdcall | Stub | `src/win32/user32.zig:385` (`stub_ret0_2`) |
| `UnregisterDeviceNotification` | stdcall | Stub | `src/win32/user32.zig:386` (`stub_ret0_1`) |
| `InvertRect` | stdcall | Stub | `src/win32/user32.zig:387` (`stub_ret0_2`) |
| `PostThreadMessageW` | stdcall | Stub | `src/win32/user32.zig:388` (`stub_ret0_4`) |
| `CharLowerBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:155` (`char.CharLowerBuffW`) |
| `GetGuiResources` | stdcall | Stub | `src/win32/user32.zig:390` (`stub_ret0_2`) |
| `SetMenuDefaultItem` | stdcall | Stub | `src/win32/user32.zig:391` (`stub_ret0_3`) |
| `EnumWindowStationsW` | stdcall | Stub | `src/win32/user32.zig:392` (`stub_ret0_2`) |
| `GetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:237` (`class.GetClassLongA`) |
| `IsHungAppWindow` | stdcall | Stub | `src/win32/user32.zig:394` (`stub_ret0_1`) |
| `EnumDesktopsW` | stdcall | Stub | `src/win32/user32.zig:395` (`stub_ret0_3`) |
| `CloseWindowStation` | stdcall | Stub | `src/win32/user32.zig:396` (`stub_ret0_1`) |
| `InternalGetWindowText` | stdcall | Stub | `src/win32/user32.zig:397` (`stub_ret0_3`) |
| `EndTask` | stdcall | Stub | `src/win32/user32.zig:398` (`stub_ret0_3`) |
| `ShowWindowAsync` | stdcall | Stub | `src/win32/user32.zig:399` (`stub_ret0_2`) |
| `CascadeWindows` | stdcall | Stub | `src/win32/user32.zig:400` (`stub_ret0_5`) |
| `TileWindows` | stdcall | Stub | `src/win32/user32.zig:401` (`stub_ret0_5`) |
| `SwitchToThisWindow` | stdcall | Stub | `src/win32/user32.zig:402` (`stub_ret0_2`) |
| `GetLastActivePopup` | stdcall | Partially implemented | `src/win32/user32.zig:759` (`stub_GetLastActivePopup`) |
| `OpenIcon` | stdcall | Stub | `src/win32/user32.zig:404` (`stub_ret0_1`) |
| `GetShellWindow` | stdcall | Stub | `src/win32/user32.zig:405` (`stub_ret0_0`) |
| `BeginDeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:766` (`stub_BeginDeferWindowPos`) |
| `DeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:773` (`stub_DeferWindowPos`) |
| `EndDeferWindowPos` | stdcall | Stub | `src/win32/user32.zig:784` (`stub_EndDeferWindowPos`) |
| `GetMenuItemInfoW` | stdcall | Stub | `src/win32/user32.zig:409` (`stub_ret0_4`) |
| `GetDialogBaseUnits` | stdcall | Partially implemented | `src/win32/user32.zig:704` (`stub_GetDialogBaseUnits`) |
| `MonitorFromRect` | stdcall | Partially implemented | `src/win32/user32.zig:669` (`stub_MonitorFromRect`) |
| `GetUpdateRgn` | stdcall | Stub | `src/win32/user32.zig:412` (`stub_ret0_3`) |
| `GetDCEx` | stdcall | Stub | `src/win32/user32.zig:413` (`stub_ret0_3`) |
| `AllowSetForegroundWindow` | stdcall | Stub | `src/win32/user32.zig:414` (`stub_ret0_1`) |
| `GetMenuItemRect` | stdcall | Stub | `src/win32/user32.zig:415` (`stub_ret0_4`) |
| `MonitorFromWindow` | stdcall | Partially implemented | `src/win32/user32.zig:654` (`stub_MonitorFromWindow`) |
| `OemToCharBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:747` (`stub_CharToOemBuffA`) |
| `SetWindowsHookExW` | stdcall | Partially implemented | `src/win32/user32/hook.zig:36` (`hook.SetWindowsHookEx`) |
| `GetNextDlgTabItem` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:433` (`dialog.GetNextDlgTabItem`) |
| `CharPrevW` | stdcall | Partially implemented | `src/win32/user32/char.zig:31` (`char.CharPrevW`) |
| `CharUpperBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:161` (`char.CharUpperBuffW`) |
| `CreateIconIndirect` | stdcall | Stub | `src/win32/user32.zig:424` (`stub_ret0_1`) |
| `DialogBoxIndirectParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:52` (`dialog.DialogBoxIndirectParam`) |
| `DialogBoxIndirectParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:52` (`dialog.DialogBoxIndirectParam`) |
| `DrawAnimatedRects` | stdcall | Stub | `src/win32/user32.zig:427` (`stub_ret0_4`) |
| `GetMenuStringW` | stdcall | Stub | `src/win32/user32.zig:428` (`stub_ret0_5`) |
| `InsertMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:515` (`menu.stub_InsertMenuW`) |
| `IsCharAlphaNumericA` | stdcall | Partially implemented | `src/win32/user32.zig:863` (`stub_IsCharAlphaNumericA`) |
| `IsCharAlphaNumericW` | stdcall | Partially implemented | `src/win32/user32.zig:866` (`stub_IsCharAlphaNumericW`) |
| `IsCharLowerA` | stdcall | Partially implemented | `src/win32/user32.zig:875` (`stub_IsCharLowerA`) |
| `IsCharLowerW` | stdcall | Partially implemented | `src/win32/user32.zig:878` (`stub_IsCharLowerW`) |
| `IsCharUpperA` | stdcall | Partially implemented | `src/win32/user32.zig:881` (`stub_IsCharUpperA`) |
| `IsCharUpperW` | stdcall | Partially implemented | `src/win32/user32.zig:884` (`stub_IsCharUpperW`) |
| `IsWindowUnicode` | stdcall | Stub | `src/win32/user32/window.zig:2052` (`window.IsWindowUnicode`) |
| `MessageBoxExW` | stdcall | Stub | `src/win32/user32.zig:437` (`stub_ret0_5`) |
| `MessageBoxIndirectW` | stdcall | Stub | `src/win32/user32/dialog.zig:849` (`dialog.stub_MessageBoxIndirectA`) |
| `ShowOwnedPopups` | stdcall | Stub | `src/win32/user32.zig:439` (`stub_ret0_2`) |
| `UnregisterClassW` | stdcall | Partially implemented | `src/win32/user32/class.zig:126` (`class.stub_UnregisterClassA`) |
| `GetClassInfoA` | stdcall | Partially implemented | `src/win32/user32/class.zig:247` (`class.GetClassInfoA`) |
| `CallWindowProcA` | stdcall | Partially implemented | `src/win32/user32.zig:924` (`stub_CallWindowProcA`) |
| `WaitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:1878` (`message.WaitMessage`) |
| `WaitForInputIdle` | stdcall | Stub | `src/win32/user32.zig:446` (`stub_ret0_2`) |
| `SetWindowRgn` | stdcall | Stub | `src/win32/user32.zig:447` (`stub_ret0_3`) |
| `SetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2020` (`window.SetPropA`) |
| `RemovePropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2034` (`window.GetRemovePropA`) |
| `GetWindowRgn` | stdcall | Stub | `src/win32/user32.zig:450` (`stub_ret0_2`) |
| `GetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2034` (`window.GetRemovePropA`) |
| `GetKeyNameTextA` | stdcall | Stub | `src/win32/user32.zig:452` (`stub_ret0_3`) |
| `GetCursor` | stdcall | Stub | `src/win32/user32.zig:453` (`stub_ret0_0`) |
| `EnumThreadWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1431` (`window.EnumThreadWindows`) |
| `CreateIcon` | stdcall | Stub | `src/win32/user32.zig:455` (`stub_ret0_7`) |
| `wvsprintfA` | stdcall | Partially implemented | `src/win32/user32/format.zig:35` (`format.wvsprintfA`) |
| `mouse_event` | stdcall | Stub | `src/win32/user32.zig:458` (`stub_ret0_5`) |
| `keybd_event` | stdcall | Stub | `src/win32/user32.zig:459` (`stub_ret0_4`) |
| `ToUnicode` | stdcall | Stub | `src/win32/user32.zig:460` (`stub_ret0_6`) |
| `ToAscii` | stdcall | Stub | `src/win32/user32.zig:461` (`stub_ret0_5`) |
| `TabbedTextOutA` | stdcall | Stub | `src/win32/user32.zig:462` (`stub_ret0_8`) |
| `SetParent` | stdcall | Stub | `src/win32/user32.zig:463` (`stub_ret0_2`) |
| `SetMenuItemInfoW` | stdcall | Stub | `src/win32/user32.zig:464` (`stub_ret0_4`) |
| `SetMenuItemInfoA` | stdcall | Stub | `src/win32/user32.zig:465` (`stub_ret0_4`) |
| `SetMenuItemBitmaps` | stdcall | Stub | `src/win32/user32.zig:466` (`stub_ret0_5`) |
| `OpenDesktopA` | stdcall | Stub | `src/win32/user32.zig:467` (`stub_ret0_4`) |
| `ModifyMenuW` | stdcall | Stub | `src/win32/user32.zig:468` (`stub_ret0_5`) |
| `ModifyMenuA` | stdcall | Stub | `src/win32/user32.zig:469` (`stub_ret0_5`) |
| `MapVirtualKeyW` | stdcall | Stub | `src/win32/user32.zig:470` (`stub_ret0_2`) |
| `LookupIconIdFromDirectoryEx` | stdcall | Stub | `src/win32/user32.zig:471` (`stub_ret0_5`) |
| `LockWindowUpdate` | stdcall | Stub | `src/win32/user32.zig:472` (`stub_ret0_1`) |
| `LoadKeyboardLayoutA` | stdcall | Stub | `src/win32/user32.zig:473` (`stub_ret0_2`) |
| `IsCharAlphaA` | stdcall | Partially implemented | `src/win32/user32.zig:869` (`stub_IsCharAlphaA`) |
| `IsCharAlphaW` | stdcall | Partially implemented | `src/win32/user32.zig:872` (`stub_IsCharAlphaW`) |
| `InsertMenuItemW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:571` (`menu.InsertMenuItemW`) |
| `GetTabbedTextExtentW` | stdcall | Stub | `src/win32/user32.zig:477` (`stub_ret0_5`) |
| `GetTabbedTextExtentA` | stdcall | Stub | `src/win32/user32.zig:478` (`stub_ret0_5`) |
| `GetMenuItemInfoA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:696` (`menu.GetMenuItemInfoA`) |
| `GetMenuItemID` | stdcall | Partially implemented | `src/win32/user32/menu.zig:657` (`menu.GetMenuItemID`) |
| `FindWindowExA` | stdcall | Stub | `src/win32/user32.zig:481` (`stub_ret0_4`) |
| `EnumDesktopWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1425` (`window.EnumDesktopWindows`) |
| `EnumChildWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:1437` (`window.EnumChildWindows`) |
| `DrawIconEx` | stdcall | Stub | `src/win32/user32.zig:484` (`stub_ret0_9`) |
| `DrawFrameControl` | stdcall | Stub | `src/win32/user32.zig:485` (`stub_ret0_4`) |
| `CreateIconFromResourceEx` | stdcall | Stub | `src/win32/user32.zig:486` (`stub_ret0_7`) |
| `CreateAcceleratorTableA` | stdcall | Stub | `src/win32/user32.zig:487` (`stub_ret0_2`) |
| `CharPrevExA` | stdcall | Partially implemented | `src/win32/user32/char.zig:26` (`char.CharPrevExA`) |
| `CharNextExA` | stdcall | Partially implemented | `src/win32/user32/char.zig:21` (`char.CharNextExA`) |
| `AttachThreadInput` | stdcall | Stub | `src/win32/user32.zig:490` (`stub_ret0_3`) |
| `CharLowerBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:123` (`char.CharLowerBuffA`) |
| `CharUpperBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:129` (`char.CharUpperBuffA`) |
| `ActivateKeyboardLayout` | stdcall | Stub | `src/win32/user32.zig:493` (`stub_ret0_2`) |
