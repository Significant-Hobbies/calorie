import CalorieCore
import Foundation
import PersonalSyncKit
import XCTest
@testable import Calorie

private actor HostedSourceFixture: CalorieHostedSource {
    let fingerprint = CalorieCloudOwner.fingerprint(for: "synthetic-hosted-owner")
    private(set) var marker = false
    private(set) var verifiedUnchanged = false
    private(set) var markerAttempts = 0
    private var failMarkerOnce = false
    init(marker: Bool = false) { self.marker = marker }
    func verifiedFingerprint(mayBind: Bool) async throws -> String { fingerprint }
    func markerExists(expected: String?) async throws -> Bool { marker }
    func requireSourceWritable() async throws { if marker { throw CalorieHostedCloudFence.Failure.hostedMarker } }
    func create(expected: String) async throws {
        markerAttempts += 1
        if failMarkerOnce { failMarkerOnce = false; throw HostedJournalError.networkUnavailable }
        marker = true
    }
    func failNextMarkerCreation() { failMarkerOnce = true }
    func removeAfterCancellation(expected: String) async throws { marker = false }
    func snapshot(expected: String) async throws -> (records: [MirrorRecord], token: Data) {
        guard marker else { throw CalorieHostedCloudFence.Failure.invalidSource }
        return ([], Data("frozen source".utf8))
    }
    func verifyUnchanged(token: Data, expected: String) async throws {
        guard marker, token == Data("frozen source".utf8) else { throw CalorieHostedCloudFence.Failure.sourceChanged }
        verifiedUnchanged = true
    }
}

private actor HostedMirrorFixture: MirrorTransport {
    let id = "synthetic-iCloud"
    private(set) var pushes = 0
    func availability() async -> MirrorAvailability { .available }
    func pull(since token: Data?) async throws -> MirrorPullPage { MirrorPullPage(records: [], nextToken: nil) }
    func push(_ records: [MirrorRecord]) async throws { pushes += 1 }
}

