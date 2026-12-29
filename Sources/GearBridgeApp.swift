import Speech
import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    // iOS relaunches the app in the background when the watch calls, so the link starts here and not in a view.
    func application(_ app: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if !UserDefaults.standard.bool(forKey: "geminiLive") { // version 1.7 moves Gemini to the model that can search the web
            Provider.gemini.model = ""
            UserDefaults.standard.set(true, forKey: "geminiLive")
        }
        WatchLink.shared.start()
        DevServer.shared.start()
        return true
    }
}

@main
struct GearBridgeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup { HomeView().onOpenURL { AppRelay.shared.handle($0) } }
            .onChange(of: phase, initial: true) { if phase == .active { Place.shared.refresh(); Task { await RemoteConfig.shared.refresh() } } }
    }
}

struct HomeView: View {
    @ObservedObject private var link = WatchLink.shared
    @ObservedObject private var dev = DevServer.shared
    @ObservedObject private var remote = RemoteConfig.shared
    @AppStorage("language") private var language = ""
    @ObservedObject private var account = ChatGPTAccount.shared
    @State private var speech = SFSpeechRecognizer.authorizationStatus()

    var body: some View {
        NavigationStack {
            List {
                if let build = remote.newerBuild {
                    Section {
                        Label(L("Version \(build) disponible (tu as la \(RemoteConfig.build))", "Build \(build) available (you have \(RemoteConfig.build))"), systemImage: "arrow.down.circle")
                    } footer: { Text(L("Installe le nouveau GearBridge.ipa avec Sideloadly, avec le même identifiant Apple.", "Install the new GearBridge.ipa with Sideloadly, using the same Apple ID.")) }
                }
                Section(L("Montre", "Watch")) {
                    Label(status.0, systemImage: status.1).font(.headline)
                    Text(status.2).font(.subheadline).foregroundStyle(.secondary)
                    if link.state == .found { Button(L("Relier cette montre", "Link this watch")) { link.linkCandidate() } }
                    if link.isLinked { Button(L("Oublier la montre", "Forget the watch"), role: .destructive) { link.forget() } }
                }
                Section {
                    ForEach(Provider.allCases) { p in NavigationLink { if p.usesAccount { ChatGPTView() } else { ProviderView(provider: p) } } label: { ProviderRow(provider: p) } }
                } header: { Text(L("Assistants", "Assistants")) } footer: {
                    Text(L("ChatGPT utilise ton abonnement : connecte-toi une fois. Fonctionne aussi iPhone verrouillé.", "ChatGPT uses your subscription: sign in once. Also works with the iPhone locked."))
                }
                Section { NavigationLink { ConversationsView() } label: { Label("Conversations", systemImage: "bubble.left.and.bubble.right") } }
                Section(L("Dictée et voix", "Dictation and voice")) {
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
                if !link.nearby.isEmpty {
                    Section(L("Bluetooth autour de l’iPhone", "Bluetooth around the iPhone")) {
                        ForEach(link.nearby.values.sorted(), id: \.self) { Text($0).font(.caption.monospaced()) }
                    }
                }
                Section("Journal") {
                    if link.log.isEmpty { Text(L("Rien pour l’instant", "Nothing yet")).foregroundStyle(.secondary) }
                    ForEach(Array(link.log.prefix(25).enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()).textSelection(.enabled) }
                    if !link.log.isEmpty { ShareLink(L("Partager le journal", "Share the log"), item: (link.log + ["--- " + L("Autour", "Nearby")] + link.nearby.values.sorted()).joined(separator: "\n")) }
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
    @ObservedObject private var account = ChatGPTAccount.shared
    var body: some View {
        HStack {
            Text(provider.name)
            Spacer()
            Text(provider.usesAccount ? (account.connected ? L("Connecté", "Signed in") : L("À connecter", "Sign in")) : provider.usesApp ? (provider.appVerified ? L("Mon compte", "My account") : L("À préparer", "Set up")) : provider.key.isEmpty ? L("Pas de clé", "No key") : L("Clé ajoutée", "Key added")).foregroundStyle(.secondary)
        }
    }
}

struct ChatGPTView: View {
    @ObservedObject private var account = ChatGPTAccount.shared
    @AppStorage("model.chatgpt") private var model = ""
    @State private var busy = false
    @State private var result = ""

    var body: some View {
        Form {
            if account.connected {
                Section {
                    LabeledContent(L("Compte", "Account"), value: account.session.email)
                    Picker(L("Modèle", "Model"), selection: $model) {
                        Text(L("Automatique", "Automatic")).tag("")
                        ForEach(account.models) { Text($0.name).tag($0.id) }
                    }
                    Link(L("Voir mon utilisation", "See my usage"), destination: URL(string: "https://chatgpt.com/settings/usage")!)
                } footer: { Text(L("Utilise ton forfait ChatGPT, sans clé et sans supplément. Les conversations de la montre sont dans Gear Bridge, à la page Conversations.", "Uses your ChatGPT plan, no key and no extra cost. Conversations from the watch are in Gear Bridge, under Conversations.")) }
                Section { Button(busy ? L("Test en cours…", "Testing…") : L("Tester", "Test")) { run { result = try await account.ask([Turn(fromUser: true, text: L("Dis bonjour en une phrase.", "Say hello in one sentence."))]).text } }.disabled(busy) }
                Section { Button(L("Se déconnecter", "Sign out"), role: .destructive) { account.signOut(); result = "" } }
            } else {
                Section {
                    Button(busy ? L("Connexion…", "Signing in…") : L("Se connecter avec ChatGPT", "Sign in with ChatGPT")) { run { try await account.signIn(); result = L("Connecté. Ouvre AI sur la montre et choisis ChatGPT.", "Signed in. Open AI on the watch and pick ChatGPT.") } }.disabled(busy)
                } footer: { Text(L("Le mot de passe se tape sur la page d’OpenAI, jamais ici. Accepte « Utiliser ton forfait ChatGPT ».", "You type the password on OpenAI’s page, never here. Accept “Use your ChatGPT plan”.")) }
            }
            if !result.isEmpty { Section { Text(result).textSelection(.enabled) } }
        }
        .navigationTitle("ChatGPT")
        .task { if account.connected, account.models.isEmpty { try? await account.loadModels() } }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true; result = ""
        Task { @MainActor in
            do { try await work() } catch { result = error.localizedDescription; WatchLink.shared.note("ChatGPT: " + error.localizedDescription) }
            busy = false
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
    @State private var viaApp = false

    private var choices: [String] { model.isEmpty || available.contains(model) ? available : [model] + available }

    var body: some View {
        Form {
            if provider.supportsApp {
                Picker(L("Connexion", "Connection"), selection: $viaApp) {
                    Text(L("Mon compte", "My account")).tag(true)
                    Text(L("Clé API", "API key")).tag(false)
                }.pickerStyle(.segmented)
            }
            if viaApp { appSteps } else { keySections }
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
                }.disabled(busy || (!viaApp && key.isEmpty))
                if !result.isEmpty { Text(result) }
            }
        }
        .navigationTitle(provider.name)
        .onAppear { viaApp = provider.usesApp; key = provider.key; model = provider.usesDefaultModel ? "" : provider.model }
        .task { await loadModels() }
        .onChange(of: viaApp) { save() }
        .onChange(of: model) { save() } // before the list screen closes and onAppear reloads the saved value
        .onDisappear(perform: save)
    }

    @ViewBuilder private var keySections: some View {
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
    }

    private var appSteps: some View {
        Section {
            Text(L("1. Installe l’app \(provider.name) et connecte-toi.", "1. Install the \(provider.name) app and sign in."))
            Text(L("2. Dans Raccourcis, crée un raccourci et ajoute l’action « Ask \(provider.name) » de l’app \(provider.name). Dans son champ de message, choisis la variable « Entrée du raccourci ».", "2. In Shortcuts, make a shortcut and add the “Ask \(provider.name)” action from the \(provider.name) app. In its message field, choose the “Shortcut Input” variable."))
            Text(L("3. Ajoute l’action « Arrêter et renvoyer » (Stop and Output) avec la réponse de \(provider.name).", "3. Add “Stop and Output” with \(provider.name)’s reply."))
            Text(L("4. Nomme-le exactement : \(provider.shortcutName)", "4. Name it exactly: \(provider.shortcutName)")).fontWeight(.medium)
            Button(L("Copier le nom", "Copy the name")) { UIPasteboard.general.string = provider.shortcutName }
            Button(L("Ouvrir Raccourcis", "Open Shortcuts")) { UIApplication.shared.open(URL(string: "shortcuts://create-shortcut")!) }
        } footer: {
            Text(L("Sans clé, avec ton abonnement. iOS exige que Gear Bridge soit ouvert et l’iPhone déverrouillé pendant que tu parles à la montre.", "No key, on your own plan. iOS requires Gear Bridge open and the iPhone unlocked while you talk to the watch."))
        }
    }

    @MainActor private func loadModels() async {
        guard !provider.usesApp, !provider.key.isEmpty else { return }
        do { available = try await AIClient.models(provider); listError = nil } catch { listError = error.localizedDescription }
    }

    private func save() { provider.usesApp = viaApp; provider.key = key; provider.model = model }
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
