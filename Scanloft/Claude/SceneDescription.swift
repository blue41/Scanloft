import Foundation
import simd

/// A coarse map of what stands on the floor of a scan, seen from above. It lets Claude
/// reason about where scanned walls and furniture are without being sent the 3D model.
struct FloorPlan: Equatable {
    enum Cell: Equatable { case unscanned, clear, occupied }

    var originX: Float
    var originZ: Float
    var cellSize: Float
    var columns: Int
    var rows: Int
    var cells: [Cell]

    /// The most cells along one side; larger scans get bigger cells.
    static let maxCells = 48
    /// Geometry between these heights above the floor counts as standing on it. Lower is the
    /// floor itself (and scan noise); higher is a ceiling or lamp nothing would bump into.
    static let obstacleHeights: ClosedRange<Float> = 0.12...2.0

    init?(mesh: MeshData, bounds: MeshData.Bounds) {
        let extent = max(bounds.size.x, bounds.size.z)
        guard extent > 0.3, mesh.indices.count >= 3 else { return nil }
        cellSize = max(0.1, (extent / Float(Self.maxCells) * 20).rounded(.up) / 20)
        originX = bounds.min.x
        originZ = bounds.min.z
        columns = max(1, Int((bounds.size.x / cellSize).rounded(.up)))
        rows = max(1, Int((bounds.size.z / cellSize).rounded(.up)))
        cells = [Cell](repeating: .unscanned, count: columns * rows)
        let floor = bounds.min.y

        func mark(_ p: SIMD3<Float>) {
            let c = min(columns - 1, max(0, Int((p.x - originX) / cellSize)))
            let r = min(rows - 1, max(0, Int((p.z - originZ) / cellSize)))
            let height = p.y - floor
            if Self.obstacleHeights.contains(height) {
                cells[r * columns + c] = .occupied
            } else if height < Self.obstacleHeights.lowerBound, cells[r * columns + c] == .unscanned {
                cells[r * columns + c] = .clear
            }
        }
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = mesh.positions[Int(mesh.indices[t])], b = mesh.positions[Int(mesh.indices[t + 1])], c = mesh.positions[Int(mesh.indices[t + 2])]
            // Sample across the triangle finely enough that no cell under it is skipped.
            let longest = max(simd_distance(a, b), simd_distance(b, c), simd_distance(c, a))
            let steps = min(64, max(1, Int((longest / (cellSize / 2)).rounded(.up))))
            for i in 0...steps { for j in 0...(steps - i) {
                let u = Float(i) / Float(steps), v = Float(j) / Float(steps)
                mark(a + (b - a) * u + (c - a) * v)
            } }
        }
    }

    func cell(_ column: Int, _ row: Int) -> Cell { cells[row * columns + column] }

    /// The share of a footprint's cells that already have something standing in them.
    func occupiedShare(under corners: [SIMD2<Float>]) -> Float {
        var inside = 0, occupied = 0
        for r in 0..<rows { for c in 0..<columns {
            let centre = SIMD2(originX + (Float(c) + 0.5) * cellSize, originZ + (Float(r) + 0.5) * cellSize)
            guard Footprint.contains(corners, centre) else { continue }
            inside += 1
            if cell(c, r) == .occupied { occupied += 1 }
        } }
        return inside == 0 ? 0 : Float(occupied) / Float(inside)
    }

    /// The plan as text: one character per cell, back row first.
    var text: String {
        var lines = [
            "Floor plan from above, one character per \(Self.cm(cellSize)) cm square: '#' something stands there (wall or furniture), '.' clear floor, ' ' not scanned.",
            "Columns run left to right starting at x = \(Self.cm(originX)) cm. Each row is labelled with the z of its back edge.",
        ]
        for r in 0..<rows {
            let label = String(format: "z=%5d ", Self.cm(originZ + Float(r) * cellSize))
            lines.append(label + "|" + (0..<columns).map { c -> String in
                switch cell(c, r) { case .occupied: return "#"; case .clear: return "."; case .unscanned: return " " }
            }.joined() + "|")
        }
        return lines.joined(separator: "\n")
    }

    static func cm(_ metres: Float) -> Int { Int((metres * 100).rounded()) }
}

