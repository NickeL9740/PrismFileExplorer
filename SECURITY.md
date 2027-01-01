# Security Policy

## Supported Versions

Security fixes are maintained on the current release line (`0.8.x` / `main`).

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately to the maintainer:
- **Email**: `nickel9740@gmail.com`
- **Subject**: `[Prism Security] <short summary>`

Please include:
1. Affected file(s), component, or CLI integration.
2. Step-by-step reproduction instructions or a minimal proof-of-concept.
3. Expected impact (e.g., command injection, path traversal, sandbox bypass, data loss, crash).

You can expect an initial acknowledgment within 72 hours.

## Security Model Overview

Prism is a desktop file manager with full user-level filesystem capabilities when granted macOS Full Disk Access. Its defense-in-depth boundaries include:

- **Subprocess & CLI Isolation**: External tools (`git`, `ffmpeg`/`ffprobe`, `unzip`/`tar`/`7zz`/`unrar`/`unar`, `adb`, `ifuse`) are invoked via explicit argument arrays without a shell, using option-termination (`--`), `file:` protocol whitelisting on media probes, `O_NOFOLLOW`/lstat symlink checks, and pre-flight path validation. `GitService.runGit` disables `core.fsmonitor`, hooks (when disallowed), `core.attributesFile`, `core.editor`, `core.gitProxy`, and repo-local `filter.*`/`merge.*.driver`/`diff.*` and `core.sshCommand` entries.
- **Seatbelt Sandbox (`sandbox-exec`)**: Addon scripts configured as `.readOnly`, `.scopedDirectories`, or `!allowNetwork` run inside fail-closed macOS Seatbelt profiles (refusing unsandboxed fallback in production) that block reads and writes to `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/Library/Keychains`, and `~/Library/Application Support/Prism` (re-allowing read-only access only to the executing plugin's own directory). Write access under `.readOnly` is restricted to `/dev/null` and a per-invocation `0700` `TMPDIR` scratch directory (preserving canonical `/private/...` realpaths rather than blanket `/tmp` or `/var/folders` grants). Current limitations: `(allow default)` does not block IPC/LaunchServices, and `.standardUser` add-ons with `allowNetwork: true` run without a Seatbelt profile.
- **WebView Addon Sandbox**: Addon panels load on demand in non-persistent `WKWebView` windows (`AddonPanelWindowController` + `AddonPanelSecurityPolicy`) rather than a custom URL scheme handler. Navigation is restricted to approved loopback servers or the addon's local directory (`file://`), outbound subresources are blocked by compiled `WKContentRuleList` rules, `file://` panels inject a restrictive Content Security Policy (including `form-action 'none'`), and the `window.prism` bridge enforces main-frame origin and reveal-path containment checks.
- **Credential & Vault Storage**: `PrismCryptoVault` encrypts secrets with `AES-256-GCM` (`PRISMENC2`, rejecting legacy `PRISMENC1` by default even with `aadContext == nil` unless `allowLegacyV1: true`) and writes sensitive state atomically with `0600` permissions using single-descriptor `O_NOFOLLOW` reads/writes. By default `PrismCryptoVault.shared` uses `useKeychain: false`, storing its 256-bit key in `~/Library/Application Support/Prism/prism_addon_vault.key` (`0600`); AI Agent API keys are encrypted at rest inside `ai_agent_config.json` (`0600`) using this vault rather than plaintext JSON. The Clipboard Vault (`clipboard_vault.prismcb`, pre-created `0600`, `AES-256-GCM` `PRISMCB3` with per-`(entryID, column)` AAD binding and seamless legacy v1/`PRISMCB2` read + background upgrade) optionally supports hosting its encryption key in macOS Keychain when enabled via `clipboardUseKeychainKey`.
