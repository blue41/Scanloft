import ARKit
import RealityKit
import SwiftUI

/// Drives the camera ruler: finds the surface under the crosshair every frame, keeps the
/// dropped points attached to ARKit anchors, and publishes where to draw them on screen.
final class LiveMeasureController: NSObject, ObservableObject, ARSessionDelegate {
    struct Marker: Identifiable {
        let id: Int
        var position: CGPoint
    }

    struct Segment: Identifiable {
        let id: Int
        var from: CGPoint
        var to: CGPoint
        var length: Float
    }

    @Published private(set) var measurement = MeasureSession()
    @Published private(set) var markers: [Marker] = []
    @Published private(set) var segments: [Segment] = []
    /// Screen position of the last placed point, for the rubber-band line to the crosshair.
    @Published private(set) var liveOrigin: CGPoint?
    @Published private(set) var hint: String? = "Move the phone slowly to get started"

    private weak var arView: ARView?
    /// One ARKit anchor per placed point, so points follow tracking corrections.
    private var anchors: [ARAnchor] = []
    private var liveTransform: simd_float4x4?
    private var trackingHint: String? = "Move the phone slowly to get started"

    func attach(_ view: ARView) {
        arView = view
        view.automaticallyConfigureSession = false
        view.renderOptions.insert(.disableMotionBlur)
        view.session.delegate = self

        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = [.horizontal, .vertical]
        configuration.environmentTexturing = .none
        // On LiDAR devices the reconstructed mesh makes surface hits faster and steadier.
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            configuration.sceneReconstruction = .mesh
        }
        view.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        arView?.session.pause()
    }

    // MARK: Actions

    func addPoint() {
        guard let arView, let transform = liveTransform, measurement.addLivePoint() else { return }
        let anchor = ARAnchor(name: "measure-point", transform: transform)
        arView.session.add(anchor: anchor)
        anchors.append(anchor)
    }

    func undo() {
        guard let anchor = anchors.popLast() else { return }
        arView?.session.remove(anchor: anchor)
        measurement.undo()
    }

    func clear() {
        for anchor in anchors { arView?.session.remove(anchor: anchor) }
        anchors.removeAll()
        measurement.clear()
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard let arView else { return }
        var state = measurement

        // 1. What is under the crosshair right now?
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        if case .normal = frame.camera.trackingState,
           let hit = arView.raycast(from: center, allowing: .estimatedPlane, alignment: .any).first {
            liveTransform = hit.worldTransform
            let t = hit.worldTransform.columns.3
            state.live = SIMD3(t.x, t.y, t.z)
        } else {
            liveTransform = nil
            state.live = nil
        }

        // 2. Let placed points follow ARKit's refined anchor positions.
        if !anchors.isEmpty {
            var latest: [UUID: simd_float4x4] = [:]
            for anchor in frame.anchors where anchor.name == "measure-point" { latest[anchor.identifier] = anchor.transform }
            for (index, anchor) in anchors.enumerated() {
                guard let t = latest[anchor.identifier]?.columns.3 else { continue }
                state.move(index, to: SIMD3(t.x, t.y, t.z))
            }
        }

        // 3. Project everything to the screen for the overlay.
        let camera = frame.camera.transform
        let screen: [CGPoint?] = state.points.map { point in
            MeasureSession.isInFront(point, of: camera) ? arView.project(point) : nil
        }
        var newMarkers: [Marker] = []
        for (index, position) in screen.enumerated() {
            if let position { newMarkers.append(Marker(id: index, position: position)) }
        }
        var newSegments: [Segment] = []
        let lengths = state.segmentLengths
        for index in lengths.indices {
            if let from = screen[index], let to = screen[index + 1] {
                newSegments.append(Segment(id: index, from: from, to: to, length: lengths[index]))
            }
        }

        measurement = state
        markers = newMarkers
        segments = newSegments
        liveOrigin = state.live == nil ? nil : (screen.last ?? nil)
        hint = trackingHint ?? (state.live == nil ? "Point the crosshair at a surface" : nil)
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        switch camera.trackingState {
        case .normal: trackingHint = nil
        case .notAvailable: trackingHint = "Tracking unavailable"
        case .limited(.excessiveMotion): trackingHint = "Slow down"
        case .limited(.insufficientFeatures): trackingHint = "Point at a more detailed surface"
        case .limited(.initializing): trackingHint = "Move the phone slowly to get started"
        case .limited(.relocalizing): trackingHint = "Return to where you started measuring"
        case .limited: trackingHint = "Tracking limited"
        }
    }
}

