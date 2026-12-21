import SwiftUI

struct CalorieMCPEnrollmentFields: View {
    @Binding var code: String
    let buttonTitle: String
    let identifier: String
    let isBusy: Bool
    let connect: () -> Void

    static func normalize(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func enroll(code: String, isDemo: Bool, validate: () async throws -> Void,
                       connect: (String) async -> Bool) async -> Bool {
        guard !isDemo else { return false }
        do {
            try await validate()
            return await connect(normalize(code))
        } catch {
            // The caller's AppModel publishes a journal-access notice.
            return false
        }
    }

    private var canConnect: Bool {
        let normalized = Self.normalize(code)
        return normalized.utf8.count == 64 && normalized.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        } && !isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enrollment code").font(CalorieType.caption.weight(.semibold)).accessibilityHidden(true)
            SecureField("Enrollment code", text: $code, prompt: Text("Paste code").foregroundStyle(.secondary))
                .font(CalorieType.callout).padding(.horizontal, 12).frame(minHeight: 48)
                .background(CaloriePalette.paper, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(CaloriePalette.surfaceStrong))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("\(identifier).code")
            Button(buttonTitle, action: connect)
                .buttonStyle(BotanicalButtonStyle()).disabled(!canConnect).opacity(canConnect ? 1 : 0.5)
                .accessibilityIdentifier("\(identifier).connect")
        }
    }
}
