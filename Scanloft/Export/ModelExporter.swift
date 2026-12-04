import Foundation
import SceneKit

enum ExportFormat: String, CaseIterable, Identifiable {
    case usdz, glb, obj, ply, stl

    var id: String { rawValue }

    var label: String {
        switch self {
        case .usdz: return "USDZ"
        case .glb: return "GLB"
        case .obj: return "OBJ"
        case .ply: return "PLY"
        case .stl: return "STL"
        }
    }

    var detail: String {
        switch self {
        case .usdz: return "AR Quick Look, Reality Composer"
        case .glb: return "glTF: web, Android, game engines"
        case .obj: return "Blender, Maya, most 3D tools"
        case .ply: return "Point-cloud and mesh tools"
        case .stl: return "3D printing"
        }
    }
}

/// Converts a stored capture into a shareable file in a temporary folder.
enum ModelExporter {
    enum ExportError: Error, LocalizedError {
        case emptyModel, writeFailed

        var errorDescription: String? {
            switch self {
            case .emptyModel: return "This capture has no geometry to export."
            case .writeFailed: return "The file could not be written."
            }
        }
    }

    static func export(name: String, source: URL, format: ExportFormat) throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let output = dir.appendingPathComponent("\(fileName(from: name)).\(format.rawValue)")

        // Same format as stored: hand over an untouched copy (keeps textures for USDZ).
        if source.pathExtension.lowercased() == format.rawValue {
            try fm.copyItem(at: source, to: output)
            return output
        }

        let mesh = try ModelLoader.load(url: source).flattenedMesh()
        guard !mesh.isEmpty else { throw ExportError.emptyModel }
        // USDZ and GLB carry the scan's photo texture when it has one. OBJ, PLY and STL are
        // single plain files and keep per-point colour (or none, for STL).
        let texture = source.pathExtension.lowercased() == "ply"
            ? MeshTexture.load(beside: source, vertexCount: mesh.vertexCount, triangleCount: mesh.triangleCount) : nil

        switch format {
        case .usdz:
            let scene = SCNScene()
            // Colour goes out as a texture: AR Quick Look does not draw vertex colours.
            let photo = texture.flatMap { mesh.makeNode(texture: $0, forExport: true) }
            scene.rootNode.addChildNode(photo ?? (mesh.hasColors ? mesh.makeTexturedNode() : mesh.makeNode()))
            guard scene.write(to: output, options: nil, delegate: nil, progressHandler: nil) else {
                throw ExportError.writeFailed
            }
        case .glb:
            try MeshIO.glbData(mesh, name: fileName(from: name), texture: texture).write(to: output, options: .atomic)
        case .obj:
            try MeshIO.objData(mesh, name: fileName(from: name)).write(to: output, options: .atomic)
        case .ply:
            try MeshIO.plyData(mesh).write(to: output, options: .atomic)
        case .stl:
            try MeshIO.stlData(mesh).write(to: output, options: .atomic)
        }
        return output
    }

    /// MIME type for serving the format over HTTP.
    static func contentType(for format: ExportFormat) -> String {
        switch format {
        case .usdz: return "model/vnd.usdz+zip"
        case .glb: return "model/gltf-binary"
        case .obj: return "model/obj"
        case .ply: return "application/octet-stream"
        case .stl: return "model/stl"
        }
    }

    static func fileName(from name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let cleaned = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "-")
        return cleaned.isEmpty ? "Scan" : cleaned
    }
}
