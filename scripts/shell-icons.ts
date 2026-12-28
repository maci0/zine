#!/usr/bin/env bun
/**
 * Draws the icons of the system image list from the SVGs of win2kcss into
 * src/win32/shell32/icons.bin: raw deflate of RGBA pixels, every icon at 16x16 and
 * then every icon at 32x32. Needs rsvg-convert and ImageMagick.
 *
 * Usage: bun scripts/shell-icons.ts <win2kcss checkout>
 */
import { join } from "node:path";

/** In the order of `Icon` in src/win32/shell32/icons.zig. */
const ICONS = [
  "file",
  "program",
  "folder",
  "folder-open",
  "drive",
  "drive-floppy",
  "drive-cd",
  "drive-removable",
  "drive-network",
  "text",
  "file-config",
  "file-batch",
  "file-archive",
  "image",
  "file-audio",
  "file-video",
  "file-web",
  "help",
  "file-font",
  "file-system",
  "file-rich",
  "desktop",
  "documents",
  "computer",
  "back",
  "up",
  "new-folder",
  "view",
  "error",
  "question",
  "warning",
  "info",
  "cut",
  "copy",
  "paste",
  "undo",
  "redo",
  "delete",
  "open",
  "save",
  "print-preview",
  "properties",
  "search",
  "rename",
  "printer",
  "sort",
  "map-drive",
  "disconnect-drive",
  "forward",
  "favorites",
  "folder-favorites",
  "tree",
  "network",
  "trash",
  "settings",
  "folder-printers",
  "folder-fonts",
] as const;

const OUTPUT = join(import.meta.dir, "../src/win32/shell32/icons.bin");

function run(command: string[], input: Uint8Array): Uint8Array {
  const { stdout, stderr, success } = Bun.spawnSync(command, { stdin: input, timeout: 60_000 });
  if (!success) throw new Error(`${command[0]}: ${stderr.toString()}`);
  return stdout;
}

/** An SVG shows its `.s` drawing up to 20 pixels and `.l` above, by a media query that
 * rsvg-convert does not know. */
function forSize(svg: string, size: number): string {
  const query = /@media \(max-width:20px\)\{(.*?\})\}/;
  if (!query.test(svg)) throw new Error("no small drawing");
  return svg.replace(query, (_, small: string) => (size <= 20 ? small : ".s{display:none}"));
}

const checkout = process.argv[2];
if (!checkout) throw new Error("usage: bun scripts/shell-icons.ts <win2kcss checkout>");
const sources = await Promise.all(ICONS.map((name) => Bun.file(join(checkout, "dist/icons", `${name}.svg`)).text()));
const pixels = [16, 32].flatMap((size) =>
  sources.map((svg) => {
    const side = String(size);
    const png = run(["rsvg-convert", "-w", side, "-h", side], Buffer.from(forSize(svg, size)));
    const rgba = run(["magick", "png:-", "-depth", "8", "rgba:-"], png);
    if (rgba.length !== size * size * 4) throw new Error(`${rgba.length} bytes at ${side}px`);
    return rgba;
  }),
);
await Bun.write(OUTPUT, Bun.deflateSync(Buffer.concat(pixels), { level: 9 }));
console.log(`${OUTPUT}: ${Bun.file(OUTPUT).size} bytes, ${ICONS.length} icons`);