/// The patch of floor an item covers.
enum Footprint {
    /// Corners of an item's base, in order round the rectangle, as (x, z).
    static func corners(of item: PlacedItem) -> [SIMD2<Float>] {
        let c = item.corners
        return [c[0], c[1], c[3], c[2]].map { SIMD2($0.x, $0.z) }
    }

    static func contains(_ corners: [SIMD2<Float>], _ p: SIMD2<Float>) -> Bool {
        var sign: Float = 0
        for i in 0..<corners.count {
            let a = corners[i], b = corners[(i + 1) % corners.count]
            let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            if abs(cross) < 1e-7 { continue }
            if sign == 0 { sign = cross } else if (cross > 0) != (sign > 0) { return false }
        }
        return true
    }

    /// Whether two rectangles overlap by more than a sliver (separating-axis test).
    static func overlap(_ a: [SIMD2<Float>], _ b: [SIMD2<Float>], slack: Float = 0.005) -> Bool {
        for shape in [a, b] {
            for i in 0..<shape.count {
                let edge = shape[(i + 1) % shape.count] - shape[i]
                let axis = simd_normalize(SIMD2(-edge.y, edge.x))
                let pa = a.map { simd_dot($0, axis) }, pb = b.map { simd_dot($0, axis) }
                if pa.max()! <= pb.min()! + slack || pb.max()! <= pa.min()! + slack { return false }
            }
        }
        return true
    }
}

/// Everything about a capture that Claude is told, as plain text. Lengths are whole
/// centimetres so the same numbers can be used for tool calls.
struct SceneContext {
    var name: String
    var bounds: MeshData.Bounds?
    var room: RoomSummary?
    var plan: FloorPlan?
    var annotations: CaptureAnnotations
    var imperial: Bool

    /// - Parameter number: the number Claude knows each item by.
    func text(number: (UUID) -> Int) -> String {
        let cm = FloorPlan.cm
        var lines = ["Capture: \(name)"]
        lines.append("The user reads lengths in \(imperial ? "feet and inches" : "metric units"); the numbers here and in tool calls are always centimetres.")
        if let bounds {
            lines.append("Scanned area: x from \(cm(bounds.min.x)) to \(cm(bounds.max.x)) (left to right), z from \(cm(bounds.min.z)) to \(cm(bounds.max.z)) (back to front), floor at height 0, tallest point \(cm(bounds.size.y)).")
        }
        if let room, !room.isEmpty {
            if let area = room.floorArea { lines.append(String(format: "Floor area: %.2f m². ", area) + (room.ceilingHeight.map { "Ceiling height: \(cm($0))." } ?? "")) }
            for wall in room.walls {
                var line = "\(wall.label): \(cm(wall.width)) long, \(cm(wall.height)) high"
                if let a = wall.start, let b = wall.end { line += ", from (x \(cm(a.x)), z \(cm(a.z))) to (x \(cm(b.x)), z \(cm(b.z)))" }
                lines.append(line)
            }
            for (title, items) in [("Door", room.doors), ("Window", room.windows), ("Opening", room.openings)] where !items.isEmpty {
                lines.append("\(title)s: " + items.map { "\(cm($0.width)) wide × \(cm($0.height)) high" }.joined(separator: "; "))
            }
            if !room.furniture.isEmpty {
                lines.append("Furniture found in the scan (sizes only; see the floor plan for where things stand): "
                    + room.furniture.map { "\($0.label) \(cm($0.width)) × \($0.depth.map { "\(cm($0)) × " } ?? "")\(cm($0.height))" }.joined(separator: "; "))
            }
        }
        if annotations.items.isEmpty {
            lines.append("Items placed by the user or you: none yet.")
        } else {
            lines.append("Items placed by the user or you (width × depth × height, centre of base, turn):")
            for item in annotations.items {
                let turn = Int((item.yaw * 180 / .pi).rounded())
                lines.append("  item \(number(item.id)): \"\(item.name)\"\(item.photo == nil ? "" : " (made from a photo)") \(cm(item.size.x)) × \(cm(item.size.z)) × \(cm(item.size.y)), at x \(cm(item.position.x)), z \(cm(item.position.z)), turned \(turn)°")
            }
        }
        if !annotations.measurements.isEmpty {
            lines.append("Measurements the user took: " + annotations.measurements.map { "\(cm($0.length))" }.joined(separator: ", ") + ".")
        }
        if let plan { lines.append(plan.text) }
        return lines.joined(separator: "\n")
    }
}
