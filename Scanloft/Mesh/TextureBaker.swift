import CoreGraphics
import Foundation
import ImageIO
import simd

/// A camera picture kept for texturing a scan, with where the camera was when it was taken.
struct TextureFrame {
    /// Pixel size the intrinsics refer to.
    var width: Int
    var height: Int
    /// Pinhole intrinsics (fx, fy on the diagonal; cx, cy in column 2), top-left pixel origin.
    var intrinsics: simd_float3x3
    /// Camera-to-world. Camera space follows ARKit: +X right, +Y up, looking down −Z.
    var cameraTransform: simd_float4x4
    /// The picture, compressed and in memory.
    var jpeg: Data?
    /// Or the picture as plain pixels.
    var pixels: RGBAImage?
    /// Or the picture as a JPEG file, read only when it is needed. Long scans keep their
    /// pictures this way so they do not fill the phone's memory.
    var file: URL?
    /// How far movement is thought to have smeared the picture, in its own pixels.
    /// Zero means sharp, or not known.
    var blur: Float = 0

    /// The picture as pixels, or nil if it cannot be read or is not the stated size.
    func decoded() -> RGBAImage? {
        if let pixels { return pixels.width == width && pixels.height == height ? pixels : nil }
        let source: CGImageSource?
        if let jpeg {
            source = CGImageSourceCreateWithData(jpeg as CFData, nil)
        } else if let file {
            source = CGImageSourceCreateWithURL(file as CFURL, nil)
        } else {
            source = nil
        }
        guard let source, let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == width, image.height == height else { return nil }
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            // Drawing a CGImage into a bitmap puts the picture's top row first.
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? RGBAImage(width: width, height: height, pixels: rgba) : nil
    }
}

/// How a scan's triangles are laid onto its texture pages.
///
/// A point of the model that sits on a join between two pieces of picture needs a different
/// place in the texture for each side, so it is drawn as two vertices. Points inside a piece
/// are shared as usual, which keeps a large scan several times smaller than giving every
/// triangle corner its own vertex.
struct ScanSkin: Equatable {
    /// For each drawn vertex, which of the model's points it is.
    var sources: [UInt32] = []
    /// For each drawn vertex, where it sits on its page; (0, 0) is the page's top-left.
    var uvs: [SIMD2<Float>] = []
    /// For each page, its triangles: three drawn-vertex numbers each, corners in the model's order.
    var pages: [[UInt32]] = []

    var vertexCount: Int { sources.count }
    var triangleCount: Int { pages.reduce(0) { $0 + $1.count / 3 } }

    /// True when this skin covers a model of that size exactly, with nothing out of range.
    func fits(vertexCount modelVertices: Int, triangleCount modelTriangles: Int) -> Bool {
        guard !pages.isEmpty, sources.count == uvs.count, triangleCount == modelTriangles, modelTriangles > 0,
              pages.allSatisfy({ $0.count % 3 == 0 }) else { return false }
        let drawn = UInt32(sources.count)
        for page in pages { for index in page where index >= drawn { return false } }
        let limit = UInt32(modelVertices)
        for source in sources where source >= limit { return false }
        return uvs.allSatisfy { $0.x.isFinite && $0.y.isFinite }
    }
}

/// Covers a scanned mesh with the camera's own pictures.
///
/// Each triangle is assigned the one camera frame that saw it best: close, head-on, sharp and
/// not hidden behind anything. Triangles that share a frame are kept together, and the part
/// of that picture they cover is copied into the texture as one patch. Because a patch is a
/// continuous piece of a real photo, there are joins only between patches, and the texture
/// keeps the camera's own sharpness.
///
/// A large scan needs more picture than one texture holds, so patches are spread over
/// several pages, and when even those are not enough every surface is given the same number
/// of texels per metre, so close-up pictures do not crowd out the rest.
/// Plain maths on arrays, so it can be tested without a camera.
enum TextureBaker {
    struct Settings: Equatable {
        /// Width of a texture page in texels, and its greatest height.
        var pageSide = 4096
        /// The most pages a scan may use. Each takes about 85 MB of memory while the scan is on screen.
        var maxPages = 8
        /// A picture is not used for surfaces further from the camera than this, in metres.
        var maxRange: Float = 7
        /// A scan is only worth texturing when the pictures cover a real part of its surface.
        var minCoverage: Float = 0.2
        /// A piece of picture is kept whole once the scan uses at least this share of it.
        var wellUsed: Float = 0.6
        /// A piece this many texels across or smaller is not cut further, however little of
        /// it is used: the padding round ever smaller pieces would cost more than the gaps.
        var smallestPiece: Float = 48
        /// How many times each triangle's facing is averaged with its neighbours' before
        /// pictures are chosen. A scanned surface is bumpy; judged triangle by triangle,
        /// neighbours would keep preferring different pictures.
        var facingSmoothing = 2
        /// A frame may take a triangle from the frame that shows it best when it shows it
        /// at least this well in comparison (0.6 costs at most a fifth of the sharpness there).
        var nearlyAsGood: Float = 0.6
        /// How many times a triangle may switch to the frame most of its neighbours use.
        var joinPasses = 2
    }

    /// One finished page of texture. Row-major RGBA8, top row first.
    struct Page {
        var width: Int
        var height: Int
        var rgba: [UInt8]
    }

    struct Result {
        var skin: ScanSkin
        var pageSizes: [(width: Int, height: Int)]
        /// The share of the scan's surface that got a camera picture rather than a fallback colour.
        var coverage: Float
        /// How many patches the texture is made of.
        var patches: Int
        /// How many of the pictures ended up in the texture.
        var framesUsed: Int
        /// The texture's sharpness on the scan's surfaces, averaged by area.
        var texelsPerMetre: Float
        /// The share of the pages' texels that show part of the scan (the rest is padding and gaps).
        var fill: Float
    }

    /// A piece of one camera picture and where it sits in the texture.
    struct Patch: Equatable {
        var frame: Int
        /// The piece of the picture, in that picture's pixels.
        var minU: Float
        var minV: Float
        var maxU: Float
        var maxV: Float
        /// How many of the picture's pixels cover a metre of the surface it shows.
        var density: Float = 1
        /// How much the piece is shrunk on its way into the texture (1 = not at all).
        var scale: Float = 1
        /// Where it was placed: which page, and its rectangle there in texels, padding included.
        var page = 0
        var x = 0
        var y = 0
        var width = 0
        var height = 0
    }

