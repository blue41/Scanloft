import Foundation
import simd

/// A plain triangle mesh: the common currency between capture, storage, viewing and export.
/// Positions are in metres, colours are sRGB-encoded RGB in 0...1.
struct MeshData: Equatable {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var colors: [SIMD3<Float>] = []
    var indices: [UInt32] = []

    static let defaultColor = SIMD3<Float>(0.78, 0.76, 0.72)

    static func srgbToLinear(_ v: Float) -> Float {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    static func linearToSRGB(_ v: Float) -> Float {
        v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    var vertexCount: Int { positions.count }
    var triangleCount: Int { indices.count / 3 }
    var hasNormals: Bool { !positions.isEmpty && normals.count == positions.count }
    var hasColors: Bool { !positions.isEmpty && colors.count == positions.count }
    var isEmpty: Bool { positions.isEmpty || indices.count < 3 }

    struct Bounds: Equatable {
        var min: SIMD3<Float>
        var max: SIMD3<Float>
        var size: SIMD3<Float> { max - min }
        var center: SIMD3<Float> { (min + max) / 2 }
    }

    var bounds: Bounds? {
        guard var lo = positions.first else { return nil }
        var hi = lo
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return Bounds(min: lo, max: hi)
    }

    /// Total area of all triangles, in square metres.
    var surfaceArea: Float {
        var area: Float = 0
        var i = 0
        while i + 2 < indices.count {
            let a = positions[Int(indices[i])]
            let b = positions[Int(indices[i + 1])]
            let c = positions[Int(indices[i + 2])]
            area += simd_length(simd_cross(b - a, c - a)) * 0.5
            i += 3
        }
        return area
    }

    /// Appends another mesh, transforming it into this mesh's space.
    mutating func append(_ other: MeshData, transform: simd_float4x4 = matrix_identity_float4x4) {
        guard !other.positions.isEmpty else { return }
        let hadColors = hasColors || positions.isEmpty
        let hadNormals = hasNormals || positions.isEmpty
        let base = UInt32(positions.count)

        // Keep the optional channels consistent across the merged mesh.
        if other.hasColors && !hadColors {
            colors = Array(repeating: MeshData.defaultColor, count: positions.count)
        }
        let keepColors = other.hasColors || (hasColors && !positions.isEmpty)
        let keepNormals = other.hasNormals && hadNormals

        let rotation = simd_float3x3(
            SIMD3(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
            SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
            SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))

        positions.reserveCapacity(positions.count + other.positions.count)
        for p in other.positions {
            let w = transform * SIMD4<Float>(p.x, p.y, p.z, 1)
            positions.append(SIMD3(w.x, w.y, w.z))
        }
        if keepNormals {
            for n in other.normals {
                let r = rotation * n
                let len = simd_length(r)
                normals.append(len > 0 ? r / len : SIMD3(0, 1, 0))
            }
        } else {
            normals = []
        }
        if keepColors {
            if other.hasColors {
                colors.append(contentsOf: other.colors)
            } else {
                colors.append(contentsOf: repeatElement(MeshData.defaultColor, count: other.positions.count))
            }
        }
        indices.append(contentsOf: other.indices.map { $0 + base })
    }

    /// Rebuilds smooth, area-weighted vertex normals from the triangle winding.
    /// Splits every triangle into four by adding a point at the middle of each edge. Points on
    /// a shared edge are shared, so the surface stays closed and its shape does not change.
    /// More points means colour can be recorded in finer detail. Existing colours are dropped.
    func subdivided() -> MeshData {
        var out = MeshData()
        out.positions = positions
        out.normals = hasNormals ? normals : []
        out.indices.reserveCapacity(indices.count * 4)
        var midpoints: [UInt64: UInt32] = [:]
        midpoints.reserveCapacity(indices.count * 2)
        let keepNormals = hasNormals

        func midpoint(_ a: UInt32, _ b: UInt32) -> UInt32 {
            let key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
            if let existing = midpoints[key] { return existing }
            let index = UInt32(out.positions.count)
            out.positions.append((positions[Int(a)] + positions[Int(b)]) / 2)
            if keepNormals {
                let sum = normals[Int(a)] + normals[Int(b)]
                out.normals.append(simd_length_squared(sum) > 1e-12 ? simd_normalize(sum) : normals[Int(a)])
            }
            midpoints[key] = index
            return index
        }
        for t in stride(from: 0, to: indices.count - 2, by: 3) {
            let a = indices[t], b = indices[t + 1], c = indices[t + 2]
            let ab = midpoint(a, b), bc = midpoint(b, c), ca = midpoint(c, a)
            out.indices.append(contentsOf: [a, ab, ca, ab, b, bc, ca, bc, c, ab, bc, ca])
        }
        return out
    }

    /// Subdivides as many times as fits in `maxTriangles` (at most `maxLevels` times).
    func subdivided(maxTriangles: Int, maxLevels: Int = 2) -> MeshData {
        var mesh = self
        var levels = 0
        while levels < maxLevels, mesh.triangleCount > 0, mesh.triangleCount * 4 <= maxTriangles {
            mesh = mesh.subdivided()
            levels += 1
        }
        return mesh
    }

    mutating func recomputeNormals() {
        var acc = [SIMD3<Float>](repeating: .zero, count: positions.count)
        var i = 0
        while i + 2 < indices.count {
            let ia = Int(indices[i]), ib = Int(indices[i + 1]), ic = Int(indices[i + 2])
            let n = simd_cross(positions[ib] - positions[ia], positions[ic] - positions[ia])
            acc[ia] += n
            acc[ib] += n
            acc[ic] += n
            i += 3
        }
        normals = acc.map { v in
            let len = simd_length(v)
            return len > 1e-12 ? v / len : SIMD3<Float>(0, 1, 0)
        }
    }

    mutating func translate(by offset: SIMD3<Float>) {
        for i in positions.indices { positions[i] += offset }
    }

    /// Moves the mesh so it sits on the ground plane, centred on the vertical axis.
    mutating func recenterOnGround() {
        guard let b = bounds else { return }
        translate(by: SIMD3(-b.center.x, -b.min.y, -b.center.z))
    }

    /// Drops triangles that reference missing vertices or have no area.
    mutating func sanitize() {
        let n = UInt32(positions.count)
        var kept: [UInt32] = []
        kept.reserveCapacity(indices.count)
        var i = 0
        while i + 2 < indices.count {
            let a = indices[i], b = indices[i + 1], c = indices[i + 2]
            if a < n, b < n, c < n, a != b, b != c, a != c {
                kept.append(a)
                kept.append(b)
                kept.append(c)
            }
            i += 3
        }
        indices = kept
    }
}

/// Reads tightly or loosely packed vertex/index data out of raw buffers
/// (Metal buffers from ARKit, SceneKit geometry sources, ...).
enum MeshBufferReader {
    static func vec3(_ pointer: UnsafeRawPointer, count: Int, stride: Int) -> [SIMD3<Float>] {
        var out = [SIMD3<Float>]()
        out.reserveCapacity(count)
        for i in 0..<count {
            let p = pointer.advanced(by: i * stride)
            let x = p.loadUnaligned(as: Float.self)
            let y = p.loadUnaligned(fromByteOffset: 4, as: Float.self)
            let z = p.loadUnaligned(fromByteOffset: 8, as: Float.self)
            out.append(SIMD3(x, y, z))
        }
        return out
    }

    static func indices(_ pointer: UnsafeRawPointer, count: Int, bytesPerIndex: Int) -> [UInt32] {
        var out = [UInt32]()
        out.reserveCapacity(count)
        for i in 0..<count {
            let p = pointer.advanced(by: i * bytesPerIndex)
            switch bytesPerIndex {
            case 1: out.append(UInt32(p.loadUnaligned(as: UInt8.self)))
            case 2: out.append(UInt32(p.loadUnaligned(as: UInt16.self)))
            default: out.append(p.loadUnaligned(as: UInt32.self))
            }
        }
        return out
    }
}
