# Prism Security & Enterprise Evaluation (1-Page Brief)

This document summarizes Prism's verified security boundaries directly from the `PrismCore` and `PrismApp` codebase (`v0.8.x`) for security teams and enterprise evaluators.

---

## 1. Supply Chain & Runtime Footprint

- **Zero Third-Party SwiftPM Dependencies**: `Package.swift` links exclusively against Apple system frameworks (`AppKit`, `CryptoKit`, `Metal`, `Vision`, `QuickLookThumbnailing`, `AVFoundation`, `ImageCaptureCore`, `sqlite3`). There is no npm, Electron, WebView shell runtime, or third-party Swift dependency graph to audit.
- **Zero Telemetry & Local-First Execution**: Prism contains no analytics SDK, no crash upload daemon, and no account backend. All indexing, thumbnail generation, and file operations run strictly on-device.
- **Safe Destructive Defaults**: Core file deletions and the Native App Uninstaller route exclusively through `FileOperationQueue` (macOS Trash with `⌘Z` undo) and pre-check every target with `lstat` + `CloudGuard.isDatalessOrSymlinkTargetDataless` so iCloud placeholders are never implicitly downloaded.

---

## 2. Addon Isolation (`sandbox-exec` Seatbelt & `WKWebView`)

External Addons run strictly on demand via JSON-over-stdio (`0 MB RAM / 0% CPU` when idle):

- **Fail-Closed Seatbelt Sandbox (`PluginManager.swift`)**: All Addons except `.unrestricted` with `allowNetwork == true` execute inside `/usr/bin/sandbox-exec` profiles (`.readOnly`, `.scopedDirectories`, and `.standardUser` — even when `.standardUser` has `allowNetwork: true` — remain under Seatbelt). Production builds refuse unsandboxed fallback if Seatbelt profile compilation fails.
- **Sensitive Path Denylist**: Sandboxed profiles explicitly deny read/write access to `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/Library/Keychains`, and `~/Library/Application Support/Prism` (re-allowing read-only access only to the executing plugin's own bundle directory). Under `.readOnly`, writes are restricted to `/dev/null` and a per-invocation `0700` `TMPDIR`.
- **Current Scope Limitation (Transparent Disclosure)**: Because macOS Seatbelt `(allow default)` does not block all Mach/LaunchServices IPC, and `.unrestricted` Addons with `allowNetwork: true` run without a Seatbelt profile, administrators and users should still treat third-party Addons as trusted local code.
- **Non-Persistent `WKWebView` Panel Host**: Addon UI panels run in non-persistent `WKWebView` windows (`AddonPanelWindowController` + `AddonPanelSecurityPolicy`), restricting navigation to approved loopback servers or the addon's local directory, blocking outbound subresources with compiled `WKContentRuleList` rules, and enforcing main-frame origin & path containment on `window.prism`.

---

## 3. Cryptographic Vault Architecture (`PrismCryptoVault` & `AddonVaultServer`)

- **Master Key Storage**: `PrismCryptoVault` uses a 256-bit master key stored in the host user's `0600` key file (`~/Library/Application Support/Prism/prism_addon_vault.key`, atomic `O_NOFOLLOW` I/O) or macOS Keychain when Keychain mode is enabled (for example, `clipboardUseKeychainKey` for the Clipboard Vault). Prism does **not** claim kernel-level key storage; the master key lives in user-space Keychain or `0600` host storage.
- **Per-Addon Key Derivation & AEAD (`PRISMENC2`)**: Each Addon receives an isolated subkey derived via **HKDF-SHA256** from the master key and `addonID`, encrypting values with **AES-256-GCM** (`PRISMENC2`) bound with per-key Additional Authenticated Data (AAD). Legacy `PRISMENC1` payloads are rejected by default unless explicitly opted in.
- **Short-Lived Loopback Bearer Token**: During an Addon run, `AddonVaultServer` exposes a scoped `127.0.0.1` HTTP endpoint authenticated by a per-invocation short-lived Bearer token passed strictly via `stdin` JSON (never via process environment variables).

---

## 4. Immutable Staging, Sanitized Export & AI Agent Kill Switch

- **Anti-TOCTOU `.prismaddon` Installation**: `PluginManager.stageAndInspectAddonPackage(at:)` copies the archive into an immutable `0600` staging location (`O_NOFOLLOW`), computes its **SHA-256** digest, inspects declared executables, and displays the digest + risk warning before installing strictly from that verified staged copy.
- **Sanitized Export**: Exporting an Addon strips private runtime data and `PluginData/<addon-id>/vault/` secrets so credentials never leak into shared `.prismaddon` bundles.
- **AI Agent Zero-Idle & Physical Hard Kill Switch**: The optional AI Agent is disabled by default (zero background processes, zero network sockets). Enabling or disabling it uses a physical hard kill switch; API keys are stored encrypted at rest in `ai_agent_config.json` (`0600`) via `PrismCryptoVault`.

---

## 5. Enterprise Roadmap (v1.x) & Commercial Licensing

- **Planned v1.x Enterprise Controls**: Managed Preferences / MDM configuration profiles for organization-wide Addon SHA-256 allowlists, mandatory Seatbelt enforcement, AI Agent policy lock, and structured local audit logs.
- **Licensing & Contact**: Prism is open source under **GPL-3.0-only**. For commercial licensing, proprietary redistribution exceptions, or security inquiries, contact **`nickel9740@gmail.com`** (security reports: subject `[Prism Security] <summary>`).
