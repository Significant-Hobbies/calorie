import SwiftUI
import PDFKit
import UniformTypeIdentifiers

struct ReportReview: View {
    @Environment(\.dismiss) private var dismiss
    let library: HealthLibrary
    @State var report: LabReport
    @State private var source: URL?
    @State private var page = 1
    @State private var checked = false
    @State private var deleting = false
    @State private var warning = false
    @State private var failed = false
    @State private var sharing = false
    @State private var saving = false
    @State private var remap = false
    @State private var showSource = true
    @State private var closing = false
    @State private var initial: LabReport?
    @State private var photo: UIImage?

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let wide = geometry.size.width > 680
                let stack = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                stack {
                    if let source, showSource {
                        original(source)
                            .frame(width: wide ? geometry.size.width * 0.48 : nil, height: wide ? nil : geometry.size.height * 0.36)
                        Divider()
                    }
                    fields
                }
            }
            .navigationTitle(report.confirmed ? "Report" : "Review results")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(initial != report || saving)
            .confirmationDialog("Discard unsaved edits?", isPresented: $closing, titleVisibility: .visible) {
                Button("Discard edits", role: .destructive) { dismiss() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") {
                    if initial == report { dismiss() } else { closing = true }
                }.disabled(saving) }
                if source != nil {
                    ToolbarItem(placement: .principal) {
                        Button(showSource ? "Hide source" : "Show source") { showSource.toggle() }
                    }
                }
                if !report.confirmed {
                    ToolbarItem(placement: .confirmationAction) { Button("Save draft") { save(confirm: false) }.disabled(saving) }
                }
            }
            .task {
                if initial == nil { initial = report }
                source = await library.archive.original(report)
                if let source, report.sourceType != "pdf", report.sourceType != "csv" {
                    photo = UIImage(contentsOfFile: source.path)
                }
            }
            .onChange(of: report) { _, _ in checked = false }
            .alert("Couldn’t update this report", isPresented: $failed) {
                Button("OK") {}
            } message: { Text("Check your entries and reopen the report if it changed.") }
        }
    }

    private func original(_ url: URL) -> some View {
        VStack(spacing: 4) {
            if report.sourceType == "pdf" {
                PDFSource(url: url, page: page)
            } else if let photo {
                Image(uiImage: photo).resizable().scaledToFit()
            } else if let text = report.pages.first {
                ScrollView([.vertical, .horizontal]) { Text(text).font(.footnote.monospaced()).textSelection(.enabled) }
            }
            HStack {
                if report.pages.count > 1 {
                    Stepper("Page \(page) / \(report.pages.count)", value: $page, in: 1...report.pages.count)
                }
                Spacer()
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44) }
                    .accessibilityLabel("Share original")
            }.padding(.horizontal)
        }.background(CaloriePalette.surface)
    }

    private var fields: some View {
        Form {
            if report.sourceType != "csv", report.pages.indices.contains(page - 1) {
                DisclosureGroup("Extracted text · page \(page)") {
                    Text(report.pages[page - 1]).font(.footnote).textSelection(.enabled)
                }
            }
            if report.sourceType == "csv", let text = report.pages.first {
                mapping(text)
            }
            Section("Report details") {
                LabeledContent("Patient") { TextField("Name", text: $report.patient).multilineTextAlignment(.trailing) }
                LabeledContent("Lab") { TextField("Lab name", text: $report.lab).multilineTextAlignment(.trailing) }
                TextField("Accession (optional)", text: $report.accession)
                DatePicker("Collected", selection: $report.collected, displayedComponents: report.timed ? [.date, .hourAndMinute] : .date)
                    .environment(\.timeZone, TimeZone(identifier: report.zone) ?? .current)
                Toggle("Include collection time", isOn: $report.timed)
                if Set(report.rows.compactMap(\.sourceCollection)).count > 1 {
                    Text("Multiple collection times. Each result keeps its source time.").font(.footnote)
                }
                Picker("Time zone", selection: $report.zone) {
                    ForEach(Array(Set(TimeZone.knownTimeZoneIdentifiers + [report.zone])).sorted(), id: \.self) { Text($0).tag($0) }
                }
            }
            Section {
                ForEach($report.rows) { $row in
                    DisclosureGroup {
                        ReadingEditor(row: $row, pages: max(1, report.pages.count))
                        if source != nil {
                            Button("Show page \(row.page)") { page = row.page; showSource = true }
                        }
                    } label: {
                        HStack {
                            Image(systemName: row.complete ? "checkmark.circle.fill" : "circle.dashed")
                                .foregroundStyle(row.complete ? CaloriePalette.mossStrong : CaloriePalette.amber)
                            Text(row.label.isEmpty ? "New result" : row.label)
                            Spacer()
                            Text(row.display).foregroundStyle(.secondary)
                        }
                    }
                }.onDelete { report.rows.remove(atOffsets: $0) }
                Button("Add result", systemImage: "plus") { report.rows.append(LabReading(page: page)) }
            } header: {
                Text("Results · \(report.rows.count)")
            } footer: {
                Text("Check each row against the original. Extraction may miss tests or repeat a summary. Add missing rows and swipe to remove duplicates.")
            }
            Section {
                if !report.ready {
                    Text("Enter the patient and lab, then verify each result and its unit. Mark unitless tests explicitly.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("I checked the patient, lab, date and results", isOn: $checked)
                Button(report.confirmed ? "Confirm correction" : "Confirm results") {
                    if library.confirmed.contains(where: report.overlaps) || Set(report.rows.map(\.comparableKey)).count != report.rows.count {
                        warning = true
                    } else { save(confirm: true) }
                }.disabled(!checked || !report.ready || saving)
                    .confirmationDialog("Possible duplicate results. Keep these as separate observations?", isPresented: $warning, titleVisibility: .visible) {
                        Button("Keep separate") { save(confirm: true) }
                    }
            }
            if let saved = library.confirmed.first(where: { $0.id == report.id }) {
                Section("Export saved version \(saved.version)") {
                    ShareLink(item: LabCSV(report: saved), preview: SharePreview("Results.csv")) { Text("Export CSV") }
                    ShareLink(item: LabJSON(report: saved), preview: SharePreview("Results.json")) { Text("Export JSON") }
                }
            }
            if let saved = library.confirmed.first(where: { $0.id == report.id }),
               saved.shared != true, let hosted = HostedHealth(library.model?.hostedState) {
                if !report.rows.allSatisfy(\.unitConfirmed) {
                    Text("Before syncing, check missing units or mark “No unit on source” and confirm the correction.").font(.footnote)
                }
                Button("Sync confirmed results") { sharing = true }
                    .disabled(saving || saved != report || !hosted.pending.isEmpty || !report.rows.allSatisfy(\.unitConfirmed))
                    .confirmationDialog("Sync patient, lab, dates and verified results to your hosted journal? Connected AI apps can access them when allowed. The original stays here.", isPresented: $sharing, titleVisibility: .visible) {
                        Button("Sync results") {
                            saving = true
                            Task {
                                defer { saving = false }
                                do { try await library.send(saved); dismiss() }
                                catch { failed = true }
                            }
                        }
                    }
            }
            if report.version > 0 {
                Button("Delete report", role: .destructive) { deleting = true }
                    .confirmationDialog(report.shared == true ? "Delete shared results across devices? Any private original remains on its device." : "Delete this report, original and all linked results?", isPresented: $deleting, titleVisibility: .visible) {
                        Button("Delete permanently", role: .destructive) {
                            Task {
                                do {
                                    if report.shared == true { try await library.send(report, delete: true) }
                                    else { try await library.archive.delete(report) }
                                    await library.reload()
                                    dismiss()
                                }
                                catch { failed = true }
                            }
                        }
                    }
            }
        }
    }

    private func mapping(_ text: String) -> some View {
        let fields = LabImport.csvRecords(text, headerOnly: true).first ?? []
        return Section("CSV · first row contains headings") {
            ForEach(0..<4, id: \.self) { index in
                Picker(["Marker", "Result", "Unit", "Range"][index], selection: $report.columns[index]) {
                    Text("None").tag(-1)
                    ForEach(fields.indices, id: \.self) { i in Text(fields[i]).tag(i) }
                }
            }
            Button("Apply mapping") { remap = true }
                .confirmationDialog("Replace edited rows with the mapped data?", isPresented: $remap, titleVisibility: .visible) {
                    Button("Replace rows") { report.rows = LabImport.mapCSV(text, columns: report.columns) }
                }
        }
    }

    private func save(confirm: Bool) {
        guard !saving else { return }
        saving = true
        var copy = report
        copy.confirmed = confirm
        Task {
            defer { saving = false }
            do {
                if copy.shared == true { try await library.send(copy) }
                else { _ = try await library.archive.save(copy) }
                await library.reload()
                dismiss()
            }
            catch { failed = true }
        }
    }
}

private struct ReadingEditor: View {
    @Binding var row: LabReading
    let pages: Int
    var body: some View {
        Group {
            if let time = row.sourceCollection {
                LabeledContent("Collected on source", value: time.formatted(date: .abbreviated, time: .shortened))
            }
            LabeledContent("Test") { TextField("Original name", text: $row.label).multilineTextAlignment(.trailing) }
            LabeledContent("Result") { TextField("Include < or >", text: $row.result).multilineTextAlignment(.trailing) }
            LabeledContent("Unit") { TextField("As printed", text: $row.unit).multilineTextAlignment(.trailing) }
            if row.unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Toggle("No unit on source", isOn: Binding(get: { row.unitless == true }, set: { row.unitless = $0 }))
            }
            LabeledContent("Range") { TextField("Reference interval", text: $row.range).multilineTextAlignment(.trailing) }
            TextField("Specimen", text: $row.specimen)
            TextField("Method", text: $row.method)
            TextField("Lab flag", text: $row.flag)
            if pages > 1 { Stepper("Source page \(row.page)", value: $row.page, in: 1...pages) }
            Toggle("Verified", isOn: $row.verified)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: row) { old, new in
            var comparison = old
            comparison.verified = new.verified
            if comparison != new { row.verified = false }
        }
    }
}

private struct PDFSource: UIViewRepresentable {
    let url: URL
    let page: Int
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePage
        view.autoScales = true
        view.document = PDFDocument(url: url)
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        if let target = view.document?.page(at: page - 1), view.currentPage != target { view.go(to: target) }
    }
}

private struct LabCSV: Transferable {
    let report: LabReport
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { Data($0.report.csv.utf8) }.suggestedFileName("Results.csv")
    }
}

private struct LabJSON: Transferable {
    let report: LabReport
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { try JSONEncoder().encode($0.report) }.suggestedFileName("Results.json")
    }
}
