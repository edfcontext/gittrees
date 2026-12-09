import Foundation
import Testing
@testable import GitTreesCore

@MainActor
@Suite("Pull request creation and recovery")
struct PullRequestCreationTests {
    private static let url = "https://github.com/example/project/pull/42"
    private static let draft = PullRequestDraft(
        title: "Update the project", body: "Draft body", base: "trunk", head: "main", isDraft: true
    )

    @Test("a failed details lookup preserves successful creation and recovery looks up the same URL")
    func recoverCreatedPullRequest() async throws {
        let git = try await GitClientIntegrationTests.Fixture()
        defer { git.cleanUp() }
        let service = try await openRepository(git)
        let worktreeID = try #require(service.selectedWorktreePath)

        let result = try #require(await service.createPullRequest(Self.draft))
        guard case .detailsUnavailable(let url, let reason) = result else {
            Issue.record("Expected successful creation with unavailable details")
            return
        }
        let createdURL = try #require(url)
        #expect(createdURL.absoluteString == Self.url)
        #expect(reason == "Details temporarily unavailable")
        #expect(service.lastError == nil)
        #expect(service.lastOperationOutput?.contains(Self.url) == true)
        #expect(try commands(in: git) == ["create", "view \(Self.url)"])

        #expect(await service.retryCreatedPullRequest(createdURL, worktreeID: worktreeID) == nil)
        #expect(service.lastError?.title == "Could Not Load Pull Request")
        service.lastError = nil

        try git.write("", to: ".git/details-ready")
        let recovered = try #require(await service.retryCreatedPullRequest(createdURL, worktreeID: worktreeID))

        #expect(recovered.url == Self.url)
        #expect(recovered.number == 42)
        #expect(service.pullRequest == recovered)
        #expect(service.lastError == nil)
        #expect(try commands(in: git) == ["create", "view \(Self.url)", "view \(Self.url)", "view \(Self.url)"])
    }

    @Test("genuine creation failure reports the create error and leaves creation available")
    func creationFailure() async throws {
        let git = try await GitClientIntegrationTests.Fixture()
        defer { git.cleanUp() }
        try git.write("", to: ".git/fail-create")
        let service = try await openRepository(git)

        #expect(await service.createPullRequest(Self.draft) == nil)

        #expect(service.lastError?.title == "Could Not Create Pull Request")
        #expect(service.lastError?.message == "Creation rejected")
        #expect(service.lastOperationOutput == nil)
        #expect(service.activeOperation == nil)
        #expect(service.canCreatePullRequest)
        #expect(try commands(in: git) == ["create"])
    }

    private func openRepository(_ git: GitClientIntegrationTests.Fixture) async throws -> RepositoryService {
        try await git.git(["remote", "add", "origin", "https://github.com/example/project.git"])
        try await git.git(["update-ref", "refs/remotes/origin/main", "HEAD"])
        try await git.git(["branch", "--set-upstream-to=origin/main"])
        // Use a local gh stand-in through the app's executable preference.
        let script = #"""
        #!/bin/sh
        case "$1 $2" in
          "--version ") echo "gh version test" ;;
          "auth status") echo "Logged in to github.com account test" ;;
          "pr create")
            echo create >> .git/gh-commands
            if [ -f .git/fail-create ]; then
              echo "Creation rejected" >&2
              exit 1
            fi
            echo "\#(Self.url)"
            ;;
          "pr view")
            [ -n "$6" ] || exit 1
            echo "view $6" >> .git/gh-commands
            if [ ! -f .git/details-ready ]; then
              echo "Details temporarily unavailable" >&2
              exit 1
            fi
            echo '{"number":42,"url":"\#(Self.url)","title":"Update the project","state":"OPEN","isDraft":true,"baseRefName":"trunk","headRefName":"main"}'
            ;;
          *) exit 1 ;;
        esac
        """#
        try git.write(script, to: "mock-gh", in: git.root)
        let executable = git.root.appendingPathComponent("mock-gh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let defaultsName = "com.gittrees.pr-creation-tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let preferences = PreferencesService(defaults: defaults)
        preferences.autoFetchOnActivation = false
        preferences.gitHubExecutablePath = executable.path
        let service = RepositoryService(preferences: preferences)
        await service.open(directory: git.repository)

        let deadline = ContinuousClock.now + .seconds(5)
        while !service.gitHubAuth.isReady && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(service.canCreatePullRequest)
        return service
    }

    private func commands(in git: GitClientIntegrationTests.Fixture) throws -> [String] {
        let log = git.repository.appendingPathComponent(".git/gh-commands")
        return try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
    }
}
