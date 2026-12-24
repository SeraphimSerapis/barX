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

# 8. --help lists the grant subcommand.
HELP_OUT="$("${TARGET}" --help)"
printf '%s\n' "${HELP_OUT}" | grep -qE '^\s*grant\s+'
echo "PASS: --help lists grant"

# 9. grant in fixture mode exits 0 without opening UI.
GRANT_OUT="$("${TARGET}" grant --fixture-dir "${TMPDIR_FIXTURE}")"
printf '%s\n' "${GRANT_OUT}" | grep -q "Fixture mode"
echo "PASS: grant --fixture-dir exits 0 without UI"

# 10. Unreadable Control Center plist during hide --dry-run reports detected clients + hint and exits non-zero.
UNREAD_DIR="${TMPDIR_FIXTURE}/unreadable"
mkdir -p "${UNREAD_DIR}"
/usr/bin/python3 - "${UNREAD_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({"DisplayInUseState": plistlib.dumps({"clients": [{"client": {"identityKey": "bundle:com.example.BlockedApp"}}]}, fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
PY
UNREAD_UA_BEFORE="$(shasum -a 256 "${UNREAD_DIR}/com.apple.universalaccess.plist" | awk '{print $1}')"
chmod 000 "${UNREAD_DIR}/group.com.apple.controlcenter.plist"
set +e
UNREAD_STDOUT="$("${TARGET}" hide --dry-run --fixture-dir "${UNREAD_DIR}" 2>"${UNREAD_DIR}/stderr.txt")"
UNREAD_RC=$?
set -e
UNREAD_STDERR="$(cat "${UNREAD_DIR}/stderr.txt")"
chmod 600 "${UNREAD_DIR}/group.com.apple.controlcenter.plist"
if [[ "${UNREAD_RC}" -eq 0 ]]; then
    echo "FAIL: expected non-zero exit for unreadable Control Center plist" >&2
    exit 1
fi
printf '%s\n' "${UNREAD_STDOUT}" | grep -q "com.example.BlockedApp"
printf '%s\n' "${UNREAD_STDOUT}" | grep -q "blocked by macOS privacy"
printf '%s\n' "${UNREAD_STDERR}" | grep -q "hide-ax-indicator.sh grant"
test ! -e "${UNREAD_DIR}/backup.json"
test "${UNREAD_UA_BEFORE}" = "$(shasum -a 256 "${UNREAD_DIR}/com.apple.universalaccess.plist" | awk '{print $1}')"
echo "PASS: unreadable Control Center plist dry-run reports clients and grant hint"

# 11. macOS 27 defaults delete missing-key phrasing is treated as already absent, not a permission error.
/usr/bin/python3 - "${TARGET}" <<'PY'
import re, subprocess, sys
src = open(sys.argv[1], "r", encoding="utf-8").read()
m = re.search(r"<<'PY'\n(.*)\nPY\s*$", src, re.S)
assert m, "Could not locate embedded Python source"
ns = {"__name__": "hide_ax_test_mod"}
exec(compile(m.group(1), sys.argv[1], "exec"), ns)

missing_samples = [
    b"Error: Could not find key 'APIUsageLiveActivityHiddenClients' in domain 'com.apple.universalaccess'.\nDefaults have not been changed.\n",
    b"Error: Domain 'com.apple.accessibility.AXVisualSupportAgent' not found.\n",
    b"The domain/default pair of (com.example, foo) does not exist\n",
    b"Cannot find key foo\n",
    b"No such key foo\n",
    b"Key doesn't exist\n",
]
for raw in missing_samples:
    fake = subprocess.CompletedProcess(["defaults"], 1, b"", raw)
    assert ns["is_defaults_not_found"](fake) is True, raw

assert ns["is_defaults_permission_error"]("Permission denied") is True
assert ns["is_defaults_permission_error"]("Could not write domain com.apple.universalaccess") is True
assert ns["is_defaults_permission_error"]("Error: Could not find key 'foo' in domain 'bar'.") is False
PY
echo "PASS: macOS 27 defaults missing-key and permission error detection"

