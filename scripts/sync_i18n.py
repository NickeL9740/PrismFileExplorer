#!/usr/bin/env python3
"""
Lightweight incremental i18n sync tool for Prism Tier-2 bundled languages (fr, es, ru).

Policy:
  - Tier 1 (always live): zh-Hans & en (auto-extracted via scripts/extract_i18n.py)
  - Tier 2 (synced only before `public` GitHub releases): fr, es, ru
  - Tracks Added, Modified (symbolic key English text changed since `public` snapshot),
    and Removed UI keys with zero timestamps and zero runtime overhead.

Usage:
  # Check current delta & validate all Tier-2 packs (default)
  python3 scripts/sync_i18n.py --status

  # Export only added/modified keys to a compact JSON for translation
  python3 scripts/sync_i18n.py --export-delta /tmp/prism_i18n_delta.json

  # Apply translated delta files (and auto-prune removed keys + validate + bump version)
  python3 scripts/sync_i18n.py --apply fr=/tmp/delta_fr.json es=/tmp/delta_es.json ru=/tmp/delta_ru.json

  # If only keys were removed (0 added/modified), prune & bump version directly
  python3 scripts/sync_i18n.py --prune-only
"""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Optional, Set, Tuple

TIER2_LANGS = ("fr", "es", "ru")
META_KEYS = {"meta.languageCode", "meta.languageName", "meta.prismVersion"}


def printf_signature(text: str) -> List[str]:
    """Mirror LocalizationManager.printfFormatSignature(_:) in Swift."""
    sig: List[str] = []
    i = 0
    n = len(text)
    conv_map = {
        "d": "d", "i": "d",
        "u": "u", "o": "u", "x": "u", "X": "u",
        "f": "f", "F": "f", "e": "f", "E": "f", "g": "f", "G": "f", "a": "f", "A": "f",
        "@": "@", "s": "s", "S": "s", "c": "c", "C": "c", "p": "p",
    }
    while i < n:
        if text[i] == "%":
            if i + 1 < n and text[i + 1] == "%":
                i += 2
                continue
            prev_digit = i > 0 and "0" <= text[i - 1] <= "9"
            next_sep = i + 1 >= n or text[i + 1] in " ),."
            if prev_digit and next_sep:
                i += 1
                continue
            i += 1
            pos = ""
            j = i
            while j < n and "0" <= text[j] <= "9":
                j += 1
            if j > i and j < n and text[j] == "$":
                pos = text[i:j + 1]
                i = j + 1
            while i < n and text[i] in "-+ #0'":
                i += 1
            if i < n and text[i] == "*":
                sig.append("*")
                i += 1
            else:
                while i < n and "0" <= text[i] <= "9":
                    i += 1
            if i < n and text[i] == ".":
                i += 1
                if i < n and text[i] == "*":
                    sig.append("*")
                    i += 1
                else:
                    while i < n and "0" <= text[i] <= "9":
                        i += 1
            len_mod = ""
            while i < n and text[i] in "hlqLjzt":
                len_mod += text[i]
                i += 1
            if i < n:
                c = text[i]
                sig.append(pos + len_mod + conv_map.get(c, c))
                i += 1
        else:
            i += 1
    return sig


