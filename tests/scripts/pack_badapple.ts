#!/usr/bin/env bun
/**
 * Packs a Bad Apple!! video (MP4/any ffmpeg input) into a ZIP archive
 * containing `badapple.dat` (BAP1 format: 240x180 @ 30fps bit-RLE video +
 * 11025 Hz 4-bit IMA-ADPCM mono audio in 512-byte seekable blocks).
 *
 * Usage:
 *   bun tests/scripts/pack_badapple.ts <input.mp4> <output.zip>
 */

const WIDTH = 240;
const HEIGHT = 180;
const FPS = 30;
const AUDIO_RATE = 11025;
const ADPCM_BLOCK_BYTES = 512;
const ADPCM_BLOCK_SAMPLES = 1 + (ADPCM_BLOCK_BYTES - 4) * 2; // 1017

const IMA_INDEX_TABLE = [
  -1, -1, -1, -1, 2, 4, 6, 8,
  -1, -1, -1, -1, 2, 4, 6, 8,
];

const IMA_STEP_TABLE = [
  7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
  19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
  50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
  130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
  337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
  876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
  2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
  5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
  15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
];

function crc32(data: Uint8Array): number {
  let crc = 0xffffffff;
  for (let i = 0; i < data.length; i++) {
    crc ^= data[i]!;
    for (let b = 0; b < 8; b++) {
      crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
    }
  }
  return (crc ^ 0xffffffff) >>> 0;
}

/** Wraps a single deflated member into a standard ZIP archive readable by docs/site/unzip.js. */
function makeZip(memberName: string, payload: Uint8Array): Uint8Array {
  const nameBytes = new TextEncoder().encode(memberName);
  const packed = Bun.deflateSync(payload, { level: 9 });
  const crc = crc32(payload);

  const localLen = 30 + nameBytes.length + packed.length;
  const centralLen = 46 + nameBytes.length;
  const out = new Uint8Array(localLen + centralLen + 22);
  const view = new DataView(out.buffer);

  // Local file header
  view.setUint32(0, 0x04034b50, true);
  view.setUint16(4, 20, true);
  view.setUint16(6, 0, true);
  view.setUint16(8, 8, true); // deflate
  view.setUint16(10, 0, true);
  view.setUint16(12, 0, true);
  view.setUint32(14, crc, true);
  view.setUint32(18, packed.length, true);
  view.setUint32(22, payload.length, true);
  view.setUint16(26, nameBytes.length, true);
  view.setUint16(28, 0, true);
  out.set(nameBytes, 30);
  out.set(packed, 30 + nameBytes.length);

  // Central directory header
  const cd = localLen;
  view.setUint32(cd + 0, 0x02014b50, true);
  view.setUint16(cd + 4, 20, true);
  view.setUint16(cd + 6, 20, true);
  view.setUint16(cd + 8, 0, true);
  view.setUint16(cd + 10, 8, true);
  view.setUint16(cd + 12, 0, true);
  view.setUint16(cd + 14, 0, true);
  view.setUint32(cd + 16, crc, true);
  view.setUint32(cd + 20, packed.length, true);
  view.setUint32(cd + 24, payload.length, true);
  view.setUint16(cd + 28, nameBytes.length, true);
  view.setUint16(cd + 30, 0, true);
  view.setUint16(cd + 32, 0, true);
  view.setUint16(cd + 34, 0, true);
  view.setUint16(cd + 36, 0, true);
  view.setUint32(cd + 38, 0, true);
  view.setUint32(cd + 42, 0, true);
  out.set(nameBytes, cd + 46);

  // End of central directory record
  const eocd = cd + centralLen;
  view.setUint32(eocd + 0, 0x06054b50, true);
  view.setUint16(eocd + 4, 0, true);
  view.setUint16(eocd + 6, 0, true);
  view.setUint16(eocd + 8, 1, true);
  view.setUint16(eocd + 10, 1, true);
  view.setUint32(eocd + 12, centralLen, true);
  view.setUint32(eocd + 16, cd, true);
  view.setUint16(eocd + 20, 0, true);

  return out;
}

