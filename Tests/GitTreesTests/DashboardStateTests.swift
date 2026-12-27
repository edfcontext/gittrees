import Foundation
import Testing
@testable import GitTrees

@MainActor
struct DashboardStateTests {
    private let firstPath = URL(fileURLWithPath: "/first")
    private let secondPath = URL(fileURLWithPath: "/second")

    @Test
    func membershipChangesAndVisibilityInvalidateTheCache() async throws {
        let dashboard = DashboardState()
        var visible = false
        var scans: [Set<URL>] = []
        func load() -> Task<Void, Never>? {
            dashboard.loadIfNeeded(whileVisible: { visible }) { paths in
                scans.append(paths)
                return ([], ["scan \(scans.count)"])
            }
        }

        dashboard.updatePaths([firstPath])
        #expect(load() == nil)
        #expect(dashboard.snapshot == nil)

        visible = true
        try await #require(load()).value
        dashboard.updatePaths([firstPath])
        #expect(load() == nil)

        visible = false
        dashboard.updatePaths([firstPath, secondPath])
        dashboard.updatePaths([secondPath])
        dashboard.invalidate()
        #expect(load() == nil)
        #expect(dashboard.snapshot?.issues == ["scan 1"])

        visible = true
        try await #require(load()).value
        dashboard.invalidate()
        try await #require(load()).value
        #expect(scans == [[firstPath], [secondPath], [secondPath]])
        #expect(dashboard.snapshot?.issues == ["scan 3"])
    }

    @Test(arguments: [false, true], [false, true])
    func overlappingRefreshRequestsCoalesce(failFirstScan: Bool, hideDuringScan: Bool) async throws {
        let dashboard = DashboardState()
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (results, finishFirstScan) = AsyncStream<Bool>.makeStream()
        var scanInputs: [Set<URL>] = []
        var visible = true
        func load() -> Task<Void, Never>? {
            dashboard.loadIfNeeded(whileVisible: { visible }) { paths in
                scanInputs.append(paths)
                if scanInputs.count == 1 {
                    signalStart.yield()
                    var iterator = results.makeAsyncIterator()
                    if await iterator.next() == true { throw ScanFailure() }
                    return ([], ["superseded"])
                }
                #expect(dashboard.snapshot == nil)
                return ([], ["current"])
            }
        }

        dashboard.updatePaths([firstPath])
        let task = try #require(load())
        var starts = started.makeAsyncIterator()
        await starts.next()

        #expect(dashboard.isScanning)
        _ = load()
        dashboard.invalidate()
        _ = load()
        dashboard.updatePaths([secondPath])
        _ = load()
        #expect(scanInputs == [[firstPath]])
        visible = !hideDuringScan
        finishFirstScan.yield(failFirstScan)
        await task.value

        if hideDuringScan {
            #expect(scanInputs == [[firstPath]])
            #expect(load() == nil)
            visible = true
            try await #require(load()).value
        }
        #expect(scanInputs == [[firstPath], [secondPath]])
        #expect(dashboard.snapshot?.issues == ["current"])
        #expect(dashboard.scanError == nil)
        #expect(!dashboard.isScanning)
        #expect(load() == nil)
    }

    @Test
    func failedScansRetainLastSuccessAndCanRetryWithoutExplicitInvalidation() async throws {
        let dashboard = DashboardState()
        var scanCount = 0
        func load() async throws {
            let task = try #require(dashboard.loadIfNeeded(whileVisible: { true }) { _ in
                scanCount += 1
                if scanCount == 1 || scanCount == 3 { throw ScanFailure() }
                return ([], ["scan \(scanCount)"])
            })
            await task.value
        }

        try await load()
        #expect(scanCount == 1)
        #expect(dashboard.snapshot == nil)
        #expect(dashboard.scanError == "Scan failed")
        #expect(!dashboard.isScanning)

        try await load()
        #expect(dashboard.snapshot?.issues == ["scan 2"])
        #expect(dashboard.scanError == nil)

        dashboard.invalidate()
        try await load()
        #expect(scanCount == 3)
        #expect(dashboard.snapshot?.issues == ["scan 2"])
        #expect(dashboard.scanError == "Scan failed")
        #expect(!dashboard.isScanning)

        try await load()
        #expect(dashboard.snapshot?.issues == ["scan 4"])
        #expect(dashboard.scanError == nil)
    }

    private struct ScanFailure: LocalizedError {
        var errorDescription: String? { "Scan failed" }
    }
}
