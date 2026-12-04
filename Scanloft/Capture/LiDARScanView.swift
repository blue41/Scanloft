import ARKit
import CoreImage
import RealityKit
import SwiftUI

/// Everything a scan leaves behind when it stops: the mesh, small pictures for per-point
/// colour, and the photos for the texture.
struct ScanSnapshot {
    var mesh: MeshData
    var keyframes: [VertexColorizer.Keyframe]
    var frames: [TextureFrame]
    /// The records of the photos kept on disk, to be saved with them. Empty in tests.
    var photos: [ScanSession.Photo] = []
    /// The share of the photos that were taken in poor light, when that was measured.
    var lowLightShare: Float?
    /// For a scan that was paused and carried on: what was scanned before the pause,
    /// already coloured, in the same coordinates. `mesh` then holds only what came after.
    var earlier: MeshData?
    /// What happened each time the scan was saved for later or picked up again.
    var notes: [String] = []
    /// ARKit's map of the place as it was when the scan stopped, to be kept with the scan
    /// so that it can be added to later.
    var worldMap: Data?
    /// The finished scan this one adds to, if it is an addition rather than a new scan.
    var extending: UUID?
    /// When adding to a finished scan: how far its stored model sits from where it was
    /// scanned. The enlarged model is moved by the same amount, not centred afresh, so
    /// what was measured or placed on it stays put.
    var fixedOffset: SIMD3<Float>?
}

/// A scan made ready to store: tidied, moved to sit centred on the ground, with per-point
/// colour. The camera positions are moved with it, so they still line up.
struct PreparedScan {
    var mesh: MeshData
    /// How far everything was moved from where it was scanned.
    var offset: SIMD3<Float>
    var keyframes: [VertexColorizer.Keyframe]
    var frames: [TextureFrame]
    /// True when part of the scan was made before a pause; its small pictures are gone.
    var resumed = false
}

/// A finished scan, ready to store.
struct FinishedScan {
    var mesh: MeshData
    /// The photo texture, or nil when the scan could only be given per-point colour.
    var texture: MeshTexture?
}

/// Judges how much the phone's movement smears a picture.
enum MotionGate {
    /// Fastest turn (radians per second) and travel (metres per second) that still count as steady.
    static let maxTurnRate: Float = 0.6
    static let maxSpeed: Float = 0.7
    /// A photo thought to be smeared by no more than this many pixels is taken at once.
    static let sharpBlur: Float = 1.5
    /// How long to wait for a sharp moment before settling for the least smeared picture seen.
    static let patience: TimeInterval = 0.6
    /// Surfaces are taken to be about this far away when judging how far walking smears them.
    static let typicalDistance: Float = 1.5

    /// How fast the phone turned (radians per second) and travelled (metres per second) between two poses.
    static func motion(from previous: simd_float4x4, to current: simd_float4x4, seconds: Float) -> (turnRate: Float, speed: Float) {
        guard seconds > 1e-4 else { return (0, 0) }
        let moved = simd_distance(previous.columns.3, current.columns.3)
        let a = simd_normalize(SIMD3(previous.columns.2.x, previous.columns.2.y, previous.columns.2.z))
        let b = simd_normalize(SIMD3(current.columns.2.x, current.columns.2.y, current.columns.2.z))
        let turned = acos(min(1, max(-1, simd_dot(a, b))))
        return (turned / seconds, moved / seconds)
    }

    static func isSteady(from previous: simd_float4x4, to current: simd_float4x4, seconds: Float) -> Bool {
        let motion = motion(from: previous, to: current, seconds: seconds)
        return motion.turnRate <= maxTurnRate && motion.speed <= maxSpeed
    }

    /// How many pixels a picture is smeared by, for a shutter open `exposure` seconds on a
    /// camera whose focal length is `focal` pixels.
    static func blur(turnRate: Float, speed: Float, exposure: Float, focal: Float) -> Float {
        (turnRate + speed / typicalDistance) * exposure * focal
    }
}

