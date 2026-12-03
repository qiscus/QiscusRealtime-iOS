//
//  PhoenixPayload.swift
//  QiscusRealtime
//
//  Tolerant helpers to read gateway payload values (string, number, bool or object).
//

import Foundation

enum PhoenixPayload {
    static func isBoolean(_ number: NSNumber) -> Bool {
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// Number as string: integral values without fraction, booleans as "true"/"false".
    static func string(from number: NSNumber) -> String {
        if isBoolean(number) {
            return number.boolValue ? "true" : "false"
        }
        let double = number.doubleValue
        if double == double.rounded(), abs(double) < 1e15 {
            return String(number.int64Value)
        }
        return number.stringValue
    }

    /// Compact JSON string (sorted keys) of an object or array.
    static func jsonString(from value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    /// String is returned as is, numbers/bools are converted, objects/arrays become a JSON string.
    /// `nil` for missing or null values.
    static func string(_ value: Any?) -> String? {
        guard let value = value, !(value is NSNull) else { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return string(from: number) }
        return jsonString(from: value)
    }

    /// JSON object from a JSON string (the gateway's inner `payload`, e.g. resync and transport_changed)
    /// or an object. Empty for anything else.
    static func object(_ value: Any?) -> [String: Any] {
        if let object = value as? [String: Any] { return object }
        guard let text = value as? String, let data = text.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data, options: []),
              let object = decoded as? [String: Any] else {
            return [:]
        }
        return object
    }

    /// Number from a JSON number or numeric string.
    static func double(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, !isBoolean(number) { return number.doubleValue }
        if let string = value as? String { return Double(string.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// Mirrors MQTT typing: payload "1" is typing, anything that is not a non zero integer is not typing.
    /// Also accepts JSON numbers and booleans.
    static func isTyping(_ value: Any?) -> Bool {
        guard let value = value, !(value is NSNull) else { return false }
        if let number = value as? NSNumber {
            if isBoolean(number) { return number.boolValue }
            return number.doubleValue != 0
        }
        if let string = value as? String {
            return (Int(string) ?? 0) != 0
        }
        return false
    }
}
