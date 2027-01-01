'use strict';

// Makes Chamois bytecode for callers that expect the command line of `hermesc`:
//   -emit-binary [-O|-Og|...] [-output-source-map] -out <file> <input.js>
// The first argument is `ios`, `android`, or `detect` when the caller does not know the platform.

const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

function parseArguments(args) {
  let input = null;
  let output = null;
  let sourceMap = false;
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === '-out' || arg === '-o') output = args[++i];
    else if (arg.startsWith('-out=')) output = arg.slice('-out='.length);
    else if (arg === '-output-source-map') sourceMap = true;
    else if (!arg.startsWith('-')) input = arg;
  }
  if (!input || !output) {
    throw new Error(`expected the arguments of hermesc (-emit-binary -out <file> <input>), got: ${args.join(' ')}`);
  }
  return { input, output, sourceMap };
}

/**
 * The platform of a Metro bundle. Metro prefers files like `Platform.ios.js` and `Platform.android.js`, and each React
 * Native bundle has such files: Expo writes the source map with their names next to the bundle. Without a map, the
 * `Platform` module in the code has the name.
 */
function detectPlatform(input) {
  const counts = { ios: 0, android: 0 };
  const count = (text, pattern) => {
    for (const match of text.matchAll(pattern)) counts[match[1]] += 1;
  };
  if (fs.existsSync(`${input}.map`)) {
    const { sources = [], sections = [] } = JSON.parse(fs.readFileSync(`${input}.map`, 'utf8'));
    const names = [...sources, ...sections.flatMap((section) => section.map?.sources ?? [])];
    count(names.join('\n'), /\.(ios|android)\.[cm]?[jt]sx?$/gm);
  }
  if (counts.ios === counts.android) {
    count(fs.readFileSync(input, 'utf8'), /\bOS:\s*["'](ios|android)["']/g);
  }
  if (counts.ios === counts.android) return null;
  return counts.ios > counts.android ? 'ios' : 'android';
}

function enabledPlatforms(env = process.env) {
  const raw = env.CHAMOIS_RN_PLATFORMS;
  if (!raw) return new Set(['ios', 'android']);
  return new Set(raw.split(',').map((s) => s.trim()).filter(Boolean));
}

/** The `hermesc` that Expo would use for this project without this package. */
function resolveHermesc() {
  const reactNative = path.dirname(require.resolve('react-native/package.json', { paths: [process.cwd(), __dirname] }));
  const folder = { darwin: 'osx-bin', linux: 'linux64-bin', win32: 'win64-bin' }[process.platform];
  const name = process.platform === 'win32' ? 'hermesc.exe' : 'hermesc';
  const folders = [path.join(reactNative, 'sdks', 'hermesc')];
  try {
    folders.unshift(path.join(path.dirname(require.resolve('hermes-compiler/package.json', { paths: [reactNative] })), 'hermesc'));
  } catch {
    // React Native before 0.83 has the compiler in its own package.
  }
  const found = folders.map((root) => path.join(root, folder, name)).find((file) => fs.existsSync(file));
  if (!found) throw new Error('cannot find hermesc for the non-Chamois bundle');
  return found;
}

function resolveChamoisBin(env = process.env) {
  if (env.CHAMOIS_BIN) return env.CHAMOIS_BIN;
  return require(require.resolve('chamois', { paths: [__dirname, process.cwd()] })).binPath();
}

function run(command, args) {
  const { status, error } = spawnSync(command, args, { stdio: 'inherit' });
  if (error) throw error;
  return status ?? 1;
}

function main([target, ...args], env = process.env) {
  const { input, output, sourceMap } = parseArguments(args);
  const enabled = enabledPlatforms(env);
  if (target === 'detect') {
    if (!(enabled.has('ios') && enabled.has('android'))) {
      const platform = detectPlatform(input);
      if (platform && !enabled.has(platform)) return run(resolveHermesc(), args);
      if (!platform) {
        throw new Error(`cannot find the platform of ${input}. Export one platform at a time.`);
      }
    }
  } else if (target === 'ios' || target === 'android') {
    if (!enabled.has(target)) return run(resolveHermesc(), args);
  } else {
    throw new Error(`unknown target platform "${target}"`);
  }

  // The path of the input can be a temporary folder. It must not be in the file: equal bundles must make equal files.
  const compileArgs = ['compile', input, '-o', output, '--module-name', path.basename(input), '--no-function-hashes'];
  if (sourceMap) {
    // As in hermesc: with a source map, the file has no positions. Without a map it keeps them, or stack traces would have no lines.
    compileArgs.push('--strip-debug', '--source-map', `${output}.map`, '--source-name', path.basename(input));
  }
  return run(resolveChamoisBin(env), compileArgs);
}

if (require.main === module) {
  try {
    process.exitCode = main(process.argv.slice(2));
  } catch (error) {
    console.error(`@chamois/react-native: ${error.message}`);
    process.exitCode = 1;
  }
}

module.exports = { detectPlatform, enabledPlatforms, parseArguments, resolveChamoisBin };
