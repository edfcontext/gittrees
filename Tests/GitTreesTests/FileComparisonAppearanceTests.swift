import AppKit
import SwiftUI
import Testing
@testable import GitTrees
@testable import GitTreesCore

@MainActor
struct FileComparisonAppearanceTests {
    @Test("Both comparison layouts open with the start of each row visible", arguments: [false, true])
    func comparisonOpensAtStartOfRows(sideBySide: Bool) async throws {
        let suffix = String(repeating: "x", count: 120)
        let comparison = FileComparison(lines: (1...40).map { (line: Int) in
            .init(text: " line \(line) \(suffix)", oldNumber: line, newNumber: line)
        } + [.init(text: "+added", oldNumber: nil, newNumber: 41)])
        let navigation = FileComparisonNavigation()
        let content = sideBySide
            ? AnyView(SideBySideFileComparisonView(comparison: comparison, navigation: navigation))
            : AnyView(MonospacedTextView(comparison: comparison, navigation: navigation))
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 160)
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        host.layoutSubtreeIfNeeded()

        let scrollViews = comparisonScrollViews(in: host)
        #expect(scrollViews.count == (sideBySide ? 2 : 1))
        for scrollView in scrollViews {
            let textView = try #require(scrollView.documentView as? NSTextView)
            let ruler = try #require(scrollView.verticalRulerView)
            let textOrigin = scrollView.convert(textView.textContainerOrigin, from: textView)
            let gap = textOrigin.x - ruler.frame.maxX
            #expect(abs(gap - textView.textContainerInset.width) < 1)

            let clip = scrollView.contentView
            clip.scroll(to: NSPoint(x: 80, y: clip.bounds.minY))
            scrollView.tile()
            #expect(abs(clip.bounds.minX - 80) < 1)
        }
    }

    private func comparisonScrollViews(in view: NSView) -> [NSScrollView] {
        if let scrollView = view as? NSScrollView { return [scrollView] }
        return view.subviews.flatMap(comparisonScrollViews(in:))
    }

    @Test("The gutter divider stays inside the file area when the dirty rect extends into the toolbar")
    func gutterDividerClipsToFileArea() throws {
        let (scrollView, textView) = MonospacedTextView.makeEditor(isComparison: true)
        let ruler = FileComparisonRuler(scrollView: scrollView, textView: textView, columns: .original)
        ruler.frame = NSRect(x: 0, y: 0, width: 40, height: 60)

        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 50, pixelsHigh: 100, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(CGRect(x: 0, y: 0, width: 50, height: 100))
        context.cgContext.translateBy(x: 0, y: 20)
        ruler.drawHashMarksAndLabels(in: NSRect(x: 0, y: -20, width: 40, height: 100))

        #expect((image.colorAt(x: 39, y: 50)?.alphaComponent ?? 0) > 0)
        #expect(image.colorAt(x: 39, y: 10)?.alphaComponent == 0)
        #expect(image.colorAt(x: 39, y: 90)?.alphaComponent == 0)
    }

    @Test("Full-file comparisons highlight changes even when source lines start with diff markers")
    func highlightsChanges() {
        let text = MonospacedTextView.attributed(" keep\n--- remove\n+++ add", style: .comparison)
        #expect(text.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)
        #expect(text.attribute(.foregroundColor, at: 6, effectiveRange: nil) as? NSColor == .systemRed)
        #expect(text.attribute(.backgroundColor, at: 6, effectiveRange: nil) != nil)
        #expect(text.attribute(.foregroundColor, at: 17, effectiveRange: nil) as? NSColor == .systemGreen)
        #expect(text.attribute(.backgroundColor, at: 17, effectiveRange: nil) != nil)
    }

    @Test("The gutter follows visible text when scrolling in either direction")
    func gutterTracksVisibleLines() throws {
        let suffix = String(repeating: "x", count: 120)
        let comparison = FileComparison(lines: (1...100).map { line in
            .init(text: " 🐈 line \(line) \(suffix)", oldNumber: line, newNumber: line + 1)
        })
        let (scrollView, ruler) = try makeViewport(for: comparison)

        let initial = ruler.visibleLines()
        #expect(initial.prefix(2).map(\.line.oldNumber) == [1, 2])
        #expect(initial.prefix(2).map(\.line.newNumber) == [2, 3])

        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 400))
        let vertical = ruler.visibleLines()
        #expect(vertical.first.map { ($0.line.oldNumber ?? 0) > 20 } == true)
        #expect(vertical.first.map { abs($0.frame.minY) < 30 } == true)

        scrollView.contentView.scroll(to: NSPoint(x: 200, y: 400))
        #expect(scrollView.contentView.bounds.minX > 0)
        #expect(ruler.visibleLines().map(\.line) == vertical.map(\.line))
        #expect((scrollView.documentView as? NSTextView)?.string.hasPrefix(" 🐈 line 1 \(suffix)\n") == true)
    }

    @Test("Adjacent additions and removals are one change even with a newline annotation")
    func changeSections() {
        let comparison = FileComparison(lines: [
            .init(text: " 🐈", oldNumber: 1, newNumber: 1),
            .init(text: "-before", oldNumber: 2, newNumber: nil),
            .init(text: "\\ No newline at end of file", oldNumber: nil, newNumber: nil),
            .init(text: "+after", oldNumber: nil, newNumber: 2),
            .init(text: " middle", oldNumber: 3, newNumber: 3),
            .init(text: "+\u{0301}new", oldNumber: nil, newNumber: 4)
        ])
        let secondOffset = comparison.lines.prefix(5).reduce(0) { $0 + $1.text.utf16.count + 1 }
        #expect(FileComparisonNavigation.changeOffsets(in: comparison) == [4, secondOffset])
        #expect(FileComparisonNavigation.changeOffsets(in: .init(lines: [])) == [])
    }

    @Test("Navigation follows the viewport and can jump between changes at the end of the file")
    func previousAndNextChanges() async throws {
        let comparison = FileComparison(lines: (1...100).map { line in
            if [12, 13, 45, 98, 100].contains(line) {
                return .init(text: "+line \(line)", oldNumber: nil, newNumber: line)
            }
            return .init(text: " line \(line)", oldNumber: line, newNumber: line)
        })
        let (scrollView, ruler) = try makeViewport(for: comparison)
        let navigation = FileComparisonNavigation()
        ruler.onScroll = { navigation.scheduleUpdate() }
        navigation.setComparison(comparison, in: scrollView)
        await Task.yield()
        #expect(navigation.previous == nil)
        #expect(navigation.next == 0)

        navigation.jump(to: navigation.next)
        #expect(ruler.visibleLines().contains { $0.line.text == "+line 12" })
        #expect(navigation.previous == nil)
        #expect(navigation.next == 1)

        navigation.jump(to: navigation.next)
        #expect(ruler.visibleLines().contains { $0.line.text == "+line 45" })
        navigation.jump(to: navigation.previous)
        #expect(ruler.visibleLines().contains { $0.line.text == "+line 12" })

        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: 750))
        await Task.yield()
        #expect(navigation.previous == 1)
        #expect(navigation.next == 2)

        navigation.jump(to: navigation.next)
        let endY = clip.bounds.minY
        #expect(navigation.next == 3)
        navigation.jump(to: navigation.next)
        #expect(abs(clip.bounds.minY - endY) < 1)
        #expect(navigation.next == nil)
        #expect(navigation.previous == 2)
    }

    @Test("Side-by-side panes scroll together and Next Change lands on an insertion with a gap")
    func sideBySideScrollingAndNavigation() async throws {
        let comparison = FileComparison(lines: (1...160).map { row in
            switch row {
            case 40:
                .init(text: "+🐈 " + String(repeating: "x", count: 120), oldNumber: nil, newNumber: row)
            case 120:
                .init(text: "-removed", oldNumber: row, newNumber: nil)
            default:
                .init(text: " line \(row)", oldNumber: row, newNumber: row)
            }
        })
        let navigation = FileComparisonNavigation()
        let panes = SideBySideFileComparisonPanes(navigation: navigation)
        panes.frame = NSRect(x: 0, y: 0, width: 640, height: 140)
        panes.layoutSubtreeIfNeeded()
        panes.apply(comparison)

        let original = panes.originalScrollView
        let updated = panes.updatedScrollView
        for scrollView in [original, updated] {
            scrollView.tile()
            let textView = try #require(scrollView.documentView as? NSTextView)
            let container = try #require(textView.textContainer)
            textView.layoutManager?.ensureLayout(for: container)
        }
        let originalRuler = try #require(original.verticalRulerView as? FileComparisonRuler)
        let updatedRuler = try #require(updated.verticalRulerView as? FileComparisonRuler)
        await Task.yield()
        #expect(navigation.next == 0)
        navigation.jump(to: navigation.next)
        #expect(abs(original.contentView.bounds.minY - updated.contentView.bounds.minY) < 0.5)
        let gap = try #require(originalRuler.visibleLines().first { $0.line.oldNumber == nil })
        let insertion = try #require(updatedRuler.visibleLines().first { $0.line.newNumber == 40 })
        #expect(gap.line.text == " ")
        #expect(abs(gap.frame.minY - insertion.frame.minY) < 0.5)
        let oldContext = try #require(originalRuler.visibleLines().first { $0.line.oldNumber == 41 })
        let newContext = try #require(updatedRuler.visibleLines().first { $0.line.newNumber == 41 })
        #expect(abs(oldContext.frame.minY - newContext.frame.minY) < 0.5)

        let originalX = original.contentView.bounds.minX
        updated.contentView.scroll(to: NSPoint(x: 100, y: 750))
        #expect(abs(original.contentView.bounds.minY - 750) < 0.5)
        #expect(original.contentView.bounds.minX == originalX)
        await Task.yield()
        #expect(navigation.previous == 0)
        #expect(navigation.next == 1)

        navigation.jump(to: navigation.next)
        #expect(originalRuler.visibleLines().contains { $0.line.oldNumber == 120 })
        #expect(updatedRuler.visibleLines().contains { $0.line.newNumber == nil })
        #expect(navigation.next == nil)
    }

    private func makeViewport(for comparison: FileComparison) throws -> (NSScrollView, FileComparisonRuler) {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 800, height: 1_800)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: 10_000, height: 10_000)
        let textContainer = try #require(textView.textContainer)
        textContainer.widthTracksTextView = false
        textContainer.containerSize = textView.maxSize
        scrollView.documentView = textView

        textView.textStorage?.setAttributedString(MonospacedTextView.attributed(comparison.text, style: .comparison))
        let ruler = FileComparisonRuler(scrollView: scrollView, textView: textView)
        ruler.setLines(comparison.lines)
        scrollView.tile()
        textView.layoutManager?.ensureLayout(for: textContainer)

        return (scrollView, ruler)
    }
}
