# Agent and CLI reference

The `barx` CLI talks to a running `BarX.app` instance over a local Unix domain socket. Use it from
shell scripts or AI agents to inspect menu bar state, change visibility tiers, reveal items, edit
configuration, or manage the Protection Override indicator.

`scripts/install.sh` symlinks `~/.local/bin/barx` to `/Applications/BarX.app/Contents/Helpers/barx`.

## Quick start

```sh
barx schema --json
barx status --json
barx list --running-only --json
barx hide com.example.Slack
barx reveal Slack
barx toggle
```

`barx schema`, `barx restore-menubar`, `--help`, and `--version` work offline and do not require
`BarX.app` to be running.

## Global options

| Flag | Effect |
| --- | --- |
| `--json` | Emit pretty-printed JSON on stdout using the `IPCResponse` envelope. |
| `--socket <path>` | Override the IPC socket path (also accepts `--socket=<path>` or `BARX_SOCKET`). |
| `-h`, `--help` | Print help and exit `0`. |
| `--version` | Print `barx <version>` (includes `(<commit>, <YYYY-MM-DD HH:MMZ>)` when run from `BarX.app` with build metadata in `Info.plist`) and exit `0`. With `--json`, emits a `pong` response envelope. |
| `--` | Stop flag parsing so later arguments are read as targets. |

## Commands

| Command | Wire `op` | Description |
| --- | --- | --- |
| `barx status` | `status` | Show BarX version, expansion state, backend, trust state, menu bar access requirement, allow-list availability, active assertion, clock-zone state, indicator flag, tier counts, and socket path. |
| `barx list [--tier <tier>] [--running-only]` | `list` | List menu bar items. `<tier>` is `visible`, `hidden`, or `always-hidden`. |
| `barx show <target...>` | `setVisibility` | Set one or more bundle IDs or app names to `visible`. |
| `barx hide <target...>` | `setVisibility` | Set one or more bundle IDs or app names to `hidden`. |
| `barx always-hide <target...>` | `setVisibility` | Set one or more bundle IDs or app names to `always-hidden`. |
| `barx set <tier> <target...>` | `setVisibility` | Set `<target...>` to `<tier>` (`visible`, `hidden`, or `always-hidden`). Accepts `barx set <target> <tier>` when given 2 arguments and the second is a valid tier. |
| `barx reveal <target>` | `reveal` | Temporarily reveal and activate a single menu bar item. |
| `barx expand [--all]` | `expand` | Expand hidden items. Add `--all` to include `always-hidden` items. |
| `barx collapse` | `collapse` | Collapse back to visible items only. |
| `barx toggle [--all]` | `toggle` | Toggle expanded or collapsed state. Add `--all` to include `always-hidden` items. |
| `barx config get` | `getConfig` | Print the active `BarXConfig` JSON. |
| `barx config set <key> <value>` | `setConfig` | Update and persist one configuration key. |
| `barx indicator <status\|hide\|restore>` | `indicator` | Inspect, hide, or restore the macOS Protection Override indicator. |
| `barx restore-menubar` | (offline) | Restore BarX-managed Control Center hidden icons directly from `managed-hidden.json`. Exits `0` if the ledger is missing or empty (emitting `updated` with empty `targets` when `--json` is set). |
| `barx schema` | `schema` | Print the machine-readable IPC schema (schema version `1`, works offline). |

The wire protocol also defines `{"op":"ping"}`, which returns `{"type":"pong","version":"..."}`. It
has no dedicated CLI subcommand.

## Configuration keys

Pass these keys to `barx config set <key> <value>`:

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `defaultVisibility` | `visible\|hidden\|always-hidden` | `visible` | Default tier for apps without an explicit rule. |
| `hiddenSystemItems` | comma-separated ints | `""` | System item IDs hidden while collapsed (`2` clock, `5` sound, `6` wifi, `8` controlCenter). |
| `revealMode` | `floating-bar\|inline-expand` | `floating-bar` | How hidden items are revealed. |
| `autoRehideSeconds` | double | `5.0` | Seconds before auto-collapsing after reveal (`0` disables). |
| `hoverToReveal` | bool | `false` | Expand when hovering over the BarX icon. |
| `clockZoneFixEnabled` | bool | `true` | Temporarily lift the allow-list assertion when the pointer enters the clock zone. |
| `clockZoneWidth` | double | `220` | Width in points from the right edge treated as the clock zone. |
| `hideProtectionIndicator` | bool | `false` | Hide the macOS Accessibility Protection Override indicator. |
| `ipcEnabled` | bool | `true` | Enable the local Unix-domain IPC socket server. |
| `iconStyle` | `ellipsis\|chevron\|dots\|slider` | `ellipsis` | Status bar icon style for BarX. |

