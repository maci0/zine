#!/usr/bin/env bun
/**
 * Draws the playing cards of CARDS.dll into src/win32/cards.bin: raw deflate of a palette of
 * 256 RGB colors, the first of them transparent, and then a byte for each pixel of the
 * pictures in the order of `Picture` in src/win32/cards.zig. Needs rsvg-convert and
 * ImageMagick.
 *
 * Usage: bun scripts/cards.ts [preview.png]
 */
import { join } from "node:path";

const WIDTH = 71;
const HEIGHT = 96;
const OUTPUT = join(import.meta.dir, "../src/win32/cards.bin");

const RED = "#c00000";
const BLACK = "#000";
const GOLD = "#f0c020";
const SKIN = "#fcdcb8";

/** Clubs, diamonds, hearts and spades, as the DLL counts them. */
type Suit = 0 | 1 | 2 | 3;
const SUITS: readonly Suit[] = [0, 1, 2, 3];
const inkOf = (suit: Suit) => (suit === 1 || suit === 2 ? RED : BLACK);

const PIPS = [
  `.....XXX.....
   ....XXXXX....
   ...XXXXXXX...
   ...XXXXXXX...
   ....XXXXX....
   .XXX.XXX.XXX.
   XXXXXXXXXXXXX
   XXXXXXXXXXXXX
   XXXXXXXXXXXXX
   XXXXX.X.XXXXX
   .XXX..X..XXX.
   ......X......
   .....XXX.....
   ....XXXXX....`,
  `......X......
   .....XXX.....
   ....XXXXX....
   ....XXXXX....
   ...XXXXXXX...
   ..XXXXXXXXX..
   .XXXXXXXXXXX.
   .XXXXXXXXXXX.
   ..XXXXXXXXX..
   ...XXXXXXX...
   ....XXXXX....
   ....XXXXX....
   .....XXX.....
   ......X......`,
  `..XXX...XXX..
   .XXXXX.XXXXX.
   XXXXXXXXXXXXX
   XXXXXXXXXXXXX
   XXXXXXXXXXXXX
   XXXXXXXXXXXXX
   .XXXXXXXXXXX.
   .XXXXXXXXXXX.
   ..XXXXXXXXX..
   ...XXXXXXX...
   ....XXXXX....
   .....XXX.....
   ......X......
   .............`,
  `......X......
   .....XXX.....
   ....XXXXX....
   ...XXXXXXX...
   ..XXXXXXXXX..
   .XXXXXXXXXXX.
   XXXXXXXXXXXXX
   XXXXXXXXXXXXX
   XXXXXXXXXXXXX
   XXXXXX.XXXXXX
   .XXXX.X.XXXX.
   ......X......
   .....XXX.....
   ....XXXXX....`,
];

const SMALL_PIPS = [
  `..XXX..
   ..XXX..
   ..XXX..
   XX.X.XX
   XXXXXXX
   XX.X.XX
   ...X...
   ..XXX..`,
  `...X...
   ..XXX..
   .XXXXX.
   XXXXXXX
   XXXXXXX
   .XXXXX.
   ..XXX..
   ...X...`,
  `.XX.XX.
   XXXXXXX
   XXXXXXX
   XXXXXXX
   .XXXXX.
   ..XXX..
   ...X...`,
  `...X...
   ..XXX..
   .XXXXX.
   XXXXXXX
   XXXXXXX
   XX.X.XX
   ...X...
   ..XXX..`,
];

