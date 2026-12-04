import SceneKit
import XCTest
import simd
@testable import Scanloft

/// A flat wall facing +z, split into a grid of triangles like a scanned surface.
func wallMesh(z: Float, halfWidth: Float = 1, halfHeight: Float = 0.75, grid: Int = 8, centre: SIMD2<Float> = .zero) -> MeshData {
    var mesh = MeshData()
    for j in 0...grid { for i in 0...grid {
        mesh.positions.append(SIMD3(centre.x - halfWidth + 2 * halfWidth * Float(i) / Float(grid),
                                    centre.y - halfHeight + 2 * halfHeight * Float(j) / Float(grid), z))
        mesh.normals.append(SIMD3(0, 0, 1))
    } }
    for j in 0..<grid { for i in 0..<grid {
        let a = UInt32(j * (grid + 1) + i), b = a + 1, c = a + UInt32(grid + 1), d = c + 1
        mesh.indices.append(contentsOf: [a, b, d, a, d, c])
    } }
    return mesh
}

private func centroid(_ mesh: MeshData, _ t: Int) -> SIMD3<Float> {
    var sum = SIMD3<Float>.zero
    for k in 0..<3 { sum += mesh.positions[Int(mesh.indices[t * 3 + k])] }
    return sum / 3
}

/// A baked texture, with look-ups by the mesh's own triangles.
private struct Baked {
    let result: TextureBaker.Result
    let pages: [TextureBaker.Page]
    private var places: [SIMD3<UInt32>: (page: Int, corners: [SIMD2<Float>])] = [:]

    init(_ baked: (result: TextureBaker.Result, pages: [TextureBaker.Page])) {
        result = baked.result
        pages = baked.pages
        let skin = baked.result.skin
        for (page, indices) in skin.pages.enumerated() {
            for t in stride(from: 0, to: indices.count, by: 3) {
                let key = SIMD3(skin.sources[Int(indices[t])], skin.sources[Int(indices[t + 1])], skin.sources[Int(indices[t + 2])])
                places[key] = (page, (0..<3).map { skin.uvs[Int(indices[t + $0])] })
            }
        }
    }

    /// Which page a triangle of the mesh is on, and where its three corners sit there.
    func place(_ mesh: MeshData, _ t: Int) -> (page: Int, corners: [SIMD2<Float>]) {
        places[SIMD3(mesh.indices[t * 3], mesh.indices[t * 3 + 1], mesh.indices[t * 3 + 2])] ?? (0, [.zero, .zero, .zero])
    }

    func texel(page: Int, at uv: SIMD2<Float>) -> SIMD3<Float> {
        let image = pages[page]
        let x = min(image.width - 1, Int(uv.x * Float(image.width))), y = min(image.height - 1, Int(uv.y * Float(image.height)))
        let o = (y * image.width + x) * 4
        return SIMD3(Float(image.rgba[o]), Float(image.rgba[o + 1]), Float(image.rgba[o + 2]))
    }

    /// The texture's colour in the middle of a triangle, or (with `toward`) most of the way to one corner.
    func colour(_ mesh: MeshData, _ t: Int, toward corner: Int? = nil) -> SIMD3<Float> {
        let place = place(mesh, t)
        let middle = (place.corners[0] + place.corners[1] + place.corners[2]) / 3
        guard let corner else { return texel(page: place.page, at: middle) }
        return texel(page: place.page, at: place.corners[corner] * 0.9 + middle * 0.1)
    }
}

final class TextureBakerTests: XCTestCase {
    private let intrinsics: simd_float3x3 = {
        var k = matrix_identity_float3x3
        k.columns.0.x = 150; k.columns.1.y = 150; k.columns.2.x = 100; k.columns.2.y = 75
        return k
    }()

