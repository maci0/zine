/*
 * Bad Apple!! player for Zine: streams 240x180 @ 30fps bit-RLE shadow-art
 * video and 11025 Hz 4-bit IMA-ADPCM mono audio from C:\badapple.dat using a
 * palettized DIB section and waveOut, with no C runtime.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -O2 -fno-builtin -nostdlib -lwinmm -lgdi32 -luser32 -lkernel32 -Wl,--subsystem,windows -Wl,--entry,WinMainCRTStartup docs/site/badapple.c -o badapple.exe
 */

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define W 240
#define H 180
#define FRAME_PIXELS (W * H)
#define BLOCK_BYTES 512
#define BLOCK_SAMPLES (1 + (BLOCK_BYTES - 4) * 2) /* 1017 */
#define BUFFERS 4
#define THEME_COUNT 6

/* 0x00RRGGBB pairs: { background, silhouette } */
static const DWORD themes[THEME_COUNT][2] = {
    { 0x000000, 0xFFFFFF }, /* Classic B&W */
    { 0xFFFFFF, 0x000000 }, /* Inverted */
    { 0x14040A, 0xFF3858 }, /* Touhou Crimson */
    { 0x100800, 0xFFB020 }, /* Amber CRT */
    { 0x001204, 0x38FF60 }, /* Green Phosphor */
    { 0x180834, 0x48F0FF }  /* Vaporwave Cyan */
};

static const signed char ima_index_table[16] = {
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8
};

static const short ima_step_table[89] = {
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
    19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
    50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
    130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
    337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
    876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
    2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
    5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
};

static int running = 1;
static int paused = 0;
static int theme = 0;
static int invert = 0;
static int palette_dirty = 1;
static int seek_delta_sec = 0;
static int restart_req = 0;
static DWORD hud_until = 0;

static short pcm[BUFFERS][BLOCK_SAMPLES];
static WAVEHDR headers[BUFFERS];

static DWORD read_u32(const unsigned char *p) {
    return (DWORD)p[0] | ((DWORD)p[1] << 8) | ((DWORD)p[2] << 16) | ((DWORD)p[3] << 24);
}

static DWORD samples_to_ms(DWORD samples, DWORD rate) {
    return (samples / rate) * 1000u + (samples % rate) * 1000u / rate;
}

