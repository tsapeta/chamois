'use strict';

const pkg = require('../package.json');

const ANDROID_SUPPORTED_ABIS = ['arm64-v8a', 'x86_64'];
const ANDROID_IMPORT = 'import com.chamois.reactnative.ChamoisInstance';
const ANDROID_FACTORY_LINE = '      jsRuntimeFactory = ChamoisInstance(),';
const ANDROID_HOST_ANCHOR = /^([ \t]*(?:ExpoReactHostFactory|DefaultReactHost)\.getDefaultReactHost\([ \t]*)$/m;
const ANDROID_HERMES_COMMAND = `    hermesCommand = new File(["node", "--print", "require.resolve('${pkg.name}/package.json')"].execute(null, rootDir).text.trim()).getParentFile().getAbsolutePath() + "/bin/hermesc-android"`;

function applyAndroidMainApplication(contents) {
  if (!ANDROID_HOST_ANCHOR.test(contents)) {
    throw new Error(
      `${pkg.name}: MainApplication.kt has no ExpoReactHostFactory.getDefaultReactHost(...) or DefaultReactHost.getDefaultReactHost(...) call. ` +
        'Import com.chamois.reactnative.ChamoisInstance and pass jsRuntimeFactory = ChamoisInstance().'
    );
  }
  let updated = contents;
  if (!updated.includes(ANDROID_IMPORT)) {
    updated = updated.replace(/^import /m, `${ANDROID_IMPORT}\nimport `);
  }
  if (!/\bjsRuntimeFactory\s*=/.test(updated)) {
    updated = updated.replace(ANDROID_HOST_ANCHOR, `$1\n${ANDROID_FACTORY_LINE}`);
  }
  return updated;
}

function applyAndroidAppBuildGradle(contents) {
  const existingHermes = /^[ \t]*hermesCommand\s*=.*$/m;
  if (existingHermes.test(contents)) {
    return contents.replace(existingHermes, ANDROID_HERMES_COMMAND);
  }
  if (!/^react\s*\{/m.test(contents)) {
    throw new Error(
      `${pkg.name}: android/app/build.gradle has no react { ... } block. ` +
        `Set hermesCommand to ${pkg.name}/bin/hermesc-android inside react { ... }.`
    );
  }
  return contents.replace(/^(react\s*\{)/m, `$1\n${ANDROID_HERMES_COMMAND}`);
}

function applyAndroidGradleProperties(properties) {
  const existing = properties.find((item) => item.type === 'property' && item.key === 'reactNativeArchitectures');
  if (existing) {
    const filtered = existing.value
      .split(',')
      .map((s) => s.trim())
      .filter((abi) => ANDROID_SUPPORTED_ABIS.includes(abi));
    existing.value = (filtered.length > 0 ? filtered : ANDROID_SUPPORTED_ABIS).join(',');
  } else {
    properties.push({
      type: 'property',
      key: 'reactNativeArchitectures',
      value: ANDROID_SUPPORTED_ABIS.join(','),
    });
  }
  return properties;
}

module.exports = {
  ANDROID_SUPPORTED_ABIS,
  applyAndroidAppBuildGradle,
  applyAndroidGradleProperties,
  applyAndroidMainApplication,
};
