import Foundation
import simd

/// Turns what a scan left behind into a stored, textured capture. Used by the scan screen
/// when a scan is finished, and by the library to finish a paused scan without the camera.
@MainActor
enum ScanFinisher {
    enum Problem: Error, LocalizedError {
        case nothingScanned, nothingSaved

        var errorDescription: String? {
            switch self {
            case .nothingScanned: return "Nothing has been mapped yet. Move the phone slowly across the surfaces you want to capture."
            case .nothingSaved: return "The saved scan could not be read."
            }
        }
    }

    /// Stores the scan, then builds its texture into its folder. A new scan becomes a new
    /// capture; an addition to an existing scan updates that capture, keeping its name and
    /// whatever was measured or placed on it. Throws only when the scan itself could not
    /// be stored; in that case nothing has been moved or removed, so a paused scan is
    /// still there to try again.
    /// - Parameters:
    ///   - session: the folder the scan's photos are in. Once the scan is stored they are
    ///     filed away with it, so its texture can be built again and it can be added to later.
    ///   - report: what is being done, and how far along it is when that is known.
    static func finish(_ snapshot: ScanSnapshot, session: ScanSession?, store: CaptureStore,
                       report: @escaping @MainActor (String, Double?) -> Void) async throws -> Capture {
        report("Saving the scan…", nil)
        let scan = await Task.detached(priority: .userInitiated) { LiDARScanController.prepare(snapshot) }.value
        guard !scan.mesh.isEmpty else { throw Problem.nothingScanned }
        let capture: Capture
        if let id = snapshot.extending, store.capture(id) != nil {
            // The new model replaces the old one. Its old texture no longer fits and goes;
            // the new one is built below from every photo, earlier and new.
            try store.replaceMesh(scan.mesh, for: id)
            capture = store.capture(id) ?? store.captures[0]
        } else {
            capture = try store.add(mesh: scan.mesh, name: store.suggestedName(for: .lidar), kind: .lidar)
        }

        // The scan is now safely stored. Everything after this only improves how it looks.
        var frames = scan.frames
        if let session {
            // Filing the photos away moves them, so they are listed again from where they now are.
            let filed = session.archive(ScanSession.Manifest(capture: capture.id, offset: [scan.offset.x, scan.offset.y, scan.offset.z],
                                                             photos: snapshot.photos),
                                        worldMap: snapshot.worldMap, to: store.layout.scanFolder(for: capture.id))
            frames = filed.frames(snapshot.photos, movedBy: scan.offset)
        }
        report("Building the photo texture…", 0)
        let folder = store.folder(for: capture.id)
        var info = await Task.detached(priority: .userInitiated) { [frames] in
            ScanTexturer.build(mesh: scan.mesh, frames: frames, into: folder) { value in
                Task { @MainActor in report("Building the photo texture…", value) }
            }
        }.value
        info.lowLightShare = snapshot.lowLightShare
        if !snapshot.notes.isEmpty { info.pauseNotes = snapshot.notes }
        if !info.isTextured {
            report("Sharpening the colours…", nil)
            let finer = await Task.detached(priority: .userInitiated) { LiDARScanController.finerColour(scan) }.value
            if let finer { try? store.replaceMesh(finer, for: capture.id) }
        }
        store.textureChanged(for: capture.id, info: info)
        return store.capture(capture.id) ?? capture
    }

