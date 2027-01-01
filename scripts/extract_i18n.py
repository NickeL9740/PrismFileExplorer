#!/usr/bin/env python3
"""
Extract complete i18n language catalogs (en.json & zh-Hans.json) from Prism Swift sources.

Scans all `.swift` files under `Sources/PrismCore` and `Sources/PrismApp` for:
  1. Inline bilingual calls: `L("zh", "en")` (static string literals)
  2. Keyed lookup calls: `L10n("key", "fallback")` and `LocalizationManager.englishTable` / `chineseTable`

Outputs:
  - Resources/Languages/en.json       (complete English template keyed by L10n keys + English strings)
  - Resources/Languages/zh-Hans.json  (complete Simplified Chinese catalog keyed by the same keys)

Usage:
  python3 scripts/extract_i18n.py [--output-dir Resources/Languages] [--check]
"""

import argparse
import json
import os
import re
import sys
from pathlib import Path


def skip_ws_and_comments(src: str, i: int) -> int:
    n = len(src)
    while i < n:
        ch = src[i]
        if ch in " \t\r\n":
            i += 1
        elif ch == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
        elif ch == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            depth = 1
            while i + 1 < n and depth > 0:
                if src[i] == "/" and src[i + 1] == "*":
                    depth += 1
                    i += 2
                elif src[i] == "*" and src[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
        else:
            break
    return i


def parse_swift_string(src: str, i: int):
    """Parse a Swift string literal starting at src[i] == '"'.
    Returns (decoded_str, next_index, has_interpolation) or None if not a string literal.
    """
    n = len(src)
    if i >= n or src[i] != '"':
        return None
    # Support Swift multiline """ strings (without interpolation)
    if src[i:i + 3] == '"""':
        end = src.find('"""', i + 3)
        if end == -1:
            return None
        raw = src[i + 3:end]
        if raw.startswith("\n"):
            raw = raw[1:]
        last_nl = raw.rfind("\n")
        if last_nl != -1:
            indent = raw[last_nl + 1:]
            body = raw[:last_nl]
        else:
            indent = ""
            body = raw
        lines = body.split("\n")
        if indent and all(c in " \t" for c in indent):
            stripped = [ln[len(indent):] if ln.startswith(indent) else ln for ln in lines]
            body = "\n".join(stripped)
        has_interp = "\\(" in body
        return (body, end + 3, has_interp)
    i += 1
    out = []
    has_interp = False
    while i < n:
        ch = src[i]
        if ch == "\\":
            if i + 1 >= n:
                return None
            nxt = src[i + 1]
            if nxt == "(":
                has_interp = True
                # Skip balanced parentheses inside interpolation
                i += 2
                depth = 1
                while i < n and depth > 0:
                    c = src[i]
                    if c == '"':
                        sub = parse_swift_string(src, i)
                        if sub is None:
                            i += 1
                        else:
                            i = sub[1]
                        continue
                    if c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                    i += 1
                out.append("\\(...)")
                continue
            elif nxt == "n":
                out.append("\n")
                i += 2
            elif nxt == "t":
                out.append("\t")
                i += 2
            elif nxt == "r":
                out.append("\r")
                i += 2
            elif nxt == '"':
                out.append('"')
                i += 2
            elif nxt == "\\":
                out.append("\\")
                i += 2
            elif nxt == "0":
                out.append("\0")
                i += 2
            elif nxt == "u" and i + 2 < n and src[i + 2] == "{":
                end = src.find("}", i + 3)
                if end != -1:
                    try:
                        out.append(chr(int(src[i + 3:end], 16)))
                    except ValueError:
                        out.append(src[i:end + 1])
                    i = end + 1
                else:
                    i += 2
            else:
                out.append(nxt)
                i += 2
        elif ch == '"':
            return ("".join(out), i + 1, has_interp)
        elif ch == "\n":
            return None
        else:
            out.append(ch)
            i += 1
    return None


def extract_from_file(path: Path):
    src = path.read_text(encoding="utf-8")
    n = len(src)
    bi_pairs = []
    interpolated_count = 0
    l10n_keys = []

    # Find L( or L10n( calls while ignoring comments & strings
    i = 0
    while i < n:
        ch = src[i]
        # Skip line comment
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
            continue
        # Skip block comment
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            depth = 1
            while i + 1 < n and depth > 0:
                if src[i] == "/" and src[i + 1] == "*":
                    depth += 1
                    i += 2
                elif src[i] == "*" and src[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            continue
        # Skip string literal
        if ch == '"':
            if src[i:i + 3] == '"""':
                end = src.find('"""', i + 3)
                i = (end + 3) if end != -1 else n
                continue
            parsed = parse_swift_string(src, i)
            i = parsed[1] if parsed else i + 1
            continue

        # Check for L( or L10n(
        prev_ok = (i == 0 or not (src[i - 1].isalnum() or src[i - 1] in "_."))
        if prev_ok and src.startswith("L(", i):
            j = skip_ws_and_comments(src, i + 2)
            first = parse_swift_string(src, j)
            if first:
                zh_str, j, zh_interp = first
                j = skip_ws_and_comments(src, j)
                if j < n and src[j] == ",":
                    j = skip_ws_and_comments(src, j + 1)
                    second = parse_swift_string(src, j)
                    if second:
                        en_str, j2, en_interp = second
                        j2 = skip_ws_and_comments(src, j2)
                        if j2 < n and src[j2] == ")":
                            if zh_interp or en_interp:
                                interpolated_count += 1
                            else:
                                bi_pairs.append((zh_str, en_str))
                            i = j2 + 1
                            continue
        elif prev_ok and src.startswith("L10n(", i):
            j = skip_ws_and_comments(src, i + 5)
            first = parse_swift_string(src, j)
            if first:
                key_str, j, k_interp = first
                j = skip_ws_and_comments(src, j)
                if j < n and src[j] == ",":
                    j = skip_ws_and_comments(src, j + 1)
                    second = parse_swift_string(src, j)
                    if second:
                        fb_str, j2, fb_interp = second
                        if not k_interp and not fb_interp:
                            l10n_keys.append((key_str, fb_str))
                        i = j2
                        continue
        i += 1
    return bi_pairs, l10n_keys, interpolated_count


def extract_static_tables(loc_path: Path):
    src = loc_path.read_text(encoding="utf-8")
    tables = {"zh": {}, "en": {}}
    for label, marker in [("zh", "chineseTable"), ("en", "englishTable")]:
        m = re.search(rf"public static let {marker}:\s*\[String:\s*String\]\s*=\s*\[(.*?)\n\s*\]", src, re.S)
        if not m:
            continue
        body = m.group(1)
        for km in re.finditer(r'"((?:[^"\\]|\\.)*)"\s*:\s*"((?:[^"\\]|\\.)*)"', body):
            k = json.loads(f'"{km.group(1)}"')
            v = json.loads(f'"{km.group(2)}"')
            tables[label][k] = v
    return tables


def main():
    parser = argparse.ArgumentParser(description="Extract complete Prism i18n JSON catalogs.")
    parser.add_argument("--repo-root", default=None, help="Path to Prism repository root")
    parser.add_argument("--output-dir", default="Resources/Languages", help="Output directory relative to repo root")
    parser.add_argument("--check", action="store_true", help="Exit 1 if Resources/Languages JSON catalogs are out of sync")
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve() if args.repo_root else Path(__file__).resolve().parent.parent
    sources_dirs = [repo_root / "Sources" / "PrismCore", repo_root / "Sources" / "PrismApp"]
    loc_file = repo_root / "Sources" / "PrismCore" / "Storage" / "LocalizationManager.swift"

    tables = extract_static_tables(loc_file)
    en_catalog = {}
    zh_catalog = {}

    # 1. Include all keyed table entries
    for k, en_val in tables["en"].items():
        en_catalog[k] = en_val
        zh_catalog[k] = tables["zh"].get(k, en_val)
    for k, zh_val in tables["zh"].items():
        if k not in zh_catalog:
            zh_catalog[k] = zh_val
        if k not in en_catalog:
            en_catalog[k] = tables["en"].get(k, zh_val)

    # 2. Scan all Swift files for L("zh", "en") and L10n("key", "fallback")
    total_files = 0
    total_bi_calls = 0
    total_interp = 0
    for sdir in sources_dirs:
        if not sdir.exists():
            continue
        for swift_file in sorted(sdir.rglob("*.swift")):
            total_files += 1
            bi_pairs, l10n_keys, interp = extract_from_file(swift_file)
            total_bi_calls += len(bi_pairs)
            total_interp += interp
            for zh_str, en_str in bi_pairs:
                if en_str:
                    en_catalog[en_str] = en_str
                    zh_catalog[en_str] = zh_str
            for key_str, fb_str in l10n_keys:
                if key_str not in en_catalog:
                    en_catalog[key_str] = tables["en"].get(key_str, fb_str)
                if key_str not in zh_catalog:
                    zh_catalog[key_str] = tables["zh"].get(key_str, fb_str)

    version_file = repo_root / "VERSION"
    prism_version = version_file.read_text(encoding="utf-8").strip() if version_file.exists() else "0.9.0"

    # Metadata headers
    en_catalog["meta.languageName"] = "English"
    en_catalog["meta.languageCode"] = "en"
    en_catalog["meta.prismVersion"] = prism_version

    zh_catalog["meta.languageName"] = "简体中文 (Chinese Simplified)"
    zh_catalog["meta.languageCode"] = "zh-Hans"
    zh_catalog["meta.prismVersion"] = prism_version

    out_dir = repo_root / args.output_dir
    en_json = json.dumps(en_catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    zh_json = json.dumps(zh_catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    if args.check:
        en_path = out_dir / "en.json"
        zh_path = out_dir / "zh-Hans.json"
        en_ok = en_path.exists() and en_path.read_text(encoding="utf-8") == en_json
        zh_ok = zh_path.exists() and zh_path.read_text(encoding="utf-8") == zh_json
        if not (en_ok and zh_ok):
            print("[extract_i18n] FAIL: Resources/Languages/{en,zh-Hans}.json is out of sync. Run python3 scripts/extract_i18n.py")
            raise SystemExit(1)
        print(f"[extract_i18n] OK: {len(en_catalog) - 3} translatable entries verified in sync.")
        return

    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "en.json").write_text(en_json, encoding="utf-8")
    (out_dir / "zh-Hans.json").write_text(zh_json, encoding="utf-8")

    print(
        f"[extract_i18n] Scanned {total_files} Swift files: "
        f"{len(en_catalog) - 3} unique translatable entries "
        f"({total_bi_calls} static L() calls, {total_interp} interpolated L() calls noted) -> {out_dir}"
    )


if __name__ == "__main__":
    main()
