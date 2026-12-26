/*
 * Hyperspace 3D texture-mapped wormhole tunnel with warp stars and a 4-channel
 * procedural techno synth, for Zine: 256-color DIB section and waveOut, no CRT.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -O2 -fno-builtin -nostdlib -lwinmm -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/tunnel.c -o tunnel.exe
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define W 240
#define H 160
#define LUT_W (W * 2)
#define LUT_H (H * 2)
#define FRAME_MS 16
#define THEME_MS 10000
#define NUM_THEMES 4
#define NUM_STARS 72
#define RATE 22050
#define STEP (RATE / 16) /* 62.5 ms per 16th-note step (240 BPM / 16ths) */
#define BUFFERS 4

/*
 * Palette layout (256 entries):
 *   0..239 : 15 brightness/fog levels (0=dark abyss .. 14=full bright) x 16 texture shades
 *   240..255 : bright warp star colors
 */
static const DWORD theme_stops[NUM_THEMES][4] = {
    { 0x040818, 0x0C3888, 0x20C8F8, 0xE8FFFF }, /* Cyber Neon */
    { 0x180404, 0x801808, 0xF86810, 0xFFF498 }, /* Magma Core */
    { 0x041408, 0x0C6828, 0x28E868, 0xE4FFD8 }, /* Matrix Circuit */
    { 0x140420, 0x6C1498, 0xF038B8, 0xFFE8FF }  /* Hyper Vortex */
};

static int running = 1;
static int manual_theme = -1;
static int turbo = 0;
static int mouse_active = 0;
static int mouse_x = W / 2;
static int mouse_y = H / 2;

static unsigned char sintab[256];
static unsigned char dist_lut[LUT_H][LUT_W];
static unsigned char ang_lut[LUT_H][LUT_W];
static unsigned char fog_lut[LUT_H][LUT_W];
static unsigned char textures[NUM_THEMES][256][256];

static int star_x[NUM_STARS];
static int star_y[NUM_STARS];
static int star_z[NUM_STARS];

static unsigned char pcm[BUFFERS][STEP];
static WAVEHDR headers[BUFFERS];

static DWORD rng_state = 0x13579BDFu;
static DWORD next_rng(void) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 17;
    rng_state ^= rng_state << 5;
    return rng_state;
}

static int sin_i(DWORD a) {
    return (int)sintab[a & 255] - 127;
}

static int cos_i(DWORD a) {
    return (int)sintab[(a + 64) & 255] - 127;
}

static DWORD mix_rgb(DWORD a, DWORD b, DWORD part) {
    DWORD rest = 256 - part;
    return (((a & 0xFF00FFu) * rest + (b & 0xFF00FFu) * part) >> 8 & 0xFF00FFu)
         | (((a & 0x00FF00u) * rest + (b & 0x00FF00u) * part) >> 8 & 0x00FF00u);
}

static unsigned int isqrt32(unsigned int n) {
    unsigned int r = 0, bit = 1u << 30;
    while (bit > n) bit >>= 2;
    while (bit != 0) {
        if (n >= r + bit) {
            n -= r + bit;
            r = (r >> 1) + bit;
        } else {
            r >>= 1;
        }
        bit >>= 2;
    }
    return r;
}

/* Integer atan2 returning 0..255 across the full circle. */
static unsigned char iatan2_256(int y, int x) {
    int ax = x < 0 ? -x : x;
    int ay = y < 0 ? -y : y;
    int oct, q;
    if (ax == 0 && ay == 0) return 0;
    if (ax >= ay) {
        /* 0..32 */
        q = (ay * 32) / ax;
        /* Small correction for atan linearity: q + q*(32-q)/128 */
        oct = q + (q * (32 - q)) / 128;
    } else {
        q = (ax * 32) / ay;
        oct = 64 - (q + (q * (32 - q)) / 128);
    }
    if (x >= 0 && y >= 0) return (unsigned char)(oct & 255);
    if (x < 0 && y >= 0) return (unsigned char)((128 - oct) & 255);
    if (x < 0 && y < 0) return (unsigned char)((128 + oct) & 255);
    return (unsigned char)((256 - oct) & 255);
}

