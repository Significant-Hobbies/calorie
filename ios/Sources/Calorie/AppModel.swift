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
    private var hostedSyncShowsProgress = false
    private var hostedRefreshAfterInvalidation = false
    var showsSyncProgress: Bool { isSyncing && (hostedState == nil || hostedSyncShowsProgress) }
    private(set) var forceCalorieOnboarding = false
    private(set) var mcpRenewalNotice: String?
    private(set) var mcpRenewalForegroundActive = false
    private var mcpRenewalForegroundGeneration = UUID()
    private(set) var mcpCommandInProgress = false
    private var mcpImportPending = false
    private(set) var isSubmittingQuickLog = false
    private var localCommandExclusions = 0
    private(set) var mcpExecutionNotice: String?
    private(set) var hostedState: HostedJournalState?
    private(set) var screenRequest: ScreenRequest?
    private(set) var answeringScreen = false
    private var answeredScreenID: String?

    func dismissScreen(_ request: ScreenRequest) {
        guard screenRequest == request else { return }
        answeredScreenID = request.requestId
        screenRequest = nil
    }

    func answerScreen(_ request: ScreenRequest, jpeg: Data?) async throws {
        guard !answeringScreen, screenRequest == request, request.valid, shouldSyncHosted, let state = hostedState,
              state.phase == .active, state.mcpAllowed == true else { throw HostedJournalError.invalidResponse }
        // A local decline is final, even if the best-effort acknowledgement
        // is interrupted by a scene change or connectivity loss.
        if jpeg == nil { dismissScreen(request) }
        answeringScreen = true
        defer { answeringScreen = false }
        let generation = storeGeneration
        let foreground = mcpRenewalForegroundGeneration
        try await checkHostedOwner(state, generation: generation)
        _ = try await requireHostedSigner(state)
        guard generation == storeGeneration, foreground == mcpRenewalForegroundGeneration, shouldSyncHosted,
              (jpeg == nil || screenRequest == request), request.valid, hostedState?.epoch == state.epoch,
              hostedState?.consentRevision == state.consentRevision, hostedMcpAllowed == true,
              !Task.isCancelled else { throw HostedJournalError.invalidResponse }
        let payload = try request.answer(jpeg)
        _ = try await hostedClient.request(.semantic, payload: payload, confirmed: true)
        dismissScreen(request)
    }

    private(set) var hostedBusy = false
    private(set) var hostedNotice: String?
    private(set) var hostedConflictResolutionDeferred = false
    @ObservationIgnored private var hostedTransport: (any CalorieHostedTransport)?
    private var hostedClient: any CalorieHostedTransport {
        if let hostedTransport { return hostedTransport }
        let client = HostedJournalClient(product: .calorie)
        hostedTransport = client
        return client
    }
    private var hostedFence: (any CalorieHostedSource)?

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
        if hostedState != nil { return hostedState?.phase == .active && cloudAccessEnabled }
        return mirror != nil && cloudAccessEnabled && !pausedForCloudOwner
    }
    private(set) var legacyImport: CloudJournalSnapshot?

    init(
        store: CalorieStore = CalorieStore(),
        useCloudKit: Bool = false,
        mirror: MirrorRuntime? = nil,
        cloudOwner: CalorieCloudOwner? = nil,
        interactionMetrics: LocalInteractionMetricsStore? = nil,
        hostedClient: (any CalorieHostedTransport)? = nil,
        hostedFence: (any CalorieHostedSource)? = nil,
        additionalMeasurementArguments: [String] = []
    ) {
        self.store = store
        self.mirror = mirror
        self.cloudOwner = cloudOwner
        self.useCloudKit = useCloudKit
        self.hostedTransport = hostedClient
        self.hostedFence = hostedFence
        cloudAccessEnabled = !useCloudKit && cloudOwner == nil
        self.interactionMetrics = interactionMetrics ?? LocalInteractionMetricsStore(
            fileURL: store.fileURL.deletingLastPathComponent().appending(path: "interaction-metrics-v1.json")
        )
        let arguments = Self.demoArguments
        interactionMetricsEnabled = !(arguments + additionalMeasurementArguments).contains(where: {
            $0.hasSuffix("-demo") || $0 == "--persistent-ui-fixture" || $0 == "--cleanup-persistent-ui-fixture"
        })
        if arguments.contains("--workout-demo") || arguments.contains("--live-demo") { selectedTab = 4 }
        if arguments.contains("--progress-demo") { selectedTab = 1 }
        if arguments.contains("--foods-demo") { selectedTab = 2 }
        if arguments.contains("--you-demo") { selectedTab = 3 }
    }

    func deviceUsageSummary() -> DeviceUsageSummary? {
        guard interactionMetricsEnabled, hasLoadedDocument, !isLoading, !isReplacingStore,
              !needsCloudConfirmation, !pausedForCloudOwner else { return nil }
        return interactionMetrics.summary()
    }

    private static var demoArguments: [String] {
        #if DEBUG
        ProcessInfo.processInfo.arguments
        #else
        []
        #endif
    }

    var cloudStatusText: String {
        if showsSyncProgress { return "Syncing" }
        if let hostedState {
            switch hostedState.phase {
            case .active: return document.syncState == .conflict ? "Conflict needs attention" : CalorieSyncStatusCopy.text(for: document.syncState)
            case .preparing, .staging: return "Hosted setup pending"
            case .recovering: return "Recover hosted journal"
            case .retired: return "Device disconnected"
            case .erasing: return "Verifying erasure"
            case .localAfterErasure: return "On this device"
            }
        }
        if needsCloudConfirmation { return "On this device" }
        return CalorieSyncStatusCopy.text(for: document.syncState)
    }

    var cloudStatusSymbol: String {
        if let hostedState, hostedState.phase != .active { return hostedState.phase == .localAfterErasure ? "iphone.gen3" : "pause.circle" }
        return CalorieSyncStatusCopy.symbol(for: needsCloudConfirmation ? .localOnly : document.syncState)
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
                if arguments.contains("--hosted-journal-demo") {
                    document = .sample
                    document.syncState = .synced
                    var demo = HostedJournalState(phase: .active, ownerFingerprint: String(repeating: "0", count: 64))
                    demo.epoch = "00000000-0000-4000-8000-000000000001"
                    demo.mcpAllowed = true
                    demo.consentRevision = 2
                    hostedState = demo
                    #if DEBUG
                    screenRequest = ScreenRequest.demo(arguments)
                    #endif
                } else if arguments.contains("--fresh-demo") {
                    document = .sample
                    #if DEBUG
                    if arguments.contains("--medicine-demo") {
                        let routine = MedicationRoutine(name: "Creatine", period: .either)
                        document.routines.insert(routine, at: 0)
                        document.toggleRoutine(routine.id)
                    }
                    if arguments.contains("--live-demo") {
                        var session = Workout.starters[0].copy(now: Date.now.addingTimeInterval(-1122))
                        session.exercises[0].sets = (0..<3).map { _ in TrainingSet(kg: 60) }
                        session.exercises[0].demoID = "Barbell_Bench_Press_-_Medium_Grip"
                        session.exercises[0].sets[0].completed = .now
                        session.restUntil = Date.now.addingTimeInterval(90)
                        document.workouts = [session]
                    }
                    #endif
                } else {
                    let envelope = try await store.loadEnvelope()
                    document = envelope.document
                    hostedState = envelope.hosted
                }
            }
            hasLoadedDocument = true
            if arguments.contains("--quick-log-demo") { isQuickLogPresented = true }
            // Hosted replicas have one foreground polling task. Opening an
            // existing hosted journal must not start a second sync pass.
            if restoringCloud, hostedState == nil, mirror != nil {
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
        let hasLocalActivity = !document.training.isEmpty || !document.foodEntries.isEmpty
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

    @discardableResult
    func saveWorkout(_ next: Workout?, replacing previous: Workout? = nil) async -> Bool {
        await mutate { try $0.updateWorkout(from: previous, to: next) }
    }

    func addWater(_ millilitres: Int) async {
        let date = selectedDate
        await mutate { $0.addWater(millilitres, at: date) }
    }

    func setRoutine(_ routine: MedicationRoutine, on date: Date, completed: Bool) async {
        await mutate { journal in
            guard journal.routines.contains(where: { $0.id == routine.id && !$0.isArchived }),
                  journal.isRoutineComplete(routine.id, on: date) != completed else { return }
            journal.toggleRoutine(routine.id, on: date)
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
        guard hostedState == nil || hostedState?.phase == .localAfterErasure, let importPreview else { return }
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
        guard hostedState == nil || hostedState?.phase == .localAfterErasure, !hostedBusy else { throw HostedJournalError.confirmationRequired }
        if var state = hostedState, state.phase == .localAfterErasure {
            await acquireLocalWrite()
            defer { releaseLocalWrite() }
            var next = replacement
            next.syncState = .localOnly
            next.lastSyncedAt = nil
            state.records.removeAll()
            state.recoveryDocument = nil
            state.migration = nil
            try await saveHosted(state, document: next)
            hasLoadedDocument = true
            saveError = nil
            return
        }
        if let hostedFence, cloudAccessEnabled {
            try await cloudOwner?.prepare(mayBind: mayBindCloud)
            try await hostedFence.requireSourceWritable()
        }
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
        try await store.replace(with: next)
        document = next
        hasLoadedDocument = true
        saveError = nil
    }

    func syncNow(confirmExistingJournal: Bool = false) async {
        guard !hostedBusy else { return }
        if hostedState != nil {
            if isSyncing { hostedSyncShowsProgress = true; return }
            await synchronizeHosted()
            return
        }
        await synchronize(confirmExistingJournal: confirmExistingJournal, withinMCPCommand: false)
    }

    private func synchronize(confirmExistingJournal: Bool = false, withinMCPCommand: Bool) async {
        guard hostedState == nil, !hostedBusy, let mirror, cloudAccessEnabled, hasLoadedDocument, !isReplacingStore else { return }
        guard (!mcpCommandInProgress || withinMCPCommand), !isSyncing, activeLocalMutations == 0 else {
            syncRequestedAfterMutation = true
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            if !scheduleInvalidatedHostedRefresh(), !mcpCommandInProgress, cloudAccessEnabled, activeLocalMutations == 0, syncRequestedAfterMutation {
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
            if try await discoverHostedAuthority(generation: pass.generation) { return }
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

    private func discoverHostedAuthority(generation: UUID) async throws -> Bool {
        guard let hostedFence, try await hostedFence.markerExists() else { return false }
        let fingerprint = try await hostedFence.verifiedFingerprint()
        guard generation == storeGeneration else { return true }
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard hostedState == nil, generation == storeGeneration else { return true }
        var recovery = HostedJournalState(phase: .recovering, ownerFingerprint: fingerprint)
        recovery.recoveryRebuildPending = true
        recovery.recoveryDocument = document
        try await saveHosted(recovery, document: document)
        needsCloudConfirmation = false
        cloudNotice = "Connect this device to your hosted journal in You."
        invalidateSyncPasses()
        return true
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
                hostedFence = cloud.hostedFence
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
        // Ordinary scene and journal-open refreshes are handled by the hosted
        // foreground task when a durable hosted replica is present.
        guard !isLoading, hostedState == nil else { return }
        await syncNow()
    }

    func cloudAccountDidChange() {
        invalidateSyncPasses()
        if hostedState != nil, isSyncing {
            hostedRefreshAfterInvalidation = true
            hostedSyncShowsProgress = true
        } else {
            Task { await syncNow() }
        }
    }

    /// A CloudKit account notification supersedes a pass even if its network
    /// request is still running. Start one fresh pass when that request settles.
    private func scheduleInvalidatedHostedRefresh() -> Bool {
        guard hostedRefreshAfterInvalidation else { return false }
        hostedRefreshAfterInvalidation = false
        guard shouldSyncHosted else { return false }
        Task { await syncNow() }
        return true
    }

    /// MCP authorization must follow the same explicitly bound native iCloud
    /// owner as the journal. This check never creates a new owner binding.
    func setMCPRenewalForegroundActive(_ active: Bool) {
        guard active != mcpRenewalForegroundActive else { return }
        if !active { screenRequest = nil }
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
        guard hostedState == nil, !hostedBusy, mcpRenewalForegroundActive, useCloudKit, cloudAccessEnabled, hasLoadedDocument,
              !needsCloudConfirmation, !pausedForCloudOwner, let cloudOwner else {
            throw CalorieCloudOwner.AccessError.confirmationRequired
        }
        let generation = storeGeneration
        try await cloudOwner.prepare(mayBind: false, expectedFingerprint: expectedFingerprint)
        try await hostedFence?.requireSourceWritable()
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
        hostedState == nil && !hostedBusy && useCloudKit && cloudAccessEnabled && hasLoadedDocument && mcpRenewalForegroundActive &&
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
        guard !hostedBusy else {
            message = "Finish the hosted journal operation before editing your journal."
            return false
        }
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
    func mirrorRecords(from supplied: CalorieDocument? = nil, includeBookkeeping: Bool = true) async throws -> [MirrorRecord] {
        func make<Entity: Encodable>(name: String, entity: Entity, recordType: String, isDefault: Bool = false) async throws -> MirrorRecord {
            try await makeRecord(name: name, entity: entity, recordType: recordType, isDefault: isDefault, includeBookkeeping: includeBookkeeping)
        }
        let doc = supplied ?? document
        var records: [MirrorRecord] = []
        for food in doc.foods {
            records.append(try await make(name: "food-\(food.id.uuidString.lowercased())", entity: food, recordType: "food"))
        }
        for entry in doc.foodEntries {
            records.append(try await make(name: "entry-\(entry.id.uuidString.lowercased())", entity: entry, recordType: "foodEntry"))
        }
        for water in doc.waterEntries {
            records.append(try await make(name: "water-\(water.id.uuidString.lowercased())", entity: water, recordType: "waterEntry"))
        }
        for weight in doc.weightEntries {
            records.append(try await make(name: "weight-\(weight.id.uuidString.lowercased())", entity: weight, recordType: "weightEntry"))
        }
        for routine in doc.routines {
            records.append(try await make(name: "routine-\(routine.id.uuidString.lowercased())", entity: routine, recordType: "routine"))
        }
        for checkIn in doc.routineCheckIns {
            records.append(try await make(name: "checkin-\(checkIn.id.uuidString.lowercased())", entity: checkIn, recordType: "checkIn"))
        }
        for workout in doc.training {
            records.append(try await make(name: "workout-\(workout.id.uuidString.lowercased())", entity: workout, recordType: "workout"))
        }
        for session in doc.goalCycleSessions ?? [] {
            records.append(try await make(name: "goalcycle-\(session.id.uuidString.lowercased())", entity: session, recordType: "goalCycle"))
        }
        records.append(try await make(
            name: "profile-\(CalorieMirrorNaming.profileID)",
            entity: doc.profile,
            recordType: "profile",
            isDefault: doc.profile == Profile()
        ))
        records.append(try await make(
            name: "cyclecontext-\(CalorieMirrorNaming.cycleContextID)",
            entity: doc.cycle,
            recordType: "cycleContext",
            isDefault: doc.cycle == CycleContext()
        ))
        records.append(try await make(
            name: "theme-\(CalorieMirrorNaming.themeID)",
            entity: MirrorThemePayload(theme: doc.theme),
            recordType: "theme",
            isDefault: doc.theme == .dark
        ))
        for (key, note) in doc.dailyNotes {
            records.append(try await make(
                name: "note-\(key)",
                entity: MirrorDailyNotePayload(date: key, text: note),
                recordType: "dailyNote"
            ))
        }
        let live = Set(records.map(\.name))
        if includeBookkeeping {
            for name in try await mirror?.knownRecordNames() ?? [] where !live.contains(name) {
                records.append(MirrorRecord(name: name, modifiedAt: .now, payload: nil, appendOnly: false))
            }
        }
        return records
    }

    private func makeRecord<Entity: Encodable>(
        name: String,
        entity: Entity,
        recordType: String,
        isDefault: Bool = false,
        includeBookkeeping: Bool = true
    ) async throws -> MirrorRecord {
        let object = try JSONSerialization.jsonObject(with: Self.recordEncoder.encode(entity))
        guard var fields = object as? [String: Any] else {
            throw CalorieMirrorError.invalidEntity(name)
        }
        fields["recordType"] = recordType
        let payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let stamp = includeBookkeeping ? try await mirror?.stamp(for: name) : nil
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
        guard hasLoadedDocument, hostedState == nil else { throw CalorieMirrorError.documentNotLoaded }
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
        case .food, .foodEntry, .waterEntry, .weightEntry, .routine, .checkIn, .workout, .goalCycle:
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
        case .workout: (try? decode(Workout.self, from: payload)).flatMap { $0.isValid ? $0.id : nil }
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
        try await hostedFence?.requireSourceWritable()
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
        case .food, .foodEntry, .waterEntry, .weightEntry, .routine, .checkIn, .workout, .goalCycle:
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
        case .workout:
            var values = document.training
            let changed = upsert(try decode(Workout.self, from: payload), into: &values)
            if changed { document.workouts = values }
            return changed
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
        case .workout:
            var values = document.training
            let changed = remove(id, from: &values)
            if changed { document.workouts = values }
            return changed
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
        try await persistLocalChange(next, previous: previous)
        return previous
    }

    @discardableResult
    private func mutate(
        allowUnread: Bool = false,
        _ operation: (inout CalorieDocument) throws -> Void
    ) async -> Bool {
        guard beginLocalCommandExclusion() else { return false }
        defer { endLocalCommandExclusion() }
        guard !hostedBusy, hostedState == nil || hostedState?.phase == .active || hostedState?.phase == .localAfterErasure else {
            message = "Finish connecting the hosted journal before making changes. Your journal is preserved."
            return false
        }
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
            try await persistLocalChange(next, previous: document)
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

    // MARK: - Hosted journal

    var offersHostedJournal: Bool { useCloudKit || Self.demoArguments.contains("--hosted-journal-demo") }

    var canStartHostedSetup: Bool {
        useCloudKit && cloudAccessEnabled && hasLoadedDocument && !isLoading && !isSyncing && !isSaving &&
            !mcpCommandInProgress && !mcpImportPending && !hostedBusy && !needsCloudConfirmation && activeLocalMutations == 0 && localCommandExclusions == 0 && document.syncState == .synced
    }

    var shouldSyncHosted: Bool {
        cloudAccessEnabled && hasLoadedDocument && mcpRenewalForegroundActive && !hostedBusy &&
            (hostedState?.phase == .active || (hostedState?.phase == .recovering && hostedState?.epoch != nil))
    }

    var hostedMcpAllowed: Bool? { hostedState?.mcpAllowed }
    var hostedPendingCount: Int { hostedState?.outbox.count ?? 0 }
    var hostedHasConflict: Bool { hostedState?.outbox.first?.conflict == true }

    private func saveHosted(_ state: HostedJournalState?, document next: CalorieDocument) async throws {
        try await store.saveEnvelope(CalorieJournalEnvelope(document: next, hosted: state))
        hostedState = state
        document = next
    }

    private func persistLocalChange(_ candidate: CalorieDocument, previous: CalorieDocument) async throws {
        guard var state = hostedState else {
            try await store.save(candidate)
            document = candidate
            return
        }
        if state.phase == .localAfterErasure {
            var next = candidate
            next.syncState = .localOnly
            try await saveHosted(state, document: next)
            return
        }
        guard state.phase == .active, !hostedBusy else { throw HostedJournalError.confirmationRequired }
        let changes = try await hostedChanges(previous: previous, candidate: candidate, state: state)
        if !changes.isEmpty { try state.enqueue(changes) }
        var next = candidate
        next.syncState = hostedHasConflict ? .conflict : state.outbox.isEmpty ? candidate.syncState : .pending
        try await saveHosted(state, document: next)
    }

    private func hostedChanges(previous: CalorieDocument, candidate: CalorieDocument, state: HostedJournalState) async throws -> [HostedJournalMutation] {
        // A set edit should not re-encode years of meals on the main actor.
        var comparison = previous
        comparison.workouts = candidate.workouts
        comparison.syncState = candidate.syncState
        let before: [String: HostedSnapshotRecord]
        let after: [String: HostedSnapshotRecord]
        if comparison == candidate, previous.workouts != candidate.workouts {
            let prior = Dictionary(grouping: previous.training, by: \.id)
            let updated = Dictionary(grouping: candidate.training, by: \.id)
            let changed = Set(prior.keys).union(updated.keys).filter { prior[$0] != updated[$0] }
            before = try await workoutRecords(changed.compactMap { prior[$0]?.first })
            after = try await workoutRecords(changed.compactMap { updated[$0]?.first })
        } else {
            before = try await canonicalHostedRecords(previous)
            after = try await canonicalHostedRecords(candidate)
        }
        var changes: [HostedJournalMutation] = []
        for key in Set(before.keys).union(after.keys).sorted() {
            guard before[key]?.payload != after[key]?.payload, let identity = after[key] ?? before[key] else { continue }
            let prior = state.outbox.reversed().compactMap { batch in batch.mutations.first { $0.key == key } }.first
            let raw = prior == nil ? state.records[key]?.record.payload : prior?.payload
            let payload = try CalorieHostedWire.mergeNativeFields(raw: raw, before: before[key]?.payload, after: after[key]?.payload)
            changes.append(HostedJournalMutation(kind: identity.kind, id: identity.id, payload: payload, expectedVersion: nil))
        }
        return changes
    }

    private func workoutRecords(_ workouts: [Workout]) async throws -> [String: HostedSnapshotRecord] {
        var result: [String: HostedSnapshotRecord] = [:]
        for workout in workouts {
            let record = try await makeRecord(name: "workout-\(workout.id.uuidString.lowercased())",
                                              entity: workout, recordType: "workout", includeBookkeeping: false)
            let snapshot = try CalorieHostedWire.snapshot(record)
            result[snapshot.key] = snapshot
        }
        return result
    }

    private func canonicalHostedRecords(_ source: CalorieDocument) async throws -> [String: HostedSnapshotRecord] {
        let records = try await mirrorRecords(from: source, includeBookkeeping: false).map(CalorieHostedWire.snapshot)
        var result: [String: HostedSnapshotRecord] = [:]
        for record in records {
            guard result.updateValue(record, forKey: record.key) == nil else { throw CalorieHostedCloudFence.Failure.invalidSource }
        }
        return result
    }

    private func validateHostedRecord(_ record: HostedJournalRecord) throws -> MirrorRecord {
        let mirror = try CalorieHostedWire.mirror(record)
        guard let kind = CalorieMirrorNaming.kind(of: mirror.name) else { throw HostedJournalError.invalidResponse }
        try validateMirrorRecordIdentity(mirror, kind: kind)
        switch kind {
        case .profile:
            guard let payload = mirror.payload else { throw HostedJournalError.invalidResponse }
            _ = try decode(Profile.self, from: payload)
        case .cycleContext:
            guard let payload = mirror.payload else { throw HostedJournalError.invalidResponse }
            _ = try decode(CycleContext.self, from: payload)
        case .theme:
            guard let payload = mirror.payload else { throw HostedJournalError.invalidResponse }
            _ = try decode(MirrorThemePayload.self, from: payload)
        default: break
        }
        return mirror
    }

    private func applyHostedRecord(_ record: HostedJournalRecord, to next: inout CalorieDocument) throws {
        if HostedHealth.handles(record.kind) { try HostedHealth.validate(record); return }
        let mirror = try validateHostedRecord(record)
        guard let kind = CalorieMirrorNaming.kind(of: mirror.name) else { throw HostedJournalError.invalidResponse }
        if let payload = mirror.payload {
            _ = try applyUpsert(kind: kind, payload: payload, to: &next)
        } else {
            _ = applyTombstone(kind: kind, name: mirror.name, to: &next)
        }
    }

    private func checkHostedOwner(_ state: HostedJournalState, generation: UUID) async throws {
        try Task.checkCancellation()
        let foregroundGeneration = mcpRenewalForegroundGeneration
        guard cloudAccessEnabled, mcpRenewalForegroundActive, generation == storeGeneration, let hostedFence,
              try await hostedFence.verifiedFingerprint() == state.ownerFingerprint,
              generation == storeGeneration, foregroundGeneration == mcpRenewalForegroundGeneration,
              hostedState?.ownerFingerprint == state.ownerFingerprint else {
            throw HostedJournalError.accountMismatch
        }
        try Task.checkCancellation()
    }

    private var canConnectHosted: Bool {
        guard !hostedBusy, !isSyncing, !isSaving, !mcpCommandInProgress,
              activeLocalMutations == 0, localCommandExclusions == 0 else { return false }
        guard let state = hostedState else { return canStartHostedSetup }
        return [.preparing, .staging, .recovering, .retired].contains(state.phase)
    }

    /// Keep source edits excluded in memory during preflight. Persist the
    /// source-write fence only after the SDK verifies the ticket and Apple pin,
    /// before it can finish the remote enrollment.
    func connectHosted(ticket: String, confirmed: Bool) async {
        guard confirmed, canConnectHosted, let hostedFence else { return }
        hostedBusy = true
        hostedNotice = nil
        invalidateSyncPasses()
        let generation = storeGeneration
        defer { hostedBusy = false }
        do {
            let fingerprint = try await hostedFence.verifiedFingerprint()
            try validateHostedConnection(fingerprint: fingerprint, generation: generation)
            let beforeFinish: @Sendable (String) async throws -> Void = { [self] deviceID in
                _ = try await fenceHostedConnection(deviceID: deviceID, fingerprint: fingerprint,
                                                    generation: generation, recovering: false, replacingSigner: true)
            }
            let authority = try await enrollOrResumeHosted(ticket: ticket, beforeFinish: beforeFinish)
            guard authority.isValid, authority.nativeAllowed, authority.state == .active || authority.state == .staging else { throw HostedJournalError.invalidResponse }
            guard let deviceID = try await hostedClient.localDeviceID() else { throw HostedJournalError.enrollmentRequired }
            let state = try await fenceHostedConnection(deviceID: deviceID, fingerprint: fingerprint,
                                                        generation: generation, recovering: true, replacingSigner: false)
            try await acceptHostedAuthority(authority, current: state, generation: generation)
        } catch {
            hostedNotice = error.localizedDescription
        }
    }

    private func validateHostedConnection(fingerprint: String, generation: UUID) throws {
        guard hostedBusy, cloudAccessEnabled, mcpRenewalForegroundActive, generation == storeGeneration,
              hostedState?.ownerFingerprint == nil || hostedState?.ownerFingerprint == fingerprint else {
            throw HostedJournalError.accountMismatch
        }
    }

    private func fenceHostedConnection(deviceID: String, fingerprint: String, generation: UUID,
                                       recovering: Bool, replacingSigner: Bool) async throws -> HostedJournalState {
        guard let hostedFence, try await hostedFence.verifiedFingerprint() == fingerprint else { throw HostedJournalError.accountMismatch }
        try validateHostedConnection(fingerprint: fingerprint, generation: generation)
        var state: HostedJournalState
        if let existing = hostedState {
            guard replacingSigner || existing.deviceID == nil || existing.deviceID == deviceID else { throw HostedJournalError.accountMismatch }
            state = existing
        } else {
            let markerExists = try await hostedFence.markerExists(expected: fingerprint)
            try validateHostedConnection(fingerprint: fingerprint, generation: generation)
            state = HostedJournalState(phase: recovering || markerExists ? .recovering : .preparing, ownerFingerprint: fingerprint)
            if state.phase == .recovering {
                state.recoveryRebuildPending = true
                state.recoveryDocument = document
            }
        }
        state.deviceID = deviceID
        // A failed marker creation leaves the durable lock and exact pending
        // signer intact. A retry can finish it, but never reopen old writers.
        if state != hostedState { try await saveHosted(state, document: document) }
        try await checkHostedOwner(state, generation: generation)
        try await hostedFence.create(expected: fingerprint)
        try await checkHostedOwner(state, generation: generation)
        return state
    }

    private func enrollOrResumeHosted(ticket: String, beforeFinish: @escaping @Sendable (String) async throws -> Void) async throws -> HostedJournalAuthority {
        switch try await hostedClient.localIdentityStatus() {
        case .notEnrolled:
            return try await hostedClient.enroll(ticket: ticket, confirmed: true, beforeFinish: beforeFinish)
        case .enrolled:
            return try await hostedClient.authority()
        case .pendingEnrollment:
            return try await resumePendingHosted(ticket: ticket, beforeFinish: beforeFinish)
        case .disabled:
            try await hostedClient.forgetRetiredEnrollment(confirmed: true)
            return try await hostedClient.enroll(ticket: ticket, confirmed: true, beforeFinish: beforeFinish)
        }
    }

    private func resumePendingHosted(ticket: String, beforeFinish: @escaping @Sendable (String) async throws -> Void) async throws -> HostedJournalAuthority {
        // Resolve a possibly committed, lost finish acknowledgement first.
        // A busy pending proof can retry only its original ticket: the SDK
        // checks the persisted ticket digest and reruns the idempotent fence.
        do { return try await hostedClient.authority() }
        catch HostedJournalError.server(code: "busy", status: _), HostedJournalError.enrollmentPending {
            return try await hostedClient.enroll(ticket: ticket, confirmed: true, beforeFinish: beforeFinish)
        } catch HostedJournalError.server(code: "invalid_device", status: _) {
            try await hostedClient.forgetRetiredEnrollment(confirmed: true)
            return try await hostedClient.enroll(ticket: ticket, confirmed: true, beforeFinish: beforeFinish)
        }
    }

    @discardableResult
    private func requireHostedSigner(_ state: HostedJournalState) async throws -> String {
        guard let signer = try await hostedClient.localDeviceID() else { throw HostedJournalError.enrollmentRequired }
        guard state.deviceID == nil || state.deviceID == signer else { throw CalorieHostedReplicaError.signerChanged }
        return signer
    }

    func resetHostedKeyForRecovery(confirmed: Bool) async {
        guard confirmed, canConnectHosted, var state = hostedState else { return }
        hostedBusy = true
        defer { hostedBusy = false }
        invalidateSyncPasses()
        let generation = storeGeneration
        do {
            try await checkHostedOwner(state, generation: generation)
            try await hostedClient.resetLocalKeyForRecovery(confirmed: true)
            try await checkHostedOwner(state, generation: generation)
            state.deviceID = nil
            try await saveHosted(state, document: document)
            hostedNotice = "This device key was reset. Request a new hosted setup or recovery code from ChatGPT. Your journal and source lock are preserved."
        } catch { hostedNotice = error.localizedDescription }
    }

    private func acceptHostedAuthority(_ authority: HostedJournalAuthority, current: HostedJournalState, generation: UUID) async throws {
        var state = current
        try await checkHostedOwner(state, generation: generation)
        try await requireHostedSigner(state)
        guard authority.isValid, authority.nativeAllowed,
              state.epoch == nil || state.epoch == authority.epoch else { throw HostedJournalError.accountMismatch }
        state.epoch = authority.epoch
        switch authority.state {
        case .active:
            try await resumeActiveHosted(state, authority: authority)
        case .staging:
            guard state.phase != .active && state.phase != .retired else { throw HostedJournalError.invalidResponse }
            let recoveringWithoutSnapshot = state.requiresRecoveryRebuild && state.migration == nil
            if recoveringWithoutSnapshot { state.recoveryRebuildPending = true }
            state.phase = .staging
            try await saveHosted(state, document: document)
            if recoveringWithoutSnapshot {
                hostedNotice = "The original staged snapshot is on another device. Cancel this setup and finish iCloud sync before starting again."
            } else {
                try await transferHostedSnapshot(generation: generation)
            }
        case .frozen, .cancelled:
            throw HostedJournalError.invalidResponse
        }
    }

    private func resumeActiveHosted(_ current: HostedJournalState, authority: HostedJournalAuthority) async throws {
        var state = current
        state.mcpAllowed = authority.mcpAllowed
        state.consentRevision = authority.consentRevision
        if let migration = state.migration {
            guard migration.nextIndex == migration.snapshot.count, migration.stagedSequence <= authority.sequence else { throw HostedJournalError.invalidResponse }
            state.cursor = migration.stagedSequence
            state.migration = nil
            state.phase = .active
            state.recoveryRebuildPending = false
        } else if state.requiresRecoveryRebuild || (state.phase != .active && state.phase != .retired) {
            guard state.outbox.isEmpty else { throw HostedJournalError.invalidResponse }
            state.phase = .recovering
            state.recoveryRebuildPending = true
            state.recoveryDocument = state.recoveryDocument ?? document
        } else {
            state.phase = .active
            state.recoveryRebuildPending = false
        }
        var next = document
        next.syncState = .pending
        try await saveHosted(state, document: next)
        cloudNotice = nil
        needsCloudConfirmation = false
        pausedForCloudOwner = false
    }

    private func prepareHostedSnapshot(_ state: HostedJournalState, generation: UUID) async throws {
        guard !state.requiresRecoveryRebuild else { throw HostedJournalError.confirmationRequired }
        guard let hostedFence else { throw HostedJournalError.serviceUnavailable }
        let frozen = try await hostedFence.snapshot(expected: state.ownerFingerprint)
        try await checkHostedOwner(state, generation: generation)
        let local = try await mirrorRecords()
        var records: [String: MirrorRecord] = [:]
        for record in local { records[record.name] = record }
        for record in frozen.records { records[record.name] = record }
        var merged = document
        var snapshot: [HostedSnapshotRecord] = []
        for record in records.values {
            guard let kind = CalorieMirrorNaming.kind(of: record.name) else { throw CalorieHostedCloudFence.Failure.invalidSource }
            try validateMirrorRecordIdentity(record, kind: kind)
            let wire = try CalorieHostedWire.snapshot(record)
            if let payload = record.payload {
                guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any], object["recordType"] as? String == wire.kind else { throw CalorieHostedCloudFence.Failure.invalidSource }
                _ = try applyUpsert(kind: kind, payload: payload, to: &merged)
            } else {
                _ = applyTombstone(kind: kind, name: record.name, to: &merged)
            }
            snapshot.append(wire)
        }
        guard snapshot.count <= 20_000, snapshot.allSatisfy({ ($0.payload?.utf8.count ?? 0) <= 100_000 }) else { throw CalorieHostedCloudFence.Failure.invalidSource }
        var next = state
        next.recoveryDocument = next.recoveryDocument ?? document
        next.migration = HostedJournalMigration(sourceToken: frozen.token, snapshot: snapshot)
        try await saveHosted(next, document: merged)
    }

    private func transferHostedSnapshot(generation: UUID) async throws {
        guard let initial = hostedState, initial.phase == .staging, let epoch = initial.epoch else { throw HostedJournalError.invalidResponse }
        if initial.migration == nil { try await prepareHostedSnapshot(initial, generation: generation) }
        while var state = hostedState, var migration = state.migration, migration.nextIndex < migration.snapshot.count {
            try await checkHostedOwner(state, generation: generation)
            let request: CalorieHostedWire.Stage
            if let reserved = migration.reservedStage {
                request = try CalorieHostedWire.decode(CalorieHostedWire.Stage.self, from: reserved)
            } else {
                var records: [HostedSnapshotRecord] = []
                var bytes = 0
                for record in migration.snapshot.dropFirst(migration.nextIndex).prefix(20) {
                    let size = record.payload?.utf8.count ?? 0
                    if bytes + size > 500_000 { break }
                    bytes += size
                    records.append(record)
                }
                request = CalorieHostedWire.Stage(epoch: epoch, requestId: UUID().uuidString.lowercased(), records: records)
                migration.reservedStage = try CalorieHostedWire.encode(request)
                state.migration = migration
                try await saveHosted(state, document: document)
            }
            guard request.epoch == epoch, !request.records.isEmpty, let payload = migration.reservedStage else { throw HostedJournalError.invalidPayload }
            let response = try await hostedClient.request(.stage, payload: payload, confirmed: false)
            let receipt = try CalorieHostedWire.decode(CalorieHostedWire.Receipt.self, from: response)
            try await checkHostedOwner(state, generation: generation)
            guard receipt.sequence == migration.stagedSequence + Int64(request.records.count), receipt.records.count == request.records.count else { throw HostedJournalError.invalidResponse }
            for (index, item) in receipt.records.enumerated() {
                let source = request.records[index]
                guard item.key == source.key, item.payload == source.payload, item.modifiedAt == source.sourceModifiedAt, item.validVersion,
                      state.records[item.key] == nil else { throw HostedJournalError.invalidResponse }
                state.records[item.key] = HostedVersionedRecord(record: item, sequence: migration.stagedSequence + Int64(index) + 1)
            }
            migration.nextIndex += request.records.count
            migration.stagedSequence = receipt.sequence
            migration.reservedStage = nil
            state.migration = migration
            try await saveHosted(state, document: document)
        }
        guard let current = hostedState, let migration = current.migration, let hostedFence else { throw HostedJournalError.invalidResponse }
        try await hostedFence.verifyUnchanged(token: migration.sourceToken, expected: current.ownerFingerprint)
        try await checkHostedOwner(current, generation: generation)
        let payload = try CalorieHostedWire.encode(CalorieHostedWire.Activate(epoch: epoch, count: migration.snapshot.count, digest: migration.digest))
        let response = try await hostedClient.request(.activate, payload: payload, confirmed: true)
        let activated = try CalorieHostedWire.decode(HostedJournalAuthority.self, from: response)
        try await checkHostedOwner(current, generation: generation)
        guard activated.isValid, activated.epoch == epoch, activated.state == .active, activated.nativeAllowed else { throw HostedJournalError.invalidResponse }
        try await resumeActiveHosted(current, authority: activated)
    }

    func cancelHostedSetup(confirmed: Bool) async {
        guard confirmed, !hostedBusy, !isSyncing, !isSaving, let state = hostedState,
              state.phase == .staging || state.phase == .preparing, let hostedFence else { return }
        hostedBusy = true
        defer { hostedBusy = false }
        let generation = storeGeneration
        do {
            try await checkHostedOwner(state, generation: generation)
            try await requireHostedSigner(state)
            let existing = try await hostedClient.authority()
            guard existing.isValid, existing.state == .staging || existing.state == .cancelled,
                  state.epoch == nil || state.epoch == existing.epoch else { throw HostedJournalError.invalidResponse }
            // A lost finish acknowledgement can leave preparing without a
            // local epoch. The signed status is the authoritative epoch.
            let epoch = existing.epoch
            let authority: HostedJournalAuthority
            if existing.state == .cancelled { authority = existing }
            else {
                try await checkHostedOwner(state, generation: generation)
                let response = try await hostedClient.request(.abort, payload: CalorieHostedWire.encode(CalorieHostedWire.Epoch(epoch: epoch)), confirmed: true)
                authority = try CalorieHostedWire.decode(HostedJournalAuthority.self, from: response)
            }
            guard authority.isValid, authority.epoch == epoch, authority.state == .cancelled else { throw HostedJournalError.invalidResponse }
            try await checkHostedOwner(state, generation: generation)
            try await hostedFence.removeAfterCancellation(expected: state.ownerFingerprint)
            try await checkHostedOwner(state, generation: generation)
            var next = document
            next.syncState = .pending
            try await saveHosted(nil, document: next)
            try await hostedClient.forgetRetiredEnrollment(confirmed: true)
            hostedNotice = nil
        } catch { hostedNotice = error.localizedDescription }
        Task { await syncNow() }
    }

    func disconnectHostedDevice(confirmed: Bool) async {
        guard confirmed, !hostedBusy, !isSyncing, !isSaving, var state = hostedState, let epoch = state.epoch,
              state.phase == .active || state.phase == .retired else { return }
        hostedBusy = true
        defer { hostedBusy = false }
        let generation = storeGeneration
        do {
            try await checkHostedOwner(state, generation: generation)
            try await requireHostedSigner(state)
            // Lock this native copy before sending revocation; stale iCloud is never resumed.
            state.phase = .retired
            try await saveHosted(state, document: document)
            let response = try await hostedClient.request(.revoke, payload: CalorieHostedWire.encode(CalorieHostedWire.Epoch(epoch: epoch)), confirmed: true)
            let authority = try CalorieHostedWire.decode(HostedJournalAuthority.self, from: response)
            guard authority.isValid, authority.epoch == epoch, !authority.nativeAllowed else { throw HostedJournalError.invalidResponse }
            try await checkHostedOwner(state, generation: generation)
            try await hostedClient.forgetRetiredEnrollment(confirmed: true)
            hostedNotice = "This device is disconnected. Your hosted journal remains available for authorized ChatGPT access."
        } catch { hostedNotice = error.localizedDescription }
    }


    func prepareHostedErasureExport() async -> (data: Data, proof: HostedJournalExportProof)? {
        guard hostedState?.phase == .active, !hostedBusy, !isSyncing, !isSaving, hostedPendingCount == 0 else { return nil }
        await syncNow()
        guard let state = hostedState, state.phase == .active, !isSyncing, !isSaving, state.outbox.isEmpty else { return nil }
        hostedBusy = true
        defer { hostedBusy = false }
        do {
            let generation = storeGeneration
            try await checkHostedOwner(state, generation: generation)
            try await requireHostedSigner(state)
            let authority = try await hostedClient.authority()
            try await checkHostedOwner(state, generation: generation)
            guard authority.isValid, authority.state == .active, authority.nativeAllowed, authority.epoch == state.epoch,
                  authority.sequence == state.cursor else { throw HostedJournalError.server(code: "conflict", status: 409) }
            let proof = try HostedJournalExportProof(state: state)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(CalorieJournalEnvelope(document: document, hosted: state))
            hostedNotice = nil
            return (data, proof)
        } catch {
            hostedNotice = error.localizedDescription
            return nil
        }
    }

    /// Erasure is authorized only after export succeeds and its exact current
    /// snapshot proof is independently checked by the service. The reservation
    /// survives a lost response and cannot fall back to the original source.
    func eraseHosted(proof: HostedJournalExportProof?, confirmed: Bool) async {
        guard confirmed, !hostedBusy, !isSyncing, !isSaving, var state = hostedState,
              state.phase == .active || state.phase == .erasing else { return }
        hostedBusy = true
        defer { hostedBusy = false }
        let generation = storeGeneration
        do {
            try await checkHostedOwner(state, generation: generation)
            try await requireHostedSigner(state)
            if state.phase == .active {
                guard let proof, proof == (try HostedJournalExportProof(state: state)) else {
                    throw HostedJournalError.server(code: "conflict", status: 409)
                }
                state.phase = .erasing
                state.erasureProof = proof
                state.erasureRequest = try CalorieHostedWire.encode(CalorieHostedWire.Erase(proof: proof))
                try await saveHosted(state, document: document)
            }
            guard let proof = state.erasureProof, let payload = state.erasureRequest else { throw HostedJournalError.invalidPayload }
            let status = try await hostedClient.authority()
            let frozen: HostedJournalAuthority
            if status.state == .frozen { frozen = status }
            else {
                guard status.isValid, status.epoch == proof.epoch, status.state == .active, status.nativeAllowed,
                      status.sequence == proof.sequence else { throw HostedJournalError.server(code: "conflict", status: 409) }
                let response = try await hostedClient.request(.erase, payload: payload, confirmed: true)
                frozen = try CalorieHostedWire.decode(HostedJournalAuthority.self, from: response)
            }
            try await checkHostedOwner(state, generation: generation)
            guard frozen.isValid, frozen.epoch == proof.epoch, frozen.sequence == proof.sequence, frozen.state == .frozen,
                  !frozen.nativeAllowed, !frozen.mcpAllowed else { throw HostedJournalError.invalidResponse }
            state.phase = .localAfterErasure
            state.mcpAllowed = false
            state.consentRevision = frozen.consentRevision
            state.erasureRequest = nil
            var next = document
            next.syncState = .localOnly
            next.lastSyncedAt = nil
            try await saveHosted(state, document: next)
            // The private source marker deliberately remains permanently.
            try await hostedClient.forgetRetiredEnrollment(confirmed: true)
            hostedNotice = "Hosted journal erased. Your exported and local copies are available."
        } catch HostedJournalError.server(code: "conflict", status: _) {
            // Only a positively verified active authority permits retrying
            // with a new export. An uncertain erase stays locked and reserved.
            if state.phase == .erasing, let status = try? await hostedClient.authority(), status.state == .active,
               status.epoch == state.epoch, status.nativeAllowed, generation == storeGeneration {
                state.phase = .active
                state.erasureRequest = nil
                state.erasureProof = nil
                var next = document
                next.syncState = .pending
                try? await saveHosted(state, document: next)
            }
            hostedNotice = "The hosted journal changed. Sync and export the current journal again before erasing it."
        } catch { hostedNotice = error.localizedDescription }
    }


    /// Routine status checks keep the settled UI visible. Real changes, pending
    /// edits and manual refreshes show progress while the same exclusive pass runs.
    func checkHostedInForeground() async {
        await synchronizeHosted(showProgress: false)
    }

    private func synchronizeHosted(showProgress: Bool = true) async {
        guard shouldSyncHosted, !hostedBusy, !isSyncing, !isReplacingStore, let initial = hostedState else { return }
        isSyncing = true
        hostedSyncShowsProgress = showProgress || initial.phase != .active || (!initial.outbox.isEmpty && !hostedHasConflict)
        syncRequestedAfterMutation = false
        let generation = storeGeneration
        defer {
            isSyncing = false
            hostedSyncShowsProgress = false
            if !scheduleInvalidatedHostedRefresh(), syncRequestedAfterMutation, shouldSyncHosted, generation == storeGeneration {
                syncRequestedAfterMutation = false
                if hostedPendingCount > 0, !hostedHasConflict { Task { await syncNow() } }
            }
        }
        do {
            guard try await runHostedPass(initial, generation: generation) else { return }
            guard generation == storeGeneration, shouldSyncHosted, !Task.isCancelled else { return }
            hostedNotice = hostedHasConflict ? "A hosted record changed elsewhere. Review the pending edits before retrying." : nil
        } catch {
            await handleHostedSyncFailure(error, epoch: initial.epoch, generation: generation)
        }
    }

    private func handleHostedSyncFailure(_ error: Error, epoch: String?, generation: UUID) async {
        guard generation == storeGeneration, shouldSyncHosted, !Task.isCancelled else { return }
        let identity = try? await hostedClient.localIdentityStatus()
        guard generation == storeGeneration, shouldSyncHosted, !Task.isCancelled else { return }
        if let epoch, error is CalorieHostedReplicaError || identity == .disabled || identity == .notEnrolled {
            try? await retireHostedCopy(epoch: epoch, generation: generation)
        }
        hostedNotice = error.localizedDescription
        try? await settleHostedStatus(generation: generation, failed: true)
    }

    private func runHostedPass(_ initial: HostedJournalState, generation: UUID) async throws -> Bool {
        try await checkHostedOwner(initial, generation: generation)
        let signer = try await requireHostedSigner(initial)
        let foreground = mcpRenewalForegroundGeneration
        let (authority, pendingScreen) = try await hostedClient.foregroundStatus()
        try await checkHostedOwner(initial, generation: generation)
        guard authority.isValid, authority.epoch == initial.epoch, authority.state == .active,
              authority.sequence >= initial.cursor else { throw HostedJournalError.invalidResponse }
        if !authority.nativeAllowed {
            try await retireHostedCopy(epoch: authority.epoch, generation: generation)
            hostedNotice = HostedJournalError.nativeAccessDisabled.localizedDescription
            return false
        }
        try await updateHostedConsent(authority, generation: generation, signer: signer)
        // The authenticated authority sequence is the change feed's high
        // water mark. No new page is needed when our active replica is current.
        if initial.phase == .recovering || initial.cursor < authority.sequence {
            hostedSyncShowsProgress = true
            guard try await pullHostedChanges(generation: generation, minimumSequence: authority.sequence) else { return false }
        }
        if hostedPendingCount > 0, !hostedHasConflict { hostedSyncShowsProgress = true }
        let hadConflict = hostedHasConflict
        var committed = false
        for _ in 0..<20 {
            guard try await flushHostedBatch(generation: generation) else { break }
            committed = true
        }
        // A new CAS conflict can reveal a concurrent remote commit too.
        if committed || (!hadConflict && hostedHasConflict) {
            let receiptSequence = hostedState?.records.values.map(\.sequence).max() ?? 0
            guard try await pullHostedChanges(generation: generation, minimumSequence: max(authority.sequence, receiptSequence)) else { return false }
        }
        try await settleHostedStatus(generation: generation)
        updateScreenRequest(pendingScreen, generation: generation, foreground: foreground)
        return true
    }

    private func updateScreenRequest(_ pending: ScreenRequest?, generation: UUID, foreground: UUID) {
        guard generation == storeGeneration, foreground == mcpRenewalForegroundGeneration, shouldSyncHosted else { return }
        screenRequest = hostedMcpAllowed == true && pending?.valid == true && pending?.requestId != answeredScreenID ? pending : nil
    }

    private func settleHostedStatus(generation: UUID, failed: Bool = false) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard generation == storeGeneration, let state = hostedState, state.phase == .active else { return }
        var next = document
        if state.outbox.first?.conflict == true {
            next.syncState = .conflict
        } else if failed {
            next.syncState = .failed
        } else {
            next.syncState = state.outbox.isEmpty ? .synced : .pending
        }
        guard next.syncState != document.syncState else { return }
        if next.syncState == .synced { next.lastSyncedAt = .now }
        try await saveHosted(state, document: next)
    }

    private func updateHostedConsent(_ authority: HostedJournalAuthority, generation: UUID, signer: String? = nil) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard generation == storeGeneration, var state = hostedState, state.epoch == authority.epoch else { return }
        guard signer == nil || state.deviceID == nil || state.deviceID == signer else { throw HostedJournalError.accountMismatch }
        let deviceID = signer ?? state.deviceID
        if state.mcpAllowed == authority.mcpAllowed && state.consentRevision == authority.consentRevision && state.deviceID == deviceID { return }
        state.deviceID = deviceID
        state.mcpAllowed = authority.mcpAllowed
        state.consentRevision = authority.consentRevision
        try await saveHosted(state, document: document)
    }

    func authorizeHostedMcp(confirmed: Bool) async {
        guard confirmed, !hostedBusy, !isSaving, !isSyncing, let state = hostedState, state.phase == .active else { return }
        hostedBusy = true
        defer { hostedBusy = false }
        let generation = storeGeneration
        do {
            try await checkHostedOwner(state, generation: generation)
            try await requireHostedSigner(state)
            let current = try await hostedClient.authority()
            try await checkHostedOwner(state, generation: generation)
            guard current.isValid, current.epoch == state.epoch, current.state == .active, current.nativeAllowed else { throw HostedJournalError.nativeAccessDisabled }
            if current.mcpAllowed {
                try await updateHostedConsent(current, generation: generation)
                return
            }
            let request = CalorieHostedWire.AuthorizeMcp(epoch: current.epoch, consentRevision: current.consentRevision, confirm: true)
            let data = try await hostedClient.request(.authorizeMcp, payload: CalorieHostedWire.encode(request), confirmed: true)
            let authorized = try CalorieHostedWire.decode(HostedJournalAuthority.self, from: data)
            try await checkHostedOwner(state, generation: generation)
            guard authorized.isValid, authorized.epoch == current.epoch, authorized.state == .active,
                  authorized.nativeAllowed, authorized.mcpAllowed, authorized.consentRevision == current.consentRevision + 1 else { throw HostedJournalError.invalidResponse }
            try await updateHostedConsent(authorized, generation: generation)
            hostedNotice = nil
        } catch { hostedNotice = error.localizedDescription }
    }


    private func retireHostedCopy(epoch: String, generation: UUID) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard generation == storeGeneration, var state = hostedState, state.epoch == epoch else { return }
        if state.requiresRecoveryRebuild { state.recoveryRebuildPending = true }
        state.phase = .retired
        try await saveHosted(state, document: document)
    }

    private func pullHostedChanges(generation: UUID, minimumSequence: Int64) async throws -> Bool {
        for _ in 0..<30 {
            guard let state = hostedState, let epoch = state.epoch, state.phase == .active || state.phase == .recovering else { return false }
            try await checkHostedOwner(state, generation: generation)
            let request = CalorieHostedWire.Changes(epoch: epoch, cursor: state.cursor, limit: 20)
            let data = try await hostedClient.request(.changes, payload: CalorieHostedWire.encode(request), confirmed: false)
            let page = try CalorieHostedWire.decode(CalorieHostedWire.Page.self, from: data)
            try await checkHostedOwner(state, generation: generation)
            guard page.hasMore || page.nextCursor >= minimumSequence else { throw HostedJournalError.invalidResponse }
            try await acceptHostedPage(page, epoch: epoch, cursor: state.cursor, generation: generation)
            if !page.hasMore { return true }
        }
        return false
    }

    private func acceptHostedPage(_ page: CalorieHostedWire.Page, epoch: String, cursor: Int64, generation: UUID) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard generation == storeGeneration, var state = hostedState, state.epoch == epoch, state.cursor == cursor,
              state.phase == .active || state.phase == .recovering, page.changes.count <= 20,
              page.changes.reduce(0, { $0 + ($1.record.payload?.utf8.count ?? 0) }) <= 500_000, page.nextCursor == cursor + Int64(page.changes.count),
              !page.hasMore || !page.changes.isEmpty else { throw HostedJournalError.invalidResponse }
        var next = document
        for (index, change) in page.changes.enumerated() {
            guard change.sequence == cursor + Int64(index) + 1 else { throw HostedJournalError.invalidResponse }
            if !HostedHealth.handles(change.record.kind) {
                _ = try validateHostedRecord(change.record)
            } else {
                try HostedHealth.validate(change.record)
            }
            if (state.records[change.record.key]?.sequence ?? 0) < change.sequence {
                state.records[change.record.key] = change
                if state.phase == .active && !state.pendingKeys.contains(change.record.key) {
                    try applyHostedRecord(change.record, to: &next)
                }
            }
        }
        state.cursor = page.nextCursor
        if state.phase == .recovering, !page.hasMore {
            guard state.outbox.isEmpty else { throw HostedJournalError.invalidResponse }
            next = try rebuildHostedDocument(state: state)
            state.phase = .active
            state.recoveryRebuildPending = false
        }
        next.syncState = state.outbox.first?.conflict == true ? .conflict : state.outbox.isEmpty && !page.hasMore ? .synced : .pending
        if page.changes.isEmpty, hostedState?.phase == state.phase, next.syncState == document.syncState { return }
        if next.syncState == .synced { next.lastSyncedAt = .now }
        try await saveHosted(state, document: next)
    }

    private func rebuildHostedDocument(state: HostedJournalState) throws -> CalorieDocument {
        var next = CalorieDocument()
        next.cloudAccountID = document.cloudAccountID
        next.legacyImportedAccountIDs = document.legacyImportedAccountIDs
        for value in state.records.values.sorted(by: { $0.sequence < $1.sequence }) {
            try applyHostedRecord(value.record, to: &next)
        }
        return next
    }

    private func typedHostedPayload(_ record: HostedJournalRecord) async throws -> String? {
        guard record.payload != nil else { return nil }
        var scratch = CalorieDocument()
        try applyHostedRecord(record, to: &scratch)
        guard let payload = try await canonicalHostedRecords(scratch)[record.key]?.payload else { throw HostedJournalError.invalidResponse }
        return payload
    }

    /// A newly reserved request may follow a predecessor receipt or an
    /// explicitly confirmed conflict rebase. Preserve fields this binary does
    /// not know from the exact authoritative base version. A previously sent
    /// request is immutable and never passes through this method again.
    private func preserveHostedBaseFields(_ mutation: HostedJournalMutation, state: HostedJournalState) async throws -> HostedJournalMutation {
        if HostedHealth.handles(mutation.kind) { return mutation }
        guard let current = state.records[mutation.key]?.record, current.version == mutation.expectedVersion,
              current.payload != nil, let payload = mutation.payload else { return mutation }
        let desired = HostedJournalRecord(kind: mutation.kind, id: mutation.id, version: current.version,
                                          modifiedAt: current.modifiedAt, payload: payload)
        let before = try await typedHostedPayload(current)
        let after = try await typedHostedPayload(desired)
        var updated = mutation
        updated.payload = try CalorieHostedWire.mergeNativeFields(raw: current.payload, before: before, after: after)
        return updated
    }

    private func reserveHostedBatch(generation: UUID) async throws -> (HostedJournalState, HostedJournalBatch, Data)? {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard generation == storeGeneration, var state = hostedState, state.phase == .active, let epoch = state.epoch,
              var batch = state.outbox.first, !batch.conflict, batch.dependencies.isEmpty else { return nil }
        let payload: Data
        if let reserved = batch.wirePayload {
            payload = reserved
        } else {
            for index in batch.mutations.indices {
                batch.mutations[index] = try await preserveHostedBaseFields(batch.mutations[index], state: state)
            }
            guard batch.mutations.allSatisfy({ ($0.payload?.utf8.count ?? 0) <= 100_000 }),
                  batch.mutations.reduce(0, { $0 + ($1.payload?.utf8.count ?? 0) }) <= 500_000 else { throw HostedJournalError.invalidPayload }
            payload = try CalorieHostedWire.encode(CalorieHostedWire.Commit(epoch: epoch, requestId: batch.requestId, mutations: batch.mutations))
            batch.wirePayload = payload
            state.outbox[0] = batch
            try await saveHosted(state, document: document)
        }
        return (state, batch, payload)
    }

    private func flushHostedBatch(generation: UUID) async throws -> Bool {
        guard let (reservedState, batch, payload) = try await reserveHostedBatch(generation: generation) else { return false }
        try await checkHostedOwner(reservedState, generation: generation)
        do {
            let data = try await hostedClient.request(.commit, payload: payload, confirmed: false)
            let receipt = try CalorieHostedWire.decode(CalorieHostedWire.Receipt.self, from: data)
            try await checkHostedOwner(reservedState, generation: generation)
            await acquireLocalWrite()
            defer { releaseLocalWrite() }
            guard generation == storeGeneration, var current = hostedState, current.epoch == reservedState.epoch,
                  current.outbox.first?.requestId == batch.requestId, current.outbox.first?.wirePayload == payload else { throw HostedJournalError.invalidResponse }
            try current.acceptReceipt(records: receipt.records, sequence: receipt.sequence)
            try await saveHosted(current, document: document)
            return true
        } catch HostedJournalError.server(code: "conflict", status: _) {
            await acquireLocalWrite()
            defer { releaseLocalWrite() }
            guard generation == storeGeneration, var current = hostedState, current.outbox.first?.requestId == batch.requestId else { return false }
            current.outbox[0].conflict = true
            var next = document
            next.syncState = .conflict
            try await saveHosted(current, document: next)
            return false
        }
    }

    func resolveHostedConflict(keepLocal: Bool, confirmed: Bool) async {
        guard confirmed, hostedHasConflict else { return }
        guard !hostedBusy, !isSyncing else {
            hostedConflictResolutionDeferred = true
            return
        }
        hostedConflictResolutionDeferred = false
        await synchronizeHosted()
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard !hostedBusy, !isSyncing, var state = hostedState, state.phase == .active, let first = state.outbox.first, first.conflict else {
            hostedConflictResolutionDeferred = hostedHasConflict
            return
        }
        do {
            var next = document
            if keepLocal {
                // Only a positively rejected CAS operation may receive a new
                // request ID and current versions after explicit user consent.
                var replacement = first
                replacement.requestId = UUID().uuidString.lowercased()
                replacement.wirePayload = nil
                replacement.conflict = false
                for index in replacement.mutations.indices {
                    replacement.mutations[index].expectedVersion = state.records[replacement.mutations[index].key]?.record.version
                }
                state.outbox[0] = replacement
                for index in state.outbox.indices.dropFirst() {
                    for (key, dependency) in state.outbox[index].dependencies where dependency == first.requestId {
                        state.outbox[index].dependencies[key] = replacement.requestId
                    }
                }
                next.syncState = .pending
            } else {
                state.recoveryDocument = state.recoveryDocument ?? document
                state.outbox.removeAll()
                next = try rebuildHostedDocument(state: state)
                next.syncState = .pending
            }
            try await saveHosted(state, document: next)
            hostedNotice = nil
        } catch { hostedNotice = error.localizedDescription }
        Task { await syncNow() }
    }


    private func finishLocalMutation(requestSync: Bool) {
        if requestSync { syncRequestedAfterMutation = true }
        activeLocalMutations -= 1
        releaseLocalWrite()
        if activeLocalMutations == 0, syncRequestedAfterMutation {
            // An active hosted pass drains the durable outbox or schedules one
            // follow-up. Do not enqueue a redundant foreground status task.
            if hostedState != nil, isSyncing { return }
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
    enum Kind: String {
        case food, foodEntry, waterEntry, weightEntry, routine, checkIn
        case workout, goalCycle, profile, cycleContext, theme, dailyNote
        var prefix: String {
            switch self {
            case .foodEntry: "entry"
            case .waterEntry: "water"
            case .weightEntry: "weight"
            case .checkIn: "checkin"
            case .goalCycle: "goalcycle"
            case .cycleContext: "cyclecontext"
            case .dailyNote: "note"
            default: rawValue
            }
        }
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
        case recordName.hasPrefix("workout-"): .workout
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

extension AppModel {
    func enqueueHealth(_ mutation: HostedJournalMutation, epoch: String, revision: Int64?) async throws {
        let generation = storeGeneration
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard generation == storeGeneration, var state = hostedState, state.phase == .active,
              state.epoch == epoch, !hostedBusy, !isReplacingStore, !hostedHasConflict,
              state.consentRevision == revision, !state.pendingKeys.contains(mutation.key),
              state.records[mutation.key]?.record.version == mutation.expectedVersion else { throw LabIssue.stale }
        try state.enqueue([mutation])
        var next = document
        next.syncState = .pending
        try await saveHosted(state, document: next)
        syncRequestedAfterMutation = true
        Task { await syncNow() }
    }
}
