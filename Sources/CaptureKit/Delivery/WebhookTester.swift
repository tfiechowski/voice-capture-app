import Foundation

public struct TestConnectionResult: Sendable, Equatable {
    public var succeeded: Bool
    public var summary: String
}

/// "Test Connection": sends one explicitly labelled test payload in the foreground and reports the outcome.
/// The report never contains credentials, request headers or the full URL.
public enum WebhookTester {
    public static func run(destination: Destination, secrets: DestinationSecrets, files: FileStore,
                           session: URLSession = URLSession(configuration: .ephemeral)) async -> TestConnectionResult {
        if let issue = DestinationValidator.issues(for: destination.config).first { return .init(succeeded: false, summary: issue) }
        guard destination.config.kind == .webhook else { return .init(succeeded: false, summary: "Only webhook destinations can be tested.") }

        var config = destination.config
        config.textFormat = .json
        let now = Date()
        let capture = CaptureSnapshot(id: UUID(), kind: .text, state: .saved, createdAt: now, modifiedAt: now,
                                      text: "Capture connection test. This message can be ignored.", audioRelativePath: nil,
                                      durationSeconds: 0, audioByteCount: 0, mimeType: nil, deliveriesEnqueuedAt: now)
        let delivery = DeliverySnapshot(id: UUID(), captureID: capture.id, destinationID: destination.id, destinationName: destination.name,
                                        destinationRevision: destination.revision, status: .preparing, attemptCount: 0, manualRetryCount: 0,
                                        createdAt: now, lastAttemptAt: nil, nextAttemptAt: nil, lastHTTPStatus: nil, lastError: nil,
                                        deliveredAt: nil, taskIdentifier: nil, config: config)
        defer { files.removeOutbox(for: delivery.id) }
        do {
            var prepared = try WebhookPayloadBuilder.build(delivery: delivery, capture: capture, secrets: secrets, files: files)
            prepared.request.setValue("true", forHTTPHeaderField: "X-Capture-Test")
            let (data, response) = try await session.upload(for: prepared.request, fromFile: prepared.bodyFile)
            guard let http = response as? HTTPURLResponse else { return .init(succeeded: false, summary: "No HTTP response received.") }
            let reason = HTTPURLResponse.localizedString(forStatusCode: http.statusCode).capitalized
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = (200...299).contains(http.statusCode)
            var summary = "HTTP \(http.statusCode) \(reason)"
            if !ok, case let .permanent(_, message) = OutcomeClassifier.classify(.init(statusCode: http.statusCode)) { summary = message }
            if !snippet.isEmpty { summary += "\nResponse: \(snippet)" }
            return .init(succeeded: ok, summary: summary)
        } catch let error as PayloadError {
            return .init(succeeded: false, summary: error.localizedDescription)
        } catch let error as URLError {
            switch OutcomeClassifier.classify(.init(urlErrorCode: error.code.rawValue)) {
            case let .retry(_, message, _), let .permanent(_, message): return .init(succeeded: false, summary: message)
            case .delivered: return .init(succeeded: false, summary: "Unknown error")
            }
        } catch {
            return .init(succeeded: false, summary: "The test request failed.")
        }
    }
}
