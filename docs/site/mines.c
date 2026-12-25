/*
 * Minesweeper for the browser demo, on plain USER32 and GDI32, in the metrics
 * of the Windows 2000 game: 16 pixel cells, 13 by 23 digits, a 24 pixel face.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -Os -fno-builtin -nostdlib -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/mines.c -o mines.exe
 * Mouse: left digs, right flags, both or the middle button open the neighbours
 * of a number, the face starts over. Keys: arrows move, Z or Space digs, X
 * flags, Enter or F2 starts over, 1 to 3 pick the level, Esc quits.
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#define CELL 16
#define LEFT 12
#define TOP 55
#define RIGHT 8
#define BOTTOM 8
#define MAX_COLS 30
#define MAX_ROWS 16
#define MAX_WIDTH (LEFT + MAX_COLS * CELL + RIGHT)
#define MAX_HEIGHT (TOP + MAX_ROWS * CELL + BOTTOM)
#define LED_Y 16
#define FACE_Y 16
#define STYLE (WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX)

/* Pixels of a 32bpp DIB: 0x00RRGGBB. */
#define FACE 0xC0C0C0u
#define SHADOW 0x808080u
#define WHITE 0xFFFFFFu
#define RED 0xFF0000u

enum { MINE = 1, OPEN = 2, FLAG = 4 };
enum { READY, PLAYING, WON, LOST };
enum { NOTHING, DIG, CHORD, RESTART };
enum { ID_NEW = 1, ID_EXIT, ID_ABOUT, ID_LEVEL };

static const struct { int cols, rows, mines; const char *name; } levels[3] = {
    { 9, 9, 10, "&Beginner\t1" }, { 16, 16, 40, "&Intermediate\t2" }, { 30, 16, 99, "&Expert\t3" }
};

static unsigned char field[MAX_ROWS][MAX_COLS];
static DWORD pixels[MAX_WIDTH * MAX_HEIGHT];
static int level, cols, rows, mines, width, height;
static int state, flags, opened, seconds, cur_x, cur_y;
static int show_cursor;            /* the keys were used last */
static int held, hot_x, hot_y;     /* what a held button will do, and the cell under it */
static int hot_face;
static DWORD seed;
static HWND window;

/* Pixel art: one character per pixel as in ink(), '/' ends a row. */
static const char *const digits[8] = {
    "...###.../..####.../.#####.../...###.../...###.../...###.../...###.../...###.../.#######./.#######.",
    ".#######./#########/###...###/......###/....####./..#####../#####..../###....../#########/#########",
    "########./#########/......###/......###/..######./..######./......###/......###/#########/########.",
    "...######/..#######/.###..###/.###..###/###...###/#########/#########/......###/......###/......###",
    "#########/#########/###....../###....../########./#########/......###/......###/#########/########.",
    ".#######./########./###....../###....../########./#########/###...###/###...###/#########/.#######.",
    "#########/#########/......###/.....####/.....###./....####./....###../...####../...###.../...###...",
    ".#######./#########/###...###/###...###/.#######./.#######./###...###/###...###/#########/.#######."
};
static const DWORD digit_color[8] = {
    0x0000FF, 0x008000, 0xFF0000, 0x000080, 0x800000, 0x008080, 0x000000, 0x808080
};
static const char mine_art[] =
    "......#....../......#....../..#.#####.#../...#######.../..##ww#####../..##ww#####../"
    "#############/..#########../..########d../...######d.../..#.###dd.#../......#....../......#......";
static const char flag_art[] =
    "...rr#../.rrrr#../rrrrr#../.rrrr#../...rr#../.....#../.....#../...####./.#######/.#######";
static const char cross_art[] =
    "rr.........rr/rrr.......rrr/.rrr.....rrr./..rrr...rrr../...rrr.rrr.../....rrrrr..../.....rrr...../"
    "....rrrrr..../...rrr.rrr.../..rrr...rrr../.rrr.....rrr./rrr.......rrr/rr.........rr";
static const char face_art[] =
    ".....#######...../...##yyyyyyy##.../..#yyyyyyyyyyy#../.#yyyyyyyyyyyyo#./.#yyyyyyyyyyyyo#./"
    "#yyyyyyyyyyyyyyo#/#yyyyyyyyyyyyyyo#/#yyyyyyyyyyyyyyo#/#yyyyyyyyyyyyyyo#/#yyyyyyyyyyyyyyo#/"
    "#yyyyyyyyyyyyyyo#/#yyyyyyyyyyyyyyo#/.#yyyyyyyyyyyyo#./.#yyyyyyyyyyyoo#./..#yyyyyyyyooo#../"
    "...##ooooooo##.../.....#######.....";
