'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

const {
  applyAndroidAppBuildGradle,
  applyAndroidGradleProperties,
  applyAndroidMainApplication,
} = require('../lib/androidPlugin');
const { setExportCompiler } = require('../lib/exportCompiler');
const { detectPlatform, enabledPlatforms, parseArguments, resolveChamoisBin } = require('../lib/hermesc');
const { checkRuntimeVersion } = require('../lib/runtimeVersion');

test('the arguments of hermesc that Xcode, Gradle, and `expo export` use', () => {
  // scripts/react-native-xcode.sh of React Native
  assert.deepEqual(parseArguments(['-emit-binary', '-max-diagnostic-width=80', '-O', '-out', 'main.jsbundle', 'main.js']), {
    input: 'main.js', output: 'main.jsbundle', sourceMap: false,
  });
  assert.deepEqual(
    parseArguments(['-emit-binary', '-max-diagnostic-width=80', '-O', '-output-source-map', '-out', 'main.jsbundle', 'main.js']),
    { input: 'main.js', output: 'main.jsbundle', sourceMap: true }
  );
  // BundleHermesCTask.kt of React Native Android Gradle plugin
  assert.deepEqual(
    parseArguments(['-w', '-emit-binary', '-max-diagnostic-width=80', '-out', 'index.android.bundle.hbc', 'index.android.bundle', '-O', '-output-source-map']),
    { input: 'index.android.bundle', output: 'index.android.bundle.hbc', sourceMap: true }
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
    { runtimeVersion: '1.0.0', ios: { runtimeVersion: { policy: 'fingerprint' } }, android: { runtimeVersion: { policy: 'fingerprint' } } },
  ]) checkRuntimeVersion(config);
  checkRuntimeVersion({ runtimeVersion: '1.0.0', ios: { runtimeVersion: { policy: 'fingerprint' } } }, { android: false });
  checkRuntimeVersion({ runtimeVersion: '1.0.0', android: { runtimeVersion: { policy: 'fingerprint' } } }, { ios: false });
  for (const config of [
    { runtimeVersion: '1.0.0' },
    { runtimeVersion: { policy: 'appVersion' } },
    { runtimeVersion: { policy: 'sdkVersion' } },
    { runtimeVersion: { policy: 'fingerprint' }, ios: { runtimeVersion: '2' } },
    { runtimeVersion: { policy: 'fingerprint' }, android: { runtimeVersion: '2' } },
  ]) assert.throws(() => checkRuntimeVersion(config), /"policy": "fingerprint"/);
});

test('only the commands that make bytecode get the variable for the compiler', () => {
  const variable = (argv, env = {}, options = {}) => {
    setExportCompiler(['node', '/app/node_modules/.bin/expo', ...argv], env, options);
    return env;
  };
  const tools = path.join(__dirname, '..', 'tools');
  assert.deepEqual(variable(['export', '--platform', 'ios']), {
    REACT_NATIVE_OVERRIDE_HERMES_DIR: tools,
    CHAMOIS_RN_PLATFORMS: 'ios,android',
  });
  assert.deepEqual(variable(['export', '--platform', 'ios'], {}, { android: false }), {
    REACT_NATIVE_OVERRIDE_HERMES_DIR: tools,
    CHAMOIS_RN_PLATFORMS: 'ios',
  });
  assert.equal(variable(['export:embed', '--bytecode', 'true']).REACT_NATIVE_OVERRIDE_HERMES_DIR, tools);
  assert.ok(fs.existsSync(path.join(tools, 'build', 'bin', 'hermesc')));
  assert.ok(fs.existsSync(path.join(__dirname, '..', 'bin', 'hermesc-android')));
  // These commands start `pod install`, and the pod `hermes-engine` builds Hermes from source when the variable exists.
  for (const argv of [['prebuild', '--clean'], ['run:ios'], ['start'], ['config', '--type', 'introspect'], []]) {
    assert.equal(variable(argv).REACT_NATIVE_OVERRIDE_HERMES_DIR, undefined);
  }
  assert.equal(variable(['export'], { REACT_NATIVE_OVERRIDE_HERMES_DIR: '/hermes' }).REACT_NATIVE_OVERRIDE_HERMES_DIR, '/hermes');
  assert.deepEqual([...enabledPlatforms({})].sort(), ['android', 'ios']);
  assert.deepEqual([...enabledPlatforms({ CHAMOIS_RN_PLATFORMS: 'ios' })], ['ios']);
  assert.equal(resolveChamoisBin({ CHAMOIS_BIN: '/custom/chamois' }), '/custom/chamois');
});

test('Android config plugin transforms MainApplication.kt, app/build.gradle, and gradle.properties idempotently', () => {
  const mainApp = `package com.example

import android.app.Application
import expo.modules.ExpoReactHostFactory

class MainApplication : Application() {
  override val reactHost by lazy {
    ExpoReactHostFactory.getDefaultReactHost(
      context = applicationContext,
      packageList = emptyList()
    )
  }
}
`;
  const once = applyAndroidMainApplication(mainApp);
  assert.ok(once.includes('import com.chamois.reactnative.ChamoisInstance'));
  assert.ok(once.includes('jsRuntimeFactory = ChamoisInstance(),'));
  assert.equal(applyAndroidMainApplication(once), once);
  assert.throws(() => applyAndroidMainApplication('class MainApplication : Application() {}'), /ChamoisInstance/);

  const gradleWithHermes = `react {\n    hermesCommand = "old/hermesc"\n    autolinkLibrariesWithApp()\n}\n`;
  const updatedGradle = applyAndroidAppBuildGradle(gradleWithHermes);
  assert.ok(updatedGradle.includes('/bin/hermesc-android'));
  assert.ok(!updatedGradle.includes('old/hermesc'));
  assert.equal(applyAndroidAppBuildGradle(updatedGradle), updatedGradle);

  const gradleWithoutHermes = `react {\n    autolinkLibrariesWithApp()\n}\n`;
  assert.ok(applyAndroidAppBuildGradle(gradleWithoutHermes).includes('/bin/hermesc-android'));

  const props = [{ type: 'property', key: 'reactNativeArchitectures', value: 'armeabi-v7a,arm64-v8a,x86,x86_64' }];
  applyAndroidGradleProperties(props);
  assert.equal(props[0].value, 'arm64-v8a,x86_64');

  const emptyProps = [];
  applyAndroidGradleProperties(emptyProps);
  assert.deepEqual(emptyProps, [{ type: 'property', key: 'reactNativeArchitectures', value: 'arm64-v8a,x86_64' }]);
});
