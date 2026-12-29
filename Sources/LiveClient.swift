import AVFoundation
import Foundation

/// Gemini Live: Google's own conversational Gemini, with Google Search and its natural voice, on the free tier of an
/// AI Studio key. The answer arrives as speech together with its text; the speech is only played if the watch wants it.
@MainActor
enum LiveClient {
    struct Listener {
        var text: (String) -> Void = { _ in }    // everything said so far
        var audio: ([Int16]) -> Void = { _ in }  // the next piece, 16 kHz
    }

    private final class Progress { var last = Date(), finished = false, text = "" }

    static func ask(_ model: String, _ turns: [Turn], flat: Bool = false, _ listener: Listener) async throws -> String {
        guard let question = turns.last else { return "" }
        var parts = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
        parts.queryItems = [URLQueryItem(name: "key", value: Provider.gemini.key)] // Google's documented way to sign in here
        let session = AIClient.freshSession()
        let socket = session.webSocketTask(with: URLRequest(url: parts.url!, timeoutInterval: 20))
        socket.maximumMessageSize = 32 * 1024 * 1024
        socket.resume()
        let now = Progress()
        // Ends a connection that has gone silent, and one that is complete but still open.
        let watchdog = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                let quiet = Date().timeIntervalSince(now.last)
                if now.finished ? quiet > 0.8 : quiet > (now.text.isEmpty ? 14 : 6) { socket.cancel(with: .normalClosure, reason: nil); return }
            }
        }
        defer { watchdog.cancel(); socket.cancel(with: .normalClosure, reason: nil); session.invalidateAndCancel() }

        var instructions = Settings.prompt
        if turns.count > 1 {
            instructions += "\n\nThe conversation so far:\n" + turns.dropLast().map { ($0.fromUser ? "User: " : "You: ") + $0.text }.joined(separator: "\n")
        }
        let speech: [String: Any] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": Settings.voiceName]]]
        var setup: [String: Any] = ["model": "models/" + model, "systemInstruction": ["parts": [["text": instructions]]],
                                    "tools": [["googleSearch": [String: Any]()]], "outputAudioTranscription": [String: Any]()]
        if flat { setup["responseModalities"] = ["AUDIO"]; setup["speechConfig"] = speech }
        else { setup["generationConfig"] = ["responseModalities": ["AUDIO"], "speechConfig": speech] as [String: Any] }

        do {
            try await send(["setup": setup], socket)
            let resampler = Resampler(from: 24_000)
            while true {
                let message = try await socket.receive()
                now.last = Date()
                let data: Data
                switch message {
                case .data(let d): data = d
                case .string(let s): data = Data(s.utf8)
                @unknown default: continue
                }
                guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                if json["setupComplete"] != nil { try await send(["realtimeInput": ["text": question.text]], socket) }
                guard let content = json["serverContent"] as? [String: Any] else { continue }
                if let piece = (content["outputTranscription"] as? [String: Any])?["text"] as? String, !piece.isEmpty {
                    now.text += piece
                    listener.text(now.text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                for part in (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] ?? [] {
                    if let sound = (part["inlineData"] as? [String: Any])?["data"] as? String, let raw = Data(base64Encoded: sound) { listener.audio(resampler.convert(raw)) }
                }
                if content["generationComplete"] as? Bool == true { now.finished = true }
                if content["turnComplete"] as? Bool == true, !now.text.isEmpty { break }
            }
        } catch {
            if Task.isCancelled { throw error }
            let reason = socket.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
            if now.text.isEmpty { throw AIError(message: "Gemini Live \(socket.closeCode.rawValue): " + String((reason.isEmpty ? error.localizedDescription : reason).prefix(160)), code: 503) }
        }
        let clean = now.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw AIError(message: "Gemini Live: " + L("réponse vide", "empty answer"), code: 503) }
        return clean
    }

    private static func send(_ json: [String: Any], _ socket: URLSessionWebSocketTask) async throws {
        try await socket.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)))
    }
}

/// 16-bit mono speech at any rate, piece by piece, to the watch's 16 kHz.
final class Resampler {
    private let input: AVAudioFormat
    private let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Wire.sampleRate), channels: 1, interleaved: true)!
    private let converter: AVAudioConverter?
    private let rate: Double

    init(from rate: Double) {
        self.rate = rate
        input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
        converter = AVAudioConverter(from: input, to: output)
    }

    func convert(_ raw: Data) -> [Int16] {
        let count = raw.count / 2
        guard count > 0, let converter, let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(count)),
              let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(Double(count) * output.sampleRate / rate) + 64) else { return [] }
        source.frameLength = AVAudioFrameCount(count)
        raw.withUnsafeBytes { bytes in _ = memcpy(source.int16ChannelData![0], bytes.baseAddress!, count * 2) }
        var fed = false
        converter.convert(to: result, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return source
        }
        let gain = Float(Settings.tune("voiceGain", 1))
        let samples = Array(UnsafeBufferPointer(start: result.int16ChannelData![0], count: Int(result.frameLength)))
        return gain == 1 ? samples : samples.map { Int16(max(-32767, min(32767, Float($0) * gain))) }
    }
}
