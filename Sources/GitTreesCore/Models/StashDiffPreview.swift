import Foundation

/// A disk-backed patch. Releasing the preview removes the temporary copy.
public final class StashDiffPreview: Sendable {
    public struct Cursor: Sendable {
        public static let start = Cursor(offset: 0, continuationPrefix: nil, hunk: UnifiedDiffHunk())

        public let offset: UInt64
        fileprivate let continuationPrefix: String?
        fileprivate let hunk: UnifiedDiffHunk
    }

    public struct Page: Sendable {
        public let text: String
        public let continuationPrefix: String?
        public let nextCursor: Cursor?
        public var nextOffset: UInt64? { nextCursor?.offset }
        package let initialHunk: UnifiedDiffHunk
    }

    private static let byteLimit = 64 * 1_024
    private static let lineLimit = 1_500
    private let directory: URL
    let patchURL: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitTrees-stash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        self.directory = directory
        patchURL = directory.appendingPathComponent("stash.patch")
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Reads raw patch text at a byte offset. For highlighting, start at
    /// `Cursor.start` and follow `Page.nextCursor` to retain diff context.
    public func page(startingAt offset: UInt64 = 0) async throws -> Page {
        try await page(startingAt: Cursor(offset: offset, continuationPrefix: nil, hunk: UnifiedDiffHunk()))
    }

    /// Follow cursors to retain the original diff prefix when a line spans pages.
    public func page(startingAt cursor: Cursor) async throws -> Page {
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: patchURL)
        defer { try? file.close() }
        try file.seek(toOffset: cursor.offset)
        let data = try file.read(upToCount: Self.byteLimit + 1) ?? Data()

        var end = min(data.count, Self.byteLimit)
        if data.count > end {
            // A single line can exceed the byte budget. Keep whole UTF-8 scalars
            // even when that line has to continue on the next page.
            while end > 0, data[end] & 0xC0 == 0x80 { end -= 1 }
            if end == 0 { end = Self.byteLimit }
        }

        var lines = 0
        var lastLineEnd = 0
        var hunk = cursor.hunk
        for (index, byte) in data.prefix(end).enumerated() where byte == 0x0A {
            let line = lastLineEnd == 0 ? cursor.continuationPrefix : nil
            hunk.consume(line ?? String(decoding: data[lastLineEnd..<index], as: UTF8.self))
            lastLineEnd = index + 1
            lines += 1
            if lines == Self.lineLimit { break }
        }
        if lastLineEnd > 0, lines == Self.lineLimit || data.count > end {
            end = lastLineEnd
        }

        try Task.checkCancellation()
        let nextCursor: Cursor?
        if end < data.count {
            // A partial page with no LF contains a single fragment. Retain only
            // enough bytes for ASCII markers and the numeric ranges of a hunk header.
            let prefix = lastLineEnd == 0
                ? cursor.continuationPrefix ?? String(decoding: data.prefix(128), as: UTF8.self)
                : nil
            nextCursor = Cursor(offset: cursor.offset + UInt64(end), continuationPrefix: prefix, hunk: hunk)
        } else {
            nextCursor = nil
        }
        return Page(
            text: String(decoding: data.prefix(end), as: UTF8.self),
            continuationPrefix: cursor.continuationPrefix,
            nextCursor: nextCursor,
            initialHunk: cursor.hunk
        )
    }
}
