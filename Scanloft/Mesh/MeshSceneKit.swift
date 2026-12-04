import SceneKit
import UIKit
import simd

extension MeshData {
    /// Builds renderable SceneKit geometry. Vertex colours, when present, drive the diffuse look.
    func makeGeometry() -> SCNGeometry {
        var sources: [SCNGeometrySource] = []
        sources.append(SCNGeometrySource(vertices: positions.map { SCNVector3($0.x, $0.y, $0.z) }))
        if hasNormals {
            sources.append(SCNGeometrySource(normals: normals.map { SCNVector3($0.x, $0.y, $0.z) }))
        }
        if hasColors {
            var flat = [Float]()
            flat.reserveCapacity(colors.count * 3)
            // Mesh colours are sRGB-encoded (like the camera images and PLY/OBJ files they
            // come from); SceneKit shades vertex colours in linear space.
            for c in colors {
                flat.append(MeshData.srgbToLinear(c.x))
                flat.append(MeshData.srgbToLinear(c.y))
                flat.append(MeshData.srgbToLinear(c.z))
            }
            let data = flat.withUnsafeBufferPointer { Data(buffer: $0) }
            sources.append(SCNGeometrySource(data: data, semantic: .color, vectorCount: colors.count,
                                             usesFloatComponents: true, componentsPerVector: 3,
                                             bytesPerComponent: 4, dataOffset: 0, dataStride: 12))
        }
        let element = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: sources, elements: [element])

        let material = SCNMaterial()
        material.lightingModel = .lambert
        material.diffuse.contents = hasColors ? UIColor.white : UIColor(red: 0.78, green: 0.76, blue: 0.72, alpha: 1)
        material.isDoubleSided = false
        geometry.materials = [material]
        return geometry
    }

    func makeNode() -> SCNNode {
        let node = SCNNode(geometry: makeGeometry())
        node.name = "mesh"
        return node
    }

    /// A node whose colour is baked into a texture, for formats and viewers (USDZ,
    /// AR Quick Look) that ignore vertex colours.
    func makeTexturedNode() -> SCNNode {
        let baked = VertexColorBaker.bake(self)
        var sources = [SCNGeometrySource(vertices: baked.positions.map { SCNVector3($0.x, $0.y, $0.z) })]
        if baked.normals.count == baked.positions.count {
            sources.append(SCNGeometrySource(normals: baked.normals.map { SCNVector3($0.x, $0.y, $0.z) }))
        }
        sources.append(SCNGeometrySource(textureCoordinates: baked.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }))
        let element = SCNGeometryElement(indices: (0..<UInt32(baked.positions.count)).map { $0 }, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: sources, elements: [element])

        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.roughness.contents = 0.9
        material.metalness.contents = 0.0
        material.diffuse.contents = MeshData.image(rgba: baked.rgba, width: baked.width, height: baked.height)
        // Each triangle owns a tiny cell, so smoothing across cells would bleed colours.
        material.diffuse.mipFilter = .none
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        node.name = "mesh"
        return node
    }

    static func image(rgba: [UInt8], width: Int, height: Int) -> UIImage? {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// Flattens every geometry under `root` into one mesh in `root`'s parent (world) space.
    /// Used to get stats and geometry-only exports out of USDZ models.
    init(flattening root: SCNNode) {
        self.init()
        var merged = MeshData()
        root.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry else { return }
            if let part = MeshData.extract(geometry) {
                merged.append(part, transform: node.simdWorldTransform)
            }
        }
        merged.sanitize()
        self = merged
    }

    private static func extract(_ geometry: SCNGeometry) -> MeshData? {
        guard let vertexSource = geometry.sources(for: .vertex).first,
              vertexSource.usesFloatComponents, vertexSource.bytesPerComponent == 4,
              vertexSource.componentsPerVector >= 3, vertexSource.vectorCount > 0 else { return nil }

        var mesh = MeshData()
        mesh.positions = vertexSource.data.withUnsafeBytes { buf in
            MeshBufferReader.vec3(buf.baseAddress!.advanced(by: vertexSource.dataOffset),
                                  count: vertexSource.vectorCount, stride: vertexSource.dataStride)
        }
        if let colorSource = geometry.sources(for: .color).first,
           colorSource.usesFloatComponents, colorSource.bytesPerComponent == 4,
           colorSource.componentsPerVector >= 3, colorSource.vectorCount == vertexSource.vectorCount {
            mesh.colors = colorSource.data.withUnsafeBytes { buf in
                MeshBufferReader.vec3(buf.baseAddress!.advanced(by: colorSource.dataOffset),
                                      count: colorSource.vectorCount, stride: colorSource.dataStride)
            }.map { SIMD3(linearToSRGB($0.x), linearToSRGB($0.y), linearToSRGB($0.z)) }
        }

        for element in geometry.elements {
            let bytes = element.bytesPerIndex
            guard bytes == 1 || bytes == 2 || bytes == 4 else { continue }
            let total = element.data.count / bytes
            let raw: [UInt32] = element.data.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return [] }
                return MeshBufferReader.indices(base, count: total, bytesPerIndex: bytes)
            }
            switch element.primitiveType {
            case .triangles:
                let usable = min(raw.count, element.primitiveCount * 3)
                mesh.indices.append(contentsOf: raw[0..<usable])
            case .triangleStrip:
                guard raw.count >= 3 else { continue }
                for i in 0..<(raw.count - 2) {
                    if i % 2 == 0 {
                        mesh.indices.append(contentsOf: [raw[i], raw[i + 1], raw[i + 2]])
                    } else {
                        mesh.indices.append(contentsOf: [raw[i + 1], raw[i], raw[i + 2]])
                    }
                }
            case .polygon:
                // Layout: one vertex count per polygon, followed by all the indices.
                let polygons = element.primitiveCount
                guard raw.count >= polygons else { continue }
                var cursor = polygons
                for p in 0..<polygons {
                    let n = Int(raw[p])
                    guard n >= 3, cursor + n <= raw.count else { cursor += n; continue }
                    for k in 1..<(n - 1) {
                        mesh.indices.append(contentsOf: [raw[cursor], raw[cursor + k], raw[cursor + k + 1]])
                    }
                    cursor += n
                }
            default:
                continue
            }
        }
        return mesh.indices.isEmpty ? nil : mesh
    }
}

extension TexturedMesh {
    /// SceneKit geometry with texture coordinates; the caller supplies the material.
    func makeGeometry() -> SCNGeometry {
        let sources = [
            SCNGeometrySource(vertices: positions.map { SCNVector3($0.x, $0.y, $0.z) }),
            SCNGeometrySource(normals: normals.map { SCNVector3($0.x, $0.y, $0.z) }),
            SCNGeometrySource(textureCoordinates: uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }),
        ]
        return SCNGeometry(sources: sources, elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
    }
}
