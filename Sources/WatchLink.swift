import Combine
import CoreBluetooth
import Speech
import UIKit

/// Keeps a pending Bluetooth connection to the watch. The watch only advertises while its AI app is open,
/// so nothing is exchanged the rest of the time. Everything here runs on the main queue.
final class WatchLink: NSObject, ObservableObject {
    static let shared = WatchLink()

    enum State { case off, denied, searching, found, waiting, connected, ready }
    @Published private(set) var state: State = .off
    @Published private(set) var question = ""
    @Published private(set) var answer = ""
    @Published private(set) var log: [String] = []
    @Published private(set) var isLinked = false
    /// Everything Bluetooth shows while no watch is linked, to tell "the watch is silent" from "the app ignores it".
    @Published private(set) var nearby: [UUID: String] = [:]
    private var wideScan = false

    private var central: CBCentralManager!
    private var peripheral: CBPeripheralManager!
    private var watch: CBPeripheral?
    private var candidate: CBPeripheral?
    private var tx: CBMutableCharacteristic?
    private var subscriber: CBCentral?
    private var writer: UUID?
    private var queue: [Data] = []
    private var provider: Provider?
    private var history: [Provider: [Turn]] = [:]
    private var lastTurn: [Provider: Date] = [:]
    private var pendingQuestion = ""
    private let dictation = Dictation()
    private let speaker = Speaker()
    private var job: Task<Void, Never>?
    private var asking = false
    private var speak = false             // the voice button on the watch
    private var spoken: [Int16] = []      // the current answer as Gemini said it, in case the voice is switched on later
    private var codec = ADPCM()
    private var waiting: [Int16] = []
    private var voiceOpen = false
    private var lastPartial = Date.distantPast
    private var background = UIBackgroundTaskIdentifier.invalid
    private let watchUUID = CBUUID(string: Wire.watchService)

