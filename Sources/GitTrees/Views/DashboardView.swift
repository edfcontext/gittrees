import GitTreesCore
import SwiftUI

struct DashboardView: View {
    @Environment(PreferencesService.self) private var preferences
    @Environment(AppSession.self) private var session
    @Environment(AppCommands.self) private var commands
    @Environment(\.scenePhase) private var scenePhase
    let open: (URL) -> Void

    private struct Scan: Equatable {
        let paths: [URL]
        let executable: String
        let revision: Int
    }

    private var scan: Scan {
        let paths = preferences.recentRepositories.map(\.path)
            + session.openRepositoryServices.compactMap { $0.repository?.mainWorktreePath }
        let unique = Set(paths.map { $0.standardizedFileURL.resolvingSymlinksInPath() })
        return Scan(paths: unique.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending },
                    executable: preferences.gitExecutablePath, revision: commands.dashboardRefresh)
    }

    @State private var repositories: [DashboardRepository] = []
    @State private var problems: [String] = []
    @State private var loading = true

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
        .task(id: scan) { await reload(scan) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { commands.dashboardRefresh += 1 }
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
                Text(loading ? "Checking repositories…" : empty).foregroundStyle(.secondary)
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

    private func reload(_ request: Scan) async {
        loading = true
        let client = GitClient(runner: GitProcessRunner(executablePath: request.executable))
        var results: [DashboardRepository] = []
        var issues: [String] = []
        for path in request.paths {
            guard !Task.isCancelled else { return }
            do {
                let repo = try await client.dashboardRepository(at: path)
                results.append(repo)
                issues += repo.issues.map { "\(path.path): \($0)" }
            } catch {
                issues.append("\(path.path): \(error.localizedDescription)")
            }
        }
        guard !Task.isCancelled else { return }
        repositories = results
        problems = issues
        loading = false
    }
}
