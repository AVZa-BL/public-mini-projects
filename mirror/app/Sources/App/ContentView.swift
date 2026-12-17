import SwiftUI
import AppKit
import Combine

struct ContentView: View {
    @EnvironmentObject private var runner: MirrorRunner
    @StateObject private var settings = RunSettings()
    // No SwiftUI macro-backed wrappers in this app: see VolumeStore.
    @StateObject private var volumeStore = VolumeStore()
    @StateObject private var ghostRenamer = GhostRenamer()

    private var volumes: [VolumeInfo] { return volumeStore.volumes }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            drivesSection
            progressSection
            logSection
            footer
        }
        .padding(16)
        .frame(minWidth: 780, minHeight: 700)
        .sheet(isPresented: $runner.showPlanReview, onDismiss: {
            if runner.planReview != nil { runner.cancelPlan() }
        }) {
            if let review = runner.planReview {
                PlanReviewView(review: review,
                               driveName: { label in runner.configuration?.volumeName(forLabel: label) ?? label },
                               onConfirm: { runner.confirmPlan() },
                               onCancel: { runner.cancelPlan() })
            }
        }
        .alert(alertTitle, isPresented: $runner.showOutcomeAlert) {
            Button("OK") {}
        } message: {
            Text(alertMessage)
        }
    }

    // MARK: - Derived state

    private var configuration: RunConfiguration { return settings.configuration() }

    private var problems: [String] { return configuration.validationProblems() }

    private var mountNotes: [String] {
        var notes: [String] = []
        let names = volumes.map { $0.name }
        let config = configuration
        if config.isAppend {
            if !config.appendFrom.isEmpty && !ContentView.isFolder(config.appendFrom) {
                notes.append("The folder \"\(config.appendFrom)\" does not exist (is its drive mounted?).")
            }
        } else if !config.sourceName.isEmpty && !names.contains(config.sourceName) {
            notes.append("The source drive \"\(config.sourceName)\" is not mounted.")
        }
        for label in config.targetLabels {
            if let name = config.volumeName(forLabel: label), !names.contains(name) {
                notes.append("\"\(name)\" is not mounted; that target would be skipped.")
            }
        }
        return notes
    }

    private var canStart: Bool {
        if runner.isRunning || !problems.isEmpty { return false }
        if configuration.isAppend { return ContentView.isFolder(configuration.appendFrom) }
        return volumes.contains { $0.name == configuration.sourceName }
    }

    private static func isFolder(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The run on screen (or about to start) is an append rather than a mirror.
    private var isAppendRun: Bool { return runner.configuration?.isAppend ?? (settings.mode == .append) }

    /// Replaces the script's TARGETn labels by the drive names.
    private func humanize(_ text: String) -> String {
        guard let config = runner.configuration else { return text }
        var result = text
        for label in config.targetLabels {
            if let name = config.volumeName(forLabel: label) {
                result = result.replacingOccurrences(of: label, with: name)
            }
        }
        return result
    }

    // MARK: - Drives

    private var drivesSection: some View {
        GroupBox("Drives") {
            VStack(alignment: .leading, spacing: 10) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Mode").gridColumnAlignment(.trailing)
                        Picker("", selection: $settings.mode) {
                            Text("Mirror: exact copy").tag(RunConfiguration.Mode.mirror)
                            Text("Append: add only what is missing").tag(RunConfiguration.Mode.append)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 420)
                    }
                    GridRow {
                        Text("Source")
                        if settings.mode == .append {
                            HStack(spacing: 10) {
                                Text(settings.appendFrom.isEmpty ? "No folder chosen" : settings.appendFrom)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .foregroundColor(settings.appendFrom.isEmpty ? .secondary : .primary)
                                    .frame(maxWidth: 380, alignment: .leading)
                                Button("Choose Folder…") { chooseAppendFolder() }
                            }
                        } else {
                            volumePicker(selection: $settings.sourceName, placeholder: "Choose the source drive…")
                        }
                    }
                    ForEach(Array(settings.targets.indices), id: \.self) { index in
                        GridRow {
                            Text("Target \(index + 1)")
                            HStack(spacing: 8) {
                                volumePicker(selection: targetSelection(index), placeholder: "Choose a target drive…")
                                if index > 0 {
                                    Button { removeTarget(index) } label: { Image(systemName: "minus.circle") }
                                        .buttonStyle(.borderless)
                                        .help("Remove this target")
                                }
                            }
                        }
                    }
                    GridRow {
                        Text("")
                        HStack(spacing: 14) {
                            Button("Add target") { settings.targets.append("") }
                                .disabled(settings.targets.count >= RunConfiguration.maxTargets)
                            Toggle("Copy to all targets at the same time", isOn: $settings.parallel)
                                .disabled(settings.targets.count < 2)
                        }
                    }
                    GridRow {
                        Text("Folder")
                        HStack(spacing: 10) {
                            TextField("34", text: $settings.subfolder)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 140)
                            Text(settings.mode == .append
                                 ? "on each target; files and subfolders it lacks are added from the source folder"
                                 : "on the source drive, mirrored to the same folder on each target")
                                .font(.callout)
                                .foregroundColor(.secondary)
                        }
                    }
                    GridRow {
                        Text("Options")
                        HStack(spacing: 14) {
                            Toggle("Dry run (preview, nothing is changed)", isOn: $settings.dryRun)
                            if settings.mode == .mirror {
                                Text("Deletion limit")
                                TextField("1000", text: $settings.maxDelete)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 72)
                            }
                            Button("Refresh Drives") { refreshVolumes() }
                        }
                    }
                }
                ForEach(problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundColor(.orange)
                }
                if problems.isEmpty {
                    ForEach(mountNotes, id: \.self) { note in
                        Label(note, systemImage: "externaldrive.badge.questionmark")
                            .font(.callout)
                            .foregroundColor(.orange)
                    }
                }
                if let startupError = runner.startupError {
                    Label(startupError, systemImage: "xmark.octagon")
                        .font(.callout)
                        .foregroundColor(.red)
                }
            }
            .padding(6)
        }
        .disabled(runner.isRunning)
    }

    private func volumePicker(selection: Binding<String>, placeholder: String) -> some View {
        Picker("", selection: selection) {
            Text(placeholder).tag("")
            ForEach(pickerOptions(selected: selection.wrappedValue), id: \.self) { name in
                Text(displayName(name)).tag(name)
            }
        }
        .labelsHidden()
        .frame(maxWidth: 380)
    }

    // Bounds-checked: SwiftUI may read a row's binding once more after the row is removed.
    private func targetSelection(_ index: Int) -> Binding<String> {
        return Binding(get: { index < settings.targets.count ? settings.targets[index] : "" },
                       set: { if index < settings.targets.count { settings.targets[index] = $0 } })
    }

    private func removeTarget(_ index: Int) {
        if index < settings.targets.count { settings.targets.remove(at: index) }
    }

    private func pickerOptions(selected: String) -> [String] {
        var names = volumes.map { $0.name }
        if !selected.isEmpty && !names.contains(selected) { names.append(selected) }
        return names
    }

    private func displayName(_ name: String) -> String {
        if let volume = volumes.first(where: { $0.name == name }) {
            return volume.isInternal ? "\(name) (internal)" : name
        }
        return "\(name) (not mounted)"
    }

    // MARK: - Progress

    private var progressSection: some View {
        GroupBox("Progress") {
            VStack(alignment: .leading, spacing: 10) {
                if runner.isPlanPreview {
                    Label("Previewing first: nothing is changed until you confirm the plan.", systemImage: "eye")
                        .font(.callout)
                        .foregroundColor(.blue)
                }
                HStack(spacing: 8) {
                    statusIcon
                    Text(runner.model.outcome == nil ? humanize(runner.model.statusText) : alertTitle).font(.headline)
                    Spacer()
                    if runner.isRunning {
                        ProgressView().controlSize(.small)
                    }
                }
                ProgressView(value: runner.model.overallFraction) {
                    Text(overallLabel)
                }
                currentProgressView
                if !runner.model.currentDetail.isEmpty {
                    Text(humanize(runner.model.currentDetail))
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                } else if !runner.isRunning && runner.model.outcome == nil {
                    Text(settings.mode == .append
                         ? "Choose the source folder and the target drive(s) above and press Start Append. It previews first and shows how many missing files each drive gets; nothing is changed until you confirm, and nothing on a target is ever overwritten or deleted."
                         : "Choose the drives above and press Start Mirror. It previews first and shows each drive's plan (files, size, deletions); nothing is changed until you confirm.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
                if !runner.model.targets.isEmpty {
                    Divider()
                    ForEach(runner.model.targets, id: \.label) { target in
                        targetRow(target)
                    }
                }
                if runner.model.outcome != nil {
                    Divider()
                    outcomeSummary
                }
            }
            .padding(6)
        }
    }

    @ViewBuilder
    private var currentProgressView: some View {
        if let fraction = runner.model.currentFraction {
            ProgressView(value: fraction) {
                Text(currentLabel)
            } currentValueLabel: {
                Text("\(Int((fraction * 100).rounded()))%")
            }
        } else if runner.isRunning {
            ProgressView {
                Text(currentLabel)
            }
            .progressViewStyle(.linear)
        }
    }

    private var overallLabel: String {
        let total = runner.model.targets.count
        if total == 0 { return "All targets" }
        return "All targets (\(runner.model.finishedTargetCount) of \(total) finished)"
    }

    private var currentLabel: String {
        if let label = runner.model.currentLabel {
            return "Current target: \(humanize(label))"
        }
        return "Current step"
    }

    private var statusIcon: some View {
        let symbol = statusSymbol
        return Image(systemName: symbol.0)
            .foregroundColor(symbol.1)
            .font(.title2)
    }

    private var statusSymbol: (String, Color) {
        switch runner.model.outcome {
        case .success?: return ("checkmark.circle.fill", Color.green)
        case .successWithWarnings?: return ("exclamationmark.triangle.fill", Color.orange)
        case .failure?: return ("xmark.octagon.fill", Color.red)
        case .stopped?: return ("stop.circle.fill", Color.gray)
        case nil:
            if runner.isRunning {
                return ("arrow.triangle.2.circlepath.circle.fill", Color.blue)
            }
            return ("circle", Color.secondary)
        }
    }

    private func outcomeSymbol(_ outcome: TargetOutcome) -> (String, Color) {
        switch outcome {
        case .pending: return ("circle", Color.secondary)
        case .running: return ("arrow.triangle.2.circlepath.circle.fill", Color.blue)
        case .ok: return ("checkmark.circle.fill", Color.green)
        case .partial: return ("exclamationmark.triangle.fill", Color.orange)
        case .failed: return ("xmark.octagon.fill", Color.red)
        case .notMounted: return ("minus.circle", Color.secondary)
        }
    }

    private func outcomeText(_ outcome: TargetOutcome) -> String {
        switch outcome {
        case .pending: return "waiting"
        case .running: return "in progress"
        case .ok: return isAppendRun ? "missing files added" : "mirrored"
        case .partial: return isAppendRun ? "added, with skipped files" : "mirrored, with skipped files"
        case .failed: return "failed"
        case .notMounted: return "not mounted, skipped"
        }
    }

    private func targetTitle(_ target: TargetState) -> String {
        let name = runner.configuration?.volumeName(forLabel: target.label) ?? target.label
        if target.path.isEmpty { return name }
        return "\(name) — \(target.path)"
    }

    private func targetRow(_ target: TargetState) -> some View {
        let symbol = outcomeSymbol(target.outcome)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol.0).foregroundColor(symbol.1)
            VStack(alignment: .leading, spacing: 2) {
                Text(targetTitle(target))
                if let files = target.planFiles, let size = target.planSize {
                    Text(isAppendRun ? "Plan: \(files) missing file(s), \(size) to copy"
                                     : "Plan: \(files) file(s), \(size) to copy, \(target.planDeletions ?? 0) deletion(s)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !target.detail.isEmpty {
                    Text(humanize(target.detail))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                if let verification = target.verification {
                    Text(verification)
                        .font(.caption)
                        .foregroundColor(target.verificationMatched == true ? Color.secondary : Color.orange)
                }
            }
            Spacer()
            Text(outcomeText(target.outcome))
                .font(.callout)
                .foregroundColor(symbol.1)
        }
    }

    private var outcomeSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if runner.model.warnings.isEmpty && runner.model.errors.isEmpty {
                Text("No warnings or errors were reported.")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
            if !runner.model.warnings.isEmpty {
                Text("\(runner.model.warnings.count) warning(s), for example: \(humanize(runner.model.warnings[0]))")
                    .font(.callout)
                    .foregroundColor(.orange)
                    .lineLimit(2)
            }
            if !runner.model.errors.isEmpty {
                Text("\(runner.model.errors.count) error(s), last: \(humanize(runner.model.errors[runner.model.errors.count - 1]))")
                    .font(.callout)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }
            if !runner.isRunning, !runner.model.unreadablePaths.isEmpty, let config = runner.configuration {
                Divider()
                UnreadableFilesView(paths: runner.model.unreadablePaths,
                                    sourceRoot: config.sourceRoot,
                                    renamer: ghostRenamer)
            }
            if let record = runner.model.versionRecord {
                Text(record)
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Log

    private var logSection: some View {
        GroupBox("Log") {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(runner.logLines) { line in
                            Text(line.text)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(logColor(line.kind))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(4)
                }
                .frame(minHeight: 160)
                .onChange(of: runner.logLines.count) { _ in
                    if let last = runner.logLines.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func logColor(_ kind: MirrorRunner.LogLine.Kind) -> Color {
        switch kind {
        case .plain: return .primary
        case .info: return .secondary
        case .warning: return .orange
        case .error: return .red
        case .success: return .green
        case .progress: return .blue
        case .itemized: return .primary
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            Text("Drive Mirror \(AppInfo.versionString(info: Bundle.main.infoDictionary))")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Button("Show Log Folder") { revealLogFolder() }
            Button("Open Log") { openLog() }
                .disabled(runner.logFilePath == nil)
            if runner.isRunning {
                Button("Stop", role: .destructive) { runner.stop() }
            } else {
                Button(settings.dryRun ? "Preview (Dry Run)" : (settings.mode == .append ? "Start Append" : "Start Mirror")) { start() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canStart)
            }
        }
    }

    // MARK: - Alert

    private var alertTitle: String {
        let job = isAppendRun ? "Append" : "Mirror"
        switch runner.model.outcome {
        case .success?: return "\(job) completed"
        case .successWithWarnings?: return "\(job) completed with warnings"
        case .failure?: return "\(job) failed"
        case .stopped?: return "\(job) stopped"
        case nil: return "\(job) finished"
        }
    }

    private var alertMessage: String {
        var text = humanize(runner.model.currentDetail)
        if let path = runner.logFilePath {
            text += "\n\nLog: \(path)"
        }
        return text
    }

    // MARK: - Actions

    private func start() {
        settings.persist()
        ghostRenamer.reset()
        if configuration.dryRun {
            runner.start(configuration)
        } else {
            runner.startWithPlan(configuration)
        }
    }

    private func chooseAppendFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder whose files and subfolders are added to the target folder(s) where they are missing."
        if !settings.appendFrom.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: settings.appendFrom)
        }
        if panel.runModal() == .OK, let url = panel.url {
            settings.appendFrom = url.path
        }
    }

    private func refreshVolumes() {
        volumeStore.refresh()
    }

    private func revealLogFolder() {
        let path = MirrorRunner.logDirectory
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func openLog() {
        guard let path = runner.logFilePath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}