    /// Finishes the paused scan as it stands, from what is saved of it.
    static func finishPaused(in folder: URL = ScanSession.workingFolder, store: CaptureStore,
                             report: @escaping @MainActor (String, Double?) -> Void) async throws -> Capture {
        report("Opening the saved scan…", nil)
        guard let draft = ScanDraftStore.load(in: folder) else { throw Problem.nothingSaved }
        // An addition to a finished scan to which nothing was added: the scan is already
        // finished. Leave it, and its texture, exactly as they are.
        if let id = draft.extends, let capture = store.capture(id), draft.triangleCount == capture.triangleCount,
           let kept = ScanSession.kept(in: store.layout.scanFolder(for: id)), kept.manifest.photos == draft.photos {
            ScanDraftStore.discard(in: folder)
            return capture
        }
        let mesh = await Task.detached(priority: .userInitiated) { ScanDraftStore.mesh(in: folder) }.value
        guard let mesh, !mesh.isEmpty else { throw Problem.nothingSaved }
        let session = ScanSession.resume(at: folder)
        var snapshot = ScanSnapshot(mesh: MeshData(), keyframes: [], frames: session.frames(draft.photos), photos: draft.photos,
                                    lowLightShare: draft.photosTaken > 0 ? Float(draft.photosInPoorLight) / Float(draft.photosTaken) : nil,
                                    earlier: mesh, notes: draft.notes + ["finished as it was, without the camera"])
        snapshot.extending = draft.extends
        snapshot.fixedOffset = draft.fixedOffset.flatMap { $0.count == 3 ? SIMD3($0[0], $0[1], $0[2]) : nil }
        return try await finish(snapshot, session: session, store: store, report: report)
    }
}

/// Turns a finished scan back into a scan in progress, so it can be added to.
enum ScanContinuation {
    enum Problem: Error, LocalizedError {
        case nothingKept, unreadable

        var errorDescription: String? {
            switch self {
            case .nothingKept: return "This scan's photos and its map of the place are no longer on the phone, so it cannot be added to."
            case .unreadable: return "This scan could not be read."
            }
        }
    }

    /// Sets up the working folder as a paused scan made from the capture: its model moved
    /// back to where it was scanned, copies of its photos, and its map of the place. The
    /// capture itself is not touched, so abandoning the addition loses nothing.
    /// Reads and writes the whole model: call it off the main thread. Whatever was in the
    /// working folder is replaced, so callers must have asked about a paused scan first.
    static func begin(_ capture: Capture, layout: CaptureLayout, working: URL = ScanSession.workingFolder) throws {
        let fm = FileManager.default
        guard let kept = ScanSession.kept(in: layout.scanFolder(for: capture.id)), kept.manifest.capture == capture.id,
              kept.session.hasMap, let map = try? Data(contentsOf: kept.session.mapURL, options: .mappedIfSafe) else { throw Problem.nothingKept }
        guard var mesh = try? MeshIO.readPLY(try Data(contentsOf: layout.modelURL(for: capture), options: .mappedIfSafe)), !mesh.isEmpty,
              kept.manifest.offset.count == 3 else { throw Problem.unreadable }
        let offset = SIMD3(kept.manifest.offset[0], kept.manifest.offset[1], kept.manifest.offset[2])
        // The stored model was moved to sit on the ground; the map and the photos are still
        // where the scan was made.
        mesh.translate(by: -offset)

        let session = ScanSession.startNew(at: working)
        var photos: [ScanSession.Photo] = []
        var highest = -1
        for photo in kept.manifest.photos {
            // On the phone's file system a copy shares the original's storage until one of them changes.
            guard (try? fm.copyItem(at: kept.session.url(for: photo), to: session.url(for: photo))) != nil else { continue }
            photos.append(photo)
            if let number = Int(photo.file.filter(\.isNumber)) { highest = max(highest, number) }
        }
        let draft = ScanDraft(savedAt: Date(), photos: photos, nextPhotoNumber: max(highest + 1, photos.count), photoSpacing: 0.25,
                              photosTaken: photos.count, photosInPoorLight: 0, canResume: true, vertexCount: 0, triangleCount: 0,
                              notes: ["\(ISO8601DateFormatter().string(from: Date())) reopened to add to \(capture.id.uuidString)"],
                              extends: capture.id, fixedOffset: kept.manifest.offset)
        try ScanDraftStore.save(draft, mesh: mesh, worldMap: map, in: working)
    }
}
