---
name: prism-addon-developer
description: Build, test, and package native Addons (Mods) for Prism, a macOS Swift 6 / AppKit file manager. Use whenever the user asks to create, edit, debug, or package a Prism Addon, right-click action, or custom workflow extension.
---

# Prism Addon Developer Skill (Addon Platform v2.3)

You are building an external **Addon (Plugin / Mod)** for **Prism** (`com.nickel9740.prism`), a native macOS Swift 6 / AppKit file manager.
Prism runs Addons **strictly on-demand** via a lightweight **JSON-over-stdio** contract—Addons consume **0 MB RAM / 0% CPU** when idle, render native macOS Sequoia UI automatically via manifest declarations or Prism's built-in `openPanel` native window host (zero Swift compilation required), and never require recompiling Prism.

## 1. Installation Directory & Packaging
- **Install location**: `~/Library/Application Support/Prism/Plugins/<addon-id>/`
- **Shareable package format**: `.prismaddon` (a standard ZIP archive containing the `<addon-id>/` folder with `manifest.json` + executable script/binary).
- Users can install an Addon in Prism via **设置 → Addon 插件中心 → 安装 Addon** (moves the folder directly with zero duplicate copy, or extracts `.prismaddon` / `.zip`).

## 2. Required Directory Structure
```text
<addon-id>/
├── manifest.json       # Required metadata, parameters, i18n, localization, requires & entry point
├── run.py              # Executable entry point (Python 3, Bash, Swift CLI, or compiled binary)
├── locales/            # Optional (v2.3): modular BCP-47 JSON message catalogs (en.json, zh-Hans.json, ...)
└── README.md           # Optional usage notes
```

