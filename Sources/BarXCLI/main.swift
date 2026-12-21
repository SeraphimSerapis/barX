import BarXCore
import Foundation

private func resolvedCLIVersion() -> String {
    let executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let infoPlistURL = executableURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Info.plist")
    if let data = try? Data(contentsOf: infoPlistURL),
       let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
        return BarXVersion.bundleDisplayVersion(infoDictionary: plist)
    }
    return BarXVersion.current
}

private let cliVersion = resolvedCLIVersion()

private enum ExitCode {
    static let ok: Int32 = 0
    static let usage: Int32 = 1
    static let unreachable: Int32 = 2
    static let serverError: Int32 = 3
}

private struct CLIUsageError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private struct ParsedCLI {
    var json = false
    var socketPath: String = IPCTransport.defaultSocketPath
    var showHelp = false
    var showVersion = false
    var positionals: [String] = []
    var tier: VisibilityTier?
    var runningOnly = false
    var includeAll = false
}

private func printHelp() {
    let text = """
    barx: control BarX menu bar visibility from the terminal or AI agents

    USAGE:
      barx <command> [options]

    COMMANDS:
      status                                 Show BarX state and item counts
      list [--tier <tier>] [--running-only]  List menu bar items
      show <target...>                       Set target(s) to visible
      hide <target...>                       Set target(s) to hidden
      always-hide <target...>                Set target(s) to always-hidden
      set <tier> <target...>                 Set tier (visible|hidden|always-hidden)
      reveal <target>                        Temporarily reveal and activate one item
      expand [--all]                         Expand hidden items (--all includes always-hidden)
      collapse                               Collapse back to visible items
      toggle [--all]                         Toggle expanded/collapsed state
      restore-menubar                        Restore BarX-hidden Control Center icons (offline)
      config get                             Show current configuration
      config set <key> <value>               Update a configuration key
      indicator <status|hide|restore>        Manage Protection Override indicator
      schema                                 Print machine-readable IPC schema (offline)

    GLOBAL OPTIONS:
      --json                                 Emit JSON response on stdout
      --socket <path>                        Override IPC socket path (env: BARX_SOCKET)
      -h, --help                             Show this help message
      --version                              Show CLI version

    EXIT CODES:
      0  Success
      1  Usage or invalid arguments
      2  BarX.app not running or socket unreachable
      3  Server returned an error
    """
    print(text)
}

private func emitJSON(_ response: IPCResponse) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(response), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

private func fail(_ message: String, code: String, exitCode: Int32, json: Bool) -> Never {
    if json {
        emitJSON(.failure(code: code, message: message))
    } else {
        fputs("barx: \(message)\n", stderr)
    }
    exit(exitCode)
}

private func parseArgs(_ rawArgs: [String]) -> Result<ParsedCLI, CLIUsageError> {
    var parsed = ParsedCLI()
    var i = 0
    var endOfFlags = false

    while i < rawArgs.count {
        let arg = rawArgs[i]
        if endOfFlags {
            parsed.positionals.append(arg)
            i += 1
            continue
        }
        if arg == "--" {
            endOfFlags = true
            i += 1
            continue
        }
        if arg == "--json" {
            parsed.json = true
        } else if arg == "-h" || arg == "--help" {
            parsed.showHelp = true
        } else if arg == "--version" {
            parsed.showVersion = true
        } else if arg == "--running-only" {
            parsed.runningOnly = true
        } else if arg == "--all" {
            parsed.includeAll = true
        } else if arg == "--socket" {
            guard i + 1 < rawArgs.count else {
                return .failure(CLIUsageError("Missing value for --socket"))
            }
            i += 1
            parsed.socketPath = rawArgs[i]
        } else if arg.hasPrefix("--socket=") {
            parsed.socketPath = String(arg.dropFirst("--socket=".count))
        } else if arg == "--tier" {
            guard i + 1 < rawArgs.count else {
                return .failure(CLIUsageError("Missing value for --tier"))
            }
            i += 1
            guard let tier = VisibilityTier(rawValue: rawArgs[i]) else {
                return .failure(CLIUsageError("Invalid tier '\(rawArgs[i])' (expected visible, hidden, or always-hidden)"))
            }
            parsed.tier = tier
        } else if arg.hasPrefix("--tier=") {
            let value = String(arg.dropFirst("--tier=".count))
            guard let tier = VisibilityTier(rawValue: value) else {
                return .failure(CLIUsageError("Invalid tier '\(value)' (expected visible, hidden, or always-hidden)"))
            }
            parsed.tier = tier
        } else if arg.hasPrefix("-") {
            return .failure(CLIUsageError("Unknown option '\(arg)'"))
        } else {
            parsed.positionals.append(arg)
        }
        i += 1
    }

    return .success(parsed)
}

