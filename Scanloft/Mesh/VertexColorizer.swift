import Foundation
import simd

/// Paints mesh vertices by projecting them into camera keyframes recorded during a scan.
/// Works on plain arrays so the projection maths can be tested without a device.
enum VertexColorizer {
    struct Keyframe {
        var width: Int
        var height: Int
        /// Row-major RGBA8, top row first.
        var rgba: [UInt8]
        /// Pinhole intrinsics for this image size (fx, fy on the diagonal; cx, cy in column 2).
        var intrinsics: simd_float3x3
        /// Camera-to-world transform. Camera space follows ARKit: +X right, +Y up, looking down −Z.
        var cameraTransform: simd_float4x4
    }

    /// How strongly the best view of a point outweighs the others. Averaging every frame
    /// that saw a point blurs it, because no two frames line up exactly; raising each
    /// frame's weight to this power lets the closest, most head-on frame decide the colour
    /// while near-equal frames still blend, which avoids hard seams.
    static let sharpness: Float = 6

    /// Returns one colour per vertex. Vertices no keyframe saw get `fallback`.
    static func colorize(positions: [SIMD3<Float>], normals: [SIMD3<Float>], keyframes: [Keyframe],
                         fallback: SIMD3<Float> = MeshData.defaultColor) -> [SIMD3<Float>] {
        guard !keyframes.isEmpty else { return Array(repeating: fallback, count: positions.count) }
        let views = keyframes.map { ($0, $0.cameraTransform.inverse, origin($0.cameraTransform)) }
        let useNormals = normals.count == positions.count
        var out = [SIMD3<Float>](repeating: fallback, count: positions.count)

        func color(of i: Int) -> SIMD3<Float>? {
            let p = positions[i]
            var sum = SIMD3<Float>.zero
            var weightSum: Float = 0
            for (frame, worldToCamera, eye) in views {
                let pc = worldToCamera * SIMD4<Float>(p.x, p.y, p.z, 1)
                let depth = -pc.z
                guard depth > 0.05 else { continue }
                let fx = frame.intrinsics.columns.0.x, fy = frame.intrinsics.columns.1.y
                let cx = frame.intrinsics.columns.2.x, cy = frame.intrinsics.columns.2.y
                let u = fx * pc.x / depth + cx
                let v = fy * (-pc.y) / depth + cy
                // Stay a little inside the frame, where lens distortion is lowest.
                guard u >= 1, v >= 1, u < Float(frame.width - 1), v < Float(frame.height - 1) else { continue }

                var facing: Float = 1
                if useNormals {
                    let toEye = simd_normalize(eye - p)
                    facing = simd_dot(normals[i], toEye)
                    guard facing > 0.1 else { continue }
                }
                let weight = pow(facing / (depth * depth), sharpness)
                guard weight > 0, weight.isFinite else { continue }
                sum += sample(frame, u: u, v: v) * weight
                weightSum += weight
            }
            return weightSum > 0 ? sum / weightSum : nil
        }

        // Each vertex is independent, so the work is spread over every core.
        let chunk = 4096
        let chunks = (positions.count + chunk - 1) / chunk
        out.withUnsafeMutableBufferPointer { buffer in
            let base = UnsafeMutableColors(pointer: buffer.baseAddress)
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                for i in (c * chunk)..<min(positions.count, (c + 1) * chunk) {
                    if let value = color(of: i) { base.pointer?[i] = value }
                }
            }
        }
        return out
    }

    /// Lets the parallel loop write to separate elements of one array.
    private struct UnsafeMutableColors: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<SIMD3<Float>>?
    }

    private static func origin(_ m: simd_float4x4) -> SIMD3<Float> {
        SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }

    /// Reads the image at a sub-pixel position, blending the four pixels around it.
    private static func sample(_ frame: Keyframe, u: Float, v: Float) -> SIMD3<Float> {
        let x = min(Float(frame.width - 1), max(0, u - 0.5)), y = min(Float(frame.height - 1), max(0, v - 0.5))
        let x0 = Int(x), y0 = Int(y)
        let x1 = min(frame.width - 1, x0 + 1), y1 = min(frame.height - 1, y0 + 1)
        let tx = x - Float(x0), ty = y - Float(y0)
        func pixel(_ px: Int, _ py: Int) -> SIMD3<Float> {
            let o = (py * frame.width + px) * 4
            return SIMD3(Float(frame.rgba[o]), Float(frame.rgba[o + 1]), Float(frame.rgba[o + 2]))
        }
        let top = pixel(x0, y0) * (1 - tx) + pixel(x1, y0) * tx
        let bottom = pixel(x0, y1) * (1 - tx) + pixel(x1, y1) * tx
        return (top * (1 - ty) + bottom * ty) / 255
    }
}

/// Decides which camera frames to keep for colouring while staying inside a memory budget.
/// A long sweep (a garden, a building front) would otherwise fill the budget early and
/// leave everything scanned afterwards grey; instead, older frames are thinned out and
/// the spacing between new ones widens.
struct KeyframeBudget {
    static let maxDistance: Float = 2
    let limit: Int
    private(set) var minDistance: Float
    /// A new frame is also wanted once the camera has turned so far that the old and new
    /// viewing directions agree less than this (their dot product).
    let turnDot: Float

    init(limit: Int, minDistance: Float = 0.2, turnDot: Float = 0.94) {
        self.limit = max(2, limit)
        self.minDistance = minDistance
        self.turnDot = turnDot
    }

    /// Whether the camera has moved or turned enough since the last kept frame.
    func wants(moved: Float, facingDot: Float) -> Bool {
        moved > minDistance || facingDot < turnDot
    }

    /// Call after adding a frame. When the budget is full, drops every other frame and
    /// returns the ones dropped.
    @discardableResult
    mutating func trim<Frame>(_ frames: inout [Frame]) -> [Frame] {
        guard frames.count >= limit else { return [] }
        let dropped = frames.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        frames = frames.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
        // Widen the spacing, but not without limit: turning on the spot also adds frames.
        minDistance = min(minDistance * 2, Self.maxDistance)
        return dropped
    }
}
