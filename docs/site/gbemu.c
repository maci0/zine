/*
 * Win32 GDI frontend for Peanut-GB (MIT License) running inside Zine: the LCD
 * at twice its size in a bezel, and an error screen when no game can run.
 * Usage: gbemu.exe [rom, C:\game.gb by default] [--frames=N to stop after N]
 * Built during GitHub Pages deployment with -DZINE_BUILD_PEANUT_GB against
 * pinned deltabeard/Peanut-GB (MIT) as a CRT-free 32-bit x86 Windows PE binary
 * importing only kernel32.dll, user32.dll, gdi32.dll, and winmm.dll.
 */

#ifdef ZINE_BUILD_PEANUT_GB

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>
#include <stdint.h>

void *memset(void *dst, int c, size_t n);
void *memcpy(void *dst, const void *src, size_t n);

void *memset(void *dst, int c, size_t n) {
    unsigned char *d = (unsigned char *)dst;
    size_t i;
    for (i = 0; i < n; i++) d[i] = (unsigned char)c;
    return dst;
}

void *memcpy(void *dst, const void *src, size_t n) {
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    size_t i;
    for (i = 0; i < n; i++) d[i] = s[i];
    return dst;
}

#define ENABLE_LCD 1
#define ENABLE_SOUND 1
#define MINIGB_APU_AUDIO_FORMAT_S16SYS
#include "minigb_apu.h"

static struct minigb_apu_ctx g_apu;

static uint8_t audio_read(const uint_fast16_t addr) {
    return minigb_apu_audio_read(&g_apu, (uint16_t)addr);
}

static void audio_write(const uint_fast16_t addr, const uint8_t val) {
    minigb_apu_audio_write(&g_apu, (uint16_t)addr, val);
}

#include "peanut_gb.h"

#define AUDIO_BUFFERS 4
static audio_sample_t *g_pcm[AUDIO_BUFFERS];
static WAVEHDR g_wavehdr[AUDIO_BUFFERS];

#define GB_W 160
#define GB_H 144
#define WIN_W 352
#define WIN_H 340
#define LCD_X 16
#define LCD_Y 16
#define LCD_W (2 * GB_W)
#define LCD_H (2 * GB_H)

struct emu_priv {
    uint8_t *rom;
    uint32_t rom_size;
    uint8_t *ram;
    uint32_t ram_size;
};

/* Classic DMG 4-shade LCD palette in 0x00RRGGBB (little-endian BGRA bytes). */
static const uint32_t dmg_palette[4] = {
    0x00E0F8D0u,
    0x0088C070u,
    0x00346856u,
    0x00081820u
};

static uint8_t gb_rom_read(struct gb_s *gb, const uint_fast32_t addr) {
    struct emu_priv *p = (struct emu_priv *)gb->direct.priv;
    if (addr < p->rom_size) return p->rom[addr];
    return 0xFFu;
}

static uint8_t gb_cart_ram_read(struct gb_s *gb, const uint_fast32_t addr) {
    struct emu_priv *p = (struct emu_priv *)gb->direct.priv;
    if (p->ram && addr < p->ram_size) return p->ram[addr];
    return 0xFFu;
}

static void gb_cart_ram_write(struct gb_s *gb, const uint_fast32_t addr, const uint8_t val) {
    struct emu_priv *p = (struct emu_priv *)gb->direct.priv;
    if (p->ram && addr < p->ram_size) p->ram[addr] = val;
}

/* A 32bpp DIB section, top row first, and the DC it is selected into. */
struct canvas {
    HDC dc;
    uint32_t *px;
};

static int g_running = 1;
static uint32_t g_max_frames, g_frame_count;
static struct emu_priv g_priv;
static struct gb_s g_gb;
static HDC g_window;
static struct canvas g_lcd, g_bezel;

