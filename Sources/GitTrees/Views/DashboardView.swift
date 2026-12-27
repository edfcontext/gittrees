import AppKit
import GitTreesCore
import SwiftUI

@MainActor
@Observable
final class DashboardState {
    typealias Snapshot = (repositories: [DashboardRepository], issues: [String])

    private(set) var snapshot: Snapshot?
    private(set) var isScanning = false
    private(set) var scanError: String?
    @ObservationIgnored private var paths: Set<URL> = []
    @ObservationIgnored private var needsScan = true
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    func updatePaths(_ paths: Set<URL>) {
        guard self.paths != paths else { return }
        self.paths = paths
        invalidate()
    }

    func invalidate() {
        needsScan = true
    }

    @discardableResult
    func loadIfNeeded(
        whileVisible isVisible: @escaping () -> Bool,
        scan: @escaping (Set<URL>) async throws -> Snapshot
    ) -> Task<Void, Never>? {
        if let scanTask { return scanTask }
        guard needsScan, isVisible() else { return nil }
        isScanning = true
        let task = Task {
            defer {
                isScanning = false
                scanTask = nil
            }
            while needsScan, isVisible() {
                needsScan = false
                do {
                    let result = try await scan(paths)
                    // A change during this scan may have arrived after Git read the affected repository.
                    if !needsScan {
                        snapshot = result
                        scanError = nil
                    }
                } catch {
                    if !needsScan {
                        scanError = error.localizedDescription
                        needsScan = true
                        break
                    }
                }
            }
        }
        scanTask = task
        return task
    }
}

struct DashboardPicker: NSViewRepresentable {
    let isDashboard: Bool
    let switchView: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: ["Repository", "Dashboard"], trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.select(_:)))
        control.setAccessibilityLabel("View")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.currentSegment = isDashboard ? 1 : 0
        context.coordinator.switchView = switchView
        control.selectedSegment = context.coordinator.currentSegment
    }

    @MainActor
    final class Coordinator: NSObject {
        var currentSegment = 0
        var switchView: () -> Void = {}

        @objc func select(_ control: NSSegmentedControl) {
            guard control.selectedSegment != currentSegment else { return }
            // Each tab owns its toolbar. Leave this control on the tab it represents.
            control.selectedSegment = currentSegment
            // Let the control finish processing its click before AppKit swaps toolbars.
            DispatchQueue.main.async(execute: switchView)
        }
    }
}

struct DashboardView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.openWindow) private var openWindow

    private var repositories: [DashboardRepository] { session.dashboard.snapshot?.repositories ?? [] }
    private var problems: [String] { session.dashboard.snapshot?.issues ?? [] }
    private var loading: Bool { session.dashboard.isScanning }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Dashboard").font(.largeTitle.bold())
                        Text("Open and recent repositories").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if loading { ProgressView().controlSize(.small).accessibilityLabel("Scanning repositories") }
                }
                section("Touched in the last 7 days", icon: "clock", color: .blue,
                        rows: recent, empty: "No recent worktree activity.") {
                    $0.lastActivity?.formatted(date: .abbreviated, time: .shortened) ?? ""
                }
                section("Uncommitted work", icon: "pencil", color: .orange,
                        rows: repositories.filter { !$0.dirty.isEmpty }, empty: "No uncommitted changes found.") {
                    $0.dirty.joined(separator: ", ")
                }
                section("Unmerged worktrees", icon: "arrow.triangle.branch", color: .purple,
                        rows: repositories.filter { !$0.unmerged.isEmpty }, empty: "No unmerged worktrees found.") {
                    $0.unmerged.joined(separator: ", ")
                }
                .help("Linked worktrees with commits outside the main checkout’s HEAD.")
                if let error = session.dashboard.scanError {
                    Text("Dashboard refresh failed: \(error)")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if !problems.isEmpty {
                    DisclosureGroup("Incomplete scan (\(problems.count))") {
                        Text(problems.joined(separator: "\n")).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: session.dashboardRepositoryPaths, initial: true) {
            session.loadDashboard()
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                DashboardPicker(isDashboard: true) { showRepositoryTab() }
            }
            ToolbarItem {
                Button {
                    session.loadDashboard(refresh: true)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh (⌘R)")
                .keyboardShortcut("r", modifiers: .command)
            }
        }
    }

    private var recent: [DashboardRepository] {
        let cutoff = Date.now.addingTimeInterval(-7 * 24 * 3600)
        return repositories.filter { ($0.lastActivity ?? .distantPast) >= cutoff }
            .sorted { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
    }

    private func section(_ title: String, icon: String, color: Color, rows: [DashboardRepository],
                         empty: String, detail: @escaping (DashboardRepository) -> String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon).foregroundStyle(color)
                Text(title).font(.headline)
                Spacer()
                Text("\(rows.count)").font(.headline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Divider()
            if rows.isEmpty {
                let failed = session.dashboard.scanError != nil
                Text(Self.emptyMessage(empty, loading: session.dashboard.snapshot == nil && !failed,
                                       hasIssues: failed || !problems.isEmpty))
                    .foregroundStyle(.secondary)
            }
            ForEach(rows) { repo in
                Button {
                    open(repo.path)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(repo.path.lastPathComponent).fontWeight(.medium)
                            Text(RepositorySidebar.abbreviate(repo.path)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Text(detail(repo)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary) }
    }

    static func emptyMessage(_ confirmed: String, loading: Bool, hasIssues: Bool) -> String {
        if loading { return "Checking repositories…" }
        if hasIssues { return "Scan incomplete. Some results may be missing." }
        return confirmed
    }

    private func showRepositoryTab() {
        session.showRepositoryTab { openWindow(id: GitTreesScene.repositoryWindowID) }
    }

    private func open(_ path: URL) {
        if session.focusOpenRepository(at: path) { return }
        if let service = session.keyService, service.repository == nil {
            Task {
                await service.open(directory: path)
                if service.repository != nil { showRepositoryTab() }
            }
        } else {
            session.enqueuePendingDirectory(path)
            openWindow(id: GitTreesScene.repositoryWindowID)
        }
    }
}