/** Ace to king. */
const RANKS = [
  `...X...
   ..XXX..
   ..XXX..
   .XX.XX.
   .XX.XX.
   .XX.XX.
   XXXXXXX
   XX...XX
   XX...XX
   XX...XX`,
  `.XXXXX.
   XX...XX
   .....XX
   .....XX
   ....XX.
   ...XX..
   ..XX...
   .XX....
   XX.....
   XXXXXXX`,
  `.XXXXX.
   XX...XX
   .....XX
   .....XX
   ..XXXX.
   .....XX
   .....XX
   .....XX
   XX...XX
   .XXXXX.`,
  `....XX.
   ...XXX.
   ..XXXX.
   ..X.XX.
   .XX.XX.
   XX..XX.
   XXXXXXX
   ....XX.
   ....XX.
   ....XX.`,
  `XXXXXXX
   XX.....
   XX.....
   XXXXXX.
   XX...XX
   .....XX
   .....XX
   .....XX
   XX...XX
   .XXXXX.`,
  `..XXXX.
   .XX....
   XX.....
   XX.....
   XXXXXX.
   XX...XX
   XX...XX
   XX...XX
   XX...XX
   .XXXXX.`,
  `XXXXXXX
   XX...XX
   .....XX
   ....XX.
   ....XX.
   ...XX..
   ...XX..
   ..XX...
   ..XX...
   ..XX...`,
  `.XXXXX.
   XX...XX
   XX...XX
   XX...XX
   .XXXXX.
   XX...XX
   XX...XX
   XX...XX
   XX...XX
   .XXXXX.`,
  `.XXXXX.
   XX...XX
   XX...XX
   XX...XX
   XX...XX
   .XXXXXX
   .....XX
   .....XX
   ....XX.
   .XXXX..`,
  `XX..XXX.
   XX.XX.XX
   XX.XX.XX
   XX.XX.XX
   XX.XX.XX
   XX.XX.XX
   XX.XX.XX
   XX.XX.XX
   XX.XX.XX
   XX..XXX.`,
  `...XXXX
   ....XX.
   ....XX.
   ....XX.
   ....XX.
   ....XX.
   ....XX.
   XX..XX.
   XX..XX.
   .XXXX..`,
  `.XXXXX.
   XX...XX
   XX...XX
   XX...XX
   XX...XX
   XX...XX
   XX...XX
   XX.X.XX
   XX..XX.
   .XXX.XX`,
  `XX...XX
   XX..XX.
   XX.XX..
   XXXX...
   XXX....
   XXXX...
   XX.XX..
   XX..XX.
   XX...XX
   XX...XX`,
];

/** Rows of X as a path that fills whole pixels. */
function pixels(map: string, left: number, top: number, fill: string, flipped = false): string {
  const rows = map.split("\n").map((row) => row.trim());
  if (flipped) rows.reverse();
  const runs = rows.flatMap((row, y) =>
    [...row.matchAll(/X+/g)].map((run) => `M${left + run.index} ${top + y}h${run[0].length}v1h-${run[0].length}z`),
  );
  return `<path fill="${fill}" d="${runs.join("")}"/>`;
}

const sheet = (inside: string, fill = "#fff") =>
  `<rect x=".5" y=".5" width="70" height="95" rx="3" fill="${fill}" stroke="#000"/>${inside}`;
const turned = (half: string) => `${half}<g transform="rotate(180 ${WIDTH / 2} ${HEIGHT / 2})">${half}</g>`;

function corner(rank: number, suit: Suit): string {
  const map = RANKS[rank] ?? "";
  const wide = (map.split("\n")[0] ?? "").length;
  return pixels(map, 7 - Math.floor(wide / 2), 5, inkOf(suit)) + pixels(SMALL_PIPS[suit] ?? "", 4, 17, inkOf(suit));
}

/** The places of the pips: columns 0 to 2 and the way from the first row to the last. */
const PLACES: readonly (readonly (readonly [number, number])[])[] = [
  [[1, 0.5]],
  [
    [1, 0],
    [1, 1],
  ],
  [
    [1, 0],
    [1, 0.5],
    [1, 1],
  ],
  [
    [0, 0],
    [2, 0],
    [0, 1],
    [2, 1],
  ],
  [
    [0, 0],
    [2, 0],
    [1, 0.5],
    [0, 1],
    [2, 1],
  ],
  [
    [0, 0],
    [2, 0],
    [0, 0.5],
    [2, 0.5],
    [0, 1],
    [2, 1],
  ],
  [
    [0, 0],
    [2, 0],
    [1, 0.25],
    [0, 0.5],
    [2, 0.5],
    [0, 1],
    [2, 1],
  ],
  [
    [0, 0],
    [2, 0],
    [1, 0.25],
    [0, 0.5],
    [2, 0.5],
    [1, 0.75],
    [0, 1],
    [2, 1],
  ],
  [
    [0, 0],
    [2, 0],
    [0, 1 / 3],
    [2, 1 / 3],
    [1, 0.5],
    [0, 2 / 3],
    [2, 2 / 3],
    [0, 1],
    [2, 1],
  ],
  [
    [0, 0],
    [2, 0],
    [1, 1 / 6],
    [0, 1 / 3],
    [2, 1 / 3],
    [0, 2 / 3],
    [2, 2 / 3],
    [1, 5 / 6],
    [0, 1],
    [2, 1],
  ],
];

