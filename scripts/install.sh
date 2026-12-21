#!/usr/bin/env bash
# Builds BarX, installs it into /Applications, links the barx CLI, and launches it.
#
# The location matters: on macOS 27 the menu bar only matches allow-listed bundle
# IDs for apps in /Applications. Run from anywhere else, BarX hides its own icon
# along with everything else.
set -euo pipefail

cd "$(dirname "$0")/.."

./scripts/build-app.sh

# Quitting the old copy also restores every icon it was hiding.
if pkill -x BarX 2>/dev/null; then
    for _ in $(seq 1 25); do
        if ! pgrep -x BarX >/dev/null 2>&1; then
            break
        fi
        sleep 0.2
    done
fi

rm -rf /Applications/BarX.app
ditto build/BarX.app /Applications/BarX.app
codesign --verify --deep --strict /Applications/BarX.app
echo "Installed /Applications/BarX.app"

mkdir -p "$HOME/.local/bin"
ln -sfn /Applications/BarX.app/Contents/Helpers/barx "$HOME/.local/bin/barx"
echo "Linked $HOME/.local/bin/barx -> /Applications/BarX.app/Contents/Helpers/barx"

case ":${PATH:-}:" in
    *":$HOME/.local/bin:"*) ;;
    *)
        echo "Note: $HOME/.local/bin is not in your PATH. Add it to call 'barx' directly."
        ;;
esac

open /Applications/BarX.app
