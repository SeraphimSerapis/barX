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

    @Test func batchUpdatesMultipleEntriesPreservingUnrelatedAndOrder() throws {
        let data = try makeTrackedPlist([
            ("com.example.keep", ["isAllowed": false, "custom": "stay"]),
            ("com.example.toggle", ["isAllowed": true]),
        ])
        let updated = try #require(ControlCenterAllowlist.updatingTrackedData(data, updates: [
            "com.example.toggle": false,
            "com.example.newA": false,
            "com.example.newB": true,
        ]))
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.keep") == false)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.toggle") == false)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.newA") == false)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.newB") == true)

        let raw = try #require(try PropertyListSerialization.propertyList(from: updated, options: [], format: nil) as? [Any])
        #expect(raw.count == 8)
        let firstKey = try #require((raw[0] as? [String: Any])?["bundle"] as? [String: Any])
        #expect(firstKey["_0"] as? String == "com.example.newA")
        let keepVal = try #require(raw[5] as? [String: Any])
        #expect(keepVal["custom"] as? String == "stay")
    }

    @Test func ignoresNestedMetadataAndAllAppsWhenTopLevelClientsExist() throws {
        let state: [String: Any] = [
            "clients": [
                [
                    "client": [
                        "identityKey": "bundle:com.real.app",
                        "displayName": "Real App",
                    ],
                    "activities": [
                        ["client": ["identityKey": "bundle:com.apple.wallpaper.agent", "displayName": "Wallpaper"]],
                    ],
                ],
                [
                    "client": [
                        "identityKey": "*allApps",
                        "displayName": "*allApps",
                    ],
                ],
            ],
            "usage": [
                "targets": [
                    ["identityKey": "bundle:com.apple.wifi.WiFiAgent", "displayName": "Wi-Fi"],
                ],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        let clients = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: data)
        #expect(clients.map(\.id) == ["com.real.app"])
    }

    @Test func extractsUsageSourcesWhileIgnoringUsageTargetsAndAllApps() throws {
        let state: [String: Any] = [
            "clients": [
                [
                    "client": [
                        "identityKey": "bundle:com.example.client",
                        "displayName": "Client App",
                    ],
                ],
                [
                    "client": [
                        "identityKey": "*allApps",
                        "displayName": "*allApps",
                    ],
                ],
            ],
            "usage": [
                [
                    "source": [
                        "identityKey": "bundle:com.example.sourceOnly",
                        "displayName": "Source Only",
                        "bundlePath": "/Applications/SourceOnly.app",
                    ],
                    "target": [
                        "identityKey": "bundle:com.apple.TargetIgnored",
                        "displayName": "Target Ignored",
                    ],
                ],
                [
                    "source": [
                        "identityKey": "bundle:com.example.client",
                        "displayName": "Client App",
                    ],
                    "target": [
                        "identityKey": "*allApps",
                        "displayName": "*allApps",
                    ],
                ],
                [
                    "source": [
                        "identityKey": "*allApps",
                        "displayName": "*allApps",
                    ],
                    "target": [
                        "identityKey": "bundle:com.apple.OtherTarget",
                    ],
                ],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        let clients = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: data)
        #expect(clients.map(\.id) == ["com.example.client", "com.example.sourceOnly"])
    }

    @Test func rejectsMalformedEvenLengthPairs() throws {
        // Non-dict value entry.
        let nonDictVal = try PropertyListSerialization.data(
            fromPropertyList: [["bundle": ["_0": "com.a"]], "not-a-dict"],
            format: .binary,
            options: 0
        )
        #expect(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: nonDictVal) == nil)
        #expect(ControlCenterAllowlist.updatingTrackedData(nonDictVal, bundleID: "com.a", isAllowed: false) == nil)

        // Non-bool isAllowed.
        let badBool = try makeTrackedPlist([("com.a", ["isAllowed": "yes"])])
        #expect(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: badBool) == nil)

        // Non-string bundle._0.
        let badBundle = try PropertyListSerialization.data(
            fromPropertyList: [["bundle": ["_0": 123]], ["isAllowed": true]],
            format: .binary,
            options: 0
        )
        #expect(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: badBundle) == nil)
    }

    @Test func updatesDuplicateEntriesAndRemovesRequestedBundles() throws {
        let data = try makeTrackedPlist([
            ("com.example.dup", ["isAllowed": true]),
            ("com.example.keep", ["isAllowed": false]),
            ("com.example.dup", ["isAllowed": true]),
        ])
        let updated = try #require(ControlCenterAllowlist.updatingTrackedData(data, bundleID: "com.example.dup", isAllowed: false))
        let raw = try #require(try PropertyListSerialization.propertyList(from: updated, options: [], format: nil) as? [Any])
        #expect(raw.count == 6)
        #expect((raw[1] as? [String: Any])?["isAllowed"] as? Bool == false)
        #expect((raw[5] as? [String: Any])?["isAllowed"] as? Bool == false)

        let removed = try #require(ControlCenterAllowlist.removingTrackedEntries(updated, bundleIDs: ["com.example.dup"]))
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: removed, bundleID: "com.example.dup") == nil)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: removed, bundleID: "com.example.keep") == false)
    }
}
