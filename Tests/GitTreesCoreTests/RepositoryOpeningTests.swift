import Foundation
import Observation
import os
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

    @Test("activation during startup keeps the initial load and its selected worktree")
    func activationDuringInitialLoad() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        let linked = fixture.worktreeRoot("topic")
        try await fixture.git(["worktree", "add", "-qb", "topic", linked.path])

        let wrapper = fixture.root.appendingPathComponent("delayed-git")
        let script = """
        #!/bin/sh
        root="${0%/*}"
        case " $* " in
            *" for-each-ref "*"%(worktreepath)"*)
                printf 'branches\\n' >> "$root/reads"
                attempts=0
                while [ ! -e "$root/release" ] && [ "$attempts" -lt 200 ]; do
                    /bin/sleep 0.05
                    attempts=$((attempts + 1))
                done
                ;;
        esac
        exec /usr/bin/git "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let defaultsName = "com.gittrees.opening-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let preferences = PreferencesService(defaults: defaults)
        preferences.gitExecutablePath = wrapper.path
        preferences.autoFetchOnActivation = false
        let service = RepositoryService(preferences: preferences)

        let reads = fixture.root.appendingPathComponent("reads")
        let release = fixture.root.appendingPathComponent("release")
        let opening = Task { await service.open(directory: linked, until: .allWorktrees) }
        defer {
            try? Data().write(to: release)
            opening.cancel()
            service.closeRepository()
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: reads.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(FileManager.default.fileExists(atPath: reads.path))
        #expect(service.isLoadingRepository)

        service.refreshOnWindowActivation()
        try await Task.sleep(for: .milliseconds(400))
        try Data().write(to: release)
        await opening.value

        #expect(try String(contentsOf: reads, encoding: .utf8) == "branches\n")
        #expect(service.selectedWorktree?.branchName == "topic")
        #expect(service.worktreeStatusRevision == 1)
        #expect(service.dirtyStates.count == 2)
        #expect(!service.isLoadingRepository)

        // Block branch enumeration again. The visible checkout should still
        // pick up IDE edits before the repository-wide reads finish.
        try FileManager.default.removeItem(at: release)
        try fixture.write("external edit\n", to: "README.md", in: linked)
        let revision = service.graphRevision
        service.refreshOnWindowActivation()
        service.refreshOnWindowActivation()
        for _ in 0..<200 where service.worktreeStatusRevision == 1 || !service.isRefreshing {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(service.status.unstagedChanges.map(\.path) == ["README.md"])
        #expect(service.graphRevision == revision)
        #expect(service.isRefreshing)
        try Data().write(to: release)
        for _ in 0..<200 where service.isRefreshing {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(service.graphRevision == revision + 1)
        #expect(service.worktreeStatusRevision == 2)
    }

    @Test("Activation picks up edits without rebuilding unchanged lists and still detects new refs")
    func quietActivation() async throws {
        let fixture = try await GitClientIntegrationTests.Fixture()
        defer { fixture.cleanUp() }
        let name = "com.gittrees.activation.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = PreferencesService(defaults: defaults)
        preferences.autoFetchOnActivation = false
        preferences.gitHubExecutablePath = "/usr/bin/false"
        let service = RepositoryService(preferences: preferences)
        defer { service.closeRepository() }
        await service.open(directory: fixture.repository, until: .allWorktrees)
        let main = try #require(service.selectedWorktree)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = service.branches
            _ = service.worktrees
            _ = service.showsRefreshProgress
        } onChange: {
            changed.withLock { $0 = true }
        }

        try fixture.write("edited\n", to: "README.md")
        service.refreshOnWindowActivation()
        for _ in 0..<500 where service.isDirty(main) != true || service.isRefreshing {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(service.isDirty(main) == true)
        #expect(service.status.unstagedChanges.map(\.path) == ["README.md"])
        #expect(service.worktreeStatusRevision == 2)
        #expect(!changed.withLock { $0 })

        try await fixture.git(["update-ref", "refs/remotes/origin/feature", "HEAD"])
        service.refreshOnWindowActivation()
        for _ in 0..<500 where service.remoteBranches.isEmpty || service.worktreeStatusRevision < 3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(service.remoteBranches.map(\.name) == ["origin/feature"])
        #expect(service.hasMergeCandidates)
        #expect(changed.withLock { $0 })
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
