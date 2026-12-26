/*
 * Doom cellular inferno + real-time lit, Z-sorted 3D software rasterizer
 * (metallic Torus, pulsing Spiky Crystal, Twisted Gem, and Beveled Cube) with
 * mouse rotation, fire sparks, and a procedural demoscene tracker tune.
 * 256-color DIB section and waveOut, no C runtime.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -O2 -fno-builtin -nostdlib -lwinmm -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/fire3d.c -o fire3d.exe
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define W 240
#define H 160
#define FRAME_MS 16
#define FIRE_THEMES 4
#define MESH_COUNT 4
#define MAX_VERTS 260
#define MAX_TRIS 520
#define RATE 22050
#define STEP (RATE / 12)
#define BUFFERS 4

/*
 * Palette layout (256 colors):
 *   0..127   : Doom fire ramp (black -> dark -> hot -> white core)
 *   128..255 : 3D object metallic/chrome ramp with specular highlight at top
 */
static const DWORD fire_stops[FIRE_THEMES][5] = {
    { 0x000000, 0x500400, 0xC82800, 0xF89810, 0xFFFFD8 }, /* Classic Doom Inferno */
    { 0x000000, 0x041450, 0x1058C8, 0x38C8FF, 0xE8FFFF }, /* Blue Plasma */
    { 0x000000, 0x043C08, 0x18A420, 0x78F438, 0xF0FFD8 }, /* Toxic Emerald */
    { 0x000000, 0x300450, 0x9018C8, 0xF058E8, 0xFFE8FF }  /* Ultraviolet */
};

static const DWORD metal_stops[MESH_COUNT][4] = {
    { 0x1C1408, 0x8C5818, 0xF4C448, 0xFFFFFF }, /* Molten Gold */
    { 0x0C1828, 0x2868A8, 0x78D8FF, 0xFFFFFF }, /* Ice Chrome */
    { 0x200C28, 0x882498, 0xF068D8, 0xFFFFFF }, /* Amethyst */
    { 0x0C2014, 0x20884C, 0x70F098, 0xFFFFFF }  /* Emerald Alloy */
};

typedef struct {
    int x, y, z;
} Vec3;

typedef struct {
    unsigned short a, b, c;
} Tri;

typedef struct {
    int sx, sy, sz;
} ProjV;

static int running = 1;
static int fire_theme = 0;
static int mesh_idx = 0;
static int manual_mesh = 0;
static int wireframe = 0;
static int palette_dirty = 1;
static int dragging = 0;
static int drag_x = 0, drag_y = 0;
static int user_rx = 0, user_ry = 0;
static int mouse_x = -1, mouse_y = -1;

static unsigned char sintab[256];
static unsigned char fire[H + 2][W];

static Vec3 verts[MAX_VERTS];
static Tri tris[MAX_TRIS];
static int num_verts = 0;
static int num_tris = 0;

static ProjV proj[MAX_VERTS];
static int tri_order[MAX_TRIS];
static int tri_depth[MAX_TRIS];
static unsigned char tri_col[MAX_TRIS];

static unsigned char pcm[BUFFERS][STEP];
static WAVEHDR headers[BUFFERS];

static DWORD rng_state = 0x9E3779B9u;
static DWORD next_rng(void) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 17;
    rng_state ^= rng_state << 5;
    return rng_state;
}

static int sin_i(int a) { return (int)sintab[a & 255] - 127; }
static int cos_i(int a) { return (int)sintab[(a + 64) & 255] - 127; }

static DWORD mix_rgb(DWORD a, DWORD b, DWORD part) {
    DWORD rest = 256 - part;
    return (((a & 0xFF00FFu) * rest + (b & 0xFF00FFu) * part) >> 8 & 0xFF00FFu)
         | (((a & 0x00FF00u) * rest + (b & 0x00FF00u) * part) >> 8 & 0x00FF00u);
}

static void init_sintab(void) {
    int i;
    for (i = 0; i < 128; i++) {
        int bump = i * (128 - i) * 127 / 4096;
        sintab[i] = (unsigned char)(127 + bump);
        sintab[i + 128] = (unsigned char)(127 - bump);
    }
}

