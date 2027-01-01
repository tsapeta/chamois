'use strict';

const { name } = require('../package.json');

/**
 * An update with Chamois bytecode must never reach an app with Hermes, and the opposite. Only the `fingerprint` policy
 * changes the runtime version when this package comes or goes.
 */
function checkPlatformRuntimeVersion(config, platform) {
  const runtimeVersion = config[platform]?.runtimeVersion ?? config.runtimeVersion;
  if (runtimeVersion === undefined || runtimeVersion?.policy === 'fingerprint') return;
  const label = platform === 'ios' ? 'iOS' : 'Android';
  const current = typeof runtimeVersion === 'string' ? `"${runtimeVersion}"` : `the policy "${runtimeVersion.policy}"`;
  throw new Error(
    `${name}: the ${label} runtime version of this app is ${current}, which does not change with the JavaScript engine. ` +
      'An update could then reach an app with a different engine, which cannot run it. ' +
      `Set "runtimeVersion": { "policy": "fingerprint" } in the app config (or in "${platform}").`
  );
}

function checkRuntimeVersion(config, options = {}) {
  if (options.ios !== false) checkPlatformRuntimeVersion(config, 'ios');
  if (options.android !== false) checkPlatformRuntimeVersion(config, 'android');
}

module.exports = { checkRuntimeVersion };
