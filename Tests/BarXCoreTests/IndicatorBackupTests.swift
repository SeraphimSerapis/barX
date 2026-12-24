import Darwin
import Foundation
import Testing
@testable import BarXCore

struct IndicatorBackupTests {
    @Test func encodedBoolMatchesScriptBinaryPlistFormat() {
        let encodedTrue = EncodedPlistValue.encodeBool(true)
        #expect(encodedTrue?.type == "bplist_b64")
        #expect(encodedTrue?.data == "YnBsaXN0MDAJCAAAAAAAAAEBAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAJ")
        #expect(encodedTrue?.decodeBool() == true)

        let encodedFalse = EncodedPlistValue.encodeBool(false)
        #expect(encodedFalse?.type == "bplist_b64")
        #expect(encodedFalse?.decodeBool() == false)
    }

    @Test func storeRoundTripsAndSetsStrictPermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("barx-backup-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("backup.json")
        let store = IndicatorBackupStore(fileURL: fileURL)
        #expect(!store.exists)

        let backup = IndicatorBackup(
            version: 1,
            mode: "live",
            universalaccess: .init(
                had_hidden_clients: true,
                hidden_clients: ["com.pre.Existing"],
                added_clients: ["com.example.App"]
            ),
            axvisual_currenthost: .init(
                managed: true,
                had_visible_cc: true,
                visible_cc: .encodeBool(true)
            ),
            axvisual_anyhost: .init(
                managed: false,
                had_visible_cc: false,
                visible_cc: nil
            ),
            controlcenter: .init(
                managed: false,
                had_tracked_applications: false,
                had_entry: false
            )
        )

        try store.save(backup)
        #expect(store.exists)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let loaded = store.load()
        #expect(loaded == backup)
        #expect(loaded?.isAXVisualCurrentHostManaged == true)
        #expect(loaded?.isAXVisualAnyHostManaged == false)
        #expect(loaded?.isControlCenterManaged == false)

        store.clear()
        #expect(!store.exists)
    }

    @Test func decodesOlderScriptBackupWithoutManagedFlag() throws {
        let json = Data("""
        {
          "version": 1,
          "mode": "live",
          "universalaccess": {
            "had_hidden_clients": false,
            "hidden_clients": null,
            "added_clients": ["com.example.One"]
          },
          "axvisual_currenthost": {
            "had_visible_cc": true,
            "visible_cc": {
              "type": "bplist_b64",
              "data": "YnBsaXN0MDAJCAAAAAAAAAEBAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAJ"
            }
          },
          "axvisual_anyhost": {
            "had_visible_cc": false,
            "visible_cc": null
          },
          "controlcenter": {
            "had_tracked_applications": true,
            "had_entry": false,
            "entry_index": null,
            "entry_is_allowed": null,
            "entry_key": null,
            "entry_value": null
          }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(IndicatorBackup.self, from: json)
        #expect(decoded.isAXVisualCurrentHostManaged == true)
        #expect(decoded.isAXVisualAnyHostManaged == true)
        #expect(decoded.isControlCenterManaged == true)
        #expect(decoded.axvisual_currenthost.visible_cc?.decodeBool() == true)
    }

    @Test func migratesLegacyAppBackupRecord() {
        let lockedLegacy = LegacyAppIndicatorBackupRecord(
            liveActivityHiddenByClient: [
                "com.pre.Existing": true,
                "com.new.Hidden": false,
            ]
        )
        let lockedShared = lockedLegacy.toSharedBackup()
        #expect(lockedShared.version == 1)
        #expect(lockedShared.universalaccess.had_hidden_clients == true)
        #expect(lockedShared.universalaccess.hidden_clients == ["com.pre.Existing"])
        #expect(lockedShared.universalaccess.added_clients == ["com.new.Hidden"])
        #expect(lockedShared.isAXVisualCurrentHostManaged == false)
        #expect(lockedShared.isAXVisualAnyHostManaged == false)
        #expect(lockedShared.isControlCenterManaged == false)

        let managedLegacy = LegacyAppIndicatorBackupRecord(
            liveActivityHiddenByClient: ["com.new.Hidden": false],
            axVisualHadEntry: true,
            axVisualIsAllowed: true,
            axVisualCurrentHostHadVisibleCC: true,
            axVisualCurrentHostVisibleCC: true,
            axVisualAnyHostHadVisibleCC: false,
            axVisualAnyHostVisibleCC: nil
        )
        let managedShared = managedLegacy.toSharedBackup()
        #expect(managedShared.isAXVisualCurrentHostManaged == true)
        #expect(managedShared.axvisual_currenthost.visible_cc?.decodeBool() == true)
        #expect(managedShared.isAXVisualAnyHostManaged == true)
        #expect(managedShared.axvisual_anyhost.had_visible_cc == false)
        #expect(managedShared.isControlCenterManaged == true)
        #expect(managedShared.controlcenter.had_entry == true)
        #expect(managedShared.controlcenter.entry_is_allowed == true)
    }

    @Test func computeRestoredClientsPreservesExternallyAddedEntries() {
        let section = IndicatorBackup.UniversalAccessSection(
            had_hidden_clients: true,
            hidden_clients: ["com.pre.Existing"],
            added_clients: ["com.barx.Added"]
        )
        let plan = IndicatorBackup.computeRestoredClients(
            currentPersisted: ["com.pre.Existing", "com.barx.Added", "com.external.Later"],
            section: section
        )
        #expect(plan.targetIDs == ["com.pre.Existing", "com.external.Later"])
        #expect(plan.unhideIDs == ["com.barx.Added"])
        #expect(plan.shouldDeleteKeyWhenEmpty == false)

        let deleteSection = IndicatorBackup.UniversalAccessSection(
            had_hidden_clients: false,
            hidden_clients: nil,
            added_clients: ["com.barx.Only"]
        )
        let deletePlan = IndicatorBackup.computeRestoredClients(
            currentPersisted: ["com.barx.Only"],
            section: deleteSection
        )
        #expect(deletePlan.targetIDs.isEmpty)
        #expect(deletePlan.unhideIDs == ["com.barx.Only"])
        #expect(deletePlan.shouldDeleteKeyWhenEmpty == true)
    }

    @Test func storeSkipsRedundantDiskWritesWhenBackupUnchanged() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("barx-backup-noop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("backup.json")
        let store = IndicatorBackupStore(fileURL: fileURL)
        let backup = IndicatorBackup(
            version: 1,
            mode: "live",
            universalaccess: .init(had_hidden_clients: false, hidden_clients: nil, added_clients: ["com.example.App"]),
            axvisual_currenthost: .init(managed: false, had_visible_cc: false),
            axvisual_anyhost: .init(managed: false, had_visible_cc: false),
            controlcenter: .init(managed: false, had_tracked_applications: false, had_entry: false)
        )

        try store.save(backup)
        var before = stat()
        #expect(lstat(fileURL.path, &before) == 0)

        try store.save(backup)
        var after = stat()
        #expect(lstat(fileURL.path, &after) == 0)
        #expect(before.st_ino == after.st_ino)
        #expect(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec)
        #expect(before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)

        #expect(chmod(fileURL.path, 0o644) == 0)
        try store.save(backup)
        var repaired = stat()
        #expect(lstat(fileURL.path, &repaired) == 0)
        #expect(repaired.st_ino == before.st_ino)
        #expect((repaired.st_mode & 0o7777) == 0o600)
    }
}
