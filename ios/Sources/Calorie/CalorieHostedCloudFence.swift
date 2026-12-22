import CloudKit
import Foundation
import PersonalSyncKit

protocol CalorieHostedSource: Sendable {
    func verifiedFingerprint(mayBind: Bool) async throws -> String
    func markerExists(expected: String?) async throws -> Bool
    func requireSourceWritable() async throws
    func create(expected: String) async throws
    func removeAfterCancellation(expected: String) async throws
    func snapshot(expected: String) async throws -> (records: [MirrorRecord], token: Data)
    func verifyUnchanged(token: Data, expected: String) async throws
}

extension CalorieHostedSource {
    func verifiedFingerprint() async throws -> String { try await verifiedFingerprint(mayBind: false) }
    func markerExists() async throws -> Bool { try await markerExists(expected: nil) }
}

/// The private marker is shared across updated installations for the exact
/// Apple owner. Its presence is a source-write fence, even on a fresh install.
actor CalorieHostedCloudFence: CalorieHostedSource {
    enum Failure: LocalizedError {
        case hostedMarker
        case sourceChanged
        case invalidSource

        var errorDescription: String? {
            switch self {
            case .hostedMarker: "This iCloud journal is reserved for hosted access. Connect the hosted journal to continue."
            case .sourceChanged: "The iCloud source changed during setup. Cancel this migration and sync again before retrying."
            case .invalidSource: "The complete iCloud journal could not be verified. Your journal is preserved."
            }
        }
    }

    private let container: CKContainer
    private let owner: CalorieCloudOwner
    private let markerID = CKRecordZone.ID(zoneName: "CalorieHostedAuthority-v1", ownerName: CKCurrentUserDefaultName)
    private let sourceID = CKRecordZone.ID(zoneName: CloudKitMirrorTransport.defaultZoneName, ownerName: CKCurrentUserDefaultName)

    init(container: CKContainer, owner: CalorieCloudOwner) {
        self.container = container
        self.owner = owner
    }

    func verifiedFingerprint(mayBind: Bool = false) async throws -> String {
        try await owner.prepare(mayBind: mayBind)
        let value = try await container.userRecordID().recordName
        let fingerprint = CalorieCloudOwner.fingerprint(for: value)
        try await owner.prepare(mayBind: false, expectedFingerprint: fingerprint)
        return fingerprint
    }

    func markerExists(expected: String? = nil) async throws -> Bool {
        let fingerprint = try await verifiedFingerprint()
        if let expected, expected != fingerprint { throw CalorieCloudOwner.AccessError.differentAccount }
        let exists: Bool
        do {
            _ = try await container.privateCloudDatabase.recordZone(for: markerID)
            exists = true
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            exists = false
        }
        try await owner.prepare(mayBind: false, expectedFingerprint: fingerprint)
        return exists
    }

    func requireSourceWritable() async throws {
        if try await markerExists() { throw Failure.hostedMarker }
    }

    func create(expected: String) async throws {
        if try await markerExists(expected: expected) { return }
        let result = try await container.privateCloudDatabase.modifyRecordZones(saving: [CKRecordZone(zoneID: markerID)], deleting: [])
        guard let saved = result.saveResults[markerID] else { throw Failure.invalidSource }
        _ = try saved.get()
        guard try await markerExists(expected: expected) else { throw Failure.invalidSource }
    }

    /// Only call after the product positively acknowledged cancellation before
    /// activation. Never delete a zone containing unrelated records.
    func removeAfterCancellation(expected: String) async throws {
        guard try await markerExists(expected: expected) else { return }
        let changes = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: markerID, since: nil)
        guard changes.modificationResultsByID.isEmpty, changes.deletions.isEmpty, !changes.moreComing else { throw Failure.invalidSource }
        try await owner.prepare(mayBind: false, expectedFingerprint: expected)
        let result = try await container.privateCloudDatabase.modifyRecordZones(saving: [], deleting: [markerID])
        guard let deletion = result.deleteResults[markerID] else { throw Failure.invalidSource }
        _ = try deletion.get()
        guard try await markerExists(expected: expected) == false else { throw Failure.invalidSource }
    }

    /// Read-only complete source snapshot. Unlike the ordinary mirror pull,
    /// this never initializes or modifies the source zone during migration.
    func snapshot(expected: String) async throws -> (records: [MirrorRecord], token: Data) {
        guard try await markerExists(expected: expected) else { throw Failure.invalidSource }
        var records: [String: MirrorRecord] = [:]
        var cursor: CKServerChangeToken?
        for _ in 0..<1_000 {
            try Task.checkCancellation()
            try await owner.prepare(mayBind: false, expectedFingerprint: expected)
            let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: sourceID, since: cursor)
            for modification in page.modificationResultsByID.values {
                let record = try modification.get().record
                guard record.recordType == CloudKitMirrorTransport.defaultRecordType,
                      let modifiedAt = record["modifiedAt"] as? Date,
                      record["payload"] == nil || record["payload"] is Data,
                      (record["appendOnly"] as? NSNumber)?.intValue != 1 else { throw Failure.invalidSource }
                records[record.recordID.recordName] = MirrorRecord(name: record.recordID.recordName, modifiedAt: modifiedAt,
                                                                  payload: record["payload"] as? Data)
            }
            for deletion in page.deletions {
                records[deletion.recordID.recordName] = MirrorRecord(name: deletion.recordID.recordName, modifiedAt: Date(timeIntervalSince1970: 0), payload: nil)
            }
            guard records.count <= 20_000 else { throw Failure.invalidSource }
            cursor = page.changeToken
            if !page.moreComing {
                guard try await markerExists(expected: expected) else { throw Failure.invalidSource }
                let token = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
                return (Array(records.values), token)
            }
        }
        throw Failure.invalidSource
    }

    func verifyUnchanged(token: Data, expected: String) async throws {
        guard try await markerExists(expected: expected),
              let cursor = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token) else { throw Failure.invalidSource }
        let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: sourceID, since: cursor)
        guard page.modificationResultsByID.isEmpty, page.deletions.isEmpty, !page.moreComing else { throw Failure.sourceChanged }
        guard try await markerExists(expected: expected) else { throw Failure.invalidSource }
    }
}
