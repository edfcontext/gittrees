import Foundation

/// The local and remote commits shown when the user reviews a force push.
public struct ForcePushPlan: Sendable {
    let worktree: URL
    let sourceRef: String
    let sourceCommit: String
    let remote: String
    public let pushURL: String
    let destinationRef: String
    public let expectedCommit: String
    public let expectedSubject: String

    public var destinationName: String {
        "\(remote)/\(destinationRef.dropFirst(RefName.localPrefix.count))"
    }
}

extension GitClient {
    func forcePushPlan(worktree: URL, sourceRef: String, remote: String?) async throws -> ForcePushPlan {
        let target = try await pushDestination(worktree: worktree, sourceRef: sourceRef, remote: remote)
        let remoteName = target.remote
        let destinationRef = target.ref
        let refs = try await run([
            "for-each-ref", "--format=%(refname)%00%(objectname)%00%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref)",
            sourceRef
        ], in: worktree)
        let fields = refs.stdoutText.split(separator: "\n")
            .map { $0.components(separatedBy: "\0") }
            .first { $0.first == sourceRef }
        guard let fields, fields.count == 5 else { throw GitError.forcePushDestinationUnavailable }
        let trackingRef: String
        if fields[3] == remoteName && fields[4] == destinationRef {
            trackingRef = fields[2]
        } else {
            // Without a matching upstream only infer a lease from a standard fetch mapping.
            let prefix = "refs/remotes/\(remoteName)/"
            let mapping = "refs/heads/*:\(prefix)*"
            let fetch = try await run(["config", "--get-all", "remote.\(remoteName).fetch"], in: worktree,
                                      acceptableExitCodes: [0, 1])
            guard [mapping, "+" + mapping].contains(fetch.trimmedStdout) else {
                throw GitError.forcePushDestinationUnavailable
            }
            trackingRef = prefix + destinationRef.dropFirst(RefName.localPrefix.count)
        }
        guard trackingRef.hasPrefix(RefName.remotePrefix) else { throw GitError.forcePushDestinationUnavailable }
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
        let arguments = try await branchPushArguments(in: worktree)
        let current = try await run(["symbolic-ref", "--quiet", "HEAD"], in: worktree,
                                    acceptableExitCodes: [0, 1]).trimmedStdout
        guard current == plan.sourceRef,
              try await headCommit(worktree: worktree) == plan.sourceCommit,
              try await pushURLs(remote: plan.remote, in: worktree) == [plan.pushURL] else {
            throw GitError.forcePushSelectionChanged
        }
        let result = try await run(arguments + [
            "--force-with-lease=\(plan.destinationRef):\(plan.expectedCommit)",
            "--", plan.remote, "\(plan.sourceCommit):\(plan.destinationRef)"
        ], in: worktree)
        return result.stdoutText + result.stderrText
    }
}
