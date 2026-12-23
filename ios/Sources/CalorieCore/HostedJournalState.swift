import CryptoKit
import Foundation

public struct HostedJournalRecord: Codable, Equatable, Sendable {
    public var kind: String
    public var id: String
    public var version: String
    public var modifiedAt: Int64
    public var payload: String?

    public var key: String { "\(kind):\(id)" }
    public var validVersion: Bool { UUID(uuidString: version)?.uuidString.lowercased() == version }

    public init(kind: String, id: String, version: String, modifiedAt: Int64, payload: String?) {
        self.kind = kind
        self.id = id
        self.version = version
        self.modifiedAt = modifiedAt
        self.payload = payload
    }
}

public struct HostedSnapshotRecord: Codable, Equatable, Sendable {
    public var kind: String
    public var id: String
    public var payload: String?
    public var sourceModifiedAt: Int64
    public var key: String { "\(kind):\(id)" }

    public init(kind: String, id: String, payload: String?, sourceModifiedAt: Int64) {
        self.kind = kind
        self.id = id
        self.payload = payload
        self.sourceModifiedAt = sourceModifiedAt
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kind, forKey: .kind)
        try values.encode(id, forKey: .id)
        try values.encode(payload, forKey: .payload)
        try values.encode(sourceModifiedAt, forKey: .sourceModifiedAt)
    }
}

public struct HostedVersionedRecord: Codable, Equatable, Sendable {
    public var record: HostedJournalRecord
    public var sequence: Int64
    public init(record: HostedJournalRecord, sequence: Int64) {
        self.record = record
        self.sequence = sequence
    }
}

public struct HostedJournalMutation: Codable, Equatable, Sendable {
    public var kind: String
    public var id: String
    public var payload: String?
    public var expectedVersion: String?
    public var key: String { "\(kind):\(id)" }

    public init(kind: String, id: String, payload: String?, expectedVersion: String?) {
        self.kind = kind
        self.id = id
        self.payload = payload
        self.expectedVersion = expectedVersion
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kind, forKey: .kind)
        try values.encode(id, forKey: .id)
        try values.encode(payload, forKey: .payload)
        try values.encode(expectedVersion, forKey: .expectedVersion)
    }
}

public struct HostedJournalBatch: Codable, Equatable, Sendable {
    public var requestId: String
    public var mutations: [HostedJournalMutation]
    /// A mutation whose record depends on an earlier pending receipt gets the
    /// earlier change's actual committed version before this payload is reserved.
    public var dependencies: [String: String]
    public var wirePayload: Data?
    public var conflict = false

    public init(requestId: String = UUID().uuidString.lowercased(), mutations: [HostedJournalMutation], dependencies: [String: String] = [:]) {
        self.requestId = requestId
        self.mutations = mutations
        self.dependencies = dependencies
    }
}

public struct HostedJournalMigration: Codable, Equatable, Sendable {
    public var sourceToken: Data
    public var snapshot: [HostedSnapshotRecord]
    public var nextIndex = 0
    public var reservedStage: Data?
    public var stagedSequence: Int64 = 0

    public init(sourceToken: Data, snapshot: [HostedSnapshotRecord]) {
        self.sourceToken = sourceToken
        self.snapshot = snapshot.sorted { $0.key < $1.key }
    }

    public var digest: String {
        let lines = snapshot.sorted { ($0.kind, $0.id) < ($1.kind, $1.id) }.map { record in
            let hash = record.payload.map { Self.hash(Data($0.utf8)) } ?? "-"
            return "\(record.kind)\t\(record.id)\t\(record.sourceModifiedAt)\t\(hash)\n"
        }.joined()
        return Self.hash(Data(lines.utf8))
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public struct HostedJournalExportProof: Codable, Equatable, Sendable {
    public var epoch: String
    public var sequence: Int64
    public var count: Int
    public var digest: String

    public init(state: HostedJournalState) throws {
        guard state.phase == .active, let epoch = state.epoch, state.outbox.isEmpty,
              state.records.values.allSatisfy({ $0.sequence <= state.cursor }) else { throw CocoaError(.fileWriteNoPermission) }
        self.epoch = epoch
        sequence = state.cursor
        count = state.records.count
        let snapshot = state.records.values.map { value in
            let record = value.record
            return HostedSnapshotRecord(kind: record.kind, id: record.id, payload: record.payload, sourceModifiedAt: record.modifiedAt)
        }
        digest = HostedJournalMigration(sourceToken: Data(), snapshot: snapshot).digest
    }
}

public struct HostedJournalState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case preparing, staging, active, recovering, retired, erasing, localAfterErasure }
    public var phase: Phase
    public var ownerFingerprint: String
    /// Exact local signing identity which owns this replica. Older envelopes may omit it.
    public var deviceID: String?
    /// A replica recovering remote contents has not rebuilt its local document.
    /// Preserve that fact through staging warnings and local signer retirement.
    public var recoveryRebuildPending: Bool?
    public var epoch: String?
    public var mcpAllowed: Bool?
    public var consentRevision: Int64?
    public var cursor: Int64 = 0
    public var records: [String: HostedVersionedRecord] = [:]
    public var migration: HostedJournalMigration?
    public var outbox: [HostedJournalBatch] = []
    public var erasureProof: HostedJournalExportProof?
    public var erasureRequest: Data?
    /// A previous local document remains exportable after a recovery replaces
    /// it with the authoritative hosted content.
    public var recoveryDocument: CalorieDocument?