static void add_quad(int a, int b, int c, int d) {
    if (num_tris + 2 > MAX_TRIS) return;
    tris[num_tris].a = (unsigned short)a;
    tris[num_tris].b = (unsigned short)b;
    tris[num_tris].c = (unsigned short)c;
    num_tris++;
    tris[num_tris].a = (unsigned short)a;
    tris[num_tris].b = (unsigned short)c;
    tris[num_tris].c = (unsigned short)d;
    num_tris++;
}

static void build_mesh(int kind) {
    int i, j;
    num_verts = 0;
    num_tris = 0;

    if (kind == 0) {
        /* 3D Torus: 16 major rings x 12 minor segments = 192 verts, 384 tris. */
        int maj = 16, min = 12;
        for (i = 0; i < maj; i++) {
            int ua = i * 256 / maj;
            int cu = cos_i(ua), su = sin_i(ua);
            for (j = 0; j < min; j++) {
                int va = j * 256 / min;
                int cv = cos_i(va), sv = sin_i(va);
                int r = 72 + (32 * cv) / 127;
                verts[num_verts].x = (r * cu) / 127;
                verts[num_verts].y = (32 * sv) / 127;
                verts[num_verts].z = (r * su) / 127;
                num_verts++;
            }
        }
        for (i = 0; i < maj; i++) {
            int ni = (i + 1) % maj;
            for (j = 0; j < min; j++) {
                int nj = (j + 1) % min;
                add_quad(i * min + j, i * min + nj, ni * min + nj, ni * min + j);
            }
        }
    } else if (kind == 1) {
        /* Spiky Stellated Octahedron / 3D Star. */
        static const signed char base_v[6][3] = {
            { 0, 1, 0 }, { 0, -1, 0 }, { 1, 0, 0 }, { -1, 0, 0 }, { 0, 0, 1 }, { 0, 0, -1 }
        };
        static const unsigned char faces[8][3] = {
            { 0, 4, 2 }, { 0, 2, 5 }, { 0, 5, 3 }, { 0, 3, 4 },
            { 1, 2, 4 }, { 1, 5, 2 }, { 1, 3, 5 }, { 1, 4, 3 }
        };
        for (i = 0; i < 6; i++) {
            verts[num_verts].x = base_v[i][0] * 78;
            verts[num_verts].y = base_v[i][1] * 78;
            verts[num_verts].z = base_v[i][2] * 78;
            num_verts++;
        }
        /* Extrude a sharp spike out of every face center. */
        for (i = 0; i < 8; i++) {
            int a = faces[i][0], b = faces[i][1], c = faces[i][2];
            int tip = num_verts++;
            verts[tip].x = (verts[a].x + verts[b].x + verts[c].x) * 3 / 4;
            verts[tip].y = (verts[a].y + verts[b].y + verts[c].y) * 3 / 4;
            verts[tip].z = (verts[a].z + verts[b].z + verts[c].z) * 3 / 4;
            tris[num_tris].a = (unsigned short)a; tris[num_tris].b = (unsigned short)tip; tris[num_tris].c = (unsigned short)b; num_tris++;
            tris[num_tris].a = (unsigned short)b; tris[num_tris].b = (unsigned short)tip; tris[num_tris].c = (unsigned short)c; num_tris++;
            tris[num_tris].a = (unsigned short)c; tris[num_tris].b = (unsigned short)tip; tris[num_tris].c = (unsigned short)a; num_tris++;
        }
        /* Also add inner equatorial star points for extra density. */
        for (i = 0; i < 6; i++) {
            verts[i].x = verts[i].x * 11 / 8;
            verts[i].y = verts[i].y * 11 / 8;
            verts[i].z = verts[i].z * 11 / 8;
        }
    } else if (kind == 2) {
        /* Twisted 3D Gem / Double-Cone Knot. */
        int rings = 10, segs = 12;
        for (i = 0; i < rings; i++) {
            int y = -88 + i * 176 / (rings - 1);
            int rad = 24 + sin_i(i * 128 / (rings - 1)) * 68 / 127;
            int twist = i * 18;
            for (j = 0; j < segs; j++) {
                int a = j * 256 / segs + twist;
                int bump = (j & 1) ? rad : (rad * 7 / 10);
                verts[num_verts].x = (bump * cos_i(a)) / 127;
                verts[num_verts].y = y;
                verts[num_verts].z = (bump * sin_i(a)) / 127;
                num_verts++;
            }
        }
        for (i = 0; i < rings - 1; i++) {
            for (j = 0; j < segs; j++) {
                int nj = (j + 1) % segs;
                add_quad(i * segs + j, (i + 1) * segs + j, (i + 1) * segs + nj, i * segs + nj);
            }
        }
    } else {
        /* Subdivided / Beveled Demoscene Cube with recessed faces (6 faces * 5 quads). */
        static const signed char cube_v[8][3] = {
            { -64, -64, -64 }, {  64, -64, -64 }, {  64,  64, -64 }, { -64,  64, -64 },
            { -64, -64,  64 }, {  64, -64,  64 }, {  64,  64,  64 }, { -64,  64,  64 }
        };
        static const unsigned char cfaces[6][4] = {
            { 0, 3, 2, 1 }, { 4, 5, 6, 7 }, { 0, 1, 5, 4 },
            { 2, 3, 7, 6 }, { 1, 2, 6, 5 }, { 3, 0, 4, 7 }
        };
        for (i = 0; i < 8; i++) {
            verts[num_verts].x = cube_v[i][0];
            verts[num_verts].y = cube_v[i][1];
            verts[num_verts].z = cube_v[i][2];
            num_verts++;
        }
        for (i = 0; i < 6; i++) {
            int base = num_verts;
            int cx = 0, cy = 0, cz = 0;
            for (j = 0; j < 4; j++) {
                cx += verts[cfaces[i][j]].x;
                cy += verts[cfaces[i][j]].y;
                cz += verts[cfaces[i][j]].z;
            }
            cx /= 4; cy /= 4; cz /= 4;
            /* Outer raised rim inner-quad pushed outward for beveled look. */
            for (j = 0; j < 4; j++) {
                int vi = cfaces[i][j];
                verts[num_verts].x = (verts[vi].x * 2 + cx * 3) / 4;
                verts[num_verts].y = (verts[vi].y * 2 + cy * 3) / 4;
                verts[num_verts].z = (verts[vi].z * 2 + cz * 3) / 4;
                num_verts++;
            }
            for (j = 0; j < 4; j++) {
                int nj = (j + 1) & 3;
                add_quad(cfaces[i][j], cfaces[i][nj], base + nj, base + j);
            }
            add_quad(base, base + 1, base + 2, base + 3);
        }
    }
}

