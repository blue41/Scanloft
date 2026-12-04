import QuickLook
import SceneKit
import SwiftUI

struct CaptureDetailView: View {
    let captureID: UUID

    @EnvironmentObject private var store: CaptureStore
    @EnvironmentObject private var claude: ClaudeAccess
    @Environment(\.dismiss) private var dismiss
    @AppStorage("useImperial") private var useImperial = false
    @AppStorage("showDimensions") private var showDimensions = true

    @State private var loaded: ModelLoader.Loaded?
    @State private var bounds: MeshData.Bounds?
    @State private var loadError: String?
    @State private var wireframe = false
    @State private var measuring = false
    @State private var resetToken = 0
    @State private var working: String?
    @State private var shared: SharedFile?
    @State private var previewURL: URL?
    @State private var errorMessage: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var roomSummary: RoomSummary?
    /// Whether this scan is drawn with the camera's pictures or only with per-point colour.
    @State private var hasPhotoTexture = false
    /// How the scan's colour was made, when that was recorded.
    @State private var scanInfo: ScanInfo?
    /// True while this scan's own photos are still on the phone, so its texture can be built again.
    @State private var canRebuildTexture = false
    @State private var rebuildProgress: Double?
    /// True when the scan's photos and its map of the place were kept, so it can be added to.
    @State private var canContinue = false
    /// How much space the scan's kept photos and map take, in bytes; 0 when there are none.
    @State private var keptBytes: Int64 = 0
    @State private var continuing = false
    @State private var confirmReplacePaused = false
    @State private var confirmRemoveKept = false
    @State private var showRoomDimensions = false
    @State private var annotations = CaptureAnnotations()
    @State private var selectedItem: UUID?
    @State private var showAddItem = false
    @State private var showAddPhotoItem = false
    @State private var lookAround = false
    @State private var floorPlan: FloorPlan?
    @State private var assistant: DesignAssistant?
    @State private var showChat = false
    @State private var showClaudeSettings = false
    /// Not observed here on purpose: label positions change every frame and only the overlay needs them.
    @State private var overlay = ViewerOverlayModel()

    private var capture: Capture? { store.capture(captureID) }

    private var annotationSet: AnnotationSet {
        AnnotationLayout.build(bounds: bounds, annotations: annotations, room: roomSummary, showDimensions: showDimensions)
    }

