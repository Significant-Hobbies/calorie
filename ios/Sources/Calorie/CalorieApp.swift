import AuthenticationServices
import CloudKit
import CalorieCore
import PersonalSyncKit
import SaaSMakerUI
import SwiftUI

@main
struct CalorieApp: App {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var access = CalorieAccountAccess()
    @State private var mcpRenewal = ICloudDeviceRenewalController(product: .calorie)
    @State private var mcpExecution = ICloudDeviceExecutionController(product: .calorie)
    #if DEBUG
    private let fixture: PersistentJournalFixture?
    @State private var model: AppModel
    private let isDemo: Bool

    init() {
        let fixture = PersistentJournalFixture.fromLaunchArguments()
        self.fixture = fixture
        let demoFlags = ["--fresh-demo", "--onboarding-demo", "--recovery-demo", "--hosted-journal-demo"]
        let isDemo = ProcessInfo.processInfo.arguments.contains(where: demoFlags.contains)
        self.isDemo = isDemo
        _model = State(initialValue: fixture?.makeModel() ?? (isDemo ? AppModel() : AppModel(useCloudKit: true)))
    }
    #else
    @State private var model = AppModel(useCloudKit: true)
    #endif

    var body: some Scene {
        WindowGroup {
            content
                .smTheme(CaloriePalette.theme(for: model.preferredColorScheme ?? colorScheme))
                .background {
                    if isAuthorized, scenePhase == .active, model.hostedMcpAllowed == true,
                       let request = model.screenRequest {
                        ScreenReviewHost(request: request, model: model)
                            .id(request.requestId)
                    }
                }
                .environment(model)
                .environment(access)
                .environment(isFixture && !showsMCPRenewalDemo ? nil : mcpRenewal)
                .environment(isFixture && !showsMCPExecutionDemo ? nil : mcpExecution)
                .preferredColorScheme(isAuthorized ? model.preferredColorScheme : nil)
                .task {
                    guard !isFixture else { return }
                    await access.refresh()
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    model.setMCPRenewalForegroundActive(phase == .active && !isFixture)
                    if phase != .active {
                        mcpRenewal.cancelCurrentOperation()
                        mcpExecution.cancelCurrentOperation()
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active, !isFixture else { return }
                    Task {
                        await access.refresh()
                        if access.state == .authorized { await model.refreshFromCloud() }
                    }
                }
                .onChange(of: access.state) { _, state in
                    if state != .authorized {
                        mcpRenewal.cancelCurrentOperation()
                        mcpExecution.cancelCurrentOperation()
                    }
                    model.setCloudAccess(state == .authorized)
                }
                .onChange(of: shouldRenewMCPAccess) { _, enabled in
                    if !enabled {
                        mcpRenewal.cancelCurrentOperation()
                        mcpExecution.cancelCurrentOperation()
                    }
                }
                .task(id: shouldRenewMCPAccess) {
                    guard shouldRenewMCPAccess else { return }
                    while !Task.isCancelled, shouldRenewMCPAccess {
                        await mcpRenewal.refreshStatus()
                        if mcpRenewal.isBusy {
                            do { try await Task.sleep(for: .seconds(1)) }
                            catch { return }
                            continue
                        }
                        if [.enrolled, .pendingEnrollment].contains(mcpRenewal.status.state) {
                            do {
                                try await model.validateMCPRenewalAccess()
                                guard !Task.isCancelled, shouldRenewMCPAccess else { return }
                                await mcpRenewal.renewIfNeeded(minimumInterval: 15 * 60)
                            } catch is CancellationError {
                                if Task.isCancelled || !shouldRenewMCPAccess { return }
                                do { try await Task.sleep(for: .seconds(1)) }
                                catch { return }
                                continue
                            } catch {
                                // AppModel reports a safe journal-access notice.
                            }
                        }
                        do { try await Task.sleep(for: .seconds(10 * 60)) }
                        catch { return }
                    }
                }
                .task(id: model.shouldSyncHosted) {
                    guard model.shouldSyncHosted else { return }
                    while !Task.isCancelled, model.shouldSyncHosted {
                        await model.checkHostedInForeground()
                        do { try await Task.sleep(for: .seconds(model.hostedNotice == nil ? 5 : 15)) }
                        catch { return }
                    }
                }
                .task(id: shouldRenewMCPAccess) {
                    guard shouldRenewMCPAccess else { return }
                    await mcpExecution.refreshStatus()
                    while !Task.isCancelled, shouldRenewMCPAccess {
                        if !mcpExecution.isBusy, model.canPollMCPExecution,
                           [.enrolled, .pendingEnrollment].contains(mcpExecution.status.state) {
                            if model.mcpExecutionNotice != nil { try? await model.validateMCPExecutionAccess() }
                            if model.canPollMCPExecution, model.mcpExecutionNotice == nil {
                                await mcpExecution.poll(capabilities: CalorieMCPExecutor.capabilities) { [model] job in
                                    await model.executeMCPJob(job, executor: CalorieMCPExecutor(store: CalorieMCPCloudStore()))
                                }
                            }
                        }
                        do { try await Task.sleep(for: .seconds(5)) }
                        catch { return }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)) { _ in
                    guard !isFixture else { return }
                    mcpRenewal.cancelCurrentOperation()
                    mcpExecution.cancelCurrentOperation()
                    model.setCloudAccess(false)
                    access.revoke()
                }
                .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
                    guard access.state == .authorized, !isFixture else { return }
                    mcpRenewal.cancelCurrentOperation()
                    mcpExecution.cancelCurrentOperation()
                    model.cloudAccountDidChange()
                }
        }
    }

