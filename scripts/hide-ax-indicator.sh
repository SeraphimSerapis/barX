#!/usr/bin/env bash
set -euo pipefail

# Hide or restore the macOS 27.3/27.4 "System & App Protection Override"
# menu bar Live Activity pill and fallback AXVisualSupportAgent icon.
# Rootless: no sudo, no SIP changes (macOS 27.4+ cfprefsd may require Full Disk Access for Universal Access writes).

PYTHON_BIN=""
if [[ -x /usr/bin/python3 ]] && /usr/bin/xcode-select -p >/dev/null 2>&1; then
    PYTHON_BIN="/usr/bin/python3"
elif candidate="$(command -v python3 2>/dev/null)" && [[ "${candidate}" != "/usr/bin/python3" ]]; then
    PYTHON_BIN="${candidate}"
else
    echo "error: python3 is not installed. Install Xcode Command Line Tools (xcode-select --install) or Homebrew python3." >&2
    exit 1
fi

exec "${PYTHON_BIN}" - "$@" <<'PY'
import base64
import ctypes
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import time
from typing import Any, Dict, List, Optional, Tuple

UA_DOMAIN = "com.apple.universalaccess"
UA_DISPLAY_KEY = "DisplayInUseState"
UA_HIDDEN_KEY = "APIUsageLiveActivityHiddenClients"

AX_VISUAL_BUNDLE = "com.apple.accessibility.AXVisualSupportAgent"
AX_VISUAL_APP_PATH = (
    "/System/Library/PrivateFrameworks/UniversalAccess.framework/"
    "Versions/A/Resources/AXVisualSupportAgent.app"
)
AX_VISIBLE_KEY = "NSStatusItem VisibleCC Item-0"

CC_TRACKED_KEY = "trackedApplications"
CC_PREFS_DIR_LIVE = os.path.expanduser(
    "~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences"
)
CC_PLIST_LIVE = os.path.join(CC_PREFS_DIR_LIVE, "group.com.apple.controlcenter.plist")
CC_DOMAIN_LIVE = os.path.join(CC_PREFS_DIR_LIVE, "group.com.apple.controlcenter")
UA_PLIST_LIVE = os.path.expanduser("~/Library/Preferences/com.apple.universalaccess.plist")
DEFAULT_BACKUP_PATH = os.path.expanduser("~/.config/hide-ax-indicator/backup.json")

LIVE_ACTIVITY_NOTIFY = b"com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

K_CF_STRING_ENCODING_UTF8 = 0x08000100

HINT_CC = (
    "Hint: macOS blocked access to Control Center preferences. "
    "Run './scripts/hide-ax-indicator.sh grant' for scoped access (no Full Disk Access), "
    "or grant your terminal app Full Disk Access in System Settings > Privacy & Security "
    "and restart the terminal."
)
HINT_UA = (
    "Hint: macOS blocked access to Universal Access preferences. "
    "Run './scripts/hide-ax-indicator.sh grant' for scoped access (no Full Disk Access), "
    "or grant your terminal app Full Disk Access in System Settings > Privacy & Security "
    "and restart the terminal."
)


class IndicatorError(RuntimeError):
    def __init__(self, message: str, hint: Optional[str] = None) -> None:
        super().__init__(message)
        self.hint = hint


def usage() -> str:
    return """Usage: hide-ax-indicator.sh [hide|restore|status|grant] [options]

Commands:
  hide                 Hide the Protection Override pill and fallback icon (default).
  restore              Restore the original values saved in backup.json.
  status               Show current indicator visibility state (read-only).
  grant                Request scoped macOS access to Control Center and Universal Access.

Options:
  --bundle <id>        Add a client bundle ID or path to hide (repeatable).
  --dry-run            Print planned changes without writing anything.
  --json               Output machine-readable JSON (for status).
  --fixture-dir <dir>  Operate on plist fixtures in <dir> (or HIDE_AX_FIXTURE_DIR).
  -h, --help           Show this help text.

Backup location:
  Live mode:    ~/.config/hide-ax-indicator/backup.json
  Fixture mode: <fixture-dir>/backup.json
"""


def normalize_identity_key(raw: str) -> str:
    value = raw.strip()
    if value.startswith("bundle:"):
        return value[len("bundle:") :].strip()
    if value.startswith("path:"):
        return value[len("path:") :].strip()
    return value


def validate_bundle_arg(raw: str) -> str:
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in raw):
        raise IndicatorError("Invalid --bundle value: control characters are not allowed.")
    trimmed = raw.strip()
    if not trimmed:
        raise IndicatorError("Missing value for --bundle.")
    if trimmed.startswith("-"):
        raise IndicatorError(f"Invalid --bundle value '{raw}': value must not start with '-'.")
    normalized = normalize_identity_key(trimmed)
    if not normalized:
        raise IndicatorError(f"Invalid --bundle value '{raw}': normalized client identifier is empty.")
    if normalized == "*allApps":
        raise IndicatorError("Invalid --bundle value: '*allApps' cannot be targeted.")
    if normalized.startswith("-"):
        raise IndicatorError(f"Invalid --bundle value '{raw}': normalized client identifier must not start with '-'.")
    return raw


def first_non_empty_str(mapping: Dict[str, Any], keys: Tuple[str, ...]) -> Optional[str]:
    for key in keys:
        val = mapping.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    return None


def dedupe_preserve_order(items: List[str]) -> List[str]:
    seen = set()
    out: List[str] = []
    for item in items:
        norm = normalize_identity_key(item)
        if not norm or norm in seen:
            continue
        seen.add(norm)
        out.append(norm)
    return out


def make_bundle_key_dict(bundle_id: str) -> Dict[str, Any]:
    return {"bundle": {"_0": bundle_id}}


def make_tracked_value_dict(bundle_id: str, is_allowed: bool) -> Dict[str, Any]:
    return {
        "isAllowed": bool(is_allowed),
        "location": make_bundle_key_dict(bundle_id),
        "menuItemLocations": [make_bundle_key_dict(bundle_id)],
    }


def extract_clients_from_display_state(raw_value: Any) -> List[str]:
    if raw_value is None:
        return []
    if not isinstance(raw_value, (bytes, bytearray)):
        return []
    try:
        state = plistlib.loads(bytes(raw_value))
    except Exception:
        return []
    if not isinstance(state, dict):
        return []
    found: List[str] = []
    clients = state.get("clients")
    if isinstance(clients, list):
        for entry in clients:
            if not isinstance(entry, dict):
                continue
            client = entry.get("client")
            if not isinstance(client, dict):
                continue
            identity_key = first_non_empty_str(client, ("identityKey", "clientID", "bundleIdentifier"))
            if identity_key is not None:
                normalized = normalize_identity_key(identity_key)
                if normalized and normalized != "*allApps":
                    found.append(normalized)
    usage = state.get("usage")
    if isinstance(usage, list):
        for entry in usage:
            if not isinstance(entry, dict):
                continue
            source = entry.get("source")
            if not isinstance(source, dict):
                continue
            identity_key = first_non_empty_str(source, ("identityKey", "clientID", "bundleIdentifier"))
            if identity_key is not None:
                normalized = normalize_identity_key(identity_key)
                if normalized and normalized != "*allApps":
                    found.append(normalized)
    return dedupe_preserve_order(found)


def validate_and_parse_tracked(raw_value: Any, allow_missing: bool) -> Tuple[Optional[List[Any]], bool]:
    """Validate trackedApplications flat alternating [key, value, ...] binary plist array.

    Returns (entries, had_key). Raises IndicatorError on malformed data.
    """
    if raw_value is None:
        if allow_missing:
            return [], False
        raise IndicatorError("Control Center trackedApplications is unavailable.", HINT_CC)
    if not isinstance(raw_value, (bytes, bytearray)):
        raise IndicatorError(
            f"Malformed trackedApplications: expected binary plist data, got {type(raw_value).__name__}.",
            HINT_CC,
        )
    try:
        parsed = plistlib.loads(bytes(raw_value))
    except Exception as exc:
        raise IndicatorError(f"Malformed trackedApplications binary plist: {exc}", HINT_CC)
    if not isinstance(parsed, list):
        raise IndicatorError(
            f"Malformed trackedApplications: expected array, got {type(parsed).__name__}.",
            HINT_CC,
        )
    if len(parsed) % 2 != 0:
        raise IndicatorError(
            f"Malformed trackedApplications: expected even-length alternating [key, value, ...] array, got {len(parsed)} items.",
            HINT_CC,
        )
    for idx in range(0, len(parsed), 2):
        key_obj = parsed[idx]
        val_obj = parsed[idx + 1]
        if not isinstance(key_obj, dict):
            raise IndicatorError(
                f"Malformed trackedApplications at index {idx}: key is not a dictionary.",
                HINT_CC,
            )
        if not isinstance(val_obj, dict):
            raise IndicatorError(
                f"Malformed trackedApplications at index {idx + 1}: value is not a dictionary.",
                HINT_CC,
            )
        bundle = key_obj.get("bundle")
        if bundle is not None:
            if not isinstance(bundle, dict) or not isinstance(bundle.get("_0"), str):
                raise IndicatorError(
                    f"Malformed trackedApplications at index {idx}: bundle._0 must be a string.",
                    HINT_CC,
                )
        if "isAllowed" in val_obj and not isinstance(val_obj["isAllowed"], bool):
            raise IndicatorError(
                f"Malformed trackedApplications at index {idx + 1}: isAllowed must be a boolean.",
                HINT_CC,
            )
    return parsed, True


