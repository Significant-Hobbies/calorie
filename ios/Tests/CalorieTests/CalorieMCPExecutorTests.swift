import CalorieCore
import CloudKit
import Foundation
import PersonalSyncKit
import XCTest
@testable import Calorie

@MainActor
final class CalorieMCPExecutorTests: XCTestCase {
    func testSavedFoodLogIsVersionedAtomicAndIdempotent() async throws {
        let harness = MCPExecutorFixture()
        let first = await harness.execute("create_journal_record", args: harness.createFood)
        let food = try harness.record(first, state: .applied)
        XCTAssertEqual(food["version"], .string("1"))
        let replay = await harness.execute("create_journal_record", args: harness.createFood)
        XCTAssertEqual(try harness.record(replay, state: .applied), food)
        XCTAssertEqual(harness.store.batches.count, 1)

        let logged = await harness.execute("log_saved_food", args: harness.log)
        let entry = try harness.record(logged, state: .applied)
        XCTAssertEqual(entry["id"], .string(harness.entryID.uuidString.lowercased()))
        XCTAssertEqual(entry["data"]?.object?["timestamp"], .string("2026-12-21T06:31:00Z"))
        XCTAssertEqual(entry["data"]?.object?["nutrients"]?.object?["calories"], .number(25))
        XCTAssertEqual(entry["data"]?.object?["nutrients"]?.object?["protein"], .number(2.5))
        XCTAssertEqual(harness.store.batches.last?.map(\.key.kind), [.foodEntry, .food])
        XCTAssertEqual(harness.store.batches.last?.map(\.modifiedAt).first, harness.store.batches.last?.map(\.modifiedAt).last)
        let savedFood = try XCTUnwrap(harness.store.records[harness.foodKey])
        XCTAssertEqual(savedFood.data?["lastUsedAt"], .string("2026-12-21T06:31:00Z"))
        XCTAssertEqual(harness.store.batches.last?.last?.expectedVersion, "1")

        let sameLog = await harness.execute("log_saved_food", args: harness.log)
        XCTAssertEqual(try harness.record(sameLog, state: .applied), entry)
        XCTAssertEqual(harness.store.batches.count, 2)
        var different = harness.log
        different["servings"] = .number(2)
        let conflict = await harness.execute("log_saved_food", args: different)
        XCTAssertEqual(conflict.state, .rejected)
        XCTAssertEqual(conflict.errorCode, "conflict")
        XCTAssertEqual(harness.store.batches.count, 2)
    }

    func testVersionedUpdateUsesNativeFoodScalingAndPreservesUnknownFieldsThenTombstones() async throws {
        let harness = MCPExecutorFixture()
        _ = await harness.execute("create_journal_record", args: harness.createFood)
        let logged = await harness.execute("log_saved_food", args: harness.log)
        let original = try harness.record(logged, state: .applied)
        let originalVersion = try XCTUnwrap(original["version"])
        let previous = try XCTUnwrap(harness.store.records[harness.entryKey])
        var fields = try XCTUnwrap(previous.payload)
        fields["futureNativeField"] = .string("retained")
        harness.store.records[harness.entryKey] = .init(key: previous.key, version: previous.version,
                                                         modifiedAt: previous.modifiedAt, payload: fields)
        let patch: CalorieMCPFields = ["kind": .string("foodEntry"), "id": .string(harness.entryID.uuidString),
            "data": .object(["servings": .number(1.5)]), "expectedVersion": originalVersion, "confirm": .bool(true)]
        let updated = await harness.execute("update_journal_record", args: patch)
        let record = try harness.record(updated, state: .applied)
        XCTAssertNotEqual(record["version"], originalVersion)
        XCTAssertEqual(record["data"]?.object?["nutrients"]?.object?["calories"], .number(30))
        XCTAssertEqual(record["data"]?.object?["nutrients"]?.object?["carbohydrates"], .number(4.5))
        XCTAssertEqual(harness.store.records[harness.entryKey]?.payload?["futureNativeField"], .string("retained"))
        XCTAssertNil(record["data"]?.object?["futureNativeField"])
        let stale = await harness.execute("update_journal_record", args: patch)
        XCTAssertEqual(stale.errorCode, "conflict")

        let expected = try XCTUnwrap(record["version"])
        let delete: CalorieMCPFields = ["kind": .string("foodEntry"), "id": .string(harness.entryID.uuidString),
            "expectedVersion": expected, "confirm": .bool(true)]
        let deleted = await harness.execute("delete_journal_record", args: delete)
        let tombstone = try harness.record(deleted, state: .applied)
        XCTAssertEqual(tombstone["data"], .null)
        let fetched = await harness.execute("get_journal_record", args: ["kind": .string("foodEntry"), "id": .string(harness.entryID.uuidString)])
        XCTAssertEqual(try harness.record(fetched, state: .read), tombstone)
        XCTAssertNil(harness.store.records[harness.entryKey]?.payload)
        let retry = await harness.execute("log_saved_food", args: harness.log)
        XCTAssertEqual(retry.errorCode, "conflict", "A retry must not revive a deleted entry")
    }