const BIG_PIPS = [
  "M0-15a6.5 6.5 0 1 1 0 13a6.5 6.5 0 1 1 0-13zM-8-3a6.5 6.5 0 1 1 0 13a6.5 6.5 0 1 1 0-13zM8-3a6.5 6.5 0 1 1 0 13a6.5 6.5 0 1 1 0-13zM-3-4H3V4H1L4 14H-4L-1 4H-3z",
  "M0-15Q5-6 11 0Q5 6 0 15Q-5 6-11 0Q-5-6 0-15z",
  "M0 14C-3 6-14 1-14-6S-3-15 0-7C3-15 14-13 14-6S3 6 0 14z",
  "M0-15C3-8 14-2 14 5S4 11 1 5L4 14H-4L-1 5C-4 11-14 11-14 5S-3-8 0-15z",
];

function numbered(rank: number, suit: Suit): string {
  if (rank === 0)
    return sheet(
      turned(corner(rank, suit)) + `<path transform="translate(35.5 48)" fill="${inkOf(suit)}" d="${BIG_PIPS[suit]}"/>`,
    );
  const pips = (PLACES[rank] ?? []).map(([column, down]) =>
    pixels(PIPS[suit] ?? "", 15 + column * 14, Math.round(9 + down * 64), inkOf(suit), down > 0.5),
  );
  return sheet(turned(corner(rank, suit)) + pips.join(""));
}

