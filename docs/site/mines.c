/*
 * Minesweeper for the browser demo, on plain USER32 and GDI32.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -Os -fno-builtin -nostdlib -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/mines.c -o mines.exe
 * Mouse: left digs, right flags, the face starts over. Keys: arrows move,
 * Z or Space digs, X flags, Enter starts over, Esc quits.
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#define COLS 9
#define ROWS 9
#define MINES 10
#define CELL 16
#define LEFT 8
#define TOP 40
#define WIDTH (2 * LEFT + COLS * CELL)
#define HEIGHT (TOP + ROWS * CELL + 8)
#define FACE_X (WIDTH / 2 - 12)
#define FACE_Y 8

enum { MINE = 1, OPEN = 2, FLAG = 4 };
enum { READY, PLAYING, WON, LOST };

static unsigned char field[ROWS][COLS];
static int state, flags, opened, seconds, cur_x = COLS / 2, cur_y = ROWS / 2;
static DWORD seed;

static const COLORREF digit_color[9] = {
    RGB(0, 0, 0),     RGB(0, 0, 255), RGB(0, 128, 0),   RGB(255, 0, 0), RGB(0, 0, 128),
    RGB(128, 0, 0),   RGB(0, 128, 128), RGB(0, 0, 0),   RGB(128, 128, 128)
};

static int inside(int x, int y) {
    return x >= 0 && x < COLS && y >= 0 && y < ROWS;
}

static int neighbours(int x, int y) {
    int dx, dy, n = 0;
    for (dy = -1; dy <= 1; dy++)
        for (dx = -1; dx <= 1; dx++)
            if (inside(x + dx, y + dy) && (field[y + dy][x + dx] & MINE)) n++;
    return n;
}

static void new_game(void) {
    int x, y;
    for (y = 0; y < ROWS; y++)
        for (x = 0; x < COLS; x++) field[y][x] = 0;
    state = READY;
    flags = opened = seconds = 0;
}

/* Mines are laid by the first dig, which is therefore always safe. */
static void lay_mines(int safe_x, int safe_y) {
    int left = MINES;
    seed ^= GetTickCount();
    while (left > 0) {
        int at, x, y;
        seed = seed * 1103515245u + 12345u;
        at = (int)((seed >> 16) % (ROWS * COLS));
        x = at % COLS;
        y = at / COLS;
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
    if (neighbours(x, y)) return;
    for (dy = -1; dy <= 1; dy++)
        for (dx = -1; dx <= 1; dx++) open_cell(x + dx, y + dy);
}

static void dig(int x, int y) {
    if (state > PLAYING || (field[y][x] & (OPEN | FLAG))) return;
    if (state == READY) {
        lay_mines(x, y);
        state = PLAYING;
    }
    if (field[y][x] & MINE) {
        field[y][x] |= OPEN;
        state = LOST;
        return;
    }
    open_cell(x, y);
    if (opened == ROWS * COLS - MINES) state = WON;
}

static void toggle_flag(int x, int y) {
    if (state > PLAYING || (field[y][x] & OPEN)) return;
    field[y][x] ^= FLAG;
    flags += (field[y][x] & FLAG) ? 1 : -1;
}

static void fill(HDC dc, int x, int y, int w, int h, COLORREF color) {
    RECT r;
    HBRUSH brush = CreateSolidBrush(color);
    SetRect(&r, x, y, x + w, y + h);
    FillRect(dc, &r, brush);
    DeleteObject(brush);
}

static void bevel(HDC dc, int x, int y, int w, int h, int depth, int sunken) {
    COLORREF light = sunken ? RGB(128, 128, 128) : RGB(255, 255, 255);
    COLORREF dark = sunken ? RGB(255, 255, 255) : RGB(128, 128, 128);
    fill(dc, x, y, w, depth, light);
    fill(dc, x, y, depth, h, light);
    fill(dc, x, y + h - depth, w, depth, dark);
    fill(dc, x + w - depth, y, depth, h, dark);
}

/* Three seven-segment digits, 11 by 21 pixels each. */
static void draw_number(HDC dc, int x, int y, int value) {
    static const unsigned char segments[10] = { 0x77, 0x24, 0x5D, 0x6D, 0x2E, 0x6B, 0x7B, 0x25, 0x7F, 0x6F };
    static const signed char box[7][4] = {
        { 2, 1, 7, 2 }, { 1, 2, 2, 8 }, { 8, 2, 2, 8 }, { 2, 9, 7, 2 },
        { 1, 11, 2, 8 }, { 8, 11, 2, 8 }, { 2, 18, 7, 2 }
    };
    int place, s, divisor = 100;
    fill(dc, x, y, 35, 21, RGB(0, 0, 0));
    value = value < 0 ? 0 : value > 999 ? 999 : value;
    for (place = 0; place < 3; place++, divisor /= 10) {
        unsigned char on = segments[value / divisor % 10];
        for (s = 0; s < 7; s++)
            fill(dc, x + 1 + place * 11 + box[s][0], y + box[s][1], box[s][2], box[s][3],
                 (on >> s) & 1 ? RGB(255, 0, 0) : RGB(64, 0, 0));
    }
}

static void draw_face(HDC dc) {
    HBRUSH yellow = CreateSolidBrush(RGB(255, 255, 0));
    HGDIOBJ old = SelectObject(dc, yellow);
    int x = FACE_X, y = FACE_Y;
    bevel(dc, x, y, 24, 24, 2, 0);
    Ellipse(dc, x + 4, y + 4, x + 20, y + 20);
    SelectObject(dc, old);
    DeleteObject(yellow);
    if (state == WON) {
        fill(dc, x + 6, y + 9, 12, 2, 0);
        fill(dc, x + 7, y + 10, 4, 2, 0);
        fill(dc, x + 13, y + 10, 4, 2, 0);
    } else {
        fill(dc, x + 8, y + 9, 2, 2, 0);
        fill(dc, x + 14, y + 9, 2, 2, 0);
    }
    fill(dc, x + 9, y + 15, 6, 1, 0);
    fill(dc, x + 8, y + (state == LOST ? 16 : 14), 1, 1, 0);
    fill(dc, x + 15, y + (state == LOST ? 16 : 14), 1, 1, 0);
}

static void draw_cell(HDC dc, int col, int row) {
    int x = LEFT + col * CELL, y = TOP + row * CELL;
    unsigned char cell = field[row][col];
    int show_mine = state == LOST && (cell & MINE) && !(cell & FLAG);
    if ((cell & OPEN) || show_mine) {
        fill(dc, x, y, CELL, CELL, RGB(128, 128, 128));
        fill(dc, x + 1, y + 1, CELL - 1, CELL - 1, (cell & MINE) && (cell & OPEN) ? RGB(255, 0, 0) : RGB(192, 192, 192));
        if (cell & MINE) {
            fill(dc, x + 5, y + 5, 7, 7, 0);
            fill(dc, x + 8, y + 3, 1, 11, 0);
            fill(dc, x + 3, y + 8, 11, 1, 0);
            fill(dc, x + 6, y + 6, 2, 2, RGB(255, 255, 255));
        } else {
            int n = neighbours(col, row);
            if (n) {
                char text = (char)('0' + n);
                RECT r;
                SetTextColor(dc, digit_color[n]);
                SetRect(&r, x + 1, y + 1, x + CELL, y + CELL);
                DrawTextA(dc, &text, 1, &r, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
                /* A second pass one pixel over makes the thin face bold. */
                OffsetRect(&r, 1, 0);
                DrawTextA(dc, &text, 1, &r, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
            }
        }
    } else {
        bevel(dc, x, y, CELL, CELL, 2, 0);
        if (cell & FLAG) {
            fill(dc, x + 5, y + 3, 4, 5, RGB(255, 0, 0));
            fill(dc, x + 9, y + 3, 1, 8, 0);
            fill(dc, x + 6, y + 11, 6, 2, 0);
            if (state == LOST && !(cell & MINE)) fill(dc, x + 3, y + 7, 10, 2, 0);
        }
    }
    if (col == cur_x && row == cur_y && state <= PLAYING) {
        fill(dc, x + 2, y + 2, CELL - 4, 1, RGB(0, 0, 128));
        fill(dc, x + 2, y + CELL - 3, CELL - 4, 1, RGB(0, 0, 128));
        fill(dc, x + 2, y + 2, 1, CELL - 4, RGB(0, 0, 128));
        fill(dc, x + CELL - 3, y + 2, 1, CELL - 4, RGB(0, 0, 128));
    }
}

/* Drawn off screen and copied once, so no half-drawn board is ever shown. */
static void paint(HWND hwnd) {
    PAINTSTRUCT ps;
    HDC screen = BeginPaint(hwnd, &ps);
    HDC dc = CreateCompatibleDC(screen);
    HBITMAP bitmap = CreateCompatibleBitmap(screen, WIDTH, HEIGHT);
    HGDIOBJ old = SelectObject(dc, bitmap);
    int x, y;
    SetBkMode(dc, TRANSPARENT);
    fill(dc, 0, 0, WIDTH, HEIGHT, RGB(192, 192, 192));
    bevel(dc, 0, 0, WIDTH, HEIGHT, 2, 0);
    bevel(dc, LEFT - 2, 4, WIDTH - 2 * LEFT + 4, 32, 2, 1);
    bevel(dc, LEFT - 2, TOP - 2, COLS * CELL + 4, ROWS * CELL + 4, 2, 1);
    draw_number(dc, LEFT + 4, 10, MINES - flags);
    draw_number(dc, WIDTH - LEFT - 39, 10, seconds);
    draw_face(dc);
    for (y = 0; y < ROWS; y++)
        for (x = 0; x < COLS; x++) draw_cell(dc, x, y);
    BitBlt(screen, 0, 0, WIDTH, HEIGHT, dc, 0, 0, SRCCOPY);
    SelectObject(dc, old);
    DeleteObject(bitmap);
    DeleteDC(dc);
    EndPaint(hwnd, &ps);
}

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    int px = (short)LOWORD(lp), py = (short)HIWORD(lp);
    int on_board = px >= LEFT && py >= TOP && inside((px - LEFT) / CELL, (py - TOP) / CELL);
    switch (msg) {
    case WM_PAINT:
        paint(hwnd);
        return 0;
    case WM_TIMER:
        if (state != PLAYING) return 0;
        seconds++;
        break;
    case WM_LBUTTONDOWN:
    case WM_RBUTTONDOWN:
        if (on_board) {
            cur_x = (px - LEFT) / CELL;
            cur_y = (py - TOP) / CELL;
            if (msg == WM_LBUTTONDOWN) dig(cur_x, cur_y);
            else toggle_flag(cur_x, cur_y);
        } else if (px >= FACE_X && px < FACE_X + 24 && py >= FACE_Y && py < FACE_Y + 24) {
            new_game();
        }
        break;
    case WM_KEYDOWN:
        switch (wp) {
        case VK_LEFT: cur_x = (cur_x + COLS - 1) % COLS; break;
        case VK_RIGHT: cur_x = (cur_x + 1) % COLS; break;
        case VK_UP: cur_y = (cur_y + ROWS - 1) % ROWS; break;
        case VK_DOWN: cur_y = (cur_y + 1) % ROWS; break;
        case 'Z':
        case VK_SPACE: dig(cur_x, cur_y); break;
        case 'X': toggle_flag(cur_x, cur_y); break;
        case VK_RETURN: new_game(); break;
        case VK_ESCAPE: DestroyWindow(hwnd); return 0;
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

void __stdcall WinMainCRTStartup(void);

void __stdcall WinMainCRTStartup(void) {
    static WNDCLASSA wc;
    HWND hwnd;
    MSG msg;
    wc.lpfnWndProc = wndproc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "ZineMines";
    RegisterClassA(&wc);
    new_game();
    hwnd = CreateWindowExA(0, "ZineMines", "Minesweeper", WS_POPUP | WS_VISIBLE, 0, 0, WIDTH, HEIGHT,
                           NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) ExitProcess(1);
    SetTimer(hwnd, 1, 1000, NULL);
    InvalidateRect(hwnd, NULL, FALSE);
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
