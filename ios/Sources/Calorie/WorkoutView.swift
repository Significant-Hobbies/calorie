import CalorieCore
import SwiftUI
import Charts

extension Workout {
    static var starters: [Workout] {
        [
            ("Upper body", ["Bench press", "Cable row", "Overhead press", "Lat pulldown"]),
            ("Lower body", ["Squat", "Romanian deadlift", "Leg press", "Calf raise"]),
            ("Full body", ["Goblet squat", "Push-up", "Dumbbell row", "Hip thrust"])
        ].map { name, moves in
            Workout(name, exercises: moves.map { Exercise($0, sets: (0..<3).map { _ in TrainingSet() }) }, template: true)
        }
    }
}

extension Exercise {
    var prescription: String {
        guard let first = sets.first else { return "No sets" }
        let count = sets.count == 1 ? "1 set" : "\(sets.count) sets"
        guard sets.allSatisfy({ $0.kg == first.kg && $0.reps == first.reps }) else {
            return count + " · " + sets.map { $0.kg == 0 ? "\($0.reps) reps" : $0.summary }.joined(separator: ", ")
        }
        let weight = first.kg == 0 ? "" : " · \(first.kg.formatted()) kg"
        return "\(count) × \(first.reps) reps" + weight
    }
}

struct WorkoutView: View {
    @Environment(AppModel.self) private var model
    @State private var starters = Workout.starters
    @State private var creating = false
    @State private var selecting: Workout?
    @State private var confirmingRemoval = false
    @State private var minimized = false
    @State private var chosen: UUID?
    @State private var busy = false

    var body: some View {
        Group {
            let open = model.document.training.filter(\.active)
            if !minimized, let workout = open.first(where: { $0.id == chosen }) ?? (open.count == 1 ? open.first : nil) {
                LiveWorkout(workout: workout) { minimized = true }.id(workout.id)
            } else {
                home
            }
        }
        .tint(CaloriePalette.mossStrong)
        .botanicalBackground()
        .sheet(isPresented: $creating) {
            WorkoutBuilder { plan in
                await model.saveWorkout(plan)
            }
        }
        .sheet(item: $selecting) { plan in
            let saved = model.document.training.first { $0.id == plan.id }
            let stale = saved != plan && !starters.contains(plan)
            NavigationStack {
                List {
                    Section {
                        ForEach(plan.exercises) { move in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(move.name).font(CalorieType.headline)
                                    Text(move.prescription).font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                ExerciseDemo(move: move)
                            }
                        }
                    } header: {
                        Text(plan.name).textCase(nil).font(CalorieType.title2.bold()).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if saved == plan {
                        Button("Remove routine", role: .destructive) { confirmingRemoval = true }
                            .disabled(busy)
                            .confirmationDialog("Remove this routine?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                                Button("Remove routine", role: .destructive) {
                                    Task { if await model.saveWorkout(nil, replacing: plan) { selecting = nil } }
                                }
                            }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    VStack {
                        if stale {
                            Text("This routine changed. Close it and reopen the latest version.").font(.footnote)
                        }
                        Button("Start workout") { start(plan.copy()) }
                            .trainingAction()
                            .disabled(stale || busy || model.document.currentWorkout != nil)
                    }
                    .padding().background(.regularMaterial)
                }
                .navigationTitle("Routine")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Close") { selecting = nil } }
            }
        }
    }

    private func start(_ workout: Workout) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            if await model.saveWorkout(workout) {
                selecting = nil
                chosen = workout.id
                minimized = false
            }
        }
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("Workout").font(CalorieType.largeTitle.bold())
                    Spacer()
                    NavigationLink("History") { TrainingHistory() }.frame(minHeight: 44)
                }
                if model.document.currentWorkout != nil {
                    ForEach(model.document.training.filter(\.active)) { current in
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text(current.name).font(CalorieType.title2.bold())
                                Spacer()
                                Text(current.started, style: .timer).monospacedDigit()
                            }
                            Text("\(current.started.formatted(date: .abbreviated, time: .shortened)) · \(current.count) sets logged").foregroundStyle(.secondary)
                            Button("Resume workout") { chosen = current.id; minimized = false }.trainingAction()
                        }.botanicalCard()
                    }
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        Image(systemName: "dumbbell.fill").font(.title).foregroundStyle(CaloriePalette.mossStrong)
                        Text("Train your way").font(CalorieType.title.bold())
                        Text("Add exercises as you go, or choose a routine below.").foregroundStyle(.secondary)
                        Button("Start empty workout") { start(Workout("Workout")) }.trainingAction().disabled(busy)
                    }.botanicalCard()
                }
                VStack(spacing: 0) {
                    HStack {
                        Text("Routines").font(CalorieType.title2.bold())
                        Spacer()
                        Button { creating = true } label: { Label("New", systemImage: "plus") }.frame(minHeight: 44)
                    }
                    ForEach(model.document.training.filter(\.template) + starters) { plan in
                        Button { selecting = plan } label: {
                            TrainingRow(title: plan.name, subtitle: plan.exercises.map(\.name).joined(separator: " · "))
                        }.buttonStyle(.plain)
                        Divider()
                    }
                }
                if let last = model.document.history.first {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Last workout").font(CalorieType.title2.bold())
                        NavigationLink {
                            WorkoutDetail(workout: last)
                        } label: { TrainingRow(title: last.name, subtitle: last.details) }.buttonStyle(.plain)
                    }
                }
            }
            .padding(18).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }
    }
}

