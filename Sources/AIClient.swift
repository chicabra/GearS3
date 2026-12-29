import Foundation
import UIKit

enum Provider: String, CaseIterable, Identifiable {
    case gemini, claude, chatgpt
    var id: String { rawValue }
    var name: String { ["gemini": "Gemini", "claude": "Claude", "chatgpt": "ChatGPT"][rawValue]! }
    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-4-live"
        case .claude: return "claude-haiku-5-5"
        case .chatgpt: return "chat-latest"
        }
    }
    var keyPage: URL {
        switch self {
        case .gemini: return URL(string: "https://aistudio.google.com/apikey")!
        case .claude: return URL(string: "https://platform.claude.com/settings/keys")!
        case .chatgpt: return URL(string: "https://platform.openai.com/api-keys")!
        }
    }
    var key: String {
        get { Keychain.read(rawValue) }
        nonmutating set { Keychain.write(rawValue, newValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    /// Claude offers an "Ask" action that returns its answer. The Gemini and ChatGPT apps do not.
    var supportsApp: Bool { self == .claude }
    /// ChatGPT runs on the signed-in account's plan, never on a key.
    var usesAccount: Bool { self == .chatgpt }
    var usesApp: Bool {
        get { supportsApp && (UserDefaults.standard.object(forKey: "viaApp." + rawValue) as? Bool ?? key.isEmpty) }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: "viaApp." + rawValue) }
    }
    var appVerified: Bool {
        get { UserDefaults.standard.bool(forKey: "appVerified." + rawValue) }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: "appVerified." + rawValue) }
    }
    var shortcutName: String { "Gear " + name }
    /// Tried in order when the chosen model is overloaded.
    var fallbackModels: [String] {
        if let list = UserDefaults.standard.stringArray(forKey: "fallback." + rawValue) { return list }
        switch self {
        case .gemini: return ["gemini-3.6-flash", "gemini-3.5-flash-lite", "gemini-3.8-flash"]
        case .claude: return ["claude-sonnet-5-6"]
        case .chatgpt: return []
        }
    }
    var usesDefaultModel: Bool { model == defaultModel }
    var model: String {
        get { let m = UserDefaults.standard.string(forKey: "model." + rawValue) ?? ""; return m.isEmpty ? defaultModel : m }
        nonmutating set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "model." + rawValue) }
    }
}

struct Turn { let fromUser: Bool; let text: String }

struct Answer { let text: String; let model: String }

struct AIError: LocalizedError {
    let message: String
    var code = 0
    var errorDescription: String? { message }
    /// Overloaded, rate limited, timed out or server trouble: worth another try, or another model.
    var isTemporary: Bool { code == 408 || code == 429 || code >= 500 }
}

enum AIClient {
    static let defaultInstructions = "You are the user's personal assistant, spoken to from a smartwatch through their phone. Answer as well and as completely as you would in a normal chat, starting with the answer itself; take the room the question needs, without padding. Use Google Search or web search whenever the answer depends on anything current or that may have changed: weather, news, opening hours, prices, sport, people, products. Never guess such facts, and say so if you could not check. Reply in the language of the question. Plain sentences only: no markdown, no lists, no emoji, no web addresses."
    /// The default of earlier versions, which kept every answer to three sentences.
    static let oldInstructions = "You are answering through a small round smartwatch, and your answer is read aloud. Reply in the language of the question, in one to three short sentences. No markdown, no lists, no emoji."

    private enum Event { case answer(Answer), failed(Error, Int), tick }

