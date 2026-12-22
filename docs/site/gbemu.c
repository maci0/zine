/*
 * Win32 GDI frontend for Peanut-GB (MIT License) running inside Zine.
 * Built during GitHub Pages deployment with -DZINE_BUILD_PEANUT_GB against
 * pinned deltabeard/Peanut-GB (MIT) as a CRT-free 32-bit x86 Windows PE binary
 * importing only kernel32.dll, user32.dll, and gdi32.dll.
 */

#ifdef ZINE_BUILD_PEANUT_GB

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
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
#define ENABLE_SOUND 0
#include "peanut_gb.h"

#define GB_W 160
#define GB_H 144

struct emu_priv {
    uint8_t *rom;
    uint32_t rom_size;
    uint8_t *ram;
    uint32_t ram_size;
    uint32_t fb[GB_W * GB_H];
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

static void gb_error_cb(struct gb_s *gb, const enum gb_error_e err, const uint16_t val) {
    (void)gb;
    (void)err;
    (void)val;
}

static void lcd_draw_line(struct gb_s *gb, const uint8_t pixels[LCD_WIDTH], const uint_fast8_t line) {
    struct emu_priv *p = (struct emu_priv *)gb->direct.priv;
    uint32_t *dst;
    uint32_t x;
    if (line >= GB_H) return;
    dst = &p->fb[(uint32_t)line * GB_W];
    for (x = 0; x < GB_W; x++) {
        dst[x] = dmg_palette[pixels[x] & 3u];
    }
}

static int g_running = 1;
static struct emu_priv g_priv;
static struct gb_s g_gb;

static LRESULT CALLBACK gb_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_CLOSE || msg == WM_DESTROY) {
        g_running = 0;
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static int key_down(int vk) {
    return (GetAsyncKeyState(vk) & 0x8000) != 0;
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

static void copy_str(char *dst, size_t cap, const char *src) {
    size_t i = 0;
    if (cap == 0) return;
    while (src[i] && i + 1 < cap) {
        dst[i] = src[i];
        i++;
    }
    dst[i] = '\0';
}

static void append_str(char *dst, size_t cap, const char *src) {
    size_t len = 0;
    while (len < cap && dst[len]) len++;
    if (len < cap) copy_str(dst + len, cap - len, src);
}

static void parse_args(const char *cmd, char *rom_out, size_t rom_cap, uint32_t *max_frames) {
    const char *p = cmd;
    int arg_idx = 0;
    rom_out[0] = '\0';
    *max_frames = 0;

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
                *max_frames = parse_u32(tok + 9);
            } else if (rom_out[0] == '\0') {
                copy_str(rom_out, rom_cap, tok);
            }
        }
        arg_idx++;
    }
    if (rom_out[0] == '\0') {
        copy_str(rom_out, rom_cap, "C:\\game.gb");
    }
}

void WinMainCRTStartup(void);

