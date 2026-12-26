import Foundation

extension GitClient {
    /// Unified file lines, including all unchanged lines, for the selected side of the index.
    public func compareInContext(worktree: URL, change: FileChange, staged: Bool) async throws -> FileComparison? {
        guard !change.isConflicted, !change.isSubmodule else { return nil }
        if change.kind == .untracked && !staged {
            let arguments = Self.comparisonArguments("diff") + ["--no-index", "--", "/dev/null", "./" + change.path]
            let patch = try await run(arguments, in: worktree, acceptableExitCodes: [0, 1])
            if patch.exitCode == 1 && patch.stdout.isEmpty && !patch.stderr.isEmpty {
                throw GitError.commandFailed(GitFailure(
                    arguments: arguments,
                    workingDirectory: worktree.path,
                    exitCode: patch.exitCode,
                    stdout: patch.stdoutText,
                    stderr: patch.stderrText
                ))
            }
            return try await fileComparison(patch, in: worktree, unchangedBlob: nil)
        }

        let status = staged ? change.indexStatus : change.worktreeStatus
        let paths = Self.comparisonPaths(change.path, originalPath: change.originalPath, status: status)
        var arguments = Self.comparisonArguments("diff") + Self.renameOptions(for: status)
        if staged { arguments.append("--cached") }
        let patch = try await run(arguments + ["--"] + paths, in: worktree)
        // When only metadata changed, the two sides have identical text. Read the
        // index so the result stays on the requested side even with later local edits.
        let indexPath = staged ? change.path : paths[0]
        return try await fileComparison(patch, in: worktree, unchangedBlob: ":\(indexPath)")
    }

    /// Unified file lines for a commit, using the same first parent as the commit inspector.
    public func compareInContext(worktree: URL, hash: String, change: CommitFileChange) async throws -> FileComparison? {
        let paths = Self.comparisonPaths(change.path, originalPath: change.originalPath, status: change.status)
        let patch = try await run(
            Self.comparisonArguments("show")
                + ["--first-parent", "--root", "--format="]
                + Self.renameOptions(for: change.status)
                + [hash, "--"] + paths,
            in: worktree
        )
        return try await fileComparison(patch, in: worktree, unchangedBlob: "\(hash):\(change.path)")
    }

