// Generated from app.ts by scripts/build_web.ts. Do not edit directly.
const gid = (id) => document.getElementById(id);
const appScriptSrc = document.currentScript ? document.currentScript.src : "";
const { a, div, span, button, input, textarea, select, option, label, fieldset, legend, u, img, wbr } = van.tags;
window.__zineAppReady = true;
const ICON_COLORS = {
  "1": "#780c04",
  "2": "#ffc0a8",
  "3": "#f86848",
  "4": "#e83820",
  "5": "#d02010",
  "6": "#a81808",
  "7": "#6a9ccf",
  "8": "#64800a",
  "9": "#ecf8a0",
  K: "#000",
  D: "#404040",
  G: "#808080",
  F: "#d4d0c8",
  W: "#fff",
  N: "#0a246a",
  B: "#3a6ea5",
  S: "#a6caf0",
  g: "#8bac0f",
  h: "#c8e060",
  d: "#446104",
  y: "#fc0",
  c: "#fff3a8",
  R: "#f00",
  r: "#c00000",
  p: "#ff9090",
  M: "#a00050",
  A: "#1e4284",
  C: "#ffe07c",
  E: "#6c6860",
  I: "#c8c4bc",
  J: "#9c9890",
  P: "#383e50",
  Q: "#50586c",
  T: "#6c8808",
  X: "#9bbc0f",
  Z: "#f03020",
  b: "#306230",
  i: "#f070a8",
  j: "#a07018",
  k: "#ffffdc",
  q: "#f8cc58",
  s: "#d8a030",
  u: "#fff0a0",
  v: "#e4e0d8",
  w: "#0c4c10",
  x: "#a0f080",
  z: "#30b030",
  H: "#445c04",
  l: "#fff8a0",
  n: "#d8a000",
  f: "#ffd820",
  "+": "#c0dc40",
  "*": "#263600",
  "=": "#ecb840"
};
const ICON_ROWS = {
  app16: [
    "................",
    "FFFFFFFFFFFFFFK.",
    "FWWWWWWWWWWWWGKG",
    "FWNNNNNNNNNNNGKG",
    "FWNWWWWNNFNFNGKG",
    "FWNNNNNNNNNNNGKG",
    "FWFFFFFFFFFFFGKG",
    "FWGGGGGGGGGGGGKG",
    "FWGWWWWWWWWWWGKG",
    "FWGWgggWGGGGWGKG",
    "FWGWgggWWWWWWGKG",
    "FWGWWWWWGGGWWGKG",
    "FGGGGGGGGGGGGGKG",
    "KKKKKKKKKKKKKKKG",
    ".GGGGGGGGGGGGGGG",
    "................"
  ],
  exe: [
    "................................",
    "................................",
    "................................",
    ".GGGGGGGGGGGGGGGGGGGGGGGGGGGGGK.",
    ".GWWWWWWWWWWWWWWWWWWWWWWWWWWWGK.",
    ".GWNNNNNNNNNNNNNAAAAABBBBBBBBGK.",
    ".GWNgggNNNNNNNNNAAAAABBWWBWWBGK.",
    ".GWNgggNNNNNNNNNAAAAABBWWBWWBGK.",
    ".GWNgggNNNNNNNNNAAAAABBWWBWWBGK.",
    ".GWNNNNNNNNNNNNNAAAAABBBBBBBBGK.",
    ".GWFFFFFFFFFFFFFFFFFFFFFFFFFFGK.",
    ".GWFFFFFFFFFFFFFFFFFFFFFFFFFFGK.",
    ".GWFGGGGGGGGGFFDDDDDDDDDDDDDFGK.",
    ".GWFGSSSSSSSSFFFFFFFFFFFFFFFFGK.",
    ".GWFGSSSSSCCSFFFFFFFFFFFFFFFFGK.",
    ".GWFGSSSSSCCSFFGGGGGGGGGGGFFFGK.",
    ".GWFGSSSSSSSSFFFFFFFFFFFFFFFFGK.",
    ".GWFGSSSSSSSSFFFFFFFFFFFFFFFFGK.",
    ".GWFGggggggggFFGGGGGGGGGGGGGFGK.",
    ".GWFGggggggggFFFFFFFFFFFFFFFFGK.",
    ".GWFGggggggggFFFFFFFFFFFFFFFFGK.",
    ".GWFFFFFFFFFFFWWWWWWWWWWWWWKFGK.",
    ".GWFFFFFFFFFFFWFFFFFFFFFFFFKFGK.",
    ".GWFFFFFFFFFFFWFFFKKKKKKFFFKFGK.",
    ".GWFFFFFFFFFFFWFFFFFFFFFFFFKFGK.",
    ".GWFFFFFFFFFFFKKKKKKKKKKKKKKFGK.",
    ".GWFFFFFFFFFFFFFFFFFFFFFFFFFFGK.",
    ".GGGGGGGGGGGGGGGGGGGGGGGGGGGGGK.",
    ".KKKKKKKKKKKKKKKKKKKKKKKKKKKKKK.",
    "................................",
    "................................",
    "................................"
  ],
  gb: [
    "........EEEEEEEEEEEEEEEE........",
    ".......EWWWWWWWWWWWWWWWWK.......",
    "......EWIIIIIIIIIIIIIIIIJK......",
    "......EWJJJJJJJJJJJJJJJJJK......",
    "......EWIIIIIIIIIIIIIIIIJK......",
    "......EWIPPPPPPPPPPPPPPIJK......",
    "......EWIQQQQQQQQQQQQQQIJK......",
    "......EWIQQTTTTTTTTTTQQIJK......",
    "......EWIQQTXXXXXXXXXQQIJK......",
    "......EWIQZTXXXXXXXXXQQIJK......",
    "......EWIQQTXXbXbXXXXQQIJK......",
    "......EWIQQTXbXbXbXXXQQIJK......",
    "......EWIQQTXXbXbXbXXQQIJK......",
    "......EWIQQTbbbbbbbbbQQIJK......",
    "......EWIQQTXXXXXXXXXQQIJK......",
    "......EWIQQQQQQQQQQQQQIIJK......",
    "......EWIIIIIIIIIIIIIIIIJK......",
    "......EWIIIIIIIIIIIIIIIIJK......",
    "......EWIIIGKIIIIIIIiMMIJK......",
    "......EWIIIKKIIIIIIIMMMIJK......",
    "......EWIGKKKKKIIIIIMMMIJK......",
    "......EWIKKKKKKIiMMIIIIIJK......",
    "......EWIIIKKIIIMMMIIIIIJK......",
    "......EWIIIKKIIIMMMIIIIIJK......",
    "......EWIIIIIIIIIIIIIIIIJK......",
    "......EWIIIIIIIIIIIIIEIIJK......",
    "......EWIIIIEEIEEIIIEIEIJK......",
    "......EWIIIIIIIIIIIEIEIIK.......",
    "......EWIIIIIIIIIIIIIIIIK.......",
    ".......KJJJJJJJJJJJJJJKK........",
    "........KKKKKKKKKKKKKK..........",
    "................................"
  ],
  folder: [
    "................................",
    "................................",
    "................................",
    "................................",
    "....jjjjjjjjj...................",
    "...jCuuuuuuuuK..................",
    "...jCqqqqqqqqsKjjjjjjjjjjjjj....",
    "...jCsssssssssuuuuuuuuuuuuusK...",
    "...jCqqqqqqqqqqqqqqqqqqqqqqsK...",
    "...jCsssssssssssssssssssssssK...",
    "...jjjjjjjjjjjjjjjjjjjjjjjjjj...",
    "..jkkkkkkkkkkkkkkkkkkkkkkkkkkK..",
    "..jkCuCuCuCCCCCCCCqCqCqCqqqqsK..",
    "..jkuCuCuCuCCCCCCCCqCqCqCqqqsK..",
    "..jkCuCCCCCCCCqCqCqCqqqqqqqqsK..",
    "..jkuCuCCCCCCCCqCqCqCqqqqqqqsK..",
    "..jkCCCCqCqCqCqqqqqqqqqqqqqqsK..",
    "..jkCCCCCCCqCqCqCqqqqqqqqqqqsK..",
    "..jkqCqCqCqqqqqqqqqqqqqqqqqqsK..",
    "..jkCqCqCqCqqqqqqqqqqqqqqqqqsK..",
    "..jkqCqqqqqqqqqqqqqqqqqqqqqqsK..",
    "..jkCqCqqqqqqqqqqqqqqqqqqqqqsK..",
    "..jkqqqqqqqqqqqqqqqqqqqq=q=qsK..",
    "..jkqqqqqqqqqqqqqqqqqqqqq=q=sK..",
    "..jkqqqqqqqqqqqqqqqq=q=q=q==sK..",
    "..jkqqqqqqqqqqqqqqqqq=q=q=q=sK..",
    "..jksssssssssssssssssssssssssK..",
    "...KKKKKKKKKKKKKKKKKKKKKKKKKK...",
    "................................",
    "................................",
    "................................",
    "................................"
  ],
  file: [
    "................................",
    ".....GGGGGGGGGGGGGK.............",
    ".....GWWWWWWWWWWWWKK............",
    ".....GWWWWWWWWWWWWKWK...........",
    ".....GWWWWWWWWWWWWKWWK..........",
    ".....GWWWWWWWWWWWWKWWWK.........",
    ".....GWWNNNNNNNNWWKFFFFK........",
    ".....GWWWWWWWWWWWWKKKKKKK.......",
    ".....GWWNNNNNNNNNWWGGGGGKK......",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGGGGGGWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGGGGWWWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGGGGGGWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGGGGGWWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGGGGGGWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGWWWWWWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGGGGGGWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GWWGGGGGGGGGGGWWWWWFKG.....",
    ".....GWWWWWWWWWWWWWWWWWWFKG.....",
    ".....GFFFFFFFFFFFFFFFFFFFKG.....",
    ".....KKKKKKKKKKKKKKKKKKKKKG.....",
    "......GGGGGGGGGGGGGGGGGGGGG.....",
    "................................"
  ],
  programs: [
    "................................",
    "................................",
    "................................",
    "................................",
    "....jjjjjjjjj...................",
    "...jCuuuuuuuuK..................",
    "...jCqqqqqqqqsKjjjjjjjjjjjjj....",
    "...jCsssssssssuuuuuuuuuuuuusK...",
    "...jCqqqqqqqqqqqqqqqqqqqqqqsK...",
    "...jCsssssssssssssssssssssssK...",
    "...jjjjjjjjjjjjjjjjjjjjjjjjjj...",
    "..jkkkkkkkkkkkkkkkkkkkkkkkkkkK..",
    "..jkCuCuCuCCCCCCCCqCqCqCqqqqsK..",
    "..jkuCuCuCuCCCCCCCCqCqCqCqqqsK..",
    "..jkCuCCCCCCFFFFFFFFFFFFFFFFFFFK",
    "..jkuCuCCCCCFWWWWWWWWWWWWWWWWWGK",
    "..jkCCCCqCqCFWNNNNNNNNNNNNNNNNGK",
    "..jkCCCCCCCqFWNNNNNNNNNNFFNFFNGK",
    "..jkqCqCqCqqFWNWWWWWWNNNFFNFFNGK",
    "..jkCqCqCqCqFWNNNNNNNNNNNNNNNNGK",
    "..jkqCqqqqqqFWGGGGGGGGGGGGGGGWGK",
    "..jkCqCqqqqqFWGWWWWWWWWWWWWWWWGK",
    "..jkqqqqqqqqFWGWhhhhhWWGGGGGWWGK",
    "..jkqqqqqqqqFWGWgggggWWWWWWWWWGK",
    "..jkqqqqqqqqFWGWgggggWWGGGGWWWGK",
    "..jkqqqqqqqqFWGWgggggWWWWWWWWWGK",
    "..jkssssssssFWGWdddddWWGGGGGWWGK",
    "...KKKKKKKKKFWGWWWWWWWWWWWWWWWGK",
    "............FWWWWWWWWWWWWWWWWWGK",
    "............FGGGGGGGGGGGGGGGGGGK",
    "............KKKKKKKKKKKKKKKKKKKK",
    "................................"
  ],
  speaker: [
    "................................",
    "................................",
    "................................",
    "................................",
    "..............KK................",
    ".............KWK................",
    "............KWFK................",
    "...........KWFFK................",
    "..........KWFFGK................",
    ".........KWFFGGK.....K..........",
    "....KKKKKWFFFGGK......K.........",
    "...KWWWWKFFFFGGK..K....K........",
    "...KWFFFKFFFFGGK...K...K........",
    "...KWFFFKFFFGGGK....K...K.......",
    "...KWFFFKFFFGGGK.K..K...K.......",
    "...KWFFFKFFFGGGK..K..K..K.......",
    "...KWFFFKFFFGGGK..K..K..K.......",
    "...KWFFGKFFFGGGK..K..K..K.......",
    "...KWFFGKFFGGGGK.K..K...K.......",
    "...KWFGGKFFGGGGK....K...K.......",
    "...KWFGGKFGGGGGK...K...K........",
    "...KFGGGKFGGGGGK..K....K........",
    "....KKKKKGGGGGGK......K.........",
    ".........KGGGGGK.....K..........",
    "..........KGGGGK................",
    "...........KGGGK................",
    "............KGGK................",
    ".............KGK................",
    "..............KK................",
    "................................",
    "................................",
    "................................"
  ],
  zine: [
    "GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGK",
    "GWWWWWWWWWWWWWWWWWWWWWWWWWWWWWGK",
    "GWNNNNNNNNAAAABABBBB7B7777SSSSGK",
    "GWNNNNNNNNNANAABABBBBWW7WW7WWSGK",
    "GWNNNNNNNNAAAABABBBB7WW7WWSWWSGK",
    "GWNNNNNNNNNANAABABBBB7B7777S7SGK",
    "GWWWWWWWWWWWWWWWWWWWWWWWWWWWWWGK",
    "GWWW888888888888888888888888WWGK",
    "GWW89++++++++++++++++++++++g*WGK",
    "GWW8+gggggggggggggggggggggg8*WGK",
    "GWW8+gggggggggggggggggggggg8*WGK",
    "GWW8g88888888888gggggggg888H*WGK",
    "GWWW************+gggggg8****WWGK",
    "GWWWWWWWWWWWWWW8+gggggg8*WWWWWGK",
    "GWWWWWWWWWWWWWW8+gggggg8*WWWWWGK",
    "GWWWWWWWWWWW8888+ggg888H*WWWWWGK",
    "GWWWWWWWWWW89+++ggg8****WWWWWWGK",
    "GWWWWWWWWWW8+gggggg8*WWWWWWWWWGK",
    "GWWWWWWWWWW8+gggggg8*WWWWWWWWWGK",
    "GWWWWWWW8888+ggg888H*WWWWWWWWWGK",
    "GWWWWWW89+++ggg8****WWWWWWWWWWGK",
    "GWWWWWW8+gggggg8*WWWWWWWWWWWWWGK",
    "GWWWWWW8+gggggg8*WWWWWWWWWWWWWGK",
    "GWWW8888+gggggg8*88888888888WWGK",
    "GWW89+++gggggggg+++++++++++g*WGK",
    "GWW8+gggggggggggggggggggggg8*WGK",
    "GWW8+gggggggggggggggggggggg8*WGK",
    "GWW8g8888888888888888888888H*WGK",
    "GWWW************************WWGK",
    "GWWWWWWWWWWWWWWWWWWWWWWWWWWWWWGK",
    "GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGK",
    "KKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKK"
  ],
  shutdown: [
    "................................",
    "................................",
    "................................",
    "..FFFFFFFFFFFFFFFFFFFFFFFFFFK...",
    "..FWWWWWWWWWWWWWWWWWWWWWWWWGKG..",
    "..FWFFFFFFFFFFFFFFFFFFFFFFFGKG..",
    "..FWFGGGGGGGGGGGGGGGGGGGGWFGKG..",
    "..FWFGKKKKKKKKKKKKKKKKKKFWFGKG..",
    "..FWFGKNNNNNNNcccNNNNNNNFWFGKG..",
    "..FWFGKNNNNNNcccNNNNWNNNFWFGKG..",
    "..FWFGKNNNNNcccNNNNNNNNNFWFGKG..",
    "..FWFGKNNNNNcccNNNWNNNNNFWFGKG..",
    "..FWFGKNNNNNccccNNNNNNNNFWFGKG..",
    "..FWFGKNNNNNNccccNNcNNNNFWFGKG..",
    "..FWFGKNNNNNNNccccccNNNNFWFGKG..",
    "..FWFGKNNNNNNNNccccNNNNNFWFGKG..",
    "..FWFGKNNNNNNNNNNNNNNNNNFWFGKG..",
    "..FWFGKNNNNNNNNNNNNNNNNNFWFGKG..",
    "..FWFGFFFFFFFFFFFFFFFFFFFWFGKG..",
    "..FWFWWWWWWWWWWWWWWWWWWWWWFGKG..",
    "..FWFFFFFFFFFFFFFFFFFFFFFFFGKG..",
    "..FWFFFGGGGGFFFFFFFFFFgggFFGKG..",
    "..FGGGGGGGGGGGGGGGGGGGGGGGGGKG..",
    "..KKKKKKKKKKKKKKKKKKKKKKKKKKKG..",
    "...GGGGGGGGWGGGGGGGKGGGGGGGGGG..",
    "...........WFFFFFFFKG...........",
    "......WWWWWWWWWWWWWWWWWWK.......",
    "......WFFFFFFFFFFFFFFFFFKG......",
    "......WGGGGGGGGGGGGGGGGGKG......",
    "......KKKKKKKKKKKKKKKKKKKG......",
    ".......GGGGGGGGGGGGGGGGGGG......",
    "................................"
  ],
  lost: [
    "................................",
    "FFFFFFFFFFFFFFFFFFFFFFFFFFK.....",
    "FWWWWWWWWWWWWWWWWWWWWWWWWGKG....",
    "FWFFFFFFFFFFFFFFFFFFFFFFFGKG....",
    "FWFGGGGGGGGGGGGGGGGGGGGWFGKG....",
    "FWFGKKKKKKKKKKKKKKKKKKFWFGKG....",
    "FWFGKNNNNNNNNNNNNNNNNNFWFGKG....",
    "FWFGKNNNNNNNNNNNNNNNNNFWFGKG....",
    "FWFGKNNNNNNNNNNNNNNNNNFWFGKG....",
    "FWFGKNNNSSSSSNNNNNNNNNFWFGKG....",
    "FWFGKNNNWNWNWNNNNNNNNNFWFGKG....",
    "FWFGKNNNSSSSSSSSNNNNNNFWFGKG....",
    "FWFGKNNNNNNNNNNNNNNNNNFWFGKG....",
    "FWFGKNNNSSSNNNNNNNNNNNFWFGKG....",
    "FWFGKNNNNNNNNNNNNNNNNNFWFGKG....",
    "FWFGKNNNNNNNNNNNNNNNNNFWFGKG....",
    "FWFGFFFFFFFFFFFFFFKKKKFWFGKKKK..",
    "FWFWWWWWWWWWWWWWWKRRRRKWFKRRRRK.",
    "FWFFFFFFFFFFFFFFFKRpRRRKKRRRRrK.",
    "FWFFFGGGGGFFFFFFFFKRpRRRRRRRrK..",
    "FGGGGGGGGGGGGGGGGGGKRRRRRRRrK...",
    "KKKKKKKKKKKKKKKKKKKKKRRRRRrK....",
    ".GGGGGGGGWGGGGGGGKGGKRRRRRRK....",
    ".........WFFFFFFFKGKRRRRRRRrK...",
    "....WWWWWWWWWWWWWWKRpRRRRRRRrK..",
    "....WFFFFFFFFFFFFKRpRRRKKRRRRrK.",
    "....WGGGGGGGGGGGGKRRRrKG.KRRRrK.",
    "....KKKKKKKKKKKKKKKKKKKG..KKKK..",
    ".....GGGGGGGGGGGGGGGGGGG........",
    "................................",
    "................................",
    "................................"
  ],
  info: [
    "................................",
    "............GGGGGGGG............",
    ".........GGGWWWWWWFFKGG.........",
    ".......GGWWWWWWWWWWWWFFKG.......",
    "......GWWWWWWWWWWWWWWWWFFK......",
    ".....GWWWWWWWWWWWWWWWWWWFFK.....",
    "....GWWWWWWWWWBBBNWWWWWWWFFK....",
    "...GWWWWWWWWWWBNNNWWWWWWWWFFK...",
    "..GWWWWWWWWWWWBNNNWWWWWWWWWFFK..",
    "..GWWWWWWWWWWWNNNNWWWWWWWWWFFK..",
    ".GWWWWWWWWWWWWWWWWWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWWWWWWWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWNNNNNWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWNNNNNWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWWBNNNWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWWBNNNWWWWWWWWWWFFK.",
    ".GFWWWWWWWWWWWBNNNWWWWWWWWWWFFK.",
    "..KWWWWWWWWWWWBNNNWWWWWWWWWFFK..",
    "..GFWWWWWWWWWWBNNNWWWWWWWWWFFK..",
    "...KFWWWWWWWWWBNNNWWWWWWWWFFK...",
    "....KFWWWWWWNNNNNNNNWWWWWFFK....",
    ".....KFWWWWWNNNNNNNNWWWWFFK.....",
    "......KFFWWWWWWWWWWWWWWFFK......",
    ".......KKFFFWWWWWWWWWWWFFK......",
    ".........KKKFFFFFFFFWWWFFK......",
    "............KKKKKKKKFWWFFK......",
    "....................KFWFFK......",
    ".....................KFFFK......",
    "......................KFFK......",
    ".......................KFK......",
    "........................K.......",
    "................................"
  ],
  question: [
    "................................",
    "............GGGGGGGG............",
    ".........GGGWWWWWWFFKGG.........",
    ".......GGWWWWWWWWWWWWFFKG.......",
    "......GWWWWWWWWWWWWWWWWFFK......",
    ".....GWWWWWWWWWWWWWWWWWWFFK.....",
    "....GWWWWWWWBNNNNNWWWWWWWFFK....",
    "...GWWWWWWWBNNWWNNNWWWWWWWFFK...",
    "..GWWWWWWWWBNNWWNNNWWWWWWWWFFK..",
    "..GWWWWWWWWWWWWWNNNWWWWWWWWFFK..",
    ".GWWWWWWWWWWWWWBNNNWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWWBNNNWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWBNNNWWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWBNNWWWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWBNNWWWWWWWWWWWWFFK.",
    ".GWWWWWWWWWWWWWWWWWWWWWWWWWWFFK.",
    ".GFWWWWWWWWWWWWWWWWWWWWWWWWWFFK.",
    "..KWWWWWWWWWWBBNWWWWWWWWWWWFFK..",
    "..GFWWWWWWWWWBNNWWWWWWWWWWWFFK..",
    "...KFWWWWWWWWBNNWWWWWWWWWWFFK...",
    "....KFWWWWWWWWWWWWWWWWWWWFFK....",
    ".....KFWWWWWWWWWWWWWWWWWFFK.....",
    "......KFFWWWWWWWWWWWWWWFFK......",
    ".......KKFFFWWWWWWWWWWWFFK......",
    ".........KKKFFFFFFFFWWWFFK......",
    "............KKKKKKKKFWWFFK......",
    "....................KFWFFK......",
    ".....................KFFFK......",
    "......................KFFK......",
    ".......................KFK......",
    "........................K.......",
    "................................"
  ],
  warning: [
    "................................",
    "................................",
    "...............jj...............",
    "..............jlnK..............",
    ".............jlffnK.............",
    ".............jlffnK.............",
    "............jlffffnK............",
    "............jlffffnK............",
    "...........jlffffffnK...........",
    "...........jlffffffnK...........",
    "..........jlffKKKKffnK..........",
    "..........jlffKKKKffnK..........",
    ".........jlfffKKKKfffnK.........",
    ".........jlfffKKKKfffnK.........",
    "........jlffffKKKKffffnK........",
    "........jlffffKKKKffffnK........",
    ".......jlfffffKKKKfffffnK.......",
    ".......jlfffffKKKKfffffnK.......",
    "......jlfffffffKKfffffffnK......",
    "......jlfffffffKKfffffffnK......",
    ".....jlffffffffKKffffffffnK.....",
    ".....jlffffffffffffffffffnK.....",
    "....jlffffffffffffffffffffnK....",
    "....jlffffffffKKKKffffffffnK....",
    "...jlfffffffffKKKKfffffffffnK...",
    "...jlfffffffffKKKKfffffffffnK...",
    "..jlffffffffffffffffffffffffnK..",
    "..jlffffffffffffffffffffffffnK..",
    ".jlnnnnnnnnnnnnnnnnnnnnnnnnnnnK.",
    "..KKKKKKKKKKKKKKKKKKKKKKKKKKKK..",
    "................................",
    "................................"
  ],
  error: [
    "................................",
    "..........111111111111..........",
    ".........1222222222222K.........",
    "........123334343434442K........",
    ".......12343434344444442K.......",
    "......1233343434344444442K......",
    ".....123434343444444445452K.....",
    "....12333434343444444444452K....",
    "...1234343434444444454545452K...",
    "..123334343434444444444545452K..",
    ".12343434WWWW4444454WWWW555552K.",
    ".123343434WWWW44444WWWW1154551K.",
    ".1234343444WWWW454WWWW11555551K.",
    ".12434343444WWWW4WWWW115455551K.",
    ".123434444444WWWWWWW1155555561K.",
    ".1243434444444WWWWW11545555551K.",
    ".1234444444454WWWWW15555556561K.",
    ".124344444444WWWWWWW4555555551K.",
    ".12444444454WWWW1WWWW555656561K.",
    ".1244444444WWWW115WWWW55555651K.",
    ".124444454WWWW11555WWWW5656561K.",
    ".12444444WWWW1154555WWWW565651K.",
    "..K24454541111555555611115661K..",
    "...K244445454545555555565651K...",
    "....K2545455555555656565661K....",
    ".....K25454545555555565651K.....",
    "......K255555555656565661K......",
    ".......K2545555555565651K.......",
    "........K25555656565661K........",
    ".........K211111111111K.........",
    "..........KKKKKKKKKKKK..........",
    "................................"
  ],
  showdesk: [
    "................",
    "GGGGGGGGGGGGGGGK",
    "GBBBBBBBBBBBBBBK",
    "GBBBBBWWWWBBBBBK",
    "GBBBBBWWWWBBBBBK",
    "GBBBBBWWWWBBBBBK",
    "GBBBBWWWWWWBBBBK",
    "GBBBBBWWWWBBBBBK",
    "GBBBBBBWWBBBBBBK",
    "GBBBBBBBBBBBBBBK",
    "GBBBBBBBBBBBBBBK",
    "GWWWWWWWWWWWWWWK",
    "GFgggFGGGGFFFFFK",
    "GFFFFFFFFFFFFFFK",
    "KKKKKKKKKKKKKKKK",
    "................"
  ]
};
const svgUrl = (width, height, shapes) => "data:image/svg+xml," + encodeURIComponent(`<svg xmlns='http://www.w3.org/2000/svg' width='${width}' height='${height}' shape-rendering='crispEdges'>${shapes.join("")}</svg>`);
const iconUrls = {};
function icon(name) {
  if (!iconUrls[name]) {
    const rows = ICON_ROWS[name];
    const paths = {};
    rows.forEach((row, y) => {
      for (const { 0: run, 1: color, index: x } of row.matchAll(/([^.])\1*/g)) {
        paths[color] = `${paths[color] || ""}M${x} ${y}h${run.length}v1H${x}z`;
      }
    });
    iconUrls[name] = svgUrl(rows[0].length, rows.length, Object.entries(paths).map(([color, d]) => `<path fill='${ICON_COLORS[color]}' d='${d}'/>`));
  }
  return iconUrls[name];
}
function wallpaper(shadow, dark, light, front) {
  const blocks = [
    [460, 72, 9],
    [16, 88, 9],
    [414, 92, 28],
    [36, 120, 28],
    [456, 140, 14],
    [424, 168, 20],
    [16, 180, 14],
    [60, 196, 20],
    [452, 214, 9],
    [20, 232, 9],
    [410, 232, 14],
    [42, 256, 14]
  ];
  [
    [0, 6],
    [3, 2],
    [2, 2],
    [1, 2],
    [0, 6]
  ].forEach(([first, count], row) => {
    for (let i = 0;i < count; i++)
      blocks.push([96 + 48 * (first + i), 56 + 48 * row, 48]);
  });
  const layer = (color, shape) => `<path fill='${color}' d='${blocks.map(([x, y, size]) => {
    const edge = size === 48 ? 3 : 1;
    return `M${x} ${y}` + shape({ size, edge, face: size - 2 * edge, depth: size >> 2 });
  }).join("")}'/>`;
  return svgUrl(480, 360, [
    layer(shadow, ({ size, depth }) => `h${size}l${depth} ${depth}v${size}h-${size}l-${depth}-${depth}z`),
    layer(dark, ({ size }) => `h${size}v${size}h-${size}z`),
    layer(light, ({ size, edge, face }) => `h${size}l-${edge} ${edge}h-${face}v${face}l-${edge} ${edge}z`),
    layer(front, ({ edge, face }) => `m${edge} ${edge}h${face}v${face}h-${face}z`)
  ]);
}
gid("desktop-area").style.setProperty("--wallpaper", `url("${wallpaper("#28598e", "#306399", "#4679b0", "#3f73aa")}")`);
function picture(src, size) {
  return img({ src, alt: "", width: size, height: size });
}
let controlsCssPromise = null;
let controlsBuildQueue = null;
let controlsCssReady = false;
let controlsQueuePending = 0;
function queueControlsBuild(build) {
  if (controlsCssReady && controlsQueuePending === 0) {
    build();
    return Promise.resolve();
  }
  controlsQueuePending++;
  const run = () => {
    controlsQueuePending--;
    build();
  };
  controlsBuildQueue = (controlsBuildQueue || ensureControlsCss()).then(run, run);
  return controlsBuildQueue;
}
function deferredStylesheet(id, href) {
  let css = gid(id);
  if (!css) {
    css = document.createElement("link");
    css.id = id;
    css.rel = "stylesheet";
    css.href = href;
    document.head.appendChild(css);
  }
  return css;
}
function ensureControlsCss() {
  if (controlsCssPromise)
    return controlsCssPromise;
  controlsCssPromise = new Promise((resolve) => {
    const done = () => {
      controlsCssReady = true;
      resolve();
    };
    deferredStylesheet("asset-win2kcss-controls-css", "/win2kcss/css/controls.min.css");
    deferredStylesheet("asset-win2kcss-pickers-css", "/win2kcss/css/pickers.min.css");
    deferredStylesheet("asset-win2kcss-explorer-css", "/win2kcss/css/explorer.min.css");
    const css = deferredStylesheet("asset-controls-css", "/controls.css");
    if (css.sheet) {
      done();
      return;
    }
    css.addEventListener("load", done, { once: true });
    css.addEventListener("error", done, { once: true });
  });
  return controlsCssPromise;
}
const canvas = gid("screen");
const ctx = canvas.getContext("2d", { alpha: false, desynchronized: true });
const editControl = gid("edit-control");
const statusBox = gid("status-box");
const statusEl = gid("status");
const menuBar = gid("menu-bar");
const dialogOverlay = gid("dialog-overlay");
const mainWindow = gid("main-window");
const mainTitlebar = gid("main-titlebar");
const appButton = gid("taskbar-app-btn");
let canvasAnnouncedEl = null;
let canvasGuestTitle = "";
let canvasGuestSize = "";
function updateCanvasLabel() {
  const parts = ["Application display"];
  if (canvasGuestTitle)
    parts.push(canvasGuestTitle);
  if (canvasGuestSize)
    parts.push(canvasGuestSize);
  canvas.setAttribute("aria-label", parts.join(", "));
}
function announceCanvasSize(width, height) {
  canvasGuestSize = `${width} by ${height}`;
  updateCanvasLabel();
  if (!canvasAnnouncedEl) {
    canvasAnnouncedEl = span({ "data-canvas-announced": "", role: "status", class: "sr-only" });
    canvas.parentElement.appendChild(canvasAnnouncedEl);
  }
  canvasAnnouncedEl.textContent = `Display size ${width} by ${height}.`;
}
function setWindowTitle(title) {
  document.title = title;
  setGuestText(gid("window-title"), title);
  setGuestText(gid("taskbar-title"), title);
  appButton.title = title;
}
function setWindowIcon(url) {
  for (const id of ["titlebar-icon", "taskbar-icon"])
    gid(id).src = url;
}
gid("minimize-button").addEventListener("click", () => minimizeWindow());
gid("maximize-button").addEventListener("click", () => maximizeWindow());
gid("close-button").addEventListener("click", () => closeWindow());
gid("dialog-close-button").addEventListener("click", () => dismissDialog());
gid("tray-volume").addEventListener("click", (e) => {
  e.stopPropagation();
  closeHostMenus();
});
let statusHideTimer = null;
function setStatus(text, isError, autoHideMs, look = isError ? "error" : "note") {
  clearTimeout(statusHideTimer);
  if (statusBox) {
    statusBox.className = "win2k-window " + look;
    statusBox.hidden = false;
    gid("status-icon").src = icon({ error: "error", busy: "lost", ended: "shutdown" }[look] || "zine");
    gid("status-button").textContent = isError && look === "error" ? "OK" : "Reconnect";
  }
  if (statusEl.textContent !== text)
    statusEl.textContent = text;
  statusEl.classList.toggle("error", !!isError);
  if (autoHideMs)
    statusHideTimer = setTimeout(clearStatus, autoHideMs);
}
function clearStatus() {
  clearTimeout(statusHideTimer);
  if (statusBox)
    statusBox.hidden = true;
  statusEl.classList.remove("error");
}
function errorShown() {
  return !!statusBox && !statusBox.hidden && statusBox.classList.contains("error");
}
if (statusBox) {
  gid("status-icon").src = icon("zine");
  gid("status-button").addEventListener("click", () => {
    if (errorShown())
      clearStatus();
    else
      connect();
  });
}
let lastDisconnectedNotice = 0;
function noteDisconnected(action) {
  const now = performance.now();
  if (now - lastDisconnectedNotice < 2000)
    return;
  lastDisconnectedNotice = now;
  reportDisconnected(action);
}
function reportDisconnected(action) {
  const text = "Not connected. " + action;
  if (dialogOverlay.style.display !== "none" && dialogOverlay.contains(document.activeElement)) {
    const alertEl = dialogOverlay.querySelector("[data-host-alert]");
    if (alertEl) {
      alertEl.textContent = text;
      alertEl.style.display = "block";
      return;
    }
  }
  setStatus(text, true, 0, "busy");
}
let ws;
function connected() {
  return !!ws && ws.readyState === WebSocket.OPEN;
}
function sendMessage(msg, lost, report = reportDisconnected) {
  if (/^(mouse|key)down$|^command$|^text_sync$/.test(msg.type))
    closeRequested = false;
  if (connected()) {
    ws.send(JSON.stringify(msg));
    return true;
  }
  if (lost)
    report(lost);
  return false;
}
let currentRenderWidth = 1;
let currentRenderHeight = 1;
function perFrame(fn) {
  let queued = false;
  return () => {
    if (queued)
      return;
    queued = true;
    requestAnimationFrame(() => {
      queued = false;
      fn();
    });
  };
}
let pendingFrames = [];
function flushPendingFrames() {
  const list = pendingFrames;
  if (!list.length)
    return;
  pendingFrames = [];
  for (let i = 0;i < list.length; i++) {
    const f = list[i];
    ctx.putImageData(f.img, f.x, f.y);
  }
}
const paintFrame = perFrame(flushPendingFrames);
function queueFrame(buffer, x, y, w, h) {
  if (x === 0 && y === 0 && w === currentRenderWidth && h === currentRenderHeight) {
    pendingFrames.length = 0;
  } else if (pendingFrames.length >= 64) {
    flushPendingFrames();
  }
  pendingFrames.push({ img: new ImageData(new Uint8ClampedArray(buffer, 12), w, h), x, y });
  paintFrame();
}
const appIconUrl = van.state("");
const hasEditControl = van.state(false);
const controlRanges = {};
const controlsById = new Map;
let currentMenuData = null;
function rememberControl(el) {
  if (!el?.querySelectorAll)
    return;
  if (el.dataset?.id !== undefined)
    controlsById.set(String(el.dataset.id), el);
  for (const node of el.querySelectorAll("[data-id]"))
    controlsById.set(String(node.dataset.id), node);
}
function controlById(id) {
  const el = controlsById.get(String(id));
  if (el?.isConnected)
    return el;
  if (el)
    controlsById.delete(String(id));
  return null;
}
let audioCtx = null;
let audioProcessor = null;
let audioGainNode = null;
let audioBitsPerSample = 16;
const audioVolume = van.state(1);
const audioMuted = van.state(false);
const AUDIO_RING_SIZE = 131072;
const audioRing = new Float32Array(AUDIO_RING_SIZE);
let audioRingW = 0;
let audioRingR = 0;
let audioIdleCallbacks = 0;
const AUDIO_IDLE_LIMIT = 50;
function setupAudio(sampleRate, channels, bitsPerSample) {
  audioBitsPerSample = bitsPerSample;
  if (audioCtx) {
    audioCtx.close();
    audioCtx = null;
  }
  audioCtx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate });
  audioGainNode = audioCtx.createGain();
  audioGainNode.gain.value = audioMuted.val ? 0 : audioVolume.val;
  audioProcessor = audioCtx.createScriptProcessor(4096, 0, channels);
  audioIdleCallbacks = 0;
  audioProcessor.onaudioprocess = (e) => {
    const nch = e.outputBuffer.numberOfChannels;
    const outputs = Array.from({ length: nch }, (_, ch) => e.outputBuffer.getChannelData(ch));
    const len = outputs[0].length;
    const avail = (audioRingW - audioRingR + AUDIO_RING_SIZE) % AUDIO_RING_SIZE;
    if (avail < len * nch) {
      for (const output of outputs)
        output.fill(0);
      if (++audioIdleCallbacks === AUDIO_IDLE_LIMIT)
        e.target.context.suspend().catch(() => {});
      return;
    }
    audioIdleCallbacks = 0;
    for (let i = 0;i < len; i++) {
      for (let ch = 0;ch < nch; ch++) {
        outputs[ch][i] = audioRing[audioRingR];
        audioRingR = (audioRingR + 1) % AUDIO_RING_SIZE;
      }
    }
  };
  audioProcessor.connect(audioGainNode);
  audioGainNode.connect(audioCtx.destination);
  audioCtx.resume().catch(() => {});
}
function handleAudioData(data) {
  if (!audioCtx)
    return;
  if (audioBitsPerSample === 16) {
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    const count = Math.floor(data.byteLength / 2);
    for (let i = 0;i < count; i++) {
      audioRing[audioRingW] = view.getInt16(i * 2, true) / 32768;
      audioRingW = (audioRingW + 1) % AUDIO_RING_SIZE;
    }
  } else if (audioBitsPerSample === 8) {
    for (let i = 0;i < data.byteLength; i++) {
      audioRing[audioRingW] = (data[i] - 128) / 128;
      audioRingW = (audioRingW + 1) % AUDIO_RING_SIZE;
    }
  }
  if (audioIdleCallbacks >= AUDIO_IDLE_LIMIT) {
    audioIdleCallbacks = 0;
    audioCtx.resume();
  }
}
function resumeAudio() {
  if (audioCtx?.state === "suspended" && audioIdleCallbacks < AUDIO_IDLE_LIMIT)
    audioCtx.resume();
}
document.addEventListener("click", resumeAudio);
document.addEventListener("keydown", resumeAudio);
globalThis.win2k?.clock(gid("taskbar-clock"));
const TASKBAR_HEIGHT = 28;
const CAPTION_HEIGHT = 22;
const TITLEBAR_ON_SCREEN = 120;
function clampWindowPosition(x, y, width) {
  const keep = Math.min(TITLEBAR_ON_SCREEN, width, window.innerWidth);
  return {
    x: Math.min(Math.max(x, keep - width), window.innerWidth - keep),
    y: Math.max(0, Math.min(y, window.innerHeight - TASKBAR_HEIGHT - CAPTION_HEIGHT))
  };
}
function setSize(el, width, height) {
  el.style.width = width + "px";
  el.style.height = height + "px";
}
function moveTo(el, x, y) {
  el.style.left = x + "px";
  el.style.top = y + "px";
}
function pinWindow(el) {
  const rect = el.getBoundingClientRect();
  el.style.margin = "0";
  el.style.inset = "auto";
  moveTo(el, rect.left, rect.top);
  return rect;
}
function unpinWindow(el) {
  el.style.margin = el.style.inset = "";
}
function makeDraggable(titlebar, windowElement) {
  let dragId = null;
  let dragOffsetX = 0;
  let dragOffsetY = 0;
  let dragWidth = 0;
  titlebar.addEventListener("pointerdown", (e) => {
    if (e.target.closest(".win2k-titlebar-btn, #titlebar-icon"))
      return;
    if (e.pointerType === "mouse" && e.button !== 0)
      return;
    if (windowElement === mainWindow)
      focusGuest();
    e.preventDefault();
    if (windowElement === mainWindow && isMaximized)
      return;
    dragId = e.pointerId;
    const rect = pinWindow(windowElement);
    dragWidth = rect.width;
    dragOffsetX = e.clientX - rect.left;
    dragOffsetY = e.clientY - rect.top;
  });
  let dragPending = null;
  const applyDrag = perFrame(() => {
    if (dragId === null || !dragPending)
      return;
    const pos = clampWindowPosition(dragPending.x, dragPending.y, dragWidth);
    moveTo(windowElement, pos.x, pos.y);
    dragPending = null;
  });
  document.addEventListener("pointermove", (e) => {
    if (dragId === null || e.pointerId !== dragId)
      return;
    dragPending = { x: e.clientX - dragOffsetX, y: e.clientY - dragOffsetY };
    applyDrag();
  });
  const endDrag = (e) => {
    if (e.pointerId === dragId)
      dragId = null;
  };
  document.addEventListener("pointerup", endDrag);
  document.addEventListener("pointercancel", endDrag);
}
makeDraggable(mainTitlebar, mainWindow);
makeDraggable(gid("dialog-titlebar"), dialogOverlay);
function gameArea() {
  const container = gid("game-container");
  const width = container.clientWidth;
  const height = container.clientHeight;
  return width > 0 && height > 0 ? { width, height } : null;
}
let guestClient = null;
function fitCanvasNow() {
  const area = gameArea();
  if (!area)
    return;
  const gameW = currentRenderWidth || 1;
  const gameH = currentRenderHeight || 1;
  const scale = Math.min(area.width / gameW, area.height / gameH);
  const shown = { width: Math.round(gameW * scale), height: Math.round(gameH * scale) };
  setSize(canvas, shown.width, shown.height);
  const least = gid("controls-container") && guestClient || area;
  const box = canvas.style.display === "none" ? { width: Math.max(area.width, least.width), height: Math.max(area.height, least.height) } : shown;
  setSize(canvas.parentElement, box.width, box.height);
}
function showClientSize(width, height) {
  guestClient = { width, height };
  setSize(canvas, width, height);
  setSize(canvas.parentElement, width, height);
  const area = gameArea();
  if (area && (area.width < width || area.height < height))
    fitCanvasNow();
}
function shownCanvasSize() {
  return {
    width: parseInt(canvas.style.width, 10) || canvas.width,
    height: parseInt(canvas.style.height, 10) || canvas.height
  };
}
function sendCanvasSize(sizeType) {
  const { width, height } = shownCanvasSize();
  if (width > 0 && height > 0)
    sendWmSize(width, height, sizeType);
}
let fitPending = false;
const fitCanvasNextFrame = perFrame(() => {
  fitPending = false;
  fitCanvasNow();
});
function fitCanvasToContainer() {
  fitPending = true;
  fitCanvasNextFrame();
}
function flushFitCanvas() {
  if (!fitPending)
    return;
  fitPending = false;
  fitCanvasNow();
}
(() => {
  let resizeId = null;
  let resizeDir = "";
  let startX = 0, startY = 0, startRect;
  const MIN_W = 112;
  const MIN_H = 27;
  for (const handle of mainWindow.querySelectorAll(".resize-handle")) {
    handle.addEventListener("pointerdown", (e) => {
      if (isMaximized)
        return;
      if (e.pointerType === "mouse" && e.button !== 0)
        return;
      resizeId = e.pointerId;
      resizeDir = handle.dataset.dir;
      startX = e.clientX;
      startY = e.clientY;
      const r = pinWindow(mainWindow);
      setSize(mainWindow, r.width, r.height);
      startRect = { x: r.left, y: r.top, w: r.width, h: r.height };
      e.preventDefault();
      e.stopPropagation();
    });
  }
  let resizePending = null;
  function applyResize() {
    if (!resizePending)
      return;
    const dx = resizePending.x - startX;
    const dy = resizePending.y - startY;
    resizePending = null;
    let { x, y, w, h } = startRect;
    if (resizeDir.includes("e")) {
      w = Math.max(MIN_W, startRect.w + dx);
    }
    if (resizeDir.includes("s")) {
      h = Math.max(MIN_H, startRect.h + dy);
    }
    if (resizeDir.includes("w")) {
      const nw = Math.max(MIN_W, startRect.w - dx);
      x = startRect.x + startRect.w - nw;
      w = nw;
    }
    if (resizeDir.includes("n")) {
      const nh = Math.max(MIN_H, startRect.h - dy);
      y = startRect.y + startRect.h - nh;
      h = nh;
    }
    const pos = clampWindowPosition(x, y, w);
    moveTo(mainWindow, pos.x, pos.y);
    setSize(mainWindow, w, h);
    fitCanvasToContainer();
  }
  const applyResizeNextFrame = perFrame(applyResize);
  document.addEventListener("pointermove", (e) => {
    if (resizeId === null || e.pointerId !== resizeId)
      return;
    resizePending = { x: e.clientX, y: e.clientY };
    applyResizeNextFrame();
  });
  const endResize = (e) => {
    if (resizeId === null || e.pointerId !== resizeId)
      return;
    resizeId = null;
    applyResize();
    flushFitCanvas();
    sendCanvasSize(0);
  };
  document.addEventListener("pointerup", endResize);
  document.addEventListener("pointercancel", endResize);
})();
let dialogPreferredWidth = 0;
let dialogCancel = null;
let dialogReturnFocus = null;
const DIALOG_BUILDERS = new Map(Object.entries({
  show_color_dialog: (msg) => showColorDialog(msg),
  open_file_dialog: (msg) => openFileDialog(msg),
  open_font_dialog: (msg) => openFontDialog(msg),
  show_print_dialog: (msg) => showPrintDialog(msg),
  show_page_setup_dialog: (msg) => showPageSetupDialog(msg),
  open_find_dialog: (msg) => openFindDialog(msg)
}));
let dialogChunkState = "idle";
let dialogQueue = [];
function queueDialogMessage(msg) {
  if (window.__zineDialogsReady) {
    dispatchDialogMessage(msg);
    return;
  }
  if (dialogChunkState === "failed") {
    dialogChunkFailed();
    return;
  }
  dialogQueue.push(msg);
  if (dialogChunkState === "loading")
    return;
  dialogChunkState = "loading";
  deferredStylesheet("asset-win2kcss-controls-css", "/win2kcss/css/controls.min.css");
  deferredStylesheet("asset-win2kcss-pickers-css", "/win2kcss/css/pickers.min.css");
  deferredStylesheet("asset-win2kcss-explorer-css", "/win2kcss/css/explorer.min.css");
  deferredStylesheet("asset-win2kcss-dialogs-css", "/win2kcss/css/dialogs.min.css");
  deferredStylesheet("asset-dialogs-css", "/dialogs.css");
  const load = (src, isFallback) => {
    const el = document.createElement("script");
    el.id = "asset-dialogs";
    el.addEventListener("error", () => {
      if (!isFallback) {
        el.remove();
        load(dialogSiblingUrl(), true);
        return;
      }
      dialogChunkFailed();
    });
    el.src = src;
    document.body.appendChild(el);
  };
  window.__zineDialogsLoaded = () => {
    dialogChunkState = "idle";
    const queued = dialogQueue;
    dialogQueue = [];
    for (const m of queued)
      dispatchDialogMessage(m);
  };
  load("/dialogs.js", false);
}
function dialogChunkFailed() {
  dialogChunkState = "failed";
  dialogQueue = [];
  setStatus("Zine could not load its dialog boxes. Reload the page to try again.", true);
}
function dialogSiblingUrl() {
  const name = "dial" + "ogs.js";
  const base = gid("asset-app")?.src || appScriptSrc;
  return base ? new URL(name, base).href : name;
}
function dispatchDialogMessage(msg) {
  DIALOG_BUILDERS.get(msg.type)(msg);
}
function setDialogWidth(px) {
  dialogPreferredWidth = px;
  dialogOverlay.style.width = px + "px";
}
function inertBackground(on) {
  for (const el of [mainWindow, gid("taskbar"), gid("desktop-area")]) {
    if (el)
      el.inert = on;
  }
}
const coveredDialogs = [];
let dialogKind = "modal";
let closeEchoDue = false;
function dialogShown() {
  return dialogOverlay.style.display === "flex";
}
function coverDialog() {
  coveredDialogs.push({
    kind: dialogKind,
    title: gid("dialog-title").textContent,
    host: dialogOverlay.classList.contains("host"),
    describedBy: dialogOverlay.getAttribute("aria-describedby"),
    nodes: [...gid("dialog-content").childNodes],
    width: dialogPreferredWidth,
    cancel: dialogCancel,
    focus: document.activeElement
  });
}
function placeDialog({ kind, title, host, describedBy, nodes, width, cancel }) {
  dialogKind = kind;
  dialogOverlay.setAttribute("role", kind === "box" ? "alertdialog" : "dialog");
  dialogOverlay.setAttribute("aria-describedby", describedBy);
  setGuestText(gid("dialog-title"), title);
  dialogOverlay.classList.toggle("host", host);
  const dialogContent = gid("dialog-content");
  dialogContent.replaceChildren(...nodes);
  indexControls(dialogContent);
  unpinWindow(dialogOverlay);
  dialogOverlay.style.display = "flex";
  dialogOverlay.style.width = "";
  dialogPreferredWidth = 0;
  if (width > 0)
    setDialogWidth(width);
  dialogCancel = cancel;
  dialogOverlay.style.zIndex = 3000;
}
function showDialog(title, content, host = false, describedById = null) {
  if (dialogShown())
    coverDialog();
  else
    dialogReturnFocus = document.activeElement;
  inertBackground(true);
  const hostAlert = div({
    id: "dialog-host-alert",
    class: "dlg-error",
    "data-host-alert": "",
    role: "alert",
    style: "display:none;"
  });
  closeEchoDue = false;
  placeDialog({
    kind: describedById ? "box" : "modal",
    title,
    host,
    describedBy: describedById || "dialog-host-alert",
    nodes: [content, hostAlert],
    width: 0,
    cancel: null
  });
  updateActiveWindow();
  dialogOverlay.onkeydown = (e) => {
    if (e.key === "Enter" && !e.shiftKey && !e.ctrlKey && !e.altKey && !e.target.closest('textarea, button, [role="option"]')) {
      const def = dialogOverlay.querySelector("[data-dialog-default], .win2k-button.default");
      if (def) {
        e.preventDefault();
        def.click();
        return;
      }
    }
    if (e.key === "Tab") {
      const els = dialogFocusables();
      if (els.length === 0) {
        e.preventDefault();
        return;
      }
      const first = els[0];
      const last = els[els.length - 1];
      if (e.shiftKey && document.activeElement === first) {
        e.preventDefault();
        last.focus();
      } else if (!e.shiftKey && document.activeElement === last) {
        e.preventDefault();
        first.focus();
      }
    }
  };
  requestAnimationFrame(focusDialog);
}
function focusDialog() {
  const field = dialogOverlay.classList.contains("host") && matchMedia("(pointer: fine)").matches && dialogOverlay.querySelector('input[type="text"]:enabled');
  if (field) {
    field.select();
    field.focus();
    return;
  }
  const def = dialogOverlay.querySelector("[data-dialog-default]:not([disabled])");
  if (def) {
    def.focus();
    return;
  }
  const focusables = dialogFocusables().filter((el) => el !== gid("dialog-close-button"));
  if (focusables.length > 0)
    focusables[0].focus();
  else
    gid("dialog-close-button").focus();
}
function dialogFocusables() {
  return [...dialogOverlay.querySelectorAll('button, input, select, textarea, [tabindex]:not([tabindex="-1"])')].filter((el) => !el.disabled && !isDisabledRow(el) && el.tabIndex >= 0);
}
function hideDialog() {
  closeEchoDue = dialogKind === "modal";
  window._fileDialogUpdate = null;
  const below = coveredDialogs.pop();
  if (below) {
    placeDialog(below);
    if (dialogOverlay.contains(below.focus))
      below.focus.focus();
    else
      focusDialog();
    return;
  }
  dialogOverlay.style.display = "none";
  dialogOverlay.classList.remove("host");
  dialogOverlay.removeAttribute("aria-describedby");
  dialogOverlay.onkeydown = null;
  inertBackground(false);
  dialogCancel = null;
  const restore = dialogReturnFocus;
  dialogReturnFocus = null;
  if (restore && document.body.contains(restore))
    restore.focus();
  updateActiveWindow();
}
function closeDialogFromHost(kind) {
  if (kind === "modal" && closeEchoDue) {
    closeEchoDue = false;
  } else if (dialogShown() && dialogKind === kind) {
    hideDialog();
    closeEchoDue = false;
  } else {
    const at = coveredDialogs.findLastIndex((dialog) => dialog.kind === kind);
    if (at >= 0)
      coveredDialogs.splice(at, 1);
  }
  if (dialogShown())
    gid("dialog-content").firstChild._uncovered = true;
}
function closeDialog(suppressBackend = false) {
  if (suppressBackend || sendMessage({ type: "cancel_dialog" }, "The dialog was not closed."))
    hideDialog();
}
function dismissDialog() {
  if (dialogCancel)
    dialogCancel();
  else
    closeDialog();
}
let isMinimized = false;
let isMaximized = false;
let restoreRect = null;
let windowActive = true;
function updateActiveWindow() {
  const active = windowActive && !isMinimized;
  const inactive = !active || dialogShown() || mainWindow.classList.contains("offline");
  mainWindow.classList.toggle("win2k-inactive", inactive);
  mainTitlebar.classList.toggle("inactive", inactive);
  appButton.classList.toggle("active", active);
  appButton.setAttribute("aria-pressed", active ? "true" : "false");
}
document.addEventListener("focusin", (e) => {
  if (e.target === appButton)
    return;
  windowActive = !e.target?.closest("#desktop-area, #taskbar, .taskbar-context-menu");
  if (gid("game-container").contains(e.target))
    guestFocus = e.target;
  updateActiveWindow();
});
let guestFocus = null;
function focusGuest() {
  const el = guestFocus?.checkVisibility?.() ? guestFocus : hasEditControl.val ? editControl : gid("controls-container")?.querySelector('input, select, textarea, button, [tabindex="0"]') || canvas;
  el.focus({ preventScroll: true });
}
function minimizeWindow() {
  if (isMinimized)
    return;
  globalThis.win2k?.zoomTitle(mainWindow.getBoundingClientRect(), appButton.getBoundingClientRect());
  const hadFocus = mainWindow.contains(document.activeElement);
  isMinimized = true;
  mainWindow.style.display = "none";
  if (hadFocus)
    appButton.focus();
  updateActiveWindow();
}
function activateWindow() {
  if (isMinimized) {
    isMinimized = false;
    mainWindow.style.display = "flex";
    globalThis.win2k?.zoomTitle(appButton.getBoundingClientRect(), mainWindow.getBoundingClientRect());
  }
  windowActive = true;
  focusGuest();
  updateActiveWindow();
}
function sendWmSize(clientW, clientH, sizeType) {
  sendMessage({ type: "resize", clientW, clientH, sizeType });
}
function updateMaximizeButton() {
  const btn = gid("maximize-button");
  if (!btn)
    return;
  btn.classList.toggle("win2k-restore", isMaximized);
  btn.classList.toggle("win2k-maximize", !isMaximized);
  btn.setAttribute("aria-label", isMaximized ? "Restore" : "Maximize");
  btn.setAttribute("aria-expanded", isMaximized ? "true" : "false");
  btn.setAttribute("aria-pressed", isMaximized ? "true" : "false");
}
function maximizeWindow() {
  const before = mainWindow.getBoundingClientRect();
  if (isMaximized) {
    if (restoreRect) {
      const { frame, client } = restoreRect;
      moveTo(mainWindow, frame.left, frame.top);
      setSize(mainWindow, frame.width, frame.height);
      setSize(canvas, client.width, client.height);
      setSize(canvas.parentElement, client.width, client.height);
      sendWmSize(client.width, client.height, 0);
    }
    isMaximized = false;
  } else {
    restoreRect = { frame: before, client: shownCanvasSize() };
    pinWindow(mainWindow);
    moveTo(mainWindow, -4, -4);
    mainWindow.style.width = "calc(100vw + 8px)";
    const height = (unit) => `calc(100${unit} - ${TASKBAR_HEIGHT - 8}px)`;
    mainWindow.style.height = height("vh");
    mainWindow.style.height = height("dvh");
    isMaximized = true;
    requestAnimationFrame(() => {
      fitCanvasNow();
      sendCanvasSize(2);
    });
  }
  mainWindow.classList.toggle("maximized", isMaximized);
  globalThis.win2k?.zoomTitle(before, mainWindow.getBoundingClientRect());
  updateMaximizeButton();
}
let closeRequested = false;
function closeWindow() {
  if (!sendMessage({ type: "close" }, "The window was not closed."))
    return;
  closeRequested = true;
  setStatus("Closing the program…", false, 3000);
}
appButton.addEventListener("click", () => {
  if (windowActive && !isMinimized)
    minimizeWindow();
  else
    activateWindow();
});
const showDesktop = gid("show-desktop");
if (showDesktop) {
  showDesktop.firstChild.src = icon("showdesk");
  showDesktop.addEventListener("click", () => {
    if (isMinimized)
      activateWindow();
    else
      minimizeWindow();
  });
}
mainTitlebar.addEventListener("dblclick", (e) => {
  if (!e.target?.closest(".win2k-titlebar-btn, #titlebar-icon"))
    maximizeWindow();
});
const startButton = gid("start-button");
const startMenu = gid("start-menu");
const windowMenu = gid("taskbar-context-menu");
const LAUNCHABLE_EXTENSIONS = ["exe", "com", "bat", "cmd"];
const NO_PROGRAMS_TEXT = "No programs on the Desktop. Add .exe, .com, .bat or .cmd files to drive_c/Desktop/ on the host, then reload.";
let desktopItems = [];
const DESKTOP_LISTING_GRACE_MS = 2000;
let desktopItemsLoaded = false;
let desktopItemsWaitStart = 0;
let lastLaunchAt = 0;
let lastLaunchPath = "";
function launchDesktopItem(name) {
  const path = "Desktop/" + name;
  const now = performance.now();
  if (path === lastLaunchPath && now - lastLaunchAt < 500)
    return;
  lastLaunchAt = now;
  lastLaunchPath = path;
  if (!sendMessage({ type: "launch", path }, "The program was not started."))
    return;
  setStatus("Opening " + name + "…", false, 3000);
}
function desktopIcon(item, small) {
  if (item.icon)
    return "data:image/x-icon;base64," + item.icon;
  if (item.is_dir)
    return icon("folder");
  const ext = (item.ext || "").toLowerCase();
  if (["gb", "gbc", "mgb"].includes(ext))
    return icon("gb");
  if (!LAUNCHABLE_EXTENSIONS.includes(ext))
    return icon("file");
  return icon(small ? "app16" : "exe");
}
function closeStartMenu() {
  if (startMenu.style.display !== "block")
    return;
  const hadFocus = startMenu.contains(document.activeElement);
  startMenu.style.display = "none";
  startButton.setAttribute("aria-expanded", "false");
  if (hadFocus)
    startButton.focus();
}
function HostItem(mark, name, run, disabled) {
  return div({
    class: "popup-item" + (disabled ? " disabled" : ""),
    role: "menuitem",
    tabindex: "-1",
    dir: "auto",
    "aria-disabled": disabled ? "true" : "false",
    onmouseenter: hoverRow,
    onclick: (e) => {
      e.stopPropagation();
      closeHostMenus();
      run();
    }
  }, mark, name);
}
function closeHostMenus() {
  closeStartMenu();
  closeWindowMenu();
}
const separator = () => div({ class: "popup-separator", role: "separator" });
function SubmenuItem(attrs, content, rows) {
  const row = div({
    class: "popup-item",
    tabindex: "-1",
    dir: "auto",
    role: "menuitem",
    "aria-haspopup": "menu",
    "aria-expanded": "false",
    ...attrs,
    onclick: (e) => {
      e.stopPropagation();
      if (!isDisabledRow(row))
        openSubmenu(row);
    },
    onmouseenter: (e) => {
      if (!isDisabledRow(row)) {
        hoverRow(e);
        openSubmenu(row);
      }
    }
  }, content, div({ class: "popup-menu", role: "menu", onclick: (e) => e.stopPropagation() }, rows));
  return row;
}
function renderStartMenu() {
  const programs = desktopItems.filter((item) => !item.is_dir && LAUNCHABLE_EXTENSIONS.includes((item.ext || "").toLowerCase()));
  const listingPending = !desktopItemsLoaded && performance.now() - desktopItemsWaitStart < DESKTOP_LISTING_GRACE_MS;
  const note = (text) => div({ class: "popup-item disabled popup-note", role: "menuitem", "aria-disabled": "true" }, text);
  startMenu.replaceChildren(div({ class: "start-banner", "aria-hidden": "true" }, "Zine ", span("Win32")), SubmenuItem({}, [picture(icon("programs"), 32), "Programs"], listingPending ? note("Reading the Desktop…") : programs.length === 0 ? note(NO_PROGRAMS_TEXT) : programs.map((p) => HostItem(picture(desktopIcon(p, true), 16), p.name, () => launchDesktopItem(p.name)))), HostItem(picture(icon("speaker"), 32), "Volume", () => showVolumePopup(true)), HostItem(picture(icon("zine"), 32), "About Zine", () => queueDialogMessage({ type: "about" })), separator(), HostItem(picture(icon("shutdown"), 32), "Shut Down…", () => queueDialogMessage({ type: "shut_down" })));
}
startButton.addEventListener("click", (e) => {
  e.stopPropagation();
  closeWindowMenu();
  showVolumePopup(false);
  if (startMenu.style.display === "block") {
    startButton.focus();
    closeStartMenu();
    return;
  }
  renderStartMenu();
  startMenu.style.display = "block";
  startButton.setAttribute("aria-expanded", "true");
  focusFirstItem(startMenu);
});
const AMPERSAND = "\x00";
function menuLabel(name) {
  const frag = document.createDocumentFragment();
  const [caption, accelerator] = String(name).split("\t");
  const parts = caption.replace(/&&/g, AMPERSAND).split(/&([^\s&])/);
  for (let i = 0;i < parts.length; i++) {
    if (i % 2 === 0) {
      const text = parts[i].split(AMPERSAND).join("&");
      if (text)
        frag.appendChild(document.createTextNode(text));
    } else {
      frag.appendChild(u(parts[i]));
    }
  }
  if (accelerator)
    frag.appendChild(span({ class: "popup-accel" }, accelerator));
  return frag;
}
function setGuestText(el, text) {
  el.textContent = text.normalize("NFC");
  el.setAttribute("dir", "auto");
}
function stripAccel(s) {
  return (s || "").replace(/&([^&])/g, "$1").replace(/&&/g, "&");
}
function siblingCaption(item, allItems) {
  let s = null;
  for (const o of allItems)
    if (o.class === "Static" && o.text && Math.abs(o.y - item.y) < 10 && o.x < item.x && (!s || o.x > s.x))
      s = o;
  return s ? s.text.replace(/&/g, "") : "";
}
function markChosenRow(row) {
  const parent = row.parentElement;
  if (!parent)
    return;
  unmarkRows(parent);
  const isTab = row.classList.contains("win2k-tab");
  row.classList.add(isTab ? "active" : "selected");
  if (row.hasAttribute("aria-selected"))
    row.setAttribute("aria-selected", "true");
  if (isTab) {
    row.tabIndex = 0;
    namePanelByTab(row.getAttribute("aria-controls"), row.id);
  }
}
function unmarkRows(parent) {
  for (const el of parent.querySelectorAll(".selected, .active")) {
    el.classList.remove("selected", "active");
    if (el.hasAttribute("aria-selected"))
      el.setAttribute("aria-selected", "false");
    if (el.getAttribute("role") === "tab")
      el.tabIndex = -1;
  }
}
function chooseListRow(row, id, index) {
  markChosenRow(row);
  row.focus();
  sendSelection(id, index);
}
function sendSelection(id, index) {
  sendMessage({ type: "listbox_select", id, index }, "The choice was not sent.");
}
function showSelection(el, index) {
  if (el.tagName === "SELECT") {
    el.selectedIndex = index;
    return;
  }
  const rows = el.querySelectorAll('[role="option"], [role="treeitem"], [role="tab"]');
  if (rows[index])
    markChosenRow(rows[index]);
  else if (rows[0])
    unmarkRows(rows[0].parentElement);
}
function listKeyTarget(key, at, count) {
  switch (key) {
    case "ArrowDown":
    case "ArrowRight":
      return at + 1;
    case "ArrowUp":
    case "ArrowLeft":
      return Math.max(at, 0) - 1;
    case "Home":
      return 0;
    case "End":
      return count - 1;
  }
}
function clampRow(index, count) {
  return Math.max(0, Math.min(count - 1, index));
}
function ChooserRow(id, index, text, attrs) {
  const row = div({
    tabindex: "-1",
    "aria-selected": "false",
    ...attrs,
    onclick: (e) => {
      e.stopPropagation();
      chooseListRow(row, id, index);
    }
  }, text);
  return row;
}
function fillControl(el, id, items) {
  const refill = (parent, build) => parent.replaceChildren(...items.map(build));
  const fillRows = (attrs) => refill(el, (it, idx) => ChooserRow(id, idx, it, attrs));
  if (el.classList.contains("win2k-listbox")) {
    fillRows({ class: "win2k-listbox-item", role: "option" });
  } else if (el.classList.contains("win2k-header")) {
    refill(el, HeaderItem);
  } else if (el.classList.contains("win2k-treeview")) {
    fillRows({ class: "win2k-treeview-row", role: "treeitem" });
  } else if (el.classList.contains("win2k-listview")) {
    fillRows({ class: "win2k-listview-row", role: "option" });
  } else if (el.classList.contains("win2k-tab-control")) {
    const panelId = "tab-panel-" + id;
    const strip = el.querySelector(".tab-header-row");
    refill(strip, (it, idx) => ChooserRow(id, idx, it, {
      id: "tab-" + id + "-" + idx,
      class: "win2k-tab" + (idx === 0 ? " active" : ""),
      role: "tab",
      tabindex: idx === 0 ? "0" : "-1",
      "aria-selected": idx === 0 ? "true" : "false",
      "aria-controls": panelId
    }));
    namePanelByTab(panelId, "tab-" + id + "-0");
  } else if (el.tagName === "SELECT") {
    refill(el, (it, idx) => option({ value: String(idx) }, it));
    el.selectedIndex = -1;
    el.onchange = () => sendSelection(id, el.selectedIndex);
  }
}
function namePanelByTab(panelId, tabId) {
  const panel = gid(panelId);
  if (!panel)
    return;
  panel.setAttribute("aria-labelledby", tabId);
  panel.removeAttribute("aria-label");
}
function onListKey(e) {
  const list = e.target.closest?.('[role="listbox"], [role="tree"], [role="tablist"]');
  if (!list || e.target !== list && !e.target.matches('[role="option"], [role="treeitem"], [role="tab"]'))
    return;
  const rows = [...list.querySelectorAll('[role="option"], [role="treeitem"], [role="tab"]')];
  if (rows.length === 0)
    return;
  if (list.hasAttribute("aria-activedescendant"))
    return;
  if ((e.key === "Enter" || e.key === " ") && rows.includes(e.target)) {
    e.preventDefault();
    e.target.click();
    return;
  }
  const target = listKeyTarget(e.key, rows.indexOf(document.activeElement), rows.length);
  if (target === undefined)
    return;
  e.preventDefault();
  if (list.getAttribute("role") === "tablist")
    rows[(target + rows.length) % rows.length].click();
  else
    rows[clampRow(target, rows.length)].focus();
}
function sendCommand(id) {
  return sendMessage({ type: "command", id }, "The command was not sent.");
}
function makeListboxKey(listEl, onPick) {
  return (e) => {
    const rows = [...listEl.querySelectorAll('[role="option"]')];
    if (rows.length === 0)
      return;
    const curId = listEl.getAttribute("aria-activedescendant");
    let at = rows.findIndex((el) => el.id && el.id === curId);
    if (at < 0)
      at = rows.findIndex((el) => el.classList.contains("selected"));
    if ((e.key === "Enter" || e.key === " ") && at >= 0) {
      e.preventDefault();
      onPick(rows[at]);
      return;
    }
    const target = listKeyTarget(e.key, at, rows.length);
    if (target === undefined)
      return;
    e.preventDefault();
    const next = rows[clampRow(target, rows.length)];
    listEl.setAttribute("aria-activedescendant", next.id);
    for (const el of rows) {
      const on = el === next;
      el.classList.toggle("selected", on);
      if (el.hasAttribute("aria-selected"))
        el.setAttribute("aria-selected", on ? "true" : "false");
    }
    next.scrollIntoView({ block: "nearest" });
  };
}
function setMenuItemState(id, state, on, setFlags, clearFlags) {
  for (const row of document.querySelectorAll("[data-cmd-id]")) {
    if (row.dataset.cmdId !== String(id))
      continue;
    row.classList.toggle(state, on);
    row.setAttribute("aria-" + state, on ? "true" : "false");
  }
  const update = (items) => {
    for (const item of items) {
      if (item.id === id)
        item.flags = on ? item.flags | setFlags : item.flags & ~clearFlags;
      if (item.popup)
        update(item.popup);
    }
  };
  if (currentMenuData)
    update(currentMenuData);
}
function isDisabledRow(row) {
  return row.getAttribute("aria-disabled") === "true";
}
function hoverRow(e) {
  closeSubmenus(e.currentTarget.parentElement, e.currentTarget);
  e.currentTarget.focus({ preventScroll: true });
}
function PopupItem(sub, onAfterClick) {
  if (!sub.name)
    return separator();
  const isChecked = (sub.flags & 8) !== 0;
  const isDisabled = (sub.flags & 3) !== 0;
  const attrs = {
    class: "popup-item" + (isChecked ? " checked" : "") + (isDisabled ? " disabled" : ""),
    "aria-disabled": isDisabled ? "true" : "false",
    "data-cmd-id": sub.id
  };
  if (sub.popup)
    return SubmenuItem(attrs, menuLabel(sub.name), sub.popup.map((item) => PopupItem(item, onAfterClick)));
  return div({
    ...attrs,
    dir: "auto",
    tabindex: "-1",
    role: "menuitemcheckbox",
    "aria-checked": isChecked ? "true" : "false",
    onclick: (e) => {
      e.stopPropagation();
      if (isDisabledRow(e.currentTarget))
        return;
      sendCommand(sub.id);
      if (onAfterClick)
        onAfterClick();
    },
    onmouseenter: hoverRow
  }, menuLabel(sub.name));
}
function closeSubmenus(menu, except = null) {
  for (const row of menu.querySelectorAll(".popup-item.open")) {
    if (row === except)
      continue;
    row.classList.remove("open");
    row.setAttribute("aria-expanded", "false");
  }
}
function openSubmenu(row) {
  if (row.classList.contains("open"))
    return;
  closeSubmenus(row.parentElement, row);
  row.classList.add("open");
  row.setAttribute("aria-expanded", "true");
  const popup = row.lastElementChild;
  popup.classList.remove("flipped");
  popup.style.top = "";
  const { right, bottom, height } = popup.getBoundingClientRect();
  popup.classList.toggle("flipped", right > window.innerWidth);
  const above = row.getBoundingClientRect().top;
  if (bottom > window.innerHeight)
    popup.style.top = Math.max(-above, window.innerHeight - height - above) + "px";
}
function leaveSubmenu() {
  const row = document.activeElement?.parentElement?.closest(".popup-item.open");
  if (!row)
    return false;
  closeSubmenus(row.parentElement);
  row.focus();
  return true;
}
function closeOtherMenus(except) {
  let closed = 0;
  closeSubmenus(menuBar);
  for (const el of menuBar.querySelectorAll(".menu-item.open")) {
    if (el === except)
      continue;
    el.classList.remove("open");
    el.setAttribute("aria-expanded", "false");
    if (el.contains(document.activeElement))
      el.focus();
    closed++;
  }
  return closed;
}
function closeAllMenus() {
  return closeOtherMenus(null);
}
function openTopMenu(top) {
  closeOtherMenus(top);
  top.classList.add("open");
  top.setAttribute("aria-expanded", "true");
}
function menuRows(menu) {
  return [...menu.querySelectorAll(':scope > [role^="menuitem"]')];
}
function menuKeyTarget(key, menu) {
  const rows = menuRows(menu);
  const enabled = rows.filter((r) => !isDisabledRow(r));
  if (key === "Home")
    return enabled[0] || rows[0] || null;
  if (key === "End")
    return enabled[enabled.length - 1] || rows[rows.length - 1] || null;
  if (enabled.length === 0 || key !== "ArrowDown" && key !== "ArrowUp")
    return null;
  const at = Math.max(0, enabled.indexOf(document.activeElement));
  return enabled[(at + (key === "ArrowDown" ? 1 : -1) + enabled.length) % enabled.length];
}
function focusFirstItem(menu) {
  menuKeyTarget("Home", menu)?.focus();
}
function walkMenu(e, menu) {
  menu = e.target.closest(".popup-menu") || menu;
  const next = menuKeyTarget(e.key, menu);
  const run = (row) => {
    e.preventDefault();
    if (!row.matches("[aria-haspopup]")) {
      row.click();
      return;
    }
    openSubmenu(row);
    focusFirstItem(row.lastElementChild);
  };
  if (e.key === "ArrowRight" && e.target.matches(".popup-item[aria-haspopup]")) {
    run(e.target);
  } else if (e.key === "ArrowLeft" && leaveSubmenu()) {
    e.preventDefault();
  } else if (next) {
    e.preventDefault();
    next.focus();
  } else if ((e.key === "Enter" || e.key === " ") && menu.contains(e.target)) {
    run(e.target);
  } else if (e.key.length === 1 && !e.ctrlKey && !e.altKey && !e.metaKey) {
    const rows = menuRows(menu).filter((r) => !isDisabledRow(r));
    const starts = (el) => el?.textContent.trim().toLowerCase().startsWith(e.key.toLowerCase());
    const marked = rows.find((row) => starts(row.querySelector(":scope > u")));
    const from = rows.indexOf(e.target) + 1;
    if (marked)
      run(marked);
    else
      [...rows.slice(from), ...rows.slice(0, from)].find(starts)?.focus();
  }
}
function onMenuKey(e) {
  if (windowMenu.style.display === "block" && windowMenu.contains(e.target)) {
    walkMenu(e, windowMenu);
    return;
  }
  if (startMenu.style.display === "block" && (startMenu.contains(e.target) || e.target === startButton)) {
    if (e.target === startButton && e.key === "ArrowDown") {
      e.preventDefault();
      focusFirstItem(startMenu);
    } else
      walkMenu(e, startMenu);
    return;
  }
  if (!menuBar.contains(e.target))
    return;
  const top = e.target.closest(".menu-item");
  const tops = [...menuBar.querySelectorAll(":scope > .menu-item")];
  const popup = top?.querySelector(":scope > .popup-menu");
  const open = top?.classList.contains("open");
  if ((e.key === "ArrowDown" || e.key === "Enter" || e.key === " ") && top && e.target === top) {
    e.preventDefault();
    if (popup) {
      openTopMenu(top);
      focusFirstItem(popup);
    } else if (e.key !== "ArrowDown") {
      top.click();
    }
  } else if (e.key === "ArrowRight" && !e.target.matches(".popup-item[aria-haspopup]") || e.key === "ArrowLeft" && !e.target.closest(".popup-item.open .popup-menu")) {
    e.preventDefault();
    if (tops.length === 0 || !top)
      return;
    const at = Math.max(0, tops.indexOf(top));
    const next = tops[(at + (e.key === "ArrowRight" ? 1 : -1) + tops.length) % tops.length];
    closeAllMenus();
    next.focus();
    if (open && next.querySelector(":scope > .popup-menu"))
      next.click();
  } else if (popup && (open || popup.contains(e.target))) {
    walkMenu(e, popup);
  }
}
function renderMenu(menuData) {
  currentMenuData = menuData;
  let submenus = 0;
  const number = (items) => {
    for (const item of items) {
      if (!item.popup)
        continue;
      item.id = 65536 + ++submenus;
      number(item.popup);
    }
  };
  number(menuData);
  menuBar.replaceChildren(...menuData.map((item) => {
    const isDisabled = (item.flags & 3) !== 0;
    const state = {
      class: "menu-item" + (isDisabled ? " disabled" : ""),
      "aria-disabled": isDisabled ? "true" : "false",
      "data-cmd-id": item.id,
      role: "menuitem",
      tabindex: "0",
      dir: "auto"
    };
    if (!item.popup) {
      const command = div({
        ...state,
        onclick: (e) => {
          e.stopPropagation();
          closeAllMenus();
          if (!isDisabledRow(command))
            sendCommand(item.id);
          focusGuest();
        }
      }, menuLabel(item.name));
      return command;
    }
    const top = div({
      ...state,
      "aria-haspopup": "menu",
      "aria-expanded": "false",
      onclick: (e) => {
        e.stopPropagation();
        closeHostMenus();
        if (isDisabledRow(top))
          return;
        if (top.classList.contains("open"))
          closeAllMenus();
        else
          openTopMenu(top);
      },
      onmouseenter: () => {
        if (!menuBar.querySelector(".menu-item.open:not(:hover)") || isDisabledRow(top))
          return;
        top.focus({ preventScroll: true });
        openTopMenu(top);
      }
    }, menuLabel(item.name), div({ class: "popup-menu", role: "menu", onclick: (e) => e.stopPropagation() }, item.popup.map((sub) => PopupItem(sub, () => {
      closeAllMenus();
      focusGuest();
    }))));
    return top;
  }));
}
let windowMenuOpener = appButton;
function closeWindowMenu() {
  windowMenu.style.display = "none";
}
function openWindowMenu(opener, left, place) {
  const glyph = (name) => span({ class: "btn-glyph btn-" + name });
  const back = (run) => () => {
    run();
    if (!isMinimized)
      focusGuest();
  };
  const guestMenus = (currentMenuData || []).map((item) => PopupItem(item, back(closeWindowMenu)));
  windowMenuOpener = opener;
  closeStartMenu();
  closeAllMenus();
  windowMenu.replaceChildren(...guestMenus, ...guestMenus.length ? [separator()] : [], HostItem(glyph("restore"), "Restore", back(() => {
    if (isMinimized)
      activateWindow();
    else
      maximizeWindow();
  }), !isMinimized && !isMaximized), HostItem(glyph("minimize"), "Minimize", minimizeWindow, isMinimized), HostItem(glyph("maximize"), "Maximize", back(() => {
    activateWindow();
    maximizeWindow();
  }), isMaximized), separator(), HostItem(glyph("close"), "Close", back(closeWindow)));
  windowMenu.style.display = "block";
  const { width, height } = windowMenu.getBoundingClientRect();
  moveTo(windowMenu, Math.max(0, Math.min(left, window.innerWidth - width - 2)), Math.max(0, place(height)));
  focusFirstItem(windowMenu);
}
appButton.addEventListener("contextmenu", (e) => {
  e.preventDefault();
  e.stopPropagation();
  const { left, top } = appButton.getBoundingClientRect();
  openWindowMenu(appButton, left, (height) => top - height - 2);
});
const belowCaption = () => mainTitlebar.getBoundingClientRect().bottom;
mainTitlebar.addEventListener("contextmenu", (e) => {
  e.preventDefault();
  e.stopPropagation();
  openWindowMenu(canvas, e.clientX, () => e.clientY);
});
gid("titlebar-icon").addEventListener("click", (e) => {
  e.stopPropagation();
  if (windowMenu.style.display === "block") {
    closeWindowMenu();
    focusGuest();
  } else
    openWindowMenu(canvas, mainTitlebar.getBoundingClientRect().left, belowCaption);
});
function closeMenusOutside(e) {
  if (!menuBar.contains(e.target))
    closeAllMenus();
  if (!startMenu.contains(e.target) && !startButton.contains(e.target))
    closeStartMenu();
  if (!windowMenu.contains(e.target))
    closeWindowMenu();
}
document.addEventListener("click", closeMenusOutside);
document.addEventListener("contextmenu", closeMenusOutside);
function chooseContextItem(id) {
  if (!sendMessage({ type: "context_menu_select", id }, "The menu choice was not sent.", noteDisconnected))
    return;
  gid("context-menu-overlay").remove();
  focusGuest();
}
document.addEventListener("keydown", (e) => {
  if (e.key !== "Escape") {
    onMenuKey(e);
    onListKey(e);
    return;
  }
  if (leaveSubmenu())
    return;
  if (startMenu.style.display === "block") {
    closeStartMenu();
    return;
  }
  if (!gid("volume-popup").hidden) {
    showVolumePopup(false);
    return;
  }
  if (windowMenu.style.display === "block") {
    closeWindowMenu();
    if (windowMenuOpener === appButton)
      appButton.focus();
    else
      focusGuest();
    return;
  }
  if (gid("context-menu-overlay")) {
    chooseContextItem(0);
    return;
  }
  if (closeAllMenus() > 0)
    return;
  if (dialogShown())
    dismissDialog();
  else if (errorShown())
    clearStatus();
  else if (menuBar.contains(e.target))
    focusGuest();
});
function radioGroupName(item, allItems) {
  const cx = item.cx || 0, cy = item.cy || 0;
  const midX = item.x + cx / 2, midY = item.y + cy / 2;
  let group = null;
  for (const other of allItems) {
    if ((other.class || "") !== "Button" || ((other.style || 0) & 15) !== 7)
      continue;
    const gw = other.cx || 0, gh = other.cy || 0;
    if (midX < other.x || midY < other.y || midX > other.x + gw || midY > other.y + gh)
      continue;
    const area = gw * gh;
    if (!group || area < group.area)
      group = { id: other.id, area };
  }
  const start = allItems.slice(0, allItems.indexOf(item) + 1).findLast((other) => other.style & 131072);
  return `radio-group-${group ? group.id : ""}-${start ? start.id : ""}`;
}
const DIALOG_UNIT_X = 1.75;
const DIALOG_UNIT_Y = 1.875;
function HeaderItem(name) {
  return div({ class: "win2k-header-item", role: "columnheader", tabindex: "-1", "aria-sort": "none", dir: "auto" }, name);
}
function setSpinValue(spinEl, value) {
  const text = String(value);
  spinEl.textContent = text;
  spinEl.setAttribute("aria-valuenow", text);
  spinEl.setAttribute("aria-valuetext", text);
  spinEl._spinValue = parseInt(text, 10);
}
function setTrackbarValue(rangeEl, value) {
  rangeEl.value = value;
  rangeEl.setAttribute("aria-valuetext", String(value));
}
function DialogControl(item, scaleX, scaleY, allItems = []) {
  const px = Math.round(item.x * scaleX);
  const py = Math.round(item.y * scaleY);
  const pcx = Math.round(item.cx * scaleX);
  const pcy = Math.round(item.cy * scaleY);
  const cls = item.class || "";
  const sty = item.style || 0;
  const place = (top, width, height) => `position:absolute; left:${px}px; top:${top}px; width:${width}px; height:${height}px;`;
  const absPos = place(py, pcx, pcy);
  const id = { "data-id": item.id };
  const nameOr = (fallback) => siblingCaption(item, allItems) || fallback;
  const pushButton = (extra = "") => button({
    type: "button",
    class: "win2k-button" + extra,
    style: absPos,
    dir: "auto",
    ...id,
    onclick: () => sendCommand(item.id)
  }, stripAccel(item.text));
  if (cls === "Button") {
    const bsType = sty & 15;
    if (bsType === 7) {
      return fieldset({ ...id, class: "win2k-groupbox win2k-group", style: absPos }, legend({ dir: "auto" }, stripAccel(item.text)));
    }
    const isRadio = bsType === 4 || bsType === 9;
    if (isRadio || [2, 3, 5, 6].includes(bsType)) {
      const height = Math.max(24, pcy);
      return label({ class: "win2k-label win2k-check", style: place(py - Math.floor((height - pcy) / 2), pcx, height) }, input({
        type: isRadio ? "radio" : "checkbox",
        class: isRadio ? "win2k-radio" : "win2k-checkbox",
        ...id,
        ...isRadio && { name: radioGroupName(item, allItems) },
        onclick: (e) => {
          e.stopPropagation();
          sendCommand(item.id);
        }
      }), span({ dir: "auto" }, stripAccel(item.text)));
    }
    return pushButton(bsType === 1 ? " win2k-default default" : "");
  }
  const caption = (align = "") => div({ class: "win2k-static", style: absPos + align, dir: "auto", ...id }, stripAccel(item.text));
  const frame = (kind, extra = "") => div({ class: "win2k-static-frame" + kind, style: absPos + extra });
  if (cls === "Static") {
    const ssType = sty & 31;
    if (ssType === 3)
      return div({ style: absPos }, picture(appIconUrl.val || icon("exe"), 32));
    if (ssType === 14)
      return frame("", " border:0; box-shadow:var(--edge-sunken);");
    if (ssType >= 16 && ssType <= 18)
      return frame([" horz", " vert", ""][ssType - 16]);
    return caption(["", " text-align:center;", " text-align:right;"][ssType]);
  }
  if (cls === "Edit") {
    const multiline = sty & 4;
    const edit = (multiline ? textarea : input)({
      ...!multiline && { type: sty & 32 ? "password" : "text" },
      class: "win2k-edit",
      style: absPos,
      dir: "auto",
      value: item.text,
      maxLength: 512,
      readOnly: !!(sty & 2048),
      "aria-label": nameOr("Text input"),
      ...id,
      oninput: () => sendMessage({ type: "control_text", id: item.id, text: edit.value.replace(/\n/g, `\r
`) }, "The text was not sent.")
    });
    return edit;
  }
  if (cls === "ListBox") {
    return div({
      class: "win2k-listbox",
      role: "listbox",
      tabindex: "0",
      "aria-label": nameOr("List"),
      style: absPos,
      ...id
    });
  }
  if (cls === "ComboBox" || cls === "ComboBoxEx32") {
    return select({
      class: "win2k-select win2k-combo",
      style: absPos + ((sty & 3) === 1 ? "" : " height:24px;"),
      ...id,
      "aria-label": nameOr("List")
    });
  }
  if (cls === "SysHeader32") {
    return div({ ...id, class: "win2k-header", role: "row", "aria-label": nameOr("Columns"), style: absPos }, (item.text || "").split(`
`).filter(Boolean).map(HeaderItem));
  }
  if (cls === "SysTabControl32") {
    return div({ ...id, class: "win2k-tab-control", style: absPos }, div({ class: "win2k-tabs tab-header-row", role: "tablist", "aria-label": nameOr("Tabs") }), div({
      class: "win2k-tab-page tab-content",
      role: "tabpanel",
      id: "tab-panel-" + item.id,
      tabindex: "0",
      "aria-label": "Tab panel"
    }));
  }
  if (cls === "SysListView32" || cls === "SysListView") {
    return div({
      ...id,
      class: "win2k-listview",
      role: "listbox",
      tabindex: "0",
      "aria-label": nameOr("List"),
      style: absPos
    });
  }
  if (cls === "msctls_statusbar32") {
    return div({ ...id, class: "win2k-statusbar", role: "status", style: pcy ? `height:${pcy}px;` : "" }, div({ class: "win2k-statusbar-pane", dir: "auto" }, stripAccel(item.text)));
  }
  if (cls === "msctls_progress32") {
    return div({
      ...id,
      class: "win2k-progress" + (sty & 1 ? " win2k-progress-smooth smooth" : ""),
      role: "progressbar",
      "aria-valuemin": "0",
      "aria-valuemax": "100",
      "aria-valuenow": "0",
      "aria-label": nameOr("Progress"),
      style: absPos
    }, div({ class: "win2k-progress-fill" }));
  }
  if (cls === "msctls_trackbar32") {
    return div({ ...id, class: "win2k-trackbar", style: absPos }, input({
      type: "range",
      min: 0,
      max: 100,
      value: 0,
      "aria-label": nameOr("Slider"),
      "aria-valuetext": "0",
      oninput: (e) => {
        setTrackbarValue(e.target, e.target.value);
        sendCommand(item.id);
      }
    }));
  }
  if (cls === "msctls_updown32") {
    const spinName = nameOr("Value");
    const spinEl = span({
      class: "win2k-updown-val",
      role: "spinbutton",
      tabindex: "0",
      "aria-valuemin": "0",
      "aria-valuemax": "100",
      "aria-valuenow": "0",
      "aria-valuetext": "0",
      "aria-label": spinName
    }, "0");
    const bound = (name) => parseInt(spinEl.getAttribute(name), 10);
    const stepSpin = (delta) => {
      const target = (spinEl._spinValue ?? 0) + delta;
      setSpinValue(spinEl, Math.max(bound("aria-valuemin"), Math.min(bound("aria-valuemax"), target)));
      sendCommand(item.id);
    };
    const keySteps = { ArrowUp: 1, ArrowDown: -1, PageUp: 10, PageDown: -10, Home: -1 / 0, End: 1 / 0 };
    spinEl.addEventListener("keydown", (e) => {
      if (!Object.hasOwn(keySteps, e.key))
        return;
      e.preventDefault();
      e.stopPropagation();
      stepSpin(keySteps[e.key]);
    });
    const stepBtn = (name, delta) => button({
      type: "button",
      class: "win2k-button win2k-updown-btn",
      tabindex: "-1",
      "aria-label": name + " " + spinName,
      onclick: (e) => {
        e.stopPropagation();
        stepSpin(delta);
      }
    });
    return div({ ...id, class: "win2k-updown" + (pcx < 32 ? " narrow" : ""), style: absPos }, stepBtn("Increase", 1), spinEl, stepBtn("Decrease", -1));
  }
  if (cls === "SysDateTimePick32") {
    const dtpValue = /^\d{4}-\d{2}-\d{2}$/.test(item.text || "") ? item.text : "2000-01-01";
    const dtpInput = input({
      type: "date",
      class: "win2k-edit",
      value: dtpValue,
      "aria-label": nameOr("Date"),
      "data-dtp-id": item.id,
      onchange: () => {
        sendMessage({ type: "control_text", id: item.id, text: dtpInput.value }, "The date was not sent.");
        sendCommand(item.id);
      }
    });
    const dtpEl = div({ ...id, class: "win2k-datefield win2k-dtp", style: absPos }, dtpInput, button({ type: "button", class: "win2k-button", "aria-label": "Choose date" }));
    globalThis.win2k?.dateField?.(dtpEl);
    return dtpEl;
  }
  if (cls === "SysMonthCal32") {
    const calValue = /^\d{4}-\d{2}-\d{2}$/.test(item.text || "") ? item.text : "2000-01-01";
    const calEl = div({ ...id, class: "win2k-calendar", style: absPos, "aria-label": nameOr("Calendar") });
    calEl._cal = globalThis.win2k?.calendar?.(calEl, { value: calValue });
    calEl.addEventListener("win2k:change", (e) => {
      if (e.detail?.value)
        sendMessage({ type: "control_text", id: item.id, text: e.detail.value }, "The date was not sent.");
      sendCommand(item.id);
    });
    return calEl;
  }
  if (cls === "SysIPAddress32") {
    const ipEl = div({ ...id, class: "win2k-ip", style: absPos, role: "group", "aria-label": nameOr("IP address") }, input({ type: "text", inputMode: "numeric", maxLength: 3, "aria-label": "Octet 1" }), ".", input({ type: "text", inputMode: "numeric", maxLength: 3, "aria-label": "Octet 2" }), ".", input({ type: "text", inputMode: "numeric", maxLength: 3, "aria-label": "Octet 3" }), ".", input({ type: "text", inputMode: "numeric", maxLength: 3, "aria-label": "Octet 4" }));
    ipEl._ip = globalThis.win2k?.ipAddress?.(ipEl);
    if (ipEl._ip && /^\d+\.\d+\.\d+\.\d+$/.test(item.text || ""))
      ipEl._ip.value = item.text;
    ipEl.addEventListener("win2k:change", (e) => {
      sendMessage({ type: "control_text", id: item.id, text: e.detail?.value ?? "" }, "The address was not sent.");
      sendCommand(item.id);
    });
    return ipEl;
  }
  if (cls === "msctls_hotkey32") {
    const hkEl = input({
      type: "text",
      class: "win2k-edit",
      readOnly: true,
      style: absPos,
      value: item.text || "None",
      "aria-label": nameOr("Shortcut key"),
      ...id
    });
    globalThis.win2k?.shortcutKey?.(hkEl);
    hkEl.addEventListener("change", () => {
      sendMessage({ type: "control_text", id: item.id, text: hkEl.value }, "The shortcut was not sent.");
      sendCommand(item.id);
    });
    return hkEl;
  }
  if (cls === "ToolbarWindow32") {
    return div({ ...id, class: "win2k-toolbar", role: "toolbar", "aria-label": nameOr("Toolbar"), style: absPos });
  }
  if (cls === "ReBarWindow32") {
    return div({ ...id, class: "win2k-rebar", style: absPos });
  }
  if (cls === "SysLink") {
    return a({
      href: "#",
      class: "win2k-static",
      style: absPos,
      dir: "auto",
      ...id,
      onclick: (e) => {
        e.preventDefault();
        sendCommand(item.id);
      }
    }, stripAccel(item.text));
  }
  if (cls === "SysTreeView32") {
    return div({
      ...id,
      class: "win2k-treeview",
      role: "tree",
      tabindex: "0",
      "aria-label": nameOr("Tree"),
      style: absPos
    });
  }
  if (item.text) {
    return (cls === "" || cls === "Unknown") && item.id !== 0 ? pushButton() : caption();
  }
  return div({ class: "win2k-static-frame", style: absPos, ...id });
}
const volumeControl = globalThis.win2k?.volume(gid("tray-volume"), gid("volume-popup"));
gid("volume-popup").addEventListener("win2k:change", (e) => {
  const { volume, muted } = e.detail;
  audioVolume.val = volume;
  audioMuted.val = muted;
  applyVolume();
  sendVolume(muted ? 0 : Math.round(volume * 100));
});
function showVolumePopup(open) {
  const popup = gid("volume-popup");
  const inside = popup.contains(document.activeElement);
  popup.hidden = !open;
  gid("tray-volume").setAttribute("aria-expanded", open ? "true" : "false");
  if (open)
    gid("volume-slider").focus();
  else if (inside)
    gid("tray-volume").focus();
}
function updateVolumeIcon() {
  const muted = audioMuted.val || audioVolume.val === 0;
  gid("vol-wave1").style.display = !muted && audioVolume.val > 0.1 ? "" : "none";
  gid("vol-wave2").style.display = !muted && audioVolume.val > 0.5 ? "" : "none";
  gid("vol-mute-line").style.display = muted ? "" : "none";
}
function applyVolume() {
  if (audioGainNode) {
    audioGainNode.gain.value = audioMuted.val ? 0 : audioVolume.val;
  }
  gid("volume-slider")?.setAttribute("aria-valuetext", audioMuted.val ? "Muted" : Math.round(audioVolume.val * 100) + "%");
  updateVolumeIcon();
}
function sendVolume(percent) {
  sendMessage({ type: "set_volume", volume: percent }, "The volume was not sent.", noteDisconnected);
}
function onVolumeSliderChange(val) {
  audioVolume.val = parseInt(val, 10) / 100;
  applyVolume();
  sendVolume(parseInt(val, 10));
}
function onMuteToggle(checked) {
  audioMuted.val = checked;
  applyVolume();
  sendVolume(checked ? 0 : Math.round(audioVolume.val * 100));
}
let tooltipFor = null;
let tooltipText = "";
let tooltipTimer = null;
function hideTooltip() {
  clearTimeout(tooltipTimer);
  gid("tooltip")?.remove();
  if (tooltipText && !tooltipFor.title)
    tooltipFor.title = tooltipText;
  tooltipFor = null;
  tooltipText = "";
}
document.addEventListener("pointerover", (e) => {
  if (tooltipFor?.contains(e.target))
    return;
  hideTooltip();
  const el = e.target?.closest?.("[title], .win2k-titlebar-btn, .quick-launch-btn, .tray-volume");
  if (!el || e.pointerType !== "mouse")
    return;
  tooltipFor = el;
  tooltipText = el.title;
  el.removeAttribute("title");
  const text = tooltipText || el.getAttribute("aria-label");
  tooltipTimer = setTimeout(() => {
    const tip = div({ id: "tooltip", "aria-hidden": "true", dir: "auto" }, text);
    document.body.appendChild(tip);
    const { width, height } = tip.getBoundingClientRect();
    moveTo(tip, Math.max(0, Math.min(tooltipX, window.innerWidth - width)), tooltipY + 20 + height > window.innerHeight ? tooltipY - height - 2 : tooltipY + 20);
  }, 500);
});
let tooltipX = 0;
let tooltipY = 0;
document.addEventListener("pointermove", (e) => {
  tooltipX = e.clientX;
  tooltipY = e.clientY;
});
document.addEventListener("pointerdown", hideTooltip);
document.addEventListener("keydown", hideTooltip);
document.documentElement.addEventListener("pointerleave", hideTooltip);
function indexControls(root) {
  for (const [key, el] of controlsById) {
    if (!el.isConnected || root?.contains(el))
      controlsById.delete(key);
  }
  if (root)
    rememberControl(root);
}
function updateControl(id, update) {
  queueControlsBuild(() => {
    const el = controlById(id);
    if (el)
      update(el);
  });
}
function updateStatusBar(update) {
  queueControlsBuild(() => {
    const sb = document.querySelector(".win2k-statusbar");
    if (sb)
      update(sb);
  });
}
let textSyncTimer = null;
editControl.addEventListener("input", () => {
  clearTimeout(textSyncTimer);
  textSyncTimer = setTimeout(() => sendMessage({ type: "text_sync", text: editControl.value }), 150);
});
let windowItems = [];
function getOrCreateControlsContainer() {
  canvas.style.display = "none";
  let c = gid("controls-container");
  if (!c) {
    windowItems = [];
    c = div({ id: "controls-container" });
    canvas.parentElement.appendChild(c);
  }
  return c;
}
function messageIcon(msg) {
  const ids = (msg.buttons || []).map((b) => b.id);
  if (ids.includes(3) || ids.includes(4))
    return "warning";
  if (ids.includes(6))
    return "question";
  return /error|fail|fatal/i.test(msg.title) ? "error" : "info";
}
const RECONNECT_BASE_MS = 1000;
const RECONNECT_MAX_MS = 15000;
let reconnectAttempts = 0;
let reconnectTimer = null;
let everConnected = false;
let windowRevealed = false;
function revealWindow() {
  if (windowRevealed)
    return;
  windowRevealed = true;
  if (document.body.classList.contains("booting"))
    setTimeout(() => document.body.classList.remove("booting"), 50);
}
function resetPage() {
  coveredDialogs.length = 0;
  closeDialog(true);
  closeEchoDue = false;
  closeHostMenus();
  menuBar.replaceChildren();
  currentMenuData = null;
  desktopItems = [];
  desktopItemsLoaded = false;
  desktopItemsWaitStart = performance.now();
  setWindowTitle("Zine");
  setWindowIcon(icon("app16"));
  hasEditControl.val = false;
  editControl.value = "";
  for (const prop of ["fontFamily", "fontSize", "fontWeight", "fontStyle"])
    editControl.style[prop] = "";
  editControl.style.display = "none";
  canvas.style.display = "";
  gid("controls-container")?.remove();
  gid("dialog-content").replaceChildren();
  guestClient = null;
  canvas.parentElement.style.width = "";
  canvas.parentElement.style.height = "";
}
function connect() {
  clearTimeout(reconnectTimer);
  if (ws) {
    ws.onclose = null;
    ws.close();
  }
  ws = new WebSocket(`ws://${window.location.host}/ws`);
  ws.binaryType = "arraybuffer";
  ws.onopen = () => {
    if (everConnected && reconnectAttempts > 0)
      setStatus("Reconnected.", false, 3000);
    else
      clearStatus();
    everConnected = true;
    reconnectAttempts = 0;
    closeRequested = false;
    document.body.classList.remove("ended");
    mainWindow.classList.remove("offline");
    resetPage();
    updateActiveWindow();
    const area = isMaximized && gameArea();
    if (area)
      sendWmSize(area.width, area.height, 2);
  };
  ws.onclose = () => {
    reconnectAttempts += 1;
    mainWindow.classList.add("offline");
    updateActiveWindow();
    if (closeRequested) {
      document.body.classList.add("ended");
      setStatus(`The program has ended.
It is now safe to close this page.`, false, 0, "ended");
    } else {
      const attempt = reconnectAttempts === 1 ? "" : ` (attempt ${reconnectAttempts})`;
      const hint = reconnectAttempts === 1 ? "" : `
If the program has ended, start it again on the host.`;
      setStatus((everConnected ? "Zine disconnected. Reconnecting" : "Zine did not answer. Connecting again") + attempt + "…" + hint, true, 0, "busy");
    }
    reconnectTimer = setTimeout(connect, Math.min(RECONNECT_BASE_MS * 2 ** (reconnectAttempts - 1), RECONNECT_MAX_MS));
  };
  ws.onmessage = (event) => {
    if (event.data instanceof ArrayBuffer) {
      const view = new Uint8Array(event.data);
      if (view.length >= 4 && view[0] === 65 && view[1] === 85 && view[2] === 68 && view[3] === 0) {
        handleAudioData(view.subarray(4));
      } else if (view.length >= 12 && view[0] === 70 && view[1] === 82 && view[2] === 77 && view[3] === 0) {
        const dv = new DataView(event.data);
        const x = dv.getUint16(4, true);
        const y = dv.getUint16(6, true);
        const w = dv.getUint16(8, true);
        const h = dv.getUint16(10, true);
        if (w > 0 && h > 0 && x + w <= currentRenderWidth && y + h <= currentRenderHeight && view.length === 12 + w * h * 4) {
          revealWindow();
          queueFrame(event.data, x, y, w, h);
        }
      }
      return;
    }
    try {
      const msg = JSON.parse(event.data);
      if (controlsQueuePending && (msg.type === "message_box" || DIALOG_BUILDERS.has(msg.type))) {
        queueControlsBuild(() => ws.onmessage(event));
      } else if (DIALOG_BUILDERS.has(msg.type)) {
        queueDialogMessage(msg);
      } else {
        HOST_MESSAGES[msg.type]?.(msg, event.data);
      }
    } catch (e) {
      console.error("A message from the host failed:", e);
    }
  };
}
const HOST_MESSAGES = {
  error: (msg) => {
    console.error("Zine:", msg.message);
    setStatus(msg.message, true);
  },
  set_resolution: (msg) => {
    const sizeChanged = msg.width !== currentRenderWidth || msg.height !== currentRenderHeight;
    currentRenderWidth = msg.width;
    currentRenderHeight = msg.height;
    pendingFrames.length = 0;
    canvas.width = currentRenderWidth;
    canvas.height = currentRenderHeight;
    if (sizeChanged)
      announceCanvasSize(msg.width, msg.height);
    fitCanvasNow();
    if (!canvas.style.width || canvas.style.width === "0px") {
      setSize(canvas, currentRenderWidth, currentRenderHeight);
    }
    revealWindow();
  },
  audio_format: (msg) => setupAudio(msg.sampleRate, msg.channels, msg.bitsPerSample),
  menu: (msg) => renderMenu(msg.menu),
  check_menu_item: (msg) => setMenuItemState(msg.id, "checked", !!msg.checked, 8, 8),
  enable_menu_item: (msg) => setMenuItemState(msg.id, "disabled", !msg.enabled, 1, 3),
  message_box: (msg) => {
    const typed = Array.isArray(msg.buttons) && msg.buttons.length > 0;
    const buttons = typed ? msg.buttons : [{ id: 1, label: "OK" }];
    const defaultId = msg.default ?? buttons[0].id;
    const answer = (id) => {
      if (sendMessage({ type: "message_box_select", id }, "Your answer was not sent."))
        hideDialog();
    };
    showDialog(msg.title, div(div({ class: "msgbox" }, picture(icon(messageIcon(msg)), 32), div({ id: "message-box-text", class: "msgbox-text", dir: "auto" }, (msg.text || "").replace(/\r\n?/g, `
`))), div({ class: "dlg-buttons" }, buttons.map((b) => button({
      type: "button",
      class: "win2k-button",
      ...b.id === defaultId && { "data-dialog-default": "" },
      onclick: () => answer(b.id)
    }, b.label)))), true, "message-box-text");
    if (typed)
      dialogCancel = () => answer(typeof msg.cancel === "number" ? msg.cancel : buttons[0].id);
    dialogOverlay.querySelector("[data-dialog-default]")?.focus();
  },
  custom_dialog: (msg, source) => queueControlsBuild(() => {
    const dlgW = Math.round(msg.cx * DIALOG_UNIT_X);
    const dlgH = Math.round(msg.cy * DIALOG_UNIT_Y);
    const top = gid("dialog-content").firstChild;
    if (dialogShown() && top._uncovered && top._source === source) {
      top._uncovered = false;
      return;
    }
    const container = div({ class: "guest-dialog", style: `width:${dlgW}px; height:${dlgH}px;` }, (msg.items || []).map((item) => DialogControl(item, DIALOG_UNIT_X, DIALOG_UNIT_Y, msg.items)));
    container._source = source;
    showDialog(msg.title, container);
    dialogCancel = () => sendMessage({ type: "cancel_dialog" }, "The dialog was not closed.");
    setDialogWidth(dlgW + 6);
  }),
  show_controls: (msg) => queueControlsBuild(() => {
    const ctrlContainer = getOrCreateControlsContainer();
    windowItems = [];
    ctrlContainer.replaceChildren(...(msg.items || []).map((item) => DialogControl(item, DIALOG_UNIT_X, DIALOG_UNIT_Y, msg.items)));
    indexControls(ctrlContainer);
    showClientSize(Math.round(msg.cx * DIALOG_UNIT_X), Math.round(msg.cy * DIALOG_UNIT_Y));
    if (msg.title)
      setWindowTitle(msg.title);
    revealWindow();
  }),
  add_control: (msg) => {
    delete controlRanges[msg.id];
    queueControlsBuild(() => {
      const ctrlContainer = getOrCreateControlsContainer();
      controlById(msg.id)?.remove();
      windowItems = windowItems.filter((item) => item.id !== msg.id);
      windowItems.push(msg);
      const added = DialogControl(msg, 1, 1, windowItems);
      ctrlContainer.appendChild(added);
      rememberControl(added);
      revealWindow();
    });
  },
  update_control_text: (msg) => updateControl(msg.id, (el) => {
    const displayText = stripAccel(msg.text);
    const sbPane = el.querySelector(".win2k-statusbar-pane");
    if (sbPane) {
      setGuestText(sbPane, displayText);
    } else if (el.matches("fieldset, input[type=checkbox], input[type=radio]")) {
      if (displayText)
        setGuestText(el.querySelector("legend") || el.nextElementSibling, displayText);
    } else if (el.matches("input, textarea")) {
      if (el.value !== msg.text.replace(/\r\n/g, `
`))
        el.value = msg.text;
    } else if (el.matches(".win2k-progress, .win2k-trackbar, .win2k-updown, .win2k-dtp, .win2k-calendar, .win2k-ip")) {
      const text = displayText.trim();
      const isNumber = /^-?\d+$/.test(text);
      const spinEl = el.querySelector(".win2k-updown-val");
      if (spinEl && isNumber)
        setSpinValue(spinEl, text);
      const rangeEl = el.querySelector("input[type=range]");
      if (rangeEl && isNumber)
        setTrackbarValue(rangeEl, text);
      const dtpEl = el.querySelector("input[type=date]");
      if (dtpEl && /^\d{4}-\d{2}-\d{2}$/.test(text))
        dtpEl.value = text;
      if (el._cal && /^\d{4}-\d{2}-\d{2}$/.test(text))
        el._cal.value = text;
      if (el._ip)
        el._ip.value = text;
    } else if (el.matches("select, .win2k-listbox, .win2k-listview, .win2k-treeview, .win2k-header, .win2k-tab-control, .win2k-toolbar, .win2k-rebar")) {} else if (displayText || el.tagName !== "BUTTON") {
      el.textContent = displayText;
    }
  }),
  set_control_color: (msg) => updateControl(msg.id, (el) => {
    const c = msg.color >>> 0;
    el.style.backgroundColor = `rgb(${c >> 16 & 255},${c >> 8 & 255},${c & 255})`;
  }),
  set_listbox_items: (msg) => updateControl(msg.id, (el) => fillControl(el, msg.id, msg.items ? msg.items.split(`
`) : [])),
  set_control_selection: (msg) => updateControl(msg.id, (el) => showSelection(el, msg.index)),
  set_control_limit: (msg) => updateControl(msg.id, (el) => {
    el.maxLength = msg.limit;
  }),
  set_control_checked: (msg) => updateControl(msg.id, (el) => {
    if (el.type === "checkbox" || el.type === "radio")
      el.checked = !!msg.checked;
  }),
  update_control_value: updateRange,
  update_control_range: updateRange,
  directory_listing: (msg) => window._fileDialogUpdate?.(msg.folders, msg.files, msg.path),
  close_dialog: () => closeDialogFromHost("modal"),
  close_find_dialog: () => closeDialogFromHost("find"),
  set_edit_font: (msg) => {
    editControl.style.fontFamily = "'" + msg.face + "', monospace";
    editControl.style.fontSize = msg.size + "pt";
    editControl.style.fontWeight = msg.bold ? "bold" : "normal";
    editControl.style.fontStyle = msg.italic ? "italic" : "normal";
  },
  edit_setsel: (msg) => {
    const length = editControl.value.length;
    editControl.setSelectionRange(Math.max(msg.start, 0), msg.end < 0 ? length : Math.min(msg.end, length));
    editControl.focus();
  },
  edit_replacesel: (msg) => {
    const { value, selectionStart, selectionEnd } = editControl;
    const newText = msg.text || "";
    editControl.value = value.substring(0, selectionStart) + newText + value.substring(selectionEnd);
    editControl.setSelectionRange(selectionStart + newText.length, selectionStart + newText.length);
  },
  edit_undo: () => {
    editControl.focus();
    document.execCommand("undo");
  },
  edit_scrollcaret: () => {
    const pos = editControl.selectionEnd;
    editControl.blur();
    editControl.focus();
    editControl.setSelectionRange(pos, pos);
  },
  set_statusbar_parts: (msg) => updateStatusBar((sb) => sb.replaceChildren(...Array.from({ length: msg.count }, (_, i) => div({ class: "win2k-statusbar-pane", "data-pane-idx": i })))),
  set_statusbar_text: (msg) => updateStatusBar((sb) => {
    const pane = sb.querySelector(`[data-pane-idx="${msg.part}"]`);
    setGuestText(pane || sb.querySelector(".win2k-statusbar-pane") || sb, msg.text);
  }),
  set_clipboard: (msg) => {
    if (navigator.clipboard?.writeText) {
      navigator.clipboard.writeText(msg.text).catch(() => {
        setStatus("The browser blocked clipboard access.", true);
      });
    } else {
      setStatus("This browser cannot receive clipboard text.", true);
    }
  },
  set_edit_text: (msg) => {
    if (msg.text !== undefined)
      editControl.value = msg.text;
  },
  show_context_menu: showGuestContextMenu,
  set_title: (msg) => {
    setWindowTitle(msg.title);
    if (msg.title) {
      canvasGuestTitle = msg.title;
      updateCanvasLabel();
    }
    revealWindow();
  },
  set_window_pos: (msg) => {
    mainWindow.style.width = "";
    mainWindow.style.height = "";
    showClientSize(msg.clientW || Math.max(1, msg.cx - 8), msg.clientH || Math.max(1, msg.cy - 46));
    revealWindow();
  },
  set_volume: (msg) => {
    audioVolume.val = (msg.volume || 0) / 100;
    if (volumeControl)
      volumeControl.set({ volume: audioVolume.val });
    else
      gid("volume-slider").value = msg.volume || 0;
    applyVolume();
  },
  show_edit_control: () => {
    hasEditControl.val = true;
    const inset = editControl.parentElement;
    editControl.style.display = "block";
    canvas.style.display = "none";
    if (!inset.style.width) {
      inset.style.width = "100%";
      inset.style.height = "100%";
    }
    editControl.focus();
    revealWindow();
  },
  resize_edit_control: (msg) => {
    setSize(editControl, msg.width, msg.height);
    moveTo(editControl, msg.x, msg.y);
  },
  set_icon: (msg) => {
    appIconUrl.val = "data:image/x-icon;base64," + msg.base64;
    setWindowIcon(appIconUrl.val);
    let link = document.querySelector('link[rel~="icon"]');
    if (!link) {
      link = document.createElement("link");
      link.rel = "icon";
      document.head.appendChild(link);
    }
    link.type = "image/x-icon";
    link.href = appIconUrl.val;
  },
  desktop_icons: showDesktopIcons
};
function updateRange(msg) {
  controlRanges[msg.id] ||= { value: 0, min: 0, max: 100 };
  const st = controlRanges[msg.id];
  if (msg.type === "update_control_value")
    st.value = msg.value;
  else {
    st.min = msg.min;
    st.max = msg.max;
  }
  updateControl(msg.id, (el) => {
    const fill = el.querySelector(".win2k-progress-fill");
    if (fill) {
      const empty = !(st.max > st.min);
      const value = empty ? st.min : Math.max(st.min, Math.min(st.max, st.value));
      const pct = empty ? 0 : (value - st.min) * 100 / (st.max - st.min);
      fill.style.width = pct + "%";
      el.setAttribute("aria-valuemin", String(st.min));
      el.setAttribute("aria-valuemax", String(st.max));
      el.setAttribute("aria-valuenow", String(value));
      el.setAttribute("aria-valuetext", Math.round(pct) + " percent");
    }
    const rangeEl = el.querySelector("input[type=range]");
    if (rangeEl) {
      rangeEl.min = st.min;
      rangeEl.max = st.max;
      setTrackbarValue(rangeEl, st.value);
    }
    const spinEl = el.querySelector(".win2k-updown-val");
    if (spinEl) {
      spinEl.setAttribute("aria-valuemin", String(st.min));
      spinEl.setAttribute("aria-valuemax", String(st.max));
      setSpinValue(spinEl, st.value);
    }
  });
}
let lastRightClick = { at: -1 / 0 };
function showGuestContextMenu(msg) {
  let ctxOverlay = gid("context-menu-overlay");
  if (!ctxOverlay) {
    ctxOverlay = div({
      id: "context-menu-overlay",
      onclick: (e) => {
        if (e.target === ctxOverlay)
          chooseContextItem(0);
      },
      oncontextmenu: (e) => {
        e.preventDefault();
        if (e.target === ctxOverlay)
          chooseContextItem(0);
      }
    });
    document.body.appendChild(ctxOverlay);
  }
  const menuDiv = div({ class: "popup-menu", role: "menu", "aria-label": "Context menu", onkeydown: (e) => walkMenu(e, menuDiv) }, (msg.items || []).map((item) => item.separator ? separator() : div({
    class: "popup-item" + (item.disabled ? " disabled" : "") + (item.checked ? " checked" : ""),
    role: item.checked ? "menuitemcheckbox" : "menuitem",
    tabindex: "-1",
    dir: "auto",
    ...item.disabled && { "aria-disabled": "true" },
    ...item.checked && { "aria-checked": "true" },
    onmouseenter: hoverRow,
    onclick: () => chooseContextItem(item.id)
  }, menuLabel(item.text || ""))));
  ctxOverlay.replaceChildren(menuDiv);
  const point = performance.now() - lastRightClick.at < 2000 ? lastRightClick : msg;
  const { width, height } = menuDiv.getBoundingClientRect();
  moveTo(menuDiv, Math.max(0, Math.min(point.x, window.innerWidth - width)), Math.max(0, Math.min(point.y, window.innerHeight - height)));
  focusFirstItem(menuDiv);
}
function showDesktopIcons(msg) {
  const desktop = gid("desktop-area");
  const newDesktop = desktop.cloneNode(false);
  desktop.replaceWith(newDesktop);
  desktopItems = msg.items || [];
  desktopItemsLoaded = true;
  if (startMenu.style.display === "block") {
    const hadFocus = startMenu.contains(document.activeElement);
    renderStartMenu();
    if (hadFocus)
      focusFirstItem(startMenu);
  }
  let selectedIcon = null;
  const selectIcon = (iconEl) => {
    for (const [el, on] of [
      [selectedIcon, false],
      [iconEl, true]
    ]) {
      if (!el)
        continue;
      el.classList.toggle("selected", on);
      el.setAttribute("aria-selected", on ? "true" : "false");
    }
    selectedIcon = iconEl;
  };
  if (desktopItems.length === 0) {
    newDesktop.appendChild(div({ class: "desktop-empty-hint" }, NO_PROGRAMS_TEXT));
  }
  const icons = desktopItems.map((item, index) => {
    const src = desktopIcon(item);
    const words = item.name.normalize("NFC").match(/\.?[^._-]*[_-]*/g).flatMap((word, i) => i > 0 && word ? [wbr(), word] : word);
    const iconEl = div({
      class: "win2k-icon win2k-desktop-icon",
      tabindex: index === 0 ? "0" : "-1",
      role: "button",
      "aria-label": item.name,
      "aria-selected": "false",
      style: `--win2k-icon:url("${src}")`,
      title: "Double-click to open " + item.name
    }, div({ class: "desktop-icon-pic", style: `--icon:url("${src}")` }, picture(src, 32)), div({ class: "win2k-icon-label win2k-desktop-icon-label", dir: "auto" }, words));
    iconEl.addEventListener("click", (e) => {
      e.stopPropagation();
      closeMenusOutside(e);
      if (selectedIcon === iconEl)
        launchDesktopItem(item.name);
      else
        selectIcon(iconEl);
    });
    iconEl.addEventListener("dblclick", () => launchDesktopItem(item.name));
    iconEl.addEventListener("keydown", (e) => {
      if (e.key !== "Enter" && e.key !== " ")
        return;
      e.preventDefault();
      e.stopPropagation();
      if (e.key === " " && selectedIcon !== iconEl)
        iconEl.click();
      else
        launchDesktopItem(item.name);
    });
    iconEl.addEventListener("focus", () => {
      for (const other of icons)
        other.tabIndex = other === iconEl ? 0 : -1;
    });
    return iconEl;
  });
  newDesktop.append(...icons);
  newDesktop.addEventListener("keydown", (e) => {
    const at = icons.indexOf(e.target);
    const rows = icons.filter((el) => el.offsetLeft === icons[0].offsetLeft).length;
    const step = { ArrowDown: 1, ArrowUp: -1, ArrowRight: rows, ArrowLeft: -rows }[e.key];
    const next = icons[at + step];
    if (at < 0 || !next)
      return;
    e.preventDefault();
    selectIcon(next);
    next.focus();
  });
  newDesktop.addEventListener("click", () => selectIcon(null));
}
window.addEventListener("resize", perFrame(() => {
  const area = isMaximized && gameArea();
  if (area) {
    setSize(canvas, area.width, area.height);
    setSize(canvas.parentElement, area.width, area.height);
    sendWmSize(area.width, area.height, 2);
    return;
  }
  if (!mainWindow.style.width && guestClient)
    showClientSize(guestClient.width, guestClient.height);
  else
    fitCanvasNow();
  if (mainWindow.style.left && !isMinimized) {
    const { left, top, width } = mainWindow.getBoundingClientRect();
    const pos = clampWindowPosition(left, top, width);
    moveTo(mainWindow, pos.x, pos.y);
  }
}));
function isUiInputTarget(t) {
  return t instanceof Element && !t.matches("#screen") && !t.closest(".win2k-updown, .win2k-tab-control") && (t.matches('input, textarea, select, [contenteditable="true"]') || t.closest("#dialog-overlay, #menu-bar, #start-menu, #taskbar-context-menu, #taskbar, #desktop-area, #context-menu-overlay, #controls-container") || t.matches('[role="menuitem"], [role="menuitemcheckbox"], [role="listbox"], [role="tree"], [role="tab"], [role="option"], [role="treeitem"], .win2k-desktop-icon, .win2k-titlebar-btn, button'));
}
window.addEventListener("keydown", (e) => {
  if (isUiInputTarget(e.target))
    return;
  if (hasEditControl.val && document.activeElement === editControl) {
    if (e.ctrlKey && !e.altKey)
      sendMessage({ type: "keydown", key: e.code });
    return;
  }
  if (e.altKey || e.code.startsWith("F") && !e.ctrlKey)
    e.preventDefault();
  const plain = !e.ctrlKey && !e.altKey && !e.metaKey;
  sendMessage({ type: "keydown", key: e.code }, plain && "The keystroke was not sent.", noteDisconnected);
});
window.addEventListener("keyup", (e) => {
  if (isUiInputTarget(e.target))
    return;
  if (hasEditControl.val && document.activeElement === editControl)
    return;
  if (e.altKey || e.code.startsWith("F") && !e.ctrlKey)
    e.preventDefault();
  sendMessage({ type: "keyup", key: e.code });
});
function getCanvasCoords(point) {
  const rect = canvas.getBoundingClientRect();
  const scaleX = canvas.width / rect.width;
  const scaleY = canvas.height / rect.height;
  return {
    x: Math.round((point.clientX - rect.left) * scaleX),
    y: Math.round((point.clientY - rect.top) * scaleY)
  };
}
function sendCanvasButton(type, point, button, lost) {
  if (button === 2)
    lastRightClick = { x: point.clientX, y: point.clientY, at: performance.now() };
  sendMessage({ type, ...getCanvasCoords(point), button }, lost, noteDisconnected);
}
canvas.addEventListener("mousedown", (e) => {
  canvas.focus({ preventScroll: true });
  sendCanvasButton("mousedown", e, e.button, "The click was not sent.");
  e.preventDefault();
});
canvas.addEventListener("mouseup", (e) => {
  sendCanvasButton("mouseup", e, e.button, "The click was not released.");
  e.preventDefault();
});
let pendingMove = null;
const sendPendingMove = perFrame(() => {
  const { point, button } = pendingMove;
  if (connected())
    sendCanvasButton("mousemove", point, button);
});
function queueMousemove(point, button) {
  pendingMove = { point, button };
  sendPendingMove();
}
canvas.addEventListener("mousemove", (e) => {
  if (connected())
    queueMousemove(e, e.button);
});
canvas.addEventListener("contextmenu", (e) => e.preventDefault());
canvas.addEventListener("wheel", (e) => {
  let delta = 0;
  if (e.deltaY !== 0)
    delta = e.deltaY > 0 ? -120 : 120;
  else if (e.deltaX !== 0)
    delta = e.deltaX > 0 ? 120 : -120;
  sendMessage({ type: "wheel", delta, ...getCanvasCoords(e) }, "Scrolling was not sent.", noteDisconnected);
  e.preventDefault();
});
canvas.addEventListener("touchstart", (e) => {
  if (e.touches.length > 0)
    sendCanvasButton("mousedown", e.touches[0], 0, "The touch was not sent.");
  e.preventDefault();
}, { passive: false });
canvas.addEventListener("touchmove", (e) => {
  if (e.touches.length > 0) {
    if (connected())
      queueMousemove(e.touches[0], 0);
    else
      noteDisconnected("The touch was not sent.");
  }
  e.preventDefault();
}, { passive: false });
function releaseTouch(e) {
  if (e.changedTouches.length > 0)
    sendCanvasButton("mouseup", e.changedTouches[0], 0, "The touch was not released.");
  e.preventDefault();
}
canvas.addEventListener("touchend", releaseTouch, { passive: false });
canvas.addEventListener("touchcancel", releaseTouch, { passive: false });
connect();
