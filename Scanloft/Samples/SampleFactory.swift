import Foundation
import simd

/// Procedurally generated stand-in scans. They run through exactly the same storage,
/// viewer and export pipeline as real captures, which makes the app usable in the
/// simulator and on devices without LiDAR.
enum SampleFactory {
    struct Sample {
        let name: String
        let mesh: MeshData
        var roomSummary: RoomSummary?
    }

    static let count = 3

    static func sample(_ index: Int) -> Sample {
        switch ((index % count) + count) % count {
        case 0: return Sample(name: "Mossy Boulder", mesh: boulder())
        case 1: return Sample(name: "Glazed Vase", mesh: vase())
        default: return Sample(name: "Studio Corner", mesh: room(), roomSummary: roomSummary())
        }
    }

    // MARK: Builder

    private struct Builder {
        var mesh = MeshData()

        @discardableResult
        mutating func vertex(_ p: SIMD3<Float>, _ c: SIMD3<Float>) -> UInt32 {
            mesh.positions.append(p)
            mesh.colors.append(simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 1)))
            return UInt32(mesh.positions.count - 1)
        }

        /// Adds a triangle wound so its front face points along `facing`.
        mutating func triangle(_ a: UInt32, _ b: UInt32, _ c: UInt32, facing: SIMD3<Float>) {
            let pa = mesh.positions[Int(a)], pb = mesh.positions[Int(b)], pc = mesh.positions[Int(c)]
            let n = simd_cross(pb - pa, pc - pa)
            if simd_dot(n, facing) >= 0 {
                mesh.indices.append(contentsOf: [a, b, c])
            } else {
                mesh.indices.append(contentsOf: [a, c, b])
            }
        }

        /// A subdivided parallelogram; `color` receives the world position of each vertex.
        mutating func quad(origin: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>, cells: Float = 0.12,
                           facing: SIMD3<Float>, color: (SIMD3<Float>) -> SIMD3<Float>) {
            let nu = max(1, Int((simd_length(u) / cells).rounded(.up)))
            let nv = max(1, Int((simd_length(v) / cells).rounded(.up)))
            var grid: [[UInt32]] = []
            for j in 0...nv {
                var row: [UInt32] = []
                for i in 0...nu {
                    let p = origin + u * (Float(i) / Float(nu)) + v * (Float(j) / Float(nv))
                    row.append(vertex(p, color(p)))
                }
                grid.append(row)
            }
            for j in 0..<nv {
                for i in 0..<nu {
                    triangle(grid[j][i], grid[j][i + 1], grid[j + 1][i], facing: facing)
                    triangle(grid[j][i + 1], grid[j + 1][i + 1], grid[j + 1][i], facing: facing)
                }
            }
        }

        mutating func box(min lo: SIMD3<Float>, max hi: SIMD3<Float>, color: @escaping (SIMD3<Float>) -> SIMD3<Float>) {
            let s = hi - lo
            let x = SIMD3<Float>(s.x, 0, 0), y = SIMD3<Float>(0, s.y, 0), z = SIMD3<Float>(0, 0, s.z)
            quad(origin: lo, u: x, v: z, facing: SIMD3(0, -1, 0), color: color)
            quad(origin: lo + y, u: x, v: z, facing: SIMD3(0, 1, 0), color: color)
            quad(origin: lo, u: x, v: y, facing: SIMD3(0, 0, -1), color: color)
            quad(origin: lo + z, u: x, v: y, facing: SIMD3(0, 0, 1), color: color)
            quad(origin: lo, u: z, v: y, facing: SIMD3(-1, 0, 0), color: color)
            quad(origin: lo + x, u: z, v: y, facing: SIMD3(1, 0, 0), color: color)
        }

        func finished() -> MeshData {
            var m = mesh
            m.sanitize()
            m.recomputeNormals()
            return m
        }
    }

    // MARK: Noise

    private static func hash(_ x: Int32, _ y: Int32, _ z: Int32) -> Float {
        var h = UInt32(bitPattern: x) &* 374_761_393 &+ UInt32(bitPattern: y) &* 668_265_263
            &+ UInt32(bitPattern: z) &* 2_147_483_647
        h = (h ^ (h >> 13)) &* 1_274_126_177
        h ^= h >> 16
        return Float(h & 0xFFFFFF) / Float(0xFFFFFF)
    }

    /// Smooth value noise in 0...1.
    static func noise(_ p: SIMD3<Float>) -> Float {
        let f = SIMD3<Float>(floor(p.x), floor(p.y), floor(p.z))
        let i = SIMD3<Int32>(Int32(f.x), Int32(f.y), Int32(f.z))
        var t = p - f
        t = t * t * (SIMD3<Float>(repeating: 3) - 2 * t)
        func lerp(_ a: Float, _ b: Float, _ k: Float) -> Float { a + (b - a) * k }
        func corner(_ dx: Int32, _ dy: Int32, _ dz: Int32) -> Float { hash(i.x &+ dx, i.y &+ dy, i.z &+ dz) }
        let x00 = lerp(corner(0, 0, 0), corner(1, 0, 0), t.x)
        let x10 = lerp(corner(0, 1, 0), corner(1, 1, 0), t.x)
        let x01 = lerp(corner(0, 0, 1), corner(1, 0, 1), t.x)
        let x11 = lerp(corner(0, 1, 1), corner(1, 1, 1), t.x)
        return lerp(lerp(x00, x10, t.y), lerp(x01, x11, t.y), t.z)
    }

    static func fbm(_ p: SIMD3<Float>, octaves: Int = 4) -> Float {
        var sum: Float = 0, amplitude: Float = 0.5, frequency: Float = 1, total: Float = 0
        for _ in 0..<octaves {
            sum += noise(p * frequency) * amplitude
            total += amplitude
            amplitude *= 0.5
            frequency *= 2.03
        }
        return sum / total
    }

    private static func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
        a + (b - a) * max(0, min(1, t))
    }

    // MARK: Boulder

    /// A unit icosphere, subdivided `levels` times.
    static func icosphere(levels: Int) -> (positions: [SIMD3<Float>], indices: [UInt32]) {
        let t: Float = (1 + Float(5).squareRoot()) / 2
        var positions: [SIMD3<Float>] = [
            SIMD3(-1, t, 0), SIMD3(1, t, 0), SIMD3(-1, -t, 0), SIMD3(1, -t, 0),
            SIMD3(0, -1, t), SIMD3(0, 1, t), SIMD3(0, -1, -t), SIMD3(0, 1, -t),
            SIMD3(t, 0, -1), SIMD3(t, 0, 1), SIMD3(-t, 0, -1), SIMD3(-t, 0, 1),
        ].map { simd_normalize($0) }
        var indices: [UInt32] = [
            0, 11, 5, 0, 5, 1, 0, 1, 7, 0, 7, 10, 0, 10, 11,
            1, 5, 9, 5, 11, 4, 11, 10, 2, 10, 7, 6, 7, 1, 8,
            3, 9, 4, 3, 4, 2, 3, 2, 6, 3, 6, 8, 3, 8, 9,
            4, 9, 5, 2, 4, 11, 6, 2, 10, 8, 6, 7, 9, 8, 1,
        ]
        for _ in 0..<levels {
            var cache: [UInt64: UInt32] = [:]
            func midpoint(_ a: UInt32, _ b: UInt32) -> UInt32 {
                let key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
                if let existing = cache[key] { return existing }
                positions.append(simd_normalize((positions[Int(a)] + positions[Int(b)]) / 2))
                let index = UInt32(positions.count - 1)
                cache[key] = index
                return index
            }
            var next: [UInt32] = []
            next.reserveCapacity(indices.count * 4)
            var i = 0
            while i < indices.count {
                let a = indices[i], b = indices[i + 1], c = indices[i + 2]
                let ab = midpoint(a, b), bc = midpoint(b, c), ca = midpoint(c, a)
                next.append(contentsOf: [a, ab, ca, b, bc, ab, c, ca, bc, ab, bc, ca])
                i += 3
            }
            indices = next
        }
        return (positions, indices)
    }

    static func boulder() -> MeshData {
        let sphere = icosphere(levels: 5)
        var builder = Builder()
        let squash = SIMD3<Float>(1.0, 0.68, 0.84)
        for d in sphere.positions {
            let lumps = fbm(d * 1.6 + SIMD3(3.1, 0.7, 5.2), octaves: 5)
            let grit = fbm(d * 9 + SIMD3(11, 4, 2), octaves: 3)
            let radius = 0.26 + 0.2 * lumps + 0.012 * grit
            let p = d * radius * squash
            let stone = mix(SIMD3(0.36, 0.33, 0.31), SIMD3(0.63, 0.6, 0.55), fbm(d * 4.5, octaves: 4) * 1.5 - 0.2)
            let moss = mix(SIMD3(0.22, 0.34, 0.14), SIMD3(0.42, 0.5, 0.2), grit)
            let mossAmount = (d.y - 0.25) * 2.2 + (fbm(d * 3.3 + SIMD3(9, 9, 9)) - 0.5) * 1.8
            builder.vertex(p, mix(stone, moss, mossAmount) * (0.82 + 0.3 * grit))
        }
        // The sphere is star-shaped around the origin, so "outward" is simply the centroid direction.
        var i = 0
        while i < sphere.indices.count {
            let a = sphere.indices[i], b = sphere.indices[i + 1], c = sphere.indices[i + 2]
            let centroid = (builder.mesh.positions[Int(a)] + builder.mesh.positions[Int(b)] + builder.mesh.positions[Int(c)]) / 3
            builder.triangle(a, b, c, facing: centroid)
            i += 3
        }
        var mesh = builder.finished()
        mesh.recenterOnGround()
        return mesh
    }

    // MARK: Vase

    static func vase() -> MeshData {
        var builder = Builder()
        let rings = 96, segments = 120
        let height: Float = 0.42

        func radius(_ t: Float) -> Float {
            // Foot, belly, neck and flared lip.
            let belly = 0.105 * exp(-pow((t - 0.36) / 0.27, 2))
            let neck = -0.018 * exp(-pow((t - 0.8) / 0.09, 2))
            let lip = 0.03 * exp(-pow((t - 1.0) / 0.05, 2))
            return 0.05 + belly + neck + lip
        }

        var grid: [[UInt32]] = []
        for i in 0...rings {
            let t = Float(i) / Float(rings)
            var row: [UInt32] = []
            for j in 0..<segments {
                let angle = Float(j) / Float(segments) * 2 * .pi
                let wobble = 1 + 0.012 * sin(angle * 3 + t * 4)
                let r = radius(t) * wobble
                let p = SIMD3<Float>(cos(angle) * r, t * height, sin(angle) * r)

                let glaze = mix(SIMD3(0.06, 0.25, 0.42), SIMD3(0.16, 0.52, 0.6), fbm(p * 22, octaves: 4) * 1.3)
                let cream = SIMD3<Float>(0.9, 0.86, 0.76)
                let drip = t + 0.07 * sin(angle * 5) + 0.05 * (fbm(SIMD3(cos(angle), sin(angle), 0) * 3) - 0.5)
                var color = mix(cream, glaze, (0.62 - drip) * 14)
                let band = exp(-pow((t - 0.18) / 0.012, 2)) + exp(-pow((t - 0.23) / 0.006, 2))
                color = mix(color, SIMD3(0.75, 0.55, 0.18), band)
                row.append(builder.vertex(p, color * (0.9 + 0.2 * fbm(p * 60, octaves: 2))))
            }
            grid.append(row)
        }
        for i in 0..<rings {
            for j in 0..<segments {
                let j2 = (j + 1) % segments
                let a = grid[i][j], b = grid[i][j2], c = grid[i + 1][j], d = grid[i + 1][j2]
                let mid = (builder.mesh.positions[Int(a)] + builder.mesh.positions[Int(d)]) / 2
                let outward = SIMD3<Float>(mid.x, 0, mid.z)
                builder.triangle(a, b, c, facing: outward)
                builder.triangle(b, d, c, facing: outward)
            }
        }
        // Close the foot so the model is solid from below.
        let foot = builder.vertex(.zero, SIMD3(0.8, 0.76, 0.68))
        for j in 0..<segments {
            builder.triangle(foot, grid[0][j], grid[0][(j + 1) % segments], facing: SIMD3(0, -1, 0))
        }
        return builder.finished()
    }

    // MARK: Room

    private static let roomWidth: Float = 3.6, roomDepth: Float = 3.0, roomWallHeight: Float = 2.4

    /// Dimensions for the demo room, taken from the numbers the generator below uses
    /// (not measured from a scan), in the same shape a Room Mode capture produces.
    static func roomSummary() -> RoomSummary {
        let identity = matrix_identity_float4x4
        // A floor lies in the horizontal plane: local Z points up.
        var flat = matrix_identity_float4x4
        flat.columns.1 = SIMD4(0, 0, 1, 0)
        flat.columns.2 = SIMD4(0, 1, 0, 0)
        // Back wall: centred on the room's far edge, running along X.
        var back = matrix_identity_float4x4
        back.columns.3 = SIMD4(0, roomWallHeight / 2, -roomDepth / 2, 1)
        // Left wall: turned a quarter turn so its length runs along Z.
        var left = matrix_identity_float4x4
        left.columns.0 = SIMD4(0, 0, 1, 0)
        left.columns.2 = SIMD4(-1, 0, 0, 0)
        left.columns.3 = SIMD4(-roomWidth / 2, roomWallHeight / 2, 0, 1)
        return RoomSummarizer.summarize(
            surfaces: [
                .init(kind: .wall, dimensions: SIMD3(roomWidth, roomWallHeight, 0), transform: back),
                .init(kind: .wall, dimensions: SIMD3(roomDepth, roomWallHeight, 0), transform: left),
                .init(kind: .floor, dimensions: SIMD3(roomWidth, roomDepth, 0), transform: flat),
            ],
            objects: [
                .init(label: "Sofa", dimensions: SIMD3(2.26, 0.76, 0.8), transform: identity),
                .init(label: "Table", dimensions: SIMD3(1.0, 0.41, 0.6), transform: identity),
                .init(label: "Storage", dimensions: SIMD3(0.32, 1.7, 1.0), transform: identity),
            ])
    }

    static func room() -> MeshData {
        var builder = Builder()
        let width = roomWidth, depth = roomDepth, wallHeight = roomWallHeight

        // Floor: wooden planks running along X.
        builder.quad(origin: SIMD3(-width / 2, 0, -depth / 2), u: SIMD3(width, 0, 0), v: SIMD3(0, 0, depth),
                     cells: 0.06, facing: SIMD3(0, 1, 0)) { p in
            let plank = floor(p.z / 0.14)
            let tone = hash(Int32(plank), 7, 3)
            let seam: Float = abs(p.z / 0.14 - plank - 0.5) > 0.46 ? 0.72 : 1
            let grain = fbm(SIMD3(p.x * 3, plank * 5, p.z * 40), octaves: 3)
            return mix(SIMD3(0.48, 0.33, 0.2), SIMD3(0.68, 0.5, 0.32), tone * 0.7 + grain * 0.5) * seam
        }

        // Two walls only (back and left), like a scan of a room corner.
        let wall: (SIMD3<Float>) -> SIMD3<Float> = { p in
            let shade = 0.9 + 0.1 * fbm(p * 2.5, octaves: 3)
            let skirting: Float = p.y < 0.09 ? 0.82 : 1
            return SIMD3(0.88, 0.87, 0.83) * shade * skirting
        }
        builder.quad(origin: SIMD3(-width / 2, 0, -depth / 2), u: SIMD3(width, 0, 0), v: SIMD3(0, wallHeight, 0),
                     cells: 0.1, facing: SIMD3(0, 0, 1), color: wall)
        builder.quad(origin: SIMD3(-width / 2, 0, -depth / 2), u: SIMD3(0, 0, depth), v: SIMD3(0, wallHeight, 0),
                     cells: 0.1, facing: SIMD3(1, 0, 0), color: wall)

        // Rug.
        builder.quad(origin: SIMD3(-0.9, 0.012, -0.5), u: SIMD3(1.9, 0, 0), v: SIMD3(0, 0, 1.3),
                     cells: 0.04, facing: SIMD3(0, 1, 0)) { p in
            let stripe = sin(p.x * 26) * sin(p.z * 26) > 0 ? Float(1) : Float(0)
            return mix(SIMD3(0.62, 0.2, 0.18), SIMD3(0.86, 0.74, 0.58), stripe * 0.75 + fbm(p * 30) * 0.25)
        }

        // Sofa against the back wall.
        let fabric: (SIMD3<Float>) -> SIMD3<Float> = { p in
            mix(SIMD3(0.2, 0.34, 0.36), SIMD3(0.3, 0.46, 0.47), fbm(p * 14, octaves: 4))
        }
        builder.box(min: SIMD3(-1.0, 0.1, -1.42), max: SIMD3(0.9, 0.42, -0.62), color: fabric)
        builder.box(min: SIMD3(-1.0, 0.42, -1.42), max: SIMD3(0.9, 0.86, -1.2), color: fabric)
        builder.box(min: SIMD3(-1.18, 0.1, -1.42), max: SIMD3(-1.0, 0.6, -0.62), color: fabric)
        builder.box(min: SIMD3(0.9, 0.1, -1.42), max: SIMD3(1.08, 0.6, -0.62), color: fabric)

        // Coffee table.
        let oak: (SIMD3<Float>) -> SIMD3<Float> = { p in
            mix(SIMD3(0.5, 0.37, 0.24), SIMD3(0.7, 0.56, 0.38), fbm(SIMD3(p.x * 4, p.y * 30, p.z * 30)))
        }
        builder.box(min: SIMD3(-0.5, 0.36, -0.15), max: SIMD3(0.5, 0.41, 0.45), color: oak)
        for (x, z) in [(Float(-0.46), Float(-0.11)), (0.42, -0.11), (-0.46, 0.37), (0.42, 0.37)] {
            builder.box(min: SIMD3(x, 0, z), max: SIMD3(x + 0.04, 0.36, z + 0.04)) { _ in SIMD3(0.16, 0.15, 0.15) }
        }

        // Bookshelf on the left wall with coloured spines.
        builder.box(min: SIMD3(-1.78, 0, 0.2), max: SIMD3(-1.46, 1.7, 1.2)) { p in
            let shelf = floor(p.y / 0.34)
            let spine = hash(Int32(floor(p.z / 0.045)), Int32(shelf), 5)
            let book = mix(SIMD3(0.7, 0.25, 0.2), SIMD3(0.2, 0.35, 0.6), spine)
            let isFront = p.x > -1.465 && p.y - shelf * 0.34 > 0.04
            return isFront ? book * (0.7 + 0.5 * hash(Int32(floor(p.z / 0.045)), 3, 1)) : SIMD3(0.93, 0.92, 0.9)
        }

        // Potted plant in the far-right corner.
        builder.box(min: SIMD3(1.3, 0, -1.3), max: SIMD3(1.6, 0.32, -1.0)) { _ in SIMD3(0.75, 0.42, 0.28) }
        let foliage = icosphere(levels: 3)
        let base = UInt32(builder.mesh.positions.count)
        for d in foliage.positions {
            let r = 0.24 + 0.14 * fbm(d * 3.2 + SIMD3(2, 8, 1), octaves: 4)
            let p = SIMD3<Float>(1.45, 0.72, -1.15) + d * r * SIMD3(1, 1.5, 1)
            builder.vertex(p, mix(SIMD3(0.1, 0.3, 0.12), SIMD3(0.35, 0.58, 0.22), fbm(d * 6)))
        }
        var i = 0
        while i < foliage.indices.count {
            let a = foliage.indices[i] + base, b = foliage.indices[i + 1] + base, c = foliage.indices[i + 2] + base
            let centroid = (builder.mesh.positions[Int(a)] + builder.mesh.positions[Int(b)] + builder.mesh.positions[Int(c)]) / 3
            builder.triangle(a, b, c, facing: centroid - SIMD3(1.45, 0.72, -1.15))
            i += 3
        }
        return builder.finished()
    }
}