/* Eyes and mouth for the 11 by 9 pixels in the middle of the face. */
static const char smile_art[] =
    "/..##...##../..##...##..////.#.......#./..#.....#../...#####...";
static const char gasp_art[] =
    "/..##...##../..##...##..///....###..../...#ooo#.../...#ooo#.../....###....";
static const char shades_art[] =
    "/###########/.#w##.#w##./.####.####./..##...##..//.#.......#./..#.....#../...#####...";
static const char dead_art[] =
    ".#.#...#.#./..#.....#../.#.#...#.#.///...#####.../..#.....#../.#.......#.";

static int inside(int x, int y) {
    return x >= 0 && x < cols && y >= 0 && y < rows;
}

static int neighbours(int x, int y, int what) {
    int dx, dy, n = 0;
    for (dy = -1; dy <= 1; dy++)
        for (dx = -1; dx <= 1; dx++)
            if (inside(x + dx, y + dy) && (field[y + dy][x + dx] & what)) n++;
    return n;
}

static void new_game(void) {
    int x, y;
    for (y = 0; y < rows; y++)
        for (x = 0; x < cols; x++) field[y][x] = 0;
    state = READY;
    flags = opened = seconds = 0;
    KillTimer(window, 1);
}

static void set_level(int n) {
    RECT r;
    level = n;
    cols = levels[n].cols;
    rows = levels[n].rows;
    mines = levels[n].mines;
    width = LEFT + cols * CELL + RIGHT;
    height = TOP + rows * CELL + BOTTOM;
    cur_x = cols / 2;
    cur_y = rows / 2;
    new_game();
    if (!window) return;
    CheckMenuRadioItem(GetMenu(window), ID_LEVEL, ID_LEVEL + 2, (UINT)(ID_LEVEL + n), MF_BYCOMMAND);
    SetRect(&r, 0, 0, width, height);
    AdjustWindowRect(&r, STYLE, TRUE);
    SetWindowPos(window, NULL, 0, 0, r.right - r.left, r.bottom - r.top, SWP_NOMOVE | SWP_NOZORDER);
}

/* Mines are laid by the first dig, which is therefore always safe. */
static void lay_mines(int safe_x, int safe_y) {
    int left = mines;
    seed ^= GetTickCount();
    while (left > 0) {
        int at, x, y;
        seed = seed * 1103515245u + 12345u;
        at = (int)((seed >> 16) % (DWORD)(rows * cols));
        x = at % cols;
        y = at / cols;
        if ((field[y][x] & MINE) || (x == safe_x && y == safe_y)) continue;
        field[y][x] |= MINE;
        left--;
    }
}

/* Recursion is at most one level per cell. */
static void open_cell(int x, int y) {
    int dx, dy;
    if (!inside(x, y) || (field[y][x] & (OPEN | FLAG))) return;
    field[y][x] |= OPEN;
    opened++;
    if (neighbours(x, y, MINE)) return;
    for (dy = -1; dy <= 1; dy++)
        for (dx = -1; dx <= 1; dx++) open_cell(x + dx, y + dy);
}

/* The rest of the mines get their flags with the last safe cell. */
static void dig(int x, int y) {
    if (state > PLAYING || !inside(x, y) || (field[y][x] & (OPEN | FLAG))) return;
    if (state == READY) {
        lay_mines(x, y);
        state = PLAYING;
        seconds = 1;
        SetTimer(window, 1, 1000, NULL);
    }
    if (field[y][x] & MINE) {
        field[y][x] |= OPEN;
        state = LOST;
    } else {
        open_cell(x, y);
        if (opened < rows * cols - mines) return;
        state = WON;
        flags = mines;
        for (y = 0; y < rows; y++)
            for (x = 0; x < cols; x++)
                if (field[y][x] & MINE) field[y][x] |= FLAG;
    }
    KillTimer(window, 1);
}

/* Digs around an open number that has all its flags. */
static void chord(int x, int y) {
    int dx, dy;
    if (!inside(x, y) || !(field[y][x] & OPEN) || neighbours(x, y, FLAG) != neighbours(x, y, MINE)) return;
    for (dy = -1; dy <= 1; dy++)
        for (dx = -1; dx <= 1; dx++) dig(x + dx, y + dy);
}

static void toggle_flag(int x, int y) {
    if (state > PLAYING || (field[y][x] & OPEN)) return;
    field[y][x] ^= FLAG;
    flags += (field[y][x] & FLAG) ? 1 : -1;
}