    private var interaction: ModelViewer.Interaction {
        if let selectedItem { return .moveItem(selectedItem) }
        return measuring ? .measure : .orbit
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            if let capture {
                VStack(spacing: 0) {
                    viewer
                    infoPanel(capture)
                }
            }
            if let working { ProcessingOverlay(title: working, progress: rebuildProgress) }
        }
        .navigationTitle(capture?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task(id: captureID) { await load() }
        .sheet(item: $shared) { ActivityView(url: $0.url).presentationDetents([.medium, .large]) }
        .quickLookPreview($previewURL)
        .sheet(isPresented: $showRoomDimensions) {
            if let roomSummary {
                RoomDimensionsSheet(summary: roomSummary, imperial: useImperial)
                    .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $showAddItem) {
            AddItemSheet(imperial: useImperial, onAdd: addItem)
                .presentationDetents([.height(430)])
        }
        .sheet(isPresented: $showAddPhotoItem) {
            AddPhotoItemSheet(imperial: useImperial, onAdd: addPhotoItem)
        }
        .sheet(isPresented: $showChat) {
            if let assistant {
                ClaudeChatSheet(assistant: assistant, captureName: capture?.name ?? "this capture")
                    .presentationDetents([.medium, .large])
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            }
        }
        .sheet(isPresented: $showClaudeSettings) {
            ClaudeSettingsSheet()
        }
        .alert("Rename capture", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { store.rename(captureID, to: newName) }
        }
        .fullScreenCover(isPresented: $continuing, onDismiss: {
            // The scan may have grown: show it as it is now.
            Task {
                loaded = nil
                await load()
            }
        }) {
            LiDARScanView(resuming: true)
        }
        .confirmationDialog("You have another unfinished scan", isPresented: $confirmReplacePaused, titleVisibility: .visible) {
            Button("Discard it and continue this scan", role: .destructive) { beginContinuing() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only one scan can be in progress at a time. You can finish the other one first from the captures list.")
        }
        .confirmationDialog("Remove this scan's kept photos?", isPresented: $confirmRemoveKept, titleVisibility: .visible) {
            Button("Remove photos", role: .destructive) {
                try? FileManager.default.removeItem(at: store.layout.scanFolder(for: captureID))
                Task { await load() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This frees \(ByteCountFormatter.string(fromByteCount: keptBytes, countStyle: .file)). The scan and its texture stay, but it can no longer be added to and its texture can no longer be rebuilt.")
        }
        .confirmationDialog("Delete this capture?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                dismiss()
                store.delete(captureID)
            }
        } message: {
            Text("The model is removed from this device. This cannot be undone.")
        }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: Viewer

    private var viewer: some View {
        ZStack {
            if let loaded {
                ModelViewer(scene: loaded.scene, navigation: lookAround ? .look : .turn, wireframe: wireframe, annotations: annotationSet, items: annotations.items,
                            selectedItem: selectedItem, interaction: interaction, imperial: useImperial,
                            resetToken: resetToken, overlay: overlay,
                            itemPhotoURL: { store.itemPhotoURL(capture: captureID, item: $0) },
                            onMeasure: { a, b in
                                annotations.measurements.append(SavedMeasurement(a: a, b: b))
                                persist()
                            },
                            onSelectItem: { id in
                                measuring = false
                                selectedItem = id
                            },
                            onMoveItem: { id, position in
                                if let index = annotations.items.firstIndex(where: { $0.id == id }) {
                                    annotations.items[index].position = position
                                }
                            },
                            onMoveEnded: persist)
                ViewerLabelOverlay(model: overlay)
            } else if let loadError {
                ContentUnavailableView("Model unavailable", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else {
                ProgressView().controlSize(.large)
            }

            VStack(spacing: 10) {
                topBar
                Spacer()
                if let item = annotations.items.first(where: { $0.id == selectedItem }) {
                    itemBar(item)
                }
                HStack(spacing: 8) {
                    ToolButton(symbol: "ruler", label: "Measure", active: measuring) {
                        selectedItem = nil
                        measuring.toggle()
                    }
                    ToolButton(symbol: "cube.transparent", label: "Sizes", active: showDimensions) { showDimensions.toggle() }
                    Menu {
                        Button("Box from sizes", systemImage: "cube") { showAddItem = true }
                        Button("Object from a photo", systemImage: "photo") { showAddPhotoItem = true }
                    } label: {
                        ToolLabel(symbol: "plus.square.on.square", label: "Add item", active: false)
                    }
                    ToolButton(symbol: "square.grid.3x3", label: "Wire", active: wireframe) { wireframe.toggle() }
                    ToolButton(symbol: "scope", label: "Reset", active: false) { resetToken += 1 }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    @ViewBuilder
    private var topBar: some View {
        if measuring {
            HStack(spacing: 8) {
                Text(annotations.measurements.isEmpty ? "Tap two points on the model" : "Tap two points to add another")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                if !annotations.measurements.isEmpty {
                    Button {
                        annotations.measurements.removeLast()
                        persist()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.subheadline.weight(.semibold))
                            .padding(9)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Remove last measurement")
                }
            }
            .foregroundStyle(.white)
            .padding(.top, 12)
        } else if selectedItem != nil {
            Text("Drag to move the item")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 12)
        } else if loaded != nil {
            // How one finger moves the camera: swing around the model, or look around on the spot.
            HStack {
                Spacer()
                Button {
                    lookAround.toggle()
                } label: {
                    Label(lookAround ? "Look around" : "Turn model", systemImage: lookAround ? "figure.walk" : "rotate.3d")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(lookAround ? .black : .white)
                        .padding(.horizontal, 11).padding(.vertical, 8)
                        .background(lookAround ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
                }
                .accessibilityHint("Changes what dragging with one finger does")
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
        }
    }

    /// Controls for the selected item: turn it, remove it, or finish and return to the camera.
    private func itemBar(_ item: PlacedItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text([item.size.x, item.size.z, item.size.y].map { LengthFormat.string($0, imperial: useImperial) }.joined(separator: " × "))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Spacer(minLength: 4)
            itemButton("rotate.left", "Turn left") { rotate(item.id, by: .pi / 12) }
            itemButton("rotate.right", "Turn right") { rotate(item.id, by: -.pi / 12) }
            itemButton("trash", "Delete item") {
                annotations.items.removeAll { $0.id == item.id }
                selectedItem = nil
                persist()
            }
            Button("Done") { selectedItem = nil }
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Theme.accent, in: Capsule())
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12)
    }

    private func itemButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.12), in: Circle())
        }
        .accessibilityLabel(label)
    }

    private func infoPanel(_ capture: Capture) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 0) {
                Stat(title: "Vertices", value: LengthFormat.count(capture.vertexCount))
                Divider().frame(height: 30)
                Stat(title: "Triangles", value: LengthFormat.count(capture.triangleCount))
                Divider().frame(height: 30)
                Stat(title: "File", value: ByteCountFormatter.string(fromByteCount: capture.byteCount, countStyle: .file))
            }
            HStack {
                Label("Size", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(LengthFormat.dimensions(capture.size, imperial: useImperial))
                    .font(.footnote.weight(.semibold).monospacedDigit())
            }
            if capture.kind == .lidar {
                VStack(alignment: .trailing, spacing: 3) {
                    HStack {
                        Label("Colour", systemImage: "paintpalette")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(hasPhotoTexture ? "Photo texture" : "Per-point colour")
                            .font(.footnote.weight(.semibold))
                    }
                    // The details only describe the texture that is actually there.
                    if let detail = scanInfo?.detail, scanInfo?.isTextured == hasPhotoTexture {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
            if capture.kind == .lidar {
                if canContinue {
                    Button(action: continueScanning) {
                        HStack {
                            Label("Continue scanning", systemImage: "plus.viewfinder")
                                .font(.footnote)
                            Spacer()
                            Text(CaptureMode.lidar.isSupported ? "Add to this scan" : "Needs a device with LiDAR")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(CaptureMode.lidar.isSupported ? Color.white : Color.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .disabled(!CaptureMode.lidar.isSupported)
                } else {
                    // Said outright, so nobody hunts for a way to carry on that is not there.
                    Text("This scan cannot be added to: its map of the place was not kept.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let roomSummary {
                Button {
                    showRoomDimensions = true
                } label: {
                    HStack {
                        Label("Room dimensions", systemImage: "ruler")
                            .font(.footnote)
                        Spacer()
                        if let area = roomSummary.floorArea {
                            Text(LengthFormat.area(area, imperial: useImperial))
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            HStack(spacing: 12) {
                Menu {
                    ForEach(ExportFormat.allCases) { format in
                        Button {
                            export(capture, as: format, forPreview: false)
                        } label: {
                            Text(format.label)
                            Text(format.detail)
                        }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .foregroundStyle(.black)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14))
                }
                Button {
                    export(capture, as: .usdz, forPreview: true)
                } label: {
                    Label("View in AR", systemImage: "arkit")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .foregroundStyle(.white)
                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .padding(16)
        .background(Theme.surface)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                openClaude()
            } label: {
                Image(systemName: "bubble.left.and.text.bubble.right")
            }
            .accessibilityLabel("Ask Claude")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("Rename", systemImage: "pencil") {
                    newName = capture?.name ?? ""
                    renaming = true
                }
                if canContinue, CaptureMode.lidar.isSupported {
                    Button("Continue scanning", systemImage: "plus.viewfinder", action: continueScanning)
                }
                if canRebuildTexture {
                    Button("Rebuild photo texture", systemImage: "photo.on.rectangle.angled") { rebuildTexture() }
                }
                if keptBytes > 0 {
                    Button("Remove kept photos (\(ByteCountFormatter.string(fromByteCount: keptBytes, countStyle: .file)))", systemImage: "photo.stack") {
                        confirmRemoveKept = true
                    }
                }
                if !annotations.isEmpty {
                    Button("Clear measurements and items", systemImage: "eraser") {
                        annotations = CaptureAnnotations()
                        selectedItem = nil
                        persist()
                    }
                }
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("More")
        }
    }

    // MARK: Actions

    /// Reopens this finished scan to add to it. The phone will ask to be pointed at a part
    /// already scanned, find its place, and carry on from there.
    private func continueScanning() {
        guard let capture, working == nil else { return }
        if let paused = ScanDraftStore.load() {
            // An addition to this very scan was already started: pick that up.
            if paused.extends == capture.id {
                continuing = true
            } else {
                confirmReplacePaused = true
            }
            return
        }
        beginContinuing()
    }

    private func beginContinuing() {
        guard let capture, working == nil else { return }
        let layout = store.layout
        working = "Getting the scan ready…"
        Task {
            let problem: Error? = await Task.detached(priority: .userInitiated) {
                do {
                    try ScanContinuation.begin(capture, layout: layout)
                    return nil
                } catch {
                    return error
                }
            }.value
            working = nil
            if let problem {
                errorMessage = problem.localizedDescription
            } else {
                continuing = true
            }
        }
    }

    /// Builds the scan's photo texture again from the photos still kept from when it was scanned.
    private func rebuildTexture() {
        guard let capture, working == nil, let saved = store.layout.keptScan(for: capture) else { return }
        let url = store.modelURL(for: capture), folder = store.folder(for: capture.id)
        working = "Building the photo texture…"
        rebuildProgress = 0
        Task {
            var info: ScanInfo? = await Task.detached(priority: .userInitiated) {
                guard let mesh = try? MeshIO.readPLY(try Data(contentsOf: url, options: .mappedIfSafe)) else { return nil }
                let offset = saved.manifest.offset.count == 3
                    ? SIMD3(saved.manifest.offset[0], saved.manifest.offset[1], saved.manifest.offset[2]) : SIMD3<Float>.zero
                let frames = saved.session.frames(saved.manifest.photos, movedBy: offset)
                return ScanTexturer.build(mesh: mesh, frames: frames, into: folder) { value in
                    DispatchQueue.main.async { rebuildProgress = value }
                }
            }.value
            // The light was measured while scanning, not from the photos: carry it over.
            info?.lowLightShare = scanInfo?.lowLightShare
            store.textureChanged(for: capture.id, info: info)
            working = nil
            rebuildProgress = nil
            if info == nil { errorMessage = "The scan could not be read." }
            loaded = nil
            await load()
        }
    }

    private func load() async {
        guard let capture else { return }
        roomSummary = store.roomSummary(for: capture)
        hasPhotoTexture = store.layout.hasTexture(capture)
        scanInfo = store.layout.scanInfo(for: capture)
        canRebuildTexture = capture.kind == .lidar && store.layout.keptScan(for: capture) != nil
        canContinue = store.layout.canContinue(capture)
        keptBytes = ScanSession.kept(in: store.layout.scanFolder(for: capture.id))?.session.byteCount ?? 0
        annotations = store.annotations(for: capture)
        let url = store.modelURL(for: capture)
        do {
            let result = try await Task.detached(priority: .userInitiated) { try ModelLoader.load(url: url) }.value
            bounds = result.bounds
            loaded = result
            // A rough map of what stands on the floor, for Claude; the viewer does not wait for it.
            if let bounds = result.bounds {
                floorPlan = await Task.detached(priority: .utility) {
                    FloorPlan(mesh: result.mesh ?? result.flattenedMesh(), bounds: bounds)
                }.value
            }
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func persist() {
        store.saveAnnotations(annotations, for: captureID)
    }

    /// Opens the chat, or the key screen when no key has been saved yet.
    private func openClaude() {
        guard claude.hasKey else {
            showClaudeSettings = true
            return
        }
        if assistant == nil {
            assistant = DesignAssistant(
                makeClient: { claude.client() },
                scene: {
                    SceneContext(name: capture?.name ?? "Capture", bounds: bounds, room: roomSummary, plan: floorPlan,
                                 annotations: annotations, imperial: useImperial)
                },
                apply: { changed in
                    selectedItem = nil
                    annotations = changed
                    persist()
                })
        }
        measuring = false
        selectedItem = nil
        showChat = true
    }

    /// Stands a new item on the floor in the middle of the model, selected and ready to drag.
    private func addItem(name: String, size: SIMD3<Float>) {
        let centre = bounds?.center ?? .zero
        let floor = bounds?.min.y ?? 0
        let item = PlacedItem(name: name, size: size, position: SIMD3(centre.x, floor, centre.z))
        annotations.items.append(item)
        measuring = false
        selectedItem = item.id
        persist()
    }

    /// Adds an item cut from a photo. The picture is written first, so the saved item never points at nothing.
    private func addPhotoItem(name: String, size: SIMD3<Float>, photo: PreparedPhoto) {
        let centre = bounds?.center ?? .zero
        let floor = bounds?.min.y ?? 0
        let item = PlacedItem(name: name, size: size, position: SIMD3(centre.x, floor, centre.z), photo: photo.shape)
        do {
            try store.saveItemPhoto(photo.texture, item: item.id, capture: captureID)
        } catch {
            errorMessage = "The photo could not be saved: \(error.localizedDescription)"
            return
        }
        annotations.items.append(item)
        measuring = false
        selectedItem = item.id
        persist()
    }

    private func rotate(_ id: UUID, by angle: Float) {
        guard let index = annotations.items.firstIndex(where: { $0.id == id }) else { return }
        annotations.items[index].yaw += angle
        persist()
    }

    private func export(_ capture: Capture, as format: ExportFormat, forPreview: Bool) {
        guard working == nil else { return }
        working = forPreview ? "Preparing AR preview…" : "Exporting \(format.label)…"
        let source = store.modelURL(for: capture)
        let name = capture.name
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try ModelExporter.export(name: name, source: source, format: format)
                }.value
                working = nil
                if forPreview { previewURL = url } else { shared = SharedFile(url: url) }
            } catch {
                working = nil
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

private struct Stat: View {
    let title: String
    let value: String

    var body: some View {
        VStack(spacing: 2) {
            Text(value).font(.headline.monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ToolButton: View {
    let symbol: String
    let label: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { ToolLabel(symbol: symbol, label: label, active: active) }
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// The look shared by every tool under the 3D view, whether it is a button or opens a menu.
private struct ToolLabel: View {
    let symbol: String
    let label: String
    let active: Bool

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
            Text(label).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(active ? .black : .white)
        .frame(width: 66, height: 50)
        .background(active ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.ultraThinMaterial),
                    in: RoundedRectangle(cornerRadius: 13))
    }
}

/// Asks for an item's name and real-world size, in the user's units.
struct AddItemSheet: View {
    let imperial: Bool
    let onAdd: (String, SIMD3<Float>) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Item"
    @State private var width = ""
    @State private var depth = ""
    @State private var height = ""

    /// Starting points only; every value can be edited. Sizes in metres (width, depth, height).
    private static let presets: [(String, Float, Float, Float)] = [
        ("Sofa", 2.0, 0.9, 0.85), ("Table", 1.6, 0.9, 0.75), ("Bed", 1.6, 2.0, 0.5),
        ("Wardrobe", 1.0, 0.6, 2.0), ("Fridge", 0.6, 0.65, 1.8), ("Box", 0.5, 0.5, 0.5),
    ]

    private var size: SIMD3<Float>? {
        guard let w = LengthFormat.metres(fromInput: width, imperial: imperial),
              let d = LengthFormat.metres(fromInput: depth, imperial: imperial),
              let h = LengthFormat.metres(fromInput: height, imperial: imperial) else { return nil }
        return SIMD3(w, h, d)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.presets, id: \.0) { preset in
                                Button(preset.0) {
                                    name = preset.0
                                    width = LengthFormat.inputText(preset.1, imperial: imperial)
                                    depth = LengthFormat.inputText(preset.2, imperial: imperial)
                                    height = LengthFormat.inputText(preset.3, imperial: imperial)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
                Section {
                    TextField("Name", text: $name)
                    field("Width", $width)
                    field("Depth", $depth)
                    field("Height", $height)
                } footer: {
                    Text("Enter the real size. The item is drawn to the same scale as the scan.")
                }
            }
            .navigationTitle("Add Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if let size {
                            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            onAdd(trimmed.isEmpty ? "Item" : trimmed, size)
                            dismiss()
                        }
                    }
                    .disabled(size == nil)
                }
            }
        }
    }

    private func field(_ title: String, _ value: Binding<String>) -> some View {
        HStack {
            Text(title)
            TextField("0", text: value)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
            Text(LengthFormat.inputUnit(imperial: imperial)).foregroundStyle(.secondary)
        }
    }
}

/// The system share sheet.
struct ActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
