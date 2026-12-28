# `user32.dll` API coverage

- Registration module: `src/win32/user32.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/user32_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 412 (Full: 12, Partial: 269, Stub / No-op: 131, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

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
| `SetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:140` (`window.SetRect`) |
| `AdjustWindowRectEx` | stdcall | Partially implemented | `src/win32/user32/window.zig:149` (`window.AdjustWindowRectEx`) |
| `AdjustWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:159` (`window.AdjustWindowRect`) |
| `SystemParametersInfoA` | stdcall | Partially implemented | `src/win32/user32/window.zig:163` (`window.SystemParametersInfoA`) |
| `GetSystemMetrics` | stdcall | Partially implemented | `src/win32/user32/window.zig:201` (`window.GetSystemMetrics`) |
| `SetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:671` (`window.stub_SetWindowTextA`) |
| `RegisterClassA` | stdcall | Partially implemented | `src/win32/user32/class.zig:41` (`class.RegisterClassA`) |
| `CreateWindowExA` | stdcall | Partially implemented | `src/win32/user32/window.zig:612` (`window.CreateWindowExA`) |
| `ShowWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1299` (`window.stub_ShowWindow`) |
| `DestroyWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1376` (`window.stub_DestroyWindow`) |
| `EnableWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1453` (`window.EnableWindow`) |
| `IsWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1464` (`window.IsWindow`) |
| `GetClientRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:984` (`window.stub_GetClientRect`) |
| `GetWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:991` (`window.stub_GetWindowRect`) |
| `DefWindowProcA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1002` (`window.stub_DefWindowProcA`) |
| `GetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1083` (`window.stub_GetWindowLongA`) |
| `SetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1117` (`window.stub_SetWindowLongA`) |
| `SetWindowPos` | stdcall | Partially implemented | `src/win32/user32/window.zig:1172` (`window.stub_SetWindowPos`) |
| `MoveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1294` (`window.stub_MoveWindow`) |
| `ClientToScreen` | stdcall | Partially implemented | `src/win32/user32/window.zig:1577` (`window.stub_ClientToScreen`) |
| `ScreenToClient` | stdcall | Partially implemented | `src/win32/user32/window.zig:1584` (`window.stub_ScreenToClient`) |
| `GetForegroundWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1476` (`window.stub_GetForegroundWindow`) |
| `SetForegroundWindow` | stdcall | Stub | `src/win32/user32/window.zig:1480` (`window.stub_SetForegroundWindow`) |
| `GetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1476` (`window.stub_GetForegroundWindow`) |
| `GetDesktopWindow` | stdcall | Stub | `src/win32/user32/window.zig:1485` (`window.stub_GetDesktopWindow`) |
| `SetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:1493` (`window.stub_SetFocus`) |
| `GetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:1523` (`window.stub_GetFocus`) |
| `IsIconic` | stdcall | Stub | `src/win32/user32/window.zig:1528` (`window.stub_IsIconic`) |
| `UpdateWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1533` (`window.stub_UpdateWindow`) |
| `RedrawWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1557` (`window.stub_RedrawWindow`) |
| `InvalidateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1569` (`window.stub_InvalidateRect`) |
| `MapWindowPoints` | stdcall | Partially implemented | `src/win32/user32/window.zig:1592` (`window.MapWindowPoints`) |
| `FillRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1624` (`window.stub_FillRect`) |
| `GetDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:1655` (`window.stub_GetDC`) |
| `ReleaseDC` | stdcall | Stub | `src/win32/user32/window.zig:1660` (`window.stub_ReleaseDC`) |
| `BeginPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1666` (`window.stub_BeginPaint`) |
| `EndPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1758` (`window.stub_EndPaint`) |
| `PeekMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:57` (`message.PeekMessageA`) |
| `GetMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:385` (`message.GetMessageA`) |
| `TranslateMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:178` (`message.TranslateMessage`) |
| `DispatchMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:242` (`message.DispatchMessageA`) |
| `PostMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:430` (`message.PostMessageA`) |
| `PostQuitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:438` (`message.PostQuitMessage`) |
| `SendMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:444` (`message.SendMessageA`) |
| `MessageBoxA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:38` (`dialog.MessageBoxA`) |
| `DialogBoxParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:93` (`dialog.DialogBoxParamA`) |
| `EndDialog` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:573` (`dialog.EndDialog`) |
| `GetDlgItem` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:586` (`dialog.GetDlgItem`) |
| `SetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:614` (`dialog.SetDlgItemTextA`) |
| `GetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:622` (`dialog.GetDlgItemTextA`) |
| `SendDlgItemMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:630` (`dialog.SendDlgItemMessageA`) |
| `LoadIconA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:13` (`resource.LoadIconA`) |
| `LoadCursorA` | stdcall | Stub | `src/win32/user32/resource.zig:34` (`resource.stub_LoadCursorA`) |
| `LoadStringA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:250` (`resource.LoadStringA`) |
| `LoadMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:169` (`menu.LoadMenuA`) |
| `GetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:25` (`menu.GetMenu`) |
| `DrawMenuBar` | stdcall | Stub | `src/win32/user32/menu.zig:69` (`menu.stub_DrawMenuBar`) |
| `SetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:75` (`menu.SetMenu`) |
| `DestroyMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:207` (`menu.stub_DestroyMenu`) |
| `GetSubMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:220` (`menu.GetSubMenu`) |
| `TrackPopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:360` (`menu.TrackPopupMenu`) |
| `AppendMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:349` (`menu.stub_AppendMenuA`) |
| `CheckMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:551` (`menu.CheckMenuItem`) |
| `GetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:6` (`input.GetKeyboardState`) |
| `GetKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:16` (`input.GetKeyState`) |
| `GetAsyncKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:16` (`input.GetKeyState`) |
| `SetCursor` | stdcall | Stub | `src/win32/user32/input.zig:25` (`input.stub_SetCursor`) |
| `GetCursorPos` | stdcall | Partially implemented | `src/win32/user32/input.zig:30` (`input.GetCursorPos`) |
| `GetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:55` (`input.GetCapture`) |
| `SetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:59` (`input.SetCapture`) |
| `ReleaseCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:70` (`input.ReleaseCapture`) |
| `SetTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:223` (`input.SetTimer`) |
| `KillTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:267` (`input.KillTimer`) |
| `GetQueueStatus` | stdcall | Partially implemented | `src/win32/user32/input.zig:297` (`input.GetQueueStatus`) |
| `MessageBeep` | stdcall | Stub | `src/win32/user32/input.zig:304` (`input.stub_MessageBeep`) |
| `SetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:2366` (`window.stub_SetActiveWindow`) |
| `GetSysColor` | stdcall | Partially implemented | `src/win32/user32/display.zig:42` (`display.GetSysColor`) |
| `GetSysColorBrush` | stdcall | Partially implemented | `src/win32/user32/display.zig:79` (`display.GetSysColorBrush`) |
| `GetParent` | stdcall | Partially implemented | `src/win32/user32/window.zig:2373` (`window.GetParent`) |
| `FindWindowA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2379` (`window.stub_FindWindowA`) |
| `GetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2441` (`window.stub_GetWindowTextA`) |
| `GetWindowTextLengthA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2445` (`window.stub_GetWindowTextLengthA`) |
| `IsZoomed` | stdcall | Stub | `src/win32/user32/window.zig:2588` (`window.stub_IsZoomed`) |
| `RegisterWindowMessageA` | stdcall | Partially implemented | `src/win32/user32/class.zig:106` (`class.RegisterWindowMessageA`) |
| `GetSystemMenu` | stdcall | Stub | `src/win32/user32/window.zig:2593` (`window.stub_GetSystemMenu`) |
| `GetMessageTime` | stdcall | Partially implemented | `src/win32/user32/message.zig:3164` (`message.GetMessageTime`) |
| `IsDialogMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:870` (`dialog.IsDialogMessageA`) |
| `MsgWaitForMultipleObjects` | stdcall | Partially implemented | `src/win32/user32/message.zig:3175` (`message.MsgWaitForMultipleObjects`) |
| `GetWindowPlacement` | stdcall | Partially implemented | `src/win32/user32/window.zig:2601` (`window.GetWindowPlacement`) |
| `SetWindowPlacement` | stdcall | Partially implemented | `src/win32/user32/window.zig:2615` (`window.SetWindowPlacement`) |
| `WinHelpA` | stdcall | Stub | `src/win32/user32/dialog.zig:1110` (`dialog.stub_WinHelpA`) |
| `DrawTextA` | stdcall | Partially implemented | `src/win32/user32/format.zig:51` (`format.DrawTextA`) |
| `DrawTextW` | stdcall | Partially implemented | `src/win32/user32/format.zig:58` (`format.DrawTextW`) |
| `CharLowerA` | stdcall | Partially implemented | `src/win32/user32/char.zig:76` (`char.CharLowerA`) |
| `CharUpperA` | stdcall | Partially implemented | `src/win32/user32/char.zig:80` (`char.CharUpperA`) |
| `CharUpperW` | stdcall | Partially implemented | `src/win32/user32/char.zig:101` (`char.CharUpperW`) |
| `CharLowerW` | stdcall | Partially implemented | `src/win32/user32/char.zig:105` (`char.CharLowerW`) |
| `GetKeyboardLayout` | stdcall | Stub | `src/win32/user32/input.zig:309` (`input.stub_GetKeyboardLayout`) |
| `GetKeyboardType` | stdcall | Fully implemented | `src/win32/user32/input.zig:417` (`input.GetKeyboardType`) |
| `GetKeyboardLayoutList` | stdcall | Fully implemented | `src/win32/user32/input.zig:439` (`input.GetKeyboardLayoutList`) |
| `GetDoubleClickTime` | stdcall | Stub | `src/win32/user32/input.zig:314` (`input.stub_GetDoubleClickTime`) |
| `GetCaretBlinkTime` | stdcall | Stub | `src/win32/user32/input.zig:318` (`input.stub_GetCaretBlinkTime`) |
| `EqualRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2246` (`window.EqualRect`) |
| `InflateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2252` (`window.InflateRect`) |
| `IntersectRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2264` (`window.IntersectRect`) |
| `MessageBoxIndirectA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:69` (`dialog.MessageBoxIndirectA`) |
| `SetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:322` (`input.SetKeyboardState`) |
| `ToAsciiEx` | stdcall | Stub | `src/win32/user32/input.zig:331` (`input.stub_ToAsciiEx`) |
| `FlashWindow` | stdcall | Stub | `src/win32/user32/display.zig:99` (`display.stub_FlashWindow`) |
| `SetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:196` (`class.SetClassLongA`) |
| `GetClassNameA` | stdcall | Partially implemented | `src/win32/user32/class.zig:233` (`class.GetClassNameA`) |
| `GetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:245` (`class.GetClassLongA`) |
| `GetUserObjectSecurity` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `DefDlgProcA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:898` (`dialog.DefDlgProcA`) |
| `MapDialogRect` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:941` (`dialog.stub_MapDialogRect`) |
| `RegisterClipboardFormatA` | stdcall | Partially implemented | `src/win32/user32/class.zig:118` (`class.RegisterClipboardFormatA`) |
| `CreateMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:598` (`menu.CreateMenu`) |
| `CreatePopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:598` (`menu.CreateMenu`) |
| `EnableMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:606` (`menu.EnableMenuItem`) |
| `InsertMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:612` (`menu.stub_InsertMenuA`) |
| `InsertMenuItemA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:662` (`menu.stub_InsertMenuItemA`) |
| `DeleteMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:692` (`menu.stub_DeleteMenu`) |
| `GetMenuItemCount` | stdcall | Partially implemented | `src/win32/user32/menu.zig:716` (`menu.GetMenuItemCount`) |
| `GetMenuState` | stdcall | Partially implemented | `src/win32/user32/menu.zig:731` (`menu.GetMenuState`) |
| `CheckMenuRadioItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:746` (`menu.CheckMenuRadioItem`) |
| `CheckDlgButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:657` (`dialog.stub_CheckDlgButton`) |
| `CheckRadioButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:664` (`dialog.stub_CheckRadioButton`) |
| `IsDlgButtonChecked` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:680` (`dialog.stub_IsDlgButtonChecked`) |
| `GetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:684` (`dialog.GetDlgItemInt`) |
| `SetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:735` (`dialog.SetDlgItemInt`) |
| `CreateDialogParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:722` (`dialog.CreateDialogParamA`) |
| `MessageBoxW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:43` (`dialog.MessageBoxW`) |
| `SetScrollInfo` | stdcall | Fully implemented | `src/win32/user32/scroll.zig:130` (`scroll.SetScrollInfo`) |
| `GetScrollInfo` | stdcall | Fully implemented | `src/win32/user32/scroll.zig:140` (`scroll.GetScrollInfo`) |
| `CopyImage` | stdcall | Partially implemented | `src/win32/user32/window.zig:1833` (`window.stub_CopyImage`) |
| `DrawEdge` | stdcall | Fully implemented | `src/win32/user32/window.zig:1856` (`window.stub_DrawEdge`) |
| `DrawFocusRect` | stdcall | Stub | `src/win32/user32/window.zig:1985` (`window.stub_DrawFocusRect`) |
| `FrameRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2004` (`window.stub_FrameRect`) |
| `EnumWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:2086` (`window.EnumWindows`) |
| `IsChild` | stdcall | Partially implemented | `src/win32/user32/window.zig:2107` (`window.IsChild`) |
| `IsWindowEnabled` | stdcall | Partially implemented | `src/win32/user32/window.zig:2119` (`window.IsWindowEnabled`) |
| `GetIconInfo` | stdcall | Stub | `src/win32/user32/window.zig:2125` (`window.stub_GetIconInfo`) |
| `DestroyIcon` | stdcall | Stub | `src/win32/user32/window.zig:2131` (`window.stub_DestroyIcon`) |
| `DestroyCursor` | stdcall | Stub | `src/win32/user32/window.zig:2138` (`window.stub_DestroyCursor`) |
| `OpenClipboard` | stdcall | Stub | `src/win32/user32/window.zig:2145` (`window.stub_OpenClipboard`) |
| `CloseClipboard` | stdcall | Stub | `src/win32/user32/window.zig:2150` (`window.stub_CloseClipboard`) |
| `EmptyClipboard` | stdcall | Stub | `src/win32/user32/window.zig:2154` (`window.stub_EmptyClipboard`) |
| `GetClipboardData` | stdcall | Stub | `src/win32/user32/window.zig:2158` (`window.stub_GetClipboardData`) |
| `SetClipboardData` | stdcall | Partially implemented | `src/win32/user32/window.zig:2163` (`window.stub_SetClipboardData`) |
| `IsClipboardFormatAvailable` | stdcall | Stub | `src/win32/user32/window.zig:2178` (`window.stub_IsClipboardFormatAvailable`) |
| `GetClipboardOwner` | stdcall | Stub | `src/win32/user32/window.zig:2183` (`window.stub_GetClipboardOwner`) |
| `CreateCaret` | stdcall | Stub | `src/win32/user32/window.zig:2189` (`window.stub_CreateCaret`) |
| `DestroyCaret` | stdcall | Stub | `src/win32/user32/window.zig:2197` (`window.stub_DestroyCaret`) |
| `SetCaretPos` | stdcall | Stub | `src/win32/user32/window.zig:2201` (`window.stub_SetCaretPos`) |
| `ShowCaret` | stdcall | Stub | `src/win32/user32/window.zig:2207` (`window.stub_ShowCaret`) |
| `HideCaret` | stdcall | Stub | `src/win32/user32/window.zig:2212` (`window.stub_HideCaret`) |
| `ValidateRect` | stdcall | Stub | `src/win32/user32/window.zig:2624` (`window.stub_ValidateRect`) |
| `UnregisterClassA` | stdcall | Partially implemented | `src/win32/user32/class.zig:144` (`class.UnregisterClassA`) |
| `IsWindowVisible` | stdcall | Partially implemented | `src/win32/user32/window.zig:2631` (`window.IsWindowVisible`) |
| `CallNextHookEx` | stdcall | Partially implemented | `src/win32/user32/hook.zig:79` (`hook.CallNextHookEx`) |
| `MapVirtualKeyA` | stdcall | Partially implemented | `src/win32/user32/input.zig:337` (`input.MapVirtualKey`) |
| `RegisterClassExA` | stdcall | Partially implemented | `src/win32/user32/class.zig:49` (`class.RegisterClassExA`) |
| `BringWindowToTop` | stdcall | Stub | `src/win32/user32/window.zig:2642` (`window.stub_BringWindowToTop`) |
| `VkKeyScanA` | stdcall | Partially implemented | `src/win32/user32/input.zig:351` (`input.VkKeyScanA`) |
| `SetCursorPos` | stdcall | Stub | `src/win32/user32/input.zig:368` (`input.stub_SetCursorPos`) |
| `SetWindowsHookExA` | stdcall | Partially implemented | `src/win32/user32/hook.zig:36` (`hook.SetWindowsHookEx`) |
| `UnhookWindowsHookEx` | stdcall | Partially implemented | `src/win32/user32/hook.zig:65` (`hook.UnhookWindowsHookEx`) |
| `GetWindowThreadProcessId` | stdcall | Partially implemented | `src/win32/user32/window.zig:2683` (`window.GetWindowThreadProcessId`) |
| `GetWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:2651` (`window.GetWindow`) |
| `GetTopWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:2678` (`window.GetTopWindow`) |
| `LoadAcceleratorsA` | stdcall | Partially implemented | `src/win32/user32/accelerator.zig:62` (`accelerator.LoadAcceleratorsA`) |
| `LoadImageA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:295` (`resource.stub_LoadImageA`) |
| `RegisterClassExW` | stdcall | Partially implemented | `src/win32/user32/class.zig:53` (`class.RegisterClassExW`) |
| `CreateWindowExW` | stdcall | Partially implemented | `src/win32/user32/window.zig:637` (`window.CreateWindowExW`) |
| `DefWindowProcW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1006` (`window.DefWindowProcW`) |
| `GetMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:385` (`message.GetMessageA`) |
| `PeekMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:57` (`message.PeekMessageA`) |
| `DispatchMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:242` (`message.DispatchMessageA`) |
| `SendMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:448` (`message.SendMessageW`) |
| `PostMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:430` (`message.PostMessageA`) |
| `TranslateAcceleratorW` | stdcall | Partially implemented | `src/win32/user32/accelerator.zig:88` (`accelerator.TranslateAccelerator`) |
| `LoadAcceleratorsW` | stdcall | Partially implemented | `src/win32/user32/accelerator.zig:66` (`accelerator.LoadAcceleratorsW`) |
| `LoadStringW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:274` (`resource.LoadStringW`) |
| `LoadCursorW` | stdcall | Stub | `src/win32/user32/resource.zig:34` (`resource.stub_LoadCursorA`) |
| `LoadIconW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:18` (`resource.LoadIconW`) |
| `LoadImageW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:300` (`resource.stub_LoadImageW`) |
| `GetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1083` (`window.stub_GetWindowLongA`) |
| `SetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1117` (`window.stub_SetWindowLongA`) |
| `SetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:675` (`window.stub_SetWindowTextW`) |
| `GetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:2450` (`window.GetWindowTextW`) |
| `DialogBoxParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:97` (`dialog.DialogBoxParamW`) |
| `CreateDialogParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:726` (`dialog.CreateDialogParamW`) |
| `SetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:618` (`dialog.SetDlgItemTextW`) |
| `GetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:626` (`dialog.GetDlgItemTextW`) |
| `SendDlgItemMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:635` (`dialog.SendDlgItemMessageW`) |
| `IsDialogMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:870` (`dialog.IsDialogMessageA`) |
| `SetScrollPos` | stdcall | Fully implemented | `src/win32/user32/scroll.zig:158` (`scroll.SetScrollPos`) |
| `WinHelpW` | stdcall | Stub | `src/win32/user32/dialog.zig:1110` (`dialog.stub_WinHelpA`) |
| `GetDlgCtrlID` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:640` (`dialog.GetDlgCtrlID`) |
| `ChildWindowFromPoint` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `CharNextW` | stdcall | Partially implemented | `src/win32/user32/char.zig:109` (`char.CharNextW`) |
| `DrawTextExW` | stdcall | Partially implemented | `src/win32/user32/format.zig:71` (`format.DrawTextExW`) |
| `DrawTextExA` | stdcall | Partially implemented | `src/win32/user32/format.zig:65` (`format.DrawTextExA`) |
| `wsprintfW` | variadic (cdecl) | Partially implemented | `src/win32/user32/format.zig:12` (`format.wsprintfW`) |
| `RegisterWindowMessageW` | stdcall | Partially implemented | `src/win32/user32/class.zig:113` (`class.RegisterWindowMessageW`) |
| `CopyRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2219` (`window.stub_CopyRect`) |
| `PtInRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2224` (`window.stub_PtInRect`) |
| `OffsetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2230` (`window.stub_OffsetRect`) |
| `SetRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:2235` (`window.stub_SetRectEmpty`) |
| `IsRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:2240` (`window.stub_IsRectEmpty`) |
| `UnionRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2273` (`window.stub_UnionRect`) |
| `SubtractRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2283` (`window.stub_SubtractRect`) |
| `FindWindowW` | stdcall | Stub | `src/win32/user32/window.zig:2335` (`window.stub_FindWindowW`) |
| `FindWindowExW` | stdcall | Stub | `src/win32/user32/window.zig:2342` (`window.stub_FindWindowExW`) |
| `GetClassInfoW` | stdcall | Partially implemented | `src/win32/user32/class.zig:326` (`class.GetClassInfoW`) |
| `GetClassInfoExW` | stdcall | Partially implemented | `src/win32/user32/class.zig:334` (`class.GetClassInfoExW`) |
| `SystemParametersInfoW` | stdcall | Partially implemented | `src/win32/user32/window.zig:168` (`window.SystemParametersInfoW`) |
| `GetUpdateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:2350` (`window.stub_GetUpdateRect`) |
| `GetWindowDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:2360` (`window.stub_GetWindowDC`) |
| `LoadMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:173` (`menu.LoadMenuW`) |
| `RegisterClassW` | stdcall | Partially implemented | `src/win32/user32/class.zig:45` (`class.RegisterClassW`) |
| `LoadBitmapW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:466` (`resource.LoadBitmapW`) |
| `RegisterClipboardFormatW` | stdcall | Partially implemented | `src/win32/user32/class.zig:125` (`class.RegisterClipboardFormatW`) |
| `RemoveMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:697` (`menu.RemoveMenu`) |
| `AppendMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:354` (`menu.AppendMenuW`) |
| `TrackPopupMenuEx` | stdcall | Partially implemented | `src/win32/user32/menu.zig:436` (`menu.TrackPopupMenuEx`) |
| `CountClipboardFormats` | stdcall | Stub | `src/win32/user32.zig:515` (`stub_ret0_0`) |
| `GetMessagePos` | stdcall | Partially implemented | `src/win32/user32/input.zig:45` (`input.GetMessagePos`) |
| `DrawIcon` | stdcall | Fully implemented | `src/win32/user32/icon.zig:106` (`icon.DrawIcon`) |
| `OpenDesktopW` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `CloseDesktop` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `GetThreadDesktop` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `GetProcessWindowStation` | stdcall | Stub | `src/win32/user32.zig:515` (`stub_ret0_0`) |
| `SetThreadDesktop` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `OpenWindowStationW` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `SetProcessWindowStation` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `GetUserObjectInformationW` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `GrayStringA` | stdcall | Partially implemented | `src/win32/user32/format.zig:254` (`format.GrayStringA`) |
| `GrayStringW` | stdcall | Partially implemented | `src/win32/user32/format.zig:260` (`format.GrayStringW`) |
| `TabbedTextOutW` | stdcall | Stub | `src/win32/user32.zig:531` (`stub_ret0_8`) |
| `GetWindowTextLengthW` | stdcall | Partially implemented | `src/win32/user32/window.zig:2455` (`window.GetWindowTextLengthW`) |
| `IsMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:214` (`menu.IsMenu`) |
| `GetClassNameW` | stdcall | Partially implemented | `src/win32/user32/class.zig:237` (`class.GetClassNameW`) |
| `CharToOemBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:769` (`stub_CharToOemBuffA`) |
| `CallWindowProcW` | stdcall | Partially implemented | `src/win32/user32.zig:740` (`stub_CallWindowProcW`) |
| `GetMonitorInfoW` | stdcall | Partially implemented | `src/win32/user32.zig:711` (`GetMonitorInfo`) |
| `SendMessageTimeoutA` | stdcall | Partially implemented | `src/win32/user32/message.zig:3106` (`message.SendMessageTimeoutA`) |
| `SendMessageTimeoutW` | stdcall | Partially implemented | `src/win32/user32/message.zig:3111` (`message.SendMessageTimeoutW`) |
| `DdeUninitialize` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `DdeFreeStringHandle` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `TranslateAcceleratorA` | stdcall | Partially implemented | `src/win32/user32/accelerator.zig:88` (`accelerator.TranslateAccelerator`) |
| `TranslateMDISysAccel` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `SetClipboardViewer` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `DdeGetLastError` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `DdeCreateStringHandleA` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `DdeInitializeA` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `ShowScrollBar` | stdcall | Fully implemented | `src/win32/user32/scroll.zig:186` (`scroll.ShowScrollBar`) |
| `DefMDIChildProcA` | stdcall | Partially implemented | `src/win32/user32.zig:759` (`stub_DefMDIChildProcA`) |
| `DefFrameProcA` | stdcall | Partially implemented | `src/win32/user32.zig:753` (`stub_DefFrameProcA`) |
| `DdeFreeDataHandle` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `DdeUnaccessData` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `DdeAccessData` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `DdeKeepStringHandle` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `GetMenuStringA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:766` (`menu.GetMenuStringA`) |
| `ChangeClipboardChain` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `DdeDisconnect` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `DdeSetUserHandle` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `DdeConnect` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `DdeClientTransaction` | stdcall | Stub | `src/win32/user32.zig:531` (`stub_ret0_8`) |
| `DdeGetData` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `SetScrollRange` | stdcall | Fully implemented | `src/win32/user32/scroll.zig:170` (`scroll.SetScrollRange`) |
| `EnumClipboardFormats` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `ScrollWindow` | stdcall | Partially implemented | `src/win32/user32/scroll.zig:219` (`scroll.ScrollWindow`) |
| `ScrollWindowEx` | stdcall | Partially implemented | `src/win32/user32/scroll.zig:226` (`scroll.ScrollWindowEx`) |
| `GetClipboardFormatNameA` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `GetScrollPos` | stdcall | Fully implemented | `src/win32/user32/scroll.zig:165` (`scroll.GetScrollPos`) |
| `GetScrollRange` | stdcall | Fully implemented | `src/win32/user32/scroll.zig:178` (`scroll.GetScrollRange`) |
| `LoadBitmapA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:455` (`resource.LoadBitmapA`) |
| `DdeQueryConvInfo` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `GetClipboardFormatNameW` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `SetProcessDefaultLayout` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `GetProcessDefaultLayout` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `RegisterHotKey` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `UnregisterHotKey` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `OpenInputDesktop` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `WindowFromPoint` | stdcall | Partially implemented | `src/win32/user32/window.zig:2864` (`window.WindowFromPoint`) |
| `GetCaretPos` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `SetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:196` (`class.SetClassLongA`) |
| `EnableScrollBar` | stdcall | Partially implemented | `src/win32/user32/scroll.zig:197` (`scroll.EnableScrollBar`) |
| `wvsprintfW` | stdcall | Partially implemented | `src/win32/user32/format.zig:40` (`format.wvsprintfW`) |
| `RegisterDeviceNotificationW` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `SetPropW` | stdcall | Partially implemented | `src/win32/user32/window.zig:2752` (`window.SetPropW`) |
| `RemovePropW` | stdcall | Partially implemented | `src/win32/user32/window.zig:2768` (`window.RemovePropW`) |
| `MonitorFromPoint` | stdcall | Partially implemented | `src/win32/user32.zig:694` (`stub_MonitorFromPoint`) |
| `CreateDialogIndirectParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:731` (`dialog.CreateDialogIndirectParam`) |
| `CreateDialogIndirectParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:731` (`dialog.CreateDialogIndirectParam`) |
| `UnhookWindowsHook` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `SetWindowsHookW` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `DefDlgProcW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:902` (`dialog.DefDlgProcW`) |
| `GetPropW` | stdcall | Partially implemented | `src/win32/user32/window.zig:2760` (`window.GetPropW`) |
| `UnregisterDeviceNotification` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `InvertRect` | stdcall | Fully implemented | `src/win32/user32/window.zig:1618` (`window.InvertRect`) |
| `PostThreadMessageW` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `CharLowerBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:155` (`char.CharLowerBuffW`) |
| `GetGuiResources` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `SetMenuDefaultItem` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `EnumWindowStationsW` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `GetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:245` (`class.GetClassLongA`) |
| `IsHungAppWindow` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `EnumDesktopsW` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `CloseWindowStation` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `InternalGetWindowText` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `EndTask` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `ShowWindowAsync` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `CascadeWindows` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `TileWindows` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `SwitchToThisWindow` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `GetLastActivePopup` | stdcall | Partially implemented | `src/win32/user32.zig:781` (`stub_GetLastActivePopup`) |
| `OpenIcon` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `GetShellWindow` | stdcall | Stub | `src/win32/user32.zig:515` (`stub_ret0_0`) |
| `BeginDeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:788` (`stub_BeginDeferWindowPos`) |
| `DeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:796` (`stub_DeferWindowPos`) |
| `EndDeferWindowPos` | stdcall | Stub | `src/win32/user32.zig:800` (`stub_EndDeferWindowPos`) |
| `GetMenuItemInfoW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:779` (`menu.GetMenuItemInfoW`) |
| `GetDialogBaseUnits` | stdcall | Partially implemented | `src/win32/user32.zig:732` (`stub_GetDialogBaseUnits`) |
| `MonitorFromRect` | stdcall | Partially implemented | `src/win32/user32.zig:702` (`stub_MonitorFromRect`) |
| `GetUpdateRgn` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `GetDCEx` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `AllowSetForegroundWindow` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `GetMenuItemRect` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `MonitorFromWindow` | stdcall | Partially implemented | `src/win32/user32.zig:687` (`stub_MonitorFromWindow`) |
| `OemToCharBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:769` (`stub_CharToOemBuffA`) |
| `SetWindowsHookExW` | stdcall | Partially implemented | `src/win32/user32/hook.zig:36` (`hook.SetWindowsHookEx`) |
| `GetNextDlgTabItem` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:645` (`dialog.GetNextDlgTabItem`) |
| `CharPrevW` | stdcall | Partially implemented | `src/win32/user32/char.zig:31` (`char.CharPrevW`) |
| `CharUpperBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:161` (`char.CharUpperBuffW`) |
| `CreateIconIndirect` | stdcall | Partially implemented | `src/win32/user32.zig:518` (`stub_create_icon_1`) |
| `DialogBoxIndirectParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:102` (`dialog.DialogBoxIndirectParam`) |
| `DialogBoxIndirectParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:102` (`dialog.DialogBoxIndirectParam`) |
| `DrawAnimatedRects` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `GetMenuStringW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:770` (`menu.GetMenuStringW`) |
| `InsertMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:618` (`menu.stub_InsertMenuW`) |
| `IsCharAlphaNumericA` | stdcall | Partially implemented | `src/win32/user32.zig:900` (`stub_IsCharAlphaNumericA`) |
| `IsCharAlphaNumericW` | stdcall | Partially implemented | `src/win32/user32.zig:903` (`stub_IsCharAlphaNumericW`) |
| `IsCharLowerA` | stdcall | Partially implemented | `src/win32/user32.zig:912` (`stub_IsCharLowerA`) |
| `IsCharLowerW` | stdcall | Partially implemented | `src/win32/user32.zig:915` (`stub_IsCharLowerW`) |
| `IsCharUpperA` | stdcall | Partially implemented | `src/win32/user32.zig:918` (`stub_IsCharUpperA`) |
| `IsCharUpperW` | stdcall | Partially implemented | `src/win32/user32.zig:921` (`stub_IsCharUpperW`) |
| `IsWindowUnicode` | stdcall | Stub | `src/win32/user32/window.zig:2870` (`window.IsWindowUnicode`) |
| `MessageBoxExA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:49` (`dialog.MessageBoxExA`) |
| `MessageBoxExW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:54` (`dialog.MessageBoxExW`) |
| `MessageBoxIndirectW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:73` (`dialog.MessageBoxIndirectW`) |
| `ShowOwnedPopups` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `UnregisterClassW` | stdcall | Partially implemented | `src/win32/user32/class.zig:149` (`class.UnregisterClassW`) |
| `GetClassInfoA` | stdcall | Partially implemented | `src/win32/user32/class.zig:322` (`class.GetClassInfoA`) |
| `CallWindowProcA` | stdcall | Partially implemented | `src/win32/user32.zig:736` (`stub_CallWindowProcA`) |
| `WaitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:3124` (`message.WaitMessage`) |
| `WaitForInputIdle` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `SetWindowRgn` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `SetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2748` (`window.SetPropA`) |
| `RemovePropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2764` (`window.RemovePropA`) |
| `GetWindowRgn` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `GetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:2756` (`window.GetPropA`) |
| `GetKeyNameTextA` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `GetCursor` | stdcall | Stub | `src/win32/user32.zig:515` (`stub_ret0_0`) |
| `EnumThreadWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:2096` (`window.EnumThreadWindows`) |
| `CreateIcon` | stdcall | Partially implemented | `src/win32/user32.zig:522` (`stub_create_icon_7`) |
| `wvsprintfA` | stdcall | Partially implemented | `src/win32/user32/format.zig:35` (`format.wvsprintfA`) |
| `mouse_event` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `keybd_event` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `ToUnicode` | stdcall | Stub | `src/win32/user32.zig:529` (`stub_ret0_6`) |
| `ToAscii` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `TabbedTextOutA` | stdcall | Stub | `src/win32/user32.zig:531` (`stub_ret0_8`) |
| `SetParent` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `SetMenuItemInfoW` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `SetMenuItemInfoA` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `SetMenuItemBitmaps` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `OpenDesktopA` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `ModifyMenuW` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `ModifyMenuA` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `MapVirtualKeyW` | stdcall | Partially implemented | `src/win32/user32/input.zig:337` (`input.MapVirtualKey`) |
| `LookupIconIdFromDirectoryEx` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `LockWindowUpdate` | stdcall | Stub | `src/win32/user32.zig:516` (`stub_ret0_1`) |
| `LoadKeyboardLayoutA` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `IsCharAlphaA` | stdcall | Partially implemented | `src/win32/user32.zig:906` (`stub_IsCharAlphaA`) |
| `IsCharAlphaW` | stdcall | Partially implemented | `src/win32/user32.zig:909` (`stub_IsCharAlphaW`) |
| `InsertMenuItemW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:666` (`menu.InsertMenuItemW`) |
| `GetTabbedTextExtentW` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `GetTabbedTextExtentA` | stdcall | Stub | `src/win32/user32.zig:528` (`stub_ret0_5`) |
| `GetMenuItemInfoA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:775` (`menu.GetMenuItemInfoA`) |
| `GetMenuItemID` | stdcall | Partially implemented | `src/win32/user32/menu.zig:724` (`menu.GetMenuItemID`) |
| `FindWindowExA` | stdcall | Stub | `src/win32/user32.zig:527` (`stub_ret0_4`) |
| `EnumDesktopWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:2090` (`window.EnumDesktopWindows`) |
| `EnumChildWindows` | stdcall | Partially implemented | `src/win32/user32/window.zig:2102` (`window.EnumChildWindows`) |
| `DrawIconEx` | stdcall | Partially implemented | `src/win32/user32/icon.zig:111` (`icon.DrawIconEx`) |
| `DrawFrameControl` | stdcall | Partially implemented | `src/win32/user32/window.zig:1965` (`window.DrawFrameControl`) |
| `CreateIconFromResourceEx` | stdcall | Partially implemented | `src/win32/user32.zig:522` (`stub_create_icon_7`) |
| `CreateAcceleratorTableA` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
| `CharPrevExA` | stdcall | Partially implemented | `src/win32/user32/char.zig:26` (`char.CharPrevExA`) |
| `CharNextExA` | stdcall | Partially implemented | `src/win32/user32/char.zig:21` (`char.CharNextExA`) |
| `AttachThreadInput` | stdcall | Stub | `src/win32/user32.zig:526` (`stub_ret0_3`) |
| `CharLowerBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:123` (`char.CharLowerBuffA`) |
| `CharUpperBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:129` (`char.CharUpperBuffA`) |
| `ActivateKeyboardLayout` | stdcall | Stub | `src/win32/user32.zig:525` (`stub_ret0_2`) |
