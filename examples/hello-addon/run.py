#!/usr/bin/env python3
"""Minimal bilingual Prism Addon example demonstrating stdin JSON, v2.3 localization, parameters, and NDJSON progress."""

import json
import os
import sys


def emit(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def msg(messages: dict, key: str, fallback: str, **kwargs) -> str:
    template = messages.get(key)
    if not isinstance(template, str) or not template:
        template = fallback
    try:
        return template.format(**kwargs)
    except Exception:
        return fallback.format(**kwargs)


def main() -> int:
    raw = sys.stdin.read().strip()
    payload = json.loads(raw) if raw else {}

    cwd = payload.get("cwd") or os.getcwd()
    selected = payload.get("selected") or []
    params = payload.get("parameters") or {}
    lang = str(payload.get("language") or "en").lower()
    is_zh = lang.startswith("zh")

    loc = payload.get("localization") if isinstance(payload.get("localization"), dict) else {}
    messages = loc.get("messages") if isinstance(loc.get("messages"), dict) else {}

    default_greeting = msg(
        messages,
        "greeting.default",
        "你好，来自示例插件" if is_zh else "Hello from Demo",
    )
    greeting = str(params.get("greeting") or default_greeting)
    raw_hidden = params.get("include_hidden", False)
    include_hidden = raw_hidden if isinstance(raw_hidden, bool) else str(raw_hidden).strip().lower() in ("1", "true", "yes")

    emit({
        "progress": 0.35,
        "message": msg(
            messages,
            "progress.inspecting",
            "正在读取目录信息…" if is_zh else "Inspecting target directory...",
        ),
    })

    item_count = len(selected)
    if item_count == 0 and os.path.isdir(cwd):
        entries = os.listdir(cwd)
        if not include_hidden:
            entries = [name for name in entries if not name.startswith(".")]
        item_count = len(entries)

    emit({
        "progress": 0.9,
        "message": msg(
            messages,
            "progress.summarizing",
            "正在汇总结果…" if is_zh else "Summarizing results...",
        ),
    })

    folder_name = os.path.basename(cwd) or cwd
    message = msg(
        messages,
        "result.summary",
        "{greeting}！当前目录「{folder}」统计到 {count} 项。" if is_zh else "{greeting}! Found {count} item(s) in '{folder}'.",
        greeting=greeting,
        folder=folder_name,
        count=item_count,
    )

    emit({
        "ok": True,
        "message": message,
        "refresh": False,
    })
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
