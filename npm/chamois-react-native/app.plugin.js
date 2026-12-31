'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { CodeGenerator, createRunOncePlugin, withAppDelegate, withDangerousMod } = require('expo/config-plugins');

const { checkRuntimeVersion } = require('./lib/runtimeVersion');
const pkg = require('./package.json');

const ANCHOR = /Extension point for config-plugins/;
const RUNTIME_FACTORY = `
  override func createJSRuntimeFactory() -> JSRuntimeFactoryRef {
    return jsrt_create_chamois_factory()
  }
`;
const XCODE_ENV = `export HERMES_CLI_PATH="$("$NODE_BINARY" --print "require('path').join(require('path').dirname(require.resolve('${pkg.name}/package.json')), 'bin', 'hermesc')")"`;

function withRuntimeFactory(config) {
  return withAppDelegate(config, (config) => {
    const { language, contents } = config.modResults;
    if (language !== 'swift' || !ANCHOR.test(contents)) {
      throw new Error(
        `${pkg.name}: AppDelegate.swift has no comment "Extension point for config-plugins". ` +
          'Add "import ChamoisReactNative" and return jsrt_create_chamois_factory() from createJSRuntimeFactory() of the React Native factory delegate.'
      );
    }
    const add = (src, tag, newSrc, anchor, offset) =>
      CodeGenerator.mergeContents({ src, tag: `${pkg.name}-${tag}`, newSrc, anchor, offset, comment: '//' }).contents;
    config.modResults.contents = add(
      add(contents, 'import', 'import ChamoisReactNative', /^import React$/m, 0),
      'factory', RUNTIME_FACTORY.trim().replace(/^/, '  '), ANCHOR, 1
    );
    return config;
  });
}

/** The bundle phase of Xcode reads `ios/.xcode.env` and runs the program in `HERMES_CLI_PATH`. */
function withBytecodeCompiler(config) {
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

function withChamois(config) {
  checkRuntimeVersion(config);
  // Expo reads the app config in the process of `expo export` (also in EAS Update) before it makes the bytecode.
  process.env.REACT_NATIVE_OVERRIDE_HERMES_DIR ??= path.join(__dirname, 'tools');
  return withBytecodeCompiler(withRuntimeFactory(config));
}

module.exports = createRunOncePlugin(withChamois, pkg.name, pkg.version);
