import CalorieCore
import SwiftUI
import UniformTypeIdentifiers

struct CalorieHostedJournalControls: View {
    @Environment(AppModel.self) private var model
    @State private var ticket = ""
    @State private var showConnect = false
    @State private var showCancel = false
    @State private var showResetKey = false
    @State private var showDisconnect = false
    @State private var showConflict = false
    @State private var showErase = false
    @State private var showAuthorizeMcp = false
    @State private var showExporter = false
    @State private var exportDocument: HostedErasureFile?
    @State private var pendingProof: HostedJournalExportProof?
    @State private var exportedProof: HostedJournalExportProof?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.hostedState?.phase == .localAfterErasure {
                Label("Hosted journal erased", systemImage: "checkmark.shield")
                    .font(CalorieType.subheadline.weight(.semibold))
                Text("Your journal is on this iPhone. Its former private iCloud source remains fenced and ChatGPT cannot access the erased hosted journal.")
                    .font(CalorieType.caption).foregroundStyle(.secondary)
            } else if model.hostedState?.phase == .erasing {
                Text("Calorie is waiting to verify the hosted erasure. Your local and exported copies are preserved.")
                    .font(CalorieType.callout).foregroundStyle(.secondary)
                Button("Verify hosted erasure") { showErase = true }
                    .frame(minHeight: 44).disabled(model.hostedBusy)
            } else if model.hostedState?.phase == .active {
                Label("Hosted journal active", systemImage: "checkmark.icloud")
                    .accessibilityIdentifier("calorie.hosted.status")
                    .font(CalorieType.subheadline.weight(.semibold))
                Text(model.hostedMcpAllowed == true ? "ChatGPT can commit to your hosted journal even when this iPhone is off. This app imports the same journal when it syncs." : model.hostedMcpAllowed == false ? "ChatGPT access is disconnected. Your native hosted journal still syncs." : "Your hosted journal is active. Checking ChatGPT access.")
                    .font(CalorieType.caption).foregroundStyle(.secondary)
                if model.hostedMcpAllowed == false {
                    Button("Allow ChatGPT hosted access") { showAuthorizeMcp = true }
                        .frame(minHeight: 44).disabled(model.hostedBusy || model.isSyncing || model.isSaving)
                }
                if model.hostedPendingCount > 0 {
                    Text("\(model.hostedPendingCount) pending local \(model.hostedPendingCount == 1 ? "change" : "changes")")
                        .font(CalorieType.callout)
                }
                if model.hostedHasConflict {
                    Button("Resolve pending conflict") { showConflict = true }
                        .frame(minHeight: 44).disabled(model.hostedBusy || model.isSyncing || model.isSaving)
                    if model.hostedConflictResolutionDeferred {
                        Text("A sync check was running. Review and confirm your choice again.")
                            .font(CalorieType.caption).foregroundStyle(.secondary)
                    }
                }
                Button("Export for hosted erasure") {
                    Task {
                        if let backup = await model.prepareHostedErasureExport() {
                            exportDocument = HostedErasureFile(data: backup.data)
                            pendingProof = backup.proof
                            exportedProof = nil
                            showExporter = true
                        }
                    }
                }
                .frame(minHeight: 44).disabled(model.hostedBusy || model.isSyncing || model.isSaving || model.hostedPendingCount > 0)
                .accessibilityIdentifier("calorie.hosted.export-erasure")
                if exportedProof != nil {
                    Button("Erase hosted copy and keep local journal", role: .destructive) { showErase = true }
                        .frame(minHeight: 44).disabled(model.hostedBusy || model.isSyncing || model.hostedPendingCount > 0)
                }
                Button("Disconnect this device", role: .destructive) { showDisconnect = true }
                    .frame(minHeight: 44).disabled(model.hostedBusy || model.isSyncing || model.isSaving)
                    .accessibilityIdentifier("calorie.hosted.disconnect")
            } else {
                Text(model.hostedState == nil ? "Use Calorie’s encrypted hosted journal to let approved ChatGPT actions commit while your iPhone is offline." : "Your original journal is preserved. Finish or recover the hosted connection before making journal changes.")
                    .font(CalorieType.callout).foregroundStyle(.secondary)
                if model.hostedState == nil && !model.canStartHostedSetup {
                    Text("First sync your private iCloud journal until it is up to date.")
                        .font(CalorieType.caption).foregroundStyle(.secondary)
                } else {
                    SecureField("Hosted setup code from ChatGPT", text: $ticket)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("Hosted journal setup code")
                    Button(model.hostedState == nil ? "Connect hosted journal" : "Resume hosted connection") { showConnect = true }
                        .frame(minHeight: 44)
                        .disabled(model.hostedBusy || model.isSyncing || model.isSaving || (model.hostedState == nil && ticket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    if let state = model.hostedState, state.phase == .staging || state.phase == .preparing {
                        Button("Cancel hosted setup", role: .destructive) { showCancel = true }
                            .frame(minHeight: 44).disabled(model.hostedBusy)
                    }
                    if model.hostedState != nil {
                        Button("Reset device key for recovery") { showResetKey = true }
                            .frame(minHeight: 44).disabled(model.hostedBusy || model.isSyncing || model.isSaving)
                    }
                }
            }
            if model.hostedBusy { ProgressView("Updating hosted journal") }
            if let notice = model.hostedNotice { Text(notice).font(CalorieType.caption).foregroundStyle(.secondary) }
        }
        .fileExporter(isPresented: $showExporter, document: exportDocument, contentType: .json, defaultFilename: "Calorie hosted journal export") { result in
            if case .success = result { exportedProof = pendingProof }
            pendingProof = nil
            exportDocument = nil
        }
        .confirmationDialog("Allow ChatGPT hosted access?", isPresented: $showAuthorizeMcp) {
            Button("Allow access") { Task { await model.authorizeHostedMcp(confirmed: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Authorize your linked ChatGPT account to use the hosted journal’s approved record tools and existing Calorie read and write scopes. You can revoke this access in ChatGPT.")
        }
        .confirmationDialog("Erase hosted journal?", isPresented: $showErase) {
            Button("Erase hosted copy", role: .destructive) {
                let proof = exportedProof
                exportedProof = nil
                Task { await model.eraseHosted(proof: proof, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("After verifying your completed export, Calorie will permanently erase the live hosted journal and its history. Your local and exported copies remain. The former private iCloud source stays read-only, and ChatGPT access to this hosted journal ends.")
        }
        .confirmationDialog("Connect hosted journal?", isPresented: $showConnect) {
            Button("Allow hosted journal") {
                let code = ticket
                ticket = ""
                Task { await model.connectHosted(ticket: code, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This moves all journal data, including food, weight, routines, profiles, cycle context and notes, to Calorie’s encrypted hosted storage. Approve ChatGPT access with your existing Calorie scopes. Close Calorie on every other device until setup finishes, and update older app versions before using them again. The private iCloud journal becomes a read-only recovery copy after activation.")
        }
        .confirmationDialog("Cancel hosted setup?", isPresented: $showCancel) {
            Button("Cancel migration", role: .destructive) { Task { await model.cancelHostedSetup(confirmed: true) } }
            Button("Continue setup", role: .cancel) {}
        } message: {
            Text("The staged hosted copy is removed only after Calorie verifies it was never activated. Your original journal will remain available.")
        }
        .confirmationDialog("Reset this device’s hosted key?", isPresented: $showResetKey) {
            Button("Reset device key", role: .destructive) { Task { await model.resetHostedKeyForRecovery(confirmed: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes this device’s signing key for recovery. Your journal, staged changes and source lock remain. Request a new hosted setup or recovery code from ChatGPT to reconnect.")
        }
        .confirmationDialog("Disconnect this device?", isPresented: $showDisconnect) {
            Button("Disconnect device", role: .destructive) { Task { await model.disconnectHostedDevice(confirmed: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device’s access is revoked. Its local journal and pending changes are preserved. Authorized ChatGPT access and the hosted journal remain active.")
        }
        .confirmationDialog("A journal record changed elsewhere", isPresented: $showConflict) {
            Button("Use my version of conflicting records") { Task { await model.resolveHostedConflict(keepLocal: true, confirmed: true) } }
                .disabled(model.hostedBusy || model.isSyncing || model.isSaving)
            Button("Use hosted journal", role: .destructive) { Task { await model.resolveHostedConflict(keepLocal: false, confirmed: true) } }
                .disabled(model.hostedBusy || model.isSyncing || model.isSaving)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Export your journal and pending edits first if you want a backup. Choose whether to replace the conflicting records with your local versions or discard all pending edits and use the hosted journal.")
        }
    }
}

private struct HostedErasureFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = contents
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
