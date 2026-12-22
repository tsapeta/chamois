#!/usr/bin/env node
/**
 * Real-world application benchmark suite for Chamois (vs Ibex, Hermes, V8 --jitless, JSC --useJIT=false, Node).
 *
 * Uses the 13 real-world workloads from expo/ibex (bench/real-apps.mjs + bench/apps/*),
 * cached out-of-git under ~/.cache/chamois-real-apps (mirroring scripts/fetch-test262.sh):
 *   1. server-position-feed       - Position feed aggregation loop
 *   2. server-access-log          - Server access log parser and digest
 *   3. exact3-shop-page           - Shop page hydration, currency formatting, and digest
 *   4. react-tsx-native           - Multi-file TSX app + VDOM diff/reconciler + SSR
 *   5. react-dom-ssr              - React 19 + react-dom/server renderToString/renderToStaticMarkup
 *   6. edge-api-hono              - Hono router + middleware + auth + JSON API worker
 *   7. graphql-engine             - graphql-js buildSchema/parse/validate/executeSync
 *   8. search-etl-minisearch      - MiniSearch full-text index + fuzzy search + JSON ETL
 *   9. css-linter-postcss         - PostCSS AST parse + 6 lint/autofix passes + stringify
 *  10. prettier-format-js         - Prettier JS formatting (Babel parser + doc printer)
 *  11. async-sse-pipeline         - Chained async generators + for-await-of + middleware
 *  12. protocols-msgpack-xml-csv  - MessagePack, XML, and CSV codecs
 *  13. spatial-delaunay-rbush     - Delaunator/d3-delaunay triangulation + RBush spatial index
 *
 * Usage:
 *   CHAMOIS_FAST_BUILD=1 swift build -c release --product chamois
 *   node scripts/bench-real-apps.mjs [--samples 3] [--only a,b] [--aot] [--pgo]
 *       [--ibex] [--hermes] [--v8-jitless] [--jsc] [--node] [--all] [--json out.json]
 *
 * Environment overrides:
 *   CHAMOIS_BIN, IBEX3_BIN, IBEX3C_BIN, HERMES_BIN, JSC_BIN, NODE_BIN, BUN_BIN, IBEX_BENCH_DIR
 */

import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const executable = (cmd) => (basename(cmd) === cmd ? cmd : resolve(cmd));

const CHAMOIS = executable(process.env.CHAMOIS_BIN || join(ROOT, '.build/release/chamois'));
const NODE = executable(process.env.NODE_BIN || (process.versions.bun ? 'node' : process.execPath));
const BUN = executable(process.env.BUN_BIN || (existsSync(join(homedir(), '.bun/bin/bun')) ? join(homedir(), '.bun/bin/bun') : 'bun'));
const IBEX3 = process.env.IBEX3_BIN ? executable(process.env.IBEX3_BIN) : null;
const IBEX3C = process.env.IBEX3C_BIN ? executable(process.env.IBEX3C_BIN) : null;
const HERMES = process.env.HERMES_BIN ? executable(process.env.HERMES_BIN) : null;
const JSC = process.env.JSC_BIN
  ? executable(process.env.JSC_BIN)
  : (existsSync('/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc')
      ? '/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc'
      : null);

const CACHE = join(homedir(), '.cache', 'chamois-real-apps');
const WORK = join(CACHE, 'work');
const IBEX_BENCH_CACHE = process.env.IBEX_BENCH_DIR
  ? resolve(process.env.IBEX_BENCH_DIR)
  : join(CACHE, 'ibex-bench');

const args = process.argv.slice(2);
let samples = 3;
let only = null;
let runAot = false;
let runPgo = false;
let runIbex = false;
let runHermes = false;
let runV8Jitless = true;
let runJsc = false;
let runNode = true;
let jsonOut = null;

for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '--samples') samples = Number(args[++i] || 3);
  else if (a === '--only') only = new Set(String(args[++i] || '').split(',').filter(Boolean));
  else if (a === '--aot') runAot = true;
  else if (a === '--pgo') { runAot = true; runPgo = true; }
  else if (a === '--ibex') runIbex = true;
  else if (a === '--hermes') runHermes = true;
  else if (a === '--v8-jitless') runV8Jitless = true;
  else if (a === '--no-v8-jitless') runV8Jitless = false;
  else if (a === '--jsc') runJsc = true;
  else if (a === '--node') runNode = true;
  else if (a === '--no-node') runNode = false;
  else if (a === '--all') {
    runAot = true;
    runIbex = true;
    runHermes = true;
    runV8Jitless = true;
    runJsc = true;
    runNode = true;
  } else if (a === '--json') jsonOut = args[++i];
  else if (a === '--help' || a === '-h') {
    console.log(
      'Usage: node scripts/bench-real-apps.mjs [--samples N] [--only a,b] [--aot] [--pgo] [--ibex] [--hermes] [--v8-jitless] [--jsc] [--node] [--all] [--json out.json]'
    );
    process.exit(0);
  }
}

