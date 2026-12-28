/// Shows where `actual` differs from `expected`: the line number and the text around the first
/// difference. Returns nil when they are equal. The tests with long expected strings use this, so
/// that the log of a failed CI run shows what was wrong.
func textDifference(_ actual: String?, _ expected: String) -> String? {
    guard let actual else { return "the result is not a string" }
    if Array(actual.utf8) == Array(expected.utf8) { return nil }
    let actualLines = actual.split(separator: "\n", omittingEmptySubsequences: false)
    let expectedLines = expected.split(separator: "\n", omittingEmptySubsequences: false)
    for (index, (a, e)) in zip(actualLines, expectedLines).enumerated() where Array(a.utf8) != Array(e.utf8) {
        let a = Array(a.unicodeScalars), e = Array(e.unicodeScalars)
        let common = zip(a, e).prefix { $0 == $1 }.count
        func excerpt(_ line: [Unicode.Scalar]) -> String {
            line[max(0, common - 60)..<min(line.count, common + 100)].map { $0.escaped(asASCII: true) }.joined()
        }
        return "line \(index + 1), character \(common + 1): got «\(excerpt(a))», expected «\(excerpt(e))»"
    }
    return "got \(actualLines.count) lines, expected \(expectedLines.count)"
}
