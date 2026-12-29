import SwiftUI

struct Conversation: Codable, Identifiable {
    struct Line: Codable, Hashable { let fromUser: Bool; let text: String; let date: Date }
    var id = UUID()
    let provider: String
    var lines: [Line] = []
    var title: String { lines.first?.text ?? "" }
    var date: Date { lines.last?.date ?? .distantPast }
    var name: String { Provider(rawValue: provider)?.name ?? provider }
    var asText: String { lines.map { ($0.fromUser ? L("Moi : ", "Me: ") : name + ": ") + $0.text }.joined(separator: "\n\n") }
}

/// Every exchange held from the watch, kept on the iPhone. Only used from the main thread.
final class Conversations: ObservableObject {
    static let shared = Conversations()
    @Published private(set) var all: [Conversation] = []
    private let file = URL.documentsDirectory.appending(path: "conversations.json")

    private init() { all = (try? JSONDecoder().decode([Conversation].self, from: Data(contentsOf: file))) ?? [] }

    func add(_ provider: Provider, question: String, answer: String, continuing: Bool) {
        let now = Date(), lines = [Conversation.Line(fromUser: true, text: question, date: now), .init(fromUser: false, text: answer, date: now)]
        if continuing, let i = all.firstIndex(where: { $0.provider == provider.rawValue }) { all[i].lines += lines; let c = all.remove(at: i); all.insert(c, at: 0) }
        else { all.insert(Conversation(provider: provider.rawValue, lines: lines), at: 0) }
        if all.count > 500 { all.removeLast(all.count - 500) }
        save()
    }
    func remove(_ id: UUID) { all.removeAll { $0.id == id }; save() }
    private func save() {
        // Readable while the iPhone is locked in a pocket, once unlocked after a restart.
        try? JSONEncoder().encode(all).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

struct ConversationsView: View {
    @ObservedObject private var store = Conversations.shared
    @State private var search = ""
    private var shown: [Conversation] { search.isEmpty ? store.all : store.all.filter { $0.asText.localizedCaseInsensitiveContains(search) } }
    var body: some View {
        List {
            ForEach(shown) { c in
                NavigationLink { ConversationView(conversation: c) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.title).lineLimit(2)
                        Text(c.name + ", " + c.date.formatted(date: .abbreviated, time: .shortened)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { $0.map { shown[$0].id }.forEach(store.remove) }
        }
        .overlay { if store.all.isEmpty { ContentUnavailableView(L("Aucune conversation", "No conversations"), systemImage: "bubble.left.and.bubble.right", description: Text(L("Pose une question depuis la montre.", "Ask something from the watch."))) } }
        .searchable(text: $search)
        .navigationTitle("Conversations")
    }
}

struct ConversationView: View {
    let conversation: Conversation
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(Array(conversation.lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text).textSelection(.enabled).padding(12)
                        .background(line.fromUser ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                        .frame(maxWidth: .infinity, alignment: line.fromUser ? .trailing : .leading)
                }
            }.padding()
        }
        .navigationTitle(conversation.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { ShareLink(item: conversation.asText) }
            if conversation.provider == "chatgpt" {
                ToolbarItem(placement: .bottomBar) { Button(L("Continuer dans ChatGPT", "Continue in ChatGPT")) { openInChatGPT() } }
            }
        }
    }
    /// Opens a new ChatGPT chat with this conversation as its first message.
    private func openInChatGPT() {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        let text = L("Voici notre conversation depuis ma montre, continuons :\n\n", "Here is our conversation from my watch, let’s continue:\n\n") + conversation.asText.suffix(4000)
        if let q = text.addingPercentEncoding(withAllowedCharacters: safe), let url = URL(string: "https://chat.openai.com/?q=" + q) { UIApplication.shared.open(url) }
    }
}
