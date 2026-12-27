/*
 * The programs of the desktop. `assets` maps a guest name to a file of the
 * site, `zips` lists archives to unpack into C:\, `sources` are editable
 * files, of which one is written to C:\ as `sourceName` for the run. `menu` is
 * a menu of the program itself: its items press the keys the program listens
 * for, since Win32 menus do not reach the page. `size` is the first size of the
 * screen, so that a window opens as large as it will be.
 */
const PRIMES_C = `#include <stdio.h>

int main(void)
{
    int n, d, found = 0;

    for (n = 2; found < 25; n++) {
        for (d = 2; d * d <= n; d++)
            if (n % d == 0) break;
        if (d * d > n) {
            printf("%5d", n);
            if (++found % 5 == 0) printf("\\n");
        }
    }
    return 0;
}
`;
const WINDOW_C = `#include <windows.h>

int x = 20, y = 30, dx = 3, dy = 2;

LRESULT CALLBACK WndProc(HWND w, UINT msg, WPARAM wp, LPARAM lp)
{
    RECT r;
    PAINTSTRUCT ps;
    HDC dc;
    HBRUSH red;

    GetClientRect(w, &r);
    switch (msg) {
    case WM_TIMER:
        x += dx;
        y += dy;
        if (x < 0 || x + 40 > r.right) dx = -dx;
        if (y < 0 || y + 40 > r.bottom) dy = -dy;
        InvalidateRect(w, NULL, TRUE);
        return 0;
    case WM_LBUTTONDOWN:
        x = LOWORD(lp) - 20;
        y = HIWORD(lp) - 20;
        return 0;
    case WM_PAINT:
        dc = BeginPaint(w, &ps);
        FillRect(dc, &r, (HBRUSH)GetStockObject(WHITE_BRUSH));
        red = CreateSolidBrush(RGB(200, 30, 30));
        SelectObject(dc, red);
        Ellipse(dc, x, y, x + 40, y + 40);
        SelectObject(dc, GetStockObject(BLACK_BRUSH));
        DeleteObject(red);
        r.top = 8;
        DrawTextA(dc, "Compiled by TCC in your browser", -1, &r, DT_CENTER);
        EndPaint(w, &ps);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcA(w, msg, wp, lp);
}

int WINAPI WinMain(HINSTANCE inst, HINSTANCE prev, LPSTR cmd, int show)
{
    WNDCLASSA wc = {0};
    MSG msg;
    HWND w;

    wc.lpfnWndProc = WndProc;
    wc.hInstance = inst;
    wc.lpszClassName = "Ball";
    RegisterClassA(&wc);
    w = CreateWindowA("Ball", "Ball", WS_POPUP | WS_VISIBLE,
                      0, 0, 240, 160, NULL, NULL, inst, NULL);
    SetTimer(w, 1, 30, NULL);
    while (GetMessage(&msg, NULL, 0, 0) > 0)
        DispatchMessage(&msg);
    return 0;
}
`;
const QUERY_SQL = `CREATE TABLE release(name TEXT, year INT, bits INT);
INSERT INTO release VALUES
  ('Windows 3.1', 1992, 16),
  ('Windows NT 4.0', 1996, 32),
  ('Windows 98', 1998, 32),
  ('Windows 2000', 2000, 32);

.headers on
.mode column
.width 16 6 6
SELECT * FROM release WHERE bits = 32 ORDER BY year;
SELECT sqlite_version() AS sqlite, count(*) AS n FROM release;
`;

/* Virtual key codes of the menus below. */
const VK = {
  escape: 0x1b,
  enter: 0x0d,
  tab: 0x09,
  ctrl: 0x11,
  space: 0x20,
  left: 0x25,
  right: 0x27,
  f2: 0x71,
  f3: 0x72,
  one: 0x31,
  two: 0x32,
  three: 0x33,
  c: 0x43,
  f: 0x46,
  i: 0x49,
  m: 0x4d,
  r: 0x52,
  s: 0x53,
  w: 0x57,
};

const gameBoy = (rom, label, icon, blurb) => ({
  id: rom.slice(0, -3),
  label,
  icon,
  blurb,
  group: "Games",
  window: true,
  size: [352, 340],
  pad: true,
  tab: true, // the program uses the Tab key
  assets: { "gbemu.exe": "gbemu.exe", [rom]: rom },
  args: ["gbemu.exe", `C:\\${rom}`],
  keys: "gameboy",
  menu: { label: "&Game", items: [["&Start button", "Enter", VK.enter], null, ["E&xit", "Esc", VK.escape]] },
});

