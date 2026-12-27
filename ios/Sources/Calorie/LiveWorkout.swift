import CalorieCore
import SwiftUI

struct LiveWorkout: View {
    @Environment(AppModel.self) private var model
    let workout: Workout
    let minimize: () -> Void
    @State private var adding = false
    @State private var switching: Exercise?
    @State private var finishing = false
    @State private var discarding = false
    @State private var editing: Edit?
    @State private var busy = false
    @State private var name = ""
    @State private var renaming = false

    private var freeSets: Int {
        200 - workout.exercises.reduce(0) { $0 + $1.sets.count }
    }

    private struct Edit: Identifiable {
        let move: Exercise
        let set: TrainingSet
        var id: UUID { self.set.id }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                Button {
                    name = workout.name
                    renaming = true
                } label: {
                    HStack {
                        Text(workout.name).font(CalorieType.largeTitle.bold())
                        Image(systemName: "pencil").foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain)
                RestBar(until: workout.restUntil, count: workout.count) { date in
                    change { $0.restUntil = date }
                }
                ForEach(Array(workout.exercises.enumerated()), id: \.element.id) { index, move in
                    exercise(move, index: index)
                }
                Button { adding = true } label: { Label("Add exercise", systemImage: "plus") }
                    .trainingAction().disabled(workout.exercises.count >= 40 || freeSets == 0)
                Button("Discard workout", role: .destructive) { discarding = true }
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding(18).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }
        .allowsHitTesting(!busy)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: minimize) {
                    HStack {
                        Image(systemName: "chevron.down")
                        Text(workout.started, style: .timer).monospacedDigit().frame(minWidth: 74)
                    }
                }.accessibilityLabel("Minimize workout")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Finish") { finishing = true }.disabled(workout.count == 0 || busy)
            }
        }
        .confirmationDialog("Save \(workout.count) completed \(workout.count == 1 ? "set" : "sets")? Unchecked sets will be left out.", isPresented: $finishing, titleVisibility: .visible) {
            Button("Finish workout") { change { $0.finish() } }
        }
        .confirmationDialog("Discard all sets?", isPresented: $discarding, titleVisibility: .visible) {
            Button("Discard workout", role: .destructive) {
                Task {
                    if !(await model.saveWorkout(nil, replacing: workout)), model.message == nil {
                        model.message = "Couldn’t discard this workout. Try again."
                    }
                }
            }
        }
        .alert("Workout name", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Save") { change { $0.name = name } }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf16.count > 80)
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $adding) {
            ExercisePicker { move in
                let last = previous(move.name)?.logged.map(\.fresh) ?? []
                change { $0.exercises.append(Exercise(move.name, sets: last.isEmpty ? [TrainingSet()] : Array(last.prefix(freeSets)), demoID: move.demoID)) }
            }
        }
        .sheet(item: $switching) { original in
            ExercisePicker(replacing: original) { replacement in
                var next = workout
                guard next.switchExercise(original, to: replacement) else {
                    model.message = "This exercise changed. Check the remaining sets and try again."
                    return
                }
                change { $0 = next }
            }
        }
        .sheet(item: $editing) { edit in
            SetEditor(title: edit.move.name, row: edit.set) { replacement in
                var next = workout
                guard let i = next.exercises.firstIndex(of: edit.move),
                      let j = edit.move.sets.firstIndex(of: edit.set) else { return false }
                if let replacement {
                    next.exercises[i].sets[j] = replacement
                    if edit.set.completed == nil && replacement.completed != nil { next.restUntil = Date.now.addingTimeInterval(90) }
                } else {
                    next.exercises[i].sets.remove(at: j)
                    if next.exercises[i].sets.isEmpty { next.exercises.remove(at: i) }
                }
                return await model.saveWorkout(next, replacing: workout)
            }
        }
    }

    private func previous(_ title: String) -> Exercise? {
        for session in model.document.history {
            if let match = session.exercises.first(where: { $0.name == title }) { return match }
        }
        return nil
    }

    private func change(_ edit: (inout Workout) -> Void) {
        guard !busy else { return }
        var next = workout
        edit(&next)
        busy = true
        Task {
            defer { busy = false }
            guard await model.saveWorkout(next, replacing: workout) else {
                if model.message == nil { model.message = "Couldn’t update the workout. Your last saved sets are still here." }
                return
            }
        }
    }

    private func exercise(_ move: Exercise, index: Int) -> some View {
        let last = previous(move.name)?.logged ?? []
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading) {
                    if move.paired, index > 0 {
                        Text("Superset with \(workout.exercises[index - 1].name)").font(.caption).foregroundStyle(CaloriePalette.mossStrong)
                    }
                    Text(move.name).font(CalorieType.title3.bold())
                }
                Spacer()
                ExerciseDemo(move: move)
                Menu {
                    Button("Switch exercise", systemImage: "arrow.triangle.2.circlepath") { switching = move }
                        .disabled(move.logged.count == move.sets.count || (!move.logged.isEmpty && workout.exercises.count >= 40))
                    if index > 0 {
                        Button(move.paired ? "Unpair" : "Superset with previous") { change { $0.exercises[index].paired.toggle() } }
                    }
                    Button("Remove exercise", role: .destructive) { change { $0.exercises.remove(at: index) } }
                        .disabled(!move.logged.isEmpty)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }.accessibilityLabel("Options for \(move.name)")
            }
            HStack {
                Text("Set").frame(width: 32)
                Text("Previous").frame(maxWidth: .infinity)
                Text("kg").frame(maxWidth: .infinity)
                Text("Reps").frame(maxWidth: .infinity)
                Image(systemName: "checkmark").frame(width: 44)
            }.font(.footnote).foregroundStyle(.secondary)
            ForEach(Array(move.sets.enumerated()), id: \.element.id) { position, row in
                HStack {
                    Button { editing = Edit(move: move, set: row) } label: {
                        HStack {
                            Text(row.warmup ? "W" : "\(position + 1)").frame(width: 32)
                            Text(position < last.count ? last[position].summary : "—")
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.65)
                                .frame(maxWidth: .infinity)
                            cell(row.kg == 0 ? "BW" : row.kg.formatted())
                            cell(String(row.reps))
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHint("Edit weight, reps, warm-up and effort")
                    Button {
                        change {
                            let done = row.completed == nil
                            $0.exercises[index].sets[position].completed = done ? .now : nil
                            if done { $0.restUntil = Date.now.addingTimeInterval(90) }
                        }
                    } label: {
                        Image(systemName: row.completed == nil ? "circle" : "checkmark.circle.fill")
                            .font(.title).frame(width: 44, height: 44)
                    }.accessibilityLabel("\(row.completed == nil ? "Complete" : "Undo") set \(position + 1) of \(move.name)")
                }
                .monospacedDigit().foregroundStyle(row.completed == nil ? CaloriePalette.leaf : CaloriePalette.mossStrong)
            }
            Button {
                change { $0.exercises[index].sets.append(move.sets.last?.fresh ?? TrainingSet()) }
            } label: {
                Label("Add set", systemImage: "plus").font(.subheadline.bold())
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(CaloriePalette.surface, in: RoundedRectangle(cornerRadius: 13))
            }.disabled(freeSets == 0)
        }
    }

    private func cell(_ value: String) -> some View {
        Text(value).lineLimit(1).minimumScaleFactor(0.65).frame(maxWidth: .infinity, minHeight: 44)
            .background(CaloriePalette.surfaceStrong, in: RoundedRectangle(cornerRadius: 11))
    }
}

