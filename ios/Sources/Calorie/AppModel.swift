import CalorieCore
import CloudKit
import Foundation
import Observation
import PersonalSyncKit
import SwiftUI

@MainActor
@Observable
final class AppModel {
    private var storeGeneration = UUID()
    private var isReplacingStore = false
    private(set) var document: CalorieDocument = .starter
    var selectedDate = Date.now
    var selectedTab = 0
    var isLoading = true
    private(set) var hasLoadedDocument = false
    private(set) var isSaving = false
    private var localWriteWaiters: [CheckedContinuation<Void, Never>] = []
    var isQuickLogPresented = false
    var message: String?
    private(set) var saveError: String?
    var lastDeletedEntry: FoodEntry?
    var importPreview: CalorieDocument?
    var isImportConfirmationPresented = false
    private(set) var needsCloudConfirmation = false
    private(set) var cloudNotice: String?
    private(set) var isRestoringCloud = false
    private var isOpeningJournal = false
    private(set) var isSyncing = false
    private(set) var forceCalorieOnboarding = false
    private(set) var mcpRenewalNotice: String?
    private(set) var mcpRenewalForegroundActive = false
    private var mcpRenewalForegroundGeneration = UUID()
    private(set) var mcpCommandInProgress = false
    private var mcpImportPending = false
    private(set) var isSubmittingQuickLog = false
    private var localCommandExclusions = 0
    private(set) var mcpExecutionNotice: String?

    private let store: CalorieStore
    private var mirror: MirrorRuntime?
    private var cloudOwner: CalorieCloudOwner?
    private let useCloudKit: Bool
    private let interactionMetrics: LocalInteractionMetricsStore
    private let interactionMetricsEnabled: Bool
    private var activeLocalMutations = 0
    private var syncRequestedAfterMutation = false
    private var mayBindCloud = false
    private var cloudAccessEnabled: Bool
    private var pausedForCloudOwner = false
    private var canScheduleSync: Bool {
        mirror != nil && cloudAccessEnabled && !pausedForCloudOwner
    }
    private(set) var legacyImport: CloudJournalSnapshot?

    init(
        store: CalorieStore = CalorieStore(),
        useCloudKit: Bool = false,
        mirror: MirrorRuntime? = nil,
        cloudOwner: CalorieCloudOwner? = nil,
        interactionMetrics: LocalInteractionMetricsStore? = nil
    ) {
        self.store = store
        self.mirror = mirror
        self.cloudOwner = cloudOwner
        self.useCloudKit = useCloudKit
        cloudAccessEnabled = !useCloudKit && cloudOwner == nil
        self.interactionMetrics = interactionMetrics ?? LocalInteractionMetricsStore(
            fileURL: store.fileURL.deletingLastPathComponent().appending(path: "interaction-metrics-v1.json")
        )
        let arguments = Self.demoArguments
        interactionMetricsEnabled = !arguments.contains(where: {
            $0.hasSuffix("-demo") || $0 == "--persistent-ui-fixture" || $0 == "--cleanup-persistent-ui-fixture"
        })
        if arguments.contains("--progress-demo") { selectedTab = 1 }
        if arguments.contains("--foods-demo") { selectedTab = 2 }
        if arguments.contains("--you-demo") { selectedTab = 3 }
    }

    private static var demoArguments: [String] {
        #if DEBUG
        ProcessInfo.processInfo.arguments
        #else
        []
        #endif
    }

    var cloudStatusText: String {
        if isSyncing { return "Syncing" }
        if needsCloudConfirmation { return "On this device" }
        return CalorieSyncStatusCopy.text(for: document.syncState)
    }

    var cloudStatusSymbol: String {
        CalorieSyncStatusCopy.symbol(for: needsCloudConfirmation ? .localOnly : document.syncState)
    }

