#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${SCRIPT_DIR}/hide-ax-indicator.sh"
TMPDIR_FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/hide-ax-test.XXXXXX")"
trap 'rm -rf "${TMPDIR_FIXTURE}"' EXIT

echo "Running fixture tests in ${TMPDIR_FIXTURE}"

# Build realistic binary fixture plists.
/usr/bin/python3 - "${TMPDIR_FIXTURE}" <<'PY'
import os, plistlib, sys

base = sys.argv[1]

display_state = {
    "version": 1,
    "session": 42,
    "usage": {},
    "clients": [
        {"client": {"identityKey": "bundle:com.example.AppOne", "displayName": "AppOne"}},
        {"client": {"identityKey": "path:/Applications/Helper.app/Contents/MacOS/Helper", "displayName": "Helper"}},
        {"client": {"identityKey": "bundle:com.example.AppOne", "displayName": "AppOne"}},
    ],
}
ua_plist = {
    "DisplayInUseState": plistlib.dumps(display_state, fmt=plistlib.FMT_BINARY),
    "APIUsageLiveActivityHiddenClients": ["com.preexisting.Tool"],
    "unrelatedUAKey": True,
}
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump(ua_plist, f, fmt=plistlib.FMT_BINARY)

tracked = [
    {"bundle": {"_0": "org.mozilla.firefox"}},
    {
        "isAllowed": False,
        "location": {"bundle": {"_0": "org.mozilla.firefox"}},
        "menuItemLocations": [{"bundle": {"_0": "org.mozilla.firefox"}}],
    },
    {"bundle": {"_0": "com.example.KeepMe"}},
    {
        "isAllowed": True,
        "location": {"bundle": {"_0": "com.example.KeepMe"}},
        "menuItemLocations": [{"bundle": {"_0": "com.example.KeepMe"}}],
        "extraField": "preserve-me",
    },
]
cc_plist = {
    "trackedApplications": plistlib.dumps(tracked, fmt=plistlib.FMT_BINARY),
    "unrelatedCCKey": "stay-intact",
}
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump(cc_plist, f, fmt=plistlib.FMT_BINARY)