    private var savedID: UUID? {
        get { UserDefaults.standard.string(forKey: "watch").flatMap(UUID.init) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "watch"); isLinked = newValue != nil }
    }

    func start() {
        guard central == nil else { return }
        isLinked = savedID != nil
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionRestoreIdentifierKey: "gb.central"])
        peripheral = CBPeripheralManager(delegate: self, queue: .main, options: [CBPeripheralManagerOptionRestoreIdentifierKey: "gb.peripheral"])
    }

    func note(_ line: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        log.insert(stamp + "  " + line, at: 0)
        if log.count > 80 { log.removeLast() }
    }

    // MARK: Finding the watch

    func linkCandidate() {
        guard let candidate else { return }
        central.stopScan(); wideScan = false; nearby = [:]
        savedID = candidate.identifier
        attach(candidate)
    }

    func forget() {
        if let watch { central.cancelPeripheralConnection(watch) }
        watch = nil; savedID = nil; candidate = nil
        search()
    }

    private func search() {
        guard central.state == .poweredOn else { return }
        if let savedID, let known = central.retrievePeripherals(withIdentifiers: [savedID]).first { attach(known) } else { state = .searching }
        // Until a watch is linked, look at every device: a filtered scan stays silent if the watch announces itself
        // differently from what we expect. Once linked, the filter lets iOS keep searching in the background.
        wideScan = savedID == nil
        nearby = [:]
        if watch?.state == .connected { central.stopScan(); return } // restored by iOS with the link still open
        central.scanForPeripherals(withServices: wideScan ? nil : [watchUUID])
        if wideScan { note(L("Recherche large", "Wide search")); lookAmongConnected() }
    }

    /// iOS hides devices that are already connected to it from scans, so ask for those separately.
    private func lookAmongConnected() {
        guard central.state == .poweredOn, savedID == nil else { return }
        let common = ["1800", "1801", "180A", "180F", "1805", "1812", "180D"].map { CBUUID(string: $0) }
        for p in central.retrieveConnectedPeripherals(withServices: common + [watchUUID]) {
            let name = p.name ?? "?"
            if nearby[p.identifier] == nil { note(L("Déjà connecté à l’iPhone : ", "Already connected to the iPhone: ") + name) }
            nearby[p.identifier] = name + L(", déjà connecté", ", already connected")
            if name.localizedCaseInsensitiveContains("gear") { offer(p, name) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.lookAmongConnected() }
    }

    private func offer(_ p: CBPeripheral, _ how: String) {
        guard candidate?.identifier != p.identifier else { return }
        candidate = p; state = .found
        note(L("Montre trouvée : ", "Watch found: ") + how)
    }

    /// Same 128-bit identifier with its bytes in the opposite order, a common mix-up in Bluetooth stacks.
    private var reversedUUID: CBUUID { CBUUID(data: Data(watchUUID.data.reversed())) }

    private func attach(_ p: CBPeripheral) {
        watch = p
        p.delegate = self
        if p.state == .connected { state = .connected; return }
        state = .waiting
        central.connect(p) // never times out: completes when the AI app opens on the watch
    }

    // MARK: Sending

    private var mtu: Int { min(512, max(20, subscriber?.maximumUpdateValueLength ?? 20)) }

    /// Text and status go ahead of any speech still queued.
    private func send(_ packets: [Data]) {
        let voice: Set<UInt8> = [Wire.ToWatch.voiceStart.rawValue, Wire.ToWatch.voice.rawValue, Wire.ToWatch.voiceEnd.rawValue]
        let first = queue.firstIndex { voice.contains($0[$0.startIndex]) }
        if let first, let type = packets.first?.first, !voice.contains(type) { queue.insert(contentsOf: packets, at: first) } else { queue += packets }
        pump()
    }

    private func pump() {
        guard let tx, subscriber != nil else { return }
        while let next = queue.first {
            guard peripheral.updateValue(next, for: tx, onSubscribedCentrals: nil) else { return }
            queue.removeFirst()
        }
    }

    private func sendStatus() {
        guard let provider else { return }
        var why = ""
        if provider.usesAccount {
            if !MainActor.assumeIsolated({ ChatGPTAccount.shared.connected }) { why = L("Connecte ChatGPT dans Gear Bridge", "Connect ChatGPT in Gear Bridge") }
        } else if provider.usesApp {
            // Unknown codes are shown on the watch as they are, so these are written for reading.
            if !provider.appVerified { why = L("Prépare \(provider.name) dans Gear Bridge", "Set up \(provider.name) in Gear Bridge") }
            else if UIApplication.shared.applicationState != .active { why = L("Ouvre Gear Bridge sur l’iPhone", "Open Gear Bridge on the iPhone") }
            UIApplication.shared.isIdleTimerDisabled = why.isEmpty
        } else if provider.key.isEmpty { why = "no_key" }
        if !why.isEmpty {} else if SFSpeechRecognizer.authorizationStatus() != .authorized { why = "no_speech" }
        let size = UInt16(mtu)
        send([Wire.packet(.status, Data([why.isEmpty ? 1 : 0, UInt8(size & 255), UInt8(size >> 8)]) + Data(why.utf8))])
        state = why.isEmpty ? .ready : .connected
        note("\(provider.name): " + (why.isEmpty ? L("prêt", "ready") : why) + ", mtu \(size)")
    }

    // MARK: Conversation

    private func handle(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, let type = Wire.FromWatch(rawValue: bytes[0]) else { return }
        let payload = Data(bytes[2...])
        switch type {
        case .select:
            provider = Provider(rawValue: String(decoding: payload, as: UTF8.self))
            // Opening an assistant starts a new conversation, unless the last one is only minutes old.
            if let provider, let last = lastTurn[provider], Date().timeIntervalSince(last) > 300 { history[provider] = nil }
            sendStatus()
            warmUp()
        case .recStart:
            warmUp()
            hush()
            pendingQuestion = ""; question = ""; answer = ""
            let language = Settings.language
            let ok = dictation.start(locale: Locale(identifier: language.isEmpty ? (Locale.preferredLanguages.first ?? "fr-FR") : language)) { [weak self] text, isFinal in
                guard let self else { return }
                self.pendingQuestion = text
                self.question = text
                self.send(Wire.text(.transcript, text, isFinal: isFinal, mtu: self.mtu))
                if isFinal { self.note(L("Dictée : ", "Heard: ") + text) }
            }
            if !ok { note(L("Dictée indisponible", "Dictation unavailable")); send(Wire.text(.error, L("Dictée indisponible sur l’iPhone", "Dictation unavailable on the iPhone"), mtu: 190)) }
        case .audio: dictation.append(ADPCM.decode(payload))
        case .recEnd: dictation.end()
        // The watch asks again when it has waited a while; a question already on its way is retried by AIClient.
        case .send:
            speak = payload.first.map { $0 == 1 } ?? Settings.readAloud
            if !asking { ask() }
        case .speak:
            speak = payload.first == 1
            if !speak { silence() }
            else if asking { feed(spoken) }
            else if !spoken.isEmpty { silence(); feed(spoken); closeVoice() }
            else if !answer.isEmpty { silence(); say(answer) }
        case .ping: break // only keeps iOS from freezing the app while an answer is on its way
        case .discard: dictation.cancel(); hush(); pendingQuestion = ""
        case .quiet: hush()
        }
    }

    /// Timings shown in the app's log and written to the watch's own log, so a slow answer can be explained afterwards.
    private func trace(_ line: String) {
        note(line)
        send([Wire.packet(.trace, Data(line.utf8.prefix(mtu - 2)))])
    }

    private func warmUp() {
        guard let provider else { return }
        MainActor.assumeIsolated { AIClient.Warm.shared.up(provider) { [weak self] in self?.trace($0) } }
    }

    private func hush() {
        job?.cancel(); job = nil; asking = false
        spoken = []
        silence()
        endBackground()
    }

    private func silence() {
        speaker.stop()
        waiting = []; voiceOpen = false
        queue.removeAll { $0.first == Wire.ToWatch.voice.rawValue || $0.first == Wire.ToWatch.voiceStart.rawValue }
    }

    /// Speech for the watch, sent as it comes: 16 kHz in, small compressed packets out.
    private func feed(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        if !voiceOpen {
            voiceOpen = true; codec = ADPCM(); waiting = []
            send([Wire.packet(.voiceStart, Data([UInt8(Wire.sampleRate & 255), UInt8(Wire.sampleRate >> 8)]))])
        }
        waiting += samples
        let block = max(2, (min(mtu, 244) - 5) * 2)
        var packets: [Data] = [], start = 0
        while waiting.count - start >= block {
            packets.append(Wire.packet(.voice, codec.encode(waiting[start..<(start + block)])))
            start += block
        }
        waiting.removeFirst(start)
        send(packets)
    }

    private func closeVoice() {
        guard voiceOpen else { return }
        if waiting.count % 2 == 1 { waiting.append(0) }
        if !waiting.isEmpty { send([Wire.packet(.voice, codec.encode(waiting[...]))]) }
        send([Wire.packet(.voiceEnd)])
        waiting = []; voiceOpen = false
    }

    /// The answer so far, shown on the watch while the rest is on its way. Flag 4 marks it as unfinished.
    private func showPartial(_ text: String) {
        answer = text
        guard Date().timeIntervalSince(lastPartial) > 0.6 else { return }
        lastPartial = Date()
        send(Wire.text(.answer, text, mtu: mtu).map { packet in var p = packet; p[p.startIndex + 1] |= 4; return p })
    }

    private func ask() {
        guard let provider, !pendingQuestion.isEmpty else { return }
        hush()
        let text = pendingQuestion
        var turns = Array((history[provider] ?? []).suffix(10))
        turns.append(Turn(fromUser: true, text: text))
        background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackground() }
        asking = true
        job = Task { @MainActor [weak self] in
            do {
                let result = try await AIClient.ask(provider, turns, note: { line in DispatchQueue.main.async { WatchLink.shared.trace(line) } },
                    live: LiveClient.Listener(text: { [weak self] in self?.showPartial($0) }, audio: { [weak self] samples in
                        guard let self else { return }
                        self.spoken += samples
                        if self.speak { self.feed(samples) }
                    }))

                guard let self, !Task.isCancelled else { return }
                self.asking = false
                let reply = result.text
                Conversations.shared.add(provider, question: text, answer: reply, continuing: turns.count > 1)
                self.lastTurn[provider] = Date()
                self.history[provider] = turns + [Turn(fromUser: false, text: reply)]
                self.answer = reply
                self.note("\(result.model) → \(reply.count) " + L("caractères", "characters"))
                self.send(Wire.text(.answer, reply, mtu: self.mtu))
                // Gemini brings its own voice; the others are read by the iPhone's.
                if !self.spoken.isEmpty { self.closeVoice(); self.endBackground() }
                else if self.speak { self.say(reply) } else { self.endBackground() }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.asking = false
                self.answer = error.localizedDescription
                self.note(error.localizedDescription)
                // The watch reads errors from a single packet.
                self.send([Wire.packet(.error, Data(error.localizedDescription.utf8.prefix(self.mtu - 2)))])
                self.endBackground()
            }
        }
    }

    private func say(_ text: String) {
        speaker.speak(text, { [weak self] in self?.feed($0) }, done: { [weak self] in
            self?.closeVoice()
            self?.endBackground()
        })
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    // MARK: Developer hooks (used by DevServer over WiFi)

    func devState() -> [String: Any] {
        let names: [State: String] = [.off: "off", .denied: "denied", .searching: "searching", .found: "found", .waiting: "waiting", .connected: "connected", .ready: "ready"]
        return ["state": names[state] ?? "?", "linked": isLinked, "provider": provider?.rawValue ?? "", "mtu": mtu, "subscribed": subscriber != nil, "question": question, "answer": answer, "log": Array(log.prefix(12)), "nearby": Array(nearby.values).sorted()]
    }

    func devAsk(_ text: String) {
        pendingQuestion = text
        question = text
        if provider == nil { provider = Provider.allCases.first { p in p.usesAccount ? MainActor.assumeIsolated { ChatGPTAccount.shared.connected } : p.usesApp ? p.appVerified : !p.key.isEmpty } }
        note("DEV ask: " + text)
        ask()
    }

    func devSay(_ text: String) {
        answer = text
        note("DEV say: " + text)
        send(Wire.text(.answer, text, mtu: mtu))
        say(text)
    }

    func restart() {
        if let watch { central.cancelPeripheralConnection(watch) }
        watch = nil; subscriber = nil; writer = nil
        note("DEV restart link")
        search()
    }
}

