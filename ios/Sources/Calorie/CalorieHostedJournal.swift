import CalorieCore
import Foundation
import PersonalSyncKit

protocol CalorieHostedTransport: Sendable {
    func localIdentityStatus() async throws -> HostedJournalIdentityStatus
    func localDeviceID() async throws -> String?
    func enroll(ticket: String, confirmed: Bool, beforeFinish: (@Sendable (String) async throws -> Void)?) async throws -> HostedJournalAuthority
    func foregroundStatus() async throws -> (HostedJournalAuthority, ScreenRequest?)
    func authority() async throws -> HostedJournalAuthority
    func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data
    func forgetRetiredEnrollment(confirmed: Bool) async throws
    func resetLocalKeyForRecovery(confirmed: Bool) async throws
}

extension CalorieHostedTransport {
    func foregroundStatus() async throws -> (HostedJournalAuthority, ScreenRequest?) { (try await authority(), nil) }
}

extension HostedJournalClient: CalorieHostedTransport {
    func foregroundStatus() async throws -> (HostedJournalAuthority, ScreenRequest?) {
        let data = try await request(.status, payload: Data("{}".utf8))
        return try ScreenRequest.decodeStatus(data)
    }
}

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

struct HostedHealth {
    let epoch: String
    let revision: Int64?
    let enabled: Bool
    var access: HealthAccess
    var records: [String: HostedVersionedRecord]
    var pending: Set<String>
    static func handles(_ kind: String) -> Bool { kind == "labReport" || kind == "healthAccess" }

    static func validate(_ record: HostedJournalRecord) throws {
        guard record.validVersion, UUID(uuidString: record.id)?.uuidString.lowercased() == record.id,
              (record.payload?.utf8.count ?? 0) <= 100_000 else { throw HostedJournalError.invalidResponse }
        guard let payload = record.payload else { return }
        if record.kind == "labReport" {
            let lab = try decode(payload)
            guard lab.id.uuidString.lowercased() == record.id else { throw HostedJournalError.invalidResponse }
            try lab.validate()
        } else {
            let status = try JSONDecoder().decode(HealthAccess.self, from: Data(payload.utf8))
            guard status.recordType == "healthAccess", status.id == HealthAccess.key,
                  record.id == status.id else { throw HostedJournalError.invalidResponse }
        }
    }

    static func decode(_ payload: String) throws -> SharedLab {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SharedLab.self, from: Data(payload.utf8))
    }

    init?(_ state: HostedJournalState?) {
        guard let state, state.phase == .active, let epoch = state.epoch else { return nil }
        self.epoch = epoch
        revision = state.consentRevision
        enabled = state.mcpAllowed == true && revision != nil
        access = HealthAccess(consentRevision: revision ?? 0)
        records = state.records.filter { Self.handles($0.value.record.kind) }
        pending = Set(state.outbox.flatMap(\.mutations).filter { Self.handles($0.kind) }.map(\.key))
        let key = "healthAccess:" + HealthAccess.key
        let queued = state.outbox.flatMap(\.mutations).last { $0.key == key }
        if enabled, let raw = queued?.payload ?? records[key]?.record.payload,
           let grant = try? JSONDecoder().decode(HealthAccess.self, from: Data(raw.utf8)),
           grant.consentRevision == revision { access = grant }
    }

    func merged(_ local: [LabReport]) throws -> [LabReport] {
        var items = local
        for value in records.values where value.record.kind == "labReport" {
            let index = items.firstIndex { $0.id.uuidString.lowercased() == value.record.id }
            let original = index.map { items.remove(at: $0) }
            guard let payload = value.record.payload else { continue }
            let lab = try Self.decode(payload)
            items.append(lab.report(version: Int(value.sequence), original: original))
        }
        return items.sorted { $0.collected > $1.collected }
    }

    func mutation<T: Encodable>(kind: String, id: String, data: T?) throws -> HostedJournalMutation {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = try data.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        return HostedJournalMutation(kind: kind, id: id, payload: payload,
                                     expectedVersion: records[kind + ":" + id]?.record.version)
    }
}
