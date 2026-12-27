import Foundation

public struct TrainingSet: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var kg: Double
    public var reps: Int
    public var warmup: Bool
    public var effort: Int?
    public var completed: Date?

    public init(kg: Double = 0, reps: Int = 8, warmup: Bool = false, effort: Int? = nil) {
        id = UUID()
        self.kg = kg
        self.reps = reps
        self.warmup = warmup
        self.effort = effort
    }

    public var isValid: Bool {
        (0...5000).contains(kg) && (1...9999).contains(reps) && (effort.map { (1...10).contains($0) } ?? true)
    }

    public var summary: String {
        kg == 0 ? "BW × \(reps)" : "\(kg.formatted()) × \(reps)"
    }

    public var fresh: Self { Self(kg: kg, reps: reps, warmup: warmup) }
}

public struct Exercise: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var sets: [TrainingSet]
    public var paired: Bool
    public var demoID: String?

    public var hasValidDemo: Bool {
        guard let demoID else { return true }
        return (1...96).contains(demoID.utf8.count) &&
            demoID.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 95 || $0 == 45 }
    }

    public init(_ name: String, sets: [TrainingSet] = [TrainingSet()], paired: Bool = false, demoID: String? = nil) {
        id = UUID()
        self.name = name
        self.sets = sets
        self.paired = paired
        self.demoID = demoID
    }

    public var key: String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    public var logged: [TrainingSet] { sets.filter { $0.completed != nil } }
}

public struct Workout: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var started: Date
    public var ended: Date?
    public var restUntil: Date?
    public var exercises: [Exercise]
    public var template: Bool

    public init(_ name: String, exercises: [Exercise] = [], template: Bool = false, now: Date = .now) {
        id = UUID()
        self.name = name
        self.exercises = exercises
        self.template = template
        started = now
    }

    public var active: Bool { !template && ended == nil }
    public var count: Int { exercises.reduce(0) { $0 + $1.logged.count } }
    public var isValid: Bool {
        let rows = exercises.flatMap(\.sets)
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf16.count <= 80 &&
            exercises.count <= 40 && rows.count <= 200 && rows.allSatisfy(\.isValid) &&
            Set(rows.map(\.id)).count == rows.count && Set(exercises.map(\.id)).count == exercises.count &&
            exercises.allSatisfy { $0.hasValidDemo && !$0.key.isEmpty && $0.name.utf16.count <= 80 && !$0.sets.isEmpty } &&
            (ended.map { $0 >= started && count > 0 && !template } ?? true)
    }

    public func copy(template: Bool = false, now: Date = .now) -> Workout {
        Workout(name, exercises: exercises.map {
            Exercise($0.name, sets: $0.sets.map(\.fresh), paired: $0.paired, demoID: $0.demoID)
        }, template: template, now: now)
    }

    public mutating func switchExercise(_ original: Exercise, to replacement: Exercise) -> Bool {
        guard active, let index = exercises.firstIndex(of: original),
              !replacement.key.isEmpty, replacement.key != original.key,
              replacement.name.utf16.count <= 80, replacement.hasValidDemo else { return false }
        // A weight or effort for one movement is not a target for a different movement.
        let remaining = original.sets.filter { $0.completed == nil }.map {
            TrainingSet(reps: $0.reps, warmup: $0.warmup)
        }
        guard !remaining.isEmpty else { return false }
        let logged = original.logged
        let next = Exercise(replacement.name, sets: remaining, paired: original.paired, demoID: replacement.demoID)
        if logged.isEmpty {
            exercises[index] = next
        } else {
            guard exercises.count < 40 else { return false }
            exercises[index].sets = logged
            exercises.insert(next, at: index + 1)
        }
        return true
    }

    public mutating func finish(at date: Date = .now) {
        guard active, count > 0 else { return }
        for index in exercises.indices { exercises[index].sets = exercises[index].logged }
        exercises.removeAll { $0.sets.isEmpty }
        ended = max(date, started)
        restUntil = nil
    }
}

public extension CalorieDocument {
    var training: [Workout] { workouts ?? [] }
    var history: [Workout] { training.filter { $0.ended != nil }.sorted { $0.started > $1.started } }
    var currentWorkout: Workout? { training.filter(\.active).max { $0.started < $1.started } }

    mutating func updateWorkout(from previous: Workout?, to next: Workout?) throws {
        guard let id = previous?.id ?? next?.id, next == nil || (next?.id == id && next?.isValid == true),
              training.first(where: { $0.id == id }) == previous,
              previous != nil || next?.active != true || currentWorkout == nil else { throw TrainingError.changed }
        var result = training.filter { $0.id != id }
        if let next { result.append(next) }
        workouts = result
    }
}

private enum TrainingError: LocalizedError {
    case changed
    var errorDescription: String? {
        "Check your latest workout before saving. Use up to 40 exercises and 200 sets."
    }
}