private struct MeasureARContainer: UIViewRepresentable {
    let controller: LiveMeasureController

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

/// A camera ruler: aim the crosshair, tap to drop points, and read distances as you move.
struct LiveMeasureView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("useImperial") private var useImperial = false
    @StateObject private var controller = LiveMeasureController()

    var body: some View {
        ZStack {
            MeasureARContainer(controller: controller).ignoresSafeArea()
            overlay.ignoresSafeArea()
            controls
        }
        .statusBarHidden()
        .keepsScreenAwake()
    }

    private func text(_ metres: Float) -> String { LengthFormat.string(metres, imperial: useImperial) }

    /// Lines, points and distance labels, drawn in the same coordinate space as the camera view.
    private var overlay: some View {
        GeometryReader { geometry in
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            let hasSurface = controller.measurement.live != nil
            ZStack {
                ForEach(controller.segments) { segment in
                    Path { path in
                        path.move(to: segment.from)
                        path.addLine(to: segment.to)
                    }
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    DistanceLabel(text: text(segment.length))
                        .position(x: (segment.from.x + segment.to.x) / 2, y: (segment.from.y + segment.to.y) / 2)
                }
                if let origin = controller.liveOrigin {
                    Path { path in
                        path.move(to: origin)
                        path.addLine(to: center)
                    }
                    .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 6]))
                }
                ForEach(controller.markers) { marker in
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 14, height: 14)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                        .position(marker.position)
                }
                // Crosshair: solid when it is resting on a surface, faint when it is not.
                ZStack {
                    Circle().stroke(.white, lineWidth: 2).frame(width: 34, height: 34)
                    Circle().fill(.white).frame(width: 5, height: 5)
                }
                .opacity(hasSurface ? 1 : 0.35)
                .position(center)
                if let live = controller.measurement.liveDistance {
                    DistanceLabel(text: text(live), prominent: true)
                        .position(x: center.x, y: center.y - 44)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var controls: some View {
        VStack {
            HStack(alignment: .top) {
                CircleButton(symbol: "xmark") {
                    controller.stop()
                    dismiss()
                }
                Spacer()
                if controller.measurement.points.count > 1 {
                    StatPill(symbol: "sum", text: "Total \(text(controller.measurement.total))")
                }
            }
            if let hint = controller.hint {
                Text(hint)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 8)
            }
            Spacer()
            HStack {
                CircleButton(symbol: "arrow.uturn.backward") { controller.undo() }
                    .disabled(controller.measurement.points.isEmpty)
                    .opacity(controller.measurement.points.isEmpty ? 0.4 : 1)
                    .accessibilityLabel("Undo last point")
                Spacer()
                Button(action: controller.addPoint) {
                    ZStack {
                        Circle().fill(Theme.accent).frame(width: 78, height: 78)
                        Image(systemName: "plus").font(.system(size: 30, weight: .bold)).foregroundStyle(.black)
                    }
                }
                .disabled(!controller.measurement.canAddPoint)
                .opacity(controller.measurement.canAddPoint ? 1 : 0.4)
                .accessibilityLabel("Add point")
                Spacer()
                CircleButton(symbol: "trash") { controller.clear() }
                    .disabled(controller.measurement.points.isEmpty)
                    .opacity(controller.measurement.points.isEmpty ? 0.4 : 1)
                    .accessibilityLabel("Clear all points")
            }
        }
        .padding(20)
    }
}

private struct DistanceLabel: View {
    let text: String
    var prominent = false

    var body: some View {
        Text(text)
            .font((prominent ? Font.title3 : Font.footnote).weight(.bold).monospacedDigit())
            .foregroundStyle(prominent ? .black : .white)
            .padding(.horizontal, prominent ? 12 : 8).padding(.vertical, prominent ? 6 : 4)
            .background(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(Color.black.opacity(0.7)), in: Capsule())
    }
}
