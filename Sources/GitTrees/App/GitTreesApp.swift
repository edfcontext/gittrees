import AppKit
import GitTreesCore
import OSLog
import SwiftUI

enum GitTreesScene {
    static let repositoryWindowID = "repository"
}

struct DashboardTab: Codable, Hashable {
    let sessionID: UUID
}

/// Shared across windows: which repository is key (for Settings) and paths newly
/// created windows should open.
@MainActor
@Observable
final class AppSession {
    /// Empty service used by Settings when no repository window is key.
    let inactiveService: RepositoryService
    let dashboard = DashboardState()
    private let preferences: PreferencesService
    // A tab value restored from an earlier launch belongs to the repository restore flow.
    let dashboardTab = DashboardTab(sessionID: UUID())
    private(set) weak var dashboardWindow: NSWindow?
    private(set) var dashboardHasFocus = false
    weak var keyRepositoryWindow: NSWindow?
    private weak var dashboardHost: NSWindow?
    weak var keyService: RepositoryService?
    weak var keyCommands: AppCommands?
    var showSetup = false
    var setupWindowID: ObjectIdentifier?
    var didConsiderSetup = false
    struct PendingDirectory {
        let url: URL
        let isLaunchRestore: Bool
    }

    /// Consumed FIFO by windows as they appear.
    private var pendingDirectories: [PendingDirectory] = []
    private var launchRestoreDirectories: ArraySlice<URL> = []
    private var launchRestoreInFlight = 0
    private var openLaunchRestoreWindow: (() -> Void)?
    private let launchTime = ContinuousClock.now
    private static let startupLog = Logger(subsystem: "local.gittrees.app", category: "Startup")
    private static let launchRestoreLimit = 3
    /// Live repository windows, keyed by their service identity.
    private var liveWindowIDs: Set<ObjectIdentifier> = []
    /// Keep the native window with its service so activation can skip hidden tabs.
    private var liveServices: [ObjectIdentifier: WeakRepositoryService] = [:]
    /// The process-wide session, so `AppDelegate` can refresh on `applicationDidBecomeActive`.
    weak static var current: AppSession?
    /// Set from `applicationShouldTerminate` before windows start closing on ⌘Q.
    private(set) static var isTerminating = false

    static func markTerminating() {
        isTerminating = true
    }

    init(preferences: PreferencesService) {
        self.preferences = preferences
        self.inactiveService = RepositoryService(preferences: preferences)
        AppSession.current = self
    }

    var serviceForSettings: RepositoryService {
        keyService ?? inactiveService
    }

    func enqueuePendingDirectory(_ url: URL) {
        pendingDirectories.append(PendingDirectory(url: url, isLaunchRestore: false))
    }

    func takePendingDirectory() -> PendingDirectory? {
        guard !pendingDirectories.isEmpty else { return nil }
        return pendingDirectories.removeFirst()
    }

    /// Keep the startup queue with the app so closing the first window cannot strand it.
    func restoreAtLaunch(
        _ directories: [URL],
        firstService: RepositoryService,
        openWindow: @escaping () -> Void
    ) {
        guard let first = directories.first else { return }
        launchRestoreDirectories = directories.dropFirst()
        openLaunchRestoreWindow = openWindow
        Task {
            await firstService.open(directory: first, until: .selectedWorktree)
            let hasStatus = firstService.worktreeStatusRevision > 0
            Self.startupLog.notice("Initial repository load finished in \(self.launchElapsedMilliseconds, privacy: .public) ms, selected status ready: \(hasStatus, privacy: .public)")
            openNextRestoreWindows()
        }
    }

    func finishRestoringWindow() {
        launchRestoreInFlight -= 1
        openNextRestoreWindows()
    }

    private func openNextRestoreWindows() {
        guard let openLaunchRestoreWindow, !Self.isTerminating else { return }
        while launchRestoreInFlight < Self.launchRestoreLimit,
              let directory = launchRestoreDirectories.popFirst() {
            launchRestoreInFlight += 1
            pendingDirectories.append(PendingDirectory(url: directory, isLaunchRestore: true))
            openLaunchRestoreWindow()
        }
        if launchRestoreInFlight == 0 {
            self.openLaunchRestoreWindow = nil
            let openCount = Set(openRepositoryServices.compactMap { $0.repository?.id }).count
            Self.startupLog.notice("Launch restore finished in \(self.launchElapsedMilliseconds, privacy: .public) ms, open repositories: \(openCount, privacy: .public)")
            loadDashboard()
        }
    }

