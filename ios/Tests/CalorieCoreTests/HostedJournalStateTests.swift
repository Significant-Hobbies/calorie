import CalorieCore
import Foundation
import XCTest

final class HostedJournalStateTests: XCTestCase {
    private func state() -> HostedJournalState {
        var state = HostedJournalState(phase: .active, ownerFingerprint: String(repeating: "a", count: 64))
        state.epoch = UUID().uuidString.lowercased()
        return state
    }

    func testDurableBatchDependencyAndReceiptDoNotAdvancePullCursor() throws {
        var state = state()
        let id = UUID().uuidString.lowercased()
        let create = HostedJournalMutation(kind: "food", id: id, payload: "first", expectedVersion: nil)
        try state.enqueue([create])
        let first = state.outbox[0].requestId
        state.outbox[0].wirePayload = Data("exact reserved request".utf8)
        try state.enqueue([HostedJournalMutation(kind: "food", id: id, payload: "second", expectedVersion: nil)])
        XCTAssertEqual(state.outbox[1].dependencies[create.key], first)
        XCTAssertNil(state.outbox[1].mutations[0].expectedVersion)
        let version = UUID().uuidString.lowercased()
        let committed = HostedJournalRecord(kind: "food", id: id, version: version, modifiedAt: 123, payload: "first")
        try state.acceptReceipt(records: [committed], sequence: 6)
        XCTAssertEqual(state.cursor, 0)
        XCTAssertEqual(state.records[create.key]?.sequence, 6)
        XCTAssertEqual(state.outbox.count, 1)
        XCTAssertEqual(state.outbox[0].mutations[0].expectedVersion, version)
        XCTAssertTrue(state.outbox[0].dependencies.isEmpty)
        XCTAssertNil(state.outbox[0].wirePayload)
    }

    func testMismatchedReceiptLeavesPendingBatchReserved() throws {
        var state = state()
        let id = UUID().uuidString.lowercased()
        try state.enqueue([HostedJournalMutation(kind: "food", id: id, payload: "original", expectedVersion: nil)])
        state.outbox[0].wirePayload = Data("original request".utf8)
        let original = state
        XCTAssertThrowsError(try state.acceptReceipt(records: [HostedJournalRecord(kind: "food", id: id, version: UUID().uuidString.lowercased(), modifiedAt: 1, payload: "different")], sequence: 1))
        XCTAssertEqual(state, original)
    }

    func testAtomicEnvelopePreservesOutboxAndRejectsLegacyOverwrite() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "journal.json")
        let store = CalorieStore(fileURL: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = CalorieDocument()
        try await store.save(original)
        var state = state()
        let id = UUID().uuidString.lowercased()
        try state.enqueue([HostedJournalMutation(kind: "dailyNote", id: "2026-12-23", payload: "pending note", expectedVersion: nil), HostedJournalMutation(kind: "food", id: id, payload: nil, expectedVersion: nil)])
        state.outbox[0].wirePayload = Data("reserved".utf8)
        let envelope = CalorieJournalEnvelope(document: original, hosted: state)
        try await store.saveEnvelope(envelope)
        let loaded = try await CalorieStore(fileURL: url).loadEnvelope()
        XCTAssertEqual(loaded, envelope)
        do { try await store.save(CalorieDocument()); XCTFail("A legacy save discarded hosted state") }
        catch { }
        let afterRejectedSave = try await store.loadEnvelope()
        XCTAssertEqual(afterRejectedSave, envelope)
    }

    func testManifestUsesExactUtf8AndSignedSourceStamp() {
        let one = HostedSnapshotRecord(kind: "dailyNote", id: "2026-12-23", payload: "{\"text\":\"café\"}", sourceModifiedAt: -123)
        let two = HostedSnapshotRecord(kind: "food", id: "00000000-0000-4000-8000-000000000001", payload: nil, sourceModifiedAt: 0)
        let first = HostedJournalMigration(sourceToken: Data([1]), snapshot: [one, two])
        let second = HostedJournalMigration(sourceToken: Data([2]), snapshot: [two, one])
        XCTAssertEqual(first.digest, second.digest)
        XCTAssertEqual(first.digest, "62d530adf4f919220407ed1d63e102f850ac50d42c68ce6fb7d41aaa13191bfd")
    }
}
