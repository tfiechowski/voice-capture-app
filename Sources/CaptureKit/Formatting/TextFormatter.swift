import Foundation

public struct FormattedText: Sendable, Equatable {
    public var data: Data
    public var contentType: String
    public var fileExtension: String
}

/// Serializes a text capture. Independent of any transport. The note body is never modified.
public enum TextFormatter {
    struct Payload: Encodable {
        let id: String, type: String, createdAt: String, text: String, source: String
    }

    public static func format(_ capture: CaptureSnapshot, as format: TextFormat, markdownFrontmatter: Bool = true) -> FormattedText {
        let text = capture.text ?? ""
        let body: Data
        switch format {
        case .plain:
            body = Data(text.utf8)
        case .markdown:
            if markdownFrontmatter {
                let header = """
                ---
                id: \(capture.id.uuidString.lowercased())
                type: text
                createdAt: \(ISO8601.string(capture.createdAt))
                source: iphone
                ---

                """
                body = Data((header + "\n" + text).utf8)
            } else {
                body = Data(text.utf8)
            }
        case .json:
            let payload = Payload(id: capture.id.uuidString.lowercased(), type: "text",
                                  createdAt: ISO8601.string(capture.createdAt), text: text, source: "iphone")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            body = (try? encoder.encode(payload)) ?? Data()
        }
        return FormattedText(data: body, contentType: format.contentType, fileExtension: format.fileExtension)
    }
}
