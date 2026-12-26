/*
 * Comanche-style 3D Voxel Space terrain flyover with atmospheric fog, multiple
 * biomes, interactive flight controls, and a procedural ambient synth soundtrack.
 * 256-color DIB section and waveOut, no C runtime.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -O2 -fno-builtin -nostdlib -lwinmm -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/voxel.c -o voxel.exe
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define W 240
#define H 160
#define MAP_SIZE 256
#define MAP_MASK 255
#define WATER_LEVEL 46
#define FRAME_MS 16
#define BIOME_COUNT 4
#define RATE 22050
#define STEP (RATE / 8)
#define BUFFERS 4

/*
 * Palette layout (256 colors):
 *   0..191  : 4 distance-fog bands (0=near .. 3=horizon mist) x 48 terrain shades
 *             (0..7 water, 8..15 sand/shore, 16..31 grass/valley, 32..41 rock, 42..47 snow/peak)
 *   192..255: 64 sky gradient colors (192=zenith .. 255=horizon glow)
 */
typedef struct {
    DWORD water_lo, water_hi;
    DWORD shore;
    DWORD grass_lo, grass_hi;
    DWORD rock_lo, rock_hi;
    DWORD snow;
    DWORD sky_top, sky_mid, sky_hor;
    DWORD sun;
} Biome;

static const Biome biomes[BIOME_COUNT] = {
    /* Alpine Peaks */
    { 0x0A2A5E, 0x2068A8, 0xC8B480, 0x1E5420, 0x5A9638, 0x5C544C, 0x948A80, 0xF4F8FF, 0x184898, 0x6AA8E0, 0xC8E2F4, 0xFFFCE0 },
    /* Mars Canyon */
    { 0x3A1008, 0x6C2210, 0x9E4220, 0x8A3214, 0xCC5A28, 0xA84A24, 0xE88248, 0xF8C898, 0x240810, 0x7A241E, 0xE88854, 0xFFE8B0 },
    /* Sunset Archipelago */
    { 0x101848, 0x2C4088, 0xD89860, 0x284C30, 0x648838, 0x6C4454, 0xB86860, 0xFFE4B8, 0x1C1448, 0x8C2C68, 0xFF8C48, 0xFFF090 },
    /* Cyber Grid */
    { 0x040818, 0x0A2448, 0x105888, 0x082038, 0x1888A8, 0x381878, 0xA828D8, 0x48FFF0, 0x040414, 0x18083C, 0x58187C, 0xFF48C8 }
};

static int running = 1;
static int biome_idx = 0;
static int palette_dirty = 1;
static int autopilot = 1;
static int key_left = 0, key_right = 0, key_up = 0, key_down = 0;

static unsigned char sintab[256];
static unsigned char heightmap[MAP_SIZE][MAP_SIZE];
static unsigned char colormap[MAP_SIZE][MAP_SIZE]; /* 0..47 terrain shade */
static unsigned char pcm[BUFFERS][STEP];
static WAVEHDR headers[BUFFERS];

static int sin_i(DWORD a) { return (int)sintab[a & 255] - 127; }
static int cos_i(DWORD a) { return (int)sintab[(a + 64) & 255] - 127; }

static DWORD mix_rgb(DWORD a, DWORD b, DWORD part) {
    DWORD rest = 256 - part;
    return (((a & 0xFF00FFu) * rest + (b & 0xFF00FFu) * part) >> 8 & 0xFF00FFu)
         | (((a & 0x00FF00u) * rest + (b & 0x00FF00u) * part) >> 8 & 0x00FF00u);
}

static unsigned int hash2d(int x, int y) {
    unsigned int n = (unsigned int)((x & 255) * 374761393 + (y & 255) * 668265263);
    n = (n ^ (n >> 13)) * 1274126177u;
    return (n ^ (n >> 16)) & 255u;
}

