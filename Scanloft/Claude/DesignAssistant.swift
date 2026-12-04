import Foundation

/// A conversation with Claude about one capture. Claude is told the scene as numbers and
/// can add or move items through `SceneEditor`; the app carries out each change and reports
/// back what happened.
@MainActor
final class DesignAssistant: ObservableObject {
    struct Entry: Identifiable, Equatable {
        enum Kind { case user, claude, change, notice }
        let id = UUID()
        var kind: Kind
        var text: String
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var isWorking = false
    /// Set when the last request failed; the same request can be sent again.
    @Published private(set) var failure: String?
    /// True once a conversation can no longer continue and a new one must be started.
    @Published private(set) var isClosed = false
    /// True when Claude changed the scene in the last turn and that can be undone.
    @Published private(set) var canUndo = false

    /// Fixed for the life of a conversation. Anything that changes (the scene, the user's
    /// units) is sent in a message instead, because editing this would invalidate the
    /// conversation so far.
    static let systemPrompt = """
    You help someone plan a real space using a 3D scan they made with the Scanloft app. They are looking at the scan on their phone while they talk to you. You can read the scene and you can place and move simple boxes that stand in for real objects, so they can see whether something fits before they buy or move it.

    Everything is at true scale. Positions are given on the floor in centimetres: x grows to the right, z grows toward the front of the scene. An item's position is the centre of its base. You are given a floor plan as text that shows where scanned walls and furniture stand; you cannot see the scan itself, so say so if a question depends on how something looks.

    When you place or move something, read the tool result: it tells you what the item overlaps. Leave things where they overlap nothing unless the user asks otherwise, and keep the usual clearances people need to walk and open doors in mind. If something does not fit, say that plainly and give the numbers rather than forcing it in. When you do not know an object's size, use a typical one and tell the user which size you assumed. You can add and move items but not delete them; the user removes items themselves.

    Reply in a few plain sentences, in the units the user reads lengths in. No headings or lists unless they ask for a comparison.
    """

    /// The most requests one user message may lead to, so a confused exchange cannot run on.
    static let maxRounds = 8

    private let makeClient: () -> ClaudeClient?
    private let scene: () -> SceneContext
    private let apply: (CaptureAnnotations) -> Void

    private var messages: [[String: Any]] = []
    private var numbers: [UUID: Int] = [:]
    private var lastSceneSent: String?
    private var beforeTurn: CaptureAnnotations?
    private var task: Task<Void, Never>?

    /// - Parameters:
    ///   - makeClient: a client holding the user's key, or nil when no key is saved.
    ///   - scene: the capture as it is right now.
    ///   - apply: carries out a change to the capture's items and saves it.
    init(makeClient: @escaping () -> ClaudeClient?, scene: @escaping () -> SceneContext, apply: @escaping (CaptureAnnotations) -> Void) {
        self.makeClient = makeClient
        self.scene = scene
        self.apply = apply
    }

    var hasConversation: Bool { !entries.isEmpty }

    func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isWorking, !isClosed else { return }
        entries.append(Entry(kind: .user, text: trimmed))
        beforeTurn = scene().annotations
        canUndo = false

        // The scene rides along with the user's words whenever it differs from what Claude last saw.
        let editor = SceneEditor(context: scene(), numbers: numbers)
        numbers = editor.numbers
        var blocks: [[String: Any]] = [["type": "text", "text": trimmed]]
        let sceneText = editor.sceneText
        if sceneText != lastSceneSent {
            blocks.append(["type": "text", "text": (lastSceneSent == nil ? "The scene right now:\n" : "The scene has changed. It is now:\n") + sceneText])
            lastSceneSent = sceneText
        }
        appendUser(blocks)
        run()
    }

    /// Sends the pending request again after a failure.
    func retry() {
        guard failure != nil, !isWorking, !isClosed else { return }
        run()
    }

