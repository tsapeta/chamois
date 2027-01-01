extension JSCompiler.FuncBuilder {
    /// The variables in scope of the code that the compiler emits now, the innermost last.
    ///
    /// Bundlers put thousands of variables into one function, so a search by name must not look at
    /// all of them. Above `linearLimit` variables a dictionary has the innermost variable of each name,
    /// and `hidden` links it to the variable with the same name that it hides.
    struct LocalTable: RandomAccessCollection {
        private var items: [JSCompiler.FuncBuilder.Local] = []
        private var innermost: [String: Int] = [:]
        private var hidden: [Int] = []
        private var isIndexed = false

        private static let linearLimit = 24

        var startIndex: Int { 0 }
        var endIndex: Int { items.count }
        var count: Int { items.count }

        /// A change must keep the name of the variable.
        subscript(i: Int) -> JSCompiler.FuncBuilder.Local {
            get { items[i] }
            _modify { yield &items[i] }
        }

        mutating func append(_ local: JSCompiler.FuncBuilder.Local) {
            items.append(local)
            if isIndexed {
                hidden.append(innermost.updateValue(items.count - 1, forKey: local.name) ?? -1)
            } else if items.count > Self.linearLimit {
                isIndexed = true
                for (i, l) in items.enumerated() {
                    hidden.append(innermost.updateValue(i, forKey: l.name) ?? -1)
                }
            }
        }

        /// Keeps the first `count` variables.
        mutating func truncate(to count: Int) {
            guard count < items.count else { return }
            if isIndexed {
                for i in stride(from: items.count - 1, through: count, by: -1) {
                    let outer = hidden.removeLast()
                    innermost[items[i].name] = outer >= 0 ? outer : nil
                }
            }
            items.removeLast(items.count - count)
        }

        /// The index of the innermost variable with this name.
        func index(of name: String) -> Int? {
            if isIndexed { return innermost[name] }
            return items.lastIndex { $0.name == name }
        }
    }
}
