// Compiles code with deep nesting of many kinds with a release CLI. Each program must give a value or an error that the
// script can catch. A crash means that the frames of the parser or of the compiler became larger than their checks of the
// stack expect (LLP 0007, Compiler Stack Protection). `swift test` cannot find this: it has the frames of a debug build.
// The check also fails when 1,000 levels need too much time (LLP 0007, Time for Nested Code).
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
  asyncFunction: (n) => '(async function(a){await '.repeat(n) + '1' + '})'.repeat(n),
  capturedName: (n) => '(a=>{a++;return '.repeat(n) + 'a' + '})'.repeat(n),
  capturedNames: (n) => Array.from({ length: n }, (_, i) => `(function(a${i}){return a${i}++,`).join('') + Array.from({ length: n }, (_, i) => `a${i}+a${i}`).join('+') + '})'.repeat(n),
  eval: (n) => '(function(){return '.repeat(n) + 'eval(1)' + '})'.repeat(n),
  function: (n) => '(function(){return '.repeat(n) + '1' + '})'.repeat(n),
  generator: (n) => '(function*(){yield '.repeat(n) + '1' + '})'.repeat(n),
  functionInLoop: (n) => 'for(;;){var f=function(){'.repeat(n) + 'f()' + '};return}'.repeat(n),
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
  loopHead: (n) => 'for(let a=f(()=>{'.repeat(n) + '1' + '});0;);'.repeat(n),
  loopOf: (n) => 'for(const a of f(()=>{'.repeat(n) + '1' + '}))a;'.repeat(n),
  label: (n) => Array.from({ length: n }, (_, i) => `l${i}:`).join('') + '1',
  try: (n) => 'try{'.repeat(n) + '1' + '}catch{}'.repeat(n),
  finally: (n) => 'try{f}finally{'.repeat(n) + '1' + '}'.repeat(n),
};
const statements = new Set(['functionInLoop', 'declaration', 'block', 'if', 'else', 'loop', 'loopHead', 'loopOf', 'label', 'try', 'finally']);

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
  const start = Date.now();
  const results = [attempt(() => (0, eval)(source)), attempt(() => new Function(statements.has(onlyKind) ? source : 'return ' + source))];
  console.log(...results, Date.now() - start);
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
  // Programs with up to 1,000 levels must end in this time. On a fast computer each kind needs less than one second. Some
  // kinds need many seconds for more levels. Such a program without a crash until `stopTime` is no failure: the parser, which
  // uses the most stack, needs less time.
  const timeLimit = 6_000;
  const stopTime = 1_500;
  let stopped = 0;
  // Programs that needed too much time while 7 others ran. They run again alone.
  const slow = [];
  let slowest = { time: 0, title: '' };
  const run = (job, isAlone) =>
    new Promise((resolve) => {
      const { kind, depth, stack } = job;
      const child = spawn('/bin/sh', ['-c', `ulimit -s ${stack}; exec "$0" "$@"`, binary, script, 'child', kind, String(depth)]);
      let output = '';
      let isStopped = false;
      const timer = setTimeout(() => {
        isStopped = true;
        child.kill('SIGKILL');
      }, depth > 1_000 ? stopTime : 5 * timeLimit);
      child.stdout.on('data', (data) => (output += data));
      child.stderr.on('data', (data) => (output += data));
      child.on('close', (code, signal) => {
        clearTimeout(timer);
        const title = `${kind} with ${depth} levels and a stack of ${stack} KiB`;
        const result = /^(?:ok|RangeError|SyntaxError|TypeError) (?:ok|RangeError|SyntaxError|TypeError) (\d+)\n$/.exec(output);
        const time = Number(result?.[1]);
        if (depth <= 1_000 && time > slowest.time) slowest = { time, title };
        if (isStopped && depth > 1_000) stopped += 1;
        else if (isStopped) failures.push(`${title}: no result after ${5 * timeLimit} ms`);
        else if (code !== 0 || !result) failures.push(`${title}: ${signal ?? code} ${output.trim().slice(-200)}`);
        else if (depth <= 1_000 && time > timeLimit) {
          if (isAlone) failures.push(`${title}: ${time} ms`);
          else slow.push(job);
        }
        resolve();
      });
    });
  const queue = jobs[Symbol.iterator]();
  await Promise.all(
    Array.from({ length: 8 }, async () => {
      for (const job of queue) await run(job, false);
    })
  );
  for (const job of slow) await run(job, true);
  for (const failure of failures) console.error('check-nesting.mjs: ' + failure);
  console.log(`check-nesting.mjs: ${jobs.length} programs, ${failures.length} failures, ${stopped} stopped after ${stopTime} ms`);
  console.log(`check-nesting.mjs: the slowest program with up to 1000 levels: ${slowest.title}, ${slowest.time} ms`);
  process.exitCode = failures.length ? 1 : 0;
}
