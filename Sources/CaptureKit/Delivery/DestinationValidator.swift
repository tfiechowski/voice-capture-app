import Foundation

public enum DestinationValidator {
    /// Human-readable problems with a destination configuration. Empty means usable.
    public static func issues(for config: DestinationConfig) -> [String] {
        var issues: [String] = []
        switch config.kind {
        case .webhook:
            if let message = urlIssue(config.urlString) { issues.append(message) }
            if config.voiceFormat == .m4aWithSidecar { issues.append("Sidecar format is only available for folder destinations.") }
            if config.multipartFileField.trimmingCharacters(in: .whitespaces).isEmpty
                || config.multipartMetadataField.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append("Multipart field names must not be empty.")
            }
            for h in config.headers where !h.name.isEmpty && !isValidHeaderName(h.name) {
                issues.append("Invalid header name: \(h.name)")
            }
        case .folder:
            if config.folderBookmark == nil { issues.append("Choose a folder.") }
        }
        if !config.acceptsText && !config.acceptsVoice { issues.append("Enable at least one capture type.") }
        return issues
    }

    /// HTTPS is required. Plain HTTP is accepted only for local development hosts, mirroring
    /// `NSAllowsLocalNetworking` (App Transport Security stays enabled for everything else).
    public static func urlIssue(_ string: String) -> String? {
        guard let url = URL(string: string.trimmingCharacters(in: .whitespaces)), let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else { return "Enter a valid URL." }
        if scheme == "https" { return nil }
        if scheme == "http" {
            return isLocalHost(host) ? nil : "Use HTTPS. Plain HTTP is only allowed for local hosts (localhost, .local, IP addresses)."
        }
        return "Only https:// URLs are supported."
    }

    public static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") || !h.contains(".") { return true }
        let parts = h.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }   // IPv4 literal
            || h.contains(":")                                              // IPv6 literal
    }

    static func isValidHeaderName(_ name: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~").union(.alphanumerics)
        return !name.isEmpty && name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
