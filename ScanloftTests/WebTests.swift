import simd
import XCTest
@testable import Scanloft

final class GLBTests: XCTestCase {
    private struct Parsed {
        var json: [String: Any]
        var bin: Data
    }

    /// Splits a GLB into its JSON and BIN chunks, checking the container layout on the way.
    private func parse(_ glb: Data) throws -> Parsed {
        func u32(_ offset: Int) -> Int { Int(glb.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) }
        XCTAssertEqual(String(decoding: glb.prefix(4), as: UTF8.self), "glTF")
        XCTAssertEqual(u32(4), 2)
        XCTAssertEqual(u32(8), glb.count, "declared length must equal the file length")
        let jsonLength = u32(12)
        XCTAssertEqual(String(decoding: glb.subdata(in: 16..<20), as: UTF8.self), "JSON")
        XCTAssertEqual(jsonLength % 4, 0)
        let binHeader = 20 + jsonLength
        let binLength = u32(binHeader)
        XCTAssertEqual(glb.subdata(in: binHeader + 4..<binHeader + 8), Data([0x42, 0x49, 0x4E, 0x00]))
        XCTAssertEqual(binLength % 4, 0)
        XCTAssertEqual(binHeader + 8 + binLength, glb.count)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: glb.subdata(in: 20..<binHeader)) as? [String: Any])
        return Parsed(json: json, bin: glb.subdata(in: binHeader + 8..<glb.count))
    }

    func testStructureMatchesTheMesh() throws {
        let mesh = SampleFactory.sample(1).mesh
        let parsed = try parse(MeshIO.glbData(mesh, name: "Vase"))
        let json = parsed.json

        XCTAssertEqual((json["asset"] as? [String: Any])?["version"] as? String, "2.0")
        XCTAssertEqual((json["buffers"] as? [[String: Any]])?.first?["byteLength"] as? Int, parsed.bin.count)

        let accessors = try XCTUnwrap(json["accessors"] as? [[String: Any]])
        let views = try XCTUnwrap(json["bufferViews"] as? [[String: Any]])
        let primitive = try XCTUnwrap((((json["meshes"] as? [[String: Any]])?.first?["primitives"]) as? [[String: Any]])?.first)
        let attributes = try XCTUnwrap(primitive["attributes"] as? [String: Int])
        XCTAssertEqual(Set(attributes.keys), ["POSITION", "NORMAL", "COLOR_0"])
        XCTAssertEqual(primitive["mode"] as? Int, 4)

        // Every view sits inside the buffer on a 4-byte boundary and is big enough for its accessor.
        let componentSize = [5126: 4, 5125: 4]
        let typeCount = ["VEC3": 3, "SCALAR": 1]
        for accessor in accessors {
            let view = views[try XCTUnwrap(accessor["bufferView"] as? Int)]
            let offset = try XCTUnwrap(view["byteOffset"] as? Int), length = try XCTUnwrap(view["byteLength"] as? Int)
            XCTAssertEqual(offset % 4, 0)
            XCTAssertLessThanOrEqual(offset + length, parsed.bin.count)
            let need = (accessor["count"] as! Int) * componentSize[accessor["componentType"] as! Int]! * typeCount[accessor["type"] as! String]!
            XCTAssertEqual(length, need)
        }

        let position = accessors[attributes["POSITION"]!]
        XCTAssertEqual(position["count"] as? Int, mesh.vertexCount)
        let bounds = try XCTUnwrap(mesh.bounds)
        let minimum = try XCTUnwrap(position["min"] as? [Double]), maximum = try XCTUnwrap(position["max"] as? [Double])
        XCTAssertEqual(Float(minimum[1]), bounds.min.y, accuracy: 1e-6)
        XCTAssertEqual(Float(maximum[0]), bounds.max.x, accuracy: 1e-6)

        // Spot-check the binary payload itself.
        func floats(_ accessor: [String: Any], at index: Int) -> SIMD3<Float> {
            let start = (views[accessor["bufferView"] as! Int]["byteOffset"] as! Int) + index * 12
            return parsed.bin.subdata(in: start..<start + 12).withUnsafeBytes {
                SIMD3($0.loadUnaligned(fromByteOffset: 0, as: Float.self), $0.loadUnaligned(fromByteOffset: 4, as: Float.self),
                      $0.loadUnaligned(fromByteOffset: 8, as: Float.self))
            }
        }
        XCTAssertEqual(floats(position, at: 500), mesh.positions[500])
        XCTAssertEqual(simd_length(floats(accessors[attributes["NORMAL"]!], at: 500)), 1, accuracy: 1e-4)
        // Colours are converted from sRGB to linear, as glTF requires.
        XCTAssertEqual(floats(accessors[attributes["COLOR_0"]!], at: 500).x, MeshData.srgbToLinear(mesh.colors[500].x), accuracy: 1e-6)

        let indexAccessor = accessors[try XCTUnwrap(primitive["indices"] as? Int)]
        XCTAssertEqual(indexAccessor["count"] as? Int, mesh.indices.count)
        let indexStart = views[indexAccessor["bufferView"] as! Int]["byteOffset"] as! Int
        let indices = parsed.bin.subdata(in: indexStart..<indexStart + mesh.indices.count * 4).withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        XCTAssertEqual(indices, mesh.indices)
    }

    func testMeshWithoutColoursOrNormalsStillExports() throws {
        var mesh = MeshData()
        mesh.positions = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)]
        mesh.indices = [0, 1, 2]
        let parsed = try parse(MeshIO.glbData(mesh, name: "Tri \"quoted\""))
        let primitive = try XCTUnwrap((((parsed.json["meshes"] as? [[String: Any]])?.first?["primitives"]) as? [[String: Any]])?.first)
        XCTAssertEqual(Set((primitive["attributes"] as! [String: Int]).keys), ["POSITION", "NORMAL"])
        XCTAssertEqual((parsed.json["nodes"] as? [[String: Any]])?.first?["name"] as? String, "Tri \"quoted\"")
    }
}

