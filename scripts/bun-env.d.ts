declare module "node:fs" {
  export function rmSync(path: string, options?: { force?: boolean; recursive?: boolean }): void;
}
declare module "node:path" {
  export function basename(path: string): string;
  export function join(...paths: string[]): string;
}
declare const process: { argv: string[]; exit(code?: number): never };
declare const Bun: {
  Transpiler: new (options: { loader: "ts" | "js" }) => { transformSync(code: string): string };
  Glob: new (pattern: string) => { scan(cwd?: string): AsyncIterable<string> };
  file(path: string): { exists(): Promise<boolean>; text(): Promise<string> };
  write(path: string, data: string | Uint8Array): Promise<number>;
  spawnSync(
    cmd: string[],
    opts?: Record<string, unknown>,
  ): { exitCode: number; stdout: { toString(): string }; stderr: { toString(): string } };
};
