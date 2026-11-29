/// Unified diff markers are ASCII bytes, even when the source starts with a combining mark.
package enum UnifiedDiffMarker: UInt8 {
    case context = 0x20
    case addition = 0x2B
    case deletion = 0x2D
    case annotation = 0x5C

    package init?(_ line: some StringProtocol) {
        guard let byte = line.utf8.first else { return nil }
        self.init(rawValue: byte)
    }
}

/// Tracks the remaining old and new lines in a unified diff hunk.
package struct UnifiedDiffHunk: Equatable, Sendable {
    private var oldRemaining = 0
    private var newRemaining = 0

    package init() {}

    package var hasRemainingLines: Bool { oldRemaining > 0 || newRemaining > 0 }

    package mutating func consume(_ line: String) {
        switch UnifiedDiffMarker(line) {
        case .context:
            if oldRemaining > 0 { oldRemaining -= 1 }
            if newRemaining > 0 { newRemaining -= 1 }
        case .addition:
            if newRemaining > 0 { newRemaining -= 1 }
        case .deletion:
            if oldRemaining > 0 { oldRemaining -= 1 }
        case .annotation:
            break
        default:
            oldRemaining = 0
            newRemaining = 0
            guard line.utf8.starts(with: "@@ ".utf8) else { return }
            let fields = line.split(maxSplits: 4) { $0 == " " || $0 == "\r" }
            guard fields.count >= 4, fields[3] == "@@",
                  let oldCount = Self.count(in: fields[1], sign: "-"),
                  let newCount = Self.count(in: fields[2], sign: "+") else { return }
            oldRemaining = oldCount
            newRemaining = newCount
        }
    }

    private static func count(in range: Substring, sign: Character) -> Int? {
        guard range.first == sign else { return nil }
        let numbers = range.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard let start = numbers.first.flatMap({ Int($0) }), start >= 0 else { return nil }
        if numbers.count == 1 { return 1 }
        guard numbers.count == 2, let count = Int(numbers[1]), count >= 0 else { return nil }
        return count
    }
}
