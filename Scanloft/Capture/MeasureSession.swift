import Foundation
import simd

/// The state of a live camera measurement: the points dropped so far and the point
/// currently under the crosshair. Pure data and arithmetic, so it can be unit-tested;
/// positions are world-space metres supplied by ARKit.
struct MeasureSession: Equatable {
    static let maxPoints = 50

    private(set) var points: [SIMD3<Float>] = []
    /// Where the crosshair currently meets a real surface, if it does.
    var live: SIMD3<Float>?

    var canAddPoint: Bool { live != nil && points.count < Self.maxPoints }

    /// Length of each completed segment, in the order the points were placed.
    var segmentLengths: [Float] {
        guard points.count > 1 else { return [] }
        return (1..<points.count).map { simd_distance(points[$0 - 1], points[$0]) }
    }

    /// Sum of all completed segments.
    var total: Float { segmentLengths.reduce(0, +) }

    /// Distance from the last placed point to the crosshair: the number that changes live.
    var liveDistance: Float? {
        guard let last = points.last, let live else { return nil }
        return simd_distance(last, live)
    }

    /// Drops a point where the crosshair is. Returns false when there is no surface or no room.
    @discardableResult
    mutating func addLivePoint() -> Bool {
        guard canAddPoint, let live else { return false }
        points.append(live)
        return true
    }

    mutating func undo() {
        if !points.isEmpty { points.removeLast() }
    }

    mutating func clear() {
        points.removeAll()
    }

    /// Follows a tracking correction: ARKit refines anchor positions as it learns the room.
    mutating func move(_ index: Int, to position: SIMD3<Float>) {
        guard points.indices.contains(index) else { return }
        points[index] = position
    }

    /// Whether a world point is in front of the camera (ARKit cameras look down their −Z axis).
    /// Points behind the camera must not be drawn: projecting them gives mirrored positions.
    static func isInFront(_ point: SIMD3<Float>, of cameraTransform: simd_float4x4) -> Bool {
        let local = cameraTransform.inverse * SIMD4<Float>(point.x, point.y, point.z, 1)
        return local.z < -0.01
    }
}
