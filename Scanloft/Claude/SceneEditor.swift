import Foundation
import simd

/// The changes Claude may make to a scene, and the checks on each one. Claude can read the
/// scene and add or move items; it cannot delete anything.
struct SceneEditor {
    /// Tool definitions sent with every request of a conversation. They must not change
    /// while a conversation is running. Every number is a whole number of centimetres or
    /// degrees, so nothing is altered when a reply is sent back.
    static let tools: [[String: Any]] = [
        tool("get_scene",
             "Read the current scene: the scanned area, walls, a floor plan showing where scanned walls and furniture stand, and every placed item with its number, size and position. Call this before placing or moving anything if you have not seen the scene in this conversation or it may have changed.",
             properties: [:]),
        tool("add_box_item",
             "Place a new box in the scene standing on the floor, to stand in for a real object of known size (furniture, an appliance, a crate). Use real-world sizes. The result reports where it ended up and whether it overlaps anything, so check it and move the item if needed.",
             properties: [
                "name": ["type": "string", "description": "Short name shown on the item, such as \"Sofa\"."],
                "width_cm": integer("Size along the item's own left-right axis, in centimetres."),
                "depth_cm": integer("Size front to back, in centimetres."),
                "height_cm": integer("Height, in centimetres."),
                "x_cm": integer("x of the centre of the item's base, in centimetres (x grows to the right)."),
                "z_cm": integer("z of the centre of the item's base, in centimetres (z grows toward the front)."),
                "turn_deg": integer("Turn about the vertical axis in degrees, counter-clockwise seen from above. 0 means the item's front faces the front of the scene; 90 turns its width to run front to back."),
             ]),
        tool("move_item",
             "Move or turn an item that is already placed, by its number from the scene. Works for boxes and for items made from a photo. The result reports the new position and any overlap.",
             properties: [
                "item": integer("The item's number, as listed by get_scene or returned when it was added."),
                "x_cm": integer("New x of the centre of the item's base, in centimetres."),
                "z_cm": integer("New z of the centre of the item's base, in centimetres."),
                "turn_deg": integer("New turn in degrees, counter-clockwise seen from above."),
             ]),
    ]

    private static func integer(_ description: String) -> [String: Any] { ["type": "integer", "description": description] }

    private static func tool(_ name: String, _ description: String, properties: [String: Any]) -> [String: Any] {
        ["name": name, "description": description, "strict": true,
         "input_schema": ["type": "object", "properties": properties, "required": properties.keys.sorted(), "additionalProperties": false] as [String: Any]]
    }

    static let maxItems = 60
    /// The same limits as the Add item sheet: one millimetre to a hundred metres.
    static let sizeRange = 1...10_000

    struct Outcome {
        var annotations: CaptureAnnotations
        /// What Claude is told.
        var result: String
        var isError = false
        /// A line for the chat, when something in the scene changed.
        var summary: String?
    }

    var context: SceneContext
    /// Numbers Claude knows items by. They stay the same for a whole conversation.
    private(set) var numbers: [UUID: Int] = [:]

    init(context: SceneContext, numbers: [UUID: Int] = [:]) {
        self.context = context
        self.numbers = numbers
        assignNumbers()
    }

    private mutating func assignNumbers() {
        for item in context.annotations.items where numbers[item.id] == nil {
            numbers[item.id] = (numbers.values.max() ?? 0) + 1
        }
    }

    var sceneText: String {
        let numbers = numbers
        return context.text { numbers[$0] ?? 0 }
    }

