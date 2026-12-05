import Foundation

/// The local and remote commits shown when the user reviews a force push.
public struct ForcePushPlan: Sendable {
    let worktree: URL
    let sourceRef: String
    let sourceCommit: String
    let remote: String
    let pushURL: String
    let destinationRef: String
    public let expectedCommit: String
    public let expectedSubject: String

    public var destinationName: String {
        "\(remote)/\(destinationRef.dropFirst(RefName.localPrefix.count))"
    }
}

extension GitClient {
    func forcePushPlan(worktree: URL, sourceRef: String, remote: String?) async throws -> ForcePushPlan {
        guard sourceRef.hasPrefix(RefName.localPrefix) else { throw GitError.forcePushDestinationUnavailable }
        let sourceName = sourceRef.dropFirst(RefName.localPrefix.count)
        var arguments: [String] = []
        if let remote { arguments += ["-c", "branch.\(sourceName).pushRemote=\(remote)"] }
        let format = ["refname", "objectname", "push", "push:remotename", "push:remoteref",
                      "upstream", "upstream:remoteref"].map { "%(\($0))" }.joined(separator: "%00")
        let refs = try await run(arguments + ["for-each-ref", "--format=\(format)", sourceRef], in: worktree)
        let fields = refs.stdoutText.split(separator: "\n")
            .map { $0.components(separatedBy: "\0") }
            .first { $0.first == sourceRef }
        guard let fields, fields.count == 7, !fields[2].isEmpty, !fields[3].isEmpty,
              remote == nil || fields[3] == remote else {
            throw GitError.forcePushDestinationUnavailable
        }
        let remoteName = fields[3]
        let trackingRef = fields[2]
        let destinationRef: String
        if !fields[4].isEmpty {
            destinationRef = fields[4]
        } else if trackingRef == fields[5] {
            destinationRef = fields[6]
        } else {
            let prefix = "refs/remotes/\(remoteName)/"
            let fetch = try await run(["config", "--get-all", "remote.\(remoteName).fetch"], in: worktree,
                                      acceptableExitCodes: [0, 1])
            // Only infer the source from its name when the fetch mapping is the
            // standard heads-to-remotes mapping and there are no competing mappings.
            let mapping = "refs/heads/*:\(prefix)*"
            guard trackingRef.hasPrefix(prefix), [mapping, "+" + mapping].contains(fetch.trimmedStdout) else {
                throw GitError.forcePushDestinationUnavailable
            }
            destinationRef = RefName.localPrefix + trackingRef.dropFirst(prefix.count)
        }
        guard destinationRef.hasPrefix(RefName.localPrefix),
              trackingRef.hasPrefix(RefName.remotePrefix) else {
            throw GitError.forcePushDestinationUnavailable
        }
        let urls = try await pushURLs(remote: remoteName, in: worktree)
        let expected = try await run(
            ["rev-parse", "--verify", "--quiet", "\(trackingRef)^{commit}"],
            in: worktree, acceptableExitCodes: [0, 1]
        ).trimmedStdout
        guard urls.count == 1, let url = urls.first, !expected.isEmpty else {
            throw GitError.forcePushDestinationUnavailable
        }
        let subject = try await run(["log", "-1", "--format=%s", expected], in: worktree).trimmedStdout
        return ForcePushPlan(worktree: worktree, sourceRef: sourceRef, sourceCommit: fields[1],
                             remote: remoteName, pushURL: url, destinationRef: destinationRef,
                             expectedCommit: expected, expectedSubject: subject)
    }

    func forcePush(_ plan: ForcePushPlan) async throws -> String {
        let worktree = plan.worktree
        let current = try await run(["symbolic-ref", "--quiet", "HEAD"], in: worktree,
                                    acceptableExitCodes: [0, 1]).trimmedStdout
        guard current == plan.sourceRef,
              try await headCommit(worktree: worktree) == plan.sourceCommit,
              try await pushURLs(remote: plan.remote, in: worktree) == [plan.pushURL] else {
            throw GitError.forcePushSelectionChanged
        }
        let result = try await run([
            "push", "--no-follow-tags", "--recurse-submodules=no",
            "--force-with-lease=\(plan.destinationRef):\(plan.expectedCommit)",
            "--", plan.remote, "\(plan.sourceCommit):\(plan.destinationRef)"
        ], in: worktree)
        return result.stdoutText + result.stderrText
    }

    private func pushURLs(remote: String, in worktree: URL) async throws -> [String] {
        try await run(["remote", "get-url", "--push", "--all", "--", remote], in: worktree)
            .stdoutText.split(separator: "\n").map(String.init)
    }
}
