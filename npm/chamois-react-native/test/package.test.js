'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

const { setExportCompiler } = require('../lib/exportCompiler');
const { detectPlatform, parseArguments } = require('../lib/hermesc');
const { checkRuntimeVersion } = require('../lib/runtimeVersion');

test('the arguments of hermesc that Xcode builds and `expo export` use', () => {
  // scripts/react-native-xcode.sh of React Native
  assert.deepEqual(parseArguments(['-emit-binary', '-max-diagnostic-width=80', '-O', '-out', 'main.jsbundle', 'main.js']), {
    input: 'main.js', output: 'main.jsbundle', sourceMap: false,
  });
  assert.deepEqual(
    parseArguments(['-emit-binary', '-max-diagnostic-width=80', '-O', '-output-source-map', '-out', 'main.jsbundle', 'main.js']),
    { input: 'main.js', output: 'main.jsbundle', sourceMap: true }
  );
  // @expo/metro-config
  assert.deepEqual(parseArguments(['-O', '-emit-binary', '-out', '/tmp/a b/index.hbc', '/tmp/a b/index.js']), {
    input: '/tmp/a b/index.js', output: '/tmp/a b/index.hbc', sourceMap: false,
  });
  assert.throws(() => parseArguments(['-O', 'main.js']), /expected the arguments of hermesc/);
});

test('the platform of a bundle comes from its source map, and else from its code', (t) => {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'chamois-rn-'));
  t.after(() => fs.rmSync(folder, { recursive: true }));
  const platformOf = (code, map) => {
    const file = path.join(folder, 'index.js');
    fs.writeFileSync(file, code);
    fs.rmSync(`${file}.map`, { force: true });
    if (map) fs.writeFileSync(`${file}.map`, JSON.stringify(map));
    return detectPlatform(file);
  };
  assert.equal(platformOf('', { sources: ['/a/View.ios.js', '/a/App.tsx', '/a/Text.ios.tsx', '/a/x.android.js'] }), 'ios');
  assert.equal(platformOf('', { sources: ['/a/View.android.js', '/a/App.tsx'] }), 'android');
  assert.equal(platformOf('', { sections: [{ map: { sources: ['/a/View.android.js'] } }] }), 'android');
  assert.equal(platformOf('var P={__constants:null,OS:"ios",get Version(){}}'), 'ios');
  assert.equal(platformOf("const P = { OS: 'android' };", { sources: ['/a/App.tsx'] }), 'android');
  assert.equal(platformOf('console.log(1)'), null);
});

test('only a runtime version that changes with the engine is accepted', () => {
  for (const config of [
    {},
    { runtimeVersion: { policy: 'fingerprint' } },
    { runtimeVersion: '1.0.0', ios: { runtimeVersion: { policy: 'fingerprint' } } },
  ]) checkRuntimeVersion(config);
  for (const config of [
    { runtimeVersion: '1.0.0' },
    { runtimeVersion: { policy: 'appVersion' } },
    { runtimeVersion: { policy: 'sdkVersion' } },
    { runtimeVersion: { policy: 'fingerprint' }, ios: { runtimeVersion: '2' } },
  ]) assert.throws(() => checkRuntimeVersion(config), /"policy": "fingerprint"/);
});

test('only the commands that make bytecode get the variable for the compiler', () => {
  const variable = (argv, env = {}) => {
    setExportCompiler(['node', '/app/node_modules/.bin/expo', ...argv], env);
    return env.REACT_NATIVE_OVERRIDE_HERMES_DIR;
  };
  const tools = path.join(__dirname, '..', 'tools');
  assert.equal(variable(['export', '--platform', 'ios']), tools);
  assert.equal(variable(['export:embed', '--bytecode', 'true']), tools);
  assert.ok(fs.existsSync(path.join(tools, 'build', 'bin', 'hermesc')));
  // These commands start `pod install`, and the pod `hermes-engine` builds Hermes from source when the variable exists.
  for (const argv of [['prebuild', '--clean'], ['run:ios'], ['start'], ['config', '--type', 'introspect'], []]) assert.equal(variable(argv), undefined);
  assert.equal(variable(['export'], { REACT_NATIVE_OVERRIDE_HERMES_DIR: '/hermes' }), '/hermes');
});
