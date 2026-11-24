import Foundation

/// Metadata describing a voice capture; used for multipart fields, JSON bodies and sidecar files.
public struct VoiceMetadata: Codable, Sendable, Equatable {
    public var id: String
    public var type: String
    public var createdAt: String
    public var durationSeconds: Double
    public var filename: String
    public var mimeType: String
    public var source: String

    public init(capture: CaptureSnapshot) {
        id = capture.id.uuidString.lowercased()
        type = "voice"
        createdAt = ISO8601.string(capture.createdAt)
        durationSeconds = (capture.durationSeconds * 1000).rounded() / 1000
        filename = Filenames.make(createdAt: capture.createdAt, id: capture.id, extension: "m4a")
        mimeType = capture.mimeType ?? "audio/mp4"
        source = "iphone"
    }

    public func jsonData(pretty: Bool = false) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted] : [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }
}

public enum AudioFormatter {
    /// Writes `{...metadata, "audioBase64": "<base64>"}` to `url`, streaming the audio in chunks
    /// so large recordings are never fully loaded into memory.
    public static func writeJSONBase64(metadata: VoiceMetadata, audio: URL, to url: URL) throws {
        var json = metadata.jsonData()
        guard json.last == UInt8(ascii: "}") else { throw CocoaError(.fileWriteUnknown) }
        json.removeLast()
        json.append(Data(",\"audioBase64\":\"".utf8))
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: FileStore.protection)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        try out.write(contentsOf: json)
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        // Chunk size is a multiple of 3 so base64 padding only appears at the very end.
        while let chunk = try input.read(upToCount: 3 * 256 * 1024), !chunk.isEmpty {
            try out.write(contentsOf: Data(chunk.base64EncodedString().utf8))
        }
        try out.write(contentsOf: Data("\"}".utf8))
    }
}