    private var launchElapsedMilliseconds: Int64 {
        let elapsed = launchTime.duration(to: .now).components
        return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
    }

    func registerWindow(_ service: RepositoryService) {
        let id = ObjectIdentifier(service)
        liveWindowIDs.insert(id)
        if liveServices[id] == nil {
            liveServices[id] = WeakRepositoryService(service)
            service.onDashboardRepositoryChange = { [weak self] in
                self?.loadDashboard(refresh: true)
            }
        }
    }

    func attachRepositoryWindow(_ window: NSWindow, to service: RepositoryService) {
        registerWindow(service)
        liveServices[ObjectIdentifier(service)]?.window = window
        if let content = window.contentView, let sidebar = repositorySidebar(in: content), sidebar.allowsFullHeightLayout {
            sidebar.allowsFullHeightLayout = false
        }
    }

    // Keep AppKit's tab bar above the sidebar so Dashboard and repository tabs share its origin.
    private func repositorySidebar(in view: NSView) -> NSSplitViewItem? {
        if let split = view as? NSSplitView,
           let controller = split.delegate as? NSSplitViewController,
           let leading = controller.splitViewItems.first,
           leading.behavior == .sidebar {
            return leading
        }
        for child in view.subviews {
            if let sidebar = repositorySidebar(in: child) { return sidebar }
        }
        return nil
    }

    /// Repository services belonging to windows that are currently open. Consumers
    /// filter out empty windows and may deduplicate repositories opened more than once.
    var openRepositoryServices: [RepositoryService] {
        liveServices.values.compactMap(\.service)
    }

    func showDashboard(openWindow: () -> Void) {
        if let dashboardWindow {
            selectTab(dashboardWindow)
        } else {
            dashboardHost = keyRepositoryWindow
            openWindow()
        }
    }

    func attachDashboard(_ window: NSWindow) {
        guard dashboardWindow !== window else { return }
        dashboardWindow = window
        let host = dashboardHost ?? keyRepositoryWindow
        dashboardHost = nil
        if let host, host.tabbedWindows?.contains(where: { $0 === window }) != true {
            window.tabbingIdentifier = host.tabbingIdentifier
            host.addTabbedWindow(window, ordered: .above)
        }
        selectTab(window)
        loadDashboard()
    }

    func dashboardDidClose() {
        dashboardWindow = nil
        dashboardHasFocus = false
        dashboard.invalidate()
    }

    func dashboardFocusChanged(_ window: NSWindow) {
        let isKey = window.isKeyWindow
        guard dashboardHasFocus != isKey else { return }
        dashboardHasFocus = isKey
        if isKey {
            loadDashboard()
        } else {
            dashboard.invalidate()
        }
    }

    func showRepositoryTab(openWindow: () -> Void) {
        let tabs = dashboardWindow?.tabbedWindows ?? []
        let recent = keyRepositoryWindow.flatMap { window in tabs.first { $0 === window } }
        if let window = recent ?? tabs.first(where: { $0 !== dashboardWindow }) {
            selectTab(window)
        } else if let keyRepositoryWindow {
            selectTab(keyRepositoryWindow)
        } else {
            openWindow()
        }
    }

    func focusOpenRepository(at path: URL) -> Bool {
        let target = path.standardizedFileURL.resolvingSymlinksInPath().path
        let matches = liveServices.values.compactMap { entry -> NSWindow? in
            guard let repository = entry.service?.repository,
                  repository.mainWorktreePath.standardizedFileURL.resolvingSymlinksInPath().path == target else {
                return nil
            }
            return entry.window
        }
        let group = dashboardWindow?.tabGroup
        guard let window = matches.first(where: { $0.tabGroup === group }) ?? matches.first else { return false }
        selectTab(window)
        return true
    }

    private func selectTab(_ window: NSWindow) {
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
    }

    var dashboardRepositoryPaths: Set<URL> {
        let paths = preferences.recentRepositories.map(\.path)
            + openRepositoryServices.compactMap { $0.repository?.mainWorktreePath }
        return Set(paths.map(\.standardizedFileURL))
    }

    private var canScanDashboard: Bool {
        guard openLaunchRestoreWindow == nil, NSApp?.isActive == true,
              let window = dashboardWindow, window.isVisible, !window.isMiniaturized else { return false }
        return (window.tabGroup?.selectedWindow ?? window) === window
    }

