#!/usr/bin/env bun
/**
 * Gate validator for CycloneDX 1.5 SBOMs produced by `zig build sbom`.
 * Usage:
 *   bun tests/scripts/check_sbom.ts <sbom.cdx.json>
 *   bun tests/scripts/check_sbom.ts --wasmer <sbom.cdx.json>
 *   bun tests/scripts/check_sbom.ts --fltk <sbom.cdx.json> <Enumerations.H>
 */

type SbomLicense = { license?: { id?: string } };
type SbomProp = { name?: string; value?: string };
type SbomHash = { content?: string };
type SbomComponent = {
  "bom-ref"?: string;
  name?: string;
  version?: string;
  licenses?: SbomLicense[];
  hashes?: SbomHash[];
  properties?: SbomProp[];
};
type SbomDep = { ref?: string; dependsOn?: string[] };
type SbomDoc = {
  bomFormat?: string;
  specVersion?: string;
  metadata?: { component?: { "bom-ref"?: string } };
  components?: SbomComponent[];
  dependencies?: SbomDep[];
};

const args = Bun.argv.slice(2);

async function checkDefault(sbomPath: string): Promise<void> {
  const doc = JSON.parse(await Bun.file(sbomPath).text()) as SbomDoc;
  const errors: string[] = [];
  const fail = (msg: string) => errors.push(msg);

  if (doc.bomFormat !== "CycloneDX" || doc.specVersion !== "1.5") {
    fail("not a CycloneDX 1.5 document");
  }

  const components = doc.components ?? [];
  const byRef = new Map<string, SbomComponent>();
  for (const comp of components) {
    const ref = comp["bom-ref"];
    if (!ref) {
      fail(`component ${JSON.stringify(comp.name)} has no bom-ref`);
      continue;
    }
    if (byRef.has(ref)) fail(`duplicate bom-ref ${ref}`);
    byRef.set(ref, comp);
    const name = comp.name ?? "?";
    if (!comp.licenses || comp.licenses.length === 0) {
      fail(`component ${name} carries no license`);
    }
    for (const lic of comp.licenses ?? []) {
      if (lic.license?.id === "NOASSERTION") {
        fail(`component ${name} license is NOASSERTION`);
      }
    }
  }

  const rootRef = doc.metadata?.component?.["bom-ref"];
  const known = new Set<string>(byRef.keys());
  if (rootRef) known.add(rootRef);
  for (const dep of doc.dependencies ?? []) {
    if (!dep.ref || !known.has(dep.ref)) {
      fail(`dependency ref ${JSON.stringify(dep.ref)} is not a component`);
    }
    for (const target of dep.dependsOn ?? []) {
      if (!known.has(target)) {
        fail(
          `dependsOn target ${JSON.stringify(target)} (from ${JSON.stringify(dep.ref)}) is not a component`,
        );
      }
    }
  }

  const componentNamed = (name: string) => components.find((c) => c.name === name);
  const propsOf = (comp: SbomComponent) =>
    new Map((comp.properties ?? []).map((p) => [p.name ?? "", p.value ?? ""]));

  const zon = await Bun.file("build.zig.zon").text();

  const toml = componentNamed("zig-toml");
  if (!toml) {
    fail("zig-toml component missing");
  } else {
    const props = propsOf(toml);
    const zigHash = props.get("zine:zigContentHash") ?? "";
    if (!zigHash || !zon.includes(zigHash)) {
      fail(`zig-toml zigContentHash ${JSON.stringify(zigHash)} is not the build.zig.zon pin`);
    }
    const m = zon.match(/sam701\/zig-toml\.git#([0-9a-f]{40})/);
    if (!m || !(toml["bom-ref"] ?? "").includes(m[1]!)) {
      fail("zig-toml bom-ref does not carry the build.zig.zon commit pin");
    }
    const licFile = props.get("zine:licenseFile") ?? "";
    if (licFile !== "share/licenses/zine/zig-toml.LICENSE") {
      fail(`zig-toml licenseFile is ${JSON.stringify(licFile)}`);
    }
  }

  const van = componentNamed("vanjs");
  if (!van) {
    fail("vanjs component missing");
  } else {
    const h = new Bun.CryptoHasher("sha256");
    h.update(await Bun.file("src/gui/van.min.js").bytes());
    const digest = h.digest("hex");
    const hashes = (van.hashes ?? []).map((x) => x.content);
    if (!hashes.includes(digest)) {
      fail("vanjs hashes do not carry the vendored bytes digest");
    }
    const props = propsOf(van);
    if (props.get("zine:licenseFile") !== "share/licenses/zine/van.LICENSE") {
      fail(`vanjs licenseFile is ${JSON.stringify(props.get("zine:licenseFile"))}`);
    }
  }

  const win2kcss = componentNamed("win2kcss");
  if (!win2kcss) {
    fail("win2kcss component missing");
  } else {
    const props = propsOf(win2kcss);
    const zigHash = props.get("zine:zigContentHash") ?? "";
    if (!zigHash || !zon.includes(zigHash)) {
      fail(`win2kcss zigContentHash ${JSON.stringify(zigHash)} is not the build.zig.zon pin`);
    }
    const licFile = props.get("zine:licenseFile") ?? "";
    if (licFile !== "share/licenses/zine/win2kcss.LICENSE") {
      fail(`win2kcss licenseFile is ${JSON.stringify(licFile)}`);
    }
  }

  const installed = new Set(
    [...new Bun.Glob("**/*").scanSync("zig-out/share/licenses")].map(
      (p) => `share/licenses/${p}`,
    ),
  );
  if (installed.size > 0) {
    for (const comp of components) {
      for (const prop of comp.properties ?? []) {
        if (prop.name === "zine:licenseFile" && (!prop.value || !installed.has(prop.value))) {
          fail(`licenseFile ${JSON.stringify(prop.value)} for ${comp.name} was not installed`);
        }
      }
    }
  } else {
    fail("no license files under zig-out/share/licenses, so licenseFile installs were not checked");
  }

  if (errors.length > 0) {
    for (const e of errors) console.error(`check_sbom: ${e}`);
    process.exit(1);
  }
  console.log(`check_sbom: ${components.length} components, pins and refs resolve`);
}

async function checkWasmer(sbomPath: string): Promise<void> {
  const doc = JSON.parse(await Bun.file(sbomPath).text()) as SbomDoc;
  const header = await Bun.file("/usr/include/wasmer.h").text();
  const define = (name: string) =>
    header.match(new RegExp(`#define ${name}\\s+([0-9]+)`))?.[1];
  const major = define("WASMER_VERSION_MAJOR");
  const minor = define("WASMER_VERSION_MINOR");
  const patch = define("WASMER_VERSION_PATCH");
  const expected = major && minor && patch ? `${major}.${minor}.${patch}` : null;
  const comp = (doc.components ?? []).find((c) => c.name === "wasmer");
  if (!comp) {
    console.error("check_sbom: -Dhost inventory has no wasmer component");
    process.exit(1);
  }
  if (!expected) {
    console.error("check_sbom: wasmer.h declares no WASMER_VERSION triple");
    process.exit(1);
  }
  if (comp.version !== expected || !(comp["bom-ref"] ?? "").includes(`@${expected}`)) {
    console.error(
      `check_sbom: wasmer version ${JSON.stringify(comp.version)} is not the header triple ${JSON.stringify(expected)}`,
    );
    process.exit(1);
  }
  if (!comp.licenses || comp.licenses.length === 0) {
    console.error("check_sbom: wasmer component carries no license");
    process.exit(1);
  }
  console.log(`check_sbom: -Dhost wasmer entry names ${expected}`);
}

async function checkFltk(sbomPath: string, headerPath: string): Promise<void> {
  const doc = JSON.parse(await Bun.file(sbomPath).text()) as SbomDoc;
  const header = await Bun.file(headerPath).text();
  const define = (name: string) =>
    header.match(new RegExp(`#define ${name}\\s+([0-9]+)`))?.[1];
  const major = define("FL_MAJOR_VERSION");
  const minor = define("FL_MINOR_VERSION");
  const patch = define("FL_PATCH_VERSION");
  const expected = major && minor && patch ? `${major}.${minor}.${patch}` : null;
  const comp = (doc.components ?? []).find((c) => c.name === "fltk");
  if (!comp) {
    console.error("check_sbom: -Dfltk inventory has no fltk component");
    process.exit(1);
  }
  if (!expected) {
    console.error("check_sbom: FLTK header declares no version triple");
    process.exit(1);
  }
  if (comp.version !== expected || !(comp["bom-ref"] ?? "").includes(`@${expected}`)) {
    console.error(
      `check_sbom: fltk version ${JSON.stringify(comp.version)} is not the header triple ${JSON.stringify(expected)}`,
    );
    process.exit(1);
  }
  console.log(`check_sbom: -Dfltk fltk entry names ${expected}`);
}

if (args[0] === "--wasmer" && args[1]) {
  await checkWasmer(args[1]);
} else if (args[0] === "--fltk" && args[1] && args[2]) {
  await checkFltk(args[1], args[2]);
} else if (args[0] && !args[0].startsWith("--")) {
  await checkDefault(args[0]);
} else {
  console.error(
    "Usage: bun tests/scripts/check_sbom.ts <sbom.cdx.json> | --wasmer <sbom> | --fltk <sbom> <header>",
  );
  process.exit(2);
}
