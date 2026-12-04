import SwiftUI

/// The app's link to Claude: whether a key is saved, and a client that uses it.
@MainActor
final class ClaudeAccess: ObservableObject {
    /// A recognisable stub of the saved key, or nil when there is none. Never the key itself.
    @Published private(set) var maskedKey: String?

    private let store = ClaudeKeyStore()
    var transport: ClaudeTransport = URLSessionTransport()

    init() { refresh() }

    var hasKey: Bool { maskedKey != nil }

    private func refresh() {
        maskedKey = store.load().map(ClaudeKeyStore.masked)
    }

    func client() -> ClaudeClient? {
        store.load().map { ClaudeClient(apiKey: $0, transport: transport) }
    }

    @discardableResult
    func save(_ key: String) -> Bool {
        let saved = store.save(key)
        refresh()
        return saved
    }

    func remove() {
        store.remove()
        refresh()
    }
}

/// Where the user enters, checks and removes their Claude API key.
struct ClaudeSettingsSheet: View {
    @EnvironmentObject private var claude: ClaudeAccess
    @Environment(\.dismiss) private var dismiss

    @State private var draft = ""
    @State private var status: String?
    @State private var statusIsError = false
    @State private var checking = false

    var body: some View {
        NavigationStack {
            Form {
                if let masked = claude.maskedKey {
                    Section {
                        LabeledContent("API key", value: masked)
                        Button {
                            check()
                        } label: {
                            HStack {
                                Text("Check key")
                                if checking { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(checking)
                        Button("Remove key", role: .destructive) {
                            claude.remove()
                            status = nil
                        }
                    } footer: {
                        if let status {
                            Text(status).foregroundStyle(statusIsError ? Color.red : Color.secondary)
                        }
                    }
                } else {
                    Section {
                        SecureField("sk-ant-…", text: $draft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textContentType(.password)
                        Button("Save key") {
                            if claude.save(draft) {
                                draft = ""
                                status = nil
                            } else {
                                status = "The key could not be saved."
                                statusIsError = true
                            }
                        }
                        .disabled(ClaudeKeyStore.cleaned(draft).isEmpty)
                    } header: {
                        Text("Claude API key")
                    } footer: {
                        if let status {
                            Text(status).foregroundStyle(statusIsError ? Color.red : Color.secondary)
                        } else {
                            Text("Create a key in the Claude Console, then paste it here.")
                        }
                    }
                }

                Section {
                    Label("With a key, you can ask Claude about a capture and have it place items, and get a size estimate for an item made from a photo.", systemImage: "sparkles")
                    Label("Your key is kept in this iPhone's Keychain. It is not saved in backups, shown in the web viewer or sent anywhere except to Anthropic.", systemImage: "lock")
                    Label("What you ask is sent from this phone straight to Anthropic (api.anthropic.com): your messages, the capture's sizes and a rough floor plan as text, the items you placed, and the photo when you ask for a size estimate. The 3D scan itself is not sent.", systemImage: "arrow.up.forward")
                    Label("Usage is charged to the Claude account the key belongs to.", systemImage: "creditcard")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .navigationTitle("Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func check() {
        guard let client = claude.client() else { return }
        checking = true
        status = nil
        Task {
            do {
                let model = try await client.checkKey()
                status = "The key works. Scanloft uses \(model)."
                statusIsError = false
            } catch {
                status = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                statusIsError = true
            }
            checking = false
        }
    }
}

/// The conversation with Claude about one capture.
struct ClaudeChatSheet: View {
    @ObservedObject var assistant: DesignAssistant
    let captureName: String
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var typing: Bool

    private static let suggestions = [
        "Will a 200 cm sofa fit along the longest wall?",
        "Add a double bed where it fits best.",
        "How much clear floor is there?",
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if !assistant.hasConversation { intro }
                            ForEach(assistant.entries) { EntryRow(entry: $0).id($0.id) }
                            if assistant.isWorking {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("Claude is working…").font(.footnote).foregroundStyle(.secondary)
                                }
                                .id("working")
                            }
                            if let failure = assistant.failure {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(failure).font(.footnote).foregroundStyle(.red)
                                    Spacer()
                                    Button("Try again") { assistant.retry() }.font(.footnote.weight(.semibold))
                                }
                                .id("failure")
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: assistant.entries.count) { _, _ in
                        if let last = assistant.entries.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                }
                Divider()
                inputBar
            }
            .background(Theme.background)
            .navigationTitle("Ask Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("New chat") { assistant.reset() }.disabled(!assistant.hasConversation)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ask about \(captureName), or have Claude place items at their real size. Claude works from the scan's measurements and a rough floor plan; it cannot see the scan.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ForEach(Self.suggestions, id: \.self) { suggestion in
                Button(suggestion) { assistant.send(suggestion) }
                    .font(.subheadline)
                    .buttonStyle(.bordered)
            }
        }
    }

    private var inputBar: some View {
        VStack(spacing: 8) {
            if assistant.canUndo, !assistant.isWorking {
                Button("Undo Claude's last changes", systemImage: "arrow.uturn.backward") { assistant.undo() }
                    .font(.footnote.weight(.semibold))
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField(assistant.isClosed ? "Start a new chat to carry on" : "Ask or tell Claude…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($typing)
                    .disabled(assistant.isClosed)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18))
                if assistant.isWorking {
                    Button { assistant.stop() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 30))
                    }
                    .accessibilityLabel("Stop")
                } else {
                    Button {
                        assistant.send(draft)
                        draft = ""
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || assistant.isClosed)
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.background)
    }

    private struct EntryRow: View {
        let entry: DesignAssistant.Entry

        var body: some View {
            switch entry.kind {
            case .user:
                HStack {
                    Spacer(minLength: 40)
                    Text(entry.text)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .foregroundStyle(.black)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 16))
                }
            case .claude:
                Text(entry.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.trailing, 40)
            case .change:
                Label(entry.text, systemImage: "cube")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            case .notice:
                Text(entry.text).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