if (!Number.isSafeInteger(samples) || samples < 1) {
  console.error('--samples must be a positive integer');
  process.exit(1);
}

function hasCmd(cmd) {
  if (!cmd) return false;
  if (cmd.includes('/')) return existsSync(cmd);
  return spawnSync('which', [cmd], { stdio: 'ignore' }).status === 0;
}

if (!existsSync(CHAMOIS)) {
  console.error(`Missing Chamois release binary at ${CHAMOIS}. Run: CHAMOIS_FAST_BUILD=1 swift build -c release --product chamois`);
  process.exit(1);
}
if (!hasCmd(BUN)) {
  console.error('bun is required to bundle npm packages consistently across engines.');
  process.exit(1);
}

mkdirSync(WORK, { recursive: true });

// Fetch upstream expo/ibex bench/real-apps.mjs + bench/apps/* once into ~/.cache/chamois-real-apps/ibex-bench.
const UPSTREAM_FILES = [
  'real-apps.mjs',
  'apps/exact3-shop-page.js',
  'apps/mini-react-runtime.tsx',
  'apps/server-access-log.js',
  'apps/server-position-feed.js',
  'apps/sloppy-react-dashboard.tsx',
];
const needUpstream = UPSTREAM_FILES.some((f) => !existsSync(join(IBEX_BENCH_CACHE, f)));
if (needUpstream) {
  console.log(`Fetching expo/ibex real-world app definitions into ${IBEX_BENCH_CACHE}...`);
  mkdirSync(join(IBEX_BENCH_CACHE, 'apps'), { recursive: true });
  const baseUrl = 'https://raw.githubusercontent.com/expo/ibex/main/bench';
  for (const rel of UPSTREAM_FILES) {
    const dst = join(IBEX_BENCH_CACHE, rel);
    if (existsSync(dst)) continue;
    execFileSync('curl', ['-fsSL', `${baseUrl}/${rel}`, '-o', dst], { stdio: 'inherit' });
  }
}

writeFileSync(
  join(WORK, 'mc-shim.mjs'),
  `globalThis.MessageChannel = class MessageChannel {
  constructor() {
    this.port1 = { onmessage: null };
    this.port2 = { postMessage: (msg) => { queueMicrotask(() => { if (this.port1.onmessage) this.port1.onmessage({ data: msg }); }); } };
  }
};
if (typeof globalThis.TextEncoder === 'undefined') {
  globalThis.TextEncoder = class TextEncoder {
    encode(str = '') {
      const out = [];
      for (let i = 0; i < str.length; i++) {
        let c = str.charCodeAt(i);
        if (c < 0x80) { out.push(c); }
        else if (c < 0x800) { out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f)); }
        else if (c >= 0xd800 && c <= 0xdbff && i + 1 < str.length) {
          const c2 = str.charCodeAt(++i);
          const cp = 0x10000 + (((c & 0x3ff) << 10) | (c2 & 0x3ff));
          out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
        } else {
          out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
        }
      }
      return new Uint8Array(out);
    }
    encodeInto(src, dst) {
      const b = this.encode(src);
      const n = Math.min(b.length, dst.length);
      dst.set(b.subarray(0, n));
      return { read: src.length, written: n };
    }
  };
}
if (typeof globalThis.TextDecoder === 'undefined') {
  globalThis.TextDecoder = class TextDecoder {
    decode(u8) {
      if (!u8 || u8.length === 0) return '';
      let s = '';
      for (let i = 0; i < u8.length; i++) {
        const b = u8[i];
        if (b < 0x80) s += String.fromCharCode(b);
        else if ((b & 0xe0) === 0xc0) s += String.fromCharCode(((b & 0x1f) << 6) | (u8[++i] & 0x3f));
        else if ((b & 0xf0) === 0xe0) s += String.fromCharCode(((b & 0x0f) << 12) | ((u8[++i] & 0x3f) << 6) | (u8[++i] & 0x3f));
        else {
          const cp = (((b & 0x07) << 18) | ((u8[++i] & 0x3f) << 12) | ((u8[++i] & 0x3f) << 6) | (u8[++i] & 0x3f)) - 0x10000;
          s += String.fromCharCode(0xd800 | (cp >> 10), 0xdc00 | (cp & 0x3ff));
        }
      }
      return s;
    }
  };
}
`
);