private extension Workout {
    var details: String {
        let minutes = max(0, Int((ended ?? started).timeIntervalSince(started) / 60))
        return "\(started.formatted(.dateTime.month().day())) · \(count) \(count == 1 ? "set" : "sets") · \(minutes) min"
    }
}

struct TrainingRow: View {
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(CalorieType.headline.weight(.semibold))
                Text(subtitle).font(CalorieType.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading).padding(.vertical, 14).contentShape(Rectangle())
    }
}

extension View {
    func trainingAction() -> some View {
        buttonStyle(TrainingButton())
    }
}

private struct TrainingButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(CalorieType.headline.bold()).foregroundStyle(CaloriePalette.onMoss)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(CaloriePalette.mossStrong, in: RoundedRectangle(cornerRadius: 15))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
    }
}

private struct WorkoutBuilder: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var moves: [Exercise] = []
    @State private var adding = false
    @State private var saving = false
    @State private var failed = false
    let save: (Workout) async -> Bool

    var body: some View {
        NavigationStack {
            Form {
                TextField("Routine name", text: $title)
                Section("Exercises") {
                    ForEach($moves) { $move in
                        Stepper("\(move.name) · \(move.sets.count) sets", onIncrement: {
                            if move.sets.count < 20 { move.sets.append(TrainingSet()) }
                        }, onDecrement: {
                            if move.sets.count > 1 { move.sets.removeLast() }
                        })
                    }.onDelete { moves.remove(atOffsets: $0) }.onMove { moves.move(fromOffsets: $0, toOffset: $1) }
                    Button("Add exercise") { adding = true }.disabled(moves.count >= 40)
                }
                if failed { Text("Couldn’t save this routine. Check the set count and try again.") }
            }
            .navigationTitle("New routine")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            if await save(Workout(title, exercises: moves, template: true)) { dismiss() }
                            else { failed = true }
                            saving = false
                        }
                    }.disabled(saving || moves.isEmpty || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.utf16.count > 80 || moves.reduce(0, { $0 + $1.sets.count }) > 200)
                }
            }
            .sheet(isPresented: $adding) { ExercisePicker { moves.append($0) } }
        }
    }
}

struct ExerciseDemo: View {
    let move: Exercise
    @State private var showing = false

    var body: some View {
        if let id = move.demoID, move.hasValidDemo {
            Button { showing = true } label: {
                Image(systemName: "photo.on.rectangle").frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Show demonstration for \(move.name)")
            .sheet(isPresented: $showing) {
                NavigationStack {
                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(0..<2) { position in
                                let url = URL(string: "https://raw.githubusercontent.com/yuhonas/free-exercise-db/main/exercises/\(id)/\(position).jpg")
                                AsyncImage(url: url) { phase in
                                    switch phase {
                                    case .success(let image):
                                        image.resizable().scaledToFit()
                                            .accessibilityLabel(position == 0 ? "Start position" : "End position")
                                    case .failure:
                                        Label("Image unavailable", systemImage: "photo").foregroundStyle(.secondary)
                                    default: ProgressView()
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 120)
                            }
                            Text("Free Exercise DB · GitHub").font(.caption).foregroundStyle(.secondary)
                        }.padding()
                    }
                    .navigationTitle(move.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { showing = false } }
                }
            }
        }
    }
}

enum ExerciseCatalogue {
    static let terms: [String: String] = {
        guard let url = Bundle.main.url(forResource: "Exercises", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }()

    static func matches(_ query: String, training: [Workout]) -> [String] {
        var names = Dictionary(uniqueKeysWithValues: terms.keys.map { ($0.lowercased(), $0) })
        for workout in Workout.starters + training {
            for move in workout.exercises { names[move.key] = move.name }
        }
        return names.values.filter { name in
            query.isEmpty || name.localizedCaseInsensitiveContains(query) ||
                terms[name]?.localizedCaseInsensitiveContains(query) == true
        }.sorted()
    }
}

struct ExercisePicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    var replacing: Exercise? = nil
    let choose: (Exercise) -> Void

