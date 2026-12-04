import Foundation
import simd

/// Where the viewer's camera is and which way it faces, with the moves a finger can make.
/// Plain maths, so it can be tested without a screen. The camera never rolls: the horizon
/// stays level however it is moved.
struct CameraRig: Equatable {
    /// The camera's position.
    var eye: SIMD3<Float>
    /// Heading: the compass direction from the pivot back to the eye, in radians.
    var yaw: Float
    /// Tilt: how far above (+) or below (−) the pivot the eye sits, in radians.
    var pitch: Float
    /// How far in front of the eye the point it turns about lies.
    var pivotDistance: Float

    /// Short of straight up or down, where "level horizon" stops meaning anything.
    static let maxPitch: Float = 1.45

    /// Unit vector from the pivot toward the eye.
    var back: SIMD3<Float> { SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)) }
    var forward: SIMD3<Float> { -back }
    var right: SIMD3<Float> { SIMD3(cos(yaw), 0, -sin(yaw)) }
    var up: SIMD3<Float> { simd_cross(back, right) }
    var pivot: SIMD3<Float> { eye + forward * pivotDistance }

    /// Camera-to-world transform (the camera looks down its own −Z, as SceneKit's does).
    var transform: simd_float4x4 {
        simd_float4x4(columns: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(eye, 1)))
    }

    init(eye: SIMD3<Float>, yaw: Float, pitch: Float, pivotDistance: Float) {
        self.eye = eye
        self.yaw = yaw
        self.pitch = min(Self.maxPitch, max(-Self.maxPitch, pitch))
        self.pivotDistance = pivotDistance
    }

    /// A camera at `eye` looking at `target`.
    init(eye: SIMD3<Float>, lookingAt target: SIMD3<Float>) {
        let offset = eye - target
        let distance = max(simd_length(offset), 1e-4)
        let direction = offset / distance
        self.init(eye: eye, yaw: atan2(direction.x, direction.z), pitch: asin(min(1, max(-1, direction.y))), pivotDistance: distance)
    }

    /// The rig matching an existing camera transform, turning about a point `pivotDistance` ahead.
    init(transform: simd_float4x4, pivotDistance: Float) {
        let back = simd_normalize(SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))
        self.init(eye: SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z),
                  yaw: atan2(back.x, back.z), pitch: asin(min(1, max(-1, back.y))), pivotDistance: pivotDistance)
    }

    /// Swings the camera around the pivot, which stays where it is on screen.
    mutating func turn(yaw deltaYaw: Float, pitch deltaPitch: Float) {
        let fixed = pivot
        yaw += deltaYaw
        pitch = min(Self.maxPitch, max(-Self.maxPitch, pitch + deltaPitch))
        eye = fixed + back * pivotDistance
    }

    /// Turns the camera on the spot, like turning your head.
    mutating func look(yaw deltaYaw: Float, pitch deltaPitch: Float) {
        yaw += deltaYaw
        pitch = min(Self.maxPitch, max(-Self.maxPitch, pitch + deltaPitch))
    }

    /// Moves sideways and up or down without turning.
    mutating func slide(right metresRight: Float, up metresUp: Float) {
        eye += right * metresRight + up * metresUp
    }

    /// Moves forward (or back, when negative). The pivot stays put until the camera gets
    /// within `closest` of it; after that it is pushed ahead, so the camera can carry on
    /// through a doorway or a wall instead of stopping.
    mutating func advance(_ metres: Float, closest: Float) {
        eye += forward * metres
        pivotDistance = max(closest, pivotDistance - metres)
    }

    /// Faces `point` and makes it the new pivot.
    mutating func aim(at point: SIMD3<Float>) {
        self = CameraRig(eye: eye, lookingAt: point)
    }

    /// Keeps the camera within `limit` of `center`, so the model can always be found again.
    mutating func confine(to center: SIMD3<Float>, limit: Float) {
        let offset = eye - center
        let distance = simd_length(offset)
        if distance > limit { eye = center + offset / distance * limit }
    }
}
