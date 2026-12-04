import Foundation

/// How a scan's colour was made. Shown on the scan's screen, and the first thing to look at
/// when a scan comes out soft.
struct ScanInfo: Codable, Equatable {
    /// Pictures kept while scanning.
    var photos = 0
    /// Pictures that ended up in the texture.
    var photosUsed = 0
    /// Share of the scan's surface that a picture covers, 0...1.
    var coverage: Float?
    /// Texture pages; 0 when the scan has per-point colour only.
    var pages = 0
    /// Size of one texel on the scan's surfaces, in millimetres.
    var millimetresPerTexel: Float?
    /// How long building the texture took, in seconds.
    var seconds: Double = 0
    /// How far movement smeared a typical kept picture, in pixels.
    var typicalBlur: Float?
    /// The share of the texture pages that shows part of the scan; the rest is padding and gaps.
    var pageFill: Float?
    /// The share of the photos that were taken in poor light.
    var lowLightShare: Float?
    /// For a scan that was paused and carried on: what happened at each save and each
    /// return to it. Kept for troubleshooting; not shown.
    var pauseNotes: [String]?
    /// Why the scan has no photo texture, when it has none.
    var note: String?

    var isTextured: Bool { pages > 0 }

    /// How sharp the kept photos were, in words: the texture cannot be sharper than they are.
    var photoSharpness: String? {
        guard photos > 0, let typicalBlur, typicalBlur.isFinite else { return nil }
        return typicalBlur < 1.5 ? "sharp photos" : "photos smeared ~\(Int(typicalBlur.rounded())) px"
    }

    /// One line of detail for the scan's screen, or nil when there is nothing to add.
    var detail: String? {
        var parts: [String] = []
        if isTextured {
            if let millimetresPerTexel, millimetresPerTexel.isFinite {
                parts.append(millimetresPerTexel < 10 ? String(format: "%.1f mm detail", millimetresPerTexel) : String(format: "%.0f mm detail", millimetresPerTexel))
            }
            parts.append(photosUsed == 1 ? "1 photo" : "\(photosUsed) photos")
            if let photoSharpness { parts.append(photoSharpness) }
            if let lowLightShare, lowLightShare >= 0.5 { parts.append("low light") }
            if let coverage { parts.append("\(Int((coverage * 100).rounded()))% covered") }
            parts.append(pages == 1 ? "1 page" : "\(pages) pages")
        } else if let note {
            parts.append(note)
            if let photoSharpness { parts.append(photoSharpness) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
