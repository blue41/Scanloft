import Foundation
import SceneKit
import simd

/// Loads a capture's model file into a staged scene.
enum ModelLoader {
    struct Loaded {
        let scene: SCNScene
        /// The raw mesh when the source is a mesh scan; nil for USDZ sources.
        let mesh: MeshData?

        /// The model's bounding box in its own coordinates.
        var bounds: MeshData.Bounds? {
            if let mesh { return mesh.bounds }
            guard let content = SceneStage.contentNode(in: scene) else { return nil }
            let (lo, hi) = content.boundingBox
            let box = MeshData.Bounds(min: SIMD3(lo.x, lo.y, lo.z), max: SIMD3(hi.x, hi.y, hi.z))
            return simd_length(box.size) > 0 ? box : nil
        }

        /// Geometry flattened to a single mesh, whatever the source format.
        func flattenedMesh() -> MeshData {
            if let mesh { return mesh }
            guard let content = SceneStage.contentNode(in: scene) else { return MeshData() }
            return MeshData(flattening: content)
        }
    }

    static func load(url: URL) throws -> Loaded {
        if url.pathExtension.lowercased() == "ply" {
            let mesh = try MeshIO.readPLY(try Data(contentsOf: url, options: .mappedIfSafe))
            // A scan with a photo texture beside it is drawn with that; otherwise with its
            // per-point colours. `mesh` stays the plain mesh either way.
            let textured = MeshTexture.load(beside: url, vertexCount: mesh.vertexCount, triangleCount: mesh.triangleCount)
                .flatMap { mesh.makeNode(texture: $0) }
            return Loaded(scene: SceneStage.makeScene(content: textured ?? mesh.makeNode()), mesh: mesh)
        }
        let source = try SCNScene(url: url, options: [.checkConsistency: false])
        let content = SCNNode()
        for child in source.rootNode.childNodes { content.addChildNode(child) }
        return Loaded(scene: SceneStage.makeScene(content: content), mesh: nil)
    }
}