static void lcd_draw_line(struct gb_s *gb, const uint8_t pixels[LCD_WIDTH], const uint_fast8_t line) {
    uint32_t *dst;
    uint32_t x;
    (void)gb;
    if (line >= GB_H) return;
    dst = g_lcd.px + (uint32_t)line * GB_W;
    for (x = 0; x < GB_W; x++) {
        dst[x] = dmg_palette[pixels[x] & 3u];
    }
}

static struct canvas make_canvas(int w, int h) {
    struct canvas c;
    BITMAPINFO bmi;
    void *bits = NULL;
    HBITMAP bitmap;
    memset(&bmi, 0, sizeof(bmi));
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    c.dc = CreateCompatibleDC(NULL);
    bitmap = CreateDIBSection(c.dc, &bmi, DIB_RGB_COLORS, &bits, NULL, 0);
    if (!bitmap || !bits) ExitProcess(3);
    SelectObject(c.dc, bitmap);
    SetBkMode(c.dc, TRANSPARENT);
    c.px = (uint32_t *)bits;
    return c;
}

static void bezel_rect(int x, int y, int w, int h, uint32_t color) {
    int i;
    for (; h > 0; h--, y++)
        for (i = 0; i < w; i++) g_bezel.px[y * WIN_W + x + i] = color;
}

static void bezel_text(int x, int y, const char *text, uint32_t color) {
    SetTextColor(g_bezel.dc, RGB(color >> 16, color >> 8 & 0xFF, color & 0xFF));
    TextOutA(g_bezel.dc, x, y, text, lstrlenA(text));
}

/* A dark lens with stepped corners in a light case: the LCD sits in the upper
 * part, a lamp, the name of the cartridge and the keys below it. */
static void draw_bezel(const char *cart, int on) {
    static const uint32_t glass[4] = { 0x4C505Cu, 0x444854u, 0x3C404Au, 0x343842u };
    static const uint8_t bayer[2][2] = { { 0, 2 }, { 3, 1 } };
    static const uint8_t step[8] = { 6, 4, 3, 2, 1, 1, 0, 0 };
    static const char lamp[] = "..###...#rrr#.#rwrrr##rrrrr##rrrrd#.#rdd#...###..";
    const int left = 6, right = WIN_W - 7, top = 6, bottom = WIN_H - 7;
    int x, y;
    bezel_rect(0, 0, WIN_W, WIN_H, 0xD4D0C8u);
    for (y = top; y <= bottom; y++) {
        int edge = y - top < bottom - y ? y - top : bottom - y;
        int cut = edge < 8 ? step[edge] : 0;
        for (x = left + cut; x <= right - cut; x++) {
            int tone = ((y - top) * 16 / (bottom - top + 1) + bayer[y & 1][x & 1]) / 4;
            g_bezel.px[y * WIN_W + x] = glass[tone < 4 ? tone : 3];
        }
        /* The rim: dark where the light does not reach, lit across from it. */
        bezel_rect(left + cut - 1, y, 1, 1, 0x808080u);
        bezel_rect(left + cut, y, 1, 1, 0x1C1E24u);
        bezel_rect(right - cut, y, 1, 1, 0x1C1E24u);
        bezel_rect(right - cut + 1, y, 1, 1, 0xFFFFFFu);
    }
    bezel_rect(left + step[0], top - 1, right - left + 1 - 2 * step[0], 1, 0x808080u);
    bezel_rect(left + step[0], bottom + 1, right - left + 1 - 2 * step[0], 1, 0xFFFFFFu);
    bezel_rect(left + step[0], top, right - left + 1 - 2 * step[0], 1, 0x1C1E24u);
    bezel_rect(left + step[0], bottom, right - left + 1 - 2 * step[0], 1, 0x1C1E24u);
    bezel_rect(LCD_X - 2, LCD_Y - 2, LCD_W + 4, LCD_H + 4, 0x6C7080u);
    bezel_rect(LCD_X - 2, LCD_Y - 2, LCD_W + 3, LCD_H + 3, 0x101218u);
    for (y = 0; y < 7; y++) {
        for (x = 0; x < 7; x++) {
            char c = lamp[y * 7 + x];
            uint32_t color = c == '#' ? 0x101218u : c == 'w' ? 0xFFD8D0u : c == 'd' ? 0xA01010u : 0xFF3020u;
            if (!on && c != '#') color = 0x601818u;
            if (c != '.') bezel_rect(LCD_X + x, LCD_Y + LCD_H + 7 + y, 1, 1, color);
        }
    }
    y = LCD_Y + LCD_H + 7;
    bezel_text(LCD_X + 12, y, cart, 0xE4E6ECu);
    bezel_text(LCD_X + LCD_W - 9 * 6, y, "Peanut-GB", 0xA8ACB8u);
    bezel_text(LCD_X + 4, y + 11, "Arrows  Z=A  X=B  Enter=Start  Shift=Select  Esc=Quit", 0xA8ACB8u);
    BitBlt(g_window, 0, 0, WIN_W, WIN_H, g_bezel.dc, 0, 0, SRCCOPY);
}