    private func select(_ name: String) {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let demo = model.document.training.sorted { $0.started > $1.started }
            .lazy.flatMap(\.exercises).first { $0.key == key && $0.demoID != nil }?.demoID
        choose(Exercise(name, demoID: demo))
        dismiss()
    }

    var body: some View {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = ExerciseCatalogue.matches(query, training: model.document.training)
        NavigationStack {
            List {
                if let replacing {
                    Section {
                        Text("Switching from \(replacing.name)").font(.headline)
                        Text("Completed sets stay logged. Remaining sets keep their reps and reset weight. Your routine stays the same.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if !query.isEmpty, query.utf16.count <= 80, query.lowercased() != replacing?.key,
                   !names.contains(where: { $0.lowercased() == query.lowercased() }) {
                    Button("Add “\(query)”") { select(query) }
                }
                ForEach(names, id: \.self) { name in
                    Button(name) { select(name) }.disabled(name.lowercased() == replacing?.key)
                }
            }
            .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search or enter any exercise")
            .navigationTitle(replacing == nil ? "Add exercise" : "Switch exercise")
            .toolbar { Button("Cancel") { dismiss() } }
        }
    }
}

struct TrainingHistory: View {
    @Environment(AppModel.self) private var model
    @State private var selected = ""

    var body: some View {
        let sessions = model.document.history
        let names = Set(sessions.flatMap { $0.exercises.map(\.name) }).sorted()
        let move = names.contains(selected) ? selected : (names.first ?? "")
        let points = sessions.reversed().compactMap { workout -> Lift? in
            let sets = workout.exercises.filter { $0.name == move }.flatMap(\.logged).filter { !$0.warmup }
            guard let best = sets.map(\.kg).max() else { return nil }
            return Lift(id: workout.id, date: workout.started, weight: best, reps: sets.map(\.reps).max() ?? 0)
        }
        List {
            if !names.isEmpty {
                Section("Personal best") {
                    Picker("Exercise", selection: Binding(get: { move }, set: { selected = $0 })) {
                        ForEach(names, id: \.self) { Text($0).tag($0) }
                    }.onChange(of: names, initial: true) { _, _ in selected = move }
                    if let best = points.map(\.weight).max() {
                        let load = best > 0
                        Text(load ? "\(best.formatted()) kg" : "\(points.map(\.reps).max() ?? 0) reps").font(.title.bold())
                        Chart(points, id: \.id) { point in
                            PointMark(x: .value("Date", point.date), y: .value(load ? "kg" : "Reps", load ? point.weight : Double(point.reps)))
                        }.frame(height: 125).foregroundStyle(CaloriePalette.mossStrong)
                        Text("Best working set per workout · warm-ups excluded").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("Only warm-ups logged. Working sets appear here.").foregroundStyle(.secondary)
                    }
                }
                Section("Workouts") {
                    ForEach(sessions) { workout in
                        NavigationLink { WorkoutDetail(workout: workout) } label: {
                            VStack(alignment: .leading) {
                                Text(workout.name).font(.headline)
                                Text(workout.details).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .overlay { if sessions.isEmpty { ContentUnavailableView("No workouts yet", systemImage: "dumbbell", description: Text("Finish a workout to see your history and personal bests.")) } }
        .navigationTitle("Training history")
    }

    private struct Lift { let id: UUID; let date: Date; let weight: Double; let reps: Int }
}

private struct WorkoutDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workout: Workout
    @State private var deleting = false
    @State private var saved = false

    var body: some View {
        List {
            Text(workout.details)
            ForEach(workout.exercises) { exercise in
                Section(exercise.name) {
                    ForEach(exercise.logged) { row in
                        LabeledContent(row.warmup ? "Warm-up" : "Working set", value: row.summary + (row.effort.map { " · RPE \($0)" } ?? ""))
                    }
                }
            }
            Button(saved ? "Routine saved" : "Save as routine") {
                Task { saved = await model.saveWorkout(workout.copy(template: true)) }
            }.disabled(saved)
            Button("Delete workout", role: .destructive) { deleting = true }
                .confirmationDialog("Delete this workout?", isPresented: $deleting) {
                    Button("Delete workout", role: .destructive) {
                        Task { if await model.saveWorkout(nil, replacing: workout) { dismiss() } }
                    }
                }
        }.navigationTitle(workout.name)
    }
}
