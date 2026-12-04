import Foundation
import simd

/// A scan that was paused before it was finished, kept on disk so it can be carried on, or
/// finished as it is, later: even after the app has been closed.
struct ScanDraft: Codable, Equatable {
    var version = 1
    var savedAt: Date
    /// The photos taken so far; their files sit in the same folder.
    var photos: [ScanSession.Photo]
    /// What the next photo will be numbered, so new ones never overwrite old ones.
    var nextPhotoNumber: Int
    /// How far apart photos were being taken when the scan was paused, in metres.
    var photoSpacing: Float
    var photosTaken: Int
    var photosInPoorLight: Int
    /// True when ARKit's map of the place was saved too. With it the phone can find its
    /// place again and the scan can be carried on; without it the scan can only be finished as it is.
    var canResume: Bool
    var vertexCount: Int
    var triangleCount: Int
    /// What happened each time the scan was saved or picked up again, for troubleshooting.
    var notes: [String] = []
    /// Set when this is a finished scan being added to, rather than a new scan: finishing
    /// then updates that scan instead of making another.
    var extends: UUID?
    /// How far that scan's stored model sits from where it was scanned. Kept unchanged when
    /// it is added to, so measurements and items placed on it stay where they are.
    var fixedOffset: [Float]?
}

/// Reads and writes the paused scan. There is at most one, in the scan's working folder
/// beside its photos: the mesh so far (in the coordinates it was scanned in, with per-point
/// colour already applied), ARKit's map of the place, and a small record.
enum ScanDraftStore {
    static let recordName = "draft.json"
    static let meshName = "draft-mesh.ply"
    static let mapName = "draft-worldmap.bin"