void WinMainCRTStartup(void) {
    HINSTANCE hInst = GetModuleHandleA(NULL);
    char rom_path[260];
    uint32_t max_frames = 0;
    HANDLE hf;
    DWORD file_size, bytes_read = 0;
    WNDCLASSA wc;
    HWND hwnd;
    HDC hdc;
    BITMAPINFO bmi;
    MSG msg;
    char title[128];
    char cart_title[17];
    uint32_t frame_count = 0;
    size_t save_size = 0;

    memset(&g_priv, 0, sizeof(g_priv));
    parse_args(GetCommandLineA(), rom_path, sizeof(rom_path), &max_frames);

    hf = CreateFileA(rom_path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE) ExitProcess(1);

    file_size = GetFileSize(hf, NULL);
    if (file_size == INVALID_FILE_SIZE || file_size < 0x8000u || file_size > 8u * 1024u * 1024u) {
        CloseHandle(hf);
        ExitProcess(2);
    }
    g_priv.rom = (uint8_t *)HeapAlloc(GetProcessHeap(), 0, file_size);
    if (!g_priv.rom) {
        CloseHandle(hf);
        ExitProcess(3);
    }
    if (!ReadFile(hf, g_priv.rom, file_size, &bytes_read, NULL) || bytes_read != file_size) {
        CloseHandle(hf);
        ExitProcess(4);
    }
    CloseHandle(hf);
    g_priv.rom_size = file_size;

    if (gb_init(&g_gb, gb_rom_read, gb_cart_ram_read, gb_cart_ram_write, gb_error_cb, &g_priv) != GB_INIT_NO_ERROR) {
        ExitProcess(5);
    }

    if (gb_get_save_size_s(&g_gb, &save_size) == 0 && save_size > 0) {
        g_priv.ram_size = (uint32_t)save_size;
        g_priv.ram = (uint8_t *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, g_priv.ram_size);
    }

    gb_init_lcd(&g_gb, lcd_draw_line);
    gb_get_rom_name(&g_gb, cart_title);
    cart_title[16] = '\0';

    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = gb_wndproc;
    wc.hInstance = hInst;
    wc.lpszClassName = "ZinePeanutGB";
    RegisterClassA(&wc);

    copy_str(title, sizeof(title), "Peanut-GB (Win32) - ");
    append_str(title, sizeof(title), cart_title[0] ? cart_title : "Game Boy");

    hwnd = CreateWindowExA(
        0, "ZinePeanutGB", title,
        WS_POPUP | WS_VISIBLE,
        0, 0, GB_W, GB_H,
        NULL, NULL, hInst, NULL
    );
    if (!hwnd) ExitProcess(6);

    ShowWindow(hwnd, SW_SHOW);
    hdc = GetDC(hwnd);

    memset(&bmi, 0, sizeof(bmi));
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = GB_W;
    bmi.bmiHeader.biHeight = -GB_H;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    while (g_running) {
        DWORD t0 = GetTickCount();
        uint8_t pad = 0xFFu;
        DWORD elapsed;

        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) {
                g_running = 0;
                break;
            }
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        if (!g_running) break;

        if (key_down(VK_RIGHT) || key_down('D')) pad &= (uint8_t)~JOYPAD_RIGHT;
        if (key_down(VK_LEFT)  || key_down('A')) pad &= (uint8_t)~JOYPAD_LEFT;
        if (key_down(VK_UP)    || key_down('W')) pad &= (uint8_t)~JOYPAD_UP;
        if (key_down(VK_DOWN)  || key_down('S')) pad &= (uint8_t)~JOYPAD_DOWN;
        if (key_down('Z') || key_down('J') || key_down(VK_SPACE)) pad &= (uint8_t)~JOYPAD_A;
        if (key_down('X') || key_down('K') || key_down(VK_BACK))  pad &= (uint8_t)~JOYPAD_B;
        if (key_down(VK_RETURN)) pad &= (uint8_t)~JOYPAD_START;
        if (key_down(VK_SHIFT) || key_down(VK_TAB)) pad &= (uint8_t)~JOYPAD_SELECT;
        if (key_down(VK_ESCAPE)) {
            g_running = 0;
            break;
        }
        g_gb.direct.joypad = pad;

        gb_run_frame(&g_gb);

        SetDIBitsToDevice(hdc, 0, 0, GB_W, GB_H, 0, 0, 0, GB_H, g_priv.fb, &bmi, DIB_RGB_COLORS);
        PeekMessageA(&msg, NULL, 0, 0, PM_NOREMOVE);

        frame_count++;
        if (max_frames > 0 && frame_count >= max_frames) break;

        elapsed = GetTickCount() - t0;
        if (elapsed < 16u) {
            Sleep(16u - elapsed);
        }
    }

    ReleaseDC(hwnd, hdc);
    ExitProcess(0);
}

#else

int zine_gbemu_host_check_stub(void);

int zine_gbemu_host_check_stub(void) {
    return 0;
}

#endif
