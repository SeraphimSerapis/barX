# Decisions

## Hide icons with the private MenuBarClientCore allow-list

2026-10-29

**Decision.** On macOS 27, BarX hides other apps' status items through `MBAssessmentModeAssertion` and
`MBAssessmentModeConfiguration` from the private `MenuBarClientCore` framework. These classes back
assessment (exam) mode, which restricts the menu bar to an allow-list of bundle IDs plus numbered system
items.

**Why.** macOS 27 renders every status item inside one `MenuBarAgent` window. Testing on 27.2 showed
that widening a separator `NSStatusItem` leaves other items where they are, so the separator approach
used by Hidden Bar, Dozer, and older Ice releases no longer hides anything. `CGWindowList` no longer
lists one window per item either. The allow-list was the only working hiding mechanism we found.
Hidden Bar 1.11 ships the same approach.

**Trade-offs.**

* Private API. A macOS update can remove or change it. The shim resolves it at runtime and fails open,
  leaving every icon visible.
* Rules out the Mac App Store.
* Per-app granularity, and Apple's own items can't be hidden.
* While the restriction is active, clicking the clock does not open Notification Center.
* The allow-list only matches apps installed in `/Applications`. BarX must live there or it hides its
  own icon.

**Rejected.** Public APIs only. Reordering still works that way, but hiding, the overflow menu, and the
visible count would not exist on macOS 27.

**Revisit when** Apple ships a public API for managing other apps' status items, or a macOS release
breaks the assertion classes.

## Three-tier visibility, floating glass bar, and Quick Search

2026-12-21

**Decision.** Replace the single `visibleCount` cutoff and dropdown `NSMenu` with per-app visibility
tiers (`visible`, `hidden`, `always-hidden`), a floating Liquid Glass panel (falling back to
`.ultraThinMaterial` on macOS 15), and inline Quick Search (`⌥⌘K`). Keep inline menu bar expansion
as an option (`revealMode: "inline-expand"`).

**Why.** A numeric cutoff breaks whenever apps launch, quit, or shift order behind the notch. An
explicit rule per bundle ID stays predictable across restarts, and `always-hidden` separates rare
items from daily overflow. A borderless `NSPanel` supports search, keyboard selection, and right-click
tier changes without closing and reopening a system menu.

**Trade-offs.**

* Config moved to schema version 2 (`~/Library/Application Support/BarX/config.json`).
* The floating panel needs explicit display clamping, Escape handling, and outside-click dismissal.

**Rejected.** Keeping `visibleCount` with an `NSMenu` list. It could not distinguish always-hidden
apps or host keyboard-driven fuzzy search.

**Revisit when** Apple adds native overflow grouping or search to `MenuBarAgent`.

## Local Unix domain socket IPC with same-UID peer auth

2026-12-21

**Decision.** Expose BarX control to the `barx` CLI and automation through a newline-delimited JSON
protocol over an `AF_UNIX` `SOCK_STREAM` socket at `~/Library/Application Support/BarX/barx.sock`
(override with `BARX_SOCKET`). Lock the parent directory to `0700`, the socket file to `0600`, and
reject any connection where `getpeereid` does not match BarX's effective UID.

**Why.** A local socket needs no open TCP port, no bearer token management, and no network
entitlement. Same-UID verification blocks other local users from toggling menu bar state. Probing an
existing socket path before unlinking avoids hijacking a live instance.

**Trade-offs.**

* macOS limits `sockaddr_un.sun_path` to 104 bytes including the NUL terminator, so long custom
  `BARX_SOCKET` paths fail with an error.
* Agents and scripts need `BarX.app` running for every command except `barx schema`,
  `barx restore-menubar`, `--help`, and `--version`.

**Rejected.** Localhost HTTP server. It adds port conflicts, network firewall prompts, and secret
management without helping local callers.

**Revisit when** BarX needs remote control across hosts or sandboxed client extensions that cannot
open the socket path.

## Clock-zone fix, 0..<256 system item range, and Control Center filtering

2026-12-21

**Decision.** Temporarily lift the allow-list assertion when the pointer enters the clock zone
(`clockZoneFixEnabled`, default width `220` pt). Expand the allowed system item ID range from
`0..<64` to `0..<256` (with `hiddenSystemItems` subtracting IDs like Wi-Fi or Sound). Filter out
phantom apps that have `isAllowed = false` in Control Center's `trackedApplications` binary plist.

**Why.** Active assessment assertions block clicking the clock to open Notification Center. Lifting
the assertion on pointer entry restores the click without adding a separate mode switch. Raising the
system ID range stops newer macOS 27 items (such as Screen Mirroring) from disappearing. Reading
`trackedApplications` prevents icons disabled in System Settings from appearing in BarX's counts or
allow-list.

**Trade-offs.**

* Briefly lifting the assertion inside the clock zone flashes hidden icons for users who hover the
  clock.
* `trackedApplications` is an undocumented alternating `[key, value]` binary plist schema. The
  parser returns `nil` on malformed data, callers treat failures as empty when filtering UI, and
  BarX never overwrites unreadable data.

**Rejected.** Hardcoding a small allow-list of system IDs. New macOS builds allocate higher IDs and
silently lose icons.

**Revisit when** Apple fixes Notification Center clicks under assessment assertions or changes the
`trackedApplications` plist layout.

## macOS 27.3/27.4 Protection Override indicator hiding

2026-12-21

