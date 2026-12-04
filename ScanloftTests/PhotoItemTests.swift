import SceneKit
import XCTest
import simd
@testable import Scanloft

final class PhotoShapeTests: XCTestCase {
    /// Builds a shape from rows of text: "#" is filled, anything else is empty.
    static func shape(_ rows: [String]) -> PhotoShape {
        PhotoShape(columns: rows[0].count, rows: rows.count, cells: rows.flatMap { $0.map { $0 == "#" } })
    }

    func testCellsSurvivePackingAndJSON() throws {
        let cells = (0..<35).map { $0 % 3 == 0 || $0 == 34 }
        let shape = PhotoShape(columns: 7, rows: 5, cells: cells)
        XCTAssertEqual(shape.bits.count, 5)
        XCTAssertEqual(shape.cells, cells)
        XCTAssertEqual(shape.filledCount, cells.filter { $0 }.count)
        XCTAssertEqual(try JSONDecoder().decode(PhotoShape.self, from: JSONEncoder().encode(shape)), shape)
        XCTAssertEqual(PhotoShape.whole.cells, [true])
    }

    func testWholePhotoBecomesAPlainBoxOfExactlyTheTypedSize() throws {
        let size = SIMD3<Float>(1.2, 0.8, 0.4)
        for shape in [PhotoShape.whole, Self.shape(["####", "####", "####"])] {
            let mesh = PhotoExtruder.mesh(shape: shape, size: size)
            XCTAssertEqual(mesh.triangleCount, 12, "a full outline needs only a box")
            let bounds = try XCTUnwrap(mesh.bounds)
            XCTAssertEqual(bounds.min, SIMD3(-0.6, 0, -0.2))
            XCTAssertEqual(bounds.max, SIMD3(0.6, 0.8, 0.2))
            XCTAssertEqual(mesh.signedVolume, 1.2 * 0.8 * 0.4, accuracy: 1e-5)
        }
    }

