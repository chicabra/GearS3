import Combine
import Foundation
import Network

/// Developer control server on the local network (WiFi), for building/iterating on the app.
/// Everything is gated by a token shown in the app. It exposes logs, live config, and test actions
/// so the app can be inspected and tuned over WiFi without a rebuild. Off unless Developer mode is on.
final class DevServer: ObservableObject {
    static let shared = DevServer()

    @Published private(set) var running = false
    @Published private(set) var ip = "?"
    private var listener: NWListener?
    private var conns: [ObjectIdentifier: NWConnection] = [:]
    let port: UInt16 = 8780

    var token: String {
        if let t = UserDefaults.standard.string(forKey: "devToken"), !t.isEmpty { return t }
        let t = (0..<4).map { _ in String(format: "%04d", Int.random(in: 0...9999)) }.joined().prefix(8).description
        UserDefaults.standard.set(t, forKey: "devToken"); return t
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "devMode")
        on ? start() : stop()
    }
    var enabled: Bool { UserDefaults.standard.object(forKey: "devMode") == nil ? true : UserDefaults.standard.bool(forKey: "devMode") }

    func start() {
        guard listener == nil, enabled else { return }
        ip = DevServer.localIP() ?? "?"
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        guard let l = try? NWListener(using: params, on: p) else { return }
        l.service = NWListener.Service(name: "GearBridge", type: "_gearbridge._tcp")
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self] st in
            DispatchQueue.main.async {
                switch st {
                case .ready: self?.running = true; self?.ip = DevServer.localIP() ?? "?"
                case .failed, .cancelled: self?.running = false
                default: break
                }
            }
        }
        listener = l
        l.start(queue: .main)
        WatchLink.shared.note("Dev server on \(ip):\(port)")
    }

    func stop() {
        listener?.cancel(); listener = nil
        conns.values.forEach { $0.cancel() }; conns.removeAll()
        running = false
    }

    // MARK: connection handling

    private func accept(_ c: NWConnection) {
        let id = ObjectIdentifier(c)
        conns[id] = c
        c.start(queue: .main)
        receive(c, buffer: Data(), id: id)
    }

    private func receive(_ c: NWConnection, buffer: Data, id: ObjectIdentifier) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
                let contentLength = DevServer.header(header, "content-length").flatMap { Int($0) } ?? 0
                let bodyStart = range.upperBound
                let have = buf.count - bodyStart
                if have >= contentLength {
                    let body = Data(buf[bodyStart..<(bodyStart + contentLength)])
                    self.handle(header: header, body: body, c: c, id: id)
                    return
                }
            }
            if done || err != nil { self.close(id) } else { self.receive(c, buffer: buf, id: id) }
        }
    }

    private func close(_ id: ObjectIdentifier) { conns[id]?.cancel(); conns[id] = nil }

    private static func header(_ h: String, _ name: String) -> String? {
        for line in h.split(separator: "\r\n") where line.lowercased().hasPrefix(name + ":") {
            return line.drop(while: { $0 != ":" }).dropFirst().trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private func reply(_ c: NWConnection, id: ObjectIdentifier, _ code: String = "200 OK", json: Any) {
        let body = (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        var res = Data("HTTP/1.1 \(code)\r\nContent-Type: application/json; charset=utf-8\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        res.append(body)
        c.send(content: res, completion: .contentProcessed { _ in self.close(id) })
    }

    private func handle(header: String, body: Data, c: NWConnection, id: ObjectIdentifier) {
        let line = header.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return reply(c, id: id, "400 Bad Request", json: ["error": "bad request"]) }
        let method = String(parts[0])
        let rawPath = String(parts[1])
        var path = rawPath, query: [String: String] = [:]
        if let q = rawPath.firstIndex(of: "?") {
            path = String(rawPath[..<q])
            for pair in rawPath[rawPath.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1]) }
            }
        }
        // merge JSON body into query for POSTs
        if !body.isEmpty, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            for (k, v) in obj { query[k] = "\(v)" }
        }
        // auth
        let given = query["t"] ?? DevServer.header(header, "x-token")
        guard path == "/" || given == token else { return reply(c, id: id, "401 Unauthorized", json: ["error": "token required", "hint": "add ?t=<token from app>"]) }
        route(method: method, path: path, q: query, c: c, id: id)
    }

    // MARK: routes

    private func route(method: String, path: String, q: [String: String], c: NWConnection, id: ObjectIdentifier) {
        let link = WatchLink.shared
        switch path {
        case "/":
            reply(c, id: id, json: ["app": "GearBridge", "needs": "token", "endpoints": ["/health", "/logs", "/state", "/config", "/config (POST)", "/models?provider=", "/test?provider=", "/ask", "/say", "/forget", "/restart-link"]])
        case "/health":
            reply(c, id: id, json: ["ok": true, "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?", "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?", "ip": ip])
        case "/logs":
            reply(c, id: id, json: ["log": link.log])
        case "/state":
            reply(c, id: id, json: link.devState())
        case "/config" where method == "GET":
            reply(c, id: id, json: Settings.snapshot())
        case "/config":
            Settings.apply(q)
            reply(c, id: id, json: ["ok": true, "config": Settings.snapshot()])
        case "/models", "/test":
            guard let p = Provider(rawValue: q["provider"] ?? "") else { return reply(c, id: id, "400 Bad Request", json: ["error": "provider=gemini|claude|chatgpt"]) }
            Task { @MainActor in
                do {
                    if path == "/models" { self.reply(c, id: id, json: ["models": try await AIClient.models(p)]) }
                    else {
                        let a = try await AIClient.ask(p, [Turn(fromUser: true, text: q["text"] ?? "Dis bonjour en une phrase.")])
                        self.reply(c, id: id, json: ["ok": true, "model": a.model, "answer": a.text])
                    }
                } catch { self.reply(c, id: id, json: ["ok": false, "error": error.localizedDescription]) }
            }
        case "/ask":
            guard let text = q["text"], !text.isEmpty else { return reply(c, id: id, "400 Bad Request", json: ["error": "text required"]) }
            link.devAsk(text)
            reply(c, id: id, json: ["ok": true, "asked": text])
        case "/say":
            guard let text = q["text"], !text.isEmpty else { return reply(c, id: id, "400 Bad Request", json: ["error": "text required"]) }
            link.devSay(text)
            reply(c, id: id, json: ["ok": true, "saying": text])
        case "/forget":
            link.forget()
            reply(c, id: id, json: ["ok": true])
        case "/restart-link":
            link.restart()
            reply(c, id: id, json: ["ok": true])
        default:
            reply(c, id: id, "404 Not Found", json: ["error": "no such endpoint"])
        }
    }

    static func localIP() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = ptr.pointee.ifa_addr else { continue }
            let flags = Int32(ptr.pointee.ifa_flags)
            let family = addr.pointee.sa_family
            if (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING), family == UInt8(AF_INET) {
                let name = String(cString: ptr.pointee.ifa_name)
                if name == "en0" || name == "en1" {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                    address = String(cString: host)
                }
            }
        }
        freeifaddrs(ifaddr)
        return address
    }
}
