/*
 * Win32 GDI + waveOut frontend for PureDOOM (id Software DOOM Source Code
 * License / PureDOOM) running inside Zine.
 * Built during GitHub Pages deployment with -DZINE_BUILD_DOOM against pinned
 * Daivuk/PureDOOM as a CRT-free 32-bit x86 Windows PE binary importing only
 * kernel32.dll, user32.dll, gdi32.dll, and winmm.dll.
 */

#ifdef ZINE_BUILD_DOOM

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

#define DOOM_IMPLEMENTATION
#include "PureDOOM.h"

#define DOOM_W 320
#define DOOM_H 200
#define AUDIO_BUFFERS 4
#define AUDIO_BUF_BYTES 2048

struct doom_file {
    HANDLE h;
    int eof;
};

static int g_running = 1;
static HDC g_window;
static HDC g_memdc;
static uint32_t *g_px;
static uint8_t g_pcm[AUDIO_BUFFERS][AUDIO_BUF_BYTES];
static WAVEHDR g_wavehdr[AUDIO_BUFFERS];

static void cb_print(const char *str) {
    DWORD written;
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    DWORD len = 0;
    if (!str || out == INVALID_HANDLE_VALUE || !out) return;
    while (str[len]) len++;
    if (len) WriteFile(out, str, len, &written, NULL);
}

static void *cb_malloc(int size) {
    if (size <= 0) size = 1;
    return HeapAlloc(GetProcessHeap(), 0, (SIZE_T)size);
}

static void cb_free(void *ptr) {
    if (ptr) HeapFree(GetProcessHeap(), 0, ptr);
}

static void *cb_open(const char *filename, const char *mode) {
    char path[260];
    int i = 0;
    DWORD access = GENERIC_READ;
    DWORD disp = OPEN_EXISTING;
    HANDLE h;
    struct doom_file *f;

    if (!filename || !mode) return NULL;
    while (filename[i] && i < 259) {
        path[i] = (filename[i] == '/') ? '\\' : filename[i];
        i++;
    }
    path[i] = '\0';

    if (mode[0] == 'w') {
        access = GENERIC_WRITE | GENERIC_READ;
        disp = CREATE_ALWAYS;
    } else if (mode[0] == 'a') {
        access = GENERIC_WRITE | GENERIC_READ;
        disp = OPEN_ALWAYS;
    } else if (mode[1] == '+' || (mode[1] && mode[2] == '+')) {
        access = GENERIC_READ | GENERIC_WRITE;
        disp = OPEN_EXISTING;
    }

    h = CreateFileA(path, access, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, disp, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return NULL;
    if (mode[0] == 'a') SetFilePointer(h, 0, NULL, FILE_END);

    f = (struct doom_file *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*f));
    if (!f) {
        CloseHandle(h);
        return NULL;
    }
    f->h = h;
    f->eof = 0;
    return f;
}

static void cb_close(void *handle) {
    struct doom_file *f = (struct doom_file *)handle;
    if (!f) return;
    CloseHandle(f->h);
    HeapFree(GetProcessHeap(), 0, f);
}

static int cb_read(void *handle, void *buf, int count) {
    struct doom_file *f = (struct doom_file *)handle;
    DWORD got = 0;
    if (!f || count <= 0) return 0;
    if (!ReadFile(f->h, buf, (DWORD)count, &got, NULL)) {
        f->eof = 1;
        return 0;
    }
    if ((int)got < count) f->eof = 1;
    return (int)got;
}

static int cb_write(void *handle, const void *buf, int count) {
    struct doom_file *f = (struct doom_file *)handle;
    DWORD put = 0;
    if (!f || count <= 0) return 0;
    if (!WriteFile(f->h, buf, (DWORD)count, &put, NULL)) return 0;
    return (int)put;
}

static int cb_seek(void *handle, int offset, doom_seek_t origin) {
    struct doom_file *f = (struct doom_file *)handle;
    DWORD method = FILE_BEGIN;
    DWORD res;
    if (!f) return -1;
    if (origin == DOOM_SEEK_CUR) method = FILE_CURRENT;
    else if (origin == DOOM_SEEK_END) method = FILE_END;
    res = SetFilePointer(f->h, offset, NULL, method);
    if (res == INVALID_SET_FILE_POINTER) return -1;
    f->eof = 0;
    return 0;
}

static int cb_tell(void *handle) {
    struct doom_file *f = (struct doom_file *)handle;
    DWORD res;
    if (!f) return -1;
    res = SetFilePointer(f->h, 0, NULL, FILE_CURRENT);
    return (res == INVALID_SET_FILE_POINTER) ? -1 : (int)res;
}