private struct RestBar: View {
    @State private var expired: Date?
    let until: Date?
    let count: Int
    let update: (Date?) -> Void

    var body: some View {
        HStack {
            if let until, expired != until, until > .now {
                Label { Text(timerInterval: Date.distantPast...until, countsDown: true).monospacedDigit().font(.title3.bold()) }
                    icon: { Image(systemName: "timer") }
                Spacer()
                Button("+ 15s") { update(until.addingTimeInterval(15)) }
                Button("Skip") { update(nil) }.padding(.leading, 10)
            } else {
                Text("\(count) \(count == 1 ? "set" : "sets") logged")
                Spacer()
                Button("Rest 90s") { update(Date.now.addingTimeInterval(90)) }
            }
        }
        .frame(minHeight: 44).padding(.horizontal, 16).padding(.vertical, 5)
        .background(CaloriePalette.sky, in: RoundedRectangle(cornerRadius: 15))
        .task(id: until) {
            guard let until else { return }
            do { try await Task.sleep(for: .seconds(max(0, min(86400, until.timeIntervalSinceNow)))) } catch { return }
            if until <= Date.now { expired = until }
        }
    }
}

private struct SetEditor: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State var row: TrainingSet
    let save: (TrainingSet?) async -> Bool
    @State private var failed = false
    @State private var busy = false
    @State private var deleting = false
    @State private var weight = ""
    @State private var reps = ""

    private func submit(_ replacement: TrainingSet?) {
        guard !busy else { return }
        busy = true
        Task {
            if await save(replacement) { dismiss() } else { failed = true }
            busy = false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Set") {
                    LabeledContent("Weight (kg)") { TextField("0 for bodyweight", text: $weight).keyboardType(.decimalPad) }
                    LabeledContent("Reps") { TextField("Reps", text: $reps).keyboardType(.numberPad) }
                    Toggle("Warm-up", isOn: $row.warmup)
                    Picker("Effort (RPE)", selection: $row.effort) {
                        Text("Optional").tag(nil as Int?)
                        ForEach(1...10, id: \.self) { value in Text("\(value)").tag(Optional(value)) }
                    }
                }.multilineTextAlignment(.trailing)
                if failed { Text("Check weight and reps, then try again. Your saved set is unchanged.") }
                if row.completed == nil {
                    Button("Log set") { commit(log: true) }
                }
                Button("Delete set", role: .destructive) { deleting = true }
                    .confirmationDialog("Delete this set?", isPresented: $deleting) {
                        Button("Delete set", role: .destructive) { submit(nil) }
                    }
            }
            .disabled(busy)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { commit(log: false) }.disabled(busy) }
            }
            .onAppear { weight = row.kg == 0 ? "" : String(row.kg); reps = String(row.reps) }
        }.presentationDetents([.medium, .large])
    }

    private func commit(log: Bool) {
        guard let kg = Double((weight.isEmpty && row.kg == 0 ? "0" : weight).replacingOccurrences(of: ",", with: ".")), let number = Int(reps) else { failed = true; return }
        var result = row
        result.kg = kg
        result.reps = number
        guard result.isValid else { failed = true; return }
        if log { result.completed = .now }
        submit(result)
    }
}