export const PROGRAMS: any[] = [
  {
    id: "mines",
    label: "Minesweeper",
    icon: "mines",
    blurb: "USER32 and GDI32 game",
    group: "Games",
    window: true,
    size: [164, 207],
    back: "#808080",
    pad: true,
    assets: { "mines.exe": "mines.exe" },
    args: ["mines.exe"],
    keys: "mines",
    menu: {
      label: "&Game",
      items: [
        ["&New", "F2", VK.f2],
        null,
        ["&Beginner", "1", VK.one, 9],
        ["&Intermediate", "2", VK.two, 16],
        ["&Expert", "3", VK.three, 30],
        null,
        ["E&xit", "Esc", VK.escape],
      ],
      // The board is 16 pixels a column between a 12 and an 8 pixel edge.
      state: (width) => (width - 20) / 16,
    },
  },
  {
    id: "doom",
    label: "DOOM",
    icon: "doom",
    blurb: "1993 DOOM Shareware (Win32 + waveOut)",
    group: "Games",
    window: true,
    size: [320, 200],
    scale: 2,
    tab: true,
    assets: { "doom.exe": "doom.exe", "doom1.wad": "doom1.wad" },
    args: ["doom.exe"],
    menu: {
      label: "&Game",
      items: [
        ["&Menu / Pause", "Esc", VK.escape],
        ["&Map", "Tab", VK.tab],
        null,
        ["&Fire (Ctrl / Click)", "Ctrl", VK.ctrl],
        ["&Use / Open (Space)", "Space", VK.space],
      ],
    },
  },
  {
    id: "skifree",
    label: "SkiFree",
    icon: "skifree",
    blurb: "Chris Pirih's 1991 Win32 skiing classic",
    group: "Games",
    window: true,
    assets: { "ski32.exe": "ski32.exe" },
    args: ["ski32.exe"],
    menu: {
      label: "&Game",
      items: [["&New", "F2", VK.f2], ["&Pause", "F3", VK.f3], null, ["E&xit", "Esc", VK.escape]],
    },
  },
  gameBoy("2048.gb", "2048", "game-2048", "Game Boy ROM in an emulator .exe"),
  gameBoy("tobu.gb", "Tobu Tobu Girl", "tobu", "Game Boy ROM in an emulator .exe"),
  gameBoy("libbet.gb", "Libbet", "libbet", "Game Boy ROM in an emulator .exe"),
  {
    id: "tcc",
    label: "Tiny C Compiler",
    icon: "tcc",
    blurb: "Edit C, compile and run it here",
    group: "Tools",
    zips: ["tcc-0.9.27-win32-bin.zip"],
    args: ["tcc/tcc.exe", "-run", "C:\\main.c"],
    sourceName: "main.c",
    sources: { "primes.c (console)": PRIMES_C, "ball.c (window)": WINDOW_C },
    note: "Compiles to memory with TCC 0.9.27 and runs the result.",
  },
  {
    id: "sqlite",
    label: "SQLite",
    icon: "sqlite",
    blurb: "Edit SQL and run the shell on it",
    group: "Tools",
    zips: ["sqlite-shell-win32-x86-3071700.zip"],
    args: ["sqlite3.exe", "-batch", "-init", "C:\\query.sql", ":memory:", ".exit"],
    sourceName: "query.sql",
    sources: { "query.sql": QUERY_SQL },
    note: "Runs in the SQLite 3.7.17 shell on an in-memory database.",
  },
  {
    id: "plasma",
    label: "Plasma",
    icon: "plasma",
    blurb: "DIB section and waveOut sound",
    group: "Demos",
    window: true,
    size: [480, 320],
    assets: { "plasma.exe": "plasma.exe" },
    args: ["plasma.exe"],
    menu: { label: "&Demo", items: [["E&xit", "Esc", VK.escape]] },
  },
  {
    id: "badapple",
    label: "Bad Apple!!",
    icon: "badapple",
    blurb: "30 FPS shadow-art video and IMA-ADPCM audio",
    group: "Demos",
    window: true,
    size: [240, 180],
    assets: { "badapple.exe": "badapple.exe" },
    zips: ["badapple.zip"],
    args: ["badapple.exe"],
    menu: {
      label: "&Demo",
      items: [
        ["&Pause / Resume", "Space", VK.space],
        ["Seek -10s", "Left", VK.left],
        ["Seek +10s", "Right", VK.right],
        ["&Restart", "R", VK.r],
        null,
        ["Next &theme", "C", VK.c],
        ["&Invert colors", "I", VK.i],
        null,
        ["E&xit", "Esc", VK.escape],
      ],
    },
  },
  {
    id: "tunnel",
    label: "Tunnel",
    icon: "tunnel",
    blurb: "3D warped texture wormhole and techno synth",
    group: "Demos",
    window: true,
    size: [240, 160],
    assets: { "tunnel.exe": "tunnel.exe" },
    args: ["tunnel.exe"],
    menu: {
      label: "&Demo",
      items: [["Next &texture", "Space", VK.space], ["Toggle &turbo", "S", VK.s], null, ["E&xit", "Esc", VK.escape]],
    },
  },
  {
    id: "voxel",
    label: "Voxel Space",
    icon: "voxel",
    blurb: "Comanche-style 3D terrain flyover and synth pad",
    group: "Demos",
    window: true,
    size: [240, 160],
    assets: { "voxel.exe": "voxel.exe" },
    args: ["voxel.exe"],
    menu: {
      label: "&Demo",
      items: [["Next &biome", "Space", VK.space], ["Toggle &autopilot", "M", VK.m], null, ["E&xit", "Esc", VK.escape]],
    },
  },
  {
    id: "fire3d",
    label: "Fire & 3D",
    icon: "fire3d",
    blurb: "Doom inferno and lit 3D torus / polyhedra",
    group: "Demos",
    window: true,
    size: [240, 160],
    assets: { "fire3d.exe": "fire3d.exe" },
    args: ["fire3d.exe"],
    menu: {
      label: "&Demo",
      items: [
        ["Next 3D &object", "Space", VK.space],
        ["Next &fire palette", "F", VK.f],
        ["Toggle &wireframe", "W", VK.w],
        null,
        ["E&xit", "Esc", VK.escape],
      ],
    },
  },
  {
    id: "holiday",
    label: "Holiday Island",
    icon: "run",
    blurb: "Delphi Win32 launcher (holidaydecomp)",
    group: "Demos",
    window: true,
    size: [800, 642],
    assets: { "HolidayIslandLauncher.exe": "HolidayIslandLauncher.exe" },
    args: ["HolidayIslandLauncher.exe"],
  },
  {
    id: "demo",
    label: "Console demo",
    icon: "console",
    blurb: "KERNEL32 calls, printed as a table",
    group: "Demos",
    assets: { "demo.exe": "demo.exe" },
    args: ["demo.exe"],
  },
];

