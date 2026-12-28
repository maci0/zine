declare module "node:fs" {
  export function rmSync(path: string, options?: { force?: boolean; recursive?: boolean }): void;
}
declare module "node:path" {
  export function basename(path: string): string;
  export function join(...paths: string[]): string;
}
interface ImportMeta {
  dir: string;
}
declare const Buffer: {
  from(text: string): Uint8Array;
  concat(parts: Uint8Array[]): Uint8Array;
};
declare const process: { argv: string[]; exit(code?: number): never };
declare const Bun: {
  Transpiler: new (options: { loader: "ts" | "js" }) => { transformSync(code: string): string };
  Glob: new (pattern: string) => { scan(cwd?: string): AsyncIterable<string> };
  deflateSync(data: Uint8Array, options?: { level?: number }): Uint8Array;
  file(path: string): { size: number; exists(): Promise<boolean>; text(): Promise<string> };
  write(path: string, data: string | Uint8Array): Promise<number>;
  spawnSync(
    cmd: string[],
    opts?: Record<string, unknown>,
  ): { exitCode: number; success: boolean; stdout: Uint8Array; stderr: Uint8Array };
};
