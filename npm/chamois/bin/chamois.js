#!/usr/bin/env node
"use strict";

const { spawnCli } = require("../lib/resolve");

spawnCli(process.argv.slice(2));
