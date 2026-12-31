// Uses each framework that the release CLI for macOS loads at its first use (LLP 0006#start-without-foundation).
// `swift test` has different builds: with the Foundation API, and without optimizations of the C and Objective-C code.
//
// Usage: chamois scripts/check-frameworks.mjs <certificate file> <key file>   (also runs in Node.js)
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import http from "node:http";
import tls from "node:tls";
import zlib from "node:zlib";

const [certificate, key] = process.argv.slice(2);
let failures = 0;
function check(name, actual, expected) {
  if (Object.is(actual, expected)) return;
  failures++;
  console.error(`${name}: ${JSON.stringify(actual)}, expected ${JSON.stringify(expected)}`);
}
const listen = (server) => new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(server.address().port)));

// AppleIntl.m
check("number", new Intl.NumberFormat("de-DE", { style: "currency", currency: "EUR" }).format(1234567.891), "1.234.567,89\u00a0€");
check("date", new Intl.DateTimeFormat("en-GB", { dateStyle: "long", timeZone: "UTC" }).format(new Date(0)), "1 January 1970");
check("collator", ["z", "ä", "a"].sort(new Intl.Collator("sv").compare).join(""), "azä");
check("segments", [...new Intl.Segmenter("en", { granularity: "word" }).segment("Hello, wörld")].map((s) => s.segment).join("|"), "Hello|,| |wörld");
check("upper case", "straße".toLocaleUpperCase("de"), "STRASSE");
check("normalize", "e\u0301".normalize("NFC"), "\u00e9");
// RegExpICU.c, Domain.c, and Brotli.c
check("pattern", "aБ1".replace(/\p{Script=Cyrillic}/gu, "x"), "ax1");
check("domain", new URL("https://bücher.example/ä").href, "https://xn--bcher-kva.example/%C3%A4");
check("brotli", zlib.brotliDecompressSync(zlib.brotliCompressSync("chamois ".repeat(5000))).toString().length, 40000);
// ProcessSpawn.c
check("child process", spawnSync("/bin/sh", ["-c", "cat; echo $0"], { input: "in " }).stdout.toString(), "in /bin/sh\n");

// AppleFetch.m
const web = http.createServer((request, response) => {
  let size = 0;
  request.on("data", (chunk) => (size += chunk.length));
  request.on("end", () => response.writeHead(201, { "x-size": String(size) }).end("ä".repeat(100000)));
});
const response = await fetch(`http://127.0.0.1:${await listen(web)}/a?b`, { method: "POST", body: "x".repeat(300000) });
check("fetch", `${response.status} ${response.headers.get("x-size")} ${(await response.text()).length}`, "201 300000 100000");
web.close();

// AppleTLS.m: many small records in both directions, so that several records arrive together.
const byte = (position) => (position * 31 + (position >> 8)) & 255;
const count = 40000;
let total = 0;
for (let i = 0; i < count; i++) total += 1 + (i % 23);
function exchange(socket) {
  let position = 0;
  for (let i = 0; i < count; i++) {
    const record = Buffer.alloc(1 + (i % 23));
    for (let j = 0; j < record.length; j++) record[j] = byte(position++);
    socket.write(record);
  }
  return new Promise((resolve, reject) => {
    let received = 0;
    socket.on("error", reject);
    socket.on("data", (chunk) => {
      for (const value of chunk) {
        if (value !== byte(received)) return resolve(`wrong byte at ${received}`);
        received++;
      }
      if (received === total) resolve("ok");
    });
  });
}
let accepted;
const server = tls.createServer({ cert: readFileSync(certificate), key: readFileSync(key) }, (socket) => (accepted = exchange(socket)));
const client = tls.connect({ host: "127.0.0.1", port: await listen(server), rejectUnauthorized: false });
await new Promise((resolve, reject) => client.once("secureConnect", resolve).once("error", reject));
check("TLS client", await exchange(client), "ok");
check("TLS server", await accepted, "ok");
client.destroy();
server.close();

if (failures === 0) console.log("ok");
process.exit(failures === 0 ? 0 : 1);