    /// A camera at `position` looking straight down −z, with a 200 × 150 picture.
    private func frame(at position: SIMD3<Float> = .zero, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> TextureFrame {
        var rgba = [UInt8](repeating: 255, count: 200 * 150 * 4)
        for y in 0..<150 { for x in 0..<200 {
            let (r, g, b) = pixel(x, y)
            rgba[(y * 200 + x) * 4] = r; rgba[(y * 200 + x) * 4 + 1] = g; rgba[(y * 200 + x) * 4 + 2] = b
        } }
        var pose = matrix_identity_float4x4
        pose.columns.3 = SIMD4(position, 1)
        return TextureFrame(width: 200, height: 150, intrinsics: intrinsics, cameraTransform: pose, jpeg: nil,
                            pixels: RGBAImage(width: 200, height: 150, pixels: rgba))
    }

    /// Red grows left to right, green grows top to bottom: any flip or mirror shows up.
    private let gradient: (Int, Int) -> (UInt8, UInt8, UInt8) = { x, y in (UInt8(x * 255 / 199), UInt8(y * 255 / 149), 40) }

    /// What the gradient picture shows at a point in space, seen from the origin.
    private func seen(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let u = 150 * p.x / -p.z + 100, v = 150 * -p.y / -p.z + 75
        return SIMD3((u - 0.5) * 255 / 199, (v - 0.5) * 255 / 149, 40)
    }

    private func bake(_ mesh: MeshData, _ frames: [TextureFrame], fallback: [SIMD3<Float>]? = nil,
                      settings: TextureBaker.Settings = TextureBaker.Settings()) -> Baked? {
        TextureBaker.bake(positions: mesh.positions, indices: mesh.indices, frames: frames, fallbackColors: fallback, settings: settings).map(Baked.init)
    }

    func testPatchesArePackedOntoPagesAndShrinkTogetherOnlyWhenTheyMust() throws {
        func patch(_ w: Float, _ h: Float, density: Float = 1000) -> TextureBaker.Patch {
            TextureBaker.Patch(frame: 0, minU: 10, minV: 20, maxU: 10 + w, maxV: 20 + h, density: density)
        }
        func assertApart(_ patches: [TextureBaker.Patch], pages: [(width: Int, height: Int)], file: StaticString = #filePath, line: UInt = #line) {
            for (i, a) in patches.enumerated() {
                XCTAssertTrue(a.page < pages.count && a.x >= 0 && a.y >= 0 && a.x + a.width <= pages[a.page].width && a.y + a.height <= pages[a.page].height,
                              "patch \(i) lies on its page", file: file, line: line)
                for b in patches[(i + 1)...] where b.page == a.page {
                    let apart = a.x + a.width <= b.x || b.x + b.width <= a.x || a.y + a.height <= b.y || b.y + b.height <= a.y
                    XCTAssertTrue(apart, "patches never share texels", file: file, line: line)
                }
            }
        }

        var few = [patch(200, 100), patch(50, 300), patch(256, 256), patch(8, 8)]
        let small = try XCTUnwrap(TextureBaker.pack(&few, fallbackTriangles: 10))
        XCTAssertEqual(small.pages.count, 1)
        XCTAssertEqual(small.pages[0].width, 1024, "a small scan gets a small page")
        XCTAssertEqual(small.density, .infinity, "pictures keep their full sharpness when they fit")
        assertApart(few, pages: small.pages)
        for a in few {
            XCTAssertEqual(a.scale, 1)
            XCTAssertEqual(a.width, Int(a.maxU - a.minU) + 2 * TextureBaker.padding)
            XCTAssertGreaterThanOrEqual(a.y, TextureBaker.fallbackCell, "the unseen triangles' squares have the top of the first page")
        }

        // More than one page holds: it spills onto further pages, still at full sharpness.
        var many = [TextureBaker.Patch](repeating: patch(300, 300), count: 400)
        let spread = try XCTUnwrap(TextureBaker.pack(&many, fallbackTriangles: 0))
        XCTAssertGreaterThan(spread.pages.count, 1)
        XCTAssertLessThanOrEqual(spread.pages.count, TextureBaker.Settings().maxPages)
        XCTAssertEqual(spread.density, .infinity)
        XCTAssertTrue(many.allSatisfy { $0.scale == 1 })
        XCTAssertTrue(spread.pages.allSatisfy { $0.width == 4096 && $0.height <= 4096 })
        assertApart(many, pages: spread.pages)
        XCTAssertEqual(many.map(\.page), many.map(\.page).sorted(), "pages are filled in the order the patches come")

        // Only one page allowed: everything shrinks by the same factor, and no more than needed.
        var tight = [TextureBaker.Patch](repeating: patch(300, 300), count: 400)
        var onePage = TextureBaker.Settings()
        onePage.maxPages = 1
        let squeezed = try XCTUnwrap(TextureBaker.pack(&tight, fallbackTriangles: 0, settings: onePage))
        XCTAssertEqual(squeezed.pages.count, 1)
        XCTAssertLessThan(squeezed.density, 1000)
        XCTAssertGreaterThan(squeezed.density, 500, "but no more than needed")
        XCTAssertEqual(Set(tight.map(\.width)).count, 1)
        assertApart(tight, pages: squeezed.pages)

        // A close-up shows a surface with more pixels per metre than a distant picture. When
        // space is short both are brought to the same texels per metre, so the close-up
        // gives up more and does not crowd the rest out.
        var mixed = [TextureBaker.Patch](repeating: patch(300, 300, density: 2000), count: 300)
            + [TextureBaker.Patch](repeating: patch(300, 300, density: 500), count: 300)
        let shared = try XCTUnwrap(TextureBaker.pack(&mixed, fallbackTriangles: 0, settings: onePage))
        XCTAssertLessThan(shared.density, 500)
        XCTAssertLessThan(mixed[0].scale, mixed[599].scale)
        XCTAssertEqual(mixed[0].scale * 2000, mixed[599].scale * 500, accuracy: 1)

        // One picture taken almost touching a surface has far more pixels per metre than the
        // rest. It must not stop the search for a sharpness at which everything fits.
        var skewed = [TextureBaker.Patch](repeating: patch(300, 300), count: 400) + [patch(300, 300, density: 200_000)]
        let fitted = try XCTUnwrap(TextureBaker.pack(&skewed, fallbackTriangles: 0, settings: onePage))
        XCTAssertGreaterThan(fitted.density, 500)
        XCTAssertLessThan(skewed[400].scale, 0.01, "the extreme close-up is shrunk to the same texels per metre as the rest")

        var none: [TextureBaker.Patch] = []
        XCTAssertNotNil(TextureBaker.pack(&none, fallbackTriangles: 5))
        var tiny = TextureBaker.Settings()
        tiny.maxPages = 1
        tiny.pageSide = 128
        var impossible = [TextureBaker.Patch](repeating: patch(4000, 4000), count: 2000)
        XCTAssertNil(TextureBaker.pack(&impossible, fallbackTriangles: 0, settings: tiny), "cannot fit: the caller falls back to plain colour")
    }

    /// A whole room holds more camera picture than one page can: with a single page
    /// everything is shrunk to fit, and must still show the right part of the right picture.
    func testAScanTooBigForItsPagesIsShrunkButStillShowsTheRightPicture() throws {
        // A 6 m × 3 m wall one metre away, photographed by 24 cameras in a grid. The wall's
        // pattern repeats once per camera spacing, so every camera takes the same picture and
        // the colour at any point of the wall is known whichever picture was used for it.
        let stepX: Float = 1, stepY: Float = 0.75, focal: Float = 1500
        let width = 2000, height = 1500
        func pattern(_ x: Float, _ y: Float) -> SIMD3<Float> {
            SIMD3(127.5 + 100 * sin(2 * .pi * x / stepX), 127.5 + 100 * sin(2 * .pi * y / stepY),
                  127.5 + 100 * sin(2 * .pi * x / 0.25) * sin(2 * .pi * y / 0.25))
        }
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        rgba.withUnsafeMutableBufferPointer { pixels in
            for v in 0..<height {
                let y = -(Float(v) + 0.5 - Float(height) / 2) / focal
                for u in 0..<width {
                    let color = pattern((Float(u) + 0.5 - Float(width) / 2) / focal, y)
                    let o = (v * width + u) * 4
                    pixels[o] = UInt8(color.x.rounded()); pixels[o + 1] = UInt8(color.y.rounded()); pixels[o + 2] = UInt8(color.z.rounded())
                }
            }
        }
        let picture = RGBAImage(width: width, height: height, pixels: rgba)
        var lens = matrix_identity_float3x3
        lens.columns.0.x = focal; lens.columns.1.y = focal; lens.columns.2.x = Float(width) / 2; lens.columns.2.y = Float(height) / 2
        var frames: [TextureFrame] = []
        for j in 0..<4 { for i in 0..<6 {
            var pose = matrix_identity_float4x4
            pose.columns.3 = SIMD4((Float(i) - 2.5) * stepX, (Float(j) - 1.5) * stepY, 0, 1)
            frames.append(TextureFrame(width: width, height: height, intrinsics: lens, cameraTransform: pose, jpeg: nil, pixels: picture))
        } }
        let wall = wallMesh(z: -1, halfWidth: 3, halfHeight: 1.5, grid: 48)
        var onePage = TextureBaker.Settings()
        onePage.maxPages = 1

        let baked = try XCTUnwrap(bake(wall, frames, settings: onePage))
        XCTAssertEqual(baked.result.coverage, 1)
        XCTAssertEqual(baked.pages.count, 1)
        XCTAssertEqual(baked.pages[0].width, onePage.pageSide)
        XCTAssertLessThanOrEqual(baked.pages[0].height, onePage.pageSide)
        XCTAssertEqual(baked.result.framesUsed, 24)

        // Shrunk: fewer texels per metre than the camera had pixels, but not needlessly few.
        XCTAssertLessThan(baked.result.texelsPerMetre, focal * 0.95, "this much picture cannot fit at full size")
        XCTAssertGreaterThan(baked.result.texelsPerMetre, focal * 0.4, "but it is not shrunk more than it has to be")

        // Every triangle, in its middle and close to each corner, shows the wall's own pattern there.
        var worst: Float = 0
        func check(_ point: SIMD3<Float>, _ colour: SIMD3<Float>) {
            // What is painted on the wall there: the picture's pattern, placed by any one camera.
            let painted = pattern(point.x - frames[0].cameraTransform.columns.3.x, point.y - frames[0].cameraTransform.columns.3.y)
            worst = max(worst, simd_reduce_max(simd_abs(colour - painted)))
        }
        for t in 0..<wall.triangleCount {
            let centre = centroid(wall, t)
            check(centre, baked.colour(wall, t))
            for k in 0..<3 {
                let corner = wall.positions[Int(wall.indices[t * 3 + k])]
                check(corner * 0.9 + centre * 0.1, baked.colour(wall, t, toward: k))
            }
        }
        XCTAssertLessThan(worst, 12, "the shrunk texture is the right picture in the right place everywhere")
    }

    func testALargerScanSpreadsOverSeveralPagesAtFullSharpness() throws {
        // Four cameras, each close to its own quarter of a wall whose colour depends on
        // where you are on it. The pages here are small, so the pictures need several.
        func painted(_ x: Float, _ y: Float) -> SIMD3<Float> { SIMD3(127.5 + 110 * x, 127.5 + 150 * y, 60) }
        var frames: [TextureFrame] = []
        for corner in [SIMD2<Float>(-0.5, 0.375), SIMD2(0.5, 0.375), SIMD2(-0.5, -0.375), SIMD2(0.5, -0.375)] {
            frames.append(frame(at: SIMD3(corner.x, corner.y, 0)) { x, y in
                let colour = painted(corner.x + (Float(x) + 0.5 - 100) / 150, corner.y - (Float(y) + 0.5 - 75) / 150)
                return (UInt8(min(255, max(0, colour.x))), UInt8(min(255, max(0, colour.y))), 60)
            })
        }
        let wall = wallMesh(z: -1, grid: 16)
        var small = TextureBaker.Settings()
        small.pageSide = 256
        let baked = try XCTUnwrap(bake(wall, frames, settings: small))
        XCTAssertGreaterThan(baked.pages.count, 1)
        XCTAssertEqual(baked.result.pageSizes.count, baked.pages.count)
        XCTAssertEqual(baked.result.skin.pages.count, baked.pages.count)
        XCTAssertEqual(baked.result.framesUsed, 4)
        XCTAssertEqual(baked.result.texelsPerMetre, 150, accuracy: 8, "nothing had to be shrunk: the camera's own 150 pixels per metre")
        XCTAssertTrue(baked.result.skin.fits(vertexCount: wall.vertexCount, triangleCount: wall.triangleCount))
        var onPage = Set<Int>()
        for t in 0..<wall.triangleCount {
            let centre = centroid(wall, t)
            onPage.insert(baked.place(wall, t).page)
            let got = baked.colour(wall, t), want = painted(centre.x, centre.y)
            XCTAssertEqual(got.x, want.x, accuracy: 8, "triangle \(t)")
            XCTAssertEqual(got.y, want.y, accuracy: 8, "triangle \(t)")
        }
        XCTAssertEqual(onPage.count, baked.pages.count, "every page is used")
    }

    func testAPictureIsCutToFitRoundThePartsOfItThatAreUsed() throws {
        // One camera sees two small panels in opposite corners of its picture and nothing
        // in between. Kept as one piece, the texture would be mostly the gap between them.
        var scene = wallMesh(z: -2, halfWidth: 0.25, halfHeight: 0.2, grid: 6, centre: SIMD2(-0.9, 0.6))
        scene.append(wallMesh(z: -2, halfWidth: 0.25, halfHeight: 0.2, grid: 6, centre: SIMD2(0.9, -0.6)))
        let apart = try XCTUnwrap(bake(scene, [frame(pixel: gradient)]))
        XCTAssertEqual(apart.result.patches, 2, "one piece round each panel")
        XCTAssertLessThan(apart.pages[0].height, 80, "far less than the 150 rows the whole picture would take")
        for t in 0..<scene.triangleCount {
            let got = apart.colour(scene, t), want = seen(centroid(scene, t))
            XCTAssertEqual(got.x, want.x, accuracy: 6, "triangle \(t)")
            XCTAssertEqual(got.y, want.y, accuracy: 6, "triangle \(t)")
        }

        // A picture the scan uses all over stays in one piece: no joins inside it.
        let wall = wallMesh(z: -2)
        XCTAssertEqual(try XCTUnwrap(bake(wall, [frame(pixel: gradient)])).result.patches, 1)
        // Told to tolerate gaps, even the two panels stay together.
        var tolerant = TextureBaker.Settings()
        tolerant.wellUsed = 0.05
        XCTAssertEqual(try XCTUnwrap(bake(scene, [frame(pixel: gradient)], settings: tolerant)).result.patches, 1)
    }

    func testEachTriangleShowsWhatTheCameraSawThereTheRightWayRound() throws {
        let wall = wallMesh(z: -2)
        let baked = try XCTUnwrap(bake(wall, [frame(pixel: gradient)]))
        XCTAssertEqual(baked.result.skin.triangleCount, wall.triangleCount)
        XCTAssertEqual(baked.result.coverage, 1)
        XCTAssertEqual(baked.pages.count, 1)
        for t in 0..<wall.triangleCount {
            let got = baked.colour(wall, t), want = seen(centroid(wall, t))
            XCTAssertEqual(got.x, want.x, accuracy: 6, "triangle \(t): left-right")
            XCTAssertEqual(got.y, want.y, accuracy: 6, "triangle \(t): top-bottom")
        }
        // And at a corner of a triangle, not just its middle: the patch is not rotated.
        let inside: SIMD3<Float> = wall.positions[Int(wall.indices[0])] * 0.9 + centroid(wall, 0) * 0.1
        XCTAssertEqual(baked.colour(wall, 0, toward: 0).x, seen(inside).x, accuracy: 8)
        XCTAssertEqual(baked.colour(wall, 0, toward: 0).y, seen(inside).y, accuracy: 8)

        // One picture, one patch: every point of the wall is drawn once, not once per triangle.
        XCTAssertEqual(baked.result.patches, 1)
        XCTAssertEqual(baked.result.skin.vertexCount, wall.vertexCount)
        XCTAssertTrue(baked.result.skin.fits(vertexCount: wall.vertexCount, triangleCount: wall.triangleCount))
        XCTAssertFalse(baked.result.skin.fits(vertexCount: wall.vertexCount - 1, triangleCount: wall.triangleCount))
        XCTAssertFalse(baked.result.skin.fits(vertexCount: wall.vertexCount, triangleCount: wall.triangleCount + 1))
    }

    func testCompressedFramesAndFramesOnDiskGiveTheSamePicture() throws {
        var compressed = frame(pixel: gradient)
        let image = try XCTUnwrap(MeshData.image(rgba: compressed.pixels!.pixels, width: 200, height: 150))
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        compressed.jpeg = jpeg
        compressed.pixels = nil
        let decoded = try XCTUnwrap(compressed.decoded())
        XCTAssertEqual([decoded.width, decoded.height], [200, 150])
        XCTAssertLessThan(decoded.pixels[0], 20, "top-left of the picture is dark red...")
        XCTAssertGreaterThan(decoded.pixels[(0 * 200 + 199) * 4], 235, "...top-right is bright red")
        XCTAssertGreaterThan(decoded.pixels[(149 * 200 + 0) * 4 + 1], 235, "and green grows downward")

        let wall = wallMesh(z: -2)
        let t = 5
        let want = seen(centroid(wall, t))
        let fromMemory = try XCTUnwrap(bake(wall, [compressed]))
        XCTAssertEqual(fromMemory.colour(wall, t).x, want.x, accuracy: 12)
        XCTAssertEqual(fromMemory.colour(wall, t).y, want.y, accuracy: 12)

        // The same picture as a file, the way a long scan keeps its photos.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("frame-\(UUID().uuidString).jpg")
        try jpeg.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var onDisk = compressed
        onDisk.jpeg = nil
        onDisk.file = file
        let fromDisk = try XCTUnwrap(bake(wall, [onDisk]))
        XCTAssertEqual(fromDisk.colour(wall, t), fromMemory.colour(wall, t))

        // A picture that is not the stated size, or is missing, is refused rather than misread.
        compressed.width = 100
        XCTAssertNil(compressed.decoded())
        onDisk.file = file.appendingPathExtension("gone")
        XCTAssertNil(onDisk.decoded())
    }

    func testAHiddenSurfaceIsNotPaintedWithWhatIsInFrontOfIt() throws {
        // A wall, and a smaller panel in front of its middle. The only camera sees red everywhere.
        var scene = wallMesh(z: -3, halfWidth: 1.5, halfHeight: 1.1, grid: 12)
        let wallTriangles = scene.triangleCount
        scene.append(wallMesh(z: -1.5, halfWidth: 0.3, halfHeight: 0.3, grid: 4))
        let blue = [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: scene.vertexCount)
        let baked = try XCTUnwrap(bake(scene, [frame { _, _ in (255, 0, 0) }], fallback: blue))
        var hidden = 0, visible = 0
        for t in 0..<wallTriangles {
            let centre = centroid(scene, t)
            let color = baked.colour(scene, t)
            // The panel's shadow on the wall, seen from the origin, is twice its size.
            if abs(centre.x) < 0.45 && abs(centre.y) < 0.45 {
                XCTAssertGreaterThan(color.z, 200, "behind the panel: fallback colour, not the panel's picture")
                XCTAssertLessThan(color.x, 60)
                XCTAssertEqual(baked.place(scene, t).page, 0, "unseen triangles live on the first page")
                hidden += 1
            } else if abs(centre.x) > 0.8 || abs(centre.y) > 0.8 {
                XCTAssertGreaterThan(color.x, 200, "in plain view: the camera's picture")
                visible += 1
            }
        }
        XCTAssertGreaterThan(hidden, 4)
        XCTAssertGreaterThan(visible, 50)
        for t in wallTriangles..<scene.triangleCount {
            XCTAssertGreaterThan(baked.colour(scene, t).x, 200, "the panel itself is in view")
        }
        XCTAssertLessThan(baked.result.coverage, 1)
        XCTAssertGreaterThan(baked.result.coverage, 0.6, "most of the scene is in plain view")
        XCTAssertTrue(baked.result.skin.fits(vertexCount: scene.vertexCount, triangleCount: scene.triangleCount))
    }

    func testPatchesArePaddedWithTheirOwnPictureNotANeighbours() throws {
        // Two cameras a little apart: the left one sees only red, the right one only blue,
        // so the wall is textured from two different pictures.
        let wall = wallMesh(z: -2)
        let baked = try XCTUnwrap(bake(wall, [
            frame(at: SIMD3(-0.5, 0, 0)) { _, _ in (255, 0, 0) }, frame(at: SIMD3(0.5, 0, 0)) { _, _ in (0, 0, 255) },
        ]))
        XCTAssertGreaterThanOrEqual(baked.result.patches, 2)
        XCTAssertLessThan(baked.result.patches, wall.triangleCount / 4, "triangles sharing a picture share a patch")
        // Points on the join are drawn once for each side; the rest are shared.
        XCTAssertGreaterThan(baked.result.skin.vertexCount, wall.vertexCount)
        XCTAssertLessThan(baked.result.skin.vertexCount, wall.vertexCount * 2)
        let page = baked.pages[0]
        var reds = 0, blues = 0
        for t in 0..<wall.triangleCount {
            let place = baked.place(wall, t)
            XCTAssertEqual(place.page, 0)
            let corners = place.corners.map { $0 * SIMD2(Float(page.width), Float(page.height)) }
            let centre = baked.colour(wall, t)
            let red = centre.x > 200
            XCTAssertNotEqual(red, centre.z > 200, "every triangle is one picture or the other")
            if red { reds += 1 } else { blues += 1 }
            // Every texel within two texels of the triangle carries the same picture, so
            // smoothing or shrinking the texture near its edge cannot pick up another.
            let minX = Int(corners.map(\.x).min()!) - 2, maxX = Int(corners.map(\.x).max()!) + 2
            let minY = Int(corners.map(\.y).min()!) - 2, maxY = Int(corners.map(\.y).max()!) + 2
            for y in stride(from: minY, through: maxY, by: 3) {
                for x in stride(from: minX, through: maxX, by: 3) {
                    let o = (y * page.width + x) * 4
                    XCTAssertEqual(page.rgba[o] > 200, red, "triangle \(t) at texel (\(x), \(y))")
                    XCTAssertEqual(page.rgba[o + 2] > 200, !red)
                }
            }
        }
        XCTAssertGreaterThan(reds, 20)
        XCTAssertGreaterThan(blues, 20)
    }

    func testTheBestViewWinsAndUselessFramesMeanNoTexture() throws {
        let wall = wallMesh(z: -2)
        let near = frame { _, _ in (0, 255, 0) }
        var far = frame(at: SIMD3(0, 0, 1)) { _, _ in (255, 0, 255) }
        let baked = try XCTUnwrap(bake(wall, [far, near]))
        for t in 0..<wall.triangleCount {
            XCTAssertGreaterThan(baked.colour(wall, t).y, 200, "the closer camera's picture is used")
        }
        XCTAssertEqual(baked.result.framesUsed, 1)

        // A close-up smeared by movement shows less than a sharp picture from further back.
        var smeared = near
        smeared.blur = 4
        let sharpWins = try XCTUnwrap(bake(wall, [far, smeared]))
        XCTAssertLessThan(sharpWins.colour(wall, 20).y, 60, "the sharp picture from further away is used")
        smeared.blur = 1.2
        let closeWins = try XCTUnwrap(bake(wall, [far, smeared]))
        XCTAssertGreaterThan(closeWins.colour(wall, 20).y, 200, "a slight smear does not outweigh being closer")

        // Too far away to be worth using at all.
        far.cameraTransform.columns.3.z = 9
        XCTAssertNil(bake(wall, [far]))
        // A camera behind the wall sees only its back; one facing away sees nothing.
        XCTAssertNil(bake(wall, [frame(at: SIMD3(0, 0, -4), pixel: gradient)]))
        XCTAssertNil(bake(wall, []))
        XCTAssertNil(bake(MeshData(), [near]))
        var broken = wall
        broken.indices = [0, 1, 9999]
        XCTAssertNil(bake(broken, [near]), "a broken mesh is refused, not crashed on")
    }
}

final class ScanTextureCaptureTests: XCTestCase {
    func testSteadinessAndPredictedSmear() throws {
        var a = matrix_identity_float4x4, b = matrix_identity_float4x4
        XCTAssertTrue(MotionGate.isSteady(from: a, to: b, seconds: 1.0 / 60))
        b.columns.3.x = 0.005 // 0.3 m/s
        XCTAssertTrue(MotionGate.isSteady(from: a, to: b, seconds: 1.0 / 60))
        XCTAssertEqual(MotionGate.motion(from: a, to: b, seconds: 1.0 / 60).speed, 0.3, accuracy: 1e-3)
        b.columns.3.x = 0.03  // 1.8 m/s
        XCTAssertFalse(MotionGate.isSteady(from: a, to: b, seconds: 1.0 / 60))
        b = matrix_identity_float4x4
        b.columns.2 = SIMD4(sin(0.03), 0, cos(0.03), 0) // 1.8 rad/s
        XCTAssertFalse(MotionGate.isSteady(from: a, to: b, seconds: 1.0 / 60))
        XCTAssertEqual(MotionGate.motion(from: a, to: b, seconds: 1.0 / 60).turnRate, 1.8, accuracy: 1e-2)
        a = b
        XCTAssertTrue(MotionGate.isSteady(from: a, to: b, seconds: 0), "no time passed: nothing to judge")

        // Turning at 0.1 rad/s with the shutter open 1/60 s smears a 1450-pixel-focal picture by 2.4 pixels...
        XCTAssertEqual(MotionGate.blur(turnRate: 0.1, speed: 0, exposure: 1.0 / 60, focal: 1450), 2.42, accuracy: 0.01)
        // ...a faster shutter smears it less, and standing still not at all.
        XCTAssertEqual(MotionGate.blur(turnRate: 0.1, speed: 0, exposure: 1.0 / 240, focal: 1450), 0.6, accuracy: 0.01)
        XCTAssertEqual(MotionGate.blur(turnRate: 0, speed: 0, exposure: 1.0 / 60, focal: 1450), 0)
        XCTAssertGreaterThan(MotionGate.blur(turnRate: 0, speed: 0.5, exposure: 1.0 / 60, focal: 1450), MotionGate.sharpBlur, "walking pace smears too")
    }

