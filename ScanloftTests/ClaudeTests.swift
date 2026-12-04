import XCTest
import simd
@testable import Scanloft

/// Stands in for the network: hands back canned replies in order and records what was sent.
final class StubTransport: ClaudeTransport {
    enum Step {
        case reply(Int, [String: Any], [String: String] = [:])
        case fail(URLError.Code)
    }

    var steps: [Step]
    private(set) var requests: [URLRequest] = []

    init(_ steps: [Step]) { self.steps = steps }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !steps.isEmpty else { throw URLError(.badServerResponse) }
        switch steps.removeFirst() {
        case .fail(let code):
            throw URLError(code)
        case .reply(let status, let json, let headers):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (try JSONSerialization.data(withJSONObject: json), response)
        }
    }

    func body(_ index: Int) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[index].httpBody)) as? [String: Any])
    }

    static func message(_ content: [[String: Any]], stop: String = "end_turn", details: [String: Any]? = nil) -> [String: Any] {
        var json: [String: Any] = ["id": "msg_test", "type": "message", "role": "assistant", "model": "claude-opus-5-5",
                                   "content": content, "stop_reason": stop, "usage": ["input_tokens": 10, "output_tokens": 5]]
        if let details { json["stop_details"] = details }
        return json
    }

    static func text(_ text: String) -> [String: Any] { ["type": "text", "text": text] }
}

final class ClaudeClientTests: XCTestCase {
    private func client(_ transport: StubTransport) -> ClaudeClient {
        ClaudeClient(apiKey: "test-key-not-real", transport: transport, pause: { _ in })
    }