const pkgJsonPath = join(CACHE, 'package.json');
if (!existsSync(pkgJsonPath)) {
  writeFileSync(pkgJsonPath, JSON.stringify({ name: 'chamois-real-apps', private: true, type: 'module' }, null, 2));
}
const REQUIRED_PKGS = [
  'react', 'react-dom', 'graphql', 'minisearch', 'postcss', 'hono',
  'prettier', '@msgpack/msgpack', 'fast-xml-parser', 'papaparse', 'd3-delaunay', 'rbush',
];
const missing = REQUIRED_PKGS.filter((p) => !existsSync(join(CACHE, 'node_modules', p)));
if (missing.length > 0) {
  console.log(`Installing ${missing.length} npm packages into ${CACHE}...`);
  execFileSync('npm', ['install', '--no-audit', '--no-fund', ...missing], { cwd: CACHE, stdio: 'inherit' });
}

const realAppsSrc = readFileSync(join(IBEX_BENCH_CACHE, 'real-apps.mjs'), 'utf8');
const appsStart = realAppsSrc.indexOf('const APPS = [');
const appsEnd = realAppsSrc.indexOf('\nfunction median(', appsStart);
const appsCode = realAppsSrc.slice(appsStart, appsEnd).replaceAll("join(ROOT, 'bench/apps/", "join(ROOT, 'apps/");
const APPS = new Function('ROOT', 'join', `${appsCode}\nreturn APPS;`)(IBEX_BENCH_CACHE, join);

// Add the 3 standalone apps from bench/apps/*.js (fixed iteration counts for clean ms resolution).
for (const [name, file, iters] of [
  ['exact3-shop-page', 'exact3-shop-page.js', 40],
  ['server-access-log', 'server-access-log.js', 20],
  ['server-position-feed', 'server-position-feed.js', 40],
]) {
  const src = readFileSync(join(IBEX_BENCH_CACHE, 'apps', file), 'utf8');
  APPS.unshift({
    name,
    code: `${src}
const t0 = Date.now();
let last = 0;
for (let __i = 0; __i < ${iters}; __i++) last = benchMain();
const ms = Date.now() - t0;
console.log(JSON.stringify({ name: '${name}', ms, check: String(last) }));
`,
  });
}

const JSC_SHIM = `if (typeof console === 'undefined') { globalThis.console = { log: (...a) => print(a.join(' ')), error: (...a) => print(a.join(' ')) }; }\n`;

function makeScriptCompatible(code) {
  let s = code;
  if (s.includes("const { Hono } = await import('hono');")) {
    s = s.replace("const { Hono } = await import('hono');", "import { Hono } from 'hono';");
  }
  s = s.replace(
    /const t0 = Date\.now\(\);\nconst check = await benchRun\(\);\nconst ms = Date\.now\(\) - t0;\nconsole\.log\(JSON\.stringify\(\{ name: '([^']+)', ms, check \}\)\);/,
    `const t0 = Date.now();\nbenchRun().then((check) => {\n  const ms = Date.now() - t0;\n  console.log(JSON.stringify({ name: '$1', ms, check }));\n});`
  );
  return s;
}

function median(arr) {
  const s = [...arr].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)];
}

function parseJsonLine(out) {
  const lines = out.trim().split('\n');
  for (let i = lines.length - 1; i >= 0; i--) {
    const l = lines[i].trim();
    if (l.startsWith('{') && l.endsWith('}')) {
      try { return JSON.parse(l); } catch {}
    }
  }
  return null;
}

function runTimed(cmd, cmdArgs, cwd, timeout = 60000) {
  const t0 = performance.now();
  const r = spawnSync(cmd, cmdArgs, { cwd, encoding: 'utf8', timeout });
  const wallMs = performance.now() - t0;
  if (r.status !== 0) {
    return { ok: false, error: (r.stderr || r.stdout || r.error?.message || `exit ${r.status}`).trim().slice(0, 200), wallMs };
  }
  const parsed = parseJsonLine(r.stdout);
  if (!parsed) return { ok: false, error: `no JSON: ${(r.stdout + r.stderr).slice(0, 160)}`, wallMs };
  return { ok: true, ms: parsed.ms, check: parsed.check, wallMs };
}