/** The upper half of a jack, queen or king; the lower one is the same turned around. */
function court(rank: number, suit: Suit): string {
  const red = suit === 1 || suit === 2;
  const [robe, trim, hair] = [
    ["#2048a8", "#d03020", "#884010"],
    ["#d83018", "#2860b8", "#e8b030"],
    ["#c81818", "#3078c0", "#d89028"],
    ["#203890", "#c82828", "#402010"],
  ][suit] as [string, string, string];
  const line = `stroke="#000" stroke-width="1"`;
  const dots = (points: [number, number][], color: string, side = 1) =>
    points.map(([x, y]) => `<rect x="${x}" y="${y}" width="${side}" height="${side}" fill="${color}"/>`).join("");
  const face = `<path d="M33 18h10v7l-2 4h-6l-2-4z" fill="${SKIN}" ${line}/>
    ${dots(
      [
        [35, 22],
        [40, 22],
      ],
      BLACK,
    )}${dots(
      [
        [35, 20],
        [36, 20],
        [39, 20],
        [40, 20],
      ],
      hair,
    )}
    ${dots(
      [
        [38, 23],
        [38, 24],
      ],
      "#d09068",
    )}<rect x="37" y="26" width="3" height="1" fill="#c02020"/>`;
  const shoulders = `<path d="M15 49V43L22 36L33 31H43L54 36L57 40V49z" fill="${robe}" ${line}/>`;
  const front = `<path d="M33 31L30 49H47L43 31z" fill="${GOLD}" ${line}/>
    ${[34, 39, 44].map((y) => `<path d="M35 ${y}l3-2 3 2-3 2z" fill="${trim}"/>`).join("")}`;
  const sleeve = `<path d="M19 40l7 9M23 37l5 10M52 36l-3 13" stroke="${GOLD}" fill="none"/>`;
  const parts: Record<number, string> = {
    10: `<path d="M52 13V48" stroke="#704010" stroke-width="2"/><path d="M47 15L52 13L57 16V22L52 21L47 24z" fill="#c8d4e4" ${line}/>
      <path d="M31 18H45V29L42 31H34L31 29z" fill="${hair}" ${line}/>${shoulders}${front}${sleeve}
      <path d="M31 30H45L43 34H33z" fill="#fff" ${line}/>${face}
      <path d="M30 18L32 13L40 12L46 15V18z" fill="${robe}" ${line}/><path d="M30 18h16" stroke="${GOLD}" stroke-width="2"/>
      <path d="M32 14C35 9 44 11 47 13C43 13 40 14 37 16z" fill="${red ? "#fff" : GOLD}" ${line}/>
      <rect x="49" y="36" width="5" height="5" fill="${SKIN}" ${line}/>`,
    11: `<path d="M30 17H46L48 28L45 35H31L28 28z" fill="${hair}" ${line}/>${shoulders}
      <path d="M33 31L38 41L43 31z" fill="${SKIN}" ${line}/><path d="M29 49L32 40L38 44L44 40L47 49z" fill="${GOLD}" ${line}/>${sleeve}
      <path d="M38 44v5M33 44l2 5M43 44l-2 5" stroke="${trim}"/>${face}
      ${dots(
        [
          [34, 32],
          [36, 34],
          [38, 35],
          [40, 34],
          [42, 32],
        ],
        GOLD,
      )}
      <path d="M30 18L29 12L33 15L35 11L38 14L41 11L43 15L47 12L46 18z" fill="${GOLD}" ${line}/>
      ${dots(
        [
          [33, 16],
          [38, 16],
          [43, 16],
        ],
        trim,
      )}
      <path d="M52 32V46" stroke="#208030" stroke-width="1"/><path d="M52 38l3-2M52 41l-3-2" stroke="#208030"/>
      <path d="M50 24h4v2h2v4h-2v2h-4v-2h-2v-4h2z" fill="${red ? "#fff" : "#e04040"}" ${line}/><rect x="51" y="27" width="2" height="2" fill="${GOLD}"/>
      <rect x="49" y="41" width="5" height="4" fill="${SKIN}" ${line}/>`,
    12: `<path d="M52 12L54 15V37H50V15z" fill="#d0dcec" ${line}/><path d="M47 37H57V39H47z" fill="${GOLD}" ${line}/>
      <path d="M30 18H46V27L48 30H28L30 27z" fill="${hair}" ${line}/>${shoulders}${front}${sleeve}
      <path d="M26 33L33 30L38 34L43 30L50 33L48 37L38 38L28 37z" fill="#fff" ${line}/>${dots(
        [
          [30, 34],
          [34, 35],
          [42, 35],
          [46, 34],
        ],
        BLACK,
      )}${face}
      <path d="M33 24L36 25H40L43 24V29L40 34H36L33 29z" fill="${hair}" ${line}/><rect x="37" y="27" width="3" height="1" fill="#c02020"/>
      <path d="M30 18L28 11L33 14L35 10H41L43 14L48 11L46 18z" fill="${GOLD}" ${line}/><path d="M30 17.5h16" stroke="${trim}" stroke-width="2"/>
      ${dots([[38, 13]], trim, 2)}${dots(
        [
          [33, 17],
          [38, 17],
          [43, 17],
        ],
        "#fff",
      )}
      <rect x="49" y="40" width="6" height="5" fill="${SKIN}" ${line}/>`,
  };
  const half = `<g clip-path="url(#half)">${parts[rank]}</g>`;
  return sheet(
    turned(half) +
      `<path d="M14 48H57" stroke="#000" stroke-width="2"/><path d="M14 48H57" stroke="${GOLD}" stroke-dasharray="2 2"/>
      <rect x="13.5" y="9.5" width="44" height="77" fill="none" stroke="${red ? "#2048a8" : BLACK}"/>` +
      turned(corner(rank, suit) + pixels(PIPS[suit] ?? "", 15, 12, inkOf(suit))),
  );
}

/** A back: a white margin around the picture, whose origin is its corner. */
const back = (ground: string, inside: string) =>
  sheet(
    `<svg x="4" y="4" width="63" height="88"><rect width="63" height="88" fill="${ground}"/>${inside}<rect x=".5" y=".5" width="62" height="87" fill="none" stroke="#000" stroke-opacity=".5"/></svg>`,
  );
