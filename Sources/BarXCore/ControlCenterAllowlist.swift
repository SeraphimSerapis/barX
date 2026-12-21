import Foundation

public struct ProtectionClientInfo: Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let bundlePath: String?

    public init(id: String, displayName: String, bundlePath: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.bundlePath = bundlePath
    }
}

public enum ControlCenterAllowlist {
    private static func parseTrackedArray(from data: Data) -> [Any]? {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ),
              let array = plist as? [Any],
              array.count % 2 == 0
        else {
            return nil
        }
        return array
    }

    private static func bundleID(fromKeyObject keyObj: Any) -> String? {
        guard let keyDict = keyObj as? [String: Any],
              let bundleDict = keyDict["bundle"] as? [String: Any],
              let bundleID = bundleDict["_0"] as? String
        else {
            return nil
        }
        return bundleID
    }

    public static func disallowedBundleIDs(fromTrackedData data: Data) -> Set<String>? {
        guard let array = parseTrackedArray(from: data) else {
            return nil
        }
        var disallowed = Set<String>()
        var index = 0
        while index + 1 < array.count {
            if let id = bundleID(fromKeyObject: array[index]),
               let valueDict = array[index + 1] as? [String: Any],
               let isAllowed = valueDict["isAllowed"] as? Bool,
               !isAllowed {
                disallowed.insert(id)
            }
            index += 2
        }
        return disallowed
    }

    public static func isBundleAllowed(fromTrackedData data: Data, bundleID targetBundleID: String) -> Bool? {
        guard let array = parseTrackedArray(from: data) else {
            return nil
        }
        var index = 0
        while index + 1 < array.count {
            if let id = bundleID(fromKeyObject: array[index]),
               id == targetBundleID {
                guard let valueDict = array[index + 1] as? [String: Any] else {
                    return nil
                }
                return valueDict["isAllowed"] as? Bool
            }
            index += 2
        }
        return nil
    }

    public static func updatingTrackedData(_ data: Data, bundleID targetBundleID: String, isAllowed: Bool) -> Data? {
        guard var array = parseTrackedArray(from: data) else {
            return nil
        }

        var updated = false
        var index = 0
        while index + 1 < array.count {
            if let id = bundleID(fromKeyObject: array[index]),
               id == targetBundleID,
               var valueDict = array[index + 1] as? [String: Any] {
                valueDict["isAllowed"] = isAllowed
                array[index + 1] = valueDict
                updated = true
                break
            }
            index += 2
        }

        if !updated {
            let bundleRef: [String: Any] = ["bundle": ["_0": targetBundleID]]
            let newValue: [String: Any] = [
                "location": bundleRef,
                "menuItemLocations": [bundleRef],
                "isAllowed": isAllowed,
            ]
            array.insert(newValue, at: 0)
            array.insert(bundleRef, at: 0)
        }

        return try? PropertyListSerialization.data(
            fromPropertyList: array,
            format: .binary,
            options: 0
        )
    }

    public static func normalizeIdentityKey(_ key: String) -> String {
        if key.hasPrefix("bundle:") {
            return String(key.dropFirst("bundle:".count))
        }
        if key.hasPrefix("path:") {
            return String(key.dropFirst("path:".count))
        }
        return key
    }

    public static func extractProtectionClients(fromDisplayInUseStateData data: Data) -> [ProtectionClientInfo] {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              )
        else {
            return []
        }

        var byID: [String: ProtectionClientInfo] = [:]

        func record(rawID: String, displayName: String?, bundlePath: String?) {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalized = normalizeIdentityKey(trimmed)
            let inferredPath: String?
            if let bundlePath, !bundlePath.isEmpty {
                inferredPath = bundlePath
            } else if trimmed.hasPrefix("path:") {
                inferredPath = normalized
            } else {
                inferredPath = nil
            }
            let inferredName: String
            if let displayName, !displayName.isEmpty {
                inferredName = displayName
            } else if let path = inferredPath {
                inferredName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            } else if let last = normalized.split(separator: ".").last, !last.isEmpty {
                inferredName = String(last)
            } else {
                inferredName = normalized
            }

            if let existing = byID[normalized] {
                let mergedName = existing.displayName == existing.id ? inferredName : existing.displayName
                let mergedPath = existing.bundlePath ?? inferredPath
                byID[normalized] = ProtectionClientInfo(id: normalized, displayName: mergedName, bundlePath: mergedPath)
            } else {
                byID[normalized] = ProtectionClientInfo(id: normalized, displayName: inferredName, bundlePath: inferredPath)
            }
        }

        func inspectClientEntry(_ entry: [String: Any]) {
            let clientDict = (entry["client"] as? [String: Any]) ?? entry
            let rawID = (clientDict["identityKey"] as? String)
                ?? (clientDict["clientID"] as? String)
                ?? (clientDict["bundleID"] as? String)
                ?? (clientDict["bundleIdentifier"] as? String)
                ?? (clientDict["id"] as? String)
                ?? (entry["identityKey"] as? String)
                ?? (entry["clientID"] as? String)
            guard let rawID else { return }
            let displayName = (clientDict["displayName"] as? String)
                ?? (clientDict["name"] as? String)
                ?? (entry["displayName"] as? String)
                ?? (entry["name"] as? String)
            let bundlePath = (clientDict["bundlePath"] as? String)
                ?? (clientDict["path"] as? String)
                ?? (entry["bundlePath"] as? String)
                ?? (entry["path"] as? String)
            record(rawID: rawID, displayName: displayName, bundlePath: bundlePath)
        }

        func walk(_ node: Any) {
            if let array = node as? [Any] {
                for element in array {
                    if let dict = element as? [String: Any] {
                        let beforeCount = byID.count
                        inspectClientEntry(dict)
                        if byID.count == beforeCount {
                            walk(dict)
                        }
                    } else {
                        walk(element)
                    }
                }
            } else if let dict = node as? [String: Any] {
                // macOS 27 live shape: top-level dict with `clients: [{ client: { identityKey: "bundle:..." } }]`
                if let clients = dict["clients"] {
                    walk(clients)
                }
                if let activeClients = dict["activeClients"] {
                    walk(activeClients)
                }
                if let entries = dict["entries"] {
                    walk(entries)
                }
                if let items = dict["items"] {
                    walk(items)
                }

                // Direct client entry dict.
                if dict["client"] is [String: Any]
                    || dict["identityKey"] is String
                    || dict["clientID"] is String
                    || dict["bundleIdentifier"] is String {
                    inspectClientEntry(dict)
                    return
                }

                // Map keyed by identityKey / bundle: / path: strings.
                for (key, value) in dict {
                    if key == "clients" || key == "activeClients" || key == "entries" || key == "items" {
                        continue
                    }
                    if key.hasPrefix("bundle:") || key.hasPrefix("path:") {
                        let meta = value as? [String: Any]
                        record(
                            rawID: key,
                            displayName: (meta?["displayName"] as? String) ?? (meta?["name"] as? String),
                            bundlePath: (meta?["bundlePath"] as? String) ?? (meta?["path"] as? String)
                        )
                    } else if let sub = value as? [String: Any] {
                        walk(sub)
                    } else if let subArray = value as? [Any] {
                        walk(subArray)
                    }
                }
            }
        }

        walk(plist)

        return byID.values.sorted { lhs, rhs in
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }
}