    func testOutlineIsScaledToTheTypedSizeAndClosed() throws {
        // A chair-like outline with an empty margin and a gap between the legs.
        let shape = Self.shape([
            "........",
            ".##.....",
            ".##.....",
            ".#####..",
            ".#####..",
            ".#...#..",
            ".#...#..",
            "........",
        ])
        let size = SIMD3<Float>(0.5, 0.9, 0.45)
        let mesh = PhotoExtruder.mesh(shape: shape, size: size)
        let bounds = try XCTUnwrap(mesh.bounds)
        // The empty margin does not count: the outline itself spans the typed width and height.
        for (a, b) in [(bounds.min, SIMD3<Float>(-0.25, 0, -0.225)), (bounds.max, SIMD3<Float>(0.25, 0.9, 0.225))] {
            XCTAssertEqual(simd_distance(a, b), 0, accuracy: 1e-6)
        }
        // 18 of the 5 x 6 cells the outline spans are filled; a closed, outward-facing surface
        // encloses exactly that share of the box.
        XCTAssertEqual(shape.filledCount, 18)
        XCTAssertEqual(mesh.signedVolume, 0.5 * 0.9 * 0.45 * 18 / 30, accuracy: 1e-5)

        XCTAssertEqual(mesh.positions.count, mesh.normals.count)
        XCTAssertEqual(mesh.positions.count, mesh.uvs.count)
        XCTAssertTrue(mesh.indices.allSatisfy { Int($0) < mesh.positions.count })
        XCTAssertTrue(mesh.normals.allSatisfy { abs(simd_length($0) - 1) < 1e-6 })
        XCTAssertTrue(mesh.uvs.allSatisfy { $0.x >= 0 && $0.x <= 1 && $0.y >= 0 && $0.y <= 1 })
        // Area-weighted normals of a closed surface cancel out.
        var sum = SIMD3<Float>.zero
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = mesh.positions[Int(mesh.indices[t])], b = mesh.positions[Int(mesh.indices[t + 1])], c = mesh.positions[Int(mesh.indices[t + 2])]
            let normal = simd_cross(b - a, c - a)
            sum += normal
            XCTAssertGreaterThan(simd_dot(normal, mesh.normals[Int(mesh.indices[t])]), 0, "triangles wind to match their normals")
        }
        XCTAssertEqual(simd_length(sum), 0, accuracy: 1e-5)
    }

    func testPhotoIsUprightAndUnmirroredOnTheFront() throws {
        // Filled cells at columns 2...5 and rows 1...2 of an 8 x 4 photo.
        let shape = Self.shape(["........", "..####..", "..####..", "........"])
        let mesh = PhotoExtruder.mesh(shape: shape, size: SIMD3(2, 1, 0.5))
        func uv(at position: SIMD3<Float>, normal: SIMD3<Float>) throws -> SIMD2<Float> {
            let index = try XCTUnwrap(mesh.positions.indices.first { simd_distance(mesh.positions[$0], position) < 1e-6 && mesh.normals[$0] == normal })
            return mesh.uvs[index]
        }
        // Seen from the front (+z), the solid's top-left corner shows the photo's top-left of the object...
        XCTAssertEqual(try uv(at: SIMD3(-1, 1, 0.25), normal: SIMD3(0, 0, 1)), SIMD2(2.0 / 8, 1.0 / 4))
        // ...and its bottom-right corner the bottom-right.
        XCTAssertEqual(try uv(at: SIMD3(1, 0, 0.25), normal: SIMD3(0, 0, 1)), SIMD2(6.0 / 8, 3.0 / 4))
        // The top edge takes its colour from the first filled row.
        XCTAssertEqual(try uv(at: SIMD3(-1, 1, 0.25), normal: SIMD3(0, 1, 0)).y, 1.5 / 4, accuracy: 1e-6)
    }

    func testDamagedOutlineStillGivesABox() {
        var broken = PhotoShape.whole
        broken.columns = 50 // no longer matches its data
        XCTAssertFalse(broken.isValid)
        XCTAssertTrue(broken.cells.isEmpty)
        XCTAssertEqual(PhotoExtruder.mesh(shape: broken, size: SIMD3(1, 1, 1)).triangleCount, 12)
        XCTAssertEqual(PhotoExtruder.mesh(shape: Self.shape(["..", ".."]), size: SIMD3(1, 1, 1)).triangleCount, 12)
    }

    func testBinaryLayoutForTheWebViewer() {
        let mesh = PhotoExtruder.mesh(shape: .whole, size: SIMD3(1, 2, 3))
        let data = mesh.binaryData
        XCTAssertEqual(data.count, 8 + 24 * 32 + 36 * 4)
        func uint32(_ offset: Int) -> UInt32 { data.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
        func float(_ offset: Int) -> Float { data.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.loadUnaligned(as: Float.self) } }
        XCTAssertEqual(uint32(0), 24)
        XCTAssertEqual(uint32(4), 36)
        XCTAssertEqual(SIMD3(float(8), float(12), float(16)), mesh.positions[0])
        XCTAssertEqual(SIMD3(float(8 + 24 * 12), float(12 + 24 * 12), float(16 + 24 * 12)), mesh.normals[0])
        XCTAssertEqual(SIMD2(float(8 + 24 * 24), float(12 + 24 * 24)), mesh.uvs[0])
        XCTAssertEqual(uint32(8 + 24 * 32), mesh.indices[0])
    }

    func testSceneKitGeometryCarriesTextureCoordinatesAndTrueSize() {
        let geometry = PhotoExtruder.mesh(shape: Self.shape(["#.", "##"]), size: SIMD3(0.6, 0.9, 0.3)).makeGeometry()
        XCTAssertEqual(geometry.sources(for: .texcoord).count, 1)
        let (lo, hi) = geometry.boundingBox
        XCTAssertEqual(hi.x - lo.x, 0.6, accuracy: 1e-5)
        XCTAssertEqual(hi.y - lo.y, 0.9, accuracy: 1e-5)
        XCTAssertEqual(hi.z - lo.z, 0.3, accuracy: 1e-5)
        XCTAssertEqual(lo.y, 0, accuracy: 1e-6, "the solid stands on its base")
    }

    func testProportionsFollowThePhoto() {
        XCTAssertEqual(ItemProportions.height(forWidth: 0.8, aspect: 0.5), 1.6, accuracy: 1e-6)
        XCTAssertEqual(ItemProportions.width(forHeight: 1.6, aspect: 0.5), 0.8, accuracy: 1e-6)
        // A size worked out from the photo reads as cleanly as a typed one.
        XCTAssertEqual(LengthFormat.inputText(ItemProportions.width(forHeight: 0.6, aspect: 1), imperial: false), "60")
        XCTAssertEqual(LengthFormat.inputText(0.6 * 1.0000001, imperial: false), "60")
        XCTAssertEqual(LengthFormat.inputText(1.029, imperial: false), "102.9")
        XCTAssertEqual(LengthFormat.inputText(0.8128, imperial: true), "32")
    }
}

