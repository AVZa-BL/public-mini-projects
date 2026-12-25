import SwiftUI
import AppKit

/// The live view of a run: scan → plan → overall and per-file progress → results.
struct ProgressPanel: View {
    let state: RunState
    @Binding var showOutput: Bool
    /// Starts a run of only the failed files; nil hides the button.
    var onRetryFailed: (() -> Void)? = nil

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                header
                if (state.phase == .scanning || state.phase == .starting) && !state.isEstimating { scanning }
                if let plan = state.plan { planTiles(plan) }
                if !state.examples.isEmpty || state.isEstimating { examplesTable }
                if state.phase == .converting || (state.phase == .finished && !state.dryRun && state.plan != nil) { overall }
                if state.phase == .converting { ForEach(state.active) { currentFile($0) } }
                if !state.failureCounts.isEmpty { failureGroups }
                if !state.results.isEmpty { resultsList }
                if !state.brokenFiles.isEmpty { brokenList }
                footer
            }
            .padding(6)
        } label: {
            Text(state.dryRun ? "Preview (dry run — nothing is changed)" : "Progress")
        }
    }

    // MARK: pieces

    private var header: some View {
        HStack(spacing: 8) {
            switch state.phase {
            case .starting, .scanning:
                ProgressView().controlSize(.small)
                Text(state.isEstimating ? "Test-encoding example videos…" : "Scanning videos…").font(.headline)
            case .converting:
                ProgressView().controlSize(.small)
                Text("Converting to \(state.target)").font(.headline)
            case .finished:
                Image(systemName: icon).foregroundStyle(iconColor)
                Text(finishedTitle).font(.headline)
            }
            Spacer()
            if state.converted + state.failed > 0 {
                Label(String(state.converted), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    .help("Converted")
                Label(String(state.failed), systemImage: "xmark.circle.fill").foregroundStyle(state.failed > 0 ? .red : .secondary)
                    .help("Failed (original kept)")
            }
        }
        .monospacedDigit()
    }

    private var scanning: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: Double(state.scanIndex), total: Double(max(state.scanTotal, 1)))
            Text(verbatim: state.scanTotal > 0 ? "\(state.scanIndex) / \(state.scanTotal)  \(state.scanPath)" : "Looking for video files…")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private func planTiles(_ p: RunState.Plan) -> some View {
        HStack(spacing: 10) {
            tile("To convert", "\(p.convert)", "\(Format.duration(p.mediaSeconds)) · \(Format.bytes(p.bytes))")
            tile("Already standard", "\(p.skip)", "skipped")
            tile("Unreadable", "\(p.broken)", "kept untouched", warn: p.broken > 0)
            if p.predictedBytes > 0 {
                let net = p.predictedBytes - p.bytes
                tile("Predicted size", "~" + Format.bytes(p.predictedBytes),
                     (net > 0 ? "+" : "−") + Format.bytes(abs(net)) + " vs now · rough", warn: net > 0)
            }
            if state.dryRun {
                tile("Estimated time", Format.duration(p.estimateSeconds), "rough, refined live during the run")
            } else if state.phase == .finished {
                tile("Elapsed", Format.duration(state.elapsed), "")
            } else {
                tile("Time left", Format.duration(state.overallETA), "live estimate")
            }
        }
    }

    private func tile(_ title: String, _ value: String, _ note: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
                .foregroundStyle(warn ? Color.orange : Color.primary)
            Text(note).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    /// Real videos at the 50th…99th percentile by size, each with its estimated output size.
    private var examplesTable: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Example videos by size, with these settings").font(.subheadline.weight(.medium))
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    Text("Percentile"); Text("Video"); Text("Now"); Text("Estimated"); Text("Change"); Text("Range")
                }
                .foregroundStyle(.secondary)
                ForEach(state.examples) { e in
                    GridRow {
                        Text(e.label).fontWeight(.semibold)
                        Text(e.path).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(e.path + "\n" + e.info.replacingOccurrences(of: ",", with: " · ") + " · " + Format.duration(e.durationSeconds))
                        Text(Format.bytes(e.sourceBytes))
                        Text(verbatim: "~" + Format.bytes(e.estimatedBytes))
                        Text(e.change).foregroundStyle(e.grows ? Color.orange : Color.primary)
                        Text(e.basis).foregroundStyle(.secondary)
                    }
                }
            }
            .font(.caption).monospacedDigit()
            Text("p90 = 90 % of the videos to convert are this size or smaller. Estimates come from short test encodes; the range is the least and most demanding part tested.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    private var overall: some View {
        let count = state.plan?.convert ?? state.active.first?.count ?? 0
        let doneFiles = state.converted + state.failed
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("All files").font(.subheadline.weight(.medium))
                Spacer()
                Text(verbatim: "\(doneFiles) / \(count) files · \(String(format: "%.1f", state.overallPercent)) %")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: min(state.overallPercent, 100), total: 100)
            if state.converted > 0 {
                Text(verbatim: (state.savedBytes >= 0 ? "Saved so far: " : "Grew so far: ")
                     + Format.bytes(abs(state.savedBytes))
                     + (state.grewFiles > 0 ? " · \(state.grewFiles) file\(state.grewFiles == 1 ? "" : "s") got bigger" : ""))
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(state.savedBytes >= 0 ? Color.secondary : Color.orange)
            }
        }
    }

    private func currentFile(_ f: RunState.CurrentFile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: "[\(f.index)/\(f.count)]").monospacedDigit().foregroundStyle(.secondary)
                Text(f.path).lineLimit(1).truncationMode(.middle).font(.subheadline.weight(.medium))
            }
            ProgressView(value: min(f.percent, 100), total: 100)
            HStack {
                Text(f.info.replacingOccurrences(of: ",", with: " · ") + " · " + Format.bytes(f.bytes))
                Spacer()
                Text("\(Format.duration(f.position)) / \(Format.duration(f.durationSeconds)) · \(String(format: "%.1f", f.speed))× · \(Format.duration(f.eta)) left")
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.4)))
    }

    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Finished files (newest first)").font(.caption).foregroundStyle(.secondary)
            List(state.results) { r in
                HStack(spacing: 8) {
                    Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(r.ok ? .green : .red)
                    Text(r.path).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if r.ok {
                        Text("\(Format.bytes(r.sourceBytes)) → \(Format.bytes(r.outputBytes)) · \(Format.duration(r.elapsed))")
                            .foregroundStyle(r.grew ? Color.orange : Color.secondary).monospacedDigit()
                            .help(r.grew ? "The new file is bigger than the original. Turn on \"Never above the source bitrate\" to avoid this." : "")
                    } else {
                        Text(verbatim: FailureKind.label(r.code) + (r.reason.isEmpty ? "" : ": " + r.reason))
                            .foregroundStyle(.red).lineLimit(1)
                            .help(r.reason + "\n\n" + FailureKind.hint(r.code))
                    }
                }
                .font(.caption)
            }
            .frame(minHeight: 120, maxHeight: 220)
        }
    }

    /// Failures grouped by cause, each with what to do next.
    private var failureGroups: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: "\(state.failed) failed — originals kept: \(state.failureSummary)")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.red)
                Spacer()
                if let retry = onRetryFailed, state.phase == .finished, state.retryListText != nil {
                    Button { retry() } label: { Label("Retry failed (\(state.failedPaths.count))", systemImage: "arrow.clockwise") }
                        .controlSize(.small)
                        .help("Runs again on only the files that failed, with the current settings")
                }
            }
            ForEach(state.failureGroups, id: \.code) { g in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "\(g.count) × \(FailureKind.label(g.code))").font(.caption.weight(.semibold))
                        .frame(minWidth: 150, alignment: .leading)
                    Text(FailureKind.hint(g.code)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.06)))
    }

    private var brokenList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Unreadable files (will not be touched)").font(.caption).foregroundStyle(.orange)
            ForEach(state.brokenFiles.prefix(8), id: \.self) { Text("• " + $0).font(.caption).lineLimit(1).truncationMode(.middle) }
            if state.brokenFiles.count > 8 { Text(verbatim: "… and \(state.brokenFiles.count - 8) more (see the CSV)").font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if !state.logPath.isEmpty {
                    Button("Open Log") { NSWorkspace.shared.open(URL(fileURLWithPath: state.logPath)) }
                    Button("Open CSV") { NSWorkspace.shared.open(URL(fileURLWithPath: state.csvPath)) }
                        .disabled(state.csvPath.isEmpty)
                    Button("Show Logs Folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: state.logPath)])
                    }
                    if !state.errorLogPath.isEmpty {
                        Button("ffmpeg Errors") { NSWorkspace.shared.open(URL(fileURLWithPath: state.errorLogPath)) }
                    }
                }
                Spacer()
                Toggle("Script output", isOn: $showOutput).toggleStyle(.switch).controlSize(.small)
            }
            .controlSize(.small)
            if showOutput {
                ScrollView {
                    Text(state.textLines.suffix(300).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 140)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            }
        }
    }

    // MARK: outcome styling

    private var icon: String {
        switch state.outcome {
        case .completed?, .preview?, .nothingToDo?: return "checkmark.seal.fill"
        case .completedWithFailures?: return "exclamationmark.triangle.fill"
        case .stopped?: return "stop.circle.fill"
        default: return "xmark.octagon.fill"
        }
    }
    private var iconColor: Color {
        switch state.outcome {
        case .completed?, .preview?, .nothingToDo?: return .green
        case .completedWithFailures?, .stopped?: return .orange
        default: return .red
        }
    }
    private var finishedTitle: String {
        switch state.outcome {
        case .completed?: return "Done"
        case .nothingToDo?: return "Nothing to convert — everything already matches"
        case .completedWithFailures(let n)?: return "Done — \(n) failed (originals kept)"
        case .preview?: return "Preview finished — nothing was changed"
        case .stopped?: return "Stopped — press Start to continue"
        case .failed(let why)?: return "Could not run: \(why)"
        case nil: return "Finished"
        }
    }
}
