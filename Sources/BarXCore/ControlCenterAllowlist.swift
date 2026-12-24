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
    private static let maxWalkDepth = 64
    private static let maxVisitedNodes = 20_000

    private static func strictBool(_ value: Any) -> Bool? {
        let ref = value as AnyObject
        guard CFGetTypeID(ref) == CFBooleanGetTypeID() else {
            return nil
        }
        return value as? Bool
    }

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
        var index = 0
        while index + 1 < array.count {
            guard let keyDict = array[index] as? [String: Any],
                  let valueDict = array[index + 1] as? [String: Any]
            else {
                return nil
            }
            if let bundle = keyDict["bundle"] {
                guard let bundleDict = bundle as? [String: Any],
                      bundleDict["_0"] is String
                else {
                    return nil
                }
            }
            if let isAllowed = valueDict["isAllowed"], strictBool(isAllowed) == nil {
                return nil
            }
            index += 2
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
               let rawAllowed = valueDict["isAllowed"],
               let isAllowed = strictBool(rawAllowed),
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
                return valueDict["isAllowed"].flatMap(strictBool)
            }
            index += 2
        }
        return nil
    }

    public static func updatingTrackedData(_ data: Data, bundleID targetBundleID: String, isAllowed: Bool) -> Data? {
        updatingTrackedData(data, updates: [targetBundleID: isAllowed])
    }

    public static func updatingTrackedData(_ data: Data, updates: [String: Bool]) -> Data? {
        guard var array = parseTrackedArray(from: data) else {
            return nil
        }
        guard !updates.isEmpty else {
            return data
        }

        var handled = Set<String>()
        var index = 0
        while index + 1 < array.count {
            if let id = bundleID(fromKeyObject: array[index]),
               let desiredAllowed = updates[id],
               var valueDict = array[index + 1] as? [String: Any] {
                valueDict["isAllowed"] = desiredAllowed
                array[index + 1] = valueDict
                handled.insert(id)
            }
            index += 2
        }

        // Insert missing entries deterministically so repeated runs stay stable.
        let missingIDs = updates.keys.filter { !handled.contains($0) }.sorted()
        if !missingIDs.isEmpty {
            var prefix: [Any] = []
            prefix.reserveCapacity(missingIDs.count * 2 + array.count)
            for id in missingIDs {
                guard let desiredAllowed = updates[id] else { continue }
                let bundleRef: [String: Any] = ["bundle": ["_0": id]]
                let newValue: [String: Any] = [
                    "location": bundleRef,
                    "menuItemLocations": [bundleRef],
                    "isAllowed": desiredAllowed,
                ]
                prefix.append(bundleRef)
                prefix.append(newValue)
            }
            prefix.append(contentsOf: array)
            array = prefix
        }

        return try? PropertyListSerialization.data(
            fromPropertyList: array,
            format: .binary,
            options: 0
        )
    }

    /// Removes every `(key, value)` pair whose `bundle._0` is in `bundleIDs`.
    public static func removingTrackedEntries(_ data: Data, bundleIDs: Set<String>) -> Data? {
        guard let array = parseTrackedArray(from: data) else {
            return nil
        }
        guard !bundleIDs.isEmpty else {
            return data
        }
        var filtered: [Any] = []
        filtered.reserveCapacity(array.count)
        var index = 0
        while index + 1 < array.count {
            if let id = bundleID(fromKeyObject: array[index]), bundleIDs.contains(id) {
                index += 2
                continue
            }
            filtered.append(array[index])
            filtered.append(array[index + 1])
            index += 2
        }
        return try? PropertyListSerialization.data(
            fromPropertyList: filtered,
            format: .binary,
            options: 0
        )
    }

    public static func normalizeIdentityKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("bundle:") {
            return String(trimmed.dropFirst("bundle:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.hasPrefix("path:") {
            return String(trimmed.dropFirst("path:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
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
        var visitedNodes = 0

        func firstNonEmptyString(_ candidates: [Any?]) -> String? {
            for candidate in candidates {
                if let str = candidate as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return trimmed
                    }
                }
            }
            return nil
        }

        func record(rawID: String, displayName: String?, bundlePath: String?) {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalized = normalizeIdentityKey(trimmed)
            guard !normalized.isEmpty, normalized != "*allApps" else { return }
            let cleanPath = bundlePath?.trimmingCharacters(in: .whitespacesAndNewlines)
            let inferredPath: String?
            if let cleanPath, !cleanPath.isEmpty {
                inferredPath = cleanPath
            } else if trimmed.hasPrefix("path:") {
                inferredPath = normalized
            } else {
                inferredPath = nil
            }
            let cleanName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let inferredName: String
            if let cleanName, !cleanName.isEmpty {
                inferredName = cleanName
            } else if let path = inferredPath {
                let candidate = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                inferredName = candidate.isEmpty ? normalized : candidate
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
            guard let rawID = firstNonEmptyString([
                clientDict["identityKey"],
                clientDict["clientID"],
                clientDict["bundleID"],
                clientDict["bundleIdentifier"],
                clientDict["id"],
                entry["identityKey"],
                entry["clientID"],
            ]) else {
                return
            }
            let displayName = firstNonEmptyString([
                clientDict["displayName"],
                clientDict["name"],
                entry["displayName"],
                entry["name"],
            ])
            let bundlePath = firstNonEmptyString([
                clientDict["bundlePath"],
                clientDict["path"],
                entry["bundlePath"],
                entry["path"],
            ])
            record(rawID: rawID, displayName: displayName, bundlePath: bundlePath)
        }

        func walk(_ node: Any, depth: Int) {
            guard depth < maxWalkDepth, visitedNodes < maxVisitedNodes else {
                return
            }
            visitedNodes += 1

            if let array = node as? [Any] {
                for element in array {
                    guard visitedNodes < maxVisitedNodes else { return }
                    if let dict = element as? [String: Any] {
                        let beforeCount = byID.count
                        inspectClientEntry(dict)
                        if byID.count == beforeCount {
                            walk(dict, depth: depth + 1)
                        }
                    } else {
                        walk(element, depth: depth + 1)
                    }
                }
            } else if let dict = node as? [String: Any] {
                // macOS 27 live shape: top-level dict with `clients: [{ client: { identityKey: "bundle:..." } }]`
                if let clients = dict["clients"] {
                    walk(clients, depth: depth + 1)
                }
                if let activeClients = dict["activeClients"] {
                    walk(activeClients, depth: depth + 1)
                }
                if let entries = dict["entries"] {
                    walk(entries, depth: depth + 1)
                }
                if let items = dict["items"] {
                    walk(items, depth: depth + 1)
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
                    guard visitedNodes < maxVisitedNodes else { return }
                    if key == "clients" || key == "activeClients" || key == "entries" || key == "items" {
                        continue
                    }
                    if key.hasPrefix("bundle:") || key.hasPrefix("path:") {
                        let meta = value as? [String: Any]
                        record(
                            rawID: key,
                            displayName: firstNonEmptyString([meta?["displayName"], meta?["name"]]),
                            bundlePath: firstNonEmptyString([meta?["bundlePath"], meta?["path"]])
                        )
                    } else if let sub = value as? [String: Any] {
                        walk(sub, depth: depth + 1)
                    } else if let subArray = value as? [Any] {
                        walk(subArray, depth: depth + 1)
                    }
                }
            }
        }

        // macOS 27 live DisplayInUseState has top-level `clients` and `usage` arrays. Inspect only
        // `clients` entries and `usage[].source` entries so `usage[].target` and other nested metadata
        // cannot pull in unrelated system services.
        if let rootDict = plist as? [String: Any],
           rootDict["clients"] is [Any] || rootDict["usage"] is [Any] {
            if let topClients = rootDict["clients"] as? [Any] {
                for case let entry as [String: Any] in topClients {
                    inspectClientEntry(entry)
                }
            }
            if let usageEntries = rootDict["usage"] as? [Any] {
                for case let entry as [String: Any] in usageEntries {
                    if let source = entry["source"] as? [String: Any] {
                        inspectClientEntry(source)
                    }
                }
            }
        } else {
            walk(plist, depth: 0)
        }

        return byID.values.sorted { lhs, rhs in
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }
}
