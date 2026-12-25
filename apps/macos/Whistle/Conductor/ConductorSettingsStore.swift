// ConductorSettingsStore.swift
// Non-secret Conductor state: the pasted server address and the saved chats.
// Tokens live in `KeychainConductorCredentialStore`.

import Foundation
import WhistleCore

struct ConductorSettings: Codable, Equatable {
    var serverURL: URL?
    var targets: [ConductorTarget] = []
    var defaultTargetId: String?
    var hasConnected = false
}

protocol ConductorSettingsStoring: AnyObject {
    func load() -> ConductorSettings
    func save(_ settings: ConductorSettings)
}

final class UserDefaultsConductorSettingsStore: ConductorSettingsStoring {
    static let key = "WhistleConductorSettings"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> ConductorSettings {
        guard let data = defaults.data(forKey: Self.key),
              let settings = try? JSONDecoder().decode(ConductorSettings.self, from: data)
        else { return ConductorSettings() }
        return settings
    }

    func save(_ settings: ConductorSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

final class InMemoryConductorSettingsStore: ConductorSettingsStoring {
    private var settings: ConductorSettings

    init(_ settings: ConductorSettings = ConductorSettings()) {
        self.settings = settings
    }

    func load() -> ConductorSettings { settings }
    func save(_ settings: ConductorSettings) { self.settings = settings }
}
