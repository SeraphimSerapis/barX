#!/usr/bin/env bash
# Builds BarX, installs it into /Applications, links the barx CLI, and launches it.
#
# The location matters: on macOS 27 the menu bar only matches allow-listed bundle
# IDs for apps in /Applications. Run from anywhere else, BarX hides its own icon
# along with everything else.
set -euo pipefail

cd "$(dirname "$0")/.."

./scripts/build-app.sh

# Ask BarX to quit gracefully so applicationWillTerminate restores managed Control Center entries.
if pgrep -x BarX >/dev/null 2>&1; then
    osascript -e 'tell application id "dev.messerschmidt.barx" to quit' 2>/dev/null || true
    for _ in $(seq 1 10); do
        if ! pgrep -x BarX >/dev/null 2>&1; then
            break
        fi
        sleep 0.2
    done
fi
if pgrep -x BarX >/dev/null 2>&1; then
    pkill -TERM -x BarX 2>/dev/null || true
    for _ in $(seq 1 25); do
        if ! pgrep -x BarX >/dev/null 2>&1; then
            break
        fi
        sleep 0.2
    done
fi
if pgrep -x BarX >/dev/null 2>&1; then
    echo "Error: BarX is still running. Quit it manually before reinstalling." >&2
    exit 1
fi

staging="/Applications/BarX.app.new"
backup="/Applications/BarX.app.old"
rm -rf "$staging" "$backup"
ditto build/BarX.app "$staging"
if ! codesign --verify --deep --strict "$staging"; then
    rm -rf "$staging"
    echo "Error: staged app failed signature verification; keeping existing installation." >&2
    exit 1
fi

had_existing=0
if [[ -d /Applications/BarX.app ]]; then
    mv /Applications/BarX.app "$backup"
    had_existing=1
fi
if ! mv "$staging" /Applications/BarX.app; then
    if [[ "$had_existing" -eq 1 ]]; then
        mv "$backup" /Applications/BarX.app
    fi
    rm -rf "$staging"
    echo "Error: failed to move staged app into /Applications/BarX.app; restored previous copy." >&2
    exit 1
fi
if [[ "$had_existing" -eq 1 ]]; then
    rm -rf "$backup"
fi
codesign --verify --deep --strict /Applications/BarX.app
echo "Installed /Applications/BarX.app"

mkdir -p "$HOME/.local/bin"
cli_link="$HOME/.local/bin/barx"
if [[ -e "$cli_link" && ! -L "$cli_link" ]]; then
    echo "Error: $cli_link already exists and is not a symlink; refusing to overwrite it." >&2
    exit 1
fi
ln -sfn /Applications/BarX.app/Contents/Helpers/barx "$cli_link"
echo "Linked $cli_link -> /Applications/BarX.app/Contents/Helpers/barx"

case ":${PATH:-}:" in
    *":$HOME/.local/bin:"*) ;;
    *)
        echo "Note: $HOME/.local/bin is not in your PATH. Add it to call 'barx' directly."
        ;;
esac

open /Applications/BarX.app