private actor HostedTransportFixture: CalorieHostedTransport {
    let epoch = UUID().uuidString.lowercased()
    private var identity = HostedJournalIdentityStatus.notEnrolled
    private var remoteEnrolled = false
    private var deviceID = String(repeating: "d", count: 64)
    private var preflightError: HostedJournalError?
    private var loseFinishAck = false
    private(set) var finishCalls = 0
    private(set) var abortCalls = 0
    private(set) var authorityCalls = 0
    private(set) var changesCalls = 0
    private var delay: Duration?
    private var nextAuthorityError: HostedJournalError?
    private var onNextAuthority: (@Sendable () async -> Void)?
    private var active = false
    private var frozen = false
    private var cancelled = false
    private var mcpAllowed = false
    private var pendingScreen: ScreenRequest?
    private(set) var screenAnswers: [Data] = []
    func requestScreen(_ request: ScreenRequest) { pendingScreen = request }
    func foregroundStatus() async throws -> (HostedJournalAuthority, ScreenRequest?) {
        (try await authority(), pendingScreen)
    }
    private var consentRevision: Int64 = 1
    private(set) var authorizeCalls = 0
    private var frozenSequence = 0
    private(set) var eraseCalls: [Data] = []
    private var loseEraseAck = true
    private var changes: [HostedVersionedRecord] = []
    private var stageReceipts: [String: CalorieHostedWire.Receipt] = [:]
    private var commitReceipts: [String: CalorieHostedWire.Receipt] = [:]
    private(set) var stageCalls: [Data] = []
    private(set) var commitCalls: [Data] = []
    private(set) var stagedKinds: Set<String> = []
    private var loseStageAck = true
    private var loseCommitAck = true
    private let store: CalorieStore
    private let source: HostedSourceFixture

    init(store: CalorieStore, source: HostedSourceFixture) {
        self.store = store
        self.source = source
    }

    func localIdentityStatus() async throws -> HostedJournalIdentityStatus { identity }
    func localDeviceID() async throws -> String? { identity == .notEnrolled ? nil : deviceID }
    func failNextPreflight(_ error: HostedJournalError) { preflightError = error }
    func loseNextFinishAcknowledgement() { loseFinishAck = true }
    func replaceSignerForTest() { deviceID = String(repeating: "e", count: 64) }
    func seedRemoteStagingForRecovery() { remoteEnrolled = true; identity = .enrolled }
    func beforeNextAuthority(_ action: @escaping @Sendable () async -> Void) { onNextAuthority = action }
    func enroll(ticket: String, confirmed: Bool, beforeFinish: (@Sendable (String) async throws -> Void)?) async throws -> HostedJournalAuthority {
        guard confirmed, ticket.count == 64 else { throw HostedJournalError.invalidTicket }
        if let error = preflightError { preflightError = nil; throw error }
        identity = .pendingEnrollment
        try await beforeFinish?(deviceID)
        let local = try await store.loadEnvelope().hosted
        guard await source.marker, local?.deviceID == deviceID, local?.phase == .preparing || local?.phase == .recovering || local?.phase == .staging || local?.phase == .retired else { throw HostedJournalError.confirmationRequired }
        finishCalls += 1
        remoteEnrolled = true
        if loseFinishAck { loseFinishAck = false; throw HostedJournalError.networkUnavailable }
        identity = .enrolled
        return try await authority()
    }

    func simulateNetworkDelay(_ value: Duration?) { delay = value }
    func failNextAuthority() { nextAuthorityError = .networkUnavailable }
    func acknowledgeNextCommit() { loseCommitAck = false }

    func authority() async throws -> HostedJournalAuthority {
        authorityCalls += 1
        if let delay { try await Task.sleep(for: delay) }
        if let error = nextAuthorityError { nextAuthorityError = nil; throw error }
        guard identity != .notEnrolled else { throw HostedJournalError.enrollmentRequired }
        guard remoteEnrolled else { throw HostedJournalError.server(code: "busy", status: 409) }
        identity = .enrolled
        let data = try JSONSerialization.data(withJSONObject: ["epoch": epoch, "state": cancelled ? "cancelled" : frozen ? "frozen" : active ? "active" : "staging", "sequence": frozen ? frozenSequence : changes.count,
                                                               "consentRevision": consentRevision, "mcpAllowed": mcpAllowed, "nativeAllowed": !frozen && !cancelled, "nativeRevision": frozen || cancelled ? 2 : 1])
        let result = try CalorieHostedWire.decode(HostedJournalAuthority.self, from: data)
        if let action = onNextAuthority { onNextAuthority = nil; await action() }
        return result
    }

    func forgetRetiredEnrollment(confirmed: Bool) async throws { identity = .notEnrolled }
    func resetLocalKeyForRecovery(confirmed: Bool) async throws { identity = .notEnrolled; deviceID = String(repeating: "e", count: 64) }

    func request(_ operation: HostedJournalOperation, payload: Data, confirmed: Bool) async throws -> Data {
        switch operation {
        case .semantic:
            guard confirmed else { throw HostedJournalError.confirmationRequired }
            if let delay { try await Task.sleep(for: delay) }
            screenAnswers.append(payload)
            return Data("{}".utf8)
        case .stage:
            stageCalls.append(payload)
            let request = try CalorieHostedWire.decode(CalorieHostedWire.Stage.self, from: payload)
            if let receipt = stageReceipts[request.requestId] { return try CalorieHostedWire.encode(receipt) }
            let records = request.records.map { item in
                stagedKinds.insert(item.kind)
                return HostedJournalRecord(kind: item.kind, id: item.id, version: UUID().uuidString.lowercased(), modifiedAt: item.sourceModifiedAt, payload: item.payload)
            }
            let receipt = commit(records)
            stageReceipts[request.requestId] = receipt
            if loseStageAck { loseStageAck = false; throw HostedJournalError.networkUnavailable }
            return try CalorieHostedWire.encode(receipt)
        case .activate:
            let request = try CalorieHostedWire.decode(CalorieHostedWire.Activate.self, from: payload)
            guard confirmed, await source.verifiedUnchanged, request.count == changes.count, request.epoch == epoch else { throw HostedJournalError.invalidPayload }
            active = true
            mcpAllowed = true
            consentRevision += 1
            return try CalorieHostedWire.encode(await authority())
        case .abort:
            let request = try CalorieHostedWire.decode(CalorieHostedWire.Epoch.self, from: payload)
            guard confirmed, !active, !frozen, request.epoch == epoch else { throw HostedJournalError.invalidPayload }
            abortCalls += 1
            cancelled = true
            mcpAllowed = false
            consentRevision += 1
            return try CalorieHostedWire.encode(await authority())
        case .commit:
            commitCalls.append(payload)
            let request = try CalorieHostedWire.decode(CalorieHostedWire.Commit.self, from: payload)
            if let receipt = commitReceipts[request.requestId] { return try CalorieHostedWire.encode(receipt) }
            guard active, request.epoch == epoch else { throw HostedJournalError.invalidPayload }
            for mutation in request.mutations {
                let current = changes.last { $0.record.key == mutation.key }?.record
                guard current?.version == mutation.expectedVersion, current != nil || mutation.payload != nil else { throw HostedJournalError.server(code: "conflict", status: 409) }
            }
            let records = request.mutations.map { item in
                HostedJournalRecord(kind: item.kind, id: item.id, version: UUID().uuidString.lowercased(), modifiedAt: 100, payload: item.payload)
            }
            let receipt = commit(records)
            commitReceipts[request.requestId] = receipt
            if loseCommitAck { loseCommitAck = false; throw HostedJournalError.networkUnavailable }
            return try CalorieHostedWire.encode(receipt)
        case .authorizeMcp:
            let request = try CalorieHostedWire.decode(CalorieHostedWire.AuthorizeMcp.self, from: payload)
            guard confirmed, request.confirm, request.epoch == epoch, request.consentRevision == consentRevision,
                  active, !frozen, !mcpAllowed else { throw HostedJournalError.invalidPayload }
            authorizeCalls += 1
            consentRevision += 1
            mcpAllowed = true
            return try CalorieHostedWire.encode(await authority())
        case .erase:
            eraseCalls.append(payload)
            let request = try CalorieHostedWire.decode(CalorieHostedWire.Erase.self, from: payload)
            var latest: [String: HostedVersionedRecord] = [:]
            for change in changes { latest[change.record.key] = change }
            var exported = HostedJournalState(phase: .active, ownerFingerprint: String(repeating: "a", count: 64))
            exported.epoch = epoch
            exported.cursor = Int64(changes.count)
            exported.records = latest
            let proof = try HostedJournalExportProof(state: exported)
            guard confirmed, request.confirm, request.epoch == proof.epoch, request.sequence == proof.sequence,
                  request.count == proof.count, request.digest == proof.digest else { throw HostedJournalError.server(code: "conflict", status: 409) }
            frozenSequence = changes.count
            frozen = true
            mcpAllowed = false
            consentRevision += 1
            changes.removeAll()
            stageReceipts.removeAll()
            commitReceipts.removeAll()
            if loseEraseAck { loseEraseAck = false; throw HostedJournalError.networkUnavailable }
            return try CalorieHostedWire.encode(await authority())
        case .changes:
            changesCalls += 1
            if let delay { try await Task.sleep(for: delay) }
            let request = try CalorieHostedWire.decode(CalorieHostedWire.Changes.self, from: payload)
            let page = Array(changes.filter { $0.sequence > request.cursor }.prefix(request.limit))
            let cursor = page.last?.sequence ?? request.cursor
            return try CalorieHostedWire.encode(CalorieHostedWire.Page(changes: page, nextCursor: cursor, hasMore: cursor < Int64(changes.count)))
        default: throw HostedJournalError.invalidPayload
        }
    }

    func revokeMcpForTest() { mcpAllowed = false; consentRevision += 1 }

    func changeRemoteFoodForTest(id: String) throws -> String {
        guard let prior = changes.last(where: { $0.record.key == "food:\(id)" })?.record,
              let payload = prior.payload, var object = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              var nutrients = object["nutrients"] as? [String: Any] else { throw HostedJournalError.invalidPayload }
        object["name"] = "Remote title"
        object["futureRemoteField"] = "keep new remote value"
        nutrients["futureRemoteNutrient"] = 7
        object["nutrients"] = nutrients
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let version = UUID().uuidString.lowercased()
        _ = commit([HostedJournalRecord(kind: "food", id: id, version: version, modifiedAt: 200, payload: String(decoding: data, as: UTF8.self))])
        return version
    }

    func currentPayloadForTest(key: String) -> String? { changes.last { $0.record.key == key }?.record.payload }

    func appendMalformedProfileForTest() {
        let record = HostedJournalRecord(kind: "profile", id: CalorieMirrorNaming.profileID, version: UUID().uuidString.lowercased(), modifiedAt: 123, payload: #"{"recordType":"profile","name":"incomplete"}"#)
        _ = commit([record])
    }

    private func commit(_ records: [HostedJournalRecord]) -> CalorieHostedWire.Receipt {
        for record in records { changes.append(HostedVersionedRecord(record: record, sequence: Int64(changes.count + 1))) }
        return CalorieHostedWire.Receipt(records: records, sequence: Int64(changes.count))
    }
}

@MainActor
final class CalorieHostedJournalTests: XCTestCase {
    @MainActor
    func testCatalogueAndCustomPlan() throws {
        XCTAssertEqual(ExerciseCatalogue.terms.count, 99)
        let plan = Workout("Core", exercises: [Exercise("Alternating bicycle", demoID: "Air_Bike")], template: true)
        let restored = try JSONDecoder().decode(Workout.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(restored.exercises.first?.prescription, "1 set × 8 reps")
        XCTAssertTrue(restored.isValid)
        XCTAssertEqual(restored.copy().exercises.first?.demoID, "Air_Bike")
        XCTAssertEqual(ExerciseCatalogue.matches("alternating bicycle", training: [restored]), ["Alternating bicycle"])
        XCTAssertTrue(ExerciseCatalogue.matches("flat bench", training: []).contains("Bench press"))
        XCTAssertFalse(Workout("Invalid", exercises: [Exercise("Row", demoID: "../bad")]).isValid)
    }

    private func model(store: CalorieStore, source: HostedSourceFixture, client: HostedTransportFixture, mirror: HostedMirrorFixture) -> AppModel {
        let directory = store.fileURL.deletingLastPathComponent()
        let runtime = MirrorRuntime(transports: [mirror], store: MirrorBookkeepingStore(fileURL: directory.appending(path: "mirror.json")))
        let owner = CalorieCloudOwner(fileURL: directory.appending(path: "owner")) { "synthetic-hosted-owner" }
        let model = AppModel(store: store, useCloudKit: true, mirror: runtime, cloudOwner: owner, hostedClient: client, hostedFence: source)
        model.setCloudAccess(true)
        model.setMCPRenewalForegroundActive(true)
        return model
    }

    private func settledHostedFixture(directory: URL) async throws -> (AppModel, HostedTransportFixture, CalorieStore) {
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let native = model(store: store, source: source, client: client, mirror: HostedMirrorFixture())
        await native.load()
        await native.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        await native.connectHosted(ticket: "", confirmed: true)
        native.setMCPRenewalForegroundActive(false)
        while native.isSyncing { await Task.yield() }
        native.setMCPRenewalForegroundActive(true)
        await native.syncNow()
        XCTAssertEqual(native.document.syncState, .synced)
        return (native, client, store)
    }

    func testCreatineIsIndependentOfOtherMedicineAndFood() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _, store) = try await settledHostedFixture(directory: root)
        model.setMCPRenewalForegroundActive(false)
        let original = model.document
        let other = try XCTUnwrap(original.routines.first)
        let supplement = MedicationRoutine(name: "Creatine", period: .either)
        let date = Date.now
        await model.saveRoutine(supplement)
        await model.setRoutine(other, on: date, completed: true)
        await model.setRoutine(supplement, on: date, completed: true)
        await model.setRoutine(supplement, on: date, completed: true)
        await model.toggleArchive(supplement)
        let journal = try await store.load()
        XCTAssertTrue(journal.isRoutineComplete(other.id, on: date))
        XCTAssertTrue(journal.isRoutineComplete(supplement.id, on: date))
        XCTAssertEqual(journal.routineCheckIns.filter { $0.routineID == supplement.id }.count, 1)
        XCTAssertEqual(journal.foodEntries, original.foodEntries)
        XCTAssertEqual(journal.totals(on: date), original.totals(on: date))
    }

    func testSubstitutionPreservesLoggedSetsAndRoutine() throws {
        let plan = Workout("Push", exercises: [
            Exercise("Bench press", sets: [TrainingSet(kg: 60, reps: 6), TrainingSet(kg: 55, reps: 8), TrainingSet(kg: 50, reps: 10)])
        ], template: true)
        var live = plan.copy()
        let replacement = Exercise("Dumbbell bench press", demoID: "Dumbbell_Bench_Press")
        let stale = live.exercises[0]
        live.exercises[0].sets[0].completed = .now
        live.exercises[0].sets[1].completed = .now
        let original = live.exercises[0]
        XCTAssertFalse(live.switchExercise(stale, to: replacement))
        XCTAssertTrue(live.switchExercise(original, to: replacement))
        XCTAssertEqual(live.exercises[0].sets, original.logged)
        XCTAssertEqual(live.exercises[1].demoID, replacement.demoID)
        XCTAssertEqual(live.exercises[1].sets.map(\.kg), [0])
        XCTAssertEqual(live.exercises[1].sets.map(\.reps), [10])
        XCTAssertEqual(live.count, 2)
        XCTAssertEqual(plan.exercises.count, 1)
        XCTAssertEqual(plan.exercises[0].sets.count, 3)
        XCTAssertFalse(live.switchExercise(live.exercises[0], to: replacement))
        live.exercises[1].sets[0].kg = 20
        live.exercises[1].sets[0].completed = .now
        live.finish()
        let history = try JSONDecoder().decode(Workout.self, from: JSONEncoder().encode(live))
        XCTAssertTrue(history.isValid)
        XCTAssertEqual(history.exercises.map(\.name), ["Bench press", "Dumbbell bench press"])
        XCTAssertEqual(history.exercises.flatMap(\.logged).map(\.kg), [60, 55, 20])
        XCTAssertEqual(history.exercises.flatMap(\.logged).map(\.reps), [6, 8, 10])
    }

    func testWorkoutPermissionSurvivesLostAcknowledgmentAndRelaunchWithoutChangingLabs() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (native, client, store) = try await settledHostedFixture(directory: root)
        let initial = try XCTUnwrap(HostedHealth(native.hostedState))
        XCTAssertTrue(initial.enabled)
        var grant = initial.access
        grant.reports = true
        let labs = try initial.mutation(kind: grant.recordType, id: grant.id, data: grant)
        native.setMCPRenewalForegroundActive(false)
        try await native.enqueueHealth(labs, epoch: initial.epoch, revision: initial.revision)
        native.setMCPRenewalForegroundActive(true)
        for _ in 0..<3 {
            await native.syncNow()
            while native.isSyncing { await Task.yield() }
        }
        let synced = try XCTUnwrap(HostedHealth(native.hostedState))
        XCTAssertTrue(synced.pending.isEmpty)
        XCTAssertEqual(synced.access, grant)
        grant.workouts = true
        let update = try synced.mutation(kind: grant.recordType, id: grant.id, data: grant)
        XCTAssertNotNil(update.expectedVersion)
        native.setMCPRenewalForegroundActive(false)
        try await native.enqueueHealth(update, epoch: synced.epoch, revision: synced.revision)
        let relaunched = model(store: store, source: HostedSourceFixture(marker: true), client: client, mirror: HostedMirrorFixture())
        await relaunched.load()
        await relaunched.syncNow()
        while relaunched.isSyncing { await Task.yield() }
        let persisted = try await store.loadEnvelope()
        let restored = try XCTUnwrap(HostedHealth(persisted.hosted))
        XCTAssertTrue(restored.pending.isEmpty)
        XCTAssertEqual(restored.access, grant)
        await client.revokeMcpForTest()
        await relaunched.syncNow()
        let revoked = try XCTUnwrap(HostedHealth(relaunched.hostedState))
        XCTAssertFalse(revoked.enabled)
        XCTAssertFalse(revoked.access.workouts)
        XCTAssertFalse(revoked.access.reports)
    }

    func testSharedLabsSurviveLostReceiptAndStayOutOfFoodAndOriginals() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (first, client, store) = try await settledHostedFixture(directory: root)
        let before = try XCTUnwrap(HostedHealth(first.hostedState))
        let secondStore = CalorieStore(fileURL: root.appending(path: "replica/journal.json"))
        try await secondStore.saveEnvelope(store.loadEnvelope())
        let second = model(store: secondStore, source: HostedSourceFixture(marker: true), client: client, mirror: HostedMirrorFixture())
        await second.load()
        var report = LabReport(patient: "Example", lab: "Test", confirmed: true, pages: ["PRIVATE TEXT", "page two"])
        report.rows = [LabReading(label: "Lp(a)", result: "<12", unit: "mg/dL", page: 2, verified: true)]
        let id = report.id.uuidString.lowercased()
        let update = try before.mutation(kind: "labReport", id: id, data: SharedLab(report))
        XCTAssertFalse(try XCTUnwrap(update.payload).contains("PRIVATE TEXT"))
        first.setMCPRenewalForegroundActive(false)
        try await first.enqueueHealth(update, epoch: before.epoch, revision: before.revision)
        let pending = try await store.loadEnvelope()
        XCTAssertEqual(pending.hosted?.outbox.first?.mutations.first, update)
        first.setMCPRenewalForegroundActive(true)
        await first.syncNow()
        await first.syncNow()
        await first.syncNow()
        await second.syncNow()
        let received = try XCTUnwrap(HostedHealth(second.hostedState))
        let saved = try XCTUnwrap(received.merged([]).first)
        XCTAssertTrue(saved.ready)
        XCTAssertEqual(saved.rows, report.rows)
        XCTAssertTrue(saved.pages.isEmpty)
        XCTAssertEqual(try received.merged([report]).count, 1)
        XCTAssertEqual(second.document.foodEntries, first.document.foodEntries)
        do {
            try await second.enqueueHealth(update, epoch: before.epoch, revision: before.revision)
            XCTFail("Stale edit accepted")
        } catch LabIssue.stale {}
        let deletion = try received.mutation(kind: "labReport", id: id, data: Optional<SharedLab>.none)
        try await second.enqueueHealth(deletion, epoch: received.epoch, revision: received.revision)
        await second.syncNow()
        while second.isSyncing { await Task.yield() }
        await first.syncNow()
        let deleted = try XCTUnwrap(HostedHealth(first.hostedState))
        XCTAssertTrue(try deleted.merged([report]).isEmpty)
    }

    func testHostedWorkoutRetryAndSecondReplicaDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (first, client, store) = try await settledHostedFixture(directory: root)
        let secondStore = CalorieStore(fileURL: root.appending(path: "replica/journal.json"))
        try await secondStore.saveEnvelope(store.loadEnvelope())
        let second = model(store: secondStore, source: HostedSourceFixture(marker: true), client: client, mirror: HostedMirrorFixture())
        await second.load()
        first.setMCPRenewalForegroundActive(false)
        let start = Workout("Legs", exercises: [Exercise("Squat")], now: Date(timeIntervalSince1970: 1_800_000_000))
        await first.saveWorkout(start)
        first.setMCPRenewalForegroundActive(true)
        await first.syncNow()
        XCTAssertEqual(first.hostedPendingCount, 1)
        await first.syncNow()
        XCTAssertEqual(first.hostedPendingCount, 0)
        let attempts = await client.commitCalls
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        await second.syncNow()
        XCTAssertEqual(second.document.training, [start])
        await second.syncNow()
        XCTAssertEqual(second.document.training, [start])
        first.setMCPRenewalForegroundActive(false)
        await first.saveWorkout(nil, replacing: start)
        first.setMCPRenewalForegroundActive(true)
        await first.syncNow()
        await second.syncNow()
        XCTAssertTrue(second.document.training.isEmpty)
        XCTAssertEqual(first.document.foodEntries, second.document.foodEntries)
    }

    func testTrainingSurvivesRelaunchAndRejectsStaleSets() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _, store) = try await settledHostedFixture(directory: root)
        model.setMCPRenewalForegroundActive(false)
        let original = model.document
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let start = Workout("Legs", exercises: [Exercise("Squat", sets: [TrainingSet(kg: 65), TrainingSet()])], now: now)
        let started = await model.saveWorkout(start)
        XCTAssertTrue(started)
        var edit = start
        edit.exercises[0].sets[0].completed = now
        edit.restUntil = now.addingTimeInterval(90)
        let logged = await model.saveWorkout(edit, replacing: start)
        XCTAssertTrue(logged)
        let stale = await model.saveWorkout(nil, replacing: start)
        XCTAssertFalse(stale)
        let recovered = try await store.loadEnvelope()
        XCTAssertEqual(recovered.document.currentWorkout, edit)
        XCTAssertEqual(recovered.document.foodEntries, original.foodEntries)
        XCTAssertEqual(recovered.document.weightEntries, original.weightEntries)
        XCTAssertEqual(recovered.hosted?.outbox.map { $0.mutations.map(\.kind) }, [["workout"], ["workout"]])
        var skewed = edit
        skewed.finish(at: now.addingTimeInterval(-60))
        XCTAssertEqual(skewed.ended, now)
        var done = edit
        done.finish(at: now.addingTimeInterval(300))
        let finished = await model.saveWorkout(done, replacing: edit)
        XCTAssertTrue(finished)
        XCTAssertNil(model.document.currentWorkout)
        XCTAssertEqual(model.document.history.first?.exercises.first?.sets.count, 1)
        XCTAssertNil(done.restUntil)
        let copy = done.copy()
        XCTAssertEqual(copy.count, 0)
        XCTAssertNotEqual(copy.id, done.id)
        let deleted = await model.saveWorkout(nil, replacing: done)
        XCTAssertTrue(deleted)
        let final = try await store.loadEnvelope()
        XCTAssertTrue(final.document.training.isEmpty)
        XCTAssertEqual(final.hosted?.outbox.count, 4)
        XCTAssertNil(final.hosted?.outbox.last?.mutations.first?.payload)
    }

    func testSettledHostedSyncCoalescesOverlappingChecksWithoutFetchingEmptyPages() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, store) = try await settledHostedFixture(directory: directory)
        let prior = try Data(contentsOf: store.fileURL)
        let priorAuthority = await client.authorityCalls
        let priorChanges = await client.changesCalls
        await client.simulateNetworkDelay(.milliseconds(100))
        await client.beforeNextAuthority { await native.syncNow() }
        let started = ContinuousClock.now
        await native.syncNow()
        // Give a duplicate task already scheduled by the preceding pass a chance to run.
        try await Task.sleep(for: .milliseconds(20))
        while native.isSyncing { await Task.yield() }
        let elapsed = ContinuousClock.now - started
        let authorityDelta = await client.authorityCalls - priorAuthority
        let changesDelta = await client.changesCalls - priorChanges
        print("Settled hosted check: \(authorityDelta) status, \(changesDelta) feed requests, \(elapsed)")
        XCTAssertEqual(authorityDelta, 1)
        XCTAssertEqual(changesDelta, 0)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), prior)
        XCTAssertFalse(native.isSyncing)
        XCTAssertEqual(native.cloudStatusText, "Up to date")
    }

    func testHostedJournalOpeningAndSceneRefreshUseOnlyForegroundCheck() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, store) = try await settledHostedFixture(directory: directory)
        let prior = await client.authorityCalls
        await native.refreshFromCloud()
        await native.refreshFromCloud()
        let afterSceneRefresh = await client.authorityCalls
        XCTAssertEqual(afterSceneRefresh, prior)
        await native.checkHostedInForeground()
        let after = await client.authorityCalls
        XCTAssertEqual(after, prior + 1)
        let restored = model(store: store, source: HostedSourceFixture(marker: true), client: client, mirror: HostedMirrorFixture())
        await restored.load(restoringCloud: true)
        await restored.refreshFromCloud()
        await restored.checkHostedInForeground()
        try await Task.sleep(for: .milliseconds(20))
        let afterOpening = await client.authorityCalls
        XCTAssertEqual(afterOpening, after + 1)
        XCTAssertEqual(restored.cloudStatusText, "Up to date")
    }

    func testAccountInvalidationDuringHostedCheckImmediatelyRunsFreshPass() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, _) = try await settledHostedFixture(directory: directory)
        let prior = await client.authorityCalls
        await client.beforeNextAuthority {
            await native.cloudAccountDidChange()
        }
        await native.checkHostedInForeground()
        // No external poll tick is needed to validate the new generation.
        for _ in 0..<100 {
            if await client.authorityCalls == prior + 2, !native.isSyncing { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let after = await client.authorityCalls
        XCTAssertEqual(after, prior + 2)
        XCTAssertFalse(native.isSyncing)
        XCTAssertEqual(native.cloudStatusText, "Up to date")
    }

    func testScreenStatusDecodingFailsClosedWithoutBreakingJournal() throws {
        var status: [String: Any] = ["epoch": UUID().uuidString.lowercased(), "sequence": 2, "state": "active",
                                     "consentRevision": 1, "nativeRevision": 1, "nativeAllowed": true, "mcpAllowed": true]
        let id = String(repeating: "c", count: 64)
        let expiry = Int64(Date.now.addingTimeInterval(110).timeIntervalSince1970 * 1000)
        func decode() throws -> ScreenRequest? {
            try ScreenRequest.decodeStatus(JSONSerialization.data(withJSONObject: status)).1
        }
        XCTAssertNil(try decode())
        status["screenRequest"] = ["requestId": id, "expiresAt": expiry] as [String: Any]
        XCTAssertEqual(try decode()?.requestId, id)
        status["mcpAllowed"] = false
        XCTAssertNil(try decode())
        status["mcpAllowed"] = true
        status["screenRequest"] = ["requestId": id, "expiresAt": 1] as [String: Any]
        XCTAssertNil(try decode())
        status["screenRequest"] = "invalid"
        XCTAssertNil(try decode())
        XCTAssertThrowsError(try ScreenRequest(requestId: id, expiresAt: 0).answer(nil))
    }

    func testDecliningClearsPreviewBeforeTheSignedReplyCompletes() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, _) = try await settledHostedFixture(directory: directory)
        let request = ScreenRequest(requestId: String(repeating: "b", count: 64),
                                    expiresAt: Int64(Date.now.addingTimeInterval(90).timeIntervalSince1970 * 1000))
        await client.requestScreen(request)
        await native.checkHostedInForeground()
        await client.simulateNetworkDelay(.milliseconds(100))
        let decline = Task { try await native.answerScreen(request, jpeg: nil) }
        try await waitForScreenReply(native)
        XCTAssertNil(native.screenRequest)
        try await decline.value
        let replies = await client.screenAnswers
        let payload = try JSONSerialization.jsonObject(with: XCTUnwrap(replies.first)) as? [String: Any]
        XCTAssertTrue(payload?["jpeg"] is NSNull)
        await client.simulateNetworkDelay(nil)
        await native.checkHostedInForeground()
        XCTAssertNil(native.screenRequest)
    }

    private func waitForScreenReply(_ native: AppModel) async throws {
        for _ in 0..<100 where !native.answeringScreen { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(native.answeringScreen)
    }

    func testScreenRequiresForegroundAndExactRequestAndSendsOnlyOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, _) = try await settledHostedFixture(directory: directory)
        let pending = ScreenRequest(requestId: String(repeating: "a", count: 64),
                                    expiresAt: Int64(Date.now.addingTimeInterval(100).timeIntervalSince1970 * 1000))
        await client.requestScreen(pending)
        await native.checkHostedInForeground()
        XCTAssertEqual(native.screenRequest, pending)
        native.setMCPRenewalForegroundActive(false)
        XCTAssertNil(native.screenRequest)
        do { try await native.answerScreen(pending, jpeg: nil); XCTFail("Inactive") } catch {}
        native.setMCPRenewalForegroundActive(true)
        await native.checkHostedInForeground()
        let before = await client.screenAnswers
        XCTAssertTrue(before.isEmpty)
        XCTAssertThrowsError(try pending.answer(Data(count: 240_001)))
        let jpeg = Data([255, 216, 255, 217])
        await client.simulateNetworkDelay(.milliseconds(80))
        let sending = Task { try await native.answerScreen(pending, jpeg: jpeg) }
        try await waitForScreenReply(native)
        do { try await native.answerScreen(pending, jpeg: jpeg); XCTFail("Duplicate send") } catch {}
        try await sending.value
        XCTAssertFalse(native.answeringScreen)
        await client.simulateNetworkDelay(nil)
        await native.checkHostedInForeground()
        XCTAssertNil(native.screenRequest)
        do { try await native.answerScreen(pending, jpeg: jpeg); XCTFail("Replay") } catch {}
        let answers = await client.screenAnswers
        XCTAssertEqual(answers.count, 1)
        let payload = try JSONSerialization.jsonObject(with: XCTUnwrap(answers.first)) as? [String: Any]
        XCTAssertEqual(payload?["requestId"] as? String, pending.requestId)
        XCTAssertEqual(payload?["jpeg"] as? String, jpeg.base64EncodedString())
        XCTAssertTrue(try (JSONSerialization.jsonObject(with: pending.answer(nil)) as? [String: Any])?["jpeg"] is NSNull)
    }

    func testForegroundCheckKeepsSettledStatusAndImportsOneRemotePage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, store) = try await settledHostedFixture(directory: directory)
        let food = try XCTUnwrap(native.document.foods.first)
        let version = try await client.changeRemoteFoodForTest(id: food.id.uuidString.lowercased())
        let priorChanges = await client.changesCalls
        await client.beforeNextAuthority {
            await MainActor.run {
                XCTAssertTrue(native.isSyncing)
                XCTAssertFalse(native.showsSyncProgress)
                XCTAssertEqual(native.cloudStatusText, "Up to date")
            }
        }
        await native.checkHostedInForeground()
        XCTAssertEqual(native.document.foods.first(where: { $0.id == food.id })?.name, "Remote title")
        let persisted = try await store.loadEnvelope()
        XCTAssertEqual(persisted.hosted?.records["food:\(food.id.uuidString.lowercased())"]?.record.version, version)
        XCTAssertEqual(persisted.document.syncState, .synced)
        let changes = await client.changesCalls - priorChanges
        XCTAssertEqual(changes, 1)
        XCTAssertFalse(native.showsSyncProgress)
    }

    func testLocalEditDuringIdleStatusCheckStillCommitsAndImportsReceipt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, store) = try await settledHostedFixture(directory: directory)
        let food = Food(name: "Submitted during status check", servingName: "portion", nutrients: .zero)
        await client.acknowledgeNextCommit()
        await client.beforeNextAuthority {
            let saved = await native.saveFood(food)
            XCTAssertTrue(saved)
        }
        await native.checkHostedInForeground()
        XCTAssertEqual(native.hostedPendingCount, 0)
        XCTAssertEqual(native.document.syncState, .synced)
        let commits = await client.commitCalls
        XCTAssertEqual(commits.count, 1)
        let persisted = try await store.loadEnvelope()
        let record = try XCTUnwrap(persisted.hosted?.records["food:\(food.id.uuidString.lowercased())"])
        XCTAssertNotNil(record.record.payload)
        XCTAssertEqual(persisted.hosted?.cursor, record.sequence)
        XCTAssertFalse(native.showsSyncProgress)
    }

    func testFailedIdleCheckShowsFailureThenSettlesWithoutEmptyFeed() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (native, client, store) = try await settledHostedFixture(directory: directory)
        let priorChanges = await client.changesCalls
        let prior = try await store.loadEnvelope()
        await client.failNextAuthority()
        await native.checkHostedInForeground()
        XCTAssertEqual(native.document.syncState, .failed)
        XCTAssertEqual(native.cloudStatusText, "Sync needs attention")
        XCTAssertNotNil(native.hostedNotice)
        XCTAssertFalse(native.showsSyncProgress)
        await native.checkHostedInForeground()
        let recovered = try await store.loadEnvelope()
        XCTAssertEqual(recovered.hosted, prior.hosted)
        XCTAssertEqual(recovered.document.syncState, .synced)
        XCTAssertNil(native.hostedNotice)
        let changes = await client.changesCalls - priorChanges
        XCTAssertEqual(changes, 0)
    }

    func testRejectedTicketAndApplePreflightDoNotFenceExistingJournal() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let native = model(store: store, source: source, client: client, mirror: HostedMirrorFixture())
        await native.load()
        await native.connectHosted(ticket: "expired", confirmed: true)
        XCTAssertNil(native.hostedState)
        let invalidTicket = try await store.loadEnvelope()
        XCTAssertNil(invalidTicket.hosted)
        XCTAssertEqual(invalidTicket.document, initial)
        await client.failNextPreflight(.accountMismatch)
        await native.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        XCTAssertNil(native.hostedState)
        let attempts = await source.markerAttempts
        let finishes = await client.finishCalls
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(finishes, 0)
        let saved = await native.saveFood(Food(name: "Still writable", servingName: "portion", nutrients: .zero))
        XCTAssertTrue(saved)
        XCTAssertTrue(native.document.foods.contains { $0.name == "Still writable" })
    }

    func testPendingMarkerFailureAndLostFinishKeepFenceAndResumeSameSigner() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        await source.failNextMarkerCreation()
        let client = HostedTransportFixture(store: store, source: source)
        let mirror = HostedMirrorFixture()
        let first = model(store: store, source: source, client: client, mirror: mirror)
        await first.load()
        let ticket = String(repeating: "c", count: 64)
        await first.connectHosted(ticket: ticket, confirmed: true)
        let pending = try await store.loadEnvelope()
        XCTAssertEqual(pending.hosted?.phase, .preparing)
        XCTAssertEqual(pending.hosted?.deviceID, String(repeating: "d", count: 64))
        let markerBeforeRetry = await source.marker
        let finishBeforeRetry = await client.finishCalls
        XCTAssertFalse(markerBeforeRetry)
        XCTAssertEqual(finishBeforeRetry, 0)
        await first.cancelHostedSetup(confirmed: true)
        let afterUnverifiedCancel = try await store.loadEnvelope()
        XCTAssertEqual(afterUnverifiedCancel, pending)
        let blocked = await first.saveFood(Food(name: "Blocked while pending", servingName: "portion", nutrients: .zero))
        XCTAssertFalse(blocked)
        await client.loseNextFinishAcknowledgement()
        await first.connectHosted(ticket: ticket, confirmed: true)
        let uncertain = try await store.loadEnvelope()
        XCTAssertEqual(uncertain.hosted?.phase, .preparing)
        XCTAssertEqual(uncertain.hosted?.deviceID, pending.hosted?.deviceID)
        let markerAfterFinish = await source.marker
        let finishesAfterRetry = await client.finishCalls
        XCTAssertTrue(markerAfterFinish)
        XCTAssertEqual(finishesAfterRetry, 1)
        let restored = model(store: store, source: source, client: client, mirror: mirror)
        await restored.load()
        await restored.connectHosted(ticket: "", confirmed: true)
        XCTAssertEqual(restored.hostedState?.phase, .staging)
        await restored.connectHosted(ticket: "", confirmed: true)
        XCTAssertEqual(restored.hostedState?.phase, .active)
        XCTAssertEqual(restored.hostedState?.deviceID, pending.hosted?.deviceID)
        let finalFinishes = await client.finishCalls
        let pushes = await mirror.pushes
        XCTAssertEqual(finalFinishes, 1)
        XCTAssertEqual(pushes, 0)
    }

    func testCancellationRecoversVerifiedStagingEpochAfterLostFinish() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        await client.loseNextFinishAcknowledgement()
        let native = model(store: store, source: source, client: client, mirror: HostedMirrorFixture())
        await native.load()
        await native.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        XCTAssertEqual(native.hostedState?.phase, .preparing)
        XCTAssertNil(native.hostedState?.epoch)
        let markerBefore = await source.marker
        XCTAssertTrue(markerBefore)
        await client.beforeNextAuthority { await native.setCloudAccess(false) }
        await native.cancelHostedSetup(confirmed: true)
        let staleAbortCalls = await client.abortCalls
        let retainedMarker = await source.marker
        XCTAssertEqual(staleAbortCalls, 0)
        XCTAssertTrue(retainedMarker)
        XCTAssertEqual(native.hostedState?.phase, .preparing)
        native.setCloudAccess(true)
        await native.cancelHostedSetup(confirmed: true)
        XCTAssertNil(native.hostedState)
        let markerAfter = await source.marker
        XCTAssertFalse(markerAfter)
        let stages = await client.stageCalls
        XCTAssertTrue(stages.isEmpty)
        XCTAssertEqual(native.document.foods, initial.foods)
        XCTAssertEqual(native.document.foodEntries, initial.foodEntries)
        let saved = await native.saveFood(Food(name: "After verified cancellation", servingName: "portion", nutrients: .zero))
        XCTAssertTrue(saved)
    }

    func testRecoveryWithoutOriginalStagingSnapshotCannotBypassProtectionOnRepeatedResume() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        let source = HostedSourceFixture(marker: true)
        let client = HostedTransportFixture(store: store, source: source)
        await client.seedRemoteStagingForRecovery()
        let mirror = HostedMirrorFixture()
        let first = model(store: store, source: source, client: client, mirror: mirror)
        await first.load(restoringCloud: true)
        XCTAssertEqual(first.hostedState?.phase, .recovering)
        await first.connectHosted(ticket: "", confirmed: true)
        XCTAssertEqual(first.hostedState?.phase, .staging)
        XCTAssertTrue(first.hostedState?.recoveryRebuildPending == true)
        XCTAssertNil(first.hostedState?.migration)
        await first.connectHosted(ticket: "", confirmed: true)
        XCTAssertNil(first.hostedState?.migration)
        // Older builds could persist .staging without the new flag. The
        // preserved recovery document identifies this as a recovered stage.
        var legacy = try await store.loadEnvelope()
        legacy.hosted?.recoveryRebuildPending = nil
        try await store.saveEnvelope(legacy)
        let restored = model(store: store, source: source, client: client, mirror: mirror)
        await restored.load()
        await restored.connectHosted(ticket: "", confirmed: true)
        XCTAssertEqual(restored.hostedState?.phase, .staging)
        XCTAssertTrue(restored.hostedState?.recoveryRebuildPending == true)
        XCTAssertNil(restored.hostedState?.migration)
        let calls = await client.stageCalls
        let marker = await source.marker
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(marker)
    }

    func testRetiredPartialRecoveryRebuildsAllDownloadedRecordsAfterSignerReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let mirror = HostedMirrorFixture()
        let first = model(store: store, source: source, client: client, mirror: mirror)
        await first.load()
        await first.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        await first.connectHosted(ticket: "", confirmed: true)
        first.setMCPRenewalForegroundActive(false)
        while first.isSyncing { await Task.yield() }
        let active = try XCTUnwrap(first.hostedState)
        let firstRecord = try XCTUnwrap(active.records.values.min { $0.sequence < $1.sequence })
        let stale = CalorieDocument.starter
        var partial = HostedJournalState(phase: .recovering, ownerFingerprint: active.ownerFingerprint)
        partial.epoch = active.epoch
        partial.deviceID = active.deviceID
        partial.recoveryDocument = stale
        partial.cursor = firstRecord.sequence
        partial.records = [firstRecord.record.key: firstRecord]
        try await store.saveEnvelope(CalorieJournalEnvelope(document: stale, hosted: partial))
        await client.replaceSignerForTest()
        let recovering = model(store: store, source: source, client: client, mirror: mirror)
        await recovering.load()
        await recovering.syncNow()
        XCTAssertEqual(recovering.hostedState?.phase, .retired)
        XCTAssertTrue(recovering.hostedState?.recoveryRebuildPending == true)
        XCTAssertEqual(recovering.hostedState?.cursor, partial.cursor)
        XCTAssertEqual(recovering.hostedState?.records, partial.records)
        await recovering.resetHostedKeyForRecovery(confirmed: true)
        await recovering.connectHosted(ticket: String(repeating: "f", count: 64), confirmed: true)
        for _ in 0..<100 where recovering.hostedState?.phase != .active || recovering.isSyncing {
            await recovering.syncNow()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(recovering.hostedState?.phase, .active, recovering.hostedNotice ?? "Recovery did not finish")
        XCTAssertTrue(recovering.hostedState?.recoveryRebuildPending == false)
        XCTAssertEqual(Set(recovering.document.foods.map(\.id)), Set(initial.foods.map(\.id)))
        XCTAssertEqual(Set(recovering.document.foodEntries.map(\.id)), Set(initial.foodEntries.map(\.id)))
        XCTAssertEqual(recovering.hostedState?.records.count, active.records.count)
        XCTAssertEqual(recovering.hostedState?.outbox.count, 0)
    }

    func testVerifiedLocalSignerChangeRetiresReplicaWithoutLosingPendingEdit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let mirror = HostedMirrorFixture()
        let native = model(store: store, source: source, client: client, mirror: mirror)
        await native.load()
        await native.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        await native.connectHosted(ticket: "", confirmed: true)
        XCTAssertEqual(native.hostedState?.phase, .active)
        native.setMCPRenewalForegroundActive(false)
        while native.isSyncing { await Task.yield() }
        let food = Food(name: "Local pending edit", servingName: "portion", nutrients: .zero)
        let saved = await native.saveFood(food)
        XCTAssertTrue(saved)
        let pending = try await store.loadEnvelope()
        XCTAssertEqual(pending.hosted?.outbox.count, 1)
        await client.replaceSignerForTest()
        native.setMCPRenewalForegroundActive(true)
        await native.syncNow()
        let retired = try await store.loadEnvelope()
        XCTAssertEqual(retired.hosted?.phase, .retired)
        XCTAssertEqual(retired.hosted?.outbox, pending.hosted?.outbox)
        XCTAssertTrue(retired.document.foods.contains { $0.id == food.id })
        let marker = await source.marker
        let commits = await client.commitCalls
        let pushes = await mirror.pushes
        XCTAssertTrue(marker)
        XCTAssertTrue(commits.isEmpty)
        XCTAssertEqual(pushes, 0)
    }

    func testExplicitDeviceKeyRecoveryKeepsStagedSnapshotAndMarker() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let mirror = HostedMirrorFixture()
        let native = model(store: store, source: source, client: client, mirror: mirror)
        await native.load()
        await native.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        let staged = try await store.loadEnvelope()
        let reserved = try XCTUnwrap(staged.hosted?.migration?.reservedStage)
        XCTAssertEqual(staged.hosted?.phase, .staging)
        await native.resetHostedKeyForRecovery(confirmed: false)
        let unchanged = try await store.loadEnvelope()
        XCTAssertEqual(unchanged, staged)
        await native.resetHostedKeyForRecovery(confirmed: true)
        let reset = try await store.loadEnvelope()
        XCTAssertEqual(reset.hosted?.phase, .staging)
        XCTAssertEqual(reset.hosted?.epoch, staged.hosted?.epoch)
        XCTAssertEqual(reset.hosted?.migration, staged.hosted?.migration)
        XCTAssertEqual(reset.document, staged.document)
        XCTAssertNil(reset.hosted?.deviceID)
        let marker = await source.marker
        XCTAssertTrue(marker)
        await native.connectHosted(ticket: String(repeating: "f", count: 64), confirmed: true)
        XCTAssertEqual(native.hostedState?.phase, .active)
        XCTAssertEqual(native.hostedState?.deviceID, String(repeating: "e", count: 64))
        let calls = await client.stageCalls
        XCTAssertEqual(Array(calls.prefix(2)), [reserved, reserved])
        let pushes = await mirror.pushes
        XCTAssertEqual(pushes, 0)
        native.setMCPRenewalForegroundActive(false)
        while native.isSyncing { await Task.yield() }
        var oldActive = try await store.loadEnvelope()
        oldActive.hosted?.deviceID = nil
        try await store.saveEnvelope(oldActive)
        let restored = model(store: store, source: source, client: client, mirror: mirror)
        await restored.load()
        await restored.syncNow()
        XCTAssertEqual(restored.hostedState?.deviceID, String(repeating: "e", count: 64))
    }

    func testMigrationResumesExactStageAfterLostReplyAndNativeEditReplaysExactCommit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        initial.routineCheckIns = [RoutineCheckIn(routineID: initial.routines[0].id, date: date)]
        initial.goalCycleSessions = [GoalCycleSession(id: UUID(), kind: .cut, goal: "Synthetic goal", startOn: "2026-12-23", endOn: nil, calorieRange: nil, proteinRange: nil, createdAt: date, updatedAt: date)]
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let mirror = HostedMirrorFixture()
        let first = model(store: store, source: source, client: client, mirror: mirror)
        await first.load()
        await first.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        let interrupted = try await store.loadEnvelope()
        XCTAssertEqual(interrupted.hosted?.phase, .staging)
        let reserved = try XCTUnwrap(interrupted.hosted?.migration?.reservedStage)
        let stagesBefore = await client.stageCalls
        XCTAssertEqual(stagesBefore, [reserved])
        var legacy = interrupted
        legacy.hosted?.deviceID = nil
        try await store.saveEnvelope(legacy)
        let restored = model(store: store, source: source, client: client, mirror: mirror)
        await restored.load()
        await restored.connectHosted(ticket: "", confirmed: true)
        XCTAssertEqual(restored.hostedState?.phase, .active)
        XCTAssertNil(restored.hostedState?.migration)
        let calls = await client.stageCalls
        XCTAssertEqual(Array(calls.prefix(2)), [reserved, reserved])
        let kinds = await client.stagedKinds
        XCTAssertEqual(kinds, ["food", "foodEntry", "waterEntry", "weightEntry", "routine", "checkIn", "goalCycle", "profile", "cycleContext", "theme", "dailyNote"])
        restored.setMCPRenewalForegroundActive(false)
        while restored.isSyncing { await Task.yield() }
        XCTAssertEqual(restored.document.foodEntries, initial.foodEntries)
        let food = Food(name: "Offline synthetic", servingName: "portion", nutrients: Nutrients(calories: 10), isCustom: true)
        let saved = await restored.saveFood(food)
        XCTAssertTrue(saved)
        XCTAssertEqual(restored.hostedPendingCount, 1)
        // Let the ordinary mutation-scheduled pass observe the offline state
        // before explicitly making the foreground transport available.
        await Task.yield()
        restored.setMCPRenewalForegroundActive(true)
        await restored.syncNow()
        XCTAssertEqual(restored.hostedPendingCount, 1)
        let pending = try await store.loadEnvelope()
        let wire = try XCTUnwrap(pending.hosted?.outbox.first?.wirePayload)
        await restored.syncNow()
        for _ in 0..<100 where restored.hostedPendingCount != 0 || restored.isSyncing {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(restored.hostedPendingCount, 0, restored.hostedNotice ?? "Pending receipt was not settled")
        let commits = await client.commitCalls
        XCTAssertEqual(commits, [wire, wire])
        XCTAssertEqual(restored.document.foods.filter { $0.id == food.id }.count, 1)
        let pushes = await mirror.pushes
        XCTAssertEqual(pushes, 0)
        await client.revokeMcpForTest()
        await restored.syncNow()
        XCTAssertEqual(restored.hostedMcpAllowed, false)
        await restored.authorizeHostedMcp(confirmed: false)
        XCTAssertEqual(restored.hostedMcpAllowed, false)
        await restored.authorizeHostedMcp(confirmed: true)
        XCTAssertEqual(restored.hostedMcpAllowed, true)
        let authorizations = await client.authorizeCalls
        XCTAssertEqual(authorizations, 1)
        let preparedBackup = await restored.prepareHostedErasureExport()
        let backup = try XCTUnwrap(preparedBackup)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exported = try decoder.decode(CalorieJournalEnvelope.self, from: backup.data)
        XCTAssertEqual(exported.hosted?.records.count, backup.proof.count)
        await restored.eraseHosted(proof: backup.proof, confirmed: true)
        XCTAssertEqual(restored.hostedState?.phase, .erasing)
        XCTAssertNotNil(restored.hostedState?.erasureRequest)
        await restored.eraseHosted(proof: nil, confirmed: true)
        XCTAssertEqual(restored.hostedState?.phase, .localAfterErasure)
        XCTAssertEqual(restored.document.syncState, .localOnly)
        let erases = await client.eraseCalls
        XCTAssertEqual(erases.count, 1)
        let marker = await source.marker
        XCTAssertTrue(marker)
        let localSaved = await restored.saveFood(Food(name: "After erasure local only", servingName: "portion", nutrients: .zero))
        XCTAssertTrue(localSaved)
        XCTAssertEqual(restored.hostedPendingCount, 0)
        XCTAssertEqual(restored.document.syncState, .localOnly)
        let finalPushes = await mirror.pushes
        XCTAssertEqual(finalPushes, 0)
    }

    func testExistingMarkerFencesFreshInstallBeforeAnyMirrorPush() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        let source = HostedSourceFixture(marker: true)
        let client = HostedTransportFixture(store: store, source: source)
        let mirror = HostedMirrorFixture()
        let fresh = model(store: store, source: source, client: client, mirror: mirror)
        await fresh.load(restoringCloud: true)
        let envelope = try await store.loadEnvelope()
        XCTAssertEqual(envelope.hosted?.phase, .recovering)
        XCTAssertNil(envelope.hosted?.epoch)
        let pushes = await mirror.pushes
        XCTAssertEqual(pushes, 0)
        let saved = await fresh.saveFood(Food(name: "Should remain blocked", servingName: "portion", nutrients: .zero))
        XCTAssertFalse(saved)
    }

    func testExplicitConflictRebasePreservesRemoteUnknownFieldsAcrossDependentEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var initial = CalorieDocument.sample
        initial.syncState = .synced
        try await store.save(initial)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let model = model(store: store, source: source, client: client, mirror: HostedMirrorFixture())
        await model.load()
        await model.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        await model.connectHosted(ticket: "", confirmed: true)
        model.setMCPRenewalForegroundActive(false)
        while model.isSyncing { await Task.yield() }
        var food = try XCTUnwrap(model.document.foods.first)
        food.isFavorite.toggle()
        let expectedFavorite = food.isFavorite
        let first = await model.saveFood(food)
        XCTAssertTrue(first)
        food.defaultAmount = 2
        let second = await model.saveFood(food)
        XCTAssertTrue(second)
        let key = "food:\(food.id.uuidString.lowercased())"
        let remoteVersion = try await client.changeRemoteFoodForTest(id: food.id.uuidString.lowercased())
        await Task.yield()
        model.setMCPRenewalForegroundActive(true)
        await model.syncNow()
        while model.isSyncing { await Task.yield() }
        XCTAssertTrue(model.hostedHasConflict)
        XCTAssertEqual(model.hostedState?.records[key]?.record.version, remoteVersion)
        XCTAssertEqual(model.hostedPendingCount, 2)
        let beforeConflictCheck = await client.commitCalls.count
        await client.beforeNextAuthority {
            await MainActor.run {
                XCTAssertEqual(model.cloudStatusText, "Conflict needs attention")
                XCTAssertFalse(model.showsSyncProgress)
            }
            // A confirmation racing a newly started silent check must not
            // disappear or mutate the conflicted durable batch.
            await model.resolveHostedConflict(keepLocal: true, confirmed: true)
            await MainActor.run { XCTAssertTrue(model.hostedConflictResolutionDeferred) }
        }
        await model.checkHostedInForeground()
        XCTAssertTrue(model.hostedHasConflict)
        XCTAssertTrue(model.hostedConflictResolutionDeferred)
        let afterConflictCheck = await client.commitCalls.count
        XCTAssertEqual(afterConflictCheck, beforeConflictCheck)
        await model.resolveHostedConflict(keepLocal: true, confirmed: true)
        XCTAssertFalse(model.hostedConflictResolutionDeferred)
        for _ in 0..<100 where model.hostedPendingCount > 0 || model.isSyncing {
            if !model.isSyncing { await model.syncNow() }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.hostedPendingCount, 0, model.hostedNotice ?? "Pending conflict did not settle")
        let finalPayload = await client.currentPayloadForTest(key: key)
        let result = try XCTUnwrap(finalPayload)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        XCTAssertEqual(object["futureRemoteField"] as? String, "keep new remote value")
        XCTAssertEqual((object["nutrients"] as? [String: Any])?["futureRemoteNutrient"] as? Int, 7)
        XCTAssertEqual(object["isFavorite"] as? Bool, expectedFavorite)
        XCTAssertEqual(object["defaultAmount"] as? Double, 2)
    }

    func testMalformedHostedChangeCannotAdvanceCursorOrOverwritePendingIntent() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CalorieStore(fileURL: directory.appending(path: "journal.json"))
        var sourceDocument = CalorieDocument.sample
        sourceDocument.syncState = .synced
        try await store.save(sourceDocument)
        let source = HostedSourceFixture()
        let client = HostedTransportFixture(store: store, source: source)
        let mirror = HostedMirrorFixture()
        let model = model(store: store, source: source, client: client, mirror: mirror)
        await model.load()
        await model.connectHosted(ticket: String(repeating: "c", count: 64), confirmed: true)
        await model.connectHosted(ticket: "", confirmed: true)
        XCTAssertEqual(model.hostedState?.phase, .active)
        model.setMCPRenewalForegroundActive(false)
        while model.isSyncing { await Task.yield() }
        var profile = model.document.profile
        profile.name = "Preserve pending local profile"
        let updated = await model.updateProfile(profile)
        XCTAssertTrue(updated)
        let cursor = try XCTUnwrap(model.hostedState?.cursor)
        let originalVersion = model.hostedState?.records["profile:\(CalorieMirrorNaming.profileID)"]?.record.version
        await client.appendMalformedProfileForTest()
        await Task.yield()
        model.setMCPRenewalForegroundActive(true)
        await model.syncNow()
        while model.isSyncing { await Task.yield() }
        XCTAssertEqual(model.hostedState?.cursor, cursor)
        XCTAssertEqual(model.hostedState?.records["profile:\(CalorieMirrorNaming.profileID)"]?.record.version, originalVersion)
        XCTAssertEqual(model.hostedPendingCount, 1)
        XCTAssertEqual(model.document.profile.name, profile.name)
        XCTAssertNotNil(model.hostedNotice)
        let commits = await client.commitCalls
        XCTAssertTrue(commits.isEmpty)
    }

    func testWireUsesExplicitNullsAndPreservesUnknownNativeFields() throws {
        let id = UUID().uuidString.lowercased()
        let data = try CalorieHostedWire.encode(CalorieHostedWire.Commit(epoch: id, requestId: id, mutations: [HostedJournalMutation(kind: "dailyNote", id: "2026-12-23", payload: nil, expectedVersion: nil)]))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let mutation = try XCTUnwrap((root["mutations"] as? [[String: Any]])?.first)
        XCTAssertTrue(mutation["payload"] is NSNull)
        XCTAssertTrue(mutation["expectedVersion"] is NSNull)
        let result = try CalorieHostedWire.mergeNativeFields(raw: #"{"name":"old","future":"keep","nutrients":{"calories":5,"future":7}}"#,
                                                            before: #"{"name":"old","nutrients":{"calories":5}}"#,
                                                            after: #"{"name":"new","nutrients":{"calories":10}}"#)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(result).utf8)) as? [String: Any])
        XCTAssertEqual(json["name"] as? String, "new")
        XCTAssertEqual(json["future"] as? String, "keep")
        XCTAssertEqual((json["nutrients"] as? [String: Int])?["future"], 7)
    }
}
