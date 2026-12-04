import Foundation
import simd

/// Dimensions of a scanned room, saved next to the model as `room.json`.
/// All lengths are metres, areas square metres.
struct RoomSummary: Codable, Equatable {
    struct Item: Codable, Equatable, Identifiable {
        var id = UUID()
        var label: String
        /// Horizontal extent (the longer one for furniture).
        var width: Float
        var height: Float
        /// Second horizontal extent; nil for flat things such as walls and doors.
        var depth: Float?
        /// For walls: the two ends of the top edge in the model's coordinates, so the length
        /// can be drawn on the 3D model. Optional, so summaries saved before this still load.
        var start: SIMD3<Float>?
        var end: SIMD3<Float>?
    }

    var floorArea: Float?
    var ceilingHeight: Float?
    /// Sum of all wall lengths.
    var wallLength: Float?
    var walls: [Item] = []
    var doors: [Item] = []
    var windows: [Item] = []
    var openings: [Item] = []
    var furniture: [Item] = []

    var isEmpty: Bool {
        floorArea == nil && walls.isEmpty && doors.isEmpty && windows.isEmpty && openings.isEmpty && furniture.isEmpty
    }
}

/// Builds a `RoomSummary` from oriented boxes. Pure maths, independent of RoomPlan, so
/// it can be tested; the RoomPlan adapter only copies values into these inputs.
enum RoomSummarizer {
    enum SurfaceKind { case wall, door, window, opening, floor }

    struct Surface {
        var kind: SurfaceKind
        /// Size of the surface's bounding box along its own local axes.
        var dimensions: SIMD3<Float>
        /// Local-to-world transform (world +Y is up).
        var transform: simd_float4x4
        /// Optional outline in the surface's local coordinates.
        var polygon: [SIMD3<Float>] = []
    }

    struct Object {
        var label: String
        var dimensions: SIMD3<Float>
        var transform: simd_float4x4
    }

    static func summarize(surfaces: [Surface], objects: [Object]) -> RoomSummary {
        var summary = RoomSummary()
        var floorArea: Float = 0
        var sawFloor = false

        for surface in surfaces {
            let box = upright(surface.dimensions, surface.transform)
            switch surface.kind {
            case .wall:
                var wall = RoomSummary.Item(label: "Wall \(summary.walls.count + 1)", width: box.width, height: box.height)
                let top = topEdge(surface.dimensions, surface.transform)
                wall.start = top.start
                wall.end = top.end
                summary.walls.append(wall)
            case .door:
                summary.doors.append(.init(label: "Door \(summary.doors.count + 1)", width: box.width, height: box.height))
            case .window:
                summary.windows.append(.init(label: "Window \(summary.windows.count + 1)", width: box.width, height: box.height))
            case .opening:
                summary.openings.append(.init(label: "Opening \(summary.openings.count + 1)", width: box.width, height: box.height))
            case .floor:
                sawFloor = true
                let outlined = polygonArea(surface.polygon)
                // Without an outline, a floor is a thin slab: its two largest extents are
                // its footprint, however its local axes happen to be oriented.
                let extents = [abs(surface.dimensions.x), abs(surface.dimensions.y), abs(surface.dimensions.z)].sorted(by: >)
                floorArea += outlined > 0 ? outlined : extents[0] * extents[1]
            }
        }

        var counts: [String: Int] = [:]
        for object in objects {
            let box = upright(object.dimensions, object.transform)
            counts[object.label, default: 0] += 1
            summary.furniture.append(.init(label: object.label, width: box.width, height: box.height, depth: box.depth))
        }
        // Number repeated furniture ("Chair 1", "Chair 2") but leave unique pieces plain.
        var seen: [String: Int] = [:]
        for i in summary.furniture.indices {
            let label = summary.furniture[i].label
            guard (counts[label] ?? 0) > 1 else { continue }
            seen[label, default: 0] += 1
            summary.furniture[i].label = "\(label) \(seen[label]!)"
        }

        if sawFloor, floorArea > 0 { summary.floorArea = floorArea }
        if !summary.walls.isEmpty {
            summary.ceilingHeight = summary.walls.map(\.height).max()
            summary.wallLength = summary.walls.reduce(0) { $0 + $1.width }
        }
        return summary
    }

    /// Sorts a box's three extents into height (the axis pointing most nearly up in the
    /// world) and the two horizontal extents, larger first. This avoids relying on which
    /// local axis a framework happens to call "width".
    static func upright(_ dimensions: SIMD3<Float>, _ transform: simd_float4x4) -> (width: Float, height: Float, depth: Float) {
        let columns = [transform.columns.0, transform.columns.1, transform.columns.2]
        var upAxis = 1
        var best: Float = -1
        for i in 0..<3 {
            let axis = SIMD3<Float>(columns[i].x, columns[i].y, columns[i].z)
            let length = simd_length(axis)
            let upness = length > 0 ? abs(axis.y) / length : 0
            if upness > best {
                best = upness
                upAxis = i
            }
        }
        let size = SIMD3<Float>(abs(dimensions.x), abs(dimensions.y), abs(dimensions.z))
        let others = (0..<3).filter { $0 != upAxis }.map { size[$0] }.sorted(by: >)
        return (others[0], size[upAxis], others[1])
    }

    /// The two ends of an upright surface's top edge in world space: along whichever
    /// horizontal local axis is longer, at the height of the surface's top.
    static func topEdge(_ dimensions: SIMD3<Float>, _ transform: simd_float4x4) -> (start: SIMD3<Float>, end: SIMD3<Float>) {
        let columns = [transform.columns.0, transform.columns.1, transform.columns.2]
        let axes = columns.map { SIMD3<Float>($0.x, $0.y, $0.z) }
        let size = [abs(dimensions.x), abs(dimensions.y), abs(dimensions.z)]
        var upAxis = 1
        var best: Float = -1
        for i in 0..<3 {
            let length = simd_length(axes[i])
            let upness = length > 0 ? abs(axes[i].y) / length : 0
            if upness > best {
                best = upness
                upAxis = i
            }
        }
        let others = (0..<3).filter { $0 != upAxis }
        let along = size[others[0]] >= size[others[1]] ? others[0] : others[1]
        let length = simd_length(axes[along])
        let direction = length > 0 ? axes[along] / length : SIMD3<Float>(1, 0, 0)
        var centre = SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
        centre.y += size[upAxis] / 2
        return (centre - direction * size[along] / 2, centre + direction * size[along] / 2)
    }

    /// Area of a planar polygon in 3D, whichever plane it lies in.
    static func polygonArea(_ corners: [SIMD3<Float>]) -> Float {
        guard corners.count >= 3 else { return 0 }
        var sum = SIMD3<Float>.zero
        for i in corners.indices {
            sum += simd_cross(corners[i], corners[(i + 1) % corners.count])
        }
        return simd_length(sum) / 2
    }
}
