import Foundation

/// A plain 8-bit RGBA picture; row 0 is the top. Colour is not premultiplied by alpha.
struct RGBAImage: Equatable {
    var width: Int
    var height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(width >= 1 && height >= 1 && pixels.count == width * height * 4)
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init(width: Int, height: Int, fill: (UInt8, UInt8, UInt8, UInt8)) {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<width * height {
            pixels[i * 4] = fill.0; pixels[i * 4 + 1] = fill.1; pixels[i * 4 + 2] = fill.2; pixels[i * 4 + 3] = fill.3
        }
        self.init(width: width, height: height, pixels: pixels)
    }

    func cropped(x: Int, y: Int, width w: Int, height h: Int) -> RGBAImage {
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for row in 0..<h {
            let from = ((y + row) * width + x) * 4
            out.replaceSubrange(row * w * 4..<(row + 1) * w * 4, with: pixels[from..<from + w * 4])
        }
        return RGBAImage(width: w, height: h, pixels: out)
    }
}

/// Which pixels of a picture belong to the object in it. Same layout as the picture it describes.
struct PixelMask: Equatable {
    var width: Int
    var height: Int
    var filled: [Bool]

    var coverage: Double { Double(filled.reduce(0) { $0 + ($1 ? 1 : 0) }) / Double(max(filled.count, 1)) }

    /// A cut-out is only worth using when it leaves a real object and removes a real background.
    var isUsable: Bool { coverage >= 0.02 && coverage <= 0.97 }

    /// The smallest rectangle holding every filled pixel.
    var extent: (x: Int, y: Int, width: Int, height: Int)? {
        var x0 = width, x1 = -1, y0 = height, y1 = -1
        for y in 0..<height { for x in 0..<width where filled[y * width + x] {
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        } }
        return x1 < 0 ? nil : (x0, y0, x1 - x0 + 1, y1 - y0 + 1)
    }

    func cropped(x: Int, y: Int, width w: Int, height h: Int) -> PixelMask {
        var out = [Bool](repeating: false, count: w * h)
        for row in 0..<h { for column in 0..<w { out[row * w + column] = filled[(y + row) * width + x + column] } }
        return PixelMask(width: w, height: h, filled: out)
    }

    /// Shrinks the mask by one pixel all round. The outermost ring of a cut-out is usually a
    /// blend of object and background, so colours are taken from inside it.
    func eroded() -> PixelMask {
        var out = filled
        for y in 0..<height { for x in 0..<width where filled[y * width + x] {
            let inside = x > 0 && y > 0 && x < width - 1 && y < height - 1
            out[y * width + x] = inside && filled[y * width + x - 1] && filled[y * width + x + 1]
                && filled[(y - 1) * width + x] && filled[(y + 1) * width + x]
        } }
        return PixelMask(width: width, height: height, filled: out)
    }

    /// Drops stray specks: any separate patch much smaller than the biggest one.
    func removingSpecks(smallerThan fraction: Double = 0.03) -> PixelMask {
        var label = [Int32](repeating: -1, count: filled.count)
        var sizes: [Int] = []
        var stack: [Int] = []
        for start in 0..<filled.count where filled[start] && label[start] < 0 {
            let id = Int32(sizes.count)
            var size = 0
            label[start] = id
            stack.append(start)
            while let i = stack.popLast() {
                size += 1
                let x = i % width, y = i / width
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < width && ny < height {
                    let n = ny * width + nx
                    if filled[n], label[n] < 0 { label[n] = id; stack.append(n) }
                }
            }
            sizes.append(size)
        }
        guard let largest = sizes.max() else { return self }
        let keep = sizes.map { Double($0) >= Double(largest) * fraction }
        return PixelMask(width: width, height: height, filled: label.map { $0 >= 0 && keep[Int($0)] })
    }

    /// Reduces the mask to a coarse outline, at most `maxCells` along the longer side.
    /// A cell is filled when at least half of the pixels under it are.
    func shape(maxCells: Int = PhotoShape.maxCells) -> PhotoShape {
        let longest = max(width, height)
        let columns = max(1, min(width, Int((Double(width) / Double(longest) * Double(maxCells)).rounded())))
        let rows = max(1, min(height, Int((Double(height) / Double(longest) * Double(maxCells)).rounded())))
        var cells = [Bool](repeating: false, count: columns * rows)
        for r in 0..<rows {
            let y0 = r * height / rows, y1 = max(y0 + 1, (r + 1) * height / rows)
            for c in 0..<columns {
                let x0 = c * width / columns, x1 = max(x0 + 1, (c + 1) * width / columns)
                var count = 0
                for y in y0..<y1 { for x in x0..<x1 where filled[y * width + x] { count += 1 } }
                cells[r * columns + c] = count * 2 >= (x1 - x0) * (y1 - y0)
            }
        }
        if !cells.contains(true) { return .whole }
        return PhotoShape(columns: columns, rows: rows, cells: cells)
    }
}

