import Darwin
import Foundation
import Testing
@testable import BarXCore

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("barx-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

struct ConfigStoreTests {
    @Test func roundTripsConfigAndAppliesStrictPermissions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let nestedDir = dir.appendingPathComponent("sub", isDirectory: true)
        let fileURL = nestedDir.appendingPathComponent("config.json")
        let store = BarXConfigStore(url: fileURL)

        // Missing file yields defaults.
        #expect(store.load() == BarXConfig())

        let config = BarXConfig(
            appRules: ["com.example.a": .hidden, "com.example.b": .alwaysHidden],
            defaultVisibility: .visible,
            hiddenSystemItems: [SystemItemID.wifi.rawValue, SystemItemID.sound.rawValue],
            revealMode: .inlineExpand,
            autoRehideSeconds: 8.5,
            hoverToReveal: true,
            clockZoneFixEnabled: false,
            clockZoneWidth: 180,
            hideProtectionIndicator: true,
            ipcEnabled: false,
            iconStyle: .chevron
        )
        try store.save(config)
        #expect(store.load() == config)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: nestedDir.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirPerms == 0o700)

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(filePerms == 0o600)
    }

    @Test func fallsBackToDefaultsOnCorruptJSONAndSavesBackup() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("config.json")
        try Data("{broken json".utf8).write(to: fileURL)

        let store = BarXConfigStore(url: fileURL)
        #expect(store.load() == BarXConfig())

        let items = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(items.contains { $0.hasPrefix("config.json.corrupt-") })
    }

    @Test func unknownEnumValuePreservesOtherConfigFields() throws {
        let json = Data(#"{"defaultVisibility":"hidden","iconStyle":"future-style","appRules":{"com.a":"always-hidden","com.b":"unknown-tier"}}"#.utf8)
        let decoded = try JSONDecoder().decode(BarXConfig.self, from: json)
        #expect(decoded.defaultVisibility == .hidden)
        #expect(decoded.iconStyle == .ellipsis)
        #expect(decoded.appRules == ["com.a": .alwaysHidden])
    }

    @Test func partialJSONDecodesMissingFieldsWithDefaults() throws {
        let partial = Data(#"{"defaultVisibility":"hidden"}"#.utf8)
        let decoded = try JSONDecoder().decode(BarXConfig.self, from: partial)
        #expect(decoded.defaultVisibility == .hidden)
        #expect(decoded.schemaVersion == 2)
        #expect(decoded.revealMode == .floatingBar)
        #expect(decoded.autoRehideSeconds == 5.0)
        #expect(decoded.clockZoneFixEnabled == true)
        #expect(decoded.toggleHotKey == .defaultToggle)
        #expect(decoded.searchHotKey == .defaultSearch)
    }

    @Test func managedHiddenLedgerRoundTripsAndClears() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("state/managed-hidden.json")
        let store = ManagedHiddenLedgerStore(url: fileURL)

        #expect(store.load().isEmpty)
        try store.save(["com.example.b", "com.example.a"])
        #expect(store.load() == ["com.example.a", "com.example.b"])

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(filePerms == 0o600)

        store.clear()
        #expect(store.load().isEmpty)
        #expect(store.loadChecked() == .missing)
    }

    @Test func managedHiddenLedgerReportsCorruptionWithoutDeletingFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("managed-hidden.json")
        let corruptPayload = Data("{not-an-array".utf8)
        try corruptPayload.write(to: fileURL)

        let store = ManagedHiddenLedgerStore(url: fileURL)
        switch store.loadChecked() {
        case .corrupt:
            break
        default:
            Issue.record("Expected corrupt ledger load result")
        }
        #expect(try Data(contentsOf: fileURL) == corruptPayload)
    }

    @Test func upgradesLegacySchemaVersionOnDecode() throws {
        let legacy = Data(#"{"schemaVersion":1,"defaultVisibility":"hidden"}"#.utf8)
        let decoded = try JSONDecoder().decode(BarXConfig.self, from: legacy)
        #expect(decoded.schemaVersion == BarXConfig.currentSchemaVersion)
        #expect(decoded.defaultVisibility == .hidden)
    }
}
