import CalorieCore
import SwiftUI
import Charts
import PhotosUI
import PDFKit

@MainActor @Observable
final class HealthLibrary {
    let archive: LabArchive
    private var local: [LabReport] = []
    var reports: [LabReport] = []
    var retained: [LabReport] = []
    weak var model: AppModel?

    func refreshShared() {
        do {
            let hosted = HostedHealth(model?.hostedState)
            reports = try hosted?.merged(local) ?? local
            let visible = Set(reports.map(\.id))
            retained = local.filter { !visible.contains($0.id) }
        } catch { self.error = "Couldn’t read shared results. Sync again before editing." }
    }

    func send(_ report: LabReport, delete: Bool = false) async throws {
        guard let model, let hosted = HostedHealth(model.hostedState) else { throw LabIssue.stale }
        let id = report.id.uuidString.lowercased()
        let existing = hosted.records["labReport:" + id]
        guard report.shared == true ? existing?.sequence == Int64(report.version) : existing == nil else { throw LabIssue.stale }
        let data = delete ? nil : try SharedLab(report)
        let change = try hosted.mutation(kind: "labReport", id: id, data: data)
        try await model.enqueueHealth(change, epoch: hosted.epoch, revision: hosted.revision)
    }
    var error: String?
    var importing = false
    var pins = Set<String>()

    init(owner: String) {
        #if DEBUG
            if owner == "synthetic-health-demo" {
                archive = LabArchive(owner: owner, base: .temporaryDirectory)
                return
            }
        #endif
        archive = LabArchive(owner: owner)
    }

    #if DEBUG
        func preview() async {
            guard reports.isEmpty else { return }
            for earlier in [true, false] {
                var draft = LabReport(patient: "Synthetic", lab: "Example diagnostics",
                                      collected: Date(timeIntervalSince1970: earlier ? 1741046400 : 1797724800))
                draft.rows = [
                    LabReading(label: "Ferritin", result: earlier ? "57.2" : "42.6", unit: "ng/mL", range: "20–250", verified: true),
                    LabReading(label: "HbA1c", result: "5.4", unit: "%", verified: true)
                ]
                if !earlier {
                    draft.rows.append(LabReading(label: "Free T4", result: "1.2", unit: "ng/dL", verified: true))
                    draft.rows.append(LabReading(label: "Lp(a)", result: "<12", unit: "mg/dL", verified: true))
                }
                draft.confirmed = true
                _ = try? await archive.save(draft)
            }
            await reload()
        }
    #endif

    func reload() async {
        do {
            local = try await archive.list()
            refreshShared()
            if await archive.unreadableCount > 0 {
                error = "Some reports could not be read. Their files were kept. Other reports are still available."
            }
            pins = try await archive.pinned()
        }
        catch { self.error = "Unlock your device and reopen Health to read saved reports." }
    }

    var confirmed: [LabReport] { reports.filter(\.confirmed) }

    func importResults(_ urls: [URL], photos: [PhotosPickerItem]) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        var duplicates = 0
        var failed = 0
        for url in urls {
            do { _ = try await archive.stage(url) }
            catch LabIssue.duplicate { duplicates += 1 }
            catch { failed += 1 }
        }
        for photo in photos {
            do {
                guard let data = try await photo.loadTransferable(type: Data.self),
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let uti = CGImageSourceGetType(source),
                      let ext = UTType(uti as String)?.preferredFilenameExtension else { throw LabIssue.incomplete }
                _ = try await archive.stage(data, type: ext == "jpeg" ? "jpg" : ext)
            } catch LabIssue.duplicate { duplicates += 1 }
            catch { failed += 1 }
        }
        await reload()
        if duplicates + failed > 0 {
            error = "\(duplicates) already imported. \(failed) could not be read. Use unlocked PDFs, photos or UTF-8 CSV files up to 30 MB each."
        }
    }
}

struct HealthView: View {
    @Environment(AppModel.self) private var model
    @State private var library: HealthLibrary
    @State private var picking = false
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var editing: LabReport?
    @State private var query = ""
    private let owner: String
    @State private var comparing = false

    init(owner: String) {
        self.owner = owner
        _library = State(initialValue: HealthLibrary(owner: owner))
    }