function encodeAdpcmBlocks(pcm: Int16Array): { data: Uint8Array; blocks: number } {
  const numBlocks = Math.ceil(pcm.length / ADPCM_BLOCK_SAMPLES);
  const out = new Uint8Array(numBlocks * ADPCM_BLOCK_BYTES);
  const view = new DataView(out.buffer);

  let stepIndex = 0;

  for (let b = 0; b < numBlocks; b++) {
    const base = b * ADPCM_BLOCK_SAMPLES;
    const dst = b * ADPCM_BLOCK_BYTES;
    let predictor = base < pcm.length ? pcm[base]! : 0;

    view.setInt16(dst, predictor, true);
    out[dst + 2] = stepIndex;
    out[dst + 3] = 0;

    for (let i = 1; i < ADPCM_BLOCK_SAMPLES; i++) {
      const sample = base + i < pcm.length ? pcm[base + i]! : 0;
      const step = IMA_STEP_TABLE[stepIndex]!;
      let diff = sample - predictor;
      let code = 0;
      if (diff < 0) {
        code = 8;
        diff = -diff;
      }
      let vpdiff = step >> 3;
      if (diff >= step) {
        code |= 4;
        diff -= step;
        vpdiff += step;
      }
      if (diff >= (step >> 1)) {
        code |= 2;
        diff -= step >> 1;
        vpdiff += step >> 1;
      }
      if (diff >= (step >> 2)) {
        code |= 1;
        vpdiff += step >> 2;
      }

      if (code & 8) predictor -= vpdiff;
      else predictor += vpdiff;
      if (predictor > 32767) predictor = 32767;
      else if (predictor < -32768) predictor = -32768;

      stepIndex += IMA_INDEX_TABLE[code]!;
      if (stepIndex < 0) stepIndex = 0;
      else if (stepIndex > 88) stepIndex = 88;

      const bytePos = dst + 4 + ((i - 1) >> 1);
      if ((i - 1) & 1) {
        out[bytePos] = (out[bytePos]! & 0x0f) | ((code & 0x0f) << 4);
      } else {
        out[bytePos] = code & 0x0f;
      }
    }
  }

  return { data: out, blocks: numBlocks };
}

function runFfmpeg(args: string[]): Uint8Array {
  const proc = Bun.spawnSync(["ffmpeg", "-v", "error", ...args], {
    stdout: "pipe",
    stderr: "pipe",
  });
  if (proc.exitCode !== 0) {
    throw new Error(`ffmpeg failed: ${proc.stderr.toString()}`);
  }
  return proc.stdout;
}

const [inputPath, outputZip] = Bun.argv.slice(2);
if (!inputPath || !outputZip) {
  console.error("Usage: bun tests/scripts/pack_badapple.ts <input.mp4> <output.zip>");
  process.exit(1);
}

const rawVideo = runFfmpeg([
  "-i", inputPath,
  "-vf", `scale=${WIDTH}:${HEIGHT}:flags=area,fps=${FPS}`,
  "-f", "rawvideo", "-pix_fmt", "gray", "pipe:1",
]);

const rawAudioBytes = runFfmpeg([
  "-i", inputPath,
  "-vn", "-ac", "1", "-ar", String(AUDIO_RATE),
  "-f", "s16le", "pipe:1",
]);
const pcm = new Int16Array(
  rawAudioBytes.buffer,
  rawAudioBytes.byteOffset,
  Math.floor(rawAudioBytes.byteLength / 2),
);

const framePixels = WIDTH * HEIGHT;
const frameCount = Math.floor(rawVideo.length / framePixels);
const frameOffsets = new Uint32Array(frameCount);
const videoChunks: number[] = [];

const headerBytes = 32;
const tableBytes = frameCount * 4;
const videoStart = headerBytes + tableBytes;

for (let f = 0; f < frameCount; f++) {
  frameOffsets[f] = videoStart + videoChunks.length;
  const off = f * framePixels;
  let bit = 0;
  let run = 0;

  const emit = (r: number) => {
    while (r >= 65535) {
      videoChunks.push(254, 0xff, 0xff, 0);
      r -= 65535;
    }
    if (r < 254) {
      videoChunks.push(r);
    } else {
      videoChunks.push(254, r & 0xff, (r >> 8) & 0xff);
    }
  };

  for (let p = 0; p < framePixels; p++) {
    const v = rawVideo[off + p]! >= 128 ? 1 : 0;
    if (v === bit) {
      run++;
    } else {
      emit(run);
      bit ^= 1;
      run = 1;
    }
  }
  videoChunks.push(255); // fill remaining pixels with current color
}

// Pad video section to 4-byte alignment before audio blocks.
while ((videoStart + videoChunks.length) & 3) videoChunks.push(0);

const audioOffset = videoStart + videoChunks.length;
const { data: audioData, blocks: audioBlocks } = encodeAdpcmBlocks(pcm);

const dat = new Uint8Array(audioOffset + audioData.length);
const view = new DataView(dat.buffer);
dat.set(new TextEncoder().encode("BAP1"), 0);
view.setUint32(4, WIDTH, true);
view.setUint32(8, HEIGHT, true);
view.setUint32(12, FPS, true);
view.setUint32(16, frameCount, true);
view.setUint32(20, AUDIO_RATE, true);
view.setUint32(24, audioBlocks, true);
view.setUint32(28, audioOffset, true);

for (let f = 0; f < frameCount; f++) {
  view.setUint32(headerBytes + f * 4, frameOffsets[f]!, true);
}
dat.set(videoChunks, videoStart);
dat.set(audioData, audioOffset);

const zipBytes = makeZip("badapple.dat", dat);
await Bun.write(outputZip, zipBytes);

console.log(
  `pack_badapple: ${frameCount} frames (${WIDTH}x${HEIGHT}@${FPS}fps) + ${audioBlocks} ADPCM blocks (${AUDIO_RATE}Hz) -> ${(dat.length / 1e6).toFixed(2)} MB raw, ${(zipBytes.length / 1e6).toFixed(2)} MB zip`,
);