// MARK: - iPhone connects to the watch

extension WatchLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let p = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first(where: { $0.identifier == savedID }) { watch = p; p.delegate = self }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: search()
        case .unauthorized: state = .denied
        default: state = .off
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        if savedID == nil {
            let ids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
            let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? ""
            if !name.isEmpty || !ids.isEmpty { nearby[p.identifier] = (name.isEmpty ? L("sans nom", "no name") : name) + " \(rssi) dBm " + ids.map { String($0.uuidString.prefix(8)) }.joined(separator: " ") }
            if ids.contains(watchUUID) { offer(p, "\(name) \(rssi) dBm") }
            else if ids.contains(reversedUUID) { offer(p, "\(name) \(rssi) dBm, " + L("identifiant inversé", "reversed id")) }
            else if name.localizedCaseInsensitiveContains("gear s") { offer(p, "\(name) \(rssi) dBm, " + L("par son nom", "by name")) }
        } else if p.identifier == savedID, p.state == .disconnected { attach(p) }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        state = .connected
        central.stopScan()
        note(L("Montre connectée", "Watch connected"))
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        note(L("Échec : ", "Failed: ") + (error?.localizedDescription ?? "?"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.search() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        note(L("Montre déconnectée", "Watch disconnected"))
        dictation.cancel(); hush()
        queue.removeAll(); subscriber = nil; writer = nil; provider = nil
        UIApplication.shared.isIdleTimerDisabled = false
        search()
    }
}

