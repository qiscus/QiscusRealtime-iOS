//
//  QiscusRealtimeTransportMode.swift
//  QiscusRealtime
//

import Foundation

/// Realtime transport selected by the server config (/config).
public enum QiscusRealtimeTransportMode: String {
    case mqtt
    case both
    case phoenix

    /// Trims and lowercases. nil or unknown values map to `.mqtt`.
    public static func from(_ raw: String?) -> QiscusRealtimeTransportMode {
        guard let raw = raw else { return .mqtt }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return QiscusRealtimeTransportMode(rawValue: normalized) ?? .mqtt
    }

    /// True only for a wss:// URL with a non-empty host.
    public static func isValidRealtimeURL(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "wss",
              let host = components.host, !host.isEmpty else {
            return false
        }
        return true
    }
}
