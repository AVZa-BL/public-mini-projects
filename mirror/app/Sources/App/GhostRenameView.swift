import SwiftUI
import Combine

/// Holds one pending "Rename to safe name…" and the outcome of each attempt.
/// No SwiftUI macro-backed wrappers in this app: see VolumeStore.
final class GhostRenamer: ObservableObject {
    @Published private(set) var pending: GhostRename.Plan? = nil
    @Published var showConfirm = false
    /// Outcome per path, shown under the path.
    @Published private(set) var outcomes: [String: (text: String, ok: Bool)] = [:]
    private var pendingPath: String? = nil

    func prepare(path: String, sourceRoot: String) {
        switch GhostRename.plan(path: path, sourceRoot: sourceRoot) {
        case .success(let plan):
            pending = plan
            pendingPath = path
            showConfirm = true
        case .failure(let problem):
            outcomes[path] = (problem.description, false)
        }
    }

    func confirm() {
        guard let plan = pending, let path = pendingPath else { return }
        switch GhostRename.perform(plan) {
        case .success(true):
            outcomes[path] = ("Renamed to \"\(plan.newDisplay)\". It opens now; the next mirror copies it under the new name.", true)
        case .success(false):
            outcomes[path] = ("Renamed to \"\(plan.newDisplay)\", but it still cannot be opened. Run Disk Utility First Aid on the drive.", false)
        case .failure(let problem):
            outcomes[path] = (problem.description, false)
        }
        cancel()
    }

    func cancel() {
        pending = nil
        pendingPath = nil
        showConfirm = false
    }

    func reset() { outcomes = [:]; cancel() }
}

/// The source files the last run could not open, each with "Rename to safe name…".
struct UnreadableFilesView: View {
    let paths: [String]
    let sourceRoot: String
    @ObservedObject var renamer: GhostRenamer

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(paths.count) source file(s) could not be opened and were not copied")
                .font(.callout.weight(.semibold))
                .foregroundColor(.orange)
            Text("Usually a name the drive stored in a form macOS cannot look up. A rename to a safe spelling changes only the source drive.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(paths, id: \.self) { path in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(path)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Rename to safe name…") {
                            renamer.prepare(path: path, sourceRoot: sourceRoot)
                        }
                        .controlSize(.small)
                        .disabled(renamer.outcomes[path]?.ok == true)
                    }
                    if let outcome = renamer.outcomes[path] {
                        Text(outcome.text)
                            .font(.caption)
                            .foregroundColor(outcome.ok ? .green : .red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .alert("Rename this file on the source drive?", isPresented: $renamer.showConfirm) {
            Button("Rename") { renamer.confirm() }
            Button("Cancel", role: .cancel) { renamer.cancel() }
        } message: {
            Text(confirmText)
        }
    }

    private var confirmText: String {
        guard let plan = renamer.pending else { return "" }
        return """
        Old name: \(plan.oldDisplay)
        New name: \(plan.newDisplay)
        Folder: \(plan.directory)

        Only this source file is renamed; nothing else is changed now. The next mirror copies it under the new name, \
        and a copy under the old name on a target (if one exists) is deleted there; that deletion counts toward the deletion limit.
        """
    }
}
