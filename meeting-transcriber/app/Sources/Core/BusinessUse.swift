import Foundation

/// Business use: NLLB-200 (Meta, CC-BY-NC 4.0, a non-commercial licence) is never downloaded, loaded or run. mt.py has the
/// same switch (MT_BUSINESS=1 in its environment, or --business) and refuses an offline translation by NLLB-200 itself
/// (exit 2); the app passes the switch to every mt.py process it starts (Runner.run) and never starts a job that mt.py
/// would refuse: in business use the offline model is Hy-MT3 or TranslateGemma (OfflineTranslator.forJob), or, on a Mac
/// where neither can run, there is no offline translation at all (JobSettings.offlineBlocked).
enum BusinessUse {
    /// The environment variable mt.py reads. The app sets it to "1".
    static let key = "MT_BUSINESS"

    /// The window's tick, or MT_BUSINESS inherited from the shell or launchctl, read as mt.py reads it (_business_env):
    /// unset, empty or "0" is personal use, any other value business use (a mistyped "true" must not let NLLB-200 run).
    /// mt.py would honour an inherited switch anyway, so the window honours it too, and it is never dropped.
    static func isOn(ticked: Bool, environment: [String: String]) -> Bool {
        guard let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) else { return ticked }
        return ticked || !(value.isEmpty || value == "0")
    }

    /// Under the "Business use" tick.
    static let explanation = "Business use never uses NLLB-200, whose licence (CC-BY-NC 4.0) is non-commercial: translation then uses Hy-MT3 or TranslateGemma on Apple silicon, or Claude."

    /// Under the tick when it is on because of the environment (it cannot be unticked in the window then).
    static let setByEnvironment = "On because Meeting Transcriber was started with MT_BUSINESS in its environment (only 0, empty or unset is personal use)."

    /// The one notice shown when offline translation is ticked in business use on a Mac where only NLLB-200 could translate
    /// offline: an Intel Mac (`appleSilicon` false), or Apple silicon without the setup's Apple-GPU step (mlx-lm), or before
    /// the first setup (`engineReady` false). `recording`: a meeting is recorded (it starts anyway and is transcribed without
    /// a translation); files, whether audio or transcripts, are not started (validationProblems), as mt.py refuses them.
    static func noOfflineTranslator(appleSilicon: Bool, recording: Bool, engineReady: Bool = true) -> String {
        let why = !appleSilicon ? "Hy-MT3 and TranslateGemma need Apple silicon"
            : engineReady ? "Hy-MT3 and TranslateGemma are not installed (the setup's Apple-GPU step did not succeed)"
            : "the speech engine is not set up yet (Hy-MT3 and TranslateGemma come with its Apple-GPU step)"
        let what = recording ? "The meeting is transcribed without a translation; to translate it,"
                             : "Files are not started while a language to translate to is chosen; to translate them,"
        let how = !appleSilicon ? " untick “Translate offline” and Claude translates (API key needed)."
            : engineReady ? " run Set Up Speech Engine Again… from the Meeting Transcriber menu, or untick “Translate offline” and Claude translates (API key needed)."
            : " set up the speech engine, or untick “Translate offline” and Claude translates (API key needed)."
        return "Business use: NLLB-200 is not used (its licence, CC-BY-NC 4.0, is non-commercial), and \(why), so nothing translates offline on this Mac. " + what + how
    }

    /// Under the Start button, and on a stored meeting's Continue or Translate, when files would be translated offline and
    /// nothing may do it (JobSettings.offlineBlocked): mt.py refuses such a job (exit 2), so the window does not start it.
    static let translateBlocked = "In business use nothing translates offline on this Mac (NLLB-200 is not used): untick “Translate offline” to translate with Claude, or choose no language to translate to."

    /// Under the Start button when the offline model cannot produce chosen languages, which NLLB-200 would take in personal
    /// use (JobSettings.unsupportedTargets; mt.py refuses such a job, exit 2). The other model is named when it can do them all.
    /// A name the offline menu does not have (`offMenu`) is named apart: the window cannot tell whether the model has it.
    static func unsupportedTargets(_ lacking: [String], model: OfflineTranslator) -> String {
        let (known, offMenu) = split(lacking)
        var why: [String] = []
        if !known.isEmpty { why.append("\(model.name) cannot translate into \(BusinessUse.list(known)), and NLLB-200 is not used in business use") }
        if !offMenu.isEmpty { why.append(offMenuText(offMenu)) }
        let other: OfflineTranslator = model == .hy ? .gemma : .hy
        let instead = offMenu.isEmpty && other.lacking(known).isEmpty ? " or \(other.name) as the offline model" : ""
        return why.joined(separator: "; ") + ": choose other languages\(instead), or untick “Translate offline” to translate with Claude."
    }

    /// Why chosen names off the offline menu are not passed in business use: "yo is not in …", "yo and Latin are not in …".
    /// No word on NLLB-200: some of them (Latin) it never had.
    static func offMenuText(_ names: [String]) -> String {
        return names.count == 1
            ? "\(list(names)) is not in the offline language menu, which business use keeps to (a name typed before 1.10.6, or one only Claude translates)"
            : "\(list(names)) are not in the offline language menu, which business use keeps to (names typed before 1.10.6, or ones only Claude translates)"
    }

    /// `names` split into those of the offline menu (Languages.targetAll) and the others, each in their order.
    static func split(_ names: [String]) -> (menu: [String], offMenu: [String]) {
        let menu = Set(Languages.targetAll)
        return (names.filter { menu.contains($0) }, names.filter { !menu.contains($0) })
    }

    /// "Yoruba", "Yoruba and Zulu", "Bosnian, Yoruba and Zulu".
    static func list(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
}

