import AppKit
import GitTreesCore
import Testing
@testable import GitTrees

@MainActor
struct RepositoryActivationTests {
    @Test("App activation refreshes the selected repository tab and leaves background tabs alone")
    func selectedTabOnly() async throws {
        _ = NSApplication.shared
        let name = "com.gittrees.activation-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = PreferencesService(defaults: defaults)
        preferences.autoFetchOnActivation = false
        preferences.gitHubExecutablePath = "/usr/bin/false"
        let session = AppSession(preferences: preferences)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await GitClient().initializeRepository(at: directory)

        // Both tabs open the same checkout so they see the same external edit.
        let services = (0..<2).map { _ in RepositoryService(preferences: preferences) }
        let windows = services.map { service in
            let window = NSWindow(contentRect: NSRect(x: -10000, y: 0, width: 700, height: 500),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.tabbingIdentifier = name
            session.attachRepositoryWindow(window, to: service)
            return window
        }
        defer {
            windows.forEach { $0.close() }
            services.forEach { $0.closeRepository() }
        }
        windows[0].orderFront(nil)
        windows[0].addTabbedWindow(windows[1], ordered: .below)
        let group = try #require(windows[0].tabGroup)
        for service in services {
            await service.open(directory: directory, until: .allWorktrees)
            try #require(service.worktreeStatusRevision == 1)
        }
        try Data("edit".utf8).write(to: directory.appendingPathComponent("change.txt"))

        for index in [0, 1] {
            group.selectedWindow = windows[index]
            try #require(group.selectedWindow === windows[index])
            session.refreshVisibleRepositoriesOnActivation()
            if index == 1 { session.refreshOnWindowActivation(services[index]) }
            for _ in 0..<200 where services[index].worktreeStatusRevision == 1 {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(services[index].status.unstagedChanges.map(\.fileName) == ["change.txt"])
            #expect(services[0].worktreeStatusRevision == 2)
            #expect(services[1].worktreeStatusRevision == (index == 0 ? 1 : 2))
        }
    }
}