private func buildCommand(from parsed: ParsedCLI) -> Result<IPCCommand, CLIUsageError> {
    guard let cmd = parsed.positionals.first else {
        return .failure(CLIUsageError("Missing command. Run 'barx --help' for usage."))
    }
    let rest = Array(parsed.positionals.dropFirst())

    switch cmd {
    case "status":
        guard rest.isEmpty else { return .failure(CLIUsageError("'status' takes no arguments")) }
        return .success(.status)

    case "list":
        guard rest.isEmpty else { return .failure(CLIUsageError("'list' takes no positional arguments")) }
        return .success(.list(tier: parsed.tier, runningOnly: parsed.runningOnly))

    case "show":
        guard !rest.isEmpty else { return .failure(CLIUsageError("'show' requires at least one target")) }
        return .success(.setVisibility(targets: rest, tier: .visible))

    case "hide":
        guard !rest.isEmpty else { return .failure(CLIUsageError("'hide' requires at least one target")) }
        return .success(.setVisibility(targets: rest, tier: .hidden))

    case "always-hide":
        guard !rest.isEmpty else { return .failure(CLIUsageError("'always-hide' requires at least one target")) }
        return .success(.setVisibility(targets: rest, tier: .alwaysHidden))

    case "set":
        guard rest.count >= 2 else {
            return .failure(CLIUsageError("Usage: barx set <visible|hidden|always-hidden> <target...>"))
        }
        if let tier = VisibilityTier(rawValue: rest[0]) {
            return .success(.setVisibility(targets: Array(rest.dropFirst()), tier: tier))
        }
        // Tolerate `barx set <target> <tier>` when exactly 2 args and the second is a valid tier.
        if rest.count == 2, let tier = VisibilityTier(rawValue: rest[1]) {
            return .success(.setVisibility(targets: [rest[0]], tier: tier))
        }
        return .failure(CLIUsageError("Invalid tier '\(rest[0])' (expected visible, hidden, or always-hidden)"))

    case "reveal":
        guard rest.count == 1 else { return .failure(CLIUsageError("Usage: barx reveal <target>")) }
        return .success(.reveal(target: rest[0]))

    case "expand":
        guard rest.isEmpty else { return .failure(CLIUsageError("'expand' takes no positional arguments")) }
        return .success(.expand(includeAlwaysHidden: parsed.includeAll))

    case "collapse":
        guard rest.isEmpty else { return .failure(CLIUsageError("'collapse' takes no arguments")) }
        return .success(.collapse)

    case "toggle":
        guard rest.isEmpty else { return .failure(CLIUsageError("'toggle' takes no positional arguments")) }
        return .success(.toggle(includeAlwaysHidden: parsed.includeAll))

    case "restore-menubar":
        guard rest.isEmpty else { return .failure(CLIUsageError("'restore-menubar' takes no arguments")) }
        return .success(.ping) // Handled offline before connecting.

    case "config":
        guard let sub = rest.first else {
            return .failure(CLIUsageError("Usage: barx config <get|set <key> <value>>"))
        }
        switch sub {
        case "get":
            guard rest.count == 1 else { return .failure(CLIUsageError("Usage: barx config get")) }
            return .success(.getConfig)
        case "set":
            guard rest.count == 3 else { return .failure(CLIUsageError("Usage: barx config set <key> <value>")) }
            return .success(.setConfig(key: rest[1], value: rest[2]))
        default:
            return .failure(CLIUsageError("Unknown config subcommand '\(sub)' (expected get or set)"))
        }

    case "indicator":
        guard rest.count == 1, let action = IndicatorAction(rawValue: rest[0]) else {
            return .failure(CLIUsageError("Usage: barx indicator <status|hide|restore>"))
        }
        return .success(.indicator(action: action))

    case "schema":
        guard rest.isEmpty else { return .failure(CLIUsageError("'schema' takes no arguments")) }
        return .success(.schema)

    default:
        return .failure(CLIUsageError("Unknown command '\(cmd)'. Run 'barx --help' for usage."))
    }
}

