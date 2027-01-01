# Prism

<p align="center">
  <img src="AppIcon.png" width="144" alt="Prism Icon" />
</p>

<p align="center">
  <img src=".github/badges/platform.svg" alt="Platform: macOS 15.0+" />
  <img src=".github/badges/language.svg" alt="Language: Swift 6 / AppKit" />
  <img src=".github/badges/license.svg" alt="License: GPL-3.0" />
  <img src=".github/badges/size.svg" alt="App Size: 25.8 MB" />
  <a href="https://afdian.com/a/NickeL9740"><img src=".github/badges/sponsor.svg" alt="Sponsor: Afdian" /></a>
</p>

<p align="center">
  <strong>English</strong> | <a href="README_zh.md">简体中文</a>
</p>

**Prism** (`com.nickel9740.prism`, **v0.9.0**) is a pure native **Swift 6 / AppKit** file manager for macOS 15+ (Sequoia) with **zero third-party SwiftPM dependencies**, Metal GPU acceleration, native Remote VFS & Cloud Storage (SMB/NFS/AFP/SFTP/WebDAV/FTP/FTPS/S3), editable ZIP/7Z archives, built-in syntax code editor, Storage Center, PDF Studio, App Uninstaller v2, and a zero-idle Addon Platform v2.3.

---

## Requirements & Installation