static void show_lcd(void) {
    StretchBlt(g_window, LCD_X, LCD_Y, LCD_W, LCD_H, g_lcd.dc, 0, 0, GB_W, GB_H, SRCCOPY);
}

static LRESULT CALLBACK gb_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_CLOSE || msg == WM_DESTROY) {
        g_running = 0;
        PostQuitMessage(0);
        return 0;
    }
    if (msg == WM_PAINT && g_bezel.dc) {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(hwnd, &ps);
        BitBlt(dc, 0, 0, WIN_W, WIN_H, g_bezel.dc, 0, 0, SRCCOPY);
        show_lcd();
        EndPaint(hwnd, &ps);
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static int key_down(int vk) {
    return (GetAsyncKeyState(vk) & 0x8000) != 0;
}

/* Copies the name in the cartridge header, 16 bytes at most. Padding ends it:
 * a byte that is not ASCII, or two blanks. */
static void read_title(const uint8_t *from, char *out) {
    int i;
    for (i = 0; i < 16 && from[i] >= ' ' && from[i] < 0x7F; i++) {
        if (from[i] == ' ' && (i == 15 || from[i + 1] == ' ')) break;
        out[i] = (char)from[i];
    }
    out[i] = '\0';
}

/* Shows a frame and waits for the next; 0 when the program is to end. */
static int next_frame(DWORD started) {
    MSG msg;
    DWORD spent;
    show_lcd();
    PeekMessageA(&msg, NULL, 0, 0, PM_NOREMOVE);
    g_frame_count++;
    if (g_max_frames > 0 && g_frame_count >= g_max_frames) return 0;
    spent = GetTickCount() - started;
    if (spent < 16u) Sleep(16u - spent);
    while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
        if (msg.message == WM_QUIT) g_running = 0;
        TranslateMessage(&msg);
        DispatchMessageA(&msg);
    }
    return g_running && !key_down(VK_ESCAPE);
}

static void lcd_rect(int x, int y, int w, int h, int tone) {
    int i;
    for (; h > 0; h--, y++)
        for (i = x; i < x + w; i++)
            if (i >= 0 && i < GB_W && y >= 0 && y < GB_H) g_lcd.px[y * GB_W + i] = dmg_palette[tone];
}

static void lcd_text(int y, const char *text, int tone) {
    int length = lstrlenA(text);
    uint32_t color = dmg_palette[tone];
    SetTextColor(g_lcd.dc, RGB(color >> 16, color >> 8 & 0xFF, color & 0xFF));
    TextOutA(g_lcd.dc, (GB_W - length * 6 + 1) / 2, y, text, length);
}