`config get` returns the full `BarXConfig` object, which also includes `schemaVersion`, `appRules`,
`toggleHotKey`, and `searchHotKey`.

## Wire protocol

Transport uses `AF_UNIX` `SOCK_STREAM` with one newline-terminated JSON object per request and one
newline-terminated JSON object per response.

* Default socket path: `~/Library/Application Support/BarX/barx.sock`
* Env override: `BARX_SOCKET`
* Request limit: `65536` bytes (64 KB)
* Response limit: `4194304` bytes (4 MB)
* Socket read/write timeout: `5` seconds default (`15` seconds in `barx` CLI for `list`, `reveal`, and `indicator`)
* Max socket path length: `103` bytes (macOS `sockaddr_un.sun_path` is 104 bytes including NUL)

Request shape:

```json
{"id":"req-1","command":{"op":"list","tier":"hidden","runningOnly":true}}
```

Response shape (`schemaVersion: 1`):

```json
{
  "ok": true,
  "id": "req-1",
  "schemaVersion": 1,
  "result": {
    "type": "items",
    "items": [
      {
        "bundleID": "com.example.Slack",
        "displayName": "Slack",
        "tier": "hidden",
        "isRunning": true,
        "isApple": false,
        "isSystemItem": false,
        "disallowedBySystemSettings": false,
        "isOffScreenOrNotched": false
      }
    ]
  }
}
```

Result `type` values and payload fields:

| `result.type` | Fields |
| --- | --- |
| `pong` | `version` |
| `status` | `status`: `version`, `isExpanded`, `includeAlwaysHidden`, `allowListAvailable`, `assertionActive`, `clockZoneActive`, `hideProtectionIndicator`, `visibleCount`, `hiddenCount`, `alwaysHiddenCount`, `socketPath`, `isTrusted`, `hidingBackend`, `needsMenuBarAccess` |
| `items` | `items[]`: `bundleID`, `displayName`, `tier`, `isRunning`, `isApple`, `isSystemItem`, `systemItemID` (optional), `disallowedBySystemSettings`, `isOffScreenOrNotched` |
| `updated` | `targets[]`, `tier` |
| `revealed` | `target` |
| `state` | `isExpanded`, `includeAlwaysHidden` |
| `config` | `config`: `BarXConfig` JSON |
| `indicator` | `indicator`: `available`, `hideEnabled`, `activeClients[]` (`id`, `displayName`, optional `bundlePath`), optional `message`, optional `liveActivityHidden`, optional `fallbackIconLockedByOS` |
| `schema` | `schema`: `schemaVersion`, `socketEnvVar`, `defaultSocketPath`, `commands[]`, `configKeys[]`, `exitCodes` |

Errors return `ok: false` with `error: { "code": "...", "message": "..." }`.

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | Success. |
| `1` | Usage error or invalid arguments (`code: "usage_error"`). |
| `2` | `BarX.app` not running or IPC socket unreachable (`code: "socket_unreachable"` or `"transport_error"`). |
| `3` | Server returned an error response (`ok: false`). |

## Security model

* BarX creates missing socket parent directories (and always enforces `0700` on the default
  `~/Library/Application Support/BarX` directory) with mode `0700`, and creates the socket file with
  mode `0600`. Existing custom parent directories keep their permissions.
* Before handling any request, `LocalIPCServer` calls `getpeereid` and drops connections whose
  effective UID does not match BarX's effective UID.
* On startup, BarX connects to an existing socket path before unlinking it. If a live server
  answers, startup refuses to overwrite the socket. Only stale sockets (`ECONNREFUSED` or `ENOENT`)
  are unlinked.
* Setting `ipcEnabled` to `false` stops the listener, increments the server generation, shuts down
  other accepted client sockets, and rejects any in-flight request before dispatch. When disabled
  over IPC itself, the requesting client still receives its final response before its socket closes.
* **Same-UID threat model.** Any process running under your macOS user account can connect while IPC
  is enabled and invoke BarX's granted permissions (including toggling menu bar visibility or hiding
  the Protection Override indicator). Disable `ipcEnabled` when you do not need CLI or agent
  automation.
