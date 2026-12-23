import Foundation

final class ClipboardIgnoredApplicationStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    init(defaults: UserDefaults, key: String = "ignoredApplications") {
        self.defaults = defaults
        self.key = key
    }

    func load() -> [ClipboardSourceApplication] {
        lock.lock()
        defer { lock.unlock() }

        guard let data = defaults.data(forKey: key),
            let applications = try? JSONDecoder().decode(
                [ClipboardSourceApplication].self,
                from: data
            )
        else {
            return []
        }
        return applications.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func save(_ applications: [ClipboardSourceApplication]) {
        lock.lock()
        defer { lock.unlock() }

        guard let data = try? JSONEncoder().encode(applications) else { return }
        defaults.set(data, forKey: key)
    }
}

@MainActor
enum ClipboardDefaultExclusionsSeeder {
    /// Some managers ship under a second identifier, for example in the App Store.
    static let applications = [
        application("com.1password.1password", "1Password"),
        application("com.agilebits.onepassword7", "1Password 7"),
        application("com.bitwarden.desktop", "Bitwarden"),
        application("org.keepassxc.keepassxc", "KeePassXC"),
        application("com.keepersecurity.passwordmanager", "Keeper"),
        application("com.callpod.keepermac.lite", "Keeper (App Store)"),
        application("com.dashlane.Dashlane", "Dashlane"),
        application("com.dashlane.dashlanephonefinal", "Dashlane (App Store)"),
        application("com.lastpass.LastPass", "LastPass"),
        application("com.lastpass.lastpassmacdesktop", "LastPass (Desktop)"),
        application("me.proton.pass.electron", "Proton Pass"),
        application("me.proton.pass.catalyst", "Proton Pass for Safari"),
        application("com.apple.Passwords", "Passwords"),
    ]

    private static let defaultsKey = "didSeedDefaultSourceExclusionsV1"
    private static let correctionKey = "didCorrectDefaultSourceExclusionsV2"

    /// The first seed used identifiers that no Mac app has for Keeper and Proton Pass, and
    /// missed the second identifier of others. Keyed by the entry it seeded.
    private static let additionsBySeededIdentifier = [
        "com.1password.1password": ["com.agilebits.onepassword7"],
        "com.callpod.keepermac.KeeperPasswordManager": [
            "com.keepersecurity.passwordmanager",
            "com.callpod.keepermac.lite",
        ],
        "com.dashlane.Dashlane": ["com.dashlane.dashlanephonefinal"],
        "com.lastpass.LastPass": ["com.lastpass.lastpassmacdesktop"],
        "ch.protonmail.pass": ["me.proton.pass.electron", "me.proton.pass.catalyst"],
    ]
    private static let unusedSeededIdentifiers: Set<String> = [
        "com.callpod.keepermac.KeeperPasswordManager",
        "ch.protonmail.pass",
    ]

    static func seedIfNeeded(
        defaults: UserDefaults,
        store: ClipboardIgnoredApplicationStore
    ) {
        if !defaults.bool(forKey: defaultsKey) {
            store.save(adding(applications, to: store.load()))
            defaults.set(true, forKey: defaultsKey)
        } else if !defaults.bool(forKey: correctionKey) {
            store.save(correctingFirstSeed(store.load()))
        }
        defaults.set(true, forKey: correctionKey)
    }

    /// Only entries that are still in the list are corrected, so a removed one stays removed.
    private static func correctingFirstSeed(
        _ current: [ClipboardSourceApplication]
    ) -> [ClipboardSourceApplication] {
        let additions = Set(
            current.flatMap { additionsBySeededIdentifier[$0.bundleIdentifier] ?? [] }
        )
        return adding(
            applications.filter { additions.contains($0.bundleIdentifier) },
            to: current.filter { !unusedSeededIdentifiers.contains($0.bundleIdentifier) }
        )
    }

    private static func adding(
        _ additions: [ClipboardSourceApplication],
        to current: [ClipboardSourceApplication]
    ) -> [ClipboardSourceApplication] {
        let currentIdentifiers = Set(current.map(\.bundleIdentifier))
        return current + additions.filter { !currentIdentifiers.contains($0.bundleIdentifier) }
    }

    private static func application(
        _ bundleIdentifier: String,
        _ name: String
    ) -> ClipboardSourceApplication {
        ClipboardSourceApplication(bundleIdentifier: bundleIdentifier, name: name)
    }
}
