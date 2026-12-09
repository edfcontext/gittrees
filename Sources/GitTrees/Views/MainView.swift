import GitTreesCore
import SwiftUI
import UniformTypeIdentifiers

/// What the sidebar can have selected. Worktrees are addressed by path and branches by
/// ref so a refresh cannot move the selection to a different object.
enum SidebarItem: Hashable {
    case graph
    case worktree(String)
    case branch(String)
}

struct MainView: View {
    @Environment(RepositoryService.self) private var service
    @Environment(PreferencesService.self) private var preferences
    @Environment(WorkspaceLauncher.self) private var launcher
    @Environment(AppCommands.self) private var commands
    @Environment(AppSession.self) private var session
    @Environment(\.openWindow) private var openWindow

    @State private var selection: SidebarItem?
    @State private var showingOpenPanel = false
    @State private var activeSheet: ActiveSheet?
    @State private var hasRestored = false

    var body: some View {
        @Bindable var commands = commands
        relayedCommands
            .inspector(isPresented: $commands.isOpenRepositoriesPanelPresented) {
                OpenRepositoriesPanel()
                    .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
            }
    }

    // The window is assembled in layers rather than one chain: the split view, its
    // modals, and the menu-command relays together exceed what the type checker will
    // infer in a single expression.
    private var window: some View {
        NavigationSplitView {
            RepositorySidebar(
                selection: $selection,
                onNewWorktree: { activeSheet = .newWorktree(movingChanges: false) },
                onNewWorkspace: { activeSheet = .newWorkspace },
                onOpenRepository: { showingOpenPanel = true },
                onRequestRemoval: { requestRemoval(of: $0) },
                onRequestLock: { activeSheet = .lockWorktree($0) }
            )
            .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 420)
        } detail: {
            detail
                // Opening a folder that is not a repository offers to create one there.
                .alert(
                    "Not a Git Repository",
                    isPresented: Binding(
                        get: { service.uninitializedDirectory != nil },
                        set: { if !$0 { service.dismissInitializationPrompt() } }
                    ),
                    presenting: service.uninitializedDirectory
                ) { directory in
                    Button("Create Repository") {
                        Task { await service.initializeRepository(at: directory) }
                    }
                    Button("Cancel", role: .cancel) { service.dismissInitializationPrompt() }
                } message: { directory in
                    Text("\(RepositorySidebar.abbreviate(directory)) is not inside a Git repository.\n\nRun git init here to create one? Nothing already in the folder is changed.")
                }
        }
        .navigationTitle(service.repository?.name ?? "GitTrees")
        .toolbar { toolbarContent }
        .task { await restoreIfNeeded() }
        .onChange(of: selection) { _, newValue in
            if newValue != nil { commands.showingDashboard = false }
            applySelection(newValue)
        }
        .onChange(of: service.selectedWorktreePath) { _, newValue in
            // Keep the sidebar in step when the selection is changed elsewhere, such as
            // after removing a worktree or creating one.
            if let newValue, selection != .worktree(newValue) {
                selection = .worktree(newValue)
            }
        }
    }

    private var modals: some View {
        window
        .fileImporter(
            isPresented: $showingOpenPanel,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            handleOpenPanel(result)
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .newWorktree(let movingChanges):
                NewWorktreeSheet(
                    preselectedBranch: preselectedBranchForSheet,
                    movingChanges: movingChanges
                )
            case .newBranch(let worktree):
                NewBranchSheet(worktree: worktree)
            case .changeUpstream(let worktree):
                ChangeUpstreamSheet(worktree: worktree)
            case .worktreeAtCommit(let commit):
                NewWorktreeSheet(preselectedBranch: nil, preselectedCommit: commit)
            case .referenceAtCommit(let kind, let commit):
                CreateCommitReferenceSheet(kind: kind, commit: commit)
            case .stashRecoveryDetails(let error):
                StashRecoveryDetailsSheet(error: error)
            case .newWorkspace:
                NewWorkspaceSheet()
            case .removeWorktree(let removal):
                RemoveWorktreeSheet(removal: removal)
            case .lockWorktree(let worktree):
                LockWorktreeSheet(worktree: worktree)
            case .addRemote:
                AddRemoteSheet()
            case .createPullRequest:
                CreatePullRequestSheet()
            case .ignore(let request):
                IgnoreSheet(path: request.path)
            case .stash:
                StashSheet()
            case .securityScan(let worktree):
                SecurityScanSheet(worktree: worktree)
            }
        }
        .background {
            ErrorAlertPresenter(error: Binding(
                get: { service.lastError },
                set: { service.lastError = $0 }
            ))
            .frame(width: 0, height: 0)
        }
    }

    /// Menu-bar commands are relayed through `AppCommands`: the menu items live in the
    /// `App` scene, the sheets they open live here.
    private var repositoryCommands: some View {
        modals
        .onChange(of: commands.openRepositoryRequested) { _, requested in
            if requested { showingOpenPanel = true; commands.openRepositoryRequested = false }
        }
        .onChange(of: commands.newWorktreeRequested) { _, requested in
            if requested {
                if service.repository != nil { activeSheet = .newWorktree(movingChanges: false) }
                commands.newWorktreeRequested = false
            }
        }
        .onChange(of: commands.newBranchWorktree) { _, worktree in
            guard let worktree else { return }
            commands.newBranchWorktree = nil
            if service.canCreateBranch(in: worktree) { activeSheet = .newBranch(worktree) }
        }
        .onChange(of: commands.changeUpstreamWorktree) { _, worktree in
            guard let worktree else { return }
            commands.changeUpstreamWorktree = nil
            if service.canChangeUpstream(in: worktree) { activeSheet = .changeUpstream(worktree) }
        }
        .onChange(of: commands.newWorkspaceRequested) { _, requested in
            if requested {
                activeSheet = .newWorkspace
                commands.newWorkspaceRequested = false
            }
        }
        .onChange(of: commands.pendingRecent) { _, recent in
            guard let recent else { return }
            commands.pendingRecent = nil
            Task { await openRepository(at: recent.path) }
        }
    }

    private var relayedCommands: some View {
        repositoryCommands
        .onChange(of: commands.addRemoteRequested) { _, requested in
            if requested {
                if service.repository != nil { activeSheet = .addRemote }
                commands.addRemoteRequested = false
            }
        }
        .onChange(of: commands.createPullRequestRequested) { _, requested in
            if requested {
                if service.repository != nil { activeSheet = .createPullRequest }
                commands.createPullRequestRequested = false
            }
        }
        .onChange(of: commands.openInEditorRequested) { _, requested in
            guard requested else { return }
            commands.openInEditorRequested = false
            guard let worktree = service.selectedWorktree else { return }
            Task { await openWorktree(worktree, in: preferences.preferredEditor) }
        }
        .onChange(of: commands.branchChangesRequested) { _, requested in
            guard requested else { return }
            commands.branchChangesRequested = false
            if service.selectedWorktree != nil { activeSheet = .newWorktree(movingChanges: true) }
        }
        .onChange(of: commands.ignoreRequest) { _, request in
            guard let request else { return }
            commands.ignoreRequest = nil
            activeSheet = .ignore(request)
        }
        .onChange(of: commands.stashRequested) { _, requested in
            guard requested else { return }
            commands.stashRequested = false
            if service.selectedWorktree != nil, !service.status.isClean {
                activeSheet = .stash
            }
        }
        .onChange(of: commands.securityScanRequested) { _, requested in
            guard requested else { return }
            commands.securityScanRequested = false
            if let worktree = service.selectedWorktree, worktree.isWorkingCopyAvailable {
                activeSheet = .securityScan(worktree)
            }
        }
        .onChange(of: commands.newWindowRequested) { _, requested in
            guard requested else { return }
            commands.newWindowRequested = false
            openWindow(id: GitTreesScene.repositoryWindowID)
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if commands.showingDashboard {
            DashboardView { path in
                if service.repository?.mainWorktreePath.standardizedFileURL.resolvingSymlinksInPath() == path {
                    commands.showingDashboard = false
                } else {
                    let opensHere = service.repository == nil
                    Task {
                        await openRepository(at: path)
                        if opensHere && service.repository != nil { commands.showingDashboard = false }
                    }
                }
            }
        } else if service.repository == nil {
            NoRepositoryView(
                onOpen: { showingOpenPanel = true },
                onNewWorkspace: { activeSheet = .newWorkspace }
            )
        } else if selection == .graph, let repository = service.repository {
            GraphView(
                repository: repository,
                onCreateWorktreeAtCommit: { activeSheet = .worktreeAtCommit($0) },
                onCreateReferenceAtCommit: { activeSheet = .referenceAtCommit($0, $1) }
            )
            .id(repository.id)
        } else if let worktree = service.selectedWorktree {
            WorktreeDetailView(
                worktree: worktree,
                onRequestRemoval: { requestRemoval(of: $0) },
                onRequestLock: { activeSheet = .lockWorktree($0) },
                onAddRemote: { activeSheet = .addRemote },
                onCreatePullRequest: { activeSheet = .createPullRequest },
                onCreateWorktreeAtCommit: { activeSheet = .worktreeAtCommit($0) },
                onCreateReferenceAtCommit: { activeSheet = .referenceAtCommit($0, $1) },
                onShowStashRecoveryDetails: { activeSheet = .stashRecoveryDetails($0) }
            )
        } else if case .branch(let ref) = selection,
                  let branch = service.branches.first(where: { $0.refName == ref }) {
            InactiveBranchView(
                branch: branch,
                onCreateWorktree: { activeSheet = .newWorktree(movingChanges: false) }
            )
        } else {
            ContentUnavailableView(
                "No Worktree Selected",
                systemImage: "square.split.2x1",
                description: Text("Select a worktree in the sidebar.")
            )
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                showingOpenPanel = true
            } label: {
                Label("Open Repository", systemImage: "folder")
            }
            .help("Open Repository (⌘O)")
        }

        ToolbarItem(placement: .principal) {
            @Bindable var commands = commands
            Picker("View", selection: $commands.showingDashboard) {
                Text("Repository").tag(false)
                Text("Dashboard").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }

        ToolbarItemGroup {
            if service.activeOperation != nil || service.isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .help(service.activeOperation?.label ?? "Refreshing…")
            }

            Button {
                if commands.showingDashboard { commands.dashboardRefresh += 1 }
                else { service.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .help("Refresh (⌘R)")
            .disabled(service.repository == nil && !commands.showingDashboard)

            Button {
                activeSheet = .newWorktree(movingChanges: false)
            } label: {
                Label("New Worktree", systemImage: "plus.rectangle.on.rectangle")
            }
            .help("New Worktree (⌘N)")
            .disabled(service.repository == nil)
        }
    }

    // MARK: - Selection

    /// Clicking a branch that already has a worktree selects that worktree instead of
    /// attempting a second checkout, which Git would refuse.
    private func applySelection(_ item: SidebarItem?) {
        switch item {
        case .graph:
            service.selectedWorktreePath = nil
        case .worktree(let path):
            service.selectedWorktreePath = path
        case .branch(let ref):
            guard let branch = service.branches.first(where: { $0.refName == ref }) else { return }
            if let worktree = service.worktree(for: branch) {
                selection = .worktree(worktree.id)
            } else {
                service.selectedWorktreePath = nil
            }
        case nil:
            break
        }
    }

    private var preselectedBranchForSheet: String? {
        if case .branch(let ref) = selection,
           let branch = service.branches.first(where: { $0.refName == ref }),
           service.worktree(for: branch) == nil {
            return branch.refName
        }
        return nil
    }

    // MARK: - Actions

    private func restoreIfNeeded() async {
        guard !hasRestored else { return }
        hasRestored = true
        if let pending = session.takePendingDirectory() {
            await service.open(directory: pending)
            return
        }
        let urls = preferences.consumeLaunchRestore()
        guard let first = urls.first else { return }
        await service.open(directory: first)
        let extras = Array(urls.dropFirst())
        guard !extras.isEmpty else { return }
        session.enqueuePendingDirectories(extras)
        for _ in extras {
            openWindow(id: GitTreesScene.repositoryWindowID)
        }
    }

    private func handleOpenPanel(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        Task { await openRepository(at: url) }
    }

    /// Opens in this window when it is empty; otherwise creates another window so two
    /// projects can stay open at once.
    private func openRepository(at url: URL) async {
        if service.repository != nil {
            session.enqueuePendingDirectory(url)
            openWindow(id: GitTreesScene.repositoryWindowID)
        } else {
            await service.open(directory: url)
        }
    }

    /// Reads the worktree's status first: a dirty worktree must never be removed
    /// without showing the user what would be lost.
    private func requestRemoval(of worktree: Worktree) {
        Task {
            let blocking = await service.changesBlockingRemoval(of: worktree)
            activeSheet = .removeWorktree(WorktreeRemoval(worktree: worktree, blockingChanges: blocking))
        }
    }

    private func openWorktree(_ worktree: Worktree, in application: WorkspaceApplication) async {
        do {
            try await launcher.open(worktree.path, in: application)
        } catch {
            service.lastError = PresentableError(title: "Could Not Open Worktree", error: error)
        }
    }
}

/// The one modal the window can be showing.
///
/// SwiftUI presents only one of several `.sheet` modifiers attached to the same view,
/// so every modal goes through a single presenter rather than one modifier each.
enum ActiveSheet: Identifiable {
    case newWorktree(movingChanges: Bool)
    case newBranch(Worktree)
    case changeUpstream(Worktree)
    case worktreeAtCommit(CommitSummary)
    case referenceAtCommit(CreateCommitReferenceSheet.Kind, CommitSummary)
    case stashRecoveryDetails(PresentableError)
    case newWorkspace
    case removeWorktree(WorktreeRemoval)
    case lockWorktree(Worktree)
    case addRemote
    case createPullRequest
    case ignore(IgnoreRequest)
    case stash
    case securityScan(Worktree)

    var id: String {
        switch self {
        case .newWorktree(let movingChanges): "new-worktree-\(movingChanges)"
        case .newBranch(let worktree): "new-branch-\(worktree.id)"
        case .changeUpstream(let worktree): "change-upstream-\(worktree.id)"
        case .worktreeAtCommit(let commit): "worktree-at-\(commit.hash)"
        case .referenceAtCommit(let kind, let commit): "\(kind.rawValue)-at-\(commit.hash)"
        case .stashRecoveryDetails(let error): "stash-recovery-\(error.id)"
        case .newWorkspace: "new-workspace"
        case .removeWorktree(let removal): "remove-\(removal.id)"
        case .lockWorktree(let worktree): "lock-\(worktree.id)"
        case .addRemote: "add-remote"
        case .createPullRequest: "create-pull-request"
        case .ignore(let request): "ignore-\(request.id)"
        case .stash: "stash"
        case .securityScan(let worktree): "security-scan-\(worktree.id)"
        }
    }
}

/// A pending removal, carrying whatever would be discarded so the sheet can warn.
struct WorktreeRemoval: Identifiable {
    let worktree: Worktree
    let blockingChanges: WorktreeStatus?

    var id: String { worktree.id }
}

private struct NoRepositoryView: View {
    let onOpen: () -> Void
    let onNewWorkspace: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Repository Open", systemImage: "point.3.filled.connected.trianglepath.dotted")
        } description: {
            Text("Open a Git repository, create a new one, or choose any of its worktrees. Choosing a folder that is not yet a repository offers to create one there.")
        } actions: {
            Button("Open Repository…", action: onOpen)
            Button("New Repository…", action: onNewWorkspace)
        }
    }
}
