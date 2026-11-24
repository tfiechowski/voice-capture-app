import CoreData

// Programmatic Core Data model (no .xcdatamodeld, so it compiles with plain SwiftPM).
// Records are an internal detail: everything outside CaptureStore sees Sendable snapshots.

@objc(CaptureRecord)
final class CaptureRecord: NSManagedObject {
    @NSManaged var id: UUID
    @NSManaged var kindRaw: String
    @NSManaged var stateRaw: String
    @NSManaged var createdAt: Date
    @NSManaged var modifiedAt: Date
    @NSManaged var text: String?
    @NSManaged var audioRelativePath: String?
    @NSManaged var durationSeconds: Double
    @NSManaged var audioByteCount: Int64
    @NSManaged var mimeType: String?
    @NSManaged var deliveriesEnqueuedAt: Date?
}

@objc(DestinationRecord)
final class DestinationRecord: NSManagedObject {
    @NSManaged var id: UUID
    @NSManaged var name: String
    @NSManaged var isEnabled: Bool
    @NSManaged var revision: Int32
    @NSManaged var createdAt: Date
    @NSManaged var sortOrder: Int32
    /// JSON-encoded `DestinationConfig` (no secrets).
    @NSManaged var configData: Data
}

@objc(DeliveryRecord)
final class DeliveryRecord: NSManagedObject {
    @NSManaged var id: UUID
    @NSManaged var captureID: UUID
    @NSManaged var destinationID: UUID
    @NSManaged var destinationName: String
    @NSManaged var destinationRevision: Int32
    @NSManaged var statusRaw: String
    @NSManaged var attemptCount: Int32
    @NSManaged var manualRetryCount: Int32
    @NSManaged var createdAt: Date
    @NSManaged var lastAttemptAt: Date?
    @NSManaged var nextAttemptAt: Date?
    /// 0 = none.
    @NSManaged var lastHTTPStatus: Int32
    @NSManaged var lastError: String?
    @NSManaged var deliveredAt: Date?
    /// 0 = none. `URLSessionTask.taskIdentifier` of the background upload.
    @NSManaged var taskIdentifier: Int64
    @NSManaged var configData: Data
}

enum CaptureSchema {
    static let model: NSManagedObjectModel = {
        func attr(_ name: String, _ type: NSAttributeType, optional: Bool = false, defaultValue: Any? = nil) -> NSAttributeDescription {
            let a = NSAttributeDescription()
            a.name = name; a.attributeType = type; a.isOptional = optional
            if let defaultValue { a.defaultValue = defaultValue }
            return a
        }
        func entity(_ name: String, _ attributes: [NSAttributeDescription]) -> NSEntityDescription {
            let e = NSEntityDescription()
            e.name = name; e.managedObjectClassName = name; e.properties = attributes
            return e
        }
        let capture = entity("CaptureRecord", [
            attr("id", .UUIDAttributeType), attr("kindRaw", .stringAttributeType, defaultValue: "text"),
            attr("stateRaw", .stringAttributeType, defaultValue: "saved"),
            attr("createdAt", .dateAttributeType), attr("modifiedAt", .dateAttributeType),
            attr("text", .stringAttributeType, optional: true),
            attr("audioRelativePath", .stringAttributeType, optional: true),
            attr("durationSeconds", .doubleAttributeType, defaultValue: 0.0),
            attr("audioByteCount", .integer64AttributeType, defaultValue: 0),
            attr("mimeType", .stringAttributeType, optional: true),
            attr("deliveriesEnqueuedAt", .dateAttributeType, optional: true),
        ])
        let destination = entity("DestinationRecord", [
            attr("id", .UUIDAttributeType), attr("name", .stringAttributeType, defaultValue: ""),
            attr("isEnabled", .booleanAttributeType, defaultValue: true),
            attr("revision", .integer32AttributeType, defaultValue: 1),
            attr("createdAt", .dateAttributeType), attr("sortOrder", .integer32AttributeType, defaultValue: 0),
            attr("configData", .binaryDataAttributeType),
        ])
        let delivery = entity("DeliveryRecord", [
            attr("id", .UUIDAttributeType), attr("captureID", .UUIDAttributeType),
            attr("destinationID", .UUIDAttributeType),
            attr("destinationName", .stringAttributeType, defaultValue: ""),
            attr("destinationRevision", .integer32AttributeType, defaultValue: 1),
            attr("statusRaw", .stringAttributeType, defaultValue: "pending"),
            attr("attemptCount", .integer32AttributeType, defaultValue: 0),
            attr("manualRetryCount", .integer32AttributeType, defaultValue: 0),
            attr("createdAt", .dateAttributeType),
            attr("lastAttemptAt", .dateAttributeType, optional: true),
            attr("nextAttemptAt", .dateAttributeType, optional: true),
            attr("lastHTTPStatus", .integer32AttributeType, defaultValue: 0),
            attr("lastError", .stringAttributeType, optional: true),
            attr("deliveredAt", .dateAttributeType, optional: true),
            attr("taskIdentifier", .integer64AttributeType, defaultValue: 0),
            attr("configData", .binaryDataAttributeType),
        ])
        let model = NSManagedObjectModel()
        model.entities = [capture, destination, delivery]
        return model
    }()
}

extension CaptureRecord {
    var snapshot: CaptureSnapshot {
        CaptureSnapshot(id: id, kind: CaptureKind(rawValue: kindRaw) ?? .text,
                        state: CaptureState(rawValue: stateRaw) ?? .saved,
                        createdAt: createdAt, modifiedAt: modifiedAt, text: text,
                        audioRelativePath: audioRelativePath, durationSeconds: durationSeconds,
                        audioByteCount: audioByteCount, mimeType: mimeType,
                        deliveriesEnqueuedAt: deliveriesEnqueuedAt)
    }
}

extension DestinationRecord {
    var snapshot: Destination {
        let config = (try? JSONDecoder().decode(DestinationConfig.self, from: configData)) ?? DestinationConfig()
        return Destination(id: id, name: name, isEnabled: isEnabled, revision: Int(revision), createdAt: createdAt, config: config)
    }
}

extension DeliveryRecord {
    var snapshot: DeliverySnapshot {
        let config = (try? JSONDecoder().decode(DestinationConfig.self, from: configData)) ?? DestinationConfig()
        return DeliverySnapshot(id: id, captureID: captureID, destinationID: destinationID,
                                destinationName: destinationName, destinationRevision: Int(destinationRevision),
                                status: DeliveryStatus(rawValue: statusRaw) ?? .failed,
                                attemptCount: Int(attemptCount), manualRetryCount: Int(manualRetryCount),
                                createdAt: createdAt, lastAttemptAt: lastAttemptAt, nextAttemptAt: nextAttemptAt,
                                lastHTTPStatus: lastHTTPStatus == 0 ? nil : Int(lastHTTPStatus),
                                lastError: lastError, deliveredAt: deliveredAt,
                                taskIdentifier: taskIdentifier == 0 ? nil : Int(taskIdentifier), config: config)
    }
}