private func printHumanResult(_ result: IPCResult) {
    switch result {
    case let .pong(version):
        print("pong (BarX \(version))")

    case let .status(status):
        print("BarX \(status.version)")
        print("  state:              \(status.isExpanded ? (status.includeAlwaysHidden ? "expanded (all)" : "expanded") : "collapsed")")
        print("  backend:            \(status.hidingBackend.rawValue)")
        print("  trusted:            \(status.isTrusted ? "yes" : "no")")
        if status.needsMenuBarAccess {
            print("  menu bar access:    required (grant in BarX Settings)")
        }
        print("  allow-list API:     \(status.allowListAvailable ? "available" : "unavailable")")
        print("  assertion active:   \(status.assertionActive ? "yes" : "no")")
        print("  clock zone active:  \(status.clockZoneActive ? "yes" : "no")")
        print("  hide indicator:     \(status.hideProtectionIndicator ? "yes" : "no")")
        print("  items:              \(status.visibleCount) visible, \(status.hiddenCount) hidden, \(status.alwaysHiddenCount) always-hidden")
        print("  socket:             \(status.socketPath)")

    case let .items(items):
        if items.isEmpty {
            print("No items matched.")
            return
        }
        for item in items {
            var flags: [String] = []
            if !item.isRunning { flags.append("not running") }
            if item.isSystemItem { flags.append("system:\(item.systemItemID.map(String.init) ?? "?")") }
            if item.disallowedBySystemSettings { flags.append("disabled in Settings") }
            if item.isOffScreenOrNotched { flags.append("off-screen") }
            let suffix = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
            print("\(item.tier.rawValue)\t\(item.displayName)\t(\(item.bundleID))\(suffix)")
        }

    case let .updated(targets, tier):
        print("Set \(targets.joined(separator: ", ")) -> \(tier.rawValue)")

    case let .revealed(target):
        print("Revealed \(target)")

    case let .state(isExpanded, includeAlwaysHidden):
        print(isExpanded ? (includeAlwaysHidden ? "expanded (all)" : "expanded") : "collapsed")

    case let .config(config):
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config), let text = String(data: data, encoding: .utf8) {
            print(text)
        }

    case let .indicator(info):
        print("Protection Override indicator:")
        print("  available:    \(info.available ? "yes" : "no")")
        print("  hide enabled: \(info.hideEnabled ? "yes" : "no")")
        if let liveHidden = info.liveActivityHidden {
            print("  blue pill:    \(liveHidden ? "hidden" : "visible")")
        }
        if let locked = info.fallbackIconLockedByOS {
            print("  white icon:   \(locked ? "enforced by macOS 27.4+ (cannot hide rootless)" : (info.hideEnabled ? "hidden" : "visible"))")
        }
        if let message = info.message, !message.isEmpty {
            print("  note:         \(message)")
        }
        if !info.activeClients.isEmpty {
            print("  active clients:")
            for client in info.activeClients {
                let path = client.bundlePath.map { " (\($0))" } ?? ""
                print("    - \(client.displayName) [\(client.id)]\(path)")
            }
        }

    case let .schema(schema):
        print("BarX IPC Schema v\(schema.schemaVersion)")
        print("Socket env: \(schema.socketEnvVar) (default: \(schema.defaultSocketPath))")
        print("\nCommands:")
        for cmd in schema.commands {
            print("  \(cmd.op): \(cmd.cli)")
            print("    \(cmd.description)")
        }
        print("\nConfig keys:")
        for key in schema.configKeys {
            print("  \(key.key) (\(key.type), default: \(key.defaultValue)): \(key.description)")
        }
    }
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
private let parsed: ParsedCLI
switch parseArgs(rawArgs) {
case let .success(value):
    parsed = value
case let .failure(error):
    fail(error.message, code: "usage_error", exitCode: ExitCode.usage, json: rawArgs.contains("--json"))
}

if parsed.showHelp {
    printHelp()
    exit(ExitCode.ok)
}

if parsed.showVersion {
    if parsed.json {
        emitJSON(.success(result: .pong(version: cliVersion)))
    } else {
        print("barx \(cliVersion)")
    }
    exit(ExitCode.ok)
}

let command: IPCCommand
switch buildCommand(from: parsed) {
case let .success(cmd):
    command = cmd
case let .failure(error):
    fail(error.message, code: "usage_error", exitCode: ExitCode.usage, json: parsed.json)
}

