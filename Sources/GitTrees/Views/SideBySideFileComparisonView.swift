import AppKit
import GitTreesCore
import SwiftUI

struct SideBySideFileComparisonView: NSViewRepresentable {
    let comparison: FileComparison
    let navigation: FileComparisonNavigation

    func makeNSView(context: Context) -> SideBySideFileComparisonPanes {
        SideBySideFileComparisonPanes(navigation: navigation)
    }

    func updateNSView(_ panes: SideBySideFileComparisonPanes, context: Context) {
        panes.apply(comparison)
    }
}

@MainActor
final class SideBySideFileComparisonPanes: NSView {
    let originalScrollView: NSScrollView
    let updatedScrollView: NSScrollView
    private let originalTextView: NSTextView
    private let updatedTextView: NSTextView
    private let originalRuler: FileComparisonRuler
    private let updatedRuler: FileComparisonRuler
    private let navigation: FileComparisonNavigation
    private var comparison: FileComparison?
    private var synchronizing = false

    init(navigation: FileComparisonNavigation) {
        (originalScrollView, originalTextView) = MonospacedTextView.makeEditor(usesTextKit1: true)
        (updatedScrollView, updatedTextView) = MonospacedTextView.makeEditor(usesTextKit1: true)
        originalRuler = FileComparisonRuler(scrollView: originalScrollView, textView: originalTextView, columns: .original)
        updatedRuler = FileComparisonRuler(scrollView: updatedScrollView, textView: updatedTextView, columns: .updated)
        self.navigation = navigation
        super.init(frame: .zero)

        let divider = NSBox()
        divider.boxType = .custom
        divider.borderWidth = 0
        divider.cornerRadius = 0
        divider.fillColor = .separatorColor
        for view in [originalScrollView, divider, updatedScrollView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            originalScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.leadingAnchor.constraint(equalTo: originalScrollView.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            updatedScrollView.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            updatedScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            originalScrollView.widthAnchor.constraint(equalTo: updatedScrollView.widthAnchor)
        ])

        // Legacy scrollbars need matching viewports even if only one file has a long line.
        originalScrollView.autohidesScrollers = false
        updatedScrollView.autohidesScrollers = false
        originalTextView.setAccessibilityLabel("Original file")
        updatedTextView.setAccessibilityLabel("Updated file")
        originalRuler.onScroll = { [weak self] in
            guard let self else { return }
            synchronizeVerticalPosition(from: originalScrollView, to: updatedScrollView)
        }
        updatedRuler.onScroll = { [weak self] in
            guard let self else { return }
            synchronizeVerticalPosition(from: updatedScrollView, to: originalScrollView)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(_ comparison: FileComparison) {
        guard self.comparison != comparison else { return }
        self.comparison = comparison
        let aligned = comparison.sideBySide
        synchronizing = true
        setLines(aligned.original, in: originalTextView, ruler: originalRuler)
        setLines(aligned.updated, in: updatedTextView, ruler: updatedRuler)
        synchronizing = false

        var changeOffsets: [Int] = []
        var offset = 0
        var changes = aligned.changeRows.makeIterator()
        var nextChange = changes.next()
        for (index, line) in aligned.original.enumerated() {
            if index == nextChange {
                changeOffsets.append(offset)
                nextChange = changes.next()
            }
            offset += line.text.utf16.count + 1
        }
        navigation.setChangeOffsets(changeOffsets, in: originalScrollView)
    }

    private func setLines(_ lines: [FileComparison.Line], in textView: NSTextView, ruler: FileComparisonRuler) {
        let text = lines.map(\.text).joined(separator: "\n")
        textView.textStorage?.setAttributedString(
            MonospacedTextView.attributed(text, style: .comparison, fixedLineHeight: true)
        )
        ruler.setLines(lines)
        textView.scroll(NSPoint(x: 0, y: 0))
    }

    private func synchronizeVerticalPosition(from source: NSScrollView, to target: NSScrollView) {
        guard !synchronizing else { return }
        let scrollY = source.contentView.bounds.minY
        let clip = target.contentView
        if abs(clip.bounds.minY - scrollY) >= 0.5,
           let textView = target.documentView as? NSTextView,
           let layout = textView.layoutManager, let container = textView.textContainer {
            synchronizing = true
            layout.ensureLayout(forBoundingRect: NSRect(
                x: 0, y: max(0, scrollY - textView.textContainerOrigin.y),
                width: clip.bounds.width, height: clip.bounds.height
            ), in: container)
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: scrollY))
            target.reflectScrolledClipView(clip)
            synchronizing = false
        }
        navigation.scheduleUpdate()
    }
}