def find_tracked_entry(entries: List[Any], bundle_id: str) -> Tuple[Optional[int], Optional[Dict[str, Any]], Optional[Dict[str, Any]]]:
    for idx in range(0, len(entries), 2):
        key_obj = entries[idx]
        val_obj = entries[idx + 1]
        bundle = key_obj.get("bundle")
        if isinstance(bundle, dict) and bundle.get("_0") == bundle_id:
            return idx, key_obj, val_obj
    return None, None, None


def clone_plist_value(value: Any) -> Any:
    return plistlib.loads(plistlib.dumps(value, fmt=plistlib.FMT_BINARY))


def encode_json_plist_value(value: Any) -> Dict[str, Any]:
    if value is None:
        return {"type": "none", "data": None}
    blob = plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
    return {"type": "bplist_b64", "data": base64.b64encode(blob).decode("ascii")}


def decode_json_plist_value(encoded: Any, *, field_name: str = "encoded value") -> Any:
    if encoded is None:
        return None
    if not isinstance(encoded, dict):
        raise IndicatorError(f"Malformed backup file ({field_name} must be an object).")
    enc_type = encoded.get("type")
    if enc_type == "none":
        return None
    if enc_type == "bplist_b64":
        raw_b64 = encoded.get("data")
        if not isinstance(raw_b64, str) or not raw_b64:
            raise IndicatorError(f"Malformed backup file ({field_name} missing base64 data).")
        try:
            raw_bytes = base64.b64decode(raw_b64.encode("ascii"), validate=True)
            return plistlib.loads(raw_bytes)
        except Exception as exc:
            raise IndicatorError(f"Malformed backup file (invalid {field_name} plist data): {exc}")
    raise IndicatorError(f"Malformed backup file (unsupported {field_name} encoding '{enc_type}').")


def read_plist_file(path: str, missing_ok: bool = True) -> Dict[str, Any]:
    if not os.path.exists(path):
        if missing_ok:
            return {}
        raise IndicatorError(f"File not found: {path}")
    try:
        with open(path, "rb") as fh:
            data = fh.read()
        if not data:
            return {}
        parsed = plistlib.loads(data)
    except Exception as exc:
        raise IndicatorError(f"Failed to read plist {path}: {exc}")
    if not isinstance(parsed, dict):
        raise IndicatorError(f"Plist root must be a dictionary: {path}")
    return parsed


def write_plist_file_atomic(path: str, payload: Dict[str, Any]) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    try:
        os.makedirs(parent, exist_ok=True)
        encoded = plistlib.dumps(payload, fmt=plistlib.FMT_BINARY)
        fd, tmp_path = tempfile.mkstemp(prefix=".hide-ax-", suffix=".plist", dir=parent)
    except Exception as exc:
        raise IndicatorError(f"Failed to prepare plist write for {path}: {exc}")
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(encoded)
        os.replace(tmp_path, path)
    except Exception as exc:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise IndicatorError(f"Failed to write plist {path}: {exc}")


def load_cf() -> Tuple[Any, Any, Any]:
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf.CFDataCreate.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long]
    cf.CFDataCreate.restype = ctypes.c_void_p
    cf.CFDataGetTypeID.argtypes = []
    cf.CFDataGetTypeID.restype = ctypes.c_ulong
    cf.CFDataGetLength.argtypes = [ctypes.c_void_p]
    cf.CFDataGetLength.restype = ctypes.c_long
    cf.CFDataGetBytePtr.argtypes = [ctypes.c_void_p]
    cf.CFDataGetBytePtr.restype = ctypes.c_void_p
    cf.CFGetTypeID.argtypes = [ctypes.c_void_p]
    cf.CFGetTypeID.restype = ctypes.c_ulong
    cf.CFPreferencesCopyValue.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    cf.CFPreferencesCopyValue.restype = ctypes.c_void_p
    cf.CFPreferencesSetValue.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    cf.CFPreferencesSetValue.restype = None
    cf.CFPreferencesSynchronize.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
    cf.CFPreferencesSynchronize.restype = ctypes.c_ubyte
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None
    k_current_user = ctypes.c_void_p.in_dll(cf, "kCFPreferencesCurrentUser")
    k_any_host = ctypes.c_void_p.in_dll(cf, "kCFPreferencesAnyHost")
    return cf, k_current_user, k_any_host


def probe_file_read_direct(path: str) -> Tuple[Optional[Dict[str, Any]], Optional[OSError]]:
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError as exc:
        return None, exc
    if not data:
        return {}, None
    try:
        parsed = plistlib.loads(data)
    except Exception:
        return None, None
    return (parsed if isinstance(parsed, dict) else None), None


def probe_file_writable(path: str) -> bool:
    try:
        fd = os.open(path, os.O_RDWR)
        os.close(fd)
        return True
    except OSError:
        return False


