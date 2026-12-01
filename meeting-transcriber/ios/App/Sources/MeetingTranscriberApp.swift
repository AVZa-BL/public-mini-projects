import SwiftUI
import UIKit
import MTCoreKit

/// Meeting Transcriber for the iPhone: records a meeting in the room, transcribes it on the phone with a language tag
/// on every line (mt.py's format), translates it offline, and shares files mt.py and the Mac app read.
@main
struct MeetingTranscriberApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: AppModel?
    @State private var failure: String?

    init() {
        let paths = AppPaths.standard()
        do {
            let model = AppModel(paths: paths, resources: try Resources.load(paths: paths))
            _model = State(initialValue: model)
            AppDelegate.model = model
        } catch {
            _failure = State(initialValue: error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup {
            if let model {
                RootView()
                    .environment(model)
                    .task { model.launched() }
            } else {
                ContentUnavailableView("The app cannot start", systemImage: "exclamationmark.triangle",
                                       description: Text(failure ?? ""))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            model?.scenePhase(active: phase == .active, background: phase == .background)
        }
    }
}

/// Wakes the model downloads' background session when iOS launches the app for it.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var model: AppModel?

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String) async {
        await AppDelegate.model?.downloader.handleEvents(identifier: identifier)
    }
}
