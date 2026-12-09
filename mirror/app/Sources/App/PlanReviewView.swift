import SwiftUI

/// The plan of a preview run, one line per target, confirmed once before the
/// real mirror starts.
struct PlanReviewView: View {
    let review: PlanReview
    let driveName: (String) -> String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(review.canProceed ? "Mirror these changes?" : "Nothing can be mirrored")
                .font(.title2.weight(.semibold))
            if let failure = review.failure {
                Label(failure, systemImage: "xmark.octagon").foregroundColor(.red)
            }
            ForEach(review.items, id: \.label) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: icon(item)).foregroundColor(color(item))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(driveName(item.label)).font(.headline)
                        Text(review.line(for: item))
                            .foregroundColor(item.problem == nil ? .primary : color(item))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if review.unreadableSourceCount > 0 {
                Label("\(review.unreadableSourceCount) source file(s) cannot be opened by macOS and will be skipped (see the log).",
                      systemImage: "exclamationmark.triangle")
                    .foregroundColor(.orange)
            }
            if review.totalDeletions > 0 {
                Label("\(review.totalDeletions) file(s) will be deleted on the target(s) because they are no longer on the source.",
                      systemImage: "trash")
                    .foregroundColor(.orange)
            }
            if review.nothingToChange {
                Text("The targets already match the source; the mirror will only check them and record the version.")
                    .foregroundColor(.secondary)
            }
            Text("The real run scans again before it changes anything and keeps the same deletion limit.")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Start Mirror") { onConfirm() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!review.canProceed)
            }
        }
        .padding(20)
        .frame(minWidth: 520)
    }

    private func icon(_ item: PlanReview.Item) -> String {
        if item.outcome == .notMounted { return "minus.circle" }
        return item.willMirror ? "externaldrive.fill.badge.checkmark" : "xmark.octagon.fill"
    }

    private func color(_ item: PlanReview.Item) -> Color {
        if item.outcome == .notMounted { return .secondary }
        return item.willMirror ? .green : .red
    }
}