def cf_read_cc_tracked() -> bytes:
    # 1. Touch the plist directly first so macOS triggers the native
    # "Allow data from other apps" prompt for this terminal when needed.
    direct_plist, direct_err = probe_file_read_direct(CC_PLIST_LIVE)
    direct_bytes: Optional[bytes] = None
    if direct_plist is not None:
        raw_direct = direct_plist.get(CC_TRACKED_KEY)
        if isinstance(raw_direct, (bytes, bytearray)):
            direct_bytes = bytes(raw_direct)

    # 2. Synchronize and read through CFPreferences (coherency with cfprefsd).
    cf, k_current_user, k_any_host = load_cf()
    key_ref = cf.CFStringCreateWithCString(None, CC_TRACKED_KEY.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
    app_ref = cf.CFStringCreateWithCString(None, CC_DOMAIN_LIVE.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
    val_ref = None
    cf_non_data = False
    try:
        cf.CFPreferencesSynchronize(app_ref, k_current_user, k_any_host)
        val_ref = cf.CFPreferencesCopyValue(key_ref, app_ref, k_current_user, k_any_host)
        if val_ref:
            if cf.CFGetTypeID(val_ref) != cf.CFDataGetTypeID():
                cf_non_data = True
            else:
                length = cf.CFDataGetLength(val_ref)
                ptr = cf.CFDataGetBytePtr(val_ref)
                return ctypes.string_at(ptr, length)
    finally:
        if val_ref:
            cf.CFRelease(val_ref)
        if key_ref:
            cf.CFRelease(key_ref)
        if app_ref:
            cf.CFRelease(app_ref)

    if cf_non_data:
        raise IndicatorError(
            "Control Center trackedApplications is not CFData.",
            HINT_CC,
        )

    # 3. Fresh subprocess fallback in case cfprefsd cached a pre-prompt denial.
    proc = run_defaults(["export", CC_DOMAIN_LIVE, "-"])
    if proc.returncode == 0 and proc.stdout:
        try:
            exported = plistlib.loads(proc.stdout)
            if isinstance(exported, dict):
                raw_exp = exported.get(CC_TRACKED_KEY)
                if isinstance(raw_exp, (bytes, bytearray)):
                    return bytes(raw_exp)
        except Exception:
            pass

    if direct_bytes is not None:
        return direct_bytes

    detail = f" ({direct_err.strerror})" if direct_err and direct_err.strerror else ""
    raise IndicatorError(
        f"Could not read trackedApplications from group.com.apple.controlcenter{detail}.",
        HINT_CC,
    )


def cf_write_cc_tracked(raw_bytes: bytes) -> None:
    cf, k_current_user, k_any_host = load_cf()
    key_ref = cf.CFStringCreateWithCString(None, CC_TRACKED_KEY.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
    app_ref = cf.CFStringCreateWithCString(None, CC_DOMAIN_LIVE.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
    data_ref = cf.CFDataCreate(None, raw_bytes, len(raw_bytes))
    try:
        if not data_ref:
            raise IndicatorError("Failed to allocate CFData for trackedApplications.", HINT_CC)
        cf.CFPreferencesSetValue(key_ref, data_ref, app_ref, k_current_user, k_any_host)
        ok = cf.CFPreferencesSynchronize(app_ref, k_current_user, k_any_host)
        if not ok:
            raise IndicatorError(
                "CFPreferencesSynchronize failed for group.com.apple.controlcenter.",
                HINT_CC,
            )
    finally:
        if data_ref:
            cf.CFRelease(data_ref)
        if key_ref:
            cf.CFRelease(key_ref)
        if app_ref:
            cf.CFRelease(app_ref)


def detect_ax_visual_fallback_locked(mode: str) -> bool:
    if mode == "fixture":
        return os.environ.get("HIDE_AX_TEST_FALLBACK_LOCKED") == "1"
    if not os.path.exists(AX_VISUAL_APP_PATH):
        return False
    try:
        proc = subprocess.run(
            ["/usr/bin/codesign", "-d", "--entitlements", ":-", AX_VISUAL_APP_PATH],
            capture_output=True,
        )
        if proc.returncode != 0 or b"<?xml" not in proc.stdout:
            return False
        xml_start = proc.stdout.index(b"<?xml")
        ents = plistlib.loads(proc.stdout[xml_start:])
        if not isinstance(ents, dict):
            return False
        return bool(ents.get("com.apple.private.menubar.allow")) or bool(
            ents.get("com.apple.private.menubar.disable-user-hiding")
        )
    except Exception:
        return False


def has_live_activity_setter() -> bool:
    try:
        la = ctypes.CDLL("/usr/lib/libAccessibility.dylib")
        return getattr(la, "_AXAPIUsageSetLiveActivityHiddenForClient", None) is not None
    except OSError:
        return False


def call_live_activity_setter(client_id: str, hidden: bool) -> bool:
    try:
        cf, _, _ = load_cf()
        la = ctypes.CDLL("/usr/lib/libAccessibility.dylib")
        fn = getattr(la, "_AXAPIUsageSetLiveActivityHiddenForClient", None)
        if fn is None:
            return False
        fn.argtypes = [ctypes.c_void_p, ctypes.c_ubyte]
        fn.restype = None
        cf_str = cf.CFStringCreateWithCString(None, client_id.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
        if not cf_str:
            return False
        try:
            fn(cf_str, 1 if hidden else 0)
            return True
        finally:
            cf.CFRelease(cf_str)
    except Exception:
        return False


def post_darwin_notification(name: bytes) -> bool:
    try:
        libsystem = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        fn = getattr(libsystem, "notify_post", None)
        if fn is None:
            return False
        fn.argtypes = [ctypes.c_char_p]
        fn.restype = ctypes.c_uint32
        return fn(name) == 0
    except Exception:
        return False


def run_defaults(args: List[str]) -> subprocess.CompletedProcess:
    return subprocess.run(["/usr/bin/defaults"] + args, capture_output=True)


def is_defaults_not_found(proc: subprocess.CompletedProcess) -> bool:
    msg = (proc.stderr or b"").decode("utf-8", "replace").lower()
    markers = (
        "not found",
        "could not find",
        "cannot find",
        "does not exist",
        "no such key",
        "doesn't exist",
    )
    return any(marker in msg for marker in markers)


def is_defaults_permission_error(err: str) -> bool:
    msg = err.lower()
    markers = (
        "permission denied",
        "operation not permitted",
        "could not write",
        "unable to write",
        "not authorized",
        "access denied",
    )
    return any(marker in msg for marker in markers)


def export_domain_live(domain: str, current_host: bool = False) -> Tuple[Dict[str, Any], bool]:
    args = (["-currentHost"] if current_host else []) + ["export", domain, "-"]
    proc = run_defaults(args)
    if proc.returncode != 0:
        if is_defaults_not_found(proc):
            return {}, False
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        hint = HINT_UA if domain == UA_DOMAIN and is_defaults_permission_error(err) else None
        raise IndicatorError(f"defaults export failed for {domain}: {err}", hint)
    if not proc.stdout:
        return {}, False
    try:
        parsed = plistlib.loads(proc.stdout)
    except Exception as exc:
        hint = HINT_UA if domain == UA_DOMAIN else None
        raise IndicatorError(f"Could not parse defaults export for {domain}: {exc}", hint)
    if not isinstance(parsed, dict):
        return {}, False
    return parsed, True


def write_defaults_key_live(domain: str, key: str, value: Any, current_host: bool = False) -> None:
    prefix = ["-currentHost"] if current_host else []
    if isinstance(value, bool):
        args = prefix + ["write", domain, key, "-bool", "true" if value else "false"]
    elif isinstance(value, int):
        args = prefix + ["write", domain, key, "-int", str(value)]
    elif isinstance(value, float):
        args = prefix + ["write", domain, key, "-float", str(value)]
    elif isinstance(value, str):
        args = prefix + ["write", domain, key, "-string", value]
    elif isinstance(value, list) and all(isinstance(x, str) for x in value):
        args = prefix + ["write", domain, key, "-array"] + value
    else:
        raise IndicatorError(f"Unsupported value type for defaults write {domain} {key}: {type(value).__name__}")
    proc = run_defaults(args)
    if proc.returncode != 0:
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        hint = HINT_UA if domain == UA_DOMAIN and is_defaults_permission_error(err) else None
        raise IndicatorError(f"defaults write failed for {domain} {key}: {err}", hint)


def delete_defaults_key_live(domain: str, key: str, current_host: bool = False) -> None:
    prefix = ["-currentHost"] if current_host else []
    proc = run_defaults(prefix + ["delete", domain, key])
    if proc.returncode != 0 and not is_defaults_not_found(proc):
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        hint = HINT_UA if domain == UA_DOMAIN and is_defaults_permission_error(err) else None
        raise IndicatorError(f"defaults delete failed for {domain} {key}: {err}", hint)


def get_paths(fixture_dir: Optional[str]) -> Dict[str, Optional[str]]:
    if fixture_dir:
        if "\x00" in fixture_dir:
            raise IndicatorError("Invalid --fixture-dir: NUL bytes are not allowed.")
        base = os.path.abspath(fixture_dir)
        if os.path.exists(base) and not os.path.isdir(base):
            raise IndicatorError(f"Fixture path is not a directory: {base}")
        return {
            "mode": "fixture",
            "ua": os.path.join(base, "com.apple.universalaccess.plist"),
            "cc": os.path.join(base, "group.com.apple.controlcenter.plist"),
            "ax_current": os.path.join(base, "axvisual-currenthost.plist"),
            "ax_any": os.path.join(base, "axvisual-anyhost.plist"),
            "backup": os.path.join(base, "backup.json"),
        }
    return {
        "mode": "live",
        "ua": None,
        "cc": None,
        "ax_current": None,
        "ax_any": None,
        "backup": DEFAULT_BACKUP_PATH,
    }


def read_all_state(paths: Dict[str, Optional[str]]) -> Dict[str, Any]:
    if paths["mode"] == "fixture":
        ua = read_plist_file(paths["ua"])  # type: ignore[arg-type]
        ax_cur = read_plist_file(paths["ax_current"])  # type: ignore[arg-type]
        ax_any = read_plist_file(paths["ax_any"])  # type: ignore[arg-type]
        cc_error: Optional[IndicatorError] = None
        cc_dict: Dict[str, Any] = {}
        cc_raw: Any = None
        try:
            cc_dict = read_plist_file(paths["cc"])  # type: ignore[arg-type]
            cc_raw = cc_dict.get(CC_TRACKED_KEY)
        except IndicatorError as exc:
            if exc.hint is None:
                exc.hint = HINT_CC
            cc_error = exc
        return {
            "ua": ua,
            "ax_cur": ax_cur,
            "ax_any": ax_any,
            "cc_dict": cc_dict,
            "cc_raw": cc_raw,
            "cc_error": cc_error,
            "allow_missing_cc": True,
        }

    ua, _ = export_domain_live(UA_DOMAIN, current_host=False)
    ax_cur, _ = export_domain_live(AX_VISUAL_BUNDLE, current_host=True)
    ax_any, _ = export_domain_live(AX_VISUAL_BUNDLE, current_host=False)
    cc_raw = None
    cc_error = None
    try:
        cc_raw = cf_read_cc_tracked()
    except IndicatorError as exc:
        cc_error = exc
    return {
        "ua": ua,
        "ax_cur": ax_cur,
        "ax_any": ax_any,
        "cc_dict": {},
        "cc_raw": cc_raw,
        "cc_error": cc_error,
        "allow_missing_cc": False,
    }


def load_backup(path: str) -> Optional[Dict[str, Any]]:
    if not os.path.exists(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception as exc:
        raise IndicatorError(f"Failed to read backup file {path}: {exc}")
    if not isinstance(data, dict):
        raise IndicatorError(f"Invalid backup file format: {path}")
    if data.get("version") != 1 or data.get("mode") not in ("live", "fixture"):
        raise IndicatorError(f"Unsupported or incomplete backup file: {path}")
    required_sections = ("universalaccess", "axvisual_currenthost", "axvisual_anyhost", "controlcenter")
    for section in required_sections:
        if not isinstance(data.get(section), dict):
            raise IndicatorError(f"Malformed backup file (missing section '{section}'): {path}")

    ua_sec = data["universalaccess"]
    if not isinstance(ua_sec.get("had_hidden_clients"), bool):
        raise IndicatorError(f"Malformed backup file (missing universalaccess.had_hidden_clients): {path}")
    for list_field in ("hidden_clients", "added_clients"):
        val = ua_sec.get(list_field)
        if val is not None and (not isinstance(val, list) or not all(isinstance(item, str) for item in val)):
            raise IndicatorError(f"Malformed backup file (universalaccess.{list_field} must be a list of strings): {path}")

    for ax_name in ("axvisual_currenthost", "axvisual_anyhost"):
        ax_sec = data[ax_name]
        managed = ax_sec.get("managed")
        if managed is not None and not isinstance(managed, bool):
            raise IndicatorError(f"Malformed backup file ({ax_name}.managed must be a boolean): {path}")
        if not isinstance(ax_sec.get("had_visible_cc"), bool):
            raise IndicatorError(f"Malformed backup file (missing {ax_name}.had_visible_cc): {path}")
        if ax_sec.get("visible_cc") is not None:
            decoded_vis = decode_json_plist_value(ax_sec.get("visible_cc"), field_name=f"{ax_name}.visible_cc")
        else:
            decoded_vis = None
        if managed is not False and ax_sec["had_visible_cc"] and decoded_vis is None:
            raise IndicatorError(f"Malformed backup file ({ax_name}.visible_cc missing valid encoded value): {path}")

    cc_sec = data["controlcenter"]
    for bool_field in ("managed", "had_tracked_applications", "entry_is_allowed"):
        val = cc_sec.get(bool_field)
        if val is not None and not isinstance(val, bool):
            raise IndicatorError(f"Malformed backup file (controlcenter.{bool_field} must be a boolean): {path}")
    if not isinstance(cc_sec.get("had_entry"), bool):
        raise IndicatorError(f"Malformed backup file (missing controlcenter.had_entry): {path}")
    entry_index = cc_sec.get("entry_index")
    if entry_index is not None and (isinstance(entry_index, bool) or not isinstance(entry_index, int)):
        raise IndicatorError(f"Malformed backup file (controlcenter.entry_index must be an integer): {path}")
    for dict_field in ("entry_key", "entry_value"):
        if cc_sec.get(dict_field) is not None:
            decoded_obj = decode_json_plist_value(cc_sec.get(dict_field), field_name=f"controlcenter.{dict_field}")
            if decoded_obj is not None and not isinstance(decoded_obj, dict):
                raise IndicatorError(f"Malformed backup file (controlcenter.{dict_field} must decode to a dictionary): {path}")
    return data


def write_backup_atomic(path: str, snapshot: Dict[str, Any]) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    try:
        os.makedirs(parent, mode=0o700, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(prefix=".backup-", suffix=".json", dir=parent)
    except Exception as exc:
        raise IndicatorError(f"Failed to prepare backup write for {path}: {exc}")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(snapshot, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, path)
    except Exception as exc:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise IndicatorError(f"Failed to write backup {path}: {exc}")


def save_backup_if_absent(path: str, snapshot: Dict[str, Any]) -> bool:
    if os.path.exists(path):
        return False
    write_backup_atomic(path, snapshot)
    return True


def build_status(paths: Dict[str, Optional[str]], extra_bundles: List[str]) -> Dict[str, Any]:
    state = read_all_state(paths)
    ua = state["ua"]
    detected = dedupe_preserve_order(
        extract_clients_from_display_state(ua.get(UA_DISPLAY_KEY)) + extra_bundles
    )
    raw_hidden = ua.get(UA_HIDDEN_KEY)
    hidden_clients = dedupe_preserve_order([x for x in raw_hidden if isinstance(x, str)]) if isinstance(raw_hidden, list) else []
    hidden_set = set(hidden_clients)
    missing_clients = [cid for cid in detected if cid not in hidden_set]

    ax_cur_val = state["ax_cur"].get(AX_VISIBLE_KEY)
    ax_any_val = state["ax_any"].get(AX_VISIBLE_KEY)

    cc_readable = state["cc_error"] is None
    cc_valid = False
    cc_allowed: Optional[bool] = None
    cc_error_msg: Optional[str] = state["cc_error"].args[0] if state["cc_error"] else None
    if cc_readable:
        try:
            entries, _ = validate_and_parse_tracked(state["cc_raw"], allow_missing=state["allow_missing_cc"])
            cc_valid = True
            _, _, val_obj = find_tracked_entry(entries or [], AX_VISUAL_BUNDLE)
            if val_obj is not None and isinstance(val_obj.get("isAllowed"), bool):
                cc_allowed = val_obj["isAllowed"]
        except IndicatorError as exc:
            cc_error_msg = exc.args[0]

    clients_hidden = (len(missing_clients) == 0) if detected else True
    live_activity_hidden = (len(missing_clients) == 0) if detected else bool(hidden_clients)
    ax_cur_hidden = ax_cur_val is False
    ax_any_hidden = ax_any_val is False
    cc_hidden = cc_allowed is False
    fallback_locked = detect_ax_visual_fallback_locked(paths["mode"])  # type: ignore[arg-type]
    fully_hidden = (not fallback_locked) and clients_hidden and ax_cur_hidden and ax_any_hidden and cc_valid and cc_hidden

    return {
        "mode": paths["mode"],
        "hidden": fully_hidden,
        "liveActivityHidden": live_activity_hidden,
        "fallbackIconLockedByOS": fallback_locked,
        "detectedClients": detected,
        "hiddenClients": hidden_clients,
        "missingClients": missing_clients,
        "clientsHidden": clients_hidden,
        "axVisualCurrentHostVisible": ax_cur_val if isinstance(ax_cur_val, bool) else None,
        "axVisualAnyHostVisible": ax_any_val if isinstance(ax_any_val, bool) else None,
        "controlCenterReadable": cc_readable,
        "controlCenterValid": cc_valid,
        "controlCenterAXVisualAllowed": cc_allowed,
        "controlCenterError": cc_error_msg,
        "hasBackup": os.path.exists(paths["backup"]),  # type: ignore[arg-type]
        "apiSymbolAvailable": has_live_activity_setter() if paths["mode"] == "live" else False,
    }


def print_status_human(status: Dict[str, Any]) -> None:
    if status["fallbackIconLockedByOS"]:
        overall = (
            "blue pill hidden; white fallback icon enforced by macOS"
            if status["liveActivityHidden"]
            else "visible (macOS enforces white fallback icon)"
        )
    else:
        overall = "hidden" if status["hidden"] else "visible"
    print(f"Protection Override indicator: {overall} ({status['mode']} mode)")
    detected = status["detectedClients"]
    missing = status["missingClients"]
    if detected:
        print(f"  Live Activity clients detected: {len(detected)} ({', '.join(detected)})")
        if missing:
            print(f"  Clients not yet hidden: {', '.join(missing)}")
        else:
            print("  Live Activity pill: hidden for all detected clients")
    else:
        print("  Live Activity clients detected: none")
    if status["fallbackIconLockedByOS"]:
        print("  AXVisualSupportAgent fallback icon: enforced by macOS 27.4+ (com.apple.private.menubar.allow; cannot hide rootless)")
    print(f"  AXVisualSupportAgent VisibleCC (currentHost): {status['axVisualCurrentHostVisible']}")
    print(f"  AXVisualSupportAgent VisibleCC (anyHost):     {status['axVisualAnyHostVisible']}")
    if not status["controlCenterReadable"]:
        print(f"  Control Center trackedApplications: unreadable ({status['controlCenterError']})")
        if not status["fallbackIconLockedByOS"]:
            print(f"  {HINT_CC}")
    elif not status["controlCenterValid"]:
        print(f"  Control Center trackedApplications: malformed ({status['controlCenterError']})")
    else:
        print(f"  Control Center AXVisualSupportAgent isAllowed: {status['controlCenterAXVisualAllowed']}")
    print(f"  Backup present: {status['hasBackup']}")


def cmd_grant(paths: Dict[str, Optional[str]]) -> int:
    if paths["mode"] == "fixture":
        print("Fixture mode needs no macOS grant.")
        return 0

    def check_access() -> Tuple[bool, bool]:
        # Touch files first so macOS can show the native App Data prompt.
        cc_probe_path = CC_PLIST_LIVE if os.path.exists(CC_PLIST_LIVE) else CC_PREFS_DIR_LIVE
        cc_read_ok = False
        try:
            fd = os.open(cc_probe_path, os.O_RDONLY)
            os.close(fd)
            cc_read_ok = True
        except OSError:
            cc_read_ok = False
        cc_write_ok = probe_file_writable(CC_PLIST_LIVE) if os.path.exists(CC_PLIST_LIVE) else os.access(CC_PREFS_DIR_LIVE, os.W_OK)
        ua_ok = probe_file_writable(UA_PLIST_LIVE) if os.path.exists(UA_PLIST_LIVE) else os.access(os.path.dirname(UA_PLIST_LIVE), os.W_OK)
        return (cc_read_ok and cc_write_ok), ua_ok

    fallback_locked = detect_ax_visual_fallback_locked(paths["mode"])  # type: ignore[arg-type]
    backup_needs_cc = False
    backup_path = paths["backup"]
    if backup_path and os.path.exists(backup_path):
        try:
            existing_backup = load_backup(backup_path)
            if existing_backup is not None:
                backup_needs_cc = existing_backup["controlcenter"].get("managed", True) is not False
        except IndicatorError:
            backup_needs_cc = True
    require_cc = (not fallback_locked) or backup_needs_cc

    cc_ok, ua_ok = check_access()
    if (cc_ok or not require_cc) and ua_ok:
        if require_cc:
            print("Access already granted for Control Center and Universal Access preferences.")
        else:
            print("Access already granted for Universal Access preferences.")
            print("Note: macOS 27.4+ ignores Control Center for AXVisualSupportAgent; skipping Control Center access.")
        return 0

    def open_panel_with_swift(is_directory: bool, target_path: str, prompt_text: str) -> bool:
        swift_bin = "/usr/bin/swift"
        if not os.path.exists(swift_bin):
            return False
        script = r"""
import AppKit
import Foundation

let args = CommandLine.arguments
let isDir = args[1] == "dir"
let targetPath = args[2]
let promptText = args[3]
let targetURL = URL(fileURLWithPath: targetPath, isDirectory: isDir).standardizedFileURL

NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.activate(ignoringOtherApps: true)

let panel = NSOpenPanel()
panel.canChooseDirectories = isDir
panel.canChooseFiles = !isDir
panel.canCreateDirectories = false
panel.allowsMultipleSelection = false
panel.showsHiddenFiles = true
panel.message = promptText
panel.prompt = "Allow Access"
if isDir {
    panel.directoryURL = targetURL.deletingLastPathComponent()
} else {
    panel.directoryURL = targetURL.deletingLastPathComponent()
    panel.nameFieldStringValue = targetURL.lastPathComponent
}
let resp = panel.runModal()
guard resp == .OK, let selectedURL = panel.url else {
    exit(2)
}
let normalizedSelected = selectedURL.standardizedFileURL.resolvingSymlinksInPath()
let normalizedExpected = targetURL.resolvingSymlinksInPath()
exit(normalizedSelected == normalizedExpected ? 0 : 3)
"""
        proc = subprocess.run([swift_bin, "-e", script, "dir" if is_directory else "file", target_path, prompt_text])
        return proc.returncode == 0

    def open_panel_with_osascript(is_directory: bool, target_path: str, prompt_text: str) -> bool:
        osa_bin = "/usr/bin/osascript"
        if not os.path.exists(osa_bin):
            return False
        default_dir = os.path.dirname(target_path)
        escaped_prompt = prompt_text.replace("\\", "\\\\").replace('"', '\\"')
        escaped_dir = default_dir.replace("\\", "\\\\").replace('"', '\\"')
        verb = "choose folder" if is_directory else "choose file"
        extra = " invisibles true" if not is_directory else ""
        osa_script = f'{verb} with prompt "{escaped_prompt}" default location POSIX file "{escaped_dir}"{extra}'
        proc = subprocess.run([osa_bin, "-e", osa_script], capture_output=True)
        return proc.returncode == 0

    def request_target(is_directory: bool, target_path: str, prompt_text: str) -> bool:
        if os.path.exists("/usr/bin/swift"):
            return open_panel_with_swift(is_directory, target_path, prompt_text)
        return open_panel_with_osascript(is_directory, target_path, prompt_text)

    if require_cc and not cc_ok:
        print("Requesting scoped access to Control Center Preferences folder...")
        request_target(
            True,
            CC_PREFS_DIR_LIVE,
            "Select the 'Preferences' folder inside group.com.apple.controlcenter to allow hiding the AXVisualSupportAgent icon.",
        )

    if not ua_ok:
        print("Requesting scoped access to com.apple.universalaccess.plist...")
        request_target(
            False,
            UA_PLIST_LIVE,
            "Select com.apple.universalaccess.plist to allow hiding Protection Override Live Activities.",
        )

    cc_ok, ua_ok = check_access()
    if require_cc:
        print(f"Control Center filesystem access: {'granted' if cc_ok else 'denied'}")
    else:
        print("Control Center access: skipped (macOS 27.4+ enforces AXVisualSupportAgent fallback icon)")
    print(f"Universal Access filesystem access: {'granted' if ua_ok else 'denied'}")
    if (cc_ok or not require_cc) and ua_ok:
        print("Filesystem access is ready. Note: on macOS 27.4, cfprefsd may still require Full Disk Access for Universal Access writes.")
        return 0
    print(
        "Hint: If macOS still denies access, grant your terminal app Full Disk Access in "
        "System Settings > Privacy & Security, then restart the terminal.",
        file=sys.stderr,
    )
    return 1


def cmd_hide(paths: Dict[str, Optional[str]], extra_bundles: List[str], dry_run: bool) -> int:
    state = read_all_state(paths)
    ua = state["ua"]
    detected = dedupe_preserve_order(
        extract_clients_from_display_state(ua.get(UA_DISPLAY_KEY)) + extra_bundles
    )
    existing_raw = ua.get(UA_HIDDEN_KEY)
    existing_hidden = (
        dedupe_preserve_order([x for x in existing_raw if isinstance(x, str)]) if isinstance(existing_raw, list) else []
    )
    existing_norm_set = {normalize_identity_key(x) for x in existing_hidden}
    newly_added = [cid for cid in detected if cid not in existing_norm_set]
    merged_hidden = dedupe_preserve_order(existing_hidden + detected)

    fallback_locked = detect_ax_visual_fallback_locked(paths["mode"])  # type: ignore[arg-type]

    if fallback_locked:
        snapshot = {
            "version": 1,
            "mode": paths["mode"],
            "universalaccess": {
                "had_hidden_clients": UA_HIDDEN_KEY in ua,
                "hidden_clients": [x for x in existing_raw if isinstance(x, str)] if isinstance(existing_raw, list) else None,
                "added_clients": newly_added,
            },
            "axvisual_currenthost": {
                "managed": False,
                "had_visible_cc": False,
                "visible_cc": None,
            },
            "axvisual_anyhost": {
                "managed": False,
                "had_visible_cc": False,
                "visible_cc": None,
            },
            "controlcenter": {
                "managed": False,
                "had_tracked_applications": False,
                "had_entry": False,
                "entry_index": None,
                "entry_is_allowed": None,
                "entry_key": None,
                "entry_value": None,
            },
        }
        if dry_run:
            print(f"[dry-run] mode={paths['mode']}")
            print(f"[dry-run] detected clients ({len(detected)}): {', '.join(detected) if detected else 'none'}")
            print(f"[dry-run] would set {UA_HIDDEN_KEY} ({len(merged_hidden)}): {', '.join(merged_hidden) if merged_hidden else 'unchanged'}")
            print("[dry-run] AXVisualSupportAgent fallback icon: enforced by macOS 27.4+ (com.apple.private.menubar.allow); skipping VisibleCC and Control Center writes")
            backup_path = paths["backup"]
            assert backup_path is not None
            if os.path.exists(backup_path):
                print(f"[dry-run] would preserve existing backup at {backup_path}")
            else:
                print(f"[dry-run] would save backup to {backup_path}")
            return 0

        backup_path = paths["backup"]
        assert backup_path is not None
        backup_saved = save_backup_if_absent(backup_path, snapshot)
        if not backup_saved and newly_added:
            existing_backup = load_backup(backup_path)
            if existing_backup is not None:
                ua_section = existing_backup["universalaccess"]
                prev_added = ua_section.get("added_clients")
                merged_added = dedupe_preserve_order(
                    ([str(x) for x in prev_added] if isinstance(prev_added, list) else []) + newly_added
                )
                ua_section["added_clients"] = merged_added
                write_backup_atomic(backup_path, existing_backup)

        if paths["mode"] == "fixture":
            if merged_hidden:
                ua_new = dict(ua)
                ua_new[UA_HIDDEN_KEY] = merged_hidden
                write_plist_file_atomic(paths["ua"], ua_new)  # type: ignore[arg-type]
        else:
            if merged_hidden:
                if has_live_activity_setter():
                    for cid in merged_hidden:
                        if not call_live_activity_setter(cid, True):
                            break
                verify_ua, _ = export_domain_live(UA_DOMAIN, current_host=False)
                verify_raw = verify_ua.get(UA_HIDDEN_KEY)
                persisted = set(normalize_identity_key(str(x)) for x in verify_raw) if isinstance(verify_raw, list) else set()
                if not set(merged_hidden).issubset(persisted):
                    write_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, merged_hidden, current_host=False)
                    verify_ua, _ = export_domain_live(UA_DOMAIN, current_host=False)
                    verify_raw = verify_ua.get(UA_HIDDEN_KEY)
                    persisted = set(normalize_identity_key(str(x)) for x in verify_raw) if isinstance(verify_raw, list) else set()
                    if not set(merged_hidden).issubset(persisted):
                        raise IndicatorError(
                            "macOS did not persist APIUsageLiveActivityHiddenClients changes.",
                            HINT_UA,
                        )
                post_darwin_notification(LIVE_ACTIVITY_NOTIFY)

        print("Live Activity pill hidden (replaced by smaller monochrome AXVisualSupportAgent icon)" if merged_hidden else "No Live Activity clients detected")
        print("Note: macOS 27.4+ enforces the white AXVisualSupportAgent fallback icon via com.apple.private.menubar.allow and cannot hide it rootless.")
        if backup_saved:
            print(f"Backup saved to {paths['backup']}")
        else:
            print(f"Existing backup preserved at {paths['backup']}")
        print("No sudo, no SIP changes, reversible with restore")
        return 0

    if state["cc_error"] is not None:
        err_msg = str(state["cc_error"])
        is_malformed = err_msg.lower().startswith("malformed ")
        if dry_run and not is_malformed:
            print(f"[dry-run] mode={paths['mode']}")
            print(f"[dry-run] detected clients ({len(detected)}): {', '.join(detected) if detected else 'none'}")
            print(f"[dry-run] would set {UA_HIDDEN_KEY} ({len(merged_hidden)}): {', '.join(merged_hidden) if merged_hidden else 'unchanged'}")
            print(f"[dry-run] would set {AX_VISUAL_BUNDLE} {AX_VISIBLE_KEY}=false in currentHost and anyHost")
            print("[dry-run] Control Center trackedApplications: blocked by macOS privacy")
            print(f"error: {err_msg}", file=sys.stderr)
            if state["cc_error"].hint:
                print(state["cc_error"].hint, file=sys.stderr)
            return 1
        raise state["cc_error"]

    # Validate Control Center plist BEFORE modifying anything or saving backup.
    entries, had_tracked = validate_and_parse_tracked(state["cc_raw"], allow_missing=state["allow_missing_cc"])
    assert entries is not None

    ax_cur = state["ax_cur"]
    ax_any = state["ax_any"]
    idx, existing_key, existing_val = find_tracked_entry(entries, AX_VISUAL_BUNDLE)
    was_already_disallowed = existing_val is not None and existing_val.get("isAllowed") is False

    snapshot = {
        "version": 1,
        "mode": paths["mode"],
        "universalaccess": {
            "had_hidden_clients": UA_HIDDEN_KEY in ua,
            "hidden_clients": [x for x in existing_raw if isinstance(x, str)] if isinstance(existing_raw, list) else None,
            "added_clients": newly_added,
        },
        "axvisual_currenthost": {
            "managed": True,
            "had_visible_cc": AX_VISIBLE_KEY in ax_cur,
            "visible_cc": encode_json_plist_value(ax_cur.get(AX_VISIBLE_KEY)) if AX_VISIBLE_KEY in ax_cur else None,
        },
        "axvisual_anyhost": {
            "managed": True,
            "had_visible_cc": AX_VISIBLE_KEY in ax_any,
            "visible_cc": encode_json_plist_value(ax_any.get(AX_VISIBLE_KEY)) if AX_VISIBLE_KEY in ax_any else None,
        },
        "controlcenter": {
            "managed": True,
            "had_tracked_applications": had_tracked,
            "had_entry": existing_val is not None,
            "entry_index": idx,
            "entry_is_allowed": existing_val.get("isAllowed") if existing_val is not None else None,
            "entry_key": encode_json_plist_value(existing_key) if existing_key is not None else None,
            "entry_value": encode_json_plist_value(existing_val) if existing_val is not None else None,
        },
    }

    if dry_run:
        print(f"[dry-run] mode={paths['mode']}")
        print(f"[dry-run] detected clients ({len(detected)}): {', '.join(detected) if detected else 'none'}")
        print(f"[dry-run] would set {UA_HIDDEN_KEY} ({len(merged_hidden)}): {', '.join(merged_hidden) if merged_hidden else 'unchanged'}")
        print(f"[dry-run] would set {AX_VISUAL_BUNDLE} {AX_VISIBLE_KEY}=false in currentHost and anyHost")
        if existing_val is None:
            print(f"[dry-run] would insert {AX_VISUAL_BUNDLE} (isAllowed=false) at index 0 of trackedApplications")
        elif was_already_disallowed:
            print(f"[dry-run] would bounce {AX_VISUAL_BUNDLE} isAllowed true -> sleep 0.4s -> false")
        else:
            print(f"[dry-run] would set {AX_VISUAL_BUNDLE} isAllowed=false in trackedApplications")
        backup_path = paths["backup"]
        assert backup_path is not None
        if os.path.exists(backup_path):
            print(f"[dry-run] would preserve existing backup at {backup_path}")
        else:
            print(f"[dry-run] would save backup to {backup_path}")
        return 0

    backup_path = paths["backup"]
    assert backup_path is not None
    backup_saved = save_backup_if_absent(backup_path, snapshot)
    if not backup_saved and newly_added:
        existing_backup = load_backup(backup_path)
        if existing_backup is not None:
            ua_section = existing_backup["universalaccess"]
            prev_added = ua_section.get("added_clients")
            merged_added = dedupe_preserve_order(
                ([str(x) for x in prev_added] if isinstance(prev_added, list) else []) + newly_added
            )
            ua_section["added_clients"] = merged_added
            write_backup_atomic(backup_path, existing_backup)

    # Prepare updated trackedApplications (leaving all unrelated entries intact).
    updated_entries = clone_plist_value(entries)
    if idx is None:
        updated_entries.insert(0, make_tracked_value_dict(AX_VISUAL_BUNDLE, False))
        updated_entries.insert(0, make_bundle_key_dict(AX_VISUAL_BUNDLE))
    else:
        updated_entries[idx + 1]["isAllowed"] = False

    if paths["mode"] == "fixture":
        if merged_hidden:
            ua_new = dict(ua)
            ua_new[UA_HIDDEN_KEY] = merged_hidden
            write_plist_file_atomic(paths["ua"], ua_new)  # type: ignore[arg-type]

        ax_cur_new = dict(ax_cur)
        ax_cur_new[AX_VISIBLE_KEY] = False
        write_plist_file_atomic(paths["ax_current"], ax_cur_new)  # type: ignore[arg-type]

        ax_any_new = dict(ax_any)
        ax_any_new[AX_VISIBLE_KEY] = False
        write_plist_file_atomic(paths["ax_any"], ax_any_new)  # type: ignore[arg-type]

        cc_new = dict(state["cc_dict"])
        cc_new[CC_TRACKED_KEY] = plistlib.dumps(updated_entries, fmt=plistlib.FMT_BINARY)
        write_plist_file_atomic(paths["cc"], cc_new)  # type: ignore[arg-type]
    else:
        # 1. Hide blue Live Activity pill clients.
        if merged_hidden:
            if has_live_activity_setter():
                for cid in merged_hidden:
                    if not call_live_activity_setter(cid, True):
                        break
            verify_ua, _ = export_domain_live(UA_DOMAIN, current_host=False)
            verify_raw = verify_ua.get(UA_HIDDEN_KEY)
            persisted = set(normalize_identity_key(str(x)) for x in verify_raw) if isinstance(verify_raw, list) else set()
            if not set(merged_hidden).issubset(persisted):
                write_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, merged_hidden, current_host=False)
                verify_ua, _ = export_domain_live(UA_DOMAIN, current_host=False)
                verify_raw = verify_ua.get(UA_HIDDEN_KEY)
                persisted = set(normalize_identity_key(str(x)) for x in verify_raw) if isinstance(verify_raw, list) else set()
                if not set(merged_hidden).issubset(persisted):
                    raise IndicatorError(
                        "macOS did not persist APIUsageLiveActivityHiddenClients changes.",
                        HINT_UA,
                    )
            post_darwin_notification(LIVE_ACTIVITY_NOTIFY)

        # 2. Hide fallback white AXVisualSupportAgent icon in both visibility scopes.
        write_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, False, current_host=True)
        write_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, False, current_host=False)

        # 3. Update Control Center trackedApplications via CoreFoundation (re-read after bounce).
        if was_already_disallowed and idx is not None:
            bounce_entries = clone_plist_value(updated_entries)
            bounce_entries[idx + 1]["isAllowed"] = True
            cf_write_cc_tracked(plistlib.dumps(bounce_entries, fmt=plistlib.FMT_BINARY))
            time.sleep(0.4)
            fresh_raw = cf_read_cc_tracked()
            fresh_entries, _ = validate_and_parse_tracked(fresh_raw, allow_missing=False)
            assert fresh_entries is not None
            updated_entries = clone_plist_value(fresh_entries)
            fresh_idx, _, _ = find_tracked_entry(updated_entries, AX_VISUAL_BUNDLE)
            if fresh_idx is None:
                updated_entries.insert(0, make_tracked_value_dict(AX_VISUAL_BUNDLE, False))
                updated_entries.insert(0, make_bundle_key_dict(AX_VISUAL_BUNDLE))
            else:
                updated_entries[fresh_idx + 1]["isAllowed"] = False
        cf_write_cc_tracked(plistlib.dumps(updated_entries, fmt=plistlib.FMT_BINARY))
        verify_cc_raw = cf_read_cc_tracked()
        verify_cc_entries, _ = validate_and_parse_tracked(verify_cc_raw, allow_missing=False)
        _, _, verify_val = find_tracked_entry(verify_cc_entries or [], AX_VISUAL_BUNDLE)
        if verify_val is None or verify_val.get("isAllowed") is not False:
            raise IndicatorError("Control Center did not persist AXVisualSupportAgent isAllowed=false.", HINT_CC)

    print("Live Activity pill hidden" if merged_hidden else "No Live Activity clients detected (fallback icon still hidden)")
    print("AXVisualSupportAgent icon removed")
    if backup_saved:
        print(f"Backup saved to {paths['backup']}")
    else:
        print(f"Existing backup preserved at {paths['backup']}")
    print("No sudo, no SIP changes, reversible with restore")
    return 0


def cmd_restore(paths: Dict[str, Optional[str]], dry_run: bool) -> int:
    backup_path = paths["backup"]
    assert backup_path is not None
    backup = load_backup(backup_path)
    if backup is None:
        raise IndicatorError(f"No backup found at {backup_path}. Nothing to restore.")

    state = read_all_state(paths)
    ua_bak = backup.get("universalaccess", {})
    ax_cur_bak = backup.get("axvisual_currenthost", {})
    ax_any_bak = backup.get("axvisual_anyhost", {})
    cc_bak = backup.get("controlcenter", {})

    ax_cur_managed = ax_cur_bak.get("managed", True) is not False
    ax_any_managed = ax_any_bak.get("managed", True) is not False
    cc_managed = cc_bak.get("managed", True) is not False

    entries: Optional[List[Any]] = None
    if cc_managed:
        if state["cc_error"] is not None:
            raise state["cc_error"]
        entries, _ = validate_and_parse_tracked(state["cc_raw"], allow_missing=state["allow_missing_cc"])
        assert entries is not None

    if dry_run:
        print(f"[dry-run] mode={paths['mode']}")
        print(f"[dry-run] would restore from {backup_path}")
        if ua_bak.get("had_hidden_clients"):
            print(f"[dry-run] would restore {UA_HIDDEN_KEY} to {ua_bak.get('hidden_clients')}")
        else:
            print(f"[dry-run] would delete {UA_HIDDEN_KEY}")
        if ax_cur_managed or ax_any_managed:
            print(f"[dry-run] would restore {AX_VISUAL_BUNDLE} {AX_VISIBLE_KEY} (currentHost and anyHost)")
        else:
            print(f"[dry-run] skipping {AX_VISUAL_BUNDLE} {AX_VISIBLE_KEY} (not modified by this backup)")
        if cc_managed:
            if cc_bak.get("had_entry"):
                print(f"[dry-run] would restore {AX_VISUAL_BUNDLE} isAllowed={cc_bak.get('entry_is_allowed')} in trackedApplications")
            else:
                print(f"[dry-run] would remove {AX_VISUAL_BUNDLE} from trackedApplications")
        else:
            print("[dry-run] skipping Control Center trackedApplications (not modified by this backup)")
        return 0

    # Rebuild trackedApplications restoring only AXVisualSupportAgent when managed.
    updated_entries: Optional[List[Any]] = None
    if cc_managed:
        assert entries is not None
        updated_entries = clone_plist_value(entries)
        idx, _, _ = find_tracked_entry(updated_entries, AX_VISUAL_BUNDLE)
        if cc_bak.get("had_entry"):
            orig_key = decode_json_plist_value(cc_bak.get("entry_key"), field_name="controlcenter.entry_key")
            if not isinstance(orig_key, dict):
                orig_key = make_bundle_key_dict(AX_VISUAL_BUNDLE)
            orig_val = decode_json_plist_value(cc_bak.get("entry_value"), field_name="controlcenter.entry_value")
            if not isinstance(orig_val, dict):
                orig_val = make_tracked_value_dict(AX_VISUAL_BUNDLE, bool(cc_bak.get("entry_is_allowed", True)))
            if idx is not None:
                updated_entries[idx] = orig_key
                updated_entries[idx + 1] = orig_val
            else:
                target_idx = cc_bak.get("entry_index")
                if isinstance(target_idx, bool) or not isinstance(target_idx, int) or target_idx < 0 or target_idx > len(updated_entries) or target_idx % 2 != 0:
                    target_idx = 0
                updated_entries.insert(target_idx, orig_val)
                updated_entries.insert(target_idx, orig_key)
        else:
            if idx is not None:
                del updated_entries[idx : idx + 2]

    if paths["mode"] == "fixture":
        ua_new = dict(state["ua"])
        current_raw = state["ua"].get(UA_HIDDEN_KEY)
        current_ids = dedupe_preserve_order([x for x in current_raw if isinstance(x, str)]) if isinstance(current_raw, list) else []
        orig_ids = (
            [x for x in ua_bak["hidden_clients"] if isinstance(x, str)]
            if ua_bak.get("had_hidden_clients") and isinstance(ua_bak.get("hidden_clients"), list)
            else []
        )
        added_raw = ua_bak.get("added_clients")
        if isinstance(added_raw, list):
            added_set = {normalize_identity_key(str(x)) for x in added_raw}
            merged_restored = [x for x in current_ids if normalize_identity_key(x) not in added_set]
            for x in orig_ids:
                if x not in merged_restored:
                    merged_restored.append(x)
            if ua_bak.get("had_hidden_clients"):
                ua_new[UA_HIDDEN_KEY] = merged_restored
            elif merged_restored:
                ua_new[UA_HIDDEN_KEY] = merged_restored
            else:
                ua_new.pop(UA_HIDDEN_KEY, None)
        elif ua_bak.get("had_hidden_clients") and isinstance(ua_bak.get("hidden_clients"), list):
            ua_new[UA_HIDDEN_KEY] = ua_bak["hidden_clients"]
        else:
            ua_new.pop(UA_HIDDEN_KEY, None)
        write_plist_file_atomic(paths["ua"], ua_new)  # type: ignore[arg-type]

        if ax_cur_managed:
            ax_cur_new = dict(state["ax_cur"])
            if ax_cur_bak.get("had_visible_cc"):
                ax_cur_new[AX_VISIBLE_KEY] = decode_json_plist_value(ax_cur_bak.get("visible_cc"))
            else:
                ax_cur_new.pop(AX_VISIBLE_KEY, None)
            write_plist_file_atomic(paths["ax_current"], ax_cur_new)  # type: ignore[arg-type]

        if ax_any_managed:
            ax_any_new = dict(state["ax_any"])
            if ax_any_bak.get("had_visible_cc"):
                ax_any_new[AX_VISIBLE_KEY] = decode_json_plist_value(ax_any_bak.get("visible_cc"))
            else:
                ax_any_new.pop(AX_VISIBLE_KEY, None)
            write_plist_file_atomic(paths["ax_any"], ax_any_new)  # type: ignore[arg-type]

        if cc_managed:
            assert updated_entries is not None
            cc_new = dict(state["cc_dict"])
            if cc_bak.get("had_tracked_applications", True):
                cc_new[CC_TRACKED_KEY] = plistlib.dumps(updated_entries, fmt=plistlib.FMT_BINARY)
            else:
                cc_new.pop(CC_TRACKED_KEY, None)
            write_plist_file_atomic(paths["cc"], cc_new)  # type: ignore[arg-type]
    else:
        current_raw = state["ua"].get(UA_HIDDEN_KEY)
        current_ids = dedupe_preserve_order([x for x in current_raw if isinstance(x, str)]) if isinstance(current_raw, list) else []
        restore_ids = (
            [x for x in ua_bak["hidden_clients"] if isinstance(x, str)]
            if ua_bak.get("had_hidden_clients") and isinstance(ua_bak.get("hidden_clients"), list)
            else []
        )
        added_raw = ua_bak.get("added_clients")
        if isinstance(added_raw, list):
            added_set = {normalize_identity_key(str(x)) for x in added_raw}
            target_ids = [x for x in current_ids if normalize_identity_key(x) not in added_set]
            for x in restore_ids:
                if x not in target_ids:
                    target_ids.append(x)
            target_set = {normalize_identity_key(x) for x in target_ids}
            unhide_ids = [x for x in current_ids if normalize_identity_key(x) in added_set and normalize_identity_key(x) not in target_set]
        else:
            target_ids = restore_ids
            target_set = {normalize_identity_key(x) for x in target_ids}
            unhide_ids = [x for x in current_ids if normalize_identity_key(x) not in target_set]

        if has_live_activity_setter():
            for cid in unhide_ids:
                call_live_activity_setter(cid, False)
            for cid in target_ids:
                call_live_activity_setter(cid, True)

        if target_ids:
            write_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, target_ids, current_host=False)
        elif ua_bak.get("had_hidden_clients"):
            write_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, [], current_host=False)
        else:
            delete_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, current_host=False)

        verify_ua, _ = export_domain_live(UA_DOMAIN, current_host=False)
        verify_raw = verify_ua.get(UA_HIDDEN_KEY)
        verify_set = {normalize_identity_key(str(x)) for x in verify_raw} if isinstance(verify_raw, list) else set()
        if not target_set.issubset(verify_set) or any(normalize_identity_key(x) in verify_set for x in unhide_ids):
            raise IndicatorError("macOS did not persist Universal Access restore; backup preserved.", HINT_UA)
        post_darwin_notification(LIVE_ACTIVITY_NOTIFY)

        if ax_cur_managed:
            if ax_cur_bak.get("had_visible_cc"):
                write_defaults_key_live(
                    AX_VISUAL_BUNDLE,
                    AX_VISIBLE_KEY,
                    decode_json_plist_value(ax_cur_bak.get("visible_cc")),
                    current_host=True,
                )
            else:
                delete_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, current_host=True)

        if ax_any_managed:
            if ax_any_bak.get("had_visible_cc"):
                write_defaults_key_live(
                    AX_VISUAL_BUNDLE,
                    AX_VISIBLE_KEY,
                    decode_json_plist_value(ax_any_bak.get("visible_cc")),
                    current_host=False,
                )
            else:
                delete_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, current_host=False)

        if cc_managed:
            assert updated_entries is not None
            cf_write_cc_tracked(plistlib.dumps(updated_entries, fmt=plistlib.FMT_BINARY))
            verify_cc_raw = cf_read_cc_tracked()
            verify_cc_entries, _ = validate_and_parse_tracked(verify_cc_raw, allow_missing=False)
            _, _, verify_cc_val = find_tracked_entry(verify_cc_entries or [], AX_VISUAL_BUNDLE)
            if cc_bak.get("had_entry"):
                expected_allowed = cc_bak.get("entry_is_allowed")
                if isinstance(expected_allowed, bool) and (verify_cc_val is None or verify_cc_val.get("isAllowed") is not expected_allowed):
                    raise IndicatorError("Control Center did not persist AXVisualSupportAgent restore; backup preserved.", HINT_CC)
            elif verify_cc_val is not None:
                raise IndicatorError("Control Center did not remove AXVisualSupportAgent entry; backup preserved.", HINT_CC)

    os.unlink(backup_path)
    print(f"Restored original settings and removed {backup_path}")
    return 0


