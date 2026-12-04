import Foundation
import SceneKit
import UIKit

/// Where a capture's files live on disk. Shared by the store and the web viewer so both
/// always agree; every path is built from a capture's own UUID, never from outside input.
struct CaptureLayout {
    let root: URL

    func folder(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func modelURL(for capture: Capture) -> URL { folder(for: capture.id).appendingPathComponent(capture.modelFile) }
    func thumbnailURL(for capture: Capture) -> URL { folder(for: capture.id).appendingPathComponent("thumb.png") }
    func roomSummaryURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent("room.json") }

    func roomSummary(for capture: Capture) -> RoomSummary? {
        guard let data = try? Data(contentsOf: roomSummaryURL(for: capture.id)) else { return nil }
        return try? JSONDecoder().decode(RoomSummary.self, from: data)
    }

    func annotationsURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent("annotations.json") }

    /// Saved measurements and placed items; empty when the capture has none.
    func annotations(for capture: Capture) -> CaptureAnnotations {
        guard let data = try? Data(contentsOf: annotationsURL(for: capture.id)),
              let value = try? JSONDecoder().decode(CaptureAnnotations.self, from: data) else { return CaptureAnnotations() }
        return value
    }

    /// The picture that covers a photo item. The name comes from the item's own id only.
    func itemPhotoURL(capture: UUID, item: UUID) -> URL {
        folder(for: capture).appendingPathComponent(Self.itemPhotoPrefix + item.uuidString + Self.itemPhotoSuffix)
    }

    /// The scan's photo texture: a layout file and one picture per page, present only for textured scans.
    func textureSkinURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent(MeshTexture.skinName) }
    func texturePageURL(for id: UUID, page: Int) -> URL { folder(for: id).appendingPathComponent(MeshTexture.pageName(page)) }

    /// How many pages of photo texture the capture has, or nil when it has no texture that
    /// fits its model. Readers either get the whole texture or treat the scan as untextured.
    func texturePages(_ capture: Capture) -> Int? {
        guard capture.modelFile.hasSuffix(".ply") else { return nil }
        return MeshTexture.pageCount(in: folder(for: capture.id), triangleCount: capture.triangleCount)
    }

    func hasTexture(_ capture: Capture) -> Bool { texturePages(capture) != nil }

    func scanInfoURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent("scan-info.json") }

    /// Where a finished scan keeps its photos and ARKit's map of the place.
    func scanFolder(for id: UUID) -> URL { folder(for: id).appendingPathComponent("scan", isDirectory: true) }

    /// The photos kept from when the capture was scanned, if they are still on the phone.
    func keptScan(for capture: Capture) -> (session: ScanSession, manifest: ScanSession.Manifest)? {
        if let kept = ScanSession.kept(in: scanFolder(for: capture.id)), kept.manifest.capture == capture.id { return kept }
        return ScanSession.saved(for: capture.id)
    }

    /// True when the scan can be added to later: its photos and the map of the place were kept with it.
    func canContinue(_ capture: Capture) -> Bool {
        guard capture.kind == .lidar, capture.modelFile.hasSuffix(".ply"),
              let kept = ScanSession.kept(in: scanFolder(for: capture.id)), kept.manifest.capture == capture.id else { return false }
        return kept.session.hasMap
    }

    /// How the scan's colour was made, when that was recorded.
    func scanInfo(for capture: Capture) -> ScanInfo? {
        guard let data = try? Data(contentsOf: scanInfoURL(for: capture.id)) else { return nil }
        return try? JSONDecoder().decode(ScanInfo.self, from: data)
    }

    static let itemPhotoPrefix = "item-"
    static let itemPhotoSuffix = ".jpg"
}

/// The on-disk capture library: one folder per capture plus a JSON index.
@MainActor
final class CaptureStore: ObservableObject {
    @Published private(set) var captures: [Capture] = []
    /// Goes up each time a capture's thumbnail is redrawn, so views showing it know to load it again.
    @Published private(set) var thumbnailRevisions: [UUID: Int] = [:]

