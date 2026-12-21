import PersonalSyncKit
import SwiftUI

/// Separate consent for device-executed ChatGPT requests. Native CloudKit sync
/// and the browser-authorized MCP connection retain their existing controls.
struct CalorieMCPExecutionControls: View {
    @Environment(AppModel.self) private var model
    let controller: ICloudDeviceExecutionController
    @State private var enrollmentCode = ""
    @State private var showConnectConfirmation = false
    @State private var showDisconnectConfirmation = false

    private var isDemo: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--mcp-execution-demo")
        #else
        false
        #endif
    }

    private var journalReady: Bool { model.mcpExecutionNotice == nil && model.isMCPExecutionJournalReady }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch controller.status.state {
            case .notEnrolled:
                Text("Let ChatGPT use this signed-in device to read and make confirmed changes to your private iCloud journal while Calorie is open.")
                    .font(CalorieType.callout).foregroundStyle(.secondary)
                Text("Ask ChatGPT to enroll this device for native execution, then paste its code.")
                    .font(CalorieType.caption).foregroundStyle(.secondary)
                enrollmentFields(buttonTitle: "Connect device")
            case .pendingEnrollment:
                Text("Finish connecting this device for ChatGPT access.")
                    .font(CalorieType.callout)
                enrollmentFields(buttonTitle: "Resume connection")
                Button("Check connection") { Task { await checkConnection() } }
                    .buttonStyle(BotanicalButtonStyle()).disabled(controller.isBusy)
                disconnectButton
            case .enrolled:
                Label(journalReady ? "Device connected" : "Device access paused",
                      systemImage: journalReady ? "checkmark.shield" : "pause.circle")
                    .font(CalorieType.subheadline.weight(.semibold))
                    .foregroundStyle(journalReady ? CaloriePalette.moss : .secondary)
                if let contact = controller.status.lastRenewedAt {
                    LabeledContent("Last device contact") { Text(contact, style: .relative) }
                        .font(CalorieType.callout)
                }
                Text("Keep Calorie open and your iCloud journal up to date for this device to process ChatGPT requests.")
                    .font(CalorieType.caption).foregroundStyle(.secondary)
                Button("Check connection") { Task { await checkConnection() } }
                    .font(CalorieType.callout.weight(.semibold)).frame(minHeight: 44).disabled(controller.isBusy)
                disconnectButton
            case .revocationPending:
                Text("Device access is paused. Finish disconnecting when you are online.")
                    .font(CalorieType.callout).foregroundStyle(.secondary)
                Button("Retry disconnect", role: .destructive) { Task { await disconnect() } }
                    .font(CalorieType.callout.weight(.semibold)).frame(minHeight: 44).disabled(controller.isBusy)
            }
            if controller.isBusy {
                ProgressView().accessibilityLabel("Updating ChatGPT device access")
            }
            if let message = model.mcpExecutionNotice ?? controller.lastError?.localizedDescription {
                Text(message).font(CalorieType.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("calorie.mcp-execution.message")
            }
        }
        .task { if !isDemo { await controller.refreshStatus() } }
        .onChange(of: controller.status.state) { _, state in if state == .enrolled { enrollmentCode = "" } }
        .onDisappear { enrollmentCode = "" }
        .confirmationDialog("Allow ChatGPT to use this device?", isPresented: $showConnectConfirmation) {
            Button("Allow device access") { Task { await enroll() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permits confirmed journal requests through this device while Calorie is open and signed in. You can disconnect this device at any time.")
        }
        .confirmationDialog("Disconnect this device?", isPresented: $showDisconnectConfirmation) {
            Button("Disconnect device", role: .destructive) { Task { await disconnect() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops requests through this device. Your journal, native iCloud sync, and browser connection are unaffected.")
        }
    }

    private var disconnectButton: some View {
        Button("Disconnect this device", role: .destructive) { showDisconnectConfirmation = true }
            .font(CalorieType.callout.weight(.semibold)).frame(minHeight: 44).disabled(controller.isBusy)
            .accessibilityIdentifier("calorie.mcp-execution.disconnect")
    }

    private func enrollmentFields(buttonTitle: String) -> some View {
        CalorieMCPEnrollmentFields(code: $enrollmentCode, buttonTitle: buttonTitle, identifier: "calorie.mcp-execution",
                                  isBusy: controller.isBusy) { showConnectConfirmation = true }
    }

    private func enroll() async {
        let connected = await CalorieMCPEnrollmentFields.enroll(code: enrollmentCode, isDemo: isDemo) {
            try await model.validateMCPExecutionAccess()
        } connect: { code in
            await controller.enroll(ticket: code, name: "Calorie for iOS", confirmed: true)
        }
        if connected { enrollmentCode = "" }
    }

    private func checkConnection() async {
        guard !isDemo else { return }
        do {
            try await model.validateMCPExecutionAccess()
            guard model.canPollMCPExecution else { return }
            await controller.poll(capabilities: CalorieMCPExecutor.capabilities) { [model] job in
                await model.executeMCPJob(job, executor: CalorieMCPExecutor(store: CalorieMCPCloudStore()))
            }
        } catch { /* AppModel publishes a safe owner/journal notice. */ }
    }

    private func disconnect() async {
        guard !isDemo else { return }
        if await controller.revoke(confirmed: true) { model.clearMCPExecutionNotice() }
    }
}