const tiled = (id: string, w: number, h: number, inside: string, more = "") =>
  `<pattern id="${id}" width="${w}" height="${h}" patternUnits="userSpaceOnUse" ${more}>${inside}</pattern><rect width="63" height="88" fill="url(#${id})"/>`;

function weave(id: string, dark: string, light: string): string {
  return tiled(
    id,
    14,
    14,
    `<path d="M0 0H7V7H0zM7 7h7v7H7z" fill="${dark}"/>
     <path d="M0 1.5H7M0 3.5H7M0 5.5H7M7 8.5h7M7 10.5h7M7 12.5h7M8.5 0V7M10.5 0V7M12.5 0V7M1.5 7v7M3.5 7v7M5.5 7v7" stroke="${light}"/>`,
  );
}

function vine(ground: string, stem: string, leaf: string, berry: string): string {
  const leaves = [6, 22, 38, 54, 70, 86].map((y, i) => {
    const side = i % 2 ? 1 : -1;
    const x = 31.5 + side * 5;
    return `<g transform="translate(${x} ${y}) scale(${side} 1)"><path d="M0 0C5-9 15-9 21-3C16 5 6 6 0 0z" fill="${leaf}"/><path d="M1 0Q10-3 19-3" stroke="${stem}" fill="none"/>
      <circle cx="-14" cy="4" r="2.5" fill="${berry}"/><circle cx="-18" cy="0" r="2.5" fill="${berry}"/><circle cx="-13" cy="-2" r="2.5" fill="${berry}"/><path d="M-11 2L-4 3" stroke="${stem}"/></g>`;
  });
  return back(
    ground,
    `<path d="M31 -4Q43 6 31.5 14T31.5 30T31.5 46T31.5 62T31.5 78T31.5 94" stroke="${stem}" stroke-width="2" fill="none"/>${leaves.join("")}`,
  );
}

const fish = (x: number, y: number, scale: number, body: string, fin: string) =>
  `<g transform="translate(${x} ${y}) scale(${scale})"><path d="M11 0L20-7V7z" fill="${fin}"/><path d="M-6-6L3-11L7-5zM-3 6L4 10L6 5z" fill="${fin}"/>
   <path d="M-15 0C-9-9 6-9 13 0C6 9-9 9-15 0z" fill="${body}"/><path d="M-5-6Q-1 0-5 6M2-6Q6 0 2 6" stroke="${fin}" stroke-width="2" fill="none"/>
   <circle cx="-9" cy="-2" r="2" fill="#fff"/><circle cx="-9" cy="-2" r="1" fill="#000"/></g>`;