    func testInvalidInputAndFailedOwnerCheckDoNotWrite() async throws {
        let harness = MCPExecutorFixture()
        var invalid = harness.createFood
        invalid["confirm"] = .bool(false)
        let missingConfirmation = await harness.execute("create_journal_record", args: invalid)
        XCTAssertEqual(missingConfirmation.errorCode, "invalid_input")
        invalid = harness.createFood
        invalid["kind"] = .string("profile")
        let unsupportedKind = await harness.execute("create_journal_record", args: invalid)
        XCTAssertEqual(unsupportedKind.errorCode, "invalid_input")
        invalid = harness.createFood
        var fields = try XCTUnwrap(invalid["data"]?.object)
        fields["arbitraryField"] = .string("unsafe")
        invalid["data"] = .object(fields)
        let unknownField = await harness.execute("create_journal_record", args: invalid)
        XCTAssertEqual(unknownField.errorCode, "invalid_input")
        XCTAssertTrue(harness.store.batches.isEmpty)

        harness.store.beforeSave = { throw CalorieMCPError.unavailable }
        let denied = await harness.execute("create_journal_record", args: harness.createFood)
        XCTAssertEqual(denied.state, .rejected)
        XCTAssertTrue(harness.store.batches.isEmpty)
        harness.store.beforeSave = nil
        _ = await harness.execute("create_journal_record", args: harness.createFood)
        var archived = harness.createFood
        archived["data"] = .object(["isArchived": .bool(true)])
        archived["expectedVersion"] = .string("1")
        _ = await harness.execute("update_journal_record", args: archived)
        let failedLog = await harness.execute("log_saved_food", args: harness.log)
        XCTAssertEqual(failedLog.errorCode, "not_found")
        XCTAssertNil(harness.store.records[harness.entryKey])
    }

    func testExpiredRequestAndInvalidCalendarTimestampDoNotWrite() async throws {
        let harness = MCPExecutorFixture()
        let expired = try harness.job("create_journal_record", args: harness.createFood, expiresAt: .distantPast)
        let outcome = await harness.executor.execute(expired, validate: {})
        XCTAssertEqual(outcome.errorCode, "unavailable")
        XCTAssertTrue(harness.store.batches.isEmpty)

        _ = await harness.execute("create_journal_record", args: harness.createFood)
        var arguments = harness.log
        for badDate in ["2026-02-30T12:00:00Z", "2026-12-21T24:01:00Z", "2026-12-21T12:60:00Z"] {
            arguments["timestamp"] = .string(badDate)
            let result = await harness.execute("log_saved_food", args: arguments)
            XCTAssertEqual(result.errorCode, "invalid_input")
        }
        XCTAssertEqual(harness.store.batches.count, 1)
        XCTAssertEqual(try CalorieMCPRecordSchema.timestamp(.string("2026-12-21T12:01+05:30")), "2026-12-21T06:31:00Z")
        XCTAssertEqual(try CalorieMCPRecordSchema.timestamp(.string("2026-12-21T06:31:00.999999Z")), "2026-12-21T06:31:00Z")
    }

    func testAtomicConflictRecognizesFailedSiblingAndPartialFailure() {
        let conflict = NSError(domain: CKErrorDomain, code: CKError.Code.serverRecordChanged.rawValue)
        let sibling = NSError(domain: CKErrorDomain, code: CKError.Code.batchRequestFailed.rawValue)
        let network = NSError(domain: CKErrorDomain, code: CKError.Code.networkFailure.rawValue)
        let partial = NSError(domain: CKErrorDomain, code: CKError.Code.partialFailure.rawValue,
                              userInfo: [CKPartialErrorsByItemIDKey: ["food": conflict, "entry": sibling]])
        XCTAssertEqual(CalorieMCPCloudStore.atomicFailure([sibling, conflict]), .conflict)
        XCTAssertEqual(CalorieMCPCloudStore.atomicFailure([partial]), .conflict)
        XCTAssertEqual(CalorieMCPCloudStore.atomicFailure([conflict, network]), .indeterminate)
        XCTAssertEqual(CalorieMCPCloudStore.atomicFailure([sibling]), .indeterminate)
    }

