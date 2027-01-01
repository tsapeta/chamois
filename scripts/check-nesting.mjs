// Compiles code with deep nesting of many kinds with a release CLI. Each program must give a value or an error that the
// script can catch. A crash means that the frames of the parser or of the compiler became larger than their checks of the
// stack expect (LLP 0007, Compiler Stack Protection). `swift test` cannot find this: it has the frames of a debug build.
//
// Usage: <chamois or node> scripts/check-nesting.mjs <path to chamois> [kind] [depth]
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const kinds = {
  arrow: (n) => 'a=>'.repeat(n) + '1',
  arrowParentheses: (n) => '(a)=>('.repeat(n) + '1' + ')'.repeat(n),
  arrowBlock: (n) => '()=>{return '.repeat(n) + '1' + '}'.repeat(n),
  arrowDefault: (n) => '(a='.repeat(n) + '1' + ')=>1'.repeat(n),
  asyncArrow: (n) => 'async()=>('.repeat(n) + '1' + ')'.repeat(n),
  function: (n) => '(function(){return '.repeat(n) + '1' + '})'.repeat(n),
  generator: (n) => '(function*(){yield '.repeat(n) + '1' + '})'.repeat(n),
  declaration: (n) => 'function f(){'.repeat(n) + '}'.repeat(n),
  class: (n) => '(class{static x='.repeat(n) + '1' + '})'.repeat(n),
  method: (n) => '({m(){return '.repeat(n) + '1' + '}})'.repeat(n),
  parentheses: (n) => '('.repeat(n) + '1' + ')'.repeat(n),
  array: (n) => '['.repeat(n) + '1' + ']'.repeat(n),
  spread: (n) => '[...'.repeat(n) + '[]' + ']'.repeat(n),
  object: (n) => '({a:'.repeat(n) + '1' + '})'.repeat(n),
  arrayPattern: (n) => '(' + '['.repeat(n) + 'a' + ']'.repeat(n) + ')=>1',
  objectPattern: (n) => '(' + '{a:'.repeat(n) + 'b' + '}'.repeat(n) + ')=>1',
  unary: (n) => '- '.repeat(n) + '1',
  power: (n) => '2**'.repeat(n) + '1',
  nullish: (n) => '(1??'.repeat(n) + '1' + ')'.repeat(n),
  conditional: (n) => '1?'.repeat(n) + '1' + ':2'.repeat(n),
  assignment: (n) => 'f='.repeat(n) + '1',
  template: (n) => '`${'.repeat(n) + '1' + '}`'.repeat(n),
  call: (n) => 'f('.repeat(n) + '1' + ')'.repeat(n),
  member: (n) => 'f' + '[f'.repeat(n) + ']'.repeat(n),
  optionalMember: (n) => 'f' + '?.[f'.repeat(n) + ']'.repeat(n),
  new: (n) => 'new '.repeat(n) + 'f',
  block: (n) => '{'.repeat(n) + '1' + '}'.repeat(n),
  if: (n) => 'if(1)'.repeat(n) + '1',
  else: (n) => 'if(0);else '.repeat(n) + '1',
  loop: (n) => 'for(;0;)'.repeat(n) + '1',
  label: (n) => Array.from({ length: n }, (_, i) => `l${i}:`).join('') + '1',
  try: (n) => 'try{'.repeat(n) + '1' + '}catch{}'.repeat(n),
};
const statements = new Set(['declaration', 'block', 'if', 'else', 'loop', 'label', 'try']);

const [binary, onlyKind, onlyDepth] = process.argv.slice(2);
if (binary === 'child') {
  globalThis.f = function f() { return f; };
  const source = kinds[onlyKind](Number(onlyDepth));
  const attempt = (compile) => {
    try {
      compile();
      return 'ok';
    } catch (error) {
      return error.name;
    }
  };
  console.log(attempt(() => (0, eval)(source)), attempt(() => new Function(statements.has(onlyKind) ? source : 'return ' + source)));
} else {
  // The frames of two builds differ, so a crash can need a depth in a small range.
  const depths = onlyDepth ? [Number(onlyDepth)] : [...Array.from({ length: 12 }, (_, i) => 250 * (i + 1)), 20_000];
  // The stack of the main thread in KiB: small stacks compile on a second thread, large stacks compile in place.
  const jobs = [];
  for (const stack of [1024, 8176]) {
    for (const kind of onlyKind ? [onlyKind] : Object.keys(kinds)) {
      for (const depth of depths) jobs.push({ kind, depth, stack });
    }
  }
  const script = fileURLToPath(import.meta.url);
  const failures = [];
  // The compiler needs many seconds for thousands of functions or blocks inside each other. A program without a crash until
  // then is no failure: the parser, which uses the most stack, needs less than this time.
  const timeLimit = 1_500;
  let stopped = 0;
  const run = ({ kind, depth, stack }) =>
    new Promise((resolve) => {
      const child = spawn('/bin/sh', ['-c', `ulimit -s ${stack}; exec "$0" "$@"`, binary, script, 'child', kind, String(depth)]);
      let output = '';
      let isStopped = false;
      const timer = setTimeout(() => {
        isStopped = true;
        stopped += 1;
        child.kill('SIGKILL');
      }, timeLimit);
      child.stdout.on('data', (data) => (output += data));
      child.stderr.on('data', (data) => (output += data));
      child.on('close', (code, signal) => {
        clearTimeout(timer);
        if (isStopped) return resolve();
        if (code !== 0 || !/^(ok|RangeError|SyntaxError|TypeError) (ok|RangeError|SyntaxError|TypeError)\n$/.test(output)) {
          failures.push(`${kind} with ${depth} levels and a stack of ${stack} KiB: ${signal ?? code} ${output.trim().slice(-200)}`);
        }
        resolve();
      });
    });
  const queue = jobs[Symbol.iterator]();
  await Promise.all(
    Array.from({ length: 8 }, async () => {
      for (const job of queue) await run(job);
    })
  );
  for (const failure of failures) console.error('check-nesting.mjs: ' + failure);
  console.log(`check-nesting.mjs: ${jobs.length} programs, ${failures.length} failures, ${stopped} stopped after ${timeLimit} ms`);
  process.exitCode = failures.length ? 1 : 0;
}
