# AGENTS.md

Instructions for AI coding agents working in or pointed at this repository.

## Task Routing

Pick the smallest path that matches the user's request.

| Request | Tool / Path |
| --- | --- |
| Hide or restore the macOS 27.3/27.4 Accessibility ("Protection Override") indicator | Run `./scripts/hide-ax-indicator.sh` directly. Do not build or install `BarX.app`. |
| Inspect or control menu bar icons via a running BarX | Run the `barx` CLI (`barx schema --json`, `barx status --json`, `barx list --running-only --json`, `barx hide\|show\|always-hide\|reveal`, or offline `barx restore-menubar`). Full reference: `docs/agent-cli.md`. |
| Edit, build, or test BarX code or scripts | Read `docs/decisions.md` before changing menu bar hiding backends or indicator logic. |

### Hiding or restoring the AX indicator

1. Inspect current state read-only first:
   ```sh
   ./scripts/hide-ax-indicator.sh status --json
   ./scripts/hide-ax-indicator.sh --dry-run
   ```
2. Confirm with the user before mutating live macOS preferences unless the user explicitly asked to apply the change.
3. If macOS denies preference access, run `./scripts/hide-ax-indicator.sh grant`. On macOS 27.4+, `cfprefsd` may still require Full Disk Access for the terminal app to write `com.apple.universalaccess`.
4. Apply the requested change with `./scripts/hide-ax-indicator.sh hide` (or `./scripts/hide-ax-indicator.sh restore` to undo from `~/.config/hide-ax-indicator/backup.json`).
5. Re-run `./scripts/hide-ax-indicator.sh status --json` to verify.

Expected OS behavior:
* On macOS 27.3, hiding clears both the blue Live Activity pill and the white `AXVisualSupportAgent` fallback icon.
* On macOS 27.4+, hiding clears the blue Live Activity pill, while macOS enforces the smaller white `AXVisualSupportAgent` fallback icon via `com.apple.private.menubar.allow` and `com.apple.private.menubar.disable-user-hiding`. It cannot be hidden rootless, so `status --json` reports `fallbackIconLockedByOS: true`, `liveActivityHidden: true`, and `hidden: false`.

## Verification Commands

* Swift code: `swift test`
* Indicator script: `./scripts/test-hide-ax-indicator.sh`
* App bundle and signing: `./scripts/build-app.sh` (runs `codesign --verify --deep --strict build/BarX.app`)
* Pre-push hook (replaces GitHub Actions): enable once with `git config core.hooksPath .githooks` (runs all three checks above in `.githooks/pre-push`)

## Safety & State Boundaries

* Do not run `./scripts/install.sh` or mutate live macOS preferences (`com.apple.universalaccess`, `group.com.apple.controlcenter`, `com.apple.accessibility.AXVisualSupportAgent`) during code or test tasks unless explicitly asked.
* `BarX.app` and `scripts/hide-ax-indicator.sh` share `~/.config/hide-ax-indicator/backup.json` (older `BarX.app` `UserDefaults` backups migrate automatically on read), so either tool can restore changes made by the other.
* Keep signing certificate hashes, Team IDs, credentials, and local host paths out of tracked files and logs.
* `BarX.app` must run from `/Applications/BarX.app` for macOS 27.0-27.3 bundle-ID matching and stable Accessibility trust.
