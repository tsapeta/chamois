#!/usr/bin/env node
/**
 * Reproducible V8 Benchmark Suite v7 runner for Chamois, Ibex, V8 (--jitless), JSC (--useJIT=false),
 * Hermes, and Static Hermes.
 *
 * Fetches the exact unmodified upstream V8-v7 source files once into ~/.cache/chamois-v8-v7/
 * (pinned to ahaoboy/js-engine-benchmark@1478218bdbfb0a2a01177b850f1c05a12637d14d) and assembles
 * a single-file v8-v7-bundle.js with a thin BenchmarkSuite.RunSuites driver.
 *
 * Runs N alternating rounds across all selected engines (default: 3, scheduled on macOS P-cores
 * with `taskpolicy -a`) and reports the median run by composite geometric-mean score.
 *
 * Usage:
 *   CHAMOIS_FAST_BUILD=1 swift build -c release --product chamois
 *   node scripts/bench-v8-v7.mjs [options]
 *
 * Options:
 *   --rounds N          Number of alternating rounds (default: 3)
 *   --no-interp         Skip Chamois interpreter
 *   --no-aot            Skip Chamois AOT (`chamois build --aot`)
 *   --jit               Include opt-in ARM64 JIT tiers (Chamois --jit, and Ibex --jit when enabled)
 *   --ibex              Include expo/ibex (uses IBEX_DIR or IBEX3_BIN/IBEX3C_BIN)
 *   --ibex-dir <path>   Path to an expo/ibex checkout (implies --ibex)
 *   --build-ibex        Build Ibex release binaries in --ibex-dir via cargo before running
 *   --v8-jitless        Include Node.js (`node --jitless`)
 *   --jsc               Include JavaScriptCore (`jsc --useJIT=false`)
 *   --hermes            Include Hermes (`HERMES_BIN`) and Static Hermes (`SHERMES_BIN`) if set
 *   --all               Enable Chamois (AOT/Interp/JIT), Ibex (if configured), V8, JSC, Hermes
 *   --no-taskpolicy     Do not wrap invocations with `taskpolicy -a` on macOS
 *   --bundle-only       Fetch/assemble v8-v7-bundle.js, print its path, and exit
 *   --json <path>       Write raw per-round and median results to JSON
 *   -h, --help          Show this help
 *
 * Environment overrides:
 *   CHAMOIS_BIN         Path to release `chamois` binary
 *   V8_V7_DIR           Local directory containing upstream V8-v7 .js files (skips download)
 *   IBEX_DIR            Path to local expo/ibex checkout
 *   IBEX3_BIN           Path to non-JIT `ibex3` binary
 *   IBEX3_JIT_BIN       Path to JIT-enabled `ibex3` binary (built with `--features jit`)
 *   IBEX3C_BIN          Path to `ibex3c` compiler binary
 *   IBEX_AOT_RT_LIB     Path to `libibex_aot_rt.a`
 *   IBEX_HEAP_MB        Heap limit passed to Ibex `--max-heap-mb` (default: 512)
 *   NODE_BIN            Path to `node` binary
 *   JSC_BIN             Path to `jsc` binary
 *   HERMES_BIN          Path to `hermes` binary
 *   SHERMES_BIN         Path to `shermes` binary
 */

import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { homedir, platform } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const CACHE = join(homedir(), '.cache', 'chamois-v8-v7');
const WORK = join(CACHE, 'work');
const UPSTREAM_COMMIT = '1478218bdbfb0a2a01177b850f1c05a12637d14d';
const UPSTREAM_BASE = `https://raw.githubusercontent.com/ahaoboy/js-engine-benchmark/${UPSTREAM_COMMIT}/v8-v7`;

const V8_V7_FILES = [
  'base.js',
  'richards.js',
  'deltablue.js',
  'crypto.js',
  'raytrace.js',
  'earley-boyer.js',
  'regexp.js',
  'splay.js',
  'navier-stokes.js',
];

const SUITE_KEYS = [
  'Richards',
  'DeltaBlue',
  'Crypto',
  'RayTrace',
  'EarleyBoyer',
  'RegExp',
  'Splay',
  'NavierStokes',
];

const DRIVER_JS = `// === driver ===
var _v8_success = true;
var _v8_print = (typeof print === 'function') ? print : console.log;
function PrintResult(name, result) {
  _v8_print(name + ': ' + result);
}
function PrintError(name, error) {
  PrintResult(name, 'ERROR: ' + error);
  _v8_success = false;
}
function PrintScore(score) {
  if (_v8_success) {
    _v8_print('----');
    _v8_print('Score: ' + score);
  }
}
BenchmarkSuite.RunSuites({
  NotifyResult: PrintResult,
  NotifyError: PrintError,
  NotifyScore: PrintScore
});
`;

