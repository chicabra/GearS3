import Foundation

/// Live-editable settings, so models, the system prompt, voice and timeouts can change
/// over the dev server (or in the app) without rebuilding. Backed by UserDefaults.
enum Settings {
    private static let d = UserDefaults.standard

    static var instructions: String {
        get { let s = d.string(forKey: "instructions") ?? ""; return s.isEmpty || s == AIClient.oldInstructions ? AIClient.defaultInstructions : s }
        set { d.set(newValue, forKey: "instructions") }
    }
    /// The instructions plus what an assistant cannot know by itself: today's date, the time and the place.
    static var prompt: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        let place = Place.name.isEmpty ? "" : " The user is in or near " + Place.name + "; use it when a question depends on the place and names none."
        return instructions + "\n\nIt is now " + f.string(from: Date()) + " (" + TimeZone.current.identifier + ")." + place
    }
    static var voiceName: String { d.string(forKey: "voiceName") ?? "Kore" }
    static var timeout: Double {
        get { let t = d.double(forKey: "timeout"); return t > 0 ? t : 45 }
        set { d.set(newValue, forKey: "timeout") }
    }
    static var language: String {
        get { d.string(forKey: "language") ?? "" }
        set { d.set(newValue, forKey: "language") }
    }
    static var readAloud: Bool {
        get { d.object(forKey: "readAloud") as? Bool ?? true }
        set { d.set(newValue, forKey: "readAloud") }
    }
    /// Fine tuning set from the computer through remote.json, so it needs no new version of the app.
    static func tune(_ name: String, _ standard: Double) -> Double { d.object(forKey: "tune." + name) as? Double ?? standard }

    static var maxTokens: Int {
        get { let m = d.integer(forKey: "maxTokens"); return m > 0 ? m : 1024 }
        set { d.set(newValue, forKey: "maxTokens") }
    }

    /// Everything the dev server reports (no raw API keys).
    static func snapshot() -> [String: Any] {
        var providers: [[String: Any]] = []
        for p in Provider.allCases {
            providers.append(["id": p.rawValue, "name": p.name, "model": p.model, "defaultModel": p.defaultModel, "hasKey": !p.key.isEmpty, "keyTail": p.key.isEmpty ? "" : String(p.key.suffix(4))])
        }
        return ["instructions": instructions, "timeout": timeout, "maxTokens": maxTokens, "language": language.isEmpty ? "iPhone" : language, "providers": providers, "devToken": DevServer.shared.token]
    }

    /// Apply a flat dict of changes from the dev server.
    /// Keys: instructions, timeout, maxTokens, language, model.<provider>, key.<provider>
    static func apply(_ q: [String: Any]) {
        if let s = q["instructions"] as? String { instructions = s }
        if let t = q["timeout"] as? String, let v = Double(t) { timeout = v }
        if let m = q["maxTokens"] as? String, let v = Int(m) { maxTokens = v }
        if let r = q["readAloud"] as? String { readAloud = r == "true" || r == "1" }
        if let l = q["language"] as? String { language = (l == "iPhone" || l == "auto") ? "" : l }
        for p in Provider.allCases {
            if let m = q["model." + p.rawValue] as? String { p.model = m }
            if let k = q["key." + p.rawValue] as? String, !k.isEmpty { p.key = k }
        }
    }
}
