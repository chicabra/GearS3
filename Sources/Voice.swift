import AVFoundation
import NaturalLanguage
import Speech

/// Turns the watch's microphone audio into text.
final class Dictation {
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var committed = "", current = "", finished = true
    private var changed = Date()
    private var update: ((String, Bool) -> Void)?
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Wire.sampleRate), channels: 1, interleaved: true)!

    func start(locale: Locale, _ update: @escaping (String, Bool) -> Void) -> Bool {
        cancel()
        guard SFSpeechRecognizer.authorizationStatus() == .authorized, let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else { return false }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        self.request = request
        self.update = update
        committed = ""; current = ""; finished = false
        task = recognizer.recognitionTask(with: request) { [weak self, weak request] result, error in
            DispatchQueue.main.async {
                guard let self, let request, self.request === request, !self.finished else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if !text.isEmpty { if text != self.current { self.changed = Date() }; self.current = text }
                    if result.isFinal { self.finish(); return }
                    self.update?(self.text, false)
                    // On-device recognition restarts its text after a pause; keep what came before.
                    if result.speechRecognitionMetadata != nil { self.committed = self.text; self.current = "" }
                }
                if error != nil { self.finish() }
            }
        }
        return true
    }

    private var text: String {
        if committed.isEmpty || current.hasPrefix(committed) { return current }
        return current.isEmpty ? committed : committed + " " + current
    }

    func append(_ samples: [Int16]) {
        guard let request, !finished, !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        request.append(buffer)
    }

    func end() {
        guard let request, !finished else { return }
        request.endAudio()
        changed = Date()
        settle(request)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak request] in
            guard let self, let request, self.request === request else { return }
            self.finish()
        }
    }

    /// On-device recognition often never says it is done: take the text once it has stopped changing.
    private func settle(_ request: SFSpeechAudioBufferRecognitionRequest) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak request] in
            guard let self, let request, self.request === request, !self.finished else { return }
            if !self.text.isEmpty, Date().timeIntervalSince(self.changed) > 1.8 { self.finish() } else { self.settle(request) }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        update?(text, true)
        task?.cancel(); task = nil; request = nil
    }

    func cancel() { finished = true; task?.cancel(); task = nil; request = nil; update = nil }
}

/// Turns the answer into 16 kHz speech for the watch speaker.
final class Speaker {
    private var synth: AVSpeechSynthesizer?

    func speak(_ text: String, _ out: @escaping ([Int16]) -> Void, done: @escaping () -> Void) {
        stop()
        let synth = AVSpeechSynthesizer()
        self.synth = synth
        let utterance = AVSpeechUtterance(string: text)
        let guess = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
        let preferred = Locale.preferredLanguages.first ?? "fr-FR"
        utterance.voice = Speaker.bestVoice(guess.map { preferred.hasPrefix($0) ? preferred : $0 } ?? preferred)
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Wire.sampleRate), channels: 1, interleaved: true)!
        var converter: AVAudioConverter?
        var ended = false
        synth.write(utterance) { [weak self] buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            var samples: [Int16] = []
            if pcm.frameLength > 0 {
                if converter == nil || converter!.inputFormat != pcm.format { converter = AVAudioConverter(from: pcm.format, to: target) }
                let capacity = AVAudioFrameCount(Double(pcm.frameLength) * target.sampleRate / pcm.format.sampleRate) + 64
                if let converter, let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) {
                    var fed = false
                    converter.convert(to: converted, error: nil) { _, status in
                        if fed { status.pointee = .noDataNow; return nil }
                        fed = true
                        status.pointee = .haveData
                        return pcm
                    }
                    if converted.frameLength > 0 { samples = Array(UnsafeBufferPointer(start: converted.int16ChannelData![0], count: Int(converted.frameLength))) }
                }
            }
            let last = pcm.frameLength == 0
            DispatchQueue.main.async {
                guard let self, self.synth === synth, !ended else { return }
                if last { ended = true; done() } else if !samples.isEmpty { out(samples) }
            }
        }
    }

    /// The most natural voice installed on the iPhone for this language: Premium, then Enhanced, then the built-in one.
    static func bestVoice(_ language: String) -> AVSpeechSynthesisVoice? {
        let standard = AVSpeechSynthesisVoice(language: language)
        let wanted = standard?.language ?? language
        let better = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.quality.rawValue > AVSpeechSynthesisVoiceQuality.default.rawValue && $0.language.prefix(2) == wanted.prefix(2) && !$0.voiceTraits.contains(.isNoveltyVoice) }
            .max { ($0.quality.rawValue, $0.language == wanted ? 1 : 0) < ($1.quality.rawValue, $1.language == wanted ? 1 : 0) }
        return better ?? standard
    }

    func stop() { synth?.stopSpeaking(at: .immediate); synth = nil }
}