const executable = (cmd) => (basename(cmd) === cmd ? cmd : resolve(cmd));

function hasCmd(cmd) {
  if (!cmd) return false;
  if (cmd.includes('/')) return existsSync(cmd);
  return spawnSync('which', [cmd], { stdio: 'ignore' }).status === 0;
}

function findChamoisBin() {
  if (process.env.CHAMOIS_BIN) return executable(process.env.CHAMOIS_BIN);
  const candidates = [
    join(ROOT, '.build/out/Products/Release/chamois'),
    join(ROOT, '.build/release/chamois'),
  ];
  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  const probe = spawnSync('swift', ['build', '-c', 'release', '--show-bin-path'], {
    cwd: ROOT,
    env: { ...process.env, CHAMOIS_FAST_BUILD: process.env.CHAMOIS_FAST_BUILD ?? '1' },
    encoding: 'utf8',
  });
  if (probe.status === 0) {
    const p = join(probe.stdout.trim(), 'chamois');
    if (existsSync(p)) return p;
  }
  return candidates[0];
}

function usage() {
  console.log(`Usage: node scripts/bench-v8-v7.mjs [options]

Options:
  --rounds N          Alternating rounds to run (default: 3)
  --no-interp         Skip Chamois interpreter
  --no-aot            Skip Chamois AOT (chamois build --aot)
  --jit               Include opt-in ARM64 JIT tiers (Chamois --jit, Ibex --jit)
  --ibex              Include expo/ibex (uses IBEX_DIR or IBEX3*_BIN env vars)
  --ibex-dir <path>   Path to an expo/ibex checkout (implies --ibex)
  --build-ibex        Build Ibex release binaries in --ibex-dir via cargo first
  --v8-jitless        Include Node.js (node --jitless)
  --jsc               Include JavaScriptCore (jsc --useJIT=false)
  --hermes            Include Hermes (HERMES_BIN) and Static Hermes (SHERMES_BIN)
  --all               Enable Chamois, Ibex (if configured), V8, JSC, Hermes, and JIT
  --no-taskpolicy     Do not use taskpolicy -a on macOS
  --bundle-only       Fetch and assemble v8-v7-bundle.js, print its path, and exit
  --json <path>       Write per-round and median results to JSON
  -h, --help          Show this help`);
}

const args = process.argv.slice(2);
let rounds = 3;
let runInterp = true;
let runAot = true;
let runJit = false;
let runIbex = false;
let ibexDir = process.env.IBEX_DIR ? resolve(process.env.IBEX_DIR) : null;
let buildIbex = false;
let runV8Jitless = false;
let runJsc = false;
let runHermes = false;
let useTaskpolicy = platform() === 'darwin' && hasCmd('taskpolicy');
let bundleOnly = false;
let jsonOut = null;

for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '--rounds') rounds = Number(args[++i] || 3);
  else if (a === '--no-interp') runInterp = false;
  else if (a === '--no-aot') runAot = false;
  else if (a === '--jit') runJit = true;
  else if (a === '--ibex') runIbex = true;
  else if (a === '--ibex-dir') { runIbex = true; ibexDir = resolve(args[++i] || ''); }
  else if (a === '--build-ibex') { runIbex = true; buildIbex = true; }
  else if (a === '--v8-jitless') runV8Jitless = true;
  else if (a === '--jsc') runJsc = true;
  else if (a === '--hermes') runHermes = true;
  else if (a === '--all') {
    runInterp = true;
    runAot = true;
    runJit = true;
    runIbex = Boolean(ibexDir || process.env.IBEX3_BIN || process.env.IBEX3C_BIN);
    runV8Jitless = true;
    runJsc = true;
    runHermes = Boolean(process.env.HERMES_BIN || process.env.SHERMES_BIN);
  } else if (a === '--no-taskpolicy') useTaskpolicy = false;
  else if (a === '--bundle-only') bundleOnly = true;
  else if (a === '--json') jsonOut = resolve(args[++i] || 'v8-v7-results.json');
  else if (a === '-h' || a === '--help') { usage(); process.exit(0); }
  else {
    console.error(`Unknown option: ${a}`);
    usage();
    process.exit(1);
  }
}