final class CutoutTests: XCTestCase {
    /// A picture with a plain backdrop and a rectangle of another colour on it.
    private func picture(width: Int = 40, height: Int = 30, backdrop: (UInt8, UInt8, UInt8) = (240, 240, 240),
                         object: (x: Int, y: Int, w: Int, h: Int) = (10, 8, 12, 16), color: (UInt8, UInt8, UInt8) = (40, 80, 160)) -> RGBAImage {
        var image = RGBAImage(width: width, height: height, fill: (backdrop.0, backdrop.1, backdrop.2, 255))
        for y in object.y..<object.y + object.h { for x in object.x..<object.x + object.w {
            let i = (y * width + x) * 4
            image.pixels[i] = color.0; image.pixels[i + 1] = color.1; image.pixels[i + 2] = color.2
        } }
        return image
    }

    func testPlainBackdropIsRemovedExactly() throws {
        let mask = try XCTUnwrap(Cutout.plainBackgroundMask(picture()))
        let extent = try XCTUnwrap(mask.extent)
        XCTAssertEqual([extent.x, extent.y, extent.width, extent.height], [10, 8, 12, 16])
        XCTAssertEqual(mask.filled.filter { $0 }.count, 12 * 16)
        XCTAssertTrue(mask.isUsable)
    }

    func testSoftShadowsAreFollowedButHolesInsideTheObjectStay() throws {
        // A backdrop that darkens gently from top to bottom, as under studio light.
        var image = picture()
        for y in 0..<30 { for x in 0..<40 where !(10..<22).contains(x) || !(8..<24).contains(y) {
            let i = (y * 40 + x) * 4, value = UInt8(240 - y)
            image.pixels[i] = value; image.pixels[i + 1] = value; image.pixels[i + 2] = value
        } }
        // A backdrop-coloured patch fully inside the object is part of it (it cannot be reached from the edge).
        let inside = (12 * 40 + 14) * 4
        image.pixels[inside] = 240; image.pixels[inside + 1] = 240; image.pixels[inside + 2] = 240
        let mask = try XCTUnwrap(Cutout.plainBackgroundMask(image))
        XCTAssertEqual(mask.filled.filter { $0 }.count, 12 * 16)
    }

    func testBusyBackgroundIsRefusedRatherThanGuessed() {
        var image = picture()
        for y in 0..<30 { for x in 0..<40 where (x / 3 + y / 3) % 2 == 0 && (x < 10 || x >= 22 || y < 8 || y >= 24) {
            let i = (y * 40 + x) * 4
            image.pixels[i] = 20; image.pixels[i + 1] = 200; image.pixels[i + 2] = 90
        } }
        XCTAssertNil(Cutout.plainBackgroundMask(image))
    }

    func testASceneThatFillsTheFrameIsNotMistakenForABackdrop() {
        // Mostly one colour at the edges, but the "object" runs off the picture on two sides:
        // a close-up or a room scene, where spreading in from the edge would carve out nonsense.
        let closeUp = picture(object: (x: 0, y: 0, w: 24, h: 10))
        XCTAssertNil(Cutout.plainBackgroundMask(closeUp))
        // Standing on the bottom edge is still fine: furniture photos are often framed that way.
        XCTAssertNotNil(Cutout.plainBackgroundMask(picture(object: (x: 14, y: 10, w: 12, h: 20))))
    }

    func testTransparencyAlreadyInThePictureIsUsed() throws {
        var image = picture()
        XCTAssertNil(Cutout.alphaMask(image), "an opaque picture has no cut-out of its own")
        for i in 0..<40 * 30 where i % 40 < 20 { image.pixels[i * 4 + 3] = 0 }
        let mask = try XCTUnwrap(Cutout.alphaMask(image))
        XCTAssertEqual(mask.coverage, 0.5, accuracy: 1e-9)
        XCTAssertEqual(mask.extent?.x, 20)
    }

    func testSpecksAreDroppedAndUselessMasksRejected() {
        var filled = [Bool](repeating: false, count: 400)
        for y in 5..<15 { for x in 5..<15 { filled[y * 20 + x] = true } }
        filled[0] = true // a stray pixel in the corner
        let tidy = PixelMask(width: 20, height: 20, filled: filled).removingSpecks()
        XCTAssertFalse(tidy.filled[0])
        XCTAssertEqual(tidy.filled.filter { $0 }.count, 100)
        XCTAssertEqual(tidy.extent?.x, 5)

        XCTAssertFalse(PixelMask(width: 20, height: 20, filled: [Bool](repeating: true, count: 400)).isUsable)
        XCTAssertFalse(PixelMask(width: 20, height: 20, filled: [Bool](repeating: false, count: 400)).isUsable)
        XCTAssertNil(PixelMask(width: 20, height: 20, filled: [Bool](repeating: false, count: 400)).extent)
    }