export const programById = (id) => PROGRAMS.find((p) => p.id === id);

const baseName = (path) => path.slice(path.lastIndexOf("/") + 1);

/** What a file added by the visitor runs as, or null for a plain file. */
export function programForFile(path: string) {
  const guest = path.replace("/drive_c/", "");
  const dosPath = `C:\\${guest.replaceAll("/", "\\")}`;
  const own = { id: `file:${path}`, label: baseName(guest), user: true, tab: true, path };
  if (/\.exe$/i.test(guest)) return { ...own, icon: "exe", args: [guest] };
  if (/\.bat$|\.cmd$/i.test(guest)) return { ...own, icon: "console", args: [guest] };
  if (/\.gbc?$/i.test(guest)) {
    const { pad, keys, menu, window, size } = programById("tobu");
    return {
      ...own,
      icon: "gb",
      window,
      size,
      pad,
      keys,
      menu,
      assets: { "gbemu.exe": "gbemu.exe" },
      args: ["gbemu.exe", dosPath],
    };
  }
  if (/\.wad$/i.test(guest)) {
    const { window, size, scale, menu } = programById("doom");
    const isIwad = /^(doom1?|doom2|doomu|plutonia|tnt)\.wad$/i.test(baseName(guest));
    return {
      ...own,
      icon: "doom",
      window,
      size,
      scale,
      menu,
      assets: isIwad ? { "doom.exe": "doom.exe" } : { "doom.exe": "doom.exe", "doom1.wad": "doom1.wad" },
      args: isIwad ? ["doom.exe"] : ["doom.exe", "-file", dosPath],
    };
  }
  if (/\.c$/i.test(guest)) {
    return {
      ...own,
      icon: "tcc",
      zips: ["tcc-0.9.27-win32-bin.zip"],
      args: ["tcc/tcc.exe", "-run", dosPath],
    };
  }
  if (/\.sql$/i.test(guest)) {
    return {
      ...own,
      icon: "sqlite",
      zips: ["sqlite-shell-win32-x86-3071700.zip"],
      args: ["sqlite3.exe", "-batch", "-init", dosPath, ":memory:", ".exit"],
    };
  }
  return null;
}

/** Desktop icon descriptor for any file added by the visitor (runnable or plain data). */
export function desktopFileItem(path: string) {
  const runnable = programForFile(path);
  if (runnable) return runnable;
  const guest = path.replace("/drive_c/", "");
  const icon = /\.dll$/i.test(guest) ? "dll" : "document";
  return { id: `file:${path}`, label: baseName(guest), icon, user: true, data: true, path, blurb: "File in C:\\" };
}
