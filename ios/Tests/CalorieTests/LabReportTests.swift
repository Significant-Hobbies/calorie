import XCTest
import UIKit
@testable import Calorie

@MainActor
final class LabReportTests: XCTestCase {
    func testDetailedTablesPreferOriginalAndPreserveMultipleDrawTimes() throws {
        let pages = [
            "Tata 1mg\nDoctor Summary\nFerritin 57.2 ng/mL 20 - 250",
            "Collection Date : 10/Jun/2024 7:45AM\nTest Name Result Unit Bio. Ref. Interval Method\nFerritin 57.2 ng/mL 20-250 CLIA\nGlycosylated Hemoglobin (HbA1c) 5.4 % 4-5.6 HPLC",
            "Collection Date : 10/Jun/2024 8:15AM\nTest Name Result Unit Bio. Ref. Interval Method\nLipoprotein(a) < 12.0 mg/dL <30 Latex"
        ]
        var report = LabReport(pages: pages, rows: LabImport.candidates(pages))
        LabImport.applyLabMetadata(to: &report)
        XCTAssertEqual(report.rows.map(\.marker), ["Ferritin", "HbA1c", "Lp(a)"])
        XCTAssertEqual(report.rows.first?.page, 2)
        XCTAssertEqual(report.rows.first?.range, "20-250")
        XCTAssertEqual(report.rows.first?.method, "CLIA")
        XCTAssertEqual(report.rows.last?.result, "< 12.0")
        XCTAssertNil(report.rows.last?.exact)
        XCTAssertFalse(report.timed)
        XCTAssertEqual(Set(report.rows.compactMap(\.sourceCollection)).count, 2)
        XCTAssertEqual(report.zone, "Asia/Kolkata")
        XCTAssertEqual(report.collected.ISO8601Format(), "2024-06-09T18:30:00Z")
    }

    func testQuotedMultilineCSVAndVerifiedUnitlessResult() throws {
        let csv = "marker,value,unit,range\r\n\"Index,\nsecond line\",2.5,,\"1-3\"\r\n"
        var readings = LabImport.mapCSV(csv, columns: [0,1,2,3])
        XCTAssertEqual(readings.count, 1)
        readings[0].verified = true
        XCTAssertFalse(readings[0].complete)
        readings[0].unitless = true
        XCTAssertTrue(readings[0].complete)
        XCTAssertNil(readings[0].delta(from: readings[0]))
        XCTAssertEqual(readings[0].interval, 1...3)
    }

    func testBoundRequiresExplicitUnitBeforeSharing() throws {
        var report = LabReport(patient: "Example", lab: "Example", confirmed: true,
                               rows: [LabReading(label: "Index", result: "<3", verified: true)])
        XCTAssertThrowsError(try SharedLab(report))
        report.rows[0].unitless = true
        XCTAssertEqual(try SharedLab(report).rows.first?.result, "<3")
    }

    func testCorruptReportLeavesOtherDraftAvailable() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let archive = LabArchive(owner: "fixture", base: base)
        let damaged = try await archive.stage(Data("name,value\nIndex,2".utf8), type: "csv")
        let good = try await archive.save(LabReport())
        let original = await archive.original(damaged)
        let folder = try XCTUnwrap(original).deletingLastPathComponent()
        try Data("invalid".utf8).write(to: folder.appending(path: "report.json"))
        let remaining = try await archive.list()
        XCTAssertEqual(remaining.map(\.id), [good.id])
        let unreadable = await archive.unreadableCount
        XCTAssertEqual(unreadable, 1)
    }

    func testBoundsAliasAndDistinctTests() throws {
        let rows = LabImport.candidates([
            "Ferritin 57.2 ng/mL 20-250\nHbA1c 5.4 %\nLp(a) <12 mg/dL\nFree T4 1.1 ng/dL",
            "Serum Ferritin 57.2 ng/mL 20-250\nIron 39 µg/dL\nT4 7.2 µg/dL"
        ])
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows[0].range, "20-250")
        XCTAssertEqual(rows[2].result, "<12")
        XCTAssertNil(rows[2].exact)
        XCTAssertNil(rows[2].delta(from: rows[2]))
        XCTAssertNotEqual(rows[3].marker, rows[5].marker)
        XCTAssertEqual(rows[5].page, 2)
        XCTAssertFalse(rows[0].complete)
        var current = rows[0]
        current.result = "42.6"
        XCTAssertEqual(try XCTUnwrap(current.delta(from: rows[0])), -14.6, accuracy: 0.0001)
        current.unit = "mg/L"
        XCTAssertNil(current.delta(from: rows[0]))
        current.result = "-2"
        XCTAssertEqual(current.exact, -2)
        current.result = ""
        XCTAssertNil(current.exact)
    }

    func testScopedDraftCorrectionAndOriginalDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = LabArchive(owner: "fixture", base: root)
        let other = LabArchive(owner: "other", base: root)
        let data = Data("unit,reading,label,range\nng/mL,42.6,\"Ferritin, serum\",20-250".utf8)
        var report = try await archive.stage(data, type: "csv")
        XCTAssertFalse(report.confirmed)
        let original = await archive.original(report)
        let url = try XCTUnwrap(original)
        XCTAssertEqual(try Data(contentsOf: url), data)
        let foreign = try await other.list()
        XCTAssertTrue(foreign.isEmpty)
        do { _ = try await archive.stage(data, type: "csv"); XCTFail() } catch LabIssue.duplicate {}
        report.rows = LabImport.mapCSV(try XCTUnwrap(report.pages.first), columns: [2,1,0,3])
        XCTAssertEqual(report.rows.first?.label, "Ferritin, serum")
        report.confirmed = true
        do { _ = try await archive.save(report); XCTFail() } catch LabIssue.incomplete {}
        report.patient = "Synthetic"
        report.lab = "Example"
        report.rows[0].verified = true
        let saved = try await archive.save(report)
        XCTAssertEqual(saved.version, 2)
        var correction = saved
        correction.rows[0].result = "43"
        let revised = try await archive.save(correction)
        XCTAssertTrue(revised.csv.contains("\"43\""))
        do { try await archive.delete(saved); XCTFail() } catch LabIssue.stale {}
        try await archive.delete(revised)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let remaining = try await archive.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testEmbeddedPDFKeepsUnknownRowsAndPageNumbers() throws {
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 500, height: 600)).pdfData { context in
            for line in ["Serum ferritin 57.2 ng/mL 20-250", "HbA1c 5.4 %"] {
                context.beginPage()
                ("Unknown observation, review this handwritten measurement" as NSString).draw(at: CGPoint(x: 20, y: 40), withAttributes: nil)
                (line as NSString).draw(at: CGPoint(x: 20, y: 70), withAttributes: nil)
            }
        }
        let draft = try LabImport.extract(pdf, type: "pdf")
        XCTAssertEqual(draft.pages.count, 2)
        XCTAssertTrue(draft.pages[0].contains("Unknown observation"))
        XCTAssertEqual(draft.rows.last?.page, 2)
        XCTAssertFalse(draft.confirmed)
    }
}