static void fill(int x, int y, int w, int h, DWORD color) {
    DWORD *row = pixels + y * width + x;
    int i;
    for (; h > 0; h--, row += width)
        for (i = 0; i < w; i++) row[i] = color;
}

/* The two corners where light meets dark keep the color under them. */
static void bevel(int x, int y, int w, int h, int depth, DWORD light, DWORD dark) {
    int i;
    for (i = 0; i < depth; i++, x++, y++, w -= 2, h -= 2) {
        fill(x, y, w - 1, 1, light);
        fill(x, y, 1, h - 1, light);
        fill(x + 1, y + h - 1, w - 1, 1, dark);
        fill(x + w - 1, y + 1, 1, h - 1, dark);
    }
}

static DWORD ink(char c, DWORD color) {
    switch (c) {
    case 'd': return 0x404040;
    case 'o': return 0xC0C000;
    case 'r': return RED;
    case 'w': return WHITE;
    case 'y': return 0xFFFF00;
    default: return color;
    }
}

/* Draws pixel art, its '#' in `color`. */
static void draw_art(int x, int y, const char *art, DWORD color) {
    DWORD *row = pixels + y * width + x, *at = row;
    for (; *art; art++) {
        if (*art == '/') {
            at = row += width;
            continue;
        }
        if (*art != '.') *at = ink(*art, color);
        at++;
    }
}

/* One pixel of a display; an unlit segment is a dark dither. */
static void led_pixel(int x, int y, int lit) {
    pixels[y * width + x] = lit ? RED : ((x + y) & 1) ? 0x700000 : 0;
}

/* Three seven-segment digits, 13 by 23 pixels each, with mitred segments. */
static void draw_number(int x, int value) {
    /* Bits: top, upper left, upper right, middle, lower left, lower right, bottom. */
    static const unsigned char segments[11] = {
        0x77, 0x24, 0x5D, 0x6D, 0x2E, 0x6B, 0x7B, 0x25, 0x7F, 0x6F, 0x08
    };
    int glyph[3], place, i, k;
    int number = value < 0 ? -value : value;
    if (number > 999) number = 999;
    glyph[0] = value < 0 ? 10 : number / 100;
    glyph[1] = number / 10 % 10;
    glyph[2] = number % 10;
    bevel(x - 1, LED_Y - 1, 41, 25, 1, SHADOW, WHITE);
    fill(x, LED_Y, 39, 23, 0);
    for (place = 0; place < 3; place++, x += 13) {
        int on = segments[glyph[place]];
        for (i = 0; i < 3; i++) {
            for (k = 2 + i; k <= 10 - i; k++) {
                led_pixel(x + k, LED_Y + 1 + i, on & 1);
                led_pixel(x + k, LED_Y + 21 - i, on & 64);
                led_pixel(x + 1 + i, LED_Y + k, on & 2);
                led_pixel(x + 11 - i, LED_Y + k, on & 4);
                led_pixel(x + 1 + i, LED_Y + 10 + k, on & 16);
                led_pixel(x + 11 - i, LED_Y + 10 + k, on & 32);
            }
            for (k = 4 - (i & 1); k <= 8 + (i & 1); k++) led_pixel(x + k, LED_Y + 10 + i, on & 8);
        }
    }
}

static int face_left(void) {
    return (width - 24) / 2;
}

static void draw_face(void) {
    int x = face_left(), down = held == RESTART && hot_face;
    const char *mood = state == WON ? shades_art : state == LOST ? dead_art
        : held == DIG || held == CHORD ? gasp_art : smile_art;
    bevel(x - 1, FACE_Y - 1, 26, 26, 1, SHADOW, SHADOW);
    fill(x, FACE_Y, 24, 24, FACE);
    if (down) {
        fill(x, FACE_Y, 24, 1, SHADOW);
        fill(x, FACE_Y, 1, 24, SHADOW);
    } else {
        bevel(x, FACE_Y, 24, 24, 2, WHITE, SHADOW);
    }
    draw_art(x + 3 + down, FACE_Y + 3 + down, face_art, 0);
    draw_art(x + 6 + down, FACE_Y + 8 + down, mood, 0);
}

/* Whether a held button shows this closed cell pushed in. */
static int is_pushed(int col, int row) {
    int dx = col - hot_x, dy = row - hot_y;
    if (held == DIG) return dx == 0 && dy == 0;
    return held == CHORD && dx >= -1 && dx <= 1 && dy >= -1 && dy <= 1;
}