**Decision.** Hide the macOS 27.3/27.4 Accessibility "System & App Protection Override" Live Activity
pill (and the `AXVisualSupportAgent` fallback icon where the OS permits) via two user-initiated
paths: a standalone script (`scripts/hide-ax-indicator.sh`) with backup/restore and dry-run modes,
and an optional in-app toggle (`hideProtectionIndicator`, off by default). Detect macOS 27.4+
entitlement enforcement dynamically at runtime rather than hardcoding an OS version check.

**Why.** Older beta workarounds (`AX_TRANSPARENCY_INDICATOR` and `com.apple.liveactivitiesd
AppAuthorizationRecords`) stopped working in macOS 27.3 release. Updating
`APIUsageLiveActivityHiddenClients` (via `_AXAPIUsageSetLiveActivityHiddenForClient` with `defaults`
fallback and Darwin notification) hides the wide blue Live Activity pill rootless on both macOS
27.3 and 27.4 without sudo or SIP changes. On macOS 27.3, setting `AXVisualSupportAgent`
`NSStatusItem VisibleCC Item-0` and Control Center `trackedApplications` `isAllowed = false` also
hides the fallback white icon. On macOS 27.4, Apple added `com.apple.private.menubar.allow` and
`com.apple.private.menubar.disable-user-hiding` to `AXVisualSupportAgent.app` (causing `MenuBarAgent`
to bypass `trackedApplications`) and updated `XVSDisplayInUseMenuExtraItem` to force `setVisible(true)`
even when AppKit restores `Item-0` as hidden. Both tools therefore probe `AXVisualSupportAgent.app`
entitlements (`SecCodeCopySigningInformation` in Swift, `codesign -d --entitlements :-` in the
script), report `fallbackIconLockedByOS: true`, and skip no-op Control Center and `VisibleCC` writes
on 27.4+ while still restoring any pre-existing backups that recorded them.

**Trade-offs.**

* Modifies undocumented macOS preference keys and calls a private `libAccessibility.dylib` symbol.
* Hiding is opt-in so users keep the OS transparency indicator unless they choose to suppress it.
* On macOS 27.4+, the smaller monochrome white `AXVisualSupportAgent` fallback icon remains visible
  unless SIP is disabled or a `com.apple.rootless.critical` system daemon is interfered with, which
  BarX refuses to do.
* Both paths share `~/.config/hide-ax-indicator/backup.json` (older `BarX.app` `UserDefaults` backups
  migrate once on read) and refuse to overwrite malformed `trackedApplications` data.

**Rejected.** Enabling indicator hiding automatically on launch. Changing system transparency UI
should require explicit user intent.

**Revisit when** Apple exposes a public setting for Accessibility Live Activity pills or changes
`DisplayInUseState` / `APIUsageLiveActivityHiddenClients`.

## Control Center hiding backend and transactional recovery ledger on macOS 27.4+

2026-12-21

**Decision.** On macOS 27.4 and newer, hide third-party apps by toggling `isAllowed` in Control
Center's `trackedApplications` plist instead of calling `MBAssessmentModeAssertion`. Persist a
recovery ledger at `~/Library/Application Support/BarX/managed-hidden.json` containing the union of
previous and proposed BarX-managed bundle IDs before every write, verify writes via a fresh
`defaults export`, handle `SIGTERM`/`SIGINT` so graceful quits restore icons, and expose an offline
`barx restore-menubar` recovery command.

**Why.** macOS 27.4's `MenuBarAgent` rejects `MBAssessmentModeAssertion` with
`VisibilityRestrictionError error 1` (`missing entitlement: com.apple.private.menubar.visibility-restriction`).
Unlike a temporary assertion, Control Center edits persist across crashes, kills, and uninstalls, so
recovery state must survive every failure boundary without overwriting pre-existing user settings.

**Trade-offs.**

* Requires Control Center preferences access granted by the user.
* `hiddenSystemItems` and the clock-zone workaround apply only on the 27.0-27.3 assessment-mode
  backend.
* Strict alternating `[key, value]` validation and post-write verification add a small `defaults`
  read-back cost on each mutation.

**Revisit when** Apple ships a public menu bar management API or changes `trackedApplications`.

## Developer ID Application and Hardened Runtime signing priority

2026-12-21

**Decision.** Sign `build/BarX.app` inside-out (`barx` first, then `BarX.app`) using this priority:
explicit `CODESIGN_IDENTITY`, first `Developer ID Application:` identity, first `Apple Development:`
identity, then ad-hoc `-`. Enable `--options runtime --timestamp` with an empty
`Resources/BarX.entitlements` when signing with Developer ID (or when `CODESIGN_HARDENED=1`). Provide
`scripts/notarize.sh` for notary submission, stapling, and `spctl` assessment.

**Why.** macOS ties Accessibility permission grants to the code signature. A stable signing identity
keeps permissions intact across rebuilds, and Hardened Runtime with notarization satisfies
Gatekeeper on other Macs. Apple's private frameworks in `MenuBarClientCore` and `libAccessibility`
load under Hardened Runtime without disabling library validation.

**Trade-offs.**

* Ad-hoc fallback still resets Accessibility trust on every rebuild for contributors without a signing
  certificate.
* Notarization requires a stored `notarytool` keychain profile.

**Rejected.** Adding `disable-library-validation` or other broad entitlements. Not needed for system
frameworks and weakens runtime protection.

**Revisit when** BarX loads third-party plugins or ships via a different distribution channel.
