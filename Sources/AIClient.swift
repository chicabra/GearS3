import Foundation

enum Provider: String, CaseIterable, Identifiable {
    case gemini, claude, chatgpt
    var id: String { rawValue }
    var name: String { ["gemini": "Gemini", "claude": "Claude", "chatgpt": "ChatGPT"][rawValue]! }
    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-flash-latest"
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
    static let defaultInstructions = "You are answering through a small round smartwatch, and your answer is read aloud. Reply in the language of the question, in one to three short sentences. No markdown, no lists, no emoji."

    /// Asks the chosen model. If it is busy, waits a moment and tries again, then moves to the next model.
    static func ask(_ provider: Provider, _ turns: [Turn]) async throws -> Answer {
        if provider.usesAccount { return try await ChatGPTAccount.shared.ask(turns) }
        if provider.usesApp { return try await AppRelay.shared.ask(provider, turns) }
        let models = [provider.model] + provider.fallbackModels.filter { $0 != provider.model }
        var firstError: Error?
        for (index, model) in models.enumerated() {
            for attempt in 0..<(index == 0 ? 2 : 1) {
                do { return Answer(text: try await askOnce(provider, model, turns), model: model) }
                catch let error as AIError {
                    // A wrong model name or key must be reported, not hidden behind another model.
                    if index == 0 && !error.isTemporary { throw error }
                    if firstError == nil { firstError = error }
                    if attempt == 0 && index == 0 { try await Task.sleep(nanoseconds: UInt64.random(in: 900_000_000...1_400_000_000)) }
                }
            }
        }
        throw firstError ?? AIError(message: provider.name + ": ?")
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
                .filter { ($0["supportedGenerationMethods"] as? [String] ?? []).contains("generateContent") }
                .compactMap { ($0["name"] as? String)?.replacingOccurrences(of: "models/", with: "") }
                .filter { $0.hasPrefix("gemini") }
        } else {
            names = (json["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            if provider == .chatgpt { names = names.filter { $0.hasPrefix("gpt") || $0.hasPrefix("chat") } }
        }
        let notText = ["image", "tts", "audio", "embedding", "live", "realtime", "transcribe", "robotics", "computer", "search", "banana", "instruct"]
        names = names.filter { name in !notText.contains { name.contains($0) } }
        return Array(Set(names)).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }

    /// A new connection every time. iOS freezes the app between questions, and a connection kept from before is dead
    /// by then: the question would wait on it until the time limit.
    static func freshSession() -> URLSession { URLSession(configuration: .ephemeral) }

    private static func send(_ request: URLRequest, _ provider: Provider) async throws -> [String: Any] {
        let data: Data, response: URLResponse
        let session = freshSession()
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

    private static func askOnce(_ provider: Provider, _ model: String, _ turns: [Turn]) async throws -> String {
        let key = provider.key
        var url: URL, headers: [String: String], body: [String: Any]
        switch provider {
        case .claude:
            url = URL(string: "https://api.anthropic.com/v1/messages")!
            headers = ["x-api-key": key, "anthropic-version": "2023-06-01"]
            body = ["model": model, "max_tokens": Settings.maxTokens, "system": Settings.instructions,
                    "messages": turns.map { ["role": $0.fromUser ? "user" : "assistant", "content": $0.text] }]
        case .chatgpt:
            url = URL(string: "https://api.openai.com/v1/chat/completions")!
            headers = ["Authorization": "Bearer " + key]
            body = ["model": model, "messages": [["role": "system", "content": Settings.instructions]]
                    + turns.map { ["role": $0.fromUser ? "user" : "assistant", "content": $0.text] }]
        case .gemini:
            guard let u = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else { throw AIError(message: "Bad model name") }
            url = u
            headers = ["x-goog-api-key": key]
            body = ["systemInstruction": ["parts": [["text": Settings.instructions]]],
                    "contents": turns.map { ["role": $0.fromUser ? "user" : "model", "parts": [["text": $0.text]]] as [String: Any] }]
        }
        var request = URLRequest(url: url, timeoutInterval: min(Settings.timeout, 15))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let json = try await send(request, provider)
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
