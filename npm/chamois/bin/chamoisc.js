#!/usr/bin/env node
"use strict";

const { spawnCli } = require("../lib/resolve");

const args = process.argv.slice(2);

if (args.length === 1 && (args[0] === "-h" || args[0] === "--help")) {
  process.stdout.write(
    "usage: chamoisc <input.js|ts> -o <output.chbc> [--module-name <name>] [--ts]\n"
  );
  process.exit(0);
}

if (args.length === 1 && (args[0] === "-v" || args[0] === "--version")) {
  spawnCli(["--version"]);
} else {
  spawnCli(["compile", ...args]);
}