    func testCoarseOutlineKeepsProportionsAndRoughShape() {
        // 300 x 150 pixels, left half filled.
        var filled = [Bool](repeating: false, count: 300 * 150)
        for y in 0..<150 { for x in 0..<150 { filled[y * 300 + x] = true } }
        let shape = PixelMask(width: 300, height: 150, filled: filled).shape(maxCells: 100)
        XCTAssertEqual([shape.columns, shape.rows], [100, 50])
        XCTAssertEqual(shape.filledCount, 50 * 50)
        XCTAssertTrue(shape.cells[0])
        XCTAssertFalse(shape.cells[99])
        // Never more cells than pixels.
        let tiny = PixelMask(width: 3, height: 2, filled: [true, true, false, true, true, false]).shape()
        XCTAssertEqual([tiny.columns, tiny.rows], [3, 2])
    }

    func testEdgeColoursSpreadOutwardWithoutTouchingTheObject() throws {
        var image = picture()
        let mask = try XCTUnwrap(Cutout.plainBackgroundMask(image))
        let before = image
        Cutout.bleed(&image, mask: mask, passes: 3)
        func rgb(_ image: RGBAImage, _ x: Int, _ y: Int) -> [UInt8] { Array(image.pixels[(y * 40 + x) * 4..<(y * 40 + x) * 4 + 3]) }
        XCTAssertEqual(rgb(image, 12, 10), rgb(before, 12, 10), "the object keeps its own colours")
        XCTAssertEqual(rgb(image, 9, 10), [40, 80, 160], "the pixel just outside takes the object's colour")
        XCTAssertEqual(rgb(image, 7, 10), [40, 80, 160])
        XCTAssertEqual(rgb(image, 2, 10), [240, 240, 240], "far from the object nothing changes")
    }

    func testErosionPeelsOneRingAndBlendedEdgesAreRecoloured() throws {
        // The object has a one-pixel rim that is half object, half backdrop, as a real photo edge is.
        var image = picture()
        for y in 8..<24 { for x in 10..<22 where x == 10 || x == 21 || y == 8 || y == 23 {
            let i = (y * 40 + x) * 4
            image.pixels[i] = 140; image.pixels[i + 1] = 160; image.pixels[i + 2] = 200
        } }
        let mask = try XCTUnwrap(Cutout.plainBackgroundMask(image))
        XCTAssertEqual(mask.filled.filter { $0 }.count, 12 * 16, "the blended rim still belongs to the outline")
        let inner = mask.eroded()
        XCTAssertEqual(inner.filled.filter { $0 }.count, 10 * 14)
        XCTAssertEqual(inner.extent?.x, 11)
        Cutout.bleed(&image, mask: inner, passes: 3)
        XCTAssertEqual(Array(image.pixels[(8 * 40 + 15) * 4..<(8 * 40 + 15) * 4 + 3]), [40, 80, 160], "the rim takes the colour inside it")

        // A mask touching the picture's edge is peeled there too.
        let full = PixelMask(width: 4, height: 4, filled: [Bool](repeating: true, count: 16)).eroded()
        XCTAssertEqual(full.filled.filter { $0 }.count, 4)
    }

    func testCropKeepsTheRightPixels() {
        let image = picture()
        let cropped = image.cropped(x: 10, y: 8, width: 12, height: 16)
        XCTAssertEqual([cropped.width, cropped.height], [12, 16])
        XCTAssertEqual(Array(cropped.pixels[0..<3]), [40, 80, 160])
        XCTAssertEqual(Array(cropped.pixels[(15 * 12 + 11) * 4..<(15 * 12 + 11) * 4 + 3]), [40, 80, 160])
    }
}

final class PhotoItemBuilderTests: XCTestCase {
    private func photo(width: Int, height: Int, orientation: UIImage.Orientation = .up, draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { draw($0.cgContext) }
        return UIImage(cgImage: image.cgImage!, scale: 1, orientation: orientation)
    }