/// Drives an ARKit scene-reconstruction session and turns the result into a `MeshData`.
final class LiDARScanController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var vertexCount = 0
    @Published var photoCount = 0
    @Published var hint: String? = "Move slowly to start mapping"
    /// How well the camera is capturing right now: how sharp a photo taken this instant would be.
    @Published private(set) var health = CaptureHealth(trouble: "Starting")
    /// The share of the photos kept so far that are sharp, once there are enough to say.
    @Published private(set) var sharpShare: Double?
    /// The model so far, for the live 3D preview. Only kept up to date while the preview is on.
    @Published private(set) var preview: ScanPreview?
    @Published private(set) var devicePosition: SIMD3<Float>?
    var previewEnabled = false

    /// True when this scan carries on one that was paused earlier.
    let resuming: Bool
    /// True while a resumed scan is still looking for a place it recognises. Nothing new
    /// is recorded until it has found one, because until then it does not know where it is.
    @Published private(set) var findingPlace = false
    /// When the search for a recognised place started, for offering a way out if it drags on.
    private(set) var findingSince: Date?
    /// False from the start of a resumed scan until it has found its place.
    private var placed = true
    private var hasMap = false
    private var savingForLater = false
    /// Callers that asked for a save while one was already under way; they get its result.
    private var saveWaiters: [(SavedForLater) -> Void] = []
    /// Held while a paused scan is written, and when saving is closed for good, so that a
    /// save started in the background can never write after the scan was finished or discarded.
    private let draftGate = NSLock()
    private var savesAllowed = true
    private var draftNotes: [String] = []
    /// The finished scan being added to, and where its model sits; nil for a new scan.
    private var extending: UUID?
    private var fixedOffset: [Float]?
    /// False once the scan is being finished: nothing more is recorded after that.
    private var recording = true
    /// What was scanned before the pause. Loaded off the main thread; `earlierReady` is
    /// left once it is there (or known to be missing).
    private let earlierReady = DispatchGroup()
    private let earlierLock = NSLock()
    private var earlierMesh: MeshData?
    private var earlierVertices = 0
    private var earlierPreview: (geometry: SCNGeometry, bounds: MeshData.Bounds)?

    init(resuming: Bool = false) {
        self.resuming = resuming
        super.init()
    }

    private var previewBusy = false
    private var previewVersion = 0
    private var lastPreviewTime: TimeInterval = 0
    private let previewQueue = DispatchQueue(label: "dev.scanloft.scan-preview", qos: .userInitiated)
    /// How often the preview is rebuilt, in seconds.
    private static let previewInterval: TimeInterval = 1.5

    private weak var arView: ARView?
    private var previousPose: simd_float4x4?
    private var previousTime: TimeInterval = 0
    private var lastStatsTime: TimeInterval = 0
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    // Small pictures for per-point colour, kept in memory.
    private var keyframes: [VertexColorizer.Keyframe] = []
    private var lastKeyframePose: simd_float4x4?
    private var skippedForMotion = 0
    private var budget = KeyframeBudget(limit: 90)
    private static let keyframeWidth = 480

    // Full-size photos for the texture, kept on disk.
    /// Photos are kept at up to this width: the camera's own, on current phones.
    private static let photoWidth = 1920
    /// The most photos one scan keeps. Past it, every other one is dropped and they are taken further apart.
    private static let photoLimit = 900
    private var session: ScanSession?
    private var lastPhotoPose: simd_float4x4?
    private var photoNumber = 0
    private var candidate: Shot?
    private var waitingSince: TimeInterval?
    private var meter = CaptureHealthMeter()
    private var lightMeter = LightMeter()
    private var lastLightTime: TimeInterval = 0
    private var photosTaken = 0
    private var photosInPoorLight = 0
    /// What ARKit says is wrong with tracking, in a couple of words for the health badge.
    private var trackingTrouble: (label: String, tooFast: Bool)? = ("Starting", false)
    private let buzzer = UINotificationFeedbackGenerator()
    private let photoQueue = DispatchQueue(label: "dev.scanloft.scan-photos", qos: .userInitiated)
    private let photoLock = NSLock()
    // These three are shared with the photo queue and only touched while holding `photoLock`.
    private var photos: [ScanSession.Photo] = []
    private var photoBudget = KeyframeBudget(limit: LiDARScanController.photoLimit, minDistance: 0.25, turnDot: 0.966)
    private var compressing = 0

    /// A camera image waiting to be kept as a photo.
    private struct Shot {
        var image: CVPixelBuffer
        var intrinsics: simd_float3x3
        var pose: simd_float4x4
        var blur: Float
        var time: TimeInterval
    }

    func attach(_ view: ARView) {
        arView = view
        var worldMap: ARWorldMap?
        if resuming, let draft = ScanDraftStore.load() {
            // Carry on from the paused scan: its photos stay where they are, new ones are added.
            session = ScanSession.resume()
            photoLock.withLock {
                photos = draft.photos
                photoBudget = KeyframeBudget(limit: Self.photoLimit, minDistance: draft.photoSpacing, turnDot: 0.966)
            }
            photoNumber = draft.nextPhotoNumber
            photosTaken = draft.photosTaken
            photosInPoorLight = draft.photosInPoorLight
            photoCount = draft.photos.count
            earlierVertices = draft.vertexCount
            vertexCount = draft.vertexCount
            draftNotes = draft.notes
            extending = draft.extends
            fixedOffset = draft.fixedOffset
            if let data = ScanDraftStore.worldMap() {
                worldMap = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data)
            }
            hasMap = worldMap != nil
            draftNotes.append("\(Self.stamp()) resumed, map \(hasMap ? "loaded (\(worldMap?.anchors.count ?? 0) anchors)" : "could not be loaded")")
            placed = false
            findingPlace = true
            findingSince = Date()
            hint = Self.findPlaceHint
            trackingTrouble = ("Finding your place", false)
            earlierReady.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let mesh = ScanDraftStore.mesh()
                var preview: (SCNGeometry, MeshData.Bounds)?
                if let mesh, let made = ScanPreview.make(from: mesh, version: 0) { preview = (made.geometry, made.bounds) }
                guard let self else { return }
                self.earlierLock.withLock { self.earlierMesh = mesh }
                self.earlierReady.leave()
                DispatchQueue.main.async { self.earlierPreview = preview.map { (geometry: $0.0, bounds: $0.1) } }
            }
        } else {
            session = ScanSession.startNew()
        }
        view.automaticallyConfigureSession = false
        view.environment.sceneUnderstanding.options = []
        view.debugOptions.insert(.showSceneUnderstanding)
        view.renderOptions.insert(.disableMotionBlur)
        view.session.delegate = self

        let configuration = ARWorldTrackingConfiguration()
        configuration.sceneReconstruction = .mesh
        configuration.environmentTexturing = .none
        configuration.planeDetection = []
        // The light estimate feeds the lighting warning.
        configuration.isLightEstimationEnabled = true
        // With the paused scan's map, ARKit looks for a place it recognises and, once it
        // has found one, uses the same coordinates as before the pause.
        configuration.initialWorldMap = worldMap
        view.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    static let findPlaceHint = "Point the phone at a part you already scanned"

    /// What a save for later left on disk.
    enum SavedForLater {
        /// The scan and ARKit's map of the place: it can be carried on.
        case toCarryOn
        /// The scan, but no map: it can only be finished as it is.
        case toFinishOnly
        case nothing
    }

    private static func savedState(in folder: URL) -> SavedForLater {
        guard let draft = ScanDraftStore.load(in: folder) else { return .nothing }
        return draft.canResume ? .toCarryOn : .toFinishOnly
    }

    private static func stamp() -> String { ISO8601DateFormatter().string(from: Date()) }

    /// After the app has been in the background, look for the place again instead of
    /// carrying on from where the phone was: it has usually moved.
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }

    /// True when there is anything worth keeping: something mapped, a photo, or a paused scan being carried on.
    var hasWork: Bool { resuming || vertexCount > 0 || photoCount > 0 }

    /// True when this scan adds to a finished one rather than being a scan of its own.
    var isAddition: Bool { extending != nil }
    /// True when an addition has not found its place, so nothing has been added: the
    /// finished scan is best left exactly as it is.
    var nothingAdded: Bool { isAddition && !placed }

    /// Saves the scan as it stands, to be carried on or finished later. Call it while the
    /// camera is still running: ARKit's map of the place can only be had then.
    /// - Parameter completion: called on the main thread with what is now on disk.
    func saveForLater(completion: @escaping (SavedForLater) -> Void) {
        // One save at a time: a second request waits for the first and shares its result.
        guard !savingForLater else { return saveWaiters.append(completion) }
        // A resumed scan that never found its place has nothing new, and saving now would
        // put a useless map in place of a good one: what is already saved stays as it is.
        guard placed else { return completion(Self.savedState(in: session?.folder ?? ScanSession.workingFolder)) }
        savingForLater = true
        let snapshot = self.snapshot()
        let folder = session?.folder ?? ScanSession.workingFolder
        let spacing = photoLock.withLock { photoBudget.minDistance }
        var draft = ScanDraft(savedAt: Date(), photos: snapshot.photos, nextPhotoNumber: photoNumber, photoSpacing: spacing,
                              photosTaken: photosTaken, photosInPoorLight: photosInPoorLight, canResume: false,
                              vertexCount: 0, triangleCount: 0, notes: draftNotes, extends: extending, fixedOffset: fixedOffset)
        currentWorldMap { [weak self] mapData, note in
            DispatchQueue.global(qos: .userInitiated).async {
                let whole = ScanMerge.whole(earlier: snapshot.earlier, newer: snapshot.mesh, keyframes: snapshot.keyframes)
                draft.notes.append("\(Self.stamp()) saved: \(note), \(snapshot.mesh.vertexCount) new points, \(snapshot.photos.count) photos")
                var saved = SavedForLater.nothing
                if let self, !whole.isEmpty {
                    // Not once the scan has been finished or discarded: its folder is no longer this scan's.
                    self.draftGate.lock()
                    if self.savesAllowed, (try? ScanDraftStore.save(draft, mesh: whole, worldMap: mapData, in: folder)) != nil {
                        saved = Self.savedState(in: folder)
                    }
                    self.draftGate.unlock()
                }
                DispatchQueue.main.async {
                    guard let self else { return completion(saved) }
                    self.draftNotes = draft.notes
                    self.savingForLater = false
                    let waiting = self.saveWaiters
                    self.saveWaiters = []
                    completion(saved)
                    for waiter in waiting { waiter(saved) }
                }
            }
        }
    }

    /// Asks ARKit for its map of the place, archived, with a few words on how that went.
    /// The camera must still be running. Answers once, on the main thread, within a few
    /// seconds whatever happens: without a map the scan is still kept, it just cannot be
    /// added to later.
    func currentWorldMap(completion: @escaping (Data?, String) -> Void) {
        // Before a resumed scan has found its place, any map would be of somewhere unknown.
        guard placed, let running = arView?.session else { return completion(nil, "no map (not asked for)") }
        // How well ARKit says it knows the place: a map taken before the room is well
        // mapped may not be recognised later.
        let mapping: String
        switch running.currentFrame?.worldMappingStatus {
        case .mapped: mapping = "mapped"
        case .extending: mapping = "extending"
        case .limited: mapping = "limited"
        case .notAvailable: mapping = "not available"
        default: mapping = "unknown"
        }
        var answered = false
        let answer: (ARWorldMap?, String) -> Void = { map, note in
            guard !answered else { return }
            answered = true
            DispatchQueue.global(qos: .userInitiated).async {
                let data = map.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
                DispatchQueue.main.async { completion(data, data != nil ? note : (map == nil ? note : "no map (could not be archived)")) }
            }
        }
        running.getCurrentWorldMap { map, error in
            DispatchQueue.main.async { answer(map, map != nil ? "map saved (mapping \(mapping))" : "no map (\(error?.localizedDescription ?? "unknown"), mapping \(mapping))") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { answer(nil, "no map (ARKit did not answer, mapping \(mapping))") }
    }

    /// Stops taking photos and small pictures, ahead of finishing: what is on disk from
    /// now on is exactly what the finished scan will be made of.
    func endRecording() {
        recording = false
    }

    func setMeshOverlay(_ visible: Bool) {
        guard let arView else { return }
        if visible {
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }
    }

    func stop() {
        arView?.session.pause()
    }

    /// Throws away a scan that is not being kept: its photos and, if it was a paused scan
    /// being carried on, everything saved of it.
    func discard() {
        closeSaving()
        photoQueue.sync {}
        session?.remove()
        session = nil
    }

    /// Call before the scan is finished or discarded. Waits for a save that is being
    /// written right now, then makes sure no later one writes anything.
    func closeSaving() {
        draftGate.lock()
        savesAllowed = false
        draftGate.unlock()
    }

    /// Finishing did not work out, so the scan is still only here: allow saving it again.
    func reopenSaving() {
        draftGate.lock()
        savesAllowed = true
        draftGate.unlock()
    }

    /// The folder this scan's photos are in, for filing them away once the scan is finished.
    var photoSession: ScanSession? { session }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let pose = frame.camera.transform
        let motion = previousPose.map { MotionGate.motion(from: $0, to: pose, seconds: Float(frame.timestamp - previousTime)) }
        previousPose = pose
        previousTime = frame.timestamp
        // How far a photo taken this instant would be smeared by the phone's movement.
        let exposure = frame.camera.exposureDuration
        let blur = MotionGate.blur(turnRate: motion?.turnRate ?? 0, speed: motion?.speed ?? 0,
                                   exposure: Float(exposure > 0 ? exposure : 1.0 / 60), focal: frame.camera.intrinsics.columns.0.x)
        if meter.update(blur: blur, time: frame.timestamp, trouble: trackingTrouble?.label, movingTooFast: trackingTrouble?.tooFast ?? false) {
            buzzer.notificationOccurred(.warning)
        }
        // The light is judged a few times a second: it changes slowly, and reading the picture costs a little.
        if frame.timestamp - lastLightTime >= 0.3 {
            lastLightTime = frame.timestamp
            if lightMeter.update(ambient: frame.lightEstimate.map { Float($0.ambientIntensity) },
                                 brightness: Self.brightness(of: frame.capturedImage), time: frame.timestamp) {
                buzzer.notificationOccurred(.warning)
            }
        }
        var reading = meter.health
        reading.lighting = lightMeter.level
        if reading != health { health = reading }
        if case .normal = frame.camera.trackingState, placed, recording {
            recordKeyframeIfNeeded(frame, steady: motion.map { $0.turnRate <= MotionGate.maxTurnRate && $0.speed <= MotionGate.maxSpeed } ?? true)
            recordPhotoIfNeeded(frame, blur: blur)
        }
        refreshPreviewIfNeeded(frame)
        guard frame.timestamp - lastStatsTime > 0.5 else { return }
        lastStatsTime = frame.timestamp
        if previewEnabled {
            let t = frame.camera.transform.columns.3
            devicePosition = SIMD3(t.x, t.y, t.z)
        }
        var total = 0
        if placed { for case let anchor as ARMeshAnchor in frame.anchors { total += anchor.geometry.vertices.count } }
        vertexCount = total + earlierVertices
        let (kept, sharp) = photoLock.withLock { (photos.count, photos.filter { $0.blur <= CaptureHealthMeter.goodBlur }.count) }
        photoCount = kept
        sharpShare = kept >= 5 ? Double(sharp) / Double(kept) : nil
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        // `hint` says what to do about it; `trackingTrouble` is the couple of words on the health badge.
        if !placed {
            // A resumed scan stays "finding its place" until ARKit recognises somewhere from
            // the saved map; with no map to recognise, it never can.
            guard hasMap, case .normal = camera.trackingState else {
                hint = Self.findPlaceHint
                trackingTrouble = ("Finding your place", false)
                return
            }
            placed = true
            findingPlace = false
            var points = 0
            for case let anchor as ARMeshAnchor in arView?.session.currentFrame?.anchors ?? [] { points += anchor.geometry.vertices.count }
            let took = findingSince.map { String(format: "%.1f s", Date().timeIntervalSince($0)) } ?? "?"
            draftNotes.append("\(Self.stamp()) found its place after \(took); mesh already there: \(points) points")
            ScanDraftStore.note(draftNotes.last ?? "", in: self.session?.folder ?? ScanSession.workingFolder)
        }
        switch camera.trackingState {
        case .normal: hint = nil; trackingTrouble = nil
        case .notAvailable: hint = "Tracking unavailable"; trackingTrouble = ("No tracking", false)
        case .limited(.excessiveMotion): hint = "Slow down"; trackingTrouble = ("Too fast", true)
        case .limited(.insufficientFeatures): hint = "Point at a more detailed surface"; trackingTrouble = ("Tracking limited", false)
        case .limited(.initializing): hint = "Move slowly to start mapping"; trackingTrouble = ("Starting", false)
        case .limited(.relocalizing): hint = "Return to where you were scanning"; trackingTrouble = ("Lost position", false)
        case .limited: hint = "Tracking limited"; trackingTrouble = ("Tracking limited", false)
        }
    }

    /// Rebuilds the preview model from ARKit's mesh every second or two. The copying and
    /// building happen off the main thread, and a rebuild is skipped while one is running,
    /// so scanning itself is never held up.
    private func refreshPreviewIfNeeded(_ frame: ARFrame) {
        guard previewEnabled, !previewBusy, frame.timestamp - lastPreviewTime > Self.previewInterval else { return }
        // Only the mesh anchors are kept, never the camera frame itself.
        let anchors = placed ? frame.anchors.compactMap { $0 as? ARMeshAnchor } : []
        let before = earlierPreview
        guard !anchors.isEmpty || before != nil else { return }
        lastPreviewTime = frame.timestamp
        previewBusy = true
        previewVersion += 1
        let version = previewVersion
        previewQueue.async { [weak self] in
            var merged = MeshData()
            for anchor in anchors {
                merged.append(Self.meshData(from: anchor.geometry), transform: anchor.transform)
            }
            let built = ScanPreview.make(from: merged, version: version, earlier: before)
            DispatchQueue.main.async {
                guard let self else { return }
                if let built { self.preview = built }
                self.previewBusy = false
            }
        }
    }

    /// Keeps a small picture for per-point colour whenever the camera has moved or turned noticeably.
    private func recordKeyframeIfNeeded(_ frame: ARFrame, steady: Bool) {
        let pose = frame.camera.transform
        if let last = lastKeyframePose {
            let moved = simd_distance(pose.columns.3, last.columns.3)
            let facing = simd_dot(simd_normalize(pose.columns.2), simd_normalize(last.columns.2))
            guard budget.wants(moved: moved, facingDot: facing) else { return }
            // A picture taken mid-swing is smeared. Wait for a steadier moment, but not for
            // ever: after a short wait a slightly soft picture beats a gap.
            if !steady, skippedForMotion < 20 {
                skippedForMotion += 1
                return
            }
        }
        skippedForMotion = 0
        guard let keyframe = Self.makeKeyframe(pixelBuffer: frame.capturedImage, intrinsics: frame.camera.intrinsics,
                                               cameraTransform: pose, targetWidth: Self.keyframeWidth,
                                               context: ciContext) else { return }
        keyframes.append(keyframe)
        budget.trim(&keyframes)
        lastKeyframePose = pose
    }

    /// Keeps a full-size photo for the texture whenever the camera has moved or turned a
    /// little, choosing a moment when the phone is still enough for it to be sharp.
    private func recordPhotoIfNeeded(_ frame: ARFrame, blur: Float) {
        let pose = frame.camera.transform
        let (wanted, busy): (Bool, Bool) = photoLock.withLock {
            guard let last = lastPhotoPose else { return (true, compressing >= 3) }
            let moved = simd_distance(pose.columns.3, last.columns.3)
            let facing = simd_dot(simd_normalize(pose.columns.2), simd_normalize(last.columns.2))
            return (photoBudget.wants(moved: moved, facingDot: facing), compressing >= 3)
        }
        guard wanted, !busy else { return }
        // The image is copied, so ARKit gets its own buffer back straight away.
        func shot() -> Shot? {
            PixelBufferCopy.copy(frame.capturedImage).map {
                Shot(image: $0, intrinsics: frame.camera.intrinsics, pose: pose, blur: blur, time: frame.timestamp)
            }
        }
        if blur <= MotionGate.sharpBlur {
            if let sharp = shot() { keep(sharp) }
            return
        }
        // Not sharp: remember the best picture so far and wait a moment for a better one.
        if candidate == nil || blur < (candidate?.blur ?? .infinity) { candidate = shot() ?? candidate }
        if waitingSince == nil { waitingSince = frame.timestamp }
        if let since = waitingSince, frame.timestamp - since >= MotionGate.patience, let best = candidate { keep(best) }
    }

    private func keep(_ shot: Shot) {
        candidate = nil
        waitingSince = nil
        lastPhotoPose = shot.pose
        photosTaken += 1
        if lightMeter.level != .good { photosInPoorLight += 1 }
        guard let session else { return }
        let number = photoNumber
        photoNumber += 1
        photoLock.withLock { compressing += 1 }
        let context = ciContext
        photoQueue.async { [weak self] in
            let photo = Self.writePhoto(shot.image, intrinsics: shot.intrinsics, pose: shot.pose, blur: shot.blur, time: shot.time,
                                        number: number, session: session, context: context)
            guard let self else { return }
            let dropped: [ScanSession.Photo] = self.photoLock.withLock {
                self.compressing -= 1
                guard let photo else { return [] }
                self.photos.append(photo)
                return self.photoBudget.trim(&self.photos)
            }
            for old in dropped { try? FileManager.default.removeItem(at: session.url(for: old)) }
        }
    }

    /// Compresses a camera image, writes it into the session's folder and returns its record.
    private static func writePhoto(_ image: CVPixelBuffer, intrinsics: simd_float3x3, pose: simd_float4x4, blur: Float, time: TimeInterval,
                                   number: Int, session: ScanSession, context: CIContext) -> ScanSession.Photo? {
        guard let frame = makeTextureFrame(pixelBuffer: image, intrinsics: intrinsics, cameraTransform: pose,
                                           targetWidth: photoWidth, context: context), let jpeg = frame.jpeg else { return nil }
        // The smear was measured in the camera's pixels; the kept picture may be smaller.
        let scale = Float(frame.width) / Float(max(CVPixelBufferGetWidth(image), 1))
        let photo = ScanSession.Photo(file: ScanSession.fileName(number), width: frame.width, height: frame.height,
                                      intrinsics: frame.intrinsics, cameraTransform: pose, blur: blur * scale, time: time)
        do {
            try jpeg.write(to: session.url(for: photo))
            return photo
        } catch {
            return nil
        }
    }

    /// How bright a camera image is on average, 0 (black) to 1 (white), from a sparse sample
    /// of its brightness plane. Nil for image formats that do not have one.
    static func brightness(of image: CVPixelBuffer) -> Float? {
        let format = CVPixelBufferGetPixelFormatType(image)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return nil }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let step = max(1, min(width, height) / 90)
        var sum = 0, count = 0
        var y = step / 2
        while y < height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            var x = step / 2
            while x < width {
                sum += Int(row[x])
                count += 1
                x += step
            }
            y += step
        }
        guard count > 0 else { return nil }
        let mean = Float(sum) / Float(count)
        // Video-range pictures run from 16 (black) to 235 (white).
        return format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? mean / 255 : min(1, max(0, (mean - 16) / 219))
    }

    /// Compresses a camera image for texturing and scales the intrinsics to match.
    static func makeTextureFrame(pixelBuffer: CVPixelBuffer, intrinsics: simd_float3x3, cameraTransform: simd_float4x4,
                                 targetWidth: Int, context: CIContext) -> TextureFrame? {
        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer), sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        let scale = min(1, Double(targetWidth) / Double(sourceWidth))
        let width = max(1, Int((Double(sourceWidth) * scale).rounded()))
        let height = max(1, Int((Double(sourceHeight) * scale).rounded()))
        let sx = CGFloat(width) / CGFloat(sourceWidth), sy = CGFloat(height) / CGFloat(sourceHeight)
        let image = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        guard let jpeg = context.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]) else { return nil }
        var k = intrinsics
        k.columns.0.x *= Float(sx)
        k.columns.1.y *= Float(sy)
        k.columns.2.x *= Float(sx)
        k.columns.2.y *= Float(sy)
        return TextureFrame(width: width, height: height, intrinsics: k, cameraTransform: cameraTransform, jpeg: jpeg, pixels: nil)
    }

    /// Downsamples a camera image to RGBA and scales the intrinsics to match.
    static func makeKeyframe(pixelBuffer: CVPixelBuffer, intrinsics: simd_float3x3, cameraTransform: simd_float4x4,
                             targetWidth: Int, context: CIContext) -> VertexColorizer.Keyframe? {
        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer), sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        let scale = min(1, Double(targetWidth) / Double(sourceWidth))
        let width = max(1, Int((Double(sourceWidth) * scale).rounded()))
        let height = max(1, Int((Double(sourceHeight) * scale).rounded()))
        let sx = CGFloat(width) / CGFloat(sourceWidth), sy = CGFloat(height) / CGFloat(sourceHeight)

        let image = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        rgba.withUnsafeMutableBytes { buffer in
            context.render(image, toBitmap: buffer.baseAddress!, rowBytes: width * 4,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        }

        var k = intrinsics
        k.columns.0.x *= Float(sx)
        k.columns.1.y *= Float(sy)
        k.columns.2.x *= Float(sx)
        k.columns.2.y *= Float(sy)
        return VertexColorizer.Keyframe(width: width, height: height, rgba: rgba, intrinsics: k,
                                        cameraTransform: cameraTransform)
    }

    // MARK: Result

    /// Copies the reconstructed mesh out of ARKit and lists the pictures taken. Call on the
    /// main thread, then do the rest off it.
    func snapshot() -> ScanSnapshot {
        // Let a photo that is still being compressed reach the disk first.
        photoQueue.sync {}
        let kept = photoLock.withLock { photos }
        var merged = MeshData()
        // Until a resumed scan has found its place, whatever ARKit has meshed is not in the
        // scan's coordinates and does not belong in it.
        if placed {
            let anchors = arView?.session.currentFrame?.anchors ?? []
            for case let anchor as ARMeshAnchor in anchors {
                merged.append(Self.meshData(from: anchor.geometry), transform: anchor.transform)
            }
        }
        var earlier: MeshData?
        if resuming {
            earlierReady.wait()
            earlier = earlierLock.withLock { earlierMesh }
        }
        var snapshot = ScanSnapshot(mesh: merged, keyframes: placed ? keyframes : [], frames: session?.frames(kept) ?? [], photos: kept,
                                    lowLightShare: photosTaken > 0 ? Float(photosInPoorLight) / Float(photosTaken) : nil, earlier: earlier,
                                    notes: draftNotes)
        snapshot.extending = extending
        snapshot.fixedOffset = fixedOffset.flatMap { $0.count == 3 ? SIMD3($0[0], $0[1], $0[2]) : nil }
        return snapshot
    }

    static func meshData(from geometry: ARMeshGeometry) -> MeshData {
        var mesh = MeshData()
        let vertices = geometry.vertices
        mesh.positions = MeshBufferReader.vec3(vertices.buffer.contents().advanced(by: vertices.offset),
                                               count: vertices.count, stride: vertices.stride)
        let normals = geometry.normals
        mesh.normals = MeshBufferReader.vec3(normals.buffer.contents().advanced(by: normals.offset),
                                             count: normals.count, stride: normals.stride)
        let faces = geometry.faces
        guard faces.indexCountPerPrimitive == 3 else { return MeshData() }
        mesh.indices = MeshBufferReader.indices(faces.buffer.contents(), count: faces.count * 3,
                                                bytesPerIndex: faces.bytesPerIndex)
        return mesh
    }

    /// The most triangles a scan with per-point colour only is given. Keeps the saved file
    /// and the web viewer's download to a size a phone handles comfortably.
    static let colourTriangleBudget = 600_000

    /// Tidies a snapshot, moves it to sit centred on the ground and gives it per-point
    /// colour. Pure CPU work, safe to run off the main thread.
    static func prepare(_ snapshot: ScanSnapshot) -> PreparedScan {
        // Per-point colour is what the texture falls back to for triangles no photo saw,
        // and what plain-file exports use. A scan carried on after a pause is first joined
        // with what was scanned before it.
        var mesh = ScanMerge.whole(earlier: snapshot.earlier, newer: snapshot.mesh, keyframes: snapshot.keyframes)
        if !mesh.isEmpty, !mesh.hasNormals { mesh.recomputeNormals() }
        var offset = SIMD3<Float>.zero
        if let fixed = snapshot.fixedOffset {
            offset = fixed
        } else if let bounds = mesh.bounds {
            offset = SIMD3(-bounds.center.x, -bounds.min.y, -bounds.center.z)
        }
        mesh.translate(by: offset)
        var keyframes = snapshot.keyframes, frames = snapshot.frames
        for i in keyframes.indices { keyframes[i].cameraTransform.columns.3 += SIMD4(offset, 0) }
        for i in frames.indices { frames[i].cameraTransform.columns.3 += SIMD4(offset, 0) }
        return PreparedScan(mesh: mesh, offset: offset, keyframes: keyframes, frames: frames, resumed: snapshot.earlier != nil)
    }

    /// For a scan that gets no photo texture: points added between ARKit's, so per-point
    /// colour carries finer detail. Nil when the scan is already too large for that.
    static func finerColour(_ scan: PreparedScan) -> MeshData? {
        // The part scanned before a pause can no longer be recoloured: its small pictures are gone.
        guard !scan.keyframes.isEmpty, !scan.resumed else { return nil }
        var mesh = scan.mesh.subdivided(maxTriangles: colourTriangleBudget)
        guard mesh.triangleCount > scan.mesh.triangleCount else { return nil }
        mesh.colors = VertexColorizer.colorize(positions: mesh.positions, normals: mesh.normals, keyframes: scan.keyframes)
        return mesh
    }

    /// Prepares and textures a snapshot in memory. The scan gets a photo texture when the
    /// photos allow it; otherwise it falls back to finer per-point colour, so a scan is
    /// always produced. (The app itself saves the scan first and then textures it into
    /// its folder; see `LiDARScanView`.)
    static func finalize(_ snapshot: ScanSnapshot, settings: TextureBaker.Settings = TextureBaker.Settings()) -> FinishedScan {
        let scan = prepare(snapshot)
        if let baked = TextureBaker.bake(positions: scan.mesh.positions, indices: scan.mesh.indices, frames: scan.frames,
                                         fallbackColors: scan.mesh.hasColors ? scan.mesh.colors : nil, settings: settings),
           let texture = MeshTexture(baked) {
            return FinishedScan(mesh: scan.mesh, texture: texture)
        }
        return FinishedScan(mesh: finerColour(scan) ?? scan.mesh, texture: nil)
    }
}

