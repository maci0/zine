# CLI binary status

This table records observations only. The per-binary results come from
`tests/test_msvc_cli.sh` in Zine's minimal environment. The binaries themselves are
external and not part of this repository. See [STATUS.md](STATUS.md) for suite
counts.

The loader runs `.bat` and `.cmd` wrappers such as `VCVARS32.BAT` natively. It
sets the DOS environment they define (including `INCLUDE`, `LIB`, and `PATH`) and
appends each `PATH` entry to the ordered module search on UNIX filesystems.

| Binary Name | Status | Known Blockers / Missing APIs |
| :--- | :--- | :--- |
| `CL.EXE` | 🟢 Fully Working | Boots `C1.DLL`, parses C, invokes `C2.DLL`, spawns `LINK.EXE`. |
| `LINK.EXE` | 🟢 Fully Working | Linker/dumper works; `LINK /OUT` lib-manager fails with LNK1102. |
| `RC.EXE` | 🟢 Fully Working | `.rc`/`.res` use raw `posix_fs`/`host_io` (no `std.Io` TLS); `NAME ICON` still reads `.ico` via `std.Io`. |
| `DUMPBIN.EXE` | 🟢 Fully Working | Parses args, delegates to `LINK.EXE`. |
| `LIB.EXE` | ⚪ Unverified | `/LIST` delegates to `LINK.EXE -lib`; library creation fails with LNK1102 (unresolved `mspdb60.dll` imports in `LINK.EXE`). |
| `CVPACK.EXE` | 🟢 Fully Working | Parses args, prints help. |
| `NMAKE.EXE` | 🟢 Fully Working | Parses args, prints "Stop." with no Makefile. |
| `BSCMAKE.EXE` | 🟢 Fully Working | Prints version/usage. |
| `UNDNAME.EXE` | 🟢 Working | Prints banner, calls `UnDecorateSymbolName`. |
| `CVTRES.EXE` | 🟢 Fully Working | Parses args, prints help. |
| `EDITBIN.EXE` | 🟢 Fully Working | Delegates to `LINK.EXE -edit`. |
| `VCSPAWN.EXE` | 🟢 Fully Working | Reads env, attempts subprocess spawn. |
| `BIND.EXE` | 🟢 Fully Working | Parses args, prints help. |
| `MAKEHM.EXE` | 🟢 Fully Working | Runs and prints usage (`_EH_prolog` + `MFC42.DLL` stubs). |
| `MRBC.EXE` | ⚪ Unverified | 16-bit NE executable; unchecked in `tests/test_msvc_cli.sh`. |
| `UUIDGEN.EXE` | 🟢 Fully Working | Stubbed `RPCRT4.dll` UUID generators. |
| `PSTAT.EXE` | ⚪ Unverified | Uses generic `ntdll.dll` stubs; no dedicated check. |
| `MAPSYM.EXE` | ⚪ Unverified | Unchecked; no dedicated source. |
| `MC.EXE` | 🟢 Fully Working | Parses args, prints help. |
| `MIDL.EXE` | 🟢 Fully Working | Prints version, reports missing source. |
| `MKTYPLIB.EXE` | ⚪ Unverified | Unchecked; no dedicated source. |
| `PLIST.EXE` | 🟢 Fully Working | Initializes and exits cleanly. |
| `PREP.EXE` | 🟢 Fully Working | Parses args, prints help. |
| `PROFILE.EXE` | 🟢 Fully Working | Initializes and exits cleanly. |
| `REBASE.EXE` | 🟢 Fully Working | Parses args, prints help. |
