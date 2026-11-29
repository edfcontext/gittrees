import AppKit
import Testing
@testable import GitTrees
@testable import GitTreesCore

@MainActor
struct StashDiffAppearanceTests {
    @Test(arguments: ["+", "-"])
    func highlightsLongStashLinesAcrossPages(marker: String) async throws {
        let preview = try StashDiffPreview()
        let pageLimit = 64 * 1_024
        let colour: NSColor = marker == "+" ? .systemGreen : .systemRed
        let oppositeMarker = marker == "+" ? "-" : "+"
        let oppositeColour: NSColor = marker == "+" ? .systemRed : .systemGreen

        // The emoji straddles the first byte limit. The third page opens
        // with a misleading change marker, followed by an actual change line.
        let headers = "--- a/file\n+++ b/file\n"
        let preamble = headers + "@@ -1 +1 @@\r\n"
        let first = String(repeating: marker, count: 3) + String(repeating: "a", count: pageLimit - 4)
        let second = "🙂" + String(repeating: "b", count: pageLimit - 4)
        let fragment = oppositeMarker + "still the same line\r\n"
        let newLine = oppositeMarker + "\u{0301}a new line\n"
        let third = fragment + newLine + headers
        let patch = Data((preamble + first + second + third).utf8)
        try patch.write(to: preview.patchURL)

        let preamblePage = try await preview.page(startingAt: .start)
        let firstPage = try await preview.page(startingAt: try #require(preamblePage.nextCursor))
        let secondPage = try await preview.page(startingAt: try #require(firstPage.nextCursor))
        let thirdCursor = try #require(secondPage.nextCursor)
        let thirdPage = try await preview.page(startingAt: thirdCursor)
        #expect(firstPage.text == first)
        #expect(secondPage.text == second)
        #expect(thirdPage.text == third)
        #expect(thirdPage.nextCursor == nil)
        #expect(Data((preamblePage.text + firstPage.text + secondPage.text + thirdPage.text).utf8) == patch)
        let renderedPreamble = MonospacedTextView.attributed(preamblePage.text, style: .patch)
        #expect(renderedPreamble.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            == .secondaryLabelColor)

        // Reading an earlier cursor remains valid after advancing.
        let previousPage = try await preview.page(startingAt: try #require(firstPage.nextCursor))
        for page in [firstPage, secondPage, thirdPage, previousPage] {
            let rendered = MonospacedTextView.attributed(
                page.text, style: .patch, continuationPrefix: page.continuationPrefix, initialHunk: page.initialHunk
            )
            #expect(rendered.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == colour)
            #expect(rendered.attribute(.backgroundColor, at: 0, effectiveRange: nil) as? NSColor
                == colour.withAlphaComponent(0.08))
        }
        let rendered = MonospacedTextView.attributed(
            thirdPage.text, style: .patch, continuationPrefix: thirdPage.continuationPrefix,
            initialHunk: thirdPage.initialHunk
        )
        #expect(rendered.attribute(.foregroundColor, at: fragment.utf16.count, effectiveRange: nil) as? NSColor
            == oppositeColour)
        #expect(rendered.attribute(
            .foregroundColor, at: (fragment + newLine).utf16.count, effectiveRange: nil
        ) as? NSColor == .secondaryLabelColor)
    }
}
