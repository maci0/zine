/*
 * Animated plasma with a scroller and a square-wave tune for the browser demo:
 * a DIB section drawn by hand, text over it through GDI32, sound through
 * waveOut.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -O2 -fno-builtin -nostdlib -lwinmm -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/plasma.c -o plasma.exe
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define W 240
#define H 160
#define RATE 22050
#define STEP (RATE / 8)
#define BUFFERS 4

static const char scroller[] =
    "Zine runs this Windows program in your browser...  the pixels go through a DIB section, "
    "the text through GDI, the tune through waveOut...  press Esc to quit";

static int running = 1;
static unsigned char wave[256];
static DWORD palette[256];
static unsigned char pcm[BUFFERS][STEP];
static WAVEHDR headers[BUFFERS];

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_DESTROY || msg == WM_CLOSE || (msg == WM_KEYDOWN && wp == VK_ESCAPE)) {
        running = 0;
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* One period of a sine-like curve from 0 to 254, made of two parabolas. */
static void make_tables(void) {
    int i;
    for (i = 0; i < 128; i++) {
        int bump = i * (128 - i) * 127 / 4096;
        wave[i] = (unsigned char)(127 + bump);
        wave[i + 128] = (unsigned char)(127 - bump);
    }
    for (i = 0; i < 256; i++) {
        palette[i] = (DWORD)wave[i] << 16 | (DWORD)wave[(i + 85) & 255] << 8 | wave[(i + 170) & 255];
    }
}

static void draw_plasma(DWORD *bits, unsigned t) {
    int x, y;
    for (y = 0; y < H; y++) {
        unsigned row = wave[(unsigned)(y * 2 + (int)t) & 255] + wave[((unsigned)y + t * 3) & 255];
        for (x = 0; x < W; x++) {
            unsigned v = row + wave[((unsigned)x + t * 2) & 255] + wave[((unsigned)(x + y) + t) & 255];
            *bits++ = palette[(v / 2 + t) & 255];
        }
    }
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
    unsigned t = 0, step = 0;
    int scroll = W, i;

    wc.lpfnWndProc = wndproc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "ZinePlasma";
    RegisterClassA(&wc);
    hwnd = CreateWindowExA(0, "ZinePlasma", "Plasma", WS_POPUP | WS_VISIBLE, 0, 0, W, H, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) ExitProcess(1);

    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = W;
    bmi.bmiHeader.biHeight = -H;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    screen = GetDC(hwnd);
    dc = CreateCompatibleDC(screen);
    bitmap = CreateDIBSection(dc, &bmi, DIB_RGB_COLORS, &bits, NULL, 0);
    if (!bitmap || !bits) ExitProcess(2);
    SelectObject(dc, bitmap);
    SetBkMode(dc, TRANSPARENT);
    make_tables();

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

    while (running) {
        DWORD start = GetTickCount(), spent;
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
        draw_plasma((DWORD *)bits, t++);
        SetTextColor(dc, RGB(0, 0, 0));
        TextOutA(dc, scroll + 1, H - 17, scroller, sizeof(scroller) - 1);
        SetTextColor(dc, RGB(255, 255, 255));
        TextOutA(dc, scroll, H - 18, scroller, sizeof(scroller) - 1);
        if (--scroll < -(int)sizeof(scroller) * 6) scroll = W;
        BitBlt(screen, 0, 0, W, H, dc, 0, 0, SRCCOPY);
        spent = GetTickCount() - start;
        Sleep(spent < 33 ? 33 - spent : 1);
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