    func testCaptureHealthFollowsThePhonesMovementAndAsksToSlowDown() {
        var meter = CaptureHealthMeter()
        var time = 0.0
        /// Feeds the same reading at 60 frames a second; returns how many times the phone buzzed.
        @discardableResult
        func feed(_ blur: Float, seconds: Double, trouble: String? = nil, tooFast: Bool = false) -> Int {
            var buzzes = 0
            for _ in 0..<Int((seconds * 60).rounded()) {
                time += 1.0 / 60
                if meter.update(blur: blur, time: time, trouble: trouble, movingTooFast: tooFast) { buzzes += 1 }
            }
            return buzzes
        }

        // Held still, then a gentle sweep.
        feed(0.5, seconds: 1)
        XCTAssertEqual(meter.health, CaptureHealth(level: .sharp, slowDown: false, trouble: nil))
        XCTAssertEqual([meter.health.label, "\(meter.health.bars)"], ["Sharp", "4"])
        XCTAssertFalse(meter.health.isPoor)
        feed(4, seconds: 1)
        XCTAssertEqual(meter.health.level, .good)
        XCTAssertEqual(meter.health.label, "Good")

        // One wild reading is smoothed away: it never asks anyone to slow down.
        XCTAssertFalse(meter.update(blur: 40, time: time + 1.0 / 60))
        time += 1.0 / 60
        XCTAssertGreaterThan(meter.health.level, .tooFast)
        XCTAssertFalse(meter.health.slowDown)
        feed(4, seconds: 1)

        // A fast sweep: the badge turns red at once, the prompt and a single buzz follow
        // only once it has gone on for half a second.
        XCTAssertEqual(feed(15, seconds: 0.3), 0)
        XCTAssertEqual(meter.health.level, .tooFast)
        XCTAssertEqual([meter.health.label, "\(meter.health.bars)"], ["Too fast", "1"])
        XCTAssertTrue(meter.health.isPoor)
        XCTAssertFalse(meter.health.slowDown, "not yet: it has only just started")
        XCTAssertEqual(feed(15, seconds: 0.6), 1)
        XCTAssertTrue(meter.health.slowDown)
        XCTAssertEqual(feed(15, seconds: 2), 0, "no buzzing over and over")
        XCTAssertEqual(feed(15, seconds: 1), 1, "but a reminder if it carries on")

        // Easing off only a little is not enough to change the badge, so it cannot flicker
        // at the boundary; easing off properly is.
        feed(9, seconds: 1)
        XCTAssertEqual(meter.health.level, .tooFast)
        feed(8, seconds: 1)
        XCTAssertEqual(meter.health.level, .fast)
        XCTAssertEqual(meter.health.label, "A bit fast")
        XCTAssertFalse(meter.health.slowDown)
        feed(1, seconds: 1.5)
        XCTAssertEqual(meter.health.level, .sharp)
        XCTAssertEqual(meter.blur, 1, accuracy: 0.1)

        // Tracking trouble shows on the badge instead of the speed reading...
        feed(1, seconds: 0.7, trouble: "Lost position")
        XCTAssertEqual([meter.health.label, "\(meter.health.bars)"], ["Lost position", "1"])
        XCTAssertTrue(meter.health.isPoor)
        XCTAssertFalse(meter.health.slowDown, "going slower would not help with this")
        // ...and when ARKit itself says the phone is moving too fast, that counts as too fast.
        feed(1, seconds: 0.7, trouble: "Too fast", tooFast: true)
        XCTAssertTrue(meter.health.slowDown)
        feed(1, seconds: 0.1)
        XCTAssertEqual(meter.health, CaptureHealth(level: .sharp, slowDown: false, trouble: nil))

        // Nonsense readings are ignored rather than shown.
        XCTAssertFalse(meter.update(blur: .nan, time: time + 1))
        XCTAssertFalse(meter.update(blur: -3, time: time + 2))
        XCTAssertEqual(meter.health.level, .sharp)
    }