    /// Asks the chosen model. It can be slow, or stall while a locked iPhone wakes its network, so another try starts after
    /// a few seconds with the next model, or at once after a failure. The first answer wins, so a slow or used-up model
    /// never holds up the watch.
    static func ask(_ provider: Provider, _ turns: [Turn], note: @escaping @Sendable (String) -> Void = { _ in }, live: LiveClient.Listener? = nil) async throws -> Answer {
        if provider.usesAccount { return try await ChatGPTAccount.shared.ask(turns) }
        if provider.usesApp { return try await AppRelay.shared.ask(provider, turns) }
        if provider == .gemini, provider.model.contains("-live") {
            // The live models search Google for free; the plain ones below only step in if none of them answers.
            let start = Date()
            var names = [provider.model]
            for other in ["gemini-4-live", "gemini-3.8-live", "gemini-3.1-flash-live-preview"] where !names.contains(other) { names.append(other) }
            for (index, name) in names.enumerated() where Date().timeIntervalSince(start) < 20 {
                for flat in index == 0 ? [false, true] : [false] {
                    do {
                        let text = try await LiveClient.ask(name, turns, flat: flat, live ?? LiveClient.Listener())
                        note(String(format: "%@%@ %.1fs ok", name, flat ? " flat" : "", Date().timeIntervalSince(start)))
                        return Answer(text: text, model: name)
                    } catch {
                        if Task.isCancelled { throw error }
                        note(String(format: "%@%@ %.1fs ", name, flat ? " flat" : "", Date().timeIntervalSince(start)) + error.localizedDescription)
                        if !error.localizedDescription.contains("Unknown name") { break } // only then is the other layout worth trying
                    }
                }
            }
        }
        let models = Array((([provider.model] + provider.fallbackModels.filter { $0 != provider.model }).filter { !$0.contains("-live") }).prefix(5))
        let ready = await MainActor.run { Warm.shared.take(provider) }
        let start = Date()
        let result: Result<Answer, Error> = await withTaskGroup(of: Event.self) { group in
            func attempt(_ index: Int, after delay: Double = 0) {
                let model = models[index]
                let session = index == 0 ? ready : nil
                group.addTask {
                    if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                    let began = Date().timeIntervalSince(start)
                    func report(_ what: String) { note(String(format: "try %d %@%@ %.1f-%.1fs ", index + 1, model, session == nil ? "" : " warm", began, Date().timeIntervalSince(start)) + what) }
                    do {
                        let text = try await askOnce(provider, model, turns, session)
                        report("ok")
                        return .answer(Answer(text: text, model: model))
                    } catch {
                        if !Task.isCancelled { report(String(error.localizedDescription.prefix(90))) }
                        return .failed(error, index)
                    }
                }
            }
            func timer() { group.addTask { try? await Task.sleep(nanoseconds: UInt64(Settings.tune("secondTry", 2.5) * 1_000_000_000)); return .tick } }
            var next = 1, running = 1
            var firstError: Error?
            attempt(0)
            timer()
            while let event = await group.next() {
                switch event {
                case .answer(let answer):
                    group.cancelAll()
                    return .success(answer)
                case .tick:
                    if next < models.count { attempt(next); next += 1; running += 1; timer() }
                case .failed(let error, let index):
                    running -= 1
                    if firstError == nil { firstError = error }
                    // A wrong model name or key must be reported, not hidden behind another model.
                    if index == 0, let known = error as? AIError, !known.isTemporary { group.cancelAll(); return .failure(error) }
                    if next < models.count { attempt(next, after: 0.4); next += 1; running += 1 }
                    else if running == 0 { group.cancelAll(); return .failure(firstError ?? error) }
                }
            }
            return .failure(firstError ?? AIError(message: provider.name + ": ?"))
        }
        return try result.get()
    }

    /// Opens a connection as soon as an assistant is chosen on the watch, so the network is awake before the question comes.
    @MainActor final class Warm {
        static let shared = Warm()
        private var session: URLSession?
        private var provider: Provider?
        private var date = Date.distantPast
        private var busy = false

        func up(_ provider: Provider, note: @escaping (String) -> Void) {
            guard provider == .gemini, !provider.key.isEmpty, !busy, session == nil || Date().timeIntervalSince(date) > 25 else { return }
            busy = true
            let fresh = AIClient.freshSession(), start = Date()
            let time = UIApplication.shared.beginBackgroundTask()
            Task { @MainActor in
                var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!, timeoutInterval: 10)
                request.setValue(provider.key, forHTTPHeaderField: "x-goog-api-key")
                var works = false
                for _ in 0..<2 where !works { works = (try? await fresh.data(for: request)) != nil }
                note(String(format: "warm-up %@ %.1fs", works ? "ok" : "failed", Date().timeIntervalSince(start)))
                if works { self.session?.finishTasksAndInvalidate(); self.session = fresh; self.provider = provider; self.date = Date() } else { fresh.invalidateAndCancel() }
                self.busy = false
                UIApplication.shared.endBackgroundTask(time)
            }
        }

