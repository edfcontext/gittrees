import AppKit
import GitTreesCore
import Observation

@MainActor
@Observable
final class FileComparisonNavigation {
    private(set) var previous: Int?
    private(set) var next: Int?

    @ObservationIgnored private weak var scrollView: NSScrollView?
    @ObservationIgnored private var offsets: [Int] = []
    @ObservationIgnored private var lastJump: (index: Int, scrollY: CGFloat)?
    @ObservationIgnored private var updatePending = false

    func setComparison(_ comparison: FileComparison, in scrollView: NSScrollView) {
        setChangeOffsets(Self.changeOffsets(in: comparison), in: scrollView)
    }

    func setChangeOffsets(_ offsets: [Int], in scrollView: NSScrollView) {
        self.scrollView = scrollView
        self.offsets = offsets
        lastJump = nil
        scheduleUpdate()
    }

    /// Updated after AppKit finishes scrolling or laying out a new comparison.
    func scheduleUpdate() {
        guard !updatePending else { return }
        updatePending = true
        Task { @MainActor in
            updatePending = false
            updateTargets()
        }
    }

    func jump(to index: Int?) {
        guard let index, offsets.indices.contains(index), let scrollView,
              let textView = scrollView.documentView as? NSTextView,
              let layout = textView.layoutManager, let container = textView.textContainer else { return }
        let range = NSRange(location: offsets[index], length: 1)
        let clip = scrollView.contentView
        let scrollX = clip.bounds.minX
        textView.scrollRangeToVisible(range)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length != 0 else { return }
        let line = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        // Lay out the viewport beyond the target before moving it to the top.
        layout.ensureLayout(forBoundingRect: NSRect(
            x: 0, y: line.minY, width: clip.bounds.width, height: clip.bounds.height
        ), in: container)
        var target = clip.bounds
        target.origin = NSPoint(x: scrollX, y: line.minY)
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scrollView.reflectScrolledClipView(clip)
        lastJump = (index, clip.bounds.minY)
        updateTargets()
    }

    private func updateTargets() {
        let following: Int
        let preceding: Int
        if let scrollView, let lastJump, abs(scrollView.contentView.bounds.minY - lastJump.scrollY) < 0.5 {
            // Near the end of the file more than one change can share a scroll position.
            following = lastJump.index + 1
            preceding = lastJump.index - 1
        } else {
            lastJump = nil
            let offset = topCharacterOffset()
            following = firstChange(atOrAfter: offset)
            preceding = following - 1
        }
        let newPrevious = offsets.indices.contains(preceding) ? preceding : nil
        let newNext = offsets.indices.contains(following) ? following : nil
        if previous != newPrevious { previous = newPrevious }
        if next != newNext { next = newNext }
    }

    private func firstChange(atOrAfter offset: Int) -> Int {
        var lower = 0
        var upper = offsets.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if offsets[middle] < offset {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func topCharacterOffset() -> Int {
        guard !offsets.isEmpty, let scrollView, let textView = scrollView.documentView as? NSTextView,
              let layout = textView.layoutManager, let container = textView.textContainer else { return 0 }
        let clip = scrollView.contentView
        let visible = textView.convert(clip.bounds, from: clip)
        let top = NSPoint(x: 0, y: max(0, visible.minY - textView.textContainerOrigin.y))
        let glyph = layout.glyphIndex(for: top, in: container)
        guard glyph != NSNotFound else { return 0 }
        return layout.characterIndexForGlyph(at: glyph)
    }

    static func changeOffsets(in comparison: FileComparison) -> [Int] {
        var offsets: [Int] = []
        var offset = 0
        var insideChange = false
        for line in comparison.lines {
            switch UnifiedDiffMarker(line.text) {
            case .addition, .deletion:
                if !insideChange { offsets.append(offset) }
                insideChange = true
            case .context:
                insideChange = false
            default:
                // Git's no-final-newline marker can sit between removed and added lines.
                break
            }
            offset += line.text.utf16.count + 1
        }
        return offsets
    }
}
