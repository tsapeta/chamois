import type { ExecFileSyncOptionsWithStringEncoding } from "node:child_process";

export declare const version: string;

/** Returns the absolute path to the native `chamois` executable. */
export declare function binPath(): string;

/** Returns the absolute path to the bundled C ABI include directory (`DispatchABI.h`), or `null` if unavailable. */
export declare function includePath(): string | null;

/** Runs the native `chamois` CLI synchronously with the given arguments and returns stdout. */
export declare function exec(
  args?: string[],
  options?: ExecFileSyncOptionsWithStringEncoding
): string;

export interface CompileOptions {
  /** Module name metadata embedded in the compiled `.chbc` file. */
  moduleName?: string;
  /** Force TypeScript parsing (auto-detected for `.ts`/`.mts`/`.cts`). */
  typescript?: boolean;
  /** Working directory for the compiler process. */
  cwd?: string;
  /** Environment variables for the compiler process. */
  env?: NodeJS.ProcessEnv;
}

/** Compiles a JavaScript or TypeScript file to `.chbc` v2 bytecode. */
export declare function compile(
  inputPath: string,
  outputPath: string,
  options?: CompileOptions
): string;
