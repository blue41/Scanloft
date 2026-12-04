import SceneKit
import UIKit
import simd

/// A scan's photo texture as stored: its pages, and how the scan's triangles are laid on them.
/// Kept in files beside the model, so scans without them simply use vertex colours.
struct MeshTexture {
    var skin: ScanSkin
    /// One JPEG per page, in page order.
    var pages: [Data]

    /// The layout file. It is written last, so a texture is either complete or not there.
    static let skinName = "texture-skin.bin"
    static func pageName(_ page: Int) -> String { "texture-\(page).jpg" }
    /// More pages than this is not a texture this app made.
    static let pageLimit = 64

    init(skin: ScanSkin, pages: [Data]) {
        self.skin = skin
        self.pages = pages
    }

    /// Turns a baked texture into its stored form. Returns nil if a page cannot be compressed.
    init?(_ baked: (result: TextureBaker.Result, pages: [TextureBaker.Page]), quality: CGFloat = 0.85) {
        var pages: [Data] = []
        for page in baked.pages {
            guard let jpeg = Self.jpeg(page, quality: quality) else { return nil }
            pages.append(jpeg)
        }
        guard pages.count == baked.result.skin.pages.count else { return nil }
        self.init(skin: baked.result.skin, pages: pages)
    }

    static func jpeg(_ page: TextureBaker.Page, quality: CGFloat = 0.85) -> Data? {
        autoreleasepool {
            MeshData.image(rgba: page.rgba, width: page.width, height: page.height)?.jpegData(compressionQuality: quality)
        }
    }

    // MARK: The layout file

    private static let magic: UInt32 = 0x5854_4C53 // "SLTX"
    private static let version: UInt32 = 2

    /// Little-endian: magic, version, drawn-vertex count, page count, each page's index
    /// count; then every vertex's model point (UInt32), every vertex's place on its page
    /// (two Float32), and every page's indices (UInt32) one page after another.
    static func skinData(_ skin: ScanSkin) -> Data {
        var data = Data()
        data.reserveCapacity(16 + skin.pages.count * 4 + skin.sources.count * 12 + skin.triangleCount * 12)
        func append<T>(_ values: [T]) { values.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: $0.baseAddress, count: $0.count)) } }
        append([magic.littleEndian, version.littleEndian, UInt32(skin.sources.count).littleEndian, UInt32(skin.pages.count).littleEndian])
        append(skin.pages.map { UInt32($0.count).littleEndian })
        append(skin.sources)
        var flat = [Float](repeating: 0, count: skin.uvs.count * 2)
        for (i, uv) in skin.uvs.enumerated() { flat[i * 2] = uv.x; flat[i * 2 + 1] = uv.y }
        append(flat)
        for page in skin.pages { append(page) }
        return data
    }

    /// The counts at the start of a layout file: drawn vertices, and indices per page.
    static func header(of data: Data) -> (vertices: Int, pages: [Int], length: Int)? {
        guard data.count >= 16 else { return nil }
        func word(_ offset: Int) -> UInt32 { data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) } }
        guard word(0) == magic, word(4) == version else { return nil }
        let vertices = Int(word(8)), pageCount = Int(word(12))
        guard pageCount >= 1, pageCount <= pageLimit, data.count >= 16 + pageCount * 4 else { return nil }
        let pages = (0..<pageCount).map { Int(word(16 + $0 * 4)) }
        guard pages.allSatisfy({ $0 % 3 == 0 }) else { return nil }
        return (vertices, pages, 16 + pageCount * 4 + vertices * 12 + pages.reduce(0, +) * 4)
    }

    static func skin(from data: Data) -> ScanSkin? {
        guard let header = header(of: data), data.count == header.length else { return nil }
        var skin = ScanSkin()
        data.withUnsafeBytes { raw in
            var offset = 16 + header.pages.count * 4
            func read<T>(_ count: Int, as type: T.Type) -> [T] {
                let values = [T](unsafeUninitializedCapacity: count) { buffer, filled in
                    if count > 0 {
                        UnsafeMutableRawBufferPointer(buffer).copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + count * MemoryLayout<T>.stride)]))
                    }
                    filled = count
                }
                offset += count * MemoryLayout<T>.stride
                return values
            }
            skin.sources = read(header.vertices, as: UInt32.self)
            let flat = read(header.vertices * 2, as: Float.self)
            skin.uvs = (0..<header.vertices).map { SIMD2(flat[$0 * 2], flat[$0 * 2 + 1]) }
            skin.pages = header.pages.map { read($0, as: UInt32.self) }
        }
        return skin
    }

    // MARK: Files

    func write(to folder: URL) throws {
        Self.removeFiles(in: folder)
        for (number, page) in pages.enumerated() {
            try page.write(to: folder.appendingPathComponent(Self.pageName(number)), options: .atomic)
        }
        try Self.skinData(skin).write(to: folder.appendingPathComponent(Self.skinName), options: .atomic)
    }

    /// Removes every texture file from a capture's folder.
    static func removeFiles(in folder: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: folder.appendingPathComponent(skinName))
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("texture") {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// How many pages the texture in this folder has, judged from the start of its layout
    /// file alone: nil unless the layout is for a model of this many triangles, is all
    /// there, and every page's picture exists.
    static func pageCount(in folder: URL, triangleCount: Int) -> Int? {
        let url = folder.appendingPathComponent(skinName)
        guard triangleCount > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let start = try? handle.read(upToCount: 16 + pageLimit * 4), let header = header(of: start),
              header.pages.reduce(0, +) == triangleCount * 3,
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue == header.length else { return nil }
        for page in header.pages.indices where !FileManager.default.fileExists(atPath: folder.appendingPathComponent(pageName(page)).path) {
            return nil
        }
        return header.pages.count
    }

    /// Reads the texture stored beside a model, but only if it fits that model exactly:
    /// anything missing, unreadable or out of range means "no texture", never part of one.
    static func load(beside model: URL, vertexCount: Int, triangleCount: Int) -> MeshTexture? {
        let folder = model.deletingLastPathComponent()
        guard pageCount(in: folder, triangleCount: triangleCount) != nil,
              let data = try? Data(contentsOf: folder.appendingPathComponent(skinName), options: .mappedIfSafe),
              let skin = skin(from: data), skin.fits(vertexCount: vertexCount, triangleCount: triangleCount) else { return nil }
        var pages: [Data] = []
        for page in skin.pages.indices {
            guard let jpeg = try? Data(contentsOf: folder.appendingPathComponent(pageName(page)), options: .mappedIfSafe), !jpeg.isEmpty else { return nil }
            pages.append(jpeg)
        }
        return MeshTexture(skin: skin, pages: pages)
    }
}