    let root: URL
    private let fm = FileManager.default
    private var indexURL: URL { root.appendingPathComponent("index.json") }

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Captures", isDirectory: true)
        try? fm.createDirectory(at: self.root, withIntermediateDirectories: true)
        load()
    }

    // MARK: Paths

    var layout: CaptureLayout { CaptureLayout(root: root) }
    func folder(for id: UUID) -> URL { layout.folder(for: id) }
    func modelURL(for capture: Capture) -> URL { layout.modelURL(for: capture) }
    func thumbnailURL(for capture: Capture) -> URL { layout.thumbnailURL(for: capture) }
    func capture(_ id: UUID) -> Capture? { captures.first { $0.id == id } }

    /// Room dimensions saved with the capture, if it has any (Room Mode scans).
    /// Kept in a sidecar file so the library index format never has to change.
    func roomSummary(for capture: Capture) -> RoomSummary? { layout.roomSummary(for: capture) }

    private func roomSummaryURL(for id: UUID) -> URL { layout.roomSummaryURL(for: id) }

    func annotations(for capture: Capture) -> CaptureAnnotations { layout.annotations(for: capture) }

    /// Writes a capture's measurements and items, or removes the file when there are none left.
    func saveAnnotations(_ annotations: CaptureAnnotations, for id: UUID) {
        guard captures.contains(where: { $0.id == id }) else { return }
        let url = layout.annotationsURL(for: id)
        if annotations.isEmpty {
            try? fm.removeItem(at: url)
        } else if let data = try? JSONEncoder().encode(annotations) {
            try? data.write(to: url, options: .atomic)
        }
        removeUnusedItemPhotos(in: id, keeping: annotations)
    }

    /// Stores the picture for a photo item. Call before saving annotations that mention the item.
    func saveItemPhoto(_ jpeg: Data, item: UUID, capture id: UUID) throws {
        guard captures.contains(where: { $0.id == id }) else { return }
        try jpeg.write(to: layout.itemPhotoURL(capture: id, item: item), options: .atomic)
    }

    func itemPhotoURL(capture: UUID, item: UUID) -> URL { layout.itemPhotoURL(capture: capture, item: item) }

    /// Deletes pictures whose item has been removed, so they do not pile up on disk.
    private func removeUnusedItemPhotos(in id: UUID, keeping annotations: CaptureAnnotations) {
        let wanted = Set(annotations.items.filter { $0.photo != nil }
            .map { layout.itemPhotoURL(capture: id, item: $0.id).lastPathComponent })
        let names = (try? fm.contentsOfDirectory(atPath: folder(for: id).path)) ?? []
        for name in names where name.hasPrefix(CaptureLayout.itemPhotoPrefix) && name.hasSuffix(CaptureLayout.itemPhotoSuffix)
            && !wanted.contains(name) {
            try? fm.removeItem(at: folder(for: id).appendingPathComponent(name))
        }
    }

    private func writeRoomSummary(_ summary: RoomSummary?, for id: UUID) {
        guard let summary, !summary.isEmpty, let data = try? JSONEncoder().encode(summary) else { return }
        try? data.write(to: roomSummaryURL(for: id), options: .atomic)
    }

    // MARK: Adding

    /// Saves a mesh scan (stored as binary PLY so vertex colours survive).
    @discardableResult
    /// - Parameter texture: the scan's photo texture, saved beside the model. If it cannot be
    ///   written the scan is still saved, with per-point colour only.
    func add(mesh: MeshData, name: String, kind: CaptureKind, roomSummary: RoomSummary? = nil,
             texture: MeshTexture? = nil) throws -> Capture {
        let id = UUID()
        let dir = folder(for: id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let file = "model.ply"
            try MeshIO.plyData(mesh).write(to: dir.appendingPathComponent(file), options: .atomic)
            var content = mesh.makeNode()
            if let texture, texture.skin.fits(vertexCount: mesh.vertexCount, triangleCount: mesh.triangleCount) {
                do {
                    try texture.write(to: dir)
                    content = mesh.makeNode(texture: texture) ?? content
                } catch {
                    MeshTexture.removeFiles(in: dir)
                }
            }
            let scene = SceneStage.makeScene(content: content)
            writeRoomSummary(roomSummary, for: id)
            return try register(id: id, name: name, kind: kind, file: file, scene: scene, stats: mesh)
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    /// Imports a finished USDZ (from Object Capture or RoomPlan) by copying it into the library.
    @discardableResult
    func add(usdzAt source: URL, name: String, kind: CaptureKind, roomSummary: RoomSummary? = nil) throws -> Capture {
        let id = UUID()
        let dir = folder(for: id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let file = "model.usdz"
            let destination = dir.appendingPathComponent(file)
            try fm.copyItem(at: source, to: destination)
            let loaded = try ModelLoader.load(url: destination)
            writeRoomSummary(roomSummary, for: id)
            return try register(id: id, name: name, kind: kind, file: file, scene: loaded.scene,
                                stats: loaded.flattenedMesh())
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    private func register(id: UUID, name: String, kind: CaptureKind, file: String,
                          scene: SCNScene, stats: MeshData) throws -> Capture {
        let dir = folder(for: id)
        if let png = ThumbnailRenderer.image(of: scene)?.pngData() {
            try? png.write(to: dir.appendingPathComponent("thumb.png"), options: .atomic)
        }
        let size = stats.bounds?.size ?? .zero
        let attributes = try fm.attributesOfItem(atPath: dir.appendingPathComponent(file).path)
        let capture = Capture(id: id, name: name, createdAt: Date(), kind: kind, modelFile: file,
                              vertexCount: stats.vertexCount, triangleCount: stats.triangleCount,
                              size: [size.x, size.y, size.z],
                              byteCount: (attributes[.size] as? NSNumber)?.int64Value ?? 0)
        captures.insert(capture, at: 0)
        try save()
        return capture
    }

    // MARK: Finishing a scan

    /// Call after a scan's texture files have been written into (or removed from) its folder:
    /// records how the colour was made and redraws the thumbnail to match.
    func textureChanged(for id: UUID, info: ScanInfo?) {
        guard let capture = capture(id) else { return }
        if let info, let data = try? JSONEncoder().encode(info) {
            try? data.write(to: layout.scanInfoURL(for: id), options: .atomic)
        }
        if let loaded = try? ModelLoader.load(url: modelURL(for: capture)),
           let png = ThumbnailRenderer.image(of: loaded.scene)?.pngData() {
            try? png.write(to: thumbnailURL(for: capture), options: .atomic)
        }
        thumbnailRevisions[id, default: 0] += 1
    }

    /// Swaps a scan's model for a better version of the same scan (finer per-point colour).
    /// Any texture is dropped, because it would no longer fit.
    func replaceMesh(_ mesh: MeshData, for id: UUID) throws {
        guard let i = captures.firstIndex(where: { $0.id == id }), captures[i].modelFile.hasSuffix(".ply") else { return }
        let dir = folder(for: id)
        MeshTexture.removeFiles(in: dir)
        let url = dir.appendingPathComponent(captures[i].modelFile)
        try MeshIO.plyData(mesh).write(to: url, options: .atomic)
        captures[i].vertexCount = mesh.vertexCount
        captures[i].triangleCount = mesh.triangleCount
        if let size = mesh.bounds?.size { captures[i].size = [size.x, size.y, size.z] }
        captures[i].byteCount = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? captures[i].byteCount
        if let png = ThumbnailRenderer.image(of: SceneStage.makeScene(content: mesh.makeNode()))?.pngData() {
            try? png.write(to: dir.appendingPathComponent("thumb.png"), options: .atomic)
        }
        thumbnailRevisions[id, default: 0] += 1
        try save()
    }

    // MARK: Editing

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = captures.firstIndex(where: { $0.id == id }) else { return }
        captures[i].name = trimmed
        try? save()
    }

    func delete(_ id: UUID) {
        guard let i = captures.firstIndex(where: { $0.id == id }) else { return }
        captures.remove(at: i)
        try? fm.removeItem(at: folder(for: id))
        // The scan's photos, if they are still kept, go with it.
        ScanSession.removeSaved(for: id)
        try? save()
    }

    /// A default name such as "Room 3" that does not clash with existing captures.
    func suggestedName(for kind: CaptureKind) -> String {
        let base: String
        switch kind {
        case .lidar: base = "Scan"
        case .photo: base = "Object"
        case .room: base = "Room"
        case .sample: base = "Demo"
        }
        var n = captures.filter { $0.kind == kind }.count + 1
        let names = Set(captures.map(\.name))
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: indexURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let list = try? decoder.decode([Capture].self, from: data) else { return }
        // Ignore records whose model file has gone missing.
        captures = list.filter { fm.fileExists(atPath: modelURL(for: $0).path) }
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(captures).write(to: indexURL, options: .atomic)
    }
}