final class HTTPParsingTests: XCTestCase {
    private func parse(_ text: String) -> HTTPParseResult { HTTPRequestParser.parse(Data(text.utf8)) }

    func testParsesPathAndQuery() {
        XCTAssertEqual(parse("GET /api/captures?k=ab%32cd&x HTTP/1.1\r\nHost: phone\r\n\r\n"),
                       .request(HTTPRequest(method: "GET", path: "/api/captures", query: ["k": "ab2cd", "x": ""])))
        XCTAssertEqual(parse("GET / HTTP/1.1\r\n\r\n"), .request(HTTPRequest(method: "GET", path: "/")))
    }

    func testWaitsForTheWholeHeaderBlock() {
        XCTAssertEqual(parse("GET /api/capt"), .incomplete)
        XCTAssertEqual(parse("GET / HTTP/1.1\r\nHost: phone\r\n"), .incomplete)
    }

    func testRejectsMalformedAndOversizedRequests() {
        XCTAssertEqual(parse("hello\r\n\r\n"), .invalid)
        XCTAssertEqual(parse("GET nopath HTTP/1.1\r\n\r\n"), .invalid)
        XCTAssertEqual(parse("GET / FTP/9\r\n\r\n"), .invalid)
        XCTAssertEqual(parse("GET /%zz HTTP/1.1\r\n\r\n"), .invalid)
        XCTAssertEqual(parse(String(repeating: "a", count: HTTPRequestParser.maxHeaderBytes + 1)), .tooLarge)
        XCTAssertEqual(parse("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: HTTPRequestParser.maxHeaderBytes) + "\r\n\r\n"), .tooLarge)
    }

    func testResponseSerialization() {
        var response = HTTPResponse.text(404, "Not found.")
        response.headers.append(("X-Test", "1"))
        let text = String(decoding: response.serialized(), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 404 Not Found\r\n"))
        XCTAssertTrue(text.contains("Content-Length: 10\r\n"))
        XCTAssertTrue(text.contains("Connection: close\r\n"))
        XCTAssertTrue(text.contains("X-Test: 1\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nNot found."))
    }
}

@MainActor
final class WebRouterTests: XCTestCase {
    private var root: URL!
    private var store: CaptureStore!
    private var room: Capture!
    private var imported: Capture!
    private let router = WebRouter(accessCode: "abc234", page: Data("<html>page</html>".utf8))

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("WebTests-\(UUID().uuidString)")
        store = CaptureStore(root: root)
        let sample = SampleFactory.sample(2)
        room = try store.add(mesh: sample.mesh, name: "Studio / Corner", kind: .sample, roomSummary: sample.roomSummary)
        // A second capture stored as USDZ, like Photo and Room Mode results.
        let usdz = try ModelExporter.export(name: "Vase", source: store.modelURL(for: try store.add(mesh: SampleFactory.sample(1).mesh, name: "Vase", kind: .sample)), format: .usdz)
        imported = try store.add(usdzAt: usdz, name: "Imported", kind: .photo)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func get(_ path: String, code: String? = "abc234", method: String = "GET") -> HTTPResponse {
        var query: [String: String] = [:]
        if let code { query["k"] = code }
        return router.respond(to: HTTPRequest(method: method, path: path, query: query),
                              library: WebLibrary(captures: store.captures, layout: store.layout))
    }

    func testPageIsServedWithoutACodeButNothingElseIs() {
        let page = get("/", code: nil)
        XCTAssertEqual(page.status, 200)
        XCTAssertEqual(String(decoding: page.body, as: UTF8.self), "<html>page</html>")
        XCTAssertTrue(page.contentType.hasPrefix("text/html"))

        for path in ["/api/captures", "/thumb/\(room.id.uuidString)", "/model/\(room.id.uuidString)", "/export/\(room.id.uuidString)/obj"] {
            XCTAssertEqual(get(path, code: nil).status, 401, path)
            XCTAssertEqual(get(path, code: "wrong1").status, 401, path)
            XCTAssertEqual(get(path, code: "").status, 401, path)
        }
        XCTAssertEqual(WebRouter(accessCode: "", page: Data()).respond(
            to: HTTPRequest(method: "GET", path: "/api/captures", query: ["k": ""]),
            library: WebLibrary(captures: store.captures, layout: store.layout)).status, 401, "an empty code must never unlock anything")
    }

    func testOnlyGETIsAllowed() {
        for method in ["POST", "PUT", "DELETE", "HEAD"] {
            XCTAssertEqual(get("/api/captures", method: method).status, 405, method)
        }
    }

    func testListingDescribesEveryCapture() throws {
        let response = get("/api/captures")
        XCTAssertEqual(response.status, 200)
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [[String: Any]])
        XCTAssertEqual(items.count, 3)
        let entry = try XCTUnwrap(items.first { $0["id"] as? String == room.id.uuidString })
        XCTAssertEqual(entry["name"] as? String, "Studio / Corner")
        XCTAssertEqual(entry["triangleCount"] as? Int, room.triangleCount)
        XCTAssertEqual(entry["formats"] as? [String], ["usdz", "glb", "obj", "ply", "stl"])
        XCTAssertEqual(((entry["room"] as? [String: Any])?["floorArea"] as? Double) ?? 0, 10.8, accuracy: 1e-4)
        XCTAssertNil(items.first { $0["id"] as? String == imported.id.uuidString }?["room"])
    }

    func testThumbnailAndModelRoutes() throws {
        let thumb = get("/thumb/\(room.id.uuidString)")
        XCTAssertEqual(thumb.status, 200)
        XCTAssertEqual(thumb.contentType, "image/png")
        XCTAssertEqual(Array(thumb.body.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        // Mesh scans are served as their stored PLY.
        let model = get("/model/\(room.id.uuidString.lowercased())")
        XCTAssertEqual(model.status, 200)
        XCTAssertEqual(try MeshIO.readPLY(model.body).triangleCount, room.triangleCount)

        // USDZ captures are converted to PLY for the page.
        let converted = get("/model/\(imported.id.uuidString)")
        XCTAssertEqual(converted.status, 200)
        XCTAssertEqual(try MeshIO.readPLY(converted.body).triangleCount, imported.triangleCount)
    }

    func testAnnotationsRouteMatchesTheAppLayout() throws {
        var annotations = CaptureAnnotations()
        annotations.measurements.append(SavedMeasurement(a: SIMD3(0, 0, 0), b: SIMD3(0, 3, 4)))
        annotations.items.append(PlacedItem(name: "Crate", size: SIMD3(1.2, 0.4, 0.6), position: SIMD3(0.5, 0, 0.5), yaw: 0.5))
        store.saveAnnotations(annotations, for: room.id)

        XCTAssertEqual(get("/annotations/\(room.id.uuidString)", code: nil).status, 401)
        let response = get("/annotations/\(room.id.uuidString)")
        XCTAssertEqual(response.status, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let lines = try XCTUnwrap(json["lines"] as? [[String: Any]])
        let labels = try XCTUnwrap(json["labels"] as? [[String: Any]])
        let items = try XCTUnwrap(json["items"] as? [[String: Any]])

        // Exactly what the in-app viewer draws for the same capture.
        let expected = AnnotationLayout.build(bounds: SampleFactory.sample(2).mesh.bounds, annotations: annotations,
                                              room: store.roomSummary(for: room), showDimensions: true)
        XCTAssertEqual(lines.count, expected.lines.count)
        XCTAssertEqual(labels.count, expected.labels.count)
        XCTAssertEqual(Set(lines.compactMap { $0["kind"] as? String }), ["bounds", "wall", "measurement", "item"])
        XCTAssertEqual(labels.first { $0["kind"] as? String == "measurement" }?["length"] as? Double, 5)
        XCTAssertEqual(labels.compactMap { $0["text"] as? String }, ["Crate"])
        let corner = try XCTUnwrap(lines.first?["a"] as? [Double])
        XCTAssertEqual(corner[0], -1.8, accuracy: 1e-5)
        XCTAssertEqual(corner[2], -1.5, accuracy: 1e-5)
        XCTAssertEqual(items.first?["name"] as? String, "Crate")
        XCTAssertEqual((items.first?["size"] as? [Double])?.count, 3)

        // A capture with no annotations still gets its overall dimensions; unknown ids do not exist.
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/annotations/\(imported.id.uuidString)").body) as? [String: Any])
        XCTAssertEqual((plain["lines"] as? [[String: Any]])?.count, 12)
        XCTAssertEqual((plain["items"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(get("/annotations/\(UUID().uuidString)").status, 404)
    }

    func testExportsDownloadWithSafeFileNames() throws {
        for format in ExportFormat.allCases {
            let response = get("/export/\(room.id.uuidString)/\(format.rawValue)")
            XCTAssertEqual(response.status, 200, format.rawValue)
            XCTAssertGreaterThan(response.body.count, 10_000, format.rawValue)
            XCTAssertEqual(response.contentType, ModelExporter.contentType(for: format))
            let disposition = try XCTUnwrap(response.headers.first { $0.name == "Content-Disposition" }?.value)
            XCTAssertEqual(disposition, "attachment; filename=\"Studio---Corner.\(format.rawValue)\"")
        }
        XCTAssertEqual(String(decoding: get("/export/\(room.id.uuidString)/glb").body.prefix(4), as: UTF8.self), "glTF")
    }

    func testUnknownAndHostilePathsAreNotFound() {
        let id = room.id.uuidString
        let paths = [
            "/nope", "/api", "/api/captures/extra", "/thumb", "/thumb/not-a-uuid", "/thumb/\(UUID().uuidString)",
            "/model/\(id)/extra", "/export/\(id)", "/export/\(id)/exe", "/export/\(id)/../index.json",
            "/thumb/../index.json", "/thumb/..", "/../../etc/passwd", "/model/\(id)/../../index.json", "//", "/index.json",
        ]
        for path in paths {
            XCTAssertEqual(get(path).status, 404, path)
        }
    }

    func testScreenStaysAwakeUntilEveryClaimIsReleased() {
        ScreenAwake.hold("web")
        ScreenAwake.hold("capture")
        ScreenAwake.release("capture") // leaving a capture screen must not end web sharing's claim
        XCTAssertTrue(ScreenAwake.isHeld)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        ScreenAwake.release("web")
        XCTAssertFalse(ScreenAwake.isHeld)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    func testAccessCodesAreUnguessableEnoughAndVary() {
        let codes = Set((0..<200).map { _ in WebShareController.makeAccessCode() })
        XCTAssertGreaterThan(codes.count, 195)
        for code in codes {
            XCTAssertEqual(code.count, 6)
            XCTAssertTrue(code.allSatisfy { "abcdefghjkmnpqrstuvwxyz23456789".contains($0) })
        }
        XCTAssertNotNil(WebShareController.qrCode(for: "http://192.168.1.20:8080/?k=abc234"))
    }
}