extension MeshData {
    /// The drawn vertices of a skinned scan: each one's position, facing and place on its page.
    func skinned(with skin: ScanSkin) -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>])? {
        guard skin.fits(vertexCount: vertexCount, triangleCount: triangleCount) else { return nil }
        var source = self
        if !source.hasNormals { source.recomputeNormals() }
        return (skin.sources.map { source.positions[Int($0)] }, skin.sources.map { source.normals[Int($0)] })
    }

    /// A node drawn with the scan's photo texture, or nil if the texture does not fit this mesh.
    /// - Parameter forExport: uses the material kind AR Quick Look and USD expect.
    func makeNode(texture: MeshTexture, forExport: Bool = false) -> SCNNode? {
        guard texture.pages.count == texture.skin.pages.count, let drawn = skinned(with: texture.skin) else { return nil }
        let count = drawn.positions.count
        func vectors(_ values: [SIMD3<Float>], _ semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
            var flat = [Float](repeating: 0, count: values.count * 3)
            for (i, v) in values.enumerated() { flat[i * 3] = v.x; flat[i * 3 + 1] = v.y; flat[i * 3 + 2] = v.z }
            return SCNGeometrySource(data: flat.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: semantic, vectorCount: count,
                                     usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        }
        var flatUVs = [Float](repeating: 0, count: count * 2)
        for (i, uv) in texture.skin.uvs.enumerated() { flatUVs[i * 2] = uv.x; flatUVs[i * 2 + 1] = uv.y }
        let coordinates = SCNGeometrySource(data: flatUVs.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .texcoord, vectorCount: count,
                                            usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8)

        var elements: [SCNGeometryElement] = []
        var materials: [SCNMaterial] = []
        for (number, indices) in texture.skin.pages.enumerated() where !indices.isEmpty {
            guard let image = UIImage(data: texture.pages[number]) else { return nil }
            elements.append(SCNGeometryElement(data: indices.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .triangles,
                                               primitiveCount: indices.count / 3, bytesPerIndex: 4))
            let material = SCNMaterial()
            if forExport {
                material.lightingModel = .physicallyBased
                material.roughness.contents = 0.9
                material.metalness.contents = 0.0
            } else {
                material.lightingModel = .lambert
            }
            material.diffuse.contents = image
            // Patches are continuous pieces of photos with a padded border, so the usual
            // smoothing for distant views is safe and stops fine detail from shimmering.
            material.diffuse.mipFilter = .linear
            material.diffuse.wrapS = .clamp
            material.diffuse.wrapT = .clamp
            materials.append(material)
        }
        guard !elements.isEmpty else { return nil }
        let geometry = SCNGeometry(sources: [vectors(drawn.positions, .vertex), vectors(drawn.normals, .normal), coordinates], elements: elements)
        geometry.materials = materials
        let node = SCNNode(geometry: geometry)
        node.name = "mesh"
        return node
    }
}
