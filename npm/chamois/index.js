"use strict";

const { execFileSync } = require("node:child_process");
const pkg = require("./package.json");
const { resolveBinaryPath, resolveIncludeDir } = require("./lib/resolve");

const version = pkg.version;

function binPath() {
  return resolveBinaryPath();
}

function includePath() {
  return resolveIncludeDir(resolveBinaryPath());
}

function exec(args = [], options = {}) {
  return execFileSync(resolveBinaryPath(), args, {
    encoding: "utf8",
    ...options,
  });
}

function compile(inputPath, outputPath, options = {}) {
  const args = ["compile", inputPath, "-o", outputPath];
  if (options.moduleName) {
    args.push("--module-name", options.moduleName);
  }
  if (options.typescript) {
    args.push("--ts");
  }
  return execFileSync(resolveBinaryPath(), args, {
    encoding: "utf8",
    cwd: options.cwd,
    env: options.env,
  });
}

module.exports = {
  version,
  binPath,
  includePath,
  exec,
  compile,
};
