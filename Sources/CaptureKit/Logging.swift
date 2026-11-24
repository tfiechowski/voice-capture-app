import os

/// Unified logging. Rule: never interpolate note text, audio, URLs with credentials, or headers.
/// Only UUIDs, enum states, counts and HTTP status codes are logged (marked `.public`).
enum Log {
    static let persistence = Logger(subsystem: "app.capture", category: "persistence")
    static let delivery = Logger(subsystem: "app.capture", category: "delivery")
    static let recovery = Logger(subsystem: "app.capture", category: "recovery")
}
