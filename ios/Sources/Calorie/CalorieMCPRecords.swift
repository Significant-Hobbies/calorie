import Foundation
import CalorieCore

/// The narrow JSON vocabulary used by the existing private-iCloud MCP contract.
/// Values are kept verbatim so unknown native fields survive a permitted patch.
enum CalorieMCPValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([Self]), object([String: Self])

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([Self].self) { self = .array(array) }
        else { self = .object(try value.decode([String: Self].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case let .bool(bool): try value.encode(bool)
        case let .number(number): try value.encode(number)
        case let .string(string): try value.encode(string)
        case let .array(array): try value.encode(array)
        case let .object(object): try value.encode(object)
        }
    }

    var string: String? { if case let .string(value) = self { value } else { nil } }
    var number: Double? { if case let .number(value) = self { value } else { nil } }
    var object: [String: Self]? { if case let .object(value) = self { value } else { nil } }
}

typealias CalorieMCPFields = [String: CalorieMCPValue]

enum CalorieMCPError: String, Error {
    case invalidInput = "invalid_input"
    case invalidRecord = "invalid_response"
    case notFound = "not_found"
    case conflict
    case unavailable
    case indeterminate = "execution_unconfirmed"
}

enum CalorieMCPKind: String, Codable, Hashable, Sendable {
    case food, foodEntry

    var prefix: String { self == .food ? "food" : "entry" }
    var fields: Set<String> {
        switch self {
        case .food:
            ["name", "servingName", "servingGrams", "nutrients", "isFavorite", "isArchived", "isCustom",
             "isPackaged", "labels", "defaultAmount", "lastUsedAt"]
        case .foodEntry:
            ["foodID", "foodName", "meal", "timestamp", "servings", "nutrients", "isPackaged", "labels"]
        }
    }
}

struct CalorieMCPKey: Hashable, Sendable {
    let kind: CalorieMCPKind
    let id: UUID
    var recordName: String { "\(kind.prefix)-\(id.uuidString.lowercased())" }
}

struct CalorieMCPRecord: Equatable, Sendable {
    let key: CalorieMCPKey
    let version: String
    let modifiedAt: Int64
    /// Includes the native identity and recordType. Nil is a mirror tombstone.
    let payload: CalorieMCPFields?

    var data: CalorieMCPFields? { payload.map { $0.filter { key.kind.fields.contains($0.key) } } }
    var publicValue: CalorieMCPValue {
        .object([
            "kind": .string(key.kind.rawValue), "id": .string(key.id.uuidString.lowercased()),
            "version": .string(version), "modifiedAt": .number(Double(modifiedAt)),
            "data": data.map(CalorieMCPValue.object) ?? .null,
        ])
    }
}

struct CalorieMCPWrite: Equatable, Sendable {
    let key: CalorieMCPKey
    let expectedVersion: String?
    let modifiedAt: Int64
    let payload: CalorieMCPFields?
}

/// Validation mirrors the existing Worker schemas for the two qualified record kinds.
/// Domain nutrition scaling and Meal values come from CalorieCore.
enum CalorieMCPRecordSchema {
    static func key(_ args: CalorieMCPFields) throws -> CalorieMCPKey {
        guard let rawKind = args["kind"]?.string, let kind = CalorieMCPKind(rawValue: rawKind),
              let id = try? uuid(args["id"]) else { throw CalorieMCPError.invalidInput }
        return CalorieMCPKey(kind: kind, id: id)
    }

    static func uuid(_ value: CalorieMCPValue?) throws -> UUID {
        guard let raw = value?.string, raw.count == 36, let result = UUID(uuidString: raw) else {
            throw CalorieMCPError.invalidInput
        }
        return result
    }

    static func positive(_ value: CalorieMCPValue?) throws -> Double {
        guard let amount = value?.number, amount.isFinite, amount > 0 else { throw CalorieMCPError.invalidInput }
        return amount
    }

    static func meal(_ value: CalorieMCPValue?) throws -> Meal {
        guard let raw = value?.string, let meal = Meal(rawValue: raw) else { throw CalorieMCPError.invalidInput }
        return meal
    }

