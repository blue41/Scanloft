import Foundation
import simd

/// The outline of a photographed object as a grid of cells. Row 0 is the top of the photo.
/// Saved with a placed item, so the same solid can be rebuilt on the phone and for the web viewer.
struct PhotoShape: Codable, Equatable {
    var columns: Int
    var rows: Int
    /// One bit per cell, row by row, most significant bit first.
    var bits: Data

    /// The most cells along the longer side of a shape.
    static let maxCells = 128

    init(columns: Int, rows: Int, cells: [Bool]) {
        precondition(columns >= 1 && rows >= 1 && cells.count == columns * rows)
        self.columns = columns
        self.rows = rows
        var bytes = [UInt8](repeating: 0, count: (cells.count + 7) / 8)
        for (i, filled) in cells.enumerated() where filled { bytes[i / 8] |= 0x80 >> UInt8(i % 8) }
        bits = Data(bytes)
    }

    /// The whole photo, with nothing cut away.
    static let whole = PhotoShape(columns: 1, rows: 1, cells: [true])

    /// False for anything that could not have been written by this app (a damaged file).
    var isValid: Bool {
        columns >= 1 && rows >= 1 && columns <= 1024 && rows <= 1024 && bits.count == (columns * rows + 7) / 8
    }

    var cells: [Bool] {
        guard isValid else { return [] }
        let bytes = [UInt8](bits)
        return (0..<columns * rows).map { bytes[$0 / 8] & (0x80 >> UInt8($0 % 8)) != 0 }
    }

    var filledCount: Int { cells.reduce(0) { $0 + ($1 ? 1 : 0) } }
}

/// A triangle mesh with texture coordinates. (0, 0) is the top-left of the texture.
struct TexturedMesh: Equatable {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var indices: [UInt32] = []

    var triangleCount: Int { indices.count / 3 }

    var bounds: MeshData.Bounds? {
        guard var lo = positions.first else { return nil }
        var hi = lo
        for p in positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return MeshData.Bounds(min: lo, max: hi)
    }

    /// The enclosed volume; positive when every triangle faces outward.
    var signedVolume: Float {
        var total: Float = 0
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = positions[Int(indices[t])], b = positions[Int(indices[t + 1])], c = positions[Int(indices[t + 2])]
            total += simd_dot(a, simd_cross(b, c)) / 6
        }
        return total
    }

    /// Adds a flat four-cornered face, winding it so it faces along `normal`.
    mutating func addQuad(_ corners: [SIMD3<Float>], uvs quadUVs: [SIMD2<Float>], normal: SIMD3<Float>) {
        let base = UInt32(positions.count)
        positions.append(contentsOf: corners)
        normals.append(contentsOf: [SIMD3<Float>](repeating: normal, count: 4))
        uvs.append(contentsOf: quadUVs)
        let facing = simd_dot(simd_cross(corners[1] - corners[0], corners[2] - corners[0]), normal) > 0
        for i in facing ? [0, 1, 2, 0, 2, 3] : [0, 2, 1, 0, 3, 2] { indices.append(base + UInt32(i)) }
    }

    /// For the web viewer: two little-endian UInt32 counts (vertices, indices), then every
    /// position, every normal, every texture coordinate (Float32) and every index (UInt32).
    var binaryData: Data {
        var data = Data()
        func append<T>(_ values: [T]) { values.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: $0.baseAddress, count: $0.count)) } }
        append([UInt32(positions.count).littleEndian, UInt32(indices.count).littleEndian])
        append(positions.flatMap { [$0.x, $0.y, $0.z] })
        append(normals.flatMap { [$0.x, $0.y, $0.z] })
        append(uvs.flatMap { [$0.x, $0.y] })
        append(indices.map(\.littleEndian))
        return data
    }
}

