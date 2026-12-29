import UIKit

/// Asks the Claude or ChatGPT app itself, with the account already signed in there and no API key.
/// iOS allows this only through Apple's Shortcuts app: Gear Bridge runs a small shortcut that calls the app's
/// own "Ask" action, and Shortcuts sends the answer back here. iOS lets an app start a shortcut only while that
/// app is open on an unlocked screen.
@MainActor
final class AppRelay {
    static let shared = AppRelay()
    private var waiting: (id: String, resume: CheckedContinuation<String, Error>)?

    var isOnScreen: Bool { UIApplication.shared.applicationState == .active }

    func ask(_ provider: Provider, _ turns: [Turn]) async throws -> Answer {
        guard isOnScreen else { throw AIError(message: L("Ouvre Gear Bridge sur l’iPhone déverrouillé", "Open Gear Bridge on the unlocked iPhone")) }
        finish(with: .failure(AIError(message: L("Remplacé par une nouvelle question", "Replaced by a new question"))))
        let id = UUID().uuidString
        guard let url = link(provider, prompt(turns), id) else { throw AIError(message: "URL") }
        let text: String = try await withCheckedThrowingContinuation { continuation in
            waiting = (id, continuation)
            UIApplication.shared.open(url, options: [:]) { opened in
                if !opened { Task { @MainActor in self.fail(id, L("Raccourcis est introuvable", "The Shortcuts app is missing")) } }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000_000)
                self.fail(id, provider.name + ": " + L("pas de réponse", "no answer"))
            }
        }
        provider.appVerified = true
        return Answer(text: text, model: "app " + provider.name)
    }

    /// gearbridge://answer/<id>?result=... or gearbridge://failed/<id>?errorMessage=...
    func handle(_ url: URL) {
        guard url.scheme == "gearbridge", let waiting, url.lastPathComponent == waiting.id else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value ?? "" }
        let result = value("result").trimmingCharacters(in: .whitespacesAndNewlines)
        if url.host == "answer", !result.isEmpty { finish(with: .success(result)) }
        else if url.host == "answer" { fail(waiting.id, L("Le raccourci n’a rien renvoyé. Vérifie sa dernière action.", "The shortcut returned nothing. Check its last action.")) }
        else { fail(waiting.id, L("Raccourci : ", "Shortcut: ") + (value("errorMessage").isEmpty ? L("annulé", "cancelled") : String(value("errorMessage").prefix(140)))) }
    }

    private func fail(_ id: String, _ message: String) {
        guard waiting?.id == id else { return }
        finish(with: .failure(AIError(message: message)))
    }

    private func finish(with result: Result<String, Error>) {
        guard let pending = waiting else { return }
        waiting = nil
        pending.resume.resume(with: result)
    }

    private func link(_ provider: Provider, _ text: String, _ id: String) -> URL? {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        let query = [("name", provider.shortcutName), ("input", "text"), ("text", text), ("x-success", "gearbridge://answer/" + id),
                     ("x-error", "gearbridge://failed/" + id), ("x-cancel", "gearbridge://failed/" + id)]
            .map { $0.0 + "=" + ($0.1.addingPercentEncoding(withAllowedCharacters: safe) ?? "") }.joined(separator: "&")
        return URL(string: "shortcuts://x-callback-url/run-shortcut?" + query)
    }

    /// The action starts a fresh chat each time, so the last exchanges travel with the question.
    private func prompt(_ turns: [Turn]) -> String {
        guard let question = turns.last else { return "" }
        let before = turns.dropLast().suffix(4).map { ($0.fromUser ? "User: " : "You: ") + $0.text }
        return ([Settings.instructions] + (before.isEmpty ? [] : ["Earlier in this conversation:"] + before) + ["Question: " + question.text]).joined(separator: "\n")
    }
}