/// Separates an object from its background without any machine learning. Used when the
/// picture already has transparency, and as the fallback where Apple's subject detection
/// is unavailable or finds nothing.
enum Cutout {
    /// Uses the picture's own transparency (a PNG that was already cut out).
    static func alphaMask(_ image: RGBAImage) -> PixelMask? {
        var transparent = 0
        var filled = [Bool](repeating: false, count: image.width * image.height)
        for i in 0..<filled.count {
            filled[i] = image.pixels[i * 4 + 3] >= 128
            if !filled[i] { transparent += 1 }
        }
        guard Double(transparent) >= Double(filled.count) * 0.01 else { return nil }
        return PixelMask(width: image.width, height: image.height, filled: filled)
    }

    /// Removes a plain backdrop (a wall, a sheet, a product-photo background) by spreading in
    /// from the picture's edges across pixels that look like the edge colour. Returns nil when
    /// the edges are not one plain colour, because then there is no safe guess.
    static func plainBackgroundMask(_ image: RGBAImage, tolerance: Int = 56, step: Int = 14) -> PixelMask? {
        let w = image.width, h = image.height
        guard w >= 4, h >= 4 else { return nil }
        var border: [Int] = []
        for x in 0..<w { border.append(x); border.append((h - 1) * w + x) }
        for y in 1..<(h - 1) { border.append(y * w); border.append(y * w + w - 1) }

        func channel(_ i: Int, _ k: Int) -> Int { Int(image.pixels[i * 4 + k]) }
        var median = [0, 0, 0]
        for k in 0..<3 { median[k] = border.map { channel($0, k) }.sorted()[border.count / 2] }
        func distanceToBackdrop(_ i: Int) -> Int {
            max(abs(channel(i, 0) - median[0]), abs(channel(i, 1) - median[1]), abs(channel(i, 2) - median[2]))
        }
        let plain = border.filter { distanceToBackdrop($0) <= tolerance }
        guard Double(plain.count) >= Double(border.count) * 0.7 else { return nil }

        var background = [Bool](repeating: false, count: w * h)
        var queue = plain
        for i in plain { background[i] = true }
        var head = 0
        while head < queue.count {
            let i = queue[head]
            head += 1
            let x = i % w, y = i / w
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < w && ny < h {
                let n = ny * w + nx
                guard !background[n], distanceToBackdrop(n) <= tolerance else { continue }
                // Follow soft shadows and gradients, but stop at a sharp change.
                let jump = max(abs(channel(n, 0) - channel(i, 0)), abs(channel(n, 1) - channel(i, 1)), abs(channel(n, 2) - channel(i, 2)))
                guard jump <= step else { continue }
                background[n] = true
                queue.append(n)
            }
        }
        // An object photographed against a backdrop sits inside the frame. If what is left
        // runs along much of the picture's edge, this was a textured scene, not a backdrop.
        let touching = border.filter { !background[$0] }.count
        guard Double(touching) <= Double(border.count) * maxEdgeContact else { return nil }
        return PixelMask(width: w, height: h, filled: background.map { !$0 })
    }

    /// The largest share of the picture's edge the object may touch for a backdrop cut-out to be trusted.
    static let maxEdgeContact = 0.12

    /// Spreads the object's edge colours a few pixels outward, so the cut edge of the solid
    /// never shows a fringe of the old background.
    static func bleed(_ image: inout RGBAImage, mask: PixelMask, passes: Int = 6) {
        let w = image.width, h = image.height
        var known = mask.filled
        for _ in 0..<passes {
            var next = known
            var changed = false
            for y in 0..<h { for x in 0..<w where !known[y * w + x] {
                var sum = (0, 0, 0), count = 0
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < w && ny < h && known[ny * w + nx] {
                    let n = (ny * w + nx) * 4
                    sum.0 += Int(image.pixels[n]); sum.1 += Int(image.pixels[n + 1]); sum.2 += Int(image.pixels[n + 2])
                    count += 1
                }
                guard count > 0 else { continue }
                let i = (y * w + x) * 4
                image.pixels[i] = UInt8(sum.0 / count); image.pixels[i + 1] = UInt8(sum.1 / count); image.pixels[i + 2] = UInt8(sum.2 / count)
                next[y * w + x] = true
                changed = true
            } }
            known = next
            if !changed { break }
        }
    }
}
