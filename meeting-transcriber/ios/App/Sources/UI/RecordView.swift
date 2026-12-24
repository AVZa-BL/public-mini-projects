import SwiftUI
import MTCoreKit

/// Record (spec section 4.1): the meeting's name, the languages spoken, the translations, live, the limit, the Record
/// button; while recording the time, the level, Pause, Stop, Extend and the live transcript.
struct RecordView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var spoken: [String] = []
    @State private var translateTo: [String] = []
    @State private var targets: [Language] = []
    @State private var live = false
    @State private var hours = 4
    @State private var starting = false

    var body: some View {
        NavigationStack {
            Group {
                if let session = app.recording {
                    RecordingPane(session: session)
                } else {
                    form
                }
            }
            .navigationTitle(app.recording == nil ? "New recording" : "Recording")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .onAppear {
            spoken = app.settings.spoken
            translateTo = app.settings.translateTo
            hours = app.settings.limitHours
            live = app.speed?.choice.liveDefault ?? false
        }
        .task { targets = await Translator(table: app.resources.languages).targets() }
    }

    private var nameProblem: String? { MeetingName.problem(MeetingName.clean(name)) }

    /// The model the meeting would use, and whether live can be on.
    private var liveInfo: (allowed: Bool, model: String?, reason: String?) {
        guard let choice = app.speed?.choice else { return (false, nil, "Run the speed check first.") }
        guard let liveModel = choice.liveModel else {
            return (false, nil, "This iPhone is too slow for live transcription with the models measured.")
        }
        if choice.liveDefault { return (true, liveModel, nil) }
        return (true, liveModel, "Live needs \(app.catalogue.model(liveModel)?.label ?? liveModel); the transcript is then the live one.")
    }

    private var form: some View {
        Form {
            Section {
                TextField("Name (optional)", text: $name)
                    .textInputAutocapitalization(.sentences)
                if let problem = nameProblem { Text(problem).font(.caption).foregroundStyle(.red) }
            }
            Section {
                NavigationLink {
                    LanguagePicker(title: "Languages spoken", languages: app.resources.languages.languages, selection: $spoken)
                } label: {
                    LabeledContent("Languages spoken", value: languageList(spoken, table: app.resources.languages,
                                                                         empty: "Any (recognised per chunk)"))
                }
                NavigationLink {
                    LanguagePicker(title: "Translate to", languages: targets, selection: $translateTo, byName: true)
                } label: {
                    LabeledContent("Translate to", value: languageList(translateTo, table: app.resources.languages,
                                                                     byName: true, empty: "None"))
                }
            }
            Section {
                let info = liveInfo
                Toggle("Live transcription", isOn: $live).disabled(!info.allowed)
                if let reason = info.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
                Stepper(value: $hours, in: 1...8) { LabeledContent("Recording limit", value: "\(hours) h") }
            }
            Section {
                Button {
                    start()
                } label: {
                    Label("Record", systemImage: "record.circle.fill").font(.title2.bold()).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(nameProblem != nil || starting || app.afterModel == nil)
                if app.afterModel == nil {
                    Text("Run the speed check first: it chooses the model.").font(.caption)
                }
            } footer: {
                Text("You can lock the screen. Do not close the app from the app switcher.")
            }
        }
    }

    private func start() {
        guard let after = app.afterModel else { return }
        let info = liveInfo
        let useLive = live && info.allowed
        let plan = RecordingSession.Plan(name: name, spoken: spoken, translateTo: translateTo, limitS: Double(hours) * 3600,
                                         model: useLive ? (info.model ?? after) : after, live: useLive)
        starting = true
        Task {
            await app.startRecording(plan)
            starting = false
        }
    }
}

/// The screen while recording.
struct RecordingPane: View {
    @Environment(AppModel.self) private var app
    let session: RecordingSession

    var body: some View {
        VStack(spacing: 14) {
            Text(durationText(session.elapsed)).font(.system(size: 56, weight: .semibold, design: .rounded)).monospacedDigit()
            ProgressView(value: Double(min(1, session.level))).tint(session.level > 0.9 ? .red : .green)
                .accessibilityLabel("Level")
            if let reason = session.interruptedBy {
                Text("Paused: \(reason.rawValue).").foregroundStyle(.orange)
            } else if session.paused {
                Text("Paused").foregroundStyle(.orange)
            }
            if session.needsResume {
                Button(session.interruptedBy == .phoneCall ? "Recording paused by a call. Resume?"
                       : "Recording paused. Resume?") {
                    session.resumeAfterInterruption()
                }
                .buttonStyle(.borderedProminent)
            }
            if let notice = session.limitNotice { Text(notice).font(.callout) }
            HStack(spacing: 12) {
                Button(session.paused ? "Resume" : "Pause") {
                    if session.paused { session.resume() } else { session.pause() }
                }
                .buttonStyle(.bordered)
                .disabled(session.interruptedBy != nil || session.needsResume)
                if session.canExtend {
                    Button("Extend +1 h") { session.extend() }.buttonStyle(.bordered)
                }
                Button("Stop", role: .destructive) { app.stopRecording(byPerson: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.stopping)
            }
            if session.phone.live {
                if let status = session.liveStatus { Text(status).font(.caption).foregroundStyle(.secondary) }
                if let backlog = session.backlogText { Text(backlog).font(.caption).foregroundStyle(.orange) }
                ScrollViewReader { proxy in
                    List(Array(session.liveLines.enumerated()), id: \.offset) { item in
                        Text(Transcript.format(item.element)).font(.callout).foregroundStyle(LineRow.style(item.element))
                            .id(item.offset)
                    }
                    .listStyle(.plain)
                    .onChange(of: session.liveLines.count) { _, count in
                        if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
                    }
                }
            } else {
                Spacer()
            }
            Text("You can lock the screen. Do not close the app from the app switcher.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding()
    }
}
