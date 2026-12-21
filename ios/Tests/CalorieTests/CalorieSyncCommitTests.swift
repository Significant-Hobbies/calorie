import CalorieCore
import Foundation
import PersonalSyncKit
import XCTest
@testable import Calorie

@MainActor
final class CalorieSyncCommitTests: XCTestCase {
    func testMirrorSnapshotCoversEverySyncableEntityWithFlatRecordTypes() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        let food = Food(
            name: "Mirror bowl", servingName: "1 bowl",
            nutrients: Nutrients(calories: 400, protein: 20, carbohydrates: 40, fat: 10, fibre: 6)
        )
        await f.model.addCustomFood(food)
        await f.model.log(food, servings: 1, meal: .lunch, at: f.model.selectedDate)
        await f.model.addWater(500)

        let records = try await f.model.mirrorRecords()
        let names = Set(records.map(\.name))
        XCTAssertTrue(names.contains("food-\(food.id.uuidString.lowercased())"))
        XCTAssertEqual(names.filter { $0.hasPrefix("entry-") }.count, 1)
        XCTAssertEqual(names.filter { $0.hasPrefix("water-") }.count, 1)
        XCTAssertTrue(names.contains("profile-\(CalorieMirrorNaming.profileID)"))
        XCTAssertTrue(names.contains("theme-\(CalorieMirrorNaming.themeID)"))
        XCTAssertTrue(names.contains("cyclecontext-\(CalorieMirrorNaming.cycleContextID)"))

