import AuthenticationServices
import XCTest

@testable import Calorie

@MainActor
final class CalorieAccountAccessTests: XCTestCase {
    func testTemporaryKeychainFailureWaitsForFreshVerificationAndHonorsRevocation() async {
        let store = TestCredentialStore()
        store.saved = .init(user: "owner", authorized: true)
        let access = CalorieAccountAccess(credentials: store) { _ in .authorized }
        await access.refresh()
        store.unavailable = true
        await access.refresh()
        XCTAssertEqual(access.state, .waitingForUnlock)
        store.unavailable = false
        await access.refresh()
        XCTAssertEqual(access.state, .authorized)
        access.revoke()
        await access.refresh()
        XCTAssertEqual(access.state, .locked)
    }

    func testFirstLaunchRequiresAppleSignIn() async {
        let store = TestCredentialStore()
        let access = CalorieAccountAccess(credentials: store) { _ in .authorized }
        await access.refresh()
        XCTAssertEqual(access.state, .locked)

        access.authorize(user: "owner")
        XCTAssertEqual(access.state, .authorized)
        XCTAssertEqual(store.saved?.user, "owner")
    }

    func testPreviouslyAuthorizedOwnerCanOpenOffline() async {
        let store = TestCredentialStore()
        store.saved = .init(user: "owner", authorized: true)
        let access = CalorieAccountAccess(credentials: store) { _ in
            throw URLError(.notConnectedToInternet)
        }
        await access.refresh()
        XCTAssertEqual(access.state, .authorized)
    }

    func testRevocationPersistsAndADifferentAppleAccountCannotOpenTheJournal() async {
        let store = TestCredentialStore()
        store.saved = .init(user: "owner", authorized: true)
        let access = CalorieAccountAccess(credentials: store) { _ in .revoked }
        await access.refresh()
        XCTAssertEqual(access.state, .locked)
        XCTAssertEqual(store.saved, .init(user: "owner", authorized: false))

        let reopened = CalorieAccountAccess(credentials: store) { _ in .authorized }
        await reopened.refresh()
        XCTAssertEqual(reopened.state, .locked)
        reopened.authorize(user: "other")
        XCTAssertEqual(reopened.state, .locked)
        XCTAssertEqual(store.saved?.user, "owner")
        reopened.authorize(user: "owner")
        XCTAssertEqual(reopened.state, .authorized)
    }

    func testFailedKeychainSaveKeepsTheJournalLocked() async {
        let store = TestCredentialStore()
        store.failSave = true
        let access = CalorieAccountAccess(credentials: store) { _ in .authorized }

        await access.refresh()
        access.authorize(user: "owner")
        XCTAssertEqual(access.state, .locked)
        XCTAssertNil(store.saved)
    }
}

@MainActor
private final class TestCredentialStore: CalorieCredentialStoring {
    var saved: CalorieCredential?
    var failSave = false

    var unavailable = false
    func read() throws -> CalorieCredential? {
        if unavailable { throw CalorieCredentialError.temporarilyUnavailable }
        return saved
    }

    func save(_ credential: CalorieCredential) throws {
        if failSave { throw CocoaError(.fileWriteUnknown) }
        saved = credential
    }
}
