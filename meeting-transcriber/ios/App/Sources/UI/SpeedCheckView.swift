import SwiftUI
import MTCoreKit

/// The speed check screen (spec section 4.1): the ladder with sizes, Wi-Fi only, the test audio, a row per model as it
/// is downloaded and measured, then the choice, which can be changed here.
struct SpeedCheckView: View {
    @Environment(AppModel.self) private var app
    var onDone: (() -> Void)?

    var body: some View {
        Group {
            if let check = app.speedCheck {
                content(check)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Speed check")
        .onAppear {
            if app.speedCheck == nil { app.speedCheck = SpeedCheck(app: app) }
        }
    }

    @ViewBuilder
    private func content(_ model: SpeedCheck) -> some View {
        @Bindable var check = model
        @Bindable var settings = app.settings
        Form {
            if !app.remeasure.isEmpty && app.speed != nil {
                Section {
                    Text("Measure again: " + app.remeasure.map(\.rawValue).joined(separator: ", ") + " changed.")
                }
            }
            Section {
                Toggle("Download on Wi-Fi only", isOn: $settings.wifiOnly)
                Picker("Test audio", selection: $check.useOwnVoice) {
                    Text("The bundled clip (English, German, Russian)").tag(false)
                    Text("My own voice (30 s)").tag(true)
                }
                .disabled(check.running)
            } footer: {
                Text("The clip is synthetic speech: it measures speed only. Measuring takes a few minutes per model; "
                     + "the first load of a model prepares it for this iPhone (1–2 minutes for the large one).")
            }
            Section("Models, largest first") {
                ForEach(check.rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(row.label)
                            Spacer()
                            if app.resources.models.installed.contains(row.id) {
                                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.secondary)
                            }
                        }
                        if !row.status.isEmpty { Text(row.status).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if let problem = check.problem {
                Section { Text(problem).foregroundStyle(.red) }
            }
            if let speed = app.speed, !check.running, app.remeasure.isEmpty {
                ChoiceSection(speed: speed)
            }
            Section {
                if check.running {
                    Button("Cancel", role: .destructive) { check.cancel() }
                } else {
                    Button(app.speed == nil ? "Start" : "Measure again") { check.start() }
                        .disabled(app.recording != nil || app.job != nil)
                    if app.recording != nil || app.job != nil {
                        Text("The speed check waits until the recording and the transcription are done.").font(.caption)
                    }
                    if app.speed != nil, let onDone {
                        Button("Done") { onDone() }.bold()
                    }
                }
            }
        }
        .alert("Live transcription", isPresented: Binding(get: { check.question != nil }, set: { if !$0 { check.reply(false) } })) {
            Button("Measure it") { check.reply(true) }
            Button("No", role: .cancel) { check.reply(false) }
        } message: {
            Text(check.question ?? "")
        }
    }
}

/// What was chosen, and the pickers to change it (Settings > Model shows it too).
struct ChoiceSection: View {
    @Environment(AppModel.self) private var app
    let speed: SpeedFile

    private func label(_ id: String?) -> String {
        guard let id else { return "none" }
        return app.catalogue.model(id)?.label ?? id
    }

    var body: some View {
        let measured = speed.results.filter { $0.error == nil }.map(\.model)
        let liveOK = speed.results.filter(app.resources.contract.passesLive).map(\.model)
        Section {
            Text("Chosen: \(label(speed.choice.afterModel)). Live transcription: "
                 + (speed.choice.liveModel == nil ? "not available" : speed.choice.liveDefault ? "available"
                    : "with \(label(speed.choice.liveModel))"))
            if speed.choice.slow {
                Text("No model kept up with the recording on this iPhone: the smallest is used, and a meeting takes "
                     + "longer to transcribe than it lasted.").font(.caption)
            }
            if speed.choice.hot {
                Text("The iPhone was hot during the check; a cooler one may be faster.").font(.caption)
            }
            Picker("After the meeting", selection: Binding(get: { speed.choice.afterModel ?? "" }, set: { choose(after: $0) })) {
                ForEach(measured, id: \.self) { Text(label($0)).tag($0) }
            }
            Picker("Live", selection: Binding(get: { speed.choice.liveModel ?? "" }, set: { choose(live: $0) })) {
                Text("Off").tag("")
                ForEach(liveOK, id: \.self) { Text(label($0)).tag($0) }
            }
        } header: {
            Text("The choice")
        }
    }

    private func choose(after: String? = nil, live: String? = nil) {
        guard var file = app.speed else { return }
        if let after { file.choice.afterModel = after }
        if let live { file.choice.liveModel = live.isEmpty ? nil : live }
        file.choice.liveDefault = file.choice.liveModel != nil && file.choice.liveModel == file.choice.afterModel
        file.choice.manual = true
        app.saveSpeed(file)
    }
}
