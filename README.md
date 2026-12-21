# BarX

A menu bar manager for Apple Silicon Macs on macOS 27 (v0.2.0). BarX keeps icons under control when
macOS 27's single `MenuBarAgent` bar breaks classic spacer tricks.

## Quickstart: Hide the macOS 27.3/27.4 AX indicator

If you only want to suppress the macOS Accessibility ("System & App Protection Override") indicator,
run the standalone script directly without building or installing `BarX.app`:

```sh
./scripts/hide-ax-indicator.sh status --json
./scripts/hide-ax-indicator.sh --dry-run
./scripts/hide-ax-indicator.sh grant   # only if macOS blocks preference access
./scripts/hide-ax-indicator.sh hide
./scripts/hide-ax-indicator.sh restore
```

On macOS 27.3, this hides both the blue Live Activity pill and the white `AXVisualSupportAgent`
fallback icon. On macOS 27.4+, it hides the blue pill, while Apple enforces the smaller monochrome
white icon and does not allow hiding it rootless. Agents pointed at this repo follow
[AGENTS.md](AGENTS.md) and use this path automatically. See
[Hiding the macOS 27.3/27.4 Protection Override indicator](#hiding-the-macos-273274-protection-override-indicator)
for details.

## What changed in v2

* Replaced the fixed visible-count cutoff and dropdown `NSMenu` with three per-app visibility tiers:
  `visible`, `hidden`, and `always-hidden`.
* Added a floating Liquid Glass reveal panel (with `.ultraThinMaterial` fallback on macOS 15) and
  inline Quick Search (`⌥⌘K`).
* Added the `barx` CLI and a local Unix-socket IPC server with same-UID peer auth.
* Added a clock-zone fix so clicking the clock still opens Notification Center while icons are hidden.
* Expanded the allowed system item range from `0..<64` to `0..<256` and filtered phantom icons disabled
  in System Settings > Menu Bar.
* Added an optional toggle and standalone script (`scripts/hide-ax-indicator.sh`) to hide the macOS
  27.3/27.4 Accessibility Protection Override Live Activity pill (and fallback icon on 27.3) without
  sudo or SIP changes.
* Switched packaging to Developer ID Application priority with Hardened Runtime, an app icon, and a
  notarization script.

## Features

* **Three-tier rules.** Assign each app to `visible`, `hidden`, or `always-hidden` in Settings or via
  `barx`.
* **Floating bar and Quick Search.** Click the BarX status item (or press `⌥⌘B`) to toggle hidden
  items. Option-click to include `always-hidden` items. Press `⌥⌘K` to fuzzy-search and open an item
  from the keyboard.
* **Inline expand option.** Switch `revealMode` to `inline-expand` if you prefer icons revealed right
  in the menu bar.
* **Auto-rehide and hover.** Optionally collapse after a delay (`autoRehideSeconds`, default `5.0`,
  `0` disables) or expand on pointer hover.
* **Clock-zone fix (macOS 27.0-27.3).** Temporarily lifts the assessment-mode allow-list restriction
  when the pointer enters the clock zone (`clockZoneWidth`, default `220` pt) so Notification Center
  clicks work. Not needed on macOS 27.4's Control Center backend.
* **System items control (macOS 27.0-27.3).** Optionally hide system items such as Wi-Fi (`6`) or
  Sound (`5`) while collapsed on the assessment-mode backend.
* **CLI and agent control.** Inspect state, change tiers, reveal items, and manage config from the
  terminal or AI agents. See [docs/agent-cli.md](docs/agent-cli.md).

On macOS 27.0-27.3 (assessment-mode backend), quitting or crashing restores every icon automatically.
On macOS 27.4 (Control Center backend), hiding updates `trackedApplications` persistently while BarX
tracks BarX-managed bundle IDs in `~/Library/Application Support/BarX/managed-hidden.json`. Quitting
gracefully (including `SIGTERM`/`SIGINT`) restores every BarX-managed icon; after a hard crash or
uninstall, relaunching BarX or running `barx restore-menubar` replays the ledger to restore them.

## Build, install, and notarize

```sh
# Build build/BarX.app (arm64, both BarX and barx binaries)
./scripts/build-app.sh

# Build, install to /Applications/BarX.app, symlink ~/.local/bin/barx, and launch
./scripts/install.sh

# Submit to Apple notarization, staple, and verify with spctl
NOTARY_PROFILE=barx-notary ./scripts/notarize.sh
```

`scripts/build-app.sh` picks a signing identity in this order:

1. `CODESIGN_IDENTITY` if set in the environment.
2. First `Developer ID Application:` identity in the keychain.
3. First `Apple Development:` identity in the keychain.
4. Ad-hoc `-` fallback.

Developer ID builds (or `CODESIGN_HARDENED=1`) sign inside-out (`barx` first, then `BarX.app`) with
Hardened Runtime, a secure timestamp, and minimal empty entitlements (`Resources/BarX.entitlements`).
Use a real signing identity so macOS keeps your Accessibility permission across rebuilds.

BarX must run from `/Applications/BarX.app`. On macOS 27.0-27.3, the allow-list only matches bundle
IDs installed there (running from another folder hides BarX's own icon), and using `/Applications`
everywhere keeps Accessibility trust consistent across rebuilds.

On first launch, grant Accessibility permission in System Settings > Privacy & Security >
Accessibility. On macOS 27.4, also allow **Menu Bar preferences access** (Control Center
`trackedApplications`) when prompted in BarX Settings so BarX can hide icons. Hiding the Protection
Override indicator (`com.apple.universalaccess`) additionally requires write permission that macOS
27.4's `cfprefsd` may gate behind Full Disk Access.

## `barx` CLI quickstart

```sh
barx schema --json
barx status --json
barx list --running-only
barx hide com.example.Slack
barx always-hide com.example.Updater
barx reveal Slack
barx toggle --all
barx config set revealMode floating-bar
barx indicator status
```

Full commands, wire protocol, config keys, exit codes, and security details live in
[docs/agent-cli.md](docs/agent-cli.md).

## Hiding the macOS 27.3/27.4 Protection Override indicator

Older beta workarounds (`AX_TRANSPARENCY_INDICATOR` and `AppAuthorizationRecords`) stopped working in
macOS 27.3 release. This repo includes a standalone, rootless script that hides the blue Live
Activity pill without sudo or SIP changes:

```sh
./scripts/hide-ax-indicator.sh status --json
./scripts/hide-ax-indicator.sh --dry-run
./scripts/hide-ax-indicator.sh grant   # only if macOS blocks preference access
./scripts/hide-ax-indicator.sh hide
./scripts/hide-ax-indicator.sh restore
```

Behavior differs between macOS 27.3 and 27.4+:

* **macOS 27.3:** hides both the blue Live Activity pill and the fallback white
  `AXVisualSupportAgent` icon via `NSStatusItem VisibleCC Item-0` and Control Center's
  `trackedApplications`.
* **macOS 27.4+:** hides the blue Live Activity pill. Apple added `com.apple.private.menubar.allow`
  and `com.apple.private.menubar.disable-user-hiding` to `AXVisualSupportAgent.app` and forced its
  fallback status item visible in `XVSDisplayInUseMenuExtraItem`, so the smaller monochrome white icon
  is enforced by the OS and cannot be hidden rootless. Both `hide-ax-indicator.sh` and `BarX.app`
  detect those entitlements at runtime, report `fallbackIconLockedByOS: true`, and skip Control
  Center and `VisibleCC` writes on 27.4+.

On macOS 27.4+, `cfprefsd` may also require Full Disk Access for your terminal app (or for
`BarX.app`) before writes to `com.apple.universalaccess` persist.

Pass `--bundle <id>` (repeatable) to include extra clients, or `--fixture-dir <dir>` to test against
temporary plists. Originals are backed up to `~/.config/hide-ax-indicator/backup.json` on the first
run so `restore` puts back exact values. You can also control this from BarX Settings under
**Indicator**, the status item menu, the floating bar shield button, or via
`barx indicator <status|hide|restore>`. Both the standalone script and `BarX.app` share
`~/.config/hide-ax-indicator/backup.json` (with one-time migration from older `UserDefaults`
backups), so either tool can restore changes made by the other.

Run the script's fixture test suite with:

```sh
./scripts/test-hide-ax-indicator.sh
```

## How it works

| Job | Mechanism | Public API |
| --- | --- | --- |
| Find icons, owners, and frames | `AXExtrasMenuBar` of each running app | Yes |
| Hide icons | `MenuBarClientCore` allow-list (27.0-27.3) or Control Center `trackedApplications` (27.4+) | No, private framework / undocumented plist |
| Open a hidden icon's menu | `AXPress` on the item | Yes |
| Filter disabled menu bar items | Control Center `trackedApplications` plist | No, undocumented plist |
| Hide Protection Override indicator | `APIUsageLiveActivityHiddenClients` and `AXVisualSupportAgent` prefs | No, private symbol/prefs |
| CLI and agent control | Unix domain socket (`getpeereid` same-UID auth) | Yes |

Private symbols live in `Sources/MenuBarPrivate` and resolve at runtime. If a macOS update removes
them, BarX fails open on assessment mode and refuses to overwrite malformed `trackedApplications`
data on Control Center mode. See [docs/decisions.md](docs/decisions.md) for the design trade-offs.

## Limitations on macOS 27

* Hiding works per app. If an app shows two menu bar icons, both share one visibility tier.
* On macOS 27.4, `MenuBarAgent` rejects `MBAssessmentModeAssertion` with a missing entitlement error,
  so BarX uses Control Center's `trackedApplications` plist instead. System-item hiding (`wifi`,
  `sound`) and the clock-zone fix only apply on the 27.0-27.3 assessment-mode backend.
* Relying on private APIs and undocumented plists rules out Mac App Store distribution and can break
  in a future macOS update.
* BarX must live in `/Applications/BarX.app`; translocated or non-`/Applications` copies get hidden
  by the macOS 27.0-27.3 assessment-mode allow-list and lose stable Accessibility trust.
* Apps without a bundle ID cannot be allow-listed while collapsed.
* On macOS 27.0-27.3, while the assessment assertion is active, clicking the clock does not open
  Notification Center unless the clock-zone fix is enabled (enabled by default).
* Notch occlusion detection uses `safeAreaInsets` and `auxiliaryTopLeftArea`/`auxiliaryTopRightArea`;
  some off-screen items still cannot be clicked synthetically and rely on `AXPress`.
* Control Center's `trackedApplications` and Universal Access's `DisplayInUseState` are undocumented
  plists. BarX validates every alternating key/value pair and leaves malformed or unreadable plists
  unmodified.

## Develop

```sh
swift build
swift test
```

`BarXCore` holds the visibility model, allow-list planner, Control Center plist parser, layout and
fuzzy search helpers, and IPC transport with unit tests in `Tests/BarXCoreTests`. The `BarX` app
target needs Accessibility access and `/Applications` to verify end to end.

BarX logs under the `dev.messerschmidt.barx` subsystem:

```sh
log stream --level info --predicate 'subsystem == "dev.messerschmidt.barx"'
```