    /// Runs one tool call. Anything out of range is refused with a message Claude can act on.
    mutating func run(tool name: String, input: [String: Any]) -> Outcome {
        func int(_ key: String) -> Int? { (input[key] as? NSNumber)?.intValue }
        func failure(_ message: String) -> Outcome { Outcome(annotations: context.annotations, result: message, isError: true) }

        switch name {
        case "get_scene":
            return Outcome(annotations: context.annotations, result: sceneText)

        case "add_box_item":
            guard let w = int("width_cm"), let d = int("depth_cm"), let h = int("height_cm"),
                  let x = int("x_cm"), let z = int("z_cm"), let turn = int("turn_deg") else { return failure("Missing a number.") }
            guard [w, d, h].allSatisfy(Self.sizeRange.contains) else { return failure("Each size must be between 1 and 10000 cm.") }
            guard context.annotations.items.count < Self.maxItems else { return failure("The scene already has \(Self.maxItems) items, which is the most it can hold.") }
            guard let position = position(x: x, z: z) else { return failure(rangeMessage) }
            let trimmed = (input["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let item = PlacedItem(name: trimmed.isEmpty ? "Item" : String(trimmed.prefix(40)),
                                  size: SIMD3(Float(w), Float(h), Float(d)) / 100, position: position, yaw: Float(turn) * .pi / 180)
            context.annotations.items.append(item)
            assignNumbers()
            return Outcome(annotations: context.annotations,
                           result: "Added as item \(numbers[item.id] ?? 0). " + placementReport(for: item),
                           summary: "Added \(item.name), \(w) × \(d) × \(h) cm")

        case "move_item":
            guard let number = int("item"), let x = int("x_cm"), let z = int("z_cm"), let turn = int("turn_deg") else { return failure("Missing a number.") }
            guard let id = numbers.first(where: { $0.value == number })?.key,
                  let index = context.annotations.items.firstIndex(where: { $0.id == id }) else {
                return failure("There is no item \(number). Call get_scene for the current list.")
            }
            guard let position = position(x: x, z: z) else { return failure(rangeMessage) }
            context.annotations.items[index].position = position
            context.annotations.items[index].yaw = Float(turn) * .pi / 180
            let item = context.annotations.items[index]
            return Outcome(annotations: context.annotations, result: "Moved item \(number). " + placementReport(for: item),
                           summary: "Moved \(item.name)")

        default:
            return failure("Unknown tool \(name).")
        }
    }

    // MARK: Placement

    /// How far outside the scanned area an item's centre may sit.
    private static let margin: Float = 1

    private var rangeMessage: String {
        guard let b = context.bounds else { return "That position is too far away." }
        let cm = FloorPlan.cm
        return "That position is outside the scene. x must be between \(cm(b.min.x - Self.margin)) and \(cm(b.max.x + Self.margin)), z between \(cm(b.min.z - Self.margin)) and \(cm(b.max.z + Self.margin))."
    }

    private func position(x: Int, z: Int) -> SIMD3<Float>? {
        let p = SIMD3(Float(x) / 100, context.bounds?.min.y ?? 0, Float(z) / 100)
        if let b = context.bounds {
            guard p.x >= b.min.x - Self.margin, p.x <= b.max.x + Self.margin, p.z >= b.min.z - Self.margin, p.z <= b.max.z + Self.margin else { return nil }
        } else {
            guard abs(p.x) <= 100, abs(p.z) <= 100 else { return nil }
        }
        return p
    }

    /// Tells Claude what the placement touches, so it can correct itself without a picture.
    private func placementReport(for item: PlacedItem) -> String {
        let cm = FloorPlan.cm
        let footprint = Footprint.corners(of: item)
        var notes = ["Centre of base at x \(cm(item.position.x)), z \(cm(item.position.z)); it covers x \(cm(footprint.map(\.x).min()!)) to \(cm(footprint.map(\.x).max()!)), z \(cm(footprint.map(\.y).min()!)) to \(cm(footprint.map(\.y).max()!))."]
        if let b = context.bounds, footprint.contains(where: { $0.x < b.min.x - 0.01 || $0.x > b.max.x + 0.01 || $0.y < b.min.z - 0.01 || $0.y > b.max.z + 0.01 }) {
            notes.append("Part of it lies outside the scanned area.")
        }
        let touching = context.annotations.items.filter { $0.id != item.id && Footprint.overlap(Footprint.corners(of: $0), footprint) }
        if !touching.isEmpty {
            notes.append("It overlaps " + touching.map { "item \(numbers[$0.id] ?? 0) (\($0.name))" }.joined(separator: ", ") + ".")
        }
        if let plan = context.plan {
            let share = plan.occupiedShare(under: footprint)
            if share >= 0.1 { notes.append("About \(Int((share * 100).rounded()))% of the floor under it already has a scanned wall or object on it.") }
        }
        if notes.count == 1 { notes.append("It overlaps nothing.") }
        if let b = context.bounds, item.size.y > b.size.y + 0.01 { notes.append("It is taller than the scanned space.") }
        return notes.joined(separator: " ")
    }
}