## 3. `manifest.json` Schema (v2.3 — 100% Backward Compatible)
```json
{
  "id": "com.author.webp-converter",
  "name": "转 WebP",
  "icon": "photo.stack",
  "version": "1.0.0",
  "addonPlatformVersion": "2.3",
  "author": "YourName",
  "description": "将所选图片批量无损/高画质转换为 WebP 格式",
  "kind": "action",
  "executable": "run.py",
  "extensions": ["png", "jpg", "jpeg", "heic"],
  "minPrismVersion": "0.7.55",
  "timeoutSeconds": 300,
  "skipParameterSheetByDefault": false,
  "requires": [
    { "tool": "cwebp", "brew": "webp", "note": "用于高速 WebP 编码" }
  ],
  "parameters": [
    { "key": "quality", "label": "画质 (0-100)", "type": "slider", "defaultValue": "85", "min": 10, "max": 100, "step": 5 },
    { "key": "lossless", "label": "无损压缩", "type": "toggle", "defaultValue": "false" },
    { "key": "preset", "label": "场景预设", "type": "select", "defaultValue": "photo", "options": ["default", "photo", "picture", "drawing"] },
    { "key": "outputDir", "label": "输出目录（留空则输出到原目录）", "type": "folder", "placeholder": "默认与源文件同目录" }
  ],
  "i18n": {
    "en": {
      "name": "To WebP",
      "description": "Convert selected images to WebP in batch",
      "columnTitle": "WebP Info",
      "parameters": {
        "quality": "Quality (0-100)",
        "lossless": "Lossless",
        "preset": "Preset",
        "outputDir": "Output Folder"
      },
      "parameterPlaceholders": {
        "outputDir": "Same folder as source by default"
      }
    }
  },
  "localization": {
    "defaultLocale": "en",
    "localesDir": "locales"
  }
}
```
- `id` (string, required): Unique reverse-DNS or slug identifier.
- `name` (string, required): Short, concise human-readable title shown in Prism's toolbar, right-click menu, and Addon Center. **Never prefix or repeat `"Prism"` in `name` (or `i18n.*.name`)**—target 2–5 Chinese chars or 1–2 short English words so toolbar labels never truncate.
- `icon` (string, strongly recommended): Explicit macOS SF Symbol name (e.g. `"doc.richtext"`, `"photo.stack"`, `"waveform"`, `"internaldrive"`, `"note.text"`, `"film"`) so the Addon has an immediately recognizable toolbar/menu icon instead of falling back to the generic puzzle piece.
- `version` (string, required): SemVer string (`1.0.0`).
- `addonPlatformVersion` (string, optional, recommended in v2.3): Declare the Prism Addon Platform spec version this Addon was authored against (e.g. `"2.3"`); shown compactly in Addon Center alongside the Addon's own version. Omitted manifests are inferred automatically (`2.3` if `localization` / `locales/*.json` exists, `2.1` if `capabilities`/`parameters`/`requires` exists, else `2.0`).
- `author` (string, optional): Author name or handle.
- `description` (string, required): Brief 1-line summary of what the Addon does.
- `kind` (string, required): One of `"action"`, `"preview"`, `"column"`, `"tool"`, or `"device"`.
- `executable` (string, required): Relative path inside the Addon directory. **MUST have `+x` permission (`chmod +x`)** and a valid shebang (e.g. `#!/usr/bin/env python3`).
- `extensions` (array of strings, optional): Lowercase file extensions without leading dots (or `["*"]` / omit for all).
- `timeoutSeconds` (number, optional): Execution timeout in seconds (default `30`, clamped `5...3600`).
- `requires` (array, optional): External CLI dependencies auto-checked by Prism's Addon Center (supports either plain strings `["ffmpeg", "exiftool"]` or objects `{"tool": "cwebp", "brew": "webp", "note": "..."}`). Prism displays status badges and a 1-click `brew install ...` copy button when missing.
- `parameters` (array, optional, for `kind: "action"`): Declarative UI parameter form auto-rendered as a native macOS Sequoia sheet before execution (remembers last-used values per Addon). Supported `type` values: `"text"`, `"number"`, `"slider"`, `"toggle"`, `"select"`, `"file"`, `"folder"`.
- `skipParameterSheetByDefault` (boolean, optional, for `kind: "action"` with `parameters`): When `true`, normal invocation runs immediately using saved or default parameter values without popping the sheet; users can hold **Option (⌥)** while clicking to open the parameter sheet on demand (or Prism auto-opens it if required parameter validation fails).
- `columnTitle` / `columnWidth` (optional, for `kind: "column"`): Column header title and default width (`64...420`).
- `i18n` (object, optional): Lightweight per-language overrides keyed by language code (e.g. `"en"`, `"zh-Hans"`), supporting optional `name`, `description`, `columnTitle`, `parameters` (`{"key": "Localized Label"}`), and `parameterPlaceholders`. Unspecified keys fall back to top-level fields automatically.

## 4. Runtime Protocols

