import Foundation
import simd

/// Pure readers/writers for interchange formats. No UIKit/SceneKit here so it is easy to test.
enum MeshIO {
    enum ReadError: Error, LocalizedError {
        case notPLY, badHeader, unsupported(String), truncated

        var errorDescription: String? {
            switch self {
            case .notPLY: return "The file is not a PLY model."
            case .badHeader: return "The PLY header could not be read."
            case .unsupported(let what): return "Unsupported PLY feature: \(what)."
            case .truncated: return "The PLY file ended unexpectedly."
            }
        }
    }

    // MARK: OBJ

    /// Wavefront OBJ. Vertex colours use the widely supported `v x y z r g b` extension.
    static func objData(_ mesh: MeshData, name: String = "Scan") -> Data {
        var s = "# Scanloft export\no \(name)\n"
        s.reserveCapacity(mesh.vertexCount * 48 + mesh.indices.count * 12)
        let colored = mesh.hasColors
        for i in 0..<mesh.vertexCount {
            let p = mesh.positions[i]
            if colored {
                let c = mesh.colors[i]
                s += "v \(p.x) \(p.y) \(p.z) \(fmt(c.x)) \(fmt(c.y)) \(fmt(c.z))\n"
            } else {
                s += "v \(p.x) \(p.y) \(p.z)\n"
            }
        }
        let withNormals = mesh.hasNormals
        if withNormals {
            for n in mesh.normals { s += "vn \(fmt(n.x)) \(fmt(n.y)) \(fmt(n.z))\n" }
        }
        var i = 0
        while i + 2 < mesh.indices.count {
            let a = mesh.indices[i] + 1, b = mesh.indices[i + 1] + 1, c = mesh.indices[i + 2] + 1
            if withNormals {
                s += "f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n"
            } else {
                s += "f \(a) \(b) \(c)\n"
            }
            i += 3
        }
        return Data(s.utf8)
    }

    private static func fmt(_ v: Float) -> String { String(format: "%.4f", v) }

    // MARK: STL

    /// Binary STL (geometry only), the usual input for 3D-printing slicers.
    static func stlData(_ mesh: MeshData) -> Data {
        var data = Data(count: 80)
        let header = Array("Scanloft binary STL".utf8)
        data.replaceSubrange(0..<header.count, with: header)
        append(UInt32(mesh.triangleCount), to: &data)
        var i = 0
        while i + 2 < mesh.indices.count {
            let a = mesh.positions[Int(mesh.indices[i])]
            let b = mesh.positions[Int(mesh.indices[i + 1])]
            let c = mesh.positions[Int(mesh.indices[i + 2])]
            var n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            n = len > 0 ? n / len : .zero
            for v in [n, a, b, c] {
                append(v.x, to: &data)
                append(v.y, to: &data)
                append(v.z, to: &data)
            }
            append(UInt16(0), to: &data)
            i += 3
        }
        return data
    }

    // MARK: GLB