static int cb_eof(void *handle) {
    struct doom_file *f = (struct doom_file *)handle;
    return f ? f->eof : 1;
}

static void cb_gettime(int *sec, int *usec) {
    DWORD ms = GetTickCount();
    *sec = (int)(ms / 1000u);
    *usec = (int)((ms % 1000u) * 1000u);
}

static void cb_exit(int code) {
    g_running = 0;
    ExitProcess((UINT)code);
}

static char *cb_getenv(const char *var) {
    static char wad_dir[] = "C:";
    if (!var) return NULL;
    if ((var[0] == 'D' && var[1] == 'O' && var[2] == 'O' && var[3] == 'M') ||
        (var[0] == 'H' && var[1] == 'O' && var[2] == 'M' && var[3] == 'E' && var[4] == '\0')) {
        return wad_dir;
    }
    return NULL;
}

static doom_key_t vk_to_doom(WPARAM vk) {
    if (vk >= 'A' && vk <= 'Z') return (doom_key_t)(DOOM_KEY_A + (vk - 'A'));
    if (vk >= '0' && vk <= '9') return (doom_key_t)(DOOM_KEY_0 + (vk - '0'));
    switch (vk) {
        case VK_LEFT:       return DOOM_KEY_LEFT_ARROW;
        case VK_RIGHT:      return DOOM_KEY_RIGHT_ARROW;
        case VK_UP:         return DOOM_KEY_UP_ARROW;
        case VK_DOWN:       return DOOM_KEY_DOWN_ARROW;
        case VK_CONTROL:    return DOOM_KEY_CTRL;
        case VK_SPACE:      return DOOM_KEY_SPACE;
        case VK_SHIFT:      return DOOM_KEY_SHIFT;
        case VK_MENU:       return DOOM_KEY_ALT;
        case VK_RETURN:     return DOOM_KEY_ENTER;
        case VK_ESCAPE:     return DOOM_KEY_ESCAPE;
        case VK_TAB:        return DOOM_KEY_TAB;
        case VK_BACK:       return DOOM_KEY_BACKSPACE;
        case VK_OEM_COMMA:  return DOOM_KEY_COMMA;
        case VK_OEM_PERIOD: return DOOM_KEY_PERIOD;
        case VK_OEM_MINUS:  return DOOM_KEY_MINUS;
        case VK_OEM_PLUS:   return DOOM_KEY_EQUALS;
        case VK_F1:         return DOOM_KEY_F1;
        case VK_F2:         return DOOM_KEY_F2;
        case VK_F3:         return DOOM_KEY_F3;
        case VK_F4:         return DOOM_KEY_F4;
        case VK_F5:         return DOOM_KEY_F5;
        case VK_F6:         return DOOM_KEY_F6;
        case VK_F7:         return DOOM_KEY_F7;
        case VK_F8:         return DOOM_KEY_F8;
        case VK_F9:         return DOOM_KEY_F9;
        case VK_F10:        return DOOM_KEY_F10;
        case VK_F11:        return DOOM_KEY_F11;
        case VK_F12:        return DOOM_KEY_F12;
        default:            return DOOM_KEY_UNKNOWN;
    }
}

static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    doom_key_t dk;
    switch (msg) {
        case WM_CLOSE:
        case WM_DESTROY:
            g_running = 0;
            PostQuitMessage(0);
            return 0;
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN:
            dk = vk_to_doom(wp);
            if (dk != DOOM_KEY_UNKNOWN) doom_key_down(dk);
            return 0;
        case WM_KEYUP:
        case WM_SYSKEYUP:
            dk = vk_to_doom(wp);
            if (dk != DOOM_KEY_UNKNOWN) doom_key_up(dk);
            return 0;
        case WM_LBUTTONDOWN:
            doom_key_down(DOOM_KEY_CTRL);
            return 0;
        case WM_LBUTTONUP:
            doom_key_up(DOOM_KEY_CTRL);
            return 0;
        case WM_RBUTTONDOWN:
            doom_key_down(DOOM_KEY_SPACE);
            return 0;
        case WM_RBUTTONUP:
            doom_key_up(DOOM_KEY_SPACE);
            return 0;
        default:
            return DefWindowProcA(hwnd, msg, wp, lp);
    }
}