static DWORD ms_to_frame(DWORD ms, DWORD fps) {
    return (ms / 1000u) * fps + (ms % 1000u) * fps / 1000u;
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
            paused = !paused;
            hud_until = GetTickCount() + 1800;
            return 0;
        }
        if (wp == 'C') {
            theme = (theme + 1) % THEME_COUNT;
            palette_dirty = 1;
            hud_until = GetTickCount() + 1800;
            return 0;
        }
        if (wp == 'I') {
            invert = !invert;
            palette_dirty = 1;
            hud_until = GetTickCount() + 1800;
            return 0;
        }
        if (wp == 'R') {
            restart_req = 1;
            hud_until = GetTickCount() + 1800;
            return 0;
        }
        if (wp == VK_LEFT) {
            seek_delta_sec -= 10;
            hud_until = GetTickCount() + 1800;
            return 0;
        }
        if (wp == VK_RIGHT) {
            seek_delta_sec += 10;
            hud_until = GetTickCount() + 1800;
            return 0;
        }
    }
    if (msg == WM_LBUTTONDOWN) {
        theme = (theme + 1) % THEME_COUNT;
        palette_dirty = 1;
        hud_until = GetTickCount() + 1800;
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static void decode_adpcm_block(const unsigned char *src, short *dst) {
    int pred = (int)(short)((unsigned short)src[0] | ((unsigned short)src[1] << 8));
    int index = (int)src[2];
    int i;
    if (index > 88) index = 88;
    dst[0] = (short)pred;
    for (i = 1; i < BLOCK_SAMPLES; i++) {
        unsigned char byte = src[4 + ((i - 1) >> 1)];
        int code = ((i - 1) & 1) ? (byte >> 4) : (byte & 0x0F);
        int step = ima_step_table[index];
        int diff = step >> 3;
        if (code & 4) diff += step;
        if (code & 2) diff += step >> 1;
        if (code & 1) diff += step >> 2;
        if (code & 8) pred -= diff;
        else pred += diff;
        if (pred > 32767) pred = 32767;
        else if (pred < -32768) pred = -32768;
        index += ima_index_table[code];
        if (index < 0) index = 0;
        else if (index > 88) index = 88;
        dst[i] = (short)pred;
    }
}

static void fill_run(unsigned char *out, DWORD pos, DWORD count, unsigned char val) {
    unsigned char *p = out + pos;
    DWORD quad = val ? 0x01010101u : 0u;
    while (count > 0 && ((DWORD)(unsigned long)p & 3u) != 0u) {
        *p++ = val;
        count--;
    }
    while (count >= 4) {
        *(DWORD *)(void *)p = quad;
        p += 4;
        count -= 4;
    }
    while (count > 0) {
        *p++ = val;
        count--;
    }
}

static void decode_frame(const unsigned char *src, DWORD max_bytes, unsigned char *dst) {
    DWORD in_pos = 0;
    DWORD out_pos = 0;
    unsigned char color = 0;

    while (out_pos < FRAME_PIXELS && in_pos < max_bytes) {
        unsigned char b = src[in_pos++];
        DWORD run;
        if (b == 255) {
            fill_run(dst, out_pos, FRAME_PIXELS - out_pos, color);
            return;
        }
        if (b == 254) {
            if (in_pos + 2 > max_bytes) break;
            run = (DWORD)src[in_pos] | ((DWORD)src[in_pos + 1] << 8);
            in_pos += 2;
        } else {
            run = b;
        }
        if (run > FRAME_PIXELS - out_pos) run = FRAME_PIXELS - out_pos;
        if (run > 0) {
            fill_run(dst, out_pos, run, color);
            out_pos += run;
        }
        color ^= 1;
    }
    if (out_pos < FRAME_PIXELS) fill_run(dst, out_pos, FRAME_PIXELS - out_pos, color);
}

static void draw_hud(unsigned char *dst, DWORD frame, DWORD frame_count) {
    int y, x;
    int bar_w = W - 16;
    int fill = frame_count > 1 ? (int)(frame * (DWORD)bar_w / (frame_count - 1)) : 0;
    if (fill > bar_w) fill = bar_w;
    for (y = H - 8; y < H - 3; y++) {
        unsigned char *row = dst + y * W;
        for (x = 8; x < W - 8; x++) {
            if (y == H - 8 || y == H - 4 || x == 8 || x == W - 9) row[x] = 2;
            else row[x] = (x - 8 < fill) ? 3 : 2;
        }
    }
}

static void apply_palette(HDC dc) {
    static DWORD colors[256];
    DWORD bg = themes[theme][invert ? 1 : 0];
    DWORD fg = themes[theme][invert ? 0 : 1];
    colors[0] = bg;
    colors[1] = fg;
    colors[2] = 0x303030;
    colors[3] = fg == 0x000000 ? 0xFF3858 : fg;
    SetDIBColorTable(dc, 0, 4, (const RGBQUAD *)(const void *)colors);
    palette_dirty = 0;
}

static unsigned char *load_data(DWORD *out_size) {
    HANDLE f = CreateFileA("badapple.dat", GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    DWORD size, total = 0, got = 0;
    unsigned char *buf;
    if (f == INVALID_HANDLE_VALUE) {
        f = CreateFileA("C:\\badapple.dat", GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    }
    if (f == INVALID_HANDLE_VALUE) return NULL;
    size = GetFileSize(f, NULL);
    if (size == INVALID_FILE_SIZE || size < 64 || size > 64u * 1024u * 1024u) {
        CloseHandle(f);
        return NULL;
    }
    buf = (unsigned char *)VirtualAlloc(NULL, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!buf) {
        CloseHandle(f);
        return NULL;
    }
    while (total < size) {
        if (!ReadFile(f, buf + total, size - total, &got, NULL) || got == 0) break;
        total += got;
    }
    CloseHandle(f);
    if (total != size) {
        VirtualFree(buf, 0, MEM_RELEASE);
        return NULL;
    }
    *out_size = size;
    return buf;
}

void __stdcall WinMainCRTStartup(void);

void __stdcall WinMainCRTStartup(void) {
    static WNDCLASSA wc;
    static BITMAPINFO bmi;
    static WAVEFORMATEX format;
    DWORD data_size = 0;
    unsigned char *data;
    DWORD width, height, fps, frame_count, audio_rate, audio_blocks, audio_offset;
    HWAVEOUT audio = NULL;
    HWND hwnd;
    HDC screen, dc;
    HBITMAP bitmap;
    void *bits = NULL;
    DWORD base_sample = 0;
    DWORD next_block = 0;
    DWORD queue_slot = 0;
    DWORD last_frame = 0xFFFFFFFFu;
    DWORD tick_origin = 0;
    DWORD pause_ms = 0;
    int was_paused = 0;
    int i;

    data = load_data(&data_size);
    if (!data || data[0] != 'B' || data[1] != 'A' || data[2] != 'P' || data[3] != '1') {
        ExitProcess(1);
    }
    width = read_u32(data + 4);
    height = read_u32(data + 8);
    fps = read_u32(data + 12);
    frame_count = read_u32(data + 16);
    audio_rate = read_u32(data + 20);
    audio_blocks = read_u32(data + 24);
    audio_offset = read_u32(data + 28);
    if (width != W || height != H || fps == 0 || frame_count == 0 || audio_rate == 0 ||
        32u + frame_count * 4u > data_size ||
        audio_offset + audio_blocks * BLOCK_BYTES > data_size) {
        ExitProcess(2);
    }

    wc.lpfnWndProc = wndproc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "ZineBadApple";
    RegisterClassA(&wc);
    hwnd = CreateWindowExA(0, "ZineBadApple", "Bad Apple!!", WS_POPUP | WS_VISIBLE, 0, 0, W, H, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) ExitProcess(3);

    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = W;
    bmi.bmiHeader.biHeight = -H;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 8;
    screen = GetDC(hwnd);
    dc = CreateCompatibleDC(screen);
    bitmap = CreateDIBSection(dc, &bmi, DIB_RGB_COLORS, &bits, NULL, 0);
    if (!bitmap || !bits) ExitProcess(4);
    SelectObject(dc, bitmap);
    apply_palette(dc);

    format.wFormatTag = WAVE_FORMAT_PCM;
    format.nChannels = 1;
    format.nSamplesPerSec = audio_rate;
    format.nAvgBytesPerSec = audio_rate * 2;
    format.nBlockAlign = 2;
    format.wBitsPerSample = 16;
    if (audio_blocks > 0 && waveOutOpen(&audio, WAVE_MAPPER, &format, 0, 0, CALLBACK_NULL) == MMSYSERR_NOERROR) {
        for (i = 0; i < BUFFERS; i++) {
            headers[i].lpData = (LPSTR)pcm[i];
            headers[i].dwBufferLength = BLOCK_SAMPLES * 2;
            waveOutPrepareHeader(audio, &headers[i], sizeof(WAVEHDR));
            headers[i].dwFlags |= WHDR_DONE;
        }
    } else {
        audio = NULL;
    }

    tick_origin = GetTickCount();
    while (running) {
        MSG msg;
        DWORD now, cur_ms, frame;

        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) running = 0;
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        if (!running) break;

        now = GetTickCount();

        /* Handle pause/resume transitions cleanly. */
        if (paused != was_paused) {
            was_paused = paused;
            if (paused) {
                pause_ms = now - tick_origin;
                if (audio) waveOutPause(audio);
            } else {
                tick_origin = now - pause_ms;
                if (audio) waveOutRestart(audio);
            }
        }

        /* Handle seek or restart requests. */
        if (restart_req || seek_delta_sec != 0) {
            int cur_sec;
            int target_sec;
            DWORD target_block;
            if (audio) {
                MMTIME mmt;
                mmt.wType = TIME_SAMPLES;
                if (waveOutGetPosition(audio, &mmt, sizeof(mmt)) == MMSYSERR_NOERROR && mmt.wType == TIME_SAMPLES) {
                    cur_sec = (int)((base_sample + mmt.u.sample) / audio_rate);
                } else {
                    cur_sec = (int)((now - tick_origin) / 1000u);
                }
            } else {
                cur_sec = (int)(((paused ? pause_ms : (now - tick_origin))) / 1000u);
            }
            target_sec = restart_req ? 0 : cur_sec + seek_delta_sec;
            restart_req = 0;
            seek_delta_sec = 0;
            if (target_sec < 0) target_sec = 0;
            target_block = (DWORD)target_sec * audio_rate / BLOCK_SAMPLES;
            if (target_block >= audio_blocks) target_block = 0;
            base_sample = target_block * BLOCK_SAMPLES;
            next_block = target_block;
            queue_slot = 0;
            if (audio) {
                waveOutReset(audio);
                for (i = 0; i < BUFFERS; i++) headers[i].dwFlags |= WHDR_DONE;
                if (paused) waveOutPause(audio);
            }
            pause_ms = samples_to_ms(base_sample, audio_rate);
            tick_origin = now - pause_ms;
            last_frame = 0xFFFFFFFFu;
        }

        /* Feed IMA-ADPCM blocks to waveOut. */
        if (audio && !paused) {
            while (next_block < audio_blocks && (headers[queue_slot % BUFFERS].dwFlags & WHDR_DONE)) {
                WAVEHDR *hdr = &headers[queue_slot % BUFFERS];
                decode_adpcm_block(data + audio_offset + next_block * BLOCK_BYTES, (short *)(void *)hdr->lpData);
                hdr->dwFlags &= ~(DWORD)WHDR_DONE;
                if (waveOutWrite(audio, hdr, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
                    audio = NULL;
                    break;
                }
                next_block++;
                queue_slot++;
            }
        }

        /* Compute current playback position in ms, synced to audio if open. */
        if (paused) {
            cur_ms = pause_ms;
        } else if (audio) {
            MMTIME mmt;
            mmt.wType = TIME_SAMPLES;
            if (waveOutGetPosition(audio, &mmt, sizeof(mmt)) == MMSYSERR_NOERROR && mmt.wType == TIME_SAMPLES) {
                cur_ms = samples_to_ms(base_sample + mmt.u.sample, audio_rate);
            } else {
                cur_ms = now - tick_origin;
            }
        } else {
            cur_ms = now - tick_origin;
        }

        frame = ms_to_frame(cur_ms, fps);
        if (frame >= frame_count) {
            restart_req = 1;
            continue;
        }

        if (palette_dirty) apply_palette(dc);

        if (frame != last_frame || now < hud_until) {
            DWORD off = read_u32(data + 32 + frame * 4);
            DWORD next_off = (frame + 1 < frame_count) ? read_u32(data + 32 + (frame + 1) * 4) : audio_offset;
            if (off < data_size && next_off <= data_size && next_off > off) {
                decode_frame(data + off, next_off - off, (unsigned char *)bits);
                if (now < hud_until) draw_hud((unsigned char *)bits, frame, frame_count);
                BitBlt(screen, 0, 0, W, H, dc, 0, 0, SRCCOPY);
                last_frame = frame;
            }
        }

        Sleep(10);
    }

    if (audio) {
        waveOutReset(audio);
        waveOutClose(audio);
    }
    VirtualFree(data, 0, MEM_RELEASE);
    ExitProcess(0);
}

#else

int zine_badapple_host_check_stub(void);

int zine_badapple_host_check_stub(void) {
    return 0;
}

#endif
