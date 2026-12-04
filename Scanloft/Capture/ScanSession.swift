import CoreVideo
import Foundation
import simd

/// The camera pictures of one scan, kept as files so a long scan does not fill the phone's
/// memory.
///
/// While a scan is going on, or paused to be carried on later, its pictures live in one
/// working folder that iOS never clears by itself. When the scan is finished the folder is
/// filed away inside that scan's own folder, together with ARKit's map of the place. With
/// those, the scan's texture can be built again, and the scan itself can be continued
/// later: the phone finds its place from the map and adds to what is there. They stay
/// until the scan is deleted or its owner removes them to free space.
struct ScanSession {
    /// One kept picture and how it was taken.
    struct Photo: Codable, Equatable {
        var file: String
        var width: Int
        var height: Int
        /// fx, fy, cx, cy for a picture of that size.
        var lens: [Float]
        /// The camera-to-world transform, column by column, in the scan's own coordinates.
        var transform: [Float]
        /// How far movement is thought to have smeared the picture, in pixels.
        var blur: Float
        var time: Double

        init(file: String, width: Int, height: Int, intrinsics: simd_float3x3, cameraTransform: simd_float4x4, blur: Float, time: Double) {
            self.file = file
            self.width = width
            self.height = height
            lens = [intrinsics.columns.0.x, intrinsics.columns.1.y, intrinsics.columns.2.x, intrinsics.columns.2.y]
            transform = (0..<4).flatMap { column in (0..<4).map { cameraTransform[column][$0] } }
            self.blur = blur
            self.time = time
        }

        var cameraTransform: simd_float4x4 {
            guard transform.count == 16 else { return matrix_identity_float4x4 }
            return simd_float4x4(columns: (SIMD4(transform[0], transform[1], transform[2], transform[3]),
                                           SIMD4(transform[4], transform[5], transform[6], transform[7]),
                                           SIMD4(transform[8], transform[9], transform[10], transform[11]),
                                           SIMD4(transform[12], transform[13], transform[14], transform[15])))
        }
    }

    /// What is written beside the pictures when the scan is saved.
    struct Manifest: Codable, Equatable {
        var version = 1
        /// The saved scan these pictures belong to.
        var capture: UUID
        /// How far the saved model was moved from where it was scanned (it is stored
        /// centred, on the ground). Camera positions move by the same amount.
        var offset: [Float]
        var photos: [Photo]
    }

    static let manifestName = "session.json"
    /// ARKit's archived map of the place, kept beside a finished scan's pictures.
    static let mapName = "worldmap.bin"

    var mapURL: URL { folder.appendingPathComponent(Self.mapName) }
    var hasMap: Bool { FileManager.default.fileExists(atPath: mapURL.path) }

    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ScanSessions", isDirectory: true)
    }

    let folder: URL

    /// Where the scan in progress (or paused) keeps its pictures. Not in the cache: a paused
    /// scan has to survive until its owner comes back to it.
    static var workingFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("UnfinishedScan", isDirectory: true)
    }

    /// Starts a new scan's working folder, clearing whatever was there. Callers must have
    /// made sure nobody wants a paused scan that may be in it.
    static func startNew(at folder: URL = ScanSession.workingFolder) -> ScanSession {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // Hundreds of megabytes of pictures do not belong in a device backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var marked = folder
        try? marked.setResourceValues(values)
        return ScanSession(folder: folder)
    }

    /// The working folder as it is, to carry on a paused scan.
    static func resume(at folder: URL = ScanSession.workingFolder) -> ScanSession {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return ScanSession(folder: folder)
    }

    /// Files a finished scan's pictures away: writes their manifest, keeps the map of the
    /// place, drops what only a paused scan needs, and moves the folder to `destination`
    /// (inside the finished scan's own folder), in place of whatever was there. Returns
    /// where they now are; the picture files have moved, so frames must be listed again
    /// from the returned session.
    /// - Parameter worldMap: ARKit's map as it was when the scan was finished. Nil keeps
    ///   the map the scan was last paused with, if it has one.
    func archive(_ manifest: Manifest, worldMap: Data?, to destination: URL) -> ScanSession {
        let fm = FileManager.default
        save(manifest)
        if let worldMap {
            try? worldMap.write(to: mapURL, options: .atomic)
        } else if !hasMap {
            try? fm.moveItem(at: folder.appendingPathComponent(ScanDraftStore.mapName), to: mapURL)
        }
        ScanDraftStore.removeDraftFiles(in: folder)
        try? fm.removeItem(at: destination)
        try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: folder, to: destination)
            // Hundreds of megabytes of pictures do not belong in a device backup.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var marked = destination
            try? marked.setResourceValues(values)
            return ScanSession(folder: destination)
        } catch {
            // Left where it is, it still serves this scan; it is cleared when the next one starts.
            return self
        }
    }

    /// The pictures kept in a folder and their record, if there are any.
    static func kept(in folder: URL) -> (session: ScanSession, manifest: Manifest)? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(manifestName)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return nil }
        return (ScanSession(folder: folder), manifest)
    }

    /// How much space the folder's files take, in bytes.
    var byteCount: Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            total += ((try? fm.attributesOfItem(atPath: folder.appendingPathComponent(name).path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }

    func url(for photo: Photo) -> URL { folder.appendingPathComponent(photo.file) }
    static func fileName(_ number: Int) -> String { String(format: "photo-%05d.jpg", number) }

    func save(_ manifest: Manifest) {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: folder.appendingPathComponent(Self.manifestName), options: .atomic)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    /// Where earlier versions of the app kept the latest finished scan's pictures: in the
    /// cache, without a map. Still looked in, so such a scan's texture can be rebuilt.
    static func saved(for capture: UUID, in root: URL = ScanSession.root) -> (session: ScanSession, manifest: Manifest)? {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(manifestName)),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.capture == capture else { continue }
            return (ScanSession(folder: folder), manifest)
        }
        return nil
    }

    /// Removes the kept pictures of a scan that is being deleted.
    static func removeSaved(for capture: UUID, in root: URL = ScanSession.root) {
        saved(for: capture, in: root)?.session.remove()
    }

    /// The pictures as the texture builder wants them, in the saved model's coordinates.
    /// Pictures whose file has gone are left out.
    func frames(_ photos: [Photo], movedBy offset: SIMD3<Float> = .zero) -> [TextureFrame] {
        photos.compactMap { photo in
            guard photo.lens.count == 4, photo.width > 0, photo.height > 0,
                  FileManager.default.fileExists(atPath: url(for: photo).path) else { return nil }
            var lens = matrix_identity_float3x3
            lens.columns.0.x = photo.lens[0]; lens.columns.1.y = photo.lens[1]
            lens.columns.2.x = photo.lens[2]; lens.columns.2.y = photo.lens[3]
            var pose = photo.cameraTransform
            pose.columns.3 += SIMD4(offset, 0)
            return TextureFrame(width: photo.width, height: photo.height, intrinsics: lens, cameraTransform: pose,
                                jpeg: nil, pixels: nil, file: url(for: photo), blur: photo.blur)
        }
    }
}

