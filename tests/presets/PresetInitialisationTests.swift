import XCTest
@testable import equmaczer

@MainActor
final class PresetInitialisationTests: XCTestCase {
    private let key = "equalizer.factoryPresetVersion"

    private func profile(_ body: (UserDefaults, URL) throws -> Void) throws {
        let name = "preset-init-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try body(defaults, directory)
    }

    func testUpgradeReadsDiskBeforeInstallingAndPreservesModifiedFactoryNames() throws {
        try profile { defaults, directory in
            let manager = PresetManager(storage: defaults, presetsDirectory: directory)
            var flat = FactoryPresets.flat
            flat.settings.outputGain = -7
            try manager.savePreset(flat) // Factory name becomes user-owned.
            defaults.set(0, forKey: key)
            let upgraded = PresetManager(storage: defaults, presetsDirectory: directory)
            XCTAssertEqual(upgraded.preset(named: "Flat")?.settings.outputGain, -7)
            XCTAssertEqual(upgraded.preset(named: "Flat")?.metadata.isFactoryPreset, false)
            XCTAssertEqual(upgraded.presets.count, FactoryPresets.all.count)
        }
    }

    func testCurrentSentinelWithEmptyFolderStillInstallsMissingInventory() throws {
        try profile { defaults, directory in
            _ = PresetManager(storage: defaults, presetsDirectory: directory)
            let version = defaults.integer(forKey: key)
            XCTAssertGreaterThan(version, 0)
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: file)
            }
            let recovered = PresetManager(storage: defaults, presetsDirectory: directory)
            XCTAssertEqual(recovered.presets.count, FactoryPresets.all.count)
            XCTAssertNotNil(recovered.preset(named: "Flat"))
            XCTAssertEqual(defaults.integer(forKey: key), version)
        }
    }

    func testNewerVersionSentinelIsPreservedWhileMissingFilesAreRecovered() throws {
        try profile { defaults, directory in
            defaults.set(1000, forKey: key)
            let manager = PresetManager(storage: defaults, presetsDirectory: directory)
            XCTAssertEqual(manager.presets.count, FactoryPresets.all.count)
            XCTAssertEqual(defaults.integer(forKey: key), 1000)
        }
    }

    func testIndependentInjectedProfilesDoNotShareVersionOrInventory() throws {
        try profile { a, directoryA in
            _ = PresetManager(storage: a, presetsDirectory: directoryA)
            try profile { b, directoryB in
                XCTAssertEqual(b.integer(forKey: key), 0)
                let second = PresetManager(storage: b, presetsDirectory: directoryB)
                XCTAssertEqual(second.presets.count, FactoryPresets.all.count)
                XCTAssertEqual(a.integer(forKey: key), b.integer(forKey: key))
            }
        }
    }

    func testUnreadableFactoryNameIsPreservedAndVersionIsNotCommitted() throws {
        try profile { defaults, directory in
            let file = directory.appendingPathComponent(FactoryPresets.flat.filename)
            let original = Data("user content requiring recovery".utf8)
            try original.write(to: file)
            let manager = PresetManager(storage: defaults, presetsDirectory: directory)
            XCTAssertNil(manager.preset(named: "Flat"))
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(defaults.integer(forKey: key), 0)
        }
    }

    func testFailedWritesDoNotCommitVersionAndNextInitialisationRetries() throws {
        try profile { defaults, directory in
            let blocked = directory.appendingPathComponent("blocked")
            try Data([1]).write(to: blocked) // A file cannot hold the preset directory.
            let failed = PresetManager(storage: defaults, presetsDirectory: blocked)
            XCTAssertTrue(failed.presets.isEmpty)
            XCTAssertEqual(defaults.integer(forKey: key), 0)
            try FileManager.default.removeItem(at: blocked)
            let recovered = PresetManager(storage: defaults, presetsDirectory: blocked)
            XCTAssertEqual(recovered.presets.count, FactoryPresets.all.count)
            XCTAssertGreaterThan(defaults.integer(forKey: key), 0)
        }
    }
}
