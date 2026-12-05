import GitTreesCore
import SwiftUI

/// The main content area: a header describing the selected worktree, then Changes,
/// History and Repository.
struct WorktreeDetailView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case changes = "Changes"
        case history = "History"
        case stashes = "Stashes"
        case branchInfo = "Repository"

        var id: String { rawValue }
    }

    @Environment(RepositoryService.self) private var service
    @Environment(PreferencesService.self) private var preferences
    @Environment(WorkspaceLauncher.self) private var launcher
    @Environment(\.scenePhase) private var scenePhase

    let worktree: Worktree
    let onRequestRemoval: (Worktree) -> Void
    let onRequestLock: (Worktree) -> Void
    let onAddRemote: () -> Void
    let onCreatePullRequest: () -> Void
    let onCreateWorktreeAtCommit: (CommitSummary) -> Void
    let onCreateReferenceAtCommit: (CreateCommitReferenceSheet.Kind, CommitSummary) -> Void
    let onShowStashRecoveryDetails: (PresentableError) -> Void

    @State private var tab: Tab = .changes
    @State private var stashToRestore: StashRestoreRequest?

    private struct StashRestoreRequest {
        let stash: Stash
        let path: URL
        let repositoryID: Repository.ID
    }

    var body: some View {
        VStack(spacing: 0) {
            WorktreeHeaderBar(
                worktree: worktree,
                onRequestRemoval: onRequestRemoval,
                onRequestLock: onRequestLock,
                onAddRemote: onAddRemote,
                onCreatePullRequest: onCreatePullRequest
            )

            Divider()

            HStack(spacing: 0) {
                Picker("View", selection: $tab) {
                    ForEach(Tab.allCases) { tab in
                        Text(label(for: tab)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!worktree.isBare && !worktree.isWorkingCopyAvailable)

                Spacer(minLength: 0)
                if let recovery = service.stashRecovery {
                    stashRecoveryMenu(recovery)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let output = service.lastOperationOutput, !output.isEmpty {
                OperationOutputBar(text: output) { service.clearOperationOutput() }
            }
        }
        .background(GitTreesUI.barBackground)
        // Re-read status when the app returns to the foreground. The service also refreshes
        // from AppKit activation notifications, but a mutation made from that detached path
        // is sometimes missed by this already-mounted view (the Changes list then stays
        // stale until a manual Refresh or a tab switch). Driving the refresh from a
        // SwiftUI-observed `scenePhase` change keeps the view in the update cycle, the way
        // the Refresh button does.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { service.refreshSelectedWorktree() }
        }
        .confirmationDialog(
            "Restore Stash in New Worktree?",
            isPresented: Binding(
                get: { stashToRestore != nil },
                set: { if !$0 { stashToRestore = nil } }
            ),
            presenting: stashToRestore
        ) { request in
            Button("Restore in New Worktree") {
                Task {
                    guard service.repository?.id == request.repositoryID else { return }
                    if await service.restoreStashInNewWorktree(request.stash, at: request.path) != nil {
                        tab = .changes
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("Restore stash \(request.stash.shortCommit) at its original commit in a detached worktree at \(request.path.path). GitTrees will keep the saved stash.")
        }
    }

    /// The tab's name, with a stash count so the user can see stashes exist without
    /// opening the tab.
    private func label(for tab: Tab) -> String {
        if tab == .changes, !service.status.conflicts.isEmpty {
            let count = service.status.conflicts.count
            return "Changes (\(count) conflict\(count == 1 ? "" : "s"))"
        }
        if tab == .stashes, !service.stashes.isEmpty {
            return "Stashes (\(service.stashes.count))"
        }
        return tab.rawValue
    }

    private func stashRecoveryMenu(_ recovery: StashRecoveryNotice) -> some View {
        Menu {
            Text(recovery.error.title)
            Text("Saved stash \(recovery.stashCommit.prefix(7)) is kept")
            Divider()
            Button("Review Changes") { reviewStashChanges() }
            Button("View Saved Stash") {
                service.selectedStashID = recovery.stashCommit
                tab = .stashes
            }
            .disabled(!service.stashes.contains { $0.commit == recovery.stashCommit })
            if let stash = service.stashes.first(where: { $0.commit == recovery.stashCommit }) {
                Button("Restore in New Worktree…") { requestStashRestore(stash) }
                    .disabled(service.activeOperation != nil)
            }
            Button("Details…") { onShowStashRecoveryDetails(recovery.error) }
            Divider()
            Button("Dismiss Recovery Notice") { service.dismissStashRecovery() }
        } label: {
            Label("Stash recovery needed", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .lineLimit(1)
        }
        .fixedSize()
        .controlSize(.small)
        .help(recovery.error.message)
    }

    private func requestStashRestore(_ stash: Stash) {
        guard let repository = service.repository else { return }
        let candidate = WorktreePathSuggester.suggestedPath(
            worktreeRoot: preferences.worktreeRoot(for: repository),
            branch: "stash-\(stash.shortCommit)"
        )
        stashToRestore = StashRestoreRequest(
            stash: stash, path: WorktreePathSuggester.availablePath(candidate), repositoryID: repository.id
        )
    }

    private func reviewStashChanges() {
        tab = .changes
        if let conflict = service.status.conflicts.first {
            service.selectedFileKeys = [WorktreeStatus.selectionKey(path: conflict.path, staged: false)]
            service.focusSelectedFile(resettingSide: true)
        }
    }

    @ViewBuilder
    private var content: some View {
        if !worktree.isBare, !worktree.isWorkingCopyAvailable {
            UnavailableWorktreeView(worktree: worktree, onRequestRemoval: onRequestRemoval)
        } else {
            switch tab {
            case .changes:
                ChangesView()
            case .history:
                HistoryView(onCreateWorktreeAtCommit: onCreateWorktreeAtCommit,
                            onCreateReferenceAtCommit: onCreateReferenceAtCommit)
            case .stashes:
                StashView(onRestoreInNewWorktree: requestStashRestore)
            case .branchInfo:
                BranchInfoView(worktree: worktree, onAddRemote: onAddRemote)
            }
        }
    }
}

/// Branch, path, cleanliness, tracking, and the remote/IDE actions.
struct WorktreeHeaderBar: View {
    @Environment(RepositoryService.self) private var service
    @Environment(PreferencesService.self) private var preferences
    @Environment(WorkspaceLauncher.self) private var launcher
    @Environment(AppCommands.self) private var commands

    let worktree: Worktree
    let onRequestRemoval: (Worktree) -> Void
    let onRequestLock: (Worktree) -> Void
    let onAddRemote: () -> Void
    let onCreatePullRequest: () -> Void

    @State private var confirmingForcePush = false
    @State private var preparingForcePush = false
    @State private var forcePushPlan: ForcePushPlan?
    @State private var showingBranchIntegration = false
    @State private var copiedPath = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: worktree.isDetached ? "arrow.triangle.branch" : "arrow.branch")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    branchTitle

                    if worktree.isMain { BadgeLabel(text: "main worktree") }
                    if worktree.isLocked {
                        BadgeLabel(text: worktree.lockReason.map { "locked · \($0)" } ?? "locked", tint: .secondary)
                    }
                    if worktree.isPrunable { BadgeLabel(text: "prunable", tint: .orange) }

                    stateBadge
                }

                HStack(spacing: 8) {
                    Text(RepositorySidebar.abbreviate(worktree.path))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .layoutPriority(-1)
                        .help(worktree.path.path)

                    pathActions

                    if let tracking = trackingText {
                        Text(tracking)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
            }
            // A long worktree path must compress rather than push the actions
            // off the end of the bar.
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)

            actions
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// The main worktree's branch is a menu: switching it is `git switch` in that
    /// directory. Linked worktrees keep a static title — they exist for one branch.
    @ViewBuilder
    private var branchTitle: some View {
        let title = worktree.branchName ?? worktree.displayName
        if worktree.isMain, worktree.isWorkingCopyAvailable {
            Menu {
                SwitchBranchMenuContent(worktree: worktree)
            } label: {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(service.isBusy(worktree))
            .help("Switch the branch checked out in the main worktree")
        } else {
            Text(title)
                .font(.headline)
                .lineLimit(1)
        }
    }

    /// Reveal-in-Finder and copy-path, sitting right next to the path so they are where
    /// the user is already looking when they want the directory itself.
    @ViewBuilder
    private var pathActions: some View {
        Button {
            launcher.reveal(worktree.path)
        } label: {
            Image(systemName: "folder")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help("Show this worktree in Finder")

        Button {
            copyPath()
        } label: {
            Image(systemName: copiedPath ? "checkmark" : "doc.on.doc")
                .foregroundStyle(copiedPath ? Color.green : Color.secondary)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help("Copy the worktree path to the clipboard")
    }

    private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(worktree.path.path, forType: .string)
        copiedPath = true
        // A brief checkmark confirms the copy, then the icon returns to normal.
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedPath = false
        }
    }

    @ViewBuilder
    private var stateBadge: some View {
        if !worktree.isBare, !worktree.isWorkingCopyAvailable {
            BadgeLabel(text: "unavailable", tint: .orange)
        } else if !service.status.conflicts.isEmpty {
            let count = service.status.conflicts.count
            BadgeLabel(text: "\(count) conflict\(count == 1 ? "" : "s")", tint: .red)
        } else if service.status.isClean {
            BadgeLabel(text: "clean", tint: .green)
        } else {
            let count = service.status.changes.count
            BadgeLabel(text: "\(count) change\(count == 1 ? "" : "s")", tint: .orange)
        }
    }

    private var trackingText: String? {
        guard worktree.isWorkingCopyAvailable else { return nil }
        guard let upstream = service.status.upstream else {
            return service.branch(for: worktree)?.hasUpstream == false ? "no upstream" : nil
        }
        var text = upstream
        var counts: [String] = []
        if let ahead = service.status.ahead, ahead > 0 { counts.append("↑\(ahead)") }
        if let behind = service.status.behind, behind > 0 { counts.append("↓\(behind)") }
        if !counts.isEmpty { text += "  " + counts.joined(separator: " ") }
        return text
    }

    private var actions: some View {
        HStack(spacing: 6) {
            // Only worth the space when there is actually a choice to make.
            if service.remotes.count > 1 { remotePicker }

            Button("Stash") { commands.stash() }
                .disabled(!worktree.isWorkingCopyAvailable || service.status.isClean)
                .help(service.status.isClean
                    ? "Nothing to stash — the worktree is clean."
                    : "Set the local changes aside on the stash (⌥⌘S).")

            Divider().frame(height: 16)

            Button("Fetch") { Task { await service.fetch() } }
                .disabled(!worktree.isWorkingCopyAvailable)
                .help(service.selectedRemote.map { "git fetch \($0) (⇧⌘F)" } ?? "git fetch --all (⇧⌘F)")
            Menu("Pull") {
                Button("Pull (Merge)") { Task { await service.pull(strategy: .merge) } }
                Button("Pull (Rebase)") { Task { await service.pull(strategy: .rebase) } }
                Button("Pull (Fast-Forward Only)") { Task { await service.pull(strategy: .fastForwardOnly) } }
                Divider()
                Button("Stash, Pull & Re-apply") { Task { await service.stashPullAndReapply() } }
                    .help("Stash local changes, pull (merge), then re-apply them — with a warning if a file conflicts.")
            } primaryAction: {
                Task { await service.pull(strategy: .merge) }
            }
            .menuStyle(.button)
            .fixedSize()
            .disabled(!worktree.isWorkingCopyAvailable)
            .help("Pull (merge) with ⇧⌘P. Diverged branches merge by default; the menu offers rebase or fast-forward-only.")
            Menu("Push") {
                Button(service.selectedBranchNeedsUpstream ? "Push (Set Upstream)" : "Push") {
                    Task { await service.push(setUpstream: service.selectedBranchNeedsUpstream) }
                }
                Divider()
                Button("Force Push (With Lease)…") {
                    preparingForcePush = true
                    Task {
                        defer { preparingForcePush = false }
                        forcePushPlan = await service.prepareForcePush(for: worktree)
                        confirmingForcePush = forcePushPlan != nil
                    }
                }
                .disabled(preparingForcePush || worktree.isDetached || service.activeOperation != nil)
                .help("Review the exact remote commit that the force push will replace.")
            } primaryAction: {
                Task { await service.push(setUpstream: service.selectedBranchNeedsUpstream) }
            }
            .menuStyle(.button)
            .fixedSize()
            .disabled(!worktree.isWorkingCopyAvailable)
            .help(pushHelp)
            .confirmationDialog(
                "Force push to \(forcePushPlan?.destinationName ?? "the remote branch")?",
                isPresented: $confirmingForcePush,
                titleVisibility: .visible,
                presenting: forcePushPlan
            ) { plan in
                Button("Force Push", role: .destructive) {
                    Task { await service.forcePush(plan) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { plan in
                Text("This replaces the remote branch only if it still points to \(plan.expectedCommit.prefix(12)) “\(plan.expectedSubject)”. Review that commit before overwriting the branch.")
            }

            Button("Merge / Rebase…") {
                showingBranchIntegration = true
            }
            .fixedSize()
            .disabled(!service.canMerge)
            .help(mergeHelp)
            .sheet(isPresented: $showingBranchIntegration) {
                BranchIntegrationSheet(worktree: worktree)
            }

            if service.hasGitHubRemote {
                Button(pullRequestButtonTitle) { onCreatePullRequest() }
                    .disabled(!worktree.isWorkingCopyAvailable)
                    .help(pullRequestButtonHelp)
            }

            Divider().frame(height: 16)

            Button {
                openInPreferredEditor()
            } label: {
                Label("Open in \(preferences.preferredEditor.displayName)", systemImage: "arrow.up.forward.app")
                    .labelStyle(.titleAndIcon)
            }
            .help("Open this worktree in \(preferences.preferredEditor.displayName) (⇧⌘D)")

            Menu {
                WorktreeContextMenu(
                    worktree: worktree,
                    onRequestRemoval: onRequestRemoval,
                    onRequestLock: onRequestLock
                )
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .controlSize(.small)
        .disabled(service.isBusy(worktree))
    }

    /// Chooses which remote fetch, pull and push address.
    private var remotePicker: some View {
        Menu {
            Picker("Remote", selection: remoteBinding) {
                Text("Automatic").tag(String?.none)
                Divider()
                ForEach(service.remotes) { remote in
                    Text(remote.name).tag(String?.some(remote.name))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Divider()

            Button("Add Remote…") { onAddRemote() }
        } label: {
            Label(service.selectedRemote ?? "Automatic", systemImage: "cloud")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Which remote Fetch, Pull and Push use. Automatic fetches every remote and lets pull and push follow the branch's own tracking configuration.")
    }

    private var remoteBinding: Binding<String?> {
        Binding(
            get: { service.selectedRemote },
            set: { service.selectedRemote = $0 }
        )
    }

    private var pullRequestButtonTitle: String {
        if let pr = service.pullRequest, pr.isOpen { return "PR #\(pr.number)" }
        return "Pull Request…"
    }

    private var pullRequestButtonHelp: String {
        if let pr = service.pullRequest, pr.isOpen {
            return "View pull request #\(pr.number) for this branch"
        }
        return "Find or create a GitHub pull request"
    }

    private var pushHelp: String {
        guard service.selectedBranchNeedsUpstream else {
            return service.selectedRemote.map { "git push \($0) (⇧⌘U)" } ?? "git push (⇧⌘U)"
        }
        let remote = service.remoteForPublishing ?? "<remote>"
        return "git push --set-upstream \(remote) \(worktree.branchName ?? "")"
    }

    private var mergeHelp: String {
        if service.mergeOperation != .none {
            return "Finish or abort the current merge or rebase in Changes first."
        }
        guard let into = worktree.branchName else {
            return "Check out a branch before merging or rebasing."
        }
        guard !service.mergeCandidates.isEmpty else {
            return "No other branch to merge."
        }
        return "Merge another branch into \(into), or rebase \(into) onto another branch. Review both branches before starting."
    }

    private func openInPreferredEditor() {
        Task {
            do {
                try await launcher.open(worktree.path, in: preferences.preferredEditor)
            } catch {
                service.lastError = PresentableError(title: "Could Not Open Worktree", error: error)
            }
        }
    }
}

/// The transient banner showing what fetch/pull/push/commit printed.
struct OperationOutputBar: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "text.alignleft")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                ScrollView(.vertical) {
                    Text(text)
                        .font(GitTreesUI.monospaced)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 76)

                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

/// Stale metadata can outlive either the checkout directory or just its `.git` entry.
struct UnavailableWorktreeView: View {
    @Environment(RepositoryService.self) private var service

    let worktree: Worktree
    let onRequestRemoval: (Worktree) -> Void

    var body: some View {
        ContentUnavailableView {
            Label(worktree.isMissingOnDisk ? "Worktree Directory Is Missing" : "Worktree Is Unavailable",
                  systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 6) {
                Text(worktree.path.path)
                    .font(GitTreesUI.monospaced)
                    .textSelection(.enabled)
                if let reason = worktree.prunableReason {
                    Text("Git reports: \(reason)")
                        .font(.caption)
                } else if !worktree.isMissingOnDisk {
                    Text("The directory exists, but its .git entry is missing.")
                        .font(.caption)
                }
                Text("Git still records this worktree, but its checkout cannot be read. Restore it and refresh, or prune its stale record. Pruning leaves any remaining files on disk untouched.")
                    .font(.caption)
            }
        } actions: {
            Button("Prune Stale Worktrees") {
                Task { await service.pruneWorktrees() }
            }
            Button("Remove Worktree…") { onRequestRemoval(worktree) }
                .disabled(worktree.isMain)
        }
    }
}

/// Detail pane for a branch with no worktree, offering the two valid next steps.
struct InactiveBranchView: View {
    @Environment(RepositoryService.self) private var service

    let branch: Branch
    let onCreateWorktree: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(branch.name, systemImage: "arrow.branch")
        } description: {
            VStack(spacing: 4) {
                Text("This branch has no worktree.")
                if let upstream = branch.upstreamName {
                    Text("Tracks \(upstream)\(branch.trackingSummary.map { " · \($0)" } ?? "")")
                        .font(.caption)
                }
                Text(branch.objectName.prefix(12))
                    .font(GitTreesUI.monospaced)
                    .foregroundStyle(.tertiary)
            }
        } actions: {
            Button("Create Worktree…", action: onCreateWorktree)
                .buttonStyle(.borderedProminent)

            Button("Checkout in Main Worktree") {
                guard let worktree = service.mainWorktree else { return }
                Task { await service.checkout(branch: branch, in: worktree) }
            }
            .disabled(!canCheckoutInMain)
            .help(branch.kind == .remote
                  ? "Creates a local branch tracking \(branch.name) in the main worktree."
                  : "Switches the main worktree to \(branch.name).")
        }
    }

    private var canCheckoutInMain: Bool {
        guard let main = service.mainWorktree else { return false }
        return !service.isBusy(main)
    }
}