const BACKS = [
  // 53: the place for a pile.
  tiledGhost(),
  back("#fff", weave("w1", "#1c3c9c", "#9cb8f0")),
  back("#fff", weave("w2", "#a01c1c", "#f0b0a0")),
  // A robot
  back(
    "#186878",
    `${tiled("r", 6, 6, `<path d="M0 .5H6M.5 0V6" stroke="#2c8898"/>`)}
    <path d="M31.5 16V9" stroke="#000"/><circle cx="31.5" cy="8" r="3" fill="#f04030" stroke="#000"/>
    <rect x="17.5" y="16.5" width="28" height="22" rx="3" fill="#c8ccd4" stroke="#000"/><rect x="13.5" y="22.5" width="4" height="9" fill="#888c98" stroke="#000"/><rect x="45.5" y="22.5" width="4" height="9" fill="#888c98" stroke="#000"/>
    <circle cx="25" cy="25" r="4" fill="#fff" stroke="#000"/><circle cx="38" cy="25" r="4" fill="#fff" stroke="#000"/><rect x="24" y="24" width="2" height="2"/><rect x="37" y="24" width="2" height="2"/>
    <path d="M23.5 32.500H39.500V35.500H23.500zM27.5 32.500V35.500M31.5 32.500V35.500M35.5 32.500V35.5" fill="#404858" stroke="#000"/>
    <rect x="27.5" y="38.5" width="8" height="4" fill="#888c98" stroke="#000"/><rect x="14.5" y="42.5" width="34" height="28" rx="2" fill="#a8b0bc" stroke="#000"/>
    <rect x="19.5" y="47.5" width="15" height="10" fill="#103818" stroke="#000"/><path d="M21 53h3l2-4 3 7 2-3h2" stroke="#50f070" fill="none"/>
    <circle cx="41" cy="50" r="2.5" fill="#f0c020" stroke="#000"/><circle cx="41" cy="57" r="2.5" fill="#e04030" stroke="#000"/><path d="M20 62.500H43M20 65.500H43" stroke="#606878"/>
    <path d="M9.5 44.500h5v18h-5zM48.5 44.500h5v18h-5z" fill="#c8ccd4" stroke="#000"/><path d="M7.5 62.500h9v5h-3v-2h-3v2h-3zM46.5 62.500h9v5h-3v-2h-3v2h-3z" fill="#888c98" stroke="#000"/>
    <path d="M20.5 70.500h7v11h-7zM35.5 70.500h7v11h-7z" fill="#888c98" stroke="#000"/><path d="M17.5 81.500h11v4h-11zM34.5 81.500h11v4h-11z" fill="#c8ccd4" stroke="#000"/>`,
  ),
  // Flowers
  back(
    "#1c5c30",
    tiled(
      "f",
      21,
      22,
      [
        [5, 6, "#f8f8f0", "#f0c020"],
        [15, 17, "#f0a0b8", "#fff"],
      ]
        .map(
          ([x, y, petal, heart]) =>
            `<path d="M${x} ${y}m-6 5l-3 3M${x} ${y}m6 5l3-2" stroke="#50a050" stroke-width="2"/>` +
            [0, 60, 120, 180, 240, 300]
              .map(
                (turn) =>
                  `<ellipse cx="${x}" cy="${Number(y) - 3.6}" rx="2.1" ry="3" fill="${petal}" transform="rotate(${turn} ${x} ${y})"/>`,
              )
              .join("") +
            `<circle cx="${x}" cy="${y}" r="1.9" fill="${heart}"/>`,
        )
        .join(""),
    ),
  ),
  vine("#14286c", "#58b058", "#2c8c48", "#e8c840"),
  vine("#701828", "#e0b850", "#b88828", "#f4e8c0"),
  // A fish
  back(
    "#1860a0",
    `<path d="M0 74Q8 70 16 74T32 74T48 74T64 74V88H0z" fill="#c8a868"/><path d="M8 80V58M8 72q-5-3-4-9M8 68q5-3 4-9M54 80V64M54 74q-4-3-3-8M54 72q5-3 4-9" stroke="#30a060" stroke-width="2" fill="none"/>
    ${fish(31, 40, 1.45, "#f08828", "#c04818")}<g fill="none" stroke="#c0e4f8"><circle cx="8" cy="30" r="2.5"/><circle cx="12" cy="21" r="3.5"/><circle cx="7" cy="11" r="1.5"/></g>
    <path d="M0 6q8-4 16 0t16 0t16 0t16 0" stroke="#58a8d8" fill="none"/>`,
  ),
  back(
    "#107080",
    [0, 1, 2, 3, 4, 5]
      .flatMap((row) =>
        [0, 1, 2].map((column) =>
          fish(column * 26 + (row % 2) * 13, row * 16 + 6, 0.62, (row + column) % 2 ? "#f0d048" : "#f07850", "#fff"),
        ),
      )
      .join(""),
  ),
  // Shells
  back(
    "#305878",
    tiled(
      "s",
      14,
      14,
      [
        [0, 14],
        [14, 14],
        [7, 7],
        [-7, 7],
        [21, 7],
        [0, 0],
        [14, 0],
      ]
        .reverse()
        .map(([x, y]) =>
          [7, 5, 3, 1]
            .map(
              (r, i) =>
                `<circle cx="${x}" cy="${y}" r="${r}" fill="${["#305878", "#f0dcc0", "#d88870", "#f0dcc0"][i]}"/>`,
            )
            .join(""),
        )
        .join(""),
    ),
  ),
  // A castle
  back(
    "#101c50",
    `<path d="M0 40H63V88H0z" fill="#203070"/><circle cx="48" cy="15" r="7" fill="#f8f0b8"/><circle cx="51" cy="13" r="6" fill="#101c50"/>
    <path d="M7 9h1v1H7zM20 5h1v1h-1zM32 14h1v1h-1zM12 22h1v1h-1zM27 27h1v1h-1zM56 30h1v1h-1zM39 7h1v1h-1zM4 34h1v1H4z" fill="#fff"/>
    <path d="M0 66Q16 56 32 62T63 58V88H0z" fill="#183818"/>
    <path d="M12.5 66.500V38.500h3v3h3v-3h3v3h3v10h4v-22h3v3h3v-3h3v3h3v18h4v-14h3v3h3v-3h3v31z" fill="#8088a0" stroke="#000"/>
    <path d="M12 38L18.5 27L25 38zM28 29L34.5 17L41 29zM43 37L49 26L55 37z" fill="#a03030" stroke="#000"/><path d="M34.5 17V11h5l-2 2 2 2h-5" fill="#f0c020" stroke="#000"/>
    <path d="M17 46h3v4h-3zM33 36h3v4h-3zM48 44h3v4h-3zM29 53h2v3h-2zM38 53h2v3h-2z" fill="#f8e060"/><path d="M30.5 66.500V62q4-6 8 0v4.500z" fill="#402008" stroke="#000"/>
    <path d="M31 67h7l6 21H25z" fill="#a89060"/>`,
  ),
  // An island
  back(
    "#48a8e8",
    `<circle cx="14" cy="16" r="7" fill="#f8e048"/><path d="M14 5v-3M14 30v-3M3 16H1M27 16h-2M6 8l-2-2M22 8l2-2M6 24l-2 2M22 24l2 2" stroke="#f8e048"/>
    <path d="M36 12h14v2H36zM40 10h8v2h-8zM44 27h12v2H44z" fill="#fff"/><path d="M0 56H63V88H0z" fill="#1860b0"/>
    <path d="M0 60.500h9M18 63.500h12M50 60.500h9M4 82.500h14M42 84.500h12M26 86.500h8" stroke="#80c8f0"/><path d="M8 75Q20 62 34 64T56 75Q32 82 8 75z" fill="#f0d890"/>
    <path d="M33 67Q36 50 30 36L34 35Q40 50 37 67z" fill="#885020" stroke="#000"/><path d="M33 60h4M33 55h4M33 50h4M32 45h4" stroke="#583010"/>
    <path d="M32 36Q20 26 11 38Q22 33 32 36zM32 36Q26 22 15 25Q26 28 32 36zM32 36Q34 21 46 22Q36 26 32 36zM32 36Q44 27 53 40Q42 34 32 36zM32 36Q22 38 20 48Q27 40 32 36zM32 36Q43 40 44 50Q37 41 32 36z" fill="#208838" stroke="#0c4818"/>
    <circle cx="31" cy="38" r="2" fill="#583010"/><circle cx="35" cy="38" r="2" fill="#583010"/>`,
  ),
  // A hand of cards
  back(
    "#285c38",
    `${tiled("h", 4, 4, `<path d="M0 0h1v1H0zM2 2h1v1H2z" fill="#306c44"/>`)}
    ${[
      [-24, 1, 2],
      [-8, 3, 0],
      [8, 2, 1],
      [24, 0, 3],
    ]
      .map(
        ([
          turn,
          suit,
        ]) => `<g transform="rotate(${turn} 31 82)"><rect x="19.5" y="17.5" width="24" height="36" rx="2" fill="#fff" stroke="#000"/>
      <path transform="translate(31.5 37) scale(.5)" fill="${suit === 1 || suit === 2 ? RED : BLACK}" d="${BIG_PIPS[Number(suit)]}"/><rect x="22" y="20" width="3" height="5" fill="${suit === 1 || suit === 2 ? RED : BLACK}"/></g>`,
      )
      .join("")}
    <path d="M18 88V68Q17 54 23 55Q26 56 25 62L27 60Q29 54 33 57L34 61Q36 56 40 59L40 63Q43 60 46 64V74L42 88z" fill="${SKIN}" stroke="#000"/><path d="M27 60v8M34 61v7M40 63v6" stroke="#a87050"/>
    <path d="M14 81h32v7H14z" fill="#203890" stroke="#000"/><path d="M15 79.500h30" stroke="#fff" stroke-width="3"/>`,
  ),
];