# axvisual-currenthost starts with True; axvisual-anyhost starts absent to verify key deletion on restore.
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({"NSStatusItem VisibleCC Item-0": True, "keepCurrent": 1}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({"keepAny": 2}, f, fmt=plistlib.FMT_BINARY)
PY

# Snapshot original fixture hashes for dry-run check.
ORIG_UA_SHA="$(shasum -a 256 "${TMPDIR_FIXTURE}/com.apple.universalaccess.plist" | awk '{print $1}')"
ORIG_CC_SHA="$(shasum -a 256 "${TMPDIR_FIXTURE}/group.com.apple.controlcenter.plist" | awk '{print $1}')"
ORIG_CUR_SHA="$(shasum -a 256 "${TMPDIR_FIXTURE}/axvisual-currenthost.plist" | awk '{print $1}')"
ORIG_ANY_SHA="$(shasum -a 256 "${TMPDIR_FIXTURE}/axvisual-anyhost.plist" | awk '{print $1}')"

# 1. hide --dry-run makes zero edits and creates no backup.
"${TARGET}" hide --dry-run --fixture-dir "${TMPDIR_FIXTURE}" >/dev/null
test ! -e "${TMPDIR_FIXTURE}/backup.json"
test "${ORIG_UA_SHA}" = "$(shasum -a 256 "${TMPDIR_FIXTURE}/com.apple.universalaccess.plist" | awk '{print $1}')"
test "${ORIG_CC_SHA}" = "$(shasum -a 256 "${TMPDIR_FIXTURE}/group.com.apple.controlcenter.plist" | awk '{print $1}')"
test "${ORIG_CUR_SHA}" = "$(shasum -a 256 "${TMPDIR_FIXTURE}/axvisual-currenthost.plist" | awk '{print $1}')"
test "${ORIG_ANY_SHA}" = "$(shasum -a 256 "${TMPDIR_FIXTURE}/axvisual-anyhost.plist" | awk '{print $1}')"
echo "PASS: dry-run makes zero edits"

# 2. status --json reports visible before hide.
STATUS_BEFORE="$("${TARGET}" status --json --fixture-dir "${TMPDIR_FIXTURE}")"
/usr/bin/python3 - "${STATUS_BEFORE}" <<'PY'
import json, sys
s = json.loads(sys.argv[1])
assert s["hidden"] is False, s
assert s["mode"] == "fixture", s
assert s["detectedClients"] == [
    "com.example.AppOne",
    "/Applications/Helper.app/Contents/MacOS/Helper",
], s
assert s["controlCenterValid"] is True, s
assert s["controlCenterAXVisualAllowed"] is None, s
assert s["hasBackup"] is False, s
PY
echo "PASS: status --json before hide"

# 3. hide applies normalized deduped IDs + --bundle + both visibility scopes + trackedApplications while keeping unrelated apps.
"${TARGET}" hide --bundle "bundle:com.example.Extra" --fixture-dir "${TMPDIR_FIXTURE}" >/dev/null
BACKUP_SHA_1="$(shasum -a 256 "${TMPDIR_FIXTURE}/backup.json" | awk '{print $1}')"
/usr/bin/python3 - "${TMPDIR_FIXTURE}" <<'PY'
import os, plistlib, sys

base = sys.argv[1]
with open(os.path.join(base, "com.apple.universalaccess.plist"), "rb") as f:
    ua = plistlib.load(f)
assert ua["APIUsageLiveActivityHiddenClients"] == [
    "com.preexisting.Tool",
    "com.example.AppOne",
    "/Applications/Helper.app/Contents/MacOS/Helper",
    "com.example.Extra",
], ua
assert ua["unrelatedUAKey"] is True, ua

with open(os.path.join(base, "axvisual-currenthost.plist"), "rb") as f:
    cur = plistlib.load(f)
assert cur["NSStatusItem VisibleCC Item-0"] is False, cur
assert cur["keepCurrent"] == 1, cur

with open(os.path.join(base, "axvisual-anyhost.plist"), "rb") as f:
    anyh = plistlib.load(f)
assert anyh["NSStatusItem VisibleCC Item-0"] is False, anyh
assert anyh["keepAny"] == 2, anyh

with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "rb") as f:
    cc = plistlib.load(f)
assert cc["unrelatedCCKey"] == "stay-intact", cc
tracked = plistlib.loads(cc["trackedApplications"])
assert len(tracked) == 6, tracked
assert tracked[0] == {"bundle": {"_0": "com.apple.accessibility.AXVisualSupportAgent"}}, tracked[0]
assert tracked[1]["isAllowed"] is False, tracked[1]
assert tracked[1]["location"] == {"bundle": {"_0": "com.apple.accessibility.AXVisualSupportAgent"}}, tracked[1]
assert tracked[1]["menuItemLocations"] == [{"bundle": {"_0": "com.apple.accessibility.AXVisualSupportAgent"}}], tracked[1]
assert tracked[2] == {"bundle": {"_0": "org.mozilla.firefox"}}, tracked[2]
assert tracked[3]["isAllowed"] is False, tracked[3]
assert tracked[4] == {"bundle": {"_0": "com.example.KeepMe"}}, tracked[4]
assert tracked[5]["isAllowed"] is True and tracked[5]["extraField"] == "preserve-me", tracked[5]
PY
echo "PASS: hide writes all targets and preserves unrelated apps"

# 4. status --json parses cleanly and reports hidden.
STATUS_AFTER="$("${TARGET}" status --json --fixture-dir "${TMPDIR_FIXTURE}")"
/usr/bin/python3 - "${STATUS_AFTER}" <<'PY'
import json, sys
s = json.loads(sys.argv[1])
assert s["hidden"] is True, s
assert s["missingClients"] == [], s
assert s["axVisualCurrentHostVisible"] is False, s
assert s["axVisualAnyHostVisible"] is False, s
assert s["controlCenterAXVisualAllowed"] is False, s
assert s["hasBackup"] is True, s
PY
echo "PASS: status --json after hide"

