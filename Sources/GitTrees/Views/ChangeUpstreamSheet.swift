import GitTreesCore
import SwiftUI

struct ChangeUpstreamSheet: View {
    @Environment(RepositoryService.self) private var service
    @Environment(\.dismiss) private var dismiss

    let worktree: Worktree

    @State private var search = ""
    @State private var selectedRef: String?
    @State private var isSaving = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        let current = service.branch(for: worktree)
        let remoteBranches = service.remoteBranches
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? remoteBranches : remoteBranches.filter {
            $0.name.localizedStandardContains(query)
        }
        let target = matches.first { $0.refName == selectedRef && $0.refName != current?.upstreamRef }
        let canEdit = service.canChangeUpstream(in: worktree)

        VStack(alignment: .leading, spacing: 14) {
            Text("Change Upstream").font(.headline)
            LabeledContent("Local branch", value: worktree.branchName ?? worktree.displayName)
            LabeledContent("Current upstream", value: current?.upstreamName ?? "None")

            if remoteBranches.isEmpty {
                Text(service.remotes.isEmpty
                     ? "Add a remote to this repository and fetch its branches."
                     : "Fetch remote branches to choose an upstream.")
                    .foregroundStyle(.secondary)
            } else {
                TextField("Search remote branches", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)

                List(selection: $selectedRef) {
                    ForEach(matches) { branch in
                        Text(branch.name).tag(branch.refName)
                    }
                }
                .accessibilityLabel("Remote branches")
                .frame(height: 240)
                .overlay {
                    if matches.isEmpty {
                        Text("No matching remote branches").foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Button("Clear Upstream") { save(upstream: nil) }
                    .disabled(!canEdit || current?.hasUpstream != true)
                if isSaving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Change Upstream") {
                    guard let target else { return }
                    save(upstream: target)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(target == nil || !canEdit)
            }
        }
        .padding(20)
        .frame(width: 500)
        .disabled(isSaving)
        .interactiveDismissDisabled(isSaving)
        .onAppear { searchFocused = true }
        .onChange(of: service.repository?.id) { _, _ in dismiss() }
    }

    private func save(upstream: Branch?) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            let changed = await service.changeUpstream(in: worktree, to: upstream)
            isSaving = false
            if changed { dismiss() }
        }
    }
}