if (!Number.isSafeInteger(rounds) || rounds < 1) {
  console.error('--rounds must be a positive integer');
  process.exit(1);
}

mkdirSync(WORK, { recursive: true });

// 1. Fetch upstream V8-v7 sources if needed and assemble v8-v7-bundle.js.
const v8SrcDir = process.env.V8_V7_DIR ? resolve(process.env.V8_V7_DIR) : join(CACHE, 'v8-v7');
mkdirSync(v8SrcDir, { recursive: true });
const missingV8 = V8_V7_FILES.filter((f) => !existsSync(join(v8SrcDir, f)));
if (missingV8.length > 0) {
  if (process.env.V8_V7_DIR) {
    console.error(`Missing V8-v7 files in V8_V7_DIR (${v8SrcDir}): ${missingV8.join(', ')}`);
    process.exit(1);
  }
  console.error(`Fetching unmodified V8-v7 sources (${UPSTREAM_COMMIT.slice(0, 8)}) into ${v8SrcDir}...`);
  for (const f of missingV8) {
    execFileSync('curl', ['-fsSL', `${UPSTREAM_BASE}/${f}`, '-o', join(v8SrcDir, f)], { stdio: ['ignore', 'ignore', 'inherit'] });
  }
}

const bundlePath = join(WORK, 'v8-v7-bundle.js');
{
  const parts = [];
  for (const f of V8_V7_FILES) {
    parts.push(`// === ${f} ===\n${readFileSync(join(v8SrcDir, f), 'utf8')};\n`);
  }
  parts.push(DRIVER_JS);
  writeFileSync(bundlePath, parts.join(''), 'utf8');
}

if (bundleOnly) {
  console.log(bundlePath);
  process.exit(0);
}

function wrapCmd(cmd, cmdArgs) {
  if (useTaskpolicy) return ['taskpolicy', ['-a', cmd, ...cmdArgs]];
  return [cmd, cmdArgs];
}

function runChecked(cmd, cmdArgs, opts = {}) {
  const res = spawnSync(cmd, cmdArgs, { stdio: 'inherit', ...opts });
  if (res.status !== 0) {
    console.error(`Command failed (exit ${res.status}): ${cmd} ${cmdArgs.join(' ')}`);
    process.exit(res.status || 1);
  }
}

// 2. Build/prepare selected engine targets.
const targets = [];

const CHAMOIS = findChamoisBin();
if (runInterp || runAot || runJit) {
  if (!existsSync(CHAMOIS)) {
    console.error(`Missing Chamois release binary at ${CHAMOIS}.`);
    console.error('Build it first: CHAMOIS_FAST_BUILD=1 swift build -c release --product chamois');
    process.exit(1);
  }
}

if (runAot) {
  const chAotBin = join(WORK, 'chamois-v8-v7-aot');
  console.log(`Building Chamois AOT standalone binary -> ${chAotBin}`);
  runChecked(CHAMOIS, ['build', '--aot', bundlePath, '-o', chAotBin]);
  targets.push({ name: 'Chamois (AOT, JIT off)', cmd: chAotBin, args: [] });
}

if (runInterp) {
  targets.push({ name: 'Chamois (Interpreter, JIT off)', cmd: CHAMOIS, args: [bundlePath] });
}

if (runJit) {
  targets.push({ name: 'Chamois (Opt-In JIT)', cmd: CHAMOIS, args: ['--jit', bundlePath] });
}