    var preferredColorScheme: ColorScheme? {
        switch document.theme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var selectedEntries: [FoodEntry] { document.entries(on: selectedDate) }
    var selectedTotals: Nutrients { document.totals(on: selectedDate) }
    var targetExplanation: TargetExplanation? { TargetCalculator.targets(for: document.profile) }
    var dailyScoreTargets: DailyScoreTargets {
        let nutrientTargets = targetExplanation?.target
        let activeCycle = document.goalCycleSessions?
            .filter { $0.endOn == nil }
            .max { $0.updatedAt < $1.updatedAt }
        return DailyScoreTargets(
            calorieRange: activeCycle?.calorieRange,
            calorieTarget: nutrientTargets?.calories,
            proteinTarget: activeCycle?.proteinRange?.first ?? nutrientTargets?.protein,
            fibreTarget: nutrientTargets?.fibre
        )
    }
    var guidance: [GuidanceItem] {
        GuidanceEngine.items(
            entries: selectedEntries,
            now: .now,
            bedtimeHour: preferredBedtimeHour,
            fastingThresholdHours: document.profile.fastingThresholdHours
        )
    }

    private var preferredBedtimeHour: Int {
        guard
            let wakeTime = document.profile.wakeTime,
            let sleepHours = document.profile.sleepHours,
            let separator = wakeTime.firstIndex(of: ":"),
            let wakeHour = Int(wakeTime[..<separator]),
            let wakeMinute = Int(wakeTime[wakeTime.index(after: separator)...])
        else { return 23 }
        let wakeMinutes = wakeHour * 60 + wakeMinute
        let bedtimeMinutes = (wakeMinutes - Int((sleepHours * 60).rounded()) + 24 * 60) % (24 * 60)
        return bedtimeMinutes / 60
    }

    func openJournal() async {
        guard isLoading, !isOpeningJournal else { return }
        isOpeningJournal = true
        defer { isOpeningJournal = false }
        await load(restoringCloud: true)
    }

    func load(restoringCloud: Bool = false) async {
        defer { isLoading = false }
        guard beginLocalCommandExclusion() else { return }
        defer { endLocalCommandExclusion() }
        do {
            let arguments = Self.demoArguments
            if arguments.contains("--recovery-demo") { throw CocoaError(.fileReadCorruptFile) }
            if arguments.contains("--reset-onboarding") {
                CalorieOnboardingPreferences.reset()
            }
            if arguments.contains("--onboarding-demo") {
                document = .starter
                forceCalorieOnboarding = true
            } else {
                mayBindCloud = !FileManager.default.fileExists(atPath: store.fileURL.path)
                if mayBindCloud, restoringCloud {
                    // A missing journal is a restore, never an instruction to
                    // delete records remembered by older sync bookkeeping.
                    try await mirror?.forgetBookkeeping()
                }
                document = arguments.contains("--fresh-demo") ? .sample : try await store.load()
            }
            hasLoadedDocument = true
            if arguments.contains("--quick-log-demo") { isQuickLogPresented = true }
            if restoringCloud, mirror != nil {
                if mayBindCloud {
                    isRestoringCloud = true
                    isLoading = false
                    await syncNow()
                    isRestoringCloud = false
                } else {
                    Task { await syncNow() }
                }
            }
        } catch {
            message = error.localizedDescription
        }
    }

    func shouldPresentCalorieOnboarding(completed: Bool) -> Bool {
        let hasLocalActivity = !document.foodEntries.isEmpty
            || !document.waterEntries.isEmpty
            || !document.weightEntries.isEmpty
            || !document.routineCheckIns.isEmpty
            || document.foods.contains(where: \.isCustom)
        return CalorieOnboardingPolicy.shouldPresent(
            completed: completed,
            hasLocalActivity: hasLocalActivity,
            cloudActivityCount: 0,
            forced: forceCalorieOnboarding
        )
    }

    func dismissOnboarding() {
        forceCalorieOnboarding = false
    }

    @discardableResult
    func completeExploringFirst() async -> Bool {
        let succeeded = await mutate { document in
            document.completeExploringFirst()
        }
        if succeeded {
            selectedTab = 0
            message = nil
        }
        return succeeded
    }

    @discardableResult
    func completeOnboarding(
        configuration: CalorieOnboardingConfiguration,
        food: Food,
        servings: Double,
        meal: Meal,
        saveFood: Bool
    ) async -> Bool {
        let succeeded = await mutate { document in
            document.profile.units = configuration.units
            document.profile.onboardingComplete = true
            switch configuration.targets {
            case .later, .estimateLater:
                document.profile.manualCalorieTarget = nil
                document.profile.manualMacroTargets = nil
            case let .manual(targets):
                document.profile.manualCalorieTarget = targets.calories
                document.profile.manualMacroTargets = targets
            }
            if saveFood {
                document.addCustomFood(food)
            }
            document.log(food: food, servings: servings, meal: meal, at: selectedDate)
        }
        if succeeded {
            selectedTab = 0
            message = nil
        }
        return succeeded
    }

    @discardableResult
    func submitQuickLog(_ food: Food, servings: Double, meal: Meal, at date: Date) async -> Bool {
        guard !isSubmittingQuickLog else { return false }
        isSubmittingQuickLog = true
        defer { isSubmittingQuickLog = false }
        return await log(food, servings: servings, meal: meal, at: date)
    }

    @discardableResult
    func log(_ food: Food, servings: Double, meal: Meal, at date: Date) async -> Bool {
        let committed = await mutate({ $0.log(food: food, servings: servings, meal: meal, at: date) })
        if interactionMetricsEnabled { interactionMetrics.record(committed ? .logSaved : .logSaveFailed) }
        guard committed else { return false }
        isQuickLogPresented = false
        message = "\(food.name) added."
        return true
    }

    func delete(_ entry: FoodEntry) async {
        guard await mutate({ document in
            _ = try document.deleteEntry(entry.id)
        }) else { return }
        lastDeletedEntry = entry
        message = "Entry removed. Undo is available below."
    }

    func undoDelete() async {
        guard let entry = lastDeletedEntry else { return }
        guard await mutate({ $0.restoreEntry(entry) }) else { return }
        lastDeletedEntry = nil
        message = "Entry restored."
    }

    func duplicate(_ entry: FoodEntry) async {
        guard await mutate({ try $0.duplicateEntry(entry.id) }) else { return }
        message = "Entry duplicated."
    }

    @discardableResult
    func update(_ entry: FoodEntry, servings: Double, meal: Meal, timestamp: Date) async -> Bool {
        let committed = await mutate { document in
            guard let index = document.foodEntries.firstIndex(where: { $0.id == entry.id }) else {
                throw CalorieError.entryNotFound
            }
            var updated = entry
            updated.servings = max(0.05, servings)
            updated.meal = meal
            updated.timestamp = timestamp
            if let food = document.foods.first(where: { $0.id == entry.foodID }) {
                updated.foodName = food.name
                updated.nutrients = food.nutrients.scaled(by: updated.servings)
            } else {
                updated.nutrients = entry.nutrients.scaled(by: updated.servings / max(entry.servings, 0.0001))
            }
            document.foodEntries[index] = updated
        }
        if interactionMetricsEnabled { interactionMetrics.record(committed ? .entryEditSaved : .entryEditSaveFailed) }
        guard committed else { return false }
        message = "Food entry updated."
        return true
    }

    func addWater(_ millilitres: Int) async {
        let date = selectedDate
        await mutate { $0.addWater(millilitres, at: date) }
    }

    func toggleRoutine(_ routine: MedicationRoutine) async {
        let date = selectedDate
        await mutate {
            $0.toggleRoutine(routine.id, on: date)
        }
    }

    func toggleFavorite(_ food: Food) async {
        await mutate { $0.toggleFavorite(food.id) }
    }

    @discardableResult
    func addCustomFood(_ food: Food) async -> Bool {
        let committed = await mutate { $0.addCustomFood(food) }
        guard committed else { return false }
        message = "Custom food saved."
        return committed
    }

    @discardableResult
    func saveFood(_ food: Food) async -> Bool {
        let committed = await mutate { document in
            if let index = document.foods.firstIndex(where: { $0.id == food.id }) {
                document.foods[index] = food
            } else {
                document.addCustomFood(food)
            }
        }
        guard committed else { return false }
        message = "Food saved."
        return committed
    }

    func toggleArchive(_ food: Food) async {
        await mutate { document in
            guard let index = document.foods.firstIndex(where: { $0.id == food.id }) else { return }
            document.foods[index].isArchived.toggle()
        }
    }

    @discardableResult
    func saveDailyContext(weightKilograms: Double?, note: String, cycle: CycleContext) async -> Bool {
        let date = selectedDate
        let committed = await mutate { document in
            let calendar = Calendar.current
            document.weightEntries.removeAll { calendar.isDate($0.date, inSameDayAs: date) }
            if let weightKilograms, weightKilograms > 0 {
                document.weightEntries.append(WeightEntry(date: date, kilograms: weightKilograms))
            }
            let key = DateKey.string(date)
            let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedNote.isEmpty {
                document.dailyNotes.removeValue(forKey: key)
            } else {
                document.dailyNotes[key] = trimmedNote
            }
            document.cycle = cycle
        }
        guard committed else { return false }
        message = "Daily context saved."
        return committed
    }

    @discardableResult
    func saveRoutine(_ routine: MedicationRoutine) async -> Bool {
        let committed = await mutate { document in
            if let index = document.routines.firstIndex(where: { $0.id == routine.id }) {
                document.routines[index] = routine
            } else {
                document.routines.append(routine)
            }
        }
        return committed
    }

    func toggleArchive(_ routine: MedicationRoutine) async {
        var updated = routine
        updated.isArchived.toggle()
        await saveRoutine(updated)
    }

    @discardableResult
    func updateProfile(_ profile: Profile) async -> Bool {
        let committed = await mutate { $0.profile = profile }
        return committed
    }

    func setTheme(_ theme: AppTheme) async {
        await mutate { $0.theme = theme }
    }

    func prepareImport(_ data: Data) async {
        do {
            if let legacy = try? CloudJournalMapper.decode(data) {
                importPreview = legacy.document
                legacyImport = legacy
            } else {
                importPreview = try await store.previewImport(data)
                legacyImport = nil
            }
            isImportConfirmationPresented = true
        } catch {
            message = error.localizedDescription
        }
    }

    func confirmImport() async {
        guard beginLocalCommandExclusion() else { return }
        defer { endLocalCommandExclusion() }
        guard let importPreview else { return }
        do {
            if let legacyImport {
                // Merge into the latest saved version and keep the iCloud ledger.
                // A legacy backup can only add history and never signal deletions.
                try await commitLocalChange { next in
                    next = CloudJournalMapper.mergeLegacyImport(into: next, cloud: legacyImport)
                    if mirror != nil { next.syncState = .pending }
                }
                self.legacyImport = nil
                message = "Backup merged into your journal."
                Task { await syncNow() }
            } else {
                try await replaceLocalDocument(importPreview)
                message = "Calorie journal replaced."
            }
            self.importPreview = nil
            isImportConfirmationPresented = false
        } catch {
            saveError = error.localizedDescription
            message = "Could not prepare the journal import. Your current journal was kept."
        }
    }

    func resetLocalData() async {
        guard beginLocalCommandExclusion() else { return }
        defer { endLocalCommandExclusion() }
        do {
            try await replaceLocalDocument(.starter)
            message = "Local journal reset."
        } catch {
            saveError = error.localizedDescription
            message = error.localizedDescription
        }
    }

    private func replaceLocalDocument(_ replacement: CalorieDocument) async throws {
        guard !isReplacingStore else { throw CalorieMirrorError.documentNotLoaded }
        isReplacingStore = true
        invalidateSyncPasses()
        defer { isReplacingStore = false }
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        // A reset or import must never turn the previous ledger into bulk deletions.
        try await mirror?.forgetBookkeeping()
        var next = replacement
        // Backups carry journal content, and their old ownership and sync status
        // cannot grant access to another account or claim a successful sync.
        next.cloudAccountID = document.cloudAccountID
        next.legacyImportedAccountIDs = document.legacyImportedAccountIDs
        next.syncState = .localOnly
        next.lastSyncedAt = nil
        try await store.save(next)
        document = next
        hasLoadedDocument = true
        saveError = nil
    }

    func syncNow(confirmExistingJournal: Bool = false) async {
        await synchronize(confirmExistingJournal: confirmExistingJournal, withinMCPCommand: false)
    }

    private func synchronize(confirmExistingJournal: Bool = false, withinMCPCommand: Bool) async {
        guard let mirror, cloudAccessEnabled, hasLoadedDocument, !isReplacingStore else { return }
        guard (!mcpCommandInProgress || withinMCPCommand), !isSyncing, activeLocalMutations == 0 else {
            syncRequestedAfterMutation = true
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            if !mcpCommandInProgress, cloudAccessEnabled, activeLocalMutations == 0, syncRequestedAfterMutation {
                syncRequestedAfterMutation = false
                Task { await syncNow() }
            }
        }
        let pass = makeMirrorPass()
        do {
            if confirmExistingJournal {
                try await mirror.repullAll()
            }
            try await cloudOwner?.prepare(mayBind: mayBindCloud || confirmExistingJournal)
            guard pass.generation == storeGeneration else { return }
            pausedForCloudOwner = false
            needsCloudConfirmation = false
            cloudNotice = nil

            let outcome = try await mirror.synchronize(
                records: { try await self.mirrorRecords(for: pass) },
                validateLocalSnapshot: { _ in try await self.validateMirrorPass(pass) },
                apply: { try await self.commitMirrorRecords($0, pass: pass) }
            )
            try await saveSyncOutcome(outcome, pass: pass)
        } catch CalorieCloudOwner.AccessError.confirmationRequired {
            guard pass.generation == storeGeneration else { return }
            needsCloudConfirmation = true
            cloudNotice = nil
        } catch CalorieMirrorError.documentNotLoaded {
            // A newer local write or a locked journal already superseded this pass.
        } catch {
            await handleSyncFailure(error, generation: pass.generation, withinMCPCommand: withinMCPCommand)
        }
    }

    private func handleSyncFailure(_ error: Error, generation: UUID, withinMCPCommand: Bool) async {
        guard generation == storeGeneration else { return }
        if withinMCPCommand && (Task.isCancelled || error is CancellationError || (error as? CKError)?.code == .operationCancelled) {
            syncRequestedAfterMutation = true
            return
        }
        pauseAutomaticSyncIfNeeded(error)
        if withinMCPCommand && !pausedForCloudOwner { syncRequestedAfterMutation = true }
        cloudNotice = (error as? CalorieCloudOwner.AccessError)?.localizedDescription
            ?? "Couldn’t finish iCloud sync. Your journal is available on this iPhone."
        try? await setSyncState(.failed, generation: generation)
    }

    private func pauseAutomaticSyncIfNeeded(_ error: Error) {
        guard let ownerError = error as? CalorieCloudOwner.AccessError else { return }
        switch ownerError {
        case .differentAccount, .noAccount:
            pausedForCloudOwner = true
            syncRequestedAfterMutation = false
        case .confirmationRequired:
            break
        }
    }

    private func saveSyncOutcome(_ outcome: MirrorRuntime.Outcome, pass: MirrorPass) async throws {
        // A stale pass cannot write a failure or a receipt over a newer journal.
        try validatePassSnapshot(pass)
        guard outcome.isComplete else {
            cloudNotice = "Couldn’t finish iCloud sync. Your journal is available on this iPhone."
            try await setSyncState(.failed, generation: pass.generation)
            return
        }
        try await commitLocalChange { next in
            try await validateMirrorPassLocked(pass)
            next.syncState = .synced
            next.lastSyncedAt = outcome.completedAt
        }
    }

    private func setSyncState(_ state: SyncState, generation: UUID) async throws {
        guard document.syncState != state else { return }
        try await commitLocalChange { next in
            guard !isReplacingStore, generation == storeGeneration else {
                throw CalorieMirrorError.documentNotLoaded
            }
            next.syncState = state
        }
    }

    func continueWhileRestoring() {
        guard isRestoringCloud else { return }
        invalidateSyncPasses()
        isRestoringCloud = false
    }

    func setCloudAccess(_ enabled: Bool) {
        guard enabled != cloudAccessEnabled else { return }
        cloudAccessEnabled = enabled
        if enabled {
            if useCloudKit, mirror == nil {
                let cloud = CalorieCloudSync(directory: store.fileURL.deletingLastPathComponent())
                mirror = cloud.runtime
                cloudOwner = cloud.owner
            }
        } else {
            invalidateSyncPasses()
        }
    }

    func invalidateSyncPasses() {
        storeGeneration = UUID()
        syncRequestedAfterMutation = false
    }

    func refreshFromCloud() async {
        guard !isLoading else { return }
        await syncNow()
    }

    /// MCP authorization must follow the same explicitly bound native iCloud
    /// owner as the journal. This check never creates a new owner binding.
    func setMCPRenewalForegroundActive(_ active: Bool) {
        guard active != mcpRenewalForegroundActive else { return }
        mcpRenewalForegroundActive = active
        mcpRenewalForegroundGeneration = UUID()
    }

    func clearMCPRenewalNotice() { mcpRenewalNotice = nil }

    func validateMCPRenewalAccess() async throws {
        guard mcpRenewalForegroundActive else { throw CancellationError() }
        let foregroundGeneration = mcpRenewalForegroundGeneration
        do {
            try await validateBoundMCPJournal(foregroundGeneration: foregroundGeneration)
            mcpRenewalNotice = nil
        } catch {
            if foregroundGeneration == mcpRenewalForegroundGeneration, !(error is CancellationError) {
                mcpRenewalNotice = (error as? CalorieCloudOwner.AccessError)?.localizedDescription
                    ?? "iCloud is temporarily unavailable. ChatGPT access will retry when the journal is available."
            }
            throw error
        }
    }

    private func validateBoundMCPJournal(foregroundGeneration: UUID, expectedFingerprint: String? = nil) async throws {
        try Task.checkCancellation()
        guard mcpRenewalForegroundActive, useCloudKit, cloudAccessEnabled, hasLoadedDocument,
              !needsCloudConfirmation, !pausedForCloudOwner, let cloudOwner else {
            throw CalorieCloudOwner.AccessError.confirmationRequired
        }
        let generation = storeGeneration
        try await cloudOwner.prepare(mayBind: false, expectedFingerprint: expectedFingerprint)
        try Task.checkCancellation()
        guard foregroundGeneration == mcpRenewalForegroundGeneration, generation == storeGeneration else {
            throw CancellationError()
        }
        guard cloudAccessEnabled, hasLoadedDocument, !needsCloudConfirmation, !pausedForCloudOwner else {
            throw CalorieCloudOwner.AccessError.confirmationRequired
        }
    }

    /// Only an already bound, synced, unlocked native journal may run commands.
    var isMCPExecutionJournalReady: Bool {
        useCloudKit && cloudAccessEnabled && hasLoadedDocument && mcpRenewalForegroundActive &&
            !isLoading && !isRestoringCloud && !isOpeningJournal && !needsCloudConfirmation &&
            !pausedForCloudOwner && !isReplacingStore && document.syncState == .synced
    }

    var canPollMCPExecution: Bool {
        isMCPExecutionJournalReady && !mcpCommandInProgress && !mcpImportPending && !isSyncing && !isSaving && localCommandExclusions == 0
    }

    func clearMCPExecutionNotice() { mcpExecutionNotice = nil }

    func validateMCPExecutionAccess(expectedFingerprint: String? = nil) async throws {
        let foregroundGeneration = mcpRenewalForegroundGeneration
        do {
            try await validateBoundMCPJournal(foregroundGeneration: foregroundGeneration, expectedFingerprint: expectedFingerprint)
            guard !isLoading, !isRestoringCloud, !isOpeningJournal, !isReplacingStore,
                  document.syncState == .synced else { throw CalorieMCPError.unavailable }
            mcpExecutionNotice = nil
        } catch {
            if foregroundGeneration == mcpRenewalForegroundGeneration, !(error is CancellationError) {
                mcpExecutionNotice = (error as? CalorieCloudOwner.AccessError)?.localizedDescription
                    ?? "Open an up-to-date iCloud journal before connecting this device."
            }
            throw error
        }
    }

    /// Serialize native MCP operations with local edits and ordinary mirror passes.
    /// The CloudKit commit is authoritative; subsequent native import updates the
    /// existing mirror ledger and document, without a second storage path.
    func executeMCPJob(_ job: ICloudExecutionJob, executor: CalorieMCPExecutor) async -> ICloudExecutionOutcome {
        guard canPollMCPExecution, let ownerFingerprint = job.verifiedOwnerFingerprint else {
            return ICloudExecutionOutcome(state: .rejected, errorCode: CalorieMCPError.unavailable.rawValue)
        }
        mcpCommandInProgress = true
        let generation = storeGeneration
        let foregroundGeneration = mcpRenewalForegroundGeneration
        let command = Task { await executeBoundMCPJob(job, executor: executor, ownerFingerprint: ownerFingerprint) }
        let deadline = Task {
            do {
                try await Task.sleep(for: .seconds(max(0, job.expiresAt.timeIntervalSinceNow)))
                command.cancel()
            } catch { /* The command finished before its lease expired. */ }
        }
        // Keep the exclusion until the cancelled operation actually returns.
        // A submitted CloudKit change could still have committed.
        let outcome = await withTaskCancellationHandler {
            await command.value
        } onCancel: {
            command.cancel()
        }
        deadline.cancel()
        guard generation == storeGeneration, foregroundGeneration == mcpRenewalForegroundGeneration else {
            finishMCPCommand()
            return ICloudExecutionOutcome(state: outcome.state == .read || outcome.state == .rejected ? .rejected : .indeterminate,
                                          errorCode: "consent_changed")
        }
        if outcome.state == .applied || outcome.state == .indeterminate {
            queueMCPImport(generation: generation, foregroundGeneration: foregroundGeneration,
                           ownerFingerprint: ownerFingerprint)
        }
        finishMCPCommand()
        return outcome
    }

    private func queueMCPImport(generation: UUID, foregroundGeneration: UUID, ownerFingerprint: String) {
        // The authoritative commit is complete. Import through the ordinary
        // mirror path, whose local-write generation checks preserve in-flight
        // native edits. Only additional device claims wait for the pull.
        mcpImportPending = true
        Task {
            defer {
                mcpImportPending = false
                drainDeferredMCPSync()
            }
            do {
                try await validateBoundMCPJournal(foregroundGeneration: foregroundGeneration,
                                                  expectedFingerprint: ownerFingerprint)
            } catch {
                guard generation == storeGeneration, foregroundGeneration == mcpRenewalForegroundGeneration else { return }
                // Retry the exact owner check once for a transient lookup
                // failure. Persistent failure uses ordinary native sync recovery.
                do {
                    try await validateBoundMCPJournal(foregroundGeneration: foregroundGeneration,
                                                      expectedFingerprint: ownerFingerprint)
                } catch {
                    guard generation == storeGeneration, foregroundGeneration == mcpRenewalForegroundGeneration else { return }
                    await handleSyncFailure(error, generation: generation, withinMCPCommand: true)
                    return
                }
            }
            guard generation == storeGeneration else { return }
            await syncNow()
            if generation == storeGeneration, foregroundGeneration == mcpRenewalForegroundGeneration,
               document.syncState != .synced, !pausedForCloudOwner {
                await syncNow()
            }
        }
    }

    private func executeBoundMCPJob(_ job: ICloudExecutionJob, executor: CalorieMCPExecutor,
                                    ownerFingerprint: String) async -> ICloudExecutionOutcome {
        let generation = storeGeneration
        let foregroundGeneration = mcpRenewalForegroundGeneration
        @MainActor @Sendable func validate() async throws {
            try await validateMCPExecutionAccess(expectedFingerprint: ownerFingerprint)
            guard Date.now < job.expiresAt else { throw CalorieMCPError.unavailable }
            guard generation == storeGeneration, foregroundGeneration == mcpRenewalForegroundGeneration else {
                throw CancellationError()
            }
        }
        do {
            try await validate()
            await synchronize(withinMCPCommand: true)
            try await validate()
        } catch {
            return ICloudExecutionOutcome(state: .rejected, errorCode: CalorieMCPError.unavailable.rawValue)
        }
        return await executor.execute(job, validate: validate)
    }

    private func beginLocalCommandExclusion() -> Bool {
        // A native command already executing has the same exclusive journal.
        // Reject immediately so local forms keep their inputs and never queue
        // repeated taps for a second mutation when the cloud operation returns.
        guard !mcpCommandInProgress else {
            message = "ChatGPT is updating your journal. Try again when it finishes."
            return false
        }
        localCommandExclusions += 1
        return true
    }

    private func endLocalCommandExclusion() { localCommandExclusions -= 1 }

    private func finishMCPCommand() {
        mcpCommandInProgress = false
        drainDeferredMCPSync()
    }

    private func drainDeferredMCPSync() {
        if !mcpCommandInProgress, !mcpImportPending, cloudAccessEnabled, mcpRenewalForegroundActive,
           activeLocalMutations == 0, syncRequestedAfterMutation {
            syncRequestedAfterMutation = false
            Task { await syncNow() }
        }
    }

    // MARK: - Mirror records

    private static let recordEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let recordDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// The document's syncable set as canonical records: every entity plus a
    /// tombstone for any stamped record that left the document. Entity payloads
    /// are the existing CloudKit payloads with `recordType` injected.
    func mirrorRecords(from supplied: CalorieDocument? = nil) async throws -> [MirrorRecord] {
        let doc = supplied ?? document
        var records: [MirrorRecord] = []
        for food in doc.foods {
            records.append(try await makeRecord(name: "food-\(food.id.uuidString.lowercased())", entity: food, recordType: "food"))
        }
        for entry in doc.foodEntries {
            records.append(try await makeRecord(name: "entry-\(entry.id.uuidString.lowercased())", entity: entry, recordType: "foodEntry"))
        }
        for water in doc.waterEntries {
            records.append(try await makeRecord(name: "water-\(water.id.uuidString.lowercased())", entity: water, recordType: "waterEntry"))
        }
        for weight in doc.weightEntries {
            records.append(try await makeRecord(name: "weight-\(weight.id.uuidString.lowercased())", entity: weight, recordType: "weightEntry"))
        }
        for routine in doc.routines {
            records.append(try await makeRecord(name: "routine-\(routine.id.uuidString.lowercased())", entity: routine, recordType: "routine"))
        }
        for checkIn in doc.routineCheckIns {
            records.append(try await makeRecord(name: "checkin-\(checkIn.id.uuidString.lowercased())", entity: checkIn, recordType: "checkIn"))
        }
        for session in doc.goalCycleSessions ?? [] {
            records.append(try await makeRecord(name: "goalcycle-\(session.id.uuidString.lowercased())", entity: session, recordType: "goalCycle"))
        }
        records.append(try await makeRecord(
            name: "profile-\(CalorieMirrorNaming.profileID)",
            entity: doc.profile,
            recordType: "profile",
            isDefault: doc.profile == Profile()
        ))
        records.append(try await makeRecord(
            name: "cyclecontext-\(CalorieMirrorNaming.cycleContextID)",
            entity: doc.cycle,
            recordType: "cycleContext",
            isDefault: doc.cycle == CycleContext()
        ))
        records.append(try await makeRecord(
            name: "theme-\(CalorieMirrorNaming.themeID)",
            entity: MirrorThemePayload(theme: doc.theme),
            recordType: "theme",
            isDefault: doc.theme == .dark
        ))
        for (key, note) in doc.dailyNotes {
            records.append(try await makeRecord(
                name: "note-\(key)",
                entity: MirrorDailyNotePayload(date: key, text: note),
                recordType: "dailyNote"
            ))
        }
        let live = Set(records.map(\.name))
        for name in try await mirror?.knownRecordNames() ?? [] where !live.contains(name) {
            records.append(MirrorRecord(name: name, modifiedAt: .now, payload: nil, appendOnly: false))
        }
        return records
    }

    private func makeRecord<Entity: Encodable>(
        name: String,
        entity: Entity,
        recordType: String,
        isDefault: Bool = false
    ) async throws -> MirrorRecord {
        let object = try JSONSerialization.jsonObject(with: Self.recordEncoder.encode(entity))
        guard var fields = object as? [String: Any] else {
            throw CalorieMirrorError.invalidEntity(name)
        }
        fields["recordType"] = recordType
        let payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let stamp = try await mirror?.stamp(for: name)
        // Unconfigured fields on a fresh install yield to saved iCloud settings.
        let modifiedAt: Date
        if let stamp, stamp.fingerprint == MirrorLedger.fingerprint(of: payload) {
            modifiedAt = stamp.modifiedAt
        } else {
            modifiedAt = isDefault && stamp == nil ? .distantPast : .now
        }
        return MirrorRecord(name: name, modifiedAt: modifiedAt, payload: payload, appendOnly: false)
    }

    /// Commits pulled winners into the local document. Throwing leaves the
    /// pull token unsaved so the batch retries on the next pass.
    func commitMirrorRecords(_ records: [MirrorRecord], pass: MirrorPass? = nil) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard hasLoadedDocument else { throw CalorieMirrorError.documentNotLoaded }
        if let pass { try await validateMirrorPassLocked(pass) }
        var next = document
        var changed = false
        for record in records {
            guard let kind = CalorieMirrorNaming.kind(of: record.name) else { continue }
            try validateMirrorRecordIdentity(record, kind: kind)
            if let payload = record.payload {
                changed = try applyUpsert(kind: kind, payload: payload, to: &next) || changed
            } else {
                changed = applyTombstone(kind: kind, name: record.name, to: &next) || changed
            }
        }
        guard changed else { return }
        try await store.save(next)
        document = next
        if let pass {
            pass.expected = document
            try await validateMirrorPassLocked(pass)
        }
    }