    /// Binary glTF 2.0: one mesh with positions, normals and (when present) vertex colours.
    /// The format most non-Apple tools, game engines and web viewers read directly.
    /// - Parameter texture: when it fits the mesh, the file carries the photo texture
    ///   instead of vertex colours: one part of the mesh per texture page, each with its
    ///   own picture.
    static func glbData(_ mesh: MeshData, name: String = "Scan", texture: MeshTexture? = nil) -> Data {
        var source = mesh
        if !source.hasNormals { source.recomputeNormals() }
        var uvs: [SIMD2<Float>] = []
        /// The triangles of each page, as indices into the drawn vertices.
        var parts: [[UInt32]] = []
        var pictures: [Data] = []
        if let texture, texture.pages.count == texture.skin.pages.count, let drawn = source.skinned(with: texture.skin) {
            source = MeshData()
            source.positions = drawn.positions
            source.normals = drawn.normals
            uvs = texture.skin.uvs
            for (number, indices) in texture.skin.pages.enumerated() where !indices.isEmpty {
                parts.append(indices)
                pictures.append(texture.pages[number])
            }
        }
        let textured = !parts.isEmpty
        if !textured { parts = [source.indices] }
        let vertexCount = source.vertexCount
        let withColors = source.hasColors && !textured

        var bin = Data()
        var views: [[String: Any]] = []
        var accessors: [[String: Any]] = []

        func addView(_ bytes: Data, target: Int) -> Int {
            let offset = bin.count
            bin.append(bytes)
            while bin.count % 4 != 0 { bin.append(0) }
            views.append(["buffer": 0, "byteOffset": offset, "byteLength": bytes.count, "target": target])
            return views.count - 1
        }
        func floats(_ vectors: [SIMD3<Float>]) -> Data {
            var data = Data(capacity: vectors.count * 12)
            for v in vectors {
                append(v.x, to: &data)
                append(v.y, to: &data)
                append(v.z, to: &data)
            }
            return data
        }

        let bounds = source.bounds ?? MeshData.Bounds(min: .zero, max: .zero)
        accessors.append([
            "bufferView": addView(floats(source.positions), target: 34962), "componentType": 5126,
            "count": vertexCount, "type": "VEC3",
            "min": [Double(bounds.min.x), Double(bounds.min.y), Double(bounds.min.z)],
            "max": [Double(bounds.max.x), Double(bounds.max.y), Double(bounds.max.z)],
        ])
        // glTF requires unit-length normals.
        let unitNormals = source.normals.map { n -> SIMD3<Float> in
            let length = simd_length(n)
            return length > 1e-6 ? n / length : SIMD3<Float>(0, 1, 0)
        }
        accessors.append(["bufferView": addView(floats(unitNormals), target: 34962), "componentType": 5126,
                          "count": vertexCount, "type": "VEC3"])
        var attributes: [String: Any] = ["POSITION": 0, "NORMAL": 1]
        if withColors {
            // COLOR_0 is defined as linear, while mesh colours are sRGB-encoded.
            let linear = source.colors.map { c in
                SIMD3<Float>(MeshData.srgbToLinear(c.x), MeshData.srgbToLinear(c.y), MeshData.srgbToLinear(c.z))
            }
            accessors.append(["bufferView": addView(floats(linear), target: 34962), "componentType": 5126,
                              "count": vertexCount, "type": "VEC3"])
            attributes["COLOR_0"] = accessors.count - 1
        }
        if textured {
            // glTF texture coordinates also start at the picture's top-left.
            var uvData = Data(capacity: uvs.count * 8)
            for uv in uvs {
                append(uv.x, to: &uvData)
                append(uv.y, to: &uvData)
            }
            accessors.append(["bufferView": addView(uvData, target: 34962), "componentType": 5126,
                              "count": vertexCount, "type": "VEC2"])
            attributes["TEXCOORD_0"] = accessors.count - 1
        }
        var primitives: [[String: Any]] = []
        for (number, indices) in parts.enumerated() {
            let indexData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
            accessors.append(["bufferView": addView(indexData, target: 34963), "componentType": 5125,
                              "count": indices.count, "type": "SCALAR"])
            primitives.append(["attributes": attributes, "indices": accessors.count - 1, "material": number, "mode": 4])
        }

        let base: [Double] = withColors || textured ? [1, 1, 1, 1] : [0.78, 0.76, 0.72, 1]
        var materials: [[String: Any]] = []
        var extras: [String: Any] = [:]
        if textured {
            // The pictures ride inside the file's binary part.
            var images: [[String: Any]] = [], textures: [[String: Any]] = []
            for (number, picture) in pictures.enumerated() {
                let offset = bin.count
                bin.append(picture)
                while bin.count % 4 != 0 { bin.append(0) }
                views.append(["buffer": 0, "byteOffset": offset, "byteLength": picture.count])
                images.append(["bufferView": views.count - 1, "mimeType": "image/jpeg"])
                textures.append(["source": number, "sampler": 0])
                materials.append(["name": pictures.count == 1 ? "Scan" : "Scan \(number + 1)", "pbrMetallicRoughness": [
                    "baseColorFactor": base, "metallicFactor": 0.0, "roughnessFactor": 0.9, "baseColorTexture": ["index": number],
                ] as [String: Any]])
            }
            extras["images"] = images
            // Smoothed for distant views, clamped at the edges: patches carry their own border.
            extras["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
            extras["textures"] = textures
        } else {
            materials = [["name": "Scan", "pbrMetallicRoughness": ["baseColorFactor": base, "metallicFactor": 0.0, "roughnessFactor": 0.9] as [String: Any]]]
        }
        var json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Scanloft"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0, "name": name]],
            "meshes": [["name": name, "primitives": primitives]],
            "materials": materials,
            "buffers": [["byteLength": bin.count]],
            "bufferViews": views,
            "accessors": accessors,
        ]
        for (key, value) in extras { json[key] = value }
        var jsonData = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }

        var glb = Data(capacity: 28 + jsonData.count + bin.count)
        append(UInt32(0x4654_6C67), to: &glb) // "glTF"
        append(UInt32(2), to: &glb)
        append(UInt32(12 + 8 + jsonData.count + 8 + bin.count), to: &glb)
        append(UInt32(jsonData.count), to: &glb)
        append(UInt32(0x4E4F_534A), to: &glb) // "JSON"
        glb.append(jsonData)
        append(UInt32(bin.count), to: &glb)
        append(UInt32(0x004E_4942), to: &glb) // "BIN"
        glb.append(bin)
        return glb
    }

    // MARK: PLY

    /// Binary little-endian PLY with optional normals and 8-bit vertex colours.
    /// This is also Scanloft's own on-disk format for mesh scans.
    static func plyData(_ mesh: MeshData) -> Data {
        let withNormals = mesh.hasNormals
        let withColors = mesh.hasColors
        var header = "ply\nformat binary_little_endian 1.0\ncomment Scanloft\n"
        header += "element vertex \(mesh.vertexCount)\n"
        header += "property float x\nproperty float y\nproperty float z\n"
        if withNormals { header += "property float nx\nproperty float ny\nproperty float nz\n" }
        if withColors { header += "property uchar red\nproperty uchar green\nproperty uchar blue\n" }
        header += "element face \(mesh.triangleCount)\n"
        header += "property list uchar int vertex_indices\nend_header\n"

        var data = Data(header.utf8)
        data.reserveCapacity(data.count + mesh.vertexCount * 27 + mesh.triangleCount * 13)
        for i in 0..<mesh.vertexCount {
            let p = mesh.positions[i]
            append(p.x, to: &data)
            append(p.y, to: &data)
            append(p.z, to: &data)
            if withNormals {
                let n = mesh.normals[i]
                append(n.x, to: &data)
                append(n.y, to: &data)
                append(n.z, to: &data)
            }
            if withColors {
                let c = mesh.colors[i]
                data.append(byte(c.x))
                data.append(byte(c.y))
                data.append(byte(c.z))
            }
        }
        var i = 0
        while i + 2 < mesh.indices.count {
            data.append(3)
            append(Int32(bitPattern: mesh.indices[i]), to: &data)
            append(Int32(bitPattern: mesh.indices[i + 1]), to: &data)
            append(Int32(bitPattern: mesh.indices[i + 2]), to: &data)
            i += 3
        }
        return data
    }

    private enum Scalar {
        case int8, uint8, int16, uint16, int32, uint32, float32, float64

        init?(_ name: String) {
            switch name {
            case "char", "int8": self = .int8
            case "uchar", "uint8": self = .uint8
            case "short", "int16": self = .int16
            case "ushort", "uint16": self = .uint16
            case "int", "int32": self = .int32
            case "uint", "uint32": self = .uint32
            case "float", "float32": self = .float32
            case "double", "float64": self = .float64
            default: return nil
            }
        }

        var size: Int {
            switch self {
            case .int8, .uint8: return 1
            case .int16, .uint16: return 2
            case .int32, .uint32, .float32: return 4
            case .float64: return 8
            }
        }

        func read(_ p: UnsafeRawPointer) -> Double {
            switch self {
            case .int8: return Double(p.loadUnaligned(as: Int8.self))
            case .uint8: return Double(p.loadUnaligned(as: UInt8.self))
            case .int16: return Double(Int16(littleEndian: p.loadUnaligned(as: Int16.self)))
            case .uint16: return Double(UInt16(littleEndian: p.loadUnaligned(as: UInt16.self)))
            case .int32: return Double(Int32(littleEndian: p.loadUnaligned(as: Int32.self)))
            case .uint32: return Double(UInt32(littleEndian: p.loadUnaligned(as: UInt32.self)))
            case .float32: return Double(Float(bitPattern: UInt32(littleEndian: p.loadUnaligned(as: UInt32.self))))
            case .float64: return Double(bitPattern: UInt64(littleEndian: p.loadUnaligned(as: UInt64.self)))
            }
        }
    }

    private struct Property {
        var name: String
        var type: Scalar
        var listCount: Scalar?
    }

    /// Reads ASCII or binary little-endian PLY files with triangle or polygon faces.
    static func readPLY(_ data: Data) throws -> MeshData {
        guard data.starts(with: Array("ply".utf8)) else { throw ReadError.notPLY }
        let marker = Data("end_header\n".utf8)
        guard let end = data.range(of: marker) else { throw ReadError.badHeader }
        guard let headerText = String(data: data.subdata(in: data.startIndex..<end.lowerBound), encoding: .ascii) else {
            throw ReadError.badHeader
        }

        var binary = true
        var elements: [(name: String, count: Int, props: [Property])] = []
        for raw in headerText.split(whereSeparator: \.isNewline) {
            let parts = raw.split(separator: " ").map(String.init)
            guard let key = parts.first else { continue }
            switch key {
            case "format":
                guard parts.count >= 2 else { throw ReadError.badHeader }
                if parts[1] == "ascii" { binary = false }
                else if parts[1] == "binary_little_endian" { binary = true }
                else { throw ReadError.unsupported(parts[1]) }
            case "element":
                guard parts.count >= 3, let n = Int(parts[2]), n >= 0 else { throw ReadError.badHeader }
                elements.append((parts[1], n, []))
            case "property":
                guard !elements.isEmpty else { throw ReadError.badHeader }
                if parts.count >= 5, parts[1] == "list" {
                    guard let ct = Scalar(parts[2]), let it = Scalar(parts[3]) else { throw ReadError.unsupported(raw.description) }
                    elements[elements.count - 1].props.append(Property(name: parts[4], type: it, listCount: ct))
                } else if parts.count >= 3 {
                    guard let t = Scalar(parts[1]) else { throw ReadError.unsupported(parts[1]) }
                    elements[elements.count - 1].props.append(Property(name: parts[2], type: t, listCount: nil))
                } else {
                    throw ReadError.badHeader
                }
            default:
                continue
            }
        }

        var mesh = MeshData()
        let body = data.subdata(in: end.upperBound..<data.endIndex)

        if binary {
            try body.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                guard let base = buf.baseAddress else {
                    if elements.contains(where: { $0.count > 0 }) { throw ReadError.truncated }
                    return
                }
                var offset = 0
                func next(_ t: Scalar) throws -> Double {
                    guard offset + t.size <= buf.count else { throw ReadError.truncated }
                    let v = t.read(base.advanced(by: offset))
                    offset += t.size
                    return v
                }
                for element in elements {
                    for _ in 0..<element.count {
                        try consume(element: element.name, props: element.props, into: &mesh, next: next)
                    }
                }
            }
        } else {
            guard let text = String(data: body, encoding: .ascii) else { throw ReadError.badHeader }
            var tokens = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }).makeIterator()
            func next(_ t: Scalar) throws -> Double {
                guard let tok = tokens.next(), let v = Double(tok) else { throw ReadError.truncated }
                return v
            }
            for element in elements {
                for _ in 0..<element.count {
                    try consume(element: element.name, props: element.props, into: &mesh, next: next)
                }
            }
        }

        if mesh.normals.count != mesh.positions.count { mesh.normals = [] }
        if mesh.colors.count != mesh.positions.count { mesh.colors = [] }
        mesh.sanitize()
        return mesh
    }

    private static func consume(element: String, props: [Property], into mesh: inout MeshData,
                                next: (Scalar) throws -> Double) throws {
        var p = SIMD3<Float>.zero, n = SIMD3<Float>.zero, c = SIMD3<Float>.zero
        var sawNormal = false, sawColor = false
        for prop in props {
            if let countType = prop.listCount {
                let count = Int(try next(countType))
                guard count >= 0, count < 1024 else { throw ReadError.truncated }
                var poly: [UInt32] = []
                poly.reserveCapacity(count)
                for _ in 0..<count { poly.append(UInt32(max(0, try next(prop.type)))) }
                if element == "face", poly.count >= 3 {
                    for k in 1..<(poly.count - 1) {
                        mesh.indices.append(poly[0])
                        mesh.indices.append(poly[k])
                        mesh.indices.append(poly[k + 1])
                    }
                }
                continue
            }
            let v = try next(prop.type)
            guard element == "vertex" else { continue }
            let isByte = prop.type.size == 1
            switch prop.name {
            case "x": p.x = Float(v)
            case "y": p.y = Float(v)
            case "z": p.z = Float(v)
            case "nx": n.x = Float(v); sawNormal = true
            case "ny": n.y = Float(v)
            case "nz": n.z = Float(v)
            case "red", "r": c.x = Float(isByte ? v / 255 : v); sawColor = true
            case "green", "g": c.y = Float(isByte ? v / 255 : v)
            case "blue", "b": c.z = Float(isByte ? v / 255 : v)
            default: break
            }
        }
        if element == "vertex" {
            mesh.positions.append(p)
            if sawNormal { mesh.normals.append(n) }
            if sawColor { mesh.colors.append(c) }
        }
    }

    // MARK: Helpers

    private static func byte(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, (v * 255).rounded())))
    }

    private static func append(_ v: Float, to data: inout Data) {
        var le = v.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func append<T: FixedWidthInteger>(_ v: T, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
