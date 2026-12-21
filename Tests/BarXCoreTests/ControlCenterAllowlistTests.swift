import Foundation
import Testing
@testable import BarXCore

private func makeTrackedPlist(_ pairs: [(String, [String: Any])]) throws -> Data {
    var flat: [Any] = []
    for (bundleID, value) in pairs {
        let key: [String: Any] = ["bundle": ["_0": bundleID]]
        flat.append(key)
        flat.append(value)
    }
    return try PropertyListSerialization.data(fromPropertyList: flat, format: .binary, options: 0)
}

struct ControlCenterAllowlistTests {
    @Test func parsesDisallowedAndAllowedEntries() throws {
        let data = try makeTrackedPlist([
            ("com.example.allowed", ["isAllowed": true, "extraField": "keep"]),
            ("com.example.blocked", ["isAllowed": false, "extraNumber": 42]),
        ])
        #expect(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: data) == ["com.example.blocked"])
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: data, bundleID: "com.example.allowed") == true)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: data, bundleID: "com.example.blocked") == false)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: data, bundleID: "com.example.missing") == nil)
    }

    @Test func returnsNilForMalformedData() throws {
        #expect(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: Data("not a plist".utf8)) == nil)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: Data(), bundleID: "com.a") == nil)
        #expect(ControlCenterAllowlist.updatingTrackedData(Data("bad".utf8), bundleID: "com.a", isAllowed: true) == nil)

        // Odd-length array is malformed.
        let odd = try PropertyListSerialization.data(fromPropertyList: [["bundle": ["_0": "com.a"]]], format: .binary, options: 0)
        #expect(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: odd) == nil)
    }

    @Test func updatesExistingEntryPreservingUnknownKeys() throws {
        let data = try makeTrackedPlist([
            ("com.example.one", ["isAllowed": false, "customFlag": "preserve-me", "menuItemLocations": [["bundle": ["_0": "com.example.one"]]]]),
            ("com.example.two", ["isAllowed": true]),
        ])
        let updated = try #require(ControlCenterAllowlist.updatingTrackedData(data, bundleID: "com.example.one", isAllowed: true))
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.one") == true)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.two") == true)

        let raw = try #require(try PropertyListSerialization.propertyList(from: updated, options: [], format: nil) as? [Any])
        #expect(raw.count == 4)
        let firstVal = try #require(raw[1] as? [String: Any])
        #expect(firstVal["customFlag"] as? String == "preserve-me")
    }

    @Test func insertsNewEntryAtIndexZeroWithMacOS27Shape() throws {
        let data = try makeTrackedPlist([
            ("com.example.existing", ["isAllowed": true]),
        ])
        let updated = try #require(ControlCenterAllowlist.updatingTrackedData(data, bundleID: "com.example.new", isAllowed: false))
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.new") == false)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.existing") == true)

        let raw = try #require(try PropertyListSerialization.propertyList(from: updated, options: [], format: nil) as? [Any])
        #expect(raw.count == 4)
        let insertedKey = try #require(raw[0] as? [String: Any])
        #expect((insertedKey["bundle"] as? [String: Any])?["_0"] as? String == "com.example.new")
        let insertedVal = try #require(raw[1] as? [String: Any])
        #expect(insertedVal["isAllowed"] as? Bool == false)
        #expect((insertedVal["location"] as? [String: Any]) != nil)
        #expect((insertedVal["menuItemLocations"] as? [[String: Any]])?.count == 1)
    }

    @Test func normalizesIdentityKeys() {
        #expect(ControlCenterAllowlist.normalizeIdentityKey("bundle:com.foo.bar") == "com.foo.bar")
        #expect(ControlCenterAllowlist.normalizeIdentityKey("path:/Applications/Foo.app") == "/Applications/Foo.app")
        #expect(ControlCenterAllowlist.normalizeIdentityKey("com.plain.id") == "com.plain.id")
    }

    @Test func extractsProtectionClientsFromMacOS27Shape() throws {
        let state: [String: Any] = [
            "clients": [
                [
                    "client": [
                        "identityKey": "bundle:com.example.capture",
                        "displayName": "Capture Tool",
                        "bundlePath": "/Applications/Capture Tool.app",
                    ]
                ],
                [
                    "client": [
                        "identityKey": "path:/usr/local/bin/helper",
                    ]
                ],
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        let clients = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: data)
        #expect(clients.count == 2)
        #expect(clients.contains { $0.id == "com.example.capture" && $0.displayName == "Capture Tool" && $0.bundlePath == "/Applications/Capture Tool.app" })
        #expect(clients.contains { $0.id == "/usr/local/bin/helper" && $0.bundlePath == "/usr/local/bin/helper" })
    }
}