// Offline recovery command: restores BarX-managed Control Center entries directly from the ledger.
if parsed.positionals.first == "restore-menubar" {
    let store = ManagedHiddenLedgerStore()
    let ledger: Set<String>
    switch store.loadChecked() {
    case .missing:
        ledger = []
    case let .loaded(ids):
        ledger = ids
    case let .corrupt(reason):
        fail(
            "Recovery ledger at \(store.url.path) is unreadable or corrupt (\(reason)). Preserving file; inspect it or restore icons in System Settings > Menu Bar.",
            code: "corrupt_ledger",
            exitCode: ExitCode.serverError,
            json: parsed.json
        )
    }
    if ledger.isEmpty {
        print("No BarX-managed hidden icons in ledger.")
        exit(ExitCode.ok)
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let domainPath = home.appendingPathComponent("Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter").path
    let plistURL = URL(fileURLWithPath: domainPath + ".plist")
    let cfDomain = domainPath as CFString
    let cfKey = "trackedApplications" as CFString

    CFPreferencesSynchronize(cfDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    var currentData = CFPreferencesCopyValue(cfKey, cfDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data
    if currentData == nil,
       let raw = try? Data(contentsOf: plistURL),
       let plist = try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil) as? [String: Any] {
        currentData = plist["trackedApplications"] as? Data
    }
    guard let trackedData = currentData else {
        fail("Could not read Control Center trackedApplications. Grant terminal access to Control Center preferences or restore in System Settings > Menu Bar.", code: "control_center_unreadable", exitCode: ExitCode.serverError, json: parsed.json)
    }
    let updates = Dictionary(uniqueKeysWithValues: ledger.map { ($0, true) })
    guard let updatedData = ControlCenterAllowlist.updatingTrackedData(trackedData, updates: updates) else {
        fail("Control Center trackedApplications plist has an unexpected format; refusing to modify it.", code: "malformed_tracked_data", exitCode: ExitCode.serverError, json: parsed.json)
    }
    CFPreferencesSetValue(cfKey, updatedData as CFData, cfDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    guard CFPreferencesSynchronize(cfDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
        fail("Could not write Control Center trackedApplications.", code: "write_failed", exitCode: ExitCode.serverError, json: parsed.json)
    }
    // Verify via fresh `defaults export` before clearing the ledger.
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
    proc.arguments = ["export", domainPath, "-"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
    } catch {
        fail("Could not verify restored Control Center state: \(error.localizedDescription)", code: "verify_failed", exitCode: ExitCode.serverError, json: parsed.json)
    }
    let exported = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0,
          let plist = try? PropertyListSerialization.propertyList(from: exported, options: [], format: nil) as? [String: Any],
          let verifiedData = plist["trackedApplications"] as? Data,
          ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: verifiedData) != nil,
          ledger.allSatisfy({ ControlCenterAllowlist.isBundleAllowed(fromTrackedData: verifiedData, bundleID: $0) == true })
    else {
        fail("Control Center restore could not be verified; keeping recovery ledger intact.", code: "verify_failed", exitCode: ExitCode.serverError, json: parsed.json)
    }
    store.clear()
    let restored = ledger.sorted()
    if parsed.json {
        emitJSON(.success(result: .updated(targets: restored, tier: .visible)))
    } else {
        print("Restored \(restored.count) icon(s): \(restored.joined(separator: ", "))")
    }
    exit(ExitCode.ok)
}

// Offline command: never requires BarX.app to be running.
if case .schema = command {
    let payload = IPCProtocol.makeSchema(defaultSocketPath: parsed.socketPath)
    let response = IPCResponse.success(result: .schema(payload))
    if parsed.json {
        emitJSON(response)
    } else if let result = response.result {
        printHumanResult(result)
    }
    exit(ExitCode.ok)
}

let timeoutSeconds: Int
switch command {
case .list, .reveal, .indicator:
    timeoutSeconds = 15
default:
    timeoutSeconds = IPCTransport.ioTimeoutSeconds
}

let client = LocalIPCClient(socketPath: parsed.socketPath, timeoutSeconds: timeoutSeconds)
let response: IPCResponse
do {
    response = try client.send(IPCRequest(id: UUID().uuidString, command: command))
} catch let err as IPCTransportError {
    switch err {
    case .socketUnavailable:
        let hint = "Is BarX.app running with IPC enabled? (socket: \(parsed.socketPath))"
        fail("\(err.localizedDescription). \(hint)", code: "socket_unreachable", exitCode: ExitCode.unreachable, json: parsed.json)
    case .systemError(_, let code) where code == EAGAIN || code == EWOULDBLOCK || code == ETIMEDOUT:
        fail("Timed out waiting for BarX response after \(timeoutSeconds)s. The command may still be running.", code: "timeout", exitCode: ExitCode.unreachable, json: parsed.json)
    default:
        fail(err.localizedDescription, code: "transport_error", exitCode: ExitCode.unreachable, json: parsed.json)
    }
} catch {
    fail(error.localizedDescription, code: "transport_error", exitCode: ExitCode.unreachable, json: parsed.json)
}

if parsed.json {
    emitJSON(response)
    exit(response.ok ? ExitCode.ok : ExitCode.serverError)
}

if response.ok, let result = response.result {
    printHumanResult(result)
    exit(ExitCode.ok)
}

let errMessage = response.error.map { "\($0.code): \($0.message)" } ?? "Unknown server error"
fputs("barx: \(errMessage)\n", stderr)
exit(ExitCode.serverError)