    func testLightingWarningFollowsTheLightWithoutFlashing() {
        var meter = LightMeter()
        var time = 0.0
        /// Feeds the same readings three times a second; returns how many times the phone buzzed.
        @discardableResult
        func feed(ambient: Float?, brightness: Float? = 0.45, seconds: Double) -> Int {
            var buzzes = 0
            for _ in 0..<Int((seconds * 3).rounded()) {
                time += 1.0 / 3
                if meter.update(ambient: ambient, brightness: brightness, time: time) { buzzes += 1 }
            }
            return buzzes
        }

        feed(ambient: 1000, seconds: 2)
        XCTAssertEqual(meter.level, .good)
        XCTAssertNil(CaptureHealth(lighting: meter.level).lightingLabel)
        XCTAssertNil(CaptureHealth(lighting: meter.level).lightingAdvice)

        // Sweeping past a dark corner for a moment is not worth a warning.
        feed(ambient: 150, seconds: 0.4)
        XCTAssertEqual(meter.level, .good)
        feed(ambient: 1000, seconds: 0.4)
        feed(ambient: 150, seconds: 0.4)
        XCTAssertEqual(meter.level, .good, "two short dips do not add up to one long one")

        // A dim room is.
        XCTAssertEqual(feed(ambient: 200, seconds: 2), 0, "low light is shown, not buzzed")
        XCTAssertEqual(meter.level, .low)
        XCTAssertEqual(CaptureHealth(lighting: .low).lightingLabel, "Low light")
        XCTAssertTrue(CaptureHealth(lighting: .low).lightingAdvice?.contains("more lights") ?? false)
        // Just over the limit is not enough to clear it, so it cannot flicker there.
        feed(ambient: 320, seconds: 2)
        XCTAssertEqual(meter.level, .low)
        feed(ambient: 400, seconds: 2)
        XCTAssertEqual(meter.level, .good)

        // Really dark: one buzz, a stronger warning, and no buzzing again straight away.
        XCTAssertEqual(feed(ambient: 60, seconds: 2), 1)
        XCTAssertEqual(meter.level, .dark)
        XCTAssertEqual(CaptureHealth(lighting: .dark).lightingLabel, "Too dark")
        feed(ambient: 110, seconds: 2)
        XCTAssertEqual(meter.level, .dark, "still within the margin")
        feed(ambient: 200, seconds: 2)
        XCTAssertEqual(meter.level, .low, "better, but not yet good")
        XCTAssertEqual(feed(ambient: 60, seconds: 2), 0, "it buzzed about this a few seconds ago")
        XCTAssertEqual(meter.level, .dark)
        feed(ambient: 1000, seconds: 12)
        XCTAssertEqual(feed(ambient: 60, seconds: 2), 1, "much later, it is worth saying again")

        // A picture that is itself dark counts as too dark, whatever the estimate says...
        feed(ambient: 1000, seconds: 2)
        XCTAssertEqual(meter.level, .good)
        feed(ambient: 1000, brightness: 0.05, seconds: 2)
        XCTAssertEqual(meter.level, .dark)
        // ...and works on its own when there is no estimate. With no readings at all, nothing changes.
        feed(ambient: nil, brightness: 0.5, seconds: 2)
        XCTAssertEqual(meter.level, .good)
        feed(ambient: nil, brightness: 0.05, seconds: 2)
        XCTAssertEqual(meter.level, .dark)
        feed(ambient: nil, brightness: nil, seconds: 3)
        XCTAssertEqual(meter.level, .dark)
        feed(ambient: .nan, brightness: 0.6, seconds: 2)
        XCTAssertEqual(meter.level, .good)
    }

    func testPictureBrightnessIsReadFromTheCameraImage() throws {
        func image(format: OSType, luma: UInt8) throws -> CVPixelBuffer {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 48, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            if CVPixelBufferIsPlanar(buffer) {
                memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(luma), CVPixelBufferGetHeightOfPlane(buffer, 0) * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return buffer
        }
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        XCTAssertEqual(try XCTUnwrap(LiDARScanController.brightness(of: image(format: full, luma: 255))), 1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(LiDARScanController.brightness(of: image(format: full, luma: 51))), 0.2, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(LiDARScanController.brightness(of: image(format: full, luma: 0))), 0, accuracy: 0.001)
        // The other common camera format keeps black at 16 and white at 235.
        XCTAssertEqual(try XCTUnwrap(LiDARScanController.brightness(of: image(format: video, luma: 16))), 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(LiDARScanController.brightness(of: image(format: video, luma: 235))), 1, accuracy: 0.001)
        // A format without a brightness plane gives no reading rather than a wrong one.
        XCTAssertNil(LiDARScanController.brightness(of: try image(format: kCVPixelFormatType_32BGRA, luma: 0)))

        // Half dark, half bright: the sample covers the whole picture.
        let split = try image(format: full, luma: 0)
        CVPixelBufferLockBaseAddress(split, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(split, 0)), stride = CVPixelBufferGetBytesPerRowOfPlane(split, 0)
        for y in 24..<48 { memset(base + y * stride, 200, 64) }
        CVPixelBufferUnlockBaseAddress(split, [])
        XCTAssertEqual(try XCTUnwrap(LiDARScanController.brightness(of: split)), 100.0 / 255, accuracy: 0.03)
    }

    func testCompressedFrameOrientationAndCameraImageCopies() throws {
        // 8×4 BGRA camera buffer: top-left quadrant red, the rest blue.
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 8, 4, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pb = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!, rowBytes = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<4 { for x in 0..<8 {
            let p = base.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
            let red = x < 4 && y < 2
            p[0] = red ? 0 : 255; p[1] = 0; p[2] = red ? 255 : 0; p[3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        var k = matrix_identity_float3x3
        k.columns.0.x = 8; k.columns.1.y = 8; k.columns.2 = SIMD3(4, 2, 1)
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        func check(_ image: CVPixelBuffer, _ note: String) throws {
            let frame = try XCTUnwrap(LiDARScanController.makeTextureFrame(
                pixelBuffer: image, intrinsics: k, cameraTransform: matrix_identity_float4x4, targetWidth: 8, context: context))
            XCTAssertEqual([frame.width, frame.height], [8, 4])
            XCTAssertNotNil(frame.jpeg)
            XCTAssertEqual(frame.intrinsics.columns.2.x, 4, accuracy: 1e-5)
            let pixels = try XCTUnwrap(frame.decoded())
            XCTAssertGreaterThan(pixels.pixels[0], 150, "\(note): row 0 is the top of the camera image: red")
            XCTAssertLessThan(pixels.pixels[2], 110, note)
            let bottomRight = (3 * 8 + 7) * 4
            XCTAssertLessThan(pixels.pixels[bottomRight], 110, "\(note): bottom-right: blue")
            XCTAssertGreaterThan(pixels.pixels[bottomRight + 2], 150, note)
        }
        try check(pb, "camera image")
        // The copy kept while waiting to be compressed is the same picture in its own memory.
        let copy = try XCTUnwrap(PixelBufferCopy.copy(pb))
        XCTAssertFalse(copy === pb)
        try check(copy, "copy")

        // The camera's own format has two planes (brightness, then colour): both are copied, with the colour notes.
        var planar: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 8, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &planar)
        let camera = try XCTUnwrap(planar)
        CVBufferSetAttachment(camera, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVPixelBufferLockBaseAddress(camera, [])
        for plane in 0..<2 {
            let rows = CVPixelBufferGetHeightOfPlane(camera, plane), stride = CVPixelBufferGetBytesPerRowOfPlane(camera, plane)
            let bytes = CVPixelBufferGetBaseAddressOfPlane(camera, plane)!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(rows * stride) { bytes[i] = UInt8((i * 7 + plane * 31) % 251) }
        }
        CVPixelBufferUnlockBaseAddress(camera, [])
        let twin = try XCTUnwrap(PixelBufferCopy.copy(camera))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(twin), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        XCTAssertEqual([CVPixelBufferGetWidth(twin), CVPixelBufferGetHeight(twin)], [16, 8])
        CVPixelBufferLockBaseAddress(camera, .readOnly)
        CVPixelBufferLockBaseAddress(twin, .readOnly)
        for plane in 0..<2 {
            let rows = CVPixelBufferGetHeightOfPlane(camera, plane), width = CVPixelBufferGetWidthOfPlane(camera, plane) * (plane == 0 ? 1 : 2)
            let from = CVPixelBufferGetBaseAddressOfPlane(camera, plane)!, to = CVPixelBufferGetBaseAddressOfPlane(twin, plane)!
            for row in 0..<rows {
                XCTAssertEqual(memcmp(from + row * CVPixelBufferGetBytesPerRowOfPlane(camera, plane),
                                      to + row * CVPixelBufferGetBytesPerRowOfPlane(twin, plane), width), 0, "plane \(plane) row \(row)")
            }
        }
        CVPixelBufferUnlockBaseAddress(twin, .readOnly)
        CVPixelBufferUnlockBaseAddress(camera, .readOnly)
        let matrix = CVBufferCopyAttachment(twin, kCVImageBufferYCbCrMatrixKey, nil) as? String
        XCTAssertEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    }

    func testAScansPhotosAreKeptOnDiskWithWhereTheyWereTaken() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Sessions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let working = base.appendingPathComponent("Working")
        let firstHome = base.appendingPathComponent("A/scan"), secondHome = base.appendingPathComponent("B/scan")
        // One finished scan's photos, filed away in that scan's own folder with its map of the place.
        let first = ScanSession.startNew(at: working)
        try Data([1]).write(to: first.folder.appendingPathComponent("photo-00000.jpg"))
        let firstCapture = UUID()
        let firstFiled = first.archive(ScanSession.Manifest(capture: firstCapture, offset: [0, 0, 0], photos: []), worldMap: Data([9, 9]), to: firstHome)
        XCTAssertEqual(firstFiled.folder, firstHome)
        XCTAssertEqual(ScanSession.kept(in: firstHome)?.manifest.capture, firstCapture)
        XCTAssertTrue(firstFiled.hasMap)
        XCTAssertEqual(try Data(contentsOf: firstFiled.mapURL), Data([9, 9]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: working.path), "filing the photos away empties the working folder")
        var session = ScanSession.startNew(at: working)

        var lens = matrix_identity_float3x3
        lens.columns.0.x = 1450; lens.columns.1.y = 1440; lens.columns.2.x = 960; lens.columns.2.y = 720
        var pose = matrix_identity_float4x4
        pose.columns.0 = SIMD4(0, 0, -1, 0); pose.columns.2 = SIMD4(1, 0, 0, 0); pose.columns.3 = SIMD4(1, 2, 3, 1)
        let photo = ScanSession.Photo(file: ScanSession.fileName(7), width: 1920, height: 1440, intrinsics: lens, cameraTransform: pose, blur: 2.5, time: 12)
        let missing = ScanSession.Photo(file: ScanSession.fileName(8), width: 1920, height: 1440, intrinsics: lens, cameraTransform: pose, blur: 0, time: 13)
        XCTAssertEqual(photo.file, "photo-00007.jpg")
        XCTAssertEqual(photo.cameraTransform, pose)
        try Data([0xFF, 0xD8]).write(to: session.url(for: photo))
        // This one was paused once, with a map, and is finished without ARKit handing over a new one.
        try Data([5]).write(to: session.folder.appendingPathComponent(ScanDraftStore.mapName))
        try Data([6]).write(to: session.folder.appendingPathComponent(ScanDraftStore.recordName))

        let capture = UUID()
        XCTAssertNil(ScanSession.kept(in: secondHome))
        session = session.archive(ScanSession.Manifest(capture: capture, offset: [0.5, -1, 0.25], photos: [photo, missing]), worldMap: nil, to: secondHome)
        let saved = try XCTUnwrap(ScanSession.kept(in: secondHome))
        XCTAssertEqual(saved.manifest.photos, [photo, missing])
        XCTAssertEqual(saved.session.folder, session.folder)
        XCTAssertEqual(try Data(contentsOf: session.mapURL), Data([5]), "the map it was paused with is kept as its map")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: secondHome.path)), ["photo-00007.jpg", "session.json", "worldmap.bin"],
                       "what only a paused scan needs is gone")
        XCTAssertGreaterThan(session.byteCount, 0)
        XCTAssertNotNil(ScanSession.kept(in: firstHome), "every finished scan keeps its own photos")

        // As the texture builder wants them: on disk, moved along with the saved model.
        let frames = saved.session.frames(saved.manifest.photos, movedBy: SIMD3(0.5, -1, 0.25))
        XCTAssertEqual(frames.count, 1, "a photo whose file is gone is left out")
        XCTAssertEqual(frames[0].file, session.url(for: photo))
        XCTAssertNil(frames[0].jpeg)
        XCTAssertEqual(frames[0].blur, 2.5)
        XCTAssertEqual(frames[0].intrinsics, lens)
        XCTAssertEqual(frames[0].cameraTransform.columns.3, SIMD4(1.5, 1, 3.25, 1))
        XCTAssertEqual(frames[0].cameraTransform.columns.0, pose.columns.0, "turned the same way")

        // Filing onto a folder that already holds an earlier set replaces it.
        let again = ScanSession.startNew(at: working)
        try Data([2]).write(to: again.folder.appendingPathComponent("photo-00001.jpg"))
        _ = again.archive(ScanSession.Manifest(capture: firstCapture, offset: [0, 0, 0], photos: []), worldMap: nil, to: firstHome)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: firstHome.path)), ["photo-00001.jpg", "session.json"])
    }
}

