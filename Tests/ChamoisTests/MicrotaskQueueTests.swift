import Chamois
import ChamoisCore
@testable import ChamoisVM
import Testing

/// Long queues of microtasks. The interpreter goes from one task to the next without a return to
/// Swift, and it moves the queue to the start of its buffer when the position is large enough.
@Suite("Microtask Queue")
struct MicrotaskQueueTests {
    /// Each task writes its number. Some tasks add other tasks: async functions, promise reactions,
    /// and `queueMicrotask` calls from a task.
    private static let script = """
        const order = [];
        const nap = async (i) => { order.push(i); await i; order.push(-i); };
        const start = (n, mode) => {
          order.length = 0;
          for (let i = 1; i <= n; i++) {
            if (mode === "plain") queueMicrotask(() => { order.push(i); });
            else if (mode === "then") Promise.resolve(i).then((x) => { order.push(x); });
            else if (mode === "async") nap(i);
            else if (mode === "nested") queueMicrotask(() => { order.push(i); queueMicrotask(() => { order.push(-i); }); });
            else if (i % 3 === 0) nap(i);
            else if (i % 3 === 1) queueMicrotask(() => { order.push(i, -i); });
            else new Promise((r) => queueMicrotask(() => r(i))).then((x) => { order.push(x, -x); });
          }
        };
        const result = (n, mode) => {
          const seen = order.filter((x) => x > 0), sum = order.reduce((a, b) => a + b, 0);
          const sorted = mode === "mixed" || seen.every((x, i) => x === i + 1);
          return [seen.length === n, sorted, mode === "plain" || mode === "then" ? sum === n * (n + 1) / 2 : sum === 0].join();
        };
        """

    @Test("queues with more than 255 tasks run all tasks in order (interpreter, AOT with UBSan, JIT, GC stress)")
    func longQueues() throws {
        let bytecode = try JSCompiler.compile(Self.script, moduleName: "microtasks.js")
        let aotLib = try ClangAOTDriver.compileAndLoad(bytecode, ubsan: true)
        defer { withExtendedLifetime(aotLib) {} }
        for run in ["interpreter", "small nursery", "GC stress", "JIT", "AOT"] {
            let vm = JSVM(nurseryBytes: run == "small nursery" ? 4096 : 1 << 20, oldSemiSpaceBytes: 8 << 20)
            vm.heap.gcStress = run == "GC stress"
            vm.jitEnabled = run == "JIT"
            let loaded = try vm.loadModule(bytecode, sourceURL: "microtasks.js")
            if run == "AOT" { try vm.registerAOTModule(aotLib.modulePointer, for: loaded) }
            _ = try vm.run(loaded)
            for mode in ["plain", "then", "async", "nested", "mixed"] {
                for count in [1, 254, 255, 256, 257, 510, 511, 1200] {
                    _ = try vm.evaluate("start(\(count), '\(mode)')")
                    // The limit ends a drain in the middle of the queue. The next call continues there.
                    if count % 2 == 0 { _ = try vm.drainMicrotasks(maxTasks: 200) }
                    #expect(try vm.drainMicrotasks())
                    #expect(!vm.hasPendingMicrotasks)
                    let result = vm.readString(try vm.evaluate("result(\(count), '\(mode)')"))
                    #expect(result == "true,true,true", "\(run), \(mode), \(count) tasks")
                }
            }
        }
    }
}
