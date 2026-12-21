#!/usr/bin/env bash
set -euo pipefail

# Hide or restore the macOS 27.3/27.4 "System & App Protection Override"
# menu bar Live Activity pill and fallback AXVisualSupportAgent icon.
# Rootless: no sudo, no SIP changes, no Full Disk Access required.

exec /usr/bin/python3 - "$@" <<'PY'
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
AX_VISIBLE_KEY = "NSStatusItem VisibleCC Item-0"

CC_TRACKED_KEY = "trackedApplications"
CC_DOMAIN_LIVE = os.path.expanduser(
    "~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter"
)
DEFAULT_BACKUP_PATH = os.path.expanduser("~/.config/hide-ax-indicator/backup.json")

LIVE_ACTIVITY_NOTIFY = b"com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

K_CF_STRING_ENCODING_UTF8 = 0x08000100

HINT_CC = (
    'Hint: macOS blocked access to Control Center preferences. Accept the '
    '"Allow data from other apps" prompt or grant Terminal access in '
    "System Settings > Privacy & Security."
)
HINT_UA = (
    "Hint: macOS blocked access to Universal Access preferences. Accept the "
    "Terminal access prompt or check System Settings > Privacy & Security."
)


class IndicatorError(RuntimeError):
    def __init__(self, message: str, hint: Optional[str] = None) -> None:
        super().__init__(message)
        self.hint = hint