        /// Hands over the open connection if it is recent enough to still be alive.
        func take(_ wanted: Provider) -> URLSession? {
            defer { session = nil }
            if provider == wanted, Date().timeIntervalSince(date) < 45 { return session }
            session?.invalidateAndCancel()
            return nil
        }
    }

    /// The text models this key can use, straight from the provider, so no name has to be typed.
    static func models(_ provider: Provider) async throws -> [String] {
        if provider.usesAccount { try await ChatGPTAccount.shared.loadModels(); return await ChatGPTAccount.shared.models.map(\.id) }
        let url: String, headers: [String: String]
        switch provider {
        case .gemini: url = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200"; headers = ["x-goog-api-key": provider.key]
        case .claude: url = "https://api.anthropic.com/v1/models?limit=100"; headers = ["x-api-key": provider.key, "anthropic-version": "2023-06-01"]
        case .chatgpt: url = "https://api.openai.com/v1/models"; headers = ["Authorization": "Bearer " + provider.key]
        }
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let json = try await send(request, provider)
        var names: [String]
        if provider == .gemini {
            names = (json["models"] as? [[String: Any]] ?? [])
                .filter { ($0["supportedGenerationMethods"] as? [String] ?? []).contains { $0 == "generateContent" || $0 == "bidiGenerateContent" } }
                .compactMap { ($0["name"] as? String)?.replacingOccurrences(of: "models/", with: "") }
                .filter { $0.hasPrefix("gemini") }
        } else {
            names = (json["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            if provider == .chatgpt { names = names.filter { $0.hasPrefix("gpt") || $0.hasPrefix("chat") } }
        }
        let notText = ["image", "tts", "audio", "embedding", "translate", "native", "realtime", "transcribe", "robotics", "computer", "search", "banana", "instruct"]
        names = names.filter { name in !notText.contains { name.contains($0) } }
        return Array(Set(names)).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }

    /// A new connection every time. iOS freezes the app between questions, and a connection kept from before is dead
    /// by then: the question would wait on it until the time limit.
    static func freshSession() -> URLSession { URLSession(configuration: .ephemeral) }

    private static func send(_ request: URLRequest, _ provider: Provider, _ open: URLSession? = nil) async throws -> [String: Any] {
        let data: Data, response: URLResponse
        let session = open ?? freshSession()
        defer { session.finishTasksAndInvalidate() }
        do { (data, response) = try await session.data(for: request) }
        catch let error as URLError where error.code == .timedOut { throw AIError(message: provider.name + ": " + L("pas de réponse", "no answer"), code: 408) }
        catch let error as URLError where [.networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet].contains(error.code) {
            throw AIError(message: L("iPhone sans Internet", "iPhone has no internet"), code: 408)
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let detail = (json["error"] as? [String: Any])?["message"] as? String ?? ""
            let plain: String
            switch code {
            case 401, 403: plain = L("clé refusée", "key refused")
            case 404: plain = L("ce modèle n’existe pas, choisis-en un dans la liste", "no such model, pick one from the list")
            case 429: plain = L("quota atteint, réessaie plus tard", "quota reached, try again later")
            case 500...: plain = L("surchargé, réessaie dans un instant", "overloaded, try again in a moment")
            default: plain = String(detail.prefix(140))
            }
            throw AIError(message: "\(provider.name) \(code): \(plain)", code: code)
        }
        return json
    }

    private static func askOnce(_ provider: Provider, _ model: String, _ turns: [Turn], _ session: URLSession?) async throws -> String {
        let key = provider.key
        var url: URL, headers: [String: String], body: [String: Any]
        switch provider {
        case .claude:
            url = URL(string: "https://api.anthropic.com/v1/messages")!
            headers = ["x-api-key": key, "anthropic-version": "2023-06-01"]
            body = ["model": model, "max_tokens": Settings.maxTokens, "system": Settings.prompt,
                    "messages": turns.map { ["role": $0.fromUser ? "user" : "assistant", "content": $0.text] }]
        case .chatgpt:
            url = URL(string: "https://api.openai.com/v1/chat/completions")!
            headers = ["Authorization": "Bearer " + key]
            body = ["model": model, "messages": [["role": "system", "content": Settings.prompt]]
                    + turns.map { ["role": $0.fromUser ? "user" : "assistant", "content": $0.text] }]
        case .gemini:
            guard let u = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else { throw AIError(message: "Bad model name") }
            url = u
            headers = ["x-goog-api-key": key]
            body = ["systemInstruction": ["parts": [["text": Settings.prompt + " You have no internet access right now: if the question needs current facts, say that you cannot check them at the moment."]]],
                    "contents": turns.map { ["role": $0.fromUser ? "user" : "model", "parts": [["text": $0.text]]] as [String: Any] }]
        }
        var request = URLRequest(url: url, timeoutInterval: min(Settings.timeout, 20))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let json = try await send(request, provider, session)
        let answer: String
        switch provider {
        case .claude:
            answer = (json["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
        case .chatgpt:
            let message = (json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
            answer = message?["content"] as? String ?? ""
        case .gemini:
            let content = (json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any]
            answer = (content?["parts"] as? [[String: Any]] ?? []).filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
        }
        let clean = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw AIError(message: "\(provider.name): " + L("réponse vide", "empty answer")) }
        return clean
    }
}

/// French or English, following the iPhone.
func L(_ fr: String, _ en: String) -> String { (Locale.preferredLanguages.first ?? "fr").hasPrefix("fr") ? fr : en }