/// Builds a scan's photo texture straight into the scan's folder.
enum ScanTexturer {
    /// Writes the texture's pages and then, last, its layout file, so the scan either has a
    /// whole texture or none. Pure file and CPU work: call it off the main thread.
    /// - Returns: what was made, including why there is no texture when there is none.
    static func build(mesh: MeshData, frames: [TextureFrame], into folder: URL,
                      settings: TextureBaker.Settings = .forThisDevice, progress: ((Double) -> Void)? = nil) -> ScanInfo {
        let started = Date()
        var info = attempt(mesh: mesh, frames: frames, into: folder, settings: settings, progress: progress)
        info.seconds = Date().timeIntervalSince(started)
        return info
    }

    private static func attempt(mesh: MeshData, frames: [TextureFrame], into folder: URL,
                                settings: TextureBaker.Settings, progress: ((Double) -> Void)?) -> ScanInfo {
        var info = ScanInfo(photos: frames.count)
        let blurs = frames.map(\.blur).sorted()
        if !blurs.isEmpty { info.typicalBlur = blurs[blurs.count / 2] }
        MeshTexture.removeFiles(in: folder)
        guard !frames.isEmpty else {
            info.note = "No photos were kept during the scan"
            return info
        }
        do {
            let baked = try TextureBaker.bake(positions: mesh.positions, indices: mesh.indices, frames: frames,
                                              fallbackColors: mesh.hasColors ? mesh.colors : nil, settings: settings,
                                              progress: progress) { number, page in
                guard let jpeg = MeshTexture.jpeg(page) else { throw CocoaError(.fileWriteUnknown) }
                try jpeg.write(to: folder.appendingPathComponent(MeshTexture.pageName(number)), options: .atomic)
            }
            guard let baked else {
                MeshTexture.removeFiles(in: folder)
                info.note = "The photos covered too little of the scan"
                return info
            }
            try MeshTexture.skinData(baked.skin).write(to: folder.appendingPathComponent(MeshTexture.skinName), options: .atomic)
            info.pages = baked.pageSizes.count
            info.photosUsed = baked.framesUsed
            info.coverage = baked.coverage
            info.millimetresPerTexel = baked.texelsPerMetre > 0 ? 1000 / baked.texelsPerMetre : nil
            info.pageFill = baked.fill
        } catch {
            MeshTexture.removeFiles(in: folder)
            info.note = "The texture could not be saved"
        }
        return info
    }
}

extension TextureBaker.Settings {
    /// Fewer pages on phones with less memory: every page is held in memory while a scan is shown.
    static var forThisDevice: TextureBaker.Settings {
        var settings = TextureBaker.Settings()
        let gigabytes = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        settings.maxPages = gigabytes >= 7 ? 8 : gigabytes >= 5 ? 6 : 4
        return settings
    }
}

/// Makes an independent copy of a camera image, so the camera gets its own buffer back at
/// once while the copy waits to be compressed.
enum PixelBufferCopy {
    static func copy(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        var made: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, CVPixelBufferGetPixelFormatType(source),
                                  attributes as CFDictionary, &made) == kCVReturnSuccess, let copy = made else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        if CVPixelBufferIsPlanar(source) {
            for plane in 0..<CVPixelBufferGetPlaneCount(source) {
                guard let from = CVPixelBufferGetBaseAddressOfPlane(source, plane), let to = CVPixelBufferGetBaseAddressOfPlane(copy, plane) else { return nil }
                let rows = CVPixelBufferGetHeightOfPlane(source, plane)
                let fromStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane), toStride = CVPixelBufferGetBytesPerRowOfPlane(copy, plane)
                for row in 0..<rows { memcpy(to + row * toStride, from + row * fromStride, min(fromStride, toStride)) }
            }
        } else {
            guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(copy) else { return nil }
            let fromStride = CVPixelBufferGetBytesPerRow(source), toStride = CVPixelBufferGetBytesPerRow(copy)
            for row in 0..<height { memcpy(to + row * toStride, from + row * fromStride, min(fromStride, toStride)) }
        }
        // Colour information (which YCbCr matrix, which primaries) travels as attachments.
        if let attachments = CVBufferCopyAttachments(source, .shouldPropagate) {
            CVBufferSetAttachments(copy, attachments, .shouldPropagate)
        }
        return copy
    }
}
