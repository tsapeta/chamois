'use strict';

const path = require('node:path');

/**
 * Sets the bytecode compiler for `expo export` (EAS Update starts it too) and `expo export:embed`. Expo reads the app
 * config in the process of the command before it makes the bytecode.
 *
 * No other command can have this variable: `expo prebuild` and `expo run:ios` start `pod install`, and the pod
 * `hermes-engine` then tries to build Hermes from source, whatever the value is.
 */
function setExportCompiler(argv = process.argv, env = process.env) {
  if (!argv.slice(2).some((argument) => argument === 'export' || argument === 'export:embed')) return;
  env.REACT_NATIVE_OVERRIDE_HERMES_DIR ??= path.join(__dirname, '..', 'tools');
}

module.exports = { setExportCompiler };
