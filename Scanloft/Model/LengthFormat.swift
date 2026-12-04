import Foundation

/// Formats lengths stored in metres for display.
enum LengthFormat {
    static func string(_ metres: Float, imperial: Bool) -> String {
        guard metres.isFinite else { return "–" }
        if imperial {
            let inches = Double(metres) * 39.3700787
            if inches < 12 { return String(format: "%.1f in", inches) }
            let feet = Int(inches / 12)
            let rest = inches - Double(feet) * 12
            return String(format: "%d′ %.1f″", feet, rest)
        }
        if metres < 1 { return String(format: "%.1f cm", Double(metres) * 100) }
        return String(format: "%.2f m", Double(metres))
    }

    static func dimensions(_ size: [Float], imperial: Bool) -> String {
        guard size.count == 3 else { return "–" }
        return size.map { string($0, imperial: imperial) }.joined(separator: " × ")
    }

    static func area(_ squareMetres: Float, imperial: Bool) -> String {
        guard squareMetres.isFinite else { return "–" }
        if imperial { return String(format: "%.1f sq ft", Double(squareMetres) * 10.7639104) }
        return String(format: "%.2f m²", Double(squareMetres))
    }

    /// The unit sizes are typed in: centimetres, or inches when imperial is on.
    static func inputUnit(imperial: Bool) -> String { imperial ? "in" : "cm" }

    /// Converts typed text in the input unit to metres. Returns nil for anything that is
    /// not a positive, sensible size.
    static func metres(fromInput text: String, imperial: Bool) -> Float? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(cleaned), value.isFinite, value > 0 else { return nil }
        let metres = imperial ? value * 0.0254 : value / 100
        guard metres >= 0.001, metres <= 100 else { return nil }
        return Float(metres)
    }

    /// The reverse of `metres(fromInput:)`, for pre-filling fields.
    static func inputText(_ metres: Float, imperial: Bool) -> String {
        // Round to the one decimal shown first, so 60.000004 reads "60" rather than "60.0".
        let value = ((imperial ? Double(metres) / 0.0254 : Double(metres) * 100) * 10).rounded() / 10
        return value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }

    static func count(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 10_000 { return String(format: "%.0fk", Double(n) / 1_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }
}
