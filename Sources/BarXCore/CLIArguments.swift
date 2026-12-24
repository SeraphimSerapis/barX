import Foundation

public struct CLIUsageError: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

public struct ParsedCLI: Sendable, Equatable {
    public var json: Bool
    public var socketPath: String
    public var showHelp: Bool
    public var showVersion: Bool
    public var positionals: [String]
    public var tier: VisibilityTier?
    public var runningOnly: Bool
    public var includeAll: Bool

    public init(
        json: Bool = false,
        socketPath: String = IPCTransport.defaultSocketPath,
        showHelp: Bool = false,
        showVersion: Bool = false,
        positionals: [String] = [],
        tier: VisibilityTier? = nil,
        runningOnly: Bool = false,
        includeAll: Bool = false
    ) {
        self.json = json
        self.socketPath = socketPath
        self.showHelp = showHelp
        self.showVersion = showVersion
        self.positionals = positionals
        self.tier = tier
        self.runningOnly = runningOnly
        self.includeAll = includeAll
    }
}

public enum BarXCLIArguments {
    public static func wantsJSON(in rawArgs: [String]) -> Bool {
        for arg in rawArgs {
            if arg == "--" {
                return false
            }
            if arg == "--json" {
                return true
            }
        }
        return false
    }

    public static func parseArgs(
        _ rawArgs: [String],
        defaultSocketPath: String = IPCTransport.defaultSocketPath
    ) -> Result<ParsedCLI, CLIUsageError> {
        var parsed = ParsedCLI(socketPath: defaultSocketPath)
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
                let value = rawArgs[i]
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(CLIUsageError("Missing value for --socket"))
                }
                parsed.socketPath = value
            } else if arg.hasPrefix("--socket=") {
                let value = String(arg.dropFirst("--socket=".count))
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(CLIUsageError("Missing value for --socket"))
                }
                parsed.socketPath = value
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

    public static func buildCommand(from parsed: ParsedCLI) -> Result<IPCCommand, CLIUsageError> {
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
}