static void init_tables(void) {
    int x, y, i;
    for (i = 0; i < 128; i++) {
        int bump = i * (128 - i) * 127 / 4096;
        sintab[i] = (unsigned char)(127 + bump);
        sintab[i + 128] = (unsigned char)(127 - bump);
    }

    for (y = 0; y < LUT_H; y++) {
        int dy = y - H;
        for (x = 0; x < LUT_W; x++) {
            int dx = x - W;
            unsigned int r = isqrt32((unsigned int)(dx * dx + dy * dy) * 16u);
            unsigned int d = (r < 8u) ? 255u : (9800u / r);
            int fog = (int)(r / 28u);
            if (fog > 14) fog = 14;
            dist_lut[y][x] = (unsigned char)(d & 255u);
            ang_lut[y][x] = iatan2_256(dy, dx);
            fog_lut[y][x] = (unsigned char)(fog * 16);
        }
    }

    /* Generate 4 procedural 256x256 textures, each in range 0..15. */
    for (y = 0; y < 256; y++) {
        for (x = 0; x < 256; x++) {
            int gx = x & 31, gy = y & 31;
            int border = (gx < 2 || gy < 2 || gx > 30 || gy > 30);
            int inner = (gx > 12 && gx < 19 && gy > 12 && gy < 19);
            int t0 = border ? 15 : inner ? 11 : (((x ^ y) >> 3) & 7) + 1;

            int v1 = sin_i((DWORD)(x * 2 + sin_i((DWORD)(y * 3)) / 4))
                   + sin_i((DWORD)(y * 3 + cos_i((DWORD)(x * 2)) / 4))
                   + sin_i((DWORD)((x + y) * 2));
            int t1 = (v1 + 384) * 15 / 768;
            if (t1 < 0) t1 = 0;
            if (t1 > 15) t1 = 15;

            /* Circuit traces: orthogonal glowing tracks and pads. */
            int cx = x & 63, cy = y & 63;
            int trace = (cx == 8 || cx == 9 || cy == 24 || cy == 25 || (cx == cy && cx < 32));
            int pad = ((cx - 8) * (cx - 8) + (cy - 24) * (cy - 24)) < 25;
            int t2 = pad ? 15 : trace ? 12 : ((x & 15) == 0 || (y & 15) == 0 ? 5 : 2);

            /* Twisted spiral vortex + glowing rings. */
            int sw = ((x + y * 2) & 31);
            int ring = (y & 31) < 3;
            int t3 = ring ? 15 : (sw < 16 ? (sw * 13 / 15) : ((31 - sw) * 13 / 15));

            textures[0][y][x] = (unsigned char)t0;
            textures[1][y][x] = (unsigned char)t1;
            textures[2][y][x] = (unsigned char)t2;
            textures[3][y][x] = (unsigned char)t3;
        }
    }

    for (i = 0; i < NUM_STARS; i++) {
        star_x[i] = (int)(next_rng() % 512u) - 256;
        star_y[i] = (int)(next_rng() % 512u) - 256;
        star_z[i] = (int)(next_rng() % 240u) + 16;
    }
}

