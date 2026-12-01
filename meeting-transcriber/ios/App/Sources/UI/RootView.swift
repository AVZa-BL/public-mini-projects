import SwiftUI
import UIKit
import MTCoreKit

/// First run until it is done, then the meetings.
struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            if app.settings.firstRunDone {
                MeetingsView()
            } else {
                FirstRunView()
            }
        }
        .alert("Meeting Transcriber", isPresented: Binding(get: { app.message != nil }, set: { if !$0 { app.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(app.message ?? "")
        }
    }
}

/// Shown once (spec section 4.1): what the app does, the microphone permission, then the speed check.
struct FirstRunView: View {
    @Environment(AppModel.self) private var app
    @State private var allowed = Recorder.permission == .granted

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Meeting Transcriber").font(.largeTitle.bold())
                    Label("Records a meeting in the room with this iPhone's microphone.", systemImage: "mic")
                    Label("Transcribes it on the phone, each line tagged with its language.", systemImage: "text.bubble")
                    Label("Audio and transcripts leave the phone only when you share them, or in the iPhone's own "
                          + "iCloud Backup when it is on.", systemImage: "lock")
                    Label("Phone calls cannot be recorded: iOS does not allow it.", systemImage: "phone.down")
                    Button {
                        Task { allowed = await Recorder.requestPermission() }
                    } label: {
                        Label(allowed ? "The microphone is allowed" : "Allow the microphone", systemImage: "mic.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .disabled(allowed)
                    // At most every model of model_catalogue.json with its tokenizer files: 1,347,613,460 bytes.
                    Text("Next, the app measures which speech model this iPhone runs fast enough. It downloads the "
                         + "models it measures (on Wi-Fi), up to about 1.35 GB, and takes a few minutes.")
                        .font(.callout).foregroundStyle(.secondary)
                    NavigationLink {
                        SpeedCheckView { app.settings.firstRunDone = true }
                    } label: {
                        Text("Next: the speed check").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            }
        }
    }
}

/// The system share sheet for files.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Files to share, as a sheet's item.
struct SharedFiles: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// Picks languages from a list (the 100 of languages.json, or the translation targets); none picked means any.
struct LanguagePicker: View {
    let title: String
    let languages: [Language]
    @Binding var selection: [String]
    /// The values kept: language codes, or English names (translation targets).
    var byName = false
    @State private var filter = ""

    var body: some View {
        List {
            Section {
                Button("None (\(byName ? "no translation" : "any language, recognised per chunk"))") { selection = [] }
            }
            Section {
                ForEach(languages.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) },
                        id: \.code) { language in
                    let value = byName ? language.name : language.code
                    Button {
                        if let i = selection.firstIndex(of: value) { selection.remove(at: i) } else { selection.append(value) }
                    } label: {
                        HStack {
                            Text(language.name).foregroundStyle(.primary)
                            Spacer()
                            if selection.contains(value) { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
        }
        .searchable(text: $filter)
        .navigationTitle(title)
    }
}

/// "English, German" for codes or names; "any" when empty.
func languageList(_ values: [String], table: LanguageTable, byName: Bool = false, empty: String = "Any") -> String {
    guard !values.isEmpty else { return empty }
    return values.map { byName ? $0 : (table.name(of: $0) ?? $0) }.joined(separator: ", ")
}
