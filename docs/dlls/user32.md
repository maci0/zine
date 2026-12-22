# `user32.dll` API Coverage

- **Registration module:** `src/win32/user32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/user32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 406 (Full: 2, Partial: 346, Stub / No-op: 58, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `CharNextA` | stdcall | Partially implemented | `src/win32/user32/char.zig:7` (`char.CharNextA`) |
| `CharPrevA` | stdcall | Partially implemented | `src/win32/user32/char.zig:12` (`char.CharPrevA`) |
| `CharToOemA` | stdcall | Partially implemented | `src/win32/user32/char.zig:37` (`char.CharToOemA`) |
| `OemToCharA` | stdcall | Partially implemented | `src/win32/user32/char.zig:49` (`char.OemToCharA`) |
| `wsprintfA` | variadic (cdecl) | Partially implemented | `src/win32/user32.zig:44` (`format.wsprintfA`) |
| `ChangeDisplaySettingsA` | stdcall | Stub | `src/win32/user32/display.zig:6` (`display.stub_ChangeDisplaySettingsA`) |
| `EnumDisplaySettingsA` | stdcall | Partially implemented | `src/win32/user32/display.zig:12` (`display.EnumDisplaySettingsA`) |
| `ShowCursor` | stdcall | Partially implemented | `src/win32/user32/display.zig:32` (`display.ShowCursor`) |
| `SetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:131` (`window.SetRect`) |
| `AdjustWindowRectEx` | stdcall | Partially implemented | `src/win32/user32/window.zig:140` (`window.AdjustWindowRectEx`) |
| `AdjustWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:150` (`window.AdjustWindowRect`) |
| `SystemParametersInfoA` | stdcall | Partially implemented | `src/win32/user32/window.zig:154` (`window.SystemParametersInfoA`) |
| `GetSystemMetrics` | stdcall | Partially implemented | `src/win32/user32/window.zig:179` (`window.GetSystemMetrics`) |
| `SetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:594` (`window.stub_SetWindowTextA`) |
| `RegisterClassA` | stdcall | Partially implemented | `src/win32/user32/window.zig:241` (`window.RegisterClassA`) |
| `CreateWindowExA` | stdcall | Partially implemented | `src/win32/user32/window.zig:521` (`window.CreateWindowExA`) |
| `ShowWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:833` (`window.stub_ShowWindow`) |
| `DestroyWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:851` (`window.stub_DestroyWindow`) |
| `EnableWindow` | stdcall | Stub | `src/win32/user32/window.zig:899` (`window.stub_EnableWindow`) |
| `IsWindow` | stdcall | Stub | `src/win32/user32/window.zig:905` (`window.stub_IsWindow`) |
| `GetClientRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:630` (`window.stub_GetClientRect`) |
| `GetWindowRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:640` (`window.stub_GetWindowRect`) |
| `DefWindowProcA` | stdcall | Partially implemented | `src/win32/user32/window.zig:650` (`window.stub_DefWindowProcA`) |
| `GetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:707` (`window.stub_GetWindowLongA`) |
| `SetWindowLongA` | stdcall | Partially implemented | `src/win32/user32/window.zig:740` (`window.stub_SetWindowLongA`) |
| `SetWindowPos` | stdcall | Partially implemented | `src/win32/user32/window.zig:791` (`window.stub_SetWindowPos`) |
| `MoveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:828` (`window.stub_MoveWindow`) |
| `ClientToScreen` | stdcall | Partially implemented | `src/win32/user32/window.zig:978` (`window.stub_ClientToScreen`) |
| `ScreenToClient` | stdcall | Partially implemented | `src/win32/user32/window.zig:989` (`window.stub_ScreenToClient`) |
| `GetForegroundWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:910` (`window.stub_GetForegroundWindow`) |
| `SetForegroundWindow` | stdcall | Stub | `src/win32/user32/window.zig:914` (`window.stub_SetForegroundWindow`) |
| `GetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:919` (`window.stub_GetActiveWindow`) |
| `GetDesktopWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:923` (`window.stub_GetDesktopWindow`) |
| `SetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:927` (`window.stub_SetFocus`) |
| `GetFocus` | stdcall | Partially implemented | `src/win32/user32/window.zig:934` (`window.stub_GetFocus`) |
| `IsIconic` | stdcall | Stub | `src/win32/user32/window.zig:939` (`window.stub_IsIconic`) |
| `UpdateWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:944` (`window.stub_UpdateWindow`) |
| `RedrawWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:958` (`window.stub_RedrawWindow`) |
| `InvalidateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:970` (`window.stub_InvalidateRect`) |
| `MapWindowPoints` | stdcall | Stub | `src/win32/user32/window.zig:1000` (`window.stub_MapWindowPoints`) |
| `FillRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1008` (`window.stub_FillRect`) |
| `GetDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:1065` (`window.stub_GetDC`) |
| `ReleaseDC` | stdcall | Stub | `src/win32/user32/window.zig:1071` (`window.stub_ReleaseDC`) |
| `BeginPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1077` (`window.stub_BeginPaint`) |
| `EndPaint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1115` (`window.stub_EndPaint`) |
| `PeekMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:13` (`message.PeekMessageA`) |
| `GetMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:325` (`message.GetMessageA`) |
| `TranslateMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:204` (`message.TranslateMessage`) |
| `DispatchMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:255` (`message.DispatchMessageA`) |
| `PostMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:375` (`message.PostMessageA`) |
| `PostQuitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:393` (`message.PostQuitMessage`) |
| `SendMessageA` | stdcall | Partially implemented | `src/win32/user32/message.zig:409` (`message.SendMessageA`) |
| `MessageBoxA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:23` (`dialog.MessageBoxA`) |
| `DialogBoxParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:36` (`dialog.DialogBoxParamA`) |
| `EndDialog` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:209` (`dialog.EndDialog`) |
| `GetDlgItem` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:220` (`dialog.GetDlgItem`) |
| `SetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:282` (`dialog.SetDlgItemTextA`) |
| `GetDlgItemTextA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:307` (`dialog.GetDlgItemTextA`) |
| `SendDlgItemMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:339` (`dialog.stub_SendDlgItemMessageA`) |
| `LoadIconA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:11` (`resource.LoadIconA`) |
| `LoadCursorA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:37` (`resource.stub_LoadCursorA`) |
| `LoadStringA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:254` (`resource.LoadStringA`) |
| `LoadMenuA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:354` (`resource.stub_LoadMenuA`) |
| `GetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:14` (`menu.stub_GetMenu`) |
| `DrawMenuBar` | stdcall | Stub | `src/win32/user32/menu.zig:20` (`menu.stub_DrawMenuBar`) |
| `SetMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:26` (`menu.SetMenu`) |
| `DestroyMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:33` (`menu.stub_DestroyMenu`) |
| `GetSubMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:41` (`menu.stub_GetSubMenu`) |
| `TrackPopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:47` (`menu.stub_TrackPopupMenu`) |
| `AppendMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:187` (`menu.stub_AppendMenuA`) |
| `CheckMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:372` (`menu.CheckMenuItem`) |
| `GetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:6` (`input.GetKeyboardState`) |
| `GetKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:15` (`input.GetKeyState`) |
| `GetAsyncKeyState` | stdcall | Partially implemented | `src/win32/user32/input.zig:15` (`input.GetKeyState`) |
| `SetCursor` | stdcall | Partially implemented | `src/win32/user32/input.zig:24` (`input.stub_SetCursor`) |
| `GetCursorPos` | stdcall | Partially implemented | `src/win32/user32/input.zig:29` (`input.GetCursorPos`) |
| `GetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:45` (`input.GetCapture`) |
| `SetCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:49` (`input.SetCapture`) |
| `ReleaseCapture` | stdcall | Partially implemented | `src/win32/user32/input.zig:55` (`input.ReleaseCapture`) |
| `SetTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:199` (`input.SetTimer`) |
| `KillTimer` | stdcall | Partially implemented | `src/win32/user32/input.zig:254` (`input.KillTimer`) |
| `GetQueueStatus` | stdcall | Stub | `src/win32/user32/input.zig:283` (`input.stub_GetQueueStatus`) |
| `MessageBeep` | stdcall | Stub | `src/win32/user32/input.zig:290` (`input.stub_MessageBeep`) |
| `SetActiveWindow` | stdcall | Partially implemented | `src/win32/user32/window.zig:1584` (`window.stub_SetActiveWindow`) |
| `GetSysColor` | stdcall | Partially implemented | `src/win32/user32/display.zig:42` (`display.GetSysColor`) |
| `GetSysColorBrush` | stdcall | Partially implemented | `src/win32/user32/display.zig:79` (`display.GetSysColorBrush`) |
| `GetParent` | stdcall | Stub | `src/win32/user32/window.zig:1589` (`window.stub_GetParent`) |
| `FindWindowA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1594` (`window.stub_FindWindowA`) |
| `GetWindowTextA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1629` (`window.stub_GetWindowTextA`) |
| `GetWindowTextLengthA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1651` (`window.stub_GetWindowTextLengthA`) |
| `IsZoomed` | stdcall | Stub | `src/win32/user32/window.zig:1752` (`window.stub_IsZoomed`) |
| `RegisterWindowMessageA` | stdcall | Partially implemented | `src/win32/user32/class.zig:174` (`class.RegisterWindowMessageA`) |
| `GetSystemMenu` | stdcall | Partially implemented | `src/win32/user32/window.zig:1757` (`window.stub_GetSystemMenu`) |
| `GetMessageTime` | stdcall | Partially implemented | `src/win32/user32/message.zig:2245` (`message.GetMessageTime`) |
| `IsDialogMessageA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:610` (`dialog.IsDialogMessageA`) |
| `MsgWaitForMultipleObjects` | stdcall | Partially implemented | `src/win32/user32/message.zig:2252` (`message.stub_MsgWaitForMultipleObjects`) |
| `GetWindowPlacement` | stdcall | Partially implemented | `src/win32/user32/window.zig:1764` (`window.GetWindowPlacement`) |
| `SetWindowPlacement` | stdcall | Stub | `src/win32/user32/window.zig:1773` (`window.stub_SetWindowPlacement`) |
| `WinHelpA` | stdcall | Stub | `src/win32/user32/dialog.zig:735` (`dialog.stub_WinHelpA`) |
| `DrawTextA` | stdcall | Partially implemented | `src/win32/user32/format.zig:49` (`format.DrawTextA`) |
| `DrawTextW` | stdcall | Partially implemented | `src/win32/user32/format.zig:99` (`format.DrawTextW`) |
| `CharLowerA` | stdcall | Partially implemented | `src/win32/user32/char.zig:53` (`char.CharLowerA`) |
| `CharUpperA` | stdcall | Partially implemented | `src/win32/user32/char.zig:63` (`char.CharUpperA`) |
| `CharUpperW` | stdcall | Partially implemented | `src/win32/user32/char.zig:73` (`char.CharUpperW`) |
| `CharLowerW` | stdcall | Partially implemented | `src/win32/user32/char.zig:86` (`char.CharLowerW`) |
| `GetKeyboardLayout` | stdcall | Partially implemented | `src/win32/user32/input.zig:295` (`input.stub_GetKeyboardLayout`) |
| `GetKeyboardType` | stdcall | Fully implemented | `src/win32/user32/input.zig:386` (`input.GetKeyboardType`) |
| `GetKeyboardLayoutList` | stdcall | Fully implemented | `src/win32/user32/input.zig:408` (`input.GetKeyboardLayoutList`) |
| `GetDoubleClickTime` | stdcall | Stub | `src/win32/user32/input.zig:300` (`input.stub_GetDoubleClickTime`) |
| `GetCaretBlinkTime` | stdcall | Stub | `src/win32/user32/input.zig:304` (`input.stub_GetCaretBlinkTime`) |
| `EqualRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1449` (`window.EqualRect`) |
| `InflateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1455` (`window.InflateRect`) |
| `IntersectRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1463` (`window.IntersectRect`) |
| `MessageBoxIndirectA` | stdcall | Stub | `src/win32/user32/dialog.zig:730` (`dialog.stub_MessageBoxIndirectA`) |
| `SetKeyboardState` | stdcall | Partially implemented | `src/win32/user32/input.zig:308` (`input.SetKeyboardState`) |
| `ToAsciiEx` | stdcall | Stub | `src/win32/user32/input.zig:317` (`input.stub_ToAsciiEx`) |
| `FlashWindow` | stdcall | Stub | `src/win32/user32/display.zig:84` (`display.stub_FlashWindow`) |
| `SetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:296` (`class.SetClassLongA`) |
| `GetClassNameA` | stdcall | Partially implemented | `src/win32/user32/class.zig:327` (`class.GetClassNameA`) |
| `GetClassLongA` | stdcall | Partially implemented | `src/win32/user32/class.zig:353` (`class.GetClassLongA`) |
| `GetUserObjectSecurity` | stdcall | Partially implemented | `src/win32/user32.zig:176` (`stub_ret0_5`) |
| `DefDlgProcA` | stdcall | Stub | `src/win32/user32/dialog.zig:661` (`dialog.stub_DefDlgProcA`) |
| `MapDialogRect` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:678` (`dialog.stub_MapDialogRect`) |
| `RegisterClipboardFormatA` | stdcall | Partially implemented | `src/win32/user32/class.zig:186` (`class.RegisterClipboardFormatA`) |
| `CreateMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:431` (`menu.CreateMenu`) |
| `CreatePopupMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:439` (`menu.CreatePopupMenu`) |
| `EnableMenuItem` | stdcall | Partially implemented | `src/win32/user32/menu.zig:447` (`menu.EnableMenuItem`) |
| `InsertMenuA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:463` (`menu.stub_InsertMenuA`) |
| `InsertMenuItemA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:508` (`menu.stub_InsertMenuItemA`) |
| `DeleteMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:552` (`menu.stub_DeleteMenu`) |
| `GetMenuItemCount` | stdcall | Partially implemented | `src/win32/user32/menu.zig:596` (`menu.stub_GetMenuItemCount`) |
| `GetMenuState` | stdcall | Partially implemented | `src/win32/user32/menu.zig:603` (`menu.GetMenuState`) |
| `CheckMenuRadioItem` | stdcall | Stub | `src/win32/user32/menu.zig:615` (`menu.stub_CheckMenuRadioItem`) |
| `CheckDlgButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:353` (`dialog.stub_CheckDlgButton`) |
| `CheckRadioButton` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:361` (`dialog.stub_CheckRadioButton`) |
| `IsDlgButtonChecked` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:378` (`dialog.stub_IsDlgButtonChecked`) |
| `GetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:383` (`dialog.GetDlgItemInt`) |
| `SetDlgItemInt` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:486` (`dialog.SetDlgItemInt`) |
| `CreateDialogParamA` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:423` (`dialog.CreateDialogParamA`) |
| `MessageBoxW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:504` (`dialog.MessageBoxW`) |
| `SetScrollInfo` | stdcall | Stub | `src/win32/user32/window.zig:1126` (`window.stub_SetScrollInfo`) |
| `GetScrollInfo` | stdcall | Stub | `src/win32/user32/window.zig:1134` (`window.stub_GetScrollInfo`) |
| `CopyImage` | stdcall | Partially implemented | `src/win32/user32/window.zig:1143` (`window.stub_CopyImage`) |
| `DrawEdge` | stdcall | Partially implemented | `src/win32/user32/window.zig:1151` (`window.stub_DrawEdge`) |
| `DrawFocusRect` | stdcall | Stub | `src/win32/user32/window.zig:1262` (`window.stub_DrawFocusRect`) |
| `FrameRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1268` (`window.stub_FrameRect`) |
| `EnumWindows` | stdcall | Stub | `src/win32/user32/window.zig:1303` (`window.stub_EnumWindows`) |
| `IsChild` | stdcall | Stub | `src/win32/user32/window.zig:1309` (`window.stub_IsChild`) |
| `IsWindowEnabled` | stdcall | Stub | `src/win32/user32/window.zig:1315` (`window.stub_IsWindowEnabled`) |
| `GetIconInfo` | stdcall | Stub | `src/win32/user32/window.zig:1322` (`window.stub_GetIconInfo`) |
| `DestroyIcon` | stdcall | Stub | `src/win32/user32/window.zig:1328` (`window.stub_DestroyIcon`) |
| `DestroyCursor` | stdcall | Stub | `src/win32/user32/window.zig:1335` (`window.stub_DestroyCursor`) |
| `OpenClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1342` (`window.stub_OpenClipboard`) |
| `CloseClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1347` (`window.stub_CloseClipboard`) |
| `EmptyClipboard` | stdcall | Stub | `src/win32/user32/window.zig:1351` (`window.stub_EmptyClipboard`) |
| `GetClipboardData` | stdcall | Stub | `src/win32/user32/window.zig:1355` (`window.stub_GetClipboardData`) |
| `SetClipboardData` | stdcall | Partially implemented | `src/win32/user32/window.zig:1360` (`window.stub_SetClipboardData`) |
| `IsClipboardFormatAvailable` | stdcall | Stub | `src/win32/user32/window.zig:1375` (`window.stub_IsClipboardFormatAvailable`) |
| `GetClipboardOwner` | stdcall | Stub | `src/win32/user32/window.zig:1380` (`window.stub_GetClipboardOwner`) |
| `CreateCaret` | stdcall | Stub | `src/win32/user32/window.zig:1386` (`window.stub_CreateCaret`) |
| `DestroyCaret` | stdcall | Stub | `src/win32/user32/window.zig:1394` (`window.stub_DestroyCaret`) |
| `SetCaretPos` | stdcall | Stub | `src/win32/user32/window.zig:1398` (`window.stub_SetCaretPos`) |
| `ShowCaret` | stdcall | Stub | `src/win32/user32/window.zig:1404` (`window.stub_ShowCaret`) |
| `HideCaret` | stdcall | Stub | `src/win32/user32/window.zig:1409` (`window.stub_HideCaret`) |
| `ValidateRect` | stdcall | Stub | `src/win32/user32/window.zig:1779` (`window.stub_ValidateRect`) |
| `UnregisterClassA` | stdcall | Partially implemented | `src/win32/user32/class.zig:229` (`class.stub_UnregisterClassA`) |
| `IsWindowVisible` | stdcall | Stub | `src/win32/user32/window.zig:1785` (`window.stub_IsWindowVisible`) |
| `CallNextHookEx` | stdcall | Stub | `src/win32/user32/message.zig:2286` (`message.stub_CallNextHookEx`) |
| `MapVirtualKeyA` | stdcall | Partially implemented | `src/win32/user32/input.zig:327` (`input.stub_MapVirtualKeyA`) |
| `RegisterClassExA` | stdcall | Partially implemented | `src/win32/user32/class.zig:95` (`class.RegisterClassExA`) |
| `BringWindowToTop` | stdcall | Stub | `src/win32/user32/window.zig:1790` (`window.stub_BringWindowToTop`) |
| `VkKeyScanA` | stdcall | Partially implemented | `src/win32/user32/input.zig:332` (`input.stub_VkKeyScanA`) |
| `SetCursorPos` | stdcall | Stub | `src/win32/user32/input.zig:337` (`input.stub_SetCursorPos`) |
| `SetWindowsHookExA` | stdcall | Partially implemented | `src/win32/user32/message.zig:2294` (`message.stub_SetWindowsHookExA`) |
| `UnhookWindowsHookEx` | stdcall | Stub | `src/win32/user32/message.zig:2302` (`message.stub_UnhookWindowsHookEx`) |
| `GetWindowThreadProcessId` | stdcall | Partially implemented | `src/win32/user32/window.zig:1806` (`window.GetWindowThreadProcessId`) |
| `GetWindow` | stdcall | Stub | `src/win32/user32/window.zig:1795` (`window.stub_GetWindow`) |
| `GetTopWindow` | stdcall | Stub | `src/win32/user32/window.zig:1801` (`window.stub_GetTopWindow`) |
| `LoadAcceleratorsA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:298` (`resource.stub_LoadAcceleratorsA`) |
| `LoadImageA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:323` (`resource.stub_LoadImageA`) |
| `RegisterClassExW` | stdcall | Partially implemented | `src/win32/user32/class.zig:108` (`class.RegisterClassExW`) |
| `CreateWindowExW` | stdcall | Partially implemented | `src/win32/user32/window.zig:549` (`window.CreateWindowExW`) |
| `DefWindowProcW` | stdcall | Partially implemented | `src/win32/user32/window.zig:650` (`window.stub_DefWindowProcA`) |
| `GetMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:325` (`message.GetMessageA`) |
| `PeekMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:13` (`message.PeekMessageA`) |
| `DispatchMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:255` (`message.DispatchMessageA`) |
| `SendMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:409` (`message.SendMessageA`) |
| `PostMessageW` | stdcall | Partially implemented | `src/win32/user32/message.zig:375` (`message.PostMessageA`) |
| `TranslateAcceleratorW` | stdcall | Partially implemented | `src/win32/user32.zig:259` (`stub_ret0_3`) |
| `LoadAcceleratorsW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:310` (`resource.stub_LoadAcceleratorsW`) |
| `LoadStringW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:278` (`resource.LoadStringW`) |
| `LoadCursorW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:37` (`resource.stub_LoadCursorA`) |
| `LoadIconW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:11` (`resource.LoadIconA`) |
| `LoadImageW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:338` (`resource.stub_LoadImageW`) |
| `GetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:707` (`window.stub_GetWindowLongA`) |
| `SetWindowLongW` | stdcall | Partially implemented | `src/win32/user32/window.zig:740` (`window.stub_SetWindowLongA`) |
| `SetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:620` (`window.stub_SetWindowTextW`) |
| `GetWindowTextW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1666` (`window.GetWindowTextW`) |
| `DialogBoxParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:36` (`dialog.DialogBoxParamA`) |
| `CreateDialogParamW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:423` (`dialog.CreateDialogParamA`) |
| `SetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:294` (`dialog.SetDlgItemTextW`) |
| `GetDlgItemTextW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:325` (`dialog.GetDlgItemTextW`) |
| `SendDlgItemMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:339` (`dialog.stub_SendDlgItemMessageA`) |
| `IsDialogMessageW` | stdcall | Partially implemented | `src/win32/user32/dialog.zig:610` (`dialog.IsDialogMessageA`) |
| `SetScrollPos` | stdcall | Partially implemented | `src/win32/user32.zig:275` (`stub_ret0_4`) |
| `WinHelpW` | stdcall | Stub | `src/win32/user32/dialog.zig:735` (`dialog.stub_WinHelpA`) |
| `GetDlgCtrlID` | stdcall | Partially implemented | `src/win32/user32.zig:277` (`stub_ret0_1`) |
| `ChildWindowFromPoint` | stdcall | Partially implemented | `src/win32/user32.zig:278` (`stub_ret0_3`) |
| `CharNextW` | stdcall | Partially implemented | `src/win32/user32/char.zig:122` (`char.CharNextW`) |
| `DrawTextExW` | stdcall | Partially implemented | `src/win32/user32.zig:280` (`stub_ret0_6`) |
| `wsprintfW` | variadic (cdecl) | Partially implemented | `src/win32/user32.zig:281` (`format.wsprintfW`) |
| `RegisterWindowMessageW` | stdcall | Partially implemented | `src/win32/user32/class.zig:181` (`class.RegisterWindowMessageW`) |
| `CopyRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1416` (`window.stub_CopyRect`) |
| `PtInRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1421` (`window.stub_PtInRect`) |
| `OffsetRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1427` (`window.stub_OffsetRect`) |
| `SetRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:1435` (`window.stub_SetRectEmpty`) |
| `IsRectEmpty` | stdcall | Partially implemented | `src/win32/user32/window.zig:1443` (`window.stub_IsRectEmpty`) |
| `UnionRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1482` (`window.stub_UnionRect`) |
| `SubtractRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1490` (`window.stub_SubtractRect`) |
| `FindWindowW` | stdcall | Stub | `src/win32/user32/window.zig:1500` (`window.stub_FindWindowW`) |
| `FindWindowExW` | stdcall | Stub | `src/win32/user32/window.zig:1507` (`window.stub_FindWindowExW`) |
| `GetClassInfoW` | stdcall | Stub | `src/win32/user32/window.zig:1515` (`window.stub_GetClassInfoW`) |
| `GetClassInfoExW` | stdcall | Stub | `src/win32/user32/window.zig:1523` (`window.stub_GetClassInfoExW`) |
| `SystemParametersInfoW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1530` (`window.stub_SystemParametersInfoW`) |
| `GetUpdateRect` | stdcall | Partially implemented | `src/win32/user32/window.zig:1556` (`window.stub_GetUpdateRect`) |
| `GetWindowDC` | stdcall | Partially implemented | `src/win32/user32/window.zig:1569` (`window.stub_GetWindowDC`) |
| `LoadMenuW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:354` (`resource.stub_LoadMenuA`) |
| `RegisterClassW` | stdcall | Partially implemented | `src/win32/user32/window.zig:241` (`window.RegisterClassA`) |
| `LoadBitmapW` | stdcall | Partially implemented | `src/win32/user32/resource.zig:443` (`resource.LoadBitmapW`) |
| `RegisterClipboardFormatW` | stdcall | Partially implemented | `src/win32/user32/class.zig:193` (`class.RegisterClipboardFormatW`) |
| `RemoveMenu` | stdcall | Partially implemented | `src/win32/user32/menu.zig:552` (`menu.stub_DeleteMenu`) |
| `AppendMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:202` (`menu.AppendMenuW`) |
| `TrackPopupMenuEx` | stdcall | Partially implemented | `src/win32/user32.zig:309` (`stub_ret0_6`) |
| `CountClipboardFormats` | stdcall | Partially implemented | `src/win32/user32.zig:310` (`stub_ret0_0`) |
| `GetMessagePos` | stdcall | Partially implemented | `src/win32/user32.zig:311` (`stub_ret0_0`) |
| `DrawIcon` | stdcall | Partially implemented | `src/win32/user32.zig:312` (`stub_ret0_4`) |
| `OpenDesktopW` | stdcall | Partially implemented | `src/win32/user32.zig:313` (`stub_ret0_4`) |
| `CloseDesktop` | stdcall | Partially implemented | `src/win32/user32.zig:314` (`stub_ret0_1`) |
| `GetThreadDesktop` | stdcall | Partially implemented | `src/win32/user32.zig:315` (`stub_ret0_1`) |
| `GetProcessWindowStation` | stdcall | Partially implemented | `src/win32/user32.zig:316` (`stub_ret0_0`) |
| `SetThreadDesktop` | stdcall | Partially implemented | `src/win32/user32.zig:317` (`stub_ret0_1`) |
| `OpenWindowStationW` | stdcall | Partially implemented | `src/win32/user32.zig:318` (`stub_ret0_3`) |
| `SetProcessWindowStation` | stdcall | Partially implemented | `src/win32/user32.zig:319` (`stub_ret0_1`) |
| `GetUserObjectInformationW` | stdcall | Partially implemented | `src/win32/user32.zig:320` (`stub_ret0_5`) |
| `GrayStringW` | stdcall | Partially implemented | `src/win32/user32.zig:321` (`stub_ret0_6`) |
| `TabbedTextOutW` | stdcall | Partially implemented | `src/win32/user32.zig:322` (`stub_ret0_6`) |
| `GetWindowTextLengthW` | stdcall | Partially implemented | `src/win32/user32/window.zig:1697` (`window.GetWindowTextLengthW`) |
| `IsMenu` | stdcall | Partially implemented | `src/win32/user32.zig:324` (`stub_ret0_1`) |
| `GetClassNameW` | stdcall | Partially implemented | `src/win32/user32/class.zig:338` (`class.GetClassNameW`) |
| `CharToOemBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:875` (`stub_CharToOemBuffA`) |
| `CallWindowProcW` | stdcall | Partially implemented | `src/win32/user32.zig:830` (`stub_CallWindowProcW`) |
| `GetMonitorInfoW` | stdcall | Partially implemented | `src/win32/user32.zig:797` (`stub_GetMonitorInfoW`) |
| `SendMessageTimeoutA` | stdcall | Partially implemented | `src/win32/user32/message.zig:2227` (`message.SendMessageTimeoutA`) |
| `SendMessageTimeoutW` | stdcall | Partially implemented | `src/win32/user32.zig:331` (`stub_ret0_6`) |
| `DdeUninitialize` | stdcall | Partially implemented | `src/win32/user32.zig:332` (`stub_ret0_1`) |
| `DdeFreeStringHandle` | stdcall | Partially implemented | `src/win32/user32.zig:333` (`stub_ret0_2`) |
| `TranslateAcceleratorA` | stdcall | Partially implemented | `src/win32/user32.zig:334` (`stub_ret0_3`) |
| `TranslateMDISysAccel` | stdcall | Partially implemented | `src/win32/user32.zig:335` (`stub_ret0_2`) |
| `SetClipboardViewer` | stdcall | Partially implemented | `src/win32/user32.zig:336` (`stub_ret0_1`) |
| `DdeGetLastError` | stdcall | Partially implemented | `src/win32/user32.zig:337` (`stub_ret0_1`) |
| `DdeCreateStringHandleA` | stdcall | Partially implemented | `src/win32/user32.zig:338` (`stub_ret0_3`) |
| `DdeInitializeA` | stdcall | Partially implemented | `src/win32/user32.zig:339` (`stub_ret0_4`) |
| `ShowScrollBar` | stdcall | Partially implemented | `src/win32/user32.zig:340` (`stub_ret0_3`) |
| `DefMDIChildProcA` | stdcall | Partially implemented | `src/win32/user32.zig:854` (`stub_DefMDIChildProcA`) |
| `DefFrameProcA` | stdcall | Partially implemented | `src/win32/user32.zig:848` (`stub_DefFrameProcA`) |
| `DdeFreeDataHandle` | stdcall | Partially implemented | `src/win32/user32.zig:343` (`stub_ret0_1`) |
| `DdeUnaccessData` | stdcall | Partially implemented | `src/win32/user32.zig:344` (`stub_ret0_1`) |
| `DdeAccessData` | stdcall | Partially implemented | `src/win32/user32.zig:345` (`stub_ret0_2`) |
| `DdeKeepStringHandle` | stdcall | Partially implemented | `src/win32/user32.zig:346` (`stub_ret0_2`) |
| `GetMenuStringA` | stdcall | Partially implemented | `src/win32/user32.zig:347` (`stub_ret0_5`) |
| `ChangeClipboardChain` | stdcall | Partially implemented | `src/win32/user32.zig:348` (`stub_ret0_2`) |
| `DdeDisconnect` | stdcall | Partially implemented | `src/win32/user32.zig:349` (`stub_ret0_1`) |
| `DdeSetUserHandle` | stdcall | Partially implemented | `src/win32/user32.zig:350` (`stub_ret0_3`) |
| `DdeConnect` | stdcall | Partially implemented | `src/win32/user32.zig:351` (`stub_ret0_4`) |
| `DdeClientTransaction` | stdcall | Partially implemented | `src/win32/user32.zig:352` (`stub_ret0_8`) |
| `DdeGetData` | stdcall | Partially implemented | `src/win32/user32.zig:353` (`stub_ret0_4`) |
| `SetScrollRange` | stdcall | Partially implemented | `src/win32/user32.zig:354` (`stub_ret0_5`) |
| `EnumClipboardFormats` | stdcall | Partially implemented | `src/win32/user32.zig:355` (`stub_ret0_1`) |
| `ScrollWindow` | stdcall | Partially implemented | `src/win32/user32.zig:356` (`stub_ret0_5`) |
| `GetClipboardFormatNameA` | stdcall | Partially implemented | `src/win32/user32.zig:357` (`stub_ret0_3`) |
| `GetScrollPos` | stdcall | Partially implemented | `src/win32/user32.zig:358` (`stub_ret0_2`) |
| `GetScrollRange` | stdcall | Partially implemented | `src/win32/user32.zig:359` (`stub_ret0_4`) |
| `LoadBitmapA` | stdcall | Partially implemented | `src/win32/user32/resource.zig:428` (`resource.LoadBitmapA`) |
| `DdeQueryConvInfo` | stdcall | Partially implemented | `src/win32/user32.zig:361` (`stub_ret0_3`) |
| `GetClipboardFormatNameW` | stdcall | Partially implemented | `src/win32/user32.zig:362` (`stub_ret0_3`) |
| `SetProcessDefaultLayout` | stdcall | Partially implemented | `src/win32/user32.zig:363` (`stub_ret0_1`) |
| `GetProcessDefaultLayout` | stdcall | Partially implemented | `src/win32/user32.zig:364` (`stub_ret0_1`) |
| `RegisterHotKey` | stdcall | Partially implemented | `src/win32/user32.zig:365` (`stub_ret0_4`) |
| `UnregisterHotKey` | stdcall | Partially implemented | `src/win32/user32.zig:366` (`stub_ret0_2`) |
| `OpenInputDesktop` | stdcall | Partially implemented | `src/win32/user32.zig:367` (`stub_ret0_3`) |
| `WindowFromPoint` | stdcall | Partially implemented | `src/win32/user32/window.zig:1845` (`window.WindowFromPoint`) |
| `GetCaretPos` | stdcall | Partially implemented | `src/win32/user32.zig:369` (`stub_ret0_1`) |
| `SetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:296` (`class.SetClassLongA`) |
| `EnableScrollBar` | stdcall | Partially implemented | `src/win32/user32.zig:371` (`stub_ret0_3`) |
| `wvsprintfW` | stdcall | Partially implemented | `src/win32/user32/format.zig:39` (`format.wvsprintfW`) |
| `RegisterDeviceNotificationW` | stdcall | Partially implemented | `src/win32/user32.zig:373` (`stub_ret0_3`) |
| `SetPropW` | stdcall | Partially implemented | `src/win32/user32.zig:374` (`stub_ret0_3`) |
| `RemovePropW` | stdcall | Partially implemented | `src/win32/user32.zig:375` (`stub_ret0_2`) |
| `MonitorFromPoint` | stdcall | Partially implemented | `src/win32/user32.zig:780` (`stub_MonitorFromPoint`) |
| `CreateDialogIndirectParamW` | stdcall | Partially implemented | `src/win32/user32.zig:377` (`stub_ret0_5`) |
| `UnhookWindowsHook` | stdcall | Partially implemented | `src/win32/user32.zig:378` (`stub_ret0_2`) |
| `SetWindowsHookW` | stdcall | Partially implemented | `src/win32/user32.zig:379` (`stub_ret0_2`) |
| `DefDlgProcW` | stdcall | Stub | `src/win32/user32/dialog.zig:661` (`dialog.stub_DefDlgProcA`) |
| `GetPropW` | stdcall | Partially implemented | `src/win32/user32.zig:381` (`stub_ret0_2`) |
| `UnregisterDeviceNotification` | stdcall | Partially implemented | `src/win32/user32.zig:382` (`stub_ret0_1`) |
| `InvertRect` | stdcall | Partially implemented | `src/win32/user32.zig:383` (`stub_ret0_2`) |
| `PostThreadMessageW` | stdcall | Partially implemented | `src/win32/user32.zig:384` (`stub_ret0_4`) |
| `CharLowerBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:168` (`char.CharLowerBuffW`) |
| `GetGuiResources` | stdcall | Partially implemented | `src/win32/user32.zig:386` (`stub_ret0_2`) |
| `SetMenuDefaultItem` | stdcall | Partially implemented | `src/win32/user32.zig:387` (`stub_ret0_3`) |
| `EnumWindowStationsW` | stdcall | Partially implemented | `src/win32/user32.zig:388` (`stub_ret0_2`) |
| `GetClassLongW` | stdcall | Partially implemented | `src/win32/user32/class.zig:353` (`class.GetClassLongA`) |
| `IsHungAppWindow` | stdcall | Partially implemented | `src/win32/user32.zig:390` (`stub_ret0_1`) |
| `EnumDesktopsW` | stdcall | Partially implemented | `src/win32/user32.zig:391` (`stub_ret0_3`) |
| `CloseWindowStation` | stdcall | Partially implemented | `src/win32/user32.zig:392` (`stub_ret0_1`) |
| `InternalGetWindowText` | stdcall | Partially implemented | `src/win32/user32.zig:393` (`stub_ret0_3`) |
| `EndTask` | stdcall | Partially implemented | `src/win32/user32.zig:394` (`stub_ret0_3`) |
| `ShowWindowAsync` | stdcall | Partially implemented | `src/win32/user32.zig:395` (`stub_ret0_2`) |
| `CascadeWindows` | stdcall | Partially implemented | `src/win32/user32.zig:396` (`stub_ret0_5`) |
| `TileWindows` | stdcall | Partially implemented | `src/win32/user32.zig:397` (`stub_ret0_5`) |
| `SwitchToThisWindow` | stdcall | Partially implemented | `src/win32/user32.zig:398` (`stub_ret0_2`) |
| `GetLastActivePopup` | stdcall | Partially implemented | `src/win32/user32.zig:886` (`stub_GetLastActivePopup`) |
| `OpenIcon` | stdcall | Partially implemented | `src/win32/user32.zig:400` (`stub_ret0_1`) |
| `GetShellWindow` | stdcall | Partially implemented | `src/win32/user32.zig:401` (`stub_ret0_0`) |
| `BeginDeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:893` (`stub_BeginDeferWindowPos`) |
| `DeferWindowPos` | stdcall | Partially implemented | `src/win32/user32.zig:900` (`stub_DeferWindowPos`) |
| `EndDeferWindowPos` | stdcall | Stub | `src/win32/user32.zig:911` (`stub_EndDeferWindowPos`) |
| `GetMenuItemInfoW` | stdcall | Partially implemented | `src/win32/user32.zig:405` (`stub_ret0_4`) |
| `GetDialogBaseUnits` | stdcall | Partially implemented | `src/win32/user32.zig:823` (`stub_GetDialogBaseUnits`) |
| `MonitorFromRect` | stdcall | Partially implemented | `src/win32/user32.zig:788` (`stub_MonitorFromRect`) |
| `GetUpdateRgn` | stdcall | Partially implemented | `src/win32/user32.zig:408` (`stub_ret0_3`) |
| `GetDCEx` | stdcall | Partially implemented | `src/win32/user32.zig:409` (`stub_ret0_3`) |
| `AllowSetForegroundWindow` | stdcall | Partially implemented | `src/win32/user32.zig:410` (`stub_ret0_1`) |
| `GetMenuItemRect` | stdcall | Partially implemented | `src/win32/user32.zig:411` (`stub_ret0_4`) |
| `MonitorFromWindow` | stdcall | Partially implemented | `src/win32/user32.zig:773` (`stub_MonitorFromWindow`) |
| `OemToCharBuffA` | stdcall | Partially implemented | `src/win32/user32.zig:879` (`stub_OemToCharBuffA`) |
| `SetWindowsHookExW` | stdcall | Partially implemented | `src/win32/user32/message.zig:2294` (`message.stub_SetWindowsHookExA`) |
| `GetNextDlgTabItem` | stdcall | Partially implemented | `src/win32/user32.zig:415` (`stub_ret0_3`) |
| `CharPrevW` | stdcall | Partially implemented | `src/win32/user32/char.zig:19` (`char.CharPrevW`) |
| `CharUpperBuffW` | stdcall | Partially implemented | `src/win32/user32/char.zig:174` (`char.CharUpperBuffW`) |
| `CreateIconIndirect` | stdcall | Partially implemented | `src/win32/user32.zig:420` (`stub_ret0_1`) |
| `DialogBoxIndirectParamW` | stdcall | Partially implemented | `src/win32/user32.zig:421` (`stub_ret0_5`) |
| `DrawAnimatedRects` | stdcall | Partially implemented | `src/win32/user32.zig:422` (`stub_ret0_4`) |
| `GetMenuStringW` | stdcall | Partially implemented | `src/win32/user32.zig:423` (`stub_ret0_5`) |
| `InsertMenuW` | stdcall | Partially implemented | `src/win32/user32/menu.zig:469` (`menu.stub_InsertMenuW`) |
| `IsCharAlphaNumericA` | stdcall | Partially implemented | `src/win32/user32.zig:990` (`stub_IsCharAlphaNumericA`) |
| `IsCharAlphaNumericW` | stdcall | Partially implemented | `src/win32/user32.zig:993` (`stub_IsCharAlphaNumericW`) |
| `IsCharLowerA` | stdcall | Partially implemented | `src/win32/user32.zig:1002` (`stub_IsCharLowerA`) |
| `IsCharLowerW` | stdcall | Partially implemented | `src/win32/user32.zig:1005` (`stub_IsCharLowerW`) |
| `IsCharUpperA` | stdcall | Partially implemented | `src/win32/user32.zig:1008` (`stub_IsCharUpperA`) |
| `IsCharUpperW` | stdcall | Partially implemented | `src/win32/user32.zig:1011` (`stub_IsCharUpperW`) |
| `IsWindowUnicode` | stdcall | Stub | `src/win32/user32/window.zig:1851` (`window.IsWindowUnicode`) |
| `MessageBoxExW` | stdcall | Partially implemented | `src/win32/user32.zig:432` (`stub_ret0_5`) |
| `MessageBoxIndirectW` | stdcall | Stub | `src/win32/user32/dialog.zig:730` (`dialog.stub_MessageBoxIndirectA`) |
| `ShowOwnedPopups` | stdcall | Partially implemented | `src/win32/user32.zig:434` (`stub_ret0_2`) |
| `UnregisterClassW` | stdcall | Partially implemented | `src/win32/user32/class.zig:229` (`class.stub_UnregisterClassA`) |
| `GetClassInfoA` | stdcall | Partially implemented | `src/win32/user32/class.zig:363` (`class.GetClassInfoA`) |
| `CallWindowProcA` | stdcall | Partially implemented | `src/win32/user32.zig:1051` (`stub_CallWindowProcA`) |
| `WaitMessage` | stdcall | Partially implemented | `src/win32/user32/message.zig:2237` (`message.WaitMessage`) |
| `WaitForInputIdle` | stdcall | Partially implemented | `src/win32/user32.zig:441` (`stub_ret0_2`) |
| `SetWindowRgn` | stdcall | Partially implemented | `src/win32/user32.zig:442` (`stub_ret0_3`) |
| `SetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1819` (`window.SetPropA`) |
| `RemovePropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1833` (`window.GetRemovePropA`) |
| `GetWindowRgn` | stdcall | Partially implemented | `src/win32/user32.zig:445` (`stub_ret0_2`) |
| `GetPropA` | stdcall | Partially implemented | `src/win32/user32/window.zig:1833` (`window.GetRemovePropA`) |
| `GetKeyNameTextA` | stdcall | Partially implemented | `src/win32/user32.zig:447` (`stub_ret0_3`) |
| `GetCursor` | stdcall | Partially implemented | `src/win32/user32.zig:448` (`stub_ret0_0`) |
| `EnumThreadWindows` | stdcall | Partially implemented | `src/win32/user32.zig:449` (`stub_ret0_3`) |
| `CreateIcon` | stdcall | Partially implemented | `src/win32/user32.zig:450` (`stub_ret0_7`) |
| `wvsprintfA` | stdcall | Partially implemented | `src/win32/user32/format.zig:34` (`format.wvsprintfA`) |
| `mouse_event` | stdcall | Partially implemented | `src/win32/user32.zig:453` (`stub_ret0_5`) |
| `keybd_event` | stdcall | Partially implemented | `src/win32/user32.zig:454` (`stub_ret0_4`) |
| `ToUnicode` | stdcall | Partially implemented | `src/win32/user32.zig:455` (`stub_ret0_7`) |
| `ToAscii` | stdcall | Partially implemented | `src/win32/user32.zig:456` (`stub_ret0_5`) |
| `TabbedTextOutA` | stdcall | Partially implemented | `src/win32/user32.zig:457` (`stub_ret0_8`) |
| `SetParent` | stdcall | Partially implemented | `src/win32/user32.zig:458` (`stub_ret0_2`) |
| `SetMenuItemInfoW` | stdcall | Partially implemented | `src/win32/user32.zig:459` (`stub_ret0_4`) |
| `SetMenuItemInfoA` | stdcall | Partially implemented | `src/win32/user32.zig:460` (`stub_ret0_4`) |
| `SetMenuItemBitmaps` | stdcall | Partially implemented | `src/win32/user32.zig:461` (`stub_ret0_5`) |
| `OpenDesktopA` | stdcall | Partially implemented | `src/win32/user32.zig:462` (`stub_ret0_4`) |
| `ModifyMenuW` | stdcall | Partially implemented | `src/win32/user32.zig:463` (`stub_ret0_5`) |
| `ModifyMenuA` | stdcall | Partially implemented | `src/win32/user32.zig:464` (`stub_ret0_5`) |
| `MapVirtualKeyW` | stdcall | Partially implemented | `src/win32/user32.zig:465` (`stub_ret0_2`) |
| `LookupIconIdFromDirectoryEx` | stdcall | Partially implemented | `src/win32/user32.zig:466` (`stub_ret0_5`) |
| `LockWindowUpdate` | stdcall | Partially implemented | `src/win32/user32.zig:467` (`stub_ret0_1`) |
| `LoadKeyboardLayoutA` | stdcall | Partially implemented | `src/win32/user32.zig:468` (`stub_ret0_2`) |
| `IsCharAlphaA` | stdcall | Partially implemented | `src/win32/user32.zig:996` (`stub_IsCharAlphaA`) |
| `IsCharAlphaW` | stdcall | Partially implemented | `src/win32/user32.zig:999` (`stub_IsCharAlphaW`) |
| `InsertMenuItemW` | stdcall | Partially implemented | `src/win32/user32.zig:471` (`stub_ret0_4`) |
| `GetTabbedTextExtentW` | stdcall | Partially implemented | `src/win32/user32.zig:472` (`stub_ret0_5`) |
| `GetTabbedTextExtentA` | stdcall | Partially implemented | `src/win32/user32.zig:473` (`stub_ret0_5`) |
| `GetMenuItemInfoA` | stdcall | Partially implemented | `src/win32/user32/menu.zig:626` (`menu.GetMenuItemInfoA`) |
| `GetMenuItemID` | stdcall | Partially implemented | `src/win32/user32.zig:475` (`stub_ret0_2`) |
| `FindWindowExA` | stdcall | Partially implemented | `src/win32/user32.zig:476` (`stub_ret0_4`) |
| `EnumDesktopWindows` | stdcall | Partially implemented | `src/win32/user32.zig:477` (`stub_ret0_3`) |
| `EnumChildWindows` | stdcall | Partially implemented | `src/win32/user32.zig:478` (`stub_ret0_3`) |
| `DrawIconEx` | stdcall | Partially implemented | `src/win32/user32.zig:479` (`stub_ret0_9`) |
| `DrawFrameControl` | stdcall | Partially implemented | `src/win32/user32.zig:480` (`stub_ret0_4`) |
| `CreateIconFromResourceEx` | stdcall | Partially implemented | `src/win32/user32.zig:481` (`stub_ret0_7`) |
| `CreateAcceleratorTableA` | stdcall | Partially implemented | `src/win32/user32.zig:482` (`stub_ret0_2`) |
| `CharPrevExA` | stdcall | Partially implemented | `src/win32/user32.zig:483` (`stub_ret0_3`) |
| `CharNextExA` | stdcall | Partially implemented | `src/win32/user32.zig:484` (`stub_ret0_3`) |
| `AttachThreadInput` | stdcall | Partially implemented | `src/win32/user32.zig:485` (`stub_ret0_3`) |
| `CharLowerBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:136` (`char.CharLowerBuffA`) |
| `CharUpperBuffA` | stdcall | Partially implemented | `src/win32/user32/char.zig:142` (`char.CharUpperBuffA`) |
| `ActivateKeyboardLayout` | stdcall | Partially implemented | `src/win32/user32.zig:488` (`stub_ret0_2`) |