def load_json(path: Path) -> Dict[str, str]:
    with path.open("r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError(f"{path} must be a JSON object")
    return data


def save_json(path: Path, data: Dict[str, str]) -> None:
    tmp = path.with_suffix(".json.tmp")
    with tmp.open("w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2, sort_keys=True)
        f.write("\n")
    os.replace(tmp, path)


def load_snapshot_en(repo_root: Path, ref: str) -> Optional[Dict[str, str]]:
    """Load baseline en.json from a git ref (default: `public`) to detect modified symbolic keys."""
    try:
        out = subprocess.check_output(
            ["git", "show", f"{ref}:Resources/Languages/en.json"],
            cwd=str(repo_root),
            stderr=subprocess.DEVNULL,
        )
        data = json.loads(out.decode("utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def compute_delta(
    en: Dict[str, str],
    snapshot_en: Optional[Dict[str, str]],
    lang_packs: Dict[str, Dict[str, str]],
) -> Tuple[Dict[str, Set[str]], Set[str], Dict[str, Set[str]], Dict[str, List[Tuple[str, List[str], List[str]]]]]:
    """Return (added_by_lang, modified_symbolic_keys, removed_by_lang, printf_errors_by_lang)."""
    en_content_keys = set(en.keys()) - META_KEYS
    modified_keys: Set[str] = set()
    if snapshot_en:
        for k in en_content_keys:
            if k in snapshot_en and snapshot_en[k] != en[k]:
                modified_keys.add(k)

    added_by_lang: Dict[str, Set[str]] = {}
    removed_by_lang: Dict[str, Set[str]] = {}
    printf_errors: Dict[str, List[Tuple[str, List[str], List[str]]]] = {}

    for lang, pack in lang_packs.items():
        pack_keys = set(pack.keys()) - META_KEYS
        added_by_lang[lang] = en_content_keys - pack_keys
        removed_by_lang[lang] = pack_keys - en_content_keys
        errs: List[Tuple[str, List[str], List[str]]] = []
        for k in en_content_keys & pack_keys:
            s_en = printf_signature(en[k])
            s_cur = printf_signature(pack[k])
            if s_en != s_cur:
                errs.append((k, s_en, s_cur))
        printf_errors[lang] = errs

    return added_by_lang, modified_keys, removed_by_lang, printf_errors


def validate_pack(lang: str, en: Dict[str, str], pack: Dict[str, str]) -> List[str]:
    errors: List[str] = []
    en_keys = set(en.keys())
    pack_keys = set(pack.keys())
    missing = en_keys - pack_keys
    extra = pack_keys - en_keys
    if missing:
        errors.append(f"[{lang}] missing {len(missing)} keys (e.g. {sorted(missing)[:3]})")
    if extra:
        errors.append(f"[{lang}] extra {len(extra)} keys (e.g. {sorted(extra)[:3]})")
    if pack.get("meta.languageCode") != lang:
        errors.append(f"[{lang}] meta.languageCode={pack.get('meta.languageCode')!r}, expected {lang!r}")
    if not pack.get("meta.languageName"):
        errors.append(f"[{lang}] missing meta.languageName")
    for k in en_keys & pack_keys:
        if k in META_KEYS:
            continue
        v = pack[k]
        if not isinstance(v, str) or (len(v) == 0 and len(en[k]) > 0):
            errors.append(f"[{lang}] empty/invalid value for key {k!r}")
            continue
        s_en = printf_signature(en[k])
        s_cur = printf_signature(v)
        if s_en != s_cur:
            errors.append(f"[{lang}] printf mismatch for {k!r}: en={s_en} vs {lang}={s_cur}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Incremental i18n sync for Prism Tier-2 packs (fr, es, ru)")
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parent.parent))
    parser.add_argument("--lang-dir", default="Resources/Languages")
    parser.add_argument("--snapshot-ref", default="public", help="Git ref used to detect modified symbolic keys (default: public)")
    parser.add_argument("--status", action="store_true", help="Show delta summary & validate all Tier-2 packs")
    parser.add_argument("--export-delta", metavar="PATH", help="Export only added/modified keys to JSON")
    parser.add_argument("--apply", nargs="+", metavar="LANG=PATH", help="Apply translated delta JSONs, e.g. fr=/tmp/fr.json es=/tmp/es.json ru=/tmp/ru.json")
    parser.add_argument("--prune-only", action="store_true", help="Prune removed keys and sync meta.prismVersion when 0 keys need translation")
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    lang_dir = Path(args.lang_dir)
    if not lang_dir.is_absolute():
        lang_dir = repo_root / lang_dir

    en = load_json(lang_dir / "en.json")
    zh = load_json(lang_dir / "zh-Hans.json") if (lang_dir / "zh-Hans.json").exists() else {}
    en_ver = en.get("meta.prismVersion", "0.0.0")
    snapshot_en = load_snapshot_en(repo_root, args.snapshot_ref)

    lang_packs: Dict[str, Dict[str, str]] = {}
    for lang in TIER2_LANGS:
        p = lang_dir / f"{lang}.json"
        if not p.exists():
            print(f"[ERROR] Missing Tier-2 language pack: {p}", file=sys.stderr)
            return 1
        lang_packs[lang] = load_json(p)

    added_by_lang, modified_keys, removed_by_lang, printf_errors = compute_delta(en, snapshot_en, lang_packs)

    if args.export_delta:
        all_need_translation = set(modified_keys)
        for s in added_by_lang.values():
            all_need_translation |= s
        total_removed = sum(len(s) for s in removed_by_lang.values())

        if not all_need_translation and total_removed == 0:
            print(f"[sync_i18n] All Tier-2 packs ({', '.join(TIER2_LANGS)}) are 100% synced with en.json (v{en_ver}). No delta to export.")
            return 0

        entries = {}
        for k in sorted(all_need_translation):
            missing_in = [lang for lang in TIER2_LANGS if k in added_by_lang[lang] or k in modified_keys]
            reason = "modified" if k in modified_keys else "added"
            entries[k] = {
                "en": en[k],
                "zh-Hans": zh.get(k, ""),
                "reason": reason,
                "targetLanguages": missing_in,
            }

        payload = {
            "meta": {
                "prismVersion": en_ver,
                "snapshotRef": args.snapshot_ref if snapshot_en else None,
                "languages": list(TIER2_LANGS),
                "keysToTranslate": len(entries),
                "removedByLang": {lang: len(removed_by_lang[lang]) for lang in TIER2_LANGS},
            },
            "entries": entries,
        }
        out_path = Path(args.export_delta)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        with out_path.open("w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
            f.write("\n")
        print(f"[sync_i18n] Exported {len(entries)} keys to {out_path} (removed: { {l: len(removed_by_lang[l]) for l in TIER2_LANGS} })")
        return 0

    if args.apply or args.prune_only:
        deltas: Dict[str, Dict[str, str]] = {}
        for spec in (args.apply or []):
            if "=" not in spec:
                print(f"[ERROR] Invalid --apply spec {spec!r}; expected LANG=PATH", file=sys.stderr)
                return 1
            lang, path_str = spec.split("=", 1)
            if lang not in TIER2_LANGS:
                print(f"[ERROR] Unsupported Tier-2 language {lang!r}; expected one of {TIER2_LANGS}", file=sys.stderr)
                return 1
            raw = load_json(Path(path_str))
            # Support either flat {"key": "translated"} or {"entries": {"key": "translated"}}
            if "entries" in raw and isinstance(raw["entries"], dict):
                deltas[lang] = raw["entries"]
            else:
                deltas[lang] = raw

        en_keys = set(en.keys())
        updated_packs: Dict[str, Dict[str, str]] = {}
        all_errors: List[str] = []

        for lang in TIER2_LANGS:
            pack = dict(lang_packs[lang])
            # 1. Merge translated delta
            for k, v in deltas.get(lang, {}).items():
                if k in en_keys and k not in META_KEYS:
                    pack[k] = v
            # 2. Prune removed keys
            for k in list(pack.keys()):
                if k not in en_keys:
                    del pack[k]
            # 3. Sync version metadata
            pack["meta.prismVersion"] = en_ver
            errs = validate_pack(lang, en, pack)
            all_errors.extend(errs)
            updated_packs[lang] = pack

        if all_errors:
            print("[sync_i18n] Validation FAILED; no files were modified:", file=sys.stderr)
            for e in all_errors[:20]:
                print(f"  - {e}", file=sys.stderr)
            return 1

        for lang, pack in updated_packs.items():
            save_json(lang_dir / f"{lang}.json", pack)
            print(f"[sync_i18n] Updated {lang}.json -> v{en_ver} ({len(pack)} keys, pruned {len(removed_by_lang[lang])}, applied {len(deltas.get(lang, {}))})")
        return 0

    # Default: --status
    print(f"[sync_i18n] Base en.json: v{en_ver} ({len(en)} keys) | Snapshot ref: {args.snapshot_ref} ({'found' if snapshot_en else 'not found'})")
    print(f"[sync_i18n] Modified symbolic keys since {args.snapshot_ref}: {len(modified_keys)}")
    has_issue = bool(modified_keys)
    for lang in TIER2_LANGS:
        p = lang_packs[lang]
        a, r, pe = len(added_by_lang[lang]), len(removed_by_lang[lang]), len(printf_errors[lang])
        ver = p.get("meta.prismVersion", "?")
        ver_flag = "" if ver == en_ver else f" (outdated: v{ver} != v{en_ver})"
        print(f"  - {lang}.json: {len(p)} keys | +{a} added | -{r} removed | {pe} printf errors{ver_flag}")
        if a or r or pe or ver != en_ver:
            has_issue = True
    return 0 if not has_issue else 2


if __name__ == "__main__":
    sys.exit(main())
