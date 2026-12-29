import Foundation

/// Settings that change from the computer: edit remote.json in the GitHub repo and the app picks it up the next
/// time it is opened. Never holds keys. Each revision is applied once, so later changes made in the app stay.
@MainActor
final class RemoteConfig: ObservableObject {
    static let shared = RemoteConfig()
    @Published private(set) var newerBuild: Int?
    private var lastCheck = Date.distantPast

    static var build: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }

    func refresh() async {
        guard Date().timeIntervalSince(lastCheck) > 60 else { return }
        lastCheck = Date()
        if let json = await get("https://raw.githubusercontent.com/chicabra/GearS3/main/remote.json") { apply(json) }
        if let json = await get("https://api.github.com/repos/chicabra/GearS3/releases/latest"), let tag = json["tag_name"] as? String,
           let build = Int(tag.replacingOccurrences(of: "build-", with: "")) { newerBuild = build > Self.build ? build : nil }
    }

    private func get(_ address: String) async -> [String: Any]? {
        let request = URLRequest(url: URL(string: address)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        guard let (data, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func apply(_ json: [String: Any]) {
        let store = UserDefaults.standard
        guard let revision = json["revision"] as? Int, revision > store.integer(forKey: "remoteRevision") else { return }
        if let text = json["instructions"] as? String { Settings.instructions = text }
        if let seconds = json["timeout"] as? Double { Settings.timeout = seconds }
        if let tokens = json["maxTokens"] as? Int { Settings.maxTokens = tokens }
        if let voice = json["voice"] as? String { store.set(voice, forKey: "voiceName") }
        for (name, value) in json["tuning"] as? [String: Double] ?? [:] { store.set(value, forKey: "tune." + name) }
        for provider in Provider.allCases {
            if let model = (json["models"] as? [String: String])?[provider.rawValue] { provider.model = model }
            if let list = (json["fallbackModels"] as? [String: [String]])?[provider.rawValue] { store.set(list, forKey: "fallback." + provider.rawValue) }
        }
        store.set(revision, forKey: "remoteRevision")
        WatchLink.shared.note(L("Réglages à distance n° ", "Remote settings #") + String(revision))
    }
}