static void update_palette(HDC dc, int cur_theme, int next_theme, DWORD blend, DWORD pulse) {
    static DWORD colors[256];
    int fog, shade;
    for (shade = 0; shade < 16; shade++) {
        int seg = (shade * 3) / 15;
        int frac = ((shade * 3) % 15) * 256 / 15;
        DWORD c0, c1, base;
        if (seg >= 3) {
            seg = 2;
            frac = 256;
        }
        c0 = mix_rgb(theme_stops[cur_theme][seg], theme_stops[cur_theme][seg + 1], (DWORD)frac);
        c1 = mix_rgb(theme_stops[next_theme][seg], theme_stops[next_theme][seg + 1], (DWORD)frac);
        base = mix_rgb(c0, c1, blend);
        if (pulse > 0 && shade >= 12) base = mix_rgb(base, 0xFFFFFFu, pulse);
        for (fog = 0; fog < 15; fog++) {
            /* Distance fog curve: deeper into center fades cleanly to black. */
            DWORD f = (DWORD)(fog * fog * 256 / 196);
            if (f > 256) f = 256;
            colors[fog * 16 + shade] = mix_rgb(0x000000u, base, f);
        }
    }
    for (shade = 0; shade < 16; shade++) {
        DWORD bright = (DWORD)(shade * 17);
        colors[240 + shade] = mix_rgb(0x081020u, 0xFFFFFFu, bright);
    }
    SetDIBColorTable(dc, 0, 256, (const RGBQUAD *)(const void *)colors);
}

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_DESTROY || msg == WM_CLOSE) {
        running = 0;
        return 0;
    }
    if (msg == WM_KEYDOWN) {
        if (wp == VK_ESCAPE) {
            running = 0;
            return 0;
        }
        if (wp == VK_SPACE) {
            manual_theme = (manual_theme < 0 ? 1 : (manual_theme + 1) % NUM_THEMES);
            return 0;
        }
        if (wp == 'S') {
            turbo = !turbo;
            return 0;
        }
    }
    if (msg == WM_LBUTTONDOWN) {
        manual_theme = (manual_theme < 0 ? 1 : (manual_theme + 1) % NUM_THEMES);
        return 0;
    }
    if (msg == WM_MOUSEMOVE) {
        mouse_x = (int)(short)(lp & 0xFFFF);
        mouse_y = (int)(short)((lp >> 16) & 0xFFFF);
        mouse_active = 1;
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* 4-channel procedural techno synth: kick + hi-hat + acid bass + trance arp. */
static void fill_audio(unsigned char *out, unsigned step) {
    /* D minor progression: Dm, Bb, C, Am (phase increment per sample, 65536 = 1 cycle). */
    static const unsigned short bass_notes[4] = { 218, 173, 194, 163 };
    static const unsigned short arp_notes[4][8] = {
        { 872, 1038, 1308, 1744, 1308, 1038, 1556, 1308 },
        { 692,  872, 1038, 1384, 1038,  872, 1308, 1038 },
        { 778,  980, 1165, 1556, 1165,  980, 1468, 1165 },
        { 654,  778,  980, 1308,  980,  778, 1165,  980 }
    };
    unsigned bar = (step / 16) % 4;
    unsigned beat_sub = step & 3;
    unsigned short bass_inc = bass_notes[bar];
    unsigned short arp_inc = arp_notes[bar][step & 7];
    unsigned int bass_p = (step & 15) * STEP * bass_inc;
    unsigned int arp_p = 0;
    unsigned int kick_p = 0;
    unsigned int kick_freq = 900;
    unsigned int lfsr = 0xACE1u ^ (step * 7919u);
    int is_kick = (beat_sub == 0);
    int is_hat = (beat_sub == 2);
    unsigned int i;

    for (i = 0; i < STEP; i++) {
        int mix = 0;
        /* Kick drum: exponentially decaying pitch sweep on every 4th 16th. */
        if (is_kick && i < STEP) {
            int env = 42 - (int)(i * 42 / STEP);
            kick_p += kick_freq;
            if ((i & 7) == 0 && kick_freq > 140) kick_freq = kick_freq * 96 / 100;
            mix += ((kick_p & 0x8000u) ? env : -env);
        }
        /* Crisp hi-hat on offbeat. */
        if (is_hat && i < STEP / 2) {
            int henv = 18 - (int)(i * 18 / (STEP / 2));
            lfsr = (lfsr >> 1) ^ (-(lfsr & 1u) & 0xB400u);
            mix += (lfsr & 1u) ? henv : -henv;
        }
        /* Acid sawtooth bass with syncopated gate. */
        bass_p += bass_inc;
        if (beat_sub != 0) {
            int saw = (int)((bass_p >> 10) & 63u) - 32;
            mix += (saw * 22) >> 5;
        }
        /* Trance square/pulse lead arp. */
        arp_p += arp_inc;
        {
            int aenv = 20 - (int)(i * 16 / STEP);
            mix += ((arp_p & 0xC000u) ? aenv : -aenv);
        }
        mix += 128;
        if (mix < 0) mix = 0;
        if (mix > 255) mix = 255;
        out[i] = (unsigned char)mix;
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
    wc.lpszClassName = "ZineTunnel";
    RegisterClassA(&wc);
    hwnd = CreateWindowExA(0, "ZineTunnel", "Hyperspace Tunnel", WS_POPUP | WS_VISIBLE, 0, 0, W, H, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) ExitProcess(1);

    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = W;
    bmi.bmiHeader.biHeight = -H;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 8;
    screen = GetDC(hwnd);
    dc = CreateCompatibleDC(screen);
    bitmap = CreateDIBSection(dc, &bmi, DIB_RGB_COLORS, &bits, NULL, 0);
    if (!bitmap || !bits) ExitProcess(2);
    SelectObject(dc, bitmap);
    init_tables();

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
        int cur_theme, next_theme;
        DWORD blend = 0, pulse;
        int ox, oy, shift_u, shift_v, twist;
        unsigned char *fb = (unsigned char *)bits;
        int x, y;

        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) running = 0;
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        while (audio && (headers[step % BUFFERS].dwFlags & WHDR_DONE)) {
            WAVEHDR *header = &headers[step % BUFFERS];
            fill_audio((unsigned char *)header->lpData, step);
            header->dwFlags &= ~(DWORD)WHDR_DONE;
            if (waveOutWrite(audio, header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) audio = NULL;
            step++;
        }

        if (manual_theme >= 0) {
            cur_theme = manual_theme;
            next_theme = manual_theme;
        } else {
            DWORD seg = ms / THEME_MS;
            DWORD rem = ms % THEME_MS;
            cur_theme = (int)(seg % NUM_THEMES);
            next_theme = (int)((seg + 1) % NUM_THEMES);
            if (rem > THEME_MS - 1536) blend = (rem - (THEME_MS - 1536)) / 6;
        }

        /* Beat pulse synced to 4 Hz kick (250ms per beat). */
        {
            DWORD bm = ms % 250u;
            pulse = bm < 90u ? (90u - bm) * 2u : 0u;
        }
        update_palette(dc, cur_theme, next_theme, blend, pulse);

        if (mouse_active) {
            ox = W - mouse_x;
            oy = H - mouse_y;
            if (ox < 8) ox = 8;
            if (ox > W - 8) ox = W - 8;
            if (oy < 8) oy = 8;
            if (oy > H - 8) oy = H - 8;
        } else {
            ox = W / 2 + (sin_i(t) * (W / 3)) / 127;
            oy = H / 2 + (cos_i(t * 3 / 4) * (H / 3)) / 127;
        }

        shift_u = (int)(t * (turbo ? 6u : 3u));
        shift_v = (int)(t + (DWORD)(sin_i(t / 2) / 2));
        twist = sin_i(t / 3) / 16;

        for (y = 0; y < H; y++) {
            const unsigned char *drow = dist_lut[oy + y] + ox;
            const unsigned char *arow = ang_lut[oy + y] + ox;
            const unsigned char *frow = fog_lut[oy + y] + ox;
            unsigned char *out = fb + y * W;
            const unsigned char (*tex)[256] = textures[cur_theme];
            for (x = 0; x < W; x++) {
                unsigned int u = ((unsigned int)drow[x] + (unsigned int)shift_u) & 255u;
                unsigned int v = ((unsigned int)arow[x] + (unsigned int)shift_v + (unsigned int)((int)drow[x] * twist / 32)) & 255u;
                out[x] = (unsigned char)(frow[x] | tex[u][v]);
            }
        }

        /* Warp stars streaking out from the tunnel vanishing point. */
        {
            int cx = W - ox;
            int cy = H - oy;
            int speed = turbo ? 7 : 4;
            for (i = 0; i < NUM_STARS; i++) {
                int sx, sy, br;
                star_z[i] -= speed;
                if (star_z[i] <= 4) {
                    star_x[i] = (int)(next_rng() % 512u) - 256;
                    star_y[i] = (int)(next_rng() % 512u) - 256;
                    star_z[i] = 240;
                }
                sx = cx + (star_x[i] * 90) / star_z[i];
                sy = cy + (star_y[i] * 90) / star_z[i];
                if (sx >= 1 && sx < W - 1 && sy >= 1 && sy < H - 1) {
                    br = 15 - (star_z[i] * 15) / 240;
                    if (br < 2) br = 2;
                    fb[sy * W + sx] = (unsigned char)(240 + br);
                    if (star_z[i] < 100) {
                        fb[sy * W + sx + 1] = (unsigned char)(240 + br);
                        fb[(sy + 1) * W + sx] = (unsigned char)(240 + br);
                    }
                }
            }
        }

        BitBlt(screen, 0, 0, W, H, dc, 0, 0, SRCCOPY);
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

int zine_tunnel_host_check_stub(void);

int zine_tunnel_host_check_stub(void) {
    return 0;
}

#endif