    func loadDashboard(refresh: Bool = false) {
        if refresh { dashboard.invalidate() }
        guard dashboardWindow != nil else { return }
        dashboard.updatePaths(dashboardRepositoryPaths)
        dashboard.loadIfNeeded(whileVisible: { [weak self] in self?.canScanDashboard == true }) { [preferences] paths in
            let unique = Set(paths.map { $0.resolvingSymlinksInPath() })
            let sorted = unique.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let client = GitClient(runner: GitProcessRunner(executablePath: preferences.gitExecutablePath))
            return try await client.dashboardRepositories(at: sorted)
        }
    }

    /// Returning via the Dock may not send another didBecomeKey. Refresh the
    /// selected tab of each visible window even if it hasn't regained key yet.
    /// Background tabs catch up through didBecomeKey when selected.
    func refreshVisibleRepositoriesOnActivation() {
        guard openLaunchRestoreWindow == nil else { return }
        for box in liveServices.values {
            guard let window = box.window, window.isVisible, !window.isMiniaturized,
                  (window.tabGroup?.selectedWindow ?? window) === window else { continue }
            box.service?.refreshOnWindowActivation()
        }
    }

    func refreshOnWindowActivation(_ service: RepositoryService) {
        guard openLaunchRestoreWindow == nil else { return }
        service.refreshOnWindowActivation()
    }

    /// Drops the closed window from the restore list unless this is a quit — closing
    /// the last window terminates the app, and ⌘Q closes every window, so both would
    /// otherwise wipe the session we want to reopen.
    func windowWillClose(_ service: RepositoryService, preferences: PreferencesService) {
        let id = ObjectIdentifier(service)
        liveWindowIDs.remove(id)
        liveServices.removeValue(forKey: id)
        let quitting = AppSession.isTerminating || (liveWindowIDs.isEmpty && dashboardWindow == nil)
        guard !quitting, let repository = service.repository else { return }
        preferences.forgetOpen(repository.mainWorktreePath.path)
    }
}

/// Weak box so `AppSession` can iterate live windows without retaining them.
private final class WeakRepositoryService {
    weak var service: RepositoryService?
    weak var window: NSWindow?
    init(_ service: RepositoryService) { self.service = service }
}

private struct RepositoryServiceFocusedKey: FocusedValueKey {
    typealias Value = RepositoryService
}

private struct AppCommandsFocusedKey: FocusedValueKey {
    typealias Value = AppCommands
}

extension FocusedValues {
    var repositoryService: RepositoryService? {
        get { self[RepositoryServiceFocusedKey.self] }
        set { self[RepositoryServiceFocusedKey.self] = newValue }
    }

    var appCommands: AppCommands? {
        get { self[AppCommandsFocusedKey.self] }
        set { self[AppCommandsFocusedKey.self] = newValue }
    }
}

@main
struct GitTreesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var preferences: PreferencesService
    @State private var launcher = WorkspaceLauncher()
    @State private var session: AppSession

    init() {
        let preferences = PreferencesService()
        _preferences = State(initialValue: preferences)
        _session = State(initialValue: AppSession(preferences: preferences))
    }

    var body: some Scene {
        WindowGroup(id: GitTreesScene.repositoryWindowID, for: DashboardTab.self) { tab in
            if tab.wrappedValue == session.dashboardTab {
                DashboardView()
                    .environment(preferences)
                    .environment(session)
                    .navigationTitle("Dashboard")
                    .background(WindowConfigurator(onBecomeKey: session.dashboardFocusChanged,
                                                   onWillClose: session.dashboardDidClose,
                                                   onAttach: session.attachDashboard,
                                                   onResignKey: session.dashboardFocusChanged))
            } else {
                RepositoryWindow(preferences: preferences, launcher: launcher, session: session)
            }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1160, height: 720)
        .commands {
            GitTreesCommands(preferences: preferences, session: session)
        }

        Settings {
            PreferencesView()
                .environment(preferences)
                .environment(session.serviceForSettings)
                .environment(launcher)
                .environment(session)
        }

        Window("GitTrees Help", id: "help") {
            HelpView()
        }
        .defaultSize(width: 620, height: 640)

        Window("Acknowledgements", id: "acknowledgements") {
            AcknowledgementsView()
        }
        .defaultSize(width: 640, height: 620)
    }

}

/// One window, one open repository. Windows do not share `RepositoryService`.
struct RepositoryWindow: View {
    let preferences: PreferencesService
    let launcher: WorkspaceLauncher
    let session: AppSession

    @State private var service: RepositoryService
    @State private var commands = AppCommands()

