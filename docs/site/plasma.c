/*
 * A plasma over water, with a logo, a sine scroller and a square-wave tune, for
 * the browser demo: 256 colors in a DIB section, copied by GDI32, and sound
 * through waveOut. Most of a frame is drawn four pixels at a time.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -O2 -fno-builtin -nostdlib -lwinmm -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/plasma.c -o plasma.exe
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define W 480
#define H 320
#define EDGE 16              /* columns drawn beside each side of the window */
#define PITCH (W + 2 * EDGE)
#define QUADS (PITCH / 4)
#define SHORE 232            /* the first row of water */
#define MAP_W 768
#define MAP_H 512
#define FRAME_MS 16
#define INTRO_MS 1600        /* the logo slides in before the plasma lights up */
#define THEME_MS 12000
#define RATE 22050
#define STEP (RATE / 8)
#define BUFFERS 4

/*
 * Colors 0 to 111 are the plasma, 112 to 127 the logo and the text. The upper
 * half of the color table repeats the lower one as seen in shade, so setting
 * the high bit of a pixel lays a shadow or water over it.
 */
#define INK 112
#define SHADE 0x80808080u

#define UNIT 12              /* one square of the logo */
#define LOGO_COLS 25
#define LOGO_W ((LOGO_COLS + 1) * UNIT)
#define LOGO_H (8 * UNIT)
#define LOGO_X ((PITCH - LOGO_COLS * UNIT) / 2)
#define LOGO_Y 48
#define GLYPH 24             /* width and height of a letter of the scroller */
#define TEXT_Y 188

static const char *const logo_art[7] = {
    "####### ## ##   ## ######",
    "####### ## ###  ## ######",
    "    ##  ## #### ## ##    ",
    "   ##   ## ####### ##### ",
    "  ##    ## ## #### ##    ",
    "####### ## ##  ### ######",
    "####### ## ##   ## ######"
};

static const char message[] =
    "THIS WINDOWS PROGRAM RUNS IN ZINE, WITHOUT WINDOWS...   256 COLORS IN A DIB SECTION, "
    "A SQUARE WAVE TUNE THROUGH WAVEOUT, NO C RUNTIME...   GREETINGS TO EVERYONE WHO KEEPS "
    "32-BIT PROGRAMS ALIVE...   PRESS ESC TO QUIT...";
#define MESSAGE_W ((int)(sizeof(message) - 1) * GLYPH)

