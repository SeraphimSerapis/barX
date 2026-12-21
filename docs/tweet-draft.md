# X post drafts for `hide-ax-indicator.sh`

Attach `assets/hide-ax-indicator-card.png` (1600x900). Straight quotes only, no em dashes.

## Single post

The Dec 1 beta workarounds for macOS 27's Protection Override indicator broke in 27.3 release.

`hide-ax-indicator.sh` clears the blue Live Activity pill and fallback `AXVisualSupportAgent` icon on macOS 27.3 and 27.4.

No sudo, no SIP change, no daemon. Undo with `restore`.

## Short 2-post version

### Post 1

The Dec 1 beta workarounds for macOS 27's Protection Override indicator (`AX_TRANSPARENCY_INDICATOR` and `com.apple.liveactivitiesd AppAuthorizationRecords`) stopped working in the macOS 27.3 release.

`hide-ax-indicator.sh` clears both the Live Activity pill and the white `AXVisualSupportAgent` icon on macOS 27.3 and 27.4.

### Post 2

No sudo, no SIP change, no extra daemon (note: on macOS 27.4, `cfprefsd` may require Full Disk Access for Universal Access writes):

1. Adds `DisplayInUseState` clients to `APIUsageLiveActivityHiddenClients` and posts `notify_post`.
2. Sets `NSStatusItem VisibleCC Item-0 = false` in `-currentHost` and global domains.
3. Updates Control Center's `trackedApplications` via CoreFoundation so the icon drops live.

Use `status --json`, `--dry-run`, or `restore`.