/// Pausing a scan and carrying it on, or finishing it, later.
@MainActor
final class PausedScanTests: XCTestCase {
    private var base: URL!
    private var working: URL { base.appendingPathComponent("Working") }
    private var store: CaptureStore!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("Paused-\(UUID().uuidString)")
        store = CaptureStore(root: base.appendingPathComponent("Captures"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    private var lens: simd_float3x3 {
        var k = matrix_identity_float3x3
        k.columns.0.x = 150; k.columns.1.y = 150; k.columns.2.x = 100; k.columns.2.y = 75
        return k
    }

    /// A photo of a red-to-bright gradient, written into the session's folder as a scan would.
    private func addPhoto(to session: ScanSession, number: Int, at position: SIMD3<Float> = .zero) throws -> ScanSession.Photo {
        var rgba = [UInt8](repeating: 255, count: 200 * 150 * 4)
        for i in 0..<200 * 150 { rgba[i * 4] = UInt8(i % 200); rgba[i * 4 + 1] = 90; rgba[i * 4 + 2] = 30 }
        let jpeg = try XCTUnwrap(MeshData.image(rgba: rgba, width: 200, height: 150)?.jpegData(compressionQuality: 0.9))
        var pose = matrix_identity_float4x4
        pose.columns.3 = SIMD4(position, 1)
        let photo = ScanSession.Photo(file: ScanSession.fileName(number), width: 200, height: 150, intrinsics: lens, cameraTransform: pose, blur: 1, time: Double(number))
        try jpeg.write(to: session.url(for: photo))
        return photo
    }

    private func draft(_ photos: [ScanSession.Photo]) -> ScanDraft {
        ScanDraft(savedAt: Date(timeIntervalSince1970: 1_800_000_000), photos: photos, nextPhotoNumber: photos.count, photoSpacing: 0.5,
                  photosTaken: photos.count, photosInPoorLight: 1, canResume: false, vertexCount: 0, triangleCount: 0, notes: ["first save"])
    }

    func testAPausedScanIsKeptOnDiskUntilItIsFinishedOrDiscarded() throws {
        XCTAssertNil(ScanDraftStore.load(in: working), "nothing paused yet")
        let session = ScanSession.startNew(at: working)
        let photo = try addPhoto(to: session, number: 0)
        var wall = wallMesh(z: -2)
        wall.colors = [SIMD3<Float>](repeating: SIMD3(0.2, 0.4, 0.6), count: wall.vertexCount)

        // Saved without ARKit's map: it can be finished, but not carried on.
        try ScanDraftStore.save(draft([photo]), mesh: wall, worldMap: nil, in: working)
        var loaded = try XCTUnwrap(ScanDraftStore.load(in: working))
        XCTAssertFalse(loaded.canResume)
        XCTAssertEqual([loaded.vertexCount, loaded.triangleCount], [wall.vertexCount, wall.triangleCount])
        XCTAssertEqual(loaded.photos, [photo])
        XCTAssertEqual([loaded.nextPhotoNumber, loaded.photosTaken, loaded.photosInPoorLight], [1, 1, 1])
        XCTAssertEqual(loaded.photoSpacing, 0.5)
        XCTAssertNil(ScanDraftStore.worldMap(in: working))
        let mesh = try XCTUnwrap(ScanDraftStore.mesh(in: working))
        XCTAssertEqual(mesh.indices, wall.indices)
        XCTAssertEqual(mesh.positions, wall.positions, "kept in the coordinates it was scanned in")
        XCTAssertEqual(mesh.colors.first?.z ?? 0, 0.6, accuracy: 0.01, "with its colours")

        // Saved again with the map: now it can be carried on. A later save without one keeps the map.
        try ScanDraftStore.save(draft([photo]), mesh: wall, worldMap: Data([7, 7, 7]), in: working)
        XCTAssertTrue(try XCTUnwrap(ScanDraftStore.load(in: working)).canResume)
        try ScanDraftStore.save(draft([photo]), mesh: wall, worldMap: nil, in: working)
        loaded = try XCTUnwrap(ScanDraftStore.load(in: working))
        XCTAssertTrue(loaded.canResume)
        XCTAssertEqual(ScanDraftStore.worldMap(in: working), Data([7, 7, 7]))
        ScanDraftStore.note("found its place", in: working)
        XCTAssertEqual(ScanDraftStore.load(in: working)?.notes, ["first save", "found its place"])

        // Coming back to carry on leaves everything where it is, photos included.
        let again = ScanSession.resume(at: working)
        XCTAssertEqual(again.folder, working)
        XCTAssertNotNil(ScanDraftStore.load(in: working))
        XCTAssertEqual(again.frames(loaded.photos).count, 1)

        // Without its mesh there is nothing to carry on: it does not count as a paused scan.
        try FileManager.default.removeItem(at: working.appendingPathComponent(ScanDraftStore.meshName))
        XCTAssertNil(ScanDraftStore.load(in: working))

        // Only starting a new scan, or discarding, clears it.
        try ScanDraftStore.save(draft([photo]), mesh: wall, worldMap: nil, in: working)
        _ = ScanSession.startNew(at: working)
        XCTAssertNil(ScanDraftStore.load(in: working))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: working.path), [])
        try ScanDraftStore.save(draft([]), mesh: wall, worldMap: nil, in: working)
        ScanDraftStore.discard(in: working)
        XCTAssertFalse(FileManager.default.fileExists(atPath: working.path))
    }

    func testWhatWasScannedBeforeAndAfterAPauseIsJoinedWithoutDoubling() throws {
        // Before the pause: a wall from x = −1 to 1. After it: the right half again (ARKit
        // meshes what it sees again, a couple of centimetres off), and a new piece further right.
        var before = wallMesh(z: -2, grid: 20)
        before.colors = [SIMD3<Float>](repeating: SIMD3(0.9, 0.1, 0.1), count: before.vertexCount)
        var after = wallMesh(z: -1.98, halfWidth: 1, grid: 20, centre: SIMD2(1, 0))

        let left = ScanMerge.uncovered(before, by: after)
        XCTAssertLessThan(left.triangleCount, before.triangleCount)
        XCTAssertGreaterThan(left.triangleCount, before.triangleCount / 3)
        XCTAssertEqual(left.colors.count, left.vertexCount)
        XCTAssertEqual(left.normals.count, left.vertexCount)
        XCTAssertLessThan(left.vertexCount, before.vertexCount, "points nothing uses any more are dropped")
        XCTAssertLessThan(left.bounds?.max.x ?? 9, 0.11, "the part scanned again is replaced by the new mesh")
        XCTAssertEqual(left.bounds?.min.x ?? 9, -1, accuracy: 1e-5, "the rest is untouched")
        XCTAssertEqual(ScanMerge.uncovered(before, by: MeshData()), before)
        // Far apart: nothing overlaps, nothing is dropped.
        XCTAssertEqual(ScanMerge.uncovered(before, by: wallMesh(z: 5)), before)

        // Joined: one wall from −1 to 2 with no doubled surface, coloured throughout.
        let whole = ScanMerge.whole(earlier: before, newer: after, keyframes: [])
        XCTAssertEqual(whole.triangleCount, left.triangleCount + after.triangleCount)
        XCTAssertEqual(whole.colors.count, whole.vertexCount)
        XCTAssertEqual(whole.bounds?.min.x ?? 9, -1, accuracy: 1e-5)
        XCTAssertEqual(whole.bounds?.max.x ?? 9, 2, accuracy: 1e-5)
        XCTAssertLessThan(whole.surfaceArea, 3 * 1.5 * 1.15, "about the area of one 3 m wall, not one and a half")
        // The newer mesh had no pictures of its own: where it lies over the old wall it takes the old colour.
        var handedOn = 0, plain = 0
        for i in left.vertexCount..<whole.vertexCount {
            if whole.positions[i].x < 0.9 {
                XCTAssertEqual(whole.colors[i].x, 0.9, accuracy: 0.01)
                handedOn += 1
            } else if whole.positions[i].x > 1.2 {
                XCTAssertEqual(whole.colors[i], MeshData.defaultColor)
                plain += 1
            }
        }
        XCTAssertGreaterThan(handedOn, 50)
        XCTAssertGreaterThan(plain, 50)

        // If ARKit hands back the whole earlier mesh after finding its place, the newer
        // mesh simply replaces all of it: nothing is doubled either way.
        after = wallMesh(z: -1.99, grid: 20)
        let replaced = ScanMerge.whole(earlier: before, newer: after, keyframes: [])
        XCTAssertEqual(replaced.triangleCount, after.triangleCount)
        XCTAssertEqual(replaced.colors.first?.x ?? 0, 0.9, accuracy: 0.01)

        // Nothing before, or nothing after: the other part alone.
        XCTAssertEqual(ScanMerge.whole(earlier: nil, newer: after, keyframes: []).triangleCount, after.triangleCount)
        XCTAssertEqual(ScanMerge.whole(earlier: before, newer: MeshData(), keyframes: []), before)

        // A scan made ready to store keeps the join, sits on the ground, and is marked as carried on.
        let prepared = LiDARScanController.prepare(ScanSnapshot(mesh: wallMesh(z: -1.98, halfWidth: 1, grid: 20, centre: SIMD2(1, 0)),
                                                                keyframes: [], frames: [], earlier: before))
        XCTAssertTrue(prepared.resumed)
        XCTAssertEqual(prepared.mesh.triangleCount, whole.triangleCount)
        XCTAssertEqual(prepared.mesh.bounds?.size.x ?? 0, 3, accuracy: 1e-4)
        XCTAssertEqual(prepared.mesh.bounds?.min.y ?? 9, 0, accuracy: 1e-5)
        XCTAssertNil(LiDARScanController.finerColour(prepared), "the earlier part's small pictures are gone, so it is not recoloured")
        XCTAssertFalse(LiDARScanController.prepare(ScanSnapshot(mesh: before, keyframes: [], frames: [])).resumed)
    }