    /// Texels of the same picture kept round every patch, so that smoothing or shrinking the
    /// texture near a patch edge still reads the right picture.
    static let padding = 3
    /// Side of the small flat-coloured square given to each triangle no picture saw.
    static let fallbackCell = 2
    /// Width of the coarse depth picture drawn from the mesh for each frame.
    static let depthSide = 192

    // MARK: Packing

    struct Layout {
        var pages: [(width: Int, height: Int)]
        /// The texels per metre every surface was limited to, or infinity when each piece
        /// kept its picture's full sharpness.
        var density: Float
    }

    /// Places every patch on a page, in the order given (patches of one picture next to each
    /// other end up on the same page or two). Pieces keep their full sharpness when they
    /// fit; otherwise all surfaces are limited to the same number of texels per metre, the
    /// highest that fits. Returns nil if they cannot be made to fit at all.
    static func pack(_ patches: inout [Patch], fallbackTriangles: Int, settings: Settings = Settings()) -> Layout? {
        for side in [1024, 2048] where side < settings.pageSide {
            var trial = patches
            if let pages = place(&trial, density: .infinity, side: side, maxPages: 1, fallbackTriangles: fallbackTriangles) {
                patches = trial
                return Layout(pages: pages, density: .infinity)
            }
        }
        var trial = patches
        if let pages = place(&trial, density: .infinity, side: settings.pageSide, maxPages: settings.maxPages, fallbackTriangles: fallbackTriangles) {
            patches = trial
            return Layout(pages: pages, density: .infinity)
        }
        // Somewhere between a texel per metre and the sharpest picture's own pixels per metre.
        // One picture taken very close to a surface can put the top of that range far above
        // the rest, so the search has to be able to come a long way down.
        var high = max(patches.map(\.density).max() ?? 2, 2)
        var low: Float = 1
        trial = patches
        guard var bestPages = place(&trial, density: low, side: settings.pageSide, maxPages: settings.maxPages, fallbackTriangles: fallbackTriangles) else { return nil }
        var best = trial, bestDensity = low
        for _ in 0..<26 {
            let middle = (low * high).squareRoot()
            trial = patches
            if let pages = place(&trial, density: middle, side: settings.pageSide, maxPages: settings.maxPages, fallbackTriangles: fallbackTriangles) {
                best = trial; bestPages = pages; bestDensity = middle
                low = middle
            } else {
                high = middle
            }
        }
        patches = best
        return Layout(pages: bestPages, density: bestDensity)
    }

    /// One attempt at a given sharpness. The first page keeps a band along its top for the
    /// unseen triangles' squares.
    private static func place(_ patches: inout [Patch], density: Float, side: Int, maxPages: Int, fallbackTriangles: Int) -> [(width: Int, height: Int)]? {
        let perRow = side / fallbackCell
        let reserved = fallbackTriangles == 0 ? 0 : ((fallbackTriangles + perRow - 1) / perRow) * fallbackCell
        guard reserved <= side else { return nil }
        let room = Float(side - 2 * padding)
        for i in patches.indices {
            let extentU = max(patches[i].maxU - patches[i].minU, 0), extentV = max(patches[i].maxV - patches[i].minV, 0)
            var scale = min(1, density / max(patches[i].density, 1e-3))
            scale = min(scale, room / max(extentU, 1), room / max(extentV, 1))
            patches[i].scale = scale
            patches[i].width = min(side, Int((extentU * scale).rounded(.up)) + 2 * padding)
            patches[i].height = min(side, Int((extentV * scale).rounded(.up)) + 2 * padding)
        }
        func roundedUp(_ value: Int) -> Int { min(side, max(4, (value + 3) / 4 * 4)) }

        var pages: [(width: Int, height: Int)] = []
        var start = 0
        while start < patches.count || pages.isEmpty {
            guard pages.count < maxPages else { return nil }
            let top = pages.isEmpty ? reserved : 0
            if start >= patches.count {
                pages.append((side, roundedUp(top)))
                break
            }
            var fill: Float = 0.96
            var placed = 0, used = 0
            while placed == 0 {
                let budget = Float(side) * Float(side - top) * fill
                var area: Float = 0
                var count = 0
                while start + count < patches.count {
                    let next = Float(patches[start + count].width * patches[start + count].height)
                    if count > 0, area + next > budget { break }
                    area += next
                    count += 1
                }
                if let height = shelve(&patches, start..<(start + count), side: side, top: top) {
                    placed = count
                    used = height
                } else if count <= 1 {
                    // Not even one piece fits under the band: give the band a page to itself.
                    guard top > 0 else { return nil }
                    break
                } else {
                    fill *= 0.94
                }
            }
            if placed == 0 {
                pages.append((side, roundedUp(top)))
                continue
            }
            for i in start..<(start + placed) { patches[i].page = pages.count }
            pages.append((side, roundedUp(used)))
            start += placed
        }
        return pages
    }

    /// Fills one page with the given patches in rows, tallest first: simple, and wastes little
    /// when sizes are similar. Returns the height used, or nil if they do not fit.
    private static func shelve(_ patches: inout [Patch], _ range: Range<Int>, side: Int, top: Int) -> Int? {
        let order = range.sorted { patches[$0].height != patches[$1].height ? patches[$0].height > patches[$1].height : $0 < $1 }
        var x = 0, y = top, rowHeight = 0
        for i in order {
            let w = patches[i].width, h = patches[i].height
            if x + w > side { x = 0; y += rowHeight; rowHeight = 0 }
            guard w <= side, y + h <= side else { return nil }
            patches[i].x = x; patches[i].y = y
            x += w
            rowHeight = max(rowHeight, h)
        }
        return y + rowHeight
    }

    // MARK: Cameras

    private struct View {
        let worldToCamera: simd_float4x4
        let eye: SIMD3<Float>
        let fx: Float, fy: Float, cx: Float, cy: Float
        let width: Float, height: Float
        /// 1 for a sharp picture, less the more it is smeared.
        let sharpness: Float
        let depthWidth: Int, depthHeight: Int
        /// Where this view's depth picture starts in the shared block.
        var depthOffset = 0

