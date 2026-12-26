import Foundation
import Testing
@testable import GitTreesCore

@Suite(
    "Compare in Context",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct FileComparisonTests {
    @Test("Side-by-side rows pair replacements and leave gaps for unmatched lines and notes")
    func sideBySideAlignment() {
        let comparison = FileComparison(lines: [
            .init(text: " start", oldNumber: 1, newNumber: 1),
            .init(text: "-old", oldNumber: 2, newNumber: nil),
            .init(text: "+new", oldNumber: nil, newNumber: 2),
            .init(text: "+extra", oldNumber: nil, newNumber: 3),
            .init(text: " middle", oldNumber: 3, newNumber: 4),
            .init(text: "-deleted", oldNumber: 4, newNumber: nil),
            .init(text: " ending", oldNumber: 5, newNumber: 5),
            .init(text: "-before", oldNumber: 6, newNumber: nil),
            .init(text: "\\ No newline at end of file", oldNumber: nil, newNumber: nil),
            .init(text: "+after", oldNumber: nil, newNumber: 6)
        ])
        let aligned = comparison.sideBySide
        #expect(aligned.changeRows == [1, 4, 6])
        #expect(aligned.original.map(\.oldNumber) == [1, 2, nil, 3, 4, 5, 6, nil])
        #expect(aligned.updated.map(\.newNumber) == [1, 2, 3, 4, nil, 5, 6, nil])
        #expect(aligned.original.map(\.text) == [
            " start", "-old", " ", " middle", "-deleted", " ending", "-before", "\\ No newline at end of file"
        ])
        #expect(aligned.updated.map(\.text) == [
            " start", "+new", "+extra", " middle", " ", " ending", "+after", " "
        ])
    }

    @Test("PR snapshots add context outside a partial review patch and reject a mismatched original")
    func comparePullRequestSnapshots() async throws {
        let client = GitClient()
        let original = Data("start\nold\nmiddle\nend\n".utf8)
        let updated = Data("start\nnew\nextra\nmiddle\nfinish\n".utf8)
        let file = PullRequestFile(
            filename: "review.txt", previousFilename: nil, status: "modified", additions: 3, deletions: 2,
            patch: "@@ -2 +2,2 @@\n-old\n+new\n+extra"
        )
        let comparison = try #require(try await client.compareInContext(
            original: original, updated: updated, file: file
        ))
        #expect(comparison.text == " start\n-old\n+new\n+extra\n middle\n-end\n+finish")
        #expect(comparison.sideBySide.original.map(\.oldNumber) == [1, 2, nil, 3, 4])
        #expect(comparison.sideBySide.updated.map(\.newNumber) == [1, 2, 3, 4, 5])

        let failure = await #expect(throws: GitHubError.self) {
            try await client.compareInContext(original: updated, updated: updated, file: file)
        }
        guard case .pullRequestComparisonMismatch? = failure else {
            Issue.record("Expected the comparison to reject mismatched snapshots")
            return
        }
    }

    @Test("A comparison includes the entire file and uses the selected side of the index")
    func workspaceAndCommitComparison() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        let path = "notes[1].txt"
        // With a pathspec interpretation, Git would show this other file instead.
        try fixture.write("unrelated\n", to: "notes1.txt")
        var lines = (1...40).map { "line \($0)" }
        lines[5] = ""
        lines[20] = "-- original"
        try fixture.write(lines.joined(separator: "\r\n"), to: path)
        try await fixture.git(["add", "--all"])
        try await fixture.git(["commit", "-qm", "Baseline"])

        lines[20] = "++ staged"
        try fixture.write(lines.joined(separator: "\r\n"), to: path)
        try await fixture.git(["--literal-pathspecs", "add", "--", path])
        let worktreeLine = "\u{0301}worktree"
        lines[20] = worktreeLine
        lines.insert("extra line", at: 21)
        try fixture.write(lines.joined(separator: "\r\n"), to: path)
        let change = try #require(try await fixture.client.statusSummary(worktree: fixture.repository)
            .changes.first { $0.path == path })
        let staged = try #require(try await fixture.client.compareInContext(
            worktree: fixture.repository, change: change, staged: true
        ))
        let unstaged = try #require(try await fixture.client.compareInContext(
            worktree: fixture.repository, change: change, staged: false
        ))

        #expect(staged.text.hasPrefix(" line 1\n"))
        #expect(staged.text.hasSuffix(" line 40\n\\ No newline at end of file"))
        #expect(staged.text.contains(" line 5\n \n line 7"))
        #expect(staged.text.contains("--- original\n+++ staged"))
        #expect(unstaged.text.contains("-++ staged\n+\(worktreeLine)"))
        #expect(!unstaged.text.contains("-- original"))
        #expect(Array(unstaged.lines.dropFirst(20).prefix(4)) == [
            .init(text: "-++ staged", oldNumber: 21, newNumber: nil),
            .init(text: "+\(worktreeLine)", oldNumber: nil, newNumber: 21),
            .init(text: "+extra line", oldNumber: nil, newNumber: 22),
            .init(text: " line 22", oldNumber: 22, newNumber: 23)
        ])
        #expect(unstaged.sideBySide.changeRows == [20])
        #expect(unstaged.sideBySide.updated[20].text == "+\(worktreeLine)")
        #expect(staged.lines.last == .init(text: "\\ No newline at end of file", oldNumber: nil, newNumber: nil))

        try await fixture.git(["commit", "-qm", "Change middle of file"])
        let detail = try await fixture.client.commitDetail(worktree: fixture.repository, hash: "HEAD")
        let committed = try #require(detail.files.first { $0.path == path })
        let comparison = try await fixture.client.compareInContext(
            worktree: fixture.repository, hash: detail.hash, change: committed
        )
        #expect(comparison == staged)
    }

    @Test("Renames preserve unchanged lines and a pure rename reads the correct snapshot")
    func renames() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        var lines = (1...20).map { "line \($0)" }
        try fixture.write(lines.joined(separator: "\n") + "\n", to: "old.txt")
        try await fixture.git(["add", "--", "old.txt"])
        try await fixture.git(["commit", "-qm", "Add original"])
        try await fixture.git(["mv", "old.txt", "moved.txt"])
        lines[9] = "edited"
        try fixture.write(lines.joined(separator: "\n") + "\n", to: "moved.txt")
        try await fixture.git(["add", "--", "moved.txt"])
        try await fixture.git(["commit", "-qm", "Rename and edit"])
        let detail = try await fixture.client.commitDetail(worktree: fixture.repository, hash: "HEAD")
        let rename = try #require(detail.files.first)
        #expect(rename.status == .renamed)
        let edited = try #require(try await fixture.client.compareInContext(
            worktree: fixture.repository, hash: detail.hash, change: rename
        ))
        #expect(edited.text.hasPrefix(" line 1\n"))
        #expect(edited.text.contains("-line 10\n+edited"))
        #expect(edited.text.hasSuffix(" line 20"))

        try await fixture.git(["mv", "moved.txt", "final.txt"])
        try fixture.write("later unstaged content\n", to: "final.txt")
        let stagedRename = try #require(try await fixture.client.statusSummary(worktree: fixture.repository)
            .stagedChanges.first)
        #expect(stagedRename.indexStatus == .renamed)
        let comparison = try await fixture.client.compareInContext(
            worktree: fixture.repository, change: stagedRename, staged: true
        )
        #expect(comparison?.lines == lines.enumerated().map { index, line in
            .init(text: " " + line, oldNumber: index + 1, newNumber: index + 1)
        })
    }

    @Test("A staged copy shows the copied text even when the source was also edited")
    func stagedCopy() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        try await fixture.git(["config", "status.renames", "copies"])
        try fixture.write("hello\n", to: "copy.md")
        try fixture.write("hello\nsource edit\n", to: "README.md")
        try await fixture.git(["add", "--all"])
        let copy = try #require(try await fixture.client.statusSummary(worktree: fixture.repository)
            .stagedChanges.first { $0.path == "copy.md" })
        #expect(copy.indexStatus == .copied)
        let comparison = try await fixture.client.compareInContext(
            worktree: fixture.repository, change: copy, staged: true
        )
        #expect(comparison?.text == " hello")
    }

    @Test("New and deleted files show their text, while binary changes report no text")
    func additionsDeletionsAndBinaryFiles() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        try fixture.write("created\n\nnew line\n", to: "-")
        try fixture.write("", to: "empty")
        try Data([0, 1, 2]).write(to: fixture.repository.appendingPathComponent("binary"))
        try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("README.md"))
        let status = try await fixture.client.statusSummary(worktree: fixture.repository)

        let expected: [(String, [FileComparison.Line]?)] = [
            ("-", [
                .init(text: "+created", oldNumber: nil, newNumber: 1),
                .init(text: "+", oldNumber: nil, newNumber: 2),
                .init(text: "+new line", oldNumber: nil, newNumber: 3)
            ]),
            ("empty", []),
            ("binary", nil),
            ("README.md", [.init(text: "-hello", oldNumber: 1, newNumber: nil)])
        ]
        for (path, lines) in expected {
            let change = try #require(status.changes.first { $0.path == path })
            let comparison = try await fixture.client.compareInContext(
                worktree: fixture.repository, change: change, staged: false
            )
            #expect(comparison?.lines == lines)
        }
    }

    @Test("Root commits show additions and merge commits compare against their first parent")
    func rootAndMergeCommits() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.client.commitDetail(worktree: fixture.repository, hash: "HEAD")
        let readme = try #require(root.files.first { $0.path == "README.md" })
        let rootComparison = try await fixture.client.compareInContext(
            worktree: fixture.repository, hash: root.hash, change: readme
        )
        #expect(rootComparison?.text == "+hello")

        try await fixture.git(["switch", "-c", "topic"])
        try fixture.write("hello\nfrom topic\n", to: "README.md")
        try await fixture.git(["commit", "-qam", "Edit README on topic"])
        try await fixture.git(["switch", "main"])
        try await fixture.git(["merge", "--no-ff", "--no-edit", "topic"])
        let merge = try await fixture.client.commitDetail(worktree: fixture.repository, hash: "HEAD")
        let mergedReadme = try #require(merge.files.first { $0.path == "README.md" })
        let mergeComparison = try await fixture.client.compareInContext(
            worktree: fixture.repository, hash: merge.hash, change: mergedReadme
        )
        #expect(mergeComparison?.text == " hello\n+from topic")
    }
}