    init(preferences: PreferencesService, launcher: WorkspaceLauncher, session: AppSession) {
        self.preferences = preferences
        self.launcher = launcher
        self.session = session
        _service = State(initialValue: RepositoryService(preferences: preferences))
    }

    var body: some View {
        MainView()
            .environment(preferences)
            .environment(service)
            .environment(launcher)
            .environment(commands)
            .environment(session)
            .frame(minWidth: 860, minHeight: 520)
            .background(
                WindowConfigurator { window in
                    session.attachRepositoryWindow(window, to: service)
                    session.keyRepositoryWindow = window
                    session.keyService = service
                    session.keyCommands = commands
                    session.refreshOnWindowActivation(service)
                } onWillClose: {
                    if session.keyService === service { session.keyRepositoryWindow = nil }
                    session.windowWillClose(service, preferences: preferences)
                } onAttach: { window in
                    session.attachRepositoryWindow(window, to: service)
                }
            )
            .onAppear {
                session.registerWindow(service)
                if !session.didConsiderSetup {
                    session.didConsiderSetup = true
                    session.setupWindowID = ObjectIdentifier(service)
                    session.showSetup = !UserDefaults.standard.bool(forKey: "hasSeenSetup")
                }
            }
            .sheet(isPresented: Binding(
                get: { session.showSetup && session.setupWindowID == ObjectIdentifier(service) },
                set: { if !$0 { session.showSetup = false } }
            )) {
                SetupView().environment(preferences).environment(service)
            }
            .focusedSceneValue(\.repositoryService, service)
            .focusedSceneValue(\.appCommands, commands)
    }
}

