import Foundation
import XCTest

@testable import CopyClipLite

@MainActor
final class ClipboardIgnoredApplicationStoreTests: XCTestCase {
    func testFirstRunSeedsCredentialManagersAndPasswords() throws {
        let defaults = makeIsolatedDefaults()
        let store = ClipboardIgnoredApplicationStore(defaults: defaults)

        ClipboardDefaultExclusionsSeeder.seedIfNeeded(defaults: defaults, store: store)

        XCTAssertEqual(
            Set(store.load().map(\.bundleIdentifier)),
            Set(ClipboardDefaultExclusionsSeeder.applications.map(\.bundleIdentifier))
        )
        XCTAssertEqual(store.load().count, 13)
    }

    func testRemovedDefaultIsNotRestoredAfterInitialSeed() throws {
        let defaults = makeIsolatedDefaults()
        let store = ClipboardIgnoredApplicationStore(defaults: defaults)
        ClipboardDefaultExclusionsSeeder.seedIfNeeded(defaults: defaults, store: store)
        let removedIdentifier = "com.1password.1password"
        store.save(store.load().filter { $0.bundleIdentifier != removedIdentifier })

        ClipboardDefaultExclusionsSeeder.seedIfNeeded(defaults: defaults, store: store)

        XCTAssertFalse(store.load().contains { $0.bundleIdentifier == removedIdentifier })
        XCTAssertEqual(store.load().count, 12)
    }

    func testSeedPreservesExistingCustomExclusion() throws {
        let defaults = makeIsolatedDefaults()
        let store = ClipboardIgnoredApplicationStore(defaults: defaults)
        let custom = ClipboardSourceApplication(
            bundleIdentifier: "com.example.CustomSecrets",
            name: "Custom Secrets"
        )
        store.save([custom])

        ClipboardDefaultExclusionsSeeder.seedIfNeeded(defaults: defaults, store: store)

        XCTAssertTrue(store.load().contains(custom))
        XCTAssertEqual(store.load().count, 14)
    }

    func testFirstSeedIsCorrectedOnceWithoutRestoringRemovedEntries() throws {
        let defaults = makeIsolatedDefaults()
        let store = ClipboardIgnoredApplicationStore(defaults: defaults)
        // An earlier version seeded these; LastPass was seeded too, then removed by hand.
        defaults.set(true, forKey: "didSeedDefaultSourceExclusionsV1")
        store.save([
            ClipboardSourceApplication(bundleIdentifier: "com.bitwarden.desktop", name: "Bitwarden"),
            ClipboardSourceApplication(
                bundleIdentifier: "com.callpod.keepermac.KeeperPasswordManager", name: "Keeper"
            ),
            ClipboardSourceApplication(bundleIdentifier: "ch.protonmail.pass", name: "Proton Pass"),
            ClipboardSourceApplication(bundleIdentifier: "com.example.Custom", name: "Custom"),
        ])

        ClipboardDefaultExclusionsSeeder.seedIfNeeded(defaults: defaults, store: store)

        XCTAssertEqual(
            Set(store.load().map(\.bundleIdentifier)),
            [
                "com.bitwarden.desktop",
                "com.keepersecurity.passwordmanager",
                "com.callpod.keepermac.lite",
                "me.proton.pass.electron",
                "me.proton.pass.catalyst",
                "com.example.Custom",
            ]
        )

        store.save(store.load().filter { $0.bundleIdentifier != "me.proton.pass.electron" })
        ClipboardDefaultExclusionsSeeder.seedIfNeeded(defaults: defaults, store: store)
        XCTAssertFalse(store.load().contains { $0.bundleIdentifier == "me.proton.pass.electron" })
    }
}