    func testUnconfirmedAtomicResponseDoesNotInventAReceiptOrReplay() async throws {
        let harness = MCPExecutorFixture()
        _ = await harness.execute("create_journal_record", args: harness.createFood)
        harness.store.loseSaveResponse = true
        let result = await harness.execute("log_saved_food", args: harness.log)
        XCTAssertEqual(result.state, .indeterminate)
        XCTAssertEqual(result.errorCode, "execution_unconfirmed")
        XCTAssertNil(result.resultJSON)
        XCTAssertEqual(harness.store.batches.count, 2, "The executor attempted the atomic operation once")
        XCTAssertEqual(harness.store.batches.last?.count, 2)
    }
}

@MainActor
final class TestCalorieMCPStore: CalorieMCPRecordStore {
    var records: [CalorieMCPKey: CalorieMCPRecord] = [:]
    var batches: [[CalorieMCPWrite]] = []
    var beforeSave: (() async throws -> Void)?
    var onCommit: (([CalorieMCPWrite]) async throws -> Void)?
    var loseSaveResponse = false
    private var version = 0

    func read(_ key: CalorieMCPKey, validate: @MainActor @Sendable () async throws -> Void) async throws -> CalorieMCPRecord? {
        try await validate()
        return records[key]
    }

    func save(_ writes: [CalorieMCPWrite], validate: @MainActor @Sendable () async throws -> Void) async throws -> [CalorieMCPRecord] {
        try await beforeSave?()
        try await validate()
        guard writes.allSatisfy({ records[$0.key]?.version == $0.expectedVersion }) else { throw CalorieMCPError.conflict }
        batches.append(writes)
        let result = writes.map { write in
            version += 1
            let record = CalorieMCPRecord(key: write.key, version: String(version), modifiedAt: write.modifiedAt, payload: write.payload)
            records[write.key] = record
            return record
        }
        try await onCommit?(writes)
        if loseSaveResponse { throw CalorieMCPError.indeterminate }
        try await validate()
        return result
    }
}

@MainActor
struct MCPExecutorFixture {
    let foodID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let entryID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    let store = TestCalorieMCPStore()
    var foodKey: CalorieMCPKey { .init(kind: .food, id: foodID) }
    var entryKey: CalorieMCPKey { .init(kind: .foodEntry, id: entryID) }
    var executor: CalorieMCPExecutor { CalorieMCPExecutor(store: store, now: { Date(timeIntervalSince1970: 1_797_834_700) }) }
    var createFood: CalorieMCPFields {
        ["kind": .string("food"), "id": .string(foodID.uuidString), "confirm": .bool(true), "data": .object([
            "name": .string("Test food"), "servingName": .string("test serving"), "isFavorite": .bool(false),
            "isArchived": .bool(false), "isCustom": .bool(true), "nutrients": .object(["calories": .number(20),
                "protein": .number(2), "carbohydrates": .number(3), "fat": .number(0), "fibre": .number(1)])])]
    }
    var log: CalorieMCPFields {
        ["id": .string(entryID.uuidString), "foodId": .string(foodID.uuidString), "servings": .number(1.25),
            "meal": .string("Snack"), "timestamp": .string("2026-12-21T12:01:00+05:30"), "confirm": .bool(true)]
    }

    func job(_ tool: String, args: CalorieMCPFields, expiresAt: Date = .now.addingTimeInterval(60),
             ownerFingerprint: String? = nil) throws -> ICloudExecutionJob {
        let data = try JSONEncoder().encode(args)
        return .init(jobId: String(repeating: "a", count: 64), claimId: String(repeating: "b", count: 64),
                     tool: tool, argsJSON: String(decoding: data, as: UTF8.self), expiresAt: expiresAt, verifiedOwnerFingerprint: ownerFingerprint)
    }

    func execute(_ tool: String, args: CalorieMCPFields) async -> ICloudExecutionOutcome {
        guard let job = try? job(tool, args: args) else { fatalError("Invalid test fixture") }
        return await executor.execute(job, validate: {})
    }

    func record(_ outcome: ICloudExecutionOutcome, state: ICloudExecutionDisposition) throws -> CalorieMCPFields {
        XCTAssertEqual(outcome.state, state)
        return try JSONDecoder().decode(CalorieMCPFields.self, from: Data(try XCTUnwrap(outcome.resultJSON).utf8))
    }
}
