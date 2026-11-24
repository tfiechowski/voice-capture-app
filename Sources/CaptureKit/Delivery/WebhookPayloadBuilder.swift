import Foundation

public struct PreparedUpload: @unchecked Sendable {
    public var request: URLRequest          // no httpBody: the body is uploaded from `bodyFile`
    public let bodyFile: URL
    /// True when `bodyFile` is a temporary payload in the outbox (false when it is the audio file itself).
    public let ownsBodyFile: Bool
}

public enum PayloadError: Error, LocalizedError, Equatable {
    case invalidConfiguration(String)
    case missingCredentials
    case missingAudio
    case missingText

    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(m): m
        case .missingCredentials: "Credentials for this destination are missing. Re-enter them in destination settings."
        case .missingAudio: "The local audio file is missing."
        case .missingText: "The note has no text."
        }
    }
}

/// Turns (capture, frozen destination config, secrets) into an HTTP request plus a body *file*.
/// Pure with respect to the database; writes only into the delivery's outbox directory.
public enum WebhookPayloadBuilder {
    public static let userAgent = "Capture/1.0 (iOS)"

    public static func build(delivery: DeliverySnapshot, capture: CaptureSnapshot, secrets: DestinationSecrets,
                             files: FileStore) throws -> PreparedUpload {
        let config = delivery.config
        if let issue = DestinationValidator.issues(for: config).first { throw PayloadError.invalidConfiguration(issue) }
        guard let url = URL(string: config.urlString.trimmingCharacters(in: .whitespaces)) else {
            throw PayloadError.invalidConfiguration("The endpoint URL is invalid")
        }
        var request = URLRequest(url: url)
        request.httpMethod = config.method.rawValue
        request.timeoutInterval = 60

        // 1. User headers (secret values come from the Keychain)…
        for h in config.headers where !h.name.isEmpty {
            let value = h.isSecret ? (secrets.headerValues[h.id] ?? "") : h.value
            if h.isSecret && value.isEmpty { throw PayloadError.missingCredentials }
            request.setValue(value, forHTTPHeaderField: h.name)
        }
        // 2. …then authentication and our own headers, which win over user headers.
        switch config.auth {
        case .none: break
        case .bearer:
            guard let token = secrets.bearerToken, !token.isEmpty else { throw PayloadError.missingCredentials }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .basic:
            guard let password = secrets.basicPassword else { throw PayloadError.missingCredentials }
            let raw = Data("\(config.basicUsername):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(raw)", forHTTPHeaderField: "Authorization")
        }
        request.setValue(delivery.idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        request.setValue(capture.id.uuidString.lowercased(), forHTTPHeaderField: "X-Capture-Id")
        request.setValue(delivery.id.uuidString.lowercased(), forHTTPHeaderField: "X-Capture-Delivery-Id")
        request.setValue(capture.kind.rawValue, forHTTPHeaderField: "X-Capture-Type")
        request.setValue(ISO8601.string(capture.createdAt), forHTTPHeaderField: "X-Capture-Created-At")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let outbox = try files.makeOutboxDirectory(for: delivery.id)
        switch capture.kind {
        case .text:
            guard let text = capture.text, !text.isEmpty else { throw PayloadError.missingText }
            let formatted = TextFormatter.format(capture, as: config.textFormat, markdownFrontmatter: config.markdownFrontmatter)
            let body = outbox.appendingPathComponent("payload.\(formatted.fileExtension)")
            try formatted.data.write(to: body, options: [.atomic])
            request.setValue(formatted.contentType, forHTTPHeaderField: "Content-Type")
            return PreparedUpload(request: request, bodyFile: body, ownsBodyFile: true)

        case .voice:
            guard let path = capture.audioRelativePath, files.fileExists(path) else { throw PayloadError.missingAudio }
            let audio = files.url(forRelativePath: path)
            let meta = VoiceMetadata(capture: capture)
            request.setValue(meta.filename, forHTTPHeaderField: "X-Capture-Filename")
            request.setValue(String(meta.durationSeconds), forHTTPHeaderField: "X-Capture-Duration-Seconds")
            switch config.voiceFormat {
            case .rawM4A:
                request.setValue(meta.mimeType, forHTTPHeaderField: "Content-Type")
                request.setValue("attachment; filename=\"\(MultipartEncoder.quoted(meta.filename))\"", forHTTPHeaderField: "Content-Disposition")
                return PreparedUpload(request: request, bodyFile: audio, ownsBodyFile: false)
            case .multipart:
                // Boundary derived from the delivery ID: identical bytes on every retry.
                var encoder = MultipartEncoder(boundary: "CaptureBoundary-\(delivery.id.uuidString.lowercased())")
                encoder.addField(name: config.multipartMetadataField, value: meta.jsonData(), contentType: "application/json")
                encoder.addFile(name: config.multipartFileField, filename: meta.filename, contentType: meta.mimeType, url: audio)
                let body = outbox.appendingPathComponent("payload.multipart")
                try encoder.write(to: body)
                request.setValue(encoder.contentType, forHTTPHeaderField: "Content-Type")
                return PreparedUpload(request: request, bodyFile: body, ownsBodyFile: true)
            case .jsonBase64:
                let body = outbox.appendingPathComponent("payload.json")
                try AudioFormatter.writeJSONBase64(metadata: meta, audio: audio, to: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                return PreparedUpload(request: request, bodyFile: body, ownsBodyFile: true)
            case .m4aWithSidecar:
                throw PayloadError.invalidConfiguration("Sidecar format is only available for folder destinations.")
            }
        }
    }
}