    func testMessagesRequestMatchesTheCurrentAPI() async throws {
        let transport = StubTransport([.reply(200, StubTransport.message([StubTransport.text("Hello")]))])
        let reply = try await client(transport).send(system: "Be brief.", tools: SceneEditor.tools,
                                                     messages: [["role": "user", "content": "Hi"]])
        XCTAssertEqual(reply.text, "Hello")
        XCTAssertEqual(reply.stopReason, "end_turn")

        let request = transport.requests[0]
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key-not-real")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        XCTAssertEqual(request.value(forHTTPHeaderField: "content-type"), "application/json")

        let body = try transport.body(0)
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(body["max_tokens"] as? Int, 16000)
        XCTAssertEqual(body["system"] as? String, "Be brief.")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "medium")
        XCTAssertNil((body["output_config"] as? [String: Any])?["format"])
        // Fields this model and API version reject must never be sent.
        for removed in ["temperature", "top_p", "top_k", "tool_choice", "thinking", "stream"] {
            XCTAssertNil(body[removed], removed)
        }
        XCTAssertEqual(Set(body.keys), ["model", "max_tokens", "system", "messages", "output_config", "fallbacks", "tools"])
    }

    func testStructuredReplyRequestCarriesTheSchemaAndNoTools() async throws {
        let transport = StubTransport([.reply(200, StubTransport.message([StubTransport.text("{}")]))])
        _ = try await client(transport).send(system: "s", messages: [["role": "user", "content": "x"]], outputSchema: ItemSizeAdvisor.schema)
        let body = try transport.body(0)
        XCTAssertNil(body["tools"])
        let format = try XCTUnwrap((body["output_config"] as? [String: Any])?["format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        XCTAssertEqual((format["schema"] as? [String: Any])?["additionalProperties"] as? Bool, false)
    }

    func testCheckingTheKeySpendsNothing() async throws {
        let transport = StubTransport([.reply(200, ["type": "model", "id": "claude-opus-5-5", "display_name": "Claude Opus 5.5"])])
        let name = try await client(transport).checkKey()
        XCTAssertEqual(name, "Claude Opus 5.5")
        let request = transport.requests[0]
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/models/claude-opus-5-5")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key-not-real")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
    }

    func testErrorsAreExplainedAndOnlyTemporaryOnesAreRetried() async throws {
        func error(_ type: String, _ message: String) -> [String: Any] { ["type": "error", "error": ["type": type, "message": message]] }
        func outcome(_ steps: [StubTransport.Step]) async -> (ClaudeError?, Int) {
            let transport = StubTransport(steps)
            do {
                _ = try await client(transport).send(system: "s", messages: [["role": "user", "content": "x"]])
                return (nil, transport.requests.count)
            } catch {
                return (error as? ClaudeError, transport.requests.count)
            }
        }
        let ok = StubTransport.Step.reply(200, StubTransport.message([StubTransport.text("ok")]))

        var result = await outcome([.reply(401, error("authentication_error", "invalid x-api-key"))])
        XCTAssertEqual(result.0, .invalidKey)
        XCTAssertEqual(result.1, 1, "a bad key is not retried")

        result = await outcome([.reply(400, error("invalid_request_error", "messages: field required"))])
        XCTAssertEqual(result.0, .rejected("messages: field required"), "the API's own words are shown so they can be reported")
        XCTAssertEqual(result.1, 1)

        result = await outcome([.reply(402, error("billing_error", "Add credit."))])
        XCTAssertEqual(result.0, .billing("Add credit."))
        result = await outcome([.reply(403, error("permission_error", "No access."))])
        XCTAssertEqual(result.0, .notAllowed("No access."))
        result = await outcome([.reply(413, error("request_too_large", "too big"))])
        XCTAssertEqual(result.0, .tooLarge)

        // Busy or rate limited: tried three times in all, then reported.
        result = await outcome([.reply(529, error("overloaded_error", "Overloaded")), .reply(529, error("overloaded_error", "Overloaded")), ok])
        XCTAssertNil(result.0)
        XCTAssertEqual(result.1, 3)
        result = await outcome(Array(repeating: .reply(429, error("rate_limit_error", "slow down"), ["retry-after": "1"]), count: 3))
        XCTAssertEqual(result.0, .rateLimited)
        XCTAssertEqual(result.1, 3)
        // A spending cap says not to retry.
        result = await outcome([.reply(429, error("rate_limit_error", "cap"), ["x-should-retry": "false"]), ok])
        XCTAssertEqual(result.0, .rateLimited)
        XCTAssertEqual(result.1, 1)

        result = await outcome([.fail(.timedOut), ok])
        XCTAssertNil(result.0)
        XCTAssertEqual(result.1, 2)
        result = await outcome([.fail(.notConnectedToInternet), ok])
        XCTAssertNotNil(result.0)
        XCTAssertEqual(result.1, 1)

        result = await outcome([.reply(200, ["unexpected": true])])
        XCTAssertEqual(result.0, .unreadableReply)
    }

    func testAnEmptyKeyNeverReachesTheNetwork() async {
        let transport = StubTransport([])
        do {
            _ = try await ClaudeClient(apiKey: "", transport: transport).checkKey()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? ClaudeError, .missingKey)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testKeyIsStoredInTheKeychainAndCanBeRemoved() {
        let store = ClaudeKeyStore(service: "dev.scanloft.tests.\(UUID().uuidString)")
        defer { store.remove() }
        XCTAssertNil(store.load())
        XCTAssertFalse(store.save("   \n"), "blank input is not a key")
        XCTAssertTrue(store.save("  test-key-0123456789abcdef\n"))
        XCTAssertEqual(store.load(), "test-key-0123456789abcdef", "pasted whitespace is dropped")
        XCTAssertTrue(store.save("test-key-replacement-0001"))
        XCTAssertEqual(store.load(), "test-key-replacement-0001")
        store.remove()
        XCTAssertNil(store.load())
        XCTAssertFalse(store.hasKey)

        let masked = ClaudeKeyStore.masked("test-key-0123456789abcdef")
        XCTAssertEqual(masked, "test-ke…cdef")
        XCTAssertFalse(masked.contains("0123456789"))
    }
}

final class SceneToolTests: XCTestCase {
    private let bounds = MeshData.Bounds(min: SIMD3(-1.8, 0, -1.5), max: SIMD3(1.8, 2.4, 1.5))

    private func editor(_ items: [PlacedItem] = [], plan: FloorPlan? = nil) -> SceneEditor {
        SceneEditor(context: SceneContext(name: "Room", bounds: bounds, room: nil, plan: plan,
                                          annotations: CaptureAnnotations(items: items), imperial: false))
    }

    func testToolsAreStrictWholeNumberAndCannotDelete() throws {
        XCTAssertEqual(SceneEditor.tools.compactMap { $0["name"] as? String }, ["get_scene", "add_box_item", "move_item"])
        for tool in SceneEditor.tools {
            XCTAssertEqual(tool["strict"] as? Bool, true)
            let schema = try XCTUnwrap(tool["input_schema"] as? [String: Any])
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
            XCTAssertEqual(Set(schema["required"] as? [String] ?? []), Set(properties.keys), "strict tools list every property as required")
            for (name, property) in properties where name != "name" {
                XCTAssertEqual(property["type"] as? String, "integer", "\(name) must survive being sent back unchanged")
            }
        }
        // The same bytes every time, so a conversation's tool list never appears to change.
        let first = try JSONSerialization.data(withJSONObject: SceneEditor.tools, options: [.sortedKeys])
        XCTAssertEqual(first, try JSONSerialization.data(withJSONObject: SceneEditor.tools, options: [.sortedKeys]))
    }

    func testAddingABoxUsesRealSizesAndReportsWhatItTouches() throws {
        let crate = PlacedItem(name: "Crate", size: SIMD3(1, 1, 1), position: SIMD3(0, 0, 0))
        var editor = editor([crate])
        let input: [String: Any] = ["name": "  Sofa ", "width_cm": 200, "depth_cm": 90, "height_cm": 85, "x_cm": 30, "z_cm": -80, "turn_deg": 0]
        let outcome = editor.run(tool: "add_box_item", input: input)
        XCTAssertFalse(outcome.isError)
        let sofa = try XCTUnwrap(outcome.annotations.items.last)
        XCTAssertEqual(sofa.name, "Sofa")
        XCTAssertEqual(sofa.size, SIMD3(2, 0.85, 0.9))
        XCTAssertEqual(sofa.position, SIMD3(0.3, 0, -0.8))
        XCTAssertNil(sofa.photo)
        XCTAssertEqual(outcome.summary, "Added Sofa, 200 × 90 × 85 cm")
        XCTAssertTrue(outcome.result.contains("Added as item 2"), outcome.result)
        XCTAssertTrue(outcome.result.contains("covers x -70 to 130, z -125 to -35"), outcome.result)
        XCTAssertTrue(outcome.result.contains("overlaps item 1 (Crate)"), outcome.result)

        // Clear of everything.
        let clear = editor.run(tool: "add_box_item", input: ["name": "Stool", "width_cm": 40, "depth_cm": 40, "height_cm": 45, "x_cm": -150, "z_cm": 120, "turn_deg": 45])
        XCTAssertTrue(clear.result.contains("It overlaps nothing."), clear.result)
        XCTAssertEqual(try XCTUnwrap(clear.annotations.items.last).yaw, .pi / 4, accuracy: 1e-6)

        // Sticking out past the scan, and taller than it.
        let big = editor.run(tool: "add_box_item", input: ["name": "Wardrobe", "width_cm": 100, "depth_cm": 60, "height_cm": 300, "x_cm": 170, "z_cm": 0, "turn_deg": 0])
        XCTAssertTrue(big.result.contains("outside the scanned area"), big.result)
        XCTAssertTrue(big.result.contains("taller than the scanned space"), big.result)
    }

    func testBadInputIsRefusedWithAReasonAndChangesNothing() {
        var editor = editor()
        func add(_ changes: [String: Any]) -> SceneEditor.Outcome {
            var input: [String: Any] = ["name": "Box", "width_cm": 50, "depth_cm": 50, "height_cm": 50, "x_cm": 0, "z_cm": 0, "turn_deg": 0]
            for (key, value) in changes { input[key] = value }
            return editor.run(tool: "add_box_item", input: input)
        }
        for bad in [["width_cm": 0], ["height_cm": -5], ["depth_cm": 10_001]] {
            let outcome = add(bad)
            XCTAssertTrue(outcome.isError)
            XCTAssertTrue(outcome.annotations.items.isEmpty)
            XCTAssertNil(outcome.summary)
        }
        let far = add(["x_cm": 5000])
        XCTAssertTrue(far.isError)
        XCTAssertTrue(far.result.contains("x must be between -280 and 280"), far.result)
        XCTAssertTrue(editor.run(tool: "add_box_item", input: ["name": "Box"]).isError, "missing numbers")
        XCTAssertTrue(editor.run(tool: "delete_item", input: ["item": 1]).isError, "there is no way to delete")
        XCTAssertTrue(editor.run(tool: "move_item", input: ["item": 7, "x_cm": 0, "z_cm": 0, "turn_deg": 0]).result.contains("no item 7"))
        XCTAssertTrue(editor.context.annotations.items.isEmpty)
    }

    func testItemsKeepTheirNumbersAndPhotoItemsCanBeMovedButKeepTheirPhoto() throws {
        let shape = PhotoShape.whole
        let lamp = PlacedItem(name: "Lamp", size: SIMD3(0.3, 1.5, 0.3), position: .zero, photo: shape)
        let box = PlacedItem(name: "Box", size: SIMD3(0.5, 0.5, 0.5), position: SIMD3(1, 0, 1))
        var first = editor([lamp, box])
        XCTAssertEqual(first.numbers[lamp.id], 1)
        XCTAssertEqual(first.numbers[box.id], 2)
        XCTAssertTrue(first.sceneText.contains("item 1: \"Lamp\" (made from a photo) 30 × 30 × 150, at x 0, z 0, turned 0°"), first.sceneText)

        let moved = first.run(tool: "move_item", input: ["item": 1, "x_cm": -100, "z_cm": 50, "turn_deg": 90])
        XCTAssertFalse(moved.isError)
        let item = try XCTUnwrap(moved.annotations.items.first)
        XCTAssertEqual(item.position, SIMD3(-1, 0, 0.5))
        XCTAssertEqual(item.photo, shape)
        XCTAssertEqual(item.id, lamp.id)

        // The user deletes the lamp; the box is still item 2 later in the same conversation.
        let later = SceneEditor(context: SceneContext(name: "Room", bounds: bounds, room: nil, plan: nil,
                                                      annotations: CaptureAnnotations(items: [box]), imperial: true), numbers: first.numbers)
        XCTAssertEqual(later.numbers[box.id], 2)
        XCTAssertTrue(later.sceneText.contains("feet and inches"))
    }

    func testFloorPlanShowsWallsFurnitureAndClearFloor() throws {
        let sample = SampleFactory.sample(2)
        let meshBounds = try XCTUnwrap(sample.mesh.bounds)
        let plan = try XCTUnwrap(FloorPlan(mesh: sample.mesh, bounds: meshBounds))
        XCTAssertEqual(plan.cellSize, 0.1, accuracy: 1e-6)
        XCTAssertEqual([plan.columns, plan.rows], [36, 30])
        XCTAssertEqual(plan.cell(0, 0), .occupied, "the back-left corner is where two walls meet")
        XCTAssertEqual(plan.cell(18, 0), .occupied, "the back wall")
        XCTAssertEqual(plan.cell(34, 28), .clear, "the open front-right of the room")
        XCTAssertTrue(plan.cells.contains(.clear))

        let lines = plan.text.split(separator: "\n")
        XCTAssertEqual(lines.count, 32)
        XCTAssertTrue(lines[0].contains("10 cm square"))
        XCTAssertTrue(lines[1].contains("x = -180 cm"))
        XCTAssertTrue(lines[2].hasPrefix("z= -150 |#"), String(lines[2]))
        XCTAssertEqual(lines[2].count, "z= -150 ".count + 36 + 2)

        // A box pushed into the back wall is told so; one on open floor is not.
        var editor = editor(plan: plan)
        let inWall = editor.run(tool: "add_box_item", input: ["name": "A", "width_cm": 60, "depth_cm": 40, "height_cm": 50, "x_cm": 0, "z_cm": -145, "turn_deg": 0])
        XCTAssertTrue(inWall.result.contains("already has a scanned wall or object"), inWall.result)
        let open = editor.run(tool: "add_box_item", input: ["name": "B", "width_cm": 30, "depth_cm": 30, "height_cm": 50, "x_cm": 150, "z_cm": 125, "turn_deg": 0])
        XCTAssertFalse(open.result.contains("already has a scanned wall or object"), open.result)

        // Big scans get bigger cells instead of more of them.
        var wide = MeshData()
        wide.positions = [SIMD3(0, 0, 0), SIMD3(30, 0, 0), SIMD3(30, 0, 20), SIMD3(0, 0, 20)]
        wide.indices = [0, 1, 2, 0, 2, 3]
        let field = try XCTUnwrap(FloorPlan(mesh: wide, bounds: XCTUnwrap(wide.bounds)))
        XCTAssertLessThanOrEqual(max(field.columns, field.rows), FloorPlan.maxCells)
        XCTAssertFalse(field.cells.contains(.unscanned), "a large flat triangle fills every cell under it")
    }

    func testFootprintsOverlapOnlyWhenTheyReallyDo() {
        let a = PlacedItem(name: "A", size: SIMD3(1, 1, 1), position: .zero)
        let touching = PlacedItem(name: "B", size: SIMD3(1, 1, 1), position: SIMD3(1, 0, 0))
        let turned = PlacedItem(name: "C", size: SIMD3(2, 1, 0.2), position: SIMD3(0.9, 0, 0), yaw: .pi / 4)
        let far = PlacedItem(name: "D", size: SIMD3(1, 1, 1), position: SIMD3(3, 0, 0))
        func overlap(_ x: PlacedItem, _ y: PlacedItem) -> Bool { Footprint.overlap(Footprint.corners(of: x), Footprint.corners(of: y)) }
        XCTAssertFalse(overlap(a, touching), "standing side by side is not overlapping")
        XCTAssertTrue(overlap(a, turned))
        XCTAssertFalse(overlap(a, far))
        XCTAssertTrue(Footprint.contains(Footprint.corners(of: a), SIMD2(0.4, -0.4)))
        XCTAssertFalse(Footprint.contains(Footprint.corners(of: a), SIMD2(0.6, 0)))
    }

    func testSizeEstimateIsReadAndCheckedBeforeUse() async throws {
        XCTAssertEqual(ItemSizeAdvisor.parse(#"{"name":" Armchair ","width_cm":80,"height_cm":103,"depth_cm":85,"basis":"Typical armchair."}"#),
                       ItemSizeAdvisor.Suggestion(name: "Armchair", width: 0.8, height: 1.03, depth: 0.85, basis: "Typical armchair."))
        XCTAssertNil(ItemSizeAdvisor.parse(#"{"name":"X","width_cm":0,"height_cm":10,"depth_cm":10,"basis":""}"#), "a zero size is not usable")
        XCTAssertNil(ItemSizeAdvisor.parse("not json"))
        XCTAssertNil(ItemSizeAdvisor.parse(#"{"name":"X","width_cm":10}"#))

        let reply = StubTransport.message([["type": "thinking", "thinking": "", "signature": "sig"],
                                           StubTransport.text(#"{"name":"Stool","width_cm":40,"height_cm":45,"depth_cm":40,"basis":"Standard stool."}"#)])
        let transport = StubTransport([.reply(200, reply), .reply(200, StubTransport.message([], stop: "refusal", details: ["type": "refusal", "category": "bio"]))])
        let advisor = ItemSizeAdvisor(client: ClaudeClient(apiKey: "test-key-not-real", transport: transport, pause: { _ in }))
        let suggestion = try await advisor.suggest(jpeg: Data([0xFF, 0xD8, 0xFF]))
        XCTAssertEqual(suggestion.name, "Stool")
        XCTAssertEqual(suggestion.height, 0.45, accuracy: 1e-6)

        let body = try transport.body(0)
        let content = try XCTUnwrap(((body["messages"] as? [[String: Any]])?.first?["content"]) as? [[String: Any]])
        XCTAssertEqual(content.first?["type"] as? String, "image", "the picture comes before the question")
        let source = try XCTUnwrap(content.first?["source"] as? [String: Any])
        XCTAssertEqual(source["type"] as? String, "base64")
        XCTAssertEqual(source["media_type"] as? String, "image/jpeg")
        XCTAssertEqual(source["data"] as? String, Data([0xFF, 0xD8, 0xFF]).base64EncodedString())

        do {
            _ = try await advisor.suggest(jpeg: Data([1]))
            XCTFail("a declined request is an error, not an empty suggestion")
        } catch {
            XCTAssertNotNil(error as? ClaudeError)
        }
    }
}

@MainActor
final class DesignAssistantTests: XCTestCase {
    private var annotations = CaptureAnnotations()
    private var applied: [CaptureAnnotations] = []
    private let bounds = MeshData.Bounds(min: SIMD3(-1.8, 0, -1.5), max: SIMD3(1.8, 2.4, 1.5))

    private func assistant(_ transport: StubTransport) -> DesignAssistant {
        DesignAssistant(
            makeClient: { ClaudeClient(apiKey: "test-key-not-real", transport: transport, pause: { _ in }) },
            scene: { [unowned self] in SceneContext(name: "Room", bounds: bounds, room: nil, plan: nil, annotations: annotations, imperial: false) },
            apply: { [unowned self] in annotations = $0; applied.append($0) })
    }

    private func settle(_ assistant: DesignAssistant) async {
        for _ in 0..<400 where assistant.isWorking { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(assistant.isWorking)
    }

    private func call(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": input]
    }

    func testAToolRoundTripKeepsHistoryExactAndAppliesTheChange() async throws {
        let first: [[String: Any]] = [
            ["type": "thinking", "thinking": "", "signature": "EqQBCkYIBxgCKkD+opaque/signature=="],
            StubTransport.text("I'll add both."),
            call("toolu_1", "add_box_item", ["name": "Sofa", "width_cm": 200, "depth_cm": 90, "height_cm": 85, "x_cm": 0, "z_cm": -100, "turn_deg": 0]),
            call("toolu_2", "add_box_item", ["name": "Lamp", "width_cm": 30, "depth_cm": 30, "height_cm": 9_999_999, "x_cm": 0, "z_cm": 0, "turn_deg": 0]),
        ]
        let transport = StubTransport([.reply(200, StubTransport.message(first, stop: "tool_use")),
                                       .reply(200, StubTransport.message([StubTransport.text("The sofa is in; the lamp size was not valid.")]))])
        let assistant = assistant(transport)
        assistant.send("Add a sofa and a lamp")
        await settle(assistant)

        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(annotations.items.map(\.name), ["Sofa"])
        XCTAssertEqual(annotations.items.first?.size, SIMD3(2, 0.85, 0.9))
        XCTAssertEqual(assistant.entries.map(\.kind), [.user, .claude, .change, .claude])
        XCTAssertTrue(assistant.canUndo)
        XCTAssertNil(assistant.failure)

        let one = try transport.body(0), two = try transport.body(1)
        // The system prompt and tools are identical on every request of a conversation.
        XCTAssertEqual(one["system"] as? String, two["system"] as? String)
        XCTAssertEqual(one["tools"] as? NSArray, two["tools"] as? NSArray)

        let before = try XCTUnwrap(one["messages"] as? [[String: Any]])
        let after = try XCTUnwrap(two["messages"] as? [[String: Any]])
        XCTAssertEqual(before.count, 1)
        let opening = try XCTUnwrap(before[0]["content"] as? [[String: Any]])
        XCTAssertEqual(opening[0]["text"] as? String, "Add a sofa and a lamp")
        XCTAssertTrue((opening[1]["text"] as? String ?? "").hasPrefix("The scene right now:\nCapture: Room"))

        XCTAssertEqual(after.count, 3, "history only grows")
        XCTAssertEqual(after[0] as NSDictionary, before[0] as NSDictionary, "earlier messages are sent again unchanged")
        XCTAssertEqual(after[1]["role"] as? String, "assistant")
        XCTAssertEqual(after[1]["content"] as? NSArray, first as NSArray, "Claude's reply goes back exactly as it came, thinking block included")
        let results = try XCTUnwrap(after[2]["content"] as? [[String: Any]])
        XCTAssertEqual(after[2]["role"] as? String, "user")
        XCTAssertEqual(results.map { $0["type"] as? String }, ["tool_result", "tool_result"], "every call is answered, in one message")
        XCTAssertEqual(results.map { $0["tool_use_id"] as? String }, ["toolu_1", "toolu_2"])
        XCTAssertNil(results[0]["is_error"])
        XCTAssertEqual(results[1]["is_error"] as? Bool, true)

        // Undo puts the scene back, and the next message tells Claude the scene changed.
        assistant.undo()
        XCTAssertTrue(annotations.items.isEmpty)
        XCTAssertFalse(assistant.canUndo)
        transport.steps = [.reply(200, StubTransport.message([StubTransport.text("OK.")]))]
        assistant.send("Thanks")
        await settle(assistant)
        let third = try XCTUnwrap(try transport.body(2)["messages"] as? [[String: Any]])
        XCTAssertEqual(third.count, 5)
        XCTAssertEqual(Array(third.prefix(3)) as NSArray, after as NSArray)
        let latest = try XCTUnwrap(third[4]["content"] as? [[String: Any]])
        XCTAssertEqual(latest.count, 2)
        XCTAssertTrue((latest[1]["text"] as? String ?? "").hasPrefix("The scene has changed."))
    }

    func testTheSceneIsOnlySentAgainWhenItChanged() async throws {
        let transport = StubTransport([.reply(200, StubTransport.message([StubTransport.text("Hi.")])),
                                       .reply(200, StubTransport.message([StubTransport.text("Yes.")]))])
        let assistant = assistant(transport)
        assistant.send("Hello")
        await settle(assistant)
        assistant.send("Still there?")
        await settle(assistant)
        let messages = try XCTUnwrap(try transport.body(1)["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual((messages[2]["content"] as? [[String: Any]])?.count, 1, "nothing changed, so only the user's words are sent")
    }

    func testAFailedRequestCanBeSentAgainWithoutDuplicatingAnything() async throws {
        let transport = StubTransport([.reply(401, ["type": "error", "error": ["type": "authentication_error", "message": "invalid x-api-key"]]),
                                       .reply(200, StubTransport.message([StubTransport.text("Hello.")]))])
        let assistant = assistant(transport)
        assistant.send("Hello")
        await settle(assistant)
        XCTAssertEqual(assistant.failure, ClaudeError.invalidKey.errorDescription)
        XCTAssertEqual(assistant.entries.count, 1)
        assistant.retry()
        await settle(assistant)
        XCTAssertNil(assistant.failure)
        XCTAssertEqual(transport.requests[0].httpBody, transport.requests[1].httpBody, "the retry is the same request")
        XCTAssertEqual(assistant.entries.map(\.kind), [.user, .claude])
    }

    func testRefusalsAndRunawayLoopsEndTheConversationCleanly() async throws {
        var transport = StubTransport([.reply(200, StubTransport.message([], stop: "refusal", details: ["type": "refusal", "category": "cyber"]))])
        var assistant = assistant(transport)
        assistant.send("Hello")
        await settle(assistant)
        XCTAssertTrue(assistant.isClosed)
        XCTAssertEqual(assistant.entries.last?.kind, .notice)
        assistant.send("More")
        XCTAssertEqual(transport.requests.count, 1, "a closed conversation sends nothing")
        assistant.reset()
        XCTAssertFalse(assistant.isClosed)
        XCTAssertFalse(assistant.hasConversation)

        // Claude keeps asking for the scene: stopped after the limit.
        let again = StubTransport.message([call("toolu_x", "get_scene", [:])], stop: "tool_use")
        transport = StubTransport(Array(repeating: .reply(200, again), count: 20))
        assistant = self.assistant(transport)
        assistant.send("Loop")
        await settle(assistant)
        XCTAssertEqual(transport.requests.count, DesignAssistant.maxRounds)
        XCTAssertTrue(assistant.isClosed)

        // A reply cut off for length is shown as far as it got, and nothing half-finished is replayed.
        transport = StubTransport([.reply(200, StubTransport.message([StubTransport.text("The room is")], stop: "max_tokens"))])
        assistant = self.assistant(transport)
        assistant.send("Describe")
        await settle(assistant)
        XCTAssertEqual(assistant.entries.map(\.kind), [.user, .claude, .notice])
        XCTAssertTrue(assistant.isClosed)
    }

    func testNoKeyMeansNoRequest() async {
        let assistant = DesignAssistant(makeClient: { nil },
                                        scene: { SceneContext(name: "Room", bounds: nil, room: nil, plan: nil, annotations: CaptureAnnotations(), imperial: false) },
                                        apply: { _ in })
        assistant.send("Hello")
        XCTAssertEqual(assistant.failure, ClaudeError.missingKey.errorDescription)
        XCTAssertFalse(assistant.isWorking)
    }
}
