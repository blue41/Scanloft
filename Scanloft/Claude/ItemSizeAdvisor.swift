import UIKit

/// Asks Claude what a photographed object is and how big such a thing usually is. The
/// answer is an estimate from the picture, never a measurement.
struct ItemSizeAdvisor {
    struct Suggestion: Equatable {
        var name: String
        /// Metres.
        var width: Float
        var height: Float
        var depth: Float
        /// One sentence on what the estimate is based on.
        var basis: String
    }

    static let systemPrompt = """
    You are shown one photo of a single object, usually a piece of furniture or a household item, cut out of its background. Say what it is and estimate its real-world size from what such an object typically measures. Width is left to right as seen in the photo, height is bottom to top, and depth is front to back, which the photo does not show. Give whole centimetres. In "basis", say in one short sentence what the estimate rests on, for example the standard size of that kind of object. If you cannot tell what it is, name it "Item" and give your best guess from its proportions.
    """

    /// The reply must be exactly this shape.
    static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "name": ["type": "string", "description": "Short everyday name, such as \"Armchair\"."],
            "width_cm": ["type": "integer"], "height_cm": ["type": "integer"], "depth_cm": ["type": "integer"],
            "basis": ["type": "string"],
        ] as [String: Any],
        "required": ["name", "width_cm", "height_cm", "depth_cm", "basis"],
        "additionalProperties": false,
    ]

    let client: ClaudeClient

    /// - Parameter jpeg: the picture of the object, as JPEG data.
    func suggest(jpeg: Data) async throws -> Suggestion {
        let content: [[String: Any]] = [
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()] as [String: Any]],
            ["type": "text", "text": "What is this, and how big is it?"],
        ]
        let reply = try await client.send(system: Self.systemPrompt, messages: [["role": "user", "content": content]],
                                          outputSchema: Self.schema)
        guard reply.stopReason != "refusal" else { throw ClaudeError.rejected("Claude declined to look at this photo.") }
        guard reply.stopReason != "max_tokens", let suggestion = Self.parse(reply.text) else { throw ClaudeError.unreadableReply }
        return suggestion
    }

    /// Reads the JSON reply and refuses sizes outside what the app accepts.
    static func parse(_ text: String) -> Suggestion? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let w = (json["width_cm"] as? NSNumber)?.intValue, let h = (json["height_cm"] as? NSNumber)?.intValue,
              let d = (json["depth_cm"] as? NSNumber)?.intValue, [w, h, d].allSatisfy(SceneEditor.sizeRange.contains) else { return nil }
        let name = (json["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Suggestion(name: name.isEmpty ? "Item" : String(name.prefix(40)), width: Float(w) / 100, height: Float(h) / 100,
                          depth: Float(d) / 100, basis: (json["basis"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The cut-out on a plain white background, small enough to send quickly.
    static func jpeg(of preview: UIImage, maxSide: CGFloat = 768) -> Data? {
        let scale = min(1, maxSide / max(preview.size.width, preview.size.height, 1))
        let size = CGSize(width: max(1, (preview.size.width * scale).rounded()), height: max(1, (preview.size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            preview.draw(in: CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.8)
    }
}
