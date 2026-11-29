/// A unified comparison with line numbers from the two versions of the file.
public struct FileComparison: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        /// The line including its unified diff prefix.
        public let text: String
        public let oldNumber: Int?
        public let newNumber: Int?
    }

    public let lines: [Line]

    public var text: String {
        lines.map(\.text).joined(separator: "\n")
    }

    public struct SideBySide: Sendable {
        public let original: [Line]
        public let updated: [Line]
        public let changeRows: [Int]
    }

    public var sideBySide: SideBySide {
        let gap = Line(text: " ", oldNumber: nil, newNumber: nil)
        var original: [Line] = []
        var updated: [Line] = []
        var changeRows: [Int] = []
        var removals: [Line] = []
        var additions: [Line] = []
        var originalNote: Line?
        var updatedNote: Line?
        var previousPrefix: UnifiedDiffMarker?

        func alignChange() {
            let count = max(removals.count, additions.count)
            guard count > 0 else { return }
            changeRows.append(original.count)
            for index in 0..<count {
                original.append(index < removals.count ? removals[index] : gap)
                updated.append(index < additions.count ? additions[index] : gap)
            }
            if originalNote != nil || updatedNote != nil {
                original.append(originalNote ?? gap)
                updated.append(updatedNote ?? gap)
            }
            removals.removeAll(keepingCapacity: true)
            additions.removeAll(keepingCapacity: true)
            originalNote = nil
            updatedNote = nil
        }

        for line in lines {
            let prefix = UnifiedDiffMarker(line.text)
            switch prefix {
            case .deletion:
                removals.append(line)
            case .addition:
                additions.append(line)
            case .annotation where previousPrefix == .deletion:
                originalNote = line
            case .annotation where previousPrefix == .addition:
                updatedNote = line
            default:
                alignChange()
                original.append(line)
                updated.append(line)
            }
            previousPrefix = prefix
        }
        alignChange()
        return SideBySide(original: original, updated: updated, changeRows: changeRows)
    }
}
