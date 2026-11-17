import SwiftUI
import MTCoreKit

/// One meeting (spec section 4.1): the notes and lines with their tags, a tab per translation, the actions, the share
/// menu, and what the job and the microphone were.
struct MeetingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var lines: [TranscriptLine] = []
    @State private var translations: [String: String] = [:]
    @State private var tab = ""
    @State private var share: SharedFiles?
    @State private var renaming = false
    @State private var newName = ""
    @State private var deleting = false
    @State private var picking = false
    @State private var picked: [String] = []
    @State private var targets: [Language] = []
    @State private var working: String?

    private var meeting: MeetingSummary? { app.meetings.first { $0.id == id } }

    var body: some View {
        if let meeting {
            content(meeting)
        } else {
            ContentUnavailableView("This meeting is no longer here", systemImage: "questionmark.folder")
        }
    }

    private func content(_ meeting: MeetingSummary) -> some View {
        List {
            Section { actions(meeting) }
            if !translations.isEmpty {
                Picker("Text", selection: $tab) {
                    Text("Transcript").tag("")
                    ForEach(translations.keys.sorted(), id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section {
                if tab.isEmpty {
                    if lines.isEmpty {
                        Text(meeting.state == .done ? "The transcript is empty." : "Not transcribed yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { item in LineRow(line: item.element) }
                } else {
                    let text = (translations[tab] ?? "").split(separator: "\n").map(String.init)
                    ForEach(Array(text.enumerated()), id: \.offset) { item in TextLineRow(text: item.element) }
                }
            }
            InfoSection(meeting: meeting)
        }
        .navigationTitle(meeting.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Text files") { shareText(meeting) }.disabled(meeting.state != .done)
                    Button("Audio") { shareAudio(meeting) }
                    Button("Smaller audio copy") { shareSmaller(meeting) }
                    Button("For the Mac app") { shareForMac(meeting) }
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(working != nil || meeting.state == .recording)
            }
        }
        .task(id: meeting.state) { load(meeting) }
        .task { targets = await Translator(table: app.resources.languages).targets() }
        .sheet(item: $share) { files in ShareSheet(items: files.urls) }
        .sheet(isPresented: $picking) {
            NavigationStack {
                LanguagePicker(title: "Translate to", languages: targets, selection: $picked, byName: true)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Translate") {
                                picking = false
                                translate(meeting, picked)
                            }
                            .disabled(picked.isEmpty)
                        }
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { picking = false } }
                    }
            }
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") {
                do { try app.rename(meeting, to: newName) } catch { app.message = error.localizedDescription }
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Letters, digits, spaces, - and _, at most 64 characters.")
        }
        .confirmationDialog("Delete \(meeting.title)?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                app.delete(meeting)
                dismiss()
            }
        } message: {
            Text("Its recording, transcript and exported files are deleted from this iPhone.")
        }
    }

    @ViewBuilder
    private func actions(_ meeting: MeetingSummary) -> some View {
        if let working {
            HStack { ProgressView(); Text(working) }
        }
        if let job = app.job, job.folder == meeting.folder {
            JobBanner(job: job)
        } else if app.queue.contains(meeting.folder) {
            Text("Waiting for the transcription before it").foregroundStyle(.secondary)
        } else {
            switch meeting.state {
            case .unfinished, .failed, .transcribing:
                Button(app.store.checkpoints(in: meeting.folder, model: meeting.phone?.model ?? "").isEmpty
                       ? "Transcribe" : "Continue") {
                    app.transcribe(meeting.folder, byPerson: true)
                }
                .disabled(app.recording?.folder == meeting.folder)
            case .done:
                Button("Translate to…") {
                    picked = []
                    picking = true
                }
                Menu("Transcribe again with…") {
                    ForEach(app.catalogue.models.filter { app.resources.models.isInstalled($0) }, id: \.id) { model in
                        Button(model.label) { again(meeting, model: model.id) }
                    }
                }
            case .recording:
                EmptyView()
            }
        }
        let busy = app.isBusy(meeting)
        Button("Rename") {
            newName = meeting.name
            renaming = true
        }
        .disabled(busy)
        Button("Delete", role: .destructive) { deleting = true }
            .disabled(busy)
    }

    private func load(_ meeting: MeetingSummary) {
        lines = (try? app.store.readTranscript(meeting.folder))?.lines ?? []
        var found: [String: String] = [:]
        if let stem = app.exporter.knownStem(meeting.folder) {
            for url in app.exporter.exported(meeting.folder).text {
                let file = url.lastPathComponent
                guard file != Transcript.transcriptFileName(stem: stem) else { continue }
                let language = String(file.dropFirst(stem.count + 1).dropLast(4))
                found[language.replacingOccurrences(of: "_", with: " ")] = try? String(contentsOf: url, encoding: .utf8)
            }
        }
        translations = found
        if !tab.isEmpty && translations[tab] == nil { tab = "" }
    }

    private func translate(_ meeting: MeetingSummary, _ targets: [String]) {
        working = "Translating"
        Task {
            await app.translate(meeting.folder, to: targets)
            working = nil
            load(meeting)
        }
    }

    private func again(_ meeting: MeetingSummary, model: String) {
        guard var phone = try? app.store.readPhone(meeting.folder) else { return }
        phone.model = model
        phone.state = .unfinished
        try? app.store.writePhone(phone, to: meeting.folder)
        app.transcribe(meeting.folder, byPerson: true)
    }

    // MARK: share

    private func run(_ label: String, _ body: @escaping @Sendable () throws -> [URL]) {
        working = label
        Task {
            do {
                let urls = try await Task.detached(priority: .userInitiated) { try body() }.value
                share = SharedFiles(urls: urls)
            } catch {
                app.message = error.localizedDescription
            }
            working = nil
        }
    }

    private func shareText(_ meeting: MeetingSummary) {
        Task {
            if app.exporter.exported(meeting.folder).text.isEmpty, let doc = try? app.store.readTranscript(meeting.folder) {
                await app.export(meeting.folder, document: doc, targets: meeting.phone?.translateTo ?? [], audio: false)
            }
            let urls = app.exporter.exported(meeting.folder).text
            if urls.isEmpty { app.message = "There is no transcript to share yet." } else { share = SharedFiles(urls: urls) }
        }
    }

    private func shareAudio(_ meeting: MeetingSummary) {
        let audio = meeting.folder.appendingPathComponent(MeetingFiles.audio)
        if let exported = app.exporter.exported(meeting.folder).audio {
            share = SharedFiles(urls: [exported])
            return
        }
        guard let stem = try? app.exporter.stem(meeting.folder) else { return }
        let target = app.paths.share.appendingPathComponent("\(stem).wav")
        run("Preparing the audio") {
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: audio, to: target)
            return [target]
        }
    }

    private func shareSmaller(_ meeting: MeetingSummary) {
        let audio = meeting.folder.appendingPathComponent(MeetingFiles.audio)
        guard let stem = try? app.exporter.stem(meeting.folder) else { return }
        let target = app.paths.share.appendingPathComponent("\(stem).m4a")
        run("Making a smaller copy") {
            try Sharing.smallerCopy(of: audio, to: target)
            return [target]
        }
    }

    private func shareForMac(_ meeting: MeetingSummary) {
        let folder = meeting.folder
        let scratch = app.paths.share
        run("Making the zip for the Mac app") {
            let zip = try Sharing.macZip(of: folder, in: scratch)
            return [zip]
        }
    }
}