    var body: some View {
        let markers = Set(library.confirmed.flatMap { $0.rows.map(\.marker) }).sorted()
        List {
            Section {
                Menu {
                    Button("Files · PDF, CSV or image", systemImage: "folder") { picking = true }
                    Button("Photos", systemImage: "photo") { pickingPhotos = true }
                    Button("Enter manually", systemImage: "square.and.pencil") {
                        editing = LabReport(rows: [LabReading()])
                    }
                } label: {
                    Label("Add results", systemImage: "plus.circle.fill").font(.headline).frame(minHeight: 40)
                }.disabled(library.importing)
                if library.importing { ProgressView("Reading reports on this device…") }
                if library.confirmed.count >= 2 {
                    Button("Compare visits", systemImage: "rectangle.split.2x1") { comparing = true }
                }
            } footer: {
                Text("Originals stay on this device. Choose which confirmed results to sync.")
            }
            .listRowBackground(CaloriePalette.surface)
            if let hosted = HostedHealth(model.hostedState) {
                HealthPermissions(hosted: hosted, library: library)
            }
            let drafts = library.reports.filter { !$0.confirmed }
            if !drafts.isEmpty {
                Section("Review drafts") {
                    ForEach(drafts) { report in
                        Button { editing = report } label: {
                            TrainingRow(title: report.lab.isEmpty ? (report.sourceType?.uppercased() ?? "Manual entry") : report.lab,
                                        subtitle: "\(report.rows.count) rows · \(max(1, report.pages.count)) pages")
                        }.buttonStyle(.plain)
                    }
                }
                .listRowBackground(CaloriePalette.surface)
            }
            if !markers.isEmpty {
                let matches = markers.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                let pinned = matches.filter { library.pins.contains($0) }
                if !pinned.isEmpty { markerList(pinned, title: "Pinned") }
                let other = matches.filter { !library.pins.contains($0) }
                if !other.isEmpty { markerList(other, title: "Markers") }
                Section("Reports") {
                    ForEach(library.confirmed) { report in
                        Button { editing = report } label: {
                            TrainingRow(title: report.lab, subtitle: report.dateLabel + (report.shared == true ? " · Synced report" : ""))
                        }.buttonStyle(.plain)
                    }
                }.listRowBackground(CaloriePalette.surface)
            }
            if !library.retained.isEmpty {
                Section("Local copies of deleted reports") {
                    ForEach(library.retained) { report in
                        Button(report.lab) { editing = report }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .botanicalBackground()
        .searchable(text: $query, prompt: "Search markers")
        .navigationTitle("Health")
        .onChange(of: model.hostedState?.cursor) { library.refreshShared() }
        .onChange(of: model.hostedPendingCount) { library.refreshShared() }
        .onChange(of: model.hostedState?.phase) { library.refreshShared() }
        .task {
            library.model = model
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--hosted-journal-demo") { await model.load() }
            #endif
            await library.reload()
            #if DEBUG
                if owner == "synthetic-health-demo" { await library.preview() }
            #endif
        }
        .sheet(item: $editing) { draft in
            ReportReview(library: library, report: draft)
        }
        .sheet(isPresented: $comparing) { CompareVisits(reports: library.confirmed) }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.pdf, .commaSeparatedText, .jpeg, .png, .heic], allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { Task { await library.importResults(urls, photos: []) } }
            else { library.error = "The selected files could not be opened." }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: 10, matching: .images)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            Task { await library.importResults([], photos: items); photos = [] }
        }
        .alert("Health", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }

    private func markerList(_ markers: [String], title: String) -> some View {
        Section(title) {
            ForEach(markers, id: \.self) { marker in
                if let report = library.confirmed.first(where: { $0.rows.contains { $0.marker == marker } }),
                   let row = report.rows.first(where: { $0.marker == marker }) {
                    NavigationLink { MarkerHistory(library: library, marker: marker) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(marker).font(CalorieType.headline.bold())
                                Text(report.dateLabel).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(row.display).monospacedDigit()
                        }.padding(.vertical, 4)
                    }
                    .swipeActions(edge: .leading) {
                        Button(library.pins.contains(marker) ? "Unpin" : "Pin", systemImage: "pin") {
                            Task {
                                do { library.pins = try await library.archive.togglePin(marker) }
                                catch { library.error = "Couldn’t update pinned markers." }
                            }
                        }.tint(CaloriePalette.moss)
                    }
                }
            }
        }.listRowBackground(CaloriePalette.surface)
    }
}

private struct MarkerHistory: View {
    let library: HealthLibrary
    let marker: String
    @State private var editing: LabReport?
    @State private var selection: Date?

