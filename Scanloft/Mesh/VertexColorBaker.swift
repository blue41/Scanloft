import Foundation
import simd

/// Turns per-vertex colours into a texture atlas plus UVs.
///
/// AR Quick Look and most USD viewers ignore vertex colours, so USDZ exports carry the
/// colour as an ordinary texture instead. Every triangle gets its own small cell in the
/// atlas holding a gradient between its three vertex colours.
enum VertexColorBaker {
    /// Side of one triangle's cell, in pixels.
    static let cell = 4

    struct Baked {
        var width: Int
        var height: Int
        /// Row-major RGBA8, top row first.
        var rgba: [UInt8]
        /// Unshared vertices, three per triangle, in triangle order.
        var positions: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        /// Texture coordinates with (0, 0) at the top-left of the atlas.
        var uvs: [SIMD2<Float>]
    }

    static func atlasSize(triangles: Int) -> (width: Int, height: Int) {
        let needed = Int((Double(max(triangles, 1)).squareRoot()).rounded(.up)) * cell
        var width = 64
        while width < needed, width < 4096 { width *= 2 }
        let perRow = width / cell
        let rows = (max(triangles, 1) + perRow - 1) / perRow
        return (width, rows * cell)
    }

    static func bake(_ mesh: MeshData) -> Baked {
        let triangles = mesh.triangleCount
        let (width, height) = atlasSize(triangles: triangles)
        let perRow = width / cell
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], uvs: [SIMD2<Float>] = []
        positions.reserveCapacity(triangles * 3)
        uvs.reserveCapacity(triangles * 3)
        let hasNormals = mesh.hasNormals
        let hasColors = mesh.hasColors
        let span = Float(cell - 1)

        for t in 0..<triangles {
            let ia = Int(mesh.indices[t * 3]), ib = Int(mesh.indices[t * 3 + 1]), ic = Int(mesh.indices[t * 3 + 2])
            let ca = hasColors ? mesh.colors[ia] : MeshData.defaultColor
            let cb = hasColors ? mesh.colors[ib] : MeshData.defaultColor
            let cc = hasColors ? mesh.colors[ic] : MeshData.defaultColor
            let originX = (t % perRow) * cell, originY = (t / perRow) * cell

            // Corner a sits on the cell's first texel centre, b at the end of the first
            // row, c at the end of the first column. Texels beyond the diagonal repeat
            // the edge colour, which doubles as padding for bilinear filtering.
            for j in 0..<cell {
                for i in 0..<cell {
                    var wb = Float(i) / span, wc = Float(j) / span
                    let sum = wb + wc
                    if sum > 1 {
                        wb /= sum
                        wc /= sum
                    }
                    let color = ca * (1 - wb - wc) + cb * wb + cc * wc
                    let o = ((originY + j) * width + originX + i) * 4
                    rgba[o] = byte(color.x)
                    rgba[o + 1] = byte(color.y)
                    rgba[o + 2] = byte(color.z)
                }
            }

            positions.append(contentsOf: [mesh.positions[ia], mesh.positions[ib], mesh.positions[ic]])
            if hasNormals { normals.append(contentsOf: [mesh.normals[ia], mesh.normals[ib], mesh.normals[ic]]) }
            let u0 = (Float(originX) + 0.5) / Float(width), v0 = (Float(originY) + 0.5) / Float(height)
            let du = span / Float(width), dv = span / Float(height)
            uvs.append(contentsOf: [SIMD2(u0, v0), SIMD2(u0 + du, v0), SIMD2(u0, v0 + dv)])
        }
        return Baked(width: width, height: height, rgba: rgba, positions: positions, normals: normals, uvs: uvs)
    }

    private static func byte(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, (v * 255).rounded())))
    }
}
