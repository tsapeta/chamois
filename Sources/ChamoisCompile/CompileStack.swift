import ChamoisCore
import Foundation

/// Stack protection for the compiler.
///
/// The parser, the lowering passes, and the code generator recurse once per nesting level of the
/// source. In debug builds some of these functions use 15 to 20 KiB of stack, so about six nested
/// JS functions can fill the 512 KiB stack of a secondary thread (for example a GCD or Swift
/// Testing thread). The parser and the code generator check a `StackGuard`, which throws a compile
/// error before the stack overflows. `CompileStack.run` then compiles again on a thread with a
/// large stack. Most sources compile on the first try, so they do not pay for a new thread.
enum CompileStack {
    /// The stack size of a compile thread: 256 MiB of address space. Only the pages that a
    /// compile touches use memory.
    static let threadStackSize = 256 << 20

    /// Runs `body` on the current thread. When the stack runs out and the current thread has a
    /// smaller stack than `threadStackSize`, runs `body` again on a new thread with that stack.
    /// `body` must not have side effects that a second run would repeat.
    static func run<T: Sendable>(_ body: @escaping @Sendable (StackGuard) throws -> T) throws -> T {
        let stack = StackGuard()
        if !stack.isExhausted {
            let result = Result { try body(stack) }
            if !stack.tripped { return try result.get() }
        }
        if StackGuard.stackSize() >= UInt(threadStackSize) { throw StackGuard.error }

        let box = ResultBox<T>()
        let ran = ChamoisPlatform.runOnLargeStack(stackBytes: threadStackSize) {
            let bigStack = StackGuard()
            let result = Result { try body(bigStack) }
            // The parser catches some errors to try another parse. A run whose guard tripped
            // never returns a result, even when an error was caught on the way out.
            box.result = bigStack.tripped ? .failure(StackGuard.error) : result
        }
        guard ran, let finalResult = box.result else {
            throw StackGuard.error
        }
        return try finalResult.get()
    }

    /// Written once by the compile thread before it signals, read by the caller after the wait.
    private final class ResultBox<T>: @unchecked Sendable {
        var result: Result<T, any Error>?
    }
}

/// Throws before the stack of the current thread overflows. Create it on the thread that uses it.
/// It is a class so that the parser's copies of itself (for backtracking) share one `tripped` flag.
final class StackGuard {
    static let message = "Maximum call stack size exceeded: the code is nested too deeply"
    static let error = CompileError.codegenError(message)

    /// The lowest stack address that a check accepts.
    private let limit: UInt
    /// The lowest stack address that a check of the parser accepts. Most passes that visit the tree
    /// after the parser have no check, so they rely on the depth that the parser accepted. In debug
    /// builds they can use more stack for one nesting level than the parser (about 20 KiB against
    /// 14 KiB for `a ** b ** c`, and more for nested arrow functions).
    private let parserLimit: UInt
    /// Set by the first check that fails. All later checks fail too.
    private(set) var tripped = false

    init() {
        let (low, size) = Self.stackBounds()
        // In debug builds, parser frames (parseModule, parseClassTail, parseForStmt,
        // parseObjectLiteral) reach 28-72 KiB each, so a chain between two checks can exceed
        // 128 KiB and overflow a 512 KiB secondary thread (GCD / Swift Testing). Require a full
        // 1 MiB reserve in debug builds (sending small-stack threads straight to the large-stack
        // worker), and half the stack (capped at 1 MiB) in release builds.
        #if DEBUG
        let reserve: UInt = 1 << 20
        #else
        let reserve: UInt = min(1 << 20, size / 2)
        #endif
        let (sum, overflow) = low.addingReportingOverflow(reserve)
        limit = overflow ? UInt.max : sum
        #if DEBUG
        let address = Self.currentAddress()
        parserLimit = address > limit ? address - (address - limit) / 4 : limit
        #else
        parserLimit = limit
        #endif
    }

    /// True when less than the reserve is left, or when an earlier check failed.
    @inline(__always)
    var isExhausted: Bool { isBelow(limit) }

    /// The same check for the functions of the parser.
    @inline(__always)
    var isExhaustedForParser: Bool { isBelow(parserLimit) }

    @inline(__always)
    private func isBelow(_ limit: UInt) -> Bool {
        if tripped || Self.currentAddress() < limit {
            tripped = true
            return true
        }
        return false
    }

    @inline(__always)
    func check() throws {
        if isExhausted { throw Self.error }
    }

    /// True when functions that recurse once for each level of a syntax tree have enough stack for it.
    /// A loop of the parser can make a deep tree without recursion of its own (`a + b + c + ...`),
    /// and most functions that visit a tree have no check. This looks at the stack every 256 levels.
    @inline(__always)
    func hasRoom(operators: Int) -> Bool {
        operators & 255 != 0 || hasRoom(bytes: UInt(operators) * Self.bytesPerOperator)
    }

    /// The same check for a chain of property reads and calls (`a.b().c()`), which needs more stack
    /// for each link in debug builds (up to 22 KiB for a method call).
    @inline(__always)
    func hasRoom(links: Int) -> Bool {
        links & 63 != 0 || hasRoom(bytes: UInt(links) * Self.bytesPerLink)
    }

    #if DEBUG
    private static let bytesPerOperator: UInt = 8 << 10
    private static let bytesPerLink: UInt = 24 << 10
    #else
    private static let bytesPerOperator: UInt = 1 << 10
    private static let bytesPerLink: UInt = 1 << 10
    #endif

    private func hasRoom(bytes: UInt) -> Bool {
        let address = Self.currentAddress()
        if address < limit || address - limit < bytes { tripped = true }
        return !tripped
    }

    static func stackSize() -> UInt { stackBounds().size }

    private static func stackBounds() -> (low: UInt, size: UInt) {
        if let bounds = ChamoisPlatform.currentThreadStackBounds() {
            return bounds
        }
        // Conservative fallback if OS stack bounds query is unavailable.
        let cur = currentAddress()
        let fallbackSize: UInt = 512 << 10
        return (cur > fallbackSize ? cur - fallbackSize : 0, fallbackSize)
    }

    @inline(__always)
    private static func currentAddress() -> UInt {
        var marker: UInt8 = 0
        return withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
    }
}
