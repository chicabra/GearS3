import AuthenticationServices
import CryptoKit
import Foundation
import Network
import UIKit

/// OpenAI's official "Sign in with ChatGPT" for open-source and personal apps: questions run on the ChatGPT plan
/// of the person who signed in, with no API key. The password is typed on OpenAI's own page and never seen here.
/// https://developers.openai.com/siwc/token-sharing-open-source/sign-in
@MainActor
final class ChatGPTAccount: NSObject, ObservableObject {
    static let shared = ChatGPTAccount()

    struct Session: Codable { var clientID = "", email = "", subject = "", idToken = "", access = "", refresh = "", expires = Date.distantPast }
    struct Model: Identifiable, Hashable { let id: String; let name: String }

    @Published private(set) var session: Session
    @Published private(set) var models: [Model] = []
    var connected: Bool { !session.refresh.isEmpty }

    private static let resource = "https://api.openai.com/v1"
    private static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    private static let planScope = "chatgpt.tokens.use.direct"
    private var web: ASWebAuthenticationSession?
    private var renewing: Task<String, Error>?

    private override init() {
        session = (try? JSONDecoder().decode(Session.self, from: Data(Keychain.read("chatgpt.session").utf8))) ?? Session()
        super.init()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(session) else { return }
        Keychain.write("chatgpt.session", String(decoding: data, as: UTF8.self))
    }

    // MARK: Signing in

