# `wsock32.dll` API Coverage

- **Registration module:** `src/win32/wsock32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/wsock32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 62 (Full: 8, Partial: 54, Stub / No-op: 0, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `accept` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:249` (`ws2.accept`) |
| `bind` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:232` (`ws2.bind`) |
| `closesocket` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:327` (`ws2.closesocket`) |
| `connect` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:261` (`ws2.connect`) |
| `getpeername` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:538` (`ws2.getpeername`) |
| `getsockname` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:549` (`ws2.getsockname`) |
| `getsockopt` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:485` (`ws2.getsockopt`) |
| `htonl` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:561` (`ws2.htonl`) |
| `htons` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:566` (`ws2.htons`) |
| `ioctlsocket` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:516` (`ws2.ioctlsocket`) |
| `inet_addr` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:602` (`ws2.inet_addr`) |
| `inet_ntoa` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:658` (`ws2.inet_ntoa`) |
| `listen` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:241` (`ws2.listen`) |
| `ntohl` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:571` (`ws2.ntohl`) |
| `ntohs` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:576` (`ws2.ntohs`) |
| `recv` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:308` (`ws2.recv`) |
| `recvfrom` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:316` (`ws2.recvfrom`) |
| `select` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:386` (`ws2.select`) |
| `send` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:287` (`ws2.send`) |
| `sendto` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:299` (`ws2.sendto`) |
| `setsockopt` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:458` (`ws2.setsockopt`) |
| `shutdown` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:335` (`ws2.stub_shutdown`) |
| `socket` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:216` (`ws2.socket`) |
| `gethostbyaddr` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:745` (`ws2.gethostbyaddr`) |
| `gethostbyname` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:689` (`ws2.gethostbyname`) |
| `gethostname` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:754` (`ws2.gethostname`) |
| `WSAStartup` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:187` (`ws2.WSAStartup`) |
| `WSACleanup` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:200` (`ws2.WSACleanup`) |
| `WSAGetLastError` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:206` (`ws2.stub_WSAGetLastError`) |
| `WSASetLastError` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:211` (`ws2.stub_WSASetLastError`) |
| `ordinals.WSOCK32.accept` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:249` (`ws2.accept`) |
| `ordinals.WSOCK32.bind` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:232` (`ws2.bind`) |
| `ordinals.WSOCK32.closesocket` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:327` (`ws2.closesocket`) |
| `ordinals.WSOCK32.connect` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:261` (`ws2.connect`) |
| `ordinals.WSOCK32.getpeername` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:538` (`ws2.getpeername`) |
| `ordinals.WSOCK32.getsockname` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:549` (`ws2.getsockname`) |
| `ordinals.WSOCK32.getsockopt` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:485` (`ws2.getsockopt`) |
| `ordinals.WSOCK32.htonl` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:561` (`ws2.htonl`) |
| `ordinals.WSOCK32.htons` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:566` (`ws2.htons`) |
| `ordinals.WSOCK32.ioctlsocket` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:516` (`ws2.ioctlsocket`) |
| `ordinals.WSOCK32.inet_addr` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:602` (`ws2.inet_addr`) |
| `ordinals.WSOCK32.inet_ntoa` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:658` (`ws2.inet_ntoa`) |
| `ordinals.WSOCK32.listen` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:241` (`ws2.listen`) |
| `ordinals.WSOCK32.ntohl` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:571` (`ws2.ntohl`) |
| `ordinals.WSOCK32.ntohs` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:576` (`ws2.ntohs`) |
| `ordinals.WSOCK32.recv` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:308` (`ws2.recv`) |
| `ordinals.WSOCK32.recvfrom` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:316` (`ws2.recvfrom`) |
| `ordinals.WSOCK32.select` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:386` (`ws2.select`) |
| `ordinals.WSOCK32.send` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:287` (`ws2.send`) |
| `ordinals.WSOCK32.sendto` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:299` (`ws2.sendto`) |
| `ordinals.WSOCK32.setsockopt` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:458` (`ws2.setsockopt`) |
| `ordinals.WSOCK32.shutdown` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:335` (`ws2.stub_shutdown`) |
| `ordinals.WSOCK32.socket` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:216` (`ws2.socket`) |
| `ordinals.WSOCK32.gethostbyaddr` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:745` (`ws2.gethostbyaddr`) |
| `ordinals.WSOCK32.gethostbyname` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:689` (`ws2.gethostbyname`) |
| `ordinals.WSOCK32.gethostname` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:754` (`ws2.gethostname`) |
| `ordinals.WSOCK32.WSAStartup` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:187` (`ws2.WSAStartup`) |
| `ordinals.WSOCK32.WSACleanup` | stdcall | Partially implemented | `src/win32/ws2_32/winsock.zig:200` (`ws2.WSACleanup`) |
| `__WSAFDIsSet` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:612` (`ws2.__WSAFDIsSet`) |
| `ordinals.WS2_32.__WSAFDIsSet` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:612` (`ws2.__WSAFDIsSet`) |
| `ordinals.WS2_32.WSAGetLastError` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:206` (`ws2.stub_WSAGetLastError`) |
| `ordinals.WS2_32.WSASetLastError` | stdcall | Fully implemented | `src/win32/ws2_32/winsock.zig:211` (`ws2.stub_WSASetLastError`) |
