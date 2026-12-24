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

    @Test func skipsRedundantDiskWritesWhenContentUnchangedAndRepairsPermissions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("cfg/config.json")
        let configStore = BarXConfigStore(url: configURL)
        let config = BarXConfig(autoRehideSeconds: 12, clockZoneWidth: 240)
        try configStore.save(config)

        var statBefore = stat()
        #expect(lstat(configURL.path, &statBefore) == 0)

        // Saving identical config should not replace the inode or rewrite the file.
        try configStore.save(config)
        var statAfter = stat()
        #expect(lstat(configURL.path, &statAfter) == 0)
        #expect(statBefore.st_ino == statAfter.st_ino)
        #expect(statBefore.st_mtimespec.tv_sec == statAfter.st_mtimespec.tv_sec)
        #expect(statBefore.st_mtimespec.tv_nsec == statAfter.st_mtimespec.tv_nsec)

        // Loosened permissions must still be restored to 0600 without rewriting the inode.
        #expect(chmod(configURL.path, 0o644) == 0)
        try configStore.save(config)
        var statRepaired = stat()
        #expect(lstat(configURL.path, &statRepaired) == 0)
        #expect(statRepaired.st_ino == statBefore.st_ino)
        #expect((statRepaired.st_mode & 0o7777) == 0o600)

        // Ledger store also skips redundant writes when unchanged.
        let ledgerURL = dir.appendingPathComponent("state/managed-hidden.json")
        let ledgerStore = ManagedHiddenLedgerStore(url: ledgerURL)
        try ledgerStore.save(["com.a", "com.b"])
        var ledgerBefore = stat()
        #expect(lstat(ledgerURL.path, &ledgerBefore) == 0)

        try ledgerStore.save(["com.b", "com.a"])
        var ledgerAfter = stat()
        #expect(lstat(ledgerURL.path, &ledgerAfter) == 0)
        #expect(ledgerBefore.st_ino == ledgerAfter.st_ino)
        #expect((ledgerAfter.st_mode & 0o7777) == 0o600)
    }

    @Test func guardsOutOfRangeAndNonFiniteNumericFieldsOnDecode() throws {
        let outOfRangeJSON = Data(#"{"autoRehideSeconds":-5,"clockZoneWidth":5000,"defaultVisibility":"hidden"}"#.utf8)
        let decoded1 = try JSONDecoder().decode(BarXConfig.self, from: outOfRangeJSON)
        #expect(decoded1.autoRehideSeconds == BarXConfig().autoRehideSeconds)
        #expect(decoded1.clockZoneWidth == BarXConfig().clockZoneWidth)
        #expect(decoded1.defaultVisibility == .hidden)

        let boundaryJSON = Data(#"{"autoRehideSeconds":0,"clockZoneWidth":140}"#.utf8)
        let boundaryLow = try JSONDecoder().decode(BarXConfig.self, from: boundaryJSON)
        #expect(boundaryLow.autoRehideSeconds == 0)
        #expect(boundaryLow.clockZoneWidth == 140)

        let boundaryHighJSON = Data(#"{"autoRehideSeconds":300,"clockZoneWidth":360}"#.utf8)
        let boundaryHigh = try JSONDecoder().decode(BarXConfig.self, from: boundaryHighJSON)
        #expect(boundaryHigh.autoRehideSeconds == 300)
        #expect(boundaryHigh.clockZoneWidth == 360)

        // Verify true NaN / +Inf / -Inf via JSON non-conforming float strategy and PropertyListDecoder.
        let nonConformingDecoder = JSONDecoder()
        nonConformingDecoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Inf",
            negativeInfinity: "-Inf",
            nan: "NaN"
        )
        for bad in ["\"NaN\"", "\"Inf\"", "\"-Inf\""] {
            let json = Data("{\"autoRehideSeconds\":\(bad),\"clockZoneWidth\":\(bad)}".utf8)
            let decoded = try nonConformingDecoder.decode(BarXConfig.self, from: json)
            #expect(decoded.autoRehideSeconds == BarXConfig().autoRehideSeconds)
            #expect(decoded.clockZoneWidth == BarXConfig().clockZoneWidth)
        }

        let plistWithNonFinite = try PropertyListSerialization.data(
            fromPropertyList: [
                "autoRehideSeconds": Double.nan,
                "clockZoneWidth": Double.infinity,
            ],
            format: .binary,
            options: 0
        )
        let decodedPlist = try PropertyListDecoder().decode(BarXConfig.self, from: plistWithNonFinite)
        #expect(decodedPlist.autoRehideSeconds == BarXConfig().autoRehideSeconds)
        #expect(decodedPlist.clockZoneWidth == BarXConfig().clockZoneWidth)
    }

    @Test func enforcesPermissionsThroughSymlinkedParentDirectory() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let realDir = dir.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        #expect(chmod(realDir.path, 0o755) == 0)

        let linkDir = dir.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let configURL = linkDir.appendingPathComponent("config.json")
        let store = BarXConfigStore(url: configURL)
        let config = BarXConfig(autoRehideSeconds: 7)
        try store.save(config)

        var realDirStat = stat()
        #expect(stat(realDir.path, &realDirStat) == 0)
        #expect((realDirStat.st_mode & 0o7777) == 0o700)

        var fileBefore = stat()
        #expect(lstat(configURL.path, &fileBefore) == 0)
        #expect((fileBefore.st_mode & 0o7777) == 0o600)

        // Unchanged re-save through the symlink keeps inode and mtime intact.
        try store.save(config)
        var fileAfter = stat()
        #expect(lstat(configURL.path, &fileAfter) == 0)
        #expect(fileAfter.st_ino == fileBefore.st_ino)
        #expect(fileAfter.st_mtimespec.tv_sec == fileBefore.st_mtimespec.tv_sec)
        #expect(fileAfter.st_mtimespec.tv_nsec == fileBefore.st_mtimespec.tv_nsec)
    }
}
