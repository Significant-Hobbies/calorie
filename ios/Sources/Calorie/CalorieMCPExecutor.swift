import Foundation
import CalorieCore
import CloudKit
import PersonalSyncKit

/// The semantic executor never receives an unrestricted record name or replacement payload.
/// Its store is injectable for isolated tests; production commits use the native private database.
@MainActor
protocol CalorieMCPRecordStore {
    func read(_ key: CalorieMCPKey, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord?
    func save(_ writes: [CalorieMCPWrite], validate: @MainActor @Sendable () async throws -> Void) async throws -> [CalorieMCPRecord]
}

@MainActor
struct CalorieMCPExecutor {
    static let capabilities = ["get_journal_record", "create_journal_record", "update_journal_record",
                               "delete_journal_record", "log_saved_food"]
    let store: any CalorieMCPRecordStore
    var now: () -> Date = Date.init

    func execute(_ job: ICloudExecutionJob, validate: @MainActor @Sendable () async throws -> Void) async -> ICloudExecutionOutcome {
        do {
            @MainActor @Sendable func check() async throws {
                try Task.checkCancellation()
                try await validate()
                guard Date.now < job.expiresAt else { throw CalorieMCPError.unavailable }
            }
            try await check()
            let args = try decodeArguments(job.argsJSON)
            let record: CalorieMCPRecord
            let disposition: ICloudExecutionDisposition
            switch job.tool {
            case "get_journal_record":
                try requireKeys(args, ["kind", "id"])
                let key = try CalorieMCPRecordSchema.key(args)
                record = try await requireRecord(key, validate: check)
                disposition = .read
            case "create_journal_record":
                try requireKeys(args, ["kind", "id", "data", "confirm"])
                record = try await create(args, validate: check)
                disposition = .applied
            case "update_journal_record":
                try requireKeys(args, ["kind", "id", "data", "expectedVersion", "confirm"])
                record = try await update(args, validate: check)
                disposition = .applied
            case "delete_journal_record":
                try requireKeys(args, ["kind", "id", "expectedVersion", "confirm"])
                record = try await delete(args, validate: check)
                disposition = .applied
            case "log_saved_food":
                try requireKeys(args, ["id", "foodId", "servings", "meal", "timestamp", "confirm"])
                record = try await log(args, validate: check)
                disposition = .applied
            default: throw CalorieMCPError.invalidInput
            }
            // A write can have committed even if the owner switched or the job
            // expired before its receipt. Never send such a result to a new account.
            do {
                try await check()
                let data = try JSONEncoder().encode(record.publicValue)
                guard data.count <= 12_000 else { throw CalorieMCPError.invalidRecord }
                return ICloudExecutionOutcome(state: disposition, resultJSON: String(decoding: data, as: UTF8.self))
            } catch where disposition == .applied {
                return ICloudExecutionOutcome(state: .indeterminate, errorCode: CalorieMCPError.indeterminate.rawValue)
            }
        } catch let error as CalorieMCPError {
            return ICloudExecutionOutcome(state: error == .indeterminate ? .indeterminate : .rejected, errorCode: error.rawValue)
        } catch is CancellationError {
            return ICloudExecutionOutcome(state: .rejected, errorCode: CalorieMCPError.unavailable.rawValue)
        } catch {
            return ICloudExecutionOutcome(state: .rejected, errorCode: CalorieMCPError.unavailable.rawValue)
        }
    }

    private func decodeArguments(_ input: String) throws -> CalorieMCPFields {
        guard input.utf8.count <= 12_000, let decoded = try? JSONDecoder().decode(CalorieMCPFields.self, from: Data(input.utf8)) else {
            throw CalorieMCPError.invalidInput
        }
        return decoded
    }

    private func requireKeys(_ args: CalorieMCPFields, _ keys: Set<String>) throws {
        // All five qualified operations require a UUID; no singleton settings
        // or other record kinds are dispatched through this consumer.
        guard Set(args.keys) == keys else { throw CalorieMCPError.invalidInput }
        if keys.contains("confirm"), args["confirm"] != .bool(true) { throw CalorieMCPError.invalidInput }
    }

