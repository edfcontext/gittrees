import AppKit
import GitTreesCore
import SwiftUI

/// The diff pane for the selected file.
struct DiffView: View {
    @Environment(RepositoryService.self) private var service
    @Binding var showsContext: Bool

    @State private var text: String = ""
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var conflictRequest: ConflictRequest?

    private struct ConflictRequest: Identifiable {
        let id = UUID()
        let worktree: Worktree
        let path: String
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(GitTreesUI.editorBackground)
        .task(id: showingComparison ? nil : reloadKey) {
            if !showingComparison { await reload() }
        }
        .sheet(item: $conflictRequest) { request in
            ConflictSuggestionSheet(worktree: request.worktree, path: request.path)
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 8) {
            if let file = service.selectedFile {
                Text(file.path)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)

                if let original = file.originalPath {
                    Text("← \(original)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 0)

                if !file.isConflicted && !file.isSubmodule {
                    FileComparisonToggle(isOn: $showsContext)
                }

                if file.isConflicted, let worktree = service.selectedWorktree {
                    Button("Suggest Resolution…", systemImage: "sparkles") {
                        conflictRequest = ConflictRequest(worktree: worktree, path: file.path)
                    }
                    .controlSize(.small)
                    .disabled(service.isBusy(worktree))
                    .help("Use on-device Apple Intelligence to propose a resolution for review.")
                }

                Picker("Side", selection: Binding(
                    get: { service.showingStagedDiff },
                    set: { service.showingStagedDiff = $0 }
                )) {
                    Text("Working Tree").tag(false)
                    Text("Staged").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                .disabled(!file.hasStagedChanges || !file.hasUnstagedChanges)

                if isLoading && !showingComparison {
                    ProgressView().controlSize(.small).scaleEffect(0.6)
                }
            } else {
                Text(selectionCount > 1 ? "\(selectionCount) Files Selected" : "Diff")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(GitTreesUI.barBackground)
    }

    /// Rows selected in Changes. More than one means there is no single diff to show.
    private var selectionCount: Int { service.selectedFileKeys.count }

    private var showingComparison: Bool {
        guard showsContext, let file = service.selectedFile else { return false }
        return !file.isConflicted && !file.isSubmodule
    }

    @ViewBuilder
    private var content: some View {
        if selectionCount > 1 {
            // A diff of one arbitrary file out of several would be worse than none: the
            // header would name a file the user did not single out.
            ContentUnavailableView(
                "\(selectionCount) Files Selected",
                systemImage: "doc.on.doc",
                description: Text("Right-click to stage, unstage or ignore them together, or select one file to see its diff.")
            )
        } else if showingComparison, let file = service.selectedFile {
            let staged = service.showingStagedDiff
            FileComparisonView(revision: service.worktreeStatusRevision) {
                try await service.compareInContext(for: file, staged: staged)
            }
            .id(reloadKey)
        } else if service.selectedFile == nil {
            ContentUnavailableView(
                "No File Selected",
                systemImage: "doc.text",
                description: Text("Select a changed file to see its diff.")
            )
        } else if let loadError {
            ContentUnavailableView(
                "Could Not Load Diff",
                systemImage: "exclamationmark.triangle",
                description: Text(loadError)
            )
        } else if text.isEmpty && !isLoading {
            ContentUnavailableView(
                "No Textual Diff",
                systemImage: "doc",
                description: Text("Git produced no diff for this file. It may be binary, or the change may be a mode change only.")
            )
        } else {
            DiffTextView(diff: text)
        }
    }

    // MARK: - Loading

    /// Re-runs the diff whenever the file, the side of the index, or the underlying
    /// status changes.
    private var reloadKey: String {
        guard let file = service.selectedFile else { return "none" }
        return [
            file.path,
            service.showingStagedDiff ? "staged" : "worktree",
            file.rawXY,
            service.selectedWorktreePath ?? ""
        ].joined(separator: "|")
    }

    private func reload() async {
        guard let file = service.selectedFile else {
            text = ""
            loadError = nil
            isLoading = false
            return
        }
        isLoading = true
        text = ""
        loadError = nil
        defer {
            if !Task.isCancelled { isLoading = false }
        }
        do {
            let loaded = try await service.diff(for: file, staged: service.showingStagedDiff)
            guard !Task.isCancelled else { return }
            text = loaded
        } catch {
            guard !Task.isCancelled else { return }
            text = ""
            loadError = error.localizedDescription
        }
    }
}

struct DiffTextView: View {
    let diff: String
    let continuationPrefix: String?
    let initialHunk: UnifiedDiffHunk

    init(diff: String, continuationPrefix: String? = nil, initialHunk: UnifiedDiffHunk = .init()) {
        self.diff = diff
        self.continuationPrefix = continuationPrefix
        self.initialHunk = initialHunk
    }

    var body: some View {
        MonospacedTextView(
            text: diff, style: .patch, continuationPrefix: continuationPrefix, initialHunk: initialHunk
        )
    }
}

/// Renders diffs and logs in an `NSTextView`.
///
/// A SwiftUI `Text` re-lays out its whole string on every change, which a few thousand
/// diff lines make expensive; an `NSTextView` also brings native selection, find and
/// scrolling, which a diff viewer needs anyway.
struct MonospacedTextView: NSViewRepresentable {
    enum Style {
        case plain
        case patch
        case comparison
    }

    private let text: String
    private let continuationPrefix: String?
    private let initialHunk: UnifiedDiffHunk
    private let style: Style
    private let comparison: FileComparison?
    private let navigation: FileComparisonNavigation?

    init(
        text: String, style: Style = .plain, continuationPrefix: String? = nil,
        initialHunk: UnifiedDiffHunk = .init()
    ) {
        self.text = text
        self.continuationPrefix = continuationPrefix
        self.initialHunk = initialHunk
        self.style = style
        comparison = nil
        navigation = nil
    }

    init(comparison: FileComparison, navigation: FileComparisonNavigation) {
        text = comparison.text
        continuationPrefix = nil
        initialHunk = .init()
        style = .comparison
        self.comparison = comparison
        self.navigation = navigation
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let (scrollView, textView) = Self.makeEditor(isComparison: comparison != nil)
        context.coordinator.textView = textView
        if comparison != nil {
            let ruler = FileComparisonRuler(scrollView: scrollView, textView: textView)
            ruler.onScroll = { [weak navigation] in navigation?.scheduleUpdate() }
            context.coordinator.comparisonRuler = ruler
        }
        apply(to: textView, in: scrollView, coordinator: context.coordinator)
        return scrollView
    }

    static func makeEditor(isComparison: Bool) -> (NSScrollView, NSTextView) {
        let textView = isComparison ? NSTextView(usingTextLayoutManager: false) : NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // Diffs are meaningfully column-aligned, so lines scroll rather than wrap.
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )

        let scrollView = isComparison ? FileComparisonScrollView() : NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        return (scrollView, textView)
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        apply(to: textView, in: scrollView, coordinator: context.coordinator)
    }

    private func apply(to textView: NSTextView, in scrollView: NSScrollView, coordinator: Coordinator) {
        guard coordinator.lastText != text || coordinator.style != style ||
                coordinator.lastContinuationPrefix != continuationPrefix || coordinator.lastInitialHunk != initialHunk ||
                coordinator.lastComparison != comparison else { return }
        coordinator.lastText = text
        coordinator.lastContinuationPrefix = continuationPrefix
        coordinator.lastInitialHunk = initialHunk
        coordinator.style = style
        coordinator.lastComparison = comparison
        if style == .plain {
            textView.string = text
            textView.font = GitTreesUI.monospacedNSFont
            textView.textColor = .labelColor
        } else {
            textView.textStorage?.setAttributedString(
                Self.attributed(
                    text, style: style, continuationPrefix: continuationPrefix, initialHunk: initialHunk
                )
            )
        }
        if let comparison, let ruler = coordinator.comparisonRuler {
            ruler.setLines(comparison.lines)
            ruler.scrollToStart()
            navigation?.setComparison(comparison, in: scrollView)
        } else {
            textView.scroll(.zero)
        }
    }

    /// Colours each line by its prefix. Full-file comparisons have already had Git's
    /// headers removed, so a source line starting with "++" or "--" is a normal change.
    static func attributed(
        _ diff: String, style: Style, fixedLineHeight: Bool = false, continuationPrefix: String? = nil,
        initialHunk: UnifiedDiffHunk = .init()
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let font = GitTreesUI.monospacedNSFont
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        if fixedLineHeight {
            let height = ceil(font.ascender - font.descender + font.leading)
            paragraph.minimumLineHeight = height
            paragraph.maximumLineHeight = height
        }

        var hunk = initialHunk
        // Match the paginator's LF boundaries, including when LF is part of CRLF.
        let lines = diff.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let text = String(line)
            let prefix = index == 0 ? continuationPrefix ?? text : text
            let marker = UnifiedDiffMarker(prefix)
            var colour = NSColor.labelColor
            var background: NSColor?

            let isFileHeader = style == .patch && !hunk.hasRemainingLines
                && (prefix.utf8.starts(with: "+++".utf8) || prefix.utf8.starts(with: "---".utf8))
            if style == .patch { hunk.consume(prefix) }
            if isFileHeader {
                colour = .secondaryLabelColor
            } else if prefix.hasPrefix("@@") {
                colour = .systemPurple
            } else if prefix.hasPrefix("diff ") || prefix.hasPrefix("index ")
                        || prefix.hasPrefix("new file") || prefix.hasPrefix("deleted file")
                        || prefix.hasPrefix("similarity index") || prefix.hasPrefix("rename ")
                        || prefix.hasPrefix("old mode") || prefix.hasPrefix("new mode") {
                colour = .secondaryLabelColor
            } else if marker == .addition {
                colour = .systemGreen
                background = NSColor.systemGreen.withAlphaComponent(0.08)
            } else if marker == .deletion {
                colour = .systemRed
                background = NSColor.systemRed.withAlphaComponent(0.08)
            } else if marker == .annotation {
                colour = .tertiaryLabelColor
            }

            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: colour,
                .paragraphStyle: paragraph
            ]
            if let background { attributes[.backgroundColor] = background }
            result.append(NSAttributedString(string: text + "\n", attributes: attributes))
        }
        return result
    }

    final class Coordinator {
        weak var textView: NSTextView?
        weak var comparisonRuler: FileComparisonRuler?
        var lastText: String?
        var lastContinuationPrefix: String?
        var lastInitialHunk = UnifiedDiffHunk()
        var lastComparison: FileComparison?
        var style: Style = .plain
    }
}
