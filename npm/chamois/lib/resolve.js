"use strict";

const { spawn } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const PLATFORMS = Object.freeze({
  "darwin-arm64": "@chamois/darwin-arm64",
  "linux-x64": "@chamois/linux-x64",
  "linux-arm64": "@chamois/linux-arm64",
  "win32-x64": "@chamois/win32-x64",
  "win32-arm64": "@chamois/win32-arm64",
});

function isLinuxMusl() {
  if (process.platform !== "linux") {
    return false;
  }
  try {
    const report = process.report && process.report.getReport();
    const header = report && report.header;
    if (header && typeof header.glibcVersionRuntime === "string") {
      return header.glibcVersionRuntime.length === 0;
    }
    if (header && header.glibcVersionRuntime === undefined) {
      return true;
    }
  } catch {
    // Ignore report failures and let normal package resolution run.
  }
  return false;
}

function resolveBinaryPath() {
  const override = process.env.CHAMOIS_BINARY_PATH;
  if (override && override.length > 0) {
    if (!fs.existsSync(override)) {
      throw new Error(
        `CHAMOIS_BINARY_PATH points to a missing file: ${override}`
      );
    }
    return override;
  }

  const key = `${process.platform}-${process.arch}`;
  const pkg = PLATFORMS[key];

  if (!pkg) {
    const lines = [
      `Chamois does not ship a prebuilt npm binary for ${key}.`,
      "Prebuilt npm binaries target macOS arm64 (macOS 14+), Linux x64/arm64 (glibc 2.34+), and Windows x64/arm64.",
    ];
    if (process.platform === "darwin" && process.arch === "x64") {
      lines.push(
        "If you are on an Apple Silicon Mac running Node.js under Rosetta (x64), switch to an arm64 Node.js build."
      );
    }
    lines.push("See https://github.com/tsapeta/chamois for building from source or SwiftPM usage.");
    throw new Error(lines.join("\n"));
  }

  const exeName = process.platform === "win32" ? "chamois.exe" : "chamois";

  try {
    return require.resolve(`${pkg}/bin/${exeName}`);
  } catch {
    // Allow running directly inside a local repository checkout before npm install.
    const localSibling = path.join(__dirname, "..", "..", `chamois-${key}`, "bin", exeName);
    if (fs.existsSync(localSibling)) {
      return localSibling;
    }
  }

  const missingLines = [
    `Could not find the platform package "${pkg}" for ${key}.`,
  ];
  if (isLinuxMusl()) {
    missingLines.push(
      "Detected a musl Linux environment (such as Alpine). Prebuilt Linux npm binaries currently target glibc 2.34+."
    );
  } else {
    missingLines.push(
      "This usually happens when optional dependencies are disabled (--omit=optional / --no-optional)",
      "or when a lockfile was generated on a different operating system."
    );
  }
  missingLines.push(
    "Reinstall with optional dependencies enabled (e.g. `npm install chamois`), or set CHAMOIS_BINARY_PATH."
  );
  throw new Error(missingLines.join("\n"));
}

function resolveIncludeDir(binaryPath) {
  const target = binaryPath || resolveBinaryPath();
  let resolved = target;
  try {
    resolved = fs.realpathSync(target);
  } catch {
    // Keep original path if realpath fails.
  }
  const exeDir = path.dirname(resolved);
  const candidates = [
    path.resolve(exeDir, "..", "include"),
    path.resolve(exeDir, "include"),
    path.resolve(exeDir, "..", "share", "chamois", "include"),
  ];
  for (const dir of candidates) {
    if (fs.existsSync(path.join(dir, "DispatchABI.h"))) {
      return dir;
    }
  }
  return null;
}

function spawnCli(args) {
  let binaryPath;
  try {
    binaryPath = resolveBinaryPath();
  } catch (err) {
    process.stderr.write(`chamois: ${err.message}\n`);
    process.exit(1);
  }

  const child = spawn(binaryPath, args, {
    stdio: "inherit",
  });

  // Let the child handle terminal Ctrl-C directly (important for the interactive REPL).
  const ignoreSigint = () => {};
  const forwardSigterm = () => {
    try {
      child.kill("SIGTERM");
    } catch {
      // Ignore if the child already exited.
    }
  };
  const forwardSighup = () => {
    try {
      child.kill("SIGHUP");
    } catch {
      // Ignore if the child already exited.
    }
  };

  process.on("SIGINT", ignoreSigint);
  process.on("SIGTERM", forwardSigterm);
  if (process.platform !== "win32") {
    process.on("SIGHUP", forwardSighup);
  }

  const cleanup = () => {
    process.off("SIGINT", ignoreSigint);
    process.off("SIGTERM", forwardSigterm);
    if (process.platform !== "win32") {
      process.off("SIGHUP", forwardSighup);
    }
  };

  child.on("error", (err) => {
    cleanup();
    process.stderr.write(
      `chamois: failed to launch ${binaryPath}: ${err.message}\n`
    );
    process.exit(1);
  });

  child.on("exit", (code, signal) => {
    cleanup();
    if (signal) {
      try {
        process.kill(process.pid, signal);
      } catch {
        process.exit(1);
      }
      return;
    }
    process.exit(code === null ? 1 : code);
  });
}

module.exports = {
  PLATFORMS,
  resolveBinaryPath,
  resolveIncludeDir,
  spawnCli,
};