private struct ARViewContainer: UIViewRepresentable {
    let controller: LiDARScanController

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        controller.attach(view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    static func dismantleUIView(_ uiView: ARView, coordinator: ()) {
        uiView.session.pause()
    }
}

struct LiDARScanView: View {
    @EnvironmentObject private var store: CaptureStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller: LiDARScanController
    @State private var showMesh = true
    @State private var confirmLeave = false
    /// Shown when a scan was saved for later but without its place, so it could not be carried on.
    @State private var savedWithoutPlace = false
    /// Counts up while a resumed scan looks for its place, so a way out can be offered if it drags on.
    @State private var searching: TimeInterval = 0

    /// - Parameter resuming: carry on the paused scan instead of starting a new one.
    init(resuming: Bool = false) {
        _controller = StateObject(wrappedValue: LiDARScanController(resuming: resuming))
    }

    @State private var showPreview = false
    @State private var previewExpanded = false
    @State private var processing = false
    @State private var stage = "Saving the scan…"
    @State private var progress: Double?
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            ARViewContainer(controller: controller).ignoresSafeArea()

            if controller.health.slowDown, !processing {
                SlowDownPrompt().transition(.opacity)
            }

            VStack {
                HStack(alignment: .top) {
                    CircleButton(symbol: "xmark") {
                        // Nothing done yet: nothing to ask about.
                        if controller.hasWork {
                            confirmLeave = true
                        } else {
                            controller.stop()
                            controller.discard()
                            dismiss()
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        StatPill(symbol: "triangle", text: "\(LengthFormat.count(controller.vertexCount)) vertices")
                        StatPill(symbol: "photo.stack", text: photoSummary)
                    }
                }
                HStack(spacing: 8) {
                    CaptureHealthBadge(health: controller.health)
                    if controller.health.lighting != .good { LightingChip(lighting: controller.health.lighting) }
                }
                // Tracking trouble comes first; then what to do about the light. While the big
                // "Slow down" is up, a second, smaller message would only be clutter.
                if let hint = controller.hint ?? controller.health.lightingAdvice, !controller.health.slowDown {
                    Text(hint)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 8)
                }
                if controller.findingPlace, searching >= 15, !processing {
                    // The phone may never recognise the place (the room changed, or the light did).
                    // An addition that never found its place has added nothing: the finished scan stays as it was.
                    Button(controller.isAddition ? "Can't find it? Leave the scan as it was" : "Can't find it? Finish with what was saved") { finish() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Theme.accent, in: Capsule())
                        .padding(.top, 8)
                }
                Spacer()
                if showPreview {
                    HStack {
                        ScanPreviewCard(preview: controller.preview, devicePosition: controller.devicePosition, expanded: $previewExpanded)
                            .frame(maxWidth: previewExpanded ? .infinity : 150)
                            .frame(height: previewExpanded ? 380 : 190)
                        if !previewExpanded { Spacer() }
                    }
                    .padding(.bottom, 8)
                    .transition(.opacity)
                }
                HStack {
                    CircleButton(symbol: showMesh ? "square.grid.3x3.fill" : "square.grid.3x3") {
                        showMesh.toggle()
                        controller.setMeshOverlay(showMesh)
                    }
                    Spacer()
                    Button(action: finish) {
                        ZStack {
                            Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                            RoundedRectangle(cornerRadius: 8).fill(Theme.accent).frame(width: 34, height: 34)
                        }
                    }
                    .accessibilityLabel("Finish scan")
                    Spacer()
                    CircleButton(symbol: showPreview ? "cube.fill" : "cube") {
                        withAnimation(.easeInOut(duration: 0.2)) { showPreview.toggle() }
                        controller.previewEnabled = showPreview
                    }
                    .accessibilityLabel(showPreview ? "Hide 3D preview" : "Show 3D preview")
                }
            }
            .padding(20)