/* Smooth tileable bilinear value noise at grid period `period` (power of 2). */
static int value_noise(int x, int y, int period) {
    int shift = 0, p = period;
    int cell, x0, y0, x1, y1, fx, fy;
    int v00, v10, v01, v11, top, bot;
    while (p > 1) { p >>= 1; shift++; }
    cell = 256 >> shift;
    x0 = (x / cell) & (period - 1);
    y0 = (y / cell) & (period - 1);
    x1 = (x0 + 1) & (period - 1);
    y1 = (y0 + 1) & (period - 1);
    fx = (x % cell) * 256 / cell;
    fy = (y % cell) * 256 / cell;
    /* Smoothstep: 3t^2 - 2t^3 in 0..256 */
    fx = (fx * fx * (768 - 2 * fx)) >> 16;
    fy = (fy * fy * (768 - 2 * fy)) >> 16;
    v00 = (int)hash2d(x0 * (256 / period), y0 * (256 / period));
    v10 = (int)hash2d(x1 * (256 / period), y0 * (256 / period));
    v01 = (int)hash2d(x0 * (256 / period), y1 * (256 / period));
    v11 = (int)hash2d(x1 * (256 / period), y1 * (256 / period));
    top = v00 + (((v10 - v00) * fx) >> 8);
    bot = v01 + (((v11 - v01) * fx) >> 8);
    return top + (((bot - top) * fy) >> 8);
}

static void generate_terrain(void) {
    int x, y, i;
    for (i = 0; i < 128; i++) {
        int bump = i * (128 - i) * 127 / 4096;
        sintab[i] = (unsigned char)(127 + bump);
        sintab[i + 128] = (unsigned char)(127 - bump);
    }

    for (y = 0; y < MAP_SIZE; y++) {
        for (x = 0; x < MAP_SIZE; x++) {
            int h = value_noise(x, y, 4) * 12
                  + value_noise(x, y, 8) * 6
                  + value_noise(x, y, 16) * 3
                  + value_noise(x, y, 32) * 2
                  + value_noise(x, y, 64);
            h = h / 24;
            /* Sculpt dramatic ridged mountains and deep valleys. */
            if (h > 115) h = 115 + (h - 115) * 3 / 2;
            if (h < WATER_LEVEL) h = WATER_LEVEL;
            if (h > 240) h = 240;
            heightmap[y][x] = (unsigned char)h;
        }
    }

    for (y = 0; y < MAP_SIZE; y++) {
        for (x = 0; x < MAP_SIZE; x++) {
            int h = heightmap[y][x];
            int slope = (int)heightmap[y][(x + 1) & MAP_MASK] - (int)heightmap[y][(x - 1) & MAP_MASK]
                      + (int)heightmap[(y + 1) & MAP_MASK][x] - (int)heightmap[(y - 1) & MAP_MASK][x];
            int shade;
            if (h <= WATER_LEVEL) {
                int ripple = (sin_i((DWORD)(x * 6 + y * 4)) + 128) >> 5;
                shade = ripple & 7;
            } else if (h < WATER_LEVEL + 10) {
                shade = 8 + ((h - WATER_LEVEL) * 7 / 10);
            } else if (h < 125) {
                int lit = 8 + slope / 2;
                if (lit < 0) lit = 0;
                if (lit > 15) lit = 15;
                shade = 16 + lit;
            } else if (h < 180) {
                int lit = 5 + slope / 3;
                if (lit < 0) lit = 0;
                if (lit > 9) lit = 9;
                shade = 32 + lit;
            } else {
                int lit = 3 + slope / 4;
                if (lit < 0) lit = 0;
                if (lit > 5) lit = 5;
                shade = 42 + lit;
            }
            colormap[y][x] = (unsigned char)shade;
        }
    }
}