        init(_ frame: TextureFrame) {
            worldToCamera = frame.cameraTransform.inverse
            eye = SIMD3(frame.cameraTransform.columns.3.x, frame.cameraTransform.columns.3.y, frame.cameraTransform.columns.3.z)
            fx = frame.intrinsics.columns.0.x; fy = frame.intrinsics.columns.1.y
            cx = frame.intrinsics.columns.2.x; cy = frame.intrinsics.columns.2.y
            width = Float(frame.width); height = Float(frame.height)
            sharpness = 1 / max(1, frame.blur.isFinite ? frame.blur : 1)
            depthWidth = TextureBaker.depthSide
            depthHeight = max(1, Int((Float(TextureBaker.depthSide) * height / max(width, 1)).rounded()))
        }

        /// Pixel position and distance in front of the camera, or nil when behind it.
        @inline(__always)
        func project(_ p: SIMD3<Float>) -> (u: Float, v: Float, depth: Float)? {
            let c = worldToCamera * SIMD4(p.x, p.y, p.z, 1)
            let d = -c.z
            guard d > 0.05 else { return nil }
            return (fx * c.x / d + cx, fy * (-c.y) / d + cy, d)
        }

        /// False when the scan itself has something nearer the camera along the same line of sight.
        @inline(__always)
        func sees(_ depth: UnsafePointer<Float>, u: Float, v: Float, depth d: Float) -> Bool {
            let x = min(depthWidth - 1, max(0, Int(u / width * Float(depthWidth))))
            let y = min(depthHeight - 1, max(0, Int(v / height * Float(depthHeight))))
            return d <= depth[depthOffset + y * depthWidth + x] + 0.05 + 0.04 * d
        }

        /// True when a ball could be in view and in range. Errs on the side of yes.
        func mightSee(centre: SIMD3<Float>, radius: Float, range: Float) -> Bool {
            let c = worldToCamera * SIMD4(centre.x, centre.y, centre.z, 1)
            let d = -c.z
            guard d > -radius, d < range + radius else { return false }
            let halfX = max(cx, width - cx) / fx, halfY = max(cy, height - cy) / fy
            let sideX = 1 / (1 + halfX * halfX).squareRoot(), sideY = 1 / (1 + halfY * halfY).squareRoot()
            // Distance outside each side of the view pyramid.
            if (abs(c.x) - d * halfX) * sideX > radius { return false }
            if (abs(c.y) - d * halfY) * sideY > radius { return false }
            return true
        }
    }

    /// Draws the distance of the given triangles from one camera into its depth picture.
    private static func drawDepth(_ view: View, into depth: UnsafeMutablePointer<Float>, cells: [Int32],
                                  cellStart: UnsafePointer<Int32>, cellTriangles: UnsafePointer<Int32>,
                                  P: UnsafeBufferPointer<SIMD3<Float>>, I: UnsafeBufferPointer<UInt32>,
                                  centres: UnsafePointer<SIMD3<Float>>, sizes: UnsafePointer<Float>) {
        let w = view.depthWidth, h = view.depthHeight
        let buffer = depth + view.depthOffset
        let sx = Float(w) / view.width, sy = Float(h) / view.height
        let perMetre = view.fx * sx
        for cell in cells {
            for slot in Int(cellStart[Int(cell)])..<Int(cellStart[Int(cell) + 1]) {
                let t = Int(cellTriangles[slot])
                guard let m = view.project(centres[t]) else { continue }
                // Most triangles are far smaller than a depth pixel: mark the one they fall in.
                if sizes[t] * perMetre / m.depth < 0.75 {
                    let mx = Int(m.u * sx), my = Int(m.v * sy)
                    if m.u >= 0, m.v >= 0, mx < w, my < h, m.depth < buffer[my * w + mx] { buffer[my * w + mx] = m.depth }
                    continue
                }
                guard let a = view.project(P[Int(I[t * 3])]), let b = view.project(P[Int(I[t * 3 + 1])]),
                      let c = view.project(P[Int(I[t * 3 + 2])]) else { continue }
                let ax = a.u * sx, ay = a.v * sy, bx = b.u * sx, by = b.v * sy, cxp = c.u * sx, cyp = c.v * sy
                let lowX = min(ax, bx, cxp), highX = max(ax, bx, cxp), lowY = min(ay, by, cyp), highY = max(ay, by, cyp)
                guard highX >= 0, highY >= 0, lowX < Float(w), lowY < Float(h) else { continue }
                let minX = max(0, Int(lowX.rounded(.down))), maxX = min(w - 1, Int(highX.rounded(.up)))
                let minY = max(0, Int(lowY.rounded(.down))), maxY = min(h - 1, Int(highY.rounded(.up)))
                guard minX <= maxX, minY <= maxY else { continue }
                let area = (bx - ax) * (cyp - ay) - (by - ay) * (cxp - ax)
                if abs(area) > 1e-6 {
                    for y in minY...maxY {
                        for x in minX...maxX {
                            let px = Float(x) + 0.5, py = Float(y) + 0.5
                            let w0 = ((bx - px) * (cyp - py) - (by - py) * (cxp - px)) / area
                            let w1 = ((cxp - px) * (ay - py) - (cyp - py) * (ax - px)) / area
                            let w2 = 1 - w0 - w1
                            guard w0 >= -0.02, w1 >= -0.02, w2 >= -0.02 else { continue }
                            let d = w0 * a.depth + w1 * b.depth + w2 * c.depth
                            if d < buffer[y * w + x] { buffer[y * w + x] = d }
                        }
                    }
                }
                let mx = Int(m.u * sx), my = Int(m.v * sy)
                if m.u >= 0, m.v >= 0, mx < w, my < h, m.depth < buffer[my * w + mx] { buffer[my * w + mx] = m.depth }
            }
        }
    }

    // MARK: Baking

    /// Bakes a texture and hands back its pages in memory. For small scans and tests.
    static func bake(positions: [SIMD3<Float>], indices: [UInt32], frames: [TextureFrame],
                     fallbackColors: [SIMD3<Float>]? = nil, settings: Settings = Settings()) -> (result: Result, pages: [Page])? {
        var pages: [Page] = []
        guard let result = bake(positions: positions, indices: indices, frames: frames, fallbackColors: fallbackColors,
                                settings: settings, progress: nil, emit: { _, page in pages.append(page) }) else { return nil }
        return (result, pages)
    }

