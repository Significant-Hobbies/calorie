import CalorieCore
import Charts
import PersonalSyncKit
import SaaSMakerUI
import SwiftUI
import UniformTypeIdentifiers

struct ProgressViewScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(CalorieAccountAccess.self) private var access
    @State private var rangeDays = 7
    @State private var historyDate = Date.now

    private var days: [DaySummary] {
        (0..<rangeDays).reversed().compactMap { offset in
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: .now) else { return nil }
            return DaySummary(date: date, nutrients: model.document.totals(on: date))
        }
    }

    private var historyEntries: [FoodEntry] {
        model.document.entries(on: historyDate)
    }

    private var activeGoalCycle: GoalCycleSession? {
        model.document.goalCycleSessions?
            .filter { $0.endOn == nil }
            .max { $0.updatedAt < $1.updatedAt }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                botanicalHeader("Progress", subtitle: "Patterns without punishment.")
                HStack(spacing: 12) {
                    NavigationLink { TrainingHistory() } label: {
                        Label("Training", systemImage: "dumbbell.fill").frame(maxWidth: .infinity, minHeight: 48)
                    }
                    if let owner = access.journalOwner {
                        NavigationLink { HealthView(owner: owner).id(owner) } label: {
                            Label("Health", systemImage: "cross.case.fill").frame(maxWidth: .infinity, minHeight: 48)
                        }
                    }
                }.buttonStyle(.bordered).tint(CaloriePalette.mossStrong)
                Picker("History range", selection: $rangeDays) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                }
                .pickerStyle(.segmented)
                .accessibilityHint("Changes the period used by the energy summary")
                if let activeGoalCycle {
                    goalCycleSummary(activeGoalCycle)
                }
                VStack(alignment: .leading, spacing: 14) {
                    SMSectionHeader("\(rangeDays)-day energy", size: 22).accessibilityLabel("\(rangeDays)-day energy")
                    Chart(days) { day in
                        BarMark(
                            x: .value("Day", day.date, unit: .day),
                            y: .value("Recorded calories", day.nutrients.calories)
                        )
                        .foregroundStyle(CaloriePalette.moss.gradient)
                        .cornerRadius(5)
                    }
                    .chartYAxis { AxisMarks(position: .leading) }
                    .frame(height: 210)
                    Text(accessibleWeekSummary)
                        .font(CalorieType.subheadline)
                        .foregroundStyle(.secondary)
                }
                .botanicalCard(padding: 17)
                VStack(alignment: .leading, spacing: 14) {
                    SMSectionHeader("Review a day", size: 22).accessibilityLabel("Review a day")
                    DatePicker(
                        "Journal date",
                        selection: $historyDate,
                        in: ...Date.now,
                        displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                    selectedDaySummary
                }
                VStack(alignment: .leading, spacing: 14) {
                    SMSectionHeader("Meal timing", size: 22).accessibilityLabel("Meal timing")
                    if model.document.foodEntries.isEmpty {
                        ContentUnavailableView(
                            "No meal times yet",
                            systemImage: "clock",
                            description: Text("Timing patterns appear after you log food.")
                        )
                    } else {
                        ForEach(model.document.foodEntries.sorted { $0.timestamp < $1.timestamp }.suffix(8)) { entry in
                            HStack {
                                Text(entry.timestamp.formatted(.dateTime.weekday(.abbreviated)))
                                    .font(CalorieType.caption.weight(.bold)).frame(width: 36)
                                GeometryReader { geometry in
                                    let hour = Calendar.current.component(.hour, from: entry.timestamp)
                                    Circle().fill(CaloriePalette.amber)
                                        .frame(width: 12, height: 12)
                                        .offset(x: geometry.size.width * CGFloat(hour) / 24)
                                }
                                .frame(height: 14)
                                Text(entry.timestamp.formatted(.dateTime.hour().minute()))
                                    .font(CalorieType.caption.monospacedDigit()).frame(width: 64)
                            }
                        }
                        HStack {
                            Text("00"); Spacer(); Text("06"); Spacer(); Text("12"); Spacer(); Text("18"); Spacer(); Text("24")
                        }
                        .font(CalorieType.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 14) {
                    SMSectionHeader("Weight check-ins", size: 22).accessibilityLabel("Weight check-ins")
                    if let latest = model.document.weightEntries.sorted(by: { $0.date > $1.date }).first {
                        HStack(alignment: .lastTextBaseline) {
                            Text(latest.kilograms.formatted(.number.precision(.fractionLength(1))))
                                .font(CalorieType.largeTitle.bold().monospacedDigit())
                            Text("kg recorded").font(CalorieType.subheadline).foregroundStyle(.secondary)
                        }
                        Text("A check-in is a measurement, not a grade.").font(CalorieType.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("No weight check-ins yet.").foregroundStyle(.secondary)
                    }
                }
            }
            .padding(18)
        }
        .defaultScrollAnchor(.top)
        .botanicalBackground()
        .navigationBarHidden(true)
    }

    private var accessibleWeekSummary: String {
        let recorded = days.filter { $0.nutrients.calories > 0 }
        guard !recorded.isEmpty else { return "No energy entries were recorded in the last \(rangeDays) days." }
        let average = recorded.map(\.nutrients.calories).reduce(0, +) / Double(recorded.count)
        let recordedDays = recorded.count == 1 ? "1 day includes entries" : "\(recorded.count) days include entries"
        return "\(recordedDays), averaging \(average.formatted(.number.precision(.fractionLength(0)))) recorded calories. Missing days are not treated as zero intake."
    }

    private func goalCycleSummary(_ cycle: GoalCycleSession) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            BotanicalSectionLabel(text: "Current goal period")
            Text("\(cycle.kind.rawValue.capitalized) · since \(cycle.startOn)")
                .font(CalorieType.headline)
            if let calories = cycle.calorieRange, calories.count == 2 {
                Text("Recorded target range \(calories[0].formatted(.number.precision(.fractionLength(0))))–\(calories[1].formatted(.number.precision(.fractionLength(0)))) kcal")
                    .font(CalorieType.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var selectedDaySummary: some View {
        let totals = model.document.totals(on: historyDate)
        let water = model.document.waterTotal(on: historyDate)
        if historyEntries.isEmpty && water == 0 {
            ContentUnavailableView(
                "No entries on this date",
                systemImage: "calendar",
                description: Text("Missing days stay neutral and are never treated as zero intake.")
            )
        } else {
            Text("\(totals.calories.formatted(.number.precision(.fractionLength(0)))) kcal · P \(totals.protein.formatted(.number.precision(.fractionLength(0))))g · C \(totals.carbohydrates.formatted(.number.precision(.fractionLength(0))))g · fibre \(totals.fibre.formatted(.number.precision(.fractionLength(0))))g · \(water) ml water")
                .font(CalorieType.subheadline)
                .foregroundStyle(.secondary)
            DailyScoreView(
                result: DailyScoreEvaluator.evaluate(
                    entries: historyEntries,
                    foods: model.document.foods,
                    targets: model.dailyScoreTargets,
                    isCurrentDay: Calendar.current.isDateInToday(historyDate)
                )
            )
            ForEach(historyEntries) { entry in
                let scoreBasis = EntryScoreBasisResolver.resolve(entry, foods: model.document.foods)
                HStack(alignment: .top, spacing: 12) {
                    Text(entry.timestamp.formatted(.dateTime.hour().minute()))
                        .font(CalorieType.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.foodName).font(CalorieType.body.weight(.semibold))
                        TrackedQualityScoreView(
                            quality: TrackedQualityEvaluator.evaluate(scoreBasis.nutrients),
                            contextLabel: "Entry score",
                            basisLabel: scoreBasis.source == .currentFood ? "Latest active food" : "Logged values fallback"
                        )
                    }
                    Spacer()
                    Text("\(entry.nutrients.calories.formatted(.number.precision(.fractionLength(0)))) kcal")
                        .font(CalorieType.subheadline.monospacedDigit())
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct DaySummary: Identifiable {
    let date: Date
    let nutrients: Nutrients
    var id: Date { date }
}

private enum NativeFoodOrder: String, CaseIterable {
    case recent = "Recent"
    case name = "Name"
    case protein = "Protein"
    case fibre = "Fibre"
}

struct FoodsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var isAddPresented = false
    @State private var editingFood: Food?
    @State private var showArchived = false
    @State private var order: NativeFoodOrder = .recent

    private var foods: [Food] {
        let visible = model.document.foods.filter {
            $0.isArchived == showArchived && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
        }
        return visible.sorted { lhs, rhs in
            switch order {
            case .recent:
                if lhs.lastUsedAt != rhs.lastUsedAt {
                    return (lhs.lastUsedAt ?? .distantPast) > (rhs.lastUsedAt ?? .distantPast)
                }
            case .name:
                break
            case .protein:
                if lhs.nutrients.protein != rhs.nutrients.protein {
                    return lhs.nutrients.protein > rhs.nutrients.protein
                }
            case .fibre:
                if lhs.nutrients.fibre != rhs.nutrients.fibre {
                    return lhs.nutrients.fibre > rhs.nutrients.fibre
                }
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                botanicalHeader("Foods", subtitle: "Familiar foods first. Values stay editable.")
                HStack {
                    Image(systemName: "magnifyingglass")
                    TextField("Search foods", text: $search)
                        .textInputAutocapitalization(.never)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .background(CaloriePalette.surface)
                .clipShape(RoundedRectangle(cornerRadius: 13))
                HStack {
                    Text("\(foods.count) available").font(CalorieType.caption.weight(.bold)).foregroundStyle(.secondary)
                    Spacer()
                    Button { isAddPresented = true } label: { Label("custom food", systemImage: "plus").accessibilityLabel("Custom food") }
                        .font(CalorieType.subheadline.weight(.bold)).frame(minHeight: 44)
                }
                Picker("Food archive", selection: $showArchived) {
                    Text("Current").tag(false)
                    Text("Archived").tag(true)
                }
                .pickerStyle(.segmented)
                Picker("Sort foods", selection: $order) {
                    ForEach(NativeFoodOrder.allCases, id: \.self) { order in
                        Text(order.rawValue.lowercased()).accessibilityLabel(order.rawValue).tag(order)
                    }
                }
                .pickerStyle(.menu)
                if foods.isEmpty {
                    ContentUnavailableView(
                        search.isEmpty ? (showArchived ? "No archived foods" : "No foods yet") : "No matching foods",
                        systemImage: search.isEmpty ? "fork.knife" : "magnifyingglass",
                        description: Text(search.isEmpty ? "Your food library will appear here." : "Try another search or clear the current one.")
                    )
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(foods) { food in
                            HStack(spacing: 12) {
                                Button { Task { await model.toggleFavorite(food) } } label: {
                                    Image(systemName: food.isFavorite ? "heart.fill" : "heart")
                                        .foregroundStyle(food.isFavorite ? CaloriePalette.cherry : .secondary)
                                        .frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("\(food.isFavorite ? "Remove" : "Add") \(food.name) \(food.isFavorite ? "from" : "to") favorites")
                                .accessibilityValue(food.isFavorite ? "Favorite" : "Not favorite")
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(food.name).font(CalorieType.headline)
                                    Text("\(food.servingName) · protein \(food.nutrients.protein.formatted(.number.precision(.fractionLength(0))))g · carbs \(food.nutrients.carbohydrates.formatted(.number.precision(.fractionLength(0))))g · fibre \(food.nutrients.fibre.formatted(.number.precision(.fractionLength(0))))g")
                                        .font(CalorieType.caption).foregroundStyle(.secondary)
                                    TrackedQualityScoreView(
                                        quality: TrackedQualityEvaluator.evaluate(food.nutrients),
                                        contextLabel: "Food score"
                                    )
                                }
                                Spacer()
                                Text("\(food.nutrients.calories.formatted(.number.precision(.fractionLength(0)))) kcal")
                                    .font(CalorieType.headline.monospacedDigit().weight(.bold))
                                Menu {
                                    Button("Edit") { editingFood = food }
                                        .textCase(.lowercase).accessibilityLabel("Edit")
                                    Button(showArchived ? "Restore" : "Archive") {
                                        Task { await model.toggleArchive(food) }
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("Actions for \(food.name)")
                            }
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
            }
            .padding(18)
        }
        .defaultScrollAnchor(.top)
        .botanicalBackground()
        .navigationBarHidden(true)
        .sheet(isPresented: $isAddPresented) { CustomFoodView() }
        .sheet(item: $editingFood) { food in
            CustomFoodView(food: food)
        }
    }
}

private struct CustomFoodView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var name = ""
    @State private var serving = "1 serving"
    @State private var calories = ""
    @State private var protein = ""
    @State private var carbs = ""
    @State private var fat = ""
    @State private var fibre = ""
    @State private var foodID: UUID
    private let existingFood: Food?

    init(food: Food? = nil) {
        existingFood = food
        _foodID = State(initialValue: food?.id ?? UUID())
        _name = State(initialValue: food?.name ?? "")
        _serving = State(initialValue: food?.servingName ?? "1 serving")
        _calories = State(initialValue: food?.nutrients.calories.formatted() ?? "")
        _protein = State(initialValue: food?.nutrients.protein.formatted() ?? "")
        _carbs = State(initialValue: food?.nutrients.carbohydrates.formatted() ?? "")
        _fat = State(initialValue: food?.nutrients.fat.formatted() ?? "")
        _fibre = State(initialValue: food?.nutrients.fibre.formatted() ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                LocalSaveErrorView()
                Section("Food") {
                    inputRow("Name") {
                        TextField("Name", text: $name)
                            .accessibilityLabel("Name")
                    }
                    inputRow("Serving") {
                        TextField("Serving", text: $serving)
                            .accessibilityLabel("Serving")
                    }
                }
                Section("Per serving") {
                    numeric("Calories (kcal)", $calories)
                    numeric("Protein (g)", $protein)
                    numeric("Carbohydrates (g)", $carbs)
                    numeric("Fat (g)", $fat)
                    numeric("Fibre (g)", $fibre)
                }
            }
            .botanicalNavigationTitle(existingFood == nil ? "Custom food" : "Edit food")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }
                    .textCase(.lowercase).accessibilityLabel("Cancel") }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let food = Food(
                            id: foodID,
                            name: name,
                            servingName: serving,
                            servingGrams: existingFood?.servingGrams,
                            nutrients: Nutrients(
                                calories: Double(calories) ?? 0,
                                protein: Double(protein) ?? 0,
                                carbohydrates: Double(carbs) ?? 0,
                                fat: Double(fat) ?? 0,
                                fibre: Double(fibre) ?? 0
                            ),
                            isFavorite: existingFood?.isFavorite ?? false,
                            isArchived: existingFood?.isArchived ?? false,
                            isCustom: existingFood?.isCustom ?? true
                        )
                        Task { if await model.saveFood(food) { dismiss() } }
                    }
                    .textCase(.lowercase).accessibilityLabel("Save")
                    .disabled(model.mcpCommandInProgress || model.isSaving || name.trimmingCharacters(in: .whitespaces).isEmpty || Double(calories) == nil)
                }
            }
        }
    }

    private func numeric(_ label: String, _ value: Binding<String>) -> some View {
        inputRow(label) {
            TextField(label, text: value)
                .keyboardType(.decimalPad)
                .accessibilityLabel(label)
        }
    }

    @ViewBuilder
    private func inputRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        // Keep the native Form row arrangement, with the editable control's
        // own accessibility bounds rather than a merged label/value frame.
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                Text(label).accessibilityHidden(true)
                content()
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label).fixedSize().accessibilityHidden(true)
                content()
            }
        }
    }
}