/* A cartridge of 40 by 44 pixels, a stepped Z or a cross on its label. */
static void draw_cartridge(int x, int y, int broken) {
    static const char *const marks[2] = {
        "#######"
        "#######"
        "....##."
        "...##.."
        "..##..."
        "#######"
        "#######",
        "##...##"
        "###.###"
        ".#####."
        "..###.."
        ".#####."
        "###.###"
        "##...##"
    };
    int i;
    lcd_rect(x + 1, y, 38, 44, 3);
    lcd_rect(x, y + 1, 40, 42, 3);
    lcd_rect(x + 2, y + 2, 36, 40, 1);
    lcd_rect(x + 2, y + 2, 36, 1, 0);
    lcd_rect(x + 2, y + 2, 1, 40, 0);
    lcd_rect(x + 37, y + 3, 1, 39, 2);
    for (i = 0; i < 3; i++) lcd_rect(x + 5, y + 5 + i * 2, 30, 1, 2);
    lcd_rect(x + 6, y + 12, 28, 24, 3);
    lcd_rect(x + 7, y + 13, 26, 22, 0);
    for (i = 0; i < 49; i++)
        if (marks[broken][i] == '#') lcd_rect(x + 10 + i % 7 * 3 - (i % 7 > 0), y + 14 + i / 7 * 3 - 1, 3, 3, i / 7 < 3 ? 2 : 3);
    lcd_rect(x + 16, y + 38, 8, 1, 2);
    lcd_rect(x + 17, y + 39, 6, 1, 2);
    lcd_rect(x + 19, y + 40, 2, 1, 2);
}

/* Why no game runs, until Esc; the program ends with `code`. */
__declspec(noreturn) static void show_problem(const char *title, const char *what, const char *detail, int broken, UINT code) {
    static const int8_t bob[16] = { 0, 1, 2, 3, 4, 4, 5, 5, 5, 5, 4, 4, 3, 2, 1, 0 };
    char tail[27];
    int length = lstrlenA(detail), x, y;
    DWORD started, born = GetTickCount();
    lstrcpynA(tail, detail + (length > 26 ? length - 26 : 0), (int)sizeof(tail));
    draw_bezel("No game", 0);
    do {
        int drop, blink;
        started = GetTickCount();
        drop = broken ? 5 : bob[(started - born) / 100 % 16];
        blink = (started - born) / 500 % 2;
        lcd_rect(0, 0, GB_W, GB_H, 0);
        lcd_rect(0, 0, GB_W, 17, 3);
        lcd_text(5, title, 0);
        /* The slot, over a floor that fades out in dither. */
        for (y = 76; y < 84; y++)
            for (x = 0; x < GB_W; x++)
                if ((x + y * 2) % 4 < (y - 75) / 2) lcd_rect(x, y, 1, 1, 1);
        lcd_rect(0, 84, GB_W, GB_H - 84, 1);
        draw_cartridge(60, 23 + drop, broken);
        lcd_rect(46, 70, 68, 16, 3);
        lcd_rect(47, 71, 66, 14, 2);
        lcd_rect(47, 71, 66, 1, 1);
        lcd_rect(54, 71, 52, 3, 3);
        if (!broken && blink) {
            for (y = 0; y < 4; y++) {
                lcd_rect(30 + y, 44 + y, 7 - 2 * y, 1, 2);
                lcd_rect(123 + y, 44 + y, 7 - 2 * y, 1, 2);
            }
        }
        lcd_text(95, what, 3);
        lcd_text(106, tail, 3);
        lcd_text(127, broken ? "Try another ROM" : "Run gbemu.exe game.gb", 2);
    } while (next_frame(started));
    ExitProcess(code);
}

/* Peanut-GB tells the compiler that this does not return: a ROM with an invalid
 * opcode ends the program. */
static void gb_error_cb(struct gb_s *gb, const enum gb_error_e err, const uint16_t val) {
    char where[27];
    (void)gb;
    (void)err;
    wsprintfA(where, "at %04X", (unsigned)val);
    show_problem("GAME STOPPED", "It ran an invalid opcode", where, 1, 7);
}

static int starts_with(const char *s, const char *prefix) {
    while (*prefix) {
        if (*s++ != *prefix++) return 0;
    }
    return 1;
}

static uint32_t parse_u32(const char *s) {
    uint32_t v = 0;
    while (*s >= '0' && *s <= '9') {
        v = v * 10u + (uint32_t)(*s - '0');
        s++;
    }
    return v;
}

