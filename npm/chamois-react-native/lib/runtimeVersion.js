'use strict';

const { name } = require('../package.json');

/**
 * An update with Chamois bytecode must never reach an app with Hermes, and the opposite. Only the `fingerprint` policy
 * changes the runtime version when this package comes or goes.
 */
function checkRuntimeVersion(config) {
  const runtimeVersion = config.ios?.runtimeVersion ?? config.runtimeVersion;
  if (runtimeVersion === undefined || runtimeVersion?.policy === 'fingerprint') return;
  const current = typeof runtimeVersion === 'string' ? `"${runtimeVersion}"` : `the policy "${runtimeVersion.policy}"`;
  throw new Error(
    `${name}: the iOS runtime version of this app is ${current}, which does not change with the JavaScript engine. ` +
      'An update could then reach an app with a different engine, which cannot run it. ' +
      'Set "runtimeVersion": { "policy": "fingerprint" } in the app config (or in "ios").'
  );
}

module.exports = { checkRuntimeVersion };