struct YouView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var recoveryOnly = false
    @Environment(AppModel.self) private var model
    @Environment(ICloudDeviceRenewalController.self) private var mcpRenewal: ICloudDeviceRenewalController?
    @Environment(ICloudDeviceExecutionController.self) private var mcpExecution: ICloudDeviceExecutionController?
    @Environment(\.colorScheme) private var colorScheme
    @State private var isProfilePresented = false
    @State private var isImporterPresented = false
    @State private var showReset = false
    @State private var showCloudConfirmation = false
    @State private var isRoutineManagerPresented = false

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }

    private var showsMCPRenewalDemo: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--mcp-renewal-demo") ||
            ProcessInfo.processInfo.arguments.contains("--mcp-execution-demo") ||
            ProcessInfo.processInfo.arguments.contains("--hosted-journal-demo")
        #else
        false
        #endif
    }

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if recoveryOnly {
                    botanicalHeader("Your journal needs attention", subtitle: "The original file has been preserved. Retry opening it or restore a backup.")
                    Button("Retry opening journal") { Task { await model.load() } }
                        .textCase(.lowercase).accessibilityLabel("Retry opening journal")
                        .buttonStyle(BotanicalButtonStyle())
                } else {
                    botanicalHeader("You", subtitle: "Your inputs, your formulas, your journal.")
                }
                if !recoveryOnly {
                if let explanation = model.targetExplanation {
                    VStack(alignment: .leading, spacing: 10) {
                        let layout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                            : AnyLayout(HStackLayout())
                        layout {
                            Image(systemName: explanation.isEstimate ? "function" : "hand.draw.fill")
                                .foregroundStyle(CaloriePalette.moss)
                            Text(explanation.title.lowercased()).accessibilityLabel(explanation.title).font(CalorieType.headline)
                            Spacer()
                            Text("\(explanation.target.calories.formatted(.number.precision(.fractionLength(0)))) kcal")
                                .font(CalorieType.headline.monospacedDigit())
                        }
                        Text(explanation.detail).font(CalorieType.subheadline).foregroundStyle(.secondary)
                        Button("Edit profile & targets") { isProfilePresented = true }
                            .textCase(.lowercase).accessibilityLabel("Edit profile & targets")
                            .font(CalorieType.subheadline.weight(.bold)).frame(minHeight: 44)
                    }
                    .botanicalCard(padding: 16)
                } else {
                    Button("Set up targets") { isProfilePresented = true }
                        .textCase(.lowercase).accessibilityLabel("Set up targets").buttonStyle(BotanicalButtonStyle())
                }
                youSection("Appearance") {
                    Picker("Theme", selection: Binding(
                        get: { model.document.theme },
                        set: { theme in Task { await model.setTheme(theme) } }
                    )) {
                        ForEach(AppTheme.allCases, id: \.self) { Text($0.rawValue.lowercased()).accessibilityLabel($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                youSection("Medicine") {
                    Button {
                        isRoutineManagerPresented = true
                    } label: {
                        Label("medicine & supplements", systemImage: "pills.fill").accessibilityLabel("Manage routines")
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    }
                    Text("Routine names and preferred time only. Calorie does not store dosage instructions.")
                        .font(CalorieType.caption)
                        .foregroundStyle(.secondary)
                }
                youSection(model.hostedState?.phase == .localAfterErasure ? "Local journal" : model.hostedState == nil ? "iCloud" : "Hosted journal sync") {
                    accountControls
                }
                if model.hostedState == nil, let mcpRenewal {
                    youSection("ChatGPT access") {
                        CalorieMCPRenewalControls(controller: mcpRenewal)
                    }
                }
                if model.hostedState == nil, let mcpExecution {
                    youSection("ChatGPT device access") {
                        CalorieMCPExecutionControls(controller: mcpExecution)
                    }
                }
                if model.offersHostedJournal {
                    youSection("Hosted journal") { CalorieHostedJournalControls() }
                }
                }
                youSection("Your data") {
                    if !recoveryOnly {
                    DeviceUsageControl()
                    ShareLink(item: CalorieExportPayload(document: model.document, hosted: model.hostedState), preview: SharePreview("Calorie journal")) {
                        Label("export journal", systemImage: "square.and.arrow.up").accessibilityLabel("Export journal").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 48)
                    }
                    if model.hostedState == nil || model.hostedState?.phase == .localAfterErasure {
                    Button { isImporterPresented = true } label: {
                        Label("preview an import", systemImage: "doc.badge.plus").accessibilityLabel("Preview an import").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 48)
                    Button(role: .destructive) { showReset = true } label: {
                        Label("reset local journal", systemImage: "trash").accessibilityLabel("Reset local journal").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 48)
                    }
                }
                youSection("About") {
                    LabeledContent("Version", value: appVersion)
                    Link("Privacy", destination: URL(string: "https://calorie.significanthobbies.com/privacy")!).frame(minHeight: 44)
                    Link("Support", destination: URL(string: "https://calorie.significanthobbies.com")!).frame(minHeight: 44)
                }
            }
            .padding(18)
        }
        .defaultScrollAnchor(showsMCPRenewalDemo ? .bottom : .top)
        .botanicalBackground()
        .navigationBarHidden(true)
        .sheet(isPresented: $isProfilePresented) { ProfileEditorView() }
        .sheet(isPresented: $isRoutineManagerPresented) { RoutineManagerView() }
        .fileImporter(isPresented: $isImporterPresented, allowedContentTypes: [.json]) { result in
            guard case let .success(url) = result else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) { Task { await model.prepareImport(data) } }
        }
        .alert(model.legacyImport == nil ? "Replace the local journal?" : "Merge this backup?", isPresented: $model.isImportConfirmationPresented) {
            if model.legacyImport == nil {
                Button("Replace", role: .destructive) { Task { await model.confirmImport() } }
                    .textCase(.lowercase).accessibilityLabel("Replace")
            } else {
                Button("Merge") { Task { await model.confirmImport() } }
            }
            Button("Cancel", role: .cancel) { model.importPreview = nil }
                .textCase(.lowercase).accessibilityLabel("Cancel")
        } message: {
            Text("The import contains \(model.importPreview?.foodEntries.count ?? 0) food entries and \(model.importPreview?.foods.count ?? 0) foods.")
        }
        .confirmationDialog("Reset local Calorie data?", isPresented: $showReset) {
            Button("Reset journal", role: .destructive) { Task { await model.resetLocalData() } }
                .textCase(.lowercase).accessibilityLabel("Reset journal")
            Button("Cancel", role: .cancel) {}
                .textCase(.lowercase).accessibilityLabel("Cancel")
        } message: {
            Text("Usage counts remain on this device.")
        }
        .confirmationDialog("Sync this journal with iCloud?", isPresented: $showCloudConfirmation) {
            Button("Sync with iCloud") {
                Task { await model.syncNow(confirmExistingJournal: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Calorie will merge this journal with the private iCloud journal for the Apple Account in iPhone Settings.")
        }
    }

    private var accountControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(model.cloudStatusText, systemImage: model.cloudStatusSymbol)
                    .font(CalorieType.subheadline.weight(.semibold))
                Spacer()
                if model.showsSyncProgress {
                    ProgressView().accessibilityLabel(model.hostedState == nil ? "Syncing with iCloud" : "Syncing hosted journal")
                } else if model.hostedState == nil || model.hostedState?.phase == .active || model.hostedState?.phase == .recovering {
                    Button(model.needsCloudConfirmation ? "Set up sync" : "Sync now") {
                        if model.needsCloudConfirmation {
                            showCloudConfirmation = true
                        } else {
                            Task { await model.syncNow() }
                        }
                    }
                    .font(CalorieType.callout.weight(.semibold))
                    .frame(minHeight: 44)
                }
            }
            if let notice = model.cloudNotice {
                Text(notice)
                    .font(CalorieType.callout)
                    .foregroundStyle(.secondary)
            } else if model.needsCloudConfirmation {
                Text("Choose iCloud sync for the journal already on this iPhone.")
                    .font(CalorieType.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func youSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            BotanicalSectionLabel(text: title)
            VStack(alignment: .leading, spacing: 10) { content() }
                .botanicalCard(padding: 16)
        }
    }
}

struct RoutineManagerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var period: RoutinePeriod = .morning
    @State private var isAddingRoutine = false

    var body: some View {
        NavigationStack {
            Form {
                LocalSaveErrorView()
                Section("Add routine") {
                    TextField("Medicine or supplement", text: $name).accessibilityLabel("Routine name")
                    if name.isEmpty && !model.document.routines.contains(where: { $0.name.localizedCaseInsensitiveContains("creatine") }) {
                        Button("Creatine", systemImage: "plus.circle") { name = "Creatine"; period = .either }
                    }
                    Picker("Preferred time", selection: $period) {
                        ForEach(RoutinePeriod.allCases, id: \.self) { Text($0.rawValue.lowercased()).accessibilityLabel($0.rawValue).tag($0) }
                    }
                    Button("Add routine") {
                        guard !isAddingRoutine else { return }
                        isAddingRoutine = true
                        let routine = MedicationRoutine(
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            period: period
                        )
                        Task {
                            defer { isAddingRoutine = false }
                            if await model.saveRoutine(routine) { name = "" }
                        }
                    }
                    .textCase(.lowercase).accessibilityLabel("Add routine")
                    .disabled(model.mcpCommandInProgress || isAddingRoutine || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section {
                    ForEach(model.document.routines) { routine in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(routine.name)
                                Text(routine.period.rawValue)
                                    .font(CalorieType.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(routine.isArchived ? "Restore" : "Archive") {
                                Task { await model.toggleArchive(routine) }
                            }
                            .font(CalorieType.subheadline.weight(.semibold))
                        }
                    }
                } header: {
                    Text("Routines")
                } footer: {
                    Text("Archiving keeps past check-ins. Restore a routine to log it again.")
                }
            }
            .botanicalNavigationTitle("Medicine & supplements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .textCase(.lowercase).accessibilityLabel("Done")
                }
            }
        }
    }
}

private struct ProfileEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var profile = Profile()
    @State private var useEstimate = false

    var body: some View {
        NavigationStack {
            Form {
                LocalSaveErrorView()
                Section("You") {
                    TextField("Name (optional)", text: $profile.name)
                    Picker("Goal", selection: $profile.goal) { ForEach(Goal.allCases, id: \.self) { Text($0.rawValue.lowercased()).accessibilityLabel($0.rawValue).tag($0) } }
                    Picker("Activity", selection: $profile.activity) { ForEach(ActivityLevel.allCases, id: \.self) { Text($0.rawValue.lowercased()).accessibilityLabel($0.rawValue).tag($0) } }
                }
                Section {
                    Toggle("Use a published estimate", isOn: $useEstimate)
                    if useEstimate {
                        optionalNumber("Age", value: $profile.age)
                        optionalDouble("Height (cm)", value: $profile.heightCentimetres)
                        optionalDouble("Weight (kg)", value: $profile.weightKilograms)
                        Picker("Equation profile", selection: $profile.equationProfile) {
                            Text("Choose later").tag(EquationProfile?.none)
                            ForEach(EquationProfile.allCases, id: \.self) { Text($0.rawValue.lowercased()).accessibilityLabel($0.rawValue).tag(Optional($0)) }
                        }
                    } else {
                        optionalDouble("Manual calorie target", value: $profile.manualCalorieTarget)
                    }
                } header: { Text("Targets") } footer: {
                    Text("The equation profile only selects a published formula constant. It is separate from gender identity. Choosing manual targets is always valid.")
                }
                Section("Daily care") {
                    Stepper("Water target: \(profile.waterTargetMillilitres) ml", value: $profile.waterTargetMillilitres, in: 500...6_000, step: 250)
                }
            }
            .botanicalNavigationTitle("Profile & targets")
            .onAppear {
                profile = model.document.profile
                useEstimate = profile.equationProfile != nil && profile.manualCalorieTarget == nil && profile.manualMacroTargets == nil
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }
                    .textCase(.lowercase).accessibilityLabel("Cancel") }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if useEstimate {
                            profile.manualCalorieTarget = nil
                            profile.manualMacroTargets = nil
                        } else {
                            profile.equationProfile = nil
                            profile.manualMacroTargets = nil
                        }
                        Task { if await model.updateProfile(profile) { dismiss() } }
                    }
                    .textCase(.lowercase).accessibilityLabel("Save")
                    .disabled(model.mcpCommandInProgress || model.isSaving)
                }
            }
        }
    }

    private func optionalNumber(_ label: String, value: Binding<Int?>) -> some View {
        TextField(label, value: value, format: .number).keyboardType(.numberPad)
    }

    private func optionalDouble(_ label: String, value: Binding<Double?>) -> some View {
        TextField(label, value: value, format: .number).keyboardType(.decimalPad)
    }
}