if (runIbex) {
  const heapMb = String(process.env.IBEX_HEAP_MB || '512');
  const ibexFlags = ['--no-lockdown', '--max-heap-mb', heapMb];
  let ibex3c = process.env.IBEX3C_BIN ? executable(process.env.IBEX3C_BIN) : null;
  let ibex3NoJit = process.env.IBEX3_BIN ? executable(process.env.IBEX3_BIN) : null;
  let ibex3Jit = process.env.IBEX3_JIT_BIN ? executable(process.env.IBEX3_JIT_BIN) : null;
  let ibexAotRt = process.env.IBEX_AOT_RT_LIB ? resolve(process.env.IBEX_AOT_RT_LIB) : null;

  if (ibexDir) {
    if (!existsSync(ibexDir)) {
      console.error(`Ibex directory does not exist: ${ibexDir}`);
      process.exit(1);
    }
    const cargoEnv = { ...process.env, PATH: `${join(homedir(), '.cargo/bin')}:${process.env.PATH || ''}` };
    if (buildIbex) {
      console.log(`Building Ibex release binaries in ${ibexDir}...`);
      runChecked('cargo', ['build', '--locked', '--release', '-p', 'ibex-compiler-cli', '-p', 'ibex-aot-rt'], { cwd: ibexDir, env: cargoEnv });
      if (runJit) {
        runChecked('cargo', ['build', '--locked', '--release', '-p', 'ibex-cli', '--features', 'jit'], { cwd: ibexDir, env: cargoEnv });
        ibex3Jit = join(WORK, 'ibex3-jit');
        copyFileSync(join(ibexDir, 'target/release/ibex3'), ibex3Jit);
      }
      runChecked('cargo', ['build', '--locked', '--release', '-p', 'ibex-cli'], { cwd: ibexDir, env: cargoEnv });
      ibex3NoJit = join(WORK, 'ibex3-nojit');
      copyFileSync(join(ibexDir, 'target/release/ibex3'), ibex3NoJit);
    }
    ibex3c = ibex3c || join(ibexDir, 'target/release/ibex3c');
    ibex3NoJit = ibex3NoJit || join(ibexDir, 'target/release/ibex3');
    ibexAotRt = ibexAotRt || join(ibexDir, 'target/release/libibex_aot_rt.a');
    if (runJit && !ibex3Jit && existsSync(join(ibexDir, 'target/release/ibex3'))) {
      ibex3Jit = join(ibexDir, 'target/release/ibex3');
    }
  }

  if (!ibex3c || !existsSync(ibex3c)) {
    console.error('Missing ibex3c binary. Pass --ibex-dir <path> --build-ibex or set IBEX3C_BIN.');
    process.exit(1);
  }

  let ibexCommit = '';
  if (ibexDir && existsSync(join(ibexDir, '.git'))) {
    const rev = spawnSync('git', ['-C', ibexDir, 'rev-parse', '--short=8', 'HEAD'], { encoding: 'utf8' });
    if (rev.status === 0) ibexCommit = ` (${rev.stdout.trim()})`;
  }

  const ibexIbc = join(WORK, 'ibex-v8-v7.ibc');
  console.log(`Compiling V8-v7 bytecode for Ibex -> ${ibexIbc}`);
  runChecked(ibex3c, ['--script', bundlePath, '-o', ibexIbc]);

  if (ibexAotRt && existsSync(ibexAotRt)) {
    const ibexAotBin = join(WORK, 'ibex-v8-v7-aot');
    console.log(`Compiling V8-v7 AOT binary for Ibex -> ${ibexAotBin}`);
    // V8-v7 changes built-in prototypes, so Ibex must run it with --no-lockdown. Its AOT compiler needs the same
    // information, because without --aot-no-lockdown it makes code for a locked realm, which is slower here.
    runChecked(ibex3c, ['--script', '--aot', '--aot-no-lockdown', bundlePath, '-o', ibexAotBin], {
      env: { ...process.env, IBEX_AOT_RT_LIB: ibexAotRt },
    });
    targets.push({ name: `Ibex (AOT, JIT off)${ibexCommit}`, cmd: ibexAotBin, args: ibexFlags });
  } else {
    console.warn('Skipping Ibex AOT: libibex_aot_rt.a not found (pass --build-ibex or set IBEX_AOT_RT_LIB).');
  }

  if (ibex3NoJit && existsSync(ibex3NoJit)) {
    targets.push({ name: `Ibex (Interpreter, JIT off)${ibexCommit}`, cmd: ibex3NoJit, args: [...ibexFlags, ibexIbc] });
  } else {
    console.warn('Skipping Ibex Interpreter: ibex3 binary not found.');
  }

  if (runJit && ibex3Jit && existsSync(ibex3Jit)) {
    const probe = spawnSync(ibex3Jit, ['--help'], { encoding: 'utf8' });
    if ((probe.stdout + probe.stderr).includes('--jit')) {
      targets.push({ name: `Ibex (Opt-In JIT)${ibexCommit}`, cmd: ibex3Jit, args: ['--jit', ...ibexFlags, ibexIbc] });
    } else {
      console.warn('Skipping Ibex JIT: ibex3 was not built with --features jit (pass --build-ibex --jit or set IBEX3_JIT_BIN).');
    }
  }
}

if (runV8Jitless) {
  const nodeBin = executable(process.env.NODE_BIN || (process.versions.bun ? 'node' : process.execPath));
  if (!hasCmd(nodeBin)) {
    console.error(`Missing node binary: ${nodeBin}`);
    process.exit(1);
  }
  targets.push({ name: 'V8 (Node.js --jitless)', cmd: nodeBin, args: ['--jitless', bundlePath] });
}

