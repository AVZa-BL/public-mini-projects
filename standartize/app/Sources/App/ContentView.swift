import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var runner: Runner

    // Remembered between launches.
    @AppStorage("source") private var source = ""
    @AppStorage("logDir") private var logDir = Runner.defaultLogDirectory
    @AppStorage("resolution") private var resolution: Resolution = .p720
    @AppStorage("fps") private var fps = 30
    @AppStorage("encoder") private var encoder: Encoder = .hardware
    @AppStorage("factor") private var factor = 125
    @AppStorage("minK") private var minK = 1500
    @AppStorage("maxK") private var maxK = 5000
    @AppStorage("crf") private var crf = 20
    @AppStorage("audioK") private var audioK = 160
    @AppStorage("originals") private var originals: OriginalsPolicy = .delete
    @AppStorage("noGrow") private var noGrow = false
    @AppStorage("parallelJobs") private var parallelJobs = 2

    // Window-only flags. An ObservableObject instead of @State: the Command
    // Line Tools (no Xcode) cannot expand SwiftUI's @State macro.
    @StateObject private var flags = ViewFlags()

    private var settings: JobSettings {
        var s = JobSettings()
        s.source = source; s.logDir = logDir
        s.resolution = resolution; s.fps = fps; s.encoder = encoder
        s.bitrateFactorPct = factor; s.minBitrateK = minK; s.maxBitrateK = maxK
        s.crf = crf; s.audioBitrateK = audioK; s.originals = originals; s.noGrow = noGrow
        s.parallelJobs = parallelJobs
        return s
    }

    private var problems: [String] { return settings.validationProblems() }
    private var busy: Bool { return runner.isRunning }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                targetSection
                parametersSection
                actionBar
                if let state = runner.state {
                    ProgressPanel(state: state, showOutput: $flags.showOutput,
                                  onRetryFailed: retryAction)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 780, minHeight: 640)
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            guard !busy, let item = providers.first else { return false }
            _ = item.loadObject(ofClass: URL.self) { url, _ in
                guard let url = url else { return }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    DispatchQueue.main.async { source = url.path }
                }
            }
            return true
        }
        .confirmationDialog("Delete the originals after converting?", isPresented: $flags.confirmDelete) {
            Button("Convert and Delete Originals", role: .destructive) {
                runner.start(settings, dryRun: false, onlyList: flags.pendingOnlyList)
                flags.pendingOnlyList = nil
            }
            Button("Cancel", role: .cancel) { flags.pendingOnlyList = nil }
        } message: {
            Text("Each original is deleted only after its new \(settings.tag) file passes every check (format, size, frame rate, audio, length, clean ending). Files that fail keep their original.")
        }
        .alert(alertTitle, isPresented: $runner.showOutcomeAlert) {
            Button("OK") {}
            if let csv = runner.state?.csvPath, !csv.isEmpty {
                Button("Open CSV") { NSWorkspace.shared.open(URL(fileURLWithPath: csv)) }
            }
        } message: { Text(alertMessage) }
    }

    // MARK: - Target

    private var targetSection: some View {
        GroupBox("Target") {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Videos").gridColumnAlignment(.trailing)
                    PathField(path: source, placeholder: "Choose a folder, or drop one on this window")
                    Button("Choose…") { if let p = pickFolder(start: source) { source = p } }
                    revealButton(source)
                }
                GridRow {
                    Text("Logs")
                    PathField(path: logDir, placeholder: "Folder for the .log and .csv files")
                    Button("Choose…") { if let p = pickFolder(start: logDir, create: true) { logDir = p } }
                    revealButton(logDir)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(busy)
        }
    }

    // MARK: - Parameters

    private var parametersSection: some View {
        GroupBox("Parameters") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Resolution").gridColumnAlignment(.trailing)
                    Picker("", selection: $resolution) {
                        ForEach(Resolution.allCases) { r in Text(r.rawValue).tag(r) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
                    .onChange(of: resolution) { _ in resetBitrates() }
                    Text(verbatim: "\(resolution.width)×\(resolution.height)").foregroundStyle(.secondary).monospacedDigit()
                }
                GridRow {
                    Text("Frame rate")
                    Picker("", selection: $fps) {
                        ForEach(JobSettings.fpsChoices, id: \.self) { f in Text("\(f)").tag(f) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
                    .onChange(of: fps) { _ in resetBitrates() }
                    Text("fps").foregroundStyle(.secondary)
                }
                GridRow {
                    Text("Encoder")
                    Picker("", selection: $encoder) {
                        ForEach(Encoder.allCases) { e in Text(e.label).tag(e) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
                    EmptyView()
                }
                GridRow {
                    Text("At the same time")
                    Picker("", selection: $parallelJobs) {
                        ForEach(JobSettings.parallelChoices, id: \.self) { n in Text("\(n)").tag(n) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
                    .help("How many videos are converted at once. More can be faster until the encoder, the processor or the drive is the limit; then each video just runs slower.")
                    Text(parallelJobs == 1 ? "video" : "videos").foregroundStyle(.secondary)
                }
                GridRow {
                    Text("Video quality")
                    if encoder == .hardware {
                        HStack(spacing: 8) {
                            Picker("", selection: $factor) {
                                Text("= source").tag(100)
                                Text("source +25 %").tag(125)
                                Text("source +50 %").tag(150)
                            }
                            .labelsHidden().frame(width: 140)
                            Text("limited to")
                            Stepper(value: $minK, in: 100...max(100, maxK), step: 100) {
                                Text("\(mbps(minK))").monospacedDigit().frame(width: 44, alignment: .trailing)
                            }
                            Text("–")
                            Stepper(value: $maxK, in: minK...100000, step: 500) {
                                Text("\(mbps(maxK))").monospacedDigit().frame(width: 44, alignment: .trailing)
                            }
                            Text("Mb/s")
                        }
                    } else {
                        HStack {
                            Slider(value: Binding(get: { Double(crf) }, set: { crf = Int($0.rounded()) }), in: 16...28, step: 1)
                                .frame(width: 220)
                            Text("CRF \(crf)").monospacedDigit()
                            Text(crf <= 18 ? "· near-lossless, large" : crf >= 24 ? "· small, softer" : "· balanced")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("Reset") { factor = 125; crf = 20; resetBitrates() }.controlSize(.small)
                }
                GridRow {
                    Text("Size")
                    Toggle("Never above the source bitrate (new files stay about as small as the originals)", isOn: $noGrow)
                        .help("Caps the video bitrate at the source's, even below the minimum above. Low-bitrate sources then stay small; their quality is not raised.")
                    EmptyView()
                }
                GridRow {
                    Text("Audio")
                    Picker("", selection: $audioK) {
                        ForEach(JobSettings.audioChoices, id: \.self) { a in Text("AAC stereo \(a) kb/s").tag(a) }
                    }
                    .labelsHidden().frame(width: 200)
                    EmptyView()
                }
                GridRow {
                    Text("Originals")
                    Picker("", selection: $originals) {
                        Text("Delete each original after its new file passes all checks").tag(OriginalsPolicy.delete)
                        Text("Keep originals, save new files as name_\(settings.tag).mp4").tag(OriginalsPolicy.keep)
                    }
                    .pickerStyle(.radioGroup).labelsHidden()
                    EmptyView()
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(busy)
        }
    }

    // MARK: - Actions

    private var actionBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(settings.summary).font(.callout.weight(.medium))
                if let problem = problems.first {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                } else if let err = runner.startupError {
                    Label(err, systemImage: "xmark.octagon").foregroundStyle(.red).font(.caption)
                } else {
                    Text("Already-standard videos are skipped, so you can stop and start again at any time.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: "Version " + AppInfo.versionString(info: Bundle.main.infoDictionary))
                    .font(.caption2).foregroundStyle(.tertiary).textSelection(.enabled)
            }
            Spacer()
            if busy {
                Button(role: .destructive) { runner.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .keyboardShortcut(".", modifiers: .command)
            } else {
                Button { runner.start(settings, dryRun: true) } label: { Label("Preview", systemImage: "eye") }
                    .help("Dry run: scan and show the plan, change nothing")
                    .disabled(!problems.isEmpty)
                Button { startRun(onlyList: nil) } label: { Label("Start", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!problems.isEmpty)
            }
        }
    }

    // MARK: - Helpers

    private var retryAction: (() -> Void)? {
        if busy || !problems.isEmpty { return nil }
        return { retryFailed() }
    }

    private func startRun(onlyList: String?) {
        if originals == .delete {
            flags.pendingOnlyList = onlyList
            flags.confirmDelete = true
        } else {
            runner.start(settings, dryRun: false, onlyList: onlyList)
        }
    }

    /// Writes the failed paths of the last run to a list in the log folder and
    /// runs again on only those files.
    private func retryFailed() {
        guard let text = runner.state?.retryListText else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = URL(fileURLWithPath: logDir).appendingPathComponent("retry_failed_\(stamp).txt")
        do {
            try FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            runner.reportStartupError("Could not write the retry list: \(error.localizedDescription)")
            return
        }
        startRun(onlyList: url.path)
    }

    private func resetBitrates() {
        let r = JobSettings.defaultRange(resolution, fps: fps)
        minK = r.min; maxK = r.max
    }

    private func mbps(_ k: Int) -> String {
        return k % 1000 == 0 ? "\(k / 1000)" : String(format: "%.1f", Double(k) / 1000)
    }

    private func revealButton(_ path: String) -> some View {
        Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: { Image(systemName: "folder") }
            .help("Open in Finder")
            .disabled(path.isEmpty || !FileManager.default.fileExists(atPath: path))
    }

    private func pickFolder(start: String, create: Bool = false) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = create
        panel.prompt = "Choose"
        if !start.isEmpty { panel.directoryURL = URL(fileURLWithPath: start) }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private var alertTitle: String {
        switch runner.state?.outcome {
        case .completed?: return "All videos converted"
        case .nothingToDo?: return "Nothing to convert"
        case .completedWithFailures(let n)?: return "Finished — \(n) file\(n == 1 ? "" : "s") failed"
        case .preview?: return "Preview ready"
        case .stopped?: return "Stopped"
        case .failed?: return "The run could not finish"
        case nil: return ""
        }
    }

    private var alertMessage: String {
        guard let s = runner.state else { return "" }
        switch s.outcome {
        case .preview?:
            let p = s.plan ?? RunState.Plan()
            return "\(p.convert) to convert (\(Format.duration(p.mediaSeconds)) of video, \(Format.bytes(p.bytes))), \(p.skip) already standard, \(p.broken) unreadable. Nothing was changed."
        case .failed(let why)?:
            return why
        case .nothingToDo?:
            let n = s.plan?.skip ?? 0
            return n == 0 ? "No video files were found in this folder." : "All \(n) videos already match \(s.target). Nothing was changed."
        case .stopped?:
            return "\(s.converted) converted before stopping. Videos in progress kept their originals. Press Start to continue."
        default:
            let why = s.failureSummary.isEmpty ? "" : " Failed: \(s.failureSummary)."
            return "\(s.converted) converted, \(s.failed) failed (originals kept) in \(Format.duration(s.elapsed)). \(Format.bytes(s.bytesIn)) → \(Format.bytes(s.bytesOut)).\(why)"
        }
    }
}

final class ViewFlags: ObservableObject {
    @Published var confirmDelete = false
    @Published var showOutput = false
    @Published var pendingOnlyList: String? = nil
}

/// Read-only path display that truncates in the middle.
struct PathField: View {
    let path: String
    let placeholder: String
    var body: some View {
        Text(path.isEmpty ? placeholder : path)
            .foregroundStyle(path.isEmpty ? .secondary : .primary)
            .lineLimit(1).truncationMode(.middle)
            .frame(minWidth: 380, maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
            .help(path)
    }
}