static void parse_args(const char *cmd, char *rom_out, size_t rom_cap) {
    const char *p = cmd;
    int arg_idx = 0;
    rom_out[0] = '\0';

    while (*p) {
        char tok[260];
        size_t len = 0;
        while (*p == ' ' || *p == '\t') p++;
        if (!*p) break;
        if (*p == '"') {
            p++;
            while (*p && *p != '"' && len + 1 < sizeof(tok)) tok[len++] = *p++;
            if (*p == '"') p++;
        } else {
            while (*p && *p != ' ' && *p != '\t' && len + 1 < sizeof(tok)) tok[len++] = *p++;
        }
        tok[len] = '\0';

        if (arg_idx > 0) {
            if (starts_with(tok, "--frames=")) {
                g_max_frames = parse_u32(tok + 9);
            } else if (rom_out[0] == '\0') {
                lstrcpynA(rom_out, tok, (int)rom_cap);
            }
        }
        arg_idx++;
    }
    if (rom_out[0] == '\0') {
        lstrcpynA(rom_out, "C:\\game.gb", (int)rom_cap);
    }
}

void WinMainCRTStartup(void);

void WinMainCRTStartup(void) {
    HINSTANCE hInst = GetModuleHandleA(NULL);
    char rom_path[260];
    HANDLE hf;
    DWORD file_size, bytes_read = 0;
    WNDCLASSA wc;
    HWND hwnd;
    char title[128];
    char cart_title[17];
    size_t save_size = 0;
    enum gb_init_error_e refused;

    memset(&g_priv, 0, sizeof(g_priv));
    parse_args(GetCommandLineA(), rom_path, sizeof(rom_path));

    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = gb_wndproc;
    wc.hInstance = hInst;
    wc.lpszClassName = "ZinePeanutGB";
    RegisterClassA(&wc);
    hwnd = CreateWindowExA(
        0, "ZinePeanutGB", "Peanut-GB (Win32)",
        WS_POPUP | WS_VISIBLE,
        0, 0, WIN_W, WIN_H,
        NULL, NULL, hInst, NULL
    );
    if (!hwnd) ExitProcess(6);
    ShowWindow(hwnd, SW_SHOW);
    g_window = GetDC(hwnd);
    SetStretchBltMode(g_window, COLORONCOLOR);
    g_lcd = make_canvas(GB_W, GB_H);
    g_bezel = make_canvas(WIN_W, WIN_H);

    hf = CreateFileA(rom_path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE) show_problem("NO CARTRIDGE", "There is no file", rom_path, 0, 1);
    file_size = GetFileSize(hf, NULL);
    if (file_size == INVALID_FILE_SIZE || file_size < 0x8000u || file_size > 8u * 1024u * 1024u) {
        CloseHandle(hf);
        show_problem("BAD CARTRIDGE", "Not a Game Boy ROM:", rom_path, 1, 2);
    }
    g_priv.rom = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, file_size);
    if (!g_priv.rom) {
        CloseHandle(hf);
        show_problem("NO MEMORY", "Too little memory for", rom_path, 1, 3);
    }
    if (!ReadFile(hf, g_priv.rom, file_size, &bytes_read, NULL) || bytes_read != file_size) {
        CloseHandle(hf);
        show_problem("BAD CARTRIDGE", "Cannot read all of", rom_path, 1, 4);
    }
    CloseHandle(hf);
    g_priv.rom_size = file_size;

    refused = gb_init(&g_gb, gb_rom_read, gb_cart_ram_read, gb_cart_ram_write, gb_error_cb, &g_priv);
    if (refused != GB_INIT_NO_ERROR) {
        show_problem("BAD CARTRIDGE", refused == GB_INIT_INVALID_CHECKSUM ? "Wrong header checksum in" : "Unsupported cartridge:", rom_path, 1, 5);
    }

    if (gb_get_save_size_s(&g_gb, &save_size) == 0 && save_size > 0) {
        g_priv.ram_size = (uint32_t)save_size;
        g_priv.ram = (uint8_t *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, g_priv.ram_size);
    }

    gb_init_lcd(&g_gb, lcd_draw_line);
    minigb_apu_audio_init(&g_apu);
    HWAVEOUT audio = NULL;
    {
        WAVEFORMATEX wf;
        int i;
        memset(&wf, 0, sizeof(wf));
        wf.wFormatTag = WAVE_FORMAT_PCM;
        wf.nChannels = AUDIO_CHANNELS;
        wf.nSamplesPerSec = AUDIO_SAMPLE_RATE;
        wf.wBitsPerSample = 16;
        wf.nBlockAlign = (WORD)(AUDIO_CHANNELS * sizeof(audio_sample_t));
        wf.nAvgBytesPerSec = AUDIO_SAMPLE_RATE * wf.nBlockAlign;
        if (waveOutOpen(&audio, WAVE_MAPPER, &wf, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) audio = NULL;
        for (i = 0; audio && i < AUDIO_BUFFERS; i++) {
            g_pcm[i] = (audio_sample_t *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, AUDIO_SAMPLES_TOTAL * sizeof(audio_sample_t));
            if (!g_pcm[i]) { audio = NULL; break; }
            memset(&g_wavehdr[i], 0, sizeof(WAVEHDR));
            g_wavehdr[i].lpData = (LPSTR)g_pcm[i];
            g_wavehdr[i].dwBufferLength = (DWORD)(AUDIO_SAMPLES_TOTAL * sizeof(audio_sample_t));
            waveOutPrepareHeader(audio, &g_wavehdr[i], sizeof(WAVEHDR));
            g_wavehdr[i].dwFlags |= WHDR_DONE;
        }
    }
    read_title(g_priv.rom + 0x134, cart_title);
    if (!cart_title[0]) lstrcpynA(cart_title, "Game Boy", (int)sizeof(cart_title));
    wsprintfA(title, "Peanut-GB (Win32) - %s", cart_title);
    SetWindowTextA(hwnd, title);
    draw_bezel(cart_title, 1);

    for (;;) {
        DWORD started = GetTickCount();
        uint8_t pad = 0xFFu;
        if (key_down(VK_RIGHT) || key_down('D')) pad &= (uint8_t)~JOYPAD_RIGHT;
        if (key_down(VK_LEFT)  || key_down('A')) pad &= (uint8_t)~JOYPAD_LEFT;
        if (key_down(VK_UP)    || key_down('W')) pad &= (uint8_t)~JOYPAD_UP;
        if (key_down(VK_DOWN)  || key_down('S')) pad &= (uint8_t)~JOYPAD_DOWN;
        if (key_down('Z') || key_down('J') || key_down(VK_SPACE)) pad &= (uint8_t)~JOYPAD_A;
        if (key_down('X') || key_down('K') || key_down(VK_BACK))  pad &= (uint8_t)~JOYPAD_B;
        if (key_down(VK_RETURN)) pad &= (uint8_t)~JOYPAD_START;
        if (key_down(VK_SHIFT) || key_down(VK_TAB)) pad &= (uint8_t)~JOYPAD_SELECT;
        g_gb.direct.joypad = pad;
        gb_run_frame(&g_gb);
        if (audio) {
            WAVEHDR *hdr = &g_wavehdr[g_frame_count % AUDIO_BUFFERS];
            if (hdr->dwFlags & WHDR_DONE) {
                minigb_apu_audio_callback(&g_apu, g_pcm[g_frame_count % AUDIO_BUFFERS]);
                hdr->dwFlags &= ~(DWORD)WHDR_DONE;
                if (waveOutWrite(audio, hdr, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) audio = NULL;
            }
        }
        if (!next_frame(started)) break;
    }

    if (audio) {
        waveOutReset(audio);
        waveOutClose(audio);
    }
    ReleaseDC(hwnd, g_window);
    ExitProcess(0);
}

#else

int zine_gbemu_host_check_stub(void);

int zine_gbemu_host_check_stub(void) {
    return 0;
}

#endif