            if processing { ProcessingOverlay(title: stage, progress: progress) }
        }
        .confirmationDialog(controller.resuming ? "Leave this scan?" : "Leave before finishing?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Save and continue later") { saveForLater(thenLeave: true) }
            // Discarding an addition only drops what was added: the finished scan is not touched.
            Button(controller.isAddition ? "Discard what was added" : controller.resuming ? "Discard the whole scan" : "Discard this scan", role: .destructive) {
                controller.stop()
                controller.discard()
                dismiss()
            }
            Button("Keep scanning", role: .cancel) {}
        } message: {
            Text("A saved scan waits in your captures. To carry on, you come back to the same place and point the phone at a part you already scanned.")
        }
        .alert("Saved, but it cannot be carried on yet", isPresented: $savedWithoutPlace) {
            Button("Keep scanning", role: .cancel) {}
            Button("Leave anyway") {
                controller.stop()
                dismiss()
            }
        } message: {
            Text("The phone could not record where it is, which it needs to find its place again later. Scan a little more of the room and try again. If you leave now, the scan can only be finished as it is.")
        }
        // If the app is closed while it is in the background, the scan would be gone: save
        // it on the way out. Coming straight back simply carries on.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            guard controller.hasWork, !processing else { return }
            let task = UIApplication.shared.beginBackgroundTask(withName: "Save scan")
            controller.saveForLater { _ in UIApplication.shared.endBackgroundTask(task) }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            searching = controller.findingPlace ? (controller.findingSince.map { Date().timeIntervalSince($0) } ?? 0) : 0
        }
        .animation(.easeInOut(duration: 0.2), value: controller.health.slowDown)
        .animation(.easeInOut(duration: 0.2), value: controller.health.lighting)
        .statusBarHidden()
        .keepsScreenAwake()
        .alert("Scan not saved", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    /// "412 photos · 86% sharp", once there are enough photos for the share to mean something.
    private var photoSummary: String {
        let count = controller.photoCount == 1 ? "1 photo" : "\(controller.photoCount) photos"
        guard let share = controller.sharpShare else { return count }
        return "\(count) · \(Int((share * 100).rounded()))% sharp"
    }

    /// Saves the scan to be carried on later and, if asked, closes the scan screen.
    private func saveForLater(thenLeave: Bool) {
        guard !processing else { return }
        processing = true
        stage = "Saving your scan for later…"
        progress = nil
        // The camera has to keep running until ARKit has handed over its map of the place.
        controller.saveForLater { saved in
            processing = false
            switch saved {
            case .toCarryOn:
                controller.stop()
                if thenLeave { dismiss() }
            case .toFinishOnly:
                // Saved, but leaving now would mean it can never be carried on: say so first.
                savedWithoutPlace = true
            case .nothing:
                errorMessage = "The scan could not be saved for later. You can keep scanning and finish it now, or discard it."
            }
        }
    }

    private func finish() {
        guard !processing else { return }
        guard controller.hasWork else {
            errorMessage = ScanFinisher.Problem.nothingScanned.localizedDescription
            return
        }
        // Nothing was added to the finished scan: leave it, and its texture, exactly as they are.
        if controller.nothingAdded {
            controller.stop()
            controller.discard()
            dismiss()
            return
        }
        processing = true
        stage = "Saving the scan…"
        progress = nil
        controller.endRecording()
        // From here the photo folder belongs to the finished scan: no paused-scan save may touch it.
        controller.closeSaving()
        // The map of the place is kept with the scan, so that it can be added to later.
        // ARKit only hands it over while the camera is still running.
        controller.currentWorldMap { map, note in
            var snapshot = controller.snapshot()
            snapshot.worldMap = map
            snapshot.notes.append("finished: \(note)")
            controller.stop()
            Task {
                do {
                    _ = try await ScanFinisher.finish(snapshot, session: controller.photoSession, store: store) { title, fraction in
                        stage = title
                        progress = fraction
                    }
                    dismiss()
                } catch {
                    controller.reopenSaving()
                    processing = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
