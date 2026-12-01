import SwiftUI
import MTCoreKit

/// Home (spec section 4.1): the meetings, newest first, a banner while a job runs, and the button for a new recording.
struct MeetingsView: View {
    @Environment(AppModel.self) private var app
    @State private var deleting: MeetingSummary?
    @State private var recordShown = false
    @State private var settingsShown = false
    @State private var speedShown = false

    var body: some View {
        NavigationStack {
            List {
                if let session = app.recording {
                    Section {
                        Button { recordShown = true } label: {
                            Label("Recording \(session.title): \(durationText(session.elapsed))", systemImage: "record.circle")
                                .foregroundStyle(.red)
                        }
                    }
                }
                if let job = app.job {
                    Section { JobBanner(job: job) }
                }
                if let offer = app.stepDownOffer {
                    Section {
                        Text(offer.text)
                        Button("Use it") { app.acceptStepDown() }
                        Button("Keep the current model") { app.stepDownOffer = nil }
                    }
                }
                if app.needsSpeedCheck {
                    Section {
                        Button("Run the speed check") { speedShown = true }
                    } footer: {
                        Text("It chooses the model this iPhone transcribes with.")
                    }
                }
                Section {
                    if app.meetings.isEmpty {
                        Text("No meetings yet. Tap Record to start one.").foregroundStyle(.secondary)
                    }
                    ForEach(app.meetings) { meeting in
                        NavigationLink(value: meeting.id) { MeetingRow(meeting: meeting) }
                            .swipeActions(edge: .trailing) {
                                if !app.isBusy(meeting) {   // not while it records, is transcribed or is queued
                                    Button(role: .destructive) { deleting = meeting } label: { Label("Delete", systemImage: "trash") }
                                }
                            }
                    }
                }
            }
            .navigationTitle("Meetings")
            .navigationDestination(for: String.self) { id in MeetingView(id: id) }
            .refreshable { app.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { settingsShown = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { recordShown = true } label: { Label("Record", systemImage: "record.circle") }
                }
            }
            .sheet(isPresented: $recordShown) { RecordView().environment(app) }
            .sheet(isPresented: $settingsShown) { NavigationStack { SettingsView() }.environment(app) }
            .sheet(isPresented: $speedShown) { NavigationStack { SpeedCheckView { speedShown = false } }.environment(app) }
            .confirmationDialog("Delete this meeting?", isPresented: Binding(get: { deleting != nil },
                                                                             set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { meeting in
                Button("Delete \(meeting.title)", role: .destructive) { app.delete(meeting) }
            } message: { meeting in
                Text("\(meeting.title), \(meeting.date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? meeting.id): "
                     + "its recording, transcript and exported files are deleted from this iPhone.")
            }
        }
    }
}

struct MeetingRow: View {
    @Environment(AppModel.self) private var app
    let meeting: MeetingSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(meeting.title).font(.headline)
                Spacer()
                Text(stateText).font(.caption).foregroundStyle(meeting.state == .failed ? Color.red : Color.secondary)
            }
            HStack(spacing: 8) {
                if let date = meeting.date { Text(date.formatted(date: .abbreviated, time: .shortened)) }
                Text(durationText(meeting.lengthS))
                if !meeting.languages.isEmpty { Text(meeting.languages.prefix(4).joined(separator: " ")) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var stateText: String {
        if let job = app.job, job.folder == meeting.folder { return "Transcribing \(Int((job.fraction * 100).rounded())) %" }
        switch meeting.state {
        case .recording: return app.recording?.folder == meeting.folder ? "Recording" : "Unfinished"
        case .unfinished: return "Unfinished"
        case .transcribing: return app.queue.contains(meeting.folder) ? "Waiting" : "Transcribing"
        case .done: return "Done"
        case .failed: return "Failed"
        }
    }
}

struct JobBanner: View {
    let job: JobStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(job.stage): \(job.title)").font(.subheadline)
            ProgressView(value: job.fraction)
            if let eta = job.etaS { Text("About \(durationText(eta)) left").font(.caption).foregroundStyle(.secondary) }
        }
    }
}