    func stop() {
        task?.cancel()
    }

    /// Puts the items back as they were before Claude's last turn.
    func undo() {
        guard canUndo, !isWorking, let beforeTurn else { return }
        apply(beforeTurn)
        canUndo = false
        entries.append(Entry(kind: .notice, text: "Claude's last changes were undone."))
    }

    func reset() {
        task?.cancel()
        entries = []
        messages = []
        numbers = [:]
        lastSceneSent = nil
        beforeTurn = nil
        failure = nil
        isClosed = false
        canUndo = false
        isWorking = false
    }

    // MARK: The loop

    /// Adds user content. History only ever grows; if the last message is already from the
    /// user (a request that failed or was stopped), the new blocks join it.
    private func appendUser(_ blocks: [[String: Any]]) {
        if let last = messages.last, last["role"] as? String == "user", let existing = last["content"] as? [[String: Any]] {
            messages[messages.count - 1] = ["role": "user", "content": existing + blocks]
        } else {
            messages.append(["role": "user", "content": blocks])
        }
    }

    private func run() {
        guard let client = makeClient() else {
            failure = ClaudeError.missingKey.localizedDescription
            return
        }
        failure = nil
        isWorking = true
        task = Task { [weak self] in
            await self?.converse(with: client)
            self?.isWorking = false
        }
    }

    private func converse(with client: ClaudeClient) async {
        for _ in 0..<Self.maxRounds {
            let reply: ClaudeReply
            do {
                reply = try await client.send(system: Self.systemPrompt, tools: SceneEditor.tools, messages: messages)
            } catch is CancellationError {
                failure = "Stopped."
                return
            } catch {
                failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return
            }
            if Task.isCancelled { failure = "Stopped."; return }

            // Always look at why Claude stopped before using what it sent.
            switch reply.stopReason {
            case "refusal":
                entries.append(Entry(kind: .notice, text: "Claude declined to answer that. Start a new chat to carry on."))
                isClosed = true
                return
            case "tool_use":
                messages.append(["role": "assistant", "content": reply.content])
                if !reply.text.isEmpty { entries.append(Entry(kind: .claude, text: reply.text)) }
                appendUser(runTools(reply.toolCalls))
            case "max_tokens":
                if !reply.text.isEmpty { entries.append(Entry(kind: .claude, text: reply.text)) }
                entries.append(Entry(kind: .notice, text: "Claude's reply was cut off for length. Start a new chat to carry on."))
                isClosed = true
                return
            default:
                guard !reply.content.isEmpty else {
                    failure = ClaudeError.unreadableReply.localizedDescription
                    return
                }
                messages.append(["role": "assistant", "content": reply.content])
                entries.append(Entry(kind: .claude, text: reply.text.isEmpty ? "Done." : reply.text))
                return
            }
        }
        entries.append(Entry(kind: .notice, text: "Claude took too many steps on that and was stopped. Start a new chat to carry on."))
        isClosed = true
    }

    /// Carries out every tool call in a reply and returns one result block per call, in order.
    private func runTools(_ calls: [(id: String, name: String, input: [String: Any])]) -> [[String: Any]] {
        var results: [[String: Any]] = []
        for call in calls {
            var editor = SceneEditor(context: scene(), numbers: numbers)
            let outcome = editor.run(tool: call.name, input: call.input)
            numbers = editor.numbers
            if let summary = outcome.summary {
                apply(outcome.annotations)
                canUndo = true
                entries.append(Entry(kind: .change, text: summary))
            }
            var block: [String: Any] = ["type": "tool_result", "tool_use_id": call.id, "content": outcome.result]
            if outcome.isError { block["is_error"] = true }
            results.append(block)
        }
        // What Claude has now been told is the newest scene it knows.
        let editor = SceneEditor(context: scene(), numbers: numbers)
        numbers = editor.numbers
        lastSceneSent = editor.sceneText
        return results
    }
}