# 12. usage[].source entries are extracted while usage[].target and *allApps are ignored.
USAGE_DIR="${TMPDIR_FIXTURE}/usage"
mkdir -p "${USAGE_DIR}"
/usr/bin/python3 - "${USAGE_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
display_state = {
    "version": 1,
    "clients": [
        {"client": {"identityKey": "bundle:com.example.ClientApp"}},
        {"client": {"identityKey": "*allApps"}},
    ],
    "usage": [
        {
            "source": {"identityKey": "bundle:com.example.SourceOnly"},
            "target": {"identityKey": "bundle:com.apple.TargetIgnored"},
        },
        {
            "source": {"identityKey": "bundle:com.example.ClientApp"},
            "target": {"identityKey": "*allApps"},
        },
        {
            "source": {"identityKey": "*allApps"},
            "target": {"identityKey": "bundle:com.apple.OtherTarget"},
        },
    ],
}
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({"DisplayInUseState": plistlib.dumps(display_state, fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
PY
USAGE_STATUS="$("${TARGET}" status --json --fixture-dir "${USAGE_DIR}")"
/usr/bin/python3 - "${USAGE_STATUS}" <<'PY'
import json, sys
s = json.loads(sys.argv[1])
assert s["detectedClients"] == ["com.example.ClientApp", "com.example.SourceOnly"], s
PY
"${TARGET}" hide --fixture-dir "${USAGE_DIR}" >/dev/null
/usr/bin/python3 - "${USAGE_DIR}" <<'PY'
import os, plistlib, sys
with open(os.path.join(sys.argv[1], "com.apple.universalaccess.plist"), "rb") as f:
    ua = plistlib.load(f)
assert ua["APIUsageLiveActivityHiddenClients"] == ["com.example.ClientApp", "com.example.SourceOnly"], ua
PY
echo "PASS: usage[].source extracted while targets and *allApps ignored"

# 13. Malformed/empty JSON backup is rejected without touching preferences.
BADBAK_DIR="${TMPDIR_FIXTURE}/badbak"
mkdir -p "${BADBAK_DIR}"
printf '{}\n' > "${BADBAK_DIR}/backup.json"
/usr/bin/python3 - "${BADBAK_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({"APIUsageLiveActivityHiddenClients": ["com.keep.Me"]}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({"NSStatusItem VisibleCC Item-0": True}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
PY
BADBAK_UA_BEFORE="$(shasum -a 256 "${BADBAK_DIR}/com.apple.universalaccess.plist" | awk '{print $1}')"
if "${TARGET}" restore --fixture-dir "${BADBAK_DIR}" >/dev/null 2>&1; then
    echo "FAIL: expected non-zero exit for empty {} backup" >&2
    exit 1
fi
test -e "${BADBAK_DIR}/backup.json"
test "${BADBAK_UA_BEFORE}" = "$(shasum -a 256 "${BADBAK_DIR}/com.apple.universalaccess.plist" | awk '{print $1}')"
echo "PASS: malformed {} backup rejected without mutating preferences"

# 14. External client added after hide survives restore.
EXT_DIR="${TMPDIR_FIXTURE}/ext"
mkdir -p "${EXT_DIR}"
/usr/bin/python3 - "${EXT_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
state = {"version": 1, "clients": [{"client": {"identityKey": "bundle:com.script.Added"}}]}
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({"DisplayInUseState": plistlib.dumps(state, fmt=plistlib.FMT_BINARY), "APIUsageLiveActivityHiddenClients": ["com.pre.Existing"]}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
PY
"${TARGET}" hide --fixture-dir "${EXT_DIR}" >/dev/null
/usr/bin/python3 - "${EXT_DIR}" <<'PY'
import os, plistlib, sys
path = os.path.join(sys.argv[1], "com.apple.universalaccess.plist")
with open(path, "rb") as f:
    ua = plistlib.load(f)
ua["APIUsageLiveActivityHiddenClients"].append("com.external.AddedLater")
with open(path, "wb") as f:
    plistlib.dump(ua, f, fmt=plistlib.FMT_BINARY)
PY
"${TARGET}" restore --fixture-dir "${EXT_DIR}" >/dev/null
/usr/bin/python3 - "${EXT_DIR}" <<'PY'
import os, plistlib, sys
with open(os.path.join(sys.argv[1], "com.apple.universalaccess.plist"), "rb") as f:
    ua = plistlib.load(f)
assert ua["APIUsageLiveActivityHiddenClients"] == ["com.pre.Existing", "com.external.AddedLater"], ua
PY
echo "PASS: external client added after hide survives restore"

# 15. macOS 27.4+ fallback-locked mode skips VisibleCC and Control Center writes even when CC plist is unreadable.
LOCKED_DIR="${TMPDIR_FIXTURE}/locked"
mkdir -p "${LOCKED_DIR}"
/usr/bin/python3 - "${LOCKED_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
state = {"version": 1, "clients": [{"client": {"identityKey": "bundle:com.locked.Source"}}]}
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({"DisplayInUseState": plistlib.dumps(state, fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({"NSStatusItem VisibleCC Item-0": True}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({"NSStatusItem VisibleCC Item-0": True}, f, fmt=plistlib.FMT_BINARY)
PY
LOCKED_CUR_BEFORE="$(shasum -a 256 "${LOCKED_DIR}/axvisual-currenthost.plist" | awk '{print $1}')"
LOCKED_ANY_BEFORE="$(shasum -a 256 "${LOCKED_DIR}/axvisual-anyhost.plist" | awk '{print $1}')"
chmod 000 "${LOCKED_DIR}/group.com.apple.controlcenter.plist"

LOCKED_DRY="$(HIDE_AX_TEST_FALLBACK_LOCKED=1 "${TARGET}" hide --dry-run --fixture-dir "${LOCKED_DIR}")"
printf '%s\n' "${LOCKED_DRY}" | grep -q "skipping VisibleCC and Control Center writes"
test ! -e "${LOCKED_DIR}/backup.json"

LOCKED_HIDE="$(HIDE_AX_TEST_FALLBACK_LOCKED=1 "${TARGET}" hide --fixture-dir "${LOCKED_DIR}")"
printf '%s\n' "${LOCKED_HIDE}" | grep -q "macOS 27.4+"
if printf '%s\n' "${LOCKED_HIDE}" | grep -q "AXVisualSupportAgent icon removed"; then
    echo "FAIL: locked mode must not claim AXVisualSupportAgent icon was removed" >&2
    chmod 600 "${LOCKED_DIR}/group.com.apple.controlcenter.plist"
    exit 1
fi
test "${LOCKED_CUR_BEFORE}" = "$(shasum -a 256 "${LOCKED_DIR}/axvisual-currenthost.plist" | awk '{print $1}')"
test "${LOCKED_ANY_BEFORE}" = "$(shasum -a 256 "${LOCKED_DIR}/axvisual-anyhost.plist" | awk '{print $1}')"

LOCKED_STATUS="$(HIDE_AX_TEST_FALLBACK_LOCKED=1 "${TARGET}" status --json --fixture-dir "${LOCKED_DIR}")"
/usr/bin/python3 - "${LOCKED_STATUS}" <<'PY'
import json, sys
s = json.loads(sys.argv[1])
assert s["fallbackIconLockedByOS"] is True, s
assert s["liveActivityHidden"] is True, s
assert s["hidden"] is False, s
PY
echo "PASS: fallback-locked hide updates only Universal Access and reports honest status"

# 16. macOS 27.4+ fallback-locked restore succeeds without Control Center access and leaves VisibleCC untouched.
HIDE_AX_TEST_FALLBACK_LOCKED=1 "${TARGET}" restore --fixture-dir "${LOCKED_DIR}" >/dev/null
chmod 600 "${LOCKED_DIR}/group.com.apple.controlcenter.plist"
test ! -e "${LOCKED_DIR}/backup.json"
test "${LOCKED_CUR_BEFORE}" = "$(shasum -a 256 "${LOCKED_DIR}/axvisual-currenthost.plist" | awk '{print $1}')"
test "${LOCKED_ANY_BEFORE}" = "$(shasum -a 256 "${LOCKED_DIR}/axvisual-anyhost.plist" | awk '{print $1}')"
/usr/bin/python3 - "${LOCKED_DIR}" <<'PY'
import os, plistlib, sys
with open(os.path.join(sys.argv[1], "com.apple.universalaccess.plist"), "rb") as f:
    ua = plistlib.load(f)
assert "APIUsageLiveActivityHiddenClients" not in ua, ua
PY
echo "PASS: fallback-locked restore restores Universal Access without touching Control Center or VisibleCC"

# 17. Malformed fixture plists (corrupt binary, non-dict root, int isAllowed, truthy non-string identityKey) are handled cleanly.
FUZZ_PLIST_DIR="${TMPDIR_FIXTURE}/fuzz-plists"
mkdir -p "${FUZZ_PLIST_DIR}"

# 17a. Corrupt UA plist exits non-zero without Python traceback.
printf 'not-a-valid-plist' > "${FUZZ_PLIST_DIR}/com.apple.universalaccess.plist"
set +e
ERR_OUT="$("${TARGET}" status --fixture-dir "${FUZZ_PLIST_DIR}" 2>&1 >/dev/null)"
ERR_RC=$?
set -e
test "${ERR_RC}" -ne 0
if printf '%s\n' "${ERR_OUT}" | grep -q "Traceback"; then
    echo "FAIL: unexpected Python traceback on corrupt UA plist: ${ERR_OUT}" >&2
    exit 1
fi

# 17b. Non-dict root UA plist exits non-zero cleanly.
/usr/bin/python3 - "${FUZZ_PLIST_DIR}" <<'PY'
import os, plistlib, sys
with open(os.path.join(sys.argv[1], "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump(["not", "a", "dict"], f, fmt=plistlib.FMT_BINARY)
PY
set +e
ERR_OUT="$("${TARGET}" status --fixture-dir "${FUZZ_PLIST_DIR}" 2>&1 >/dev/null)"
ERR_RC=$?
set -e
test "${ERR_RC}" -ne 0
if printf '%s\n' "${ERR_OUT}" | grep -q "Traceback"; then
    echo "FAIL: unexpected Python traceback on array-root UA plist" >&2
    exit 1
fi

# 17c. Wrong-type isAllowed (int 1 instead of bool) in trackedApplications is rejected without mutating files.
/usr/bin/python3 - "${FUZZ_PLIST_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
display_state = {
    "clients": [
        {"client": {"identityKey": 123, "clientID": "  bundle:com.fallback.Client  "}},
        {"client": {"identityKey": "bundle:   "}},
    ]
}
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({
        "DisplayInUseState": plistlib.dumps(display_state, fmt=plistlib.FMT_BINARY),
        "APIUsageLiveActivityHiddenClients": [123, {"bad": True}, "com.valid.Existing"],
    }, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({
        "trackedApplications": plistlib.dumps([{"bundle": {"_0": "com.a"}}, {"isAllowed": 1}], fmt=plistlib.FMT_BINARY)
    }, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
PY
STATUS_FALLBACK="$("${TARGET}" status --json --fixture-dir "${FUZZ_PLIST_DIR}")"
/usr/bin/python3 - "${STATUS_FALLBACK}" <<'PY'
import json, sys
s = json.loads(sys.argv[1])
assert s["detectedClients"] == ["com.fallback.Client"], s
assert s["hiddenClients"] == ["com.valid.Existing"], s
assert s["controlCenterValid"] is False, s
PY
set +e
ERR_OUT="$("${TARGET}" hide --fixture-dir "${FUZZ_PLIST_DIR}" 2>&1 >/dev/null)"
ERR_RC=$?
set -e
test "${ERR_RC}" -ne 0
test ! -e "${FUZZ_PLIST_DIR}/backup.json"
if printf '%s\n' "${ERR_OUT}" | grep -q "Traceback"; then
    echo "FAIL: unexpected Python traceback on int isAllowed" >&2
    exit 1
fi
echo "PASS: malformed fixture plists handled cleanly without tracebacks"

# 18. Malformed backup.json variants are rejected cleanly without traceback or mutating preferences.
BAD_BACKUP_DIR="${TMPDIR_FIXTURE}/fuzz-backup"
mkdir -p "${BAD_BACKUP_DIR}"
/usr/bin/python3 - "${BAD_BACKUP_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({"APIUsageLiveActivityHiddenClients": ["com.keep.Intact"]}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({"NSStatusItem VisibleCC Item-0": False}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({"NSStatusItem VisibleCC Item-0": False}, f, fmt=plistlib.FMT_BINARY)
PY
BAD_BAK_UA_HASH="$(shasum -a 256 "${BAD_BACKUP_DIR}/com.apple.universalaccess.plist" | awk '{print $1}')"
BAD_BAK_CUR_HASH="$(shasum -a 256 "${BAD_BACKUP_DIR}/axvisual-currenthost.plist" | awk '{print $1}')"
BAD_BAK_CC_HASH="$(shasum -a 256 "${BAD_BACKUP_DIR}/group.com.apple.controlcenter.plist" | awk '{print $1}')"

/usr/bin/python3 - "${TARGET}" "${BAD_BACKUP_DIR}" "${BAD_BAK_UA_HASH}" "${BAD_BAK_CUR_HASH}" "${BAD_BAK_CC_HASH}" <<'PY'
import base64, hashlib, json, os, plistlib, subprocess, sys

target, base_dir, ua_hash, cur_hash, cc_hash = sys.argv[1:6]
valid_bool = {"type": "bplist_b64", "data": base64.b64encode(plistlib.dumps(True, fmt=plistlib.FMT_BINARY)).decode("ascii")}
int_bplist = {"type": "bplist_b64", "data": base64.b64encode(plistlib.dumps(123, fmt=plistlib.FMT_BINARY)).decode("ascii")}
not_plist_b64 = {"type": "bplist_b64", "data": base64.b64encode(b"not a plist").decode("ascii")}

def base_backup():
    return {
        "version": 1,
        "mode": "fixture",
        "universalaccess": {"had_hidden_clients": True, "hidden_clients": ["com.a"], "added_clients": []},
        "axvisual_currenthost": {"managed": True, "had_visible_cc": True, "visible_cc": valid_bool},
        "axvisual_anyhost": {"managed": True, "had_visible_cc": False, "visible_cc": None},
        "controlcenter": {"managed": True, "had_tracked_applications": True, "had_entry": False},
    }

malformed_payloads = [
    "{truncated",
    "",
    "[]",
    json.dumps({**base_backup(), "axvisual_currenthost": {"managed": True, "had_visible_cc": True, "visible_cc": None}}),
    json.dumps({**base_backup(), "axvisual_currenthost": {"managed": True, "had_visible_cc": True, "visible_cc": {"type": "none", "data": None}}}),
    json.dumps({**base_backup(), "axvisual_currenthost": {"managed": True, "had_visible_cc": True, "visible_cc": {"type": "bplist_b64", "data": "!!!bad-b64!!!"}}}),
    json.dumps({**base_backup(), "axvisual_currenthost": {"managed": True, "had_visible_cc": True, "visible_cc": not_plist_b64}}),
    json.dumps({**base_backup(), "controlcenter": {"managed": True, "had_entry": True, "entry_key": int_bplist}}),
    json.dumps({**base_backup(), "controlcenter": {"managed": True, "had_entry": True, "entry_index": True}}),
    json.dumps({**base_backup(), "universalaccess": {"had_hidden_clients": True, "hidden_clients": "not-a-list"}}),
    json.dumps({**base_backup(), "axvisual_anyhost": {"managed": "false", "had_visible_cc": False, "visible_cc": None}}),
]

def sha256(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()

bak_path = os.path.join(base_dir, "backup.json")
for idx, raw in enumerate(malformed_payloads):
    with open(bak_path, "w", encoding="utf-8") as fh:
        fh.write(raw)
    proc = subprocess.run([target, "restore", "--fixture-dir", base_dir], capture_output=True, text=True)
    assert proc.returncode != 0, f"case {idx} unexpectedly succeeded"
    assert "Traceback" not in proc.stderr, f"case {idx} leaked traceback: {proc.stderr}"
    assert os.path.exists(bak_path), f"case {idx} removed corrupt backup"
    assert sha256(os.path.join(base_dir, "com.apple.universalaccess.plist")) == ua_hash, f"case {idx} mutated UA"
    assert sha256(os.path.join(base_dir, "axvisual-currenthost.plist")) == cur_hash, f"case {idx} mutated AX cur"
    assert sha256(os.path.join(base_dir, "group.com.apple.controlcenter.plist")) == cc_hash, f"case {idx} mutated CC"
PY
echo "PASS: malformed backup.json variants rejected cleanly without mutating preferences"

# 19. Unusual --bundle values and non-directory --fixture-dir are rejected cleanly; Unicode paths round-trip.
BUNDLE_DIR="${TMPDIR_FIXTURE}/bundles"
mkdir -p "${BUNDLE_DIR}"
/usr/bin/python3 - "${BUNDLE_DIR}" <<'PY'
import os, plistlib, sys
base = sys.argv[1]
with open(os.path.join(base, "com.apple.universalaccess.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "group.com.apple.controlcenter.plist"), "wb") as f:
    plistlib.dump({"trackedApplications": plistlib.dumps([], fmt=plistlib.FMT_BINARY)}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-currenthost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
with open(os.path.join(base, "axvisual-anyhost.plist"), "wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_BINARY)
PY
for bad_bundle in "" "   " "bundle:" "path:" "bundle:   " "*allApps" "bundle:*allApps" "--dry-run" "-bool"; do
    set +e
    ERR_OUT="$("${TARGET}" hide --fixture-dir "${BUNDLE_DIR}" --bundle "${bad_bundle}" 2>&1 >/dev/null)"
    ERR_RC=$?
    set -e
    test "${ERR_RC}" -ne 0
    if printf '%s\n' "${ERR_OUT}" | grep -q "Traceback"; then
        echo "FAIL: traceback on bad --bundle '${bad_bundle}'" >&2
        exit 1
    fi
done
test ! -e "${BUNDLE_DIR}/backup.json"

# Regular file passed to --fixture-dir exits cleanly without traceback.
NOT_A_DIR="${TMPDIR_FIXTURE}/not-a-dir.txt"
printf 'x' > "${NOT_A_DIR}"
set +e
ERR_OUT="$("${TARGET}" hide --fixture-dir "${NOT_A_DIR}" 2>&1 >/dev/null)"
ERR_RC=$?
set -e
test "${ERR_RC}" -ne 0
if printf '%s\n' "${ERR_OUT}" | grep -q "Traceback"; then
    echo "FAIL: traceback on regular file --fixture-dir" >&2
    exit 1
fi

# Valid Unicode + spaces path --bundle works through hide and restore.
"${TARGET}" hide --fixture-dir "${BUNDLE_DIR}" --bundle "path:/Applications/My App (2026) 🚀.app" >/dev/null
/usr/bin/python3 - "${BUNDLE_DIR}" <<'PY'
import os, plistlib, sys
with open(os.path.join(sys.argv[1], "com.apple.universalaccess.plist"), "rb") as f:
    ua = plistlib.load(f)
assert ua["APIUsageLiveActivityHiddenClients"] == ["/Applications/My App (2026) 🚀.app"], ua
PY
"${TARGET}" restore --fixture-dir "${BUNDLE_DIR}" >/dev/null
test ! -e "${BUNDLE_DIR}/backup.json"
echo "PASS: unusual --bundle values and non-directory --fixture-dir handled cleanly"

echo "ALL TESTS PASSED"