    /// Compare two file snapshots without reading or updating the user's worktree.
    func compareInContext(original: Data, updated: Data, file: PullRequestFile) async throws -> FileComparison? {
        // GitHub can use a different merge base for a PR than for a compare URL.
        // Check the snapshots against the review's numbered lines before showing them.
        if let reviewPatch = file.patch, !reviewPatch.isEmpty {
            let review = Self.parseComparisonPatch(reviewPatch).lines
            let oldLines = Self.blobLines(original)
            let newLines = Self.blobLines(updated)
            guard review.allSatisfy({ line in
                let text = line.text.utf8.dropFirst()
                if let old = line.oldNumber,
                   (!oldLines.indices.contains(old - 1) || !oldLines[old - 1].utf8.elementsEqual(text)) {
                    return false
                }
                if let new = line.newNumber,
                   (!newLines.indices.contains(new - 1) || !newLines[new - 1].utf8.elementsEqual(text)) {
                    return false
                }
                return true
            }) else { throw GitHubError.pullRequestComparisonMismatch }
        }

        if original == updated {
            guard file.additions == 0, file.deletions == 0 else { throw GitHubError.pullRequestComparisonMismatch }
            return Self.unchangedComparison(updated)
        }

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("GitTrees-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        try original.write(to: directory.appendingPathComponent("original"))
        try updated.write(to: directory.appendingPathComponent("updated"))

        let arguments = Self.comparisonArguments("diff") + ["--no-index", "--", "original", "updated"]
        let patch = try await run(arguments, in: directory, acceptableExitCodes: [0, 1])
        if patch.exitCode == 1 && patch.stdout.isEmpty && !patch.stderr.isEmpty {
            throw GitError.commandFailed(GitFailure(
                arguments: arguments, workingDirectory: directory.path, exitCode: patch.exitCode,
                stdout: patch.stdoutText, stderr: patch.stderrText
            ))
        }
        guard let comparison = try await fileComparison(patch, in: directory, unchangedBlob: nil) else { return nil }
        var additions = 0
        var deletions = 0
        for line in comparison.lines {
            switch UnifiedDiffMarker(line.text) {
            case .addition: additions += 1
            case .deletion: deletions += 1
            default: break
            }
        }
        guard additions == file.additions, deletions == file.deletions else {
            throw GitHubError.pullRequestComparisonMismatch
        }
        return comparison
    }

    private static func comparisonArguments(_ command: String) -> [String] {
        // Git's maximum unified context covers the entire patchable file. Keep the
        // blank-line prefix so an unchanged empty line survives parsing.
        ["--literal-pathspecs", "-c", "diff.suppressBlankEmpty=false", command,
         "--no-color", "--no-ext-diff", "--no-textconv", "--word-diff=none",
         "--patch", "--unified=\(Int32.max)", "--no-relative", "--ignore-submodules=all"]
    }

    private static func comparisonPaths(_ path: String, originalPath: String?, status: FileChange.Status) -> [String] {
        if let originalPath, status == .renamed || status == .copied {
            return [originalPath, path]
        }
        return [path]
    }

    private static func renameOptions(for status: FileChange.Status) -> [String] {
        switch status {
        case .renamed: ["-M"]
        case .copied: ["-C", "--find-copies-harder", "--diff-filter=C"]
        default: ["--no-renames"]
        }
    }

    /// Extract file lines using the old and new offsets from each hunk header.
    /// An empty comparison represents an empty text file; nil means text is unavailable.
    private func fileComparison(_ patch: GitResult, in worktree: URL, unchangedBlob: String?) async throws -> FileComparison? {
        let text = patch.stdoutText
        let parsed = Self.parseComparisonPatch(text)
        if !parsed.lines.isEmpty { return FileComparison(lines: parsed.lines) }
        if parsed.isBinary { return nil }
        if parsed.isEmptyAdditionOrDeletion || unchangedBlob == nil { return FileComparison(lines: []) }
        guard !text.isEmpty, let unchangedBlob else { return nil }

        let blob = try await run(["cat-file", "blob", unchangedBlob], in: worktree)
        return Self.unchangedComparison(blob.stdout)
    }

    private static func parseComparisonPatch(
        _ patch: String
    ) -> (lines: [FileComparison.Line], isBinary: Bool, isEmptyAdditionOrDeletion: Bool) {
        var oldNumber: Int?
        var newNumber: Int?
        var lines: [FileComparison.Line] = []
        var isBinary = false
        var isEmptyAdditionOrDeletion = false
        let text = patch.replacingOccurrences(of: "\r\n", with: "\n")
        for line in text.split(separator: "\n") {
            if line.hasPrefix("diff --git ") {
                oldNumber = nil
                newNumber = nil
            } else if line.hasPrefix("@@ ") {
                let ranges = line.split(separator: " ", maxSplits: 3)
                if ranges.count >= 3 {
                    oldNumber = Self.hunkStart(ranges[1])
                    newNumber = Self.hunkStart(ranges[2])
                }
            } else if let old = oldNumber, let new = newNumber {
                switch UnifiedDiffMarker(line) {
                case .context:
                    lines.append(.init(text: String(line), oldNumber: old, newNumber: new))
                    oldNumber = old + 1
                    newNumber = new + 1
                case .addition:
                    lines.append(.init(text: String(line), oldNumber: nil, newNumber: new))
                    newNumber = new + 1
                case .deletion:
                    lines.append(.init(text: String(line), oldNumber: old, newNumber: nil))
                    oldNumber = old + 1
                case .annotation:
                    lines.append(.init(text: String(line), oldNumber: nil, newNumber: nil))
                default:
                    break
                }
            } else if line.hasPrefix("Binary files ") {
                isBinary = true
            } else if line.hasPrefix("new file mode ") || line.hasPrefix("deleted file mode ") {
                isEmptyAdditionOrDeletion = true
            }
        }
        return (lines, isBinary, isEmptyAdditionOrDeletion)
    }

    private static func unchangedComparison(_ blob: Data) -> FileComparison? {
        // Git uses a NUL in the first 8,000 bytes to recognize binary blobs.
        guard !blob.prefix(8_000).contains(0) else { return nil }
        return FileComparison(lines: blobLines(blob).enumerated().map { index, line in
            .init(text: " " + line, oldNumber: index + 1, newNumber: index + 1)
        })
    }

    private static func blobLines(_ blob: Data) -> [Substring] {
        var contents = String(decoding: blob, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        guard !contents.isEmpty else { return [] }
        if contents.hasSuffix("\n") { contents.removeLast() }
        return contents.split(separator: "\n", omittingEmptySubsequences: false)
    }

    private static func hunkStart(_ range: Substring) -> Int? {
        guard let start = Int32(range.dropFirst().prefix { $0 != "," }), start >= 0 else { return nil }
        return Int(start)
    }
}