static void present_frame(void) {
    const unsigned char *fb = doom_get_framebuffer(4);
    uint32_t i;
    if (!fb || !g_px) return;
    for (i = 0; i < DOOM_W * DOOM_H; i++) {
        uint32_t r = fb[i * 4 + 0];
        uint32_t g = fb[i * 4 + 1];
        uint32_t b = fb[i * 4 + 2];
        g_px[i] = (r << 16) | (g << 8) | b;
    }
    BitBlt(g_window, 0, 0, DOOM_W, DOOM_H, g_memdc, 0, 0, SRCCOPY);
}

void WinMainCRTStartup(void) {
    HINSTANCE hInst = GetModuleHandleA(NULL);
    WNDCLASSA wc;
    BITMAPINFO bmi;
    HBITMAP bmp;
    HWND hwnd;
    HWAVEOUT audio = NULL;
    char arg0[] = "doom.exe";
    char *argv[1];
    int i;

    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = WndProc;
    wc.hInstance = hInst;
    wc.lpszClassName = "ZineDOOM";
    RegisterClassA(&wc);

    hwnd = CreateWindowExA(
        0, "ZineDOOM", "DOOM (Shareware)",
        WS_POPUP | WS_VISIBLE,
        0, 0, DOOM_W, DOOM_H,
        NULL, NULL, hInst, NULL
    );
    if (!hwnd) ExitProcess(1);
    ShowWindow(hwnd, SW_SHOW);
    g_window = GetDC(hwnd);

    memset(&bmi, 0, sizeof(bmi));
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = DOOM_W;
    bmi.bmiHeader.biHeight = -DOOM_H;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    g_memdc = CreateCompatibleDC(g_window);
    bmp = CreateDIBSection(g_memdc, &bmi, DIB_RGB_COLORS, (void **)&g_px, NULL, 0);
    if (!bmp || !g_px) ExitProcess(2);
    SelectObject(g_memdc, bmp);

    {
        WAVEFORMATEX wf;
        memset(&wf, 0, sizeof(wf));
        wf.wFormatTag = WAVE_FORMAT_PCM;
        wf.nChannels = 2;
        wf.nSamplesPerSec = DOOM_SAMPLERATE;
        wf.wBitsPerSample = 16;
        wf.nBlockAlign = 4;
        wf.nAvgBytesPerSec = DOOM_SAMPLERATE * 4;
        if (waveOutOpen(&audio, WAVE_MAPPER, &wf, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
            audio = NULL;
        }
        for (i = 0; audio && i < AUDIO_BUFFERS; i++) {
            memset(&g_wavehdr[i], 0, sizeof(WAVEHDR));
            g_wavehdr[i].lpData = (LPSTR)g_pcm[i];
            g_wavehdr[i].dwBufferLength = AUDIO_BUF_BYTES;
            waveOutPrepareHeader(audio, &g_wavehdr[i], sizeof(WAVEHDR));
            g_wavehdr[i].dwFlags |= WHDR_DONE;
        }
    }

    doom_set_print(cb_print);
    doom_set_malloc(cb_malloc, cb_free);
    doom_set_file_io(cb_open, cb_close, cb_read, cb_write, cb_seek, cb_tell, cb_eof);
    doom_set_gettime(cb_gettime);
    doom_set_exit(cb_exit);
    doom_set_getenv(cb_getenv);

    doom_set_default_int("screenblocks", 10);

    argv[0] = arg0;
    doom_init(1, argv, DOOM_FLAG_HIDE_MUSIC_OPTIONS);

    while (g_running) {
        MSG msg;
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) {
                g_running = 0;
                break;
            }
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        if (!g_running) break;

        doom_update();
        present_frame();

        if (audio) {
            for (i = 0; i < AUDIO_BUFFERS; i++) {
                if (g_wavehdr[i].dwFlags & WHDR_DONE) {
                    short *buf = doom_get_sound_buffer();
                    if (buf) {
                        memcpy(g_pcm[i], buf, AUDIO_BUF_BYTES);
                        g_wavehdr[i].dwFlags &= ~(DWORD)WHDR_DONE;
                        if (waveOutWrite(audio, &g_wavehdr[i], sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
                            audio = NULL;
                            break;
                        }
                    }
                    break;
                }
            }
        }
        Sleep(10);
    }

    if (audio) {
        waveOutReset(audio);
        waveOutClose(audio);
    }
    ReleaseDC(hwnd, g_window);
    ExitProcess(0);
}

#else

int zine_doom_host_check_stub(void);

int zine_doom_host_check_stub(void) {
    return 0;
}

#endif