        let entry = try XCTUnwrap(records.first { $0.name.hasPrefix("entry-") })
        let fields = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(entry.payload)) as? [String: Any]
        )
        XCTAssertEqual(fields["recordType"] as? String, "foodEntry")
        XCTAssertEqual(fields["meal"] as? String, "Lunch")
        XCTAssertEqual(fields["foodName"] as? String, "Mirror bowl")
        XCTAssertNotNil(fields["timestamp"], "CloudKit payloads carry the entity's ISO timestamp")
    }

    func testDisappearedEntitiesEmitTombstonesFromTheSharedLedger() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        await f.model.addWater(300)
        let water = try XCTUnwrap(f.model.document.waterEntries.first)
        // First pass stamps the water record into the shared ledger.
        _ = try await f.runtime.synchronize(
            records: { try await f.model.mirrorRecords() },
            apply: { _ in }
        )
        // The deletion commits through the same apply path a pulled tombstone
        // takes, leaving the stamped name behind without its entity.
        try await f.model.commitMirrorRecords([
            MirrorRecord(name: "water-\(water.id.uuidString.lowercased())", modifiedAt: .now, payload: nil),
        ])
        let records = try await f.model.mirrorRecords()
        XCTAssertEqual(
            records.first(where: { $0.name == "water-\(water.id.uuidString.lowercased())" })?.isDeleted,
            true,
            "A stamped entity that left the journal must tombstone or the delete never travels"
        )
    }

    func testPulledRecordsApplyAcrossEveryEntityKindAndReplayIdempotently() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        var seeded = CalorieDocument()
        seeded.profile.onboardingComplete = true
        try await f.store.save(seeded)
        await f.model.load()

        let records = try CaloriePullFixture.records()
        try await f.model.commitMirrorRecords(records)
        try await f.model.commitMirrorRecords(records)

        XCTAssertEqual(f.model.document.foods.map(\.name), ["Pulled oats"])
        XCTAssertEqual(f.model.document.foodEntries.map(\.foodName), ["Pulled oats"])
        XCTAssertEqual(f.model.document.waterEntries.map(\.millilitres), [750])
        XCTAssertEqual(f.model.document.weightEntries.map(\.kilograms), [70.5])
        XCTAssertEqual(f.model.document.routines.map(\.name), ["Evening routine"])
        XCTAssertEqual(f.model.document.routineCheckIns.count, 1)
        XCTAssertEqual(f.model.document.goalCycleSessions?.map(\.kind), [.cut])
        XCTAssertEqual(f.model.document.profile.name, "Remote profile")
        XCTAssertEqual(f.model.document.cycle.typicalCycleDays, 28)
        XCTAssertEqual(f.model.document.theme, .dark)
        XCTAssertEqual(f.model.document.dailyNotes["2026-09-01"], "Pulled note")
        let persisted = try await f.store.load()
        XCTAssertEqual(persisted.foods.map(\.name), ["Pulled oats"])
        XCTAssertEqual(persisted.dailyNotes["2026-09-01"], "Pulled note")
    }

    func testPulledTombstonesRemoveEntitiesButNeverSingletons() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        await f.model.addWater(600)
        let water = try XCTUnwrap(f.model.document.waterEntries.first)
        let profileBefore = f.model.document.profile

        try await f.model.commitMirrorRecords([
            MirrorRecord(name: "water-\(water.id.uuidString.lowercased())", modifiedAt: .now, payload: nil),
            MirrorRecord(name: "profile-\(CalorieMirrorNaming.profileID)", modifiedAt: .now, payload: nil),
            MirrorRecord(name: "theme-\(CalorieMirrorNaming.themeID)", modifiedAt: .now, payload: nil),
        ])

        XCTAssertTrue(f.model.document.waterEntries.isEmpty)
        XCTAssertEqual(f.model.document.profile, profileBefore, "A tombstone must never blank the profile")
        XCTAssertEqual(f.model.document.theme, .dark, "A tombstone must never blank the appearance setting")
    }

    func testPulledDailyNoteTombstoneRemovesTheDateKey() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        let key = "2026-09-01"
        try await f.model.commitMirrorRecords([
            MirrorRecord(
                name: "note-\(key)",
                modifiedAt: .now,
                payload: Data(#"{"recordType":"dailyNote","date":"2026-09-01","text":"Keep"}"#.utf8)
            )
        ])
        XCTAssertEqual(f.model.document.dailyNotes[key], "Keep")
        try await f.model.commitMirrorRecords([
            MirrorRecord(name: "note-\(key)", modifiedAt: .now, payload: nil)
        ])
        XCTAssertNil(f.model.document.dailyNotes[key])
    }

    func testForeignRecordNamesNeverTouchTheDocument() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        let before = f.model.document

        try await f.model.commitMirrorRecords([
            MirrorRecord(name: "hub-session", modifiedAt: .now, payload: Data("{}".utf8)),
            MirrorRecord(name: UUID().uuidString.lowercased(), modifiedAt: .now, payload: Data("{}".utf8)),
        ])
        XCTAssertEqual(f.model.document, before)
        let fileURL = f.store.fileURL
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fileURL.path),
            "Records the journal does not own must not write it to disk"
        )
    }

    func testMismatchedRecordNameAndPayloadRejectsTheWholeBatch() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        let remoteID = "33333333-3333-4333-8333-333333333333"
        let nameID = "44444444-4444-4444-8444-444444444444"
        let before = f.model.document
        do {
            try await f.model.commitMirrorRecords([
                MirrorRecord(
                    name: "water-\(nameID)",
                    modifiedAt: .now,
                    payload: Data((#"{"recordType":"waterEntry","id":""# + remoteID + #"","timestamp":"2026-09-01T09:00:00Z","millilitres":750}"#).utf8)
                )
            ])
            XCTFail("A record whose payload ID disagrees with its name must be rejected")
        } catch {
            XCTAssertEqual(f.model.document, before)
            XCTAssertFalse(f.model.document.waterEntries.contains { $0.millilitres == 750 })
        }
    }

    func testSavedLocalEditInvalidatesAnOlderMirrorSnapshot() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        let pass = f.model.makeMirrorPass()
        await f.model.addWater(250)
        let saved = try await f.store.load()
        do {
            try await f.model.commitMirrorRecords([], pass: pass)
            XCTFail("An old snapshot must retry after a saved edit")
        } catch CalorieMirrorError.documentNotLoaded {}
        let reopened = try await f.store.load()
        XCTAssertEqual(reopened.waterEntries, saved.waterEntries)
    }

    func testRevocationInvalidatesAnOlderMirrorPass() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        let pass = f.model.makeMirrorPass()
        f.model.setCloudAccess(false)

        do {
            try await f.model.commitMirrorRecords([], pass: pass)
            XCTFail("A pass started before revocation must not commit")
        } catch CalorieMirrorError.documentNotLoaded {}
        await f.model.syncNow()
        let remote = await f.transport.remoteRecords()
        XCTAssertTrue(remote.isEmpty)
    }

    func testFailedSyncPreservesLastSuccess() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        await f.model.syncNow()
        let firstSyncedAt = try XCTUnwrap(f.model.document.lastSyncedAt)
        XCTAssertEqual(f.model.document.syncState, .synced)

        await f.transport.setAvailability(.unavailable("offline"))
        await f.model.syncNow()

        XCTAssertEqual(f.model.document.syncState, .failed)
        XCTAssertEqual(f.model.document.lastSyncedAt, firstSyncedAt)
    }

    func testUnreadableBookkeepingMarksSyncFailed() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.bookkeepingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: f.bookkeepingURL)
        await f.model.load()

        await f.model.syncNow()

        XCTAssertEqual(f.model.document.syncState, .failed)
        XCTAssertNil(f.model.document.lastSyncedAt)
    }

    func testFreshInstallRestoresProfileThemeAndNotesFromExistingCloudRecords() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        let profileName = "profile-\(CalorieMirrorNaming.profileID)"
        let date = "2026-10-04"
        var profile = Profile()
        profile.name = "Restored profile"
        profile.onboardingComplete = true
        let encoder = JSONEncoder()
        let profileData = try encoder.encode(profile)
        await f.transport.setRemote([
            MirrorRecord(name: profileName, modifiedAt: .now.addingTimeInterval(-86400), payload: profileData),
            MirrorRecord(name: "theme-\(CalorieMirrorNaming.themeID)", modifiedAt: .now.addingTimeInterval(-86400), payload: Data(#"{"theme":"Light","recordType":"theme"}"#.utf8)),
            MirrorRecord(name: "note-\(date)", modifiedAt: .now.addingTimeInterval(-86400), payload: Data(#"{"date":"2026-10-04","text":"A note","recordType":"dailyNote"}"#.utf8))
        ])
        await f.model.openJournal()

        let restored = try await f.store.load()
        XCTAssertEqual(restored.profile.name, "Restored profile")
        XCTAssertEqual(restored.theme, .light)
        XCTAssertEqual(restored.dailyNotes[date], "A note")
    }

    func testUpgradeRequiresConfirmationAndRejectsAChangediCloudOwner() async throws {
        let f = try CommitFixture(verifyCloudOwner: true)
        defer { f.cleanup() }
        let water = WaterEntry(timestamp: Date(timeIntervalSince1970: 1_790_000_000), millilitres: 250)
        var previous = CalorieDocument(waterEntries: [water])
        previous.cloudAccountID = "old-owner"
        try await f.store.save(previous)
        await f.model.load()
        await f.model.syncNow()
        XCTAssertTrue(f.model.needsCloudConfirmation)
        let remoteBefore = await f.transport.remoteRecords()
        XCTAssertTrue(remoteBefore.isEmpty)
        let unopened = try await f.store.load()
        XCTAssertEqual(unopened, previous)

        await f.model.syncNow(confirmExistingJournal: true)
        XCTAssertFalse(f.model.needsCloudConfirmation)
        XCTAssertEqual(f.model.document.syncState, .synced)
        let remote = await f.transport.remoteRecords()
        XCTAssertTrue(remote.contains { $0.name == "water-\(water.id.uuidString.lowercased())" })

        await f.currentOwner.setID("different-icloud-owner")
        await f.model.syncNow(confirmExistingJournal: true)
        XCTAssertEqual(f.model.document.syncState, .failed)
        XCTAssertEqual(f.model.document.waterEntries, [water])
        let remoteAfter = await f.transport.remoteRecords()
        XCTAssertEqual(remoteAfter, remote)

        await f.model.addWater(300)
        XCTAssertEqual(f.model.document.waterEntries.count, 2)
        XCTAssertEqual(f.model.document.syncState, .failed)
        XCTAssertFalse(f.model.isSyncing)

        await f.currentOwner.setID("initial-icloud-owner")
        await f.model.refreshFromCloud()
        XCTAssertEqual(f.model.document.syncState, .synced)
        let resumed = await f.transport.remoteRecords()
        XCTAssertEqual(resumed.filter { $0.name.hasPrefix("water-") }.count, 2)
    }

    func testMCPRenewalRequiresTheExistingExplicitJournalOwner() async throws {
        let f = try CommitFixture(verifyCloudOwner: true, useCloudKit: true)
        defer { f.cleanup() }
        var previous = CalorieDocument(waterEntries: [WaterEntry(timestamp: .now, millilitres: 250)])
        previous.cloudAccountID = "old-owner"
        try await f.store.save(previous)
        await f.model.load()
        f.model.setMCPRenewalForegroundActive(true)

        do {
            try await f.model.validateMCPRenewalAccess()
            XCTFail("Renewal must not establish a new native iCloud owner")
        } catch CalorieCloudOwner.AccessError.confirmationRequired {}
        let ownerURL = f.root.appending(path: "owner")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownerURL.path))

        await f.model.syncNow(confirmExistingJournal: true)
        try await f.model.validateMCPRenewalAccess()
        XCTAssertEqual(try Data(contentsOf: ownerURL), Data("initial-icloud-owner".utf8))
        XCTAssertNil(f.model.mcpRenewalNotice)

        // A background and foreground transition during the asynchronous
        // owner check invalidates the original enrollment/renewal operation.
        let model = f.model
        await f.currentOwner.onLookup {
            await model.setMCPRenewalForegroundActive(false)
            await model.setMCPRenewalForegroundActive(true)
        }
        do {
            try await f.model.validateMCPRenewalAccess()
            XCTFail("Renewal must not start after a foreground transition")
        } catch is CancellationError {}
        await f.currentOwner.onLookup(nil)
        try await f.model.validateMCPRenewalAccess()

        await f.currentOwner.setID("different-icloud-owner")
        do {
            try await f.model.validateMCPRenewalAccess()
            XCTFail("Renewal must reject a different Apple Account")
        } catch CalorieCloudOwner.AccessError.differentAccount {}
        XCTAssertEqual(try Data(contentsOf: ownerURL), Data("initial-icloud-owner".utf8))
        XCTAssertNotNil(f.model.mcpRenewalNotice)

        await f.currentOwner.setID("initial-icloud-owner")
        try await f.model.validateMCPRenewalAccess()
        XCTAssertNil(f.model.mcpRenewalNotice)

        f.model.setCloudAccess(false)
        do {
            try await f.model.validateMCPRenewalAccess()
            XCTFail("A revoked local account must not renew MCP access")
        } catch CalorieCloudOwner.AccessError.confirmationRequired {}
    }

    func testMCPExecutionRequiresOwnerAndPreservesLocalEditsDuringImport() async throws {
        let f = try CommitFixture(verifyCloudOwner: true, useCloudKit: true)
        defer { f.cleanup() }
        try await f.store.save(CalorieDocument())
        await f.model.load()
        f.model.setMCPRenewalForegroundActive(true)
        XCTAssertFalse(f.model.canPollMCPExecution)
        await f.model.syncNow(confirmExistingJournal: true)
        XCTAssertTrue(f.model.canPollMCPExecution)

        let fixture = MCPExecutorFixture()
        let gate = MCPTestGate()
        let importGate = MCPTestGate()
        fixture.store.beforeSave = { await gate.suspend() }
        fixture.store.onCommit = { writes in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let records = try writes.map { write in
                MirrorRecord(name: write.key.recordName,
                             modifiedAt: Date(timeIntervalSince1970: Double(write.modifiedAt) / 1000),
                             payload: try write.payload.map { try encoder.encode($0) })
            }
            await f.transport.push(records)
            await f.transport.onPull { await importGate.suspend() }
        }
        let unverified = try fixture.job("create_journal_record", args: fixture.createFood)
        let wrongOwner = try fixture.job("create_journal_record", args: fixture.createFood,
                                         ownerFingerprint: CalorieCloudOwner.fingerprint(for: "wrong-owner"))
        for unauthorized in [unverified, wrongOwner] {
            let result = await f.model.executeMCPJob(unauthorized, executor: fixture.executor)
            XCTAssertEqual(result.state, .rejected)
        }
        XCTAssertTrue(fixture.store.batches.isEmpty)
        let job = try fixture.job("create_journal_record", args: fixture.createFood,
                                  expiresAt: .now.addingTimeInterval(2),
                                  ownerFingerprint: CalorieCloudOwner.fingerprint(for: "initial-icloud-owner"))
        let remote = Task { await f.model.executeMCPJob(job, executor: fixture.executor) }
        await gate.waitUntilEntered()
        XCTAssertFalse(f.model.canPollMCPExecution)
        XCTAssertTrue(f.model.mcpCommandInProgress)
        let localFood = Food(name: "Local test food", servingName: "1 serving",
                             nutrients: Nutrients(calories: 35, protein: 2, carbohydrates: 5, fibre: 1))
        for _ in 0..<2 {
            let foodSaved = await f.model.saveFood(localFood)
            let logged = await f.model.submitQuickLog(localFood, servings: 1, meal: .snack, at: f.model.selectedDate)
            XCTAssertFalse(foodSaved, "Busy saves must be rejected immediately instead of queued")
            XCTAssertFalse(logged, "Repeated quick-log taps must not queue entries")
        }
        await f.model.addWater(150)
        XCTAssertTrue(f.model.document.waterEntries.isEmpty)
        XCTAssertTrue(f.model.document.foodEntries.isEmpty)
        XCTAssertTrue(f.model.document.foods.isEmpty)
        gate.release()
        // The actual cloud receipt may finish before the native pull.
        let outcome = await remote.value
        XCTAssertEqual(outcome.state, .applied)
        await importGate.waitUntilEntered()
        XCTAssertFalse(f.model.mcpCommandInProgress, "Native edits must remain usable during a stalled import")
        XCTAssertFalse(f.model.canPollMCPExecution, "Another remote claim must wait for native consistency")
        let second = await f.model.executeMCPJob(job, executor: fixture.executor)
        XCTAssertEqual(second.state, .rejected)
        let foodSaved = await f.model.saveFood(localFood)
        let logged = await f.model.submitQuickLog(localFood, servings: 1, meal: .snack, at: f.model.selectedDate)
        await f.model.addWater(150)
        XCTAssertTrue(foodSaved)
        XCTAssertTrue(logged)
        XCTAssertEqual(f.model.document.foods.filter { $0.id == localFood.id }.count, 1)
        XCTAssertEqual(f.model.document.foodEntries.count, 1)

        try await Task.sleep(for: .seconds(max(0, job.expiresAt.timeIntervalSinceNow) + 0.1))
        await f.transport.onPull {}
        importGate.release()
        for _ in 0..<200 where !f.model.canPollMCPExecution {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(f.model.canPollMCPExecution, "Normal import must outlive the claim deadline and converge after local edits")
        XCTAssertTrue(f.model.document.foods.contains { $0.id == fixture.foodID })
        XCTAssertEqual(f.model.document.foods.filter { $0.id == localFood.id }.count, 1)
        XCTAssertEqual(f.model.document.foodEntries.count, 1)
        XCTAssertFalse(f.model.isSubmittingQuickLog)
        XCTAssertEqual(f.model.document.waterEntries.map(\.millilitres), [150])
        let entryID = try XCTUnwrap(f.model.document.foodEntries.first?.id)
        let waterID = try XCTUnwrap(f.model.document.waterEntries.first?.id)
        let remoteRecords = await f.transport.remoteRecords()
        for name in ["food-\(fixture.foodID.uuidString.lowercased())", "food-\(localFood.id.uuidString.lowercased())",
                     "entry-\(entryID.uuidString.lowercased())", "water-\(waterID.uuidString.lowercased())"] {
            XCTAssertEqual(remoteRecords.filter { $0.name == name && $0.payload != nil }.count, 1)
        }

        await f.currentOwner.setID("different-icloud-owner")
        let denied = await f.model.executeMCPJob(job, executor: fixture.executor)
        XCTAssertEqual(denied.state, .rejected)
        XCTAssertEqual(fixture.store.batches.count, 1)
    }

    func testMCPImportRetriesTransientOwnerLookupWithoutLosingCommittedRecord() async throws {
        let f = try CommitFixture(verifyCloudOwner: true, useCloudKit: true)
        defer { f.cleanup() }
        try await f.store.save(CalorieDocument())
        await f.model.load()
        f.model.setMCPRenewalForegroundActive(true)
        await f.model.syncNow(confirmExistingJournal: true)
        let fixture = MCPExecutorFixture()
        fixture.store.onCommit = { writes in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let records = try writes.map { write in
                MirrorRecord(name: write.key.recordName, modifiedAt: Date(timeIntervalSince1970: Double(write.modifiedAt) / 1000),
                             payload: try write.payload.map { try encoder.encode($0) })
            }
            await f.transport.push(records)
            // The executor still performs post-save and pre-receipt checks.
            // Fail the following lookup, the first deferred import check.
            await f.currentOwner.failOneLookup(after: 2)
        }
        let job = try fixture.job("create_journal_record", args: fixture.createFood,
                                  ownerFingerprint: CalorieCloudOwner.fingerprint(for: "initial-icloud-owner"))
        let result = await f.model.executeMCPJob(job, executor: fixture.executor)
        XCTAssertEqual(result.state, .applied)
        for _ in 0..<200 where !f.model.canPollMCPExecution {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(f.model.canPollMCPExecution)
        XCTAssertTrue(f.model.document.foods.contains { $0.id == fixture.foodID })
        XCTAssertEqual(fixture.store.batches.count, 1)
    }

    func testMCPLeaseExpirationCancelsBeforeNativeCommit() async throws {
        let f = try CommitFixture(verifyCloudOwner: true, useCloudKit: true)
        defer { f.cleanup() }
        try await f.store.save(CalorieDocument())
        await f.model.load()
        f.model.setMCPRenewalForegroundActive(true)
        await f.model.syncNow(confirmExistingJournal: true)
        XCTAssertTrue(f.model.canPollMCPExecution)
        let fixture = MCPExecutorFixture()
        var cancelled = false
        fixture.store.beforeSave = {
            do {
                try await Task.sleep(for: .seconds(20))
            } catch {
                cancelled = true
                throw error
            }
        }
        let job = try fixture.job("create_journal_record", args: fixture.createFood,
                                  expiresAt: .now.addingTimeInterval(2),
                                  ownerFingerprint: CalorieCloudOwner.fingerprint(for: "initial-icloud-owner"))
        let result = await f.model.executeMCPJob(job, executor: fixture.executor)
        XCTAssertEqual(result.state, .rejected)
        XCTAssertTrue(cancelled)
        XCTAssertTrue(fixture.store.batches.isEmpty)
        XCTAssertFalse(f.model.mcpCommandInProgress)
    }

    func testOpeningLocallyInvalidatesAnOutstandingRestore() async throws {
        let f = try CommitFixture(verifyCloudOwner: true)
        defer { f.cleanup() }
        let model = f.model
        await f.transport.onPull { await model.continueWhileRestoring() }
        await model.openJournal()
        XCTAssertFalse(model.isRestoringCloud)
        XCTAssertTrue(model.hasLoadedDocument)
        XCTAssertNil(model.document.lastSyncedAt)
    }

    func testOwnerChangeDuringPullCannotCommitOrPush() async throws {
        let f = try CommitFixture(verifyCloudOwner: true)
        defer { f.cleanup() }
        await f.model.load()
        let foreign = MirrorRecord(
            name: "water-99999999-9999-4999-8999-999999999999",
            modifiedAt: .now,
            payload: Data(#"{"recordType":"waterEntry","id":"99999999-9999-4999-8999-999999999999","timestamp":"2026-09-01T09:00:00Z","millilitres":750}"#.utf8)
        )
        await f.transport.setRemote([foreign])
        await f.transport.onPull { await f.currentOwner.setID("foreign") }

        await f.model.syncNow(confirmExistingJournal: true)

        XCTAssertTrue(f.model.document.waterEntries.isEmpty)
        XCTAssertEqual(f.model.document.syncState, .failed)
        let remote = await f.transport.remoteRecords()
        XCTAssertEqual(remote, [foreign])
    }

    func testLegacyBackupMergesWithNewLocalEntriesAndCanBeImportedAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CalorieStore(fileURL: root.appending(path: "journal.json"))
        let model = AppModel(store: store)
        await model.load()
        let data = LegacyExportFixture.data()

        await model.prepareImport(data)
        XCTAssertNotNil(model.legacyImport)
        await model.addWater(350)
        await model.confirmImport()

        let merged = try await store.load()
        XCTAssertEqual(merged.waterEntries.filter { $0.millilitres == 350 }.count, 1)
        XCTAssertTrue(merged.foods.contains { $0.name == "Legacy oats" })
        await model.prepareImport(data)
        await model.confirmImport()
        let replayed = try await store.load()
        XCTAssertEqual(replayed, merged)
    }

    func testConfirmImportKeepsJournalWhenBookkeepingResetFails() async throws {
        let f = try CommitFixture()
        defer { f.cleanup() }
        await f.model.load()
        var replacement = CalorieDocument()
        replacement.foods.append(Food(
            name: "Imported meal", servingName: "1 plate",
            nutrients: Nutrients(calories: 500, protein: 30, carbohydrates: 40, fat: 15, fibre: 5)
        ))
        let data = try await f.store.export(replacement)
        await f.model.prepareImport(data)
        XCTAssertTrue(f.model.isImportConfirmationPresented)

        // Forget must delete the bookkeeping file; a read-only directory makes
        // that throw, which must abort the replace rather than swallow it.
        try FileManager.default.createDirectory(
            at: f.bookkeepingURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: f.bookkeepingURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: f.bookkeepingURL.deletingLastPathComponent().path
        )

        await f.model.confirmImport()

        XCTAssertFalse(f.model.document.foods.contains(where: { $0.name == "Imported meal" }),
                       "A failed bookkeeping reset must not be followed by replacement")
        XCTAssertNotNil(f.model.importPreview)
        XCTAssertEqual(f.model.message, "Could not prepare the journal import. Your current journal was kept.")

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: f.bookkeepingURL.deletingLastPathComponent().path
        )
        await f.model.confirmImport()
        XCTAssertTrue(f.model.document.foods.contains(where: { $0.name == "Imported meal" }))
        XCTAssertNil(f.model.importPreview)
    }


}

@MainActor
private final class CommitFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store: CalorieStore
    let runtime: MirrorRuntime
    let transport: FakeTransport
    let model: AppModel
    let bookkeepingURL: URL
    let currentOwner = FakeCloudOwner()

    init(verifyCloudOwner: Bool = false, useCloudKit: Bool = false) throws {
        let store = CalorieStore(fileURL: root.appending(path: "journal.json"))
        self.store = store
        let transport = FakeTransport()
        self.transport = transport
        bookkeepingURL = root.appending(path: "sync/mirror.json")
        let owner = verifyCloudOwner ? CalorieCloudOwner(fileURL: root.appending(path: "owner")) { [currentOwner] in
            try await currentOwner.lookup()
        } : nil
        let syncTransport: any MirrorTransport
        if let owner {
            syncTransport = CalorieCloudTransport(base: transport, owner: owner)
        } else {
            syncTransport = transport
        }
        runtime = MirrorRuntime(
            transports: [syncTransport],
            store: MirrorBookkeepingStore(fileURL: bookkeepingURL)
        )
        model = AppModel(store: store, useCloudKit: useCloudKit, mirror: runtime, cloudOwner: owner)
        model.setCloudAccess(true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class MCPTestGate {
    private var entered = false
    private var observer: CheckedContinuation<Void, Never>?
    private var suspended: CheckedContinuation<Void, Never>?

    func signal() {
        entered = true
        observer?.resume()
        observer = nil
    }

    func suspend() async {
        signal()
        await withCheckedContinuation { suspended = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { observer = $0 }
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}

private actor FakeCloudOwner {
    private(set) var id = "initial-icloud-owner"
    private var lookupAction: (@Sendable () async -> Void)?
    private var lookupsBeforeFailure: Int?
    func failOneLookup(after lookups: Int) { lookupsBeforeFailure = lookups }
    func setID(_ id: String) { self.id = id }
    func onLookup(_ action: (@Sendable () async -> Void)?) { lookupAction = action }
    func lookup() async throws -> String {
        await lookupAction?()
        if let remaining = lookupsBeforeFailure {
            if remaining == 0 {
                lookupsBeforeFailure = nil
                throw URLError(.notConnectedToInternet)
            }
            lookupsBeforeFailure = remaining - 1
        }
        return id
    }
}

private actor FakeTransport: MirrorTransport {
    nonisolated let id = "cloudkit"
    private var remote: [MirrorRecord] = []
    private var availabilityResult: MirrorAvailability = .available
    private var pullAction: (@Sendable () async -> Void)?

    func availability() -> MirrorAvailability { availabilityResult }
    func setAvailability(_ value: MirrorAvailability) { availabilityResult = value }
    func onPull(_ action: @escaping @Sendable () async -> Void) { pullAction = action }

    func pull(since _: Data?) async -> MirrorPullPage {
        await pullAction?()
        return MirrorPullPage(records: remote, nextToken: Data("1".utf8))
    }

    func push(_ records: [MirrorRecord]) {
        for record in records {
            remote.removeAll { $0.name == record.name }
            remote.append(record)
        }
    }

    func setRemote(_ records: [MirrorRecord]) { remote = records }
    func remoteRecords() -> [MirrorRecord] { remote }
}
private enum CaloriePullFixture {
    static let foodID = "11111111-1111-4111-8111-111111111111"
    static let entryID = "22222222-2222-4222-8222-222222222222"
    static let waterID = "33333333-3333-4333-8333-333333333333"
    static let weightID = "44444444-4444-4444-8444-444444444444"
    static let routineID = "55555555-5555-4555-8555-555555555555"
    static let checkInID = "66666666-6666-4666-8666-666666666666"
    static let cycleID = "77777777-7777-4777-8777-777777777777"

    static func records() throws -> [MirrorRecord] {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        func payload(_ json: String) -> Data { Data(json.utf8) }
        return [
            MirrorRecord(name: "food-\(foodID)", modifiedAt: at, payload: payload(#"{"recordType":"food","id":""# + foodID + #"","name":"Pulled oats","servingName":"1 bowl","servingGrams":60,"nutrients":{"calories":380,"protein":12,"carbohydrates":66,"fat":7,"fibre":9},"isFavorite":true,"isArchived":false,"isCustom":true}"#)),
            MirrorRecord(name: "entry-\(entryID)", modifiedAt: at, payload: payload(#"{"recordType":"foodEntry","id":""# + entryID + #"","foodID":""# + foodID + #"","foodName":"Pulled oats","meal":"Breakfast","timestamp":"2026-09-01T08:00:00Z","servings":1,"nutrients":{"calories":380,"protein":12,"carbohydrates":66,"fat":7,"fibre":9}}"#)),
            MirrorRecord(name: "water-\(waterID)", modifiedAt: at, payload: payload(#"{"recordType":"waterEntry","id":""# + waterID + #"","timestamp":"2026-09-01T09:00:00Z","millilitres":750}"#)),
            MirrorRecord(name: "weight-\(weightID)", modifiedAt: at, payload: payload(#"{"recordType":"weightEntry","id":""# + weightID + #"","date":"2026-09-01T07:00:00Z","kilograms":70.5}"#)),
            MirrorRecord(name: "routine-\(routineID)", modifiedAt: at, payload: payload(#"{"recordType":"routine","id":""# + routineID + #"","name":"Evening routine","period":"Evening","isArchived":false}"#)),
            MirrorRecord(name: "checkin-\(checkInID)", modifiedAt: at, payload: payload(#"{"recordType":"checkIn","id":""# + checkInID + #"","routineID":""# + routineID + #"","date":"2026-09-01T21:00:00Z"}"#)),
            MirrorRecord(name: "goalcycle-\(cycleID)", modifiedAt: at, payload: payload(#"{"recordType":"goalCycle","id":""# + cycleID + #"","kind":"cut","goal":"lose_gentle","startOn":"2026-09-01","createdAt":"2026-09-01T00:00:00Z","updatedAt":"2026-09-01T00:00:00Z"}"#)),
            MirrorRecord(name: "profile-\(CalorieMirrorNaming.profileID)", modifiedAt: at, payload: payload(#"{"recordType":"profile","name":"Remote profile","goal":"Maintain","activity":"Moderate","waterTargetMillilitres":2500}"#)),
            MirrorRecord(name: "cyclecontext-\(CalorieMirrorNaming.cycleContextID)", modifiedAt: at, payload: payload(#"{"recordType":"cycleContext","enabled":true,"typicalCycleDays":28}"#)),
            MirrorRecord(name: "theme-\(CalorieMirrorNaming.themeID)", modifiedAt: at, payload: payload(#"{"recordType":"theme","theme":"Dark"}"#)),
            MirrorRecord(name: "note-2026-09-01", modifiedAt: at, payload: payload(#"{"recordType":"dailyNote","date":"2026-09-01","text":"Pulled note"}"#)),
        ]
    }
}
private enum LegacyExportFixture {
    static func data() -> Data {
        Data(#"""
        {
          "schema": "calorie-journal-backup",
          "version": 2,
          "generatedAt": "2026-09-01T00:00:00Z",
          "profile": {
            "displayName": "Legacy",
            "activityLevel": "moderate",
            "goal": "maintain",
            "waterTargetMl": 2500
          },
          "foods": [
            {
              "id": "legacy-food-1",
              "name": "Legacy oats",
              "servingMode": "serving",
              "unitLabel": "1 bowl",
              "defaultAmount": 60,
              "calories": 380,
              "carbsG": 66,
              "proteinG": 12,
              "fibreG": 9,
              "favourite": true
            }
          ],
          "entries": [],
          "waterEntries": [],
          "medications": [],
          "medicationCheckIns": [],
          "weights": [],
          "cycleSessions": []
        }
        """#.utf8)
    }
}
