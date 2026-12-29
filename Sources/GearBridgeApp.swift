import Speech
import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    // iOS relaunches the app in the background when the watch calls, so the link starts here and not in a view.
    func application(_ app: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        WatchLink.shared.start()
        DevServer.shared.start()
        return true
    }
}

@main
struct GearBridgeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene { WindowGroup { HomeView() } }
}

struct HomeView: View {
    @ObservedObject private var link = WatchLink.shared
    @ObservedObject private var dev = DevServer.shared
    @AppStorage("language") private var language = ""
    @State private var speech = SFSpeechRecognizer.authorizationStatus()

    var body: some View {
        NavigationStack {
            List {
                Section(L("Montre", "Watch")) {
                    Label(status.0, systemImage: status.1).font(.headline)
                    Text(status.2).font(.subheadline).foregroundStyle(.secondary)
                    if link.state == .found { Button(L("Relier cette montre", "Link this watch")) { link.linkCandidate() } }
                    if link.isLinked { Button(L("Oublier la montre", "Forget the watch"), role: .destructive) { link.forget() } }
                }
                Section {
                    ForEach(Provider.allCases) { p in NavigationLink { ProviderView(provider: p) } label: { ProviderRow(provider: p) } }
                } header: { Text(L("Assistants", "Assistants")) } footer: {
                    Text(L("Chaque assistant utilise ta propre clé API, gardée dans le trousseau de l’iPhone.", "Each assistant uses your own API key, kept in the iPhone keychain."))
                }
                Section(L("Dictée", "Dictation")) {
                    if speech != .authorized {
                        Button(L("Autoriser la dictée", "Allow dictation")) {
                            if speech == .notDetermined { SFSpeechRecognizer.requestAuthorization { s in DispatchQueue.main.async { speech = s } } }
                            else if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                    Picker(L("Langue", "Language"), selection: $language) {
                        Text(L("Comme l’iPhone", "Same as iPhone")).tag("")
                        Text("Français").tag("fr-FR")
                        Text("English").tag("en-US")
                    }
                }
                if !link.question.isEmpty {
                    Section(L("Dernier échange", "Last exchange")) {
                        Text(link.question).fontWeight(.medium)
                        if !link.answer.isEmpty { Text(link.answer) }
                    }
                }
                Section {
                    Toggle(L("Mode développeur", "Developer mode"), isOn: Binding(get: { dev.enabled }, set: { dev.setEnabled($0) }))
                    if dev.enabled {
                        if dev.running {
                            LabeledContent(L("Adresse", "Address")) { Text("http://\(dev.ip):\(dev.port)").font(.footnote.monospaced()).textSelection(.enabled) }
                            LabeledContent("Token") { Text(dev.token).font(.footnote.monospaced()).textSelection(.enabled) }
                        } else {
                            Text(L("Démarrage du serveur…", "Starting server…")).foregroundStyle(.secondary)
                        }
                        NavigationLink(L("Réglages avancés", "Advanced settings")) { AdvancedView() }
                    }
                } header: { Text(L("Développeur", "Developer")) } footer: {
                    Text(L("Laisse l’outil de développement lire les logs et ajuster l’app par WiFi (même réseau). Coupe-le quand l’app est au point.", "Lets the dev tool read logs and tune the app over WiFi (same network). Turn it off once the app is finished."))
                }
                Section("Journal") {
                    if link.log.isEmpty { Text(L("Rien pour l’instant", "Nothing yet")).foregroundStyle(.secondary) }
                    ForEach(Array(link.log.prefix(25).enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()).textSelection(.enabled) }
                    if !link.log.isEmpty { ShareLink(L("Partager le journal", "Share the log"), item: link.log.joined(separator: "\n")) }
                }
            }
            .navigationTitle("Gear Bridge")
        }
    }

    private var status: (String, String, String) {
        switch link.state {
        case .off: return (L("Bluetooth désactivé", "Bluetooth is off"), "antenna.radiowaves.left.and.right.slash", L("Active le Bluetooth de l’iPhone.", "Turn on Bluetooth."))
        case .denied: return (L("Bluetooth non autorisé", "Bluetooth not allowed"), "lock", L("Autorise Gear Bridge dans Réglages › Confidentialité › Bluetooth.", "Allow Gear Bridge in Settings › Privacy › Bluetooth."))
        case .searching: return (L("Recherche de la montre", "Looking for the watch"), "magnifyingglass", L("Ouvre l’app AI sur la montre.", "Open the AI app on the watch."))
        case .found: return (L("Montre trouvée", "Watch found"), "applewatch.radiowaves.left.and.right", L("Relie-la une fois, ensuite tout est automatique.", "Link it once; after that it is automatic."))
        case .waiting: return (L("En attente", "Standing by"), "moon.zzz", L("La montre se connecte quand tu ouvres l’app AI.", "The watch connects when you open its AI app."))
        case .connected: return (L("Montre connectée", "Watch connected"), "link", L("Choisis un assistant sur la montre.", "Pick an assistant on the watch."))
        case .ready: return (L("Prêt", "Ready"), "checkmark.circle.fill", L("Tu peux parler à la montre.", "You can talk to the watch."))
        }
    }
}

struct ProviderRow: View {
    let provider: Provider
    var body: some View {
        HStack {
            Text(provider.name)
            Spacer()
            Text(provider.key.isEmpty ? L("Pas de clé", "No key") : L("Clé ajoutée", "Key added")).foregroundStyle(.secondary)
        }
    }
}

struct ProviderView: View {
    let provider: Provider
    @State private var key = ""
    @State private var model = ""
    @State private var result = ""
    @State private var busy = false
    @State private var available: [String] = []
    @State private var listError: String?

    private var choices: [String] { model.isEmpty || available.contains(model) ? available : [model] + available }

    var body: some View {
        Form {
            Section {
                SecureField(L("Clé API", "API key"), text: $key).textInputAutocapitalization(.never).autocorrectionDisabled()
                Link(L("Créer une clé", "Create a key"), destination: provider.keyPage)
            }
            Section {
                Picker(L("Modèle", "Model"), selection: $model) {
                    Text(L("Automatique", "Automatic")).tag("")
                    ForEach(choices, id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.navigationLink)
                if let listError { Text(listError).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text(L("Automatique convient très bien. Si un modèle est surchargé, l’app passe seule à un autre.", "Automatic works well. If a model is overloaded, the app switches to another by itself."))
            }
            Section {
                Button(busy ? L("Test en cours…", "Testing…") : L("Enregistrer et tester", "Save and test")) {
                    save(); busy = true; result = ""
                    Task { @MainActor in
                        await loadModels()
                        do {
                            let answer = try await AIClient.ask(provider, [Turn(fromUser: true, text: L("Dis bonjour en une phrase.", "Say hello in one sentence."))])
                            result = answer.text + "\n(" + answer.model + ")"
                        }
                        catch { result = error.localizedDescription }
                        busy = false
                    }
                }.disabled(busy || key.isEmpty)
                if !result.isEmpty { Text(result) }
            }
        }
        .navigationTitle(provider.name)
        .onAppear { key = provider.key; model = provider.usesDefaultModel ? "" : provider.model }
        .task { await loadModels() }
        .onChange(of: model) { save() } // before the list screen closes and onAppear reloads the saved value
        .onDisappear(perform: save)
    }

    @MainActor private func loadModels() async {
        guard !provider.key.isEmpty else { return }
        do { available = try await AIClient.models(provider); listError = nil } catch { listError = error.localizedDescription }
    }

    private func save() { provider.key = key; provider.model = model }
}

struct AdvancedView: View {
    @State private var instructions = Settings.instructions
    @State private var timeout = String(Int(Settings.timeout))
    @State private var maxTokens = String(Settings.maxTokens)

    var body: some View {
        Form {
            Section(L("Consigne système (comment l’IA répond)", "System prompt (how the AI replies)")) {
                TextEditor(text: $instructions).frame(minHeight: 150).font(.callout)
                Button(L("Rétablir par défaut", "Reset to default")) { instructions = AIClient.defaultInstructions }
            }
            Section(L("Limites", "Limits")) {
                LabeledContent(L("Délai (s)", "Timeout (s)")) { TextField("45", text: $timeout).keyboardType(.numberPad).multilineTextAlignment(.trailing) }
                LabeledContent(L("Longueur max", "Max length")) { TextField("1024", text: $maxTokens).keyboardType(.numberPad).multilineTextAlignment(.trailing) }
            }
        }
        .navigationTitle(L("Réglages avancés", "Advanced"))
        .onDisappear {
            Settings.instructions = instructions
            if let t = Double(timeout), t > 0 { Settings.timeout = t }
            if let m = Int(maxTokens), m > 0 { Settings.maxTokens = m }
        }
    }
}