    private struct Point: Identifiable {
        let report: LabReport
        let row: LabReading
        var id: UUID { row.id }
        var date: Date { row.sourceCollection ?? report.collected }
    }

    var body: some View {
        let points = library.confirmed.flatMap { report in
            report.rows.filter { $0.marker == marker }.map { Point(report: report, row: $0) }
        }
        let ordered = points.sorted { $0.date > $1.date }
        let comparable = ordered.filter { $0.row.comparableKey == ordered.first?.row.comparableKey && $0.report.person == ordered.first?.report.person }
        let plotted = comparable.filter { $0.row.exact != nil && !$0.row.unit.isEmpty }
        List {
            if let first = comparable.first {
                Section {
                    Text(first.row.display).font(.largeTitle.bold()).monospacedDigit()
                    if let previous = comparable.first(where: { $0.report.id != first.report.id }),
                       let delta = first.row.delta(from: previous.row) {
                        Text("Previous \(previous.row.display) · \(delta.formatted(.number.sign(strategy: .always()).precision(.fractionLength(0...6)))) \(first.row.unit)")
                    }
                    if !first.row.range.isEmpty { Text("Lab range \(first.row.range)").foregroundStyle(.secondary) }
                    if plotted.count > 1 {
                        plot(plotted)
                    }
                } header: { Text("Latest · \(first.report.dateLabel)") } footer: {
                    if plotted.count > 1 {
                        Text("Dots show comparable results. Vertical bars show the lab’s range at each visit when available.")
                    }
                }.listRowBackground(CaloriePalette.surface)
            }
            Section("Source reports") {
                ForEach(points) { point in
                    Button { editing = point.report } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent(point.report.dateLabel, value: point.row.display)
                            Text([point.report.lab, "p. \(point.row.page)", point.row.range, point.row.flag].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                }
            }.listRowBackground(CaloriePalette.surface)
        }.scrollContentBackground(.hidden).botanicalBackground()
            .navigationTitle(marker)
            .sheet(item: $editing, onDismiss: { selection = nil }) { ReportReview(library: library, report: $0) }
    }

    private func plot(_ points: [Point]) -> some View {
        let dates = Array(Set(points.map(\.date))).sorted()
        let labels = dates.count > 3 ? [dates[0], dates[dates.count - 1]] : dates
        return Chart(points) { point in
            if let interval = point.row.interval {
                RuleMark(x: .value("Collected", point.date),
                         yStart: .value("Low", interval.lowerBound), yEnd: .value("High", interval.upperBound))
                    .lineStyle(StrokeStyle(lineWidth: 9, lineCap: .round))
                    .foregroundStyle(CaloriePalette.moss.opacity(0.35))
            }
            if let value = point.row.exact {
                PointMark(x: .value("Collected", point.date), y: .value(point.row.unit, value))
                    .symbolSize(80).foregroundStyle(CaloriePalette.mossStrong)
            }
        }
        .chartXScale(range: .plotDimension(padding: 26))
        .chartYAxis { AxisMarks(position: .leading) }
        .chartXAxis {
            AxisMarks(values: labels) {
                AxisValueLabel(format: .dateTime.month(.abbreviated).year(.twoDigits), anchor: .top)
            }
        }
        .chartXSelection(value: $selection).frame(height: 180)
        .onChange(of: selection) { _, date in
            guard let date else { return }
            editing = points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }?.report
        }
    }
}

private struct CompareVisits: View {
    @Environment(\.dismiss) private var dismiss
    let reports: [LabReport]
    @State private var left = 1
    @State private var right = 0

