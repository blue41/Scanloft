import SceneKit
import UIKit
import simd

/// Wraps model content in a scene with a framed camera, lighting and backdrop.
/// The viewer and the thumbnail renderer share this so they always look the same.
enum SceneStage {
    static let contentName = "content"
    static let cameraName = "camera"

    static func makeScene(content: SCNNode) -> SCNScene {
        let scene = SCNScene()
        content.name = contentName
        scene.rootNode.addChildNode(content)

        let (center, radius) = boundingSphere(of: content)

        let camera = SCNCamera()
        camera.fieldOfView = 38
        // The viewer is portrait, so fit the model to the narrower horizontal field of view.
        camera.projectionDirection = .horizontal
        camera.automaticallyAdjustsZRange = true
        let cameraNode = SCNNode()
        cameraNode.name = cameraName
        cameraNode.camera = camera
        let direction = simd_normalize(SIMD3<Float>(0.62, 0.48, 1))
        let distance = radius / sin(19 * .pi / 180) * 1.05
        cameraNode.simdPosition = center + direction * distance
        cameraNode.simdLook(at: center)
        scene.rootNode.addChildNode(cameraNode)

        // A headlight that follows the camera keeps every orbit angle readable.
        let key = SCNLight()
        key.type = .directional
        key.intensity = 560
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.35, 0.25, 0)
        cameraNode.addChildNode(keyNode)

        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 400
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        scene.rootNode.addChildNode(ambientNode)

        scene.background.contents = backdrop
        scene.lightingEnvironment.contents = environment
        scene.lightingEnvironment.intensity = 1.2
        return scene
    }

    static func contentNode(in scene: SCNScene) -> SCNNode? {
        scene.rootNode.childNode(withName: contentName, recursively: false)
    }

    static func cameraNode(in scene: SCNScene) -> SCNNode? {
        scene.rootNode.childNode(withName: cameraName, recursively: false)
    }

    static func boundingSphere(of node: SCNNode) -> (center: SIMD3<Float>, radius: Float) {
        let (lo, hi) = node.boundingBox
        let minV = SIMD3<Float>(lo.x, lo.y, lo.z), maxV = SIMD3<Float>(hi.x, hi.y, hi.z)
        let radius = simd_length(maxV - minV) / 2
        guard radius.isFinite, radius > 1e-5 else { return (.zero, 0.5) }
        return ((minV + maxV) / 2, radius)
    }

    private static let backdrop: UIImage = gradient(
        top: UIColor(red: 0.13, green: 0.14, blue: 0.17, alpha: 1),
        bottom: UIColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1))

    private static let environment: UIImage = gradient(
        top: UIColor(white: 0.95, alpha: 1), bottom: UIColor(white: 0.35, alpha: 1))

    private static func gradient(top: UIColor, bottom: UIColor) -> UIImage {
        let size = CGSize(width: 64, height: 256)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let colors = [top.cgColor, bottom.cgColor] as CFArray
            let space = CGColorSpaceCreateDeviceRGB()
            if let g = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                ctx.cgContext.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
        }
    }
}

/// Renders a still image of a staged scene, used for library thumbnails.
enum ThumbnailRenderer {
    static func image(of scene: SCNScene, side: CGFloat = 640) -> UIImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = SceneStage.cameraNode(in: scene)
        // Drawn at twice the size without multisampling, then scaled down. Multisampling
        // samples textures just outside a triangle's edge, which shows as hairlines on scans
        // whose texture has a separate patch per triangle; scaling down smooths edges without that.
        let large = renderer.snapshot(atTime: 0, with: CGSize(width: side * 2, height: side * 2), antialiasingMode: .none)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            context.cgContext.interpolationQuality = .high
            large.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
    }
}
