'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {
  CodeGenerator,
  createRunOncePlugin,
  withAppBuildGradle,
  withAppDelegate,
  withDangerousMod,
  withGradleProperties,
  withMainApplication,
} = require(require.resolve('expo/config-plugins', { paths: [process.cwd(), __dirname] }));

const {
  applyAndroidAppBuildGradle,
  applyAndroidGradleProperties,
  applyAndroidMainApplication,
} = require('./lib/androidPlugin');
const { setExportCompiler } = require('./lib/exportCompiler');
const { checkRuntimeVersion } = require('./lib/runtimeVersion');
const pkg = require('./package.json');

const IOS_ANCHOR = /Extension point for config-plugins/;
const IOS_RUNTIME_FACTORY = `
  override func createJSRuntimeFactory() -> JSRuntimeFactoryRef {
    return jsrt_create_chamois_factory()
  }
`;
const XCODE_ENV = `export HERMES_CLI_PATH="$("$NODE_BINARY" --print "require('path').join(require('path').dirname(require.resolve('${pkg.name}/package.json')), 'bin', 'hermesc')")"`;

function withIosRuntimeFactory(config) {
  return withAppDelegate(config, (config) => {
    const { language, contents } = config.modResults;
    if (language !== 'swift' || !IOS_ANCHOR.test(contents)) {
      throw new Error(
        `${pkg.name}: AppDelegate.swift has no comment "Extension point for config-plugins". ` +
          'Add "import ChamoisReactNative" and return jsrt_create_chamois_factory() from createJSRuntimeFactory() of the React Native factory delegate.'
      );
    }
    const add = (src, tag, newSrc, anchor, offset) =>
      CodeGenerator.mergeContents({ src, tag: `${pkg.name}-${tag}`, newSrc, anchor, offset, comment: '//' }).contents;
    config.modResults.contents = add(
      add(contents, 'import', 'import ChamoisReactNative', /^import React$/m, 0),
      'factory', IOS_RUNTIME_FACTORY.trim().replace(/^/, '  '), IOS_ANCHOR, 1
    );
    return config;
  });
}

/** The bundle phase of Xcode reads `ios/.xcode.env` and runs the program in `HERMES_CLI_PATH`. */
function withIosBytecodeCompiler(config) {
  return withDangerousMod(config, ['ios', (config) => {
    const file = path.join(config.modRequest.platformProjectRoot, '.xcode.env');
    const src = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : 'export NODE_BINARY=$(command -v node)\n';
    const { contents } = CodeGenerator.mergeContents({
      src, tag: `${pkg.name}-compiler`, newSrc: XCODE_ENV, anchor: /^export NODE_BINARY=/m, offset: 1, comment: '#',
    });
    fs.writeFileSync(file, contents);
    return config;
  }]);
}

function withAndroidRuntimeFactory(config) {
  return withMainApplication(config, (config) => {
    if (config.modResults.language !== 'kt') {
      throw new Error(
        `${pkg.name}: Android config plugin requires a Kotlin MainApplication.kt. ` +
          'Import com.chamois.reactnative.ChamoisInstance and pass new ChamoisInstance() as jsRuntimeFactory.'
      );
    }
    config.modResults.contents = applyAndroidMainApplication(config.modResults.contents);
    return config;
  });
}

function withAndroidBytecodeCompiler(config) {
  return withAppBuildGradle(config, (config) => {
    config.modResults.contents = applyAndroidAppBuildGradle(config.modResults.contents);
    return config;
  });
}

function withAndroidArchitectures(config) {
  return withGradleProperties(config, (config) => {
    config.modResults = applyAndroidGradleProperties(config.modResults);
    return config;
  });
}

function withChamois(config, props = {}) {
  const options = { ios: props?.ios !== false, android: props?.android !== false };
  checkRuntimeVersion(config, options);
  setExportCompiler(process.argv, process.env, options);
  let next = config;
  if (options.ios) {
    next = withIosBytecodeCompiler(withIosRuntimeFactory(next));
  }
  if (options.android) {
    next = withAndroidArchitectures(withAndroidBytecodeCompiler(withAndroidRuntimeFactory(next)));
  }
  return next;
}

module.exports = createRunOncePlugin(withChamois, pkg.name, pkg.version);