    func testPhotosAreReadUprightWhateverTheirRotationTag() throws {
        // Stored pixels: white, with a red block in the stored top-left corner.
        func stored(_ orientation: UIImage.Orientation) -> UIImage {
            photo(width: 40, height: 20, orientation: orientation) { context in
                context.setFillColor(UIColor.white.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
                context.setFillColor(UIColor.red.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
            }
        }
        func isRed(_ image: RGBAImage, _ x: Int, _ y: Int) -> Bool {
            let i = (y * image.width + x) * 4
            return image.pixels[i] > 200 && image.pixels[i + 1] < 60 && image.pixels[i + 2] < 60
        }
        let upright = try XCTUnwrap(PhotoItemBuilder.rgba(from: stored(.up), maxSide: 100))
        XCTAssertEqual([upright.width, upright.height], [40, 20])
        XCTAssertTrue(isRed(upright, 2, 2), "row 0 is the top of the photo")
        XCTAssertFalse(isRed(upright, 2, 17))

        // Tagged "rotate 90° clockwise to display", as a phone held upright writes it.
        let turned = try XCTUnwrap(PhotoItemBuilder.rgba(from: stored(.right), maxSide: 100))
        XCTAssertEqual([turned.width, turned.height], [20, 40])
        XCTAssertTrue(isRed(turned, 17, 2), "the stored top-left ends up at the top-right once upright")
        XCTAssertFalse(isRed(turned, 2, 2))

        let small = try XCTUnwrap(PhotoItemBuilder.rgba(from: stored(.up), maxSide: 20))
        XCTAssertEqual([small.width, small.height], [20, 10])
    }

    func testAnObjectOnAPlainWallIsCutOutWithItsProportions() throws {
        // A 100 x 200 blue cabinet on a light wall, in a 400 x 300 photo.
        let source = photo(width: 400, height: 300) { context in
            context.setFillColor(UIColor(white: 0.93, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            context.setFillColor(UIColor(red: 0.1, green: 0.3, blue: 0.7, alpha: 1).cgColor)
            context.fill(CGRect(x: 150, y: 50, width: 100, height: 200))
        }
        let prepared = try XCTUnwrap(PhotoItemBuilder.prepare(source, cutOut: true))
        XCTAssertTrue(prepared.isCutOut)
        XCTAssertEqual(prepared.aspect, 0.5, accuracy: 0.03)
        XCTAssertGreaterThan(Double(prepared.shape.filledCount) / Double(prepared.shape.columns * prepared.shape.rows), 0.9)
        let texture = try XCTUnwrap(UIImage(data: prepared.texture))
        XCTAssertEqual(texture.size.width / texture.size.height, 0.5, accuracy: 0.03)
        XCTAssertEqual(prepared.preview.size, texture.size)

        // With the cut-out switched off, the whole photo becomes the item.
        let whole = try XCTUnwrap(PhotoItemBuilder.prepare(source, cutOut: false))
        XCTAssertFalse(whole.isCutOut)
        XCTAssertEqual(whole.shape, .whole)
        XCTAssertEqual(whole.aspect, 4.0 / 3, accuracy: 1e-3)
    }
}

@MainActor
final class PhotoItemStoreTests: XCTestCase {
    private var root: URL!
    private var store: CaptureStore!
    private var capture: Capture!
    private let router = WebRouter(accessCode: "abc234", page: Data())
    private let shape = PhotoShapeTests.shape(["##.", "###"])
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoItemTests-\(UUID().uuidString)")
        store = CaptureStore(root: root)
        capture = try store.add(mesh: SampleFactory.sample(2).mesh, name: "Room", kind: .sample)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func photoFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: store.folder(for: capture.id).path).filter { $0.hasPrefix("item-") }.sorted()
    }

    private func get(_ path: String, code: String? = "abc234") -> HTTPResponse {
        router.respond(to: HTTPRequest(method: "GET", path: path, query: code.map { ["k": $0] } ?? [:]),
                       library: WebLibrary(captures: store.captures, layout: store.layout))
    }

    func testItemsSavedBeforePhotosExistedStillLoad() throws {
        let old = #"{"measurements":[],"items":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Crate","size":[0.5,0.4,0.3],"position":[1,0,2],"yaw":0.25}]}"#
        let decoded = try JSONDecoder().decode(CaptureAnnotations.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.items.first?.name, "Crate")
        XCTAssertNil(decoded.items.first?.photo)

        var annotations = CaptureAnnotations()
        annotations.items.append(PlacedItem(name: "Lamp", size: SIMD3(0.3, 1.5, 0.3), position: .zero, photo: shape))
        XCTAssertEqual(try JSONDecoder().decode(CaptureAnnotations.self, from: JSONEncoder().encode(annotations)), annotations)
    }

    func testPhotoIsKeptWithItsItemAndRemovedWithIt() throws {
        let lamp = PlacedItem(name: "Lamp", size: SIMD3(0.3, 1.5, 0.3), position: .zero, photo: shape)
        let chair = PlacedItem(name: "Chair", size: SIMD3(0.5, 0.9, 0.5), position: .zero, photo: shape)
        let box = PlacedItem(name: "Box", size: SIMD3(0.5, 0.5, 0.5), position: .zero)
        var annotations = CaptureAnnotations(items: [lamp, chair, box])
        try store.saveItemPhoto(jpeg, item: lamp.id, capture: capture.id)
        try store.saveItemPhoto(jpeg, item: chair.id, capture: capture.id)
        store.saveAnnotations(annotations, for: capture.id)
        XCTAssertEqual(try photoFiles().count, 2)
        XCTAssertEqual(try Data(contentsOf: store.itemPhotoURL(capture: capture.id, item: lamp.id)), jpeg)
        XCTAssertEqual(CaptureStore(root: root).annotations(for: capture).items.map(\.photo), [shape, shape, nil])

        // Deleting one item removes only its picture.
        annotations.items.removeAll { $0.id == lamp.id }
        store.saveAnnotations(annotations, for: capture.id)
        XCTAssertEqual(try photoFiles(), ["item-\(chair.id.uuidString).jpg"])

        // Clearing everything removes the rest, and leaves the capture itself alone.
        store.saveAnnotations(CaptureAnnotations(), for: capture.id)
        XCTAssertEqual(try photoFiles(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.modelURL(for: capture).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.thumbnailURL(for: capture).path))

        // A picture for a capture that does not exist is never written.
        let stranger = UUID()
        try store.saveItemPhoto(jpeg, item: lamp.id, capture: stranger)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(for: stranger).path))
    }