    private func requireRecord(_ key: CalorieMCPKey, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord {
        guard let record = try await store.read(key, validate: validate) else { throw CalorieMCPError.notFound }
        return record
    }

    private func requireVersion(_ args: CalorieMCPFields, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord {
        let key = try CalorieMCPRecordSchema.key(args)
        guard let expected = args["expectedVersion"]?.string, !expected.isEmpty, expected.utf16.count <= 256 else {
            throw CalorieMCPError.invalidInput
        }
        guard let record = try await store.read(key, validate: validate), record.version == expected else {
            throw CalorieMCPError.conflict
        }
        return record
    }

    private func modifiedAt(_ current: CalorieMCPRecord? = nil) -> Int64 {
        max(Int64(now().timeIntervalSince1970 * 1000), (current?.modifiedAt ?? 0) + 1)
    }

    private func save(_ writes: [CalorieMCPWrite], validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord {
        let results = try await store.save(writes, validate: validate)
        guard results.count == writes.count, let first = results.first,
              zip(results, writes).allSatisfy({ record, write in record.key == write.key && record.payload == write.payload }) else {
            // A malformed response after an actual save is ambiguous.
            throw CalorieMCPError.indeterminate
        }
        return first
    }

    private func create(_ args: CalorieMCPFields, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord {
        let key = try CalorieMCPRecordSchema.key(args)
        guard let data = args["data"]?.object else { throw CalorieMCPError.invalidInput }
        let payload = try CalorieMCPRecordSchema.payload(data, key: key)
        if let current = try await store.read(key, validate: validate) {
            guard current.payload == payload else { throw CalorieMCPError.conflict }
            return current
        }
        return try await save([.init(key: key, expectedVersion: nil, modifiedAt: modifiedAt(), payload: payload)], validate: validate)
    }

    private func update(_ args: CalorieMCPFields, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord {
        let current = try await requireVersion(args, validate: validate)
        guard let data = args["data"]?.object else { throw CalorieMCPError.invalidInput }
        var patch = try CalorieMCPRecordSchema.validate(data, kind: current.key.kind, partial: true)
        if current.key.kind == .foodEntry, let existing = current.data {
            patch = try await entryPatch(existing: existing, patch: patch, validate: validate)
        }
        let merged = (current.data ?? [:]).merging(patch) { _, new in new }
        let normalized = try CalorieMCPRecordSchema.payload(merged, key: current.key)
        let payload = (current.payload ?? [:]).merging(normalized) { _, new in new }
        return try await save([.init(key: current.key, expectedVersion: current.version,
                                     modifiedAt: modifiedAt(current), payload: payload)], validate: validate)
    }

    private func entryPatch(existing: CalorieMCPFields, patch: CalorieMCPFields,
                            validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPFields {
        guard patch["nutrients"] == nil, patch["servings"] != nil || patch["foodID"] != nil else { return patch }
        let validated = try CalorieMCPRecordSchema.validate(existing, kind: .foodEntry, partial: false)
        let servings = try CalorieMCPRecordSchema.positive(patch["servings"] ?? validated["servings"])
        let oldFoodID = try CalorieMCPRecordSchema.uuid(validated["foodID"])
        let foodID = try CalorieMCPRecordSchema.uuid(patch["foodID"] ?? validated["foodID"])
        var result = patch
        if let food = try await store.read(.init(kind: .food, id: foodID), validate: validate)?.data {
            let food = try CalorieMCPRecordSchema.validate(food, kind: .food, partial: false)
            result["foodName"] = food["name"]
            let nutrition = try CalorieMCPRecordSchema.nutrients(food["nutrients"]).scaled(by: servings)
            result["nutrients"] = try CalorieMCPRecordSchema.nutritionValue(nutrition)
        } else {
            guard foodID == oldFoodID else { throw CalorieMCPError.invalidInput }
            let oldServings = try CalorieMCPRecordSchema.positive(validated["servings"])
            let nutrition = try CalorieMCPRecordSchema.nutrients(validated["nutrients"]).scaled(by: servings / max(oldServings, 0.0001))
            result["nutrients"] = try CalorieMCPRecordSchema.nutritionValue(nutrition)
        }
        return result
    }

    private func delete(_ args: CalorieMCPFields, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord {
        let current = try await requireVersion(args, validate: validate)
        if current.payload == nil { return current }
        return try await save([.init(key: current.key, expectedVersion: current.version,
                                     modifiedAt: modifiedAt(current), payload: nil)], validate: validate)
    }

    private func log(_ args: CalorieMCPFields, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord {
        let key = CalorieMCPKey(kind: .foodEntry, id: try CalorieMCPRecordSchema.uuid(args["id"]))
        let foodKey = CalorieMCPKey(kind: .food, id: try CalorieMCPRecordSchema.uuid(args["foodId"]))
        let servings = try CalorieMCPRecordSchema.positive(args["servings"])
        let meal = try CalorieMCPRecordSchema.meal(args["meal"])
        let timestamp = try CalorieMCPRecordSchema.timestamp(args["timestamp"])
        if let current = try await store.read(key, validate: validate) {
            guard let entry = current.data,
                  (try? CalorieMCPRecordSchema.uuid(entry["foodID"])) == foodKey.id,
                  entry["servings"] == .number(servings), entry["meal"] == .string(meal.rawValue),
                  entry["timestamp"] == .string(timestamp) else { throw CalorieMCPError.conflict }
            return current
        }
        let food = try await requireRecord(foodKey, validate: validate)
        guard let fields = food.data, fields["isArchived"] == .bool(false), var foodPayload = food.payload else {
            throw CalorieMCPError.notFound
        }
        let validated = try CalorieMCPRecordSchema.validate(fields, kind: .food, partial: false)
        let nutrition = try CalorieMCPRecordSchema.nutrients(validated["nutrients"]).scaled(by: servings)
        guard let foodName = validated["name"] else { throw CalorieMCPError.invalidRecord }
        var entry: CalorieMCPFields = ["foodID": .string(foodKey.id.uuidString), "foodName": foodName,
            "meal": .string(meal.rawValue), "timestamp": .string(timestamp), "servings": .number(servings),
            "nutrients": try CalorieMCPRecordSchema.nutritionValue(nutrition)]
        entry["labels"] = validated["labels"]
        entry["isPackaged"] = validated["isPackaged"]
        foodPayload["lastUsedAt"] = .string(timestamp)
        let time = modifiedAt(food)
        return try await save([
            .init(key: key, expectedVersion: nil, modifiedAt: time, payload: try CalorieMCPRecordSchema.payload(entry, key: key)),
            .init(key: foodKey, expectedVersion: food.version, modifiedAt: time, payload: foodPayload),
        ], validate: validate)
    }
}

/// A version-qualified native CloudKit transport over the existing journal zone.
/// Explicit nil payloads are tombstones; CloudKit records are never physically deleted.
@MainActor
struct CalorieMCPCloudStore: CalorieMCPRecordStore {
    private let database = CKContainer(identifier: "iCloud.com.significanthobbies.calorie").privateCloudDatabase
    private let zone = CKRecordZone.ID(zoneName: CloudKitMirrorTransport.defaultZoneName, ownerName: CKCurrentUserDefaultName)

    private func recordID(_ key: CalorieMCPKey) -> CKRecord.ID { CKRecord.ID(recordName: key.recordName, zoneID: zone) }

    private func decode(_ record: CKRecord, key: CalorieMCPKey) throws -> CalorieMCPRecord {
        guard record.recordID.recordName == key.recordName, record.recordID.zoneID.zoneName == zone.zoneName,
              record.recordType == CloudKitMirrorTransport.defaultRecordType,
              let version = record.recordChangeTag, !version.isEmpty,
              let modifiedAt = record["modifiedAt"] as? Date else { throw CalorieMCPError.invalidRecord }
        let millis = modifiedAt.timeIntervalSince1970 * 1000
        guard millis.isFinite, millis > Double(Int64.min), millis < Double(Int64.max - 1024) else { throw CalorieMCPError.invalidRecord }
        let payload: CalorieMCPFields?
        if let raw = record["payload"] {
            guard let bytes = raw as? Data, let fields = try? JSONDecoder().decode(CalorieMCPFields.self, from: bytes) else {
                throw CalorieMCPError.invalidRecord
            }
            payload = fields
        } else { payload = nil }
        try CalorieMCPRecordSchema.validateIdentity(payload, key: key)
        return CalorieMCPRecord(key: key, version: version, modifiedAt: Int64(millis.rounded()), payload: payload)
    }

    private func fetch(_ keys: [CalorieMCPKey], validate: @MainActor @Sendable () async throws -> Void) async throws -> [CalorieMCPKey: CKRecord] {
        try await validate()
        let result = try await database.records(for: keys.map(recordID))
        try await validate()
        var records: [CalorieMCPKey: CKRecord] = [:]
        for key in keys {
            guard let item = result[recordID(key)] else { throw CalorieMCPError.invalidRecord }
            switch item {
            case let .success(record):
                _ = try decode(record, key: key)
                records[key] = record
            case let .failure(error):
                guard let cloudError = error as? CKError, cloudError.code == .unknownItem else { throw error }
            }
        }
        return records
    }

    func read(_ key: CalorieMCPKey, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord? {
        try await fetch([key], validate: validate)[key].map { try decode($0, key: key) }
    }

    func save(_ writes: [CalorieMCPWrite], validate: @MainActor @Sendable () async throws -> Void) async throws -> [CalorieMCPRecord] {
        guard !writes.isEmpty, Set(writes.map(\.key)).count == writes.count else { throw CalorieMCPError.invalidInput }
        try await validate()
        let existingZone = try await database.recordZone(for: zone)
        guard existingZone.capabilities.contains(.atomic) else { throw CalorieMCPError.unavailable }
        let current = try await fetch(writes.map(\.key), validate: validate)
        let saving = try writes.map { write in
            let record = current[write.key]
            guard record?.recordChangeTag == write.expectedVersion else { throw CalorieMCPError.conflict }
            if let record {
                let value = try decode(record, key: write.key)
                guard write.modifiedAt > value.modifiedAt else { throw CalorieMCPError.conflict }
            }
            try CalorieMCPRecordSchema.validateIdentity(write.payload, key: write.key)
            let destination = record ?? CKRecord(recordType: CloudKitMirrorTransport.defaultRecordType, recordID: recordID(write.key))
            destination["modifiedAt"] = Date(timeIntervalSince1970: Double(write.modifiedAt) / 1000) as CKRecordValue
            destination["appendOnly"] = 0 as CKRecordValue
            if let payload = write.payload {
                let encoder = JSONEncoder()
                let object = try JSONSerialization.jsonObject(with: encoder.encode(payload))
                destination["payload"] = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) as CKRecordValue
            } else { destination["payload"] = nil }
            return destination
        }
        try await validate()
        // The entire entry/food pair lives in the same custom zone. A native
        // CloudKit change-tag conflict must not permit a partial log commit.
        do {
            let result = try await database.modifyRecords(saving: saving, deleting: [],
                                                          savePolicy: .ifServerRecordUnchanged, atomically: true)
            guard Set(result.saveResults.keys) == Set(writes.map { recordID($0.key) }) else {
                throw CalorieMCPError.indeterminate
            }
            let failures = result.saveResults.values.compactMap { value -> Error? in
                if case let .failure(error) = value { return error }
                return nil
            }
            if !failures.isEmpty {
                guard failures.count == writes.count else { throw CalorieMCPError.indeterminate }
                throw Self.atomicFailure(failures)
            }
            let records = try writes.map { write in
                guard let saved = result.saveResults[recordID(write.key)] else { throw CalorieMCPError.indeterminate }
                return try decode(saved.get(), key: write.key)
            }
            try await validate()
            return records
        } catch CalorieMCPError.conflict {
            throw CalorieMCPError.conflict
        } catch {
            // A transport error/cancellation after submission might have committed.
            // Only a definitive atomic version rejection authorizes a conflict response.
            throw Self.atomicFailure([error])
        }
    }

    static func atomicFailure(_ errors: [Error]) -> CalorieMCPError {
        let failures = errors.flatMap { error -> [Error] in
            if let cloudError = error as? CKError, cloudError.code == .partialFailure,
               let partial = cloudError.partialErrorsByItemID {
                return Array(partial.values)
            }
            return [error]
        }
        let codes = failures.compactMap { ($0 as? CKError)?.code }
        guard codes.count == failures.count, codes.contains(.serverRecordChanged),
              codes.allSatisfy({ $0 == .serverRecordChanged || $0 == .batchRequestFailed }) else {
            return .indeterminate
        }
        return .conflict
    }
}