def usage() -> str:
    return """Usage: hide-ax-indicator.sh [hide|restore|status] [options]

Commands:
  hide                 Hide the Protection Override pill and fallback icon (default).
  restore              Restore the original values saved in backup.json.
  status               Show current indicator visibility state (read-only).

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
        return value[len("bundle:") :]
    if value.startswith("path:"):
        return value[len("path:") :]
    return value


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
    clients = state.get("clients")
    if not isinstance(clients, list):
        return []
    found: List[str] = []
    for entry in clients:
        if not isinstance(entry, dict):
            continue
        client = entry.get("client")
        if not isinstance(client, dict):
            continue
        identity_key = client.get("identityKey")
        if isinstance(identity_key, str) and identity_key.strip():
            found.append(normalize_identity_key(identity_key))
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


def decode_json_plist_value(encoded: Any) -> Any:
    if not isinstance(encoded, dict):
        return None
    if encoded.get("type") == "bplist_b64" and isinstance(encoded.get("data"), str):
        return plistlib.loads(base64.b64decode(encoded["data"]))
    return None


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
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".hide-ax-", suffix=".plist", dir=parent)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(plistlib.dumps(payload, fmt=plistlib.FMT_BINARY))
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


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


def cf_read_cc_tracked() -> bytes:
    cf, k_current_user, k_any_host = load_cf()
    key_ref = cf.CFStringCreateWithCString(None, CC_TRACKED_KEY.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
    app_ref = cf.CFStringCreateWithCString(None, CC_DOMAIN_LIVE.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
    val_ref = None
    try:
        val_ref = cf.CFPreferencesCopyValue(key_ref, app_ref, k_current_user, k_any_host)
        if not val_ref:
            raise IndicatorError(
                "Could not read trackedApplications from group.com.apple.controlcenter.",
                HINT_CC,
            )
        if cf.CFGetTypeID(val_ref) != cf.CFDataGetTypeID():
            raise IndicatorError(
                "Control Center trackedApplications is not CFData.",
                HINT_CC,
            )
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
    return "not found" in msg or "does not exist" in msg


def export_domain_live(domain: str, current_host: bool = False) -> Tuple[Dict[str, Any], bool]:
    args = (["-currentHost"] if current_host else []) + ["export", domain, "-"]
    proc = run_defaults(args)
    if proc.returncode != 0:
        if is_defaults_not_found(proc):
            return {}, False
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        hint = HINT_UA if domain == UA_DOMAIN else None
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
        hint = HINT_UA if domain == UA_DOMAIN else None
        raise IndicatorError(f"defaults write failed for {domain} {key}: {err}", hint)


def delete_defaults_key_live(domain: str, key: str, current_host: bool = False) -> None:
    prefix = ["-currentHost"] if current_host else []
    proc = run_defaults(prefix + ["delete", domain, key])
    if proc.returncode != 0 and not is_defaults_not_found(proc):
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        hint = HINT_UA if domain == UA_DOMAIN else None
        raise IndicatorError(f"defaults delete failed for {domain} {key}: {err}", hint)


def get_paths(fixture_dir: Optional[str]) -> Dict[str, Optional[str]]:
    if fixture_dir:
        base = os.path.abspath(fixture_dir)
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
    return data


def save_backup_if_absent(path: str, snapshot: Dict[str, Any]) -> bool:
    if os.path.exists(path):
        return False
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, mode=0o700, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".backup-", suffix=".json", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(snapshot, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return True


def build_status(paths: Dict[str, Optional[str]], extra_bundles: List[str]) -> Dict[str, Any]:
    state = read_all_state(paths)
    ua = state["ua"]
    detected = dedupe_preserve_order(
        extract_clients_from_display_state(ua.get(UA_DISPLAY_KEY)) + extra_bundles
    )
    raw_hidden = ua.get(UA_HIDDEN_KEY)
    hidden_clients = dedupe_preserve_order([str(x) for x in raw_hidden]) if isinstance(raw_hidden, list) else []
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
    ax_cur_hidden = ax_cur_val is False
    ax_any_hidden = ax_any_val is False
    cc_hidden = cc_allowed is False
    fully_hidden = clients_hidden and ax_cur_hidden and ax_any_hidden and cc_valid and cc_hidden

    return {
        "mode": paths["mode"],
        "hidden": fully_hidden,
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
    print(f"  AXVisualSupportAgent VisibleCC (currentHost): {status['axVisualCurrentHostVisible']}")
    print(f"  AXVisualSupportAgent VisibleCC (anyHost):     {status['axVisualAnyHostVisible']}")
    if not status["controlCenterReadable"]:
        print(f"  Control Center trackedApplications: unreadable ({status['controlCenterError']})")
        print(f"  {HINT_CC}")
    elif not status["controlCenterValid"]:
        print(f"  Control Center trackedApplications: malformed ({status['controlCenterError']})")
    else:
        print(f"  Control Center AXVisualSupportAgent isAllowed: {status['controlCenterAXVisualAllowed']}")
    print(f"  Backup present: {status['hasBackup']}")


def cmd_hide(paths: Dict[str, Optional[str]], extra_bundles: List[str], dry_run: bool) -> int:
    state = read_all_state(paths)
    if state["cc_error"] is not None:
        raise state["cc_error"]

    # Validate Control Center plist BEFORE modifying anything or saving backup.
    entries, had_tracked = validate_and_parse_tracked(state["cc_raw"], allow_missing=state["allow_missing_cc"])
    assert entries is not None

    ua = state["ua"]
    detected = dedupe_preserve_order(
        extract_clients_from_display_state(ua.get(UA_DISPLAY_KEY)) + extra_bundles
    )
    existing_raw = ua.get(UA_HIDDEN_KEY)
    existing_hidden = (
        dedupe_preserve_order([str(x) for x in existing_raw]) if isinstance(existing_raw, list) else []
    )
    merged_hidden = dedupe_preserve_order(existing_hidden + detected)

    ax_cur = state["ax_cur"]
    ax_any = state["ax_any"]
    idx, existing_key, existing_val = find_tracked_entry(entries, AX_VISUAL_BUNDLE)
    was_already_disallowed = existing_val is not None and existing_val.get("isAllowed") is False

    snapshot = {
        "version": 1,
        "mode": paths["mode"],
        "universalaccess": {
            "had_hidden_clients": UA_HIDDEN_KEY in ua,
            "hidden_clients": [str(x) for x in existing_raw] if isinstance(existing_raw, list) else None,
        },
        "axvisual_currenthost": {
            "had_visible_cc": AX_VISIBLE_KEY in ax_cur,
            "visible_cc": encode_json_plist_value(ax_cur.get(AX_VISIBLE_KEY)) if AX_VISIBLE_KEY in ax_cur else None,
        },
        "axvisual_anyhost": {
            "had_visible_cc": AX_VISIBLE_KEY in ax_any,
            "visible_cc": encode_json_plist_value(ax_any.get(AX_VISIBLE_KEY)) if AX_VISIBLE_KEY in ax_any else None,
        },
        "controlcenter": {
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

    backup_saved = save_backup_if_absent(paths["backup"], snapshot)  # type: ignore[arg-type]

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
            post_darwin_notification(LIVE_ACTIVITY_NOTIFY)

        # 2. Hide fallback white AXVisualSupportAgent icon in both visibility scopes.
        write_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, False, current_host=True)
        write_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, False, current_host=False)

        # 3. Update Control Center trackedApplications via CoreFoundation.
        if was_already_disallowed and idx is not None:
            bounce_entries = clone_plist_value(updated_entries)
            bounce_entries[idx + 1]["isAllowed"] = True
            cf_write_cc_tracked(plistlib.dumps(bounce_entries, fmt=plistlib.FMT_BINARY))
            time.sleep(0.4)
        cf_write_cc_tracked(plistlib.dumps(updated_entries, fmt=plistlib.FMT_BINARY))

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
    if state["cc_error"] is not None:
        raise state["cc_error"]

    entries, _ = validate_and_parse_tracked(state["cc_raw"], allow_missing=state["allow_missing_cc"])
    assert entries is not None

    ua_bak = backup.get("universalaccess", {})
    ax_cur_bak = backup.get("axvisual_currenthost", {})
    ax_any_bak = backup.get("axvisual_anyhost", {})
    cc_bak = backup.get("controlcenter", {})

    if dry_run:
        print(f"[dry-run] mode={paths['mode']}")
        print(f"[dry-run] would restore from {backup_path}")
        if ua_bak.get("had_hidden_clients"):
            print(f"[dry-run] would restore {UA_HIDDEN_KEY} to {ua_bak.get('hidden_clients')}")
        else:
            print(f"[dry-run] would delete {UA_HIDDEN_KEY}")
        print(f"[dry-run] would restore {AX_VISUAL_BUNDLE} {AX_VISIBLE_KEY} (currentHost and anyHost)")
        if cc_bak.get("had_entry"):
            print(f"[dry-run] would restore {AX_VISUAL_BUNDLE} isAllowed={cc_bak.get('entry_is_allowed')} in trackedApplications")
        else:
            print(f"[dry-run] would remove {AX_VISUAL_BUNDLE} from trackedApplications")
        return 0

    # Rebuild trackedApplications restoring only AXVisualSupportAgent.
    updated_entries = clone_plist_value(entries)
    idx, _, _ = find_tracked_entry(updated_entries, AX_VISUAL_BUNDLE)
    if cc_bak.get("had_entry"):
        orig_key = decode_json_plist_value(cc_bak.get("entry_key")) or make_bundle_key_dict(AX_VISUAL_BUNDLE)
        orig_val = decode_json_plist_value(cc_bak.get("entry_value"))
        if not isinstance(orig_val, dict):
            orig_val = make_tracked_value_dict(AX_VISUAL_BUNDLE, bool(cc_bak.get("entry_is_allowed", True)))
        if idx is not None:
            updated_entries[idx] = orig_key
            updated_entries[idx + 1] = orig_val
        else:
            target_idx = cc_bak.get("entry_index")
            if not isinstance(target_idx, int) or target_idx < 0 or target_idx > len(updated_entries) or target_idx % 2 != 0:
                target_idx = 0
            updated_entries.insert(target_idx, orig_val)
            updated_entries.insert(target_idx, orig_key)
    else:
        if idx is not None:
            del updated_entries[idx : idx + 2]

    if paths["mode"] == "fixture":
        ua_new = dict(state["ua"])
        if ua_bak.get("had_hidden_clients") and isinstance(ua_bak.get("hidden_clients"), list):
            ua_new[UA_HIDDEN_KEY] = ua_bak["hidden_clients"]
        else:
            ua_new.pop(UA_HIDDEN_KEY, None)
        write_plist_file_atomic(paths["ua"], ua_new)  # type: ignore[arg-type]

        ax_cur_new = dict(state["ax_cur"])
        if ax_cur_bak.get("had_visible_cc"):
            ax_cur_new[AX_VISIBLE_KEY] = decode_json_plist_value(ax_cur_bak.get("visible_cc"))
        else:
            ax_cur_new.pop(AX_VISIBLE_KEY, None)
        write_plist_file_atomic(paths["ax_current"], ax_cur_new)  # type: ignore[arg-type]

        ax_any_new = dict(state["ax_any"])
        if ax_any_bak.get("had_visible_cc"):
            ax_any_new[AX_VISIBLE_KEY] = decode_json_plist_value(ax_any_bak.get("visible_cc"))
        else:
            ax_any_new.pop(AX_VISIBLE_KEY, None)
        write_plist_file_atomic(paths["ax_any"], ax_any_new)  # type: ignore[arg-type]

        cc_new = dict(state["cc_dict"])
        if cc_bak.get("had_tracked_applications", True):
            cc_new[CC_TRACKED_KEY] = plistlib.dumps(updated_entries, fmt=plistlib.FMT_BINARY)
        else:
            cc_new.pop(CC_TRACKED_KEY, None)
        write_plist_file_atomic(paths["cc"], cc_new)  # type: ignore[arg-type]
    else:
        current_raw = state["ua"].get(UA_HIDDEN_KEY)
        current_ids = dedupe_preserve_order([str(x) for x in current_raw]) if isinstance(current_raw, list) else []
        restore_ids = (
            [str(x) for x in ua_bak["hidden_clients"]]
            if ua_bak.get("had_hidden_clients") and isinstance(ua_bak.get("hidden_clients"), list)
            else []
        )
        restore_set = set(normalize_identity_key(x) for x in restore_ids)
        if has_live_activity_setter():
            for cid in current_ids:
                if cid not in restore_set:
                    call_live_activity_setter(cid, False)
        if ua_bak.get("had_hidden_clients"):
            if restore_ids:
                write_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, restore_ids, current_host=False)
            else:
                write_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, [], current_host=False)
        else:
            delete_defaults_key_live(UA_DOMAIN, UA_HIDDEN_KEY, current_host=False)
        post_darwin_notification(LIVE_ACTIVITY_NOTIFY)

        if ax_cur_bak.get("had_visible_cc"):
            write_defaults_key_live(
                AX_VISUAL_BUNDLE,
                AX_VISIBLE_KEY,
                decode_json_plist_value(ax_cur_bak.get("visible_cc")),
                current_host=True,
            )
        else:
            delete_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, current_host=True)

        if ax_any_bak.get("had_visible_cc"):
            write_defaults_key_live(
                AX_VISUAL_BUNDLE,
                AX_VISIBLE_KEY,
                decode_json_plist_value(ax_any_bak.get("visible_cc")),
                current_host=False,
            )
        else:
            delete_defaults_key_live(AX_VISUAL_BUNDLE, AX_VISIBLE_KEY, current_host=False)

        cf_write_cc_tracked(plistlib.dumps(updated_entries, fmt=plistlib.FMT_BINARY))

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
        if arg in ("hide", "restore", "status") and command is None:
            command = arg
        elif arg == "--dry-run":
            dry_run = True
        elif arg == "--json":
            as_json = True
        elif arg == "--bundle":
            i += 1
            if i >= len(argv) or not argv[i].strip():
                raise IndicatorError("Missing value for --bundle.")
            extra_bundles.append(argv[i])
        elif arg.startswith("--bundle="):
            val = arg[len("--bundle=") :]
            if not val.strip():
                raise IndicatorError("Missing value for --bundle.")
            extra_bundles.append(val)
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
        raise IndicatorError(f"Unknown command: {command}")
    except IndicatorError as exc:
        print(f"error: {exc}", file=sys.stderr)
        if exc.hint:
            print(exc.hint, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
PY