/* The dotted focus rectangle, inside the bevel of a closed cell. */
static void draw_focus(int x, int y, int open) {
    int from = open ? 1 : 2, to = open ? 15 : 13, i;
    for (i = from; i <= to; i++) {
        if (i & 1) fill(x + i, y + from, 1, 1, 0), fill(x + from, y + i, 1, 1, 0);
        if ((i + to - from) & 1) fill(x + i, y + to, 1, 1, 0), fill(x + to, y + i, 1, 1, 0);
    }
}

static void draw_cell(int col, int row) {
    int x = LEFT + col * CELL, y = TOP + row * CELL;
    int cell = field[row][col];
    int wrong = state == LOST && (cell & FLAG) && !(cell & MINE);
    int mine = wrong || (state == LOST && (cell & (MINE | FLAG)) == MINE);
    if ((cell & OPEN) || mine || (!(cell & FLAG) && is_pushed(col, row))) {
        int n = (cell & (OPEN | MINE)) == OPEN ? neighbours(col, row, MINE) : 0;
        fill(x, y, CELL, CELL, SHADOW);
        fill(x + 1, y + 1, CELL - 1, CELL - 1, (cell & OPEN) && mine ? RED : FACE);
        if (mine) draw_art(x + 2, y + 2, mine_art, 0);
        if (wrong) draw_art(x + 2, y + 2, cross_art, 0);
        if (n) draw_art(x + 4, y + 3, digits[n - 1], digit_color[n - 1]);
    } else {
        fill(x, y, CELL, CELL, FACE);
        bevel(x, y, CELL, CELL, 2, WHITE, SHADOW);
        if (cell & FLAG) draw_art(x + 4, y + 3, flag_art, 0);
    }
    if (show_cursor && col == cur_x && row == cur_y && state <= PLAYING) draw_focus(x, y, (cell & OPEN) != 0);
}

static void paint(HWND hwnd) {
    static BITMAPINFO info;
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(hwnd, &ps);
    int x, y;
    fill(0, 0, width, height, FACE);
    fill(0, 0, width, 3, WHITE);
    fill(0, 0, 3, height, WHITE);
    bevel(LEFT - 3, 9, cols * CELL + 6, 37, 2, SHADOW, WHITE);
    bevel(LEFT - 3, TOP - 3, cols * CELL + 6, rows * CELL + 6, 3, SHADOW, WHITE);
    draw_number(LEFT + 5, mines - flags);
    draw_number(LEFT + cols * CELL - 5 - 39, seconds);
    draw_face();
    for (y = 0; y < rows; y++)
        for (x = 0; x < cols; x++) draw_cell(x, y);
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    SetDIBitsToDevice(dc, 0, 0, (DWORD)width, (DWORD)height, 0, 0, 0, (UINT)height, pixels, &info, DIB_RGB_COLORS);
    EndPaint(hwnd, &ps);
}

/* Follows the pointer; says whether that changes what a held button shows. */
static int track(LPARAM lp) {
    int px = (short)LOWORD(lp), py = (short)HIWORD(lp);
    int x = px < LEFT ? -9 : (px - LEFT) / CELL, y = py < TOP ? -9 : (py - TOP) / CELL;
    int face = px >= face_left() && px < face_left() + 24 && py >= FACE_Y && py < FACE_Y + 24;
    int moved = x != hot_x || y != hot_y || face != hot_face;
    hot_x = x;
    hot_y = y;
    hot_face = face;
    return moved && held;
}

/* Does what the held button was for, where it is let go. */
static void release(void) {
    int what = held;
    held = NOTHING;
    ReleaseCapture();
    if (what == RESTART && hot_face) new_game();
    if (what == DIG && inside(hot_x, hot_y)) dig(hot_x, hot_y);
    if (what == CHORD) chord(hot_x, hot_y);
}