static void apply_palette(HDC dc) {
    static DWORD colors[256];
    int i;
    for (i = 0; i < 128; i++) {
        int seg = (i * 4) / 127;
        int frac = ((i * 4) % 127) * 256 / 127;
        if (seg >= 4) { seg = 3; frac = 256; }
        colors[i] = mix_rgb(fire_stops[fire_theme][seg], fire_stops[fire_theme][seg + 1], (DWORD)frac);
    }
    for (i = 0; i < 128; i++) {
        int seg = (i * 3) / 127;
        int frac = ((i * 3) % 127) * 256 / 127;
        if (seg >= 3) { seg = 2; frac = 256; }
        colors[128 + i] = mix_rgb(metal_stops[mesh_idx][seg], metal_stops[mesh_idx][seg + 1], (DWORD)frac);
    }
    SetDIBColorTable(dc, 0, 256, (const RGBQUAD *)(const void *)colors);
    palette_dirty = 0;
}

static void draw_line(unsigned char *fb, int x0, int y0, int x1, int y1, unsigned char col) {
    int dx = x1 > x0 ? x1 - x0 : x0 - x1;
    int sx = x0 < x1 ? 1 : -1;
    int dy = -(y1 > y0 ? y1 - y0 : y0 - y1);
    int sy = y0 < y1 ? 1 : -1;
    int err = dx + dy;
    for (;;) {
        if (x0 >= 0 && x0 < W && y0 >= 0 && y0 < H) fb[y0 * W + x0] = col;
        if (x0 == x1 && y0 == y1) break;
        {
            int e2 = 2 * err;
            if (e2 >= dy) { err += dy; x0 += sx; }
            if (e2 <= dx) { err += dx; y0 += sy; }
        }
    }
}