    /// - Parameters:
    ///   - fallbackColors: one sRGB colour per vertex, used for triangles no frame saw.
    ///   - progress: called now and then with how far along the work is, 0...1.
    ///   - emit: receives each finished page, in order, so it can be stored and let go of
    ///     before the next one is made.
    /// - Returns: nil when the scan cannot usefully be textured; the caller then keeps
    ///   plain vertex colours.
    static func bake(positions: [SIMD3<Float>], indices: [UInt32], frames: [TextureFrame],
                     fallbackColors: [SIMD3<Float>]?, settings: Settings,
                     progress: ((Double) -> Void)?, emit: (Int, Page) throws -> Void) rethrows -> Result? {
        let triangles = indices.count / 3
        guard triangles > 0, !frames.isEmpty, !positions.isEmpty, settings.maxPages >= 1, settings.pageSide >= 64 else { return nil }
        for index in indices where Int(index) >= positions.count { return nil }
        let planned: Plan? = positions.withUnsafeBufferPointer { P in
            indices.withUnsafeBufferPointer { I in
                plan(P, UnsafeBufferPointer(rebasing: I[0..<(triangles * 3)]), frames, settings, progress)
            }
        }
        guard let plan = planned else { return nil }

        // Copy each patch out of its picture, one page in memory at a time.
        let grey = MeshData.defaultColor
        let usableColors = fallbackColors?.count == positions.count ? fallbackColors : nil
        var jobs = [[Int: [Patch]]](repeating: [:], count: plan.pages.count)
        for patch in plan.patches { jobs[patch.page][patch.frame, default: []].append(patch) }
        for (number, size) in plan.pages.enumerated() {
            let width = size.width, height = size.height
            var rgba = [UInt8](repeating: 255, count: width * height * 4)
            rgba.withUnsafeMutableBufferPointer { buffer in
                for i in 0..<(width * height) {
                    buffer[i * 4] = UInt8(grey.x * 255); buffer[i * 4 + 1] = UInt8(grey.y * 255); buffer[i * 4 + 2] = UInt8(grey.z * 255)
                }
                if number == 0 {
                    // Triangles no picture saw each get a small square of their own flat colour.
                    let perRow = width / fallbackCell
                    for (slot, t) in plan.unseen.enumerated() {
                        var color = grey
                        if let usableColors {
                            color = (usableColors[Int(indices[Int(t) * 3])] + usableColors[Int(indices[Int(t) * 3 + 1])] + usableColors[Int(indices[Int(t) * 3 + 2])]) / 3
                        }
                        let r = UInt8(min(255, max(0, color.x * 255)).rounded()), g = UInt8(min(255, max(0, color.y * 255)).rounded())
                        let b = UInt8(min(255, max(0, color.z * 255)).rounded())
                        let x0 = (slot % perRow) * fallbackCell, y0 = (slot / perRow) * fallbackCell
                        for y in y0..<(y0 + fallbackCell) { for x in x0..<(x0 + fallbackCell) {
                            let o = (y * width + x) * 4
                            buffer[o] = r; buffer[o + 1] = g; buffer[o + 2] = b
                        } }
                    }
                }
                let texels = UnsafeTexels(pointer: buffer.baseAddress!)
                let work = jobs[number].sorted { $0.key < $1.key }
                DispatchQueue.concurrentPerform(iterations: work.count) { index in
                    autoreleasepool {
                        guard let image = frames[work[index].key].decoded() else { return }
                        image.pixels.withUnsafeBufferPointer { source in
                            let picture = UnsafePicture(pointer: source.baseAddress!, width: image.width, height: image.height)
                            for patch in work[index].value { copy(patch, from: picture, to: texels, pageWidth: width) }
                        }
                    }
                }
            }
            try emit(number, Page(width: width, height: height, rgba: rgba))
            progress?(0.6 + 0.4 * Double(number + 1) / Double(plan.pages.count))
        }
        return Result(skin: plan.skin, pageSizes: plan.pages, coverage: plan.coverage, patches: plan.patches.count,
                      framesUsed: plan.framesUsed, texelsPerMetre: plan.texelsPerMetre, fill: plan.fill)
    }

    /// Copies one patch, padding included, shrinking it by averaging when it has to be smaller.
    private static func copy(_ patch: Patch, from picture: UnsafePicture, to texels: UnsafeTexels, pageWidth: Int) {
        let scale = patch.scale
        // When a picture is shrunk a lot, average several of its pixels for each texel.
        let samples = max(1, min(4, Int((1 / scale).rounded())))
        for y in 0..<patch.height {
            for x in 0..<patch.width {
                var sum = SIMD3<Float>.zero
                for sy in 0..<samples { for sx in 0..<samples {
                    let tx = Float(x) + (Float(sx) + 0.5) / Float(samples) - Float(padding)
                    let ty = Float(y) + (Float(sy) + 0.5) / Float(samples) - Float(padding)
                    sum += sample(picture, u: patch.minU + tx / scale, v: patch.minV + ty / scale)
                } }
                let color = sum / Float(samples * samples)
                let o = ((patch.y + y) * pageWidth + patch.x + x) * 4
                texels.pointer[o] = UInt8(min(255, max(0, color.x)).rounded())
                texels.pointer[o + 1] = UInt8(min(255, max(0, color.y)).rounded())
                texels.pointer[o + 2] = UInt8(min(255, max(0, color.z)).rounded())
            }
        }
    }

    // MARK: Planning

    /// Everything about a texture except its pixels.
    private struct Plan {
        var patches: [Patch]
        var pages: [(width: Int, height: Int)]
        var skin: ScanSkin
        var unseen: [Int32]
        var coverage: Float
        var framesUsed: Int
        var texelsPerMetre: Float
        var fill: Float
    }

