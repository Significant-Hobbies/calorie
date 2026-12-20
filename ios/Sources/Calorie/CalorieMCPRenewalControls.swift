import PersonalSyncKit
import SwiftUI

/// An independent, explicitly authorized renewal connection for the private
/// journal. The account and journal's CloudKit owner are verified by AppModel.
struct CalorieMCPRenewalControls: View {
    @Environment(AppModel.self) private var model
    let controller: ICloudDeviceRenewalController
    @State private var enrollmentCode = ""
    @State private var showConnectConfirmation = false
    @State private var showDisconnectConfirmation = false

    private var isDemo: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--mcp-renewal-demo")
        #else
        false
        #endif
    }

    private var normalizedCode: String {
        enrollmentCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var canConnect: Bool {
        normalizedCode.utf8.count == 64 && normalizedCode.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        } && !controller.isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch controller.status.state {
            case .notEnrolled:
                Text("Keep ChatGPT connected to this private iCloud journal while Calorie is open.")
                    .font(CalorieType.callout)
                    .foregroundStyle(.secondary)
                Text("Ask ChatGPT to connect this device, then paste the enrollment code here.")
                    .font(CalorieType.caption)
                    .foregroundStyle(.secondary)
                enrollmentFields(buttonTitle: "Connect device")
            case .pendingEnrollment:
                Text("Finish connecting this device to ChatGPT.")
                    .font(CalorieType.callout)
                Text("If the first attempt is still finishing, retry in a few minutes. You can also paste the original enrollment code to resume.")
                    .font(CalorieType.caption)
                    .foregroundStyle(.secondary)
                enrollmentFields(buttonTitle: "Resume enrollment")
                Button("Retry connection") { Task { await renew() } }
                    .buttonStyle(BotanicalButtonStyle())
                    .disabled(controller.isBusy)
                Button("Disconnect this device", role: .destructive) { showDisconnectConfirmation = true }
                    .font(CalorieType.callout.weight(.semibold))
                    .frame(minHeight: 44)
                    .disabled(controller.isBusy)
            case .enrolled:
                Label(model.mcpRenewalNotice == nil ? "Device connected" : "Renewal paused",
                      systemImage: model.mcpRenewalNotice == nil ? "checkmark.shield" : "pause.circle")
                    .font(CalorieType.subheadline.weight(.semibold))
                    .foregroundStyle(model.mcpRenewalNotice == nil ? CaloriePalette.moss : Color.secondary)
                if let renewedAt = controller.status.lastRenewedAt {
                    LabeledContent("Last renewed") {
                        Text(renewedAt, style: .relative)
                    }
                    .font(CalorieType.callout)
                }
                Text("Calorie renews access when this device is signed in and the app is open.")
                    .font(CalorieType.caption)
                    .foregroundStyle(.secondary)
                Button("Renew now") { Task { await renew() } }
                    .font(CalorieType.callout.weight(.semibold))
                    .frame(minHeight: 44)
                    .disabled(controller.isBusy)
                    .accessibilityIdentifier("calorie.mcp-renewal.renew")
                Button("Disconnect this device", role: .destructive) { showDisconnectConfirmation = true }
                    .font(CalorieType.callout.weight(.semibold))
                    .frame(minHeight: 44)
                    .disabled(controller.isBusy)
                    .accessibilityIdentifier("calorie.mcp-renewal.disconnect")
            case .revocationPending:
                Text("Automatic renewal is paused. Finish disconnecting this device when you are online.")
                    .font(CalorieType.callout)
                    .foregroundStyle(.secondary)
                Button("Retry disconnect", role: .destructive) { Task { await disconnect() } }
                    .font(CalorieType.callout.weight(.semibold))
                    .frame(minHeight: 44)
                    .disabled(controller.isBusy)
            }
            if controller.isBusy {
                ProgressView().accessibilityLabel("Updating ChatGPT access")
            }
            if let message = model.mcpRenewalNotice ?? controller.lastError?.localizedDescription {
                Text(message)
                    .font(CalorieType.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("calorie.mcp-renewal.message")
            }
        }
        .task { if !isDemo { await controller.refreshStatus() } }
        .onChange(of: controller.status.state) { _, state in
            if state == .enrolled { enrollmentCode = "" }
        }
        .onDisappear { enrollmentCode = "" }
        .confirmationDialog("Allow this device to renew ChatGPT access?", isPresented: $showConnectConfirmation) {
            Button("Allow renewal") { Task { await enroll() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device will renew authorization for your private iCloud journal while Calorie is open. You can disconnect this device at any time.")
        }
        .confirmationDialog("Disconnect this device?", isPresented: $showDisconnectConfirmation) {
            Button("Disconnect device", role: .destructive) { Task { await disconnect() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This turns off renewal from this device. Your journal and native iCloud sync are unaffected.")
        }
    }

    private func enrollmentFields(buttonTitle: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enrollment code")
                .font(CalorieType.caption.weight(.semibold))
                .accessibilityHidden(true)
            SecureField("Enrollment code", text: $enrollmentCode, prompt: Text("Paste code").foregroundStyle(.secondary))
                .font(CalorieType.callout)
                .padding(.horizontal, 12)
                .frame(minHeight: 48)
                .background(CaloriePalette.paper, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(CaloriePalette.surfaceStrong))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("calorie.mcp-renewal.code")
            Button(buttonTitle) { showConnectConfirmation = true }
                .buttonStyle(BotanicalButtonStyle())
                .disabled(!canConnect)
                .opacity(canConnect ? 1 : 0.5)
                .accessibilityIdentifier("calorie.mcp-renewal.connect")
        }
    }

    private func enroll() async {
        guard !isDemo else { return }
        let code = normalizedCode
        do {
            try await model.validateMCPRenewalAccess()
            if await controller.enroll(ticket: code, name: "Calorie for iOS", confirmed: true) {
                enrollmentCode = ""
            }
        } catch {
            // AppModel exposes the current journal-access notice.
        }
    }

    private func renew() async {
        guard !isDemo else { return }
        do {
            try await model.validateMCPRenewalAccess()
            await controller.renew()
        } catch {
            // AppModel exposes the current journal-access notice.
        }
    }

    private func disconnect() async {
        guard !isDemo else { return }
        if await controller.revoke(confirmed: true) { model.clearMCPRenewalNotice() }
    }
}
