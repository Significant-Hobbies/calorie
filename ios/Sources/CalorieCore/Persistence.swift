import Foundation

public actor CalorieStore {
    public nonisolated let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.fileURL = base.appending(path: "Calorie", directoryHint: .isDirectory)
                .appending(path: "journal-v1.json")
        }
    }

    public func load() throws -> CalorieDocument { try loadEnvelope().document }

    public func loadEnvelope() throws -> CalorieJournalEnvelope {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return CalorieJournalEnvelope(document: .starter) }
        let data = try Data(contentsOf: fileURL)
        // Check the explicit envelope key first. A corrupt hosted envelope
        // must never be interpreted as a local-only legacy document.
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let envelope: CalorieJournalEnvelope
        if root?["document"] != nil {
            envelope = try Self.decoder.decode(CalorieJournalEnvelope.self, from: data)
        } else {
            envelope = CalorieJournalEnvelope(document: try Self.decoder.decode(CalorieDocument.self, from: data))
        }
        if let hosted = envelope.hosted, !hosted.isValid { throw CocoaError(.fileReadCorruptFile) }
        guard envelope.document.schemaVersion == 1 else { throw CalorieError.unsupportedSchema(envelope.document.schemaVersion) }
        try validateWorkouts(envelope.document)
        return envelope
    }

    public func save(_ document: CalorieDocument) throws {
        guard try loadEnvelope().hosted == nil else { throw CocoaError(.fileWriteNoPermission) }
        try write(Self.encoder.encode(document))
    }

    /// The local document, hosted authority, feed cursor, exact durable request
    /// and conflicts become visible through one atomic file replacement.
    public func saveEnvelope(_ envelope: CalorieJournalEnvelope) throws {
        if let hosted = envelope.hosted, !hosted.isValid { throw CocoaError(.fileWriteInvalidFileName) }
        if envelope.hosted == nil {
            try write(Self.encoder.encode(envelope.document))
        } else {
            var directory = fileURL.deletingLastPathComponent()
            if directory.lastPathComponent == "Calorie" {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try directory.setResourceValues(values)
            }
            try write(Self.encoder.encode(envelope))
        }
    }

    private func write(_ data: Data) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    public func export(_ document: CalorieDocument) throws -> Data { try Self.encoder.encode(document) }

    public func previewImport(_ data: Data) throws -> CalorieDocument {
        let document = try Self.decoder.decode(CalorieDocument.self, from: data)
        guard document.schemaVersion == 1 else { throw CalorieError.unsupportedSchema(document.schemaVersion) }
        try validateWorkouts(document)
        return document
    }

    private func validateWorkouts(_ document: CalorieDocument) throws {
        guard Set(document.training.map(\.id)).count == document.training.count,
              document.training.allSatisfy(\.isValid) else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// Explicit user-confirmed recovery of a legacy local document can replace an
    /// unreadable legacy file. A readable hosted envelope remains protected.
    /// The app independently checks the remote authority fence before recovery.
    public func replace(with document: CalorieDocument) throws {
        if let existing = try? loadEnvelope(), existing.hosted != nil { throw CocoaError(.fileWriteNoPermission) }
        try write(Self.encoder.encode(document))
    }

    public func reset() throws {
        guard try loadEnvelope().hosted == nil else { throw CocoaError(.fileWriteNoPermission) }
        if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