static void draw_span(unsigned char *fb, int y, int x0, int x1, unsigned char col) {
    unsigned char *row;
    if (y < 0 || y >= H) return;
    if (x0 > x1) { int tmp = x0; x0 = x1; x1 = tmp; }
    if (x1 < 0 || x0 >= W) return;
    if (x0 < 0) x0 = 0;
    if (x1 >= W) x1 = W - 1;
    row = fb + y * W;
    while (x0 <= x1) row[x0++] = col;
}

static void fill_tri(unsigned char *fb, int x0, int y0, int x1, int y1, int x2, int y2, unsigned char col) {
    int y, total_h;
    if (y0 > y1) { int t; t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
    if (y0 > y2) { int t; t = x0; x0 = x2; x2 = t; t = y0; y0 = y2; y2 = t; }
    if (y1 > y2) { int t; t = x1; x1 = x2; x2 = t; t = y1; y1 = y2; y2 = t; }
    total_h = y2 - y0;
    if (total_h == 0) return;

    for (y = y0; y <= y2; y++) {
        int second = (y > y1 || y1 == y0);
        int seg_h = second ? (y2 - y1) : (y1 - y0);
        int xa, xb;
        if (seg_h == 0) continue;
        xa = x0 + ((x2 - x0) * (y - y0)) / total_h;
        xb = second
            ? x1 + ((x2 - x1) * (y - y1)) / seg_h
            : x0 + ((x1 - x0) * (y - y0)) / seg_h;
        draw_span(fb, y, xa, xb, col);
    }
}

/* Shell sort triangles back-to-front by depth. */
static void sort_tris(int count) {
    int gap, i, j;
    for (gap = count >> 1; gap > 0; gap >>= 1) {
        for (i = gap; i < count; i++) {
            int ord = tri_order[i];
            int dep = tri_depth[ord];
            for (j = i; j >= gap && tri_depth[tri_order[j - gap]] < dep; j -= gap) {
                tri_order[j] = tri_order[j - gap];
            }
            tri_order[j] = ord;
        }
    }
}

static void step_fire(unsigned char *fb) {
    int x, y;
    /* Hot turbulent bottom emitter. */
    for (x = 0; x < W; x++) {
        DWORD r = next_rng();
        fire[H][x] = (unsigned char)(112 + (r & 15u));
        fire[H + 1][x] = (unsigned char)(118 + ((r >> 4) & 7u));
    }
    /* Mouse pointer emits fire sparks! */
    if (mouse_x >= 3 && mouse_x < W - 3 && mouse_y >= 3 && mouse_y < H - 3) {
        for (y = -2; y <= 2; y++) {
            for (x = -2; x <= 2; x++) {
                fire[mouse_y + y][mouse_x + x] = 127;
            }
        }
    }
    for (y = 0; y < H; y++) {
        unsigned char *dst = fire[y];
        const unsigned char *s1 = fire[y + 1];
        const unsigned char *s2 = fire[y + 2];
        unsigned char *out = fb + y * W;
        for (x = 1; x < W - 1; x++) {
            int avg = ((int)s1[x - 1] + (int)s1[x] + (int)s1[x + 1] + (int)s2[x]) >> 2;
            int cool = (int)(next_rng() & 3u);
            int v = avg - (cool == 0 ? 0 : cool == 1 ? 1 : 2);
            if (v < 0) v = 0;
            dst[x] = (unsigned char)v;
            out[x] = (unsigned char)v;
        }
        dst[0] = dst[1];
        dst[W - 1] = dst[W - 2];
        out[0] = dst[0];
        out[W - 1] = dst[W - 1];
    }
}

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_DESTROY || msg == WM_CLOSE) {
        running = 0;
        return 0;
    }
    if (msg == WM_KEYDOWN) {
        if (wp == VK_ESCAPE) { running = 0; return 0; }
        if (wp == VK_SPACE) {
            manual_mesh = 1;
            mesh_idx = (mesh_idx + 1) % MESH_COUNT;
            build_mesh(mesh_idx);
            palette_dirty = 1;
            return 0;
        }
        if (wp == 'F') {
            fire_theme = (fire_theme + 1) % FIRE_THEMES;
            palette_dirty = 1;
            return 0;
        }
        if (wp == 'W') {
            wireframe = !wireframe;
            return 0;
        }
    }
    if (msg == WM_LBUTTONDOWN) {
        dragging = 1;
        drag_x = (int)(short)(lp & 0xFFFF);
        drag_y = (int)(short)((lp >> 16) & 0xFFFF);
        return 0;
    }
    if (msg == WM_LBUTTONUP) {
        dragging = 0;
        return 0;
    }
    if (msg == WM_RBUTTONDOWN) {
        fire_theme = (fire_theme + 1) % FIRE_THEMES;
        palette_dirty = 1;
        return 0;
    }
    if (msg == WM_MOUSEMOVE) {
        int nx = (int)(short)(lp & 0xFFFF);
        int ny = (int)(short)((lp >> 16) & 0xFFFF);
        mouse_x = nx;
        mouse_y = ny;
        if (dragging) {
            user_ry += (nx - drag_x);
            user_rx += (ny - drag_y);
            drag_x = nx;
            drag_y = ny;
        }
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* Demoscene tracker tune: E minor heroic lead, punchy FM bass, kick & snare. */
static void fill_audio(unsigned char *out, unsigned step) {
    static const unsigned short bass[4] = { 245, 194, 218, 183 }; /* E, C, D, B */
    static const unsigned short lead[32] = {
        980, 1165, 1468, 1308, 1165,  980, 1468, 1960,
       1556, 1468, 1308, 1165,  980, 1165, 1308, 1556,
       1468, 1746, 1960, 1746, 1468, 1308, 1165, 1468,
       1308, 1165,  980,  872,  980, 1165, 1468, 1308
    };
    unsigned bar = (step / 8) % 4;
    unsigned short fb = bass[bar];
    unsigned short fl = lead[step & 31];
    unsigned int pb = (step & 7) * STEP * fb;
    unsigned int pl = 0;
    unsigned int pk = 0, kf = 820;
    unsigned int lfsr = 0xBEEFu ^ (step * 4219u);
    int kick = (step & 3) == 0;
    int snare = (step & 3) == 2;
    unsigned int i;

    for (i = 0; i < STEP; i++) {
        int m = 0;
        if (kick && i < STEP) {
            int e = 34 - (int)(i * 34 / STEP);
            pk += kf;
            if ((i & 7) == 0 && kf > 130) kf = kf * 95 / 100;
            m += (pk & 0x8000u) ? e : -e;
        }
        if (snare && i < (STEP * 3 / 4)) {
            int e = 24 - (int)(i * 24 / (STEP * 3 / 4));
            lfsr = (lfsr >> 1) ^ (-(lfsr & 1u) & 0xB400u);
            m += (lfsr & 1u) ? e : -e;
        }
        pb += fb;
        {
            int bv = (int)((pb >> 10) & 63u) - 32;
            m += (bv * 18) >> 5;
        }
        pl += fl;
        {
            int env = 22 - (int)(i * 14 / STEP);
            m += ((pl & 0xC000u) ? env : -env);
        }
        m += 128;
        if (m < 0) m = 0;
        if (m > 255) m = 255;
        out[i] = (unsigned char)m;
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
    wc.lpszClassName = "ZineFire3D";
    RegisterClassA(&wc);
    hwnd = CreateWindowExA(0, "ZineFire3D", "Fire & 3D", WS_POPUP | WS_VISIBLE, 0, 0, W, H, NULL, NULL, wc.hInstance, NULL);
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
    init_sintab();
    build_mesh(mesh_idx);
    apply_palette(dc);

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
        unsigned char *fb = (unsigned char *)bits;
        int rx, ry, rz, sx, cx, sy, cy, sz, cz;
        int pulse, vis = 0;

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

        if (!manual_mesh) {
            int auto_m = (int)((ms / 11000u) % MESH_COUNT);
            if (auto_m != mesh_idx) {
                mesh_idx = auto_m;
                fire_theme = auto_m;
                build_mesh(mesh_idx);
                palette_dirty = 1;
            }
        }
        if (palette_dirty) apply_palette(dc);

        step_fire(fb);

        /* Beat-reactive scale pulse synced to kick drum (~333ms). */
        {
            DWORD bm = ms % 333u;
            pulse = 256 + (bm < 90u ? (int)((90u - bm) / 3u) : 0);
        }

        rx = (int)(t * 2 / 3) + user_rx;
        ry = (int)(t) + user_ry;
        rz = (int)(t / 2);
        sx = sin_i(rx); cx = cos_i(rx);
        sy = sin_i(ry); cy = cos_i(ry);
        sz = sin_i(rz); cz = cos_i(rz);

        /* Transform and project vertices. */
        for (i = 0; i < num_verts; i++) {
            int x = (verts[i].x * pulse) >> 8;
            int y = (verts[i].y * pulse) >> 8;
            int z = (verts[i].z * pulse) >> 8;
            int x1, y1, z1, x2, z2, x3, y3, persp;
            /* Rotate X */
            y1 = (y * cx - z * sx) / 127;
            z1 = (y * sx + z * cx) / 127;
            x1 = x;
            /* Rotate Y */
            x2 = (x1 * cy + z1 * sy) / 127;
            z2 = (-x1 * sy + z1 * cy) / 127;
            /* Rotate Z */
            x3 = (x2 * cz - y1 * sz) / 127;
            y3 = (x2 * sz + y1 * cz) / 127;

            z2 += 265;
            if (z2 < 40) z2 = 40;
            persp = 200;
            proj[i].sx = W / 2 + (x3 * persp) / z2;
            proj[i].sy = (H / 2 - 8) + (y3 * persp) / z2;
            proj[i].sz = z2;
        }

        /* Backface cull and compute flat + specular shading. */
        for (i = 0; i < num_tris; i++) {
            const ProjV *a = &proj[tris[i].a];
            const ProjV *b = &proj[tris[i].b];
            const ProjV *c = &proj[tris[i].c];
            int ux = b->sx - a->sx, uy = b->sy - a->sy;
            int vx = c->sx - a->sx, vy = c->sy - a->sy;
            int cross = ux * vy - uy * vx;
            int uz, vz, nx, ny, nz, dot, shade;
            if (!wireframe && cross >= 0) continue;

            uz = b->sz - a->sz;
            vz = c->sz - a->sz;
            nx = uy * vz - uz * vy;
            ny = uz * vx - ux * vz;
            nz = ux * vy - uy * vx;
            /* Light from upper-left-front (-1, -1, -2); cross < 0 faces viewer. */
            dot = (-nx - ny - nz * 2);
            {
                int norm = (nx < 0 ? -nx : nx) + (ny < 0 ? -ny : ny) + (nz < 0 ? -nz : nz) + 1;
                int diff = (dot * 64) / norm;
                if (diff < 0) diff = 0;
                if (diff > 120) diff = 120;
                /* Boost specular highlight on brightest facets. */
                shade = 16 + diff;
                if (diff > 82) shade += (diff - 82) / 2;
                if (shade > 127) shade = 127;
            }
            tri_depth[i] = a->sz + b->sz + c->sz;
            tri_col[i] = (unsigned char)(128 + shade);
            tri_order[vis++] = i;
        }

        sort_tris(vis);

        for (i = 0; i < vis; i++) {
            int idx = tri_order[i];
            const ProjV *a = &proj[tris[idx].a];
            const ProjV *b = &proj[tris[idx].b];
            const ProjV *c = &proj[tris[idx].c];
            if (wireframe) {
                unsigned char col = (unsigned char)(128 + 112);
                draw_line(fb, a->sx, a->sy, b->sx, b->sy, col);
                draw_line(fb, b->sx, b->sy, c->sx, c->sy, col);
                draw_line(fb, c->sx, c->sy, a->sx, a->sy, col);
            } else {
                fill_tri(fb, a->sx, a->sy, b->sx, b->sy, c->sx, c->sy, tri_col[idx]);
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

int zine_fire3d_host_check_stub(void);

int zine_fire3d_host_check_stub(void) {
    return 0;
}

#endif