    private func validateMirrorRecordIdentity(
        _ record: MirrorRecord,
        kind: CalorieMirrorNaming.Kind
    ) throws {
        switch kind {
        case .profile:
            guard record.name == "profile-\(CalorieMirrorNaming.profileID)" else {
                throw CalorieMirrorError.invalidEntity(record.name)
            }
        case .cycleContext:
            guard record.name == "cyclecontext-\(CalorieMirrorNaming.cycleContextID)" else {
                throw CalorieMirrorError.invalidEntity(record.name)
            }
        case .theme:
            guard record.name == "theme-\(CalorieMirrorNaming.themeID)" else {
                throw CalorieMirrorError.invalidEntity(record.name)
            }
        case .dailyNote:
            guard let payload = record.payload,
                  let note = try? decode(MirrorDailyNotePayload.self, from: payload),
                  record.name == "note-\(note.date)" else {
                if record.payload == nil { return }
                throw CalorieMirrorError.invalidEntity(record.name)
            }
        case .food, .foodEntry, .waterEntry, .weightEntry, .routine, .checkIn, .goalCycle:
            guard let expectedID = CalorieMirrorNaming.entityID(of: record.name) else {
                throw CalorieMirrorError.invalidEntity(record.name)
            }
            guard record.payload == nil || decodedEntityID(kind: kind, payload: record.payload!) == expectedID else {
                throw CalorieMirrorError.invalidEntity(record.name)
            }
        }
    }

