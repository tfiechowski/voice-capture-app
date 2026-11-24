import Foundation

/// multipart/form-data builder that writes to a file, copying file parts in chunks.
public struct MultipartEncoder {
    public enum Part {
        case field(name: String, value: Data, contentType: String?)
        case file(name: String, filename: String, contentType: String, url: URL)
    }

    public let boundary: String
    public private(set) var parts: [Part] = []

    public init(boundary: String = "CaptureBoundary-" + UUID().uuidString) { self.boundary = boundary }

    public var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    public mutating func addField(name: String, value: Data, contentType: String? = nil) {
        parts.append(.field(name: name, value: value, contentType: contentType))
    }
    public mutating func addFile(name: String, filename: String, contentType: String, url: URL) {
        parts.append(.file(name: name, filename: filename, contentType: contentType, url: url))
    }

    static func quoted(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
    }

    /// Returns the number of bytes written.
    @discardableResult
    public func write(to url: URL) throws -> Int64 {
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: FileStore.protection)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        var total: Int64 = 0
        func emit(_ s: String) throws { let d = Data(s.utf8); try out.write(contentsOf: d); total += Int64(d.count) }
        for part in parts {
            try emit("--\(boundary)\r\n")
            switch part {
            case let .field(name, value, type):
                try emit("Content-Disposition: form-data; name=\"\(Self.quoted(name))\"\r\n")
                if let type { try emit("Content-Type: \(type)\r\n") }
                try emit("\r\n")
                try out.write(contentsOf: value); total += Int64(value.count)
            case let .file(name, filename, type, fileURL):
                try emit("Content-Disposition: form-data; name=\"\(Self.quoted(name))\"; filename=\"\(Self.quoted(filename))\"\r\n")
                try emit("Content-Type: \(type)\r\n\r\n")
                let input = try FileHandle(forReadingFrom: fileURL)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    try out.write(contentsOf: chunk); total += Int64(chunk.count)
                }
            }
            try emit("\r\n")
        }
        try emit("--\(boundary)--\r\n")
        return total
    }
}