    func signIn() async throws {
        let state = Self.random(), nonce = Self.random(), verifier = Self.random()
        let door = try await LoopbackDoor.open()
        defer { door.close() }
        let redirect = "http://127.0.0.1:\(door.port)/auth/callback"
        let known = session.clientID
        var query = ["client_id": known.isEmpty ? "dynamic_agent_client" : known, "ext_agent_host_id": Self.hostID, "response_type": "code", "redirect_uri": redirect,
                     "scope": "openid profile email offline_access resource.invoke " + Self.planScope, "resource": Self.resource, "state": state, "nonce": nonce,
                     "code_challenge_method": "S256", "code_challenge": Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))]
        if known.isEmpty { query["agent_name_hint"] = "Gear Bridge" }
        if !session.idToken.isEmpty { query["id_token_hint"] = session.idToken }
        let page = URL(string: "https://auth.openai.com/api/accounts/authorize?" + Self.form(query))!

        let back: URL = try await withCheckedThrowingContinuation { continuation in
            let web = ASWebAuthenticationSession(url: page, callbackURLScheme: "gearbridge") { url, error in
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: AIError(message: (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin ? L("Connexion annulée", "Sign-in cancelled") : error?.localizedDescription ?? "?")) }
            }
            web.presentationContextProvider = self
            self.web = web
            if !web.start() { continuation.resume(throwing: AIError(message: L("Impossible d’ouvrir la page de connexion", "Cannot open the sign-in page"))) }
        }
        web = nil
        let items = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value ?? "" }
        guard value("state") == state else { throw AIError(message: L("Réponse de connexion inattendue, réessaie", "Unexpected sign-in reply, try again")) }
        guard value("error").isEmpty, !value("code").isEmpty else { throw AIError(message: value("error") == "access_denied" ? L("Autorisation refusée", "Permission declined") : "OpenAI: " + value("error") + " " + value("error_description")) }
        let issued = value("client_id")
        guard known.isEmpty ? !issued.isEmpty : (issued.isEmpty || issued == known) else { throw AIError(message: L("Inscription incomplète chez OpenAI, réessaie", "OpenAI registration incomplete, try again")) }
        let client = known.isEmpty ? issued : known
        session.clientID = client; save() // so that a retry reuses this registration

        let json = try await token(["grant_type": "authorization_code", "client_id": client, "code": value("code"), "code_verifier": verifier, "redirect_uri": redirect, "resource": Self.resource])
        guard let idToken = json["id_token"] as? String, let access = json["access_token"] as? String, let refresh = json["refresh_token"] as? String else { throw AIError(message: L("Réponse d’OpenAI incomplète", "Incomplete reply from OpenAI")) }
        // The token comes straight from OpenAI over TLS; check that it was made for this app and this very sign-in.
        let claims = Self.claims(idToken)
        let audience = claims["aud"] as? [String] ?? [claims["aud"] as? String ?? ""]
        guard (claims["iss"] as? String ?? "").hasPrefix("https://auth.openai.com"), audience.contains(client), claims["nonce"] as? String == nonce,
              (claims["exp"] as? Double ?? 0) > Date().timeIntervalSince1970 - 60 else { throw AIError(message: L("Identité ChatGPT non vérifiée, réessaie", "ChatGPT identity not verified, try again")) }
        let scopes = (json["scope"] as? String ?? value("scope")).split(separator: " ").map(String.init)
        guard scopes.contains(Self.planScope) else { throw AIError(message: L("Coche « Utiliser ton forfait ChatGPT » sur la page d’OpenAI, puis réessaie", "Tick “Use your ChatGPT plan” on OpenAI’s page, then try again")) }
        session = Session(clientID: client, email: claims["email"] as? String ?? "", subject: claims["sub"] as? String ?? "", idToken: idToken, access: access, refresh: refresh,
                          expires: Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600))
        save()
        try? await loadModels()
    }

    func signOut() {
        let old = session
        session = Session(clientID: old.clientID); models = []; save()
        Task.detached {
            guard let config = URL(string: "https://auth.openai.com/.well-known/openid-configuration"), let (data, _) = try? await URLSession.shared.data(from: config),
                  let end = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["revocation_endpoint"] as? String, let url = URL(string: end), url.scheme == "https" else { return }
            var request = URLRequest(url: url); request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.form(["token": old.refresh, "token_type_hint": "refresh_token", "client_id": old.clientID]).utf8)
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    // MARK: Tokens

    /// Refresh tokens are single use, so only one renewal may run at a time.
    private func accessToken(renew: Bool = false) async throws -> String {
        guard connected else { throw AIError(message: L("Connecte ChatGPT dans Gear Bridge", "Connect ChatGPT in Gear Bridge")) }
        if !renew, session.expires > Date().addingTimeInterval(300) { return session.access }
        if let renewing { return try await renewing.value }
        let task = Task<String, Error> { @MainActor in
            defer { renewing = nil }
            do {
                let json = try await token(["grant_type": "refresh_token", "client_id": session.clientID, "refresh_token": session.refresh, "resource": Self.resource])
                guard let access = json["access_token"] as? String else { throw AIError(message: L("Réponse d’OpenAI incomplète", "Incomplete reply from OpenAI")) }
                session.access = access
                session.refresh = json["refresh_token"] as? String ?? session.refresh
                session.idToken = json["id_token"] as? String ?? session.idToken
                session.expires = Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600)
                save()
                return access
            } catch let error as AIError where error.code == 400 || error.code == 401 {
                session.access = ""; session.refresh = ""; save()
                throw AIError(message: L("Reconnecte ChatGPT dans Gear Bridge", "Sign in to ChatGPT again in Gear Bridge"))
            }
        }
        renewing = task
        return try await task.value
    }

    private func token(_ fields: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: Self.tokenURL, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form(fields).utf8)
        let session = AIClient.freshSession()
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw AIError(message: "OpenAI \(code): " + (json["error_description"] as? String ?? Self.errorCode(json)), code: code) }
        return json
    }

    // MARK: Questions

    func loadModels() async throws {
        var request = URLRequest(url: URL(string: Self.resource + "/models")!, timeoutInterval: 20)
        request.setValue("Bearer " + (try await accessToken()), forHTTPHeaderField: "Authorization")
        let session = AIClient.freshSession()
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Self.explain(code, json) }
        models = (json["models"] as? [[String: Any]] ?? []).filter { $0["visibility"] as? String == "list" }
            .compactMap { m in (m["slug"] as? String).map { Model(id: $0, name: m["display_name"] as? String ?? $0) } }
    }

    func ask(_ turns: [Turn]) async throws -> Answer {
        if models.isEmpty { try await loadModels() }
        let wanted = UserDefaults.standard.string(forKey: "model.chatgpt") ?? ""
        guard let model = models.first(where: { $0.id == wanted }) ?? models.first else { throw AIError(message: L("Aucun modèle disponible sur ce compte ChatGPT", "No model available on this ChatGPT account")) }
        var useWeb = UserDefaults.standard.string(forKey: "noWeb.chatgpt") != model.id
        var renew = false
        for attempt in 0..<3 {
            do { return Answer(text: try await stream(model.id, turns, web: useWeb, renew: renew), model: model.name) }
            catch let error as AIError where error.code == 400 && useWeb {
                renew = false
                useWeb = false // this model or account has no web search
                UserDefaults.standard.set(model.id, forKey: "noWeb.chatgpt")
            }
            catch let error as AIError where error.code == 401 && !renew { renew = true }
            catch let error as AIError where error.code >= 500 && attempt == 0 { renew = false; try await Task.sleep(nanoseconds: 1_200_000_000) }
        }
        throw AIError(message: L("ChatGPT ne répond pas, réessaie", "ChatGPT is not answering, try again"))
    }

    private func stream(_ model: String, _ turns: [Turn], web: Bool, renew: Bool) async throws -> String {
        var request = URLRequest(url: URL(string: Self.resource + "/responses")!, timeoutInterval: Settings.timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + (try await accessToken(renew: renew)), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": model, "store": false, "stream": true, "instructions": Settings.instructions,
                                   "input": turns.map { ["role": $0.fromUser ? "user" : "assistant", "content": $0.text] }]
        if web { body["tools"] = [["type": "web_search"]] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let session = AIClient.freshSession()
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        var text = ""
        guard code == 200 else {
            for try await line in bytes.lines { text += line }
            throw Self.explain(code, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:])
        }
        for try await line in bytes.lines {
            guard line.hasPrefix("data:"), let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
            switch event["type"] as? String ?? "" {
            case "response.output_text.delta": text += event["delta"] as? String ?? ""
            case "response.completed":
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { throw AIError(message: "ChatGPT: " + L("réponse vide", "empty answer")) }
                return clean
            case "response.failed", "response.incomplete": throw Self.explain(0, event["response"] as? [String: Any] ?? [:])
            case "error": throw Self.explain(0, event)
            default: break
            }
        }
        throw AIError(message: "ChatGPT: " + L("réponse interrompue", "answer cut off"), code: 503)
    }

    private static func errorCode(_ json: [String: Any]) -> String {
        if let e = json["error"] as? [String: Any] { return e["code"] as? String ?? e["type"] as? String ?? "" }
        return json["code"] as? String ?? json["error"] as? String ?? ""
    }

    private static func explain(_ status: Int, _ json: [String: Any]) -> AIError {
        let detail = (json["error"] as? [String: Any])?["message"] as? String ?? json["message"] as? String ?? ""
        switch errorCode(json) {
        case "subscription_sharing_usage_limit_exceeded": return AIError(message: L("Limite de ton forfait ChatGPT atteinte, réessaie plus tard", "ChatGPT plan limit reached, try later"), code: 429)
        case "subscription_sharing_user_not_eligible": return AIError(message: L("OpenAI n’autorise pas ce forfait ici", "OpenAI does not allow this plan here"), code: 403)
        case "subscription_sharing_usage_unavailable": return AIError(message: L("ChatGPT est occupé, réessaie", "ChatGPT is busy, try again"), code: 503)
        case let code: return AIError(message: "ChatGPT \(status): " + String((detail.isEmpty ? code : detail).prefix(140)), code: status)
        }
    }

    // MARK: Small tools

    private static var hostID: String {
        if let id = UserDefaults.standard.string(forKey: "chatgpt.host") { return id }
        let id = "urn:uuid:" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "chatgpt.host"); return id
    }
    private static func random() -> String { base64url(Data((0..<48).map { _ in UInt8.random(in: 0...255) })) } // SystemRandomNumberGenerator is cryptographic
    nonisolated private static func base64url(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    nonisolated private static func form(_ fields: [String: String]) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return fields.map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: safe) ?? "") }.joined(separator: "&")
    }
    private static func claims(_ jwt: String) -> [String: Any] {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return [:] }
        var s = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
    }
}

