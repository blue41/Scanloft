import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var store: CaptureStore
    @EnvironmentObject private var webShare: WebShareController
    @AppStorage("useImperial") private var useImperial = false
    @State private var showWebShare = false
    @State private var showClaude = false
    @State private var search = ""
    @State private var path: [UUID] = []
    @State private var showNewCapture = false
    @State private var pendingMode: CaptureMode?
    @State private var activeMode: CaptureMode?
    @State private var renaming: Capture?
    @State private var newName = ""
    @State private var errorMessage: String?
    /// The scan that was paused to be carried on later, if there is one.
    @State private var paused: ScanDraft?
    @State private var resumingScan = false
    @State private var confirmNewScan = false
    @State private var confirmDiscardPaused = false
    /// Set while a paused scan is being finished from the library.
    @State private var finishing: (title: String, progress: Double?)?
    @Environment(\.scenePhase) private var scenePhase

    private var filtered: [Capture] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return store.captures }
        return store.captures.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.kind.label.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.captures.isEmpty, paused == nil {
                    emptyState
                } else {
                    grid
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .navigationTitle("Captures")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Units", selection: $useImperial) {
                            Text("Metric").tag(false)
                            Text("Imperial").tag(true)
                        }
                        Button("Web Viewer", systemImage: "globe") { showWebShare = true }
                        Button("Claude", systemImage: "bubble.left.and.text.bubble.right") { showClaude = true }
                        Button("Add demo scans", systemImage: "sparkles", action: addAllSamples)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Options")
                }
            }
            .toolbar {
                if webShare.isOn {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showWebShare = true
                        } label: {
                            Label("Sharing on Wi-Fi", systemImage: "dot.radiowaves.left.and.right")
                                .labelStyle(.titleAndIcon)
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    showNewCapture = true
                } label: {
                    Label("New Capture", systemImage: "plus")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .padding(.horizontal, 26).padding(.vertical, 15)
                        .background(Theme.accent, in: Capsule())
                        .shadow(color: .black.opacity(0.5), radius: 12, y: 6)
                }
                .padding(.bottom, 8)
            }
            .navigationDestination(for: UUID.self) { id in
                CaptureDetailView(captureID: id)
            }
        }
        .sheet(isPresented: $showNewCapture, onDismiss: {
            // A new LiDAR scan would replace the paused one: ask first, never wipe it unasked.
            // What is on disk decides, not what this screen last saw.
            refreshPaused()
            if pendingMode == .lidar, paused != nil {
                confirmNewScan = true
            } else {
                activeMode = pendingMode
            }
            pendingMode = nil
        }) {
            NewCaptureSheet(onPick: { mode in
                pendingMode = mode
                showNewCapture = false
            }, onDemo: {
                showNewCapture = false
                addNextSample()
            })
            .presentationDetents([.height(560)])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showWebShare) {
            WebShareSheet()
        }
        .sheet(isPresented: $showClaude) {
            ClaudeSettingsSheet()
        }
        .fullScreenCover(item: $activeMode, onDismiss: refreshPaused) { mode in
            switch mode {
            case .lidar: LiDARScanView()
            case .photo: ObjectCaptureFlowView()
            case .room: RoomScanView()
            case .measure: LiveMeasureView()
            }
        }
        .fullScreenCover(isPresented: $resumingScan, onDismiss: refreshPaused) {
            LiDARScanView(resuming: true)
        }
        .confirmationDialog("You have an unfinished scan", isPresented: $confirmNewScan, titleVisibility: .visible) {
            if paused?.canResume == true {
                Button("Carry on with the unfinished scan") { resumingScan = true }
            }
            Button("Start a new scan and discard it", role: .destructive) { activeMode = .lidar }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only one scan can be kept unfinished at a time. You can also finish it as it is from the captures list.")
        }
        .confirmationDialog("Discard the unfinished scan?", isPresented: $confirmDiscardPaused, titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                ScanDraftStore.discard()
                refreshPaused()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Everything scanned so far is removed from this device. This cannot be undone.")
        }
        .overlay {
            if let finishing { ProcessingOverlay(title: finishing.title, progress: finishing.progress) }
        }
        .onAppear(perform: refreshPaused)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshPaused() }
        }
        .alert("Rename capture", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                if let renaming { store.rename(renaming.id, to: newName) }
            }
        }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var grid: some View {
        ScrollView {
            if let paused, search.isEmpty {
                PausedScanCard(draft: paused, addingTo: paused.extends.flatMap { store.capture($0)?.name }, canScan: CaptureMode.lidar.isSupported,
                               onResume: { resumingScan = true }, onFinish: finishPaused, onDiscard: { confirmDiscardPaused = true })
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                ForEach(filtered) { capture in
                    NavigationLink(value: capture.id) {
                        CaptureCard(capture: capture, thumbnailURL: store.thumbnailURL(for: capture), imperial: useImperial,
                                    revision: store.thumbnailRevisions[capture.id] ?? 0)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Rename", systemImage: "pencil") {
                            newName = capture.name
                            renaming = capture
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            store.delete(capture.id)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 90)
        }
        .searchable(text: $search, prompt: "Search captures")
        .overlay {
            if filtered.isEmpty, !search.isEmpty { ContentUnavailableView.search(text: search) }
        }
    }

    private func refreshPaused() {
        paused = ScanDraftStore.load()
    }

    /// Finishes the paused scan as it stands, without the camera, and opens the result.
    private func finishPaused() {
        guard finishing == nil else { return }
        finishing = ("Opening the saved scan…", nil)
        Task {
            do {
                let capture = try await ScanFinisher.finishPaused(store: store) { title, fraction in
                    finishing = (title, fraction)
                }
                finishing = nil
                refreshPaused()
                path = [capture.id]
            } catch {
                finishing = nil
                refreshPaused()
                errorMessage = error.localizedDescription
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("No captures yet")
                .font(.title2.weight(.semibold))
            Text("Scan a space with LiDAR, capture an object from photos, or map a room. Your 3D models show up here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            Button("Add demo scans", action: addAllSamples)
                .buttonStyle(.bordered)
                .padding(.top, 4)
        }
        .padding(.bottom, 80)
    }

    private func addNextSample() {
        let index = store.captures.filter { $0.kind == .sample }.count
        addSamples([index])
    }

    private func addAllSamples() {
        addSamples(Array(0..<SampleFactory.count))
    }

    private func addSamples(_ indices: [Int]) {
        Task {
            for index in indices {
                let sample = await Task.detached(priority: .userInitiated) { SampleFactory.sample(index) }.value
                do {
                    try store.add(mesh: sample.mesh, name: sample.name, kind: .sample, roomSummary: sample.roomSummary)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct CaptureCard: View {
    let capture: Capture
    let thumbnailURL: URL
    let imperial: Bool
    /// Changes when the thumbnail file has been redrawn, so the card loads it again.
    var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let image = UIImage(contentsOfFile: thumbnailURL.path) {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        ZStack {
                            Theme.surface
                            Image(systemName: "cube").font(.largeTitle).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipped()

                Label(capture.kind.label, systemImage: capture.kind.symbol)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(capture.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("\(LengthFormat.count(capture.triangleCount)) tris · \(capture.createdAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// The paused scan, at the top of the captures: carry on with it, finish it as it is, or discard it.
struct PausedScanCard: View {
    let draft: ScanDraft
    /// The name of the finished scan this one adds to, when it is an addition.
    var addingTo: String?
    /// Whether this device can scan with LiDAR at all.
    let canScan: Bool
    let onResume: () -> Void
    let onFinish: () -> Void
    let onDiscard: () -> Void

    private var summary: String {
        let photos = draft.photos.count == 1 ? "1 photo" : "\(draft.photos.count) photos"
        return "Saved \(draft.savedAt.formatted(date: .abbreviated, time: .shortened)) · \(LengthFormat.count(draft.vertexCount)) points · \(photos)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(addingTo.map { "Unfinished addition to \($0)" } ?? "Unfinished scan").font(.headline).lineLimit(2)
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onDiscard) {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Discard the unfinished scan")
            }
            if !draft.canResume {
                Text("This scan's place could not be saved, so it cannot be carried on. It can still be finished as it is.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !canScan {
                Text("Carrying on needs a device with LiDAR. The scan can still be finished as it is.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if draft.canResume, canScan {
                    Button(action: onResume) {
                        Label("Carry on", systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .foregroundStyle(.black)
                            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                Button(action: onFinish) {
                    Label("Finish as it is", systemImage: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(.white)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.accent.opacity(0.35), lineWidth: 1))
    }
}

struct NewCaptureSheet: View {
    let onPick: (CaptureMode) -> Void
    let onDemo: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Capture")
                .font(.title2.weight(.bold))
                .padding(.top, 22)
            ForEach(CaptureMode.allCases) { mode in
                let supported = mode.isSupported
                Button {
                    onPick(mode)
                } label: {
                    ModeRow(symbol: mode.symbol, title: mode.title,
                            subtitle: supported ? mode.subtitle : mode.requirement, enabled: supported)
                }
                .buttonStyle(.plain)
                .disabled(!supported)
            }
            Button(action: onDemo) {
                ModeRow(symbol: CaptureKind.sample.symbol, title: "Demo Scan",
                        subtitle: "Generate a sample model to try the viewer and exports.", enabled: true)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.background)
    }
}

private struct ModeRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    let enabled: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(enabled ? Theme.accent : .secondary)
                .frame(width: 48, height: 48)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: enabled ? "chevron.right" : "lock.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
        .opacity(enabled ? 1 : 0.55)
        .contentShape(RoundedRectangle(cornerRadius: 16))
    }
}
