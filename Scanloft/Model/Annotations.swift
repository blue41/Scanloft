import Foundation
import simd

/// A ruler measurement saved with a capture: two points on the model, in model space (metres).
struct SavedMeasurement: Codable, Equatable, Identifiable {
    var id = UUID()
    var a: SIMD3<Float>
    var b: SIMD3<Float>

    var length: Float { simd_distance(a, b) }
}

/// Something the user placed in the scene to stand in for a real object of known size:
/// a plain box, or a solid made from a photo of the object.
struct PlacedItem: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    /// Width (x), height (y) and depth (z) in metres.
    var size: SIMD3<Float>
    /// Centre of the item's base, in model space.
    var position: SIMD3<Float>
    /// Rotation about the vertical axis, in radians.
    var yaw: Float = 0
    /// The outline cut from a photo, when the item was made from one. The photo itself is
    /// stored beside the annotations (see `CaptureLayout.itemPhotoURL`). Optional so files
    /// written before photo items existed still load.
    var photo: PhotoShape?

    /// The eight corners in model space. Bit 0 of the index selects +x, bit 1 +z, bit 2 the top.
    var corners: [SIMD3<Float>] {
        let c = cos(yaw), s = sin(yaw)
        return (0..<8).map { i in
            let x = (i & 1 == 0 ? -0.5 : 0.5) * size.x
            let z = (i & 2 == 0 ? -0.5 : 0.5) * size.z
            let y: Float = i & 4 == 0 ? 0 : size.y
            return position + SIMD3(x * c + z * s, y, -x * s + z * c)
        }
    }
}

/// Everything the user has added on top of a capture. Stored beside the model as
/// `annotations.json`, so the library index never changes shape.
struct CaptureAnnotations: Codable, Equatable {
    var measurements: [SavedMeasurement] = []
    var items: [PlacedItem] = []

    var isEmpty: Bool { measurements.isEmpty && items.isEmpty }
}

/// The lines and labels to draw over a model. Built in one place and consumed by both the
/// in-app viewer and the web viewer, so the two always show the same measurements.
struct AnnotationSet: Equatable, Encodable {
    enum Kind: String, Encodable {
        case bounds, measurement, wall, item
    }

    struct Line: Equatable, Encodable {
        var kind: Kind
        var a: SIMD3<Float>
        var b: SIMD3<Float>
    }

    struct Label: Equatable, Encodable {
        var kind: Kind
        var position: SIMD3<Float>
        /// A length in metres to show, formatted by whoever draws it...
        var length: Float?
        /// ...or fixed text, such as an item's name.
        var text: String?
        /// The line this label describes, so it can be hidden when that line is tiny on screen.
        var a: SIMD3<Float>?
        var b: SIMD3<Float>?
    }

    var lines: [Line] = []
    var labels: [Label] = []
}

enum AnnotationLayout {
    /// Pairs of corner indices forming a box's twelve edges (corners indexed as in `PlacedItem.corners`).
    static let boxEdges: [(Int, Int)] = [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)]

    /// How far outside the model a room wall may sit and still be drawn on it.
    static let wallTolerance: Float = 0.3

    /// - Parameter showDimensions: draws the model's overall width/height/depth and, for room
    ///   scans, each wall's length. Saved measurements and items are always drawn.
    static func build(bounds: MeshData.Bounds?, annotations: CaptureAnnotations, room: RoomSummary?,
                      showDimensions: Bool) -> AnnotationSet {
        var set = AnnotationSet()

        if showDimensions, let bounds, simd_length(bounds.size) > 0 {
            let corners = (0..<8).map { i in
                SIMD3<Float>(i & 1 == 0 ? bounds.min.x : bounds.max.x, i & 4 == 0 ? bounds.min.y : bounds.max.y,
                             i & 2 == 0 ? bounds.min.z : bounds.max.z)
            }
            for (i, j) in boxEdges { set.lines.append(.init(kind: .bounds, a: corners[i], b: corners[j])) }
            // Width along the front-bottom edge, depth along the right-bottom edge, height up the front-left edge.
            for (i, j) in [(2, 3), (1, 3), (2, 6)] {
                set.labels.append(dimension(.bounds, corners[i], corners[j]))
            }
        }

        if showDimensions, let bounds, let room {
            let lo = bounds.min - SIMD3(repeating: wallTolerance), hi = bounds.max + SIMD3(repeating: wallTolerance)
            func inside(_ p: SIMD3<Float>) -> Bool { all(p .>= lo) && all(p .<= hi) }
            for wall in room.walls {
                // Only draw a wall on the model when its recorded position actually lies on the model.
                guard let start = wall.start, let end = wall.end, inside(start), inside(end) else { continue }
                set.lines.append(.init(kind: .wall, a: start, b: end))
                set.labels.append(.init(kind: .wall, position: (start + end) / 2, length: wall.width, text: nil, a: start, b: end))
            }
        }

        for measurement in annotations.measurements {
            set.lines.append(.init(kind: .measurement, a: measurement.a, b: measurement.b))
            set.labels.append(dimension(.measurement, measurement.a, measurement.b))
        }

        for item in annotations.items {
            let corners = item.corners
            for (i, j) in boxEdges { set.lines.append(.init(kind: .item, a: corners[i], b: corners[j])) }
            // Width and depth along the top, height up one vertical edge.
            for (i, j) in [(6, 7), (5, 7), (2, 6)] {
                set.labels.append(dimension(.item, corners[i], corners[j]))
            }
            let top = (corners[4] + corners[7]) / 2
            set.labels.append(.init(kind: .item, position: top, length: nil, text: item.name, a: nil, b: nil))
        }
        return set
    }

    private static func dimension(_ kind: AnnotationSet.Kind, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> AnnotationSet.Label {
        .init(kind: kind, position: (a + b) / 2, length: simd_distance(a, b), text: nil, a: a, b: b)
    }
}