extension ChatGPTAccount: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor() }
    }
}

/// OpenAI returns the sign-in to an address on this very iPhone (127.0.0.1). This answers that one request and
/// hands the reply to the sign-in sheet, which then closes. It exists only while signing in.
final class LoopbackDoor {
    let port: UInt16
    private let listener: NWListener
    private init(_ listener: NWListener, _ port: UInt16) { self.listener = listener; self.port = port }

    static func open() async throws -> LoopbackDoor {
        for port in [1455, 1457, 1461] as [UInt16] {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            guard let listener = try? NWListener(using: params) else { continue }
            listener.newConnectionHandler = { c in c.start(queue: .main); serve(c, Data()) }
            let ok: Bool = await withCheckedContinuation { continuation in
                var answered = false
                listener.stateUpdateHandler = { state in
                    guard !answered else { return }
                    switch state {
                    case .ready: answered = true; continuation.resume(returning: true)
                    case .failed, .cancelled: answered = true; continuation.resume(returning: false)
                    default: break
                    }
                }
                listener.start(queue: .main)
            }
            if ok { return LoopbackDoor(listener, port) }
            listener.cancel()
        }
        throw AIError(message: L("Connexion impossible, relance Gear Bridge", "Cannot sign in, restart Gear Bridge"))
    }

    func close() { let l = listener; DispatchQueue.main.asyncAfter(deadline: .now() + 1) { l.cancel() } }

    private static func serve(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, done, error in
            let all = buffer + (data ?? Data())
            guard all.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if done || error != nil || all.count > 65536 { c.cancel() } else { serve(c, all) }
                return
            }
            let line = String(decoding: all.prefix { $0 != 13 }, as: UTF8.self).split(separator: " ")
            let path = line.count > 1 ? String(line[1]) : ""
            let reply = path.hasPrefix("/auth/callback?")
                ? "HTTP/1.1 302 Found\r\nLocation: gearbridge://signed-in?" + path.dropFirst("/auth/callback?".count) + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                : "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
        }
    }
}
