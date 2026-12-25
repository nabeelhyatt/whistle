// CaptureDestination.swift
// Where a capture is sent.

import Foundation

public enum CaptureDestination: Equatable, Sendable {
    case project(id: String)
    case conductor(sessionId: String)

    public var storageValue: String {
        switch self {
        case let .project(id): return "project:\(id)"
        case let .conductor(sessionId): return "conductor:\(sessionId)"
        }
    }

    public init?(storageValue: String) {
        let parts = storageValue.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "project": self = .project(id: String(parts[1]))
        case "conductor": self = .conductor(sessionId: String(parts[1]))
        default: return nil
        }
    }
}