    private var isFixture: Bool {
        #if DEBUG
        isDemo || fixture != nil
        #else
        false
        #endif
    }

    private var isAuthorized: Bool { isFixture || access.state == .authorized }

    private var showsMCPRenewalDemo: Bool {
        #if DEBUG
        isDemo && ProcessInfo.processInfo.arguments.contains("--mcp-renewal-demo")
        #else
        false
        #endif
    }

    private var showsMCPExecutionDemo: Bool {
        #if DEBUG
        isDemo && ProcessInfo.processInfo.arguments.contains("--mcp-execution-demo")
        #else
        false
        #endif
    }

    private var shouldRenewMCPAccess: Bool {
        !isFixture && access.state == .authorized && model.mcpRenewalForegroundActive && model.hasLoadedDocument && !model.needsCloudConfirmation && model.hostedState == nil && !model.hostedBusy
    }

    @ViewBuilder
    private var content: some View {
        #if DEBUG
        if isDemo && ProcessInfo.processInfo.arguments.contains("--health-demo") {
            NavigationStack { HealthView(owner: "synthetic-health-demo") }
                .preferredColorScheme(.dark)
        } else if fixture?.isCleanup == true {
            Text("Test journal cleaned")
        } else if isFixture {
            RootView()
                .defaultAppStorage(fixture?.defaults ?? .standard)
                .task { await model.openJournal() }
        } else {
            accountContent
        }
        #else
        accountContent
        #endif
    }

    @ViewBuilder
    private var accountContent: some View {
        switch access.state {
        case .checking:
            ProgressView("Opening Calorie…").botanicalBackground()
        case .waitingForUnlock:
            VStack(spacing: 20) {
                Label("Unlock your iPhone to resume Calorie", systemImage: "lock")
                Button("Try again") { Task { await access.refresh() } }
                    .buttonStyle(BotanicalButtonStyle())
                Button("Return to sign-in") { access.showSignInAfterUnlockFailure() }
            }.padding().botanicalBackground()
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    for _ in 0..<5 {
                        guard !Task.isCancelled, access.state == .waitingForUnlock else { return }
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        await access.refresh()
                    }
                }
        case .locked:
            CalorieSignInView(access: access)
        case .authorized:
            RootView().task {
                model.setCloudAccess(true)
                if model.isLoading {
                    await model.openJournal()
                } else {
                    await model.refreshFromCloud()
                }
            }
        }
    }
}

#if DEBUG
/// Test-only persistence uses real stores, without constructing a credential client.
@MainActor
private struct PersistentJournalFixture {
    let directory: URL
    let defaults: UserDefaults
    let isCleanup: Bool

    static func fromLaunchArguments() -> Self? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--persistent-ui-fixture") else {
            precondition(!arguments.contains("--cleanup-persistent-ui-fixture"), "Cleanup requires a fixture UUID")
            return nil
        }
        guard index + 1 < arguments.count,
              let id = UUID(uuidString: arguments[index + 1]),
              !arguments.contains(where: ["--fresh-demo", "--onboarding-demo", "--recovery-demo", "--reset-onboarding"].contains)
        else { preconditionFailure("Persistent fixture requires a UUID and no resetting demo flags") }

        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "CalorieUITestJournals", directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory)
        let domain = "com.significanthobbies.calorie.ui-fixture.\(id.uuidString)"
        guard let defaults = UserDefaults(suiteName: domain) else {
            preconditionFailure("Cannot create fixture preferences")
        }
        let isCleanup = arguments.contains("--cleanup-persistent-ui-fixture")
        if isCleanup {
            do {
                if FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.removeItem(at: directory)
                }
                defaults.removePersistentDomain(forName: domain)
            } catch { preconditionFailure("Cannot clean the requested test journal: \(error)") }
        }
        return Self(directory: directory, defaults: defaults, isCleanup: isCleanup)
    }

    func makeModel() -> AppModel {
        AppModel(
            store: CalorieStore(fileURL: directory.appending(path: "journal-v1.json"))
        )
    }
}
#endif
