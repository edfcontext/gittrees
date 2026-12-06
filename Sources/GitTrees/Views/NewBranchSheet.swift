import GitTreesCore
import SwiftUI

struct NewBranchSheet: View {
    @Environment(RepositoryService.self) private var service
    @Environment(\.dismiss) private var dismiss

    let worktree: Worktree

    @State private var name = ""
    @State private var isCreating = false
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Branch").font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Create a branch from the current checkout and switch to it in this worktree.")
                Text(RepositorySidebar.abbreviate(worktree.path))
                    .font(GitTreesUI.monospaced)
                    .textSelection(.enabled)
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            LabeledContent("Branch name") {
                TextField("", text: $name, prompt: Text("feature/my-branch"))
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .onSubmit(create)
            }

            if nameExists {
                Text("A branch with this name already exists.")
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                if isCreating { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create & Switch", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
            }
        }
        .padding(20)
        .frame(width: 500)
        .disabled(isCreating)
        .interactiveDismissDisabled(isCreating)
        .onAppear { nameFocused = true }
        .onChange(of: service.repository?.id) { _, _ in dismiss() }
    }

    private var branchName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameExists: Bool {
        service.localBranches.contains { $0.name == branchName }
            || service.worktrees.contains { $0.branchName == branchName }
    }

    private var canCreate: Bool {
        !branchName.isEmpty && !nameExists && !isCreating && service.canCreateBranch(in: worktree)
    }

    private func create() {
        guard canCreate else { return }
        let name = branchName
        isCreating = true
        Task {
            let created = await service.createBranch(name: name, in: worktree)
            isCreating = false
            if created { dismiss() }
        }
    }
}