    private func decodedEntityID(
        kind: CalorieMirrorNaming.Kind,
        payload: Data
    ) -> UUID? {
        switch kind {
        case .food: try? decode(Food.self, from: payload).id
        case .foodEntry: try? decode(FoodEntry.self, from: payload).id
        case .waterEntry: try? decode(WaterEntry.self, from: payload).id
        case .weightEntry: try? decode(WeightEntry.self, from: payload).id
        case .routine: try? decode(MedicationRoutine.self, from: payload).id
        case .checkIn: try? decode(RoutineCheckIn.self, from: payload).id
        case .goalCycle: try? decode(GoalCycleSession.self, from: payload).id
        case .profile, .cycleContext, .theme, .dailyNote: nil
        }
    }

    @MainActor
    final class MirrorPass {
        var expected: CalorieDocument
        let generation: UUID
        init(document: CalorieDocument, generation: UUID) {
            expected = document
            self.generation = generation
        }
    }

    func makeMirrorPass() -> MirrorPass {
        MirrorPass(document: document, generation: storeGeneration)
    }

    private func mirrorRecords(for pass: MirrorPass) async throws -> [MirrorRecord] {
        guard !isReplacingStore, pass.generation == storeGeneration else {
            throw CalorieMirrorError.documentNotLoaded
        }
        pass.expected = document
        return try await mirrorRecords(from: pass.expected)
    }