// MARK: - The service the watch talks to

extension WatchLink: CBPeripheralManagerDelegate {
    func peripheralManager(_ m: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? []
        for case let c as CBMutableCharacteristic in services.flatMap({ $0.characteristics ?? [] }) where c.uuid == CBUUID(string: Wire.tx) {
            tx = c
            subscriber = c.subscribedCentrals?.first
        }
    }

    func peripheralManagerDidUpdateState(_ m: CBPeripheralManager) {
        guard m.state == .poweredOn, tx == nil else { return }
        let rx = CBMutableCharacteristic(type: CBUUID(string: Wire.rx), properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable])
        let tx = CBMutableCharacteristic(type: CBUUID(string: Wire.tx), properties: [.notify], value: nil, permissions: [.readable])
        let service = CBMutableService(type: CBUUID(string: Wire.bridgeService), primary: true)
        service.characteristics = [rx, tx]
        self.tx = tx
        m.add(service)
    }

    func peripheralManager(_ m: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { note("GATT: " + error.localizedDescription) }
    }

    func peripheralManager(_ m: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard watch?.state == .connected else { return }
        subscriber = central
        if provider != nil { sendStatus() }
        pump()
    }

    func peripheralManager(_ m: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        if subscriber?.identifier == central.identifier { subscriber = nil }
    }

    func peripheralManager(_ m: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        // Only the linked watch may use the bridge (and therefore your API keys).
        guard watch?.state == .connected, writer == nil || writer == first.central.identifier else { m.respond(to: first, withResult: .writeNotPermitted); return }
        writer = first.central.identifier
        m.respond(to: first, withResult: .success)
        requests.forEach { if let value = $0.value { handle(value) } }
    }

    func peripheralManagerIsReady(toUpdateSubscribers m: CBPeripheralManager) { pump() }
}