struct LineRow: View {
    let line: TranscriptLine

    var body: some View {
        if line.isNote {
            Text(Transcript.format(line)).font(.caption).italic().foregroundStyle(.secondary)
        } else {
            Text(Transcript.format(line)).font(.callout).textSelection(.enabled).foregroundStyle(Self.style(line))
        }
    }

    /// A doubtful line (Doubt.mark: Whisper may have made it up) is greyed; its text carries the mark,
    /// `[doubtful: signs]`, which names why, for VoiceOver too.
    static func style(_ line: TranscriptLine) -> HierarchicalShapeStyle { line.doubtful ? .secondary : .primary }
}

/// One line of a translation file as written, greyed when it has the mark of a doubtful line.
struct TextLineRow: View {
    let text: String

    var body: some View {
        let line = Transcript.parse(text).first
        Text(text).font(.callout).textSelection(.enabled).foregroundStyle(line.map(LineRow.style) ?? .primary)
    }
}

struct InfoSection: View {
    @Environment(AppModel.self) private var app
    let meeting: MeetingSummary

    var body: some View {
        Section("Info") {
            let phone = meeting.phone
            LabeledContent("Model", value: phone?.model.map { app.catalogue.model($0)?.label ?? $0 } ?? "not yet chosen")
            if let job = phone?.jobs.last, let rtf = job.rtf {
                LabeledContent("This job", value: String(format: "%.2f × real time", rtf) + (job.thermalMax.map { ", \($0)" } ?? ""))
            }
            if let mic = phone?.mic {
                LabeledContent("Microphone", value: "\(mic.source), voice processing \(mic.voiceProcessing ? "on" : "off")")
                if let route = mic.route { LabeledContent("Input", value: route) }
            }
            LabeledContent("Languages spoken", value: languageList(phone?.spoken ?? [], table: app.resources.languages))
            if let pauses = phone?.pauses, !pauses.isEmpty {
                LabeledContent("Pauses", value: "\(pauses.count), \(durationText(pauses.reduce(0) { $0 + $1.lengthS }))")
            }
            if phone?.live == true { LabeledContent("Live", value: "on") }
        }
    }
}
