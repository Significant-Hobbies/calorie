import AuthenticationServices
import Observation
import Security
import SwiftUI

@MainActor
@Observable
final class CalorieAccountAccess {
    enum State: Equatable {
        case checking
        case waitingForUnlock
        case locked
        case authorized
    }

    private(set) var state = State.checking
    private(set) var journalOwner: String?
    private(set) var message: String?
    private let credentials: any CalorieCredentialStoring
    private let credentialState: (String) async throws -> ASAuthorizationAppleIDProvider.CredentialState
    private var revision = UUID()
    private var requiresNewSignIn = false

    init(
        credentials: any CalorieCredentialStoring = CalorieKeychain(),
        credentialState: @escaping (String) async throws -> ASAuthorizationAppleIDProvider.CredentialState = {
            try await ASAuthorizationAppleIDProvider().credentialState(forUserID: $0)
        }
    ) {
        self.credentials = credentials
        self.credentialState = credentialState
    }

    func refresh() async {
        guard !requiresNewSignIn else { return }
        let check = UUID()
        revision = check
        do {
            guard let saved = try credentials.read(), saved.authorized else {
                state = .locked
                return
            }
            journalOwner = saved.user
            do {
                let current = try await credentialState(saved.user)
                guard revision == check else { return }
                if current == .authorized {
                    state = .authorized
                    message = nil
                } else {
                    revoke()
                }
            } catch {
                guard revision == check else { return }
                // A previously verified sign-in remains usable offline.
                state = .authorized
            }
        } catch CalorieCredentialError.temporarilyUnavailable {
            state = .waitingForUnlock
        } catch {
            state = .locked
            message = "Couldn’t check your sign-in. Try continuing with Apple."
        }
    }

    func showSignInAfterUnlockFailure() {
        guard state == .waitingForUnlock else { return }
        revision = UUID()
        state = .locked
        message = "Unlock this device to continue with your existing account."
    }

    func complete(_ result: Result<ASAuthorization, any Error>) {
        switch result {
        case let .success(authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
                message = "Couldn’t verify your Apple Account. Try again."
                return
            }
            authorize(user: credential.user)
        case let .failure(error):
            if (error as? ASAuthorizationError)?.code != .canceled {
                message = "Couldn’t complete Apple sign-in. Try again."
            }
        }
    }

    func authorize(user: String) {
        revision = UUID()
        guard !user.isEmpty else {
            message = "Couldn’t verify your Apple Account. Try again."
            return
        }
        do {
            if let saved = try credentials.read(), saved.user != user {
                state = .locked
                message = "Use the Apple Account already connected to this journal."
                return
            }
            try credentials.save(.init(user: user, authorized: true))
            journalOwner = user
            requiresNewSignIn = false
            state = .authorized
            message = nil
        } catch {
            state = .locked
            message = "Couldn’t save your sign-in. Try again."
        }
    }

    func revoke() {
        journalOwner = nil
        requiresNewSignIn = true
        revision = UUID()
        state = .locked
        message = "Sign in again to open your journal."
        do {
            if let saved = try credentials.read() {
                try credentials.save(.init(user: saved.user, authorized: false))
            }
        } catch {
            message = "Couldn’t update your sign-in. Try again after unlocking this iPhone."
        }
    }
}

enum CalorieCredentialError: Error { case temporarilyUnavailable }

struct CalorieCredential: Codable, Equatable {
    let user: String
    let authorized: Bool
}

@MainActor
protocol CalorieCredentialStoring {
    func read() throws -> CalorieCredential?
    func save(_ credential: CalorieCredential) throws
}

struct CalorieKeychain: CalorieCredentialStoring {
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.significanthobbies.calorie.apple-account",
            kSecAttrAccount as String: "journal-owner"
        ]
    }

    func read() throws -> CalorieCredential? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecInteractionNotAllowed || status == errSecNotAvailable {
            throw CalorieCredentialError.temporarilyUnavailable
        }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainError(status: status)
        }
        return try JSONDecoder().decode(CalorieCredential.self, from: data)
    }

    func save(_ credential: CalorieCredential) throws {
        let data = try JSONEncoder().encode(credential)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private struct KeychainError: Error { let status: OSStatus }
}

struct CalorieSignInView: View {
    @Environment(\.colorScheme) private var colorScheme
    let access: CalorieAccountAccess

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                botanicalHeader("Your food journal", subtitle: "Sign in to open Calorie. Your journal syncs privately with iCloud.")
                SignInWithAppleButton(.continue) { _ in
                } onCompletion: { result in
                    access.complete(result)
                }
                .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
                .frame(height: 48)
                .accessibilityIdentifier("account-sign-in-with-apple")

                if let message = access.message {
                    Text(message)
                        .font(CalorieType.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("apple-sign-in-status")
                }
            }
            .frame(maxWidth: 400)
            .padding(.horizontal, 24)
            .padding(.top, 40)
            .frame(maxWidth: .infinity)
        }
        .botanicalBackground()
    }
}