@MainActor func botanicalHeader(_ title: String, subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 9) {
        HStack {
            LeafMark(size: 34)
            Text("calorie").font(CalorieType.caption.weight(.heavy)).tracking(1.3)
        }
        SMSectionHeader(title, lede: subtitle, size: 34)
    }
    .padding(.top, 16)
}

private struct DeviceUsageControl: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var expanded = false
    @State private var summary: DeviceUsageSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                summary = expanded ? nil : model.deviceUsageSummary()
                expanded.toggle()
            } label: {
                HStack {
                    Label("device usage", systemImage: "chart.bar")
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Device usage")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                if let summary {
                    DeviceUsageDetails(summary: summary)
                } else {
                    Text("No usage counts are available for the last 30 days on this device.")
                        .font(CalorieType.caption)
                }
            }
        }
        .onDisappear { close() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { close() }
        }
    }

    private func close() {
        summary = nil
        expanded = false
    }
}

struct DeviceUsageDetails: View {
    let summary: DeviceUsageSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Last 30 days on this device").font(CalorieType.headline)
            LabeledContent("Logs saved", value: summary.logSaved.formatted())
            LabeledContent("Edits saved", value: summary.entryEditSaved.formatted())
            LabeledContent("Days with attempts", value: summary.recordedDays.formatted())
            LabeledContent("Days with saves", value: summary.successfulSaveDays.formatted())
            LabeledContent("Unsuccessful logs", value: summary.logSaveFailed.formatted())
            LabeledContent("Unsuccessful edits", value: summary.entryEditSaveFailed.formatted())
            Text("Counts may be incomplete. Sharing includes only totals and the date range, without journal entries.")
                .font(CalorieType.caption)
                .foregroundStyle(.secondary)
            ShareLink(item: summary, preview: SharePreview("Calorie device counts")) {
                Label("share counts only", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            }
            Divider()
        }
        .privacySensitive()
    }
}

extension DeviceUsageSummary: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { summary in
            try summary.exportData()
        }
    }
}

private struct CalorieExportPayload: Transferable {
    let document: CalorieDocument
    let hosted: HostedJournalState?

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { payload in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let hosted = payload.hosted { return try encoder.encode(CalorieJournalEnvelope(document: payload.document, hosted: hosted)) }
            return try encoder.encode(payload.document)
        }
    }
}