static void apply_biome(HDC dc, int idx) {
    static DWORD colors[256];
    const Biome *b = &biomes[idx];
    DWORD base[48];
    int i, fog;

    for (i = 0; i < 8; i++) base[i] = mix_rgb(b->water_lo, b->water_hi, (DWORD)(i * 256 / 7));
    for (i = 0; i < 8; i++) base[8 + i] = mix_rgb(b->shore, b->grass_lo, (DWORD)(i * 192 / 7));
    for (i = 0; i < 16; i++) base[16 + i] = mix_rgb(b->grass_lo, b->grass_hi, (DWORD)(i * 256 / 15));
    for (i = 0; i < 10; i++) base[32 + i] = mix_rgb(b->rock_lo, b->rock_hi, (DWORD)(i * 256 / 9));
    for (i = 0; i < 6; i++) base[42 + i] = mix_rgb(b->rock_hi, b->snow, (DWORD)(64 + i * 192 / 5));

    for (fog = 0; fog < 4; fog++) {
        static const DWORD fog_amt[4] = { 0, 56, 132, 204 };
        for (i = 0; i < 48; i++) {
            colors[fog * 48 + i] = mix_rgb(base[i], b->sky_hor, fog_amt[fog]);
        }
    }
    for (i = 0; i < 64; i++) {
        DWORD c = (i < 32)
            ? mix_rgb(b->sky_top, b->sky_mid, (DWORD)(i * 8))
            : mix_rgb(b->sky_mid, b->sky_hor, (DWORD)((i - 32) * 8));
        colors[192 + i] = c;
    }
    colors[255] = b->sun;
    SetDIBColorTable(dc, 0, 256, (const RGBQUAD *)(const void *)colors);
    palette_dirty = 0;
}

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_DESTROY || msg == WM_CLOSE) {
        running = 0;
        return 0;
    }
    if (msg == WM_KEYDOWN) {
        if (wp == VK_ESCAPE) { running = 0; return 0; }
        if (wp == VK_LEFT || wp == 'A') { key_left = 1; autopilot = 0; return 0; }
        if (wp == VK_RIGHT || wp == 'D') { key_right = 1; autopilot = 0; return 0; }
        if (wp == VK_UP || wp == 'W') { key_up = 1; autopilot = 0; return 0; }
        if (wp == VK_DOWN || wp == 'S') { key_down = 1; autopilot = 0; return 0; }
        if (wp == VK_SPACE || wp == 'C') {
            biome_idx = (biome_idx + 1) % BIOME_COUNT;
            palette_dirty = 1;
            return 0;
        }
        if (wp == 'M') {
            autopilot = !autopilot;
            return 0;
        }
    }
    if (msg == WM_KEYUP) {
        if (wp == VK_LEFT || wp == 'A') key_left = 0;
        if (wp == VK_RIGHT || wp == 'D') key_right = 0;
        if (wp == VK_UP || wp == 'W') key_up = 0;
        if (wp == VK_DOWN || wp == 'S') key_down = 0;
        return 0;
    }
    if (msg == WM_LBUTTONDOWN) {
        biome_idx = (biome_idx + 1) % BIOME_COUNT;
        palette_dirty = 1;
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* Soaring ambient synth pad + shimmering pentatonic arpeggio. */
static void fill_audio(unsigned char *out, unsigned step) {
    static const unsigned short pad1[4] = { 389, 327, 291, 347 }; /* C, A, G, Bb */
    static const unsigned short pad2[4] = { 583, 490, 437, 520 };
    static const unsigned short arp[4][8] = {
        { 1556, 1960, 2331, 3112, 2331, 1960, 2616, 1960 },
        { 1308, 1556, 1960, 2616, 1960, 1556, 2331, 1556 },
        { 1165, 1468, 1746, 2331, 1746, 1468, 1960, 1468 },
        { 1384, 1746, 2076, 2768, 2076, 1746, 2331, 1746 }
    };
    unsigned bar = (step / 16) % 4;
    unsigned short f1 = pad1[bar];
    unsigned short f2 = pad2[bar];
    unsigned short fa = arp[bar][step & 7];
    unsigned int p1 = (step & 15) * STEP * f1;
    unsigned int p2 = (step & 15) * STEP * (f2 + 2);
    unsigned int pa = 0;
    unsigned int i;

    for (i = 0; i < STEP; i++) {
        int tri1, tri2, bell, env, s;
        p1 += f1;
        p2 += (unsigned int)f2 + 2u;
        pa += fa;
        tri1 = (int)((p1 >> 10) & 63u);
        if (tri1 >= 32) tri1 = 63 - tri1;
        tri1 -= 16;
        tri2 = (int)((p2 >> 10) & 63u);
        if (tri2 >= 32) tri2 = 63 - tri2;
        tri2 -= 16;
        env = 18 - (int)(i * 16 / STEP);
        bell = ((pa & 0x8000u) ? env : -env);
        s = 128 + tri1 + (tri2 * 3 / 4) + bell;
        if (s < 0) s = 0;
        if (s > 255) s = 255;
        out[i] = (unsigned char)s;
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
    int cam_x = 128 << 16;
    int cam_y = 128 << 16;
    int cam_h = 150;
    int cam_angle = 0;   /* 0..255 * 16 fixed */
    int horizon = 64;
    int i;

    wc.lpfnWndProc = wndproc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "ZineVoxel";
    RegisterClassA(&wc);
    hwnd = CreateWindowExA(0, "ZineVoxel", "Voxel Space 3D", WS_POPUP | WS_VISIBLE, 0, 0, W, H, NULL, NULL, wc.hInstance, NULL);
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
    generate_terrain();
    apply_biome(dc, biome_idx);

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
        unsigned char *fb = (unsigned char *)bits;
        int ybuf[W];
        int ang, ca, sa, ground_h, target_h;
        int x, y, z, dz;
        int sun_x, sun_y;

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

        if (palette_dirty) apply_biome(dc, biome_idx);

        /* Update flight camera. */
        if (autopilot) {
            cam_angle = (cam_angle + 4 + (sin_i(start / 40) / 32)) & 4095;
            horizon = 62 + sin_i(start / 30) / 14;
        } else {
            if (key_left) cam_angle = (cam_angle - 28) & 4095;
            if (key_right) cam_angle = (cam_angle + 28) & 4095;
            if (key_up && horizon < 105) horizon += 2;
            if (key_down && horizon > 20) horizon -= 2;
        }

        ang = cam_angle >> 4;
        ca = cos_i((DWORD)ang);
        sa = sin_i((DWORD)ang);
        cam_x += ca * 540;
        cam_y += sa * 540;

        ground_h = heightmap[(cam_y >> 16) & MAP_MASK][(cam_x >> 16) & MAP_MASK];
        target_h = ground_h + 52;
        if (target_h < 105) target_h = 105;
        cam_h += (target_h - cam_h) / 10;

        /* Draw sky gradient + glowing sun disc. */
        for (y = 0; y < H; y++) {
            int sy = y * 62 / H;
            unsigned char sky = (unsigned char)(192 + (sy > 62 ? 62 : sy));
            DWORD quad = (DWORD)sky * 0x01010101u;
            DWORD *row = (DWORD *)(void *)(fb + y * W);
            for (x = 0; x < W / 4; x++) row[x] = quad;
        }
        sun_x = ((256 - ang) * 3) % (W * 2) - W / 2;
        sun_y = horizon - 26;
        if (sun_x > -20 && sun_x < W + 20 && sun_y > -20 && sun_y < H) {
            for (y = sun_y - 11; y <= sun_y + 11; y++) {
                if (y < 0 || y >= H) continue;
                for (x = sun_x - 11; x <= sun_x + 11; x++) {
                    int dx = x - sun_x, dy = y - sun_y;
                    if (x >= 0 && x < W && dx * dx + dy * dy <= 115) {
                        fb[y * W + x] = 255;
                    }
                }
            }
        }

        for (x = 0; x < W; x++) ybuf[x] = H;

        /* Front-to-back Voxel Space raycast (8.16 fixed-point map coordinates). */
        dz = 1;
        for (z = 2; z < 160; z += dz) {
            /* Left & right ray endpoints at depth z. */
            int plx = cam_x + (ca - sa) * (z << 9);
            int ply = cam_y + (sa + ca) * (z << 9);
            int prx = cam_x + (ca + sa) * (z << 9);
            int pry = cam_y + (sa - ca) * (z << 9);
            int dx = (prx - plx) / W;
            int dy = (pry - ply) / W;
            int inv_z = 26000 / z; /* 8.8 scale factor */
            int fog = (z < 40) ? 0 : (z < 75) ? 48 : (z < 115) ? 96 : 144;
            int rx = plx, ry = ply;

            for (x = 0; x < W; x++) {
                int mx = (rx >> 16) & MAP_MASK;
                int my = (ry >> 16) & MAP_MASK;
                int th = (int)heightmap[my][mx];
                int sy = ((cam_h - th) * inv_z >> 8) + horizon;
                if (sy < 0) sy = 0;
                if (sy < ybuf[x]) {
                    unsigned char col = (unsigned char)(fog + colormap[my][mx]);
                    int py;
                    if (biome_idx == 3 && ((mx & 15) == 0 || (my & 15) == 0) && th > WATER_LEVEL) {
                        col = (unsigned char)(fog + 47);
                    }
                    for (py = sy; py < ybuf[x]; py++) {
                        fb[py * W + x] = col;
                    }
                    ybuf[x] = sy;
                }
                rx += dx;
                ry += dy;
            }
            if (z > 48) dz = 2;
            if (z > 96) dz = 3;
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

int zine_voxel_host_check_stub(void);

int zine_voxel_host_check_stub(void) {
    return 0;
}

#endif