/// Turns a photo's outline into a solid: the outline is pushed straight back to the given
/// depth, the photo covers the front, and the same picture shows through on the back.
enum PhotoExtruder {
    /// - Parameter size: real width (x), height (y) and depth (z) in metres. The solid fills
    ///   exactly this box: x from −width/2 to width/2, y from 0 to height, z from −depth/2 to depth/2.
    static func mesh(shape: PhotoShape, size: SIMD3<Float>) -> TexturedMesh {
        var cells = shape.cells
        var columns = shape.columns, rows = shape.rows
        if cells.isEmpty || !cells.contains(true) {
            // A damaged or empty outline still gives something to see and move: a plain box.
            cells = [true]; columns = 1; rows = 1
        }
        func filled(_ c: Int, _ r: Int) -> Bool { c >= 0 && r >= 0 && c < columns && r < rows && cells[r * columns + c] }

        // The outline's own extent maps onto the requested size, so empty margins never shrink the solid.
        var c0 = columns, c1 = -1, r0 = rows, r1 = -1
        for r in 0..<rows { for c in 0..<columns where filled(c, r) {
            c0 = min(c0, c); c1 = max(c1, c); r0 = min(r0, r); r1 = max(r1, r)
        } }
        let front = size.z / 2, back = -size.z / 2
        func x(_ c: Int) -> Float { -size.x / 2 + Float(c - c0) / Float(c1 + 1 - c0) * size.x }
        func y(_ r: Int) -> Float { size.y - Float(r - r0) / Float(r1 + 1 - r0) * size.y }
        func u(_ c: Float) -> Float { c / Float(columns) }
        func v(_ r: Float) -> Float { r / Float(rows) }

        var mesh = TexturedMesh()

        // Front and back: runs of filled cells, merged down the rows into as few rectangles as possible.
        struct Run: Hashable { var from: Int; var to: Int }
        var open: [Run: Int] = [:]
        for r in r0...(r1 + 1) {
            var runs: [Run] = []
            if r <= r1 {
                var c = c0
                while c <= c1 {
                    guard filled(c, r) else { c += 1; continue }
                    let start = c
                    while c <= c1, filled(c, r) { c += 1 }
                    runs.append(Run(from: start, to: c))
                }
            }
            for (run, start) in open where !runs.contains(run) {
                open[run] = nil
                let xs = (x(run.from), x(run.to)), ys = (y(start), y(r))
                let us = (u(Float(run.from)), u(Float(run.to))), vs = (v(Float(start)), v(Float(r)))
                let uvs = [SIMD2(us.0, vs.0), SIMD2(us.1, vs.0), SIMD2(us.1, vs.1), SIMD2(us.0, vs.1)]
                for (z, normal) in [(front, SIMD3<Float>(0, 0, 1)), (back, SIMD3<Float>(0, 0, -1))] {
                    mesh.addQuad([SIMD3(xs.0, ys.0, z), SIMD3(xs.1, ys.0, z), SIMD3(xs.1, ys.1, z), SIMD3(xs.0, ys.1, z)],
                                 uvs: uvs, normal: normal)
                }
            }
            for run in runs where open[run] == nil { open[run] = r }
        }

        // Sides: wherever a filled cell meets an empty one. Each wall takes its colour from the
        // row or column of the photo just inside the edge.
        for b in r0...(r1 + 1) {
            var c = c0
            while c <= c1 {
                let above = filled(c, b - 1), below = filled(c, b)
                guard above != below else { c += 1; continue }
                let start = c
                while c <= c1, filled(c, b - 1) == above, filled(c, b) == below { c += 1 }
                let row = below ? Float(b) + 0.5 : Float(b) - 0.5
                let uvs = [SIMD2(u(Float(start)), v(row)), SIMD2(u(Float(c)), v(row)), SIMD2(u(Float(c)), v(row)), SIMD2(u(Float(start)), v(row))]
                mesh.addQuad([SIMD3(x(start), y(b), front), SIMD3(x(c), y(b), front), SIMD3(x(c), y(b), back), SIMD3(x(start), y(b), back)],
                             uvs: uvs, normal: SIMD3(0, below ? 1 : -1, 0))
            }
        }
        for b in c0...(c1 + 1) {
            var r = r0
            while r <= r1 {
                let left = filled(b - 1, r), right = filled(b, r)
                guard left != right else { r += 1; continue }
                let start = r
                while r <= r1, filled(b - 1, r) == left, filled(b, r) == right { r += 1 }
                let column = right ? Float(b) + 0.5 : Float(b) - 0.5
                let uvs = [SIMD2(u(column), v(Float(start))), SIMD2(u(column), v(Float(r))), SIMD2(u(column), v(Float(r))), SIMD2(u(column), v(Float(start)))]
                mesh.addQuad([SIMD3(x(b), y(start), front), SIMD3(x(b), y(r), front), SIMD3(x(b), y(r), back), SIMD3(x(b), y(start), back)],
                             uvs: uvs, normal: SIMD3(right ? -1 : 1, 0, 0))
            }
        }
        return mesh
    }
}