### A. `kind: "action"` — Parameters + Streaming NDJSON Progress + Cancel
1. Prism writes a UTF-8 JSON object to **stdin** (including Prism's active `language`/`locale` and a scoped `callback` token for standalone native GUI Addons):
   ```json
   {
     "cwd": "/Users/username/Desktop",
     "selected": ["/Users/username/Desktop/photo1.png", "/Users/username/Desktop/photo2.jpg"],
     "parameters": { "quality": "85", "lossless": "false", "preset": "photo", "outputDir": "" },
     "language": "zh-Hans",
     "locale": "zh-Hans",
     "callback": { "notificationName": "com.nickel9740.prism.addonCallback", "token": "<64-hex-token>" },
     "permission": { "level": "standardUser", "allowedDirectories": [], "allowNetwork": false, "allowCreateAddons": false }
   }
   ```
2. **(Optional) Streaming progress**: During long-running jobs, print one JSON object per line to **stdout** with `flush=True` to update Prism's native bottom status bar progress pill (which includes a live **Cancel** button sending `SIGTERM` to your process group):
   ```json
   {"progress": 0.5, "message": "正在转换第 1/2 张图片…"}
   ```
3. **Final result**: Print the final JSON object on stdout:
   ```json
   {"ok": true, "message": "已成功转换 2 张图片", "refresh": true}
   ```
4. **(Optional) Native GUI Callback (`DistributedNotificationCenter`)**: Standalone native AppKit/Swift Addons (that do not use `openPanel`) can post a `DistributedNotificationCenter` notification to `stdin.callback.notificationName` with `userInfo: {"token": stdin.callback.token, "action": "refresh" | "toast" | "reveal", "message": "...", "path": "/abs/path"}` to refresh Prism's pane, show a status toast, or reveal an exported file (strictly scoped by `token` and `AddonPanelSecurityPolicy`).

### B. `kind: "preview"` — Native Right-Pane Custom Preview (Zero WebView)
Triggered on-demand when the user selects a file whose extension matches `extensions` (strictly skipped for dataless iCloud placeholders, 8s max timeout, LRU cached):
- **stdin**: `{"cwd": "...", "path": "/abs/file.ext", "selected": ["/abs/file.ext"], "language": "zh-Hans", "locale": "zh-Hans", "dataDir": "...", "previewTmpDir": "...", "permission": {...}}`
- **stdout**:
  ```json
  {
    "title": "3D 模型检视 (GLB)",
    "metadata": [["顶点数", "24,810"], ["材质数", "4"], ["动画轨", "2"]],
    "text": "包含骨骼权重与 PBR 纹理，无损坏网格。",
    "imagePath": "<PRISM_PREVIEW_TMPDIR>/preview.png"
  }
  ```
  `imagePath` is optional. Write dynamically generated preview images into `os.environ["PRISM_PREVIEW_TMPDIR"]` (a per-invocation Seatbelt-writable temp dir auto-cleaned after Prism decodes the image) or `os.environ["PRISM_ADDON_DATA_DIR"]` (for non-`readOnly` plugins), or reference bundled static assets inside the Addon's own directory; arbitrary `/tmp` or host paths are rejected.

### C. `kind: "column"` — Batched Custom List Column
Registered dynamically in Prism's Column Picker (`插件扩展` category). **Never invoked until the user explicitly enables that column**, and ALWAYS invoked in **batches** (up to 200 non-dataless paths per call, LRU cached):
- **stdin**: `{"cwd": "...", "paths": ["/abs/a.png", "/abs/b.png"], "selected": [...], "language": "zh-Hans", "locale": "zh-Hans", "permission": {...}}`
- **stdout**:
  ```json
  {"values": {"/abs/a.png": "512×512 · 12KB", "/abs/b.png": "1024×768 · 48KB"}}
  ```

### D. Built-in Native Panel Host Slot (`openPanel`) & `window.prism` JS Bridge
For rich interactive editors, viewers, or studios (e.g. notebook viewers, 3D inspectors, batch visual tools), any `kind: "action"` Addon can ask Prism itself to open a native macOS Sequoia `NSWindow` + `WKWebView` panel—**no need to compile your own Swift/AppKit wrapper binary** (Edit shortcuts like ⌘C/⌘V/⌘Z work automatically):
- Return an `"openPanel"` object inside your final stdout JSON:
  ```json
  {
    "ok": true,
    "message": "已打开互动面板",
    "refresh": false,
    "openPanel": {
      "title": "My Studio",
      "url": "<loopback HTTP URL on 127.0.0.1:<port> or localhost:<port>>",
      "width": 1180,
      "height": 780,
      "pid": 12345
    }
  }
  ```
- **Two supported targets** (strictly sandboxed to local content; remote web URLs are rejected):
  1. **`url`**: Local loopback HTTP address on `127.0.0.1:<port>` or `localhost:<port>`. Spawn your local Python/Node server detached in the background (`start_new_session=True`, `stdout/stderr=DEVNULL`), pass its `pid` in `"openPanel"`, and exit `run.py` immediately so Prism never blocks. When the user closes the panel window, Prism automatically sends `SIGTERM` to `pid` (0 MB idle).
  2. **`htmlPath`**: Relative path to a static HTML file inside your Addon directory (e.g. `"ui/index.html"`). Prism loads it with read access scoped strictly to your Addon directory.
- **Automatic `window.prism` JS Bridge** (injected at document start):
  - `window.prism.getContext()` → `{ cwd, selected, theme: "dark"|"light", language: "zh-Hans"|"en", locale, pluginId, pluginName }`
  - `window.prism.getAvailableLocales()` → sorted array of BCP-47 locale codes discovered in the Addon's `locales/*.json` directory (v2.3)
  - `window.prism.getLocaleMessages(locale?)` → resolved flat `{ key: message }` dictionary for `locale` (or active `ctx.locale` with fallback to language prefix and `defaultLocale`) (v2.3)
  - `window.prism.onLanguageChange((detail) => ...)` → live callback whenever the user switches Prism's language (`detail = { language, locale }`; also dispatches a `prism-language-change` `CustomEvent` on `window`)
  - `window.prism.refresh()` → immediately refreshes the active Prism file pane after saving/exporting
  - `window.prism.reveal(path)` → reveals a newly created/exported file in Prism or the system file browser
  - `window.prism.toast(message)` → shows a status message in Prism's bottom status bar

### E. Composite Addons (`capabilities`) & Extension/Kind Rules
- **Composite Addons (1 `.prismaddon` → multiple native slots)**: Keep `"kind": "action"` for compatibility and add an optional `"capabilities"` object to expose `preview` and `column` from the same package:
  ```json
  "capabilities": { "action": "run.py", "preview": "preview.py", "column": "column.py" }
  ```
- **`extensions` & selection rules**: Lowercase without leading dots (e.g. `["one", "pdf"]`). Omit or use `["*"]` to match all files and directories. When triggered on a directory or empty selection, `cwd` is the active folder and `selected` contains the right-clicked folder/files (or `[]` when triggered on blank space).
- **`kind: "tool"` / `"device"`**: Reserved for CLI tool bridges and external device adapters managed inside Settings → Addon Center; everyday user workflows should use `"action"`, `"preview"`, `"column"`, or a composite `"capabilities"` manifest.
- **Package installation UX**: `.prismaddon` packages automatically display Prism's native folded-corner plugin icon in Prism and macOS, and users can double-click or right-click → 「安装此 Prism 插件…」 to install or in-place upgrade (preserving saved parameters).

## 5. Engineering Rules & Guardrails
- **Concise Naming & Recognizable Icon (Required)**: Never include `"Prism"` in `name` or `i18n.*.name`; keep names concise (2–5 Chinese chars / 1–2 short English words) and always provide a clear domain-specific macOS SF Symbol in `manifest.json`'s `"icon"` field.
- **Bilingual (ZH/EN) & Theme Adaptation (Required — Do NOT Build Your Own Language Switcher)**: Prism natively supports live Simplified Chinese (`zh-Hans`) and English (`en`) switching as well as Light/Dark appearance, and automatically passes the active language to every Addon. Therefore, **do NOT build a redundant manual language-switcher button or dropdown inside your Addon**—simply follow Prism's active language:
  1. Provide `i18n` overrides in `manifest.json` (at minimum `"en"` if top-level fields are Chinese, or `"zh-Hans"` if top-level fields are English) covering `name`, `description`, `columnTitle`, and `parameters`.
  2. Read `payload.get("language", "zh-Hans")` in `action` / `preview` / `column` scripts (branching on `lang.startswith("en")` vs Chinese) to localize progress messages, final status messages, preview metadata labels, and column values—never guess from `UserDefaults` or hardcode a single language. When your Addon ships a `locales/` directory (v2.3), Prism automatically injects `payload["localization"] = { "appLocale", "defaultLocale", "availableLocales", "messages" }` into `stdin` so scripts can read pre-resolved strings directly with zero file I/O.
  3. In `openPanel` web UIs, read `window.prism.getContext().language` and `window.prism.getContext().theme` on startup (and `window.prism.getLocaleMessages()` / `window.prism.getAvailableLocales()` when using `locales/*.json`), and subscribe via `window.prism.onLanguageChange(({ language }) => ...)` so all UI labels, tooltips, and Light/Dark colors follow Prism live without any manual switcher.
- **Modular `locales/` Validation & Integrity Verification (v2.3)**:
  - Keep each `locales/<bcp47>.json` a flat `{ "key": "value" }` UTF-8 JSON object (`<= 512 KB`, no symlinks). Run `python3 scripts/validate_locales.py <addon-dir>` to verify key parity, `{placeholder}` consistency, and BCP-47 filenames before packaging.
  - Upon installation, Prism records a deterministic SHA-256 digest of the Addon directory and verifies either a valid Apple code signature (`SecStaticCodeCheckValidity`) or the installed digest in **Settings → Addon Center** (flagging unexpected on-disk modifications).
- **Native macOS Panel Layout & UX Craft (Required for `openPanel` & Custom GUIs)**:
  - **Collapsible Sidebars & Inspectors**: Any left sidebar, outline tree, or right inspector panel **must** provide a clear 1-click collapse/expand toggle button (ideally bound to `⌘\` or `⌥⌘S`), smoothly letting the main canvas expand to fill the freed space and persisting collapsed state in `localStorage`.
  - **Responsive & Compact-Window Safe**: Keep top toolbars clean and single-row, collapse or wrap secondary controls gracefully on narrow windows, and give multi-pane layouts independent scroll containers so toolbars never scroll away.
  - **macOS Native Feel**: Use system typography (`-apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif`), subtle hairline dividers, comfortable hit targets (`>= 28–32px`), clear loading/empty/error states, and standard shortcuts (`⌘F` search, `⌘S` save, `Esc` dismiss).
- **Mandatory Code vs. Data Separation (STRICT SECURITY RULE)**:
  - Treat your Addon's install folder (`Plugins/<addon-id>/`) as **strictly read-only code**. **NEVER** write user data, configs, caches, databases, models, `.venv`, or secrets into `Plugins/<addon-id>/`.
  - Store **ALL** persistent data, caches, models, and state inside your isolated per-addon data directory provided by Prism via `os.environ["PRISM_ADDON_DATA_DIR"]` (also passed as `payload["dataDir"]`, pointing to `~/Library/Application Support/Prism/PluginData/<addon-id>/`, `0700` permissions).
  - Prism sets `PYTHONDONTWRITEBYTECODE=1` automatically and enforces Seatbelt isolation so your Addon can only access its own `PluginData/<addon-id>/` (never other Addons' data or Prism's master keys).
  - When exporting an Addon to `.prismaddon`, Prism automatically sanitizes the archive by stripping all symlinks, `__pycache__`, `.venv`, `models`, `*.pyc`, `*.npz`, `*.db`, `*.sqlite*`, `.env*`, `*.key`, `config.json`, `reference_fingerprints.json`, and any patterns listed in an optional `.prismignore` file.
- **Prism Encrypted Vault API (For Secrets, Tokens & Sensitive Data)**:
  - Never store API keys, OAuth tokens, passwords, or private user secrets in plaintext JSON.
  - Prism exposes a scoped loopback AES-256-GCM Vault server (`PRISMENC2` + per-addon HKDF-SHA256 subkey + per-key AAD, `0600` atomic storage in `PluginData/<addon-id>/vault/`) via `payload["vault"] = {"url", "token"}` (base URL is also injected as `PRISM_VAULT_URL`; the Bearer token is passed strictly via stdin JSON and never via process environment variables):
    - `POST <vault.url>/v1/vault/seal` — `{"name": "api_key", "plaintext": "..."}` (or `"base64": "..."`; `name` must match `^[A-Za-z0-9._-]{1,64}$`, max 1 MiB)
    - `POST <vault.url>/v1/vault/unseal` — `{"name": "api_key"}` → `{"ok": true, "plaintext": "...", "base64": "..."}`
    - `GET <vault.url>/v1/vault/list` → `{"ok": true, "names": [...]}`
    - `POST <vault.url>/v1/vault/delete` — `{"name": "api_key"}`
    - Always send header `Authorization: Bearer <payload["vault"]["token"]>`. Addons never see Prism's master key and cannot decrypt another Addon's secrets.
- **Trademark-Safe Naming**: Never name a community Addon literally after a third-party trademarked product; use descriptive compatibility titles (e.g. `".one Notebook Viewer"` or `"PDF Studio"`).
- **Never block on interactive stdin** (`input()`, `read -p`) — use manifest `parameters` instead.
- **Resolve Homebrew tools explicitly**: Prepend `/opt/homebrew/bin:/usr/local/bin` to `PATH` inside your script.
- **Non-destructive by default**: Never hard-delete user files (`rm -rf`); write to a new filename or move to Trash.
- **Pure JSON / NDJSON on stdout**: Print debug logs to `sys.stderr`, never `stdout`.

## 6. Starter Python 3 Template (`run.py` with Bilingual Output, Parameters & Streaming Progress)
```python
#!/usr/bin/env python3
import json
import os
import sys

os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "")

def emit_progress(ratio: float, message: str):
    print(json.dumps({"progress": max(0.0, min(1.0, ratio)), "message": message}, ensure_ascii=False), flush=True)

def main():
    try:
        payload = json.load(sys.stdin)
        cwd = payload.get("cwd", "")
        selected = payload.get("selected", [])
        params = payload.get("parameters", {})
        is_en = str(payload.get("language", "zh-Hans")).lower().startswith("en")
        if not selected:
            msg = "No files selected" if is_en else "未选中任何文件"
            print(json.dumps({"ok": False, "message": msg, "refresh": False}, ensure_ascii=False))
            return

        total = len(selected)
        for idx, path in enumerate(selected, 1):
            label = f"Processing ({idx}/{total}): {os.path.basename(path)}" if is_en else f"正在处理 ({idx}/{total}): {os.path.basename(path)}"
            emit_progress(idx / total, label)
            # TODO: Implement your custom file logic using `params`

        done_msg = (
            f"Processed {total} item(s) in {os.path.basename(cwd)}"
            if is_en else
            f"已在 {os.path.basename(cwd)} 处理 {total} 个项目"
        )
        print(json.dumps({
            "ok": True,
            "message": done_msg,
            "refresh": True
        }, ensure_ascii=False), flush=True)
    except Exception as e:
        print(json.dumps({"ok": False, "message": str(e), "refresh": False}, ensure_ascii=False), flush=True)
        sys.exit(1)

if __name__ == "__main__":
    main()
```

## 7. Local Testing & Packaging Checklist
Before handing the Addon back to the user:
1. Run `chmod +x <addon-id>/<executable>` (and every script listed in `capabilities`).
2. Smoke-test **both Chinese and English** from terminal:
   ```bash
   echo '{"cwd":"/tmp","selected":["/tmp/test.txt"],"parameters":{},"language":"zh-Hans"}' | ./<addon-id>/run.py
   echo '{"cwd":"/tmp","selected":["/tmp/test.txt"],"parameters":{},"language":"en"}' | ./<addon-id>/run.py
   ```
   Verify stdout is valid JSON/NDJSON ending with `"ok"`, `"message"`, and `"refresh"`.
3. Package for sharing (optional):
   ```bash
   ditto -c -k --sequesterRsrc --keepParent <addon-id> <addon-id>.prismaddon
   ```
4. If using modular `locales/*.json`, run `python3 scripts/validate_locales.py <addon-id>` and verify exit code `0`.
5. Tell the user they can install the folder or `.prismaddon` directly in **Prism → 设置 → Addon 插件中心 → 安装 Addon**.