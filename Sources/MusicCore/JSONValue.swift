import Foundation

public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let result = try? value.decode(Bool.self) {
            self = .bool(result)
        } else if let result = try? value.decode(Int64.self) {
            self = .integer(result)
        } else if let result = try? value.decode(Double.self) {
            self = .number(result)
        } else if let result = try? value.decode(String.self) {
            self = .string(result)
        } else if let result = try? value.decode([JSONValue].self) {
            self = .array(result)
        } else {
            self = .object(try value.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let result): try value.encode(result)
        case .integer(let result): try value.encode(result)
        case .number(let result): try value.encode(result)
        case .string(let result): try value.encode(result)
        case .array(let result): try value.encode(result)
        case .object(let result): try value.encode(result)
        }
    }

    /// Decode raw JSON directly without throwing/catching per-node DecodingErrors.
    public static func decode(from data: Data) throws -> JSONValue {
        let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return fromJSONObject(raw)
    }

    private static func fromJSONObject(_ value: Any) -> JSONValue {
        if value is NSNull { return .null }
        if let string = value as? String { return .string(string) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if !CFNumberIsFloatType(number as CFNumber) {
                return .integer(number.int64Value)
            }
            return .number(number.doubleValue)
        }
        if let array = value as? [Any] {
            return .array(array.map(fromJSONObject))
        }
        if let object = value as? [String: Any] {
            var result: [String: JSONValue] = [:]
            result.reserveCapacity(object.count)
            for (key, item) in object {
                result[key] = fromJSONObject(item)
            }
            return .object(result)
        }
        return .null
    }
}

public enum MusicJSON {
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            if let date = parseRFC3339Date(value) { return date }
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid RFC3339 timestamp"))
        }
        return decoder
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// Zero-allocation RFC3339 parser avoiding per-value ICU `ISO8601DateFormatter` construction.
    static func parseRFC3339Date(_ string: String) -> Date? {
        let bytes = Array(string.utf8)
        let count = bytes.count
        guard count >= 20 else { return nil }

        @inline(__always)
        func digit(_ index: Int) -> Int? {
            let b = bytes[index]
            guard b >= 48 && b <= 57 else { return nil }
            return Int(b - 48)
        }
        @inline(__always)
        func twoDigits(_ index: Int) -> Int? {
            guard let a = digit(index), let b = digit(index + 1) else { return nil }
            return a * 10 + b
        }
        @inline(__always)
        func fourDigits(_ index: Int) -> Int? {
            guard let a = twoDigits(index), let b = twoDigits(index + 2) else { return nil }
            return a * 100 + b
        }

        // YYYY-MM-DD[T|t]HH:MM:SS
        guard bytes[4] == 45, bytes[7] == 45,
            bytes[10] == 84 || bytes[10] == 116,
            bytes[13] == 58, bytes[16] == 58,
            let year = fourDigits(0),
            let month = twoDigits(5), (1...12).contains(month),
            let day = twoDigits(8),
            let hour = twoDigits(11), (0...23).contains(hour),
            let minute = twoDigits(14), (0...59).contains(minute),
            let second = twoDigits(17), (0...60).contains(second)
        else { return nil }

        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        guard (1...maxDay).contains(day) else { return nil }

        var index = 19
        var fractionalSeconds: Double = 0
        if index < count && bytes[index] == 46 { // '.'
            index += 1
            let fracStart = index
            var scale = 0.1
            while index < count, let d = digit(index) {
                if scale >= 1e-9 {
                    fractionalSeconds += Double(d) * scale
                    scale *= 0.1
                }
                index += 1
            }
            guard index > fracStart else { return nil }
        }

        guard index < count else { return nil }
        let tzOffsetSeconds: Int
        let tzByte = bytes[index]
        if tzByte == 90 || tzByte == 122 { // 'Z' or 'z'
            guard index + 1 == count else { return nil }
            tzOffsetSeconds = 0
        } else if tzByte == 43 || tzByte == 45 { // '+' or '-'
            guard index + 6 == count, bytes[index + 3] == 58,
                let tzHour = twoDigits(index + 1), (0...23).contains(tzHour),
                let tzMinute = twoDigits(index + 4), (0...59).contains(tzMinute)
            else { return nil }
            let magnitude = tzHour * 3600 + tzMinute * 60
            tzOffsetSeconds = tzByte == 43 ? magnitude : -magnitude
        } else {
            return nil
        }

        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = month + (month > 2 ? -3 : 9)
        let doy = (153 * m + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        let wholeSeconds = days * 86_400 + hour * 3_600 + minute * 60 + second - tzOffsetSeconds
        return Date(timeIntervalSince1970: TimeInterval(wholeSeconds) + fractionalSeconds)
    }
}
