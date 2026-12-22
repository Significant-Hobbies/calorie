import CalorieCore
import Foundation
import PersonalSyncKit

protocol CalorieHostedTransport: Sendable {
    func localIdentityStatus() async throws -> HostedJournalIdentityStatus
    func localDeviceID() async throws -> String?
    func enroll(ticket: String, confirmed: Bool, beforeFinish: (@Sendable (String) async throws -> Void)?) async throws -> HostedJournalAuthority
    func authority() async throws -> HostedJournalAuthority
    func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data
    func forgetRetiredEnrollment(confirmed: Bool) async throws
    func resetLocalKeyForRecovery(confirmed: Bool) async throws
}

extension HostedJournalClient: CalorieHostedTransport {}

enum CalorieHostedReplicaError: LocalizedError {
    case signerChanged

    var errorDescription: String? { "This device’s signing key changed. Recover your hosted journal to continue syncing." }
}

enum CalorieHostedWire {
    struct Stage: Codable {
        let epoch: String
        let requestId: String
        let records: [HostedSnapshotRecord]
    }

    struct Activate: Codable {
        let epoch: String
        let count: Int
        let digest: String
    }

    struct Commit: Codable {
        let epoch: String
        let requestId: String
        let mutations: [HostedJournalMutation]
    }

    struct AuthorizeMcp: Codable {
        let epoch: String
        let consentRevision: Int64
        let confirm: Bool
    }

    struct Erase: Codable {
        let epoch: String
        let sequence: Int64
        let count: Int
        let digest: String
        let confirm: Bool

        init(proof: HostedJournalExportProof) {
            epoch = proof.epoch
            sequence = proof.sequence
            count = proof.count
            digest = proof.digest
            confirm = true
        }
    }

    struct Changes: Codable {
        let epoch: String
        let cursor: Int64
        let limit: Int
    }

    struct Epoch: Codable { let epoch: String }

    struct Receipt: Codable {
        let records: [HostedJournalRecord]
        let sequence: Int64
    }

    struct Page: Codable {
        let changes: [HostedVersionedRecord]
        let nextCursor: Int64
        let hasMore: Bool
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    static func snapshot(_ record: MirrorRecord) throws -> HostedSnapshotRecord {
        guard let kind = CalorieMirrorNaming.kind(of: record.name),
              let separator = record.name.firstIndex(of: "-") else { throw CalorieHostedCloudFence.Failure.invalidSource }
        let id = String(record.name[record.name.index(after: separator)...])
        let milliseconds = record.modifiedAt.timeIntervalSince1970 * 1_000
        guard milliseconds.isFinite, abs(milliseconds) <= 9_007_199_254_740_991 else { throw CalorieHostedCloudFence.Failure.invalidSource }
        let payload = try record.payload.map { data -> String in
            guard let value = String(data: data, encoding: .utf8) else { throw CalorieHostedCloudFence.Failure.invalidSource }
            return value
        }
        return HostedSnapshotRecord(kind: kind.rawValue, id: id, payload: payload, sourceModifiedAt: Int64(milliseconds.rounded(.towardZero)))
    }

    static func mirror(_ record: HostedJournalRecord) throws -> MirrorRecord {
        guard record.validVersion, (-9_007_199_254_740_991...9_007_199_254_740_991).contains(record.modifiedAt),
              (record.payload?.utf8.count ?? 0) <= 100_000, let kind = CalorieMirrorNaming.Kind(rawValue: record.kind),
              canonicalID(kind, id: record.id) else { throw HostedJournalError.invalidResponse }
        let name = "\(kind.prefix)-\(record.id)"
        let payload = try record.payload.map { value -> Data in
            let data = Data(value.utf8)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["recordType"] as? String == kind.rawValue else { throw HostedJournalError.invalidResponse }
            return data
        }
        return MirrorRecord(name: name, modifiedAt: Date(timeIntervalSince1970: Double(record.modifiedAt) / 1_000), payload: payload)
    }

    static func canonicalID(_ kind: CalorieMirrorNaming.Kind, id: String) -> Bool {
        switch kind {
        case .profile: id == CalorieMirrorNaming.profileID
        case .cycleContext: id == CalorieMirrorNaming.cycleContextID
        case .theme: id == CalorieMirrorNaming.themeID
        case .dailyNote: id.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
        default: UUID(uuidString: id)?.uuidString.lowercased() == id
        }
    }

    /// Preserve server/source fields unknown to this binary when a known
    /// native field changes. Removed known optional fields stay removed.
    static func mergeNativeFields(raw: String?, before: String?, after: String?) throws -> String? {
        guard let after else { return nil }
        guard let raw, let before else { return after }
        let existing = try object(raw)
        let previous = try object(before)
        let changed = try object(after)
        let merged = merge(existing: existing, previous: previous, changed: changed)
        let bytes = try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let payload = String(data: bytes, encoding: .utf8) else { throw HostedJournalError.invalidPayload }
        return payload
    }

    private static func object(_ value: String) throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any] else { throw HostedJournalError.invalidPayload }
        return result
    }

    private static func merge(existing: [String: Any], previous: [String: Any], changed: [String: Any]) -> [String: Any] {
        var result = existing
        for key in Set(previous.keys).union(changed.keys) {
            if let original = existing[key] as? [String: Any], let old = previous[key] as? [String: Any], let next = changed[key] as? [String: Any] {
                result[key] = merge(existing: original, previous: old, changed: next)
            } else {
                result[key] = changed[key]
            }
        }
        return result
    }
}
