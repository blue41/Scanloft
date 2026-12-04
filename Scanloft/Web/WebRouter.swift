import Foundation

/// A snapshot of the library handed to the router for one request.
struct WebLibrary {
    var captures: [Capture]
    var layout: CaptureLayout

    /// Looks a capture up by the id in a URL. The id must parse as a UUID and match a
    /// known capture; request text is never turned into a file path.
    func capture(id text: String) -> Capture? {
        guard let id = UUID(uuidString: text) else { return nil }
        return captures.first { $0.id == id }
    }
}

/// Maps web-viewer requests to responses. No sockets here, so it can be unit-tested.
struct WebRouter {
    /// Random per-session code; every route except the page itself requires it.
    let accessCode: String
    /// The single-page viewer (HTML with inline CSS and JavaScript).
    let page: Data

    private struct CaptureInfo: Encodable {
        var id: String
        var name: String
        var kind: String
        var createdAt: String
        var vertexCount: Int
        var triangleCount: Int
        var size: [Float]
        var byteCount: Int64
        var formats: [String]
        /// How many pages of photo texture the page can fetch; 0 when the scan has none.
        var texturePages: Int
        var room: RoomSummary?
    }

    func respond(to request: HTTPRequest, library: WebLibrary) -> HTTPResponse {
        guard request.method == "GET" else {
            var response = HTTPResponse.text(405, "Only GET is supported.")
            response.headers.append(("Allow", "GET"))
            return response
        }
        if request.path == "/" || request.path == "/index.html" {
            var response = HTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: page)
            response.headers.append(("Content-Security-Policy",
                                     "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:"))
            response.headers.append(("Referrer-Policy", "no-referrer"))
            return response
        }
        guard !accessCode.isEmpty, request.query["k"] == accessCode else {
            return .json(401, Data(#"{"error":"access code required"}"#.utf8))
        }

        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        switch parts.first {
        case "api" where parts == ["api", "captures"]:
            return listing(library)
        case "thumb" where parts.count == 2:
            guard let capture = library.capture(id: parts[1]),
                  let data = try? Data(contentsOf: library.layout.thumbnailURL(for: capture)) else { return notFound }
            return HTTPResponse(status: 200, contentType: "image/png", body: data)
        case "model" where parts.count == 2:
            // The page always reads PLY: the stored file for mesh scans, a conversion otherwise.
            guard let capture = library.capture(id: parts[1]) else { return notFound }
            return file(for: capture, format: .ply, library: library, download: false)
        case "texture" where parts.count == 3:
            // The page number is a small integer checked against the texture's own count;
            // the file path is built from it, never from the request text.
            guard let capture = library.capture(id: parts[1]), let pages = library.layout.texturePages(capture),
                  let page = Int(parts[2]), String(page) == parts[2], page >= 0, page < pages,
                  let data = try? Data(contentsOf: library.layout.texturePageURL(for: capture.id, page: page)) else { return notFound }
            return HTTPResponse(status: 200, contentType: "image/jpeg", body: data)
        case "skin" where parts.count == 2:
            guard let capture = library.capture(id: parts[1]), library.layout.hasTexture(capture),
                  let data = try? Data(contentsOf: library.layout.textureSkinURL(for: capture.id)) else { return notFound }
            return HTTPResponse(status: 200, contentType: "application/octet-stream", body: data)
        case "annotations" where parts.count == 2:
            guard let capture = library.capture(id: parts[1]) else { return notFound }
            return overlay(for: capture, library: library)
        case "itemmesh" where parts.count == 3:
            guard let found = photoItem(capture: parts[1], item: parts[2], library: library) else { return notFound }
            return HTTPResponse(status: 200, contentType: "application/octet-stream",
                                body: PhotoExtruder.mesh(shape: found.shape, size: found.item.size).binaryData)
        case "itemphoto" where parts.count == 3:
            guard let found = photoItem(capture: parts[1], item: parts[2], library: library),
                  let data = try? Data(contentsOf: library.layout.itemPhotoURL(capture: found.capture.id, item: found.item.id)) else { return notFound }
            return HTTPResponse(status: 200, contentType: "image/jpeg", body: data)
        case "export" where parts.count == 3:
            guard let capture = library.capture(id: parts[1]), let format = ExportFormat(rawValue: parts[2]) else { return notFound }
            return file(for: capture, format: format, library: library, download: true)
        default:
            return notFound
        }
    }

    private var notFound: HTTPResponse { .text(404, "Not found.") }

    private func listing(_ library: WebLibrary) -> HTTPResponse {
        let dates = ISO8601DateFormatter()
        let items = library.captures.map { capture in
            CaptureInfo(id: capture.id.uuidString, name: capture.name, kind: capture.kind.label,
                        createdAt: dates.string(from: capture.createdAt), vertexCount: capture.vertexCount,
                        triangleCount: capture.triangleCount, size: capture.size, byteCount: capture.byteCount,
                        formats: ExportFormat.allCases.map(\.rawValue), texturePages: library.layout.texturePages(capture) ?? 0, room: library.layout.roomSummary(for: capture))
        }
        guard let data = try? JSONEncoder().encode(items) else { return .text(500, "Could not list captures.") }
        return .json(200, data)
    }

    private struct Overlay: Encodable {
        struct Item: Encodable {
            var id: String
            var name: String
            var size: SIMD3<Float>
            var position: SIMD3<Float>
            var yaw: Float
            /// True when the item is a solid made from a photo; the page then asks for its mesh and picture.
            var photo: Bool
        }

        var lines: [AnnotationSet.Line]
        var labels: [AnnotationSet.Label]
        var items: [Item]
    }

    /// A photo item named in a URL. Both ids must parse as UUIDs and match saved records;
    /// the file path is then built from those records, never from the request text.
    private func photoItem(capture: String, item: String, library: WebLibrary) -> (capture: Capture, item: PlacedItem, shape: PhotoShape)? {
        guard let capture = library.capture(id: capture), let id = UUID(uuidString: item),
              let found = library.layout.annotations(for: capture).items.first(where: { $0.id == id }),
              let shape = found.photo else { return nil }
        return (capture, found, shape)
    }

    /// The measurements and items drawn over a model, built by the same layout code the app
    /// uses, so the browser shows exactly what the phone shows.
    private func overlay(for capture: Capture, library: WebLibrary) -> HTTPResponse {
        let annotations = library.layout.annotations(for: capture)
        let bounds = try? ModelLoader.load(url: library.layout.modelURL(for: capture)).bounds
        let set = AnnotationLayout.build(bounds: bounds ?? nil, annotations: annotations,
                                         room: library.layout.roomSummary(for: capture), showDimensions: true)
        guard let data = try? JSONEncoder().encode(Overlay(lines: set.lines, labels: set.labels, items: annotations.items.map {
            .init(id: $0.id.uuidString, name: $0.name, size: $0.size, position: $0.position, yaw: $0.yaw, photo: $0.photo != nil)
        })) else {
            return .text(500, "Could not prepare measurements.")
        }
        return .json(200, data)
    }

    private func file(for capture: Capture, format: ExportFormat, library: WebLibrary, download: Bool) -> HTTPResponse {
        do {
            let url = try ModelExporter.export(name: capture.name, source: library.layout.modelURL(for: capture), format: format)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            var response = HTTPResponse(status: 200, contentType: ModelExporter.contentType(for: format),
                                        body: try Data(contentsOf: url))
            if download {
                // fileName(from:) only ever yields letters, digits, "-" and "_".
                response.headers.append(("Content-Disposition", "attachment; filename=\"\(url.lastPathComponent)\""))
            }
            return response
        } catch {
            return .text(500, "This capture could not be prepared.")
        }
    }
}
