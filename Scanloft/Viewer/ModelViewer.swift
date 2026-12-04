import SceneKit
import SwiftUI

/// Where the viewer's text labels currently are on screen. The 3D view writes to it after
/// every rendered frame; `ViewerLabelOverlay` draws from it. Kept as its own object so
/// label movement redraws only the overlay, not the whole screen.
final class ViewerOverlayModel: ObservableObject {
    struct ScreenLabel: Identifiable, Equatable {
        let id: Int
        var point: CGPoint
        var text: String
        var kind: AnnotationSet.Kind
    }

    @Published var labels: [ScreenLabel] = []
}

/// A 3D view the user can move through freely, which also draws measurements and placed
/// items on the model.
struct ModelViewer: UIViewRepresentable {
    enum Interaction: Equatable {
        /// Drags move the camera.
        case orbit
        /// Taps drop measurement points.
        case measure
        /// Drags move the given item across the floor; the camera is locked.
        case moveItem(UUID)
    }

    /// What a one-finger drag does to the camera.
    enum Navigation: Equatable {
        /// Swings the camera around the point it is looking at.
        case turn
        /// Turns the camera on the spot, for looking around from inside a space.
        case look
    }

    let scene: SCNScene
    var navigation: Navigation = .turn
    var wireframe: Bool
    var annotations: AnnotationSet
    var items: [PlacedItem]
    var selectedItem: UUID?
    var interaction: Interaction
    var imperial: Bool
    /// Bumping this value resets the camera to the default framing.
    var resetToken: Int
    let overlay: ViewerOverlayModel
    /// Where the picture for a photo item is stored.
    var itemPhotoURL: (UUID) -> URL
    var onMeasure: (SIMD3<Float>, SIMD3<Float>) -> Void
    var onSelectItem: (UUID) -> Void
    var onMoveItem: (UUID, SIMD3<Float>) -> Void
    var onMoveEnded: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.scene = scene
        view.backgroundColor = .black
        // No multisampling here: with 4x MSAA the view rendered solid black at some view
        // sizes (seen in the iOS 18.1 simulator), and the result depends on layout height.
        view.antialiasingMode = .none
        // The camera is driven by this view's own gestures (see `CameraRig`), not SceneKit's
        // built-in control, which can only circle a fixed centre.
        view.allowsCameraControl = false
        view.delegate = context.coordinator
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.apply(to: view)
    }

    final class Coordinator: NSObject, SCNSceneRendererDelegate, UIGestureRecognizerDelegate {
        var parent: ModelViewer
        private weak var view: SCNView?
        private weak var cameraNode: SCNNode?
        private var rig = CameraRig(eye: SIMD3(0, 0, 1), yaw: 0, pitch: 0, pivotDistance: 1)
        private var homeRig = CameraRig(eye: SIMD3(0, 0, 1), yaw: 0, pitch: 0, pivotDistance: 1)
        private var center = SCNVector3Zero
        private var radius: Float = 0.5
        private var lastDrag = CGPoint.zero
        private var lastSlide = CGPoint.zero
        private var lastPinch: CGFloat = 1
        private var doubleTapRecognizer: UITapGestureRecognizer?

        private let annotationNode = SCNNode()
        private let itemsNode = SCNNode()
        private let pendingNode = SCNNode()
        private var pendingPoint: SIMD3<Float>?

        private var appliedWireframe = false
        private var appliedReset = 0
        private var appliedAnnotations: AnnotationSet?
        private var appliedItems: [PlacedItem]?
        private var appliedSelection: UUID?
        /// What each item's node was last built from, so a move only moves it.
        private struct ItemLook: Equatable {
            var size: SIMD3<Float>
            var photo: PhotoShape?
            var colorIndex: Int
        }
        private var itemNodes: [UUID: SCNNode] = [:]
        private var itemLooks: [UUID: ItemLook] = [:]
        private var appliedInteraction: Interaction = .orbit
        private var refreshScheduled = false

        private var panRecognizer: UIPanGestureRecognizer?
        private var dragStartHit: SIMD3<Float>?
        private var dragStartPosition: SIMD3<Float>?

        private static let accent = UIColor(red: 1.0, green: 0.48, blue: 0.27, alpha: 1)
        private static let itemColors: [UIColor] = [
            UIColor(red: 0.30, green: 0.72, blue: 0.95, alpha: 1), UIColor(red: 0.62, green: 0.85, blue: 0.38, alpha: 1),
            UIColor(red: 0.98, green: 0.80, blue: 0.30, alpha: 1), UIColor(red: 0.80, green: 0.55, blue: 0.95, alpha: 1),
            UIColor(red: 0.98, green: 0.52, blue: 0.62, alpha: 1),
        ]

        init(_ parent: ModelViewer) {
            self.parent = parent
            self.appliedReset = parent.resetToken
        }

        // MARK: Setup

        func install(on view: SCNView) {
            self.view = view
            guard let scene = view.scene else { return }
            if let content = SceneStage.contentNode(in: scene) {
                let sphere = SceneStage.boundingSphere(of: content)
                center = SCNVector3(sphere.center.x, sphere.center.y, sphere.center.z)
                radius = sphere.radius
            }
            if let camera = SceneStage.cameraNode(in: scene) {
                view.pointOfView = camera
                cameraNode = camera
                // The staged camera looks at the model's centre; start from exactly that framing.
                let distance = simd_distance(camera.simdWorldPosition, modelCenter)
                homeRig = CameraRig(transform: camera.simdWorldTransform, pivotDistance: max(distance, closestPivot))
                rig = homeRig
                // A scan viewed from inside has surfaces very close to the lens.
                camera.camera?.automaticallyAdjustsZRange = false
                applyRig(animated: false)
            }
            for (node, name) in [(itemsNode, "items"), (annotationNode, "annotations"), (pendingNode, "pending")] {
                node.name = name
                scene.rootNode.addChildNode(node)
            }
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
            doubleTap.numberOfTapsRequired = 2
            // A single tap waits to see whether a second follows, but only while double-tap is
            // on; it is switched off when measuring, so measurement taps land at once.
            tap.require(toFail: doubleTap)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.maximumNumberOfTouches = 1
            let slide = UIPanGestureRecognizer(target: self, action: #selector(slid(_:)))
            slide.minimumNumberOfTouches = 2
            slide.maximumNumberOfTouches = 2
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            for recognizer in [tap, doubleTap, pan, slide, pinch] {
                recognizer.delegate = self
                view.addGestureRecognizer(recognizer)
            }
            panRecognizer = pan
            doubleTapRecognizer = doubleTap
        }

        // MARK: Camera

        private var modelCenter: SIMD3<Float> { SIMD3(center.x, center.y, center.z) }
        /// The nearest the pivot may sit in front of the camera.
        private var closestPivot: Float { max(radius * 0.06, 0.05) }

        /// Puts the SceneKit camera where the rig says, with a depth range that suits it.
        private func applyRig(animated: Bool) {
            guard let cameraNode else { return }
            rig.confine(to: modelCenter, limit: max(radius * 8, 5))
            SCNTransaction.begin()
            SCNTransaction.animationDuration = animated ? 0.3 : 0
            cameraNode.simdTransform = rig.transform
            if let camera = cameraNode.camera {
                // Near enough to stand beside a wall, far enough to see the whole model from
                // anywhere the camera is allowed to go.
                let reach = Double(simd_distance(rig.eye, modelCenter) + radius)
                camera.zFar = max(reach * 1.5, 1)
                camera.zNear = max(0.005, min(Double(radius) * 0.01, reach * 0.001))
            }
            SCNTransaction.commit()
        }

        /// Metres of movement per point of finger travel at the distance being looked at.
        private func metresPerPoint(in view: SCNView) -> Float {
            let fieldOfView = Float(cameraNode?.camera?.fieldOfView ?? 38) * .pi / 180
            let distance = max(rig.pivotDistance, radius * 0.3)
            return 2 * distance * tan(fieldOfView / 2) / Float(max(view.bounds.width, 1))
        }

        // The pinch and the two-finger slide are one hand movement, so both run together.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            let pair = [gestureRecognizer, other]
            return pair.contains { $0 is UIPinchGestureRecognizer } && pair.contains { ($0 as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2 }
        }

        // Drags that start at the left edge belong to the system's swipe-back gesture.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard gestureRecognizer === panRecognizer, let view else { return true }
            return touch.location(in: view).x > 28
        }

        @objc func slid(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view as? SCNView else { return }
            let translation = gesture.translation(in: view)
            if gesture.state == .began { lastSlide = .zero }
            guard gesture.state == .began || gesture.state == .changed else { return }
            let scale = metresPerPoint(in: view)
            // The scene follows the fingers, so the camera goes the other way.
            rig.slide(right: -Float(translation.x - lastSlide.x) * scale, up: Float(translation.y - lastSlide.y) * scale)
            lastSlide = translation
            applyRig(animated: false)
        }

        @objc func pinched(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { lastPinch = 1 }
            guard gesture.state == .began || gesture.state == .changed, gesture.scale > 0 else { return }
            // Spreading the fingers moves forward. The step follows the distance to what is
            // being looked at, but never drops to nothing, so the camera passes through it.
            let step = max(rig.pivotDistance, radius * 0.35) * Float(log(gesture.scale / lastPinch))
            lastPinch = gesture.scale
            rig.advance(step, closest: closestPivot)
            applyRig(animated: false)
        }

        /// Double-tapping a surface turns to face it, steps closer and makes it the pivot.
        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? SCNView, let hit = hit(at: gesture.location(in: view), in: view) else { return }
            rig.aim(at: hit.position)
            rig.advance(rig.pivotDistance * 0.4, closest: closestPivot)
            applyRig(animated: true)
        }

        /// One-finger drag on the camera: swing around the pivot, or look around on the spot.
        private func dragCamera(_ gesture: UIPanGestureRecognizer, in view: SCNView) {
            let translation = gesture.translation(in: view)
            if gesture.state == .began { lastDrag = .zero }
            guard gesture.state == .began || gesture.state == .changed else { return }
            let dx = Float(translation.x - lastDrag.x), dy = Float(translation.y - lastDrag.y)
            lastDrag = translation
            switch parent.navigation {
            case .turn: rig.turn(yaw: -dx * 0.008, pitch: dy * 0.008)
            case .look: rig.look(yaw: dx * 0.004, pitch: -dy * 0.004)
            }
            applyRig(animated: false)
        }

        func apply(to view: SCNView) {
            guard let scene = view.scene, let content = SceneStage.contentNode(in: scene) else { return }

            if parent.wireframe != appliedWireframe {
                appliedWireframe = parent.wireframe
                content.enumerateHierarchy { node, _ in
                    node.geometry?.materials.forEach { $0.fillMode = parent.wireframe ? .lines : .fill }
                }
            }
            if parent.annotations != appliedAnnotations {
                appliedAnnotations = parent.annotations
                rebuildAnnotationLines()
            }
            if parent.items != appliedItems || parent.selectedItem != appliedSelection {
                appliedItems = parent.items
                appliedSelection = parent.selectedItem
                syncItems()
            }
            if parent.interaction != appliedInteraction {
                if appliedInteraction == .measure { clearPending() }
                appliedInteraction = parent.interaction
                doubleTapRecognizer?.isEnabled = parent.interaction == .orbit
            }
            if parent.resetToken != appliedReset {
                appliedReset = parent.resetToken
                rig = homeRig
                applyRig(animated: true)
            }
            refreshLabels()
        }

        // MARK: Lines and items

        private func lineMaterial(_ color: UIColor) -> SCNMaterial {
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = color
            // Measurements must stay visible even where they run along or behind a surface.
            material.readsFromDepthBuffer = false
            material.writesToDepthBuffer = false
            return material
        }

        private func rebuildAnnotationLines() {
            annotationNode.childNodes.forEach { $0.removeFromParentNode() }
            let colors: [(AnnotationSet.Kind, UIColor)] = [
                (.bounds, UIColor(white: 1, alpha: 0.8)), (.wall, UIColor(red: 0.55, green: 0.82, blue: 1, alpha: 1)),
                (.item, UIColor(white: 1, alpha: 0.95)), (.measurement, Self.accent),
            ]
            for (kind, color) in colors {
                let lines = parent.annotations.lines.filter { $0.kind == kind }
                guard !lines.isEmpty else { continue }
                var vertices: [SCNVector3] = []
                for line in lines {
                    vertices.append(SCNVector3(line.a.x, line.a.y, line.a.z))
                    vertices.append(SCNVector3(line.b.x, line.b.y, line.b.z))
                }
                let element = SCNGeometryElement(indices: (0..<UInt32(vertices.count)).map { $0 }, primitiveType: .line)
                let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)], elements: [element])
                geometry.materials = [lineMaterial(color)]
                let node = SCNNode(geometry: geometry)
                node.renderingOrder = 50
                annotationNode.addChildNode(node)

                if kind == .measurement {
                    for line in lines {
                        annotationNode.addChildNode(marker(at: line.a))
                        annotationNode.addChildNode(marker(at: line.b))
                    }
                }
            }
        }

        private func marker(at point: SIMD3<Float>) -> SCNNode {
            let sphere = SCNSphere(radius: CGFloat(max(radius * 0.012, 0.0015)))
            sphere.materials = [lineMaterial(Self.accent)]
            let node = SCNNode(geometry: sphere)
            node.simdPosition = point
            node.renderingOrder = 60
            return node
        }

        /// Brings the item nodes in line with the item list. Geometry is rebuilt only when an
        /// item's size or picture changes; dragging or turning an item just moves its node.
        private func syncItems() {
            let ids = Set(parent.items.map(\.id))
            for (id, node) in itemNodes where !ids.contains(id) {
                node.removeFromParentNode()
                itemNodes[id] = nil
                itemLooks[id] = nil
            }
            for (index, item) in parent.items.enumerated() {
                let look = ItemLook(size: item.size, photo: item.photo, colorIndex: index % Self.itemColors.count)
                let node: SCNNode
                if let existing = itemNodes[item.id], itemLooks[item.id] == look {
                    node = existing
                } else {
                    itemNodes[item.id]?.removeFromParentNode()
                    node = SCNNode(geometry: item.photo.map { photoGeometry(for: item, shape: $0) } ?? boxGeometry(for: item, colorIndex: look.colorIndex))
                    node.name = item.id.uuidString
                    node.renderingOrder = item.photo == nil ? 20 : 0
                    itemsNode.addChildNode(node)
                    itemNodes[item.id] = node
                    itemLooks[item.id] = look
                }
                let selected = item.id == parent.selectedItem
                if let material = node.geometry?.firstMaterial {
                    if item.photo == nil {
                        material.transparency = selected ? 0.72 : 0.5
                    } else {
                        // A photo item stays solid; selection lifts its brightness a little instead.
                        material.emission.contents = selected ? UIColor(white: 0.16, alpha: 1) : UIColor.black
                    }
                }
                // A box is modelled about its centre, a photo solid about the middle of its base.
                node.simdPosition = item.position + SIMD3(0, item.photo == nil ? item.size.y / 2 : 0, 0)
                node.eulerAngles.y = item.yaw
            }
        }

        private func boxGeometry(for item: PlacedItem, colorIndex: Int) -> SCNGeometry {
            let box = SCNBox(width: CGFloat(item.size.x), height: CGFloat(item.size.y), length: CGFloat(item.size.z), chamferRadius: 0)
            let material = SCNMaterial()
            material.lightingModel = .lambert
            material.diffuse.contents = Self.itemColors[colorIndex]
            material.isDoubleSided = true
            material.writesToDepthBuffer = false
            box.materials = [material]
            return box
        }

        private func photoGeometry(for item: PlacedItem, shape: PhotoShape) -> SCNGeometry {
            let geometry = PhotoExtruder.mesh(shape: shape, size: item.size).makeGeometry()
            let material = SCNMaterial()
            material.lightingModel = .lambert
            // Missing picture (a damaged library): show a neutral solid rather than nothing.
            material.diffuse.contents = UIImage(contentsOfFile: parent.itemPhotoURL(item.id).path) ?? UIColor(white: 0.75, alpha: 1)
            material.diffuse.wrapS = .clamp
            material.diffuse.wrapT = .clamp
            geometry.materials = [material]
            return geometry
        }

        // MARK: Labels

        func renderer(_ renderer: SCNSceneRenderer, didRenderScene scene: SCNScene, atTime time: TimeInterval) {
            // Called on SceneKit's render thread after each frame; labels are laid out on main.
            guard !refreshScheduled else { return }
            refreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.refreshScheduled = false
                self?.refreshLabels()
            }
        }

        /// Projects every label into the view and publishes the ones worth showing.
        private func refreshLabels() {
            guard let view, view.bounds.width > 0 else { return }
            let frame = view.bounds.insetBy(dx: -40, dy: -20)
            func project(_ p: SIMD3<Float>) -> CGPoint? {
                let s = view.projectPoint(SCNVector3(p.x, p.y, p.z))
                guard s.z > 0, s.z < 1 else { return nil } // behind the camera or beyond the far plane
                return CGPoint(x: CGFloat(s.x), y: CGFloat(s.y))
            }
            // Lay labels out most-important first and drop any that would cover one already placed,
            // so a crowded view stays readable instead of piling text on text.
            let order: [AnnotationSet.Kind: Int] = [.measurement: 0, .item: 1, .wall: 2, .bounds: 3]
            let ranked = parent.annotations.labels.enumerated().sorted { a, b in
                let ra = order[a.element.kind] ?? 9, rb = order[b.element.kind] ?? 9
                if ra != rb { return ra < rb }
                // Within a kind, names before sizes, then original order.
                if (a.element.text != nil) != (b.element.text != nil) { return a.element.text != nil }
                return a.offset < b.offset
            }
            var result: [ViewerOverlayModel.ScreenLabel] = []
            var taken: [CGRect] = []
            for (index, label) in ranked {
                guard var point = project(label.position), frame.contains(point) else { continue }
                if let a = label.a, let b = label.b {
                    // Hide a dimension whose line is too short on screen to read against.
                    guard let pa = project(a), let pb = project(b), hypot(pa.x - pb.x, pa.y - pb.y) > 30 else { continue }
                } else {
                    point.y -= 16 // a name floats just above the thing it names
                }
                let text = label.text ?? label.length.map { LengthFormat.string($0, imperial: parent.imperial) } ?? ""
                let size = CGSize(width: CGFloat(text.count) * 6.6 + 14, height: 20)
                let rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
                if taken.contains(where: { $0.intersects(rect) }) { continue }
                taken.append(rect)
                result.append(.init(id: index, point: point, text: text, kind: label.kind))
            }
            result.sort { $0.id < $1.id }
            if result != parent.overlay.labels { parent.overlay.labels = result }
        }

        // MARK: Taps

        private struct Hit {
            var position: SIMD3<Float>
            var itemID: UUID?
        }

        /// The nearest point under the finger on the model or on a placed item.
        private func hit(at point: CGPoint, in view: SCNView) -> Hit? {
            guard let scene = view.scene, let content = SceneStage.contentNode(in: scene),
                  let camera = view.pointOfView?.simdWorldPosition else { return nil }
            var best: (distance: Float, hit: Hit)?
            for root in [content, itemsNode] {
                let options: [SCNHitTestOption: Any] = [.rootNode: root, .searchMode: SCNHitTestSearchMode.closest.rawValue]
                guard let first = view.hitTest(point, options: options).first else { continue }
                let position = SIMD3<Float>(first.worldCoordinates.x, first.worldCoordinates.y, first.worldCoordinates.z)
                let distance = simd_distance(position, camera)
                if best == nil || distance < best!.distance {
                    best = (distance, Hit(position: position, itemID: root === itemsNode ? first.node.name.flatMap(UUID.init(uuidString:)) : nil))
                }
            }
            return best?.hit
        }

        /// Measuring an item should land on its true corners, not a few pixels off them.
        private func snapped(_ hit: Hit) -> SIMD3<Float> {
            guard let id = hit.itemID, let item = parent.items.first(where: { $0.id == id }) else { return hit.position }
            let reach = max(item.size.x, item.size.y, item.size.z) * 0.18
            let nearest = item.corners.min { simd_distance($0, hit.position) < simd_distance($1, hit.position) }
            if let nearest, simd_distance(nearest, hit.position) <= reach { return nearest }
            return hit.position
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? SCNView, let hit = hit(at: gesture.location(in: view), in: view) else { return }
            switch parent.interaction {
            case .measure:
                let point = snapped(hit)
                if let first = pendingPoint {
                    clearPending()
                    if simd_distance(first, point) > 1e-4 { parent.onMeasure(first, point) }
                } else {
                    pendingPoint = point
                    pendingNode.addChildNode(marker(at: point))
                }
            case .orbit, .moveItem:
                if let id = hit.itemID { parent.onSelectItem(id) }
            }
        }

        private func clearPending() {
            pendingPoint = nil
            pendingNode.childNodes.forEach { $0.removeFromParentNode() }
        }

        // MARK: Moving items

        /// Where the ray under the finger crosses the horizontal plane at `height`.
        private func floorPoint(at point: CGPoint, height: Float, in view: SCNView) -> SIMD3<Float>? {
            let near = view.unprojectPoint(SCNVector3(Float(point.x), Float(point.y), 0))
            let far = view.unprojectPoint(SCNVector3(Float(point.x), Float(point.y), 1))
            let a = SIMD3<Float>(near.x, near.y, near.z), b = SIMD3<Float>(far.x, far.y, far.z)
            let dy = b.y - a.y
            guard abs(dy) > 1e-6 else { return nil }
            let t = (height - a.y) / dy
            guard t > 0, t <= 1 else { return nil } // the finger is above the horizon
            return a + (b - a) * t
        }

        /// A one-finger drag moves the selected item if there is one, and the camera otherwise.
        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view as? SCNView else { return }
            guard case .moveItem(let id) = parent.interaction else {
                dragCamera(gesture, in: view)
                return
            }
            guard let item = parent.items.first(where: { $0.id == id }) else { return }
            let location = gesture.location(in: view)
            switch gesture.state {
            case .began:
                dragStartHit = floorPoint(at: location, height: item.position.y, in: view)
                dragStartPosition = item.position
            case .changed:
                guard let start = dragStartHit, let origin = dragStartPosition,
                      let current = floorPoint(at: location, height: origin.y, in: view) else { return }
                var position = origin + (current - start)
                position.y = origin.y
                // Keep the item near the model so it cannot be flung out of reach.
                let limit = max(radius * 3, 1)
                let c = SIMD3<Float>(center.x, 0, center.z)
                position.x = min(max(position.x, c.x - limit), c.x + limit)
                position.z = min(max(position.z, c.z - limit), c.z + limit)
                parent.onMoveItem(id, position)
            case .ended, .cancelled, .failed:
                dragStartHit = nil
                dragStartPosition = nil
                parent.onMoveEnded()
            default:
                break
            }
        }
    }
}

/// Draws the viewer's measurement and item labels as crisp screen-space text, so they stay
/// readable at any zoom.
struct ViewerLabelOverlay: View {
    @ObservedObject var model: ViewerOverlayModel

    var body: some View {
        GeometryReader { _ in
            ForEach(model.labels) { label in
                Text(label.text)
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(foreground(label.kind))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(background(label.kind), in: Capsule())
                    .fixedSize()
                    .position(label.point)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func foreground(_ kind: AnnotationSet.Kind) -> Color {
        switch kind {
        case .measurement, .item: return .black
        case .bounds, .wall: return .white
        }
    }

    private func background(_ kind: AnnotationSet.Kind) -> Color {
        switch kind {
        case .measurement: return Theme.accent
        case .item: return .white
        case .bounds: return Color.black.opacity(0.72)
        case .wall: return Color(red: 0.12, green: 0.32, blue: 0.5).opacity(0.92)
        }
    }
}
