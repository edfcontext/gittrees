import GitTreesCore
import SwiftUI

struct FileComparisonToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Compare in Context", isOn: $isOn)
            .toggleStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .help("Show the full file with additions and removals highlighted.")
    }
}

struct FileComparisonView: View {
    private enum Layout: String {
        case unified, sideBySide
    }

    var revision = 0
    let load: () async throws -> FileComparison?

    @AppStorage("fileComparisonLayout") private var layout = Layout.unified
    @State private var result: Result<FileComparison?, Error>?
    @State private var navigation = FileComparisonNavigation()

    var body: some View {
        Group {
            switch result {
            case .none:
                ProgressView("Loading file…")
            case .success(let comparison):
                if let comparison {
                    if comparison.lines.isEmpty {
                        ContentUnavailableView("Empty File", systemImage: "doc")
                    } else {
                        VStack(spacing: 0) {
                            toolbar
                            Divider()
                            switch layout {
                            case .unified:
                                MonospacedTextView(comparison: comparison, navigation: navigation)
                            case .sideBySide:
                                sideLabels
                                Divider()
                                SideBySideFileComparisonView(comparison: comparison, navigation: navigation)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("No Text Comparison", systemImage: "doc")
                }
            case .failure(let error):
                ContentUnavailableView(
                    "Could Not Load Comparison",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error.localizedDescription)
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: revision) {
            do {
                let text = try await load()
                guard !Task.isCancelled else { return }
                result = .success(text)
            } catch {
                guard !Task.isCancelled else { return }
                result = .failure(error)
            }
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            toolbarRow
                .labelStyle(.titleAndIcon)
            toolbarRow
                .labelStyle(.iconOnly)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(GitTreesUI.barBackground)
    }

    private var toolbarRow: some View {
        HStack(spacing: 8) {
            Picker("Comparison Layout", selection: $layout) {
                Text("Unified").tag(Layout.unified)
                Text("Side by Side").tag(Layout.sideBySide)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 4)
            FileComparisonChangeButtons(navigation: navigation)
                .fixedSize()
        }
    }

    private var sideLabels: some View {
        HStack(spacing: 1) {
            Text("Original").frame(maxWidth: .infinity)
            Text("Updated").frame(maxWidth: .infinity)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.vertical, 4)
        .background(GitTreesUI.barBackground)
    }
}

private struct FileComparisonChangeButtons: View {
    let navigation: FileComparisonNavigation

    var body: some View {
        HStack(spacing: 8) {
            Button("Previous Change", systemImage: "chevron.up") {
                navigation.jump(to: navigation.previous)
            }
            .disabled(navigation.previous == nil)
            .help("Previous Change")
            Button("Next Change", systemImage: "chevron.down") {
                navigation.jump(to: navigation.next)
            }
            .disabled(navigation.next == nil)
            .help("Next Change")
        }
    }
}
