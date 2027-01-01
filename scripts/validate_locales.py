#!/usr/bin/env python3
"""
Prism Addon Platform v2.3 — Modular Locale Validator (`locales/*.json`).

Validates an addon directory (containing `manifest.json` and `locales/`) or a direct
`locales/` directory for:
  - No symlink traversal (`os.path.islink`)
  - <= 512 KB per JSON file
  - Valid BCP 47 filename stem (`^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$`)
  - Valid flat `{string: string}` JSON object
  - Zero missing keys, zero extra keys, and exact `{placeholder}` / `%@` / `%d` parity
    compared against the default locale.

Exit codes:
  0 — Healthy (0 issues)
  1 — Validation failed (1+ issues or missing locales directory)
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

MAX_LOCALE_BYTES = 512 * 1024
BCP47_RE = re.compile(r"^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$")
BRACE_PH_RE = re.compile(r"\{[A-Za-z0-9_.-]+\}")
PRINTF_PH_RE = re.compile(
    r"(?<!%)%(?:\d+\$)?(?:[+\- #0])?(?:\d+)?(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j)?[@dDuUxXoOfeEgGcCsSp]"
)


def extract_placeholders(text: str) -> List[str]:
    cleaned = text.replace("%%", "")
    tokens = BRACE_PH_RE.findall(cleaned) + PRINTF_PH_RE.findall(cleaned)
    return sorted(tokens)


def resolve_locales_dir(target: Path, explicit_default: Optional[str]) -> Tuple[Optional[Path], Optional[str], List[Dict[str, str]]]:
    issues: List[Dict[str, str]] = []
    manifest_path = target / "manifest.json"
    default_locale = explicit_default

    if manifest_path.is_file() and not manifest_path.is_symlink():
        locales_rel = "locales"
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            loc_cfg = manifest.get("localization")
            if isinstance(loc_cfg, dict):
                if not default_locale and isinstance(loc_cfg.get("defaultLocale"), str):
                    default_locale = loc_cfg["defaultLocale"].strip() or None
                raw_dir = loc_cfg.get("localesDir")
                if not (isinstance(raw_dir, str) and raw_dir.strip()):
                    raw_dir = loc_cfg.get("directory")
                if isinstance(raw_dir, str) and raw_dir.strip():
                    locales_rel = raw_dir.strip()
        except Exception as exc:
            issues.append({
                "kind": "invalidJSON",
                "locale": "",
                "detail": f"Failed to parse manifest.json: {exc}",
            })
            return None, default_locale, issues

        if locales_rel.startswith("/") or ".." in Path(locales_rel).parts:
            issues.append({
                "kind": "invalidLocalesDir",
                "locale": "",
                "detail": f"localesDir '{locales_rel}' must be a relative path inside the addon",
            })
            return None, default_locale, issues

        locales_dir = target / locales_rel
    else:
        locales_dir = target

    if os.path.islink(locales_dir):
        issues.append({
            "kind": "symlinkRejected",
            "locale": "",
            "detail": f"locales directory '{locales_dir}' must not be a symlink",
        })
        return None, default_locale, issues

    if not locales_dir.is_dir():
        issues.append({
            "kind": "invalidLocalesDir",
            "locale": "",
            "detail": f"locales directory not found at '{locales_dir}'",
        })
        return None, default_locale, issues

    return locales_dir, default_locale, issues


def validate_locales(target: Path, explicit_default: Optional[str] = None) -> Dict[str, object]:
    locales_dir, configured_default, issues = resolve_locales_dir(target, explicit_default)
    if locales_dir is None:
        return {
            "healthy": False,
            "defaultLocale": configured_default,
            "availableLocales": [],
            "keyCounts": {},
            "issues": issues,
        }

    messages_by_locale: Dict[str, Dict[str, str]] = {}
    key_counts: Dict[str, int] = {}

    json_files = sorted(
        [p for p in locales_dir.iterdir() if not p.name.startswith(".") and p.suffix.lower() == ".json"],
        key=lambda p: p.name.lower(),
    )

    for file_path in json_files:
        stem = file_path.stem
        if os.path.islink(file_path):
            issues.append({
                "kind": "symlinkRejected",
                "locale": stem,
                "detail": f"Locale file '{file_path.name}' is a symlink and was rejected",
            })
            continue
        if not BCP47_RE.match(stem):
            issues.append({
                "kind": "invalidFileName",
                "locale": stem,
                "detail": f"Locale filename '{file_path.name}' is not a valid BCP 47 tag",
            })
            continue
        if not file_path.is_file():
            issues.append({
                "kind": "invalidJSON",
                "locale": stem,
                "detail": f"Locale entry '{file_path.name}' is not a regular file",
            })
            continue
        size = file_path.stat().st_size
        if size > MAX_LOCALE_BYTES:
            issues.append({
                "kind": "fileTooLarge",
                "locale": stem,
                "detail": f"Locale file '{file_path.name}' exceeds 512 KB ({size} bytes)",
            })
            continue

        try:
            parsed = json.loads(file_path.read_text(encoding="utf-8"))
        except Exception as exc:
            issues.append({
                "kind": "invalidJSON",
                "locale": stem,
                "detail": f"Failed to parse '{file_path.name}': {exc}",
            })
            continue

        if not isinstance(parsed, dict):
            issues.append({
                "kind": "invalidJSON",
                "locale": stem,
                "detail": f"Locale file '{file_path.name}' must be a JSON object",
            })
            continue

        flat: Dict[str, str] = {}
        bad_val = False
        for k, v in parsed.items():
            if k == "_meta" and isinstance(v, dict):
                continue
            if isinstance(k, str) and isinstance(v, str):
                flat[k] = v
            else:
                bad_val = True
                issues.append({
                    "kind": "invalidJSON",
                    "locale": stem,
                    "key": str(k),
                    "detail": f"Value for key '{k}' in '{file_path.name}' must be a string",
                })
        if not bad_val:
            messages_by_locale[stem] = flat
            key_counts[stem] = len(flat)

    available_locales = sorted(messages_by_locale.keys())

    if configured_default:
        matched = next((loc for loc in available_locales if loc.lower() == configured_default.lower()), None)
        if matched is None:
            resolved_default = configured_default
            issues.append({
                "kind": "missingDefaultLocale",
                "locale": configured_default,
                "detail": f"Configured defaultLocale '{configured_default}' not found in '{locales_dir}'",
            })
        else:
            resolved_default = matched
    elif "en" in available_locales:
        resolved_default = "en"
    elif "zh-Hans" in available_locales:
        resolved_default = "zh-Hans"
    else:
        resolved_default = available_locales[0] if available_locales else None

    if resolved_default and resolved_default in messages_by_locale:
        base_msgs = messages_by_locale[resolved_default]
        base_keys = set(base_msgs.keys())
        for loc in available_locales:
            if loc == resolved_default:
                continue
            target_msgs = messages_by_locale[loc]
            target_keys = set(target_msgs.keys())

            for missing in sorted(base_keys - target_keys):
                issues.append({
                    "kind": "missingKey",
                    "locale": loc,
                    "key": missing,
                    "detail": f"Missing key '{missing}' compared to '{resolved_default}'",
                })
            for extra in sorted(target_keys - base_keys):
                issues.append({
                    "kind": "extraKey",
                    "locale": loc,
                    "key": extra,
                    "detail": f"Extra key '{extra}' not present in '{resolved_default}'",
                })
            for common in sorted(base_keys & target_keys):
                b_ph = extract_placeholders(base_msgs[common])
                t_ph = extract_placeholders(target_msgs[common])
                if b_ph != t_ph:
                    issues.append({
                        "kind": "placeholderMismatch",
                        "locale": loc,
                        "key": common,
                        "detail": f"Placeholder mismatch for '{common}': expected {b_ph}, got {t_ph}",
                    })

    return {
        "healthy": len(issues) == 0,
        "defaultLocale": resolved_default,
        "availableLocales": available_locales,
        "keyCounts": key_counts,
        "issues": issues,
    }


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Validate Prism Addon v2.3 locales/*.json files")
    parser.add_argument("path", help="Path to addon directory (with manifest.json) or locales/ directory")
    parser.add_argument("--default-locale", dest="default_locale", default=None, help="Override default locale stem")
    parser.add_argument("--json", action="store_true", help="Output machine-readable JSON report")
    args = parser.parse_args(argv)

    result = validate_locales(Path(args.path), explicit_default=args.default_locale)

    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        locales = result["availableLocales"]
        issues = result["issues"]
        if result["healthy"]:
            print(
                f"OK: {len(locales)} locale(s) validated (default: {result['defaultLocale']}, "
                f"locales: {', '.join(locales) if locales else 'none'})"
            )
        else:
            print(f"FAIL: {len(issues)} issue(s) found (default: {result['defaultLocale']})")
            for issue in issues:
                loc = issue.get("locale", "")
                key = issue.get("key")
                prefix = f"[{issue['kind']}]"
                if loc:
                    prefix += f" ({loc}" + (f".{key}" if key else "") + ")"
                print(f"  - {prefix} {issue['detail']}")

    return 0 if result["healthy"] else 1


if __name__ == "__main__":
    sys.exit(main())
