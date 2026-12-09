import Foundation
import Testing
@testable import GitTreesCore

@MainActor
@Suite(
    "Repository opening",
    .enabled(if: FileManager.default.isExecutableFile(atPath: GitProcessRunner.defaultExecutablePath))
)
struct RepositoryOpeningTests {
    enum DirectoryKind: String, CaseIterable {
        case overlappingSibling, nestedWorktree, subdirectory, symlink
    }

    @Test("opening a directory selects its own checkout", arguments: DirectoryKind.allCases)
    func selectsOpenedCheckout(kind: DirectoryKind) async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }

        let linked = switch kind {
        case .overlappingSibling: fixture.worktreeRoot(fixture.repository.lastPathComponent + "-topic")
        case .nestedWorktree: fixture.repository.appendingPathComponent("topic", isDirectory: true)
        case .subdirectory: fixture.worktreeRoot("topic checkout ")
        case .symlink: fixture.worktreeRoot("topic checkout")
        }
        try await fixture.git(["worktree", "add", "-qb", "topic", linked.path])

        let directory: URL
        switch kind {
        case .overlappingSibling, .nestedWorktree:
            directory = linked
        case .subdirectory:
            directory = linked.appendingPathComponent("src", isDirectory: true)
        case .symlink:
            directory = fixture.repository.appendingPathComponent("alias", isDirectory: true)
            try FileManager.default.createSymbolicLink(
                at: directory, withDestinationURL: linked.appendingPathComponent("src", isDirectory: true)
            )
        }

        let defaultsName = "com.gittrees.opening-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        let service = RepositoryService(preferences: PreferencesService(defaults: defaults))
        defer {
            service.closeRepository()
            defaults.removePersistentDomain(forName: defaultsName)
        }

        await service.open(directory: directory)

        let selected = try #require(service.selectedWorktree)
        #expect(selected.path.resolvingSymlinksInPath().path == linked.resolvingSymlinksInPath().path)
        #expect(selected.branchName == "topic")
    }

    @Test("discovery rejects a directory outside its configured worktree")
    func rejectsDirectoryOutsideConfiguredWorktree() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }

        let checkout = fixture.worktreeRoot("separate checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        try await fixture.git(["config", "core.worktree", checkout.path])

        do {
            _ = try await fixture.client.discoverRepository(at: fixture.repository)
            Issue.record("Expected discovery to reject the directory outside the configured worktree")
        } catch GitError.notARepository(let path) {
            #expect(path == fixture.repository.path)
        }
    }

    @Test("opening a bare repository selects its bare entry, and opening its linked worktree selects the checkout")
    func opensBareRepositoryAndLinkedCheckout() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }

        let bare = fixture.worktreeRoot("bare.git")
        let linked = fixture.worktreeRoot("bare.git-topic")
        try await fixture.git(["clone", "--quiet", "--bare", fixture.repository.path, bare.path])
        try await fixture.git(["worktree", "add", "-qb", "topic", linked.path], in: bare)

        let defaultsName = "com.gittrees.opening-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        let service = RepositoryService(preferences: PreferencesService(defaults: defaults))
        defer {
            service.closeRepository()
            defaults.removePersistentDomain(forName: defaultsName)
        }

        await service.open(directory: bare)
        #expect(service.repository?.isBare == true)
        #expect(service.selectedWorktree?.isBare == true)

        await service.open(directory: bare.appendingPathComponent("refs", isDirectory: true))
        #expect(service.selectedWorktree?.isBare == true)

        await service.open(directory: linked)
        #expect(service.repository?.isBare == true)
        let selected = try #require(service.selectedWorktree)
        #expect(selected.path.resolvingSymlinksInPath().path == linked.resolvingSymlinksInPath().path)
        #expect(selected.branchName == "topic")
    }
}
