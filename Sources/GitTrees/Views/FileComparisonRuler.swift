import AppKit
import GitTreesCore

/// Shows line numbers beside the text, outside selection and horizontal scrolling.
@MainActor
final class FileComparisonRuler: NSRulerView {
    enum Columns {
        case both, original, updated
    }

    private let numberAttributes: [NSAttributedString.Key: Any] = [
        .font: GitTreesUI.monospacedNSFont,
        .foregroundColor: NSColor.secondaryLabelColor
    ]
    private var linesByOffset: [Int: FileComparison.Line] = [:]
    private var columnWidth: CGFloat = 0
    private let columns: Columns
    var onScroll: (() -> Void)?

    override var isFlipped: Bool { true }

    init(scrollView: NSScrollView, textView: NSTextView, columns: Columns = .both) {
        self.columns = columns
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        // Keep the gutter and its separator inside the file pane on redraw.
        clipsToBounds = true
        scrollView.clipsToBounds = true
        clientView = textView
        switch columns {
        case .both: toolTip = "Old line number · New line number"
        case .original: toolTip = "Original line number"
        case .updated: toolTip = "Updated line number"
        }
        scrollView.verticalRulerView = self
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setLines(_ lines: [FileComparison.Line]) {
        linesByOffset.removeAll(keepingCapacity: true)
        var offset = 0
        var highestNumber = 0
        for line in lines {
            linesByOffset[offset] = line
            offset += line.text.utf16.count + 1
            if columns != .updated { highestNumber = max(highestNumber, line.oldNumber ?? 0) }
            if columns != .original { highestNumber = max(highestNumber, line.newNumber ?? 0) }
        }
        let digits = max(2, String(highestNumber).count)
        columnWidth = ceil((String(repeating: "0", count: digits) as NSString).size(withAttributes: numberAttributes).width)
        ruleThickness = columns == .both ? 2 * columnWidth + 24 : columnWidth + 16
        needsDisplay = true
    }

    func scrollToStart() {
        (scrollView as? FileComparisonScrollView)?.scrollToStart()
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let divider = NSRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height)
        NSColor.separatorColor.setFill()
        divider.intersection(rect).fill()
        for (line, frame) in visibleLines() {
            if columns != .updated {
                draw(line.oldNumber, rightEdge: 8 + columnWidth, top: frame.minY, height: frame.height)
            }
            if columns != .original {
                draw(line.newNumber, rightEdge: ruleThickness - 8, top: frame.minY, height: frame.height)
            }
        }
    }

    func visibleLines() -> [(line: FileComparison.Line, frame: NSRect)] {
        guard let scrollView, let textView = clientView as? NSTextView,
              let layoutManager = textView.layoutManager, let container = textView.textContainer else { return [] }
        let origin = textView.textContainerOrigin
        let clip = scrollView.contentView
        let visible = textView.convert(clip.bounds, from: clip)
        // Always include the start of each line, even when the body is scrolled sideways.
        let textBounds = NSRect(
            x: 0, y: visible.minY - origin.y,
            width: max(visible.width, textView.bounds.width), height: visible.height
        )
        let glyphs = layoutManager.glyphRange(forBoundingRect: textBounds, in: container)

        var lines: [(FileComparison.Line, NSRect)] = []
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { lineRect, _, _, lineGlyphs, _ in
            let offset = layoutManager.characterIndexForGlyph(at: lineGlyphs.location)
            guard let line = self.linesByOffset[offset] else { return }
            let frame = self.convert(lineRect.offsetBy(dx: origin.x, dy: origin.y), from: textView)
            lines.append((line, frame))
        }
        return lines
    }

    private func draw(_ number: Int?, rightEdge: CGFloat, top: CGFloat, height: CGFloat) {
        guard let number else { return }
        let label = String(number) as NSString
        let size = label.size(withAttributes: numberAttributes)
        label.draw(
            at: NSPoint(x: rightEdge - size.width, y: top + (height - size.height) / 2),
            withAttributes: numberAttributes
        )
    }

    @objc private func scrollBoundsChanged() {
        needsDisplay = true
        onScroll?()
    }
}

@MainActor
final class FileComparisonScrollView: NSScrollView {
    private var needsScrollToStart = false

    func scrollToStart() {
        needsScrollToStart = true
        tile()
    }

    override func tile() {
        super.tile()
        let clip = contentView
        // SwiftUI can set the comparison before AppKit has sized the pane and applied the gutter inset.
        guard needsScrollToStart, clip.bounds.width > 0,
              let ruler = verticalRulerView, ruler.frame.width > 0 else { return }
        needsScrollToStart = false
        var start = clip.bounds
        start.origin = NSPoint(x: -clip.contentInsets.left, y: 0)
        clip.scroll(to: clip.constrainBoundsRect(start).origin)
        reflectScrolledClipView(clip)
    }
}