/** An empty pile is a hatched frame, which shows the table. */
function tiledGhost(): string {
  return `<pattern id="g" width="4" height="4" patternUnits="userSpaceOnUse"><path d="M0 3h1v1H0zM1 2h1v1H1zM2 1h1v1H2zM3 0h1v1H3z" fill="#004000"/></pattern>
    <rect x=".5" y=".5" width="70" height="95" rx="3" fill="url(#g)" stroke="#004000"/>`;
}

const MARKS = [
  `<rect x=".5" y=".5" width="70" height="95" rx="3" fill="none" stroke="#004000"/><path d="M20 32L51 64M51 32L20 64" stroke="#500000" stroke-width="9"/><path d="M20 32L51 64M51 32L20 64" stroke="#e02020" stroke-width="7"/>`,
  `<rect x=".5" y=".5" width="70" height="95" rx="3" fill="none" stroke="#004000"/><circle cx="35.5" cy="48" r="17" fill="none" stroke="#004000" stroke-width="9"/><circle cx="35.5" cy="48" r="17" fill="none" stroke="#20c040" stroke-width="7"/>`,
];

const cards = [
  ...Array.from({ length: 13 }, (_, rank) => rank).flatMap((rank) =>
    SUITS.map((suit) => (rank < 10 ? numbered(rank, suit) : court(rank, suit))),
  ),
  ...BACKS,
  ...MARKS,
];