    private static func plan(_ P: UnsafeBufferPointer<SIMD3<Float>>, _ I: UnsafeBufferPointer<UInt32>,
                             _ frames: [TextureFrame], _ settings: Settings, _ progress: ((Double) -> Void)?) -> Plan? {
        let triangles = I.count / 3, vertices = P.count
        let range = settings.maxRange

        // 1. Each triangle's middle, facing, area and rough size.
        let centres = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: triangles)
        let normals = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: triangles)
        let areas = UnsafeMutablePointer<Float>.allocate(capacity: triangles)
        let sizes = UnsafeMutablePointer<Float>.allocate(capacity: triangles)
        defer { centres.deallocate(); normals.deallocate(); areas.deallocate(); sizes.deallocate() }
        inParallel(triangles) { part in
            for t in part {
                let a = P[Int(I[t * 3])], b = P[Int(I[t * 3 + 1])], c = P[Int(I[t * 3 + 2])]
                let cross = simd_cross(b - a, c - a)
                let length = simd_length(cross)
                centres[t] = (a + b + c) / 3
                normals[t] = length > 1e-10 ? cross / length : .zero
                areas[t] = length / 2
                sizes[t] = max(simd_length(b - a), simd_length(c - b), simd_length(a - c))
            }
        }

        // The facing used to judge pictures: each triangle's own, averaged with its neighbours'.
        let facings = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: triangles)
        defer { facings.deallocate() }
        for t in 0..<triangles { facings[t] = normals[t] }
        if settings.facingSmoothing > 0 {
            var atPoints = [SIMD3<Float>](repeating: .zero, count: vertices)
            for _ in 0..<settings.facingSmoothing {
                for v in 0..<vertices { atPoints[v] = .zero }
                for t in 0..<triangles {
                    let weighted = facings[t] * areas[t]
                    atPoints[Int(I[t * 3])] += weighted
                    atPoints[Int(I[t * 3 + 1])] += weighted
                    atPoints[Int(I[t * 3 + 2])] += weighted
                }
                for t in 0..<triangles {
                    let sum = atPoints[Int(I[t * 3])] + atPoints[Int(I[t * 3 + 1])] + atPoints[Int(I[t * 3 + 2])]
                    let length = simd_length(sum)
                    if length > 1e-12 { facings[t] = sum / length }
                }
            }
        }

        // 2. A coarse grid over the scan, so each camera only looks at what is near it.
        var low = P[0], high = P[0]
        for p in P { low = simd_min(low, p); high = simd_max(high, p) }
        let extent = high - low
        let cellSize = max(1, max(extent.x, extent.y, extent.z) / 48)
        let nx = max(1, Int((extent.x / cellSize).rounded(.up))), ny = max(1, Int((extent.y / cellSize).rounded(.up)))
        let nz = max(1, Int((extent.z / cellSize).rounded(.up)))
        let cellCount = nx * ny * nz
        let cellOf = UnsafeMutablePointer<Int32>.allocate(capacity: triangles)
        let cellStart = UnsafeMutablePointer<Int32>.allocate(capacity: cellCount + 1)
        let cellTriangles = UnsafeMutablePointer<Int32>.allocate(capacity: triangles)
        defer { cellOf.deallocate(); cellStart.deallocate(); cellTriangles.deallocate() }
        cellStart.initialize(repeating: 0, count: cellCount + 1)
        for t in 0..<triangles {
            let q = (centres[t] - low) / cellSize
            let ix = min(nx - 1, max(0, Int(q.x))), iy = min(ny - 1, max(0, Int(q.y))), iz = min(nz - 1, max(0, Int(q.z)))
            let cell = (iz * ny + iy) * nx + ix
            cellOf[t] = Int32(cell)
            cellStart[cell + 1] += 1
        }
        for cell in 0..<cellCount { cellStart[cell + 1] += cellStart[cell] }
        do {
            var next = [Int32](repeating: 0, count: cellCount)
            for cell in 0..<cellCount { next[cell] = cellStart[cell] }
            for t in 0..<triangles {
                let cell = Int(cellOf[t])
                cellTriangles[Int(next[cell])] = Int32(t)
                next[cell] += 1
            }
        }
        let filledCells = (0..<cellCount).filter { cellStart[$0 + 1] > cellStart[$0] }
        // A triangle is filed by its middle, so it can reach a little outside its cell.
        let cellRadius = cellSize * 0.8661 + 0.15

        // 3. What each camera could see: the cells in view, then the scan's depth from there.
        var viewList = frames.map(View.init)
        var depthTotal = 0
        for f in viewList.indices {
            viewList[f].depthOffset = depthTotal
            depthTotal += viewList[f].depthWidth * viewList[f].depthHeight
        }
        let depth = UnsafeMutablePointer<Float>.allocate(capacity: depthTotal)
        depth.initialize(repeating: .greatestFiniteMagnitude, count: depthTotal)
        defer { depth.deallocate() }
        let frameCells = UnsafeSlots<[Int32]>(count: viewList.count, initial: [])
        let views = UnsafeMutablePointer<View>.allocate(capacity: viewList.count)
        views.initialize(from: viewList, count: viewList.count)
        defer { views.deallocate() }
        let frameCount = viewList.count
        DispatchQueue.concurrentPerform(iterations: frameCount) { f in
            let view = views[f]
            var seen: [Int32] = []
            for cell in filledCells {
                let ix = cell % nx, iy = (cell / nx) % ny, iz = cell / (nx * ny)
                let centre = low + (SIMD3(Float(ix), Float(iy), Float(iz)) + 0.5) * cellSize
                if view.mightSee(centre: centre, radius: cellRadius, range: range) { seen.append(Int32(cell)) }
            }
            drawDepth(view, into: depth, cells: seen, cellStart: cellStart, cellTriangles: cellTriangles,
                      P: P, I: I, centres: centres, sizes: sizes)
            frameCells[f] = seen
        }
        progress?(0.2)

        // Which cameras to try for the triangles of each cell.
        let cameraStart = UnsafeMutablePointer<Int32>.allocate(capacity: cellCount + 1)
        cameraStart.initialize(repeating: 0, count: cellCount + 1)
        defer { cameraStart.deallocate() }
        var listed = 0
        for f in 0..<frameCount { for cell in frameCells[f] { cameraStart[Int(cell) + 1] += 1; listed += 1 } }
        for cell in 0..<cellCount { cameraStart[cell + 1] += cameraStart[cell] }
        let cameraList = UnsafeMutablePointer<Int32>.allocate(capacity: max(listed, 1))
        defer { cameraList.deallocate() }
        do {
            var next = [Int32](repeating: 0, count: cellCount)
            for cell in 0..<cellCount { next[cell] = cameraStart[cell] }
            for f in 0..<frameCount {
                for cell in frameCells[f] {
                    cameraList[Int(next[Int(cell)])] = Int32(f)
                    next[Int(cell)] += 1
                }
            }
        }

        /// How good frame `f` is for triangle `t`; zero when it cannot be used at all.
        @Sendable func score(_ t: Int, _ f: Int) -> Float {
            let view = views[f]
            let centre = centres[t]
            let toEye = view.eye - centre
            let distance = simd_length(toEye)
            guard distance > 0.05, distance < range else { return 0 }
            // Seen from in front, going by the triangle itself; how squarely, going by the
            // smoothed facing of the surface around it.
            guard simd_dot(normals[t], toEye) > 0 else { return 0 }
            let facing = simd_dot(facings[t], toEye) / distance
            guard facing > 0.15 else { return 0 }
            guard let q = view.project(centre), q.u >= 2, q.v >= 2, q.u < view.width - 2, q.v < view.height - 2,
                  view.sees(depth, u: q.u, v: q.v, depth: q.depth) else { return 0 }
            for k in 0..<3 {
                guard let corner = view.project(P[Int(I[t * 3 + k])]), corner.u >= 2, corner.v >= 2,
                      corner.u < view.width - 2, corner.v < view.height - 2,
                      view.sees(depth, u: corner.u, v: corner.v, depth: corner.depth) else { return 0 }
            }
            // The middle of a picture is its sharpest, least distorted part.
            let offCentre = simd_length(SIMD2((q.u - view.cx) / view.width, (q.v - view.cy) / view.height)) * 2
            // A smeared picture shows no more than a sharp one taken from further away.
            let reach = q.depth / view.sharpness
            return facing / (reach * reach) * max(0.3, 1 - 0.5 * offCentre * offCentre)
        }

        // 4. The best frame for each triangle.
        let frameOf = UnsafeMutablePointer<Int32>.allocate(capacity: triangles)
        frameOf.initialize(repeating: -1, count: triangles)
        let bestScore = UnsafeMutablePointer<Float>.allocate(capacity: triangles)
        bestScore.initialize(repeating: 0, count: triangles)
        defer { frameOf.deallocate(); bestScore.deallocate() }
        inParallel(triangles) { part in
            for t in part {
                let cell = Int(cellOf[t])
                var best: Float = 0
                for slot in Int(cameraStart[cell])..<Int(cameraStart[cell + 1]) {
                    let f = Int(cameraList[slot])
                    let value = score(t, f)
                    if value > best { best = value; frameOf[t] = Int32(f) }
                }
                bestScore[t] = best
            }
        }
        progress?(0.35)

        // Left like that, neighbouring triangles keep choosing different frames wherever
        // several pictures overlap, and the texture fills up with scraps. So the frames that
        // are best for the most surface go first, and each takes every triangle it shows
        // nearly as well as that triangle's best frame would. Whole areas then come from
        // one picture: fewer joins, and far less of the texture wasted on gaps.
        var won = [Float](repeating: 0, count: frameCount)
        for t in 0..<triangles where frameOf[t] >= 0 { won[Int(frameOf[t])] += areas[t] }
        let turns = (0..<frameCount).filter { won[$0] > 0 }.sorted { won[$0] != won[$1] ? won[$0] > won[$1] : $0 < $1 }
        let claimed = UnsafeMutablePointer<Int32>.allocate(capacity: triangles)
        claimed.initialize(repeating: -1, count: triangles)
        defer { claimed.deallocate() }
        for f in turns {
            let cells = frameCells[f]
            DispatchQueue.concurrentPerform(iterations: cells.count) { index in
                let cell = Int(cells[index])
                for slot in Int(cellStart[cell])..<Int(cellStart[cell + 1]) {
                    let t = Int(cellTriangles[slot])
                    guard claimed[t] < 0, bestScore[t] > 0 else { continue }
                    if frameOf[t] == Int32(f) || score(t, f) >= bestScore[t] * settings.nearlyAsGood { claimed[t] = Int32(f) }
                }
            }
        }
        for t in 0..<triangles { frameOf[t] = claimed[t] }
        progress?(0.45)

        // 5. Fewer joins: a triangle follows its neighbours' frame when that frame is nearly
        //    as good for it, so patches from one picture grow into larger areas.
        let corners = UnsafeMutablePointer<Int32>.allocate(capacity: vertices + 1)
        corners.initialize(repeating: 0, count: vertices + 1)
        let around = UnsafeMutablePointer<Int32>.allocate(capacity: triangles * 3)
        let neighbour = UnsafeMutablePointer<Int32>.allocate(capacity: triangles * 3)
        defer { corners.deallocate(); around.deallocate(); neighbour.deallocate() }
        for i in 0..<(triangles * 3) { corners[Int(I[i]) + 1] += 1 }
        for v in 0..<vertices { corners[v + 1] += corners[v] }
        do {
            var next = [Int32](repeating: 0, count: vertices)
            for v in 0..<vertices { next[v] = corners[v] }
            for t in 0..<triangles {
                for k in 0..<3 {
                    let v = Int(I[t * 3 + k])
                    around[Int(next[v])] = Int32(t)
                    next[v] += 1
                }
            }
        }
        inParallel(triangles) { part in
            for t in part {
                for k in 0..<3 {
                    let a = I[t * 3 + k], b = I[t * 3 + (k + 1) % 3]
                    var found: Int32 = -1
                    for slot in Int(corners[Int(a)])..<Int(corners[Int(a) + 1]) {
                        let other = Int(around[slot])
                        if other != t, I[other * 3] == b || I[other * 3 + 1] == b || I[other * 3 + 2] == b {
                            found = Int32(other)
                            break
                        }
                    }
                    neighbour[t * 3 + k] = found
                }
            }
        }
        for _ in 0..<settings.joinPasses {
            for t in 0..<triangles {
                var labels: (Int32, Int32, Int32) = (-1, -1, -1)
                if neighbour[t * 3] >= 0 { labels.0 = frameOf[Int(neighbour[t * 3])] }
                if neighbour[t * 3 + 1] >= 0 { labels.1 = frameOf[Int(neighbour[t * 3 + 1])] }
                if neighbour[t * 3 + 2] >= 0 { labels.2 = frameOf[Int(neighbour[t * 3 + 2])] }
                // The frame at least two of the three neighbours use.
                let candidate: Int32
                if labels.0 >= 0, labels.0 == labels.1 || labels.0 == labels.2 {
                    candidate = labels.0
                } else if labels.1 >= 0, labels.1 == labels.2 {
                    candidate = labels.1
                } else {
                    continue
                }
                guard candidate != frameOf[t] else { continue }
                let current = frameOf[t] >= 0 ? score(t, Int(frameOf[t])) : 0
                let offered = score(t, Int(candidate))
                if offered > 0, offered >= current * 0.6 { frameOf[t] = candidate }
            }
        }

        var totalArea: Float = 0, coveredArea: Float = 0
        for t in 0..<triangles {
            totalArea += areas[t]
            if frameOf[t] >= 0 { coveredArea += areas[t] }
        }
        let coverage = totalArea > 0 ? coveredArea / totalArea : 0
        guard coverage >= settings.minCoverage, coveredArea > 0 else { return nil }
        progress?(0.5)

        // 6. Where each corner falls in its triangle's picture, and how much picture each
        //    frame holds per metre of the surfaces it was chosen for.
        let pixels = UnsafeMutablePointer<SIMD2<Float>>.allocate(capacity: triangles * 3)
        let pixelAreas = UnsafeMutablePointer<Float>.allocate(capacity: triangles)
        defer { pixels.deallocate(); pixelAreas.deallocate() }
        inParallel(triangles) { part in
            for t in part {
                pixelAreas[t] = 0
                let f = Int(frameOf[t])
                guard f >= 0 else { continue }
                let view = views[f]
                for k in 0..<3 {
                    let q = view.project(P[Int(I[t * 3 + k])])
                    pixels[t * 3 + k] = q.map { SIMD2($0.u, $0.v) } ?? .zero
                }
                let a = pixels[t * 3], b = pixels[t * 3 + 1], c = pixels[t * 3 + 2]
                pixelAreas[t] = abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2
            }
        }
        var framePixels = [Double](repeating: 0, count: frameCount), frameArea = [Double](repeating: 0, count: frameCount)
        for t in 0..<triangles where frameOf[t] >= 0 {
            framePixels[Int(frameOf[t])] += Double(pixelAreas[t])
            frameArea[Int(frameOf[t])] += Double(areas[t])
        }
        let frameDensity: [Float] = (0..<frameCount).map { frameArea[$0] > 0 ? Float((framePixels[$0] / frameArea[$0]).squareRoot()) : 0 }
        let framesUsed = frameArea.filter { $0 > 0 }.count

        // A first guess at how sharp the texture can be, to judge how many texels across a
        // piece of picture will be once it has been shrunk.
        let room = Double(settings.maxPages) * Double(settings.pageSide) * Double(settings.pageSide) * 0.55
        func texelsNeeded(_ density: Float) -> Double {
            var sum = 0.0
            for f in 0..<frameCount where frameArea[f] > 0 {
                let d = Double(min(density, frameDensity[f]))
                sum += frameArea[f] * d * d
            }
            return sum
        }
        var guess = Float.infinity
        if texelsNeeded(.infinity) > room {
            var lowGuess: Float = 1, highGuess = max(frameDensity.max() ?? 1, 2)
            for _ in 0..<24 {
                let middle = (lowGuess * highGuess).squareRoot()
                if texelsNeeded(middle) > room { highGuess = middle } else { lowGuess = middle }
            }
            guess = lowGuess
        }

        // 7. Cut each picture into patches. A piece of picture that the scan uses densely is
        //    kept whole; one that is mostly gaps (background that a closer picture shows
        //    better, or nothing at all) is cut in two across its longer side, again and
        //    again, until the pieces fit closely round what is used or are too small to be
        //    worth cutting. Large pieces mean few joins; close-fitting ones waste little texture.
        var frameStart = [Int](repeating: 0, count: frameCount + 1)
        for t in 0..<triangles where frameOf[t] >= 0 { frameStart[Int(frameOf[t]) + 1] += 1 }
        for f in 0..<frameCount { frameStart[f + 1] += frameStart[f] }
        var byFrame = [Int32](repeating: 0, count: frameStart[frameCount])
        do {
            var next = frameStart
            for t in 0..<triangles where frameOf[t] >= 0 {
                byFrame[next[Int(frameOf[t])]] = Int32(t)
                next[Int(frameOf[t])] += 1
            }
        }
        // Patches are numbered picture by picture, so one picture's pieces sit together.
        var patches: [Patch] = []
        var patchOf = [Int32](repeating: -1, count: triangles)
        var patchPixels: [Double] = [], patchArea: [Double] = []
        let largest = Float(min(1024, settings.pageSide / 2))
        byFrame.withUnsafeMutableBufferPointer { list in
            for f in 0..<frameCount where frameStart[f + 1] > frameStart[f] {
                let shrink = frameDensity[f] > 0 ? min(1, guess / frameDensity[f]) : 1
                var waiting = [(frameStart[f], frameStart[f + 1])]
                while let (from, to) = waiting.popLast() {
                    var patch = Patch(frame: f, minU: .greatestFiniteMagnitude, minV: .greatestFiniteMagnitude,
                                      maxU: -.greatestFiniteMagnitude, maxV: -.greatestFiniteMagnitude)
                    var used = 0.0, surface = 0.0
                    for i in from..<to {
                        let t = Int(list[i])
                        for k in 0..<3 {
                            let p = pixels[t * 3 + k]
                            patch.minU = min(patch.minU, p.x); patch.minV = min(patch.minV, p.y)
                            patch.maxU = max(patch.maxU, p.x); patch.maxV = max(patch.maxV, p.y)
                        }
                        used += Double(pixelAreas[t])
                        surface += Double(areas[t])
                    }
                    let width = patch.maxU - patch.minU, height = patch.maxV - patch.minV
                    let texels = max(width, height) * shrink
                    let wellUsed = Float(used) >= settings.wellUsed * width * height
                    var cut = to
                    if texels > largest || (!wellUsed && texels > settings.smallestPiece && to - from > 4) {
                        // Triangles go to one side or the other by where their middle falls.
                        let across = width >= height
                        let line = across ? (patch.minU + patch.maxU) / 2 : (patch.minV + patch.maxV) / 2
                        var i = from, j = to - 1
                        while i <= j {
                            let t = Int(list[i])
                            let middle = (pixels[t * 3] + pixels[t * 3 + 1] + pixels[t * 3 + 2]) / 3
                            if (across ? middle.x : middle.y) < line {
                                i += 1
                            } else {
                                list.swapAt(i, j)
                                j -= 1
                            }
                        }
                        cut = i
                    }
                    if cut > from, cut < to {
                        waiting.append((cut, to))
                        waiting.append((from, cut))
                        continue
                    }
                    patch.density = surface > 1e-12 ? Float((used / surface).squareRoot()) : 1
                    for i in from..<to { patchOf[Int(list[i])] = Int32(patches.count) }
                    patches.append(patch)
                    patchPixels.append(used)
                    patchArea.append(surface)
                }
            }
        }
        var unseen: [Int32] = []
        for t in 0..<triangles where patchOf[t] < 0 { unseen.append(Int32(t)) }
        guard let layout = pack(&patches, fallbackTriangles: unseen.count, settings: settings) else { return nil }

        var sharpness = 0.0, shown = 0.0
        for index in patches.indices {
            sharpness += patchArea[index] * Double(patches[index].density * patches[index].scale)
            shown += patchPixels[index] * Double(patches[index].scale * patches[index].scale)
        }
        let texelsPerMetre = Float(sharpness / Double(coveredArea))
        let fill = Float(shown / max(1, layout.pages.reduce(0.0) { $0 + Double($1.width * $1.height) }))

        // 8. The skin: drawn vertices and, page by page, the triangles made of them.
        var order = [Int32](repeating: 0, count: triangles - unseen.count)
        do {
            var start = [Int](repeating: 0, count: patches.count + 1)
            for t in 0..<triangles where patchOf[t] >= 0 { start[Int(patchOf[t]) + 1] += 1 }
            for index in patches.indices { start[index + 1] += start[index] }
            for t in 0..<triangles where patchOf[t] >= 0 {
                order[start[Int(patchOf[t])]] = Int32(t)
                start[Int(patchOf[t])] += 1
            }
        }
        var skin = ScanSkin()
        skin.pages = [[UInt32]](repeating: [], count: layout.pages.count)
        skin.sources.reserveCapacity(vertices + unseen.count * 3)
        skin.uvs.reserveCapacity(vertices + unseen.count * 3)
        var lastPatch = [Int32](repeating: -1, count: vertices), lastDrawn = [UInt32](repeating: 0, count: vertices)
        for t32 in order {
            let t = Int(t32), index = Int(patchOf[t])
            let patch = patches[index]
            let size = SIMD2(Float(layout.pages[patch.page].width), Float(layout.pages[patch.page].height))
            let origin = SIMD2(Float(patch.x + padding), Float(patch.y + padding)), corner = SIMD2(patch.minU, patch.minV)
            for k in 0..<3 {
                let source = Int(I[t * 3 + k])
                if lastPatch[source] != Int32(index) {
                    lastPatch[source] = Int32(index)
                    lastDrawn[source] = UInt32(skin.sources.count)
                    skin.sources.append(UInt32(source))
                    skin.uvs.append((origin + (pixels[t * 3 + k] - corner) * patch.scale) / size)
                }
                skin.pages[patch.page].append(lastDrawn[source])
            }
        }
        if !unseen.isEmpty {
            let size = SIMD2(Float(layout.pages[0].width), Float(layout.pages[0].height))
            let perRow = layout.pages[0].width / fallbackCell
            for (slot, t) in unseen.enumerated() {
                let middle = SIMD2(Float((slot % perRow) * fallbackCell) + Float(fallbackCell) / 2,
                                   Float((slot / perRow) * fallbackCell) + Float(fallbackCell) / 2) / size
                for k in 0..<3 {
                    skin.pages[0].append(UInt32(skin.sources.count))
                    skin.sources.append(I[Int(t) * 3 + k])
                    skin.uvs.append(middle)
                }
            }
        }
        progress?(0.6)
        return Plan(patches: patches, pages: layout.pages, skin: skin, unseen: unseen, coverage: coverage,
                    framesUsed: framesUsed, texelsPerMetre: texelsPerMetre, fill: fill)
    }

    /// Runs `body` over 0..<count in pieces, on all cores.
    private static func inParallel(_ count: Int, _ body: @escaping @Sendable (Range<Int>) -> Void) {
        let chunk = 4096
        DispatchQueue.concurrentPerform(iterations: (count + chunk - 1) / chunk) { part in
            body((part * chunk)..<min(count, (part + 1) * chunk))
        }
    }

    /// Reads the picture at a sub-pixel position (values 0...255), clamped to its edges.
    private static func sample(_ image: UnsafePicture, u: Float, v: Float) -> SIMD3<Float> {
        let x = min(Float(image.width - 1), max(0, u - 0.5)), y = min(Float(image.height - 1), max(0, v - 0.5))
        let x0 = Int(x), y0 = Int(y)
        let x1 = min(image.width - 1, x0 + 1), y1 = min(image.height - 1, y0 + 1)
        let fx = x - Float(x0), fy = y - Float(y0)
        func pixel(_ px: Int, _ py: Int) -> SIMD3<Float> {
            let o = (py * image.width + px) * 4
            return SIMD3(Float(image.pointer[o]), Float(image.pointer[o + 1]), Float(image.pointer[o + 2]))
        }
        let top = pixel(x0, y0) * (1 - fx) + pixel(x1, y0) * fx
        let bottom = pixel(x0, y1) * (1 - fx) + pixel(x1, y1) * fx
        return top * (1 - fy) + bottom * fy
    }

    /// Lets parallel loops write to separate texels of one image.
    private struct UnsafeTexels: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<UInt8>
    }

    /// One picture's pixels (RGBA, top row first) for parallel loops to read directly: going
    /// through the array for every pixel makes the loops queue up behind one another.
    private struct UnsafePicture: @unchecked Sendable {
        let pointer: UnsafePointer<UInt8>
        let width: Int
        let height: Int
    }

    /// A fixed-size array whose separate elements parallel loops may each write once.
    private final class UnsafeSlots<Element>: @unchecked Sendable {
        private let storage: UnsafeMutablePointer<Element>
        private let count: Int

        init(count: Int, initial: Element) {
            self.count = count
            storage = .allocate(capacity: max(count, 1))
            storage.initialize(repeating: initial, count: count)
        }

        deinit {
            storage.deinitialize(count: count)
            storage.deallocate()
        }

        subscript(i: Int) -> Element {
            get { storage[i] }
            set { storage[i] = newValue }
        }
    }
}