- **OS**: macOS 15.0 (Sequoia) or later
- **Architecture**: Prebuilt Apple Silicon (`arm64`) releases on [PrismFileExplorer](https://github.com/NickeL9740/PrismFileExplorer) (see the **Releases** sidebar); Intel (`x86_64`) Macs can build directly from source via SwiftPM
- **Toolchain (from source)**: Swift 6.0+ / Xcode Command Line Tools (zero external SwiftPM packages)

### First Launch Note (Unnotarized Open-Source Build)

Prebuilt community releases are currently ad-hoc signed while Apple Developer Notarization funding is pending. If macOS Gatekeeper blocks the first launch after copying `Prism.app` into `/Applications`, clear the quarantine attribute once in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Prism.app
```

---

## Honest Capability Matrix

| Area | Status | Notes |
| --- | :---: | --- |
| Dual-pane, tabs, List / Grid / Miller Columns / Gallery views | ✅ | Pure AppKit with Metal-accelerated thumbnails & smooth scrolling |
| Smart Address Bar (`~`, quotes, `file://`, Terminal escapes, relative paths) | ✅ | Pure `PathNavigationResolver` + Return race guard |
| One-Click Presentation / Showcase Privacy Mode (`⌃⌥⌘P`) & Path Privacy Masking | ✅ | Display-only visual redaction; zero disk mutation, instant toggle |
| Storage Center (Disk Usage Treemap / Smart Dedupe / Growth Radar) | ✅ | 8-thread pure C `getattrlistbulk` engine (`PrismFastScan`, APFS `/System/Volumes/Data` Firmlink double-count fix), native CoreGraphics Cushion Treemap (WizTree split view + Space Quick Look + extension highlight), 3-tab shared session scan cache (250k-file soft cap) |
| Built-In PDF Studio (`PrismPDFStudio`) | ✅ | Zero-dependency native PDF viewer, annotations, handwritten signatures, offline Vision OCR & page management; pinned in Open With, Preview pane shortcut & optional double-click default |
| Native Safe App Uninstaller v2 (Trash undo `⌘Z` via `FileOperationQueue`) | ✅ | Recursive subfolder & symlink `.app` discovery, deep embedded XPC/PlugIns/Entitlements App Groups profiling, 2nd-level vendor dir & UUID container lookup, cross-app shared component protection, `/Library/*` read-only reveal, `CloudGuard` & never `rm -rf` |
| iCloud Dataless Protection (`CloudGuard` `SF_DATALESS` guard) | ✅ | Prevents accidental iCloud downloads during browsing, hashing, previews & merges |
| Full iCloud Download Progress / Sync Status Badges | 🚧 | Planned enhancement beyond dataless placeholder detection |
| SMB / NFS / AFP Network Shares & `⌘K` Server Center | ✅ | Zero-stall `statfs` fast-path (`NetworkVolumeGuard`), anti-Error -36 AppleDouble clean transfers, native `NetFS.framework` async mount & macOS Keychain credential isolation |
| Native Remote VFS & Cloud Storage (SFTP / WebDAV / FTP·FTPS / S3·R2·B2·MinIO) | ✅ | Dual-pane remote browsing, drag-and-drop & copy/paste, atomic temp-file downloads with collision guard, pure Swift CryptoKit AWS SigV4, SSH TOFU verification & retry transfer queue |
| Time Machine Read-Only Snapshot Enumeration | ✅ | Browse & inspect Time Machine backup snapshots read-only |
| iOS Photo / Media & Android File Export | ✅ | On-demand ImageCaptureCore / `adb` / `idevice*` / `ifuse` tooling |
| Full Encrypted iPhone Backup / Restore | ❌ | Out of scope — use macOS built-in Finder/Apple Devices backup |
| Editable ZIP / 7Z Archives & Built-In Zero-Resident Syntax Code Editor | ✅ | Atomic temp-copy archive edits with auto-rollback on error; IME-safe syntax-highlighted code editor with remote `⌘S` atomic write-back, binary guard & >2 MB plain-text fallback |
| Built-in Git panel, Terminal drawer & Archive viewer | ✅ | Zero-idle until opened; subprocesses invoked via explicit argument arrays |
| Encrypted Clipboard Vault (`AES-256-GCM`) & Drop Shelf | ✅ | `0600` atomic storage (`PRISMCB3`), optional macOS Keychain key |
| Zero-Idle Addon Platform v2.3 + 4-Column 9-Dot Launcher | ✅ | JSON-over-stdio, Seatbelt `sandbox-exec`, scoped `PRISMENC2` Vault, modular `locales/*.json` + health check, `addonPlatformVersion` badge, friendly `.prismaddon` export names & SHA-256/code-signature integrity verification |
| Optional AI Agent Harness | ✅ | Disabled by default (0 MB / 0% CPU when off), physical hard kill switch, encrypted API key |
| Built-in 5 Languages (`zh-Hans`, `en`, `fr`, `es`, `ru`) + external JSON packs | ✅ | All 5 languages 100% synced for v0.9.0 (3,577 translatable entries); automatic system locale detection with English fallback |
| Apple Developer Notarization & in-app auto-updater | 🚧 | Currently manual `xattr` + **Prism → Check for Updates…** (GitHub Releases) |
| Windows / Linux / iOS ports | ❌ | Native macOS AppKit-only by design |
| Cloud accounts, telemetry, or SaaS backend | ❌ | 100% local-first; zero analytics or background phone-home |

---

## Architecture: Built-in Core vs. Zero-Idle Addons

- **Built-in Core (`PrismCore` + `PrismApp` + `PrismFastScan` + `PrismPDFStudio`)**: Core file operations (100% undoable Trash via `FileOperationQueue`), iCloud dataless protection (`CloudGuard`), Network Volume Fast-Path (`NetworkVolumeGuard` + `NetFS`), zero-dependency Remote VFS (SFTP / WebDAV / FTP·FTPS / S3-compatible SigV4 + retry transfer queue), atomic editable ZIP/7Z archives, zero-resident syntax code editor (with remote `⌘S` write-back), dual-pane browsing, 8-thread C Storage Center with native CoreGraphics Cushion Treemap, built-in PDF Studio, Native Safe App Uninstaller v2, Git, Terminal, and Showcase Privacy Mode are compiled natively in Swift/C/AppKit with zero third-party packages.
- **Zero-Idle Addon Platform v2.3 (`examples/hello-addon/`, [`docs/ADDON_DEVELOPER.md`](docs/ADDON_DEVELOPER.md))**: External `.prismaddon` extensions run strictly on demand via JSON-over-stdio (`0 MB RAM / 0% CPU` when idle), isolated by fail-closed macOS Seatbelt (`sandbox-exec`) profiles across `.readOnly`, `.scopedDirectories`, and `.standardUser` tiers, with modular `locales/*.json` i18n, `addonPlatformVersion` tracking, and immutable SHA-256/code-signature integrity verification against TOCTOU attacks.
- **Enterprise & Security Evaluation**: See [`docs/ENTERPRISE.md`](docs/ENTERPRISE.md) and [`SECURITY.md`](SECURITY.md) for the full threat model, Seatbelt boundaries, and cryptographic Vault architecture.

---

## Build, Test & Package from Source

```bash
# 1. Verify bilingual i18n keys (en.json / zh-Hans.json)
python3 scripts/extract_i18n.py --check

# 2. Build Debug + run full PrismTestRunner suite
bash scripts/test_build.sh

# 3. Build Release .app bundle into staging (no /Applications overwrite)
bash scripts/build_app.sh --stage-only

# 4. Sign locally & install to /Applications/Prism.app
bash scripts/build_app.sh --install-only
```

---

## Roadmap

- **v0.9.x**: Apple Developer Notarization (`$99/yr`), signed DMG distribution, expanded Addon SDK templates & community catalog.
- **v1.x**: Enterprise policy profiles (MDM/managed defaults for Addon allowlists, AI Agent hard-lock, and audit logging).

---

## License, Commercial Licensing & Sponsorship

- **Open-Source License**: Licensed under **GPL-3.0-only** (`LICENSE`).
- **Commercial Licensing**: Organizations requiring proprietary/closed-source integration or commercial support exceptions can contact `nickel9740@gmail.com`.
- **Sponsor Prism**: Sponsorships via **[Afdian / 爱发电](https://afdian.com/a/NickeL9740)** (WeChat Pay & Alipay) go **first** toward the Apple Developer Program annual fee (`$99/yr`) for official macOS Notarization, followed by ongoing maintenance. Repository: [github.com/NickeL9740/PrismFileExplorer](https://github.com/NickeL9740/PrismFileExplorer) · Contact: `nickel9740@gmail.com`.
