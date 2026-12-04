import Foundation

/// How a capture was produced.
enum CaptureKind: String, Codable, CaseIterable {
    case lidar, photo, room, sample

    var label: String {
        switch self {
        case .lidar: return "LiDAR"
        case .photo: return "Photo"
        case .room: return "Room"
        case .sample: return "Demo"
        }
    }

    var symbol: String {
        switch self {
        case .lidar: return "dot.viewfinder"
        case .photo: return "camera.aperture"
        case .room: return "square.split.bottomrightquarter"
        case .sample: return "sparkles"
        }
    }
}

/// One saved 3D capture. The model itself lives on disk next to this record.
struct Capture: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var createdAt: Date
    var kind: CaptureKind
    /// File name of the model inside the capture's folder (`model.ply` or `model.usdz`).
    var modelFile: String
    var vertexCount: Int
    var triangleCount: Int
    /// Bounding-box size in metres (x, y, z).
    var size: [Float]
    var byteCount: Int64
}
