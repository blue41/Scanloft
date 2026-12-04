import ARKit
import RealityKit
import RoomPlan
import SwiftUI

/// The three ways of capturing, and whether this device can do each.
enum CaptureMode: String, Identifiable, CaseIterable {
    case lidar, photo, room, measure

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lidar: return "LiDAR Scan"
        case .photo: return "Photo Mode"
        case .room: return "Room Mode"
        case .measure: return "Live Measure"
        }
    }

    var subtitle: String {
        switch self {
        case .lidar: return "Sweep the phone around to mesh a space. Indoors or outdoors, at close range."
        case .photo: return "Circle an object to rebuild it with full texture. Indoors or outdoors."
        case .room: return "Walk an indoor room to get a clean, dimensioned floor-plan model."
        case .measure: return "Point the camera and tap to measure in real time. Indoors or outdoors."
        }
    }

    var symbol: String {
        switch self {
        case .lidar: return CaptureKind.lidar.symbol
        case .photo: return CaptureKind.photo.symbol
        case .room: return CaptureKind.room.symbol
        case .measure: return "ruler"
        }
    }

    @MainActor
    var isSupported: Bool {
        switch self {
        case .lidar: return ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        case .photo: return ObjectCaptureSession.isSupported
        case .room: return RoomCaptureSession.isSupported
        // The camera ruler only needs ordinary AR tracking, not LiDAR.
        case .measure: return ARWorldTrackingConfiguration.isSupported
        }
    }

    /// Shown in place of the subtitle when this device cannot run the mode.
    var requirement: String {
        switch self {
        case .lidar, .photo, .room: return "Needs an iPhone or iPad Pro with LiDAR"
        case .measure: return "Needs a device with a camera and AR tracking"
        }
    }
}