def parse_args(argv: List[str]) -> Tuple[str, List[str], bool, bool, Optional[str]]:
    command: Optional[str] = None
    extra_bundles: List[str] = []
    dry_run = False
    as_json = False
    fixture_dir = os.environ.get("HIDE_AX_FIXTURE_DIR") or None

    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-h", "--help"):
            print(usage(), end="")
            sys.exit(0)
        if arg in ("hide", "restore", "status", "grant") and command is None:
            command = arg
        elif arg == "--dry-run":
            dry_run = True
        elif arg == "--json":
            as_json = True
        elif arg == "--bundle":
            i += 1
            if i >= len(argv):
                raise IndicatorError("Missing value for --bundle.")
            extra_bundles.append(validate_bundle_arg(argv[i]))
        elif arg.startswith("--bundle="):
            val = arg[len("--bundle=") :]
            extra_bundles.append(validate_bundle_arg(val))
        elif arg == "--fixture-dir":
            i += 1
            if i >= len(argv) or not argv[i].strip():
                raise IndicatorError("Missing value for --fixture-dir.")
            fixture_dir = argv[i]
        elif arg.startswith("--fixture-dir="):
            val = arg[len("--fixture-dir=") :]
            if not val.strip():
                raise IndicatorError("Missing value for --fixture-dir.")
            fixture_dir = val
        else:
            raise IndicatorError(f"Unknown argument: {arg}\n\n{usage().rstrip()}")
        i += 1

    return command or "hide", extra_bundles, dry_run, as_json, fixture_dir


def main() -> int:
    try:
        command, extra_bundles, dry_run, as_json, fixture_dir = parse_args(sys.argv[1:])
        paths = get_paths(fixture_dir)
        if command == "status":
            status = build_status(paths, extra_bundles)
            if as_json:
                print(json.dumps(status, indent=2, sort_keys=True))
            else:
                print_status_human(status)
            return 0
        if command == "hide":
            return cmd_hide(paths, extra_bundles, dry_run)
        if command == "restore":
            return cmd_restore(paths, dry_run)
        if command == "grant":
            return cmd_grant(paths)
        raise IndicatorError(f"Unknown command: {command}")
    except IndicatorError as exc:
        print(f"error: {exc}", file=sys.stderr)
        if exc.hint:
            print(exc.hint, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
PY