extension OfflineTranslator {
    /// The offline models the menu offers: all three, or in business use Hy-MT3 and TranslateGemma only.
    static func menu(business: Bool) -> [OfflineTranslator] {
        return business ? allCases.filter { $0 != .nllb } : allCases
    }

    var name: String {
        switch self {
        case .hy: return "Hy-MT3"
        case .gemma: return "TranslateGemma"
        case .nllb: return "NLLB-200"
        }
    }

    /// The languages of the target menu (Languages.targetAll) Hy-MT3 cannot produce: those mt.py's hy_code has no code for
    /// (92 of the 101 it does; tests/test_mt.py counts them).
    static let hyLacks: Set<String> = ["Bosnian", "Faroese", "Hausa", "Lingala", "Maori", "Occitan", "Shona", "Yoruba", "Zulu"]

    /// The languages of the target menu TranslateGemma produces: those mt.py's gemma_code has a code for (its 51 evaluated
    /// languages, Portuguese and Chinese also as the regional ones).
    static let gemmaTargets: Set<String> = [
        "Arabic", "Bengali", "Brazilian Portuguese", "Bulgarian", "Catalan", "Chinese", "Croatian", "Czech", "Danish", "Dutch",
        "English", "Estonian", "European Portuguese", "Finnish", "French", "German", "Greek", "Gujarati", "Hebrew", "Hindi",
        "Hungarian", "Icelandic", "Indonesian", "Italian", "Japanese", "Kannada", "Korean", "Latvian", "Lithuanian", "Malayalam",
        "Marathi", "Norwegian", "Persian", "Polish", "Portuguese", "Punjabi", "Romanian", "Russian", "Serbian", "Slovak",
        "Slovenian", "Spanish", "Swahili", "Swedish", "Tagalog", "Tamil", "Telugu", "Thai", "Traditional Chinese", "Turkish",
        "Ukrainian", "Urdu", "Vietnamese", "Zulu"]

    /// Of `targets`, the menu's languages this model cannot produce, in their order. A name the menu does not have (typed
    /// before 1.10.6) is not judged here: in personal use it is left to mt.py, which knows more spellings, and in business
    /// use JobSettings.unsupportedTargets counts it as unsupported. NLLB-200: none (it has every one of the menu's).
    func lacking(_ targets: [String]) -> [String] {
        let menu = Set(Languages.targetAll)
        switch self {
        case .hy: return targets.filter { menu.contains($0) && OfflineTranslator.hyLacks.contains($0) }
        case .gemma: return targets.filter { menu.contains($0) && !OfflineTranslator.gemmaTargets.contains($0) }
        case .nllb: return []
        }
    }

    /// The offline model a job is given. Personal use, as before: the chosen one on Apple silicon, NLLB-200 on an Intel Mac
    /// (mt.py hands to NLLB, with a note, what Hy-MT3 or TranslateGemma cannot do). Business use never gives NLLB-200: a
    /// chosen NLLB becomes Hy-MT3 (the default on Apple silicon); nil when neither Hy-MT3 nor TranslateGemma can run here,
    /// on an Intel Mac or without `gpuTranslators` (mlx-lm, which the setup's optional Apple-GPU step installs; mt.py's
    /// mlx_lm_available looks for the same package): offline translation is then not run.
    static func forJob(chosen: OfflineTranslator, appleSilicon: Bool, gpuTranslators: Bool, business: Bool) -> OfflineTranslator? {
        guard business else { return appleSilicon ? chosen : .nllb }
        guard appleSilicon && gpuTranslators else { return nil }
        return chosen == .nllb ? .hy : chosen
    }
}

extension Engine {
    /// Whether the packages Hy-MT3 and TranslateGemma need are in the engine's environment: mlx-lm, which the setup's
    /// optional Apple-GPU step installs (requirements-mlx.txt). mt.py's mlx_lm_available finds it the same way, by its
    /// package folder (importlib.util.find_spec("mlx_lm"), without importing it): venv/lib/python3.x/site-packages/mlx_lm.
    func gpuTranslatorsInstalled(contents: (String) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0) },
                                 fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        let lib = venv.appendingPathComponent("lib", isDirectory: true)
        guard let names = contents(lib.path) else { return false }
        return names.filter { $0.hasPrefix("python") }.contains { version in
            fileExists(lib.appendingPathComponent(version).appendingPathComponent("site-packages/mlx_lm").path)
        }
    }
}