    var body: some View {
        NavigationStack {
            List {
                visit("First", index: $left, other: $right)
                visit("Second", index: $right, other: $left)
                if reports.indices.contains(left), reports.indices.contains(right) {
                    let a = reports[left].rows
                    let b = reports[right].rows
                    let keys = Set((a + b).map(\.comparableKey)).sorted { $0.lexicographicallyPrecedes($1) }
                    if reports[left].person != reports[right].person {
                        Text("The patient names differ. Check the source reports before comparing.")
                    } else {
                        Section("Results") {
                            ForEach(keys, id: \.self) { key in
                                VStack(alignment: .leading, spacing: 7) {
                                    if let row = (a + b).first(where: { $0.comparableKey == key }) {
                                        Text([row.marker, row.specimen, row.method].filter { !$0.isEmpty }.joined(separator: " · ")).font(.headline)
                                    }
                                    HStack {
                                        Text(values(a, key)).frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                                        Text(values(b, key)).frame(maxWidth: .infinity, alignment: .trailing)
                                    }.monospacedDigit()
                                }
                            }
                        }.listRowBackground(CaloriePalette.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden).botanicalBackground()
            .navigationTitle("Compare visits")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func values(_ rows: [LabReading], _ key: [String]) -> String {
        let readings = rows.filter { $0.comparableKey == key }.map(\.display)
        return readings.isEmpty ? "No result" : readings.joined(separator: ", ")
    }

    private func visit(_ name: String, index: Binding<Int>, other: Binding<Int>) -> some View {
        Menu {
            Picker(name, selection: Binding(get: { index.wrappedValue }, set: { value in
                if other.wrappedValue == value { other.wrappedValue = index.wrappedValue }
                index.wrappedValue = value
            })) {
                ForEach(reports.indices, id: \.self) { i in
                    Text("\(reports[i].dateLabel) · \(reports[i].lab) \(reports[i].accession)").tag(i)
                }
            }
        } label: {
            let report = reports[index.wrappedValue]
            HStack {
                Text(name).frame(width: 60, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(report.dateLabel).font(.headline)
                    Text([report.lab, report.accession].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(CaloriePalette.mossStrong)
            }
            .padding(.vertical, 4)
        }.listRowBackground(CaloriePalette.surface)
    }
}

private struct HealthPermissions: View {
    let hosted: HostedHealth
    let library: HealthLibrary
    @State private var expanded = false
    @State private var saving = false

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $expanded) {
                if hosted.enabled {
                    permission("Shared lab results", \.reports)
                    permission("Workouts & routines", \.workouts)
                    Text("Connected AI apps can read enabled records and ask you to confirm changes. Access changes take effect after sync. Hosted copies remain until deleted.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Enable hosted MCP in You before granting access here.").font(.footnote)
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI access")
                    if hosted.enabled {
                        Text(accessSummary).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if !hosted.pending.isEmpty {
                if hosted.pending.contains("healthAccess:" + HealthAccess.key) {
                    Text("Access change pending. Previous permissions still apply until sync finishes.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Changes pending · Sync now") { Task { await library.model?.syncNow() } }
            }
        }.listRowBackground(CaloriePalette.surface)
    }

    private var accessSummary: String {
        if saving || hosted.pending.contains("healthAccess:" + HealthAccess.key) {
            return "Waiting for permission changes to sync"
        }
        switch (hosted.access.reports, hosted.access.workouts) {
        case (true, true): return "Lab results and workouts shared"
        case (true, false): return "Lab results shared · Workouts off"
        case (false, true): return "Workouts shared · Lab results off"
        case (false, false): return "Lab results and workouts off"
        }
    }

    private func permission(_ title: String, _ key: WritableKeyPath<HealthAccess, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { hosted.access[keyPath: key] }, set: { enabled in
            var access = hosted.access
            access[keyPath: key] = enabled
            saving = true
            Task {
                defer { saving = false }
                do {
                    let mutation = try hosted.mutation(kind: access.recordType, id: access.id, data: access)
                    guard let model = library.model else { throw LabIssue.stale }
                    try await model.enqueueHealth(mutation, epoch: hosted.epoch, revision: hosted.revision)
                } catch { library.error = "Access was not changed. Refresh your journal and try again." }
            }
        })).disabled(saving || hosted.pending.contains("healthAccess:" + HealthAccess.key))
    }
}
