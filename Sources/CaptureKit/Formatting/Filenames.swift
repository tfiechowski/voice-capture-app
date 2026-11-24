import Foundation

public enum Filenames {
    private static func stamp(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02d_%02d-%02d-%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }

    /// `2026-11-24_20-31-00_<uuid>.m4a` — UTC timestamp for sorting, full UUID for collision-freedom.
    public static func make(createdAt: Date, id: UUID, extension ext: String) -> String {
        "\(stamp(createdAt))_\(id.uuidString.lowercased()).\(sanitizeExtension(ext))"
    }

    public static func sanitizeExtension(_ ext: String) -> String {
        let cleaned = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        return cleaned.isEmpty ? "bin" : String(cleaned.prefix(8))
    }

    /// Strips path separators, control characters and reserved characters from arbitrary text.
    public static func sanitize(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let cleaned = name.unicodeScalars.map { bad.contains($0) ? "_" : String($0) }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "capture" : String(cleaned.prefix(120))
    }
}

public enum ISO8601 {
    public static func string(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }
}