    func testWebViewerGetsTheSameSolidAndPicture() throws {
        let lamp = PlacedItem(name: "Lamp", size: SIMD3(0.3, 1.5, 0.2), position: SIMD3(1, 0, 0.5), yaw: 0.3, photo: shape)
        let box = PlacedItem(name: "Box", size: SIMD3(0.5, 0.5, 0.5), position: .zero)
        try store.saveItemPhoto(jpeg, item: lamp.id, capture: capture.id)
        store.saveAnnotations(CaptureAnnotations(items: [lamp, box]), for: capture.id)
        let id = capture.id.uuidString

        let overlay = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/annotations/\(id)").body) as? [String: Any])
        let items = try XCTUnwrap(overlay["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["photo"] as? Bool }, [true, false])
        XCTAssertEqual(items.first?["id"] as? String, lamp.id.uuidString)
        XCTAssertEqual((items.first?["position"] as? [Double])?.count, 3)

        let mesh = get("/itemmesh/\(id)/\(lamp.id.uuidString.lowercased())")
        XCTAssertEqual(mesh.status, 200)
        XCTAssertEqual(mesh.body, PhotoExtruder.mesh(shape: shape, size: lamp.size).binaryData, "the page draws the solid the app draws")
        let picture = get("/itemphoto/\(id)/\(lamp.id.uuidString)")
        XCTAssertEqual(picture.status, 200)
        XCTAssertEqual(picture.contentType, "image/jpeg")
        XCTAssertEqual(picture.body, jpeg)

        for route in ["itemmesh", "itemphoto"] {
            XCTAssertEqual(get("/\(route)/\(id)/\(lamp.id.uuidString)", code: nil).status, 401, route)
            XCTAssertEqual(get("/\(route)/\(id)/\(box.id.uuidString)").status, 404, "a plain box has no photo")
            XCTAssertEqual(get("/\(route)/\(id)/\(UUID().uuidString)").status, 404, route)
            XCTAssertEqual(get("/\(route)/\(UUID().uuidString)/\(lamp.id.uuidString)").status, 404, route)
            XCTAssertEqual(get("/\(route)/\(id)/..%2F..%2Findex.json").status, 404, route)
            XCTAssertEqual(get("/\(route)/\(id)").status, 404, route)
        }

        // The item is listed but its picture has gone missing: the page gets a clean 404.
        try FileManager.default.removeItem(at: store.itemPhotoURL(capture: capture.id, item: lamp.id))
        XCTAssertEqual(get("/itemphoto/\(id)/\(lamp.id.uuidString)").status, 404)
        XCTAssertEqual(get("/itemmesh/\(id)/\(lamp.id.uuidString)").status, 200)
    }
}
