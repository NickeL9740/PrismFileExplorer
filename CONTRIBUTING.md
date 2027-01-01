# Contributing to Prism

Thank you for your interest in contributing to **Prism** (`v0.8.11`).

> **License & Contribution Terms**: Prism is licensed under the **GNU General Public License v3.0 (`GPL-3.0-only`)** (see [`LICENSE`](./LICENSE)). By submitting a pull request or patch to this repository, you agree that your contribution may be distributed under `GPL-3.0-only` as well as any separate commercial license offered by the copyright holder (NickeL9740).

---

## Architecture & Engineering Invariants

1. **Zero External SwiftPM Dependencies**: Do not add third-party SwiftPM packages or C library bindings (such as `libarchive`) to `Package.swift`. Prefer Apple system frameworks (AppKit, Foundation, CryptoKit, Vision, AVFoundation, Metal, SQLite3) and validated system/Homebrew CLIs via `ToolLocator`.
2. **Swift 6 Toolchain in `.swiftLanguageMode(.v5)`**: All changes must compile with **0 warnings** in both Debug and Release configurations.
3. **Concurrency Safety**:
   - Never call `DispatchSemaphore.wait()` on a concurrent `DispatchQueue` (use `OperationQueue(maxConcurrentOperationCount:)` or structured Swift concurrency).
   - Never block the main thread on filesystem enumeration, network I/O, or subprocess execution.
4. **CloudGuard & Filesystem Safety**:
   - Check `CloudGuard.isDatalessOrSymlinkTargetDataless(_:)` before reading file contents, decoding thumbnails/previews, or hashing.
   - Validate all user/archive/remote paths against traversal (`..`) and symlink escapes (`lstat` + `S_IFLNK`).
   - Pass `--` before user-supplied paths/refs in external CLI invocations (`git`, `tar`, `adb`, etc.) and `-protocol_whitelist file -enable_drefs 0` to `ffmpeg`/`ffprobe`.
5. **UI Standards**:
   - All `NSTableView` tables must support clicking column headers to sort ascending/descending.
   - All user-visible strings must use `L("中文", "English")` or `L10n(...)` with matching printf format specifiers.

---

## Local Verification Workflow

Before opening a pull request:

```bash
# 1. Run the isolated Debug test suite (0 warnings, 100% PASS)
bash scripts/test_build.sh

# 2. Verify English locale compatibility
LC_ALL=en_US.UTF-8 bash scripts/test_build.sh

# 3. Verify Release build & bundle staging (0 warnings)
bash scripts/build_app.sh --stage-only
```

### Writing Tests

- Add behavioral and negative-path regression tests in `Sources/PrismTestRunner/main.swift`.
- Never write to real user directories (`~/Desktop`, `~/Library/Application Support/Prism`), real system clipboard, or real Trash during tests; use isolated temporary directories and restore any global state (such as `LocalizationManager`) in `defer` blocks.
- Always bound semaphore waits in tests with explicit timeouts.

---

## Privacy & Cleanliness

Never commit personal paths, local certificate fingerprints, API keys, or unrelated third-party brand names. The automated privacy/hygiene check in `PrismTestRunner` scans the repository for accidental leaks.