# 5. Second hide is idempotent and preserves original backup.
HIDE_AX_FIXTURE_DIR="${TMPDIR_FIXTURE}" "${TARGET}" hide --bundle "com.example.Extra" >/dev/null
BACKUP_SHA_2="$(shasum -a 256 "${TMPDIR_FIXTURE}/backup.json" | awk '{print $1}')"
test "${BACKUP_SHA_1}" = "${BACKUP_SHA_2}"
/usr/bin/python3 - "${TMPDIR_FIXTURE}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "rb") as f:
    tracked = plistlib.loads(plistlib.load(f)["trackedApplications"])
assert len(tracked) == 6, tracked
PY
echo "PASS: repeated hide is idempotent and preserves backup"

# 6. restore puts back exact original values and removes backup.json.
"${TARGET}" restore --fixture-dir "${TMPDIR_FIXTURE}" >/dev/null
test ! -e "${TMPDIR_FIXTURE}/backup.json"
/usr/bin/python3 - "${TMPDIR_FIXTURE}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
with open(os.path.join(base, "com.apple.universalaccess.plist"), "rb") as f:
    ua = plistlib.load(f)
assert ua["APIUsageLiveActivityHiddenClients"] == ["com.preexisting.Tool"], ua
assert ua["unrelatedUAKey"] is True, ua

with open(os.path.join(base, "axvisual-currenthost.plist"), "rb") as f:
    cur = plistlib.load(f)
assert cur["NSStatusItem VisibleCC Item-0"] is True, cur
assert cur["keepCurrent"] == 1, cur

with open(os.path.join(base, "axvisual-anyhost.plist"), "rb") as f:
    anyh = plistlib.load(f)
assert "NSStatusItem VisibleCC Item-0" not in anyh, anyh
assert anyh["keepAny"] == 2, anyh

with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "rb") as f:
    cc = plistlib.load(f)
assert cc["unrelatedCCKey"] == "stay-intact", cc
tracked = plistlib.loads(cc["trackedApplications"])
assert len(tracked) == 4, tracked
assert tracked[0] == {"bundle": {"_0": "org.mozilla.firefox"}}, tracked[0]
assert tracked[2] == {"bundle": {"_0": "com.example.KeepMe"}}, tracked[2]
assert tracked[3]["extraField"] == "preserve-me" and tracked[3]["isAllowed"] is True, tracked[3]
PY
echo "PASS: restore puts back all original values"

# 7. Malformed trackedApplications exits non-zero and leaves all files untouched.
BAD_DIR="${TMPDIR_FIXTURE}/bad"
mkdir -p "${BAD_DIR}"
/usr/bin/python3 - "${BAD_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({"DisplayInUseState": plistlib.dumps({"clients": [{"client": {"identityKey": "bundle:com.bad.Test"}}]}, fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
# Odd-length array is malformed.
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([{"bundle": {"_0": "only.one"}}], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
PY
BAD_CC_BEFORE="$(shasum -a 256 "${BAD_DIR}/group.com.apple.controlcenter.plist" | awk '{print $1}')"
BAD_UA_BEFORE="$(shasum -a 256 "${BAD_DIR}/com.apple.universalaccess.plist" | awk '{print $1}')"
if "${TARGET}" hide --fixture-dir "${BAD_DIR}" >/dev/null 2>&1; then
    echo "FAIL: expected non-zero exit for malformed trackedApplications" >&2
    exit 1
fi
test ! -e "${BAD_DIR}/backup.json"
test "${BAD_CC_BEFORE}" = "$(shasum -a 256 "${BAD_DIR}/group.com.apple.controlcenter.plist" | awk '{print $1}')"
test "${BAD_UA_BEFORE}" = "$(shasum -a 256 "${BAD_DIR}/com.apple.universalaccess.plist" | awk '{print $1}')"
echo "PASS: malformed trackedApplications exits non-zero and leaves files untouched"

echo "ALL TESTS PASSED"