    /// The paused scan's record, or nil when there is no paused scan (or its mesh has gone).
    static func load(in folder: URL = ScanSession.workingFolder) -> ScanDraft? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(recordName)),
              let draft = try? JSONDecoder().decode(ScanDraft.self, from: data),
              FileManager.default.fileExists(atPath: folder.appendingPathComponent(meshName).path) else { return nil }
        return draft
    }

    static func mesh(in folder: URL = ScanSession.workingFolder) -> MeshData? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(meshName), options: .mappedIfSafe) else { return nil }
        return try? MeshIO.readPLY(data)
    }

    /// ARKit's archived map of the place, if one was saved.
    static func worldMap(in folder: URL = ScanSession.workingFolder) -> Data? {
        try? Data(contentsOf: folder.appendingPathComponent(mapName), options: .mappedIfSafe)
    }

    /// Writes the paused scan. The record goes last, so a save that is cut short leaves
    /// either the previous paused scan or none, never half of one.
    /// - Parameter worldMap: nil keeps the map already saved, if there is one.
    static func save(_ draft: ScanDraft, mesh: MeshData, worldMap: Data?, in folder: URL = ScanSession.workingFolder) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try MeshIO.plyData(mesh).write(to: folder.appendingPathComponent(meshName), options: .atomic)
        if let worldMap { try worldMap.write(to: folder.appendingPathComponent(mapName), options: .atomic) }
        var record = draft
        record.canResume = fm.fileExists(atPath: folder.appendingPathComponent(mapName).path)
        record.vertexCount = mesh.vertexCount
        record.triangleCount = mesh.triangleCount
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: folder.appendingPathComponent(recordName), options: .atomic)
    }

    /// Adds a line to the paused scan's notes, when there is a paused scan.
    static func note(_ line: String, in folder: URL = ScanSession.workingFolder) {
        guard var draft = load(in: folder) else { return }
        draft.notes.append(line)
        if let data = try? JSONEncoder().encode(draft) {
            try? data.write(to: folder.appendingPathComponent(recordName), options: .atomic)
        }
    }

    /// Removes what only a paused scan needs, leaving the photos.
    static func removeDraftFiles(in folder: URL) {
        for name in [recordName, meshName, mapName] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Throws the paused scan away, photos and all.
    static func discard(in folder: URL = ScanSession.workingFolder) {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Joins what was scanned before a pause with what has been scanned since.
enum ScanMerge {
    /// Parts of the earlier mesh within about this distance of the newer one are replaced by it.
    static let reach: Float = 0.05

    /// The earlier mesh without the parts the newer one covers again, so a surface scanned
    /// twice is not there twice. Points no triangle uses any more are dropped.
    static func uncovered(_ earlier: MeshData, by newer: MeshData) -> MeshData {
        guard !earlier.isEmpty, !newer.isEmpty else { return earlier }
        func key(_ p: SIMD3<Float>, _ size: Float) -> SIMD3<Int32> {
            SIMD3(Int32((p.x / size).rounded(.down)), Int32((p.y / size).rounded(.down)), Int32((p.z / size).rounded(.down)))
        }
        func middle(_ mesh: MeshData, _ t: Int) -> SIMD3<Float> {
            (mesh.positions[Int(mesh.indices[t * 3])] + mesh.positions[Int(mesh.indices[t * 3 + 1])] + mesh.positions[Int(mesh.indices[t * 3 + 2])]) / 3
        }
        // Most of a large scan is nowhere near the new part: a coarse grid rules that out cheaply.
        // In the fine grid each cell remembers where the newer mesh's triangles in it lie on
        // average, so "covered" means the newer surface really is at that spot, not merely
        // somewhere in a neighbouring cell: triangles that only sit beside the new part stay,
        // and no gap opens along the join.
        let coarseSize: Float = 0.5
        var fine: [SIMD3<Int32>: SIMD4<Float>] = [:], coarse = Set<SIMD3<Int32>>()
        fine.reserveCapacity(newer.triangleCount / 2)
        for t in 0..<newer.triangleCount {
            let m = middle(newer, t)
            fine[key(m, reach), default: .zero] += SIMD4(m, 1)
            let c = key(m, coarseSize)
            if !coarse.contains(c) {
                for dz in Int32(-1)...1 { for dy in Int32(-1)...1 { for dx in Int32(-1)...1 { coarse.insert(c &+ SIMD3(dx, dy, dz)) } } }
            }
        }
        var keptTriangles: [UInt32] = []
        keptTriangles.reserveCapacity(earlier.indices.count)
        for t in 0..<earlier.triangleCount {
            let m = middle(earlier, t)
            var covered = false
            if coarse.contains(key(m, coarseSize)) {
                let c = key(m, reach)
                search: for dz in Int32(-1)...1 { for dy in Int32(-1)...1 { for dx in Int32(-1)...1 {
                    guard let sum = fine[c &+ SIMD3(dx, dy, dz)] else { continue }
                    if simd_distance(SIMD3(sum.x, sum.y, sum.z) / sum.w, m) < reach { covered = true; break search }
                } } }
            }
            if !covered { keptTriangles.append(contentsOf: earlier.indices[(t * 3)..<(t * 3 + 3)]) }
        }
        guard keptTriangles.count < earlier.indices.count else { return earlier }

        // Renumber the points that are still used.
        var renumbered = [UInt32](repeating: .max, count: earlier.vertexCount)
        var out = MeshData()
        let normals = earlier.hasNormals, colours = earlier.hasColors
        for index in keptTriangles {
            if renumbered[Int(index)] == .max {
                renumbered[Int(index)] = UInt32(out.positions.count)
                out.positions.append(earlier.positions[Int(index)])
                if normals { out.normals.append(earlier.normals[Int(index)]) }
                if colours { out.colors.append(earlier.colors[Int(index)]) }
            }
            out.indices.append(renumbered[Int(index)])
        }
        return out
    }

    /// The whole scan so far as one coloured mesh, in the coordinates it was scanned in.
    ///
    /// The newer mesh is coloured from the small pictures taken since the pause. Where none
    /// of those saw one of its points (an area scanned before the pause and merely meshed
    /// again), the point takes the colour the earlier mesh had there.
    /// - Parameter earlier: what was scanned before the pause, already coloured; nil for a scan that was never paused.
    static func whole(earlier: MeshData?, newer live: MeshData, keyframes: [VertexColorizer.Keyframe]) -> MeshData {
        var newer = live
        newer.sanitize()
        if !newer.isEmpty, !newer.hasNormals { newer.recomputeNormals() }
        let unseen = MeshData.defaultColor
        if !newer.isEmpty, !keyframes.isEmpty {
            newer.colors = VertexColorizer.colorize(positions: newer.positions, normals: newer.normals, keyframes: keyframes, fallback: unseen)
        }
        guard var earlier, !earlier.isEmpty else { return newer }
        guard !newer.isEmpty else { return earlier }

        if earlier.hasColors {
            if !newer.hasColors { newer.colors = [SIMD3<Float>](repeating: unseen, count: newer.vertexCount) }
            // The earlier mesh's colour near each place, to hand on to the newer mesh.
            let size: Float = 0.08
            func key(_ p: SIMD3<Float>) -> SIMD3<Int32> {
                SIMD3(Int32((p.x / size).rounded(.down)), Int32((p.y / size).rounded(.down)), Int32((p.z / size).rounded(.down)))
            }
            var nearby: [SIMD3<Int32>: SIMD4<Float>] = [:]
            if newer.colors.contains(unseen) {
                nearby.reserveCapacity(earlier.vertexCount / 2)
                for i in 0..<earlier.vertexCount { nearby[key(earlier.positions[i]), default: .zero] += SIMD4(earlier.colors[i], 1) }
                for i in 0..<newer.vertexCount where newer.colors[i] == unseen {
                    if let sum = nearby[key(newer.positions[i])], sum.w > 0 { newer.colors[i] = SIMD3(sum.x, sum.y, sum.z) / sum.w }
                }
            }
        }
        earlier = uncovered(earlier, by: newer)
        earlier.append(newer)
        return earlier
    }
}
