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
    var model: String {
        get { let m = UserDefaults.standard.string(forKey: "model." + rawValue) ?? ""; return m.isEmpty ? defaultModel : m }
        nonmutating set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "model." + rawValue) }
    }
}

struct Turn { let fromUser: Bool; let text: String }

struct AIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum AIClient {
    static let defaultInstructions = "You are answering through a small round smartwatch, and your answer is read aloud. Reply in the language of the question, in one to three short sentences. No markdown, no lists, no emoji."

    static func ask(_ provider: Provider, _ turns: [Turn]) async throws -> String {
        let key = provider.key, model = provider.model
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
        var request = URLRequest(url: url, timeoutInterval: Settings.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let detail = (json["error"] as? [String: Any])?["message"] as? String ?? ""
            throw AIError(message: "\(provider.name) \(code): \(detail.prefix(140))")
        }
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
