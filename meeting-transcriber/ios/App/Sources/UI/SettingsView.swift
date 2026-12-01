import SwiftUI
@preconcurrency import Translation
import MTCoreKit

/// Settings (spec section 4.1): the model and the measured table, translation languages, defaults, storage, about,
/// licences.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var removing: CatalogueModel?

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Section("Model") {
                if let speed = app.speed {
                    ForEach(speed.results, id: \.model) { r in
                        LabeledContent(app.catalogue.model(r.model)?.label ?? r.model,
                                       value: r.error == nil ? SpeedCheck.describe(r) : "failed")
                    }
                } else {
                    Text("Not measured yet.").foregroundStyle(.secondary)
                }
                NavigationLink("Speed check and choice") { SpeedCheckView() }
            }
            if let speed = app.speed, app.remeasure.isEmpty { ChoiceSection(speed: speed) }
            Section("Translation") {
                NavigationLink("Translation languages") { TranslationLanguagesView() }
                NavigationLink {
                    LanguagePicker(title: "Translate to", languages: app.resources.languages.languages,
                                   selection: $settings.translateTo, byName: true)
                } label: {
                    LabeledContent("Translate new meetings to", value: languageList(settings.translateTo,
                                                                                  table: app.resources.languages,
                                                                                  byName: true, empty: "None"))
                }
            }
            Section("New recordings") {
                NavigationLink {
                    LanguagePicker(title: "Languages spoken", languages: app.resources.languages.languages,
                                   selection: $settings.spoken)
                } label: {
                    LabeledContent("Languages spoken", value: languageList(settings.spoken, table: app.resources.languages,
                                                                         empty: "Any"))
                }
                Stepper(value: $settings.limitHours, in: 1...8) {
                    LabeledContent("Recording limit", value: "\(settings.limitHours) h")
                }
                Toggle("Download models on Wi-Fi only", isOn: $settings.wifiOnly)
            }
            Section("Storage") {
                ForEach(app.catalogue.models, id: \.id) { model in
                    let bytes = app.resources.models.bytesOnDisk(model)
                    if bytes > 0 {
                        HStack {
                            LabeledContent(model.label, value: megabytes(bytes))
                            Button(role: .destructive) { removing = model } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                        }
                    }
                }
                ForEach(app.meetings) { meeting in
                    LabeledContent(meeting.title, value: megabytes(Self.size(of: meeting.folder)))
                }
            }
            Section("About") {
                LabeledContent("Version", value: DeviceInfo.appVersion)
                LabeledContent("Engine", value: EngineCompute.name)
                LabeledContent("Models", value: "\(app.catalogue.repo) at \(app.catalogue.revision.prefix(12))")
                LabeledContent("iPhone", value: DeviceInfo.identifier)
                LabeledContent("iOS", value: DeviceInfo.osVersion)
                if let mic = app.meetings.compactMap({ $0.phone?.mic }).first {
                    LabeledContent("Microphone (last recording)", value: mic.source)
                    LabeledContent("Voice processing", value: mic.voiceProcessing ? "on" : "off")
                    LabeledContent("Input", value: mic.route ?? "unknown")
                }
            }
            Section("Licences") {
                Text("WhisperKit (argmax-oss-swift): MIT licence, Argmax, Inc.")
                Text("Whisper models (OpenAI) and their Core ML versions (argmaxinc/whisperkit-coreml): see the licence "
                     + "on each model's Hugging Face page.")
                Text("Translation: Apple's Translation framework, on this iPhone.")
            }
        }
        .navigationTitle("Settings")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .confirmationDialog("Delete this model?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { model in
            Button("Delete \(model.label)", role: .destructive) {
                Task {
                    await app.engines.unload()
                    try? app.resources.models.remove(model)
                    removing = nil
                }
            }
        } message: { model in
            Text(model.id == app.afterModel ? "It is the model new meetings are transcribed with; it is downloaded again by the speed check."
                 : "It can be downloaded again by the speed check.")
        }
    }

    static func size(of folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.fileSizeKey]
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items {
            total += Int64((try? url.resourceValues(forKeys: Set(keys)))?.fileSize ?? 0)
        }
        return total
    }
}

/// Downloads translation pairs: from a language into one this iPhone translates to, with the system's consent
/// (.translationTask, prepareTranslation()).
struct TranslationLanguagesView: View {
    @Environment(AppModel.self) private var app
    @State private var supported: [String: Locale.Language] = [:]
    @State private var source = "en"
    @State private var target = "de"
    @State private var status = ""
    @State private var configuration: TranslationSession.Configuration?

    private var languages: [Language] { app.resources.languages.languages.filter { supported[$0.code] != nil } }

    var body: some View {
        Form {
            Section {
                Picker("From", selection: $source) { ForEach(languages, id: \.code) { Text($0.name).tag($0.code) } }
                Picker("To", selection: $target) { ForEach(languages, id: \.code) { Text($0.name).tag($0.code) } }
                Button("Download") { download() }.disabled(source == target || supported[source] == nil || supported[target] == nil)
                if !status.isEmpty { Text(status).font(.callout) }
            } footer: {
                Text("A meeting's lines are translated from the language of each line. Download every pair your "
                     + "meetings need; iOS asks before it downloads. Lines in a language this iPhone does not "
                     + "translate keep their text, and the file says how many.")
            }
        }
        .navigationTitle("Translation languages")
        .task {
            supported = await Translator.supported()
            await check()
        }
        .onChange(of: source) { _, _ in Task { await check() } }
        .onChange(of: target) { _, _ in Task { await check() } }
        .translationTask(configuration) { session in
            do {
                try await session.prepareTranslation()
                status = "Downloaded."
            } catch {
                status = "Not downloaded: \(error.localizedDescription)"
            }
            await check()
        }
    }

    private func check() async {
        guard let s = supported[source], let t = supported[target] else { return }
        switch await Translator.status(from: s, to: t) {
        case .installed: status = "Downloaded."
        case .supported: status = "Not downloaded yet."
        case .unsupported: status = "This iPhone does not translate this pair."
        @unknown default: status = ""
        }
    }

    private func download() {
        guard let s = supported[source], let t = supported[target] else { return }
        if configuration?.source == s && configuration?.target == t {
            configuration?.invalidate()
        } else {
            configuration = TranslationSession.Configuration(source: s, target: t)
        }
    }
}