static int key(HWND hwnd, WPARAM vk) {
    switch (vk) {
    case VK_LEFT: cur_x = (cur_x + cols - 1) % cols; break;
    case VK_RIGHT: cur_x = (cur_x + 1) % cols; break;
    case VK_UP: cur_y = (cur_y + rows - 1) % rows; break;
    case VK_DOWN: cur_y = (cur_y + 1) % rows; break;
    case 'Z':
    case VK_SPACE:
        if (field[cur_y][cur_x] & OPEN) chord(cur_x, cur_y);
        else dig(cur_x, cur_y);
        break;
    case 'X': toggle_flag(cur_x, cur_y); break;
    case VK_F2:
    case VK_RETURN: new_game(); break;
    case '1':
    case '2':
    case '3': set_level((int)vk - '1'); break;
    case VK_ESCAPE: DestroyWindow(hwnd); return 0;
    default: return 0;
    }
    show_cursor = 1;
    return 1;
}

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_PAINT:
        paint(hwnd);
        return 0;
    case WM_TIMER:
        if (state != PLAYING || seconds == 999) return 0;
        seconds++;
        break;
    case WM_MOUSEMOVE:
        /* The button may have been let go outside the window. */
        if (held && !(wp & (MK_LBUTTON | MK_MBUTTON | MK_RBUTTON))) held = NOTHING;
        else if (!track(lp)) return 0;
        break;
    case WM_LBUTTONDOWN:
    case WM_MBUTTONDOWN:
    case WM_RBUTTONDOWN:
        track(lp);
        show_cursor = 0;
        if (hot_face) {
            if (msg == WM_LBUTTONDOWN) held = RESTART;
        } else if (state <= PLAYING) {
            int both = (wp & MK_LBUTTON) && (wp & MK_RBUTTON);
            if (both || msg == WM_MBUTTONDOWN) held = CHORD;
            else if (msg == WM_LBUTTONDOWN) held = DIG;
            else if (inside(hot_x, hot_y)) toggle_flag(hot_x, hot_y);
        }
        if (inside(hot_x, hot_y)) {
            cur_x = hot_x;
            cur_y = hot_y;
        }
        if (held) SetCapture(hwnd);
        break;
    case WM_LBUTTONUP:
    case WM_MBUTTONUP:
    case WM_RBUTTONUP:
        if (!held || (msg == WM_RBUTTONUP && held != CHORD)) return 0;
        track(lp);
        release();
        break;
    case WM_KEYDOWN:
        if (!key(hwnd, wp)) return 0;
        break;
    case WM_COMMAND:
        switch (LOWORD(wp)) {
        case ID_NEW: new_game(); break;
        case ID_EXIT: DestroyWindow(hwnd); return 0;
        case ID_ABOUT:
            MessageBoxA(hwnd, "Minesweeper for the Zine demo.\nLeft digs, right flags, both open around a number.",
                        "About Minesweeper", MB_OK | MB_ICONINFORMATION);
            return 0;
        case ID_LEVEL:
        case ID_LEVEL + 1:
        case ID_LEVEL + 2: set_level(LOWORD(wp) - ID_LEVEL); break;
        default: return 0;
        }
        break;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        return DefWindowProcA(hwnd, msg, wp, lp);
    }
    InvalidateRect(hwnd, NULL, FALSE);
    return 0;
}

static HMENU make_menu(void) {
    HMENU bar = CreateMenu(), game = CreatePopupMenu(), help = CreatePopupMenu();
    int i;
    AppendMenuA(game, MF_STRING, ID_NEW, "&New\tF2");
    AppendMenuA(game, MF_SEPARATOR, 0, NULL);
    for (i = 0; i < 3; i++) AppendMenuA(game, MF_STRING, (UINT_PTR)(ID_LEVEL + i), levels[i].name);
    AppendMenuA(game, MF_SEPARATOR, 0, NULL);
    AppendMenuA(game, MF_STRING, ID_EXIT, "E&xit\tEsc");
    AppendMenuA(help, MF_STRING, ID_ABOUT, "&About Minesweeper...");
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)game, "&Game");
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)help, "&Help");
    return bar;
}

void __stdcall WinMainCRTStartup(void);

void __stdcall WinMainCRTStartup(void) {
    static WNDCLASSA wc;
    RECT r;
    MSG msg;
    wc.lpfnWndProc = wndproc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.hCursor = LoadCursorA(NULL, (LPCSTR)IDC_ARROW);
    wc.lpszClassName = "ZineMines";
    RegisterClassA(&wc);
    set_level(0);
    SetRect(&r, 0, 0, width, height);
    AdjustWindowRect(&r, STYLE, TRUE);
    window = CreateWindowExA(0, "ZineMines", "Minesweeper", STYLE | WS_VISIBLE, CW_USEDEFAULT, CW_USEDEFAULT,
                             r.right - r.left, r.bottom - r.top, NULL, make_menu(), wc.hInstance, NULL);
    if (!window) ExitProcess(1);
    set_level(0);
    InvalidateRect(window, NULL, FALSE);
    while (GetMessageA(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageA(&msg);
    }
    ExitProcess(0);
}

#else

int zine_mines_host_check_stub(void);

int zine_mines_host_check_stub(void) {
    return 0;
}

#endif