    private func validateMirrorPass(_ pass: MirrorPass) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try await validateMirrorPassLocked(pass)
    }

    private func validateMirrorPassLocked(_ pass: MirrorPass) async throws {
        try validatePassSnapshot(pass)
        try await cloudOwner?.prepare(mayBind: false)
        try validatePassSnapshot(pass)
    }

    private func validatePassSnapshot(_ pass: MirrorPass) throws {
        guard !isReplacingStore, pass.generation == storeGeneration, document == pass.expected else {
            throw CalorieMirrorError.documentNotLoaded
        }
    }

    private func decode<Entity: Decodable>(_ type: Entity.Type, from payload: Data) throws -> Entity {
        try Self.recordDecoder.decode(type, from: payload)
    }

    private func applyUpsert(
        kind: CalorieMirrorNaming.Kind,
        payload: Data,
        to document: inout CalorieDocument
    ) throws -> Bool {
        switch kind {
        case .food, .foodEntry, .waterEntry, .weightEntry, .routine, .checkIn, .goalCycle:
            return try applyCollectionUpsert(kind: kind, payload: payload, to: &document)
        case .profile, .cycleContext, .theme, .dailyNote:
            return try applySingletonUpsert(kind: kind, payload: payload, to: &document)
        }
    }

    private func applyCollectionUpsert(
        kind: CalorieMirrorNaming.Kind,
        payload: Data,
        to document: inout CalorieDocument
    ) throws -> Bool {
        switch kind {
        case .food:
            return upsert(try decode(Food.self, from: payload), into: &document.foods)
        case .foodEntry:
            return upsert(try decode(FoodEntry.self, from: payload), into: &document.foodEntries)
        case .waterEntry:
            return upsert(try decode(WaterEntry.self, from: payload), into: &document.waterEntries)
        case .weightEntry:
            return upsert(try decode(WeightEntry.self, from: payload), into: &document.weightEntries)
        case .routine:
            return upsert(try decode(MedicationRoutine.self, from: payload), into: &document.routines)
        case .checkIn:
            return upsert(try decode(RoutineCheckIn.self, from: payload), into: &document.routineCheckIns)
        default:
            var sessions = document.goalCycleSessions ?? []
            let changed = upsert(try decode(GoalCycleSession.self, from: payload), into: &sessions)
            if changed { document.goalCycleSessions = sessions }
            return changed
        }
    }

    private func applySingletonUpsert(
        kind: CalorieMirrorNaming.Kind,
        payload: Data,
        to document: inout CalorieDocument
    ) throws -> Bool {
        switch kind {
        case .profile:
            let profile = try decode(Profile.self, from: payload)
            guard document.profile != profile else { return false }
            document.profile = profile
        case .cycleContext:
            let cycle = try decode(CycleContext.self, from: payload)
            guard document.cycle != cycle else { return false }
            document.cycle = cycle
        case .theme:
            let theme = try decode(MirrorThemePayload.self, from: payload).theme
            guard document.theme != theme else { return false }
            document.theme = theme
        default:
            let note = try decode(MirrorDailyNotePayload.self, from: payload)
            guard document.dailyNotes[note.date] != note.text else { return false }
            document.dailyNotes[note.date] = note.text
        }
        return true
    }

    private func upsert<Value: Identifiable & Equatable>(
        _ value: Value,
        into collection: inout [Value]
    ) -> Bool {
        if let index = collection.firstIndex(where: { $0.id == value.id }) {
            guard collection[index] != value else { return false }
            collection[index] = value
            return true
        }
        collection.append(value)
        return true
    }

    private func applyTombstone(
        kind: CalorieMirrorNaming.Kind,
        name: String,
        to document: inout CalorieDocument
    ) -> Bool {
        if case .dailyNote = kind {
            let key = CalorieMirrorNaming.noteKey(of: name)
            guard let key, document.dailyNotes.removeValue(forKey: key) != nil else { return false }
            return true
        }
        guard let id = CalorieMirrorNaming.entityID(of: name) else { return false }
        return applyCollectionTombstone(kind: kind, id: id, to: &document)
    }

    private func applyCollectionTombstone(
        kind: CalorieMirrorNaming.Kind,
        id: UUID,
        to document: inout CalorieDocument
    ) -> Bool {
        switch kind {
        case .food:
            return remove(id, from: &document.foods)
        case .foodEntry:
            return remove(id, from: &document.foodEntries)
        case .waterEntry:
            return remove(id, from: &document.waterEntries)
        case .weightEntry:
            return remove(id, from: &document.weightEntries)
        case .routine:
            return remove(id, from: &document.routines)
        case .checkIn:
            return remove(id, from: &document.routineCheckIns)
        case .goalCycle:
            var sessions = document.goalCycleSessions ?? []
            let changed = remove(id, from: &sessions)
            if changed { document.goalCycleSessions = sessions }
            return changed
        case .dailyNote:
            return false
        case .profile, .cycleContext, .theme:
            // Singletons are never deleted — a tombstone for one is ignored so
            // a stale remote delete cannot blank the journal's settings.
            return false
        }
    }

    private func remove<Value: Identifiable>(
        _ id: UUID,
        from collection: inout [Value]
    ) -> Bool where Value.ID == UUID {
        guard let index = collection.firstIndex(where: { $0.id == id }) else { return false }
        collection.remove(at: index)
        return true
    }

    private func acquireLocalWrite() async {
        if isSaving {
            await withCheckedContinuation { localWriteWaiters.append($0) }
        } else {
            isSaving = true
        }
    }

    private func releaseLocalWrite() {
        if localWriteWaiters.isEmpty {
            isSaving = false
        } else {
            localWriteWaiters.removeFirst().resume()
        }
    }

    @discardableResult
    private func commitLocalChange(
        allowUnread: Bool = false,
        _ operation: (inout CalorieDocument) async throws -> Void
    ) async throws -> CalorieDocument {
        guard hasLoadedDocument || allowUnread else { throw CocoaError(.fileReadCorruptFile) }
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        let previous = document
        var next = previous
        try await operation(&next)
        try await store.save(next)
        document = next
        return previous
    }

    @discardableResult
    private func mutate(
        allowUnread: Bool = false,
        _ operation: (inout CalorieDocument) throws -> Void
    ) async -> Bool {
        guard beginLocalCommandExclusion() else { return false }
        defer { endLocalCommandExclusion() }
        guard hasLoadedDocument || allowUnread else {
            message = "Your journal could not be opened. Retry opening it or restore a backup before making changes."
            return false
        }
        activeLocalMutations += 1
        await acquireLocalWrite()
        var shouldRequestSync = false
        var succeeded = false
        do {
            var next = document
            try operation(&next)
            if canScheduleSync { next.syncState = .pending }
            try await store.save(next)
            document = next
            hasLoadedDocument = true
            succeeded = true
            saveError = nil
            shouldRequestSync = canScheduleSync
        } catch {
            saveError = error.localizedDescription
            message = error.localizedDescription
        }
        finishLocalMutation(requestSync: shouldRequestSync)
        return succeeded
    }

    private func finishLocalMutation(requestSync: Bool) {
        if requestSync { syncRequestedAfterMutation = true }
        activeLocalMutations -= 1
        releaseLocalWrite()
        if activeLocalMutations == 0, syncRequestedAfterMutation {
            syncRequestedAfterMutation = false
            Task { await syncNow() }
        }
    }
}