/* 7 by 8 pixels, the high bit unused: ' , - . and then 0 to 9 and A to Z. */
static const unsigned char font[40][8] = {
    { 0x30, 0x30, 0x60, 0x00, 0x00, 0x00, 0x00, 0x00 }, { 0x00, 0x00, 0x00, 0x00, 0x00, 0x30, 0x30, 0x60 },
    { 0x00, 0x00, 0x00, 0x3E, 0x3E, 0x00, 0x00, 0x00 }, { 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x30, 0x30 },
    { 0x3E, 0x7F, 0x67, 0x6F, 0x7B, 0x73, 0x7F, 0x3E }, { 0x1C, 0x3C, 0x3C, 0x0C, 0x0C, 0x0C, 0x3F, 0x3F },
    { 0x7E, 0x7F, 0x03, 0x1F, 0x3E, 0x60, 0x7F, 0x7F }, { 0x7E, 0x7F, 0x03, 0x1F, 0x1F, 0x03, 0x7F, 0x7E },
    { 0x66, 0x66, 0x66, 0x7F, 0x7F, 0x06, 0x06, 0x06 }, { 0x7F, 0x7F, 0x60, 0x7E, 0x3F, 0x03, 0x7F, 0x7E },
    { 0x3F, 0x7F, 0x60, 0x7E, 0x7F, 0x63, 0x7F, 0x3E }, { 0x7F, 0x7F, 0x07, 0x0E, 0x1C, 0x18, 0x18, 0x18 },
    { 0x3E, 0x7F, 0x63, 0x3E, 0x7F, 0x63, 0x7F, 0x3E }, { 0x3E, 0x7F, 0x63, 0x7F, 0x3F, 0x03, 0x7F, 0x7E },
    { 0x3E, 0x7F, 0x63, 0x63, 0x7F, 0x63, 0x63, 0x63 }, { 0x7E, 0x7F, 0x63, 0x7E, 0x63, 0x63, 0x7F, 0x7E },
    { 0x3F, 0x7F, 0x60, 0x60, 0x60, 0x60, 0x7F, 0x3F }, { 0x7E, 0x7F, 0x63, 0x63, 0x63, 0x63, 0x7F, 0x7E },
    { 0x7F, 0x7F, 0x60, 0x7C, 0x60, 0x60, 0x7F, 0x7F }, { 0x7F, 0x7F, 0x60, 0x7C, 0x7C, 0x60, 0x60, 0x60 },
    { 0x3F, 0x7F, 0x60, 0x60, 0x6F, 0x63, 0x7F, 0x3F }, { 0x63, 0x63, 0x63, 0x7F, 0x7F, 0x63, 0x63, 0x63 },
    { 0x1E, 0x1E, 0x0C, 0x0C, 0x0C, 0x0C, 0x1E, 0x1E }, { 0x0F, 0x0F, 0x03, 0x03, 0x63, 0x63, 0x7F, 0x3E },
    { 0x63, 0x66, 0x6C, 0x78, 0x7C, 0x6E, 0x67, 0x63 }, { 0x60, 0x60, 0x60, 0x60, 0x60, 0x60, 0x7F, 0x7F },
    { 0x63, 0x77, 0x7F, 0x6B, 0x6B, 0x63, 0x63, 0x63 }, { 0x63, 0x73, 0x7B, 0x7F, 0x6F, 0x67, 0x63, 0x63 },
    { 0x3E, 0x7F, 0x63, 0x63, 0x63, 0x63, 0x7F, 0x3E }, { 0x7E, 0x7F, 0x63, 0x63, 0x7F, 0x7E, 0x60, 0x60 },
    { 0x3E, 0x7F, 0x63, 0x63, 0x6B, 0x6F, 0x7E, 0x3B }, { 0x7E, 0x7F, 0x63, 0x63, 0x7E, 0x6E, 0x67, 0x63 },
    { 0x3F, 0x7F, 0x60, 0x7E, 0x3F, 0x03, 0x7F, 0x7E }, { 0x7F, 0x7F, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C },
    { 0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x7F, 0x3E }, { 0x63, 0x63, 0x63, 0x63, 0x63, 0x36, 0x1C, 0x08 },
    { 0x63, 0x63, 0x63, 0x6B, 0x6B, 0x7F, 0x77, 0x63 }, { 0x63, 0x77, 0x3E, 0x1C, 0x1C, 0x3E, 0x77, 0x63 },
    { 0x63, 0x63, 0x77, 0x3E, 0x1C, 0x18, 0x18, 0x18 }, { 0x7F, 0x7F, 0x07, 0x0E, 0x1C, 0x38, 0x7F, 0x7F },
};

/* The colors a theme cycles through, back to the first, as 0x00RRGGBB. */
static const DWORD themes[4][8] = {
    { 0x04102C, 0x0A246A, 0x1E5096, 0x3A8CC8, 0xA6E0F4, 0x3AA0C0, 0x145C8C, 0x082850 },
    { 0x0A1804, 0x2C4C04, 0x5C8408, 0x9CC41C, 0xE8F8B0, 0x58B048, 0x147048, 0x083428 },
    { 0x200818, 0x68103C, 0xB82C30, 0xF07828, 0xFFD868, 0xE07848, 0x902848, 0x481038 },
    { 0x100828, 0x34186C, 0x7030A0, 0xC850A8, 0xFFB0B0, 0xB068C0, 0x5040A0, 0x201858 }
};