    public init(phase: Phase, ownerFingerprint: String) {
        self.phase = phase
        self.ownerFingerprint = ownerFingerprint
    }

    public var requiresRecoveryRebuild: Bool {
        if phase == .recovering || recoveryRebuildPending == true { return true }
        // Legacy envelopes could already have been staged or retired while
        // recovering. With no original snapshot or unsynced local intents,
        // reconstruct from the authoritative records rather than skip them.
        guard recoveryRebuildPending == nil, migration == nil, recoveryDocument != nil else { return false }
        return phase == .staging || (phase == .retired && outbox.isEmpty)
    }

    public var isValid: Bool {
        guard ownerFingerprint.count == 64, ownerFingerprint.allSatisfy({ "0123456789abcdef".contains($0) }),
              (0...9_007_199_254_740_991).contains(cursor), records.count <= 20_000,
              records.allSatisfy({ $0.key == $0.value.record.key && $0.value.record.validVersion && $0.value.sequence > 0 }),
              Set(outbox.map(\.requestId)).count == outbox.count else { return false }
        if recoveryRebuildPending == true && phase == .active { return false }
        if let deviceID {
            guard deviceID.count == 64, deviceID.allSatisfy({ "0123456789abcdef".contains($0) }) else { return false }
        }
        if let epoch {
            guard UUID(uuidString: epoch)?.uuidString.lowercased() == epoch else { return false }
        } else if [.active, .staging, .retired, .erasing, .localAfterErasure].contains(phase) { return false }
        if phase == .erasing {
            guard erasureProof?.epoch == epoch, erasureRequest != nil, outbox.isEmpty else { return false }
        }
        if phase == .localAfterErasure {
            guard erasureProof?.epoch == epoch, erasureRequest == nil, outbox.isEmpty else { return false }
        }
        for batch in outbox {
            guard UUID(uuidString: batch.requestId)?.uuidString.lowercased() == batch.requestId,
                  !batch.mutations.isEmpty, batch.mutations.count <= 20,
                  Set(batch.mutations.map(\.key)).count == batch.mutations.count,
                  batch.wirePayload == nil || batch.dependencies.isEmpty else { return false }
        }
        return true
    }

    public var pendingKeys: Set<String> { Set(outbox.flatMap(\.mutations).map(\.key)) }

    public mutating func enqueue(_ input: [HostedJournalMutation]) throws {
        guard phase == .active, !input.isEmpty, input.count <= 20,
              Set(input.map(\.key)).count == input.count,
              input.reduce(0, { $0 + ($1.payload?.utf8.count ?? 0) }) <= 500_000,
              input.allSatisfy({ ($0.payload?.utf8.count ?? 0) <= 100_000 }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var dependencies: [String: String] = [:]
        let mutations = input.map { change in
            var result = change
            if let predecessor = outbox.last(where: { batch in batch.mutations.contains { $0.key == change.key } }) {
                dependencies[change.key] = predecessor.requestId
                result.expectedVersion = nil
            } else {
                result.expectedVersion = records[change.key]?.record.version
            }
            return result
        }
        outbox.append(HostedJournalBatch(mutations: mutations, dependencies: dependencies))
    }

    public mutating func acceptReceipt(records incoming: [HostedJournalRecord], sequence: Int64) throws {
        guard let first = outbox.first, first.dependencies.isEmpty, first.wirePayload != nil,
              incoming.count == first.mutations.count, (Int64(incoming.count)...9_007_199_254_740_991).contains(sequence),
              zip(incoming, first.mutations).allSatisfy({ $0.key == $1.key && $0.payload == $1.payload && $0.validVersion && (-9_007_199_254_740_991...9_007_199_254_740_991).contains($0.modifiedAt) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        outbox.removeFirst()
        for (index, record) in incoming.enumerated() {
            let changeSequence = sequence - Int64(incoming.count) + Int64(index) + 1
            if (records[record.key]?.sequence ?? 0) < changeSequence {
                records[record.key] = HostedVersionedRecord(record: record, sequence: changeSequence)
            }
            for batchIndex in outbox.indices where outbox[batchIndex].dependencies[record.key] == first.requestId {
                guard let mutationIndex = outbox[batchIndex].mutations.firstIndex(where: { $0.key == record.key }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                outbox[batchIndex].mutations[mutationIndex].expectedVersion = record.version
                outbox[batchIndex].dependencies.removeValue(forKey: record.key)
            }
        }
    }
}

public struct CalorieJournalEnvelope: Codable, Equatable, Sendable {
    public var document: CalorieDocument
    public var hosted: HostedJournalState?

    public init(document: CalorieDocument, hosted: HostedJournalState? = nil) {
        self.document = document
        self.hosted = hosted
    }
}