enum CalorieMirrorError: Error {
    case invalidEntity(String)
    case documentNotLoaded
}

enum CalorieMirrorNaming {
    enum Kind {
        case food, foodEntry, waterEntry, weightEntry, routine, checkIn
        case goalCycle, profile, cycleContext, theme, dailyNote
    }

    static let profileID = "00000000-0000-0000-0000-0000000000a1"
    static let cycleContextID = "00000000-0000-0000-0000-0000000000a2"
    static let themeID = "00000000-0000-0000-0000-0000000000a3"

    static func kind(of recordName: String) -> Kind? {
        switch true {
        case recordName.hasPrefix("food-"): .food
        case recordName.hasPrefix("entry-"): .foodEntry
        case recordName.hasPrefix("water-"): .waterEntry
        case recordName.hasPrefix("weight-"): .weightEntry
        case recordName.hasPrefix("routine-"): .routine
        case recordName.hasPrefix("checkin-"): .checkIn
        case recordName.hasPrefix("goalcycle-"): .goalCycle
        case recordName.hasPrefix("profile-"): .profile
        case recordName.hasPrefix("cyclecontext-"): .cycleContext
        case recordName.hasPrefix("theme-"): .theme
        case recordName.hasPrefix("note-"): .dailyNote
        default: nil
        }
    }

    static func entityID(of recordName: String) -> UUID? {
        guard let index = recordName.firstIndex(of: "-") else { return nil }
        return UUID(uuidString: String(recordName[recordName.index(after: index)...]))
    }

    static func noteKey(of recordName: String) -> String? {
        guard recordName.hasPrefix("note-") else { return nil }
        return String(recordName.dropFirst(5))
    }
}

struct MirrorThemePayload: Codable {
    var theme: AppTheme
}

struct MirrorDailyNotePayload: Codable {
    var date: String
    var text: String
}
