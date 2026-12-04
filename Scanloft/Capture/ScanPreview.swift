import SceneKit
import SwiftUI

/// The model as scanned so far, ready to draw: built off the main thread while scanning.
struct ScanPreview {
    let geometry: SCNGeometry
    let bounds: MeshData.Bounds
    let triangleCount: Int
    /// Goes up with every rebuild, so the view knows when to swap the model.
    let version: Int
    /// For a scan carried on after a pause: what was scanned before it, built once.
    var earlier: SCNGeometry?

    /// Returns nil until there is something to show.
    /// - Parameter earlier: the part scanned before a pause, shown along with `mesh`.
    static func make(from mesh: MeshData, version: Int, earlier: (geometry: SCNGeometry, bounds: MeshData.Bounds)?) -> ScanPreview? {
        guard let earlier else { return make(from: mesh, version: version) }
        guard var preview = make(from: mesh, version: version) else {
            return ScanPreview(geometry: SCNGeometry(), bounds: earlier.bounds, triangleCount: 0, version: version, earlier: earlier.geometry)
        }
        preview.earlier = earlier.geometry
        return ScanPreview(geometry: preview.geometry,
                           bounds: MeshData.Bounds(min: simd_min(preview.bounds.min, earlier.bounds.min), max: simd_max(preview.bounds.max, earlier.bounds.max)),
                           triangleCount: preview.triangleCount, version: version, earlier: earlier.geometry)
    }

    /// Returns nil until there is something to show.
    static func make(from mesh: MeshData, version: Int) -> ScanPreview? {
        guard !mesh.isEmpty, let bounds = mesh.bounds else { return nil }
        var mesh = mesh
        if !mesh.hasNormals { mesh.recomputeNormals() }
        mesh.colors = []
        let geometry = mesh.makeGeometry()
        let material = SCNMaterial()
        material.lightingModel = .lambert
        material.diffuse.contents = UIColor(red: 0.74, green: 0.78, blue: 0.84, alpha: 1)
        // Single-sided, like the finished model: a room can be looked into from outside.
        material.isDoubleSided = false
        geometry.materials = [material]
        return ScanPreview(geometry: geometry, bounds: bounds, triangleCount: mesh.triangleCount, version: version)
    }
}

/// A small 3D view of the scan in progress, seen from outside. Drag to turn it, pinch to zoom.
struct ScanPreviewView: UIViewRepresentable {
    var preview: ScanPreview?
    /// Where the phone is right now, in the scan's coordinates.
    var devicePosition: SIMD3<Float>?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.scene = context.coordinator.scene
        view.backgroundColor = UIColor(red: 0.06, green: 0.065, blue: 0.08, alpha: 1)
        view.antialiasingMode = .none
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.pointOfView = context.coordinator.cameraNode
        view.preferredFramesPerSecond = 30
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.update(preview: preview, devicePosition: devicePosition, in: view)
    }

    final class Coordinator {
        let scene = SCNScene()
        let cameraNode = SCNNode()
        private let meshNode = SCNNode()
        private let earlierNode = SCNNode()
        private let deviceNode = SCNNode()
        private var shownVersion = -1
        private var framedCenter = SIMD3<Float>.zero
        private var framedRadius: Float = 0

        init() {
            let camera = SCNCamera()
            camera.fieldOfView = 40
            camera.zNear = 0.02
            camera.zFar = 500
            cameraNode.camera = camera
            // A light that travels with the camera, so the model is lit from wherever it is viewed.
            let light = SCNLight()
            light.type = .directional
            light.intensity = 800
            cameraNode.light = light
            let ambient = SCNNode()
            ambient.light = SCNLight()
            ambient.light?.type = .ambient
            ambient.light?.intensity = 350

            let marker = SCNSphere(radius: 0.06)
            marker.firstMaterial?.lightingModel = .constant
            marker.firstMaterial?.diffuse.contents = UIColor(red: 1.0, green: 0.48, blue: 0.27, alpha: 1)
            marker.firstMaterial?.readsFromDepthBuffer = false
            deviceNode.geometry = marker
            deviceNode.renderingOrder = 10
            deviceNode.isHidden = true
            for node in [meshNode, earlierNode, cameraNode, ambient, deviceNode] { scene.rootNode.addChildNode(node) }
        }

        func update(preview: ScanPreview?, devicePosition: SIMD3<Float>?, in view: SCNView) {
            if let devicePosition {
                deviceNode.simdPosition = devicePosition
                deviceNode.isHidden = preview == nil
            } else {
                deviceNode.isHidden = true
            }
            guard let preview, preview.version != shownVersion else { return }
            shownVersion = preview.version
            meshNode.geometry = preview.geometry
            if earlierNode.geometry !== preview.earlier { earlierNode.geometry = preview.earlier }

            let center = preview.bounds.center
            let radius = max(simd_length(preview.bounds.size) / 2, 0.25)
            // Keep the user's viewing angle; only step back or re-aim when the scan has
            // clearly outgrown the current framing.
            let grown = framedRadius == 0 || radius > framedRadius * 1.25 || simd_distance(center, framedCenter) > framedRadius * 0.4
            guard grown else { return }
            let current = (view.pointOfView ?? cameraNode).simdWorldPosition - framedCenter
            let direction = framedRadius > 0 && simd_length(current) > 1e-3 ? simd_normalize(current) : simd_normalize(SIMD3<Float>(0.55, 0.75, 1))
            let distance = radius / sin(20 * Float.pi / 180) * 1.2
            let node = view.pointOfView ?? cameraNode
            node.simdPosition = center + direction * distance
            node.simdLook(at: center, up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
            view.defaultCameraController.target = SCNVector3(center.x, center.y, center.z)
            framedCenter = center
            framedRadius = radius
            (deviceNode.geometry as? SCNSphere)?.radius = CGFloat(max(0.03, radius * 0.035))
        }
    }
}

/// The preview with its frame and controls, shown over the camera while scanning.
struct ScanPreviewCard: View {
    var preview: ScanPreview?
    var devicePosition: SIMD3<Float>?
    @Binding var expanded: Bool

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScanPreviewView(preview: preview, devicePosition: devicePosition)
            if preview == nil {
                Text("Nothing mapped yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(6)
            .accessibilityLabel(expanded ? "Shrink 3D preview" : "Enlarge 3D preview")
            if expanded {
                Text("Drag to turn · pinch to zoom · the orange dot is your phone")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.25), lineWidth: 1))
        .accessibilityLabel("3D preview of the scan so far")
    }
}