if (runJsc) {
  const defaultJsc = '/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc';
  const jscBin = process.env.JSC_BIN ? executable(process.env.JSC_BIN) : (existsSync(defaultJsc) ? defaultJsc : null);
  if (!jscBin || !existsSync(jscBin)) {
    console.error('Missing jsc binary (set JSC_BIN).');
    process.exit(1);
  }
  targets.push({ name: 'JSC (--useJIT=false)', cmd: jscBin, args: ['--useJIT=false', bundlePath] });
}

if (runHermes) {
  const hermesBin = process.env.HERMES_BIN ? executable(process.env.HERMES_BIN) : (hasCmd('hermes') ? 'hermes' : null);
  const shermesBin = process.env.SHERMES_BIN ? executable(process.env.SHERMES_BIN) : (hasCmd('shermes') ? 'shermes' : null);
  if (shermesBin && hasCmd(shermesBin)) {
    const shBin = join(WORK, 'shermes-v8-v7-aot');
    console.log(`Compiling V8-v7 with Static Hermes -> ${shBin}`);
    runChecked(shermesBin, ['-O', '-o', shBin, bundlePath]);
    targets.push({ name: 'Static Hermes (AOT, -O)', cmd: shBin, args: [] });
  }
  if (hermesBin && hasCmd(hermesBin)) {
    targets.push({ name: 'Hermes (Interpreter)', cmd: hermesBin, args: ['-O', bundlePath] });
  }
}

if (targets.length === 0) {
  console.error('No benchmark targets selected.');
  process.exit(1);
}

// 3. Run N alternating rounds and parse all 8 suite scores + composite geometric mean.
const results = new Map(targets.map((t) => [t.name, []]));

for (let r = 1; r <= rounds; r++) {
  console.log(`\n=== Round ${r}/${rounds} ===`);
  for (const t of targets) {
    const [cmd, cmdArgs] = wrapCmd(t.cmd, t.args);
    const res = spawnSync(cmd, cmdArgs, { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    if (res.status !== 0) {
      console.error(`  ${t.name}: FAILED (exit ${res.status}) ${(res.stderr || res.stdout || '').trim().slice(0, 200)}`);
      continue;
    }
    const vals = {};
    for (const line of (res.stdout || '').split(/\r?\n/)) {
      const trimmed = line.trim();
      for (const k of SUITE_KEYS) {
        const m = trimmed.match(new RegExp(`^${k}:\\s*(\\d+)`));
        if (m) vals[k] = Number(m[1]);
      }
    }
    if (SUITE_KEYS.some((k) => !Number.isFinite(vals[k]))) {
      console.error(`  ${t.name}: INCOMPLETE output`);
      continue;
    }
    const prod = SUITE_KEYS.reduce((acc, k) => acc * vals[k], 1);
    const score = Math.round(Math.pow(prod, 1 / SUITE_KEYS.length));
    vals.Score = score;
    results.get(t.name).push(vals);
    const brief = SUITE_KEYS.map((k) => `${k.slice(0, 3)}=${vals[k]}`).join(' ');
    console.log(`  ${t.name.padEnd(36)} Score=${String(score).padStart(6)} | ${brief}`);
  }
}

// 4. Print median summary table (median run selected by composite Score).
const fmt = (n) => n.toLocaleString('en-US');
const summary = [];

console.log(`\n### Median of ${rounds} alternating runs (higher is faster)\n`);
console.log(`| Engine | Score | ${SUITE_KEYS.join(' | ')} |`);
console.log(`| :--- | ---: | ${SUITE_KEYS.map(() => '---:').join(' | ')} |`);

for (const t of targets) {
  const runs = results.get(t.name);
  if (!runs || runs.length === 0) continue;
  const sorted = [...runs].sort((a, b) => a.Score - b.Score);
  const med = sorted[Math.floor(sorted.length / 2)];
  summary.push({ name: t.name, median: med, runs });
  console.log(`| ${t.name} | **${fmt(med.Score)}** | ${SUITE_KEYS.map((k) => fmt(med[k])).join(' | ')} |`);
}

if (jsonOut) {
  writeFileSync(jsonOut, JSON.stringify({ rounds, bundle: bundlePath, summary }, null, 2) + '\n', 'utf8');
  console.log(`\nWrote JSON results to ${jsonOut}`);
}