function run(command: string[], input: Uint8Array): Uint8Array {
  const { stdout, stderr, success } = Bun.spawnSync(command, { stdin: input, timeout: 60_000 });
  if (!success) throw new Error(`${command[0]}: ${stderr.toString()}`);
  return stdout;
}

const svg = (columns: number) => {
  const rows = Math.ceil(cards.length / columns);
  const placed = cards.map(
    (card, i) =>
      `<svg x="${(i % columns) * WIDTH}" y="${Math.floor(i / columns) * HEIGHT}" width="${WIDTH}" height="${HEIGHT}">${card}</svg>`,
  );
  return `<svg xmlns="http://www.w3.org/2000/svg" width="${columns * WIDTH}" height="${rows * HEIGHT}" shape-rendering="crispEdges"><defs><clipPath id="half"><rect x="14" y="10" width="43" height="38"/></clipPath></defs>${placed.join("")}</svg>`;
};

const preview = process.argv[2];
if (preview) await Bun.write(preview, run(["rsvg-convert"], Buffer.from(svg(13))));

const rgba = run(["magick", "png:-", "-depth", "8", "rgba:-"], run(["rsvg-convert"], Buffer.from(svg(1))));
const count = cards.length * WIDTH * HEIGHT;
if (rgba.length !== count * 4) throw new Error(`${rgba.length} bytes of pixels`);
const palette = new Map<number, number>();
const packed = new Uint8Array(256 * 3 + count);
for (let i = 0; i < count; i++) {
  const [r = 0, g = 0, b = 0, a = 0] = rgba.subarray(i * 4, i * 4 + 4);
  if (a < 128) continue;
  const color = (r << 16) | (g << 8) | b;
  let index = palette.get(color);
  if (index === undefined) {
    index = palette.size + 1;
    if (index > 255) throw new Error("more than 255 colors");
    palette.set(color, index);
    packed.set([r, g, b], index * 3);
  }
  packed[256 * 3 + i] = index;
}
await Bun.write(OUTPUT, Bun.deflateSync(packed, { level: 9 }));
console.log(`${OUTPUT}: ${Bun.file(OUTPUT).size} bytes, ${cards.length} pictures, ${palette.size} colors`);