function buildChamoisAot(bundlePath, outBin, usePgo) {
  if (usePgo) {
    const profPath = `${outBin}.cpuprofile`;
    const profRes = spawnSync(CHAMOIS, ['--profile', '--profile-out', profPath, bundlePath], {
      cwd: CACHE, encoding: 'utf8', timeout: 60000,
    });
    if (profRes.status !== 0 || !existsSync(profPath)) {
      return { ok: false, error: (profRes.stderr || profRes.stdout || 'profile failed').trim().slice(0, 120) };
    }
    const buildRes = spawnSync(CHAMOIS, ['build', '--aot', '--pgo', profPath, bundlePath, '-o', outBin], {
      cwd: CACHE, encoding: 'utf8', timeout: 180000,
    });
    try { rmSync(profPath, { force: true }); } catch {}
    if (buildRes.status !== 0) {
      return { ok: false, error: (buildRes.stderr || buildRes.stdout || 'pgo aot build failed').trim().slice(0, 120) };
    }
    return { ok: true };
  }
  const buildRes = spawnSync(CHAMOIS, ['build', '--aot', bundlePath, '-o', outBin], {
    cwd: CACHE, encoding: 'utf8', timeout: 180000,
  });
  if (buildRes.status !== 0) {
    return { ok: false, error: (buildRes.stderr || buildRes.stdout || 'aot build failed').trim().slice(0, 120) };
  }
  return { ok: true };
}

const useIbex = runIbex && IBEX3 && IBEX3C && existsSync(IBEX3) && existsSync(IBEX3C);
const useHermes = runHermes && HERMES && existsSync(HERMES);
const useJsc = runJsc && JSC && existsSync(JSC);
// Large bundles use PGO selective AOT automatically so Clang finishes in seconds.
const LARGE_PGO_APPS = new Set(['prettier-format-js', 'css-linter-postcss', 'graphql-engine', 'react-dom-ssr']);

const selectedApps = only ? APPS.filter((a) => only.has(a.name)) : APPS;
const results = [];

const cols = [
  ['chamoisInterp', 'Chamois Int'],
  ...(runAot ? [['chamoisAot', 'Chamois AOT']] : []),
  ...(useIbex ? [['ibexInterp', 'Ibex Int'], ['ibexAot', 'Ibex AOT']] : []),
  ...(useHermes ? [['hermes', 'Hermes']] : []),
  ...(runV8Jitless ? [['v8Jitless', 'V8 jitless']] : []),
  ...(useJsc ? [['jscJitless', 'JSC jitless']] : []),
  ...(runNode ? [['nodeJit', 'Node JIT']] : []),
];

