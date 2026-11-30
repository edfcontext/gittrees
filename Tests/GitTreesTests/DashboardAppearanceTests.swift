import Testing
@testable import GitTrees

@MainActor
struct DashboardAppearanceTests {
    @Test(arguments: [
        "No recent worktree activity.",
        "No uncommitted changes found.",
        "No unmerged worktrees found."
    ])
    func emptySectionOnlyConfirmsAbsenceAfterCompleteScan(confirmed: String) {
        #expect(DashboardView.emptyMessage(confirmed, loading: false, hasIssues: false) == confirmed)
        #expect(DashboardView.emptyMessage(confirmed, loading: false, hasIssues: true)
            == "Scan incomplete. Some results may be missing.")
        #expect(DashboardView.emptyMessage(confirmed, loading: true, hasIssues: true)
            == "Checking repositories…")
    }
}
