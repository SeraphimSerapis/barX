# X post drafts for `hide-ax-indicator.sh`

Attach `assets/hide-ax-indicator-card.png` (1600x900). Straight quotes only, no em dashes.

## Single post

The Dec 1 beta workarounds for macOS 27's Protection Override indicator broke in 27.3 release.

`hide-ax-indicator.sh` clears the blue Live Activity pill (and the fallback `AXVisualSupportAgent` icon on 27.3; macOS 27.4+ enforces the smaller white icon).

No sudo, no SIP change, no daemon. Undo with `restore`.

## Short 2-post version

### Post 1

The Dec 1 beta workarounds for macOS 27's Protection Override indicator (`AX_TRANSPARENCY_INDICATOR` and `com.apple.liveactivitiesd AppAuthorizationRecords`) stopped working in the macOS 27.3 release.

`hide-ax-indicator.sh` clears the wide blue Live Activity pill on macOS 27.3 and 27.4+, and also hides the white `AXVisualSupportAgent` icon on 27.3 (27.4+ enforces the smaller white icon).

### Post 2

No sudo, no SIP change, no extra daemon (note: on macOS 27.4+, `cfprefsd` may require Full Disk Access for Universal Access writes):

1. Adds `DisplayInUseState` clients to `APIUsageLiveActivityHiddenClients` and posts `notify_post`.
2. Detects `AXVisualSupportAgent` entitlements at runtime: on 27.3, hides the fallback icon via `NSStatusItem VisibleCC Item-0` and Control Center's `trackedApplications`; on 27.4+, skips those no-op writes and reports the OS lock honestly.

Use `status --json`, `--dry-run`, `grant`, or `restore`.