/* Logo: glint, light edge, five greens, dark edge. Text: outline, five of chrome. */
static const DWORD inks[16] = {
    0xF4FCD8, 0xC8E060, 0xACCC34, 0x9CBC20, 0x8BAC0F, 0x78980A, 0x648206, 0x2C4400,
    0x081020, 0xFFFFFF, 0xDCE8F8, 0xA8C0E0, 0x6884B0, 0x30405C
};

static int running = 1;
static unsigned char wave[256];
static unsigned char map[MAP_H][MAP_W];
static unsigned char ripple[4][MAP_W];
static unsigned char logo[LOGO_H][LOGO_W];
static unsigned char strip[GLYPH + 2][MESSAGE_W + 4];
static DWORD shades[4][256];
static unsigned char pcm[BUFFERS][STEP];
static WAVEHDR headers[BUFFERS];

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_DESTROY || msg == WM_CLOSE || (msg == WM_KEYDOWN && wp == VK_ESCAPE)) {
        running = 0;
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* The color `part` 256ths of the way from `a` to `b`. */
static DWORD mix(DWORD a, DWORD b, DWORD part) {
    DWORD rest = 256 - part;
    return (((a & 0xFF00FF) * rest + (b & 0xFF00FF) * part) >> 8 & 0xFF00FF)
         | (((a & 0x00FF00) * rest + (b & 0x00FF00) * part) >> 8 & 0x00FF00);
}

/* `value` from -127 to 127, a sine-like curve made of two parabolas. */
static int swing(DWORD phase) {
    return (int)wave[phase & 255] - 127;
}

/* `v` of 255 parts of `top`, rounded up or down by an ordered dither. */
static unsigned char dither(int v, int top, int x, int y) {
    static const unsigned char order[4][4] = { { 0, 8, 2, 10 }, { 12, 4, 14, 6 }, { 3, 11, 1, 9 }, { 15, 7, 13, 5 } };
    return (unsigned char)((v * top * 16 / 255 + order[y & 3][x & 3]) >> 4);
}

static void make_tables(void) {
    int i, x, y;
    for (i = 0; i < 128; i++) {
        int bump = i * (128 - i) * 127 / 4096;
        wave[i] = (unsigned char)(127 + bump);
        wave[i + 128] = (unsigned char)(127 - bump);
    }
    for (y = 0; y < 4; y++)
        for (i = 0; i < 256; i++)
            shades[y][i] = mix(themes[y][i / 32], themes[y][(i / 32 + 1) % 8], (DWORD)(i % 32) * 8);
    /* Rings around the middle. Going right, the distance in quarters of a pixel
     * only grows, so its root is counted up. */
    for (y = 0; y < MAP_H / 2; y++) {
        int root = 4 * y;
        for (x = 0; x < MAP_W / 2; x++) {
            int square = 16 * (x * x + y * y);
            int v;
            while ((root + 1) * (root + 1) <= square) root++;
            v = wave[(root * 5 / 8) & 255];
            map[MAP_H / 2 + y][MAP_W / 2 + x] = dither(v, 37, x, y);
            map[MAP_H / 2 + y][MAP_W / 2 - 1 - x] = dither(v, 37, ~x, y);
            map[MAP_H / 2 - 1 - y][MAP_W / 2 + x] = dither(v, 37, x, ~y);
            map[MAP_H / 2 - 1 - y][MAP_W / 2 - 1 - x] = dither(v, 37, ~x, ~y);
        }
    }
    for (y = 0; y < 4; y++)
        for (x = 0; x < MAP_W; x++) ripple[y][x] = dither(wave[(x * 4 / 3) & 255], 18, x, y);
}

static int logo_at(int col, int row) {
    return row >= 0 && row < 7 && col >= 0 && col < LOGO_COLS && logo_art[row][col] == '#';
}

/* Squares of a shaded green, raised by two pixels where the letter ends. */
static void draw_logo(void) {
    int x, y;
    for (y = 0; y < 7 * UNIT; y++) {
        for (x = 0; x < LOGO_COLS * UNIT; x++) {
            int col = x / UNIT, row = y / UNIT, dx = x % UNIT, dy = y % UNIT, shade;
            if (!logo_at(col, row)) continue;
            shade = 2 + (y + ((x ^ y) & 1) * 8) * 5 / (7 * UNIT + 8);
            if ((dy < 2 && !logo_at(col, row - 1)) || (dx < 2 && !logo_at(col - 1, row))) shade = dy ? 1 : 0;
            if ((dy >= UNIT - 2 && !logo_at(col, row + 1)) || (dx >= UNIT - 2 && !logo_at(col + 1, row))) shade = 7;
            logo[y][x] = (unsigned char)(INK + shade);
        }
    }
}

/* The whole message, each pixel of the font three wide and high, outlined. */
static void draw_message(void) {
    static const unsigned char chrome[8] = { 9, 10, 11, 12, 13, 12, 11, 9 };
    static const char marks[] = "',-.";
    int i, x, y, k;
    for (i = 0; message[i]; i++) {
        int c = message[i], glyph;
        unsigned char *at = &strip[1][i * GLYPH + 1];
        if (c == ' ') continue;
        glyph = c >= 'A' ? c - 'A' + 14 : c >= '0' ? c - '0' + 4 : 0;
        while (glyph < 4 && c < '0' && marks[glyph] != c) glyph++;
        for (y = 0; y < GLYPH; y++, at += sizeof(strip[0])) {
            for (x = 0; x < GLYPH - 3; x++) {
                if (!((font[glyph][y / 3] >> (6 - x / 3)) & 1)) continue;
                for (k = -1; k < 2; k++) {
                    if (at[x + k - (int)sizeof(strip[0])] == 0) at[x + k - (int)sizeof(strip[0])] = INK + 8;
                    if (at[x + k] == 0) at[x + k] = INK + 8;
                    at[x + k + (int)sizeof(strip[0])] = INK + 8;
                }
                at[x] = (unsigned char)(INK + chrome[y / 3]);
            }
        }
    }
}

/* Two drifting sets of rings and two plain waves, added up. No byte of a sum
 * passes 110, so four of them fit in one addition. */
static void draw_plasma(unsigned char *bits, DWORD t) {
    int x, y;
    int ax = 128 + swing(t / 5) * 100 / 127, ay = 140 + swing(t / 7 + 60) * 138 / 127;
    int bx = 128 + swing(t / 8 + 100) * 100 / 127, by = 140 + swing(t / 6) * 138 / 127;
    for (y = 0; y < SHORE; y++, bits += PITCH) {
        const DWORD *a = (const DWORD *)(const void *)(map[ay + y] + ax + swing((DWORD)y + t) / 6);
        const DWORD *b = (const DWORD *)(const void *)(map[by + y] + bx + swing((DWORD)y * 2 - t) / 9);
        const DWORD *c = (const DWORD *)(const void *)(ripple[y & 3] + (t / 3) % 192);
        DWORD *out = (DWORD *)(void *)bits;
        int v = wave[((DWORD)y + t / 2) & 255];
        DWORD row = dither(v, 18, 0, y) | (DWORD)dither(v, 18, 1, y) << 8 | (DWORD)dither(v, 18, 2, y) << 16 | (DWORD)dither(v, 18, 3, y) << 24;
        for (x = 0; x < QUADS; x++) out[x] = a[x] + b[x] + c[x] + row;
    }
}

/* Writes four pixels of a sprite, skipping those that are 0. */
static void put(DWORD *out, DWORD four) {
    DWORD solid = ((four + 0x7F7F7F7Fu) & SHADE) >> 7;
    *out = (*out & ~(solid * 255)) | four;
}

static void shade(DWORD *out, DWORD four) {
    *out |= (four + 0x7F7F7F7Fu) & SHADE;
}

/* Each row of the logo comes in from its own side, then sways. */
static void place_logo(unsigned char *bits, DWORD ms, DWORD t) {
    int pass, x, y, left = (int)(ms < INTRO_MS ? INTRO_MS - ms : 0);
    int slide = left * left / (INTRO_MS * INTRO_MS / PITCH);
    int top = LOGO_Y + (ms < INTRO_MS ? 0 : swing((ms - INTRO_MS) / 14) / 12);
    for (pass = 0; pass < 2; pass++) {
        for (y = 0; y < 7 * UNIT; y++) {
            int at = LOGO_X + ((y / 4) & 1 ? slide : -slide) + (left ? 0 : swing(t + (DWORD)y * 2) * (int)min(ms - INTRO_MS, 1024u) / 16384);
            const DWORD *in = (const DWORD *)(const void *)logo[y];
            unsigned char *row = bits + (top + y + (pass ? 0 : 7)) * PITCH + (pass ? 0 : 7);
            for (x = 0; x < LOGO_W / 4; x++, at += 4) {
                if (!in[x] || at < 0 || at > PITCH - 12) continue;
                if (pass) put((DWORD *)(void *)(row + at), in[x]);
                else shade((DWORD *)(void *)(row + at), in[x]);
            }
        }
    }
}

/* Columns of four pixels, each at its own height on a wave. */
static void place_text(unsigned char *bits, int scroll, DWORD t) {
    int pass, x, y;
    for (pass = 0; pass < 2; pass++) {
        for (x = 0; x < PITCH - 4; x += 4) {
            int from = scroll + x, top = TEXT_Y + swing(t * 2 + (DWORD)x / 2) / 9;
            unsigned char *out = bits + (pass ? top : top + 3) * PITCH + x + (pass ? 0 : 3);
            if (from < 0 || from >= MESSAGE_W) continue;
            for (y = 0; y < GLYPH + 2; y++, out += PITCH) {
                DWORD four = *(const DWORD *)(const void *)(strip[y] + from);
                if (!four) continue;
                if (pass) put((DWORD *)(void *)out, four);
                else shade((DWORD *)(void *)out, four);
            }
        }
    }
}

/* The rows above the shore again, upside down, half as high and in shade. */
static void draw_water(unsigned char *bits, DWORD t) {
    int x, y;
    for (y = 0; y < H - SHORE; y++) {
        int bend = swing((DWORD)(y * y / 24 - y * 9) + t * 3) * (y + 12) / 1100;
        const DWORD *in = (const DWORD *)(const void *)(bits + (SHORE - 1 - y * 2) * PITCH + bend);
        DWORD *out = (DWORD *)(void *)(bits + (SHORE + y) * PITCH);
        for (x = 0; x < QUADS; x++) out[x] = in[x] | SHADE;
    }
}

/* Sets the color table for `ms`: black during the intro, then fading in from
 * white. */
static void set_colors(HDC dc, DWORD ms) {
    static DWORD colors[256];
    DWORD since = ms < INTRO_MS ? 0 : ms - INTRO_MS;
    DWORD theme = since / THEME_MS, part = since % THEME_MS, flash = since < 768 ? 256 - since / 3 : 0;
    const DWORD *now = shades[theme % 4], *next = shades[(theme + 1) % 4];
    DWORD i;
    part = part > THEME_MS - 2048 ? (part - (THEME_MS - 2048)) / 8 : 0;
    for (i = 0; i < 128; i++) {
        DWORD at = (i * 2 + since / 24) & 255, color = 0;
        if (i >= INK) color = inks[i - INK];
        else if (since) color = mix(mix(now[at], next[at], part), 0xFFFFFF, flash);
        colors[i] = color;
        colors[i + 128] = mix(color, 0x000818, 144);
    }
    SetDIBColorTable(dc, 0, 256, (const RGBQUAD *)(const void *)colors);
}

/* Fills one eighth of a second: an arpeggio over a bass note. */
static void fill_step(unsigned char *out, unsigned step) {
    /* Phase added per sample, 65536 being one period: A minor, F, C, G. */
    static const unsigned short bass[4] = { 327, 260, 389, 291 };
    static const unsigned short chord[4][4] = {
        { 1308, 1556, 1960, 2616 }, { 1038, 1308, 1556, 2076 },
        { 1556, 1960, 2331, 3112 }, { 1165, 1468, 1746, 2331 }
    };
    unsigned bar = step / 8 % 4, lead = chord[bar][step % 4], low = bass[bar];
    unsigned i, a = 0, b = (step % 8) * STEP * low;
    for (i = 0; i < STEP; i++) {
        int loud = 24 - (int)(i * 20 / STEP);
        a += lead;
        b += low;
        out[i] = (unsigned char)(128 + ((a & 0x8000) ? loud : -loud) + ((b & 0x8000) ? 14 : -14));
    }
}

void __stdcall WinMainCRTStartup(void);

void __stdcall WinMainCRTStartup(void) {
    static WNDCLASSA wc;
    static BITMAPINFO bmi;
    static WAVEFORMATEX format;
    HWAVEOUT audio = NULL;
    HWND hwnd;
    HDC screen, dc;
    HBITMAP bitmap;
    void *bits = NULL;
    unsigned step = 0;
    DWORD born;
    int i;

    wc.lpfnWndProc = wndproc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "ZinePlasma";
    RegisterClassA(&wc);
    hwnd = CreateWindowExA(0, "ZinePlasma", "Plasma", WS_POPUP | WS_VISIBLE, 0, 0, W, H, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) ExitProcess(1);

    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = PITCH;
    bmi.bmiHeader.biHeight = -H;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 8;
    screen = GetDC(hwnd);
    dc = CreateCompatibleDC(screen);
    bitmap = CreateDIBSection(dc, &bmi, DIB_RGB_COLORS, &bits, NULL, 0);
    if (!bitmap || !bits) ExitProcess(2);
    SelectObject(dc, bitmap);
    make_tables();
    draw_logo();
    draw_message();

    format.wFormatTag = WAVE_FORMAT_PCM;
    format.nChannels = 1;
    format.nSamplesPerSec = RATE;
    format.nAvgBytesPerSec = RATE;
    format.nBlockAlign = 1;
    format.wBitsPerSample = 8;
    if (waveOutOpen(&audio, WAVE_MAPPER, &format, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) audio = NULL;
    for (i = 0; audio && i < BUFFERS; i++) {
        headers[i].lpData = (LPSTR)pcm[i];
        headers[i].dwBufferLength = STEP;
        waveOutPrepareHeader(audio, &headers[i], sizeof(WAVEHDR));
        headers[i].dwFlags |= WHDR_DONE;
    }

    born = GetTickCount();
    while (running) {
        DWORD start = GetTickCount(), ms = start - born, t = ms / 16, spent;
        MSG msg;
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) running = 0;
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        while (audio && (headers[step % BUFFERS].dwFlags & WHDR_DONE)) {
            WAVEHDR *header = &headers[step % BUFFERS];
            fill_step((unsigned char *)header->lpData, step);
            header->dwFlags &= ~(DWORD)WHDR_DONE;
            if (waveOutWrite(audio, header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) audio = NULL;
            step++;
        }
        draw_plasma((unsigned char *)bits, t);
        place_logo((unsigned char *)bits, ms, t);
        if (ms > INTRO_MS) place_text((unsigned char *)bits, (int)((ms - INTRO_MS) / 8 % (DWORD)(MESSAGE_W + PITCH)) - PITCH, t);
        draw_water((unsigned char *)bits, t);
        set_colors(dc, ms);
        BitBlt(screen, 0, 0, W, H, dc, EDGE, 0, SRCCOPY);
        spent = GetTickCount() - start;
        Sleep(spent < FRAME_MS ? FRAME_MS - spent : 1);
    }
    if (audio) {
        waveOutReset(audio);
        waveOutClose(audio);
    }
    ExitProcess(0);
}

#else

int zine_plasma_host_check_stub(void);

int zine_plasma_host_check_stub(void) {
    return 0;
}

#endif