for (const app of selectedApps) {
  const bundleEsm = join(WORK, `${app.name}.bundle.mjs`);
  const bundleIife = join(WORK, `${app.name}.bundle.js`);
  const chamoisAotBin = join(WORK, `${app.name}.chamois-aot`);
  const ibexBc = join(WORK, `${app.name}.ibex.ibc`);
  const ibexAotBin = join(WORK, `${app.name}.ibex-aot`);

  if (app.nativeTsxPath) {
    execFileSync(BUN, ['build', app.nativeTsxPath, '--target=browser', '--format=esm', '--jsx-runtime=classic', '--outfile', bundleEsm], { cwd: IBEX_BENCH_CACHE, stdio: 'pipe' });
    execFileSync(BUN, ['build', app.nativeTsxPath, '--target=browser', '--format=iife', '--jsx-runtime=classic', '--outfile', bundleIife], { cwd: IBEX_BENCH_CACHE, stdio: 'pipe' });
  } else {
    const entryEsm = join(WORK, `${app.name}.entry.mjs`);
    writeFileSync(entryEsm, app.code);
    execFileSync(BUN, ['build', entryEsm, '--target=browser', '--format=esm', '--jsx-runtime=classic', '--define', 'process.env.NODE_ENV="production"', '--outfile', bundleEsm], { cwd: CACHE, stdio: 'pipe' });

    const entryIife = join(WORK, `${app.name}.script.mjs`);
    writeFileSync(entryIife, makeScriptCompatible(app.code));
    execFileSync(BUN, ['build', entryIife, '--target=browser', '--format=iife', '--jsx-runtime=classic', '--define', 'process.env.NODE_ENV="production"', '--outfile', bundleIife], { cwd: CACHE, stdio: 'pipe' });
  }
  writeFileSync(bundleIife, JSC_SHIM + readFileSync(bundleIife, 'utf8'));

  const oracle = runTimed(NODE, [bundleEsm], CACHE);
  if (!oracle.ok) {
    console.error(`[ORACLE-FAIL] ${app.name}: ${oracle.error}`);
    continue;
  }
  const expectedCheck = oracle.check;

  const engineSpecs = [['chamoisInterp', CHAMOIS, [bundleEsm]]];

  let chamoisAotErr = null;
  if (runAot) {
    const res = buildChamoisAot(bundleEsm, chamoisAotBin, runPgo || LARGE_PGO_APPS.has(app.name));
    if (res.ok) engineSpecs.push(['chamoisAot', chamoisAotBin, []]);
    else chamoisAotErr = res.error;
  }

  let ibexIntErr = null;
  let ibexAotErr = null;
  if (useIbex) {
    const cRes = spawnSync(IBEX3C, [bundleEsm, '-o', ibexBc], { cwd: CACHE, encoding: 'utf8', timeout: 60000 });
    if (cRes.status === 0) engineSpecs.push(['ibexInterp', IBEX3, [ibexBc]]);
    else ibexIntErr = (cRes.stderr || cRes.stdout || 'ibex3c failed').trim().slice(0, 120);

    const ibexAotArgs = [bundleEsm, '-o', ibexAotBin, '--aot', '--aot-select', 'auto', '--aot-text-budget-kb', '128'];
    const ibexPgoPath = join(WORK, `${app.name}.ibex.pgo`);
    if (cRes.status === 0) {
      const pRun = spawnSync(IBEX3, ['--pgo-feedback', ibexPgoPath, ibexBc], { cwd: CACHE, encoding: 'utf8', timeout: 60000 });
      if (pRun.status === 0 && existsSync(ibexPgoPath)) {
        ibexAotArgs.push('--aot-feedback', ibexPgoPath);
      }
    }
    const aRes = spawnSync(IBEX3C, ibexAotArgs, { cwd: CACHE, encoding: 'utf8', timeout: 180000 });
    try { rmSync(ibexPgoPath, { force: true }); } catch {}
    if (aRes.status === 0) engineSpecs.push(['ibexAot', ibexAotBin, []]);
    else ibexAotErr = (aRes.stderr || aRes.stdout || 'ibex aot failed').trim().slice(0, 120);
  }

  if (useHermes) engineSpecs.push(['hermes', HERMES, ['-Xmicrotask-queue', bundleIife]]);
  if (runV8Jitless) engineSpecs.push(['v8Jitless', NODE, ['--jitless', bundleEsm]]);
  if (useJsc) engineSpecs.push(['jscJitless', JSC, ['--useJIT=false', bundleIife]]);
  if (runNode) engineSpecs.push(['nodeJit', NODE, [bundleEsm]]);

  const row = { name: app.name, check: expectedCheck };
  if (chamoisAotErr) row.chamoisAot = `FAIL`;
  if (ibexIntErr) row.ibexInterp = `FAIL`;
  if (ibexAotErr) row.ibexAot = `FAIL`;

  for (const [key, cmd, cmdArgs] of engineSpecs) {
    const runs = [];
    let err = null;
    for (let s = 0; s < samples; s++) {
      const r = runTimed(cmd, cmdArgs, CACHE, 60000);
      if (!r.ok) { err = r.error; break; }
      if (r.check !== expectedCheck) { err = `MISMATCH`; break; }
      runs.push(r.ms);
    }
    row[key] = err ? `FAIL` : median(runs);
    if (err) row[`${key}Error`] = err;
  }

  try { rmSync(chamoisAotBin, { force: true }); } catch {}
  try { rmSync(ibexBc, { force: true }); } catch {}
  try { rmSync(ibexAotBin, { force: true }); } catch {}

  results.push(row);
  const line = cols.map(([k, label]) => {
    const v = row[k];
    return `${label}=${typeof v === 'number' ? `${v} ms` : String(v)}`;
  }).join(' | ');
  console.log(`${app.name.padEnd(26)} | ${line}`);
}

// Print markdown summary table (all ms, right-aligned numeric columns).
console.log('\n| App | ' + cols.map(([, l]) => l).join(' | ') + ' |');
console.log('|---|' + cols.map(() => '---:').join('|') + '|');
for (const row of results) {
  const cells = cols.map(([k]) => (typeof row[k] === 'number' ? `${row[k]} ms` : String(row[k] ?? '-')));
  console.log(`| \`${row.name}\` | ${cells.join(' | ')} |`);
}

if (jsonOut) {
  writeFileSync(jsonOut, JSON.stringify({ samples, results }, null, 2));
  console.log(`\nWrote JSON results to ${jsonOut}`);
}
