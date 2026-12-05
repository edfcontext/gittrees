import Darwin
import Foundation

/// The files backend locks refs/stash before writing its reflog. Resolve the stash
/// by object ID inside that same lock, including when Git runs in another worktree.
enum StashReflog {
    static func remove(commit: String, from gitDirectory: URL) throws {
        let ref = gitDirectory.appendingPathComponent("refs/stash")
        let log = gitDirectory.appendingPathComponent("logs/refs/stash")
        let packedRefs = gitDirectory.appendingPathComponent("packed-refs")
        let refLock = try Lock(for: ref)
        defer { withExtendedLifetime(refLock) {} }
        let loose = try contents(of: ref)
        guard let original = try contents(of: log) else {
            guard try loose == nil && packedTip(in: packedRefs) == nil else { throw GitError.unsafeStashDeletion }
            return
        }
        var entries = original.split(separator: 0x0A)
        let objectID = Data(commit.utf8)
        guard let index = entries.lastIndex(where: { newObjectID(in: $0) == objectID }) else { return }
        guard original.last == 0x0A, let tip = entries.last.flatMap(newObjectID(in:)),
              entries.allSatisfy({ newObjectID(in: $0)?.count == tip.count }),
              try loose.map({ $0 == tip + Data([0x0A]) }) ?? (packedTip(in: packedRefs) == tip) else {
            throw GitError.unsafeStashDeletion
        }

        let removingTip = index == entries.count - 1
        if index == 0, removingTip {
            // A loose ref can shadow a packed ref. Refuse this case so removing a
            // single stash cannot uncover an older packed value.
            let packedLock = try Lock(for: packedRefs)
            defer { withExtendedLifetime(packedLock) {} }
            guard try packedTip(in: packedRefs) == nil, loose != nil else {
                throw GitError.unsafeStashDeletion
            }
            let logLock = try Lock(for: log)
            defer { withExtendedLifetime(logLock) {} }
            try FileManager.default.removeItem(at: log)
            do {
                try FileManager.default.removeItem(at: ref)
            } catch {
                try original.write(to: log, options: .atomic)
                throw error
            }
            return
        }

        let logLock = try Lock(for: log)
        let deleted = entries.remove(at: index)
        if removingTip {
            guard let previous = entries.last.flatMap(newObjectID(in:)) else {
                throw GitError.unsafeStashDeletion
            }
            try refLock.write(previous + Data([0x0A]))
        } else {
            // Match Git's --rewrite behavior while preserving the entry's original
            // timestamp, identity and message bytes.
            let oldID = deleted.prefix(tip.count)
            entries[index] = oldID + entries[index].dropFirst(tip.count)
        }
        var rewritten = Data()
        for entry in entries {
            rewritten.append(entry)
            rewritten.append(0x0A)
        }
        try logLock.write(rewritten)
        try logLock.publish()
        if removingTip {
            do {
                try refLock.publish()
            } catch {
                try original.write(to: log, options: .atomic)
                throw error
            }
        }
    }

    private static func newObjectID(in entry: Data) -> Data? {
        let fields = entry.split(separator: 0x20, maxSplits: 2)
        guard fields.count == 3, fields[0].count == fields[1].count,
              fields[1].count == 40 || fields[1].count == 64,
              fields[1].allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else { return nil }
        return fields[1]
    }

    private static func packedTip(in path: URL) throws -> Data? {
        let packed = try contents(of: path) ?? Data()
        let name = Data("refs/stash".utf8)
        for entry in packed.split(separator: 0x0A) {
            let fields = entry.split(separator: 0x20, maxSplits: 1)
            if fields.count == 2, fields[1] == name { return fields[0] }
        }
        return nil
    }

    private static func contents(of path: URL) throws -> Data? {
        do {
            return try Data(contentsOf: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private final class Lock {
        private let target: URL
        private let path: URL
        private let file: FileHandle
        private var published = false

        init(for target: URL) throws {
            let path = target.appendingPathExtension("lock")
            let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o666)
            guard descriptor >= 0 else {
                if errno == EEXIST { throw GitError.unsafeStashDeletion }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            self.target = target
            self.path = path
            file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }

        deinit {
            if !published { _ = unlink(path.path) }
        }

        func write(_ data: Data) throws {
            try file.write(contentsOf: data)
            try file.synchronize()
        }

        func publish() throws {
            guard rename(path.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            published = true
        }
    }
}