    func testAPausedScanCanBeFinishedWithoutTheCamera() async throws {
        // A wall and the one photo of it, saved as a paused scan in the coordinates it was scanned in.
        let session = ScanSession.startNew(at: working)
        let photo = try addPhoto(to: session, number: 0)
        var wall = wallMesh(z: -2)
        wall.colors = [SIMD3<Float>](repeating: SIMD3(0.5, 0.5, 0.5), count: wall.vertexCount)
        try ScanDraftStore.save(draft([photo]), mesh: wall, worldMap: Data([1]), in: working)

        var stages: [String] = []
        let capture = try await ScanFinisher.finishPaused(in: working, store: store) { title, _ in
            if stages.last != title { stages.append(title) }
        }
        XCTAssertEqual(stages.first, "Opening the saved scan…")
        XCTAssertTrue(stages.contains("Building the photo texture…"))

        // A stored, textured capture...
        XCTAssertEqual(store.captures.map(\.id), [capture.id])
        XCTAssertEqual(capture.kind, .lidar)
        XCTAssertEqual(capture.triangleCount, wall.triangleCount)
        XCTAssertTrue(store.layout.hasTexture(capture), "textured from the photo taken before the pause")
        let info = try XCTUnwrap(store.layout.scanInfo(for: capture))
        XCTAssertEqual([info.photos, info.photosUsed], [1, 1])
        XCTAssertEqual(info.lowLightShare, 1)
        XCTAssertEqual(info.pauseNotes, ["first save", "finished as it was, without the camera"], "what happened around the pause stays on record")
        // ...the paused scan gone, and its photos filed with the capture so the texture can be rebuilt.
        XCTAssertNil(ScanDraftStore.load(in: working))
        XCTAssertFalse(FileManager.default.fileExists(atPath: working.path))
        let kept = try XCTUnwrap(store.layout.keptScan(for: capture))
        XCTAssertEqual(kept.session.folder, store.layout.scanFolder(for: capture.id), "kept inside the scan's own folder")
        XCTAssertEqual(kept.manifest.photos, [photo])
        XCTAssertEqual(kept.manifest.offset, [0, 0.75, 2], "the model was moved to sit centred on the ground")
        XCTAssertEqual(kept.session.frames(kept.manifest.photos).count, 1)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: kept.session.folder.path)), ["photo-00000.jpg", "session.json", "worldmap.bin"],
                       "the photos, their record and the map of the place are kept")
        XCTAssertTrue(store.layout.canContinue(capture), "so the scan can be added to later")

        // With no paused scan there is nothing to finish, and nothing is disturbed.
        do {
            _ = try await ScanFinisher.finishPaused(in: working, store: store) { _, _ in }
            XCTFail("there was nothing to finish")
        } catch {
            XCTAssertEqual(store.captures.count, 1)
            XCTAssertNotNil(store.layout.keptScan(for: capture))
        }

        // Deleting the scan takes its photos and map with it.
        store.delete(capture.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.session.folder.path))
    }

    func testFinishingACarriedOnScanUsesPhotosFromBothSidesOfThePause() async throws {
        // Before the pause: the left half of a wall and a photo of it. After: the right half and its photo.
        let session = ScanSession.startNew(at: working)
        let first = try addPhoto(to: session, number: 0, at: SIMD3(-0.5, 0, 0))
        var left = wallMesh(z: -2, halfWidth: 0.5, grid: 10, centre: SIMD2(-0.5, 0))
        left.colors = [SIMD3<Float>](repeating: SIMD3(0.5, 0.5, 0.5), count: left.vertexCount)
        try ScanDraftStore.save(draft([first]), mesh: left, worldMap: Data([1]), in: working)

        let resumed = ScanSession.resume(at: working)
        let second = try addPhoto(to: resumed, number: 1, at: SIMD3(0.5, 0, 0))
        let right = wallMesh(z: -2, halfWidth: 0.5, grid: 10, centre: SIMD2(0.5, 0))
        let snapshot = ScanSnapshot(mesh: right, keyframes: [], frames: resumed.frames([first, second]), photos: [first, second],
                                    earlier: try XCTUnwrap(ScanDraftStore.mesh(in: working)))
        let capture = try await ScanFinisher.finish(snapshot, session: resumed, store: store) { _, _ in }

        XCTAssertEqual(capture.triangleCount, left.triangleCount + right.triangleCount)
        XCTAssertEqual(capture.size[0], 2, accuracy: 1e-3, "one wall, two metres wide")
        let info = try XCTUnwrap(store.layout.scanInfo(for: capture))
        XCTAssertTrue(info.isTextured)
        XCTAssertEqual(info.photosUsed, 2, "each half is textured from its own side's photo")
        XCTAssertEqual(info.coverage ?? 0, 1, accuracy: 0.01)
        XCTAssertNil(ScanDraftStore.load(in: working))
        XCTAssertEqual(store.layout.keptScan(for: capture)?.manifest.photos, [first, second])
    }

    func testAFinishedScanCanBeReopenedAndAddedTo() async throws {
        // A finished scan of the left half of a wall: one photo, and the map of the place as it was at the end.
        let session = ScanSession.startNew(at: working)
        let first = try addPhoto(to: session, number: 4, at: SIMD3(-0.5, 0, 0))
        let left = wallMesh(z: -2, halfWidth: 0.5, grid: 10, centre: SIMD2(-0.5, 0))
        var snapshot = ScanSnapshot(mesh: left, keyframes: [], frames: session.frames([first]), photos: [first])
        snapshot.worldMap = Data([4, 2])
        let original = try await ScanFinisher.finish(snapshot, session: session, store: store) { _, _ in }
        store.rename(original.id, to: "Hallway")
        XCTAssertTrue(store.layout.canContinue(original))
        XCTAssertEqual(try Data(contentsOf: store.layout.scanFolder(for: original.id).appendingPathComponent(ScanSession.mapName)), Data([4, 2]))
        let offset = try XCTUnwrap(store.layout.keptScan(for: original)?.manifest.offset)
        XCTAssertEqual(offset, [0.5, 0.75, 2])
        // Something measured on it, in the stored model's coordinates.
        var notes = CaptureAnnotations()
        notes.measurements = [SavedMeasurement(a: SIMD3(-0.4, 0.2, 0), b: SIMD3(0.4, 0.2, 0))]
        store.saveAnnotations(notes, for: original.id)
        let storedBefore = try MeshIO.readPLY(Data(contentsOf: store.modelURL(for: original)))

        // Reopened: the working folder becomes a paused scan made from it, back where it was scanned.
        try ScanContinuation.begin(try XCTUnwrap(store.capture(original.id)), layout: store.layout, working: working)
        let draft = try XCTUnwrap(ScanDraftStore.load(in: working))
        XCTAssertEqual(draft.extends, original.id)
        XCTAssertEqual(draft.fixedOffset, offset)
        XCTAssertTrue(draft.canResume)
        XCTAssertEqual(draft.photos, [first])
        XCTAssertEqual(draft.nextPhotoNumber, 5, "new photos are numbered after the old ones")
        XCTAssertEqual(ScanDraftStore.worldMap(in: working), Data([4, 2]))
        let reopened = try XCTUnwrap(ScanDraftStore.mesh(in: working))
        XCTAssertEqual(reopened.indices, left.indices)
        for (a, b) in zip(reopened.positions, left.positions) { XCTAssertEqual(simd_distance(a, b), 0, accuracy: 1e-5, "back in the coordinates it was scanned in") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: working.appendingPathComponent(first.file).path))
        // The finished scan itself is untouched, so giving up on the addition loses nothing.
        ScanDraftStore.discard(in: working)
        XCTAssertEqual(store.captures.count, 1)
        XCTAssertTrue(store.layout.hasTexture(try XCTUnwrap(store.capture(original.id))))
        XCTAssertTrue(store.layout.canContinue(try XCTUnwrap(store.capture(original.id))))
        XCTAssertEqual(store.layout.keptScan(for: original)?.session.frames([first]).count, 1)

        // Reopened again, and this time the right half is scanned and the scan finished.
        try ScanContinuation.begin(try XCTUnwrap(store.capture(original.id)), layout: store.layout, working: working)
        let resumed = ScanSession.resume(at: working)
        let second = try addPhoto(to: resumed, number: 5, at: SIMD3(0.5, 0, 0))
        let again = try XCTUnwrap(ScanDraftStore.load(in: working))
        var more = ScanSnapshot(mesh: wallMesh(z: -2, halfWidth: 0.5, grid: 10, centre: SIMD2(0.5, 0)), keyframes: [],
                                frames: resumed.frames([first, second]), photos: [first, second], earlier: try XCTUnwrap(ScanDraftStore.mesh(in: working)))
        more.extending = again.extends
        more.fixedOffset = again.fixedOffset.map { SIMD3($0[0], $0[1], $0[2]) }
        more.worldMap = Data([4, 3])
        let grown = try await ScanFinisher.finish(more, session: resumed, store: store) { _, _ in }

        // The same scan, larger: not a second one.
        XCTAssertEqual(store.captures.count, 1)
        XCTAssertEqual(grown.id, original.id)
        XCTAssertEqual(grown.name, "Hallway")
        XCTAssertEqual(grown.triangleCount, left.triangleCount * 2)
        XCTAssertEqual(grown.size[0], 2, accuracy: 1e-3)
        let info = try XCTUnwrap(store.layout.scanInfo(for: grown))
        XCTAssertTrue(info.isTextured)
        XCTAssertEqual(info.photosUsed, 2, "textured again from the earlier photo and the new one")
        XCTAssertEqual(info.coverage ?? 0, 1, accuracy: 0.01)
        XCTAssertTrue(store.layout.hasTexture(grown))
        // What was there before has not moved, so the measurement still sits where it was put.
        let storedAfter = try MeshIO.readPLY(Data(contentsOf: store.modelURL(for: grown)))
        for i in 0..<storedBefore.vertexCount { XCTAssertEqual(simd_distance(storedAfter.positions[i], storedBefore.positions[i]), 0, accuracy: 1e-5) }
        XCTAssertEqual(store.annotations(for: grown), notes)
        // Its kept photos and map are now those of the whole scan, ready for another addition.
        let kept = try XCTUnwrap(store.layout.keptScan(for: grown))
        XCTAssertEqual(kept.manifest.photos, [first, second])
        XCTAssertEqual(kept.manifest.offset, offset)
        XCTAssertEqual(try Data(contentsOf: kept.session.mapURL), Data([4, 3]))
        XCTAssertTrue(store.layout.canContinue(grown))
        XCTAssertNil(ScanDraftStore.load(in: working))

        // From the captures list, without the camera. Reopened but nothing added: "finish" leaves
        // the scan exactly as it is, texture and all.
        try ScanContinuation.begin(grown, layout: store.layout, working: working)
        let textureBefore = try Data(contentsOf: store.layout.texturePageURL(for: grown.id, page: 0))
        var stages: [String] = []
        let untouched = try await ScanFinisher.finishPaused(in: working, store: store) { title, _ in stages.append(title) }
        XCTAssertEqual(untouched.id, original.id)
        XCTAssertEqual(store.captures.count, 1)
        XCTAssertFalse(stages.contains("Building the photo texture…"), "nothing is rebuilt")
        XCTAssertEqual(try Data(contentsOf: store.layout.texturePageURL(for: grown.id, page: 0)), textureBefore)
        XCTAssertTrue(store.layout.canContinue(untouched))
        XCTAssertNil(ScanDraftStore.load(in: working))

        // Reopened, something added, saved for later, then finished from the list: the same scan grows.
        try ScanContinuation.begin(untouched, layout: store.layout, working: working)
        let later = ScanSession.resume(at: working)
        let third = try addPhoto(to: later, number: 6, at: SIMD3(1.5, 0, 0))
        var paused = try XCTUnwrap(ScanDraftStore.load(in: working))
        paused.photos.append(third)
        var wider = try XCTUnwrap(ScanDraftStore.mesh(in: working))
        var extra = wallMesh(z: -2, halfWidth: 0.5, grid: 10, centre: SIMD2(1.5, 0))
        extra.colors = [SIMD3<Float>](repeating: SIMD3(0.5, 0.5, 0.5), count: extra.vertexCount)
        wider.append(extra)
        try ScanDraftStore.save(paused, mesh: wider, worldMap: nil, in: working)
        let fromList = try await ScanFinisher.finishPaused(in: working, store: store) { _, _ in }
        XCTAssertEqual(fromList.id, original.id)
        XCTAssertEqual(store.captures.count, 1, "still one scan, not two")
        XCTAssertEqual(fromList.name, "Hallway")
        XCTAssertEqual(fromList.triangleCount, left.triangleCount * 3)
        XCTAssertEqual(store.layout.scanInfo(for: fromList)?.photosUsed, 3)
        XCTAssertEqual(store.layout.keptScan(for: fromList)?.manifest.photos, [first, second, third])
        XCTAssertEqual(store.layout.keptScan(for: fromList)?.manifest.offset, offset)
        XCTAssertEqual(store.annotations(for: fromList), notes)

        // A scan whose map was not kept (as with scans from earlier versions), or whose kept
        // photos were removed to free space, cannot be added to, and says so rather than failing oddly.
        try FileManager.default.removeItem(at: kept.session.mapURL)
        XCTAssertFalse(store.layout.canContinue(fromList))
        XCTAssertNotNil(store.layout.keptScan(for: fromList), "its texture can still be rebuilt")
        XCTAssertThrowsError(try ScanContinuation.begin(fromList, layout: store.layout, working: working))
        XCTAssertNil(ScanDraftStore.load(in: working), "and nothing was set up")
        try FileManager.default.removeItem(at: store.layout.scanFolder(for: fromList.id))
        XCTAssertFalse(store.layout.canContinue(fromList))
        XCTAssertTrue(store.layout.hasTexture(fromList), "the scan and its texture stay")
    }
}

