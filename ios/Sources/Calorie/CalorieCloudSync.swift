import CloudKit
import CryptoKit
import Foundation
import PersonalSyncKit

/// The Apple sign-in identifier opens the local journal. CloudKit supplies its
/// own owner identifier for the private database that may receive that journal.
actor CalorieCloudOwner {
    enum AccessError: LocalizedError {
        case confirmationRequired
        case differentAccount
        case noAccount

        var errorDescription: String? {
            switch self {
            case .confirmationRequired:
                "Confirm which iCloud account should sync your existing journal."
            case .differentAccount:
                "Switch to the Apple Account that was used to sync this journal."
            case .noAccount:
                "Sign in to iCloud in iPhone Settings to sync your journal."
            }
        }
    }

    private let fileURL: URL
    private let currentOwner: @Sendable () async throws -> String

    init(fileURL: URL, currentOwner: @escaping @Sendable () async throws -> String) {
        self.fileURL = fileURL
        self.currentOwner = currentOwner
    }

    nonisolated static func fingerprint(for owner: String) -> String {
        SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    func prepare(mayBind: Bool, expectedFingerprint: String? = nil) async throws -> String {
        if !FileManager.default.fileExists(atPath: fileURL.path), !mayBind {
            throw AccessError.confirmationRequired
        }
        let owner = try await currentOwner()
        let fingerprint = Self.fingerprint(for: owner)
        if let expectedFingerprint, fingerprint != expectedFingerprint {
            throw AccessError.differentAccount
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard try Data(contentsOf: fileURL) == Data(owner.utf8) else {
                throw AccessError.differentAccount
            }
        } else {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(owner.utf8).write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        }
        return fingerprint
    }
}

struct CalorieCloudTransport: MirrorTransport {
    let base: any MirrorTransport
    let owner: CalorieCloudOwner
    var fence: CalorieHostedCloudFence? = nil
    var id: String { base.id }

    func availability() async -> MirrorAvailability { await base.availability() }

    func beginSynchronization() async throws -> any MirrorTransport {
        try await validateSynchronization()
        try await fence?.requireSourceWritable()
        return CalorieCloudTransport(base: try await base.beginSynchronization(), owner: owner, fence: fence)
    }

    func validateSynchronization() async throws {
        try await owner.prepare(mayBind: false)
        try await base.validateSynchronization()
    }

    func pull(since token: Data?) async throws -> MirrorPullPage {
        try await validateSynchronization()
        try await fence?.requireSourceWritable()
        let page = try await base.pull(since: token)
        try await validateSynchronization()
        try await fence?.requireSourceWritable()
        return page
    }

    func push(_ records: [MirrorRecord]) async throws {
        try await validateSynchronization()
        try await fence?.requireSourceWritable()
        try await base.push(records)
    }
}

struct CalorieCloudSync {
    let runtime: MirrorRuntime
    let owner: CalorieCloudOwner
    let hostedFence: CalorieHostedCloudFence

    init(directory: URL) {
        let identifier = "iCloud.com.significanthobbies.calorie"
        let container = CKContainer(identifier: identifier)
        let owner = CalorieCloudOwner(fileURL: directory.appending(path: "icloud-owner-v1")) {
            guard try await container.accountStatus() == .available else {
                throw CalorieCloudOwner.AccessError.noAccount
            }
            return try await container.userRecordID().recordName
        }
        self.owner = owner
        let fence = CalorieHostedCloudFence(container: container, owner: owner)
        hostedFence = fence
        runtime = MirrorRuntime(
            transports: [CalorieCloudTransport(
                base: CloudKitMirrorTransport(containerIdentifier: identifier),
                owner: owner,
                fence: fence
            )],
            // Keep the existing zone, record schema, and local tombstone ledger.
            store: MirrorBookkeepingStore(fileURL: directory.appending(path: "mirror-sync.json"))
        )
    }
}