    static func timestamp(_ value: CalorieMCPValue?) throws -> String {
        guard let raw = value?.string,
              raw.range(of: #"^\d{4}-\d{2}-\d{2}T([01]\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?(Z|[+-]([01]\d|2[0-3]):[0-5]\d)$"#, options: .regularExpression) != nil,
              hasValidCalendarDate(raw) else {
            throw CalorieMCPError.invalidInput
        }
        // The native mirror stores whole UTC seconds. Drop fractional
        // precision before parsing and support ISO timestamps at minute precision.
        var normalized = raw.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        let timezoneStart = normalized.index(normalized.startIndex, offsetBy: 16)
        if normalized[timezoneStart] != ":" {
            normalized.insert(contentsOf: ":00", at: timezoneStart)
        }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime]
        guard let date = format.date(from: normalized) else { throw CalorieMCPError.invalidInput }
        return format.string(from: date)
    }

    private static func hasValidCalendarDate(_ raw: String) -> Bool {
        let prefix = String(raw.prefix(10))
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy-MM-dd"
        format.isLenient = false
        guard let date = format.date(from: prefix) else { return false }
        return format.string(from: date) == prefix
    }

    static func nutrients(_ value: CalorieMCPValue?) throws -> Nutrients {
        guard let fields = value?.object,
              Set(fields.keys) == Set(["calories", "protein", "carbohydrates", "fat", "fibre"]) else {
            throw CalorieMCPError.invalidInput
        }
        func amount(_ name: String) throws -> Double {
            guard let number = fields[name]?.number, number.isFinite, number >= 0 else { throw CalorieMCPError.invalidInput }
            return number
        }
        return try Nutrients(calories: amount("calories"), protein: amount("protein"),
                             carbohydrates: amount("carbohydrates"), fat: amount("fat"), fibre: amount("fibre"))
    }

    static func nutritionValue(_ nutrients: Nutrients) throws -> CalorieMCPValue {
        let fields: CalorieMCPFields = ["calories": .number(nutrients.calories), "protein": .number(nutrients.protein),
            "carbohydrates": .number(nutrients.carbohydrates), "fat": .number(nutrients.fat), "fibre": .number(nutrients.fibre)]
        let result = CalorieMCPValue.object(fields)
        _ = try self.nutrients(result) // Multiplication must not create non-finite JSON.
        return result
    }

    private static func text(_ value: CalorieMCPValue) throws -> CalorieMCPValue {
        guard let raw = value.string else { throw CalorieMCPError.invalidInput }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf16.count <= 200 else { throw CalorieMCPError.invalidInput }
        return .string(trimmed)
    }

    static func validate(_ fields: CalorieMCPFields, kind: CalorieMCPKind, partial: Bool) throws -> CalorieMCPFields {
        guard Set(fields.keys).isSubset(of: kind.fields) else { throw CalorieMCPError.invalidInput }
        let required: Set<String> = kind == .food
            ? ["name", "servingName", "nutrients", "isFavorite", "isArchived", "isCustom"]
            : ["foodID", "foodName", "meal", "timestamp", "servings", "nutrients"]
        guard partial || required.isSubset(of: Set(fields.keys)) else { throw CalorieMCPError.invalidInput }
        var result: CalorieMCPFields = [:]
        for (key, value) in fields {
            result[key] = value == .null && !required.contains(key) ? value : try validateField(key, value: value)
        }
        return result
    }

    private static func validateField(_ key: String, value: CalorieMCPValue) throws -> CalorieMCPValue {
        switch key {
        case "name", "servingName", "foodName": return try text(value)
        case "servingGrams", "defaultAmount", "servings": return .number(try positive(value))
        case "isFavorite", "isArchived", "isCustom", "isPackaged":
            guard case .bool = value else { throw CalorieMCPError.invalidInput }
            return value
        case "labels":
            guard case let .array(values) = value, values.count <= 30 else { throw CalorieMCPError.invalidInput }
            return .array(try values.map(text))
        case "lastUsedAt", "timestamp": return .string(try timestamp(value))
        case "foodID": return .string(try uuid(value).uuidString)
        case "meal": return .string(try meal(value).rawValue)
        case "nutrients": return try nutritionValue(nutrients(value))
        default: throw CalorieMCPError.invalidInput
        }
    }

    static func payload(_ fields: CalorieMCPFields, key: CalorieMCPKey) throws -> CalorieMCPFields {
        var result = try validate(fields, kind: key.kind, partial: false)
        result["id"] = .string(key.id.uuidString)
        result["recordType"] = .string(key.kind.rawValue)
        return result
    }

    static func validateIdentity(_ payload: CalorieMCPFields?, key: CalorieMCPKey) throws {
        guard let payload else { return }
        guard payload["recordType"] == .string(key.kind.rawValue),
              (try? uuid(payload["id"])) == key.id else { throw CalorieMCPError.invalidRecord }
    }
}