@MainActor
final class ScanTextureStoreTests: XCTestCase {
    private var root: URL!
    private var store: CaptureStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TextureTests-\(UUID().uuidString)")
        store = CaptureStore(root: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var lens: simd_float3x3 {
        var k = matrix_identity_float3x3
        k.columns.0.x = 150; k.columns.1.y = 150; k.columns.2.x = 100; k.columns.2.y = 75
        return k
    }

    /// A wall two metres in front of one camera, as a scan leaves it.
    private func snapshot(photos: Bool, mesh: MeshData = wallMesh(z: -2)) -> ScanSnapshot {
        var rgba = [UInt8](repeating: 255, count: 200 * 150 * 4)
        for i in 0..<200 * 150 { rgba[i * 4] = UInt8(i % 200); rgba[i * 4 + 1] = 90; rgba[i * 4 + 2] = 30 }
        let colour = VertexColorizer.Keyframe(width: 200, height: 150, rgba: rgba, intrinsics: lens, cameraTransform: matrix_identity_float4x4)
        let picture = TextureFrame(width: 200, height: 150, intrinsics: lens, cameraTransform: matrix_identity_float4x4, jpeg: nil,
                                   pixels: RGBAImage(width: 200, height: 150, pixels: rgba))
        return ScanSnapshot(mesh: mesh, keyframes: [colour], frames: photos ? [picture] : [])
    }

    private func get(_ path: String, code: String? = "abc234") -> HTTPResponse {
        WebRouter(accessCode: "abc234", page: Data())
            .respond(to: HTTPRequest(method: "GET", path: path, query: code.map { ["k": $0] } ?? [:]),
                     library: WebLibrary(captures: store.captures, layout: store.layout))
    }

    func testAScanIsTexturedWhenItCanBeAndFallsBackWhenItCannot() throws {
        var wall = wallMesh(z: -2)
        wall.normals = []
        let textured = LiDARScanController.finalize(snapshot(photos: true, mesh: wall))
        let texture = try XCTUnwrap(textured.texture)
        XCTAssertEqual(textured.mesh.triangleCount, wall.triangleCount, "a textured scan keeps the mesh as scanned")
        XCTAssertTrue(texture.skin.fits(vertexCount: textured.mesh.vertexCount, triangleCount: wall.triangleCount))
        XCTAssertEqual(textured.mesh.colors.count, textured.mesh.vertexCount, "per-point colour is still there as a fallback")
        XCTAssertEqual(texture.pages.count, 1)
        XCTAssertEqual(Array(texture.pages[0].prefix(2)), [0xFF, 0xD8])
        XCTAssertEqual(textured.mesh.bounds?.min.y ?? 1, 0, accuracy: 1e-5, "moved onto the ground like any scan")

        // The cameras are moved along with the mesh, so they still line up with it.
        let prepared = LiDARScanController.prepare(snapshot(photos: true, mesh: wall))
        XCTAssertEqual(prepared.offset, SIMD3(0, 0.75, 2))
        XCTAssertEqual(prepared.frames[0].cameraTransform.columns.3, SIMD4(0, 0.75, 2, 1))
        XCTAssertEqual(prepared.keyframes[0].cameraTransform.columns.3, SIMD4(0, 0.75, 2, 1))
        XCTAssertEqual(prepared.mesh.bounds?.center.z ?? 1, 0, accuracy: 1e-5)

        // No photos, or photos that see nothing: finer per-point colour instead, still a scan.
        let plain = LiDARScanController.finalize(snapshot(photos: false, mesh: wall))
        XCTAssertNil(plain.texture)
        XCTAssertGreaterThan(plain.mesh.triangleCount, wall.triangleCount)
        XCTAssertEqual(plain.mesh.colors.count, plain.mesh.vertexCount)
        var away = snapshot(photos: true, mesh: wall)
        away.frames[0].cameraTransform.columns.3.z = -10
        XCTAssertNil(LiDARScanController.finalize(away).texture)
        XCTAssertNil(LiDARScanController.finalize(ScanSnapshot(mesh: wall, keyframes: [], frames: [])).texture)
    }

    func testTextureIsStoredBesideTheScanAndUsedEverywhere() throws {
        let scan = LiDARScanController.finalize(snapshot(photos: true))
        let texture = try XCTUnwrap(scan.texture)
        let capture = try store.add(mesh: scan.mesh, name: "Wall", kind: .lidar, texture: texture)
        let folder = store.folder(for: capture.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       ["model.ply", "thumb.png", "texture-0.jpg", "texture-skin.bin"])
        XCTAssertTrue(store.layout.hasTexture(capture))
        XCTAssertEqual(store.layout.texturePages(capture), 1)

        // Saved and reloaded unchanged, beside a model file that keeps its points in order.
        let reloaded = try XCTUnwrap(MeshTexture.load(beside: store.modelURL(for: capture), vertexCount: capture.vertexCount, triangleCount: capture.triangleCount))
        XCTAssertEqual(reloaded.skin, texture.skin)
        XCTAssertEqual(reloaded.pages, texture.pages)
        let mesh = try MeshIO.readPLY(Data(contentsOf: store.modelURL(for: capture)))
        XCTAssertEqual(mesh.indices, scan.mesh.indices)

        // The app draws it with the picture, and still exposes the plain mesh.
        let loaded = try ModelLoader.load(url: store.modelURL(for: capture))
        let geometry = try XCTUnwrap(SceneStage.contentNode(in: loaded.scene)?.geometry)
        XCTAssertEqual(geometry.sources(for: .texcoord).count, 1)
        XCTAssertEqual(geometry.sources(for: .vertex).first?.vectorCount, texture.skin.vertexCount)
        XCTAssertEqual(geometry.elements.count, 1)
        XCTAssertEqual(geometry.elements.first?.primitiveCount, capture.triangleCount)
        XCTAssertTrue(geometry.firstMaterial?.diffuse.contents is UIImage)
        XCTAssertEqual(loaded.mesh?.triangleCount, capture.triangleCount)
        XCTAssertEqual(loaded.mesh?.vertexCount, capture.vertexCount)

        // GLB carries the picture and its coordinates; USDZ is written from the textured model.
        let glb = try Data(contentsOf: ModelExporter.export(name: "Wall", source: store.modelURL(for: capture), format: .glb))
        let jsonLength = Int(glb.subdata(in: 12..<16).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: glb.subdata(in: 20..<20 + jsonLength)) as? [String: Any])
        let primitives = try XCTUnwrap(((json["meshes"] as? [[String: Any]])?.first?["primitives"]) as? [[String: Any]])
        XCTAssertEqual(primitives.count, 1)
        let attributes = try XCTUnwrap(primitives[0]["attributes"] as? [String: Int])
        XCTAssertNotNil(attributes["TEXCOORD_0"])
        XCTAssertNil(attributes["COLOR_0"])
        XCTAssertEqual(((json["images"] as? [[String: Any]])?.first?["mimeType"]) as? String, "image/jpeg")
        let accessors = try XCTUnwrap(json["accessors"] as? [[String: Any]])
        XCTAssertEqual(accessors[try XCTUnwrap(attributes["TEXCOORD_0"])]["count"] as? Int, texture.skin.vertexCount)
        XCTAssertEqual(accessors[try XCTUnwrap(primitives[0]["indices"] as? Int)]["count"] as? Int, capture.triangleCount * 3)
        let material = try XCTUnwrap((json["materials"] as? [[String: Any]])?.first?["pbrMetallicRoughness"] as? [String: Any])
        XCTAssertNotNil(material["baseColorTexture"])
        let usdz = try ModelExporter.export(name: "Wall", source: store.modelURL(for: capture), format: .usdz)
        XCTAssertGreaterThan(try Data(contentsOf: usdz).count, 1000)
        let back = try SCNScene(url: usdz, options: nil)
        var texturedMaterials = 0
        back.rootNode.enumerateHierarchy { node, _ in
            if node.geometry?.firstMaterial?.diffuse.contents != nil, !(node.geometry?.sources(for: .texcoord).isEmpty ?? true) { texturedMaterials += 1 }
        }
        XCTAssertGreaterThan(texturedMaterials, 0)

        // The web viewer can fetch the layout and each page, with the code only.
        let id = capture.id.uuidString
        XCTAssertEqual(get("/texture/\(id)/0").contentType, "image/jpeg")
        XCTAssertEqual(get("/texture/\(id)/0").body, texture.pages[0])
        XCTAssertEqual(get("/skin/\(id)").body, MeshTexture.skinData(texture.skin))
        for path in ["/texture/\(id)/0", "/skin/\(id)"] {
            XCTAssertEqual(get(path, code: nil).status, 401)
        }
        for path in ["/texture/\(id)/1", "/texture/\(id)/-1", "/texture/\(id)/00", "/texture/\(id)/0x0", "/texture/\(id)", "/texture/\(id)/..%2Fmodel.ply",
                     "/texture/\(UUID().uuidString)/0", "/skin/\(UUID().uuidString)", "/skin/..%2Findex.json"] {
            XCTAssertEqual(get(path).status, 404, path)
        }
        let listing = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/api/captures").body) as? [[String: Any]])
        XCTAssertEqual(listing.first?["texturePages"] as? Int, 1)

        // Deleting the scan takes its texture with it.
        store.delete(capture.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testALargeScanIsSavedFirstThenTexturedOverSeveralPagesInItsFolder() throws {
        // The way the app does it: the scan is stored with per-point colour, and the texture
        // is then built straight into its folder.
        func painted(_ x: Float, _ y: Float) -> SIMD3<Float> { SIMD3(127.5 + 110 * x, 127.5 + 150 * y, 60) }
        var frames: [TextureFrame] = []
        for corner in [SIMD2<Float>(-0.5, 0.375), SIMD2(0.5, 0.375), SIMD2(-0.5, -0.375), SIMD2(0.5, -0.375)] {
            var rgba = [UInt8](repeating: 255, count: 200 * 150 * 4)
            for y in 0..<150 { for x in 0..<200 {
                let colour = painted(corner.x + (Float(x) + 0.5 - 100) / 150, corner.y - (Float(y) + 0.5 - 75) / 150)
                rgba[(y * 200 + x) * 4] = UInt8(min(255, max(0, colour.x))); rgba[(y * 200 + x) * 4 + 1] = UInt8(min(255, max(0, colour.y)))
                rgba[(y * 200 + x) * 4 + 2] = 60
            } }
            var pose = matrix_identity_float4x4
            pose.columns.3 = SIMD4(corner.x, corner.y, 0, 1)
            frames.append(TextureFrame(width: 200, height: 150, intrinsics: lens, cameraTransform: pose, jpeg: nil,
                                       pixels: RGBAImage(width: 200, height: 150, pixels: rgba), blur: 0.5))
        }
        let scan = LiDARScanController.prepare(ScanSnapshot(mesh: wallMesh(z: -1, grid: 16), keyframes: [], frames: frames))
        let capture = try store.add(mesh: scan.mesh, name: "Big wall", kind: .lidar)
        XCTAssertFalse(store.layout.hasTexture(capture))
        XCTAssertNil(store.layout.scanInfo(for: capture))
        let thumbBefore = try Data(contentsOf: store.thumbnailURL(for: capture))

        var small = TextureBaker.Settings()
        small.pageSide = 256
        var steps: [Double] = []
        let info = ScanTexturer.build(mesh: scan.mesh, frames: scan.frames, into: store.folder(for: capture.id), settings: small) { steps.append($0) }
        store.textureChanged(for: capture.id, info: info)

        XCTAssertTrue(info.isTextured)
        XCTAssertGreaterThan(info.pages, 1)
        XCTAssertEqual(info.photos, 4)
        XCTAssertEqual(info.photosUsed, 4)
        XCTAssertEqual(info.coverage ?? 0, 1, accuracy: 1e-4)
        XCTAssertEqual(info.millimetresPerTexel ?? 0, 1000 / 150, accuracy: 0.4)
        XCTAssertEqual(info.typicalBlur, 0.5)
        XCTAssertNil(info.note)
        XCTAssertGreaterThan(info.seconds, 0)
        XCTAssertEqual(steps, steps.sorted(), "progress only moves forward")
        XCTAssertEqual(steps.last ?? 0, 1, accuracy: 1e-9)
        XCTAssertEqual(store.layout.scanInfo(for: capture), info)
        XCTAssertEqual(store.layout.texturePages(capture), info.pages)
        XCTAssertTrue(info.detail?.contains("\(info.pages) pages") ?? false)
        XCTAssertTrue(info.detail?.contains("4 photos") ?? false)
        XCTAssertTrue(info.detail?.contains("sharp photos") ?? false)
        var soft = info
        soft.typicalBlur = 7.6
        XCTAssertTrue(soft.detail?.contains("photos smeared ~8 px") ?? false, "a soft result says so, whatever the texture could hold")
        XCTAssertFalse(soft.detail?.contains("low light") ?? true)
        soft.lowLightShare = 0.7
        XCTAssertTrue(soft.detail?.contains("low light") ?? false, "and so does one mostly taken in poor light")
        soft.lowLightShare = 0.2
        XCTAssertFalse(soft.detail?.contains("low light") ?? true)
        XCTAssertNotEqual(try Data(contentsOf: store.thumbnailURL(for: capture)), thumbBefore, "the thumbnail is redrawn with the texture")
        XCTAssertEqual(store.thumbnailRevisions[capture.id], 1, "and anything showing it is told to load it again")

        // Every reader takes all the pages: the app...
        let loaded = try ModelLoader.load(url: store.modelURL(for: capture))
        let geometry = try XCTUnwrap(SceneStage.contentNode(in: loaded.scene)?.geometry)
        XCTAssertEqual(geometry.elements.count, info.pages)
        XCTAssertEqual(geometry.materials.count, info.pages)
        XCTAssertEqual(geometry.elements.reduce(0) { $0 + $1.primitiveCount }, capture.triangleCount)
        XCTAssertTrue(geometry.materials.allSatisfy { $0.diffuse.contents is UIImage })
        // ...GLB export, as one part of the mesh per page, each with its own picture...
        let glb = try Data(contentsOf: ModelExporter.export(name: "Big", source: store.modelURL(for: capture), format: .glb))
        let jsonLength = Int(glb.subdata(in: 12..<16).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: glb.subdata(in: 20..<20 + jsonLength)) as? [String: Any])
        let primitives = try XCTUnwrap(((json["meshes"] as? [[String: Any]])?.first?["primitives"]) as? [[String: Any]])
        XCTAssertEqual(primitives.count, info.pages)
        XCTAssertEqual(Set(primitives.compactMap { $0["material"] as? Int }), Set(0..<info.pages))
        XCTAssertEqual((json["images"] as? [[String: Any]])?.count, info.pages)
        XCTAssertEqual((json["materials"] as? [[String: Any]])?.count, info.pages)
        let accessors = try XCTUnwrap(json["accessors"] as? [[String: Any]])
        XCTAssertEqual(primitives.reduce(0) { $0 + ((accessors[$1["indices"] as? Int ?? 0]["count"] as? Int) ?? 0) }, capture.triangleCount * 3)
        // ...and the web viewer.
        let id = capture.id.uuidString
        for page in 0..<info.pages {
            XCTAssertEqual(get("/texture/\(id)/\(page)").body, try Data(contentsOf: store.layout.texturePageURL(for: capture.id, page: page)))
        }
        XCTAssertEqual(get("/texture/\(id)/\(info.pages)").status, 404)
        let listing = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/api/captures").body) as? [[String: Any]])
        XCTAssertEqual(listing.first?["texturePages"] as? Int, info.pages)

        // One page going missing means no texture at all, never part of one.
        try FileManager.default.removeItem(at: store.layout.texturePageURL(for: capture.id, page: info.pages - 1))
        XCTAssertNil(store.layout.texturePages(capture))
        XCTAssertNil(MeshTexture.load(beside: store.modelURL(for: capture), vertexCount: capture.vertexCount, triangleCount: capture.triangleCount))
        XCTAssertEqual(get("/texture/\(id)/0").status, 404)
        XCTAssertEqual(get("/skin/\(id)").status, 404)

        // Photos that cannot texture the scan leave it plain, and say why.
        var useless = scan.frames
        for i in useless.indices { useless[i].cameraTransform.columns.3.z = -30 }
        let failed = ScanTexturer.build(mesh: scan.mesh, frames: useless, into: store.folder(for: capture.id), settings: small)
        XCTAssertFalse(failed.isTextured)
        XCTAssertNotNil(failed.note)
        XCTAssertEqual(failed.detail, "The photos covered too little of the scan · sharp photos")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.folder(for: capture.id).path).filter { $0.hasPrefix("texture") }, [])
        XCTAssertEqual(ScanTexturer.build(mesh: scan.mesh, frames: [], into: store.folder(for: capture.id)).note, "No photos were kept during the scan")
    }

    func testADamagedOrMissingTextureMeansPlainColoursNotAFailure() throws {
        let scan = LiDARScanController.finalize(snapshot(photos: true))
        let capture = try store.add(mesh: scan.mesh, name: "Wall", kind: .lidar, texture: scan.texture)
        let layout = store.layout.textureSkinURL(for: capture.id)

        // Cut short: no longer fits the model, so it is ignored everywhere.
        let whole = try Data(contentsOf: layout)
        try whole.prefix(100).write(to: layout)
        XCTAssertNil(MeshTexture.load(beside: store.modelURL(for: capture), vertexCount: capture.vertexCount, triangleCount: capture.triangleCount))
        XCTAssertFalse(store.layout.hasTexture(capture))
        let loaded = try ModelLoader.load(url: store.modelURL(for: capture))
        let geometry = try XCTUnwrap(SceneStage.contentNode(in: loaded.scene)?.geometry)
        XCTAssertTrue(geometry.sources(for: .texcoord).isEmpty)
        XCTAssertFalse(geometry.sources(for: .color).isEmpty, "drawn with per-point colour instead")
        XCTAssertNoThrow(try ModelExporter.export(name: "Wall", source: store.modelURL(for: capture), format: .usdz))
        XCTAssertEqual(get("/skin/\(capture.id.uuidString)").status, 404)
        XCTAssertEqual(get("/texture/\(capture.id.uuidString)/0").status, 404)

        // The right length but pointing at a model point that does not exist: refused too.
        var skin = try XCTUnwrap(scan.texture?.skin)
        skin.sources[0] = UInt32(capture.vertexCount + 5)
        try MeshTexture.skinData(skin).write(to: layout)
        XCTAssertNotNil(store.layout.texturePages(capture), "the quick check only reads the file's first bytes...")
        XCTAssertNil(MeshTexture.load(beside: store.modelURL(for: capture), vertexCount: capture.vertexCount, triangleCount: capture.triangleCount),
                     "...but nothing is drawn from a layout that points outside the model")
        XCTAssertTrue(try XCTUnwrap(SceneStage.contentNode(in: try ModelLoader.load(url: store.modelURL(for: capture)).scene)?.geometry).sources(for: .texcoord).isEmpty)
        XCTAssertNil(MeshTexture.skin(from: Data([1, 2, 3])))
        XCTAssertNil(MeshTexture.skin(from: whole + Data([0])))
        XCTAssertEqual(MeshTexture.skin(from: whole), scan.texture?.skin)

        // A scan saved without a texture, and one whose texture does not match, are plain too.
        let plain = try store.add(mesh: SampleFactory.sample(0).mesh, name: "Rock", kind: .sample)
        XCTAssertFalse(store.layout.hasTexture(plain))
        let mismatched = try store.add(mesh: SampleFactory.sample(0).mesh, name: "Rock 2", kind: .sample, texture: scan.texture)
        XCTAssertFalse(store.layout.hasTexture(mismatched))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.folder(for: mismatched.id).path).sorted(), ["model.ply", "thumb.png"])

        // Swapping in a finer mesh drops a texture that would no longer fit, and updates the record.
        let textured = try store.add(mesh: scan.mesh, name: "Wall 2", kind: .lidar, texture: scan.texture)
        XCTAssertTrue(store.layout.hasTexture(textured))
        let finer = scan.mesh.subdivided()
        try store.replaceMesh(finer, for: textured.id)
        let updated = try XCTUnwrap(store.capture(textured.id))
        XCTAssertEqual(updated.triangleCount, finer.triangleCount)
        XCTAssertEqual(updated.vertexCount, finer.vertexCount)
        XCTAssertFalse(store.layout.hasTexture(updated))
        XCTAssertEqual(try MeshIO.readPLY(Data(contentsOf: store.modelURL(for: updated))).triangleCount, finer.triangleCount)
        XCTAssertEqual(CaptureStore(root: root).capture(textured.id)?.triangleCount, finer.triangleCount, "and it is saved")
    }
}
