import Foundation
import CryptoKit
import PDFKit
import Vision

struct LabReading: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var label = ""
    var result = ""
    var unit = ""
    var range = ""
    var specimen = ""
    var method = ""
    var flag = ""
    var sourceCollection: Date?
    var sourceReported: Date?
    var page = 1
    var verified = false
    var unitless: Bool?

    var marker: String {
        let key = label.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        switch key {
        case "serum ferritin", "ferritin serum", "ferritin": return "Ferritin"
        case "hba1c", "hb a1c", "glycated hemoglobin", "glycosylated haemoglobin", "glycosylated hemoglobin hba1c", "glycosylated haemoglobin hba1c": return "HbA1c"
        case "lp a", "lipoprotein a": return "Lp(a)"
        case "t4 free", "free t4", "ft4": return "Free T4"
        case "t3 free", "free t3", "ft3": return "Free T3"
        default: return label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var comparableKey: [String] {
        [marker.lowercased(), unit.trimmingCharacters(in: .whitespaces), specimen.lowercased(), method.lowercased()]
    }

    var display: String { [result, unit].filter { !$0.isEmpty }.joined(separator: " ") }
    var exact: Double? {
        guard let value = Double(result.trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
        return value
    }

    var interval: ClosedRange<Double>? {
        guard let pair = range.wholeMatch(of: #/^\s*(-?\d+(?:\.\d+)?)\s*[-–]\s*(-?\d+(?:\.\d+)?)\s*$/#),
              let low = Double(pair.1), let high = Double(pair.2), low.isFinite, high.isFinite, low < high else { return nil }
        return low...high
    }

    func delta(from previous: Self) -> Double? {
        guard comparableKey == previous.comparableKey, !unit.isEmpty,
              let a = exact, let b = previous.exact else { return nil }
        return a - b
    }

    var unitConfirmed: Bool { !unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || unitless == true }

    var complete: Bool {
        verified && !marker.isEmpty && !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (exact == nil || unitConfirmed) && page > 0
    }
}

struct LabReport: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var version = 0
    var patient = ""
    var lab = ""
    var accession = ""
    var collected = Date.now
    var timed = false
    var zone = TimeZone.current.identifier
    var confirmed = false
    var sourceHash: String?
    var sourceType: String?
    var pages: [String] = []
    var rows: [LabReading] = []
    var shared: Bool?
    var columns = [0, 1, 2, 3]

    var person: String { patient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    var ready: Bool {
        !patient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !lab.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !rows.isEmpty && rows.allSatisfy { $0.complete && (shared == true || $0.page <= max(1, pages.count)) }
    }

    var dateLabel: String {
        var format = Date.FormatStyle(date: .abbreviated, time: timed ? .shortened : .omitted)
        format.timeZone = TimeZone(identifier: zone) ?? .current
        return collected.formatted(format)
    }

    func overlaps(_ other: Self) -> Bool {
        guard id != other.id, person == other.person, other.confirmed, lab.lowercased() == other.lab.lowercased() else { return false }
        if !accession.isEmpty, !other.accession.isEmpty { return accession == other.accession }
        var calendar = Calendar.current
        calendar.timeZone = TimeZone(identifier: zone) ?? .current
        guard calendar.isDate(collected, inSameDayAs: other.collected) else { return false }
        if timed && other.timed && abs(collected.timeIntervalSince(other.collected)) >= 60 { return false }
        return rows.contains { row in other.rows.contains { $0.comparableKey == row.comparableKey } }
    }

    var csv: String {
        func quote(_ value: String) -> String {
            let first = value.trimmingCharacters(in: .whitespacesAndNewlines).first
            let escape = first.map { "=+-@".contains($0) } == true && Double(value) == nil
            return "\"" + (escape ? "'" : "") + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var lines = ["Report,Version,Lab,Collection,Zone,Marker,Value,Unit,Range,Specimen,Method,Flag,Page,SourceCollectionUTC,SourceReportedUTC"]
        for row in rows {
            let fields = [id.uuidString, String(version), lab, dateLabel, zone, row.label, row.result,
                          row.unit, row.range, row.specimen, row.method, row.flag, String(row.page), row.sourceCollection?.ISO8601Format() ?? "", row.sourceReported?.ISO8601Format() ?? ""]
            lines.append(fields.map(quote).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n")
    }
}

enum LabImport {
    static func csvRecords(_ line: String, headerOnly: Bool = false) -> [[String]] {
        var rows: [[String]] = []
        var values: [String] = []
        var field = ""
        func finishRow() {
            if !values.isEmpty || !field.isEmpty { rows.append(values + [field]) }
            values = []
            field = ""
        }
        var quoted = false
        var chars = line.makeIterator()
        var current = chars.next()
        while let character = current {
            current = chars.next()
            if character == "\"" {
                if quoted && current == "\"" { field.append("\""); current = chars.next() }
                else { quoted.toggle() }
            } else if character.isNewline && !quoted {
                finishRow()
                if headerOnly && !rows.isEmpty { return rows }
            } else if character == "," && !quoted {
                values.append(field)
                field = ""
            } else { field.append(character) }
        }
        finishRow()
        return rows
    }

    static func mapCSV(_ text: String, columns: [Int]) -> [LabReading] {
        csvRecords(text).dropFirst().map { fields in
            func value(_ i: Int) -> String { fields.indices.contains(columns[i]) ? fields[columns[i]] : "" }
            return LabReading(label: value(0), result: value(1), unit: value(2), range: value(3))
        }
    }

    static func candidates(_ pages: [String]) -> [LabReading] {
        let pattern = #/^(.+?)\s+([<>≤≥]=?\s*[-+]?\d+(?:\.\d+)?|[-+]?\d+(?:\.\d+)?)\s+([a-zA-Z%μµ/0-9^.]+)(?:\s+(.+))?$/#
        let detailed = pages.contains { $0.contains("Test Name Result Unit Bio.") }
        var result: [LabReading] = []
        for (index, text) in pages.enumerated() {
            // Detail tables carry the lab's interval and method. Summary pages
            // and unmatched lines remain available in full in source review.
            var inside = !detailed
            for line in text.split(whereSeparator: \.isNewline) {
                if line.contains("Test Name Result Unit Bio.") { inside = true; continue }
                guard inside else { continue }
                let clean = line.trimmingCharacters(in: .whitespaces)
                guard clean.count <= 500, let match = clean.wholeMatch(of: pattern) else { continue }
                if detailed {
                    let unit = match.3
                    guard match.1.first?.isUppercase == true || match.1.hasPrefix("pH"),
                          !match.1.contains(">"), !match.1.contains("<"), !match.1.hasSuffix(":"),
                          !match.1.lowercased().contains("risk:"),
                          unit.contains("/") || ["%", "pg", "f", "fl", "ratio"].contains(unit.lowercased()) else { continue }
                }
                var row = LabReading(label: String(match.1), result: String(match.2), unit: String(match.3),
                                     range: match.4.map(String.init) ?? "", page: index + 1)
                if detailed {
                    let interval = #/^([<>≤≥]?\s*[-+]?\d+(?:\.\d+)?(?:\s*[-–]\s*[-+]?\d+(?:\.\d+)?)?)\s+(.+)$/#
                    if let range = row.range.wholeMatch(of: interval) {
                        row.range = String(range.1)
                        row.method = String(range.2)
                    }
                }
                if !result.contains(where: { $0.comparableKey == row.comparableKey && $0.result == row.result && $0.range == row.range }) {
                    result.append(row)
                }
            }
        }
        return result
    }

    static func extract(_ data: Data, type: String) throws -> LabReport {
        var draft = LabReport()
        draft.sourceHash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        draft.sourceType = type
        if type == "csv" {
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
            let count = csvRecords(text, headerOnly: true).first?.count ?? 0
            draft.columns = draft.columns.map { $0 < count ? $0 : -1 }
            draft.pages = [text]
            draft.rows = mapCSV(text, columns: draft.columns)
            return draft
        }
        if type == "pdf" {
            guard let pdf = PDFDocument(data: data), !pdf.isLocked, (1...100).contains(pdf.pageCount) else { throw CocoaError(.fileReadCorruptFile) }
            for i in 0..<pdf.pageCount {
                try Task.checkCancellation()
                guard let page = pdf.page(at: i) else { throw CocoaError(.fileReadCorruptFile) }
                let text = page.string ?? ""
                if text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 40 {
                    draft.pages.append(text)
                } else {
                    let image = page.thumbnail(of: CGSize(width: 1650, height: 2300), for: .mediaBox)
                    guard let cg = image.cgImage else { throw CocoaError(.fileReadCorruptFile) }
                    draft.pages.append(try recognize(VNImageRequestHandler(cgImage: cg)))
                }
            }
        } else {
            draft.pages = [try recognize(VNImageRequestHandler(data: data))]
        }
        draft.rows = candidates(draft.pages)
        applyLabMetadata(to: &draft)
        return draft
    }

    static func applyLabMetadata(to draft: inout LabReport) {
        if draft.pages.contains(where: { $0.localizedCaseInsensitiveContains("Tata 1mg") }) {
            draft.lab = "Tata 1mg"
            let collection = #/Collection Date\s*:\s*(\d{1,2}\/[A-Za-z]{3}\/\d{4}\s+\d{1,2}:\d{2}\s*[AP]M)/#
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Kolkata")
            formatter.dateFormat = "d/MMM/yyyy h:mma"
            let reported = #/Report Date\s*:\s*(\d{1,2}\/[A-Za-z]{3}\/\d{4}\s+\d{1,2}:\d{2}\s*[AP]M)/#
            let collectedByPage = draft.pages.map { text in
                text.firstMatch(of: collection).flatMap { formatter.date(from: String($0.1)) }
            }
            let reportedByPage = draft.pages.map { text in
                text.firstMatch(of: reported).flatMap { formatter.date(from: String($0.1)) }
            }
            for index in draft.rows.indices {
                let page = draft.rows[index].page - 1
                guard collectedByPage.indices.contains(page) else { continue }
                draft.rows[index].sourceCollection = collectedByPage[page]
                draft.rows[index].sourceReported = reportedByPage[page]
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = formatter.timeZone
            let dates = Set(collectedByPage.compactMap { $0 })
            let days = Set(dates.map { calendar.startOfDay(for: $0) })
            if days.count == 1, let day = days.first {
                draft.zone = "Asia/Kolkata"
                draft.timed = dates.count == 1
                draft.collected = draft.timed ? (dates.first ?? day) : day
            }
        }
    }

    private static func recognize(_ handler: VNImageRequestHandler) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try handler.perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
    }
}

// Keep lab originals and drafts outside journal exports, CloudKit and MCP.
actor LabArchive {
    private let root: URL
    init(owner: String, base: URL = .applicationSupportDirectory) {
        let folder = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        root = base.appending(path: "Health", directoryHint: .isDirectory).appending(path: folder, directoryHint: .isDirectory)
    }

    private func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }
    private func file(_ id: UUID) -> URL { folder(id).appending(path: "report.json") }

    private func prepare() throws {
        var location = root
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
    }

    func pinned() throws -> Set<String> {
        try prepare()
        let url = root.appending(path: "pinned.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: url))
    }

    func togglePin(_ marker: String) throws -> Set<String> {
        var values = try pinned()
        if !values.insert(marker).inserted { values.remove(marker) }
        try JSONEncoder().encode(values).write(to: root.appending(path: "pinned.json"), options: [.atomic, .completeFileProtection])
        return values
    }

    private(set) var unreadableCount = 0

    func list() throws -> [LabReport] {
        unreadableCount = 0
        try prepare()
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .compactMap { url -> LabReport? in
                guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
                do {
                    let data = try Data(contentsOf: file(id))
                    let report = try JSONDecoder().decode(LabReport.self, from: data)
                    guard report.id == id, report.columns.count == 4,
                          Set(report.rows.map(\.id)).count == report.rows.count,
                          !report.confirmed || report.ready else { throw CocoaError(.fileReadCorruptFile) }
                    return report
                } catch CocoaError.fileReadNoPermission {
                    throw CocoaError(.fileReadNoPermission)
                } catch {
                    unreadableCount += 1
                    return nil
                }
            }.sorted { $0.collected > $1.collected }
    }

    func original(_ report: LabReport) -> URL? {
        guard let type = report.sourceType, ["pdf","csv","jpg","png","heic","heif","tiff","gif","webp","bmp","avif"].contains(type) else { return nil }
        return folder(report.id).appending(path: "original." + type)
    }

    func stage(_ url: URL) throws -> LabReport {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let type = url.pathExtension.lowercased()
        guard ["pdf","csv","jpg","jpeg","png","heic"].contains(type),
              (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 30_000_000 else { throw CocoaError(.fileReadUnsupportedScheme) }
        return try stage(Data(contentsOf: url), type: type == "jpeg" ? "jpg" : type)
    }

    func stage(_ data: Data, type: String) throws -> LabReport {
        guard data.count <= 30_000_000 else { throw CocoaError(.fileReadTooLarge) }
        let report = try LabImport.extract(data, type: type)
        guard !(try list()).contains(where: { $0.sourceHash == report.sourceHash }) else { throw LabIssue.duplicate }
        try FileManager.default.createDirectory(at: folder(report.id), withIntermediateDirectories: false)
        do {
            guard let url = original(report) else { throw CocoaError(.fileReadUnsupportedScheme) }
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return try save(report)
        } catch {
            try? FileManager.default.removeItem(at: folder(report.id))
            throw error
        }
    }

    func save(_ draft: LabReport) throws -> LabReport {
        try prepare()
        let url = file(draft.id)
        if draft.version == 0 {
            guard !FileManager.default.fileExists(atPath: url.path) else { throw LabIssue.stale }
            try FileManager.default.createDirectory(at: folder(draft.id), withIntermediateDirectories: true)
        } else {
            let previous = try JSONDecoder().decode(LabReport.self, from: Data(contentsOf: url))
            guard previous.version == draft.version, previous.confirmed == false || draft.confirmed else { throw LabIssue.stale }
            if previous.confirmed {
                try Data(contentsOf: url).write(to: folder(draft.id).appending(path: "revision-\(previous.version).json"), options: [.atomic, .completeFileProtection])
            }
        }
        guard !draft.confirmed || draft.ready else { throw LabIssue.incomplete }
        var result = draft
        result.version += 1
        try JSONEncoder().encode(result).write(to: url, options: [.atomic, .completeFileProtection])
        return result
    }

    func delete(_ report: LabReport) throws {
        let current = try JSONDecoder().decode(LabReport.self, from: Data(contentsOf: file(report.id)))
        guard current.version == report.version else { throw LabIssue.stale }
        let other = try list().filter { $0.id != report.id && $0.confirmed }
        let remaining = Set(other.flatMap { $0.rows.map(\.marker) })
        let kept = try pinned().intersection(remaining)
        try JSONEncoder().encode(kept).write(to: root.appending(path: "pinned.json"), options: [.atomic, .completeFileProtection])
        try FileManager.default.removeItem(at: folder(report.id))
    }
}

enum LabIssue: Error { case duplicate, stale, incomplete }

// Only structured, explicitly shared results enter the hosted journal.
// Local files, extracted page text and unconfirmed rows never cross this boundary.
struct HealthAccess: Codable, Equatable {
    static let key = "00000000-0000-4000-8000-000000000099"
    var recordType = "healthAccess"
    var id = HealthAccess.key
    var consentRevision: Int64
    var reports = false
    var workouts = false
}

struct SharedLab: Codable {
    var recordType = "labReport"
    var id: UUID
    var patient: String
    var lab: String
    var accession: String
    var collected: Date
    var timed: Bool
    var zone: String
    var sourceHash: String?
    var rows: [LabReading]

    init(_ report: LabReport) throws {
        guard report.confirmed, report.ready, report.rows.count <= 500,
              Set(report.rows.map(\.id)).count == report.rows.count else { throw LabIssue.incomplete }
        id = report.id
        patient = report.patient
        lab = report.lab
        accession = report.accession
        collected = report.collected
        timed = report.timed
        zone = report.zone
        sourceHash = report.sourceHash
        rows = report.rows
        try validate()
    }

    func validate() throws {
        let fields = [patient, lab, accession] + rows.flatMap {
            [$0.label, $0.result, $0.unit, $0.range, $0.specimen, $0.method, $0.flag]
        }
        guard fields.allSatisfy({ $0.utf16.count <= 200 }),
              rows.allSatisfy({ $0.complete && $0.page <= 10000 && $0.unitConfirmed }),
              recordType == "labReport", !rows.isEmpty, Set(rows.map(\.id)).count == rows.count else {
            throw LabIssue.incomplete
        }
    }

    func report(version: Int, original: LabReport?) -> LabReport {
        var result = LabReport(id: id, version: version, patient: patient, lab: lab, accession: accession,
                               collected: collected, timed: timed, zone: zone, confirmed: true,
                               sourceHash: sourceHash, rows: rows)
        result.shared = true
        if let sourceHash, original?.sourceHash == sourceHash {
            result.sourceType = original?.sourceType
            result.pages = original?.pages ?? []
        }
        return result
    }
}
