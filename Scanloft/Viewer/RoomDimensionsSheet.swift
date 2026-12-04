import SwiftUI

/// Lists the dimensions RoomPlan measured for a room capture.
struct RoomDimensionsSheet: View {
    let summary: RoomSummary
    let imperial: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Room") {
                    if let area = summary.floorArea {
                        row("Floor area", LengthFormat.area(area, imperial: imperial))
                    }
                    if let height = summary.ceilingHeight {
                        row("Ceiling height", LengthFormat.string(height, imperial: imperial))
                    }
                    if let length = summary.wallLength {
                        row("Total wall length", LengthFormat.string(length, imperial: imperial))
                    }
                }
                group("Walls", summary.walls, hint: "length × height")
                group("Doors", summary.doors, hint: "width × height")
                group("Windows", summary.windows, hint: "width × height")
                group("Openings", summary.openings, hint: "width × height")
                group("Furniture", summary.furniture, hint: "width × depth × height")
            }
            .navigationTitle("Room Dimensions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ items: [RoomSummary.Item], hint: String) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    row(item.label, Self.size(item, imperial: imperial))
                }
            } header: {
                Text(title)
            } footer: {
                Text(hint)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    static func size(_ item: RoomSummary.Item, imperial: Bool) -> String {
        var parts = [item.width]
        if let depth = item.depth { parts.append(depth) }
        parts.append(item.height)
        return parts.map { LengthFormat.string($0, imperial: imperial) }.joined(separator: " × ")
    }
}