/// Makes the process a normal foreground application even when it is launched as a
/// bare SwiftPM executable (`swift run`) rather than from the built `.app` bundle.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppSession.current?.refreshVisibleRepositoriesOnActivation()
        AppSession.current?.loadDashboard()
    }

    func applicationDidResignActive(_ notification: Notification) {
        AppSession.current?.dashboard.invalidate()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppSession.markTerminating()
        AppSession.current?.dashboardWindow?.close()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// Bridges menu-bar commands to the view that can act on them.
///
/// Menu items live in the `App` scene while the sheets and pickers they trigger live in
/// the view hierarchy, so the two are connected by these observable flags. Each window
/// has its own instance; commands use the key window's.
@MainActor
@Observable
final class AppCommands {
    var openRepositoryRequested = false
    var newWorktreeRequested = false
    var newBranchWorktree: Worktree?
    var changeUpstreamWorktree: Worktree?
    var newWorkspaceRequested = false
    var openInEditorRequested = false
    var addRemoteRequested = false
    var createPullRequestRequested = false
    var commitFocusRequested = false
    var newWindowRequested = false
    /// Per-window visibility for the trailing Open Repositories inspector.
    var isOpenRepositoriesPanelPresented = false
    var pendingRecent: RecentRepository?
    /// The path the Changes context menu asked to build an ignore rule for.
    var ignoreRequest: IgnoreRequest?
    /// Open the New Worktree sheet already set to carry the current changes across.
    var branchChangesRequested = false
    /// Open the Stash sheet for the selected worktree.
    var securityScanRequested = false
    var stashRequested = false
    /// A drafted commit subject offered by Stage All, for the commit editor to adopt when
    /// its own message is still empty.
    var pendingCommitMessage: String?

    func openRepository() { openRepositoryRequested = true }
    func newWorktree() { newWorktreeRequested = true }
    func newWorkspace() { newWorkspaceRequested = true }
    func openInEditor() { openInEditorRequested = true }
    func addRemote() { addRemoteRequested = true }
    func createPullRequest() { createPullRequestRequested = true }
    func focusCommitMessage() { commitFocusRequested = true }
    func newWindow() { newWindowRequested = true }
    func setOpenRepositoriesPanelPresented(_ isPresented: Bool) {
        isOpenRepositoriesPanelPresented = isPresented
    }
    func openRecent(_ recent: RecentRepository) { pendingRecent = recent }
    func ignore(path: String) { ignoreRequest = IgnoreRequest(path: path) }
    func branchChanges() { branchChangesRequested = true }
    func securityScan() { securityScanRequested = true }
    func stash() { stashRequested = true }
    func suggestCommitMessage(_ message: String) {
        if !message.isEmpty { pendingCommitMessage = message }
    }
}

/// Menu commands target the key repository window.
private struct GitTreesCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.repositoryService) private var focusedService
    @FocusedValue(\.appCommands) private var focusedCommands

    var preferences: PreferencesService
    var session: AppSession

    private var service: RepositoryService? { focusedService ?? session.keyService }
    private var commands: AppCommands? { focusedCommands ?? session.keyCommands }

    private var hasNoWorktree: Bool { service?.selectedWorktree?.isWorkingCopyAvailable != true }
    private var canCreateBranch: Bool {
        guard let service, let worktree = service.selectedWorktree else { return false }
        return service.canCreateBranch(in: worktree)
    }

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Setup Guide…") {
                if let service {
                    session.setupWindowID = ObjectIdentifier(service)
                    session.showSetup = true
                }
            }.disabled(service == nil)
            Button("GitTrees Help") { openWindow(id: "help") }
                .keyboardShortcut("/", modifiers: [.command, .shift])
            Button("Acknowledgements…") { openWindow(id: "acknowledgements") }
        }

        CommandGroup(replacing: .newItem) {
            Button("New Window") { commands?.newWindow() }
                .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("New Repository…") { commands?.newWorkspace() }
                .keyboardShortcut("n", modifiers: [.command, .option])

            Button("Open Repository…") { commands?.openRepository() }
                .keyboardShortcut("o", modifiers: .command)

            Menu("Open Recent") {
                ForEach(preferences.recentRepositories) { recent in
                    Button(recent.name) { commands?.openRecent(recent) }
                }
                if !preferences.recentRepositories.isEmpty {
                    Divider()
                    Button("Clear Menu") { preferences.clearRecents() }
                }
            }
            .disabled(preferences.recentRepositories.isEmpty)

            Divider()

            Button("New Worktree…") { commands?.newWorktree() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(service?.repository == nil)
        }

        CommandGroup(after: .toolbar) {
            Button("Refresh") {
                if session.dashboardHasFocus { session.loadDashboard(refresh: true) }
                else { service?.refresh() }
            }
                .keyboardShortcut(session.dashboardHasFocus ? nil : KeyboardShortcut("r", modifiers: .command))
            .disabled(!session.dashboardHasFocus && service?.repository == nil)
        }

        CommandGroup(after: .sidebar) {
            Toggle(
                "Open Repositories Panel",
                isOn: Binding(
                    get: { commands?.isOpenRepositoriesPanelPresented ?? false },
                    set: { commands?.setOpenRepositoriesPanelPresented($0) }
                )
            )
            .disabled(commands == nil)
        }

        CommandMenu("Repository") {
            Button("Fetch") {
                Task { await service?.fetch() }
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(hasNoWorktree)
            Button("Pull") {
                Task { await service?.pull() }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(hasNoWorktree)
            Button("Stash, Pull & Re-apply") {
                Task { await service?.stashPullAndReapply() }
            }
            .disabled(hasNoWorktree)
            Button("Push") {
                Task { await service?.push() }
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(hasNoWorktree)

            Divider()

            Button("Add Remote…") { commands?.addRemote() }
                .disabled(service?.repository == nil)

            Button("Pull Requests…") { commands?.createPullRequest() }
                .disabled(service?.repository == nil)

            Divider()

            Button("Commit…") { commands?.focusCommitMessage() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(hasNoWorktree)

            Button("New Branch…") {
                commands?.newBranchWorktree = service?.selectedWorktree
            }
            .disabled(!canCreateBranch)

            Button("Move Changes to New Worktree…") { commands?.branchChanges() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(hasNoWorktree || service?.status.isClean != false)

            Button("Stash Changes…") { commands?.stash() }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(hasNoWorktree || service?.status.isClean != false)

            Divider()

            Button("Security Scan…") { commands?.securityScan() }
                .disabled(hasNoWorktree)

            Divider()

            Button("Prune Stale Worktrees") {
                Task { await service?.pruneWorktrees() }
            }
            .disabled(service?.repository == nil)

            if let service, let main = service.mainWorktree {
                Divider()

                Menu("Switch Main Worktree Branch") {
                    ForEach(service.localBranches) { branch in
                        let isCurrent = branch.refName == main.branchRef
                        Button(branch.name) {
                            Task { await service.checkout(branch: branch, in: main) }
                        }
                        .disabled(isCurrent || service.isCheckedOutElsewhere(branch, from: main))
                    }
                }
                .disabled(!main.isWorkingCopyAvailable)
            }
        }

        CommandGroup(after: .windowArrangement) {
            Button("Open in \(preferences.preferredEditor.displayName)") {
                commands?.openInEditor()
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(service?.selectedWorktree == nil)
        }
    }

}
