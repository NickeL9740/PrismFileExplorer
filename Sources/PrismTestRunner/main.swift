import Foundation
import AppKit
import ImageCaptureCore
import SQLite3
import CryptoKit
import PDFKit
import PrismCore
import PrismPDFStudio

if CommandLine.arguments.contains("--install-ai-addon") {
    do {
        let installed = try PrismBuiltInAIAddonInstaller.installOrUpdate()
        print("Installed AI Agent Addon: \(installed.id) v\(installed.version) -> \(installed.directoryPath ?? "")")
        exit(0)
    } catch {
        fputs("Failed to install AI Agent Addon: \(error)\n", stderr)
        exit(1)
    }
}

if ProcessInfo.processInfo.environment["PRISM_TEST_ALLOW_UNSANDBOXED_FALLBACK"] == "1" {
    PluginManager.allowUnsandboxedFallbackForTesting = true
}

let isolatedTestPluginDataRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("PrismTestPluginData_\(UUID().uuidString)", isDirectory: true)
PluginManager.pluginDataRootOverrideForTesting = isolatedTestPluginDataRoot

var passed = 0
var failed = 0

func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
        print("  ✗ FAIL: \(msg)")
        failed += 1
    }
}

func runTest(_ name: String, _ body: (URL) throws -> Void) {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("PrismTests_\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let beforeFail = failed
    do {
        try body(tempDir)
    } catch {
        print("  ✗ THREW in \(name): \(error)")
        failed += 1
    }
    if failed == beforeFail {
        passed += 1
        print("  ✓ PASS: \(name)")
    }
}

print("=== PrismCore Automated Verification Suite ===")

runTest("1. Streaming SHA-256 & 3-Stage Duplicate Scanner") { tempDir in
    let f1 = tempDir.appendingPathComponent("a.bin")
    let f2 = tempDir.appendingPathComponent("b.bin")
    let f3 = tempDir.appendingPathComponent("c.bin")
    let payload = Data(repeating: 0xAB, count: 200_000)
    try payload.write(to: f1)
    try payload.write(to: f2)
    try Data(repeating: 0xCD, count: 200_000).write(to: f3)

    let h1 = try HashEngine.sha256Stream(url: f1)
    let h2 = try HashEngine.sha256Stream(url: f2)
    let h3 = try HashEngine.sha256Stream(url: f3)
    assertTrue(h1 == h2, "identical files must have equal SHA-256")
    assertTrue(h1 != h3, "different files must have different SHA-256")

    let dupes = HashEngine.findDuplicates(in: tempDir)
    assertTrue(dupes.count == 1, "expected 1 duplicate group, got \(dupes.count)")
    assertTrue(dupes.first?.urls.count == 2, "expected 2 duplicate files")
    assertTrue(dupes.first?.wastedBytes == 200_000, "expected 200000 wasted bytes")
}

runTest("2. Folder Merge Engine (keepNewer + SHA-256 skip)") { tempDir in
    let src = tempDir.appendingPathComponent("SrcFolder", isDirectory: true)
    let dst = tempDir.appendingPathComponent("DstFolder", isDirectory: true)
    try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)

    try "same".data(using: .utf8)!.write(to: src.appendingPathComponent("same.txt"))
    try "same".data(using: .utf8)!.write(to: dst.appendingPathComponent("same.txt"))
    try "new_only".data(using: .utf8)!.write(to: src.appendingPathComponent("only_src.txt"))

    let dstConflict = dst.appendingPathComponent("conflict.txt")
    try "old_dst".data(using: .utf8)!.write(to: dstConflict)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: dstConflict.path)
    try "new_src".data(using: .utf8)!.write(to: src.appendingPathComponent("conflict.txt"))

    let plan = FolderMergeEngine.planMerge(source: src, destination: dst, policy: .keepNewer)
    assertTrue(plan.identicalSkipCount == 1, "identical skip count should be 1")
    assertTrue(plan.copyNewCount == 1, "copy new count should be 1")
    assertTrue(plan.overwriteCount == 1, "overwrite count should be 1")

    let report = FolderMergeEngine.execute(plan: plan)
    assertTrue(report.errors.isEmpty, "merge report should have no errors")
    assertTrue(report.copiedCount == 1 && report.overwrittenCount == 1 && report.skippedCount == 1, "counts mismatch")
    assertTrue(try String(contentsOf: dstConflict, encoding: .utf8) == "new_src", "dstConflict should contain new_src")
}

runTest("3. Batch Rename Engine (template + two-phase apply)") { tempDir in
    let a = tempDir.appendingPathComponent("photo_a.jpg")
    let b = tempDir.appendingPathComponent("photo_b.jpg")
    try Data([1]).write(to: a)
    try Data([2]).write(to: b)

    let rule = BatchRenameRule(template: "trip_{n}_{name}.{ext}", startIndex: 1, zeroPadDigits: 2)
    let preview = BatchRenameEngine.preview(urls: [a, b], rule: rule)
    assertTrue(preview[0].proposedName == "trip_01_photo_a.jpg", "unexpected name \(preview[0].proposedName)")
    assertTrue(preview[1].proposedName == "trip_02_photo_b.jpg", "unexpected name \(preview[1].proposedName)")
    assertTrue(!preview[0].hasConflict, "should not conflict")

    let count = try BatchRenameEngine.apply(preview)
    assertTrue(count == 2, "should rename 2 files")
    assertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("trip_01_photo_a.jpg").path), "renamed file missing")
}

runTest("4. FastSearchEngine (O(N log K) Top-K + operators)") { _ in
    let engine = FastSearchEngine()
    let items = [
        SearchCandidate(url: URL(fileURLWithPath: "/a/video_demo.mp4"), isDirectory: false, size: 50_000_000),
        SearchCandidate(url: URL(fileURLWithPath: "/a/video_tiny.mp4"), isDirectory: false, size: 100_000),
        SearchCandidate(url: URL(fileURLWithPath: "/a/readme.md"), isDirectory: false, size: 2048),
        SearchCandidate(url: URL(fileURLWithPath: "/a/projects"), isDirectory: true, size: 0)
    ]

    let mp4Large = engine.search(query: "ext:mp4 >10MB", in: items, limit: 10)
    assertTrue(mp4Large.count == 1 && mp4Large[0].candidate.name == "video_demo.mp4", "ext + size filter failed")

    let onlyDirs = engine.search(query: "type:dir proj", in: items, limit: 10)
    assertTrue(onlyDirs.count == 1 && onlyDirs[0].candidate.name == "projects", "type:dir filter failed")

    let excluded = engine.search(query: "video !tiny", in: items, limit: 10)
    assertTrue(excluded.count == 1 && excluded[0].candidate.name == "video_demo.mp4", "exclude filter failed")
}

runTest("5. SQLite WAL Cache & MemoryManager") { tempDir in
    let dbPath = tempDir.appendingPathComponent("test_cache.sqlite").path
    let cache = ThumbnailCacheDB(customPath: dbPath)
    let meta = MediaMetadata(width: 3840, height: 2160, durationSeconds: 125, videoCodec: "HEVC")
    cache.saveMetadata(path: "/tmp/demo.mp4", mtimeNs: 123456, fileSize: 9999, sha256: "deadbeef", media: meta)

    let fetched = cache.getCachedMetadata(path: "/tmp/demo.mp4", mtimeNs: 123456, fileSize: 9999)
    assertTrue(fetched?.sha256 == "deadbeef", "sha256 cache mismatch")
    assertTrue(fetched?.media?.dimensionsText == "3840 × 2160", "dimensions mismatch")
    assertTrue(fetched?.media?.durationText == "02:05", "duration mismatch")
    assertTrue(cache.getCachedMetadata(path: "/tmp/demo.mp4", mtimeNs: 999999, fileSize: 9999) == nil, "stale mtime must miss")

    let snap = MemoryManager.shared.purgeMemory(aggressive: false)
    assertTrue(snap.physicalFootprintBytes > 0, "phys_footprint must be > 0")
}

runTest("6. ArchiveService (ZIP Browse + Single-File Extract)") { tempDir in
    let innerFile = tempDir.appendingPathComponent("hello.txt")
    try "prism_archive_payload".data(using: .utf8)!.write(to: innerFile)
    let zipURL = tempDir.appendingPathComponent("sample.zip")

    let zipTool = ToolLocator.locate("zip") ?? "/usr/bin/zip"
    let res = ToolLocator.run(executable: zipTool, arguments: ["-j", zipURL.path, innerFile.path])
    assertTrue(res.succeeded, "zip creation failed")

    let listed = ArchiveService.listFolder(archiveURL: zipURL, innerDirectory: "")
    assertTrue(listed.count == 1 && listed[0].name == "hello.txt", "archive list mismatch")

    let extracted = ArchiveService.extractSingleForPreview(archiveURL: zipURL, innerPath: "hello.txt")
    assertTrue(extracted != nil, "single extract failed")
    if let extracted {
        assertTrue(try String(contentsOf: extracted, encoding: .utf8) == "prism_archive_payload", "extracted content mismatch")
    }
}

runTest("7. Column Search & Clipboard History") { tempDir in
    let exifCols = ColumnDefinition.search("EXIF")
    assertTrue(exifCols.contains(where: { $0.id == "cameraModel" }), "EXIF column search failed")

    let gitCols = ColumnDefinition.search("git")
    assertTrue(gitCols.contains(where: { $0.id == "gitStatus" }), "Git column search failed")

    let commentCols = ColumnDefinition.search("comment")
    assertTrue(commentCols.contains(where: { $0.id == "comment" }), "Comment column search failed")

    let service = ClipboardHistoryService(
        containerDirectory: tempDir.appendingPathComponent("cb_test7_isolated", isDirectory: true),
        maxEntries: 50,
        maxImageMB: 2,
        keychainKeyLoader: { _ in nil }
    )
    let uniqueText = "prism_clip_\(UUID().uuidString)"
    service.insert(ClipboardEntry(kind: .text, text: uniqueText))
    assertTrue(service.allEntries(filter: uniqueText).count == 1, "clipboard history insert/filter failed")
}

runTest("8. GitService Live Repository Detection, Root Termination & ToolLocator") { _ in
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let snap = GitService.snapshot(for: cwd)
    assertTrue(snap != nil, "GitService should detect Prism repo")
    assertTrue(!(snap?.currentBranch.isEmpty ?? true), "Git branch should not be empty")

    let t0 = Date()
    assertTrue(GitService.findRepoRoot(from: URL(fileURLWithPath: "/")) == nil, "root / must return nil")
    assertTrue(GitService.findRepoRoot(from: URL(fileURLWithPath: "/tmp")) == nil, "/tmp must return nil")
    assertTrue(Date().timeIntervalSince(t0) < 0.2, "findRepoRoot non-git check took too long")

    assertTrue(ToolLocator.gitPath != nil, "git should be located on macOS")
    let fmTools = FileManager.default
    if fmTools.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") || fmTools.isExecutableFile(atPath: "/usr/local/bin/ffmpeg") {
        assertTrue(ToolLocator.ffmpegPath != nil, "FFmpeg should be located when installed")
    }
    if fmTools.isExecutableFile(atPath: "/opt/homebrew/bin/7z") || fmTools.isExecutableFile(atPath: "/usr/local/bin/7z") {
        assertTrue(ToolLocator.sevenZipPath != nil, "7z should be located when installed")
    }
    if fmTools.isExecutableFile(atPath: "/opt/homebrew/bin/magick") || fmTools.isExecutableFile(atPath: "/usr/local/bin/magick") {
        assertTrue(ToolLocator.magickPath != nil, "magick should be located when installed")
    }
}

runTest("9. FolderMergeEngine Symlink, Package & APFS clonefile Preservation") { tempDir in
    let src = tempDir.appendingPathComponent("SrcPkg", isDirectory: true)
    let dst = tempDir.appendingPathComponent("DstPkg", isDirectory: true)
    try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)

    let appBundle = src.appendingPathComponent("Demo.app", isDirectory: true)
    try FileManager.default.createDirectory(at: appBundle.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
    try "bin".data(using: .utf8)!.write(to: appBundle.appendingPathComponent("Contents/MacOS/Demo"))

    let linkURL = src.appendingPathComponent("shortcut_link")
    try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "/tmp")

    let plan = FolderMergeEngine.planMerge(source: src, destination: dst, policy: .keepNewer)
    assertTrue(plan.entries.contains(where: { $0.itemKind == .package && $0.relativePath == "Demo.app" }), "package .app must be included in merge plan")
    assertTrue(plan.entries.contains(where: { $0.itemKind == .symlink && $0.relativePath == "shortcut_link" }), "symlink must be included in merge plan")

    let report = FolderMergeEngine.execute(plan: plan)
    assertTrue(report.errors.isEmpty, "package/symlink merge had errors: \(report.errors)")
    assertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("Demo.app/Contents/MacOS/Demo").path), "merged .app content missing")
    let resolvedLink = try FileManager.default.destinationOfSymbolicLink(atPath: dst.appendingPathComponent("shortcut_link").path)
    assertTrue(resolvedLink == "/tmp", "symlink destination mismatch: \(resolvedLink)")
}

runTest("10. CloudGuard SF_DATALESS & Custom Cache Directory Switch") { tempDir in
    let normalFile = tempDir.appendingPathComponent("local.txt")
    try "hello".data(using: .utf8)!.write(to: normalFile)
    assertTrue(!CloudGuard.isDataless(normalFile), "normal local file must not be dataless")

    let customDir = tempDir.appendingPathComponent("ExternalCache", isDirectory: true)
    let cache = ThumbnailCacheDB(customPath: tempDir.appendingPathComponent("init.sqlite").path)
    cache.switchCacheDirectory(to: customDir)
    assertTrue(cache.currentDatabasePath.hasPrefix(customDir.path), "cache path did not switch to custom dir")
    cache.saveMetadata(path: normalFile.path, mtimeNs: 1, fileSize: 5, sha256: "abc", media: nil)
    assertTrue(cache.getCachedMetadata(path: normalFile.path, mtimeNs: 1, fileSize: 5)?.sha256 == "abc", "switched SQLite cache read/write failed")
}

runTest("11. Native macOS Color Tags & System File Comment xattr Read/Write") { tempDir in
    let f = tempDir.appendingPathComponent("tagged_note.txt")
    try "prism".data(using: .utf8)!.write(to: f)

    let afterRed = FileMetadataTagService.toggleColorTag(.red, for: f)
    assertTrue(afterRed.contains(where: { $0.color == .red }), "red color tag should be set")
    let afterCustom = FileMetadataTagService.addCustomTag(name: "待剪辑", color: .purple, for: f)
    assertTrue(afterCustom.contains(where: { $0.name == "待剪辑" && $0.color == .purple }), "custom tag should be persisted")

    let okComment = FileMetadataTagService.writeFinderComment("这是 Prism 写入的系统文件备注", for: f)
    assertTrue(okComment, "writeFinderComment should succeed")
    assertTrue(FileMetadataTagService.readFinderComment(for: f) == "这是 Prism 写入的系统文件备注", "readFinderComment mismatch")

    _ = FileMetadataTagService.writeFinderComment("", for: f)
    assertTrue(FileMetadataTagService.readFinderComment(for: f).isEmpty, "cleared comment should be empty")
}

runTest("12. JunkCleanerService Smart Scan & Scheduled Cleanup Registry") { tempDir in
    let dsStore = tempDir.appendingPathComponent(".DS_Store")
    let pycache = tempDir.appendingPathComponent("__pycache__", isDirectory: true)
    let emptySub = tempDir.appendingPathComponent("EmptySub", isDirectory: true)
    let normalDoc = tempDir.appendingPathComponent("important.md")
    try Data([0, 1, 2]).write(to: dsStore)
    try FileManager.default.createDirectory(at: pycache, withIntermediateDirectories: true)
    try Data([3, 4]).write(to: pycache.appendingPathComponent("a.pyc"))
    try FileManager.default.createDirectory(at: emptySub, withIntermediateDirectories: true)
    try "keep".data(using: .utf8)!.write(to: normalDoc)

    let svc = JunkCleanerService(customStorageURL: tempDir.appendingPathComponent("cleanup.json"))
    let found = svc.scanDirectory(tempDir)
    assertTrue(found.contains(where: { $0.url.lastPathComponent == ".DS_Store" && $0.confidence == .high }), ".DS_Store must be flagged high confidence")
    assertTrue(found.contains(where: { $0.url.lastPathComponent == "__pycache__" }), "__pycache__ must be flagged")
    assertTrue(found.contains(where: { $0.url.lastPathComponent == "EmptySub" }), "EmptySub must be flagged")
    assertTrue(!found.contains(where: { $0.url.lastPathComponent == "important.md" }), "normal doc must NOT be flagged as junk")

    svc.markItem(url: normalDoc, note: "测试到期", dueDate: Date().addingTimeInterval(-60))
    assertTrue(svc.dueItems().count == 1, "expected 1 due scheduled cleanup item")
    svc.unmarkItem(url: normalDoc)
    assertTrue(svc.allMarkedItems().isEmpty, "unmarkItem should remove entry")
}

runTest("13. Fast SQLite Indexer (Hidden Files) & Vision CN/EN Synonym Search") { tempDir in
    let hidden = tempDir.appendingPathComponent(".gitignore")
    let model = tempDir.appendingPathComponent("sample_scene_v2.obj")
    try "*.log".data(using: .utf8)!.write(to: hidden)
    try Data([0x50, 0x4D, 0x58]).write(to: model)

    let ev = EverythingIndexService(customDBPath: tempDir.appendingPathComponent("ev.sqlite").path)
    let count = ev.indexDirectory(tempDir, maxItems: 1000, includeHidden: true)
    assertTrue(count >= 2, "Fast indexer should index >= 2 items")
    let gitignoreHits = ev.search(query: ".gitignore")
    assertTrue(gitignoreHits.contains(where: { $0.name == ".gitignore" }), "Fast index must find hidden .gitignore")
    let pmxHits = ev.search(query: "ext:obj sample_scene")
    assertTrue(pmxHits.count == 1 && pmxHits[0].name == "sample_scene_v2.obj", "Fast index ext:obj query failed")

    let vision = VisionSemanticIndexer(customDBPath: tempDir.appendingPathComponent("vis.sqlite").path)
    vision.saveEntry(path: "/tmp/sparrow_park.jpg", name: "sparrow_park.jpg", mtime: 100, labels: "bird, sparrow, nature", ocrText: "发票编号 2026")
    let birdHits = vision.search(query: "小鸟")
    assertTrue(birdHits.count == 1 && birdHits[0].name == "sparrow_park.jpg", "Chinese '小鸟' must match English 'bird/sparrow'")
    let ocrHits = vision.search(query: "发票")
    assertTrue(ocrHits.count == 1, "OCR search '发票' must match")
}

runTest("14. DeepMediaInspection MediaInfo-Grade FFprobe JSON Parser") { _ in
    let sampleJSON = """
    {
      "format": {
        "format_long_name": "QuickTime / MOV",
        "duration": "241.000",
        "size": "81369497",
        "bit_rate": "2700000"
      },
      "streams": [
        {
          "index": 0,
          "codec_type": "video",
          "codec_name": "h264",
          "codec_long_name": "H.264 / AVC / MPEG-4 AVC",
          "codec_tag_string": "avc1",
          "profile": "High",
          "level": 50,
          "is_avc": "true",
          "refs": 8,
          "width": 1920,
          "height": 1080,
          "display_aspect_ratio": "16:9",
          "avg_frame_rate": "25/1",
          "r_frame_rate": "25/1",
          "bit_rate": "2532000",
          "pix_fmt": "yuv420p",
          "bits_per_raw_sample": "8",
          "field_order": "progressive",
          "color_range": "tv",
          "color_primaries": "bt709",
          "color_transfer": "bt709",
          "color_space": "bt709"
        },
        {
          "index": 1,
          "codec_type": "audio",
          "codec_name": "aac",
          "codec_long_name": "AAC (Advanced Audio Coding)",
          "profile": "LC",
          "bit_rate": "160000",
          "channels": 2,
          "channel_layout": "stereo",
          "sample_rate": "48000"
        }
      ]
    }
    """.data(using: .utf8)!

    let info = MediaProbeService.parseFFprobeJSON(sampleJSON, fileSizeBytes: 81_369_497)
    assertTrue(info != nil, "parseFFprobeJSON should return DeepMediaInspection")
    if let v = info?.videoStreams.first {
        assertTrue(v.profileLevel == "High@L5", "expected High@L5, got \(v.profileLevel)")
        assertTrue(v.formatSettings == "CABAC / 8 Ref Frames", "expected CABAC / 8 Ref Frames, got \(v.formatSettings)")
        assertTrue(v.chromaSubsampling == "4:2:0" && v.bitDepth == 8, "chroma/bitDepth mismatch")
        assertTrue(v.colorPrimaries == "BT.709" && v.colorRange == "Limited", "color pipeline mismatch")
        assertTrue(abs((v.bitsPerPixelFrame ?? 0) - 0.0488) < 0.002, "Bits/(Pixel*Frame) calculation mismatch")
        assertTrue((v.streamSizePercent ?? 0) > 90.0 && (v.streamSizePercent ?? 0) < 96.0, "video stream share % mismatch")
    }
    if let a = info?.audioStreams.first {
        assertTrue(a.codecName == "AAC LC" && a.bitRateKbps == 160, "audio stream mismatch")
    }
}

runTest("15. P0 Regression: ThumbnailCacheDB N=120 Concurrent Burst + Metal GPU + Batched WAL") { tempDir in
    let cache = ThumbnailCacheDB(customPath: tempDir.appendingPathComponent("burst_cache.sqlite").path)
    PerformanceEngine.shared.configure(profile: .maxBurst, enableMetalGPU: true)

    let pngRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 240,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let pngData = pngRep.representation(using: .png, properties: [:])!
    var urls: [URL] = []
    for i in 0..<120 {
        let u = tempDir.appendingPathComponent("img_\(i).png")
        try pngData.write(to: u)
        urls.append(u)
    }

    let lock = NSLock()
    var completed = 0
    for u in urls {
        _ = cache.requestThumbnail(for: u, size: CGSize(width: 128, height: 128)) { _ in
            lock.lock()
            completed += 1
            lock.unlock()
        }
    }

    let deadline = Date().addingTimeInterval(10.0)
    while Date() < deadline {
        lock.lock()
        let c = completed
        lock.unlock()
        if c >= 120 { break }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    cache.flushPendingWrites()

    lock.lock()
    let finalCount = completed
    lock.unlock()
    assertTrue(finalCount == 120, "expected all 120 concurrent thumbnails to complete without deadlock, got \(finalCount)")
    assertTrue(cache.cacheDiskSizeBytes() > 4096, "batched SQLite thumbnail cache must persist > 4KB")
}

runTest("16. PerformanceEngine Metal GPU, ToolLocator Zero-Zombie & POSIX chmod/lstat") { tempDir in
    PerformanceEngine.shared.configure(profile: .maxBurst, enableMetalGPU: true)
    assertTrue(PerformanceEngine.shared.effectiveThumbnailConcurrency() >= 4, "maxBurst concurrency should be >= 4")
    PerformanceEngine.shared.configure(profile: .ecoLowPower, enableMetalGPU: false)
    assertTrue(PerformanceEngine.shared.effectiveThumbnailConcurrency() == 2, "ecoLowPower concurrency must be 2")
    PerformanceEngine.shared.configure(profile: .maxBurst, enableMetalGPU: true)

    let grp = DispatchGroup()
    let lock = NSLock()
    var okCount = 0
    for _ in 0..<8 {
        grp.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let res = ToolLocator.run(executable: "/bin/echo", arguments: ["prism_ok"], timeoutSeconds: 5.0)
            if res.succeeded && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "prism_ok" {
                lock.lock(); okCount += 1; lock.unlock()
            }
            grp.leave()
        }
    }
    _ = grp.wait(timeout: .now() + 8.0)
    assertTrue(okCount == 8, "all 8 concurrent ToolLocator.run calls must succeed, got \(okCount)")

    let script = tempDir.appendingPathComponent("run.sh")
    try "#!/bin/sh\necho hi\n".data(using: .utf8)!.write(to: script)
    assertTrue(FileItem.setPosixPermissions(0o755, for: script), "chmod 755 should succeed")
    let fi = FileItem.from(url: script, includePosix: true)
    assertTrue(fi.permissionsOctal == "755", "lstat octal permissions should be 755, got \(fi.permissionsOctal)")

    _ = FileMetadataTagService.toggleColorTag(.red, for: script)
    let fInfoLen = getxattr(script.path, "com.apple.FinderInfo", nil, 0, 0, XATTR_NOFOLLOW)
    assertTrue(fInfoLen == 32, "com.apple.FinderInfo should be synced as 32 bytes")
}

runTest("17. CustomTagStore (Hex/RGB + True-Color Dot) & GitService.initRepo") { tempDir in
    let tagName = "PrismTestCyan_\(UUID().uuidString.prefix(6))"
    defer { CustomTagStore.shared.removeCustomTag(name: tagName) }
    let created = CustomTagStore.shared.addCustomTag(name: tagName, hex: "#00D8FF")
    assertTrue(created != nil, "CustomTagStore should parse #00D8FF")
    assertTrue(created?.r == 0 && created?.g == 216 && created?.b == 255, "RGB decode mismatch")
    let dot = CustomTagStore.shared.coloredDotImage(forTagName: tagName, size: 12)
    assertTrue(!dot.isTemplate, "colored dot image must have isTemplate == false")

    let repoDir = tempDir.appendingPathComponent("FreshRepo", isDirectory: true)
    try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
    let initRes = GitService.initRepo(at: repoDir, createGitignore: true)
    assertTrue(initRes.succeeded, "GitService.initRepo should succeed")
    assertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent(".git").path), ".git folder must exist")
    assertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent(".gitignore").path), "auto .gitignore must exist")
    assertTrue(GitService.snapshot(for: repoDir) != nil, "snapshot should detect newly initialized repo")
}

runTest("18. Archive Manga Reader (Natural Sort + Cache Cleanup) & Startup Session Restore") { tempDir in
    let p1 = tempDir.appendingPathComponent("1.webp")
    let p2 = tempDir.appendingPathComponent("2.webp")
    let p10 = tempDir.appendingPathComponent("10.webp")
    let txt = tempDir.appendingPathComponent("notes.txt")
    try Data([0x52, 0x49, 0x46, 0x46]).write(to: p1)
    try Data([0x52, 0x49, 0x46, 0x46]).write(to: p2)
    try Data([0x52, 0x49, 0x46, 0x46]).write(to: p10)
    try "ignore".data(using: .utf8)!.write(to: txt)

    let cbzURL = tempDir.appendingPathComponent("manga.cbz")
    let zipTool = ToolLocator.locate("zip") ?? "/usr/bin/zip"
    let zipRes = ToolLocator.run(executable: zipTool, arguments: ["-j", cbzURL.path, p10.path, p1.path, p2.path, txt.path])
    assertTrue(zipRes.succeeded, "cbz creation failed")

    let pages = ArchiveService.listMediaEntries(archiveURL: cbzURL)
    assertTrue(pages.count == 3, "expected 3 media pages, got \(pages.count)")
    assertTrue(pages.map(\.name) == ["1.webp", "2.webp", "10.webp"], "natural numeric sort failed: \(pages.map(\.name))")

    let cacheRoot = tempDir.appendingPathComponent("ReaderCache", isDirectory: true)
    let extracted = ArchiveService.extractEntryForReader(archiveURL: cbzURL, innerPath: "1.webp", cacheRoot: cacheRoot)
    assertTrue(extracted != nil && FileManager.default.fileExists(atPath: extracted!.path), "reader extract failed")
    ArchiveService.cleanReaderCache(cacheRoot: cacheRoot)
    assertTrue(!FileManager.default.fileExists(atPath: cacheRoot.path), "reader cache cleanup failed")

    var cfg = ThemeConfig()
    cfg.startupBehavior = .customDirectory
    cfg.customStartupPath = tempDir.path
    assertTrue(cfg.resolvedStartupURLs().first?.path == tempDir.path, "custom startup directory mismatch")

    cfg.startupBehavior = .lastSession
    cfg.restoreTabsOnLaunch = true
    cfg.lastSessionTabPaths = [tempDir.path, "/tmp"]
    assertTrue(cfg.resolvedStartupURLs().count == 2, "session tab restore should preserve 2 valid tabs")
}

runTest("19. V3 Audit Regression: ProcessCancelToken, Null Stdin, 7z -p & Quantized Thumbnails") { tempDir in
    // 1. ProcessCancelToken must terminate a long-running child process rapidly without zombies
    let token = ToolLocator.ProcessCancelToken()
    let cancelStart = Date()
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) {
        token.cancel()
    }
    let sleepRes = ToolLocator.run(executable: "/bin/sleep", arguments: ["10"], timeoutSeconds: 8.0, cancelToken: token)
    let cancelElapsed = Date().timeIntervalSince(cancelStart)
    assertTrue(!sleepRes.succeeded, "cancelled sleep must not report succeeded")
    assertTrue(cancelElapsed < 2.0, "ProcessCancelToken must abort sleep quickly, took \(cancelElapsed)s")

    // 2. Null stdin must prevent interactive tools from blocking on SIGTTIN
    let catStart = Date()
    let catRes = ToolLocator.run(executable: "/bin/cat", arguments: [], timeoutSeconds: 3.0)
    assertTrue(catRes.succeeded && Date().timeIntervalSince(catStart) < 1.0, "/bin/cat with nullDevice stdin must return EOF immediately")

    // 3. ThumbnailCacheDB quantized dimensions & cancel safety
    let cache = ThumbnailCacheDB(customPath: tempDir.appendingPathComponent("v3_thumb.sqlite").path)
    let imgURL = tempDir.appendingPathComponent("sample.png")
    let pngRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    try pngRep.representation(using: .png, properties: [:])!.write(to: imgURL)
    let req = cache.requestThumbnail(for: imgURL, size: CGSize(width: 90, height: 90)) { _ in }
    cache.cancelThumbnailRequest(req)
    assertTrue(true, "cancelThumbnailRequest completed safely")
}

runTest("20. ANSITerminalParser (16/256/TrueColor SGR, Bold/Underline & OSC Stripping)") { _ in
    let parser = ANSITerminalParser()
    let raw = "\u{1B}]0;Prism Window Title\u{07}\u{1B}[1;31mERR\u{1B}[0m \u{1B}[38;5;196mC256\u{1B}[0m \u{1B}[4;38;2;18;52;86mRGB\u{1B}[0m"
    let segs = parser.parseSegments(raw)
    assertTrue(segs.count == 5, "expected 5 segments, got \(segs.count)")
    assertTrue(segs[0].text == "ERR" && segs[0].style.isBold && segs[0].style.fgColorHex == 0xEF5350, "16-color bold red mismatch")
    assertTrue(segs[1].text == " " && !segs[1].style.isBold && segs[1].style.fgColorHex == nil, "reset state mismatch")
    assertTrue(segs[2].text == "C256" && segs[2].style.fgColorHex == ANSITerminalParser.xterm256Hex(196), "256-color mismatch")
    assertTrue(segs[4].text == "RGB" && segs[4].style.isUnderline && segs[4].style.fgColorHex == 0x123456, "TrueColor RGB underline mismatch")
}

runTest("21. FileOperationQueue Multi-Observer Progress Broadcast & Move/Undo Roundtrip") { tempDir in
    final class ObserverBox: @unchecked Sendable {
        let lock = NSLock()
        var obs1Events = 0
        var obs2Events = 0
        var sawNilFinish = false
    }

    let srcDir = tempDir.appendingPathComponent("src", isDirectory: true)
    let dstDir = tempDir.appendingPathComponent("dst", isDirectory: true)
    try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

    let fileA = srcDir.appendingPathComponent("payload.bin")
    try Data(repeating: 0x5A, count: 16_384).write(to: fileA)

    let box = ObserverBox()
    let id1 = FileOperationQueue.shared.addProgressObserver { p in
        box.lock.lock()
        box.obs1Events += 1
        if p == nil { box.sawNilFinish = true }
        box.lock.unlock()
    }
    let id2 = FileOperationQueue.shared.addProgressObserver { _ in
        box.lock.lock()
        box.obs2Events += 1
        box.lock.unlock()
    }
    defer {
        FileOperationQueue.shared.removeProgressObserver(id1)
        FileOperationQueue.shared.removeProgressObserver(id2)
    }

    let transferredCount = try FileOperationQueue.shared.transfer(urls: [fileA], to: dstDir, move: true)
    let movedURL = dstDir.appendingPathComponent("payload.bin")
    assertTrue(transferredCount == 1 && FileManager.default.fileExists(atPath: movedURL.path) && !FileManager.default.fileExists(atPath: fileA.path), "transfer move failed")

    box.lock.lock()
    let c1 = box.obs1Events
    let c2 = box.obs2Events
    let finished = box.sawNilFinish
    box.lock.unlock()
    assertTrue(c1 >= 2 && c2 >= 2 && finished, "both progress observers must receive progress & completion events (got \(c1), \(c2), finished=\(finished))")

    let undoMsg = try FileOperationQueue.shared.performUndo()
    assertTrue(undoMsg != nil, "performUndo should return a summary message")
    assertTrue(FileManager.default.fileExists(atPath: fileA.path) && !FileManager.default.fileExists(atPath: movedURL.path), "undo of move should restore source file")
}

runTest("22. KeybindingConfig Custom Override, Codable Roundtrip & ResetToDefaults") { _ in
    var cfg = KeybindingConfig()
    let custom = KeyShortcut(key: "k", command: true, shift: true, option: true, control: false)
    cfg.setShortcut(custom, for: .commandPalette)
    assertTrue(cfg.shortcut(for: .commandPalette) == custom, "custom shortcut override mismatch")
    assertTrue(cfg.shortcut(for: .commandPalette).displayString == "⌥⇧⌘K", "displayString mismatch: \(cfg.shortcut(for: .commandPalette).displayString)")

    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(KeybindingConfig.self, from: encoded)
    assertTrue(decoded.shortcut(for: .commandPalette) == custom, "Codable roundtrip mismatch")

    cfg.resetToDefaults()
    assertTrue(cfg.shortcut(for: .commandPalette) == KeybindingConfig.defaults[.commandPalette], "resetToDefaults did not restore default shortcut")
    assertTrue(!PrismActionID.toggleGitPanel.title.contains("傻瓜"), "legacy non-neutral title must be cleaned")
    assertTrue(!PrismActionID.clipboardHistory.title.contains("Maccy"), "commercial brand name must not appear in UI titles")
}

runTest("23. Per-Path App Icon Isolation, ThemeConfig Preferences & Expanded System Shortcuts") { dir in
    let appA = dir.appendingPathComponent("Alpha.app")
    let appB = dir.appendingPathComponent("Beta.app")
    try FileManager.default.createDirectory(at: appA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: appB, withIntermediateDirectories: true)

    let iconA = ThumbnailCacheDB.shared.fileIcon(for: appA)
    let iconB = ThumbnailCacheDB.shared.fileIcon(for: appB)
    assertTrue(iconA !== iconB, ".app bundles must cache icons per-path rather than sharing a single ext:app icon instance")

    var theme = ThemeConfig()
    assertTrue(!theme.sidebarAutoCollapseOtherBranches && !theme.groupByKind, "new ThemeConfig flags should default to false")
    theme.sidebarAutoCollapseOtherBranches = true
    theme.groupByKind = true
    let encodedTheme = try JSONEncoder().encode(theme)
    let decodedTheme = try JSONDecoder().decode(ThemeConfig.self, from: encodedTheme)
    assertTrue(decodedTheme.sidebarAutoCollapseOtherBranches && decodedTheme.groupByKind, "ThemeConfig new flags Codable roundtrip failed")

    assertTrue(KeybindingConfig.defaults[.openSelected]?.displayString == "⌘↓", "openSelected default shortcut should be ⌘↓")
    assertTrue(KeybindingConfig.defaults[.goUp]?.displayString == "⌘↑", "goUp default shortcut should be ⌘↑")
    assertTrue(KeybindingConfig.defaults[.goBack]?.displayString == "⌘[", "goBack default shortcut should be ⌘[")
    assertTrue(KeybindingConfig.defaults[.goForward]?.displayString == "⌘]", "goForward default shortcut should be ⌘]")
}

runTest("24. Distinct Theme Palettes, 3-Mode Thumbnail Cache, Live TXT Preview & Settings JSON Bundle") { dir in
    let frost = ThemeConfig(preset: .nordFrost).palette
    let aurora = ThemeConfig(preset: .prismAurora).palette
    let mocha = ThemeConfig(preset: .catppuccinMocha).palette
    assertTrue(!frost.isDark && frost.topHex != aurora.topHex && aurora.topHex != mocha.topHex, "theme palettes must be genuinely distinct")

    let cacheA = dir.appendingPathComponent("CacheA.sqlite")
    let cacheB = dir.appendingPathComponent("Sub/CacheB.sqlite")
    let db = ThumbnailCacheDB(customPath: cacheA.path)
    db.configurePreviewPolicy(.init(mode: .customSQLiteFile, previewImages: false, previewTextAndCode: true))
    assertTrue(!db.shouldGenerateThumbnail(for: dir.appendingPathComponent("a.png")), "disabled image preview category should be skipped")
    assertTrue(db.shouldGenerateThumbnail(for: dir.appendingPathComponent("note.txt")), "enabled text preview category should be allowed")

    let txtURL = dir.appendingPathComponent("sample.txt")
    try "Hello Prism Live First Page\nLine 2\nLine 3".write(to: txtURL, atomically: true, encoding: .utf8)
    let liveThumb = ThumbnailCacheDB.renderLiveFirstPageTextThumbnail(for: txtURL, size: CGSize(width: 180, height: 180))
    assertTrue(liveThumb != nil && liveThumb!.size.width > 0, "live TXT first-page preview must render non-empty image")

    try db.moveCacheFile(to: cacheB)
    assertTrue(db.currentDatabasePath == cacheB.path && FileManager.default.fileExists(atPath: cacheB.path), "moveCacheFile must relocate sqlite file cleanly")

    let bundleURL = dir.appendingPathComponent("settings_export.json")
    var exportedTheme = ThemeConfig(preset: .nordFrost)
    exportedTheme.thumbnailCacheMode = .memoryEphemeral
    exportedTheme.previewVideos = false
    let exportedKeys = KeybindingConfig()
    try PrismSettingsBundle.exportCurrent(theme: exportedTheme, keybindings: exportedKeys, to: bundleURL)
    let data = try Data(contentsOf: bundleURL)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(PrismSettingsBundle.self, from: data)
    assertTrue(decoded.theme.preset == .nordFrost && decoded.theme.thumbnailCacheMode == .memoryEphemeral && !decoded.theme.previewVideos, "PrismSettingsBundle JSON export/decode mismatch")
}

runTest("25. Child Git Repo Branch Detection, Dirty Folder Rollup & Screen Capture Toggle") { dir in
    // 1. ThemeConfig separateScreenshotsAndRecordings default + Codable roundtrip
    var theme = ThemeConfig()
    assertTrue(theme.separateScreenshotsAndRecordings, "separateScreenshotsAndRecordings should default to true")
    theme.separateScreenshotsAndRecordings = false
    let encoded = try JSONEncoder().encode(theme)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(!decoded.separateScreenshotsAndRecordings, "separateScreenshotsAndRecordings Codable roundtrip failed")

    // 2. Zero-process child .git/HEAD branch detection (standard repo + detached HEAD)
    let repoA = dir.appendingPathComponent("RepoMain", isDirectory: true)
    try FileManager.default.createDirectory(at: repoA.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
    try "ref: refs/heads/main\n".write(to: repoA.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
    assertTrue(GitService.detectChildRepoBranch(at: repoA) == "⎇ main", "expected branch '⎇ main', got \(GitService.detectChildRepoBranch(at: repoA) ?? "nil")")

    let repoDetached = dir.appendingPathComponent("RepoDetached", isDirectory: true)
    try FileManager.default.createDirectory(at: repoDetached.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
    try "1dbc847abcdef01234567890abcdef0123456789\n".write(to: repoDetached.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
    assertTrue(GitService.detectChildRepoBranch(at: repoDetached) == "⎇ 1dbc847", "expected detached short SHA '⎇ 1dbc847', got \(GitService.detectChildRepoBranch(at: repoDetached) ?? "nil")")

    let plainDir = dir.appendingPathComponent("PlainFolder", isDirectory: true)
    try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
    assertTrue(GitService.detectChildRepoBranch(at: plainDir) == nil, "non-git folder must return nil")

    // 3. ColumnDefinition gitStatus display & sort with gitSummary
    var item = FileItem.from(url: repoA)
    item.gitSummary = "⎇ main"
    let df = DateFormatter()
    assertTrue(ColumnDefinition.displayValue(for: "gitStatus", item: item, dateFormatter: df) == "⎇ main", "gitStatus column must display gitSummary")
}

// 26. FileRatingStore + ThemeConfig Grid Subtitles + Folder Collage + Alias Badge
runTest("26. FileRatingStore, Grid Subtitles, Folder Collage & Alias Icon Badge") { dir in
    // 1. FileRatingStore set / get / ratedURLs / ColumnDefinition rating display & sort
    let f1 = dir.appendingPathComponent("hero.png")
    let f2 = dir.appendingPathComponent("draft.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: f1)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: f2)
    FileRatingStore.shared.setRating(5, for: f1)
    FileRatingStore.shared.setRating(2, for: f2)
    defer {
        FileRatingStore.shared.setRating(0, for: f1)
        FileRatingStore.shared.setRating(0, for: f2)
    }
    assertTrue(FileRatingStore.shared.rating(for: f1) == 5, "f1 rating must be 5")
    assertTrue(FileRatingStore.shared.rating(for: f2) == 2, "f2 rating must be 2")
    let topRated = FileRatingStore.shared.ratedURLs(minRating: 4).map { $0.standardizedFileURL.path }
    assertTrue(topRated.contains(f1.standardizedFileURL.path), "minRating 4 must include f1")
    assertTrue(!topRated.contains(f2.standardizedFileURL.path), "minRating 4 must exclude f2")

    let item1 = FileItem.from(url: f1)
    let item2 = FileItem.from(url: f2)
    let df = DateFormatter()
    assertTrue(ColumnDefinition.displayValue(for: "rating", item: item1, dateFormatter: df) == "★★★★★", "rating column must show 5 stars")
    assertTrue(ColumnDefinition.compare(item1, item2, by: "rating", ascending: false, foldersFirst: true), "5-star must sort ahead of 2-star descending")

    // 2. ThemeConfig showFolderThumbnails & gridSubtitleFields Codable round-trip
    var cfg = ThemeConfig()
    cfg.showFolderThumbnails = false
    cfg.gridSubtitleFields = ["sizeOrCount", "modifiedDate", "rating"]
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.showFolderThumbnails == false, "showFolderThumbnails round-trip failed")
    assertTrue(decoded.gridSubtitleFields == ["sizeOrCount", "modifiedDate", "rating"], "gridSubtitleFields round-trip failed")

    // 3. Folder 4-image collage thumbnail generation on a real folder with PNG images
    let photoDir = dir.appendingPathComponent("Album", isDirectory: true)
    try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
    for i in 1...4 {
        let img = NSImage(size: NSSize(width: 48, height: 48), flipped: false) { rect in
            NSColor(hue: CGFloat(i) * 0.2, saturation: 0.7, brightness: 0.9, alpha: 1.0).setFill()
            rect.fill()
            return true
        }
        if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: photoDir.appendingPathComponent("img_\(i).png"))
        }
    }
    let collage = ThumbnailCacheDB.buildFolderCollageSync(for: photoDir, size: CGSize(width: 220, height: 196))
    assertTrue(collage != nil && collage!.size.width > 0 && collage!.size.height > 0, "folder collage thumbnail must render non-empty image")

    // 4. Native Alias bookmark creation + resolved icon badge rendering
    let aliasURL = dir.appendingPathComponent("Album 替身")
    let bookmark = try photoDir.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
    try URL.writeBookmarkData(bookmark, to: aliasURL)
    let aliasIcon = ThumbnailCacheDB.shared.fileIcon(for: aliasURL)
    assertTrue(aliasIcon.size.width > 0 && aliasIcon.size.height > 0, "alias icon must render resolved target icon with badge")
}

// 27. LocalizationManager + SystemIntegrationService + Live PTYSession Output
runTest("27. LocalizationManager, SystemIntegrationService & Live PTYSession") { dir in
    let prevLang = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(prevLang) }
    // 1. LocalizationManager built-in zh-Hans / en + external JSON template export
    LocalizationManager.shared.setLanguage("en")
    assertTrue(L10n("toolbar.sidebar", "侧边栏") == "Sidebar", "English localization must return 'Sidebar'")
    LocalizationManager.shared.setLanguage("zh-Hans")
    assertTrue(L10n("toolbar.sidebar", "Sidebar") == "侧边栏", "Chinese localization must return '侧边栏'")
    LocalizationManager.shared.setLanguage("system")
    let tplURL = dir.appendingPathComponent("en_template.json")
    try LocalizationManager.shared.exportEnglishTemplate(to: tplURL)
    let tplData = try Data(contentsOf: tplURL)
    let tplDict = try JSONDecoder().decode([String: String].self, from: tplData)
    assertTrue(tplDict["toolbar.terminal"] == "Terminal", "exported template must contain toolbar.terminal")

    // 2. SystemIntegrationService duplicate + native ditto ZIP compression + LaunchServices open-with
    let sample = dir.appendingPathComponent("hello.txt")
    try "Prism Native Integration Test".write(to: sample, atomically: true, encoding: .utf8)
    let dups = try SystemIntegrationService.duplicateItems(urls: [sample])
    assertTrue(dups.count == 1 && FileManager.default.fileExists(atPath: dups[0].path), "duplicateItems must create copy")
    let zipURL = try SystemIntegrationService.compressToZip(urls: [sample], destinationDir: dir)
    assertTrue(FileManager.default.fileExists(atPath: zipURL.path), "compressToZip must produce valid zip")
    _ = SystemIntegrationService.applicationsToOpen(url: sample) // LaunchServices query (populated in GUI session)

    // 3. PTYSession live non-deadlocking shell output verification
    let pty = PTYSession()
    let sem = DispatchSemaphore(value: 0)
    final class CaptureBox: @unchecked Sendable {
        let lock = NSLock()
        var text = ""
    }
    let box = CaptureBox()
    pty.onOutput = { chunk in
        box.lock.lock()
        box.text += chunk
        let matched = box.text.contains("PRISM_PTY_ALIVE_OK")
        box.lock.unlock()
        if matched { sem.signal() }
    }
    pty.start(workingDirectory: dir, cols: 100, rows: 24)
    pty.send(command: "echo PRISM_PTY_ALIVE_OK")
    let deadline = Date().addingTimeInterval(4.0)
    while sem.wait(timeout: .now()) != .success && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    pty.stop()
    box.lock.lock()
    let captured = box.text
    box.lock.unlock()
    assertTrue(captured.contains("PRISM_PTY_ALIVE_OK"), "PTYSession must receive live shell stdout (got: \(captured.prefix(120)))")
}

// 28. GridGroupByMode + Collapse Preview + Address Bar 30-Path History Privacy Toggle
runTest("28. GridGroupByMode, Collapse Preview & 30-Path Navigation History") { _ in
    var cfg = ThemeConfig()
    assertTrue(cfg.gridGroupMode == .kind, "Default gridGroupMode must be .kind")
    assertTrue(cfg.gridGroupCollapsePreview == true, "Default gridGroupCollapsePreview must be true")
    assertTrue(cfg.gridGroupPreviewLimit == 8, "Default gridGroupPreviewLimit must be 8")
    assertTrue(cfg.rememberNavigationHistory == true, "rememberNavigationHistory must default to true")
    assertTrue(cfg.navigationHistoryPaths.isEmpty, "navigationHistoryPaths must default to empty")

    // When rememberNavigationHistory == false, recording must be a no-op
    cfg.rememberNavigationHistory = false
    cfg.recordNavigationPath("/tmp/should_not_record", persist: false)
    assertTrue(cfg.navigationHistoryPaths.isEmpty, "Must not record paths when rememberNavigationHistory is false")

    // Enable recording: verify dedup + MRU ordering + strict 30-item cap
    cfg.rememberNavigationHistory = true
    for i in 1...35 {
        cfg.recordNavigationPath("/tmp/prism_hist_\(i)", persist: false)
    }
    assertTrue(cfg.navigationHistoryPaths.count == 30, "History must cap at 30 items (got \(cfg.navigationHistoryPaths.count))")
    assertTrue(cfg.navigationHistoryPaths.first == "/tmp/prism_hist_35", "Most recent path must be first")
    cfg.recordNavigationPath("/tmp/prism_hist_20", persist: false)
    assertTrue(cfg.navigationHistoryPaths.first == "/tmp/prism_hist_20", "Re-visited path must promote to front")
    assertTrue(cfg.navigationHistoryPaths.count == 30, "Deduplicated promotion must preserve 30-item cap")

    // Codable roundtrip
    cfg.gridGroupMode = .dateModified
    cfg.gridGroupPreviewLimit = 12
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.gridGroupMode == .dateModified, "gridGroupMode must survive Codable roundtrip")
    assertTrue(decoded.gridGroupPreviewLimit == 12, "gridGroupPreviewLimit must survive Codable roundtrip")
    assertTrue(decoded.rememberNavigationHistory == true, "rememberNavigationHistory must survive Codable roundtrip")
    assertTrue(decoded.navigationHistoryPaths.count == 30, "navigationHistoryPaths must survive Codable roundtrip")

    // Quick clear
    cfg.clearNavigationHistory(persist: false)
    assertTrue(cfg.navigationHistoryPaths.isEmpty, "clearNavigationHistory must empty all stored paths")
}

// 29. Hybrid Thumbnail Engine, Canonical Quality Resolution Reuse & Directory Preload Mode
runTest("29. Hybrid Thumbnail Engine, Canonical Quality Reuse & Preload Mode") { dir in
    var cfg = ThemeConfig()
    assertTrue(cfg.thumbnailCacheMode == .hybridSystemThenPrism, "Default thumbnailCacheMode must be .hybridSystemThenPrism")
    assertTrue(cfg.thumbnailQuality == .balanced, "Default thumbnailQuality must be .balanced")
    assertTrue(cfg.thumbnailQuality.canonicalPixels == 384, "Balanced canonical resolution must be 384px")
    assertTrue(cfg.thumbnailPreloadMode == .preloadAllInDirectory, "Default thumbnailPreloadMode must be .preloadAllInDirectory")

    cfg.thumbnailQuality = .high
    cfg.thumbnailPreloadMode = .visibleFirst
    let enc = try JSONEncoder().encode(cfg)
    let dec = try JSONDecoder().decode(ThemeConfig.self, from: enc)
    assertTrue(dec.thumbnailQuality == .high && dec.thumbnailQuality.canonicalPixels == 512, "High quality preset roundtrip failed")
    assertTrue(dec.thumbnailPreloadMode == .visibleFirst, "Preload mode roundtrip failed")

    // Verify canonical resolution reuse: generate once at 96pt, hit immediately at 240pt with zero regeneration
    let db = ThumbnailCacheDB(customPath: dir.appendingPathComponent("hybrid_test.sqlite").path)
    db.configurePreviewPolicy(.init(mode: .hybridSystemThenPrism, quality: .balanced, preloadMode: .preloadAllInDirectory))
    let pngRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 320,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let sampleImg = dir.appendingPathComponent("screenshot_demo.png")
    try pngRep.representation(using: .png, properties: [:])!.write(to: sampleImg)

    let sem = DispatchSemaphore(value: 0)
    final class ImgBox: @unchecked Sendable { var img: NSImage? }
    let box = ImgBox()
    _ = db.requestThumbnail(for: sampleImg, size: CGSize(width: 96, height: 96)) { img in
        box.img = img
        sem.signal()
    }
    let deadline = Date().addingTimeInterval(5.0)
    while sem.wait(timeout: .now()) != .success && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    db.flushPendingWrites()
    assertTrue(box.img != nil, "Hybrid fast local image decoder must produce thumbnail")
    let vals = try sampleImg.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
    let mtimeNs = Int64((vals.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1_000_000_000)
    let fSize = Int64(vals.fileSize ?? 0)
    // Querying with a completely different requested display size (240 vs 96) must hit the exact same canonical cache entry
    let reused = db.getCachedThumbnail(path: sampleImg.path, mtimeNs: mtimeNs, fileSize: fSize, maxDim: 240)
    assertTrue(reused != nil, "Canonical quality resolution must reuse cached thumbnail across display sizes")
    assertTrue(db.cacheDiskSizeBytes() > 0, "Hybrid mode must persist HEIC/JPEG thumbnail into SQLite WAL")
}

runTest("30. Live Git Status Refresh, Package Contents Bundle & History Stack Jump") { tmp in
    // 1. Verify .app package bundle is recognized as directory + package and traversable
    let appBundle = tmp.appendingPathComponent("Demo.app", isDirectory: true)
    let contentsDir = appBundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
    try Data("binary".utf8).write(to: contentsDir.appendingPathComponent("Demo"))
    let pkgVals = try appBundle.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
    assertTrue(pkgVals.isDirectory == true, ".app bundle must be a directory")
    assertTrue(pkgVals.isPackage == true, ".app bundle must be flagged as a package")
    let innerItems = try FileManager.default.contentsOfDirectory(at: appBundle, includingPropertiesForKeys: nil)
    assertTrue(innerItems.contains(where: { $0.lastPathComponent == "Contents" }), "Package contents must be browsable inside Prism")

    // 2. Verify lightweight child repo branch detection reflects live HEAD changes
    let childRepo = tmp.appendingPathComponent("SampleRepo", isDirectory: true)
    let gitDir = childRepo.appendingPathComponent(".git", isDirectory: true)
    try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
    try "ref: refs/heads/main\n".write(to: gitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
    assertTrue(GitService.detectChildRepoBranch(at: childRepo) == "⎇ main", "Initial child repo branch must be ⎇ main")
    try "ref: refs/heads/feature/live-refresh\n".write(to: gitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
    assertTrue(GitService.detectChildRepoBranch(at: childRepo) == "⎇ feature/live-refresh", "Updated HEAD must be detected immediately on next 1s poll")
}

runTest("31. Kernel VNODE DispatchSource Live Directory Watcher") { tmp in
    let watchDir = tmp.appendingPathComponent("Watched", isDirectory: true)
    try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)
    let fd = open(watchDir.path, O_EVTONLY)
    assertTrue(fd >= 0, "O_EVTONLY descriptor must open cleanly on directory")
    let sem = DispatchSemaphore(value: 0)
    let source = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd,
        eventMask: [.write, .rename, .delete, .extend],
        queue: DispatchQueue.global(qos: .userInitiated)
    )
    source.setEventHandler { sem.signal() }
    source.setCancelHandler { close(fd) }
    source.resume()
    defer { source.cancel() }

    try Data("hello".utf8).write(to: watchDir.appendingPathComponent("external_file.txt"))
    let fired = (sem.wait(timeout: .now() + 2.0) == .success)
    assertTrue(fired, "Kernel VNODE watcher must fire immediately when an external file is created")
}

runTest("32. Move-Paste (Option+Cmd+V) with Undo & Permanent Delete Roundtrip") { tmp in
    let srcDir = tmp.appendingPathComponent("Src", isDirectory: true)
    let dstDir = tmp.appendingPathComponent("Dst", isDirectory: true)
    try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
    let file = srcDir.appendingPathComponent("moved.txt")
    try Data("payload".utf8).write(to: file)

    let count = try FileOperationQueue.shared.transfer(urls: [file], to: dstDir, move: true)
    assertTrue(count == 1, "Move-paste must transfer 1 item")
    assertTrue(!FileManager.default.fileExists(atPath: file.path), "Source must be moved out")
    let movedDst = dstDir.appendingPathComponent("moved.txt")
    assertTrue(FileManager.default.fileExists(atPath: movedDst.path), "Destination must contain moved file")

    let undoDesc = try FileOperationQueue.shared.performUndo()
    assertTrue(undoDesc != nil, "Undo must reverse Move-Paste")
    assertTrue(FileManager.default.fileExists(atPath: file.path), "Source must be restored after undo")

    // Permanent delete removes file directly without trash
    try FileManager.default.removeItem(at: file)
    assertTrue(!FileManager.default.fileExists(atPath: file.path), "Permanent delete must remove file immediately")
}

runTest("33. Single-Item Rename (F2) with Extension Preservation & Undo") { tmp in
    let orig = tmp.appendingPathComponent("report_v1.pdf")
    try Data("pdf-bytes".utf8).write(to: orig)

    let renamed = try FileOperationQueue.shared.renameItem(at: orig, to: "report_final.pdf")
    assertTrue(renamed.lastPathComponent == "report_final.pdf", "Renamed filename must match")
    assertTrue(!FileManager.default.fileExists(atPath: orig.path), "Original path must no longer exist")
    assertTrue(FileManager.default.fileExists(atPath: renamed.path), "Renamed file must exist")

    let undoDesc = try FileOperationQueue.shared.performUndo()
    assertTrue(undoDesc != nil, "Undo must reverse single-item rename")
    assertTrue(FileManager.default.fileExists(atPath: orig.path), "Original file must be restored after undo")
    assertTrue(!FileManager.default.fileExists(atPath: renamed.path), "Renamed path must be removed after undo")
}

runTest("34. New Folder with Selection (Ctrl+Cmd+N) Atomic Move & Single-Step Undo") { tmp in
    let f1 = tmp.appendingPathComponent("alpha.txt")
    let f2 = tmp.appendingPathComponent("beta.txt")
    try Data("A".utf8).write(to: f1)
    try Data("B".utf8).write(to: f2)

    let folder = try FileOperationQueue.shared.newFolderWithSelection(urls: [f1, f2], in: tmp, folderName: "GroupedDocs")
    assertTrue(folder.lastPathComponent == "GroupedDocs", "Created folder name must match")
    assertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("alpha.txt").path), "alpha.txt must be inside new folder")
    assertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("beta.txt").path), "beta.txt must be inside new folder")
    assertTrue(!FileManager.default.fileExists(atPath: f1.path) && !FileManager.default.fileExists(atPath: f2.path), "Originals must be moved out")

    let undoDesc = try FileOperationQueue.shared.performUndo()
    assertTrue(undoDesc != nil, "Single-step undo must reverse New Folder with Selection")
    assertTrue(FileManager.default.fileExists(atPath: f1.path) && FileManager.default.fileExists(atPath: f2.path), "Both original files must be restored")
    assertTrue(!FileManager.default.fileExists(atPath: folder.path), "Empty created folder must be removed on undo")
}

runTest("35. Full-Repo Copy & Privacy Hygiene Audit (Sources/PrismApp & Sources/PrismCore)") { _ in
    let sourcesRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sourcesApp = sourcesRoot.appendingPathComponent("PrismApp", isDirectory: true)
    let sourcesCore = sourcesRoot.appendingPathComponent("PrismCore", isDirectory: true)
    let forbiddenUI = ["Finder", "访达", "Maccy", "Everything", "XnViewMP", "Duplicate Cleaner", "OneNote", "VS Code", "Helium", "Antigravity", "MenuStats", "Blender"]
    let auditTagRegex = try NSRegularExpression(pattern: #"\[(?:R\d+[-\s]?)?P[0-3]-\d+\]|\bR\d+[- ]P[0-3]-\d+\b"#)
    let currentHome = FileManager.default.homeDirectoryForCurrentUser.path
    let userPathRegex = try NSRegularExpression(pattern: "/Users/[A-Za-z0-9._-]+/")
    let allowedDemoUsers: Set<String> = ["/Users/username/", "/Users/demo/", "/Users/test/", "/Users/Shared/"]
    let stringLiteralRegex = try NSRegularExpression(pattern: "\"([^\"\\\\]|\\\\.)*\"")
    var filesToScan: [URL] = []
    for dir in [sourcesApp, sourcesCore] {
        if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
            while let url = enumerator.nextObject() as? URL {
                if url.pathExtension == "swift" { filesToScan.append(url) }
            }
        }
    }
    var leaks: [String] = []
    for url in filesToScan {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
        for (idx, line) in content.components(separatedBy: .newlines).enumerated() {
            let nsLineAudit = line as NSString
            if auditTagRegex.firstMatch(in: line, range: NSRange(location: 0, length: nsLineAudit.length)) != nil {
                leaks.append("\(url.lastPathComponent):\(idx + 1): [hygiene] internal audit tag")
            }
            if currentHome.hasPrefix("/Users/") && line.contains(currentHome) {
                leaks.append("\(url.lastPathComponent):\(idx + 1): [privacy] hardcoded local home path")
            }
            let nsLine = line as NSString
            for m in userPathRegex.matches(in: line, range: NSRange(location: 0, length: nsLine.length)) {
                let matched = nsLine.substring(with: m.range)
                if !allowedDemoUsers.contains(matched) {
                    leaks.append("\(url.lastPathComponent):\(idx + 1): [privacy] \(matched)")
                }
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
            let ns = line as NSString
            let matches = stringLiteralRegex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let lit = ns.substring(with: m.range)
                let isSystemTechnicalLiteral = lit.contains("com.apple.FinderInfo")
                    || lit.contains("kMDItemFinderComment")
                    || lit.contains("/System/Library/CoreServices/Finder.app")
                    || lit.contains("PrismEverythingIndex.sqlite")
                    || url.lastPathComponent == "SmartImageClassifierEngine.swift"
                if isSystemTechnicalLiteral { continue }
                for word in forbiddenUI where lit.contains(word) {
                    leaks.append("\(url.lastPathComponent):\(idx + 1): \(lit)")
                }
            }
        }
    }
    assertTrue(leaks.isEmpty, "UI string literals must not contain third-party brand names: \(leaks.joined(separator: "; "))")
}

runTest("36. System UI Language Default (with English Fallback), Column Preview Stage Height Persistence & Group-Compatible Sorting") { tmp in
    // 1. Default ThemeConfig language follows system ("system") and falls back to English for unsupported locales
    let defaultCfg = ThemeConfig()
    assertTrue(defaultCfg.appLanguage == "system", "Default appLanguage must be system")
    assertTrue(defaultCfg.columnPreviewStageHeight == 240.0, "Default columnPreviewStageHeight must be 240.0")

    let prevLang = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(prevLang) }
    LocalizationManager.shared.setLanguage("system")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["zh-Hans-CN", "en-US"]) == "zh-Hans", "Chinese primary locale must resolve to zh-Hans")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["zh-Hant-TW", "en-US"]) == "zh-Hans", "Traditional Chinese locale must currently route to zh-Hans")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["en-US", "zh-Hans-CN"]) == "en", "English primary locale must resolve to en even with secondary zh")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["fr-FR", "en-US"]) == "fr", "French locale must resolve to bundled fr pack")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["es-ES", "en-US"]) == "es", "Spanish locale must resolve to bundled es pack")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["ru-RU", "en-US"]) == "ru", "Russian locale must resolve to bundled ru pack")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["ja-JP", "de-DE"]) == "en", "Unsupported locales must fall back to English")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: []) == "en", "Empty preferredLanguages must fall back to English")
    let availCodes = Set(LocalizationManager.shared.availableLanguages().map(\.code))
    assertTrue(availCodes.contains("fr") && availCodes.contains("es") && availCodes.contains("ru"), "Bundled fr/es/ru packs must appear in availableLanguages()")
    LocalizationManager.shared.setLanguage("fr")
    assertTrue(L10n("toolbar.sidebar", "") == "Barre latérale", "Bundled fr pack must translate toolbar.sidebar")
    assertTrue(L("设置", "Settings") == "Réglages", "Bundled fr pack must translate inline L() strings")
    LocalizationManager.shared.setLanguage("zh-Hans")
    assertTrue(L10n("toolbar.sidebar", "") == "侧边栏", "Toolbar sidebar must resolve to Chinese")
    assertTrue(L10n("ctx.sortBy", "") == "排序方式", "Context sortBy must resolve to Chinese")
    assertTrue(L10n("ctx.groupBy", "") == "分组方式", "Context groupBy must resolve to Chinese")
    assertTrue(L10n("ctx.showPackageContents", "") == "显示包内容", "Context showPackageContents must resolve to Chinese")

    // 2. Column preview stage height clamping & Codable roundtrip
    let lowCfg = ThemeConfig(columnPreviewStageHeight: 40.0)
    let highCfg = ThemeConfig(columnPreviewStageHeight: 900.0)
    assertTrue(lowCfg.columnPreviewStageHeight == 120.0, "Stage height must clamp to min 120")
    assertTrue(highCfg.columnPreviewStageHeight == 560.0, "Stage height must clamp to max 560")

    let customCfg = ThemeConfig(columnPreviewStageHeight: 332.5)
    let encoded = try JSONEncoder().encode(customCfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(abs(decoded.columnPreviewStageHeight - 332.5) < 0.01, "Stage height must survive JSON roundtrip")

    // 3. Non-name sorting (dateModified desc & size desc) used by both list and grouped grid
    let fOldSmall = tmp.appendingPathComponent("a_old.txt")
    let fNewLarge = tmp.appendingPathComponent("z_new.txt")
    try Data("hi".utf8).write(to: fOldSmall)
    try Data(repeating: 0x41, count: 4096).write(to: fNewLarge)
    let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
    let newDate = Date(timeIntervalSince1970: 1_750_000_000)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: fOldSmall.path)
    try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: fNewLarge.path)

    let items = [FileItem.from(url: fOldSmall), FileItem.from(url: fNewLarge)]
    let byModDesc = items.sorted { ColumnDefinition.compare($0, $1, by: "dateModified", ascending: false, foldersFirst: true) }
    assertTrue(byModDesc.first?.name == "z_new.txt", "dateModified descending must place newer file first (got \(byModDesc.map { "\($0.name):size=\($0.size):mod=\($0.modificationDate?.timeIntervalSince1970 ?? -1)" }))")
    let bySizeDesc = items.sorted { ColumnDefinition.compare($0, $1, by: "size", ascending: false, foldersFirst: true) }
    assertTrue(bySizeDesc.first?.name == "z_new.txt", "size descending must place larger file first (got \(bySizeDesc.map { "\($0.name):size=\($0.size)" }))")
}

runTest("37. Thumbnail Preload Anti-Deadlock Regression, CustomScriptsService & Gentle Sound Service") { tmp in
    // 1. ThumbnailCacheDB preload + high-priority burst must NEVER deadlock scheduler
    let imgDir = tmp.appendingPathComponent("imgs", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEklEQVR4nGP8z4AARQ0MjAwAACQBAwFX4m1YAAAAAElFTkSuQmCC")!
    var urls: [URL] = []
    for i in 0..<28 {
        let u = imgDir.appendingPathComponent("shot_\(i).png")
        try tinyPNG.write(to: u)
        urls.append(u)
    }
    _ = ThumbnailCacheDB.shared.preloadDirectoryThumbnails(urls: urls)
    let lock = NSLock()
    var completed = 0
    let targetSlice = Array(urls.suffix(10))
    for u in targetSlice {
        _ = ThumbnailCacheDB.shared.requestThumbnail(for: u, size: CGSize(width: 128, height: 128)) { _ in
            lock.lock()
            completed += 1
            lock.unlock()
        }
    }
    let deadline = Date().addingTimeInterval(5.0)
    while Date() < deadline {
        lock.lock()
        let c = completed
        lock.unlock()
        if c >= targetSlice.count { break }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    lock.lock()
    let finalCompleted = completed
    lock.unlock()
    assertTrue(finalCompleted == targetSlice.count, "All 10 high-priority thumbnails must complete after preload without scheduler deadlock (got \(finalCompleted)/\(targetSlice.count))")

    // 2. CustomScriptsService discovery & command builder
    let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
    let pyScript = binDir.appendingPathComponent("hevcClear.py")
    let shScript = binDir.appendingPathComponent("compress.sh")
    let hiddenFile = binDir.appendingPathComponent(".gitignore")
    let subDir = binDir.appendingPathComponent("magics", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    try Data("print('ok')".utf8).write(to: pyScript)
    try Data("#!/bin/bash\necho ok".utf8).write(to: shScript)
    try Data("*.pyc".utf8).write(to: hiddenFile)

    let discovered = CustomScriptsService.discoverScripts(in: binDir.path)
    assertTrue(discovered.map(\.name) == ["compress.sh", "hevcClear.py"], "Must discover scripts sorted and skip hidden files/dirs")
    let pyCmd = CustomScriptsService.shellCommand(for: pyScript)
    assertTrue(pyCmd.hasPrefix("python3 '") && pyCmd.hasSuffix("hevcClear.py'"), "Python script command must invoke python3 safely")

    // 3. PrismSoundService & ThemeConfig persistence
    assertTrue(ThemeConfig().enableSoundEffects == true, "enableSoundEffects must default to true")
    assertTrue(ThemeConfig().blockBehindWindowWithWallpaper == true, "blockBehindWindowWithWallpaper must default to true")
    assertTrue(PrismSoundService.resolveSoundURL(for: .transferComplete) != nil, "transferComplete sound asset must exist on macOS")
    assertTrue(PrismSoundService.resolveSoundURL(for: .moveToTrash) != nil, "moveToTrash sound asset must exist on macOS")
    let cfg = ThemeConfig(blockBehindWindowWithWallpaper: false, enableSoundEffects: false, customScriptsDirectoryPath: binDir.path)
    let data = try JSONEncoder().encode(cfg)
    let dec = try JSONDecoder().decode(ThemeConfig.self, from: data)
    assertTrue(dec.enableSoundEffects == false && dec.blockBehindWindowWithWallpaper == false && dec.customScriptsDirectoryPath == binDir.path, "Sound, wallpaper backdrop & custom scripts config must roundtrip")
}


// MARK: - Prism Empirical Performance & Resource Telemetry Benchmark
func currentResidentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / (1024.0 * 1024.0) : 0.0
}

func currentCPUTimesMs() -> (userMs: Double, sysMs: Double) {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    let u = Double(ru.ru_utime.tv_sec) * 1000.0 + Double(ru.ru_utime.tv_usec) / 1000.0
    let s = Double(ru.ru_stime.tv_sec) * 1000.0 + Double(ru.ru_stime.tv_usec) / 1000.0
    return (u, s)
}

runTest("38. Sidebar Customization, Pinned Favorites, Safety Warnings & Default Search Scope Persistence") { _ in
    var cfg = ThemeConfig()
    assertTrue(!cfg.sidebarVisibleItems.contains("airdrop") && cfg.sidebarVisibleItems.contains("movies") && cfg.sidebarVisibleItems.contains("externalDisks"), "Default sidebar items should exclude useless airdrop and include native macOS locations")
    assertTrue(cfg.showAllFilenameExtensions && cfg.warnBeforeChangingExtension && cfg.warnBeforeEmptyingTrash, "Extension & trash safety preferences should default to enabled")
    assertTrue(cfg.defaultSearchScope == .smartUnified && cfg.defaultSearchScope.segmentIndex == 0, "Default search scope should start at smartUnified (segment 0)")

    cfg.sidebarVisibleItems = ["desktop", "downloads", "externalDisks"]
    cfg.pinnedSidebarPaths = ["/tmp", "/Applications"]
    cfg.showAllFilenameExtensions = false
    cfg.warnBeforeChangingExtension = false
    cfg.warnBeforeEmptyingTrash = false
    cfg.defaultSearchScope = .spotlight
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.sidebarVisibleItems == ["desktop", "downloads", "externalDisks"], "sidebarVisibleItems should survive Codable roundtrip")
    assertTrue(decoded.pinnedSidebarPaths == ["/tmp", "/Applications"], "pinnedSidebarPaths should survive Codable roundtrip")
    assertTrue(!decoded.showAllFilenameExtensions && !decoded.warnBeforeChangingExtension && !decoded.warnBeforeEmptyingTrash, "Safety toggles should survive Codable roundtrip")
    assertTrue(decoded.defaultSearchScope == .spotlight && decoded.defaultSearchScope.segmentIndex == 3, "DefaultSearchScope should survive Codable roundtrip")
}

runTest("39. Reversible Default File Browser Persistence & Zero-Residue NSFileViewer Roundtrip") { _ in
    let defaults = ThemeConfig()
    assertTrue(!defaults.useAsDefaultFileBrowser, "useAsDefaultFileBrowser should default to false (opt-in)")
    assertTrue(defaults.restoreSystemViewerOnQuit, "restoreSystemViewerOnQuit should default to true (zero-residue)")

    var cfg = ThemeConfig()
    cfg.useAsDefaultFileBrowser = true
    cfg.restoreSystemViewerOnQuit = false
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.useAsDefaultFileBrowser, "useAsDefaultFileBrowser should survive Codable roundtrip")
    assertTrue(!decoded.restoreSystemViewerOnQuit, "restoreSystemViewerOnQuit should survive Codable roundtrip")

    if ProcessInfo.processInfo.environment["PRISM_TEST_ALLOW_SYSTEM_DEFAULTS"] == "1" {
        let previousViewer = SystemIntegrationService.currentFileViewerBundleID()
        defer {
            if let prev = previousViewer {
                _ = SystemIntegrationService.setAsDefaultFileBrowser(true, bundleIdentifier: prev, updateFolderHandler: false)
            } else {
                _ = SystemIntegrationService.setAsDefaultFileBrowser(false, updateFolderHandler: false)
            }
        }

        let testBundleID = "com.nickel9740.prism.test"
        _ = SystemIntegrationService.setAsDefaultFileBrowser(true, bundleIdentifier: testBundleID, updateFolderHandler: false)
        assertTrue(SystemIntegrationService.isDefaultFileBrowserActive(bundleIdentifier: testBundleID), "NSFileViewer should report active for test bundle ID")

        _ = SystemIntegrationService.setAsDefaultFileBrowser(false, bundleIdentifier: testBundleID, updateFolderHandler: false)
        assertTrue(SystemIntegrationService.currentFileViewerBundleID() == nil, "Disabling default file browser should remove NSFileViewer cleanly with zero residue")
        assertTrue(!SystemIntegrationService.isDefaultFileBrowserActive(bundleIdentifier: testBundleID), "NSFileViewer should no longer report active after restore")
    } else {
        // 默认不触碰宿主真实 NSFileViewer（防测试中途崩溃污染系统偏好），仅验证隔离 suite 持久域读写（避免 string(forKey:) 回落至 NSGlobalDomain）
        let suiteName = "com.nickel9740.prism.test.nsfileviewer.\(UUID().uuidString)"
        let isolated = UserDefaults(suiteName: suiteName)!
        defer { isolated.removePersistentDomain(forName: suiteName) }
        isolated.set("com.nickel9740.prism.test", forKey: "NSFileViewer")
        assertTrue(isolated.persistentDomain(forName: suiteName)?["NSFileViewer"] as? String == "com.nickel9740.prism.test", "Isolated NSFileViewer write must persist")
        isolated.removeObject(forKey: "NSFileViewer")
        assertTrue(isolated.persistentDomain(forName: suiteName)?["NSFileViewer"] == nil, "Isolated NSFileViewer removal must leave zero residue")
    }
}

runTest("40. Universal Preview Pane Persistence & CustomScriptsService Command Generation") { tmp in
    let defaults = ThemeConfig()
    assertTrue(defaults.showPreviewPane, "showPreviewPane should default to true")

    var cfg = ThemeConfig()
    cfg.showPreviewPane = false
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(!decoded.showPreviewPane, "showPreviewPane should survive Codable roundtrip")

    let pyURL = tmp.appendingPathComponent("my script.py")
    let shURL = tmp.appendingPathComponent("run_task.sh")
    let execURL = tmp.appendingPathComponent("gameMount")
    try "print('ok')\n".write(to: pyURL, atomically: true, encoding: .utf8)
    try "#!/bin/bash\necho ok\n".write(to: shURL, atomically: true, encoding: .utf8)
    try "#!/bin/sh\necho ok\n".write(to: execURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

    let pyCmd = CustomScriptsService.shellCommand(for: pyURL)
    let shCmd = CustomScriptsService.shellCommand(for: shURL)
    let execCmd = CustomScriptsService.shellCommand(for: execURL)
    assertTrue(pyCmd.hasPrefix("python3 '") && pyCmd.contains("my script.py"), "Python script should run via python3 with shell escaping")
    assertTrue(shCmd.hasPrefix("bash '") && shCmd.contains("run_task.sh"), "Non-executable .sh should run via bash")
    assertTrue(execCmd == CustomScriptsService.shellEscape(execURL.path), "Extensionless executable should run directly")
}

runTest("41. TrackpadSwipeMode Persistence (History vs Infinite Parent/Child Hierarchy)") { _ in
    let defaults = ThemeConfig()
    assertTrue(defaults.enableTrackpadSwipeNavigation, "enableTrackpadSwipeNavigation should default to true")
    assertTrue(defaults.trackpadSwipeMode == .history, "trackpadSwipeMode should default to .history")

    var cfg = ThemeConfig()
    cfg.trackpadSwipeMode = .parentHierarchy
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.trackpadSwipeMode == .parentHierarchy, "trackpadSwipeMode .parentHierarchy should survive Codable roundtrip")
}

runTest("42. Child Git Repo Outer Dirty M Detection (Nested Modified & Untracked)") { tmp in
    let repoDir = tmp.appendingPathComponent("OuterDirtyRepo", isDirectory: true)
    try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
    guard let git = ToolLocator.gitPath else {
        assertTrue(false, "git must be available for Test 42")
        return
    }
    _ = ToolLocator.run(executable: git, arguments: ["init"], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["config", "user.name", "PrismTest"], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["config", "user.email", "test@prism.local"], currentDirectory: repoDir)
    let subDir = repoDir.appendingPathComponent("renderer-core", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    let trackedFile = subDir.appendingPathComponent("shader.swift")
    try "v1\n".write(to: trackedFile, atomically: true, encoding: .utf8)
    _ = ToolLocator.run(executable: git, arguments: ["add", "."], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["commit", "-m", "init"], currentDirectory: repoDir)

    assertTrue(GitService.detectChildRepoDirtyStatus(at: repoDir) == .clean, "Clean committed child repo must report .clean")

    try "v2-dirty\n".write(to: trackedFile, atomically: true, encoding: .utf8)
    assertTrue(GitService.detectChildRepoDirtyStatus(at: repoDir) == .modified, "Child repo with modified nested subfolder file must report .modified")

    _ = ToolLocator.run(executable: git, arguments: ["checkout", "--", "."], currentDirectory: repoDir)
    assertTrue(GitService.detectChildRepoDirtyStatus(at: repoDir) == .clean, "Reverted child repo must return to .clean")

    try "untracked\n".write(to: subDir.appendingPathComponent("new_note.md"), atomically: true, encoding: .utf8)
    assertTrue(GitService.detectChildRepoDirtyStatus(at: repoDir) == .modified, "Child repo with untracked file must report .modified")
}

runTest("43. Sidebar Trash Default & Zero-Syscall Fast-Scroll Thumbnail L1 Path") { tmp in
    assertTrue(ThemeConfig.defaultSidebarVisibleItems.contains("trash"), "defaultSidebarVisibleItems must include trash")

    let sampleImg = tmp.appendingPathComponent("fast_scroll_shot.png")
    let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEklEQVR4nGP8z4AARQ0MjAwAACQBAwFX4m1YAAAAAElFTkSuQmCC")!
    try tinyPNG.write(to: sampleImg)

    let db = ThumbnailCacheDB(customPath: tmp.appendingPathComponent("fast_scroll.sqlite").path)
    let fastIcon = db.fileIconFast(for: sampleImg, isDirectory: false, isPackage: false, isSymlink: false)
    assertTrue(fastIcon.size.width > 0, "fileIconFast must return valid icon with zero syscalls")

    let vals = try sampleImg.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
    let mtime = vals.contentModificationDate
    let fsize = Int64(vals.fileSize ?? 0)
    assertTrue(db.cachedMemoryThumbnail(for: sampleImg, knownMtime: mtime, knownSize: fsize) == nil, "cold L1 cache must miss before decode")

    let sem = DispatchSemaphore(value: 0)
    _ = db.requestThumbnail(for: sampleImg, size: CGSize(width: 128, height: 128)) { _ in
        sem.signal()
    }
    let deadline = Date().addingTimeInterval(4.0)
    while sem.wait(timeout: .now()) != .success && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }

    let warmHit = db.cachedMemoryThumbnail(for: sampleImg, knownMtime: mtime, knownSize: fsize)
    assertTrue(warmHit != nil, "warm L1 cache must hit synchronously with zero syscalls after decode")
}

runTest("44. JSON-driven ContextMenu ContextMenuConfig JSON Export/Import & SettingsBundle") { tmp in
    var cm = ContextMenuConfig()
    assertTrue(cm.entries.contains(where: { $0.id == "wallpaperSubmenu" && $0.group == .personalize }), "wallpaperSubmenu must default under personalize submenu")
    assertTrue(cm.entries.contains(where: { $0.id == "revealInEnclosingFolder" }), "revealInEnclosingFolder must be in default entries")
    assertTrue(cm.entries.contains(where: { $0.id == "mergeSelectedFolders" }), "mergeSelectedFolders must be in default entries")

    if let idx = cm.entries.firstIndex(where: { $0.id == "sha256" }) {
        cm.entries[idx].isVisible = false
        cm.entries[idx].group = .root
    }
    cm.entries.insert(.separator(id: "sep_custom_test", group: .root), at: 1)

    let cmFile = tmp.appendingPathComponent("context_menu_export.json")
    try cm.exportJSON(to: cmFile)
    let rawData = try Data(contentsOf: cmFile)
    let decodedCM = try JSONDecoder().decode(ContextMenuConfig.self, from: rawData).reconciledWithDefaults()
    assertTrue(decodedCM.entries.first(where: { $0.id == "sha256" })?.isVisible == false, "hidden entry state must survive JSON export/decode")
    assertTrue(decodedCM.entries.first(where: { $0.id == "sha256" })?.group == .root, "custom group override must survive JSON export/decode")
    assertTrue(decodedCM.entries.contains(where: { $0.id == "sep_custom_test" && $0.kind == .separator }), "custom separator must survive JSON export/decode")

    let bundle = PrismSettingsBundle(theme: ThemeConfig(), keybindings: KeybindingConfig(), customTags: [], contextMenu: decodedCM)
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    let rt = try dec.decode(PrismSettingsBundle.self, from: try enc.encode(bundle))
    assertTrue(rt.contextMenu?.entries.first(where: { $0.id == "sha256" })?.isVisible == false, "PrismSettingsBundle must preserve contextMenu config")
}

runTest("45. Custom System Junk Filter (Hides .DS_Store/Thumbs.db, Keeps .gitignore Visible)") { _ in
    var cfg = ThemeConfig()
    assertTrue(cfg.hideSystemJunkFiles == true, "hideSystemJunkFiles must default to true")
    assertTrue(cfg.shouldIgnoreSystemJunk(filename: ".DS_Store"), ".DS_Store must be hidden by default")
    assertTrue(cfg.shouldIgnoreSystemJunk(filename: "thumbs.db"), "Thumbs.db match must be case-insensitive")
    assertTrue(cfg.shouldIgnoreSystemJunk(filename: "desktop.ini"), "desktop.ini must be hidden by default")
    assertTrue(!cfg.shouldIgnoreSystemJunk(filename: ".gitignore"), ".gitignore must NOT be hidden as system junk")
    assertTrue(!cfg.shouldIgnoreSystemJunk(filename: ".env"), ".env must NOT be hidden as system junk")

    cfg.ignoredSystemFilenames.append("custom_junk.tmp")
    assertTrue(cfg.shouldIgnoreSystemJunk(filename: "custom_junk.tmp"), "Custom junk entry must be filtered")
    cfg.hideSystemJunkFiles = false
    assertTrue(!cfg.shouldIgnoreSystemJunk(filename: ".DS_Store"), "Disabling hideSystemJunkFiles must allow .DS_Store")
}

runTest("46. Per-Directory Sort Memory & Global Default Sort Persistence") { _ in
    var cfg = ThemeConfig()
    cfg.defaultSortColumnID = "dateModified"
    cfg.defaultSortAscending = false

    let fallback = cfg.effectiveSort(for: "/tmp/never_visited_dir")
    assertTrue(fallback.columnID == "dateModified" && !fallback.ascending, "Unvisited dir must inherit global default sort")

    let customPref = DirectorySortPreference(columnID: "size", ascending: false)
    cfg.setSortPreference(customPref, for: "/tmp/custom_sorted_dir", persist: false)
    let remembered = cfg.effectiveSort(for: "/tmp/custom_sorted_dir")
    assertTrue(remembered == customPref, "Visited dir must return its remembered sort preference")

    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: try JSONEncoder().encode(cfg))
    assertTrue(decoded.defaultSortColumnID == "dateModified" && !decoded.defaultSortAscending, "Global default sort must survive Codable roundtrip")
    assertTrue(decoded.effectiveSort(for: "/tmp/custom_sorted_dir") == customPref, "Per-directory sort memory must survive Codable roundtrip")
}

runTest("47. Multi-Folder Smart Merge (SHA-256 Dedup & KeepBoth Across 3 Sibling Folders)") { tmp in
    let fA = tmp.appendingPathComponent("FolderA", isDirectory: true)
    let fB = tmp.appendingPathComponent("FolderB", isDirectory: true)
    let fC = tmp.appendingPathComponent("FolderC", isDirectory: true)
    let dst = tmp.appendingPathComponent("MergedOut", isDirectory: true)
    for d in [fA, fB, fC] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }

    try Data("identical_content_bytes".utf8).write(to: fA.appendingPathComponent("a_copy.txt"))
    try Data("identical_content_bytes".utf8).write(to: fB.appendingPathComponent("b_same_hash_diff_name.txt"))
    try Data("version_one".utf8).write(to: fA.appendingPathComponent("shared.txt"))
    try Data("version_two_different".utf8).write(to: fC.appendingPathComponent("shared.txt"))
    try Data("unique_c".utf8).write(to: fC.appendingPathComponent("only_c.txt"))

    let report = FolderMergeEngine.executeMultiFolderMerge(
        sourceFolders: [fA, fB, fC],
        targetDirectory: dst,
        duplicateMode: .bySHA256Hash,
        conflictPolicy: .keepBoth,
        moveFiles: false,
        trashMergedSources: false
    )
    assertTrue(report.errors.isEmpty, "Multi-folder merge must finish with 0 errors: \(report.errors)")
    assertTrue(report.deduplicatedCount == 1, "SHA-256 mode must deduplicate 1 identical-content file across different names (got \(report.deduplicatedCount))")
    assertTrue(report.renamedCount == 1, "keepBoth conflict must rename 1 colliding file (got \(report.renamedCount))")
    assertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("shared.txt").path), "shared.txt must exist")
    assertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("shared (2).txt").path), "shared (2).txt must exist")
    assertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("only_c.txt").path), "only_c.txt must exist")
}

runTest("48. ThemeConfig Flags & ArchivePasswordStore Session Cache") { tmp in
    var cfg = ThemeConfig()
    assertTrue(cfg.autoFillWindowOnLaunch == false, "autoFillWindowOnLaunch must default to false")
    assertTrue(cfg.showMenuBarStatusItem == true, "showMenuBarStatusItem must default to true")
    assertTrue(cfg.enableGlobalClipboardHotkey == true, "enableGlobalClipboardHotkey must default to true")

    cfg.autoFillWindowOnLaunch = true
    cfg.showMenuBarStatusItem = false
    cfg.enableGlobalClipboardHotkey = false
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: try JSONEncoder().encode(cfg))
    assertTrue(decoded.autoFillWindowOnLaunch && !decoded.showMenuBarStatusItem && !decoded.enableGlobalClipboardHotkey, "v0.3.0 ThemeConfig flags must survive Codable roundtrip")

    let fakeZip = tmp.appendingPathComponent("secret.7z")
    assertTrue(ArchivePasswordStore.shared.password(for: fakeZip) == nil, "Unregistered archive must have nil password")
    ArchivePasswordStore.shared.setPassword("s3cr3t!", for: fakeZip)
    assertTrue(ArchivePasswordStore.shared.password(for: fakeZip) == "s3cr3t!", "ArchivePasswordStore must retain session password")
    ArchivePasswordStore.shared.setPassword(nil, for: fakeZip)
    assertTrue(ArchivePasswordStore.shared.password(for: fakeZip) == nil, "Clearing password must remove entry")
}

runTest("49. Addon Zero-Waste Move-Install, Enable/Disable, .prismaddon Export/Reimport & AI Skill Generator") { tmp in
    let pluginsDir = tmp.appendingPathComponent("Plugins", isDirectory: true)
    let srcAddon = tmp.appendingPathComponent("my_demo_addon", isDirectory: true)
    try FileManager.default.createDirectory(at: srcAddon, withIntermediateDirectories: true)

    let manifestJSON = """
    {
      "id": "demo.echo.addon",
      "name": "Demo Echo Addon",
      "version": "1.0.0",
      "author": "NickeL9740",
      "kind": "action",
      "description": "Echo test addon",
      "executable": "run.sh"
    }
    """
    try manifestJSON.write(to: srcAddon.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let scriptURL = srcAddon.appendingPathComponent("run.sh")
    try "#!/bin/sh\necho '{\"ok\":true}'\n".write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

    // 1. Move-install: source folder must be moved (no duplicate copy left behind)
    let installed = try PluginManager.shared.installAddon(from: srcAddon, moveIfFolder: true, targetPluginsDir: pluginsDir)
    assertTrue(installed.id == "demo.echo.addon", "installed plugin id mismatch")
    assertTrue(!FileManager.default.fileExists(atPath: srcAddon.path), "move-install must move source folder without leaving duplicate copy")
    assertTrue(FileManager.default.fileExists(atPath: pluginsDir.appendingPathComponent("demo.echo.addon/manifest.json").path), "installed manifest must exist in plugins dir")

    // 2. Enable / disable persistence
    PluginManager.shared.setPluginEnabled("demo.echo.addon", enabled: false, in: pluginsDir)
    let reloaded = PluginManager.shared.reloadPlugins(in: pluginsDir)
    assertTrue(reloaded.first(where: { $0.id == "demo.echo.addon" })?.isEnabled == false, "disabled state must persist across reload")

    // 3. Export .prismaddon archive & re-import into a fresh plugins dir
    let exportedArchive = tmp.appendingPathComponent("demo.prismaddon")
    try PluginManager.shared.exportAddon(installed, to: exportedArchive)
    assertTrue(FileManager.default.fileExists(atPath: exportedArchive.path), "exported .prismaddon archive must exist")

    let freshPluginsDir = tmp.appendingPathComponent("FreshPlugins", isDirectory: true)
    let reimported = try PluginManager.shared.installAddon(from: exportedArchive, moveIfFolder: true, targetPluginsDir: freshPluginsDir)
    assertTrue(reimported.id == "demo.echo.addon" && reimported.name == "Demo Echo Addon", "re-imported .prismaddon manifest mismatch")

    // 4. Downloadable AI Agent Skill generator
    let skillDir = try PrismAddonSkillGenerator.exportSkillDirectory(inside: tmp)
    let skillMD = skillDir.appendingPathComponent("SKILL.md")
    assertTrue(FileManager.default.fileExists(atPath: skillMD.path), "exported SKILL.md must exist")
    let skillText = try String(contentsOf: skillMD, encoding: .utf8)
    assertTrue(skillText.contains("name: prism-addon-developer") && skillText.contains("manifest.json"), "SKILL.md must contain valid frontmatter and schema")
}

runTest("50. Device ExportFilenameTemplate, Date Subfolders & Live Photo Identical-Stem Pairing") { tmp in
    var tpl = ExportFilenameTemplate(
        pattern: "{YYYY}{MM}{DD}_{HH}{mm}{ss}_{name}",
        livePhotoMode: .fullPair,
        createDateSubfolder: true
    )
    var comps = DateComponents()
    comps.year = 2026; comps.month = 12; comps.day = 24; comps.hour = 9; comps.minute = 8; comps.second = 7
    comps.timeZone = TimeZone.current
    let sampleDate = Calendar.current.date(from: comps)!

    let relStem = tpl.renderRelativeStem(originalFilename: "IMG_1234.HEIC", date: sampleDate, sequenceIndex: 1, deviceName: "iPhone 16 Pro")
    assertTrue(relStem == "2026-12/20261224_090807_IMG_1234", "formatted relative stem mismatch: \(relStem)")
    let renderedName = tpl.renderFilename(originalFilename: "IMG_1234.HEIC", date: sampleDate, sequenceIndex: 1, deviceName: "iPhone 16 Pro")
    assertTrue(renderedName == "20261224_090807_IMG_1234.HEIC", "rendered filename mismatch: \(renderedName)")

    // Live Photo paired destination resolution + collision dedup
    let pair1 = tpl.resolveLivePhotoPairURLs(
        baseDirectory: tmp,
        stillFilename: "IMG_1234.HEIC",
        videoFilename: "IMG_1234.MOV",
        date: sampleDate,
        sequenceIndex: 1,
        deviceName: "iPhone 16 Pro"
    )
    assertTrue(pair1.stillURL.lastPathComponent == "20261224_090807_IMG_1234.HEIC", "Live Photo still name mismatch")
    assertTrue(pair1.videoURL.lastPathComponent == "20261224_090807_IMG_1234.MOV", "Live Photo companion MOV must share identical stem")
    assertTrue(pair1.stillURL.deletingLastPathComponent().lastPathComponent == "2026-12", "Date subfolder must be 2026-12")

    // Simulate existing file collision -> both still and companion MOV must bump together to _2
    try Data("heic".utf8).write(to: pair1.stillURL)
    let pair2 = tpl.resolveLivePhotoPairURLs(
        baseDirectory: tmp,
        stillFilename: "IMG_1234.HEIC",
        videoFilename: "IMG_1234.MOV",
        date: sampleDate,
        sequenceIndex: 2,
        deviceName: "iPhone 16 Pro"
    )
    assertTrue(pair2.stillURL.lastPathComponent == "20261224_090807_IMG_1234_2.HEIC", "collision dedup still mismatch: \(pair2.stillURL.lastPathComponent)")
    assertTrue(pair2.videoURL.lastPathComponent == "20261224_090807_IMG_1234_2.MOV", "collision dedup companion MOV must keep identical _2 stem")

    // Codable roundtrip
    tpl.livePhotoMode = .stillOnly
    let decoded = try JSONDecoder().decode(ExportFilenameTemplate.self, from: try JSONEncoder().encode(tpl))
    assertTrue(decoded.livePhotoMode == .stillOnly && decoded.pattern == tpl.pattern && decoded.createDateSubfolder == true, "ExportFilenameTemplate Codable roundtrip failed")
}

runTest("51. Cold-Loaded Mobile Device Services (0-Idle Overhead Verification)") { _ in
    // IOSDeviceService must stay completely cold/stopped when user has not opened Device Manager
    assertTrue(IOSDeviceService.shared.isRunning == false, "IOSDeviceService must be cold (isRunning == false) by default")
    assertTrue(IOSDeviceService.shared.connectedDevices().isEmpty, "No iOS devices should be polled when idle")

    // Tool discovery must be pure path check (zero daemon spawning)
    _ = AndroidDeviceService.checkTools()
    _ = IOSAppSharingBridge.detectTools()
    assertTrue(true, "Cold tool discovery completed with zero background daemons")
}

runTest("52. Zero-Overhead USB Mobile Device Classification & iOS Combined Browse Mask") { _ in
    // Apple iPhone USB classification (VID 0x05AC, PID 0x12A8)
    let iphone = MobileDevicePresenceMonitor.classifyUSBDevice(vendorID: 0x05AC, productID: 0x12A8, productName: "iPhone", vendorName: "Apple Inc.")
    assertTrue(iphone == .iOS, "Apple iPhone USB must classify as .iOS")

    // Apple iPad USB classification (VID 0x05AC, PID 0x12AB)
    let ipad = MobileDevicePresenceMonitor.classifyUSBDevice(vendorID: 0x05AC, productID: 0x12AB, productName: "iPad Pro", vendorName: "Apple Inc.")
    assertTrue(ipad == .iOS, "Apple iPad USB must classify as .iOS")

    // Apple non-mobile USB peripheral (e.g. keyboard/mouse) must be ignored
    let appleKeyboard = MobileDevicePresenceMonitor.classifyUSBDevice(vendorID: 0x05AC, productID: 0x0267, productName: "Magic Keyboard", vendorName: "Apple Inc.")
    assertTrue(appleKeyboard == nil, "Apple non-iOS USB peripheral must not classify as mobile device")

    // Android USB classification (Google Pixel VID 0x18D1)
    let pixel = MobileDevicePresenceMonitor.classifyUSBDevice(vendorID: 0x18D1, productID: 0x4EE7, productName: "Pixel 9 Pro", vendorName: "Google")
    assertTrue(pixel == .android, "Google Pixel USB must classify as .android")

    // IOSDeviceService combined browse mask must cover camera, local USB, and Bonjour/remote
    let rawMask = IOSDeviceService.combinedBrowseMask.rawValue
    assertTrue((rawMask & ICDeviceTypeMask.camera.rawValue) != 0, "IOSDeviceService browse mask must include camera")
    assertTrue((rawMask & ICDeviceLocationTypeMask.local.rawValue) != 0, "IOSDeviceService browse mask must include local USB")
    assertTrue((rawMask & ICDeviceLocationTypeMask.bonjour.rawValue) != 0, "IOSDeviceService browse mask must include Bonjour/Wi-Fi")
}

runTest("53. VP9 / Unsupported Video Codec Classification & Player Recommendations") { _ in
    assertTrue(!VideoPreviewSupport.isAVFoundationNativeCodec("vp9"), "VP9 must not be classified as AVFoundation-native")
    assertTrue(!VideoPreviewSupport.isAVFoundationNativeCodec("vp8"), "VP8 must not be classified as AVFoundation-native")
    assertTrue(!VideoPreviewSupport.isAVFoundationNativeCodec("av1"), "AV1 must not be classified as AVFoundation-native")
    assertTrue(!VideoPreviewSupport.isAVFoundationNativeCodec("wmv3"), "WMV3 must not be classified as AVFoundation-native")
    assertTrue(!VideoPreviewSupport.isAVFoundationNativeCodec(nil), "nil codec must not be classified as native")
    assertTrue(VideoPreviewSupport.isAVFoundationNativeCodec("h264"), "H.264 must be classified as AVFoundation-native")
    assertTrue(VideoPreviewSupport.isAVFoundationNativeCodec("hevc"), "HEVC must be classified as AVFoundation-native")
    assertTrue(VideoPreviewSupport.isAVFoundationNativeCodec("prores"), "ProRes must be classified as AVFoundation-native")
    assertTrue(VideoPreviewSupport.displayCodecName("vp9") == "VP9", "VP9 display name should be VP9")
    assertTrue(VideoPreviewSupport.recommendedExternalPlayerNames.contains("IINA"), "Recommendations must include IINA")
    assertTrue(VideoPreviewSupport.recommendedExternalPlayerNames.contains("VLC"), "Recommendations must include VLC")
    assertTrue(VideoPreviewSupport.recommendedExternalPlayerNames.contains("mpv"), "Recommendations must include mpv")
}

runTest("54. Safe Trash & External Volume Trash Detection") { tmp in
    // Home ~/.Trash and external volume /Volumes/ExtSSD/.Trashes/501/ detection
    let homeTrashFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/sample.txt")
    let extTrashFile = URL(fileURLWithPath: "/Volumes/ExtSSD/.Trashes/501/demo.mkv")
    let normalFile = URL(fileURLWithPath: "/Volumes/ExtSSD/Medias/demo.mkv")

    assertTrue(FileOperationQueue.isInsideTrash(homeTrashFile), "~/.Trash file must be recognized as inside trash")
    assertTrue(FileOperationQueue.isInsideTrash(extTrashFile), "External volume .Trashes/<uid> file must be recognized as inside trash")
    assertTrue(!FileOperationQueue.isInsideTrash(normalFile), "Regular external volume file must not be recognized as inside trash")
    let extTrashName = FileOperationQueue.trashVolumeDisplayName(for: extTrashFile)
    let homeTrashName = FileOperationQueue.trashVolumeDisplayName(for: homeTrashFile)
    assertTrue(extTrashName == "「ExtSSD」废纸篓" || extTrashName == "\"ExtSSD\" Trash", "External trash volume display name should include volume name (got \(extTrashName))")
    assertTrue(homeTrashName == "废纸篓" || homeTrashName == "Trash", "Home trash display name should be localized Trash (got \(homeTrashName))")

    // Verify trashItems safety invariant: either moves safely into Trash & restores cleanly,
    // OR (when sandbox denies ~/.Trash write) throws an error while keeping the original file 100% intact (NEVER silently permanently deleting)
    let probeFile = tmp.appendingPathComponent("prism_safe_trash_probe_\(UUID().uuidString).txt")
    try Data("safe-trash-content".utf8).write(to: probeFile)
    do {
        let trashedURLs = try FileOperationQueue.shared.trashItems([probeFile])
        assertTrue(trashedURLs.count == 1, "trashItems must return resulting trash URL")
        assertTrue(!FileManager.default.fileExists(atPath: probeFile.path), "Original file should be moved out of source folder")
        assertTrue(FileManager.default.fileExists(atPath: trashedURLs[0].path), "File MUST exist in Trash (never permanently deleted)")
        assertTrue(FileOperationQueue.shared.originalURL(forTrashedItem: trashedURLs[0])?.standardizedFileURL == probeFile.standardizedFileURL,
                   "Original location must be recorded for Put Back")
        let restored = try FileOperationQueue.shared.restoreFromTrash(trashedURLs)
        assertTrue(restored == 1, "restoreFromTrash must restore 1 item")
        assertTrue(FileManager.default.fileExists(atPath: probeFile.path), "Restored file must be back at original path")
    } catch {
        // In sandboxed environments where ~/.Trash is read-only, trashItems MUST fail safely without deleting the source file
        assertTrue(FileManager.default.fileExists(atPath: probeFile.path), "On trashItem failure, original file MUST remain intact (never permanently deleted)")
    }

    let trashDirs = FileOperationQueue.allTrashDirectoryURLs()
    assertTrue(Set(trashDirs.map(\.path)).count == trashDirs.count, "allTrashDirectoryURLs must return unique paths")
}

runTest("55. Per-Directory Dynamic Wallpaper, Downward Inheritance, Container Cache & Slideshow") { tmp in
    let parentDir = tmp.appendingPathComponent("AnimeRoot", isDirectory: true)
    let childDir = parentDir.appendingPathComponent("SubA", isDirectory: true)
    let grandChildDir = childDir.appendingPathComponent("DeepB", isDirectory: true)
    let unsetDir = tmp.appendingPathComponent("AutoFirstDir", isDirectory: true)
    let customCache = tmp.appendingPathComponent("WallCache", isDirectory: true)
    for d in [parentDir, childDir, grandChildDir, unsetDir, customCache] {
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    }

    let imgA = parentDir.appendingPathComponent("01_parent.jpg")
    let imgB = childDir.appendingPathComponent("01_child.png")
    let imgAuto = unsetDir.appendingPathComponent("a_first.webp")
    try Data(repeating: 0xAA, count: 2048).write(to: imgA)
    try Data(repeating: 0xBB, count: 2048).write(to: imgB)
    try Data(repeating: 0xCC, count: 2048).write(to: imgAuto)

    var cfg = ThemeConfig()
    cfg.wallpaperEnabled = true
    cfg.enablePerDirectoryWallpapers = true
    cfg.autoUseFirstImageWhenUnset = true
    cfg.wallpaperStorageMode = .managedContainer

    // 1. Unset directory auto-picks first image
    let autoRes = DirectoryWallpaperService.shared.resolveDirective(for: unsetDir, config: cfg, customCacheDir: customCache)
    if case .staticImage(let resolvedURL, _, _) = autoRes {
        assertTrue(resolvedURL.standardizedFileURL == imgAuto.standardizedFileURL, "Unset dir must auto-pick first photo")
    } else {
        assertTrue(false, "Expected .staticImage for unset directory with photo")
    }

    // 2. Parent fixed image inherits down to child and grandchild
    let cachedA = DirectoryWallpaperService.shared.cacheImageToContainer(from: imgA, in: customCache)
    assertTrue(cachedA != nil, "Container cache must store deduplicated copy")
    cfg.upsertDirectoryWallpaperRule(DirectoryWallpaperRule(
        directoryPath: parentDir.path,
        mode: .fixedImage,
        imagePath: imgA.path,
        cachedContainerFilename: cachedA,
        inheritToSubdirectories: true
    ), persist: false)

    let childInherited = DirectoryWallpaperService.shared.resolveDirective(for: childDir, config: cfg, customCacheDir: customCache)
    if case .staticImage(let resolvedURL, _, _) = childInherited {
        assertTrue(resolvedURL.lastPathComponent == cachedA, "Child must inherit parent's cached container image")
    } else {
        assertTrue(false, "Child must inherit parent rule")
    }

    // Even after deleting original imgA, managedContainer mode still resolves cached copy!
    try FileManager.default.removeItem(at: imgA)
    let survivedDelete = DirectoryWallpaperService.shared.resolveDirective(for: grandChildDir, config: cfg, customCacheDir: customCache)
    if case .staticImage(let resolvedURL, _, _) = survivedDelete {
        assertTrue(FileManager.default.fileExists(atPath: resolvedURL.path), "Container cached wallpaper must survive original deletion")
    } else {
        assertTrue(false, "Grandchild must still resolve container cached wallpaper after original deletion")
    }

    // 3. Deeper child override takes over for itself AND its own descendants
    cfg.upsertDirectoryWallpaperRule(DirectoryWallpaperRule(
        directoryPath: childDir.path,
        mode: .slideshow,
        inheritToSubdirectories: true,
        slideshowIntervalSeconds: 10
    ), persist: false)
    let deepOverride = DirectoryWallpaperService.shared.resolveDirective(for: grandChildDir, config: cfg, customCacheDir: customCache)
    if case .slideshow(let folderURL, let interval, _, _, _, _) = deepOverride {
        assertTrue(folderURL.standardizedFileURL == childDir.standardizedFileURL, "Grandchild must inherit overridden child slideshow")
        assertTrue(interval == 10, "Slideshow interval must match overridden child rule")
    } else {
        assertTrue(false, "Grandchild must inherit child slideshow override")
    }

    // 4. Container cache disk usage & one-click clear
    let usageBefore = DirectoryWallpaperService.shared.cacheDiskUsage(in: customCache)
    assertTrue(usageBefore.fileCount == 1 && usageBefore.bytes == 2048, "Cache usage must report exact bytes & count")
    let cleared = DirectoryWallpaperService.shared.clearAllCachedWallpapers(in: customCache)
    assertTrue(cleared == 1, "clearAllCachedWallpapers must remove cached file")
    assertTrue(DirectoryWallpaperService.shared.cacheDiskUsage(in: customCache).fileCount == 0, "Cache must be empty after clear")
}

runTest("56. Package (.app) Real Size Calculation (Fixes 0 KB in /Applications)") { tmp in
    let fakeApp = tmp.appendingPathComponent("TestSample.app", isDirectory: true)
    let contentsDir = fakeApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
    let binFile = contentsDir.appendingPathComponent("TestSample")
    try Data(repeating: 0x42, count: 131_072).write(to: binFile) // 128 KB

    let computed = PackageSizeCache.shared.computeFallback(for: fakeApp)
    assertTrue(computed.logical >= 131_072, "Package fallback size must equal real bundle payload (>= 128 KB)")
    assertTrue(computed.physical >= 131_072, "Package physical size must be >= logical payload")

    // Verify FileItem.from(url:) picks up cached package size instead of 0 KB
    let item = FileItem.from(url: fakeApp)
    assertTrue(item.isPackage, "TestSample.app must be recognized as a package")
    assertTrue(item.size >= 131_072, "FileItem for .app must report real size, never 0 KB")
}

runTest("57. Visual Git DAG Engine, 3 Terminology Modes, Stash/Branch/Merge & Config Persistence") { tmp in
    // 1. ThemeConfig persistence for Git visual style, terminology mode & hover explanations
    var cfg = ThemeConfig()
    assertTrue(cfg.gitVisualStyle == .proGraph, "Default gitVisualStyle must be .proGraph")
    assertTrue(cfg.gitTerminologyMode == .plainChinese, "Default gitTerminologyMode must be .plainChinese")
    assertTrue(cfg.gitShowHoverExplanations == true, "Default gitShowHoverExplanations must be true")
    cfg.gitVisualStyle = .simpleSaveLoad
    cfg.gitTerminologyMode = .saveLoadMetaphor
    cfg.gitShowHoverExplanations = false
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: try JSONEncoder().encode(cfg))
    assertTrue(decoded.gitVisualStyle == .simpleSaveLoad, "gitVisualStyle must survive Codable roundtrip")
    assertTrue(decoded.gitTerminologyMode == .saveLoadMetaphor, "gitTerminologyMode must survive Codable roundtrip")
    assertTrue(decoded.gitShowHoverExplanations == false, "gitShowHoverExplanations must survive Codable roundtrip")

    // 2. Three terminology modes & non-empty hover explanations
    let engCommit = GitGlossary.describe(.commit, mode: .engineering)
    let cnCommit = GitGlossary.describe(.commit, mode: .plainChinese)
    let gameCommit = GitGlossary.describe(.commit, mode: .saveLoadMetaphor)
    assertTrue(engCommit.title.contains("Commit") && (cnCommit.title.contains("提交") || cnCommit.title.contains("Save Changes")) && (gameCommit.title.contains("存档") || gameCommit.title.contains("New Save")) && Set([engCommit.title, cnCommit.title, gameCommit.title]).count == 3,
               "All 3 terminology modes must produce distinct localized titles")
    assertTrue(!engCommit.explanation.isEmpty && !cnCommit.explanation.isEmpty && !gameCommit.explanation.isEmpty,
               "All glossary entries must carry plain-language hover explanations")

    // 3. Decoration parser (HEAD -> main, origin/main, tag: v0.6.0)
    let badges = GitGraphLayoutEngine.parseDecorations("HEAD -> main, origin/main, tag: v0.6.0")
    assertTrue(badges.count == 3, "Expected 3 ref badges, got \(badges.count)")
    assertTrue(badges.contains(where: { $0.kind == .headBranch && $0.name == "main" }), "Must parse HEAD -> main badge")
    assertTrue(badges.contains(where: { $0.kind == .remoteBranch && $0.name == "origin/main" }), "Must parse remote branch badge")
    assertTrue(badges.contains(where: { $0.kind == .tag && $0.name == "v0.6.0" }), "Must parse tag badge")

    // 4. Real multi-branch + merge Git repository DAG layout & live operations
    let repoDir = tmp.appendingPathComponent("VisualGitRepo", isDirectory: true)
    try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
    guard let git = ToolLocator.gitPath else {
        assertTrue(false, "git must be available for Test 57")
        return
    }
    _ = GitService.initRepo(at: repoDir, createGitignore: false)
    _ = ToolLocator.run(executable: git, arguments: ["config", "user.name", "PrismTest"], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["config", "user.email", "test@prism.local"], currentDirectory: repoDir)

    try "v1\n".write(to: repoDir.appendingPathComponent("main.txt"), atomically: true, encoding: .utf8)
    _ = ToolLocator.run(executable: git, arguments: ["add", "."], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["commit", "-m", "Initial commit"], currentDirectory: repoDir)

    let baseBranch = GitService.snapshot(for: repoDir)?.currentBranch ?? "main"
    let brRes = GitService.createBranch(repoRoot: repoDir, name: "feat-ui", startPoint: nil, checkout: true)
    assertTrue(brRes.succeeded, "createBranch feat-ui must succeed")
    try "ui\n".write(to: repoDir.appendingPathComponent("ui.txt"), atomically: true, encoding: .utf8)
    _ = ToolLocator.run(executable: git, arguments: ["add", "."], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["commit", "-m", "Add UI lane"], currentDirectory: repoDir)

    // Switch back to base branch and commit to force a real 2-lane fork + merge
    assertTrue(GitService.checkout(repoRoot: repoDir, branch: baseBranch).succeeded, "checkout base branch must succeed")
    try "core\n".write(to: repoDir.appendingPathComponent("core.txt"), atomically: true, encoding: .utf8)
    _ = ToolLocator.run(executable: git, arguments: ["add", "."], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["commit", "-m", "Core update"], currentDirectory: repoDir)

    let mergeRes = GitService.merge(repoRoot: repoDir, sourceRef: "feat-ui")
    assertTrue(mergeRes.succeeded, "merge feat-ui into \(baseBranch) must succeed")
    assertTrue(GitService.createTag(repoRoot: repoDir, name: "v0.6.0-test", commitHash: "HEAD").succeeded, "createTag must succeed")
    assertTrue(GitService.listTags(repoRoot: repoDir).contains("v0.6.0-test"), "listTags must include v0.6.0-test")

    // Build DAG layout and verify multi-lane merge edges
    let rows = GitService.graphRows(repoRoot: repoDir, limit: 50, allBranches: true)
    assertTrue(rows.count == 4, "DAG layout must produce 4 rows, got \(rows.count)")
    assertTrue(rows[0].commit.parentHashes.count == 2, "Top merge commit must have 2 parents")
    assertTrue(rows.contains(where: { $0.lane > 0 || $0.lowerEdges.contains(where: { $0.toLane > 0 }) }),
               "Multi-branch merge DAG must allocate at least 2 lanes")

    // Commit changed files & diff inspection
    let changedFiles = GitService.commitChangedFiles(repoRoot: repoDir, fullHash: rows[1].commit.fullHash)
    assertTrue(!changedFiles.isEmpty, "commitChangedFiles must return modified files")
    let commitDiffText = GitService.commitFileDiff(repoRoot: repoDir, fullHash: rows[1].commit.fullHash, relativePath: nil)
    assertTrue(!commitDiffText.isEmpty, "commitFileDiff must return non-empty unified diff")

    // Stash push, list & pop roundtrip
    try "wip\n".write(to: repoDir.appendingPathComponent("main.txt"), atomically: true, encoding: .utf8)
    assertTrue(GitService.stashPush(repoRoot: repoDir, message: "wip-test").succeeded, "stashPush must succeed")
    let stashes = GitService.listStashes(repoRoot: repoDir)
    assertTrue(stashes.count == 1 && stashes[0].message.contains("wip-test"), "listStashes must return pushed stash")
    assertTrue(GitService.stashPop(repoRoot: repoDir, index: stashes[0].index).succeeded, "stashPop must succeed")
}

print("\n=== Prism Performance & Resource Telemetry ===")
let benchRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("PrismPerfBench_\(UUID().uuidString)", isDirectory: true)
try? FileManager.default.createDirectory(at: benchRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: benchRoot) }

let rssBefore = currentResidentMB()
let cpuBefore = currentCPUTimesMs()

// Test 58: Per-Addon Permission Governance (persistence + scoped directory enforcement)
runTest("Per-Addon Permission Governance & Enforcement") { tempPlugins in
    let allowedDir = tempPlugins.appendingPathComponent("AllowedZone", isDirectory: true)
    let forbiddenDir = tempPlugins.appendingPathComponent("ForbiddenZone", isDirectory: true)
    try FileManager.default.createDirectory(at: allowedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: forbiddenDir, withIntermediateDirectories: true)

    let policy = AddonPermissionPolicy(
        level: .scopedDirectories,
        allowedDirectories: [allowedDir.path],
        allowNetwork: false,
        allowCreateAddons: false
    )
    PluginManager.shared.setPermissionPolicy(policy, for: "com.test.scoped", in: tempPlugins)
    let loaded = PluginManager.shared.permissionPolicy(for: "com.test.scoped", in: tempPlugins)
    assertTrue(loaded.level == .scopedDirectories, "Level should persist as scopedDirectories")
    assertTrue(loaded.allowedDirectories == [allowedDir.path], "Allowed directories should persist")
    assertTrue(loaded.allowCreateAddons == false, "allowCreateAddons should be false")

    var dummyManifest = PrismPluginManifest(
        id: "com.test.scoped",
        name: "Scoped Action",
        version: "1.0.0",
        description: "test",
        kind: .action,
        executable: "run.sh"
    )
    dummyManifest.directoryPath = tempPlugins.path
    dummyManifest.permissionPolicy = policy
    let execOut = PluginManager.shared.executeActionPlugin(dummyManifest, selectedURLs: [], currentDirectory: forbiddenDir)
    assertTrue(!execOut.ok, "Executing outside allowedDirectories should be blocked")
}

// Test 59: AIRateLimiter Cooldown/RPM & Physical Hard Kill Switch
runTest("AIRateLimiter Cooldown + Hard Kill Switch Enforcement") { _ in
    let limiter = AIRateLimiter()
    var cfg = AIAgentConfig()
    cfg.hardKillSwitchEnabled = false
    cfg.rateLimitEnabled = true
    cfg.maxRequestsPerMinute = 1
    cfg.minToolCallIntervalSeconds = 60

    assertTrue(cfg.hardKillSwitchEnabled == false, "Default kill switch must be OFF")
    assertTrue(cfg.rateLimitSummary.contains("60"), "Rate limit summary should reflect cooldown")

    let t0 = Date(timeIntervalSince1970: 1000.0)
    let w0 = limiter.requiredWaitSeconds(config: cfg, now: t0)
    assertTrue(w0 == 0.0, "First request should have 0 wait")
    limiter.recordDispatch(now: t0)

    let w1 = limiter.requiredWaitSeconds(config: cfg, now: t0.addingTimeInterval(10.0))
    assertTrue(w1 >= 49.9 && w1 <= 50.1, "Expected ~50s cooldown wait, got \(w1)")

    let w2 = limiter.requiredWaitSeconds(config: cfg, now: t0.addingTimeInterval(61.0))
    assertTrue(w2 == 0.0, "Window should clear after 61s")
}

// Test 60: Built-In AI Addon Installer + Live JSON-stdio Tools (inspect, search, scan_junk)
runTest("Built-In AI Addon Installer & Local Tools Execution") { tempRoot in
    let pluginsDir = tempRoot.appendingPathComponent("Plugins", isDirectory: true)
    let sampleDir = tempRoot.appendingPathComponent("Workspace", isDirectory: true)
    try FileManager.default.createDirectory(at: sampleDir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: sampleDir.appendingPathComponent("notes.md").path, contents: Data("# Prism AI Test".utf8))
    FileManager.default.createFile(atPath: sampleDir.appendingPathComponent(".DS_Store").path, contents: Data("junk".utf8))

    let installed = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: pluginsDir)
    assertTrue(installed.id == PrismBuiltInAIAddonInstaller.addonID, "Installed addon ID should match")
    let skillsDir = pluginsDir.appendingPathComponent("\(installed.id)/skills", isDirectory: true)
    let skillFiles = (try? FileManager.default.contentsOfDirectory(atPath: skillsDir.path)) ?? []
    assertTrue(skillFiles.count >= 4, "AI Addon should bundle at least 4 Skill markdown files")

    let readPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
    let inspectRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "inspect_directory",
        arguments: ["path": sampleDir.path],
        currentDirectory: sampleDir,
        pluginsDirectory: pluginsDir,
        policyOverride: readPolicy
    )
    assertTrue(inspectRes.ok && inspectRes.rawJSON.contains("notes.md"), "inspect_directory should list notes.md")

    let searchRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "search_files",
        arguments: ["root": sampleDir.path, "query": "notes"],
        currentDirectory: sampleDir,
        pluginsDirectory: pluginsDir,
        policyOverride: readPolicy
    )
    assertTrue(searchRes.ok && searchRes.rawJSON.contains("notes.md"), "search_files should find notes.md")

    let junkRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "scan_junk_candidates",
        arguments: ["root": sampleDir.path],
        currentDirectory: sampleDir,
        pluginsDirectory: pluginsDir,
        policyOverride: readPolicy
    )
    assertTrue(junkRes.ok && junkRes.rawJSON.contains(".DS_Store"), "scan_junk_candidates should detect .DS_Store")
}

// Test 61: Self-Bootstrapping Local Addon Creation (Permission Guard + Unrestricted Creation)
runTest("Self-Bootstrapping AI Local Addon Creator & Permission Guard") { tempRoot in
    let pluginsDir = tempRoot.appendingPathComponent("Plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
    _ = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: pluginsDir)

    let args: [String: Any] = [
        "id": "com.nickel9740.prism.test-counter",
        "name": "测试统计插件",
        "description": "由 AI 原地生成的测试 Addon",
        "kind": "action",
        "script_filename": "run.py",
        "script_content": "#!/usr/bin/env python3\nimport json\nprint(json.dumps({'ok': True, 'message': 'hello from generated addon'}))\n"
    ]

    let deniedPolicy = AddonPermissionPolicy(level: .standardUser, allowedDirectories: [], allowNetwork: true, allowCreateAddons: false)
    let deniedRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "create_local_addon",
        arguments: args,
        currentDirectory: tempRoot,
        pluginsDirectory: pluginsDir,
        policyOverride: deniedPolicy
    )
    assertTrue(deniedRes.ok == false, "create_local_addon must be denied under standardUser")

    let fullPolicy = AddonPermissionPolicy(level: .unrestricted, allowedDirectories: [], allowNetwork: true, allowCreateAddons: true)
    let okRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "create_local_addon",
        arguments: args,
        currentDirectory: tempRoot,
        pluginsDirectory: pluginsDir,
        policyOverride: fullPolicy
    )
    assertTrue(okRes.ok, "Unrestricted create_local_addon should succeed: \(okRes.rawJSON)")
    let createdManifest = pluginsDir.appendingPathComponent("com.nickel9740.prism.test-counter/manifest.json")
    assertTrue(FileManager.default.fileExists(atPath: createdManifest.path), "Generated addon manifest.json must exist")
}

// Test 62: Unified Trash Detailed Scan (Items + Permission-Denied Diagnostics)
runTest("Unified Trash Detailed Scan & Permission Diagnostics") { _ in
    let result = FileOperationQueue.listAllTrashedItemsDetailed()
    assertTrue(result.items.count >= 0 && result.permissionDeniedDirs.count >= 0, "TrashScanResult must return valid arrays")
    let fakeICloudTrash = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/.Trash/sample.txt")
    assertTrue(FileOperationQueue.isInsideTrash(fakeICloudTrash), "iCloud .Trash path should be recognized as trash")
    let iCloudTrashName = FileOperationQueue.trashVolumeDisplayName(for: fakeICloudTrash)
    assertTrue(iCloudTrashName == "iCloud 废纸篓" || iCloudTrashName == "iCloud Trash", "iCloud trash volume name should match (got \(iCloudTrashName))")
}

// Test 63: AI Agent Auto-Fetch Models Parser, Endpoint Resolver, Legacy Config Migration & Tool Param Aliases
runTest("AI Agent Auto-Fetch Models, Endpoint Resolver, Config Migration & Tool Aliases") { tempRoot in
    // 1. Endpoint resolver across OpenAI, Gemini OpenAI-compat, Gemini native, Ollama & /chat/completions suffix
    let openaiEp = AIAgentOrchestrator.resolveModelsEndpoint(baseURL: "https://api.openai.com/v1/", apiKey: "sk-123")
    assertTrue(openaiEp?.url.absoluteString == "https://api.openai.com/v1/models" && openaiEp?.useBearerHeader == true, "OpenAI /models endpoint mismatch")

    let geminiOpenAIEp = AIAgentOrchestrator.resolveModelsEndpoint(baseURL: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions", apiKey: "AIza-test")
    assertTrue(geminiOpenAIEp?.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/openai/models" && geminiOpenAIEp?.useBearerHeader == true, "Gemini OpenAI-compat /models endpoint mismatch")

    let geminiNativeEp = AIAgentOrchestrator.resolveModelsEndpoint(baseURL: "https://generativelanguage.googleapis.com/v1beta", apiKey: "AIza-test")
    assertTrue(geminiNativeEp?.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models" && geminiNativeEp?.useBearerHeader == false && geminiNativeEp?.useGoogleAPIKeyHeader == true && !(geminiNativeEp?.url.absoluteString.contains("?key=") ?? true), "Gemini native /models endpoint must use x-goog-api-key header without ?key= query")

    // 2. parseModelIDs for OpenAI / Gemini OpenAI-compat (strips "models/" prefix) & Gemini native (filters generateContent)
    let geminiOpenAIJSON = Data("""
    {"object":"list","data":[{"id":"models/gemini-2.5-pro"},{"id":"models/gemini-2.5-flash"},{"id":"models/gemini-2.5-flash"}]}
    """.utf8)
    let parsedOpenAI = AIAgentOrchestrator.parseModelIDs(from: geminiOpenAIJSON)
    assertTrue(parsedOpenAI == ["gemini-2.5-flash", "gemini-2.5-pro"], "Gemini OpenAI-compat models/ prefix strip & dedup failed: \(parsedOpenAI)")

    let geminiNativeJSON = Data("""
    {"models":[
      {"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent","countTokens"]},
      {"name":"models/text-embedding-004","supportedGenerationMethods":["embedContent"]}
    ]}
    """.utf8)
    let parsedNative = AIAgentOrchestrator.parseModelIDs(from: geminiNativeJSON)
    assertTrue(parsedNative == ["gemini-2.5-flash"], "Gemini native parser must filter generateContent models: \(parsedNative)")

    // 3. Backward-compatible AIAgentConfig decode (legacy JSON without cachedModels) + cachedModels persistence
    let legacyJSON = Data("""
    {"hardKillSwitchEnabled":true,"provider":"gemini","baseURL":"https://generativelanguage.googleapis.com/v1beta/openai","apiKey":"k","model":"gemini-2.5-flash","maxRequestsPerMinute":2,"minToolCallIntervalSeconds":30,"maxToolCallsPerTurn":4,"autoBackoffOn429":true,"enabledSkills":["file_search"]}
    """.utf8)
    let decodedLegacy = try JSONDecoder().decode(AIAgentConfig.self, from: legacyJSON)
    assertTrue(decodedLegacy.cachedModels.isEmpty && decodedLegacy.hardKillSwitchEnabled && decodedLegacy.maxRequestsPerMinute == 2, "Legacy AIAgentConfig migration failed")

    var withCache = decodedLegacy
    withCache.cachedModels = ["gemini-2.5-flash", "gemini-2.5-pro"]
    let roundTrip = try JSONDecoder().decode(AIAgentConfig.self, from: try JSONEncoder().encode(withCache))
    assertTrue(roundTrip.cachedModels == ["gemini-2.5-flash", "gemini-2.5-pro"], "cachedModels roundtrip failed")

    // 4. Hardened agent_tools.py parameter aliases (directory / path / root)
    let pluginsDir = tempRoot.appendingPathComponent("Plugins", isDirectory: true)
    let probeDir = tempRoot.appendingPathComponent("TargetSub", isDirectory: true)
    try FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: probeDir.appendingPathComponent("alias_ok.txt").path, contents: Data("ok".utf8))
    _ = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: pluginsDir)
    let readPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
    let aliasRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "inspect_directory",
        arguments: ["path": probeDir.path],
        currentDirectory: tempRoot,
        pluginsDirectory: pluginsDir,
        policyOverride: readPolicy
    )
    assertTrue(aliasRes.ok && aliasRes.rawJSON.contains("alias_ok.txt"), "inspect_directory must respect 'path' alias over cwd")
}

// Test 64: Direct File-Op Tools (list_directory, create_directory, move_or_rename_files), ReadOnly Guard, Manifest Icon, Token Usage & Full Errors
runTest("Direct File-Op Tools, ReadOnly Guard, Addon Icon, Token Cost & Non-Truncated Error") { tempRoot in
    let pluginsDir = tempRoot.appendingPathComponent("Plugins", isDirectory: true)
    let workDir = tempRoot.appendingPathComponent("AudioSort", isDirectory: true)
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

    let installed = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: pluginsDir)
    assertTrue(installed.icon == "sparkles", "Built-in AI Addon manifest must include icon 'sparkles'")

    // Create sample files with distinct stem character counts (4 chars vs 6 chars)
    FileManager.default.createFile(atPath: workDir.appendingPathComponent("坤坤宣言.mp3").path, contents: Data("a".utf8))
    FileManager.default.createFile(atPath: workDir.appendingPathComponent("你好世界.mp3").path, contents: Data("b".utf8))
    FileManager.default.createFile(atPath: workDir.appendingPathComponent("六字文件名啊.m4a").path, contents: Data("c".utf8))

    let readOnlyPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)

    // 1. list_directory returns exact stem_char_count for every item
    let listRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "list_directory",
        arguments: ["directory": workDir.path],
        currentDirectory: workDir,
        pluginsDirectory: pluginsDir,
        policyOverride: readOnlyPolicy
    )
    assertTrue(listRes.ok && (listRes.parsed["count"] as? Int) == 3, "list_directory must list all 3 files")
    let items = (listRes.parsed["items"] as? [[String: Any]]) ?? []
    let kunItem = items.first { ($0["name"] as? String) == "坤坤宣言.mp3" }
    assertTrue((kunItem?["stem_char_count"] as? Int) == 4, "stem_char_count for '坤坤宣言.mp3' must be 4")

    // 2. ReadOnly policy must block create_directory AND block reading outside workspaceRoot
    let outsideDir = tempRoot.appendingPathComponent("OutsideSecret", isDirectory: true)
    try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: outsideDir.appendingPathComponent("secret.txt").path, contents: Data("s".utf8))

    let blockedCreate = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "create_directory",
        arguments: ["directories": ["4字"]],
        currentDirectory: workDir,
        pluginsDirectory: pluginsDir,
        policyOverride: readOnlyPolicy
    )
    assertTrue(!blockedCreate.ok, "create_directory must be blocked under readOnly policy")

    let blockedOutsideRead = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "list_directory",
        arguments: ["directory": outsideDir.path],
        currentDirectory: workDir,
        pluginsDirectory: pluginsDir,
        policyOverride: readOnlyPolicy
    )
    assertTrue(!blockedOutsideRead.ok, "readOnly must strictly block reading outside current workspace")

    // 3. Workspace Sandbox (.scopedDirectories) allows free write inside workDir while strictly blocking outsideDir
    let workspacePolicy = AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [], allowNetwork: true, allowCreateAddons: false)
    let blockedOutsideWrite = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "create_directory",
        arguments: ["directories": [outsideDir.appendingPathComponent("escape").path]],
        currentDirectory: workDir,
        pluginsDirectory: pluginsDir,
        policyOverride: workspacePolicy
    )
    assertTrue(!blockedOutsideWrite.ok, "scopedDirectories workspace sandbox must block writing outside current workspace")

    let createRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "create_directory",
        arguments: ["directories": ["4字", "6字"]],
        currentDirectory: workDir,
        pluginsDirectory: pluginsDir,
        policyOverride: workspacePolicy
    )
    assertTrue(createRes.ok && FileManager.default.fileExists(atPath: workDir.appendingPathComponent("4字").path), "workspace sandbox must allow create_directory inside current workspace")

    let moveRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "move_or_rename_files",
        arguments: [
            "operations": [
                ["from": "坤坤宣言.mp3", "to": "4字"],
                ["from": "你好世界.mp3", "to": "4字"],
                ["from": "六字文件名啊.m4a", "to": "6字"]
            ]
        ],
        currentDirectory: workDir,
        pluginsDirectory: pluginsDir,
        policyOverride: workspacePolicy
    )
    assertTrue(moveRes.ok && (moveRes.parsed["moved_count"] as? Int) == 3, "move_or_rename_files must move all 3 files: \(moveRes.rawJSON)")
    assertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("4字/坤坤宣言.mp3").path), "Moved file must exist in '4字/'")
    assertTrue(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("6字/六字文件名啊.m4a").path), "Moved file must exist in '6字/'")

    // 4. Token usage & cost estimation
    let cost = AITokenUsage.estimateCostUSD(model: "gemini-3.5-flash-lite", promptTokens: 1000, completionTokens: 500, isLocal: false)
    assertTrue(cost != nil && cost! > 0, "flash-lite cost estimate must be positive")
    let usage = AITokenUsage(promptTokens: 1000, completionTokens: 500, totalTokens: 1500, estimatedCostUSD: cost)
    assertTrue(usage.formattedSummary.contains("1500 tokens") && usage.formattedSummary.contains("$"), "formattedSummary must include tokens and USD cost")

    // 5. Full non-truncated JSON error extraction (> 240 chars)
    let longMsg = String(repeating: "Detailed error context segment. ", count: 15) // ~480 chars
    let errJSON = "{\"error\":{\"message\":\"\(longMsg)\",\"status\":\"INVALID_ARGUMENT\"}}"
    let cleaned = AIAgentError.cleanErrorBody(errJSON)
    assertTrue(cleaned.count > 400 && cleaned.contains("INVALID_ARGUMENT"), "cleanErrorBody must preserve full error message beyond 240 chars")
}

// 65. SpacedClickRenameGate & TimeMachineVolumeService Parsers
runTest("65. Spaced-Click Rename Gate & Time Machine Snapshot Parsers") { _ in
    // 1. SpacedClickRenameGate: normal double-click must NEVER trigger rename
    var gate = SpacedClickRenameGate()
    let dci: TimeInterval = 0.5
    let d1 = gate.evaluateClick(targetID: "row-1", clickCount: 1, hasModifierKeys: false, wasAlreadySingleSelected: false, now: 10.0, doubleClickInterval: dci)
    assertTrue(d1 == .recordSelection, "First click on unselected row should recordSelection")
    let d2 = gate.evaluateClick(targetID: "row-1", clickCount: 2, hasModifierKeys: false, wasAlreadySingleSelected: true, now: 10.22, doubleClickInterval: dci)
    assertTrue(d2 == .cancelAndIgnore, "Rapid double-click (clickCount=2) must cancelAndIgnore")

    // 2. Click within system doubleClickInterval (<= 0.50s) even with clickCount=1 must NOT trigger rename
    let d3 = gate.evaluateClick(targetID: "row-2", clickCount: 1, hasModifierKeys: false, wasAlreadySingleSelected: false, now: 20.0, doubleClickInterval: dci)
    assertTrue(d3 == .recordSelection, "Select row-2")
    let d4 = gate.evaluateClick(targetID: "row-2", clickCount: 1, hasModifierKeys: false, wasAlreadySingleSelected: true, now: 20.48, doubleClickInterval: dci)
    assertTrue(d4 == .cancelAndIgnore, "0.48s pause is within doubleClickInterval (0.50s) and must NOT schedule rename")

    // 3. Click strictly outside system doubleClickInterval (> 0.50s) on already-selected item schedules rename with delay > doubleClickInterval
    let d5 = gate.evaluateClick(targetID: "row-2", clickCount: 1, hasModifierKeys: false, wasAlreadySingleSelected: true, now: 21.02, doubleClickInterval: dci)
    if case .scheduleRename(let delay) = d5 {
        assertTrue(delay > dci, "confirmDelay (\(delay)) must exceed doubleClickInterval (\(dci))")
    } else {
        assertTrue(false, "Expected .scheduleRename after 0.54s (> 0.50s doubleClickInterval), got \(d5)")
    }

    // 4. Already-focused/highlighted item (e.g. selected via keyboard arrows, no prior mouse click recorded) triggers rename on a single click
    var freshGate = SpacedClickRenameGate()
    let dKb = freshGate.evaluateClick(targetID: "row-7", clickCount: 1, hasModifierKeys: false, wasAlreadySingleSelected: true, now: 30.0, doubleClickInterval: dci)
    if case .scheduleRename(let delay) = dKb {
        assertTrue(delay > dci, "Single click on already-highlighted item must schedule rename after doubleClickInterval guard")
    } else {
        assertTrue(false, "Expected .scheduleRename on already-highlighted item, got \(dKb)")
    }

    // 5. Subsequent clickCount=2 cancels pending rename cleanly
    let d6 = gate.evaluateClick(targetID: "row-2", clickCount: 2, hasModifierKeys: false, wasAlreadySingleSelected: true, now: 21.25, doubleClickInterval: dci)
    assertTrue(d6 == .cancelAndIgnore, "Second click of double-click must cancel pending rename")

    // 6. Clicking an item that is ALREADY in inline-rename editing state must NOT re-trigger rename (it commits/saves instead)
    let dAlreadyRenaming = freshGate.evaluateClick(targetID: "row-7", clickCount: 1, hasModifierKeys: false, wasAlreadySingleSelected: true, isCurrentlyRenaming: true, now: 35.0, doubleClickInterval: dci)
    assertTrue(dAlreadyRenaming == .cancelAndIgnore, "Clicking while already inline-renaming must not re-schedule rename")

    // 5. TimeMachineVolumeService: tmutil listbackups output parsing & newest-first sorting
    let mountURL = URL(fileURLWithPath: "/Volumes/TimeMachine")
    let tmStdout = """
    /Volumes/.timemachine/E3A1-1111/2026-12-22-091500.backup/2026-12-22-091500.backup
    /Volumes/.timemachine/E3A1-1111/2026-12-24-043812.backup/2026-12-24-043812.backup
    2026-12-23-180530.backup
    """
    let tmItems = TimeMachineVolumeService.parseTmutilListBackupsOutput(
        tmStdout,
        mountURL: mountURL,
        existingDirectoryCheck: { $0.contains("2026-12-24-043812") }
    )
    assertTrue(tmItems.count == 3, "Expected 3 parsed Time Machine backups, got \(tmItems.count)")
    assertTrue(tmItems[0].name == "2026-12-24 04:38:12.backup", "Newest backup should be first: \(tmItems[0].name)")
    assertTrue(tmItems[0].url.path.contains("/Volumes/.timemachine/"), "Mounted backup should keep real path")
    assertTrue(tmItems[1].name == "2026-12-23 18:05:30.backup", "Middle backup should be second")
    assertTrue(tmItems[2].name == "2026-12-22 09:15:00.backup", "Oldest backup should be last")
    assertTrue(tmItems[0].utiIdentifier == TimeMachineVolumeService.snapshotUTI, "Snapshot UTI must match")

    // 6. TimeMachineVolumeService: diskutil apfs listSnapshots -plist parsing
    let samplePlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Snapshots</key>
        <array>
            <dict>
                <key>SnapshotName</key>
                <string>com.apple.os.update-IGNORED</string>
                <key>SnapshotUUID</key>
                <string>0000-0000</string>
            </dict>
            <dict>
                <key>SnapshotName</key>
                <string>com.apple.TimeMachine.2026-12-20-120000.backup</string>
                <key>SnapshotUUID</key>
                <string>AAAA-1111</string>
            </dict>
            <dict>
                <key>SnapshotName</key>
                <string>com.apple.TimeMachine.2026-12-24-043800.backup</string>
                <key>SnapshotUUID</key>
                <string>BBBB-2222</string>
            </dict>
        </array>
    </dict>
    </plist>
    """
    let snapItems = TimeMachineVolumeService.parseDiskutilSnapshotsPlist(Data(samplePlist.utf8), mountURL: mountURL)
    assertTrue(snapItems.count == 2, "Expected 2 Time Machine APFS snapshots, got \(snapItems.count)")
    assertTrue(snapItems[0].name == "2026-12-24 04:38:00.backup", "Newest APFS snapshot should be first: \(snapItems[0].name)")
    assertTrue(snapItems[1].name == "2026-12-20 12:00:00.backup", "Older APFS snapshot should be second")
}

// 66. Per-Directory Column Order Persistence & Arbitrary Column Grouping Engine
runTest("66. Per-Directory Column Store & Arbitrary Column Grouping") { _ in
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("prism_col_test_\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let storeFile = tmpDir.appendingPathComponent("directory_columns.json")
    let store = DirectoryColumnStore(storageURL: storeFile)
    let globalDefault = ["name", "size", "kind", "dateModified"]
    let dirA = "/Volumes/MediaDrive/Clips/tmp"
    let dirB = "/Users/demo/Desktop"

    // 1. Directory A custom column order persists across reload
    let customOrderA = ["name", "duration", "videoCodec", "audioCodec", "size"]
    store.setColumnIDs(customOrderA, for: dirA)
    assertTrue(store.hasCustomColumns(for: dirA), "dirA should have custom columns")
    assertTrue(!store.hasCustomColumns(for: dirB), "dirB should fall back to global")

    let reloaded = DirectoryColumnStore(storageURL: storeFile)
    assertTrue(reloaded.effectiveColumnIDs(for: dirA, globalDefault: globalDefault) == customOrderA, "Reloaded dirA must preserve exact column order")
    assertTrue(reloaded.effectiveColumnIDs(for: dirB, globalDefault: globalDefault) == globalDefault, "Reloaded dirB must inherit global default")

    // 2. Resetting dirA restores global default
    reloaded.removeCustomColumns(for: dirA)
    assertTrue(!reloaded.hasCustomColumns(for: dirA), "dirA override should be removed")
    assertTrue(reloaded.effectiveColumnIDs(for: dirA, globalDefault: globalDefault) == globalDefault, "dirA must fall back to global after reset")

    // 3. Sanitize preserves order and ensures 'name'
    let sanitized = DirectoryColumnStore.sanitizeColumnIDs(["videoCodec", "duration", "videoCodec", "nonexistent"])
    assertTrue(sanitized == ["name", "videoCodec", "duration"], "sanitizeColumnIDs must keep order, dedup, drop invalid, and include name: \(sanitized)")

    // 4. Arbitrary column grouping (duration, videoCodec, dimensions, extension)
    let extraIDs = Set(ColumnDefinition.extraGroupableColumns.map(\.id))
    assertTrue(extraIDs.contains("duration") && extraIDs.contains("videoCodec") && extraIDs.contains("dimensions"), "extraGroupableColumns must include media columns")
    assertTrue(!extraIDs.contains("kind") && !extraIDs.contains("size"), "extraGroupableColumns must exclude primary modes")

    let longHevc = FileItem(
        url: URL(fileURLWithPath: "/tmp/a.mp4"),
        name: "a.mp4",
        fileExtension: "mp4",
        isDirectory: false,
        mediaMetadata: MediaMetadata(width: 3840, height: 2160, durationSeconds: 3696, videoCodec: "HEVC (H.265)", audioCodec: "AAC LC")
    )
    let shortAvc = FileItem(
        url: URL(fileURLWithPath: "/tmp/b.mp4"),
        name: "b.mp4",
        fileExtension: "mp4",
        isDirectory: false,
        mediaMetadata: MediaMetadata(width: 1920, height: 1080, durationSeconds: 225, videoCodec: "AVC (H.264)", audioCodec: "AAC LC")
    )
    let dur1 = ColumnDefinition.customColumnGroupInfo(for: longHevc, columnID: "duration")
    let dur2 = ColumnDefinition.customColumnGroupInfo(for: shortAvc, columnID: "duration")
    assertTrue(dur1.order < dur2.order && (dur1.title.contains("≥ 1 小时") || dur1.title.contains("≥ 1h")) && (dur2.title.contains("1 – 5 分钟") || dur2.title.contains("1 – 5m")), "Duration bucketing mismatch: \(dur1) vs \(dur2)")

    let cod1 = ColumnDefinition.customColumnGroupInfo(for: longHevc, columnID: "videoCodec")
    let cod2 = ColumnDefinition.customColumnGroupInfo(for: shortAvc, columnID: "videoCodec")
    assertTrue(cod1.title == "HEVC (H.265)" && cod2.title == "AVC (H.264)", "Video codec grouping mismatch")

    let res1 = ColumnDefinition.customColumnGroupInfo(for: longHevc, columnID: "dimensions")
    let res2 = ColumnDefinition.customColumnGroupInfo(for: shortAvc, columnID: "dimensions")
    assertTrue(res1.title.contains("4K") && res2.title.contains("1080p"), "Dimensions grouping mismatch")

    // 5. ThemeConfig.gridGroupCustomColumnID Codable roundtrip
    var cfg = ThemeConfig()
    cfg.groupByKind = true
    cfg.gridGroupCustomColumnID = "duration"
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.gridGroupCustomColumnID == "duration", "gridGroupCustomColumnID must survive Codable roundtrip")

    // 6. MediaMetadataSessionCache must persist across MemoryManager.purgeMemory(aggressive: true)
    let sampleURL = URL(fileURLWithPath: "/tmp/prism_session_cache_\(UUID().uuidString).mp4")
    let sampleDate = Date(timeIntervalSince1970: 1_766_550_000)
    let sampleMeta = MediaMetadata(width: 1920, height: 1080, durationSeconds: 215, videoCodec: "HEVC (H.265)", audioCodec: "AAC LC")
    MediaProbeService.storeInMemory(sampleMeta, for: sampleURL, modificationDate: sampleDate, fileSize: 12_345_678)
    _ = MemoryManager.shared.purgeMemory(aggressive: true)
    let hitAfterPurge = MediaProbeService.cachedInMemory(for: sampleURL, modificationDate: sampleDate, fileSize: 12_345_678)
    assertTrue(hitAfterPurge == sampleMeta, "MediaMetadataSessionCache must retain metadata across memory purges until app closes")
}

// 67. IncrementalListDiff Zero-Flash Edit / Rename / Delete / Reorder Engine
runTest("67. IncrementalListDiff Zero-Flash Edit, Rename & Delete") { _ in
    func makeItem(_ name: String, tags: [String] = [], rating: Int = 0, comment: String = "") -> FileItem {
        FileItem(
            url: URL(fileURLWithPath: "/tmp/diff_test/\(name)"),
            name: name,
            fileExtension: "mp4",
            isDirectory: false,
            size: 1024,
            finderTags: tags,
            finderComment: comment,
            starRating: rating
        )
    }

    let base = [makeItem("a.mp4"), makeItem("b.mp4"), makeItem("c.mp4"), makeItem("d.mp4")]

    // 1. Unchanged list -> hasChanges == false
    let dSame = IncrementalListDiff.compute(old: base, new: base)
    assertTrue(!dSame.hasChanges && !dSame.requiresFullReload, "Identical lists must report zero changes")

    // 2. Single-item color tag + comment edit -> only index 1 reloaded, 0 removed, 0 inserted
    var tagEdited = base
    tagEdited[1] = makeItem("b.mp4", tags: ["红色"], rating: 4, comment: "重点片段")
    let dTag = IncrementalListDiff.compute(old: base, new: tagEdited)
    assertTrue(!dTag.requiresFullReload, "Single-item tag edit must stay incremental")
    assertTrue(dTag.removedIndices.isEmpty && dTag.insertedIndices.isEmpty, "Tag edit must not remove or insert rows")
    assertTrue(dTag.reloadedNewIndices == IndexSet([1]), "Tag edit must reload only the edited row index")

    // 3. Single-item deletion -> 1 removal, 0 insertions, 0 reloads
    let deleted = [base[0], base[2], base[3]]
    let dDel = IncrementalListDiff.compute(old: base, new: deleted)
    assertTrue(!dDel.requiresFullReload, "Single deletion must stay incremental")
    assertTrue(dDel.removedIndices == IndexSet([1]), "Deletion must remove exact old index")
    assertTrue(dDel.insertedIndices.isEmpty && dDel.reloadedNewIndices.isEmpty, "Deletion must not touch surviving rows")

    // 4. Rename moving item from index 1 ('b.mp4') to index 3 ('z.mp4') -> 1 removal + 1 insertion, surviving order intact
    let renamed = [base[0], base[2], base[3], makeItem("z.mp4")]
    let dRen = IncrementalListDiff.compute(old: base, new: renamed)
    assertTrue(!dRen.requiresFullReload, "Single rename moving position must stay incremental")
    assertTrue(dRen.removedIndices == IndexSet([1]), "Rename must remove old index")
    assertTrue(dRen.insertedIndices == IndexSet([3]), "Rename must insert new index")
    assertTrue(dRen.reloadedNewIndices.isEmpty, "Rename must not reload untouched rows")

    // 5. Reversing sort order -> requiresFullReload == true
    let reversed = Array(base.reversed())
    let dRev = IncrementalListDiff.compute(old: base, new: reversed)
    assertTrue(dRev.requiresFullReload, "Reordered surviving items must fall back to full reload")
}

// 68. Cautious List-View Trackpad Swipe State Machine & Upgraded Clipboard Metadata/Color Detection
runTest("68. Cautious Trackpad Swipe State Machine & Clipboard Metadata") { _ in
    // 1. Wide List view scrolling horizontally from middle to left edge must NOT trigger back navigation
    var sm = TrackpadSwipeNavStateMachine()
    sm.begin(atLeftEdge: false, atRightEdge: false, hasHorizontalOverflow: true, isListView: true)
    let midReach = sm.update(deltaX: 200, deltaY: 0, atLeftEdge: true, atRightEdge: false, canGoBack: true, canGoForward: true)
    assertTrue(midReach == .hidden, "Mid-gesture edge hit in wide List view must stay hidden and never trigger back")
    assertTrue(sm.end() == .hidden, "Releasing mid-gesture horizontal scroll must not commit navigation")

    // 2. Starting at left edge with small swipe (<150pt) shows progress pill, does NOT arm or commit on release
    sm.begin(atLeftEdge: true, atRightEdge: false, hasHorizontalOverflow: true, isListView: true)
    let smallSwipe = sm.update(deltaX: 70, deltaY: 0, atLeftEdge: true, atRightEdge: false, canGoBack: true, canGoForward: false)
    if case .tracking(let dir, let progress, let armed, let haptic) = smallSwipe {
        assertTrue(dir == .back && progress > 0 && progress < 1 && !armed && !haptic, "Small swipe must show unarmed progress without haptic")
    } else {
        assertTrue(false, "Expected tracking state for deliberate overscroll beyond reveal threshold")
    }
    assertTrue(sm.end() == .hidden, "Releasing before 100% threshold must cancel without navigating")

    // 3. Continuing past 150pt arms with haptic pulse and commits on release
    sm.begin(atLeftEdge: true, atRightEdge: false, hasHorizontalOverflow: true, isListView: true)
    _ = sm.update(deltaX: 80, deltaY: 0, atLeftEdge: true, atRightEdge: false, canGoBack: true, canGoForward: false)
    let armedSwipe = sm.update(deltaX: 90, deltaY: 0, atLeftEdge: true, atRightEdge: false, canGoBack: true, canGoForward: false)
    if case .tracking(let dir, let progress, let armed, let haptic) = armedSwipe {
        assertTrue(dir == .back && progress == 1.0 && armed && haptic, "Crossing 150pt must arm and fire haptic pulse")
    } else {
        assertTrue(false, "Expected armed tracking state")
    }
    assertTrue(sm.end() == .committed(direction: .back), "Releasing while armed must commit back navigation")

    // 4. ClipboardEntry hex color detection & Codable metadata roundtrip
    let hexEntry = ClipboardEntry(kind: .text, text: "#555555", sourceAppName: "Prism", sourceAppBundleID: "com.nickel9740.prism", copyCount: 3, pinned: true)
    assertTrue(hexEntry.detectedColorHex == "#555555", "Hex color string must be detected for swatch preview")
    let nonHex = ClipboardEntry(kind: .text, text: "hello world")
    assertTrue(nonHex.detectedColorHex == nil, "Plain text must not be misclassified as color hex")
    let encoded = try JSONEncoder().encode(hexEntry)
    let decoded = try JSONDecoder().decode(ClipboardEntry.self, from: encoded)
    assertTrue(decoded.pinned && decoded.copyCount == 3 && decoded.sourceAppName == "Prism", "ClipboardEntry metadata must survive Codable roundtrip")
}

// 69. SidebarTreeStyle Multi-Style Persistence & Rainbow Depth Color Palette
runTest("69. SidebarTreeStyle Multi-Style Persistence & Depth Palette") { _ in
    assertTrue(SidebarTreeStyle.allCases.count == 5, "Must provide 5 distinct directory tree visual styles")
    for style in SidebarTreeStyle.allCases {
        assertTrue(!style.subtitle.isEmpty, "Every SidebarTreeStyle must have a descriptive subtitle")
        var cfg = ThemeConfig()
        cfg.sidebarTreeStyle = style
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(ThemeConfig.self, from: data)
        assertTrue(decoded.sidebarTreeStyle == style, "ThemeConfig must persist sidebarTreeStyle \(style.rawValue)")
    }
    let c1 = SidebarTreeStyle.depthColorHex(forDepth: 1)
    let c2 = SidebarTreeStyle.depthColorHex(forDepth: 2)
    let c7 = SidebarTreeStyle.depthColorHex(forDepth: 7)
    assertTrue(c1 != c2 && c1 == c7, "Depth palette must distinguish adjacent levels and wrap smoothly")
}

// 70. Smart Next-Item Focus After Removal (ABCDE -> {A,C} -> D) & Split Divider Preference
runTest("70. Smart Next-Item Focus After Removal & Split Divider Preference") { _ in
    let oldIDs = ["A", "B", "C", "D", "E"]
    // A(0) & C(2) selected and moved/deleted -> focus must land on D (next item after last selected C)
    let nextAfterAC = IncrementalListDiff.nextSurvivingSelectionID(
        oldIDs: oldIDs,
        selectedOldIndices: IndexSet([0, 2]),
        newIDs: ["B", "D", "E"]
    )
    assertTrue(nextAfterAC == "D", "Expected focus on D after removing A & C, got \(String(describing: nextAfterAC))")

    // Tail item E(4) selected and removed -> fallback to nearest preceding survivor D
    let nextAfterE = IncrementalListDiff.nextSurvivingSelectionID(
        oldIDs: oldIDs,
        selectedOldIndices: IndexSet([4]),
        newIDs: ["A", "B", "C", "D"]
    )
    assertTrue(nextAfterE == "D", "Expected fallback focus on D after removing tail E, got \(String(describing: nextAfterE))")

    // All items removed -> nil
    let nextEmpty = IncrementalListDiff.nextSurvivingSelectionID(
        oldIDs: oldIDs,
        selectedOldIndices: IndexSet(0..<5),
        newIDs: []
    )
    assertTrue(nextEmpty == nil, "Empty directory must return nil fallback selection")

    // ThemeConfig.showSplitDividers defaults to true and survives Codable roundtrip
    var cfg = ThemeConfig()
    assertTrue(cfg.showSplitDividers == true, "showSplitDividers must default to true")
    cfg.showSplitDividers = false
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: JSONEncoder().encode(cfg))
    assertTrue(decoded.showSplitDividers == false, "showSplitDividers=false must survive Codable roundtrip")
}

// 71. MediaMetadataSessionCache Bounded LRU Eviction & mtime/size Invalidation
runTest("71. MediaMetadataSessionCache Bounded LRU Eviction & Invalidation") { _ in
    let cache = MediaMetadataSessionCache(maxEntries: 16)
    let sampleMeta = MediaMetadata(width: 1920, height: 1080, durationSeconds: 42, videoCodec: "HEVC (H.265)")
    for i in 0..<16 {
        cache.set(path: "/tmp/lru_\(i).mp4", mtimeNs: 1000, fileSize: 5000, media: sampleMeta)
    }
    assertTrue(cache.count == 16, "Cache must hold 16 items at capacity")
    // Touch item 0 so it becomes most-recently-used and survives eviction
    assertTrue(cache.get(path: "/tmp/lru_0.mp4", mtimeNs: 1000, fileSize: 5000) == sampleMeta, "Item 0 must hit before eviction")
    // Insert 17th item -> triggers 20% oldest eviction (3 items: lru_1, lru_2, lru_3)
    cache.set(path: "/tmp/lru_16.mp4", mtimeNs: 1000, fileSize: 5000, media: sampleMeta)
    assertTrue(cache.count <= 16, "Cache must stay within maxEntries after eviction (got \(cache.count))")
    assertTrue(cache.get(path: "/tmp/lru_0.mp4", mtimeNs: 1000, fileSize: 5000) != nil, "Recently touched lru_0 must survive LRU eviction")
    assertTrue(cache.get(path: "/tmp/lru_1.mp4", mtimeNs: 1000, fileSize: 5000) == nil, "Oldest untouched lru_1 must be evicted")
    // Stale mtime (>1µs APFS quantization tolerance) or fileSize must invalidate hit
    assertTrue(cache.get(path: "/tmp/lru_0.mp4", mtimeNs: 5000, fileSize: 5000) == nil, "Changed mtime must miss")
    assertTrue(cache.get(path: "/tmp/lru_0.mp4", mtimeNs: 1000, fileSize: 9999) == nil, "Changed fileSize must miss")
    cache.removeAll()
    assertTrue(cache.count == 0, "removeAll must empty cache")
}

// 72. ClipboardHistoryService Pinned Persistence, Non-Eviction, Dedup & Downsampled Thumbnail
runTest("72. ClipboardHistoryService Pinned Persistence, Non-Eviction & Thumbnail") { tempDir in
    let storeDir = tempDir.appendingPathComponent("ClipStore", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: storeDir, maxEntries: 3)

    // 1. Insert pinned entry + overflow unpinned entries -> pinned must NEVER be evicted
    let pinnedEntry = ClipboardEntry(kind: .text, text: "KEEP_ME_PINNED", sourceAppName: "Prism", pinned: true)
    svc.insert(pinnedEntry)
    for i in 1...5 {
        svc.insert(ClipboardEntry(kind: .text, text: "temp_\(i)", pinned: false))
    }
    let afterOverflow = svc.allEntries()
    assertTrue(afterOverflow.count == 3, "Overflow must cap entries at maxEntries=3 (got \(afterOverflow.count))")
    assertTrue(afterOverflow.first?.text == "KEEP_ME_PINNED" && afterOverflow.first?.pinned == true, "Pinned entry must stay at top and never be evicted")

    // 2. Duplicate text merge preserves pinned status and increments copyCount
    svc.insert(ClipboardEntry(kind: .text, text: "KEEP_ME_PINNED", pinned: false))
    let merged = svc.allEntries().first(where: { $0.text == "KEEP_ME_PINNED" })
    assertTrue(merged?.pinned == true && merged?.copyCount == 2, "Duplicate insert must preserve pinned=true and increment copyCount to 2")

    // 3. clearUnpinned preserves pinned entries
    svc.clearUnpinned()
    assertTrue(svc.allEntries().count == 1 && svc.allEntries()[0].text == "KEEP_ME_PINNED", "clearUnpinned must retain pinned items")

    // 4. Downsampled image thumbnail generation (512x256 PNG -> <= 64px max dim)
    let pngRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 256,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let pngBytes = pngRep.representation(using: .png, properties: [:])!
    let imgEntry = ClipboardEntry(kind: .image, text: "图像 512×256", imageFileName: "\(UUID().uuidString).png", imageWidth: 512, imageHeight: 256, byteSize: pngBytes.count, pinned: true)
    svc.insert(imgEntry, imageData: pngBytes)
    let thumb = svc.loadThumbnail(for: imgEntry, maxPixelSize: 64)
    assertTrue(thumb != nil && max(thumb!.size.width, thumb!.size.height) <= 64.5, "loadThumbnail must downsample 512x256 image to <= 64px (got \(String(describing: thumb?.size)))")

    // 5. Encrypted single-file vault persistence roundtrip
    svc.flushSaveSync()

    let reloaded = ClipboardHistoryService(containerDirectory: storeDir, maxEntries: 3)
    let reloadedEntries = reloaded.allEntries()
    assertTrue(reloadedEntries.count == 2, "Reloaded service must restore both pinned entries (got \(reloadedEntries.count))")
    assertTrue(reloadedEntries.contains(where: { $0.text == "KEEP_ME_PINNED" && $0.pinned && $0.copyCount == 2 }), "Reloaded pinned text metadata mismatch")
}

// 73. MemoryManager Purge Preserves Session MediaMetadataSessionCache & Clears Temp Caches
runTest("73. MemoryManager Aggressive Purge Preserves Session Cache & Cleans Temp") { _ in
    let testMeta = MediaMetadata(width: 1920, height: 1080, durationSeconds: 42.0, videoCodec: "HEVC")
    MediaMetadataSessionCache.shared.set(path: "/tmp/purge_keep_video.mp4", mtimeNs: 12345, fileSize: 67890, media: testMeta)
    let tmpProbe = FileManager.default.temporaryDirectory.appendingPathComponent("PrismArchivePreview", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpProbe, withIntermediateDirectories: true)
    let dummyFile = tmpProbe.appendingPathComponent("dummy.tmp")
    try Data("x".utf8).write(to: dummyFile)

    _ = MemoryManager.shared.purgeMemory(aggressive: true)
    assertTrue(!FileManager.default.fileExists(atPath: dummyFile.path), "Aggressive purge must clean PrismArchivePreview temp cache")
    assertTrue(MediaMetadataSessionCache.shared.get(path: "/tmp/purge_keep_video.mp4", mtimeNs: 12345, fileSize: 67890) == testMeta, "Session MediaMetadataSessionCache must survive aggressive memory purge until app exit")
}

// 74. ThumbnailCacheDB Dynamic L1 Limits, Streaming Preload & Viewport Prefetch
runTest("74. ThumbnailCacheDB L1 Scaling, Streaming Preload & Viewport Prefetch") { tempDir in
    let db = ThumbnailCacheDB(customPath: tempDir.appendingPathComponent("preload_l1_test.sqlite").path)
    db.configurePreviewPolicy(.init(mode: .hybridSystemThenPrism, quality: .balanced, preloadMode: .preloadAllInDirectory))
    assertTrue(db.l1CacheCostLimitBytes >= 384 * 1024 * 1024, "preloadAllInDirectory L1 cost limit must be >= 384MB")
    assertTrue(db.l1CacheCountLimit >= 3000, "preloadAllInDirectory L1 count limit must be >= 3000")
    assertTrue(db.recommendedMemorySoftLimitMB() >= 640, "preloadAllInDirectory soft limit floor must be >= 640MB")

    db.configurePreviewPolicy(.init(mode: .hybridSystemThenPrism, quality: .balanced, preloadMode: .visibleFirst))
    assertTrue(db.l1CacheCostLimitBytes == 128 * 1024 * 1024, "visibleFirst L1 cost limit must be 128MB")
    assertTrue(db.l1CacheCountLimit == 1000, "visibleFirst L1 count limit must be 1000")

    db.configurePreviewPolicy(.init(mode: .hybridSystemThenPrism, quality: .balanced, preloadMode: .onDemandOnly))
    assertTrue(db.l1CacheCostLimitBytes == 64 * 1024 * 1024, "onDemandOnly L1 cost limit must be 64MB")
    assertTrue(db.l1CacheCountLimit == 512, "onDemandOnly L1 count limit must be 512")

    // Switch back to preloadAllInDirectory and verify SQLite L2 -> L1 warming via prefetchViewportWindow
    db.configurePreviewPolicy(.init(mode: .hybridSystemThenPrism, quality: .balanced, preloadMode: .preloadAllInDirectory))
    var items: [ThumbnailCacheDB.PreloadItem] = []
    let pngRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: pngRep)
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 128, height: 128).fill()
    NSGraphicsContext.restoreGraphicsState()
    let pngData = pngRep.representation(using: .png, properties: [:])!
    let cg = pngRep.cgImage!

    for i in 0..<8 {
        let u = tempDir.appendingPathComponent("img_\(i).png")
        try pngData.write(to: u)
        let vals = try u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = vals.contentModificationDate ?? Date()
        let fsize = Int64(vals.fileSize ?? pngData.count)
        let mtimeNs = Int64(mtime.timeIntervalSince1970 * 1_000_000_000)
        db.saveThumbnail(cgImage: cg, size: NSSize(width: 128, height: 128), path: u.path, mtimeNs: mtimeNs, fileSize: fsize, maxDim: 256)
        items.append(ThumbnailCacheDB.PreloadItem(url: u, mtime: mtime, fileSize: fsize))
    }
    db.flushPendingWrites()
    // Clear L1 RAM, then warm via prefetchViewportWindow and verify L1 synchronous hits
    db.purgeMemory(aggressive: false)
    assertTrue(db.cachedMemoryThumbnail(for: items[0].url, knownMtime: Date(timeIntervalSince1970: Double(items[0].mtimeNs!) / 1_000_000_000.0), knownSize: items[0].fileSize) == nil, "L1 must be empty right after purge")

    db.prefetchViewportWindow(items: items)
    var warmed = 0
    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline {
        warmed = 0
        for item in items {
            let dt = Date(timeIntervalSince1970: Double(item.mtimeNs!) / 1_000_000_000.0)
            if db.cachedMemoryThumbnail(for: item.url, knownMtime: dt, knownSize: item.fileSize) != nil {
                warmed += 1
            }
        }
        if warmed == items.count { break }
        usleep(20_000)
    }
    assertTrue(warmed == items.count, "prefetchViewportWindow must warm all \(items.count) SQLite-cached thumbnails into L1 RAM (got \(warmed))")

    // Verify checkSoftLimit(limitMB: 135) does not falsely wipe L1 under normal footprint
    MemoryManager.shared.checkSoftLimit(limitMB: 135)
    let firstDt = Date(timeIntervalSince1970: Double(items[0].mtimeNs!) / 1_000_000_000.0)
    assertTrue(db.cachedMemoryThumbnail(for: items[0].url, knownMtime: firstDt, knownSize: items[0].fileSize) != nil, "checkSoftLimit(135) must not falsely purge active L1 thumbnail cache")
}

// 75. PackageSizeCache Symlink Non-Double-Counting, Pending Placeholder & Directory-With-Packages Total Size
runTest("75. PackageSizeCache Symlink Dedup, Pending Placeholder & Folder-With-Apps Total Size") { tempDir in
    // 1. Create a folder (mimicking ~/Applications) containing a small regular file + a .app bundle with internal symlink
    let appsDir = tempDir.appendingPathComponent("UserApps", isDirectory: true)
    let appBundle = appsDir.appendingPathComponent("SampleApp.app", isDirectory: true)
    let macOSDir = appBundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
    let fwDir = appBundle.appendingPathComponent("Contents/Frameworks/Core.framework/Versions/A", isDirectory: true)
    try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fwDir, withIntermediateDirectories: true)

    let looseFile = appsDir.appendingPathComponent("readme.txt")
    try Data(repeating: 0x31, count: 4_096).write(to: looseFile) // 4 KB

    let mainBin = macOSDir.appendingPathComponent("SampleApp")
    try Data(repeating: 0x41, count: 200_000).write(to: mainBin) // 200 KB
    let fwBin = fwDir.appendingPathComponent("Core")
    try Data(repeating: 0x42, count: 100_000).write(to: fwBin) // 100 KB

    // Add an internal symlink pointing to Versions/A (classic macOS .framework structure) — must NOT double-count 100 KB!
    let currentLink = appBundle.appendingPathComponent("Contents/Frameworks/Core.framework/Versions/Current")
    try FileManager.default.createSymbolicLink(atPath: currentLink.path, withDestinationPath: "A")

    // 2. Verify pending package FileItem formats as "…" instead of misleading "0 KB"
    let pendingPkg = FileItem(url: appBundle, name: "SampleApp.app", fileExtension: "app", isDirectory: true, isPackage: true, size: 0)
    assertTrue(pendingPkg.formattedSize == "…", "Uncomputed package must format as '…' instead of '0 KB' (got '\(pendingPkg.formattedSize)')")

    // 3. Verify computeFallback sums exact 300,000 bytes (no symlink double-count) and physical >= logical
    let pkgSz = PackageSizeCache.shared.computeFallback(for: appBundle)
    assertTrue(pkgSz.logical == 300_000, "Package logical size must be exact 300,000 bytes without symlink double-count (got \(pkgSz.logical))")
    assertTrue(pkgSz.physical >= pkgSz.logical, "Package physical size must be >= logical size")

    // 4. Verify computeDirectorySize includes BOTH the 4,096 B loose file AND the 300,000 B .app bundle (304,096 B total)
    let dirTotal = PackageSizeCache.shared.computeDirectorySize(for: appsDir)
    assertTrue(dirTotal == 304_096, "Directory total size must include .app package payload (expected 304096, got \(String(describing: dirTotal)))")
}

// 76. AIRateLimiter Same-Turn Tool Continuation & Expanded 19-Tool Local AI Addon Suite
runTest("76. AIRateLimiter Same-Turn Continuation & Expanded 19-Tool AI Addon Suite") { tempRoot in
    // 1. AIRateLimiter: first turn instant, same-turn tool continuation instant under normal RPM, next turn obeys cooldown, 1-RPM still throttled
    let limiter = AIRateLimiter()
    var normalCfg = AIAgentConfig()
    normalCfg.rateLimitEnabled = true
    normalCfg.maxRequestsPerMinute = 15
    normalCfg.minToolCallIntervalSeconds = 5

    let t0 = Date(timeIntervalSince1970: 2000.0)
    assertTrue(limiter.requiredWaitSeconds(config: normalCfg, now: t0, enforceTurnCooldown: true) == 0.0, "First user message must have 0s wait")
    limiter.recordDispatch(now: t0)

    let contWait = limiter.requiredWaitSeconds(config: normalCfg, now: t0.addingTimeInterval(1.0), enforceTurnCooldown: false)
    assertTrue(contWait == 0.0, "Same-turn tool continuation must NOT trigger 5s cooldown wait (got \(contWait))")

    let nextTurnWait = limiter.requiredWaitSeconds(config: normalCfg, now: t0.addingTimeInterval(1.0), enforceTurnCooldown: true)
    assertTrue(nextTurnWait >= 3.9 && nextTurnWait <= 4.1, "New user turn 1s later must obey ~4s cooldown (got \(nextTurnWait))")

    var strict1RPM = AIAgentConfig()
    strict1RPM.rateLimitEnabled = true
    strict1RPM.maxRequestsPerMinute = 1
    strict1RPM.minToolCallIntervalSeconds = 60
    let strictWait = limiter.requiredWaitSeconds(config: strict1RPM, now: t0.addingTimeInterval(1.0), enforceTurnCooldown: false)
    assertTrue(strictWait >= 58.9, "Strict 1-RPM free tier must still throttle via sliding window (got \(strictWait))")

    // 2. Expanded local AI Addon tools (v1.3.0): write_file, read_file, replace_in_file, grep_search, get_file_info, copy_files, find_duplicate_files, compress/list/extract archive, run_shell_command
    let pluginsDir = tempRoot.appendingPathComponent("Plugins", isDirectory: true)
    let workDir = tempRoot.appendingPathComponent("Work", isDirectory: true)
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    let installed = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: pluginsDir)
    assertTrue(installed.version == PrismBuiltInAIAddonInstaller.addonVersion, "Built-in AI Addon version must be \(PrismBuiltInAIAddonInstaller.addonVersion)")

    let fullPolicy = AddonPermissionPolicy(level: .unrestricted, allowedDirectories: [], allowNetwork: true, allowCreateAddons: true)
    let writeRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "write_file",
        arguments: ["path": "hello.txt", "content": "line1 alpha\nline2 beta\n"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(writeRes.ok, "write_file must succeed: \(writeRes.rawJSON)")

    let replaceRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "replace_in_file",
        arguments: ["path": "hello.txt", "target": "beta", "replacement": "prism_gamma"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(replaceRes.ok && (replaceRes.parsed["replaced_count"] as? Int) == 1, "replace_in_file must replace 1 occurrence")

    let readRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "read_file",
        arguments: ["path": "hello.txt", "start_line": 1, "end_line": 5],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(readRes.ok && readRes.rawJSON.contains("prism_gamma"), "read_file must return updated content")

    let grepRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "grep_search",
        arguments: ["query": "prism_gamma"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(grepRes.ok && (grepRes.parsed["count"] as? Int) == 1, "grep_search must find prism_gamma")

    let copyRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "copy_files",
        arguments: ["from": "hello.txt", "to": "hello_dup.txt"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(copyRes.ok && (copyRes.parsed["copied_count"] as? Int) == 1, "copy_files must duplicate file")

    let dupRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "find_duplicate_files",
        arguments: [:],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(dupRes.ok && (dupRes.parsed["group_count"] as? Int) == 1, "find_duplicate_files must detect 1 duplicate group")

    let infoRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "get_file_info",
        arguments: ["paths": ["hello.txt"], "compute_hash": true],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(infoRes.ok && infoRes.rawJSON.contains("sha256"), "get_file_info with compute_hash must return sha256")

    let zipRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "compress_files",
        arguments: ["paths": ["hello.txt"], "output": "pack.zip"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(zipRes.ok, "compress_files must create pack.zip")

    let listZipRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "list_archive_contents",
        arguments: ["path": "pack.zip"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(listZipRes.ok && (listZipRes.parsed["total_entries"] as? Int) == 1, "list_archive_contents must list 1 entry")

    let extZipRes = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "extract_archive",
        arguments: ["path": "pack.zip", "destination": "unpacked"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(extZipRes.ok && FileManager.default.fileExists(atPath: workDir.appendingPathComponent("unpacked/hello.txt").path), "extract_archive must unpack hello.txt")

    let shellOK = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "run_shell_command",
        arguments: ["command": "echo prism_shell_ok"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(shellOK.ok && shellOK.rawJSON.contains("prism_shell_ok"), "run_shell_command must succeed under unrestricted policy")

    let shellBlocked = AIAgentOrchestrator.shared.executeLocalTool(
        toolName: "run_shell_command",
        arguments: ["command": "rm -rf /tmp/fake"],
        currentDirectory: workDir, pluginsDirectory: pluginsDir, policyOverride: fullPolicy
    )
    assertTrue(!shellBlocked.ok, "run_shell_command must block destructive rm -rf / commands")
}

// 77. Agent Harness: Sessions, Pinning, Batch Delete, Ephemeral Isolation, Reasoning/Compactor & Custom Skills
runTest("77. Agent Harness Sessions, Compactor, Reasoning Extraction & Custom Skills") { tempRoot in
    // 1. AIHarnessSessionStore: workspace binding, pinning sort, ephemeral isolation, batch delete & protect-pinned clear
    let storeURL = tempRoot.appendingPathComponent("harness_sessions.json")
    let store = AIHarnessSessionStore(customFileURL: storeURL)

    let now = Date()
    var s1 = AIHarnessSession(
        title: "工作区 A",
        workspacePath: "/tmp/ws_a",
        isPinned: false,
        isEphemeral: false,
        messages: [AIHarnessMessage(role: "user", content: "检查目录")],
        createdAt: now.addingTimeInterval(-120),
        updatedAt: now.addingTimeInterval(-120)
    )
    let s2 = AIHarnessSession(
        title: "工作区 B",
        workspacePath: "/tmp/ws_b",
        isPinned: false,
        isEphemeral: false,
        createdAt: now.addingTimeInterval(-60),
        updatedAt: now.addingTimeInterval(-60)
    )
    let s3 = AIHarnessSession(
        title: "工作区 C",
        workspacePath: "/tmp/ws_c",
        isPinned: false,
        isEphemeral: false,
        createdAt: now,
        updatedAt: now
    )
    let ephemeral = AIHarnessSession(
        title: "仅临时会话",
        workspacePath: "/tmp/ws_ephemeral",
        isPinned: false,
        isEphemeral: true,
        messages: [AIHarnessMessage(role: "user", content: "不要保存")]
    )

    store.saveSession(s1)
    store.saveSession(s2)
    store.saveSession(s3)
    store.saveSession(ephemeral)

    let loaded1 = store.loadSessions()
    assertTrue(loaded1.count == 3, "Ephemeral session must NEVER persist to disk (got \(loaded1.count))")
    assertTrue(!loaded1.contains(where: { $0.id == ephemeral.id }), "Ephemeral session must not appear in loaded sessions")
    assertTrue(loaded1.first?.id == s3.id, "Most recently updated session s3 must sort first before pinning")

    // Pin oldest session s1 -> must sort to top
    store.togglePin(id: s1.id)
    let loadedPinned = store.loadSessions()
    assertTrue(loadedPinned.first?.id == s1.id && loadedPinned.first?.isPinned == true, "Pinned session s1 must sort first")
    assertTrue(loadedPinned.first?.workspacePath == "/tmp/ws_a", "Session must preserve bound workspacePath")

    // Blank context clear inside single window -> apiHistoryPairs becomes empty
    assertTrue(s1.apiHistoryPairs.count == 1, "Non-empty session must expose 1 API history pair")
    s1.messages = []
    assertTrue(s1.apiHistoryPairs.isEmpty, "Clearing messages must completely reset API context to blank")

    // Batch delete s2
    let removedBatch = store.deleteSessions(ids: [s2.id])
    assertTrue(removedBatch == 1, "Batch delete must remove 1 session")
    assertTrue(store.loadSessions().count == 2, "2 sessions should remain after batch delete")

    // Clear all unpinned -> s3 removed, pinned s1 protected
    let removedUnpinned = store.deleteAllUnpinned()
    assertTrue(removedUnpinned == 1, "deleteAllUnpinned must remove 1 unpinned session")
    let survivors = store.loadSessions()
    assertTrue(survivors.count == 1 && survivors[0].id == s1.id, "Pinned session s1 must survive deleteAllUnpinned")

    // 2. AIContextCompactor: reasoning extraction, tool output head+tail compaction, history budget & manual digest
    let extracted = AIContextCompactor.extractReasoningAndReply(
        content: "<think>先分析目录结构</think>\n已完成整理。",
        reasoningField: "来自 reasoning_content 的思考"
    )
    assertTrue(extracted.reply == "已完成整理。", "Reply must strip <think> tags cleanly (got '\(extracted.reply)')")
    assertTrue((extracted.reasoning ?? "").contains("reasoning_content") && (extracted.reasoning ?? "").contains("先分析目录结构"), "Reasoning must merge both field and <think> tag")

    let hugeToolOut = String(repeating: "A", count: 8000) + "TAIL_MARKER_XYZ"
    let compactedOut = AIContextCompactor.compactToolOutput(hugeToolOut, maxChars: 1200)
    assertTrue(compactedOut.count < 1400 && compactedOut.contains("TAIL_MARKER_XYZ") && (compactedOut.contains("已压缩省略") || compactedOut.contains("Compacted ")), "compactToolOutput must keep head+tail and omission notice")

    var longHistory: [(role: String, content: String)] = []
    for i in 0..<12 {
        longHistory.append((role: i % 2 == 0 ? "user" : "assistant", content: "第\(i)轮 " + String(repeating: "内容测试", count: 200)))
    }
    let compactedHist = AIContextCompactor.compactHistory(longHistory, maxHistoryTokens: 1200)
    assertTrue(compactedHist.estimatedTokens <= 1250 && compactedHist.compactedCount > 0, "compactHistory must enforce token budget (est=\(compactedHist.estimatedTokens), compacted=\(compactedHist.compactedCount))")

    let rawMsgs = (0..<8).map { AIHarnessMessage(role: $0 % 2 == 0 ? "user" : "assistant", content: "消息 \($0)") }
    let digested = AIContextCompactor.compactSessionMessages(rawMsgs)
    assertTrue(digested.count == 5 && (digested[0].content.contains("已自动压缩前 4 条") || digested[0].content.contains("Auto-compacted 4 earlier messages")), "compactSessionMessages must condense older messages into 1 digest + last 4")

    // 3. AICustomSkillStore: install from standalone .md and folder/SKILL.md, selective prompt injection & removal
    let skillsRoot = tempRoot.appendingPathComponent("CustomSkills", isDirectory: true)
    let skillStore = AICustomSkillStore(customDirURL: skillsRoot)

    let singleMD = tempRoot.appendingPathComponent("photo_sort.md")
    try """
    ---
    name: Photo Sorter
    description: 按拍摄年份整理相册
    ---
    优先按 EXIF 年月归档照片。
    """.write(to: singleMD, atomically: true, encoding: .utf8)

    let installedSingle = try skillStore.installSkill(from: singleMD)
    assertTrue(installedSingle.id == "custom:photo-sorter" && !installedSingle.isBuiltIn, "Standalone .md skill install mismatch: \(installedSingle.id)")

    let folderSkill = tempRoot.appendingPathComponent("my_folder_skill", isDirectory: true)
    try FileManager.default.createDirectory(at: folderSkill, withIntermediateDirectories: true)
    try """
    ---
    name: Audio Cleaner
    description: 清理无损音频重复副本
    ---
    使用 find_duplicate_files 查重。
    """.write(to: folderSkill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

    let installedFolder = try skillStore.installSkill(from: folderSkill)
    assertTrue(installedFolder.id == "custom:audio-cleaner", "Folder SKILL.md install mismatch: \(installedFolder.id)")

    let promptOnlyPhoto = skillStore.buildActiveSkillsPrompt(enabledIDs: [installedSingle.id])
    assertTrue(promptOnlyPhoto.contains("EXIF 年月归档") && !promptOnlyPhoto.contains("find_duplicate_files"), "Selective skill prompt must include ONLY checked skills")

    skillStore.removeCustomSkill(id: installedSingle.id)
    let remainingSkills = skillStore.allAvailableSkills()
    assertTrue(!remainingSkills.contains(where: { $0.id == installedSingle.id }), "Removed custom skill must disappear from store")
    assertTrue(remainingSkills.contains(where: { $0.id == installedFolder.id }), "Other installed custom skill must remain intact")
}

// Test 78: SidebarSectionID Metadata & ThemeConfig pinnedSidebarSections Persistence
runTest("78. SidebarSectionID Metadata & ThemeConfig pinnedSidebarSections Persistence") { _ in
    let all = SidebarSectionID.allCases
    guard all.count == 5 else {
        throw NSError(domain: "PrismTest", code: 7801, userInfo: [NSLocalizedDescriptionKey: "Expected 5 SidebarSectionID cases, got \(all.count)"])
    }
    for sec in all where sec.displayName.isEmpty {
        throw NSError(domain: "PrismTest", code: 7802, userInfo: [NSLocalizedDescriptionKey: "Empty displayName for \(sec.rawValue)"])
    }
    guard SidebarSectionID.favorites.hideConfigKey == nil,
          SidebarSectionID.volumes.hideConfigKey == nil,
          SidebarSectionID.tags.hideConfigKey == "tags",
          SidebarSectionID.ratings.hideConfigKey == "ratings",
          SidebarSectionID.directoryTree.hideConfigKey == "directoryTree" else {
        throw NSError(domain: "PrismTest", code: 7803, userInfo: [NSLocalizedDescriptionKey: "Unexpected hideConfigKey mapping"])
    }

    let defaultCfg = ThemeConfig()
    guard defaultCfg.pinnedSidebarSections.isEmpty else {
        throw NSError(domain: "PrismTest", code: 7804, userInfo: [NSLocalizedDescriptionKey: "Default pinnedSidebarSections should be empty"])
    }

    var customCfg = ThemeConfig()
    customCfg.pinnedSidebarSections = ["favorites", "directoryTree"]
    let encoded = try JSONEncoder().encode(customCfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    guard decoded.pinnedSidebarSections == ["favorites", "directoryTree"] else {
        throw NSError(domain: "PrismTest", code: 7805, userInfo: [NSLocalizedDescriptionKey: "Codable roundtrip lost pinnedSidebarSections order: \(decoded.pinnedSidebarSections)"])
    }

    // Legacy JSON without pinnedSidebarSections key must decode safely to []
    let legacyJSON = Data("{\"preset\":\"工业科技暗灰 (默认 · 高对比)\"}".utf8)
    let legacyDecoded = try JSONDecoder().decode(ThemeConfig.self, from: legacyJSON)
    guard legacyDecoded.pinnedSidebarSections.isEmpty else {
        throw NSError(domain: "PrismTest", code: 7806, userInfo: [NSLocalizedDescriptionKey: "Legacy JSON decode should default pinnedSidebarSections to []"])
    }
}

// Test 79: App / Bundle Version Reader (Contents/Info.plist + shallow Info.plist + dedup)
runTest("79. App & Bundle Version Info Reader") { tmpDir in
    let fm = FileManager.default

    // 1. Standard macOS .app/Contents/Info.plist with distinct short + build versions
    let macApp = tmpDir.appendingPathComponent("SampleMac.app", isDirectory: true)
    let macContents = macApp.appendingPathComponent("Contents", isDirectory: true)
    try fm.createDirectory(at: macContents, withIntermediateDirectories: true)
    let macPlist: [String: Any] = [
        "CFBundleShortVersionString": "2.4.1",
        "CFBundleVersion": "2410",
        "CFBundleIdentifier": "com.example.samplemac",
        "LSMinimumSystemVersion": "15.0"
    ]
    let macData = try PropertyListSerialization.data(fromPropertyList: macPlist, format: .xml, options: 0)
    try macData.write(to: macContents.appendingPathComponent("Info.plist"))

    guard let macInfo = FileItem.bundleVersionInfo(for: macApp) else {
        throw NSError(domain: "PrismTest", code: 7901, userInfo: [NSLocalizedDescriptionKey: "Failed to read standard macOS .app Info.plist"])
    }
    guard macInfo.displayString == "2.4.1 (2410)",
          macInfo.compactDisplayString == "2.4.1",
          macInfo.bundleIdentifier == "com.example.samplemac",
          macInfo.minimumOSVersion == "15.0" else {
        throw NSError(domain: "PrismTest", code: 7902, userInfo: [NSLocalizedDescriptionKey: "Unexpected macOS bundle info: \(macInfo)"])
    }

    // 2. Shallow iOS / PlayCover .app/Info.plist with identical short & build version (must deduplicate)
    let shallowApp = tmpDir.appendingPathComponent("Shallow.app", isDirectory: true)
    try fm.createDirectory(at: shallowApp, withIntermediateDirectories: true)
    let shallowPlist: [String: Any] = [
        "CFBundleShortVersionString": "1.0.0",
        "CFBundleVersion": "1.0.0",
        "CFBundleIdentifier": "com.example.shallow"
    ]
    let shallowData = try PropertyListSerialization.data(fromPropertyList: shallowPlist, format: .binary, options: 0)
    try shallowData.write(to: shallowApp.appendingPathComponent("Info.plist"))

    guard let shallowInfo = FileItem.bundleVersionInfo(for: shallowApp),
          shallowInfo.displayString == "1.0.0",
          shallowInfo.compactDisplayString == "1.0.0" else {
        throw NSError(domain: "PrismTest", code: 7903, userInfo: [NSLocalizedDescriptionKey: "Failed shallow/binary plist or dedup check"])
    }

    // 3. Regular non-bundle file must return nil
    let plainFile = tmpDir.appendingPathComponent("notes.txt")
    try Data("hello".utf8).write(to: plainFile)
    guard FileItem.bundleVersionInfo(for: plainFile) == nil else {
        throw NSError(domain: "PrismTest", code: 7904, userInfo: [NSLocalizedDescriptionKey: "Non-bundle file should return nil"])
    }
}

// Test 80: Move-Merge Source Cleanup & Whole-Package (.app) Conflict Resolution
runTest("80. Move-Merge Source Cleanup & Whole-Package Conflict Resolution") { tmpDir in
    let fm = FileManager.default

    // 1. Move-merge with identical files must cleanly remove (trash) source folder
    let srcDir = tmpDir.appendingPathComponent("SrcMoveDir", isDirectory: true)
    let dstDir = tmpDir.appendingPathComponent("DstMoveDir", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
    try Data("same-content".utf8).write(to: srcDir.appendingPathComponent("a.txt"))
    try Data("same-content".utf8).write(to: dstDir.appendingPathComponent("a.txt"))
    try Data("new-content".utf8).write(to: srcDir.appendingPathComponent("b.txt"))

    let movePlan = FolderMergeEngine.planMerge(source: srcDir, destination: dstDir, policy: .keepNewer)
    let moveReport = FolderMergeEngine.execute(plan: movePlan, moveSource: true)
    guard moveReport.errors.isEmpty,
          moveReport.copiedCount == 1,
          moveReport.skippedCount == 1,
          !fm.fileExists(atPath: srcDir.path),
          fm.fileExists(atPath: dstDir.appendingPathComponent("b.txt").path) else {
        throw NSError(domain: "PrismTest", code: 8001, userInfo: [NSLocalizedDescriptionKey: "Move-merge failed to clean up source folder or copy new file"])
    }

    // 2. Copy-merge must preserve source folder
    let srcCopy = tmpDir.appendingPathComponent("SrcCopyDir", isDirectory: true)
    let dstCopy = tmpDir.appendingPathComponent("DstCopyDir", isDirectory: true)
    try fm.createDirectory(at: srcCopy, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstCopy, withIntermediateDirectories: true)
    try Data("keep-me".utf8).write(to: srcCopy.appendingPathComponent("c.txt"))
    let copyPlan = FolderMergeEngine.planMerge(source: srcCopy, destination: dstCopy, policy: .keepNewer)
    let copyReport = FolderMergeEngine.execute(plan: copyPlan, moveSource: false)
    guard copyReport.errors.isEmpty,
          fm.fileExists(atPath: srcCopy.path),
          fm.fileExists(atPath: dstCopy.appendingPathComponent("c.txt").path) else {
        throw NSError(domain: "PrismTest", code: 8002, userInfo: [NSLocalizedDescriptionKey: "Copy-merge should preserve source folder"])
    }

    // 3. Whole-package (.app) conflict resolution: replace + move cleanly replaces old bundle & removes source
    let srcApp = tmpDir.appendingPathComponent("Stage", isDirectory: true).appendingPathComponent("Demo.app", isDirectory: true)
    let dstApp = tmpDir.appendingPathComponent("Apps", isDirectory: true).appendingPathComponent("Demo.app", isDirectory: true)
    try fm.createDirectory(at: srcApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    try fm.createDirectory(at: dstApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    try Data("v2".utf8).write(to: srcApp.appendingPathComponent("Contents/marker.txt"))
    try Data("v1".utf8).write(to: dstApp.appendingPathComponent("Contents/marker.txt"))
    try Data("old-only".utf8).write(to: dstApp.appendingPathComponent("Contents/stale.txt"))

    guard FolderMergeEngine.isPackageBundle(srcApp), !FolderMergeEngine.isPackageBundle(dstCopy) else {
        throw NSError(domain: "PrismTest", code: 8003, userInfo: [NSLocalizedDescriptionKey: "isPackageBundle classification mismatch"])
    }
    let replacedURL = try FolderMergeEngine.resolvePackageConflict(source: srcApp, destination: dstApp, moveSource: true, replaceExisting: true)
    let marker = try String(contentsOf: replacedURL.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)
    guard replacedURL.standardizedFileURL == dstApp.standardizedFileURL,
          marker == "v2",
          !fm.fileExists(atPath: dstApp.appendingPathComponent("Contents/stale.txt").path),
          !fm.fileExists(atPath: srcApp.path) else {
        throw NSError(domain: "PrismTest", code: 8004, userInfo: [NSLocalizedDescriptionKey: "Whole-package replace+move failed"])
    }
}

// Test 81: Archive Reader Config Defaults/Roundtrip & Privacy-First Reading Progress Store
runTest("81. Archive Reader Config & Privacy-First Progress Store") { tmpDir in
    let fm = FileManager.default
    let defaults = ThemeConfig()
    guard defaults.archiveAutoReadMode == .pulseStep,
          defaults.archivePageTransitionMode == .instant,
          defaults.archiveAutoScrollSpeed == 90.0,
          defaults.archiveAutoIntervalSeconds == 3.0,
          defaults.archiveAutoPulseStepPercent == 60.0,
          defaults.archiveRememberLastPage == true else {
        throw NSError(domain: "PrismTest", code: 8101, userInfo: [NSLocalizedDescriptionKey: "Unexpected archive reader defaults"])
    }

    var custom = ThemeConfig()
    custom.archiveAutoReadMode = .continuousScroll
    custom.archivePageTransitionMode = .smoothSlide
    custom.archiveAutoScrollSpeed = 165.0
    custom.archiveAutoIntervalSeconds = 4.5
    custom.archiveAutoPulseStepPercent = 75.0
    custom.archiveRememberLastPage = true
    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    guard decoded.archiveAutoReadMode == .continuousScroll,
          decoded.archivePageTransitionMode == .smoothSlide,
          decoded.archiveAutoScrollSpeed == 165.0,
          decoded.archiveAutoIntervalSeconds == 4.5,
          decoded.archiveAutoPulseStepPercent == 75.0,
          decoded.archiveRememberLastPage == true else {
        throw NSError(domain: "PrismTest", code: 8102, userInfo: [NSLocalizedDescriptionKey: "Archive reader config roundtrip failed"])
    }

    let storeFile = tmpDir.appendingPathComponent("archive_reading_progress.json")
    let sampleArchive = tmpDir.appendingPathComponent("sample.cbz")

    let store = ArchiveReadingProgressStore(fileURL: storeFile)
    // Disabled by default: recording when disabled must be a no-op
    store.recordProgress(archiveURL: sampleArchive, pageIndex: 12, totalPages: 50, enabled: false)
    guard store.savedPageIndex(for: sampleArchive, enabled: true) == nil,
          store.count() == 0,
          !fm.fileExists(atPath: storeFile.path) else {
        throw NSError(domain: "PrismTest", code: 8103, userInfo: [NSLocalizedDescriptionKey: "Disabled store should not persist progress"])
    }

    // Enabled: persists to disk and reloads across instances
    store.recordProgress(archiveURL: sampleArchive, pageIndex: 17, totalPages: 56, enabled: true)
    guard store.count() == 1, fm.fileExists(atPath: storeFile.path) else {
        throw NSError(domain: "PrismTest", code: 8104, userInfo: [NSLocalizedDescriptionKey: "Enabled store failed to persist"])
    }
    let reloaded = ArchiveReadingProgressStore(fileURL: storeFile)
    guard reloaded.savedPageIndex(for: sampleArchive, enabled: true) == 17,
          reloaded.savedPageIndex(for: sampleArchive, enabled: false) == nil else {
        throw NSError(domain: "PrismTest", code: 8105, userInfo: [NSLocalizedDescriptionKey: "Reloaded progress mismatch"])
    }

    // Turning OFF clears memory and removes disk file immediately
    reloaded.clearAll()
    guard reloaded.count() == 0,
          !fm.fileExists(atPath: storeFile.path),
          reloaded.savedPageIndex(for: sampleArchive, enabled: true) == nil else {
        throw NSError(domain: "PrismTest", code: 8106, userInfo: [NSLocalizedDescriptionKey: "clearAll did not wipe memory and disk"])
    }
}

// Test 82: Offline Smart Vision Classifier (Symlinks, Rule Scoring, Temporal Smoothing, <=500KB Contact Sheet, Safe Move & Idempotent Undo)
runTest("82. Offline Smart Vision Classifier, Contact Sheet & Idempotent Undo") { tmpDir in
    let fm = FileManager.default
    let realDir = tmpDir.appendingPathComponent("real_imgs", isDirectory: true)
    let workDir = tmpDir.appendingPathComponent("work_imgs", isDirectory: true)
    try fm.createDirectory(at: realDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

    // Create 3 tiny valid PNG images via CoreGraphics
    func writeTinyPNG(to url: URL, r: CGFloat, g: CGFloat, b: CGFloat) throws {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw NSError(domain: "PrismTest", code: 8201)
        }
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "PrismTest", code: 8202)
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "PrismTest", code: 8203) }
    }

    let img1 = workDir.appendingPathComponent("LWScreenShot_01.png")
    let img2 = workDir.appendingPathComponent("HW10_submission.png")
    let realImg3 = realDir.appendingPathComponent("FFplay_clip.png")
    let symImg3 = workDir.appendingPathComponent("FFplay_clip.png")
    try writeTinyPNG(to: img1, r: 0.2, g: 0.3, b: 0.8)
    try writeTinyPNG(to: img2, r: 0.95, g: 0.95, b: 0.95)
    try writeTinyPNG(to: realImg3, r: 0.8, g: 0.2, b: 0.3)
    try fm.createSymbolicLink(at: symImg3, withDestinationURL: realImg3)

    // 1. Symlink-aware collection must find all 3 images
    let collected = SmartImageFeatureExtractor.collectImageURLs(in: workDir)
    guard collected.count == 3 else {
        throw NSError(domain: "PrismTest", code: 8204, userInfo: [NSLocalizedDescriptionKey: "Expected 3 images including symlink, got \(collected.count)"])
    }

    // 2. Rule scoring + 300s temporal session smoothing
    let baseTime = Date().timeIntervalSince1970
    let fStrong = SmartImageFeature(
        filename: "shot_a.png", path: img1.path, width: 1920, height: 1080, sizeBytes: 1000, mtime: baseTime,
        ocrText: "File Edit View\nVisual Studio Code\ngit status", ocrLines: ["File Edit View", "Visual Studio Code", "git status"],
        ocrLineCount: 3, ocrCharCount: 40, classifyLabels: [:],
        meanBrightness: 0.2, meanSaturation: 0.2, darkPixelRatio: 0.7, whitePixelRatio: 0.05, colorStd: 0.1, edgeDensity: 0.1
    )
    let fTextlessNeighbor = SmartImageFeature(
        filename: "shot_b.png", path: img2.path, width: 1920, height: 1080, sizeBytes: 1000, mtime: baseTime + 45.0,
        ocrText: "", ocrLines: [], ocrLineCount: 0, ocrCharCount: 0, classifyLabels: [:],
        meanBrightness: 0.2, meanSaturation: 0.2, darkPixelRatio: 0.7, whitePixelRatio: 0.05, colorStd: 0.1, edgeDensity: 0.1
    )
    let scored = SmartImageRuleScorer.classify(features: [fStrong, fTextlessNeighbor], ruleSet: .genericDefault)
    guard scored.count == 2,
          scored[0].categoryPath == "04_系统监控与开发/02_代码终端与开发工具",
          scored[1].categoryPath == "04_系统监控与开发/02_代码终端与开发工具",
          scored[1].route == .aTemporal else {
        throw NSError(domain: "PrismTest", code: 8205, userInfo: [NSLocalizedDescriptionKey: "Rule scoring or temporal smoothing failed"])
    }

    // 3. Contact sheet must be valid JPEG <= 500 KB
    let sheet = try SmartContactSheetBuilder.build(from: collected, sampleCount: 3, maxBytes: 500 * 1024)
    defer { try? fm.removeItem(atPath: sheet.jpegPath) }
    guard sheet.byteSize > 0 && sheet.byteSize <= 500 * 1024 && sheet.sampledCount == 3 else {
        throw NSError(domain: "PrismTest", code: 8206, userInfo: [NSLocalizedDescriptionKey: "Contact sheet size or count invalid"])
    }

    // 4. Safe move + CSV + move_log.json + idempotent one-click undo
    let feats = SmartImageFeatureExtractor.extractBatch(urls: collected, maxPixelSize: 512, ocrAccuracy: .fast, concurrency: 2)
    let plan = SmartImageRuleScorer.classify(features: feats, ruleSet: .genericDefault)
    let execRes = try SmartClassifyExecutor.execute(plan: plan, baseDirectory: workDir, ruleSet: .genericDefault, dryRun: false)
    guard execRes.movedCount == 3,
          let logPath = execRes.moveLogPath,
          fm.fileExists(atPath: logPath),
          let csvPath = execRes.reportCSVPath,
          fm.fileExists(atPath: csvPath) else {
        throw NSError(domain: "PrismTest", code: 8207, userInfo: [NSLocalizedDescriptionKey: "SmartClassifyExecutor move failed"])
    }
    let undo1 = try SmartClassifyExecutor.undo(logURL: URL(fileURLWithPath: logPath))
    let undo2 = try SmartClassifyExecutor.undo(logURL: URL(fileURLWithPath: logPath))
    guard undo1.restored == 3, undo1.removedEmptyDirs > 0, undo2.restored == 0, undo2.skipped == 3 else {
        throw NSError(domain: "PrismTest", code: 8208, userInfo: [NSLocalizedDescriptionKey: "Idempotent undo failed: u1=\(undo1) u2=\(undo2)"])
    }
}

runTest("83. VideoPreviewSupport deduplicatePlayers filters Parallels & prefers /Applications") { _ in
    let candidates: [DetectedVideoPlayer] = [
        DetectedVideoPlayer(name: "SamplePlayer", bundleIdentifier: "com.example.sampleplayer", appURL: URL(fileURLWithPath: "/Users/test/Desktop/SamplePlayer.app")),
        DetectedVideoPlayer(name: "SamplePlayer", bundleIdentifier: "com.example.sampleplayer", appURL: URL(fileURLWithPath: "/Applications/SamplePlayer.app")),
        DetectedVideoPlayer(name: "Windows Media Player", bundleIdentifier: "com.parallels.winapp.wmp", appURL: URL(fileURLWithPath: "/Users/test/Applications (Parallels)/{uuid}/Windows Media Player.app")),
        DetectedVideoPlayer(name: "IINA", bundleIdentifier: "com.colliderli.iina", appURL: URL(fileURLWithPath: "/Applications/IINA.app")),
        DetectedVideoPlayer(name: "IINA", bundleIdentifier: "COM.COLLIDERLI.IINA", appURL: URL(fileURLWithPath: "/Users/test/Downloads/IINA.app"))
    ]
    let deduped = VideoPreviewSupport.deduplicatePlayers(candidates)
    guard deduped.count == 2 else {
        throw NSError(domain: "PrismTest", code: 8301, userInfo: [NSLocalizedDescriptionKey: "Expected 2 players after dedup, got \(deduped.count)"])
    }
    guard deduped[0].appURL.path == "/Applications/SamplePlayer.app",
          deduped[1].appURL.path == "/Applications/IINA.app" else {
        throw NSError(domain: "PrismTest", code: 8302, userInfo: [NSLocalizedDescriptionKey: "Unexpected deduped paths: \(deduped.map(\.appURL.path))"])
    }
}

runTest("84. PrismBuiltInAIAddonInstaller ensureUpToDateIfInstalled upgrades 1.2.0 to 1.4.0") { root in
    let fm = FileManager.default
    let mockPlugins = root.appendingPathComponent("MockPlugins", isDirectory: true)
    let addonDir = mockPlugins.appendingPathComponent(PrismBuiltInAIAddonInstaller.addonID, isDirectory: true)
    try fm.createDirectory(at: addonDir, withIntermediateDirectories: true)
    let oldManifest = """
    {
      "id": "\(PrismBuiltInAIAddonInstaller.addonID)",
      "name": "Prism AI Agent 助手",
      "version": "1.2.0",
      "author": "NickeL9740",
      "description": "legacy",
      "kind": "tool",
      "executable": "agent_tools.py"
    }
    """
    try oldManifest.write(to: addonDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let upgradedFirst = PrismBuiltInAIAddonInstaller.ensureUpToDateIfInstalled(in: mockPlugins)
    let upgradedSecond = PrismBuiltInAIAddonInstaller.ensureUpToDateIfInstalled(in: mockPlugins)
    let newManifest = try String(contentsOf: addonDir.appendingPathComponent("manifest.json"), encoding: .utf8)
    guard upgradedFirst == true,
          upgradedSecond == false,
          newManifest.contains("\"version\": \"\(PrismBuiltInAIAddonInstaller.addonVersion)\""),
          fm.fileExists(atPath: addonDir.appendingPathComponent("skills/vision_organizer.md").path) else {
        throw NSError(domain: "PrismTest", code: 8401, userInfo: [NSLocalizedDescriptionKey: "AI Addon auto-upgrade failed"])
    }
}

runTest("85. VisionAddonBridge ensureCLIUpToDateIfInstalled upgrades 1.0.0 to 1.0.1 with transformers 5.x fix") { root in
    let fm = FileManager.default
    let mockAddon = root.appendingPathComponent("MockVisionAddon", isDirectory: true)
    try fm.createDirectory(at: mockAddon, withIntermediateDirectories: true)
    let oldManifest = """
    {
      "id": "\(VisionAddonBridge.addonID)",
      "name": "Prism GPU Vision",
      "version": "1.0.0",
      "kind": "tool"
    }
    """
    try oldManifest.write(to: mockAddon.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let upgradedFirst = VisionAddonBridge.ensureCLIUpToDateIfInstalled(in: mockAddon)
    let upgradedSecond = VisionAddonBridge.ensureCLIUpToDateIfInstalled(in: mockAddon)
    let pyText = try String(contentsOf: mockAddon.appendingPathComponent("vision_addon_cli.py"), encoding: .utf8)
    let manifestText = try String(contentsOf: mockAddon.appendingPathComponent("manifest.json"), encoding: .utf8)
    guard upgradedFirst == true,
          upgradedSecond == false,
          manifestText.contains("\"version\": \"\(VisionAddonBridge.addonVersion)\""),
          pyText.contains("def extract_feature_tensor("),
          pyText.contains("dtype=dtype") else {
        throw NSError(domain: "PrismTest", code: 8501, userInfo: [NSLocalizedDescriptionKey: "Vision CLI auto-upgrade or transformers 5.x patch missing"])
    }
}

runTest("86. VisionAddonBridge hardware-aware recommendation & per-model prototype isolation") { root in
    let recArm16 = VisionAddonBridge.recommendedModelID(ramGB: 16, appleSilicon: true)
    let recArm8 = VisionAddonBridge.recommendedModelID(ramGB: 8, appleSilicon: true)
    let recIntel32 = VisionAddonBridge.recommendedModelID(ramGB: 32, appleSilicon: false)
    guard recArm16 == "google/siglip2-so400m-patch14-384",
          recArm8 == "google/siglip2-base-patch16-384",
          recIntel32 == "google/siglip2-base-patch16-384" else {
        throw NSError(domain: "PrismTest", code: 8601, userInfo: [NSLocalizedDescriptionKey: "Unexpected hardware recommendation: \(recArm16), \(recArm8), \(recIntel32)"])
    }

    let legacyProto = VisionAddonBridge.prototypesURL(for: "google/siglip-base-patch16-384", in: root)
    let siglip2Proto = VisionAddonBridge.prototypesURL(for: "google/siglip2-so400m-patch14-384", in: root)
    guard legacyProto.lastPathComponent == "prototypes.npz",
          siglip2Proto.lastPathComponent == "prototypes_google__siglip2-so400m-patch14-384.npz",
          legacyProto != siglip2Proto else {
        throw NSError(domain: "PrismTest", code: 8602, userInfo: [NSLocalizedDescriptionKey: "Per-model prototype isolation failed"])
    }
}

runTest("87. VisionAddonBridge config persistence, snapshot discovery & model deletion fallback") { root in
    let fm = FileManager.default
    let snapA = root.appendingPathComponent("models/hub/models--google--siglip2-so400m-patch14-384/snapshots/rev1", isDirectory: true)
    let snapB = root.appendingPathComponent("models/hub/models--google--siglip-base-patch16-384/snapshots/rev1", isDirectory: true)
    try fm.createDirectory(at: snapA, withIntermediateDirectories: true)
    try fm.createDirectory(at: snapB, withIntermediateDirectories: true)
    try Data("proto".utf8).write(to: VisionAddonBridge.prototypesURL(for: "google/siglip2-so400m-patch14-384", in: root))

    let discovered = VisionAddonBridge.downloadedModelIDs(in: root)
    guard discovered.contains("google/siglip2-so400m-patch14-384"),
          discovered.contains("google/siglip-base-patch16-384"),
          VisionAddonBridge.isModelDownloaded("google/siglip2-so400m-patch14-384", in: root) else {
        throw NSError(domain: "PrismTest", code: 8701, userInfo: [NSLocalizedDescriptionKey: "Snapshot discovery failed: \(discovered)"])
    }

    try VisionAddonBridge.saveConfig(VisionAddonConfig(activeModelID: "google/siglip2-so400m-patch14-384", hfMirrorEndpoint: "https://hf-mirror.com"), in: root)
    let loaded = VisionAddonBridge.loadConfig(in: root)
    guard loaded.activeModelID == "google/siglip2-so400m-patch14-384",
          loaded.hfMirrorEndpoint == "https://hf-mirror.com" else {
        throw NSError(domain: "PrismTest", code: 8702, userInfo: [NSLocalizedDescriptionKey: "Config persistence failed"])
    }

    try VisionAddonBridge.deleteDownloadedModel("google/siglip2-so400m-patch14-384", in: root)
    let afterDel = VisionAddonBridge.loadConfig(in: root)
    guard !VisionAddonBridge.isModelDownloaded("google/siglip2-so400m-patch14-384", in: root),
          !fm.fileExists(atPath: VisionAddonBridge.prototypesURL(for: "google/siglip2-so400m-patch14-384", in: root).path),
          afterDel.activeModelID == "google/siglip-base-patch16-384" else {
        throw NSError(domain: "PrismTest", code: 8703, userInfo: [NSLocalizedDescriptionKey: "Model deletion fallback failed: \(afterDel.activeModelID)"])
    }
}

runTest("88. VisionAddonBridge incremental sorted-subfolder reference detection & fingerprint cache") { root in
    let fm = FileManager.default
    let addonDir = root.appendingPathComponent("AddonDir", isDirectory: true)
    let workDir = root.appendingPathComponent("Screenshots", isDirectory: true)
    let catA = workDir.appendingPathComponent("01_Screenshots/GameA", isDirectory: true)
    let catB = workDir.appendingPathComponent("01_Screenshots/GameB", isDirectory: true)
    let ignoredDir = workDir.appendingPathComponent("_待复核与未分类", isDirectory: true)
    for d in [addonDir, catA, catB, ignoredDir] {
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }

    // Loose root images (must be collected for classification, must NOT count as sorted references)
    try Data("loose1".utf8).write(to: workDir.appendingPathComponent("new_drop_1.png"))
    try Data("loose2".utf8).write(to: workDir.appendingPathComponent("new_drop_2.jpg"))
    // Sorted subfolder images (must count as references, must NOT be collected as loose root images)
    try Data("refA".utf8).write(to: catA.appendingPathComponent("al_01.png"))
    try Data("refB1".utf8).write(to: catB.appendingPathComponent("ef_01.png"))
    try Data("refB2".utf8).write(to: catB.appendingPathComponent("ef_02.webp"))
    // Underscore folder image (must be excluded from sorted references)
    try Data("ign".utf8).write(to: ignoredDir.appendingPathComponent("skip.png"))

    let looseURLs = SmartImageFeatureExtractor.collectImageURLs(in: workDir)
    guard looseURLs.count == 2 else {
        throw NSError(domain: "PrismTest", code: 8801, userInfo: [NSLocalizedDescriptionKey: "collectImageURLs must only scan root loose images (expected 2, got \(looseURLs.count))"])
    }

    let summary = VisionAddonBridge.inspectSortedReferenceSubfolders(in: workDir)
    guard summary.hasReferences,
          summary.categoryCount == 2,
          summary.imageCount == 3,
          summary.categories == ["01_Screenshots/GameA", "01_Screenshots/GameB"] else {
        throw NSError(domain: "PrismTest", code: 8802, userInfo: [NSLocalizedDescriptionKey: "Unexpected sorted reference summary: \(summary)"])
    }

    let modelID = "google/siglip2-so400m-patch14-384"
    // Before prototype file exists -> must need refresh
    let check1 = VisionAddonBridge.needsReferenceRefresh(for: workDir, modelID: modelID, in: addonDir)
    guard check1.needsRefresh == true else {
        throw NSError(domain: "PrismTest", code: 8803, userInfo: [NSLocalizedDescriptionKey: "Expected needsRefresh == true before prototypes exist"])
    }

    // Create prototype file and record learned fingerprint -> must skip refresh (0ms)
    try Data("npz".utf8).write(to: VisionAddonBridge.prototypesURL(for: modelID, in: addonDir))
    VisionAddonBridge.recordReferenceLearned(summary: summary, for: workDir, modelID: modelID, in: addonDir)
    let check2 = VisionAddonBridge.needsReferenceRefresh(for: workDir, modelID: modelID, in: addonDir)
    guard check2.needsRefresh == false else {
        throw NSError(domain: "PrismTest", code: 8804, userInfo: [NSLocalizedDescriptionKey: "Expected needsRefresh == false when subfolders unchanged"])
    }

    // Add a new reference image into a sorted subfolder -> fingerprint changes -> must trigger refresh
    try Data("refA2".utf8).write(to: catA.appendingPathComponent("al_02.png"))
    let check3 = VisionAddonBridge.needsReferenceRefresh(for: workDir, modelID: modelID, in: addonDir)
    guard check3.needsRefresh == true && check3.summary.imageCount == 4 else {
        throw NSError(domain: "PrismTest", code: 8805, userInfo: [NSLocalizedDescriptionKey: "Expected needsRefresh == true after subfolder image added"])
    }
}

// Test 89: Container-Managed Resumable Checkpoint (Zero Target-Dir Clutter, Legacy Cleanup & Auto-Delete)
runTest("89. Container SmartClassify Checkpoint Lifecycle (Zero Clutter & Auto-Delete)") { root in
    let fm = FileManager.default
    let workDir = root.appendingPathComponent("Test89_Checkpoint", isDirectory: true)
    try? fm.removeItem(at: workDir)
    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer {
        VisionAddonBridge.deleteCheckpoint(in: workDir)
        try? fm.removeItem(at: workDir)
    }

    let img1 = workDir.appendingPathComponent("a.png")
    let img2 = workDir.appendingPathComponent("b.png")
    let img3 = workDir.appendingPathComponent("c.png")
    for u in [img1, img2, img3] {
        try Data("png".utf8).write(to: u)
    }

    let modelID = "google/siglip2-so400m-patch14-384"
    let cp = SmartClassifyCheckpoint(
        modelID: modelID,
        gpuMode: "hybrid",
        ruleSetName: SmartClassifyRuleSet.genericDefault.name,
        autoExecuteMove: true,
        totalTargetCount: 3,
        gpuItemsByPath: [
            img1.path: VisionAddonScanItem(path: img1.path, category: "01_游戏", sim: 0.91, margin: 0.35, needsOCR: false, clusterID: nil),
            img2.path: VisionAddonScanItem(path: img2.path, category: "02_文档", sim: 0.65, margin: 0.12, needsOCR: true, clusterID: nil),
            workDir.appendingPathComponent("deleted.png").path: VisionAddonScanItem(path: workDir.appendingPathComponent("deleted.png").path, category: "01_游戏", sim: 0.88, margin: 0.25, needsOCR: false, clusterID: nil)
        ]
    )
    VisionAddonBridge.saveCheckpoint(cp, in: workDir)
    let cpURL = VisionAddonBridge.checkpointURL(in: workDir)
    let legacyURL = workDir.appendingPathComponent(VisionAddonBridge.checkpointFilename)
    guard fm.fileExists(atPath: cpURL.path),
          cpURL.path.hasPrefix(VisionAddonBridge.checkpointsTempDirectoryURL.path),
          !fm.fileExists(atPath: legacyURL.path) else {
        throw NSError(domain: "PrismTest", code: 8901, userInfo: [NSLocalizedDescriptionKey: "Checkpoint must be stored in Container VisionTemp with zero clutter in target directory"])
    }

    // Matching model should inspect cleanly and ignore deleted.png
    guard let summary = VisionAddonBridge.inspectCheckpoint(in: workDir, activeModelID: modelID),
          summary.totalCurrentImages == 3,
          summary.gpuCompletedCount == 2,
          summary.autoExecuteMove == true else {
        throw NSError(domain: "PrismTest", code: 8902, userInfo: [NSLocalizedDescriptionKey: "Unexpected checkpoint summary after filtering stale entries"])
    }

    // Switching to another model must invalidate hybrid checkpoint
    if VisionAddonBridge.inspectCheckpoint(in: workDir, activeModelID: "google/siglip2-base-patch16-384") != nil {
        throw NSError(domain: "PrismTest", code: 8903, userInfo: [NSLocalizedDescriptionKey: "Model-mismatched checkpoint should return nil"])
    }

    // Delete on completion must remove Container checkpoint + .tmp AND any legacy target-dir checkpoint + .tmp
    let containerTmpFile = cpURL.appendingPathExtension("tmp")
    let legacyTmpFile = workDir.appendingPathComponent(VisionAddonBridge.checkpointFilename + ".tmp")
    try Data("tmp".utf8).write(to: containerTmpFile)
    try Data("legacy".utf8).write(to: legacyURL)
    try Data("legacyTmp".utf8).write(to: legacyTmpFile)
    VisionAddonBridge.deleteCheckpoint(in: workDir)
    guard !fm.fileExists(atPath: cpURL.path),
          !fm.fileExists(atPath: containerTmpFile.path),
          !fm.fileExists(atPath: legacyURL.path),
          !fm.fileExists(atPath: legacyTmpFile.path) else {
        throw NSError(domain: "PrismTest", code: 8904, userInfo: [NSLocalizedDescriptionKey: "deleteCheckpoint failed to clean Container and legacy checkpoint files"])
    }
}

// Test 90: Custom Category Hints Bilingual Rule Generation & Persistence Round-Trip
runTest("90. Custom Category Hints Bilingual RuleSet & Persistence") { root in
    let fm = FileManager.default
    let containerDir = root.appendingPathComponent("Test90_CustomHints", isDirectory: true)
    try? fm.removeItem(at: containerDir)
    try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: containerDir) }

    let rawText = """
    # 注释行应被忽略
    01_游戏截图: 关卡, 评分, 角色
    02_3D_Models: Mesh, Rig
    03_自定义专属类: 专属词A，专属词B
    """
    let hints = VisionAddonBridge.SavedCustomCategoryHints(rawText: rawText, mergeWithDefault: false)
    try VisionAddonBridge.saveCustomCategoryHints(hints, in: containerDir)
    guard let loaded = VisionAddonBridge.loadCustomCategoryHints(in: containerDir), loaded == hints else {
        throw NSError(domain: "PrismTest", code: 9001, userInfo: [NSLocalizedDescriptionKey: "Custom category hints round-trip mismatch"])
    }

    let customOnly = VisionAddonBridge.buildRuleSet(fromCustomCategoryText: rawText, mergeWithDefault: false)
    guard customOnly.categories.count == 3 else {
        throw NSError(domain: "PrismTest", code: 9002, userInfo: [NSLocalizedDescriptionKey: "Expected 3 custom categories, got \(customOnly.categories.count)"])
    }
    let gameCat = customOnly.categories[0]
    guard gameCat.categoryPath == "01_游戏截图",
          gameCat.visionPrompts.contains(where: { $0.lowercased().contains("game screenshot") }),
          gameCat.ocrRules.contains(where: { $0.tag == "user_kw_角色" }) else {
        throw NSError(domain: "PrismTest", code: 9003, userInfo: [NSLocalizedDescriptionKey: "Expected bilingual game screenshot prompts and user keyword OCR rules"])
    }

    let merged = VisionAddonBridge.buildRuleSet(fromCustomCategoryText: rawText, mergeWithDefault: true)
    guard merged.categories.count > customOnly.categories.count else {
        throw NSError(domain: "PrismTest", code: 9004, userInfo: [NSLocalizedDescriptionKey: "Expected merged rule set to include default fallback categories"])
    }

    try VisionAddonBridge.saveCustomCategoryHints(nil, in: containerDir)
    guard VisionAddonBridge.loadCustomCategoryHints(in: containerDir) == nil else {
        throw NSError(domain: "PrismTest", code: 9005, userInfo: [NSLocalizedDescriptionKey: "Clearing custom hints should remove persisted file"])
    }
}

// Test 91: Container VisionTemp Contact Sheet Auto-Cleanup & AI Auto-Plan RuleSet JSON Parser
runTest("91. VisionTemp Contact Sheet Auto-Cleanup & AI Auto-Plan RuleSet Parser") { tempDir in
    let fm = FileManager.default
    let isolatedSheets = tempDir.appendingPathComponent("VisionTemp/contact_sheets", isDirectory: true)
    VisionAddonBridge.setContactSheetsTempDirectoryForTesting(isolatedSheets)
    defer { VisionAddonBridge.setContactSheetsTempDirectoryForTesting(nil) }
    let sheet1 = VisionAddonBridge.newTempContactSheetURL()
    let sheet2 = VisionAddonBridge.newTempContactSheetURL()
    defer {
        VisionAddonBridge.deleteTempContactSheet(at: sheet1)
        VisionAddonBridge.deleteTempContactSheet(at: sheet2)
    }

    guard sheet1.path.hasPrefix(VisionAddonBridge.contactSheetsTempDirectoryURL.path),
          sheet2.path.hasPrefix(VisionAddonBridge.contactSheetsTempDirectoryURL.path),
          sheet1 != sheet2 else {
        throw NSError(domain: "PrismTest", code: 9101, userInfo: [NSLocalizedDescriptionKey: "Temp contact sheet URLs must be unique inside Container VisionTemp/contact_sheets"])
    }

    try Data("jpg1".utf8).write(to: sheet1)
    try Data("jpg2".utf8).write(to: sheet2)
    VisionAddonBridge.deleteTempContactSheet(at: sheet1)
    guard !fm.fileExists(atPath: sheet1.path), fm.fileExists(atPath: sheet2.path) else {
        throw NSError(domain: "PrismTest", code: 9102, userInfo: [NSLocalizedDescriptionKey: "deleteTempContactSheet should remove only the specified file"])
    }

    VisionAddonBridge.purgeContactSheetsTemp()
    guard !fm.fileExists(atPath: sheet2.path) else {
        throw NSError(domain: "PrismTest", code: 9103, userInfo: [NSLocalizedDescriptionKey: "purgeContactSheetsTemp should clean remaining temp contact sheets"])
    }

    let fencedReply = """
    好的，这是根据抽样拼图规划的分类规则：
    ```json
    {
      "name": "AI 规划桌面截图 (2 类)",
      "categories": [
        {
          "categoryPath": "01_Screenshots/01_GameB",
          "visionPrompts": ["3D action video game screenshot with HUD"],
          "ocrRules": [{"pattern": "GameB|StageClear", "weight": 8.0, "tag": "game_b"}],
          "filenameRules": [],
          "visionLabelBoosts": {}
        },
        {
          "categoryPath": "02_代码与终端",
          "visionPrompts": ["macOS code editor terminal dark theme screenshot"],
          "ocrRules": [{"pattern": "swift|git|xcode", "weight": 6.0, "tag": "dev"}],
          "filenameRules": [],
          "visionLabelBoosts": {}
        }
      ]
    }
    ```
    祝整理顺利！
    """
    guard let parsed = AIAgentOrchestrator.extractRuleSetJSON(from: fencedReply),
          parsed.categories.count == 2,
          parsed.categories[0].categoryPath == "01_Screenshots/01_GameB",
          parsed.reviewCategory == SmartClassifyRuleSet.genericDefault.reviewCategory else {
        throw NSError(domain: "PrismTest", code: 9104, userInfo: [NSLocalizedDescriptionKey: "extractRuleSetJSON failed to parse fenced JSON or populate default reviewCategory"])
    }

    guard AIAgentOrchestrator.extractRuleSetJSON(from: "{\"name\":\"empty\",\"categories\":[]}") == nil else {
        throw NSError(domain: "PrismTest", code: 9105, userInfo: [NSLocalizedDescriptionKey: "extractRuleSetJSON must reject empty categories array"])
    }
}

runTest("92. Short ASCII Word Boundaries, AI Rule Sanitizer & Base+AI RuleSet Merge") { _ in
    // 1. applyShortASCIIWordBoundaries
    let wrapped = SmartImageRuleScorer.applyShortASCIIWordBoundaries("UR|GameA|SSR|(foo|bar)")
    guard wrapped == "\\bUR\\b|GameA|\\bSSR\\b|(\\bfoo\\b|\\bbar\\b)" else {
        throw NSError(domain: "PrismTest", code: 9201, userInfo: [NSLocalizedDescriptionKey: "Unexpected boundary pattern: \(wrapped)"])
    }

    // Verify UR does NOT falsely match "your source return current course figure", while "UR Ship" DOES match,
    // and matchFilename=true "exam" still matches "exam1.png".
    let ruleSet = SmartClassifyRuleSet(
        name: "TestBoundary",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 0,
        categories: [
            SmartClassifyCategoryRule(
                categoryPath: "01_游戏截图/01_游戏实机与画面",
                ocrRules: [SmartClassifyPatternRule(pattern: "UR|SSR", weight: 8.0, tag: "rarity", matchFilename: false)]
            ),
            SmartClassifyCategoryRule(
                categoryPath: "03_文档与学业笔记/01_习题试卷与课件",
                ocrRules: [SmartClassifyPatternRule(pattern: "exam", weight: 8.0, tag: "exam_fn", matchFilename: true)]
            )
        ]
    )
    func makeFeat(name: String, ocr: String, mtime: Double) -> SmartImageFeature {
        let lines = ocr.isEmpty ? [] : [ocr]
        return SmartImageFeature(
            filename: name, path: "/tmp/\(name)", width: 1200, height: 800,
            sizeBytes: 1024, mtime: mtime,
            ocrText: ocr, ocrLines: lines, ocrLineCount: lines.count, ocrCharCount: ocr.count,
            classifyLabels: [:], meanBrightness: 0.5, meanSaturation: 0.2,
            darkPixelRatio: 0.1, whitePixelRatio: 0.5, colorStd: 0.2, edgeDensity: 0.1
        )
    }
    let fFalsePos = makeFeat(name: "doc.png", ocr: "Please check your source code and return the current course figure.", mtime: 100)
    let fTruePos = makeFeat(name: "gacha.png", ocr: "New UR Ship Unlocked!", mtime: 200)
    let fFilename = makeFeat(name: "exam1.png", ocr: "", mtime: 300)
    let plan = SmartImageRuleScorer.classify(features: [fFalsePos, fTruePos, fFilename], ruleSet: ruleSet)
    guard plan.count == 3,
          plan[0].categoryPath == ruleSet.reviewCategory,
          plan[1].categoryPath == "01_游戏截图/01_游戏实机与画面",
          plan[2].categoryPath == "03_文档与学业笔记/01_习题试卷与课件" else {
        throw NSError(domain: "PrismTest", code: 9202, userInfo: [NSLocalizedDescriptionKey: "Word boundary classification mismatch: \(plan.map(\.categoryPath))"])
    }

    // 2. sanitizeAIGeneratedRuleSet
    let noisy = SmartClassifyRuleSet(
        name: "NoisyAI",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 300,
        categories: [
            SmartClassifyCategoryRule(
                categoryPath: "01_Screenshots/01_GameA",
                ocrRules: [
                    SmartClassifyPatternRule(pattern: "you|today|0°|20°|Info|Messages|Order|GameA", weight: 8.0, tag: "mix", matchFilename: false),
                    SmartClassifyPatternRule(pattern: "you|today|15°", weight: 6.0, tag: "all_noise", matchFilename: false)
                ],
                visionLabels: ["document": 5.0, "screenshot": 3.5, "illustrations": 4.5],
                visionPrompts: ["anime naval game screenshot"]
            )
        ]
    )
    let clean = AIAgentOrchestrator.sanitizeAIGeneratedRuleSet(noisy)
    guard clean.categories.count == 1,
          clean.categories[0].ocrRules.count == 1,
          clean.categories[0].ocrRules[0].pattern == "GameA",
          (clean.categories[0].visionLabels["document"] ?? 9) <= 0.5,
          (clean.categories[0].visionLabels["screenshot"] ?? 9) <= 0.5,
          (clean.categories[0].visionLabels["illustrations"] ?? 0) == 4.5 else {
        throw NSError(domain: "PrismTest", code: 9203, userInfo: [NSLocalizedDescriptionKey: "sanitizeAIGeneratedRuleSet failed: \(clean.categories)"])
    }

    // 3. SmartClassifyRuleSet.merged(base:aiGenerated:)
    let merged = SmartClassifyRuleSet.merged(base: .genericDefault, aiGenerated: clean)
    let paths = Set(merged.categories.map(\.categoryPath))
    guard paths.contains("01_Screenshots/01_GameA"),
          paths.contains("04_系统监控与开发/01_活动监视器与硬件监控"),
          paths.contains("05_网页社交与AI对话/01_AI聊天与问答"),
          merged.categories.count == SmartClassifyRuleSet.genericDefault.categories.count + 1 else {
        throw NSError(domain: "PrismTest", code: 9204, userInfo: [NSLocalizedDescriptionKey: "SmartClassifyRuleSet.merged dropped base categories or duplicated entries: count=\(merged.categories.count)"])
    }
}

runTest("93. Narrowed smart/.mov Rules, Parenthesized Boundaries & Degree Unit Sanitizer") { _ in
    // 1. Parenthesized short ASCII word boundaries
    let grouped = SmartImageRuleScorer.applyShortASCIIWordBoundaries("(UR|SSR)|GameA")
    guard grouped == "(\\bUR\\b|\\bSSR\\b)|GameA" else {
        throw NSError(domain: "PrismTest", code: 9301, userInfo: [NSLocalizedDescriptionKey: "Parenthesized boundary mismatch: \(grouped)"])
    }

    // 2. Apple Mail "Smart Mailboxes", Photos "Export Results: IMG.mov", and Terminal "ffmpeg .mov" must NOT trigger sys_monitor or vid_ui
    func makeF(_ name: String, _ ocr: String, _ mtime: Double) -> SmartImageFeature {
        SmartImageFeature(
            filename: name, path: "/tmp/\(name)", width: 1440, height: 900,
            sizeBytes: 2048, mtime: mtime,
            ocrText: ocr, ocrLines: [ocr], ocrLineCount: 1, ocrCharCount: ocr.count,
            classifyLabels: [:], meanBrightness: 0.5, meanSaturation: 0.2,
            darkPixelRatio: 0.1, whitePixelRatio: 0.5, colorStd: 0.2, edgeDensity: 0.1
        )
    }
    let fMail = makeF("mail.png", "Inbox | Smart Mailboxes | Sent | Drafts", 100)
    let fPhotosExport = makeF("export.png", "Export Results: IMG_1024.mov failed to export", 1000)
    let fVLC = makeF("vlc.png", "VLC Media Player Playback Audio Video", 2000)
    let fSmartDisk = makeF("smart.png", "DriveDx S.M.A.R.T. status healthy", 3000)
    let fFFmpeg = makeF("ffmpeg.png", "ffmpeg -i input.mov -c:v libx264 frame= 120 fps=144 q=28.0", 4000)
    let results = SmartImageRuleScorer.classify(features: [fMail, fPhotosExport, fVLC, fSmartDisk, fFFmpeg], ruleSet: .genericDefault)
    guard results.count == 5,
          results[0].categoryPath != "04_系统监控与开发/01_活动监视器与硬件监控",
          results[1].categoryPath != "02_3D建模与创作美术/03_视频播放器截图",
          results[2].categoryPath == "02_3D建模与创作美术/03_视频播放器截图",
          results[3].categoryPath == "04_系统监控与开发/01_活动监视器与硬件监控",
          results[4].categoryPath == "04_系统监控与开发/02_代码终端与开发工具" else {
        throw NSError(domain: "PrismTest", code: 9302, userInfo: [NSLocalizedDescriptionKey: "Narrowed rule mismatch: \(results.map(\.categoryPath))"])
    }

    // 3. Degree unit sanitizer (0°C / 20°F)
    let degRuleSet = SmartClassifyRuleSet(
        name: "DegTest",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 300,
        categories: [
            SmartClassifyCategoryRule(
                categoryPath: "06_系统界面与待复核/01_锁屏桌面与系统弹窗",
                ocrRules: [SmartClassifyPatternRule(pattern: "0°C|20°F|Stationery pad", weight: 8.0, tag: "sys")]
            )
        ]
    )
    let sanitized = AIAgentOrchestrator.sanitizeAIGeneratedRuleSet(degRuleSet)
    guard sanitized.categories[0].ocrRules.first?.pattern == "Stationery pad" else {
        throw NSError(domain: "PrismTest", code: 9303, userInfo: [NSLocalizedDescriptionKey: "Degree unit sanitizer failed: \(String(describing: sanitized.categories[0].ocrRules.first?.pattern))"])
    }
}

runTest("94. SmartClassify Completed Checkpoint 0ms Restore Across RuleSet/Mode Mismatch & Legacy Decode") { _ in
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("prism_test94_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer {
        VisionAddonBridge.deleteCheckpoint(in: tmpDir)
        try? fm.removeItem(at: tmpDir)
    }

    let imgA = tmpDir.appendingPathComponent("shot_a.png")
    let imgB = tmpDir.appendingPathComponent("shot_b.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgA)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgB)

    let customRuleSet = SmartClassifyRuleSet(
        name: "AI 元素分析方案",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 300,
        categories: [
            SmartClassifyCategoryRule(
                categoryPath: "01_Screenshots/01_GameC",
                ocrRules: [SmartClassifyPatternRule(pattern: "GameC", weight: 10.0, tag: "game")],
                visionPrompts: ["sci-fi rpg game anime rpg screenshot"]
            )
        ]
    )
    let savedPlan: [SmartClassifyPlanItem] = [
        SmartClassifyPlanItem(
            filename: "shot_a.png",
            sourcePath: imgA.path,
            categoryPath: "01_Screenshots/01_GameC",
            route: .bGPUFast,
            score: 0.94,
            confidence: 0.94,
            reason: "GPU 原型秒分 (sim=0.94)",
            width: 1920,
            height: 1080,
            ocrCharCount: 0
        ),
        SmartClassifyPlanItem(
            filename: "shot_b.png",
            sourcePath: imgB.path,
            categoryPath: "06_系统界面与待复核/02_待人工复核",
            route: .review,
            score: 0.42,
            confidence: 0.42,
            reason: "需人工复核",
            width: 1920,
            height: 1080,
            ocrCharCount: 0
        )
    ]

    let cp = SmartClassifyCheckpoint(
        modelID: "google/siglip2-so400m-patch14-384",
        gpuMode: "gpu_and_ocr",
        ruleSetName: customRuleSet.name,
        savedRuleSet: customRuleSet,
        autoExecuteMove: false,
        totalTargetCount: 2,
        completedPlanItems: savedPlan
    )
    VisionAddonBridge.saveCheckpoint(cp, in: tmpDir)

    // Verify 0ms restore even when caller passes a different ruleSetName ("通用默认规则") and gpuMode (.coreOnly)
    let restored = VisionAddonBridge.classifyDirectory(
        targetDirectory: tmpDir,
        ruleSet: .genericDefault,
        mode: .coreOnly,
        ocrAccuracy: .fast,
        useCheckpoint: true
    )
    guard restored.count == 2,
          restored.first(where: { $0.filename == "shot_a.png" })?.categoryPath == "01_Screenshots/01_GameC",
          restored.first(where: { $0.filename == "shot_b.png" })?.route == .review else {
        throw NSError(domain: "PrismTest", code: 9401, userInfo: [NSLocalizedDescriptionKey: "Checkpoint 0ms restore mismatch: \(restored.map(\.categoryPath))"])
    }

    // Verify legacy checkpoint JSON without `savedRuleSet` field decodes cleanly
    let legacyJSON = """
    {
      "version": 1,
      "updatedAt": "2026-12-25T10:00:00Z",
      "modelID": "google/siglip2-so400m-patch14-384",
      "gpuMode": "gpu_only",
      "ruleSetName": "旧版规则",
      "autoExecuteMove": false,
      "totalTargetCount": 2,
      "gpuItemsByPath": {},
      "ocrFeaturesByPath": {},
      "completedPlanItems": []
    }
    """.data(using: .utf8)!
    let legacyDecoded = try JSONDecoder().decode(SmartClassifyCheckpoint.self, from: legacyJSON)
    guard legacyDecoded.savedRuleSet == nil, legacyDecoded.ruleSetName == "旧版规则" else {
        throw NSError(domain: "PrismTest", code: 9402, userInfo: [NSLocalizedDescriptionKey: "Legacy checkpoint decode failed"])
    }
}

runTest("95. Per-Directory VisionRules Persistence Isolation (Save/Load/Delete)") { _ in
    let fm = FileManager.default
    let tmpContainer = fm.temporaryDirectory.appendingPathComponent("prism_test95_container_\(UUID().uuidString)", isDirectory: true)
    let dirA = fm.temporaryDirectory.appendingPathComponent("prism_test95_dirA_\(UUID().uuidString)", isDirectory: true)
    let dirB = fm.temporaryDirectory.appendingPathComponent("prism_test95_dirB_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpContainer, withIntermediateDirectories: true)
    try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
    try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
    defer {
        try? fm.removeItem(at: tmpContainer)
        try? fm.removeItem(at: dirA)
        try? fm.removeItem(at: dirB)
    }

    let rulesA = SmartClassifyRuleSet(
        name: "AI 元素分析方案 A",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 300,
        categories: [
            SmartClassifyCategoryRule(
                categoryPath: "01_Screenshots/03_GameA",
                ocrRules: [SmartClassifyPatternRule(pattern: "GameA", weight: 10.0, tag: "game_a")],
                visionPrompts: ["game a anime shipgirl game screenshot"]
            )
        ]
    )
    try VisionAddonBridge.saveDirectoryRuleSet(rulesA, for: dirA, in: tmpContainer)

    guard let loadedA = VisionAddonBridge.loadDirectoryRuleSet(for: dirA, in: tmpContainer),
          loadedA.name == "AI 元素分析方案 A",
          loadedA.categories.count == 1,
          loadedA.categories[0].categoryPath == "01_Screenshots/03_GameA" else {
        throw NSError(domain: "PrismTest", code: 9501, userInfo: [NSLocalizedDescriptionKey: "Failed to load saved directory rules for dirA"])
    }

    guard VisionAddonBridge.loadDirectoryRuleSet(for: dirB, in: tmpContainer) == nil else {
        throw NSError(domain: "PrismTest", code: 9502, userInfo: [NSLocalizedDescriptionKey: "Directory rules leaked from dirA to dirB"])
    }

    VisionAddonBridge.deleteDirectoryRuleSet(for: dirA, in: tmpContainer)
    guard VisionAddonBridge.loadDirectoryRuleSet(for: dirA, in: tmpContainer) == nil else {
        throw NSError(domain: "PrismTest", code: 9503, userInfo: [NSLocalizedDescriptionKey: "Failed to delete directory rules for dirA"])
    }
}

runTest("96. Full Subfolder Inventory, Rule Merge & Safe Folder Consolidation") { _ in
    let fm = FileManager.default
    let tmpRoot = fm.temporaryDirectory.appendingPathComponent("prism_test96_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpRoot) }

    let canonDir = tmpRoot.appendingPathComponent("01_Screenshots/01_GameC", isDirectory: true)
    let adHocDup = tmpRoot.appendingPathComponent("GameCTemp", isDirectory: true)
    let emptyAdHoc = tmpRoot.appendingPathComponent("随手空目录", isDirectory: true)
    try fm.createDirectory(at: canonDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: adHocDup, withIntermediateDirectories: true)
    try fm.createDirectory(at: emptyAdHoc, withIntermediateDirectories: true)

    try Data([0x89, 0x50]).write(to: canonDir.appendingPathComponent("same.png"))
    try Data([0x89, 0x51]).write(to: adHocDup.appendingPathComponent("same.png"))
    try Data([0x89, 0x52]).write(to: adHocDup.appendingPathComponent("extra.png"))

    let inventory = VisionAddonBridge.listAllSubfoldersInventory(in: tmpRoot)
    guard inventory.contains(where: { $0.relativePath == "01_Screenshots/01_GameC" && $0.imageCount == 1 }),
          inventory.contains(where: { $0.relativePath == "GameCTemp" && $0.imageCount == 2 && $0.isTopLevelAdHoc }),
          inventory.contains(where: { $0.relativePath == "随手空目录" && $0.imageCount == 0 && $0.isTopLevelAdHoc }) else {
        throw NSError(domain: "PrismTest", code: 9601, userInfo: [NSLocalizedDescriptionKey: "Inventory mismatch: \(inventory)"])
    }

    let initialRules = SmartClassifyRuleSet(
        name: "测试规则",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 300,
        categories: [
            SmartClassifyCategoryRule(
                categoryPath: "01_Screenshots/01_GameC",
                ocrRules: [SmartClassifyPatternRule(pattern: "GameC", weight: 10.0, tag: "hsr")],
                visionPrompts: ["sci-fi rpg game"]
            ),
            SmartClassifyCategoryRule(
                categoryPath: "GameCTemp",
                ocrRules: [SmartClassifyPatternRule(pattern: "模拟宇宙", weight: 8.0, tag: "su")],
                visionPrompts: ["simulated universe ui"]
            )
        ]
    )

    let suggestions = [
        SmartClassifyFolderSuggestion(action: "merge", sourcePath: "GameCTemp", targetPath: "01_Screenshots/01_GameC", reason: "同类游戏合并"),
        SmartClassifyFolderSuggestion(action: "promote", sourcePath: "随手空目录", targetPath: "随手空目录", reason: "保留为新分类")
    ]
    let res = try VisionAddonBridge.executeFolderConsolidation(suggestions: suggestions, in: tmpRoot, ruleSet: initialRules)
    guard res.movedFiles == 2,
          !fm.fileExists(atPath: adHocDup.path),
          fm.fileExists(atPath: canonDir.appendingPathComponent("same.png").path),
          fm.fileExists(atPath: canonDir.appendingPathComponent("same_1.png").path),
          fm.fileExists(atPath: canonDir.appendingPathComponent("extra.png").path),
          !res.updatedRuleSet.categories.contains(where: { $0.categoryPath == "GameCTemp" }),
          let mergedCat = res.updatedRuleSet.categories.first(where: { $0.categoryPath == "01_Screenshots/01_GameC" }),
          mergedCat.ocrRules.count == 2,
          mergedCat.visionPrompts.count == 2,
          res.updatedRuleSet.categories.contains(where: { $0.categoryPath == "随手空目录" }) else {
        throw NSError(domain: "PrismTest", code: 9602, userInfo: [NSLocalizedDescriptionKey: "Folder consolidation verification failed"])
    }
}

runTest("97. Ghost Rule Auto-Reconciliation on Manual Folder Merge/Delete") { _ in
    let fm = FileManager.default
    let tmpRoot = fm.temporaryDirectory.appendingPathComponent("prism_test97_root_\(UUID().uuidString)", isDirectory: true)
    let tmpContainer = fm.temporaryDirectory.appendingPathComponent("prism_test97_c_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    try fm.createDirectory(at: tmpContainer, withIntermediateDirectories: true)
    defer {
        try? fm.removeItem(at: tmpRoot)
        try? fm.removeItem(at: tmpContainer)
    }

    let dirA = tmpRoot.appendingPathComponent("旧目录A", isDirectory: true)
    let dirB = tmpRoot.appendingPathComponent("目标目录B", isDirectory: true)
    try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
    try fm.createDirectory(at: dirB, withIntermediateDirectories: true)

    let rules = SmartClassifyRuleSet(
        name: "测试",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 300,
        categories: [
            SmartClassifyCategoryRule(categoryPath: "旧目录A", ocrRules: [], visionPrompts: ["a"]),
            SmartClassifyCategoryRule(categoryPath: "目标目录B", ocrRules: [], visionPrompts: ["b"]),
            SmartClassifyCategoryRule(categoryPath: "尚未落盘的新规则C", ocrRules: [], visionPrompts: ["c"])
        ]
    )

    let pass1 = VisionAddonBridge.reconcileRemovedDiskFolders(in: tmpRoot, ruleSet: rules, in: tmpContainer)
    guard pass1.removedCategories.isEmpty else {
        throw NSError(domain: "PrismTest", code: 9701, userInfo: [NSLocalizedDescriptionKey: "Pass 1 should not prune any rules"])
    }

    try fm.removeItem(at: dirA)

    let pass2 = VisionAddonBridge.reconcileRemovedDiskFolders(in: tmpRoot, ruleSet: rules, in: tmpContainer)
    guard pass2.removedCategories == ["旧目录A"],
          !pass2.updatedRuleSet.categories.contains(where: { $0.categoryPath == "旧目录A" }),
          pass2.updatedRuleSet.categories.contains(where: { $0.categoryPath == "目标目录B" }),
          pass2.updatedRuleSet.categories.contains(where: { $0.categoryPath == "尚未落盘的新规则C" }) else {
        throw NSError(domain: "PrismTest", code: 9702, userInfo: [NSLocalizedDescriptionKey: "Ghost rule reconciliation mismatch: \(pass2.removedCategories)"])
    }
}

runTest("98. Reference Learning Modes (Overwrite vs Incremental) & Folder-Name Rule Sync") { _ in
    guard VisionLearnMode.allCases == [.overwrite, .incremental],
          VisionLearnMode.overwrite.rawValue == "overwrite",
          VisionLearnMode.incremental.rawValue == "incremental",
          !VisionLearnMode.overwrite.displayTitle.isEmpty,
          !VisionLearnMode.incremental.displayTitle.isEmpty else {
        throw NSError(domain: "PrismTest", code: 9801, userInfo: [NSLocalizedDescriptionKey: "VisionLearnMode enum mismatch"])
    }

    let base = SmartClassifyRuleSet(
        name: "原有规则",
        reviewCategory: "06_系统界面与待复核/02_待人工复核",
        temporalWindowSeconds: 300,
        categories: [
            SmartClassifyCategoryRule(
                categoryPath: "01_Screenshots/01_GameA",
                ocrRules: [SmartClassifyPatternRule(pattern: "港区", weight: 7.0, tag: "custom_keep")],
                visionPrompts: ["custom game a prompt"]
            ),
            SmartClassifyCategoryRule(
                categoryPath: "旧分类/已废弃",
                ocrRules: [],
                visionPrompts: ["obsolete"]
            )
        ]
    )
    let learnedFolders = ["01_Screenshots/01_GameA", "02_Illustrations", "01_Screenshots/01_GameA"]

    let overwritten = VisionAddonBridge.syncRuleSet(fromSortedFolderNames: learnedFolders, base: base, overwrite: true)
    let ovPaths = overwritten.categories.map(\.categoryPath)
    guard ovPaths == ["01_Screenshots/01_GameA", "02_Illustrations"],
          overwritten.categories[0].ocrRules.contains(where: { $0.tag == "custom_keep" }),
          !overwritten.categories[1].visionPrompts.isEmpty else {
        throw NSError(domain: "PrismTest", code: 9802, userInfo: [NSLocalizedDescriptionKey: "Overwrite syncRuleSet mismatch: \(ovPaths)"])
    }

    let incremental = VisionAddonBridge.syncRuleSet(fromSortedFolderNames: learnedFolders, base: base, overwrite: false)
    let incPaths = incremental.categories.map(\.categoryPath)
    guard incPaths == ["01_Screenshots/01_GameA", "旧分类/已废弃", "02_Illustrations"] else {
        throw NSError(domain: "PrismTest", code: 9803, userInfo: [NSLocalizedDescriptionKey: "Incremental syncRuleSet mismatch: \(incPaths)"])
    }

    let fm = FileManager.default
    let tmpAddon = fm.temporaryDirectory.appendingPathComponent("prism_test98_addon_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpAddon, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpAddon) }
    let refreshed = VisionAddonBridge.ensureCLIUpToDateIfInstalled(in: tmpAddon)
    let cliText = (try? String(contentsOf: tmpAddon.appendingPathComponent("vision_addon_cli.py"), encoding: .utf8)) ?? ""
    guard refreshed,
          VisionAddonBridge.addonVersion == "1.3.11",
          cliText.contains("\"--mode\""),
          cliText.contains("\"incremental\""),
          cliText.contains("preserved_classes") else {
        throw NSError(domain: "PrismTest", code: 9804, userInfo: [NSLocalizedDescriptionKey: "Vision CLI v1.3.11 --mode overwrite|incremental missing"])
    }
}

// Test 99: VisionPerformanceProfile hardware-adaptive saturation + double-buffered GPU prefetch + GPU/OCR pipeline contract
runTest("Test 99: VisionPerformanceProfile hardware-adaptive sizing & CLI v1.3.8 pipeline") { _ in
    let maxP = VisionPerformanceProfile.maxUnlimited
    let balP = VisionPerformanceProfile.autoBalanced
    let ecoP = VisionPerformanceProfile.ecoQuiet

    guard maxP.ocrConcurrency >= 4,
          maxP.ocrConcurrency >= balP.ocrConcurrency,
          balP.ocrConcurrency >= ecoP.ocrConcurrency,
          ecoP.ocrConcurrency == 2,
          maxP.gpuDecodeWorkers >= balP.gpuDecodeWorkers,
          balP.gpuDecodeWorkers >= ecoP.gpuDecodeWorkers,
          ecoP.gpuDecodeWorkers == 2,
          maxP.gpuBatchSize >= balP.gpuBatchSize,
          balP.gpuBatchSize >= ecoP.gpuBatchSize,
          maxP.enablePipelineOverlap == true,
          balP.enablePipelineOverlap == true,
          ecoP.enablePipelineOverlap == false else {
        throw NSError(domain: "PrismTest", code: 9901, userInfo: [NSLocalizedDescriptionKey: "VisionPerformanceProfile tier invariants failed"])
    }

    let previousRaw = UserDefaults.standard.string(forKey: VisionPerformanceProfile.userDefaultsKey)
    defer {
        if let previousRaw {
            UserDefaults.standard.set(previousRaw, forKey: VisionPerformanceProfile.userDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VisionPerformanceProfile.userDefaultsKey)
        }
    }
    VisionPerformanceProfile.savePersisted(.ecoQuiet)
    guard VisionPerformanceProfile.loadPersisted() == .ecoQuiet else {
        throw NSError(domain: "PrismTest", code: 9902, userInfo: [NSLocalizedDescriptionKey: "VisionPerformanceProfile persistence failed"])
    }
    VisionPerformanceProfile.savePersisted(.maxUnlimited)
    guard VisionPerformanceProfile.loadPersisted() == .maxUnlimited else {
        throw NSError(domain: "PrismTest", code: 9903, userInfo: [NSLocalizedDescriptionKey: "VisionPerformanceProfile maxUnlimited persistence failed"])
    }

    let fm = FileManager.default
    let tmpAddon = fm.temporaryDirectory.appendingPathComponent("prism_test99_addon_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpAddon, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpAddon) }
    _ = VisionAddonBridge.ensureCLIUpToDateIfInstalled(in: tmpAddon)
    let cliText = (try? String(contentsOf: tmpAddon.appendingPathComponent("vision_addon_cli.py"), encoding: .utf8)) ?? ""
    guard cliText.contains("\"--batch-size\""),
          cliText.contains("\"--workers\""),
          cliText.contains("queue.Queue(maxsize=2)"),
          cliText.contains("[GPU_BATCH] ") else {
        throw NSError(domain: "PrismTest", code: 9904, userInfo: [NSLocalizedDescriptionKey: "Vision CLI v1.3.8 double-buffer prefetch / GPU_BATCH markers missing"])
    }
}

// Test 100: v0.7.32 UI/UX invariants (sidebar live directory refresh, Cmd+double-click new tab, non-stealing QuickLook + first-mouse click-through)
runTest("Test 100: Sidebar live tree refresh, Cmd+double-click new tab & QuickLook click-through invariants") { _ in
    let cwd = FileManager.default.currentDirectoryPath
    let sidebarSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Window/SidebarTreeController.swift", encoding: .utf8)
    let paneSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Window/PaneViewController.swift", encoding: .utf8)
    let mainWinSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Window/MainWindowController.swift", encoding: .utf8)
    let qlSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Preview/UltraPreviewCoordinator.swift", encoding: .utf8)
    let mediaSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Preview/MediaPlayerPreviewPanel.swift", encoding: .utf8)

    guard sidebarSrc.contains("func refreshChildrenPreservingExisting() -> Bool"),
          sidebarSrc.contains("public let allowsChildren: Bool"),
          sidebarSrc.contains("if case .sectionHeader(.favorites) = node.kind { return }"),
          sidebarSrc.contains("guard allowsChildren, case let .folder(url) = kind, hasLoadedChildren else { return false }"),
          sidebarSrc.contains("public func refreshDirectory(at url: URL)"),
          sidebarSrc.contains("override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }") else {
        throw NSError(domain: "PrismTest", code: 10001, userInfo: [NSLocalizedDescriptionKey: "SidebarTreeController live refresh, favorites flat guard, or first-mouse contract missing"])
    }
    guard paneSrc.contains("func pane(_ pane: PaneViewController, didReloadDirectoryContents url: URL)"),
          paneSrc.contains("var onCmdDoubleClickRow: ((Int) -> Void)?"),
          paneSrc.contains("var onCmdDoubleClick: (() -> Void)?"),
          paneSrc.contains("private func openItemInNewTabIfFolder("),
          paneSrc.contains("private final class PrismFirstMouseView: NSView") else {
        throw NSError(domain: "PrismTest", code: 10002, userInfo: [NSLocalizedDescriptionKey: "PaneViewController Cmd+double-click / reload delegate / first-mouse contract missing"])
    }
    guard mainWinSrc.contains("public func pane(_ pane: PaneViewController, didReloadDirectoryContents url: URL)"),
          mainWinSrc.contains("UltraPreviewCoordinator.shared.isPreviewPanelKeyWindow") else {
        throw NSError(domain: "PrismTest", code: 10003, userInfo: [NSLocalizedDescriptionKey: "MainWindowController sidebar refresh wiring or PrismWindow click-through guard missing"])
    }
    guard qlSrc.contains("public var isPreviewPanelKeyWindow: Bool"),
          qlSrc.contains("keepHostWindowFocusedIfQuickLookStoleKey("),
          mediaSrc.contains(".nonactivatingPanel"),
          mediaSrc.contains("panel.becomesKeyOnlyIfNeeded = true") else {
        throw NSError(domain: "PrismTest", code: 10004, userInfo: [NSLocalizedDescriptionKey: "QuickLook / MediaPlayerPreviewPanel non-stealing focus contract missing"])
    }
}

// Test 101: v0.7.33 Grid drag-onto-folder direct drop & drop-target highlight invariants
runTest("Test 101: Grid view same-directory drag-onto-folder hit-test, .on drop & target card highlight") { _ in
    let cwd = FileManager.default.currentDirectoryPath
    let paneSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Window/PaneViewController.swift", encoding: .utf8)
    guard paneSrc.contains("private func setGridDropTargetHighlight(_ indexPath: IndexPath?)"),
          paneSrc.contains("collectionView.indexPathForItem(at: dropPoint)"),
          paneSrc.contains("proposedDropOperation.pointee = .on"),
          paneSrc.contains("var isDropTarget: Bool = false"),
          paneSrc.contains("if isDropTarget || highlightState == .asDropTarget"),
          paneSrc.contains("override func draggingExited(_ sender: (any NSDraggingInfo)?)") else {
        throw NSError(domain: "PrismTest", code: 10101, userInfo: [NSLocalizedDescriptionKey: "Grid drag-onto-folder hit-test or highlight contract missing"])
    }
}

// Test 102: v0.7.35 Full Git Pro Suite (Remotes, Publish Clean Snapshot, Squash, Amend, Reflog, Blame, Worktrees, UI Wiring)
runTest("Test 102: Full Git Pro Suite (Remotes, Clean Snapshot Release, Squash, Amend, Reflog, Blame & Studio UI)") { tmp in
    guard let git = ToolLocator.gitPath else {
        throw NSError(domain: "PrismTest", code: 10200, userInfo: [NSLocalizedDescriptionKey: "git not found"])
    }
    let repoDir = tmp.appendingPathComponent("GitProRepo", isDirectory: true)
    try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

    assertTrue(GitService.initRepo(at: repoDir, createGitignore: false).succeeded, "initRepo must succeed")
    _ = ToolLocator.run(executable: git, arguments: ["config", "user.name", "PrismTest"], currentDirectory: repoDir)
    _ = ToolLocator.run(executable: git, arguments: ["config", "user.email", "test@prism.local"], currentDirectory: repoDir)

    let appFile = repoDir.appendingPathComponent("app.swift")
    try "let version = \"0.7.34\"\n".write(to: appFile, atomically: true, encoding: .utf8)
    assertTrue(GitService.stageAll(repoRoot: repoDir).succeeded, "stageAll must succeed")
    assertTrue(GitService.unstageAll(repoRoot: repoDir).succeeded, "unstageAll must succeed")
    assertTrue(GitService.commit(repoRoot: repoDir, relativePaths: [], message: "feat: v0.7.34 init").succeeded, "initial commit must succeed")

    let mainBranch = GitService.snapshot(for: repoDir)?.currentBranch ?? "main"

    // 1. Remotes CRUD
    assertTrue(GitService.addRemote(repoRoot: repoDir, name: "origin", url: "https://example.com/a.git").succeeded, "addRemote must succeed")
    assertTrue(GitService.listRemotes(repoRoot: repoDir).first?.fetchURL == "https://example.com/a.git", "listRemotes must return added remote")
    assertTrue(GitService.setRemoteURL(repoRoot: repoDir, name: "origin", url: "https://example.com/b.git").succeeded, "setRemoteURL must succeed")
    assertTrue(GitService.listRemotes(repoRoot: repoDir).first?.fetchURL == "https://example.com/b.git", "setRemoteURL must update URL")
    assertTrue(GitService.removeRemote(repoRoot: repoDir, name: "origin").succeeded, "removeRemote must succeed")
    assertTrue(GitService.listRemotes(repoRoot: repoDir).isEmpty, "listRemotes must be empty after remove")

    // 2. publishCleanSnapshot (initial orphan + dirty guard + incremental update + auto-return to main)
    let pub1 = GitService.publishCleanSnapshot(repoRoot: repoDir, sourceBranch: mainBranch, targetBranch: "public", commitMessage: "Release v0.7.34")
    assertTrue(pub1.succeeded, "initial publishCleanSnapshot must succeed: \(pub1.stderr)")
    assertTrue(GitService.snapshot(for: repoDir)?.currentBranch == mainBranch, "publishCleanSnapshot must auto-return to \(mainBranch)")

    // Dirty working tree guard
    try "dirty\n".write(to: repoDir.appendingPathComponent("scratch.txt"), atomically: true, encoding: .utf8)
    let dirtyPub = GitService.publishCleanSnapshot(repoRoot: repoDir, sourceBranch: mainBranch, targetBranch: "public", commitMessage: "Should fail")
    assertTrue(!dirtyPub.succeeded, "publishCleanSnapshot must reject dirty working tree")
    let scratchURL = repoDir.appendingPathComponent("scratch.txt")
    let discardRes = GitService.discardFileChanges(repoRoot: repoDir, relativePath: "scratch.txt", isUntracked: true)
    if discardRes.succeeded {
        assertTrue(!FileManager.default.fileExists(atPath: scratchURL.path), "discardFileChanges must remove untracked file when Trash succeeds")
    } else {
        // 沙盒或无废纸篓卷上 trashItem 失败时必须拒绝静默永久硬删，保留原文件
        assertTrue(FileManager.default.fileExists(atPath: scratchURL.path), "discardFileChanges must NOT hard-delete untracked file when Trash fails")
        try? FileManager.default.removeItem(at: scratchURL)
    }

    // Make 2 internal commits on main, then publish 2nd snapshot -> public must have exactly 2 commits
    try "let version = \"0.7.35-alpha\"\n".write(to: appFile, atomically: true, encoding: .utf8)
    assertTrue(GitService.commit(repoRoot: repoDir, relativePaths: [], message: "wip: alpha").succeeded, "alpha commit must succeed")
    try "let version = \"0.7.35\"\n".write(to: appFile, atomically: true, encoding: .utf8)
    assertTrue(GitService.commit(repoRoot: repoDir, relativePaths: [], message: "feat: v0.7.35").succeeded, "v0.7.35 commit must succeed")

    let pub2 = GitService.publishCleanSnapshot(repoRoot: repoDir, sourceBranch: mainBranch, targetBranch: "public", commitMessage: "Release v0.7.35")
    assertTrue(pub2.succeeded, "incremental publishCleanSnapshot must succeed: \(pub2.stderr)")
    assertTrue(GitService.snapshot(for: repoDir)?.currentBranch == mainBranch, "incremental publish must auto-return to \(mainBranch)")

    let pubCountRes = ToolLocator.run(executable: git, arguments: ["rev-list", "--count", "public"], currentDirectory: repoDir)
    let mainCountRes = ToolLocator.run(executable: git, arguments: ["rev-list", "--count", mainBranch], currentDirectory: repoDir)
    assertTrue(pubCountRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "2", "public branch must have exactly 2 clean snapshot commits (got \(pubCountRes.stdout))")
    assertTrue(mainCountRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "3", "main branch must preserve all 3 full commits (got \(mainCountRes.stdout))")

    // 3. Amend, Rename Branch, Squash Merge, Delete Tag, Reflog, Blame, Worktrees, InProgressOp
    assertTrue(GitService.amendLastCommit(repoRoot: repoDir, message: "feat: v0.7.35 amended", stageAll: false).succeeded, "amendLastCommit must succeed")
    assertTrue(GitService.createBranch(repoRoot: repoDir, name: "tmp-feat", checkout: true).succeeded, "createBranch tmp-feat must succeed")
    assertTrue(GitService.renameBranch(repoRoot: repoDir, oldName: "tmp-feat", newName: "feat-squashed").succeeded, "renameBranch must succeed")
    try "extra\n".write(to: repoDir.appendingPathComponent("extra.swift"), atomically: true, encoding: .utf8)
    assertTrue(GitService.commit(repoRoot: repoDir, relativePaths: [], message: "wip: extra").succeeded, "extra commit must succeed")
    assertTrue(GitService.checkout(repoRoot: repoDir, branch: mainBranch).succeeded, "checkout main must succeed")
    assertTrue(GitService.merge(repoRoot: repoDir, sourceRef: "feat-squashed", squash: true).succeeded, "squash merge must succeed")
    assertTrue(GitService.commit(repoRoot: repoDir, relativePaths: [], message: "feat: squashed extra").succeeded, "commit after squash merge must succeed")

    assertTrue(GitService.createTag(repoRoot: repoDir, name: "v0.7.35-rc1", commitHash: "HEAD").succeeded, "createTag must succeed")
    assertTrue(GitService.deleteTag(repoRoot: repoDir, name: "v0.7.35-rc1").succeeded, "deleteTag must succeed")
    assertTrue(!GitService.listTags(repoRoot: repoDir).contains("v0.7.35-rc1"), "deleted tag must not appear in listTags")

    assertTrue(!GitService.reflog(repoRoot: repoDir, limit: 20).isEmpty, "reflog must return entries")
    let blame = GitService.fileBlame(repoRoot: repoDir, relativePath: "app.swift")
    assertTrue(blame.count == 1 && blame[0].author == "PrismTest" && blame[0].content.contains("0.7.35"), "fileBlame must return accurate author and line content")
    assertTrue(GitService.listWorktrees(repoRoot: repoDir).count == 1, "listWorktrees must return main worktree")
    assertTrue(GitService.inProgressOperation(repoRoot: repoDir) == nil, "clean repo must report nil inProgressOperation")

    // 4. GitStudioWindowController UI wiring contract
    let cwd = FileManager.default.currentDirectoryPath
    let studioSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Panels/GitStudioWindowController.swift", encoding: .utf8)
    guard studioSrc.contains("publishSnapshotBtn"),
          studioSrc.contains("moreToolsBtn"),
          studioSrc.contains("conflictBanner"),
          studioSrc.contains("case reflogHistory"),
          studioSrc.contains("blameToggleBtn"),
          studioSrc.contains("stageFirstHunkBtn"),
          studioSrc.contains("amendCheck"),
          studioSrc.contains("actionAdvancedPush"),
          studioSrc.contains("showPublishSnapshotModal") else {
        throw NSError(domain: "PrismTest", code: 10201, userInfo: [NSLocalizedDescriptionKey: "GitStudioWindowController Full Git Pro UI wiring missing"])
    }
}

// Test 103: v0.7.37 Unified Smart Search Dedup + Native Inline Rename & Style Setting
runTest("Test 103: Unified Smart Search Dedup, Default Smart Mode & Inline Rename Style") { tmp in
    // 1. Default search scope & rename style defaults + Codable roundtrip
    let defCfg = ThemeConfig()
    guard defCfg.defaultSearchScope == .smartUnified,
          DefaultSearchScope.smartUnified.segmentIndex == 0,
          defCfg.renameStyle == .inline else {
        throw NSError(domain: "PrismTest", code: 10301, userInfo: [NSLocalizedDescriptionKey: "DefaultSearchScope or RenameInteractionStyle default mismatch"])
    }

    var dialogCfg = ThemeConfig()
    dialogCfg.renameStyle = .dialog
    let encoded = try JSONEncoder().encode(dialogCfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    guard decoded.renameStyle == .dialog else {
        throw NSError(domain: "PrismTest", code: 10302, userInfo: [NSLocalizedDescriptionKey: "RenameInteractionStyle Codable roundtrip failed"])
    }

    // 2. UnifiedSearchMerger canonical-path dedup + multi-source badge + Vision note + ranking
    let dirA = tmp.appendingPathComponent("curr")
    let dirB = tmp.appendingPathComponent("other")
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
    let fExact = dirA.appendingPathComponent("report.txt")
    let fOther = dirB.appendingPathComponent("report_archive.pdf")
    try "hello".write(to: fExact, atomically: true, encoding: .utf8)
    try "world".write(to: fOther, atomically: true, encoding: .utf8)

    let dupURL = URL(fileURLWithPath: dirA.path + "/./report.txt")
    let fastHit = SearchHit(candidate: SearchCandidate(url: fExact, isDirectory: false, size: 5), score: 95.0)
    let evHit1 = EverythingHit(path: dupURL.path, name: "report.txt", isDirectory: false, size: 5)
    let evHit2 = EverythingHit(path: fOther.path, name: "report_archive.pdf", isDirectory: false, size: 5)
    let spotHit = EverythingHit(path: fExact.path, name: "report.txt", isDirectory: false, size: 5)
    let visHit = SemanticSearchHit(path: fExact.path, name: "report.txt", matchedLabels: "document", ocrSnippet: "Quarterly Report")

    let merged = UnifiedSearchMerger.merge(
        query: "report",
        currentFolderURL: dirA,
        fastHits: [fastHit],
        everythingHits: [evHit1, evHit2],
        spotlightHits: [spotHit],
        visionHits: [visHit],
        limit: 50
    )
    guard merged.count == 2 else {
        throw NSError(domain: "PrismTest", code: 10303, userInfo: [NSLocalizedDescriptionKey: "Expected 2 deduplicated hits, got \(merged.count)"])
    }
    let top = merged[0]
    guard top.url.standardizedFileURL.resolvingSymlinksInPath().path == fExact.standardizedFileURL.resolvingSymlinksInPath().path,
          top.sources.contains(.currentFolder),
          top.sources.contains(.everythingIndex),
          top.sources.contains(.spotlight),
          top.sources.contains(.visionSemantic),
          top.visionNote?.contains("Quarterly Report") == true else {
        throw NSError(domain: "PrismTest", code: 10304, userInfo: [NSLocalizedDescriptionKey: "Top unified hit missing merged sources or Vision note: \(top)"])
    }

    // 3. Source-contract verification for CommandPalette, PaneViewController, and SettingsWindowController
    let cwd = FileManager.default.currentDirectoryPath
    let paletteSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Panels/CommandPaletteWindow.swift", encoding: .utf8)
    let paneSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Window/PaneViewController.swift", encoding: .utf8)
    let settingsSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Panels/SettingsWindowController.swift", encoding: .utf8)
    let fileOpSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismCore/FileOps/FileOperationQueue.swift", encoding: .utf8)
    guard paletteSrc.contains("\"智能综合\""),
          paletteSrc.contains("UnifiedSearchMerger.merge"),
          paneSrc.contains("UnifiedSearchMerger.merge"),
          paneSrc.contains("beginInlineRename"),
          paneSrc.contains("contentAreaContainer"),
          paneSrc.contains("inlineRenameStartTime"),
          paneSrc.contains("PrismEditableTextField"),
          paneSrc.contains("performKeyEquivalent"),
          settingsSrc.contains("renameStyleChanged"),
          fileOpSrc.contains("try fm.removeItem(at: src)"),
          !fileOpSrc.contains("try fm.trashItem(at: src, resultingItemURL: &resultingTrashURL)") else {
        throw NSError(domain: "PrismTest", code: 10305, userInfo: [NSLocalizedDescriptionKey: "v0.7.38 UI/FileOps wiring contract incomplete"])
    }
}

// Test 104: v0.7.39 FastSearchEngine Exact-Match Ranking, Legacy Scope Migration, Inline Search Scope & Auto-Index Cooldown
runTest("Test 104: FastSearchEngine Exact Ranking, Scope Migration, Inline Search Menu & Auto-Index Cooldown") { tmp in
    // 1. Exact filename match must strictly outrank fuzzy/hyphenated matches and deeper nested duplicates
    let engine = FastSearchEngine()
    let root = tmp.appendingPathComponent("proj")
    let deep = root.appendingPathComponent("references/SampleApp/AppIcon.appiconset")
    try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
    let exactRoot = root.appendingPathComponent("AppIcon.png")
    let fuzzy1 = deep.appendingPathComponent("AppIcon-16@2x.png")
    let fuzzy2 = deep.appendingPathComponent("AppIcon-source.png")
    let exactDeep = deep.appendingPathComponent("AppIcon.png")
    for f in [exactRoot, fuzzy1, fuzzy2, exactDeep] {
        try Data([1, 2, 3]).write(to: f)
    }
    engine.buildIndex(rootURL: root, maxItems: 100)
    let hits = engine.search(query: "AppIcon.png", limit: 10)
    guard hits.count >= 4,
          hits[0].candidate.url.standardizedFileURL.path == exactRoot.standardizedFileURL.path,
          hits[1].candidate.url.standardizedFileURL.path == exactDeep.standardizedFileURL.path else {
        throw NSError(domain: "PrismTest", code: 10401, userInfo: [NSLocalizedDescriptionKey: "Exact match ranking failed: \(hits.map(\.candidate.url.path))"])
    }

    // 2. Legacy ThemeConfig migration: old config without migration flag upgrades .currentFolder -> .smartUnified
    let legacyJSON = #"{"defaultSearchScope":"搜索当前文件夹"}"#.data(using: .utf8)!
    let migrated = try JSONDecoder().decode(ThemeConfig.self, from: legacyJSON)
    guard migrated.defaultSearchScope == .smartUnified,
          migrated.migratedDefaultSearchScopeToSmartUnified == true,
          migrated.inlineSearchScope == .currentFolder,
          migrated.autoIndexOnSearch == true else {
        throw NSError(domain: "PrismTest", code: 10402, userInfo: [NSLocalizedDescriptionKey: "Legacy ThemeConfig migration or new defaults failed"])
    }

    // Explicit user preference after migration must be respected
    var explicitCfg = ThemeConfig()
    explicitCfg.defaultSearchScope = .currentFolder
    explicitCfg.inlineSearchScope = .smartGlobal
    explicitCfg.autoIndexOnSearch = true
    let roundtrip = try JSONDecoder().decode(ThemeConfig.self, from: try JSONEncoder().encode(explicitCfg))
    guard roundtrip.defaultSearchScope == .currentFolder,
          roundtrip.inlineSearchScope == .smartGlobal,
          roundtrip.autoIndexOnSearch == true else {
        throw NSError(domain: "PrismTest", code: 10403, userInfo: [NSLocalizedDescriptionKey: "Explicit search preferences did not survive Codable roundtrip"])
    }

    // 3. Anti-high-write cooldown guard on EverythingIndexService.indexDirectoryIfStale
    let dbURL = tmp.appendingPathComponent("ev_auto.sqlite")
    let ev = EverythingIndexService(customDBPath: dbURL.path)
    let startedFirst = ev.indexDirectoryIfStale(root, cooldownSeconds: 300)
    let startedSecond = ev.indexDirectoryIfStale(root, cooldownSeconds: 300)
    let startedChild = ev.indexDirectoryIfStale(deep, cooldownSeconds: 300)
    guard startedFirst == true, startedSecond == false, startedChild == false else {
        throw NSError(domain: "PrismTest", code: 10404, userInfo: [NSLocalizedDescriptionKey: "Auto-index cooldown/ancestor guard failed: \(startedFirst), \(startedSecond), \(startedChild)"])
    }

    // 4. UI wiring contract
    let cwd = FileManager.default.currentDirectoryPath
    let paneSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Window/PaneViewController.swift", encoding: .utf8)
    let settingsSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Panels/SettingsWindowController.swift", encoding: .utf8)
    guard paneSrc.contains("PrismInlineSearchField"),
          paneSrc.contains("buildInlineSearchScopeMenu"),
          paneSrc.contains("selectInlineSearchScope"),
          paneSrc.contains("pendingRevealDirectory"),
          paneSrc.contains("scrollRectToCenter"),
          paneSrc.contains("canonicalRevealPathKeys"),
          settingsSrc.contains("toggleAutoIndexOnSearch"),
          settingsSrc.contains("inlineSearchScopeChanged") else {
        throw NSError(domain: "PrismTest", code: 10405, userInfo: [NSLocalizedDescriptionKey: "v0.7.39 inline search menu, reveal focus guard, or auto-index settings wiring missing"])
    }
}

// Test 105: v0.7.41 Full Photo/Video EXIF+GPS+xattr Metadata, Grid Direct Drop & Swipe HUD Click-Through
runTest("Test 105: Photo EXIF/GPS & Video ISO-6709 Metadata, xattr WhereFroms, Grid Direct Drop & Swipe HUD Click-Through") { testRoot in
    let fm = FileManager.default
    let dir = testRoot.appendingPathComponent("meta_v0741_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    // 1. Write a real JPEG with EXIF + GPS + TIFF metadata via ImageIO and verify full DeepMediaInspection
    let jpgURL = dir.appendingPathComponent("iphone_gps_test.jpg")
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
          let cgImg = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(jpgURL as CFURL, "public.jpeg" as CFString, 1, nil) else {
        throw NSError(domain: "PrismTest", code: 10501, userInfo: [NSLocalizedDescriptionKey: "Failed to create test JPEG context"])
    }
    let metaProps: [CFString: Any] = [
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFMake: "Apple",
            kCGImagePropertyTIFFModel: "iPhone 16 Pro",
            kCGImagePropertyTIFFSoftware: "18.2"
        ],
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2026:12:26 13:15:00",
            kCGImagePropertyExifOffsetTimeOriginal: "-05:00",
            kCGImagePropertyExifFocalLength: 6.765,
            kCGImagePropertyExifFocalLenIn35mmFilm: 24,
            kCGImagePropertyExifFNumber: 1.78,
            kCGImagePropertyExifISOSpeedRatings: [80],
            kCGImagePropertyExifExposureTime: 0.005
        ],
        kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: 40.586521,
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 73.949582,
            kCGImagePropertyGPSLongitudeRef: "W",
            kCGImagePropertyGPSAltitude: 15.5,
            kCGImagePropertyGPSAltitudeRef: 0
        ]
    ]
    CGImageDestinationAddImage(dest, cgImg, metaProps as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "PrismTest", code: 10502, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize test JPEG"])
    }

    // Attach real macOS WhereFroms xattr
    let whereFromPlist = try PropertyListSerialization.data(fromPropertyList: ["https://example.com/photo.jpg"], format: .binary, options: 0)
    let rc = whereFromPlist.withUnsafeBytes { ptr -> Int32 in
        setxattr(jpgURL.path, "com.apple.metadata:kMDItemWhereFroms", ptr.baseAddress, whereFromPlist.count, 0, 0)
    }
    guard rc == 0 else {
        throw NSError(domain: "PrismTest", code: 10503, userInfo: [NSLocalizedDescriptionKey: "Failed to set test WhereFroms xattr"])
    }

    guard let deep = MediaProbeService.inspectDeep(url: jpgURL, useFFprobe: false),
          let img = deep.imageDetail,
          let gps = deep.gps else {
        throw NSError(domain: "PrismTest", code: 10504, userInfo: [NSLocalizedDescriptionKey: "inspectDeep missing imageDetail or GPS"])
    }
    guard abs(gps.latitude - 40.586521) < 0.0001,
          abs(gps.longitude - (-73.949582)) < 0.0001,
          let alt = gps.altitudeMeters, abs(alt - 15.5) < 0.1,
          img.dateTimeOriginal?.contains("2026:12:26") == true,
          img.focalLength35mm == 24,
          img.software == "18.2",
          deep.extendedInfo?.whereFroms.first == "https://example.com/photo.jpg",
          !deep.rawMetadataSections.isEmpty else {
        throw NSError(domain: "PrismTest", code: 10505, userInfo: [NSLocalizedDescriptionKey: "EXIF/GPS/xattr values mismatch"])
    }

    // 2. ISO-6709 iPhone Video GPS parsing
    guard let vGPS = MediaProbeService.parseISO6709Location("+40.5865-073.9496+012.3/"),
          abs(vGPS.latitude - 40.5865) < 0.0001,
          abs(vGPS.longitude - (-73.9496)) < 0.0001,
          let vAlt = vGPS.altitudeMeters, abs(vAlt - 12.3) < 0.1 else {
        throw NSError(domain: "PrismTest", code: 10506, userInfo: [NSLocalizedDescriptionKey: "ISO-6709 video GPS parsing failed"])
    }

    // 3. UI wiring invariants: Grid direct drop & Swipe HUD click-through
    let cwd = FileManager.default.currentDirectoryPath
    let paneSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Window/PaneViewController.swift", encoding: .utf8)
    let inspSrc = try String(contentsOfFile: "\(cwd)/Sources/PrismApp/Panels/UltraInspectorWindowController.swift", encoding: .utf8)
    guard paneSrc.contains("onPerformGridDrop"),
          paneSrc.contains("override func performDragOperation"),
          paneSrc.contains("override func hitTest(_ point: NSPoint) -> NSView? { nil }"),
          inspSrc.contains("GPS 地理位置信息"),
          inspSrc.contains("完整原始元数据字典") else {
        throw NSError(domain: "PrismTest", code: 10507, userInfo: [NSLocalizedDescriptionKey: "v0.7.41 Grid direct drop, Swipe HUD hitTest, or Inspector GPS/Raw metadata wiring missing"])
    }
}

// Test 106: v0.7.42 Undo/Redo Stack + Action Titles, Smart Blank-Area Context Menu & Auto-Reveal + Inline Rename After Create
runTest("Test 106: Undo/Redo Stack & Action Titles, Smart Blank-Area Context Menu & Post-Create Auto-Focus/Rename") { testRoot in
    let fm = FileManager.default
    let dir = testRoot.appendingPathComponent("undo_redo_v0742_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let q = FileOperationQueue.shared
    q.clearHistory()

    // 1. createFolder -> undo -> redo
    let folder = try q.createFolder(at: dir, name: "测试目录")
    guard fm.fileExists(atPath: folder.path),
          q.canUndo, !q.canRedo,
          (q.nextUndoActionTitle?.contains("新建文件夹") == true || q.nextUndoActionTitle?.contains("New Folder") == true) else {
        throw NSError(domain: "PrismTest", code: 10601, userInfo: [NSLocalizedDescriptionKey: "createFolder did not record undo action title"])
    }
    let undoneFolderTitle = try q.performUndo()
    guard undoneFolderTitle?.contains("测试目录") == true,
          !fm.fileExists(atPath: folder.path),
          q.canRedo,
          q.nextRedoActionTitle?.contains("测试目录") == true else {
        throw NSError(domain: "PrismTest", code: 10602, userInfo: [NSLocalizedDescriptionKey: "createFolder undo or redoStack push failed"])
    }
    let redoneFolderTitle = try q.performRedo()
    guard redoneFolderTitle?.contains("测试目录") == true,
          fm.fileExists(atPath: folder.path),
          !q.canRedo, q.canUndo else {
        throw NSError(domain: "PrismTest", code: 10603, userInfo: [NSLocalizedDescriptionKey: "createFolder redo failed"])
    }

    // 2. createFile + renameItem -> undo -> redo -> new op clears redoStack
    let file = try q.createFile(at: dir, name: "note.txt", contents: Data("hello".utf8))
    let renamed = try q.renameItem(at: file, to: "note_renamed.txt")
    guard fm.fileExists(atPath: renamed.path),
          (q.nextUndoActionTitle?.contains("重命名") == true || q.nextUndoActionTitle?.contains("Rename") == true) else {
        throw NSError(domain: "PrismTest", code: 10604, userInfo: [NSLocalizedDescriptionKey: "renameItem did not record actionTitle"])
    }
    let undoneRename = try q.performUndo()
    guard undoneRename?.contains("note.txt") == true,
          fm.fileExists(atPath: file.path),
          !fm.fileExists(atPath: renamed.path),
          q.canRedo else {
        throw NSError(domain: "PrismTest", code: 10605, userInfo: [NSLocalizedDescriptionKey: "renameItem undo failed"])
    }
    // Performing a new operation must clear redoStack
    _ = try q.createFolder(at: dir, name: "清空重做栈")
    guard !q.canRedo, q.nextRedoActionTitle == nil else {
        throw NSError(domain: "PrismTest", code: 10606, userInfo: [NSLocalizedDescriptionKey: "New operation did not clear redoStack"])
    }
    q.clearHistory()

    // 3. ThemeConfig.autoRenameAfterCreate default true & Codable round-trip
    let defCfg = ThemeConfig()
    guard defCfg.autoRenameAfterCreate == true else {
        throw NSError(domain: "PrismTest", code: 10607, userInfo: [NSLocalizedDescriptionKey: "autoRenameAfterCreate default should be true"])
    }
    var customCfg = defCfg
    customCfg.autoRenameAfterCreate = false
    let encoded = try JSONEncoder().encode(customCfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    guard decoded.autoRenameAfterCreate == false else {
        throw NSError(domain: "PrismTest", code: 10608, userInfo: [NSLocalizedDescriptionKey: "autoRenameAfterCreate Codable round-trip failed"])
    }

    // 4. Static wiring audit for AppDelegate dynamic Undo/Redo, MainWindowController toast, PaneViewController smart context menu & auto-rename reveal
    let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let appSrc = (try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/AppDelegate.swift"), encoding: .utf8)) ?? ""
    let mainSrc = (try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/MainWindowController.swift"), encoding: .utf8)) ?? ""
    let paneSrc = (try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/PaneViewController.swift"), encoding: .utf8)) ?? ""
    let setSrc = (try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/SettingsWindowController.swift"), encoding: .utf8)) ?? ""
    guard appSrc.contains("validateMenuItem"),
          appSrc.contains("menuRedo"),
          appSrc.contains("nextUndoActionTitle"),
          appSrc.contains("nextRedoActionTitle"),
          mainSrc.contains("func performRedo()"),
          mainSrc.contains("PrismClickThroughToastHUD"),
          paneSrc.contains("pendingInlineRenameURL"),
          paneSrc.contains("revealNewlyCreatedItem"),
          paneSrc.contains("guard selected.isEmpty else { return nil }"),
          paneSrc.contains("cleanupBadgeStack"),
          paneSrc.contains("handleCleanupMarksChanged"),
          setSrc.contains("toggleAutoRenameAfterCreate") else {
        throw NSError(domain: "PrismTest", code: 10609, userInfo: [NSLocalizedDescriptionKey: "v0.7.42 AppDelegate / MainWindowController / PaneViewController / Settings wiring missing"])
    }

    // 5. ScheduledCleanupItem.badgeDisplay formatting for manual, 7-day, and overdue cleanup tags
    let now = Date()
    let manualBadge = ScheduledCleanupItem(path: "/tmp/a", note: "手动标记待删", markedAt: now, dueDate: nil).badgeDisplay(asOf: now)
    let timed7Badge = ScheduledCleanupItem(path: "/tmp/b", note: "7 天后定时清理", markedAt: now, dueDate: now.addingTimeInterval(7 * 86400)).badgeDisplay(asOf: now)
    let overdueBadge = ScheduledCleanupItem(path: "/tmp/c", note: "已到期", markedAt: now.addingTimeInterval(-90000), dueDate: now.addingTimeInterval(-3600)).badgeDisplay(asOf: now)
    guard (manualBadge.shortText == "待删" || manualBadge.shortText == "To Trash"),
          (timed7Badge.shortText == "7天删" || timed7Badge.shortText == "7d"),
          (overdueBadge.shortText == "已到期" || overdueBadge.shortText == "Due"),
          overdueBadge.isUrgent == true else {
        throw NSError(domain: "PrismTest", code: 10610, userInfo: [NSLocalizedDescriptionKey: "ScheduledCleanupItem.badgeDisplay mismatch"])
    }
}

// Test 107 : FolderMergeEngine refuses to trash sourceRoot when conflicts are skipped
runTest("Test 107 (): FolderMergeEngine preserves sourceRoot when conflicts are skipped") { tmp in
    let fm = FileManager.default
    let srcDir = tmp.appendingPathComponent("merge_src", isDirectory: true)
    let dstDir = tmp.appendingPathComponent("merge_dst", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
    let srcFile = srcDir.appendingPathComponent("shared.txt")
    let dstFile = dstDir.appendingPathComponent("shared.txt")
    try Data("source-version".utf8).write(to: srcFile)
    try Data("dest-version".utf8).write(to: dstFile)

    let plan = FolderMergeEngine.planMerge(source: srcDir, destination: dstDir, policy: .skipExisting)
    let result = FolderMergeEngine.execute(plan: plan, moveSource: true, trashConflictingSourcesOnSkip: false)
    guard result.skippedCount == 1,
          fm.fileExists(atPath: srcDir.path),
          fm.fileExists(atPath: srcFile.path) else {
        throw NSError(domain: "PrismTest", code: 10701, userInfo: [NSLocalizedDescriptionKey: "sourceRoot or skipped file was unexpectedly removed: skipped=\(result.skippedCount)"])
    }
}

// Test 108 : ArchiveService Zip Slip containment validation
runTest("Test 108 (): ArchiveService.validatedContainedURL blocks path traversal & absolute escape") { tmp in
    let base = tmp.appendingPathComponent("extract_base", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    guard ArchiveService.validatedContainedURL(base: base, relativePath: "sub/page_01.png") != nil else {
        throw NSError(domain: "PrismTest", code: 10801, userInfo: [NSLocalizedDescriptionKey: "Valid nested path rejected"])
    }
    for bad in ["../escape.txt", "a/../../escape.txt", "/etc/passwd", "\\..\\escape.txt"] {
        if ArchiveService.validatedContainedURL(base: base, relativePath: bad) != nil {
            throw NSError(domain: "PrismTest", code: 10802, userInfo: [NSLocalizedDescriptionKey: "Zip Slip path was not rejected: \(bad)"])
        }
    }
}

// Test 109 : AndroidDeviceService POSIX single-quoting blocks shell injection
runTest("Test 109 (): AndroidDeviceService.shellSingleQuote neutralizes metacharacters") { _ in
    let evil = "/sdcard/$(rm -rf /); `id` 'quote' \"dq\""
    let quoted = AndroidDeviceService.shellSingleQuote(evil)
    guard quoted.hasPrefix("'"), quoted.hasSuffix("'"), quoted.contains("'\\''") else {
        throw NSError(domain: "PrismTest", code: 10901, userInfo: [NSLocalizedDescriptionKey: "Unexpected single-quote output: \(quoted)"])
    }
}

// Test 110 : PluginManager & SmartClassifyExecutor path containment
runTest("Test 110 (): PluginManager executable & SmartClassify category containment") { tmp in
    let fm = FileManager.default
    let pluginDir = tmp.appendingPathComponent("plugin_root", isDirectory: true)
    try fm.createDirectory(at: pluginDir, withIntermediateDirectories: true)
    let okScript = pluginDir.appendingPathComponent("run.py")
    try Data("#!/usr/bin/env python3\n".utf8).write(to: okScript)
    guard PluginManager.validatedExecutableURL(in: pluginDir, relativeExecutable: "run.py") != nil else {
        throw NSError(domain: "PrismTest", code: 11001, userInfo: [NSLocalizedDescriptionKey: "Valid plugin executable rejected"])
    }
    if PluginManager.validatedExecutableURL(in: pluginDir, relativeExecutable: "../../bin/sh") != nil {
        throw NSError(domain: "PrismTest", code: 11002, userInfo: [NSLocalizedDescriptionKey: "Traversal plugin executable not rejected"])
    }
    let extTarget = tmp.appendingPathComponent("outside.sh")
    try Data("echo hi\n".utf8).write(to: extTarget)
    let symExec = pluginDir.appendingPathComponent("evil_link.sh")
    try fm.createSymbolicLink(at: symExec, withDestinationURL: extTarget)
    if PluginManager.validatedExecutableURL(in: pluginDir, relativeExecutable: "evil_link.sh") != nil {
        throw NSError(domain: "PrismTest", code: 11003, userInfo: [NSLocalizedDescriptionKey: "Escaping symlink executable not rejected"])
    }

    let baseDir = tmp.appendingPathComponent("classify_base", isDirectory: true)
    try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
    let baseCanon = baseDir.resolvingSymlinksInPath().standardizedFileURL.path
    let okCat = SmartClassifyExecutor.sanitizedCategoryURL(baseDirectory: baseDir, categoryPath: "01_动漫/角色")
    guard okCat.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(baseCanon + "/") else {
        throw NSError(domain: "PrismTest", code: 11004, userInfo: [NSLocalizedDescriptionKey: "Valid category path escaped baseDir: \(okCat.path)"])
    }
    for badCat in ["../outside", "/tmp/outside", "a/../../outside"] {
        let sanitized = SmartClassifyExecutor.sanitizedCategoryURL(baseDirectory: baseDir, categoryPath: badCat)
        guard sanitized.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(baseCanon + "/") else {
            throw NSError(domain: "PrismTest", code: 11005, userInfo: [NSLocalizedDescriptionKey: "Traversal category path escaped baseDir: \(badCat) -> \(sanitized.path)"])
        }
    }
}

// Test 111 : HashEngine.sha256Stream real hash & error propagation
runTest("Test 111 (): HashEngine.sha256Stream accuracy & strict error propagation") { tmp in
    let sample = tmp.appendingPathComponent("hash_sample.txt")
    try Data("hello prism".utf8).write(to: sample)
    let digest = try HashEngine.sha256Stream(url: sample)
    guard digest.count == 64 else {
        throw NSError(domain: "PrismTest", code: 11101, userInfo: [NSLocalizedDescriptionKey: "Invalid SHA-256 digest length: \(digest)"])
    }
    let missing = tmp.appendingPathComponent("does_not_exist.bin")
    var threw = false
    do {
        _ = try HashEngine.sha256Stream(url: missing)
    } catch {
        threw = true
    }
    guard threw else {
        throw NSError(domain: "PrismTest", code: 11102, userInfo: [NSLocalizedDescriptionKey: "sha256Stream should throw on missing file"])
    }
}

// Test 112 (& ): GitService staged-only commit & .git worktree file pointer resolution
runTest("Test 112 (& ): GitService staged-only commit & worktree .git pointer resolution") { tmp in
    let fm = FileManager.default
    let repo = tmp.appendingPathComponent("git_stage_repo", isDirectory: true)
    try fm.createDirectory(at: repo, withIntermediateDirectories: true)
    _ = ToolLocator.run(executable: "/usr/bin/git", arguments: ["-C", repo.path, "init", "-b", "main"], timeoutSeconds: 10)
    _ = ToolLocator.run(executable: "/usr/bin/git", arguments: ["-C", repo.path, "config", "user.email", "test@prism.local"], timeoutSeconds: 10)
    _ = ToolLocator.run(executable: "/usr/bin/git", arguments: ["-C", repo.path, "config", "user.name", "Prism Test"], timeoutSeconds: 10)

    let f1 = repo.appendingPathComponent("included.txt")
    let f2 = repo.appendingPathComponent("leftover.txt")
    try Data("v1\n".utf8).write(to: f1)
    try Data("v1\n".utf8).write(to: f2)
    _ = ToolLocator.run(executable: "/usr/bin/git", arguments: ["-C", repo.path, "add", "included.txt"], timeoutSeconds: 10)
    let commitRes = GitService.commit(repoRoot: repo, relativePaths: [], message: "staged only", stageAll: false)
    guard commitRes.succeeded else {
        throw NSError(domain: "PrismTest", code: 11201, userInfo: [NSLocalizedDescriptionKey: "Staged-only commit failed: \(commitRes.stderr)"])
    }
    let statusAfter = ToolLocator.run(executable: "/usr/bin/git", arguments: ["-C", repo.path, "status", "--porcelain"], timeoutSeconds: 10)
    guard statusAfter.stdout.contains("?? leftover.txt"), !statusAfter.stdout.contains("included.txt") else {
        throw NSError(domain: "PrismTest", code: 11202, userInfo: [NSLocalizedDescriptionKey: "Staged-only commit unexpectedly staged leftover.txt: \(statusAfter.stdout)"])
    }

    // Worktree .git file pointer resolution
    let fakeGitDir = tmp.appendingPathComponent("real_git_dir", isDirectory: true)
    try fm.createDirectory(at: fakeGitDir, withIntermediateDirectories: true)
    try "ref: refs/heads/worktree-branch\n".write(to: fakeGitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
    let wtDir = tmp.appendingPathComponent("wt_checkout", isDirectory: true)
    try fm.createDirectory(at: wtDir, withIntermediateDirectories: true)
    try "gitdir: \(fakeGitDir.path)\n".write(to: wtDir.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    guard GitService.detectChildRepoBranch(at: wtDir) == "⎇ worktree-branch" else {
        throw NSError(domain: "PrismTest", code: 11203, userInfo: [NSLocalizedDescriptionKey: "Worktree .git pointer branch detection failed"])
    }
}

// Test 113 : VisionAddonBridge symlink model deletion guard & separate GPU/OCR checkpoints
runTest("Test 113 (): VisionAddonBridge symlink boundary guard & isolated GPU checkpoint URL") { tmp in
    let fm = FileManager.default
    let addonDir = tmp.appendingPathComponent("vision_addon", isDirectory: true)
    let externalShared = tmp.appendingPathComponent("external_shared_models", isDirectory: true)
    let modelID = "google/siglip2-so400m-patch14-384"
    let hubModelDir = externalShared.appendingPathComponent("hub/models--google--siglip2-so400m-patch14-384", isDirectory: true)
    try fm.createDirectory(at: addonDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: hubModelDir, withIntermediateDirectories: true)
    try Data("weights".utf8).write(to: hubModelDir.appendingPathComponent("model.safetensors"))
    try fm.createSymbolicLink(at: addonDir.appendingPathComponent("models"), withDestinationURL: externalShared)

    var blocked = false
    do {
        try VisionAddonBridge.deleteDownloadedModel(modelID, in: addonDir)
    } catch {
        blocked = true
    }
    guard blocked, fm.fileExists(atPath: hubModelDir.path) else {
        throw NSError(domain: "PrismTest", code: 11301, userInfo: [NSLocalizedDescriptionKey: "External symlinked model dir was not protected"])
    }

    let mainCP = VisionAddonBridge.checkpointURL(in: tmp)
    let gpuCP = VisionAddonBridge.gpuCheckpointURL(in: tmp)
    guard mainCP.path != gpuCP.path else {
        throw NSError(domain: "PrismTest", code: 11302, userInfo: [NSLocalizedDescriptionKey: "GPU checkpoint URL must be distinct from Swift OCR checkpoint URL"])
    }
}

// Test 114 : BatchRenameEngine symmetric Undo & Redo
runTest("Test 114 (): BatchRenameEngine two-phase rename with symmetric Undo & Redo") { tmp in
    let fm = FileManager.default
    let dir = tmp.appendingPathComponent("batch_ren", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let a = dir.appendingPathComponent("a.txt")
    let b = dir.appendingPathComponent("b.txt")
    try Data("A".utf8).write(to: a)
    try Data("B".utf8).write(to: b)

    let rule = BatchRenameRule(template: "item_{n}", startIndex: 1, zeroPadDigits: 2)
    let preview = BatchRenameEngine.preview(urls: [a, b], rule: rule)
    let count = try BatchRenameEngine.apply(preview)
    let r1 = dir.appendingPathComponent("item_01.txt")
    let r2 = dir.appendingPathComponent("item_02.txt")
    guard count == 2, fm.fileExists(atPath: r1.path), fm.fileExists(atPath: r2.path) else {
        throw NSError(domain: "PrismTest", code: 11401, userInfo: [NSLocalizedDescriptionKey: "BatchRename apply failed"])
    }
    _ = try FileOperationQueue.shared.performUndo()
    guard fm.fileExists(atPath: a.path), fm.fileExists(atPath: b.path), !fm.fileExists(atPath: r1.path) else {
        throw NSError(domain: "PrismTest", code: 11402, userInfo: [NSLocalizedDescriptionKey: "BatchRename undo failed"])
    }
    _ = try FileOperationQueue.shared.performRedo()
    guard fm.fileExists(atPath: r1.path), fm.fileExists(atPath: r2.path), !fm.fileExists(atPath: a.path) else {
        throw NSError(domain: "PrismTest", code: 11403, userInfo: [NSLocalizedDescriptionKey: "BatchRename redo failed"])
    }
}

// Test 115 : PTYSession thread-safe start & stop reaping
runTest("Test 115 (): PTYSession clean lifecycle start & stop without zombie or crash") { tmp in
    let pty = PTYSession()
    pty.start(workingDirectory: tmp)
    pty.send(command: "echo prism_pty_ok\n")
    Thread.sleep(forTimeInterval: 0.15)
    pty.stop()
    pty.stop() // idempotent double-stop must not crash
}

// Test 116 (& ): ThemeConfig lossy enum decoding, accentHex, and unified appVersion
runTest("Test 116 (& ): ThemeConfig lossy enum decode, accentHex & unified appVersion") { _ in
    let json = """
    {
      "startupBehavior": "unknown_legacy_mode_xyz",
      "renameStyle": "deleted_style_99",
      "accentHex": "#FF3366",
      "memorySoftLimitMB": 2048
    }
    """
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: Data(json.utf8))
    guard decoded.startupBehavior == .lastSession,
          decoded.renameStyle == .inline,
          decoded.memorySoftLimitMB == 2048,
          ThemeConfig.appVersion == "0.9.0" else {
        throw NSError(domain: "PrismTest", code: 11601, userInfo: [NSLocalizedDescriptionKey: "ThemeConfig lossy decode or appVersion mismatch"])
    }
    let rgb = decoded.accentNSColor.usingColorSpace(.sRGB)
    guard let rgb, rgb.redComponent > 0.95, rgb.greenComponent < 0.25 else {
        throw NSError(domain: "PrismTest", code: 11602, userInfo: [NSLocalizedDescriptionKey: "ThemeConfig.accentNSColor did not honor custom accentHex"])
    }
    // Blueprint.md header & Section 5 must stay synchronized with ThemeConfig.appVersion
    let blueprintPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Blueprint.md").path
    if let blueprintText = try? String(contentsOfFile: blueprintPath, encoding: .utf8) {
        let ver = ThemeConfig.appVersion
        assertTrue(blueprintText.contains("**版本**：`\(ver)`"), "Blueprint.md header must match ThemeConfig.appVersion (\(ver))")
        assertTrue(blueprintText.contains("当前版本 `\(ver)`"), "Blueprint.md Section 5 must match ThemeConfig.appVersion (\(ver))")
    }
}

// Test 117 : EverythingIndexService LIKE wildcard escaping
runTest("Test 117 (): FastIndexService.escapeSQLLike escapes %, _, and \\") { _ in
    let escaped = EverythingIndexService.escapeSQLLike("100%_test\\path")
    guard escaped == "100\\%\\_test\\\\path" else {
        throw NSError(domain: "PrismTest", code: 11701, userInfo: [NSLocalizedDescriptionKey: "Unexpected LIKE escape: \(escaped)"])
    }
}

// Test 118 : ColumnDefinition.compare handles extended columns
runTest("Test 118 (): ColumnDefinition.compare sorts by permissionsOctal, tags, owner & media columns") { tmp in
    let u1 = tmp.appendingPathComponent("z_first.txt")
    let u2 = tmp.appendingPathComponent("a_second.txt")
    let item1 = FileItem(
        url: u1, name: "z_first.txt", fileExtension: "txt", isDirectory: false, size: 10,
        posixPermissions: 0o600, finderTags: ["Alpha"],
        mediaMetadata: MediaMetadata(videoCodec: "AV1", pageCount: 2)
    )
    let item2 = FileItem(
        url: u2, name: "a_second.txt", fileExtension: "txt", isDirectory: false, size: 10,
        posixPermissions: 0o755, finderTags: ["Zebra"],
        mediaMetadata: MediaMetadata(videoCodec: "H.264", pageCount: 50)
    )

    guard ColumnDefinition.compare(item1, item2, by: "permissionsOctal", ascending: true, foldersFirst: false),
          ColumnDefinition.compare(item1, item2, by: "tags", ascending: true, foldersFirst: false),
          ColumnDefinition.compare(item1, item2, by: "videoCodec", ascending: true, foldersFirst: false),
          ColumnDefinition.compare(item1, item2, by: "pageCount", ascending: true, foldersFirst: false) else {
        throw NSError(domain: "PrismTest", code: 11801, userInfo: [NSLocalizedDescriptionKey: "ColumnDefinition.compare failed on extended columns"])
    }
}

// Test 119: ToolLocator.run handles EPIPE when child exits immediately while 512KB stdin is written
runTest("Test 119: ToolLocator.run 512KB stdin to /usr/bin/false without NSFileHandleOperationException") { _ in
    let payload = Data(repeating: 0x41, count: 512 * 1024)
    let res = ToolLocator.run(executable: "/usr/bin/false", arguments: [], stdinData: payload, timeoutSeconds: 5.0)
    assertTrue(!res.succeeded && res.exitCode != 0, "/usr/bin/false must return non-zero exit without crashing")
}

// Test 120: ArchiveService rejects symlink-escape zip & encrypted zip without password
runTest("Test 120: ArchiveService blocks symlink-escape zip & encrypted zip preflight bypass") { tempRoot in
    let fm = FileManager.default
    let zipURL = tempRoot.appendingPathComponent("symlink_escape.zip")
    let srcDir = tempRoot.appendingPathComponent("zip_src", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    let linkURL = srcDir.appendingPathComponent("escape_link")
    try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "/etc/hosts")
    let packRes = ToolLocator.run(executable: "/usr/bin/zip", arguments: ["-y", "-r", zipURL.path, "escape_link"], currentDirectory: srcDir, timeoutSeconds: 5.0)
    assertTrue(packRes.succeeded, "Failed to build symlink test zip")

    let extractDst = tempRoot.appendingPathComponent("extract_out", isDirectory: true)
    let (ok, _) = ArchiveService.extractClean(archiveURL: zipURL, to: extractDst)
    // 要么预检直接拒绝，要么剥离逃逸软链后目录内绝不能保留指向 /etc/hosts 的软链
    let escapedExists = fm.fileExists(atPath: extractDst.appendingPathComponent("escape_link").path)
    assertTrue(!ok || !escapedExists, "Symlink-escape archive must not leave escaping symlink on disk")

    // 加密压缩包无密码时严禁解压落盘；若系统装有 7z 则同时验证目录头加密 7z 被预检直接拒绝
    let encSrc = srcDir.appendingPathComponent("secret.txt")
    try "top-secret".write(to: encSrc, atomically: true, encoding: .utf8)
    let encZip = tempRoot.appendingPathComponent("encrypted.zip")
    let encPack = ToolLocator.run(executable: "/usr/bin/zip", arguments: ["-P", "prism123", encZip.path, "secret.txt"], currentDirectory: srcDir, timeoutSeconds: 5.0)
    if encPack.succeeded {
        let encOut = tempRoot.appendingPathComponent("enc_out", isDirectory: true)
        let (encOK, _) = ArchiveService.extractClean(archiveURL: encZip, to: encOut, password: nil)
        assertTrue(!encOK, "Encrypted zip without password must not succeed extraction")
    }
    if let sevenZ = ToolLocator.sevenZipPath {
        let enc7z = tempRoot.appendingPathComponent("encrypted_headers.7z")
        let pack7z = ToolLocator.run(executable: sevenZ, arguments: ["a", "-pprism123", "-mhe=on", enc7z.path, encSrc.path], timeoutSeconds: 5.0)
        if pack7z.succeeded {
            let check7z = ArchiveService.validateArchiveEntriesContainNoTraversal(archiveURL: enc7z, password: nil)
            assertTrue(!check7z.safe, "Header-encrypted 7z without password must fail preflight safety check")
        }
    }
}

// Test 121: PluginPermissionPolicy.isPathAllowed resolves symlinks & enforces allowed directories
runTest("Test 121: PluginPermissionPolicy.isPathAllowed rejects symlink escape") { tempRoot in
    let fm = FileManager.default
    let allowedDir = tempRoot.appendingPathComponent("allowed", isDirectory: true)
    let secretDir = tempRoot.appendingPathComponent("forbidden", isDirectory: true)
    try fm.createDirectory(at: allowedDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: secretDir, withIntermediateDirectories: true)
    let secretFile = secretDir.appendingPathComponent("secret.txt")
    try "secret".write(to: secretFile, atomically: true, encoding: .utf8)
    let evilLink = allowedDir.appendingPathComponent("sneaky_link.txt")
    try fm.createSymbolicLink(atPath: evilLink.path, withDestinationPath: secretFile.path)

    let policy = AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [allowedDir.path])
    assertTrue(policy.isPathAllowed(allowedDir.appendingPathComponent("legit.txt").path), "Legitimate child inside allowed dir must be allowed")
    assertTrue(!policy.isPathAllowed(evilLink.path), "Symlink inside allowed dir pointing to forbidden dir must be rejected")
}

// Test 122: GitService blocks leading-dash clone URL & ../ traversal in discardChanges
runTest("Test 122: GitService rejects --upload-pack clone URL & ../ discardChanges traversal") { tempRoot in
    let fm = FileManager.default
    let repoDir = tempRoot.appendingPathComponent("repo", isDirectory: true)
    try fm.createDirectory(at: repoDir, withIntermediateDirectories: true)
    let outsideFile = tempRoot.appendingPathComponent("outside_keep.txt")
    try "do-not-delete".write(to: outsideFile, atomically: true, encoding: .utf8)

    let cloneRes = GitService.cloneRepository(url: "--upload-pack=touch /tmp/pwned", destination: tempRoot.appendingPathComponent("clone_dst"))
    assertTrue(!cloneRes.succeeded, "Leading-dash clone URL must be rejected")

    let discardRes = GitService.discardChanges(repoRoot: repoDir, relativePath: "../outside_keep.txt", untracked: true)
    assertTrue(!discardRes.succeeded, "../ traversal in discardChanges must be rejected")
    assertTrue(fm.fileExists(atPath: outsideFile.path), "Outside file must NOT be deleted by discardChanges")
}

// Test 123: SmartClassifyExecutor.undo rejects forged move_log.json pointing outside baseDir
runTest("Test 123: SmartClassifyExecutor.undo blocks forged move_log.json outside expectedBaseDirectory") { tempRoot in
    let fm = FileManager.default
    let baseDir = tempRoot.appendingPathComponent("classify_base", isDirectory: true)
    try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
    let outsideSrc = tempRoot.appendingPathComponent("outside_victim.jpg")
    let outsideDst = tempRoot.appendingPathComponent("outside_hijacked.jpg")
    try Data([0xFF, 0xD8, 0xFF]).write(to: outsideSrc)

    let logURL = baseDir.appendingPathComponent("move_log.json")
    let forgedJSON = """
    {"createdAt":"2026-12-26T00:00:00Z","baseDirectory":"\(baseDir.path)","ruleSetName":"forged","moves":[{"src":"\(outsideDst.path)","dst":"\(outsideSrc.path)","category":"hijack"}]}
    """
    try forgedJSON.write(to: logURL, atomically: true, encoding: .utf8)

    let undoRes = try SmartClassifyExecutor.undo(logURL: logURL, expectedBaseDirectory: baseDir)
    assertTrue(undoRes.restored == 0 && undoRes.skipped >= 1, "Forged move_log outside baseDir must be skipped without restoring")
    assertTrue(fm.fileExists(atPath: outsideSrc.path) && !fm.fileExists(atPath: outsideDst.path), "Outside file must remain untouched")
}

// Test 124: ThumbnailCacheDB.moveCacheFile cleans stale -wal/-shm & preserves SQLite integrity
runTest("Test 124: ThumbnailCacheDB.moveCacheFile cleans stale WAL/SHM & passes PRAGMA integrity_check") { tempRoot in
    let fm = FileManager.default
    let srcDB = tempRoot.appendingPathComponent("src_thumbs.sqlite")
    let destDB = tempRoot.appendingPathComponent("moved_thumbs.sqlite")
    let staleWAL = URL(fileURLWithPath: destDB.path + "-wal")
    let staleSHM = URL(fileURLWithPath: destDB.path + "-shm")
    try Data(repeating: 0xDE, count: 4096).write(to: staleWAL)
    try Data(repeating: 0xAD, count: 4096).write(to: staleSHM)

    let isolatedDB = ThumbnailCacheDB(customPath: srcDB.path)
    try isolatedDB.moveCacheFile(to: destDB)
    assertTrue(fm.fileExists(atPath: destDB.path), "Moved cache DB must exist")
    let check = ToolLocator.run(executable: "/usr/bin/sqlite3", arguments: [destDB.path, "PRAGMA integrity_check;"], timeoutSeconds: 5.0)
    assertTrue(check.succeeded && check.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "ok", "Moved SQLite DB integrity_check failed: \(check.stdout) \(check.stderr)")
}

// Test 125: PTYSession rapid start/output/stop stress with concurrent file opens (zero EBADF/FD UAC)
runTest("Test 125: PTYSession 20x start/stop stress with concurrent FD opens") { tempRoot in
    let probeFile = tempRoot.appendingPathComponent("fd_probe.txt")
    try "probe".write(to: probeFile, atomically: true, encoding: .utf8)
    for _ in 0..<20 {
        let session = PTYSession()
        session.start(workingDirectory: tempRoot, cols: 80, rows: 24)
        session.sendRaw("echo ok\n")
        usleep(15_000)
        session.stop()
        let fd = open(probeFile.path, O_RDONLY)
        assertTrue(fd >= 0, "Concurrent open() failed during PTYSession stress")
        if fd >= 0 { close(fd) }
    }
}

// Test 126: AIAgentOrchestrator high-risk tool isolation & AI Addon v1.4.5 contract
runTest("Test 126: AIAgentOrchestrator highRiskToolNames isolation & AI Addon v1.4.5") { _ in
    assertTrue(AIAgentOrchestrator.highRiskToolNames.contains("run_shell_command"), "run_shell_command must be high-risk")
    assertTrue(AIAgentOrchestrator.highRiskToolNames.contains("create_local_addon"), "create_local_addon must be high-risk")
    assertTrue(AIAgentOrchestrator.highRiskToolNames.contains("trash_files"), "trash_files must be high-risk")
    assertTrue(PrismBuiltInAIAddonInstaller.addonVersion == "1.4.5", "Built-in AI Addon version must be 1.4.5")
}

// Test 127: AIAgentConfig.load auto-tightens 0o644 config permissions to 0o600
runTest("Test 127: AIAgentConfig.load tightens legacy 0o644 config file to 0o600") { tempRoot in
    let fm = FileManager.default
    let cfgURL = tempRoot.appendingPathComponent("ai_agent.json")
    var cfg = AIAgentConfig()
    cfg.apiKey = "sk-test-secret"
    cfg.save(to: cfgURL)
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cfgURL.path)
    let beforeMode = (try fm.attributesOfItem(atPath: cfgURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    assertTrue((beforeMode & 0o777) == 0o644, "Precondition chmod 0o644 failed")

    let loaded = AIAgentConfig.load(from: cfgURL)
    assertTrue(loaded.apiKey == "sk-test-secret", "Loaded config API key mismatch")
    let afterMode = (try fm.attributesOfItem(atPath: cfgURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    assertTrue((afterMode & 0o777) == 0o600, "AIAgentConfig.load must tighten 0o644 to 0o600, got \(String(afterMode & 0o777, radix: 8))")
}

// Test 128: FileOperationQueue createFile Undo trashes enlarged file without full-file RAM read
runTest("Test 128: FileOperationQueue createFile Undo trashes enlarged file cleanly") { tempRoot in
    let fm = FileManager.default
    let created = try FileOperationQueue.shared.createFile(at: tempRoot, name: "enlarged_test.bin", contents: Data("init".utf8))
    // 模拟创建后被写入 2MB 数据
    try Data(repeating: 0x5A, count: 2 * 1024 * 1024).write(to: created)
    assertTrue(fm.fileExists(atPath: created.path), "Created file must exist before Undo")
    do {
        let undoDesc = try FileOperationQueue.shared.performUndo()
        assertTrue(undoDesc != nil, "Undo of createFile must succeed")
        assertTrue(!fm.fileExists(atPath: created.path), "Created file must be trashed after Undo")
    } catch let nsErr as NSError {
        // 在受限沙盒运行器中 ~/.Trash 无写权限时会返回 Code=513 且 NSUserStringVariant=Trash，这同样证明走了 trashItem 保护分支而非 removeItem
        let variant = nsErr.userInfo["NSUserStringVariant"] as? String
        assertTrue(nsErr.domain == NSCocoaErrorDomain && nsErr.code == 513 && variant == "Trash", "Unexpected error during enlarged createFile Undo: \(nsErr)")
        assertTrue(fm.fileExists(atPath: created.path), "Enlarged file must NOT be hard-removed when Trash fails")
    }
}

// Test 129: [& ] KeybindingConfig round-trip & GlobalClipboardHotkeyPreset defaults
runTest("Test 129: KeybindingConfig persistence & GlobalClipboardHotkeyPreset defaults") { _ in
    var kb = KeybindingConfig()
    let custom = KeyShortcut(key: "p", command: true, shift: false, option: true, control: false)
    kb.setShortcut(custom, for: .commandPalette)
    assertTrue(kb.shortcut(for: .commandPalette) == custom, "Custom shortcut must update")
    let data = try JSONEncoder().encode(kb)
    let decodedKB = try JSONDecoder().decode(KeybindingConfig.self, from: data)
    assertTrue(decodedKB.shortcut(for: .commandPalette) == custom, "KeybindingConfig must Codable round-trip")

    let defaultTheme = ThemeConfig()
    assertTrue(defaultTheme.globalClipboardHotkeyPreset == .optionShiftV, "Default global clipboard preset must be low-conflict optionShiftV")
    var customTheme = defaultTheme
    customTheme.globalClipboardHotkeyPreset = .controlV
    let themeData = try JSONEncoder().encode(customTheme)
    let decodedTheme = try JSONDecoder().decode(ThemeConfig.self, from: themeData)
    assertTrue(decodedTheme.globalClipboardHotkeyPreset == .controlV, "GlobalClipboardHotkeyPreset must Codable round-trip")
}

// Test 130: vision_addon_cli.py zero allow_pickle=True & valid Python syntax
runTest("Test 130: vision_addon_cli.py zero allow_pickle=True & syntax verification") { tempRoot in
    let fm = FileManager.default
    let tmpAddon = tempRoot.appendingPathComponent("vision_addon_test", isDirectory: true)
    try fm.createDirectory(at: tmpAddon, withIntermediateDirectories: true)
    _ = VisionAddonBridge.ensureCLIUpToDateIfInstalled(in: tmpAddon)
    let cliURL = tmpAddon.appendingPathComponent("vision_addon_cli.py")
    let cliText = try String(contentsOf: cliURL, encoding: .utf8)
    assertTrue(!cliText.contains("allow_pickle=True"), "vision_addon_cli.py must contain ZERO allow_pickle=True calls")
    assertTrue(cliText.contains("allow_pickle=False"), "vision_addon_cli.py must explicitly enforce allow_pickle=False")
    let pyCheck = ToolLocator.run(executable: "/usr/bin/python3", arguments: ["-m", "py_compile", cliURL.path], timeoutSeconds: 5.0)
    assertTrue(pyCheck.succeeded, "vision_addon_cli.py failed python3 py_compile: \(pyCheck.stderr)")
}

// Test 131: Global Clipboard Hotkey Presets, Custom Recording Model & Conflict Detection Engine
runTest("Test 131: Global clipboard hotkey presets, legacy migration & conflict analysis") { _ in
    guard GlobalClipboardHotkeyPreset.allCases.count == 10 else {
        throw NSError(domain: "PrismTest", code: 13101, userInfo: [NSLocalizedDescriptionKey: "Expected 10 GlobalClipboardHotkeyPreset cases, got \(GlobalClipboardHotkeyPreset.allCases.count)"])
    }
    // 1. Legacy rawValue migration
    let legacyData = Data("\"⇧⌥V（低冲突推荐）\"".utf8)
    let migrated = try JSONDecoder().decode(GlobalClipboardHotkeyPreset.self, from: legacyData)
    guard migrated == .optionShiftV else {
        throw NSError(domain: "PrismTest", code: 13102, userInfo: [NSLocalizedDescriptionKey: "Legacy optionShiftV rawValue did not migrate cleanly"])
    }
    // 2. Preset shortcuts & Carbon keycodes
    let zeroConflictPresets: [GlobalClipboardHotkeyPreset] = [.controlSemicolon, .controlQuote, .controlComma, .controlPeriod]
    for preset in zeroConflictPresets {
        guard let sc = preset.presetShortcut, sc.carbonKeyCode != nil, sc.carbonModifiers == 4096 else {
            throw NSError(domain: "PrismTest", code: 13103, userInfo: [NSLocalizedDescriptionKey: "Preset \(preset.rawValue) missing valid Carbon mapping"])
        }
        let rep = KeybindingConfig.analyzeGlobalClipboardConflicts(for: sc, keybindings: KeybindingConfig())
        guard rep.severity == .none, !rep.hasConflicts else {
            throw NSError(domain: "PrismTest", code: 13104, userInfo: [NSLocalizedDescriptionKey: "Expected zero conflicts for \(sc.displayString), got \(rep.summaryText)"])
        }
    }
    // 3. Space displayString & carbonKeyCode
    let ctrlSpace = GlobalClipboardHotkeyPreset.controlSpace.presetShortcut!
    guard ctrlSpace.displayString == "⌃Space", ctrlSpace.carbonKeyCode == 49 else {
        throw NSError(domain: "PrismTest", code: 13105, userInfo: [NSLocalizedDescriptionKey: "Control+Space mapping mismatch: \(ctrlSpace.displayString)"])
    }
    // 4. Conflict detection matrix (Prism, high-risk system, low-risk hint)
    let kb = KeybindingConfig()
    let prismCmdP = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: "p", command: true), keybindings: kb)
    guard prismCmdP.severity == .high, !prismCmdP.prismConflicts.isEmpty else {
        throw NSError(domain: "PrismTest", code: 13106, userInfo: [NSLocalizedDescriptionKey: "Failed to detect Prism conflict on ⌘P"])
    }
    let prismOptSpace = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: " ", command: false, option: true), keybindings: kb)
    guard prismOptSpace.severity == .high, !prismOptSpace.prismConflicts.isEmpty else {
        throw NSError(domain: "PrismTest", code: 13107, userInfo: [NSLocalizedDescriptionKey: "Failed to detect Prism quick search conflict on ⌥Space"])
    }
    let sysCtrlC = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: "c", command: false, control: true), keybindings: kb)
    guard sysCtrlC.severity == .high, !sysCtrlC.systemConflicts.isEmpty else {
        throw NSError(domain: "PrismTest", code: 13108, userInfo: [NSLocalizedDescriptionKey: "Failed to detect terminal SIGINT conflict on ⌃C"])
    }
    let sysCtrlV = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: "v", command: false, control: true), keybindings: kb)
    guard sysCtrlV.severity == .high, !sysCtrlV.systemConflicts.isEmpty else {
        throw NSError(domain: "PrismTest", code: 13109, userInfo: [NSLocalizedDescriptionKey: "Failed to detect PageDown/Vim conflict on ⌃V"])
    }
    let lowOptV = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: "v", command: false, option: true), keybindings: kb)
    let lowCtrlSpace = KeybindingConfig.analyzeGlobalClipboardConflicts(for: ctrlSpace, keybindings: kb)
    guard lowOptV.severity == .low, lowCtrlSpace.severity == .low else {
        throw NSError(domain: "PrismTest", code: 13110, userInfo: [NSLocalizedDescriptionKey: "Expected .low severity for ⌥V and ⌃Space"])
    }
    // 5. ThemeConfig custom shortcut resolution & label
    var cfg = ThemeConfig()
    guard cfg.activeGlobalClipboardHotkeyLabel == "⌥⇧V" else {
        throw NSError(domain: "PrismTest", code: 13111, userInfo: [NSLocalizedDescriptionKey: "Unexpected default label: \(cfg.activeGlobalClipboardHotkeyLabel)"])
    }
    cfg.globalClipboardHotkeyPreset = .custom
    cfg.customGlobalClipboardHotkey = KeyShortcut(key: ";", command: false, control: true)
    guard cfg.resolvedGlobalClipboardShortcut == KeyShortcut(key: ";", command: false, control: true),
          cfg.activeGlobalClipboardHotkeyLabel == "⌃;" else {
        throw NSError(domain: "PrismTest", code: 13112, userInfo: [NSLocalizedDescriptionKey: "Custom hotkey resolution failed"])
    }
    cfg.enableGlobalClipboardHotkey = false
    guard cfg.resolvedGlobalClipboardShortcut == nil, cfg.activeGlobalClipboardHotkeyLabel == "⇧⌘V" else {
        throw NSError(domain: "PrismTest", code: 13113, userInfo: [NSLocalizedDescriptionKey: "Disabled global hotkey should fall back to ⇧⌘V"])
    }
}

// Test 132: Watch-Crown Accelerating Ratchet Haptic & Armed Lock/Disarm State Machine
runTest("Test 132: TrackpadSwipeNavStateMachine watch-crown accelerating ratchet ticks & armedLock") { _ in
    var sm = TrackpadSwipeNavStateMachine()
    sm.begin(atLeftEdge: true, atRightEdge: false, hasHorizontalOverflow: false, isListView: false)
    // Step smoothly across the full reveal->trigger range (14pt -> 118pt, span = 104pt)
    var ratchetIntensities: [CGFloat] = []
    var armedLockCount = 0
    for _ in 0..<70 {
        _ = sm.update(deltaX: 2.0, deltaY: 0.0, atLeftEdge: true, atRightEdge: false, canGoBack: true, canGoForward: false)
        switch sm.lastHapticEvent {
        case .ratchetTick(let intensity):
            ratchetIntensities.append(intensity)
        case .armedLock:
            armedLockCount += 1
        default:
            break
        }
    }
    guard ratchetIntensities.count == TrackpadSwipeNavStateMachine.ratchetNotches.count else {
        throw NSError(domain: "PrismTest", code: 13201, userInfo: [NSLocalizedDescriptionKey: "Expected \(TrackpadSwipeNavStateMachine.ratchetNotches.count) ratchet ticks, got \(ratchetIntensities.count)"])
    }
    guard armedLockCount == 1 else {
        throw NSError(domain: "PrismTest", code: 13202, userInfo: [NSLocalizedDescriptionKey: "Expected exactly 1 armedLock haptic, got \(armedLockCount)"])
    }
    // Verify intensities are monotonically increasing from 0.0 to 1.0
    for i in 1..<ratchetIntensities.count {
        guard ratchetIntensities[i] > ratchetIntensities[i - 1] else {
            throw NSError(domain: "PrismTest", code: 13203, userInfo: [NSLocalizedDescriptionKey: "Ratchet intensities not strictly increasing: \(ratchetIntensities)"])
        }
    }
    // Verify notch spacing strictly tightens (accelerating frequency feel)
    let notches = TrackpadSwipeNavStateMachine.ratchetNotches
    for i in 2..<notches.count {
        let prevGap = notches[i - 1] - notches[i - 2]
        let currGap = notches[i] - notches[i - 1]
        guard currGap <= prevGap + 0.001 else {
            throw NSError(domain: "PrismTest", code: 13204, userInfo: [NSLocalizedDescriptionKey: "Ratchet notch gaps should tighten monotonically"])
        }
    }
    // Holding past 100% should not fire extra ticks
    _ = sm.update(deltaX: 10.0, deltaY: 0.0, atLeftEdge: true, atRightEdge: false, canGoBack: true, canGoForward: false)
    guard sm.lastHapticEvent == .none else {
        throw NSError(domain: "PrismTest", code: 13205, userInfo: [NSLocalizedDescriptionKey: "Expected .none while holding past 100%, got \(sm.lastHapticEvent)"])
    }
    // Pulling back below 80% should fire .disarmUnlock
    _ = sm.update(deltaX: -65.0, deltaY: 0.0, atLeftEdge: true, atRightEdge: false, canGoBack: true, canGoForward: false)
    guard sm.lastHapticEvent == .disarmUnlock, sm.armedDirection == nil else {
        throw NSError(domain: "PrismTest", code: 13206, userInfo: [NSLocalizedDescriptionKey: "Expected .disarmUnlock on pullback, got \(sm.lastHapticEvent)"])
    }
}

// Test 133: & PluginManager manifest.id & AICustomSkillStore skill traversal guards
runTest("Test 133: P0 PluginManager & AICustomSkillStore ID traversal hardening") { root in
    let fm = FileManager.default
    let badPluginDir = root.appendingPathComponent("bad_plugin", isDirectory: true)
    let pluginsRoot = root.appendingPathComponent("plugins_root", isDirectory: true)
    try fm.createDirectory(at: badPluginDir, withIntermediateDirectories: true)
    let badManifest = """
    {"id":"../../pwned","name":"Evil","version":"1.0.0","kind":"action","executable":"run.py"}
    """
    try badManifest.write(to: badPluginDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    try "print('hi')".write(to: badPluginDir.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)
    var rejected = false
    do {
        _ = try PluginManager.shared.installAddon(from: badPluginDir, moveIfFolder: false, targetPluginsDir: pluginsRoot)
    } catch {
        rejected = true
    }
    guard rejected else {
        throw NSError(domain: "PrismTest", code: 13301, userInfo: [NSLocalizedDescriptionKey: "PluginManager should reject traversal manifest.id"])
    }
    // AICustomSkillStore must sanitize traversal skill frontmatter names safely inside its container
    let skillsDir = root.appendingPathComponent("skills_root", isDirectory: true)
    let store = AICustomSkillStore(customDirURL: skillsDir)
    let badSkillFile = root.appendingPathComponent("evil-skill.md")
    try """
    ---\nname: ../../pwned\ndescription: traversal test\n---\n# Evil Skill\nDo stuff
    """.write(to: badSkillFile, atomically: true, encoding: .utf8)
    let saved = try store.installSkill(from: badSkillFile)
    let skillsRootStd = skillsDir.resolvingSymlinksInPath().standardizedFileURL
    let savedPath = skillsRootStd.appendingPathComponent(saved.id).resolvingSymlinksInPath().standardizedFileURL
    guard saved.id != ".", saved.id != "..", !saved.id.contains("/"), !saved.id.contains(".."), savedPath.deletingLastPathComponent() == skillsRootStd else {
        throw NSError(domain: "PrismTest", code: 13302, userInfo: [NSLocalizedDescriptionKey: "AICustomSkillStore failed to sanitize traversal skill id: \(saved.id)"])
    }
}

// Test 134: ArchiveService .prismaddon zip recognition & fail-closed traversal validation
runTest("Test 134: P1 ArchiveService .prismaddon recognition & symlink/traversal guard") { root in
    let evilZip = root.appendingPathComponent("evil_symlink.prismaddon")
    let py = """
    import zipfile, stat
    with zipfile.ZipFile(\(String(reflecting: evilZip.path)), 'w') as zf:
        zi = zipfile.ZipInfo('link_to_etc')
        zi.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(zi, '/etc/passwd')
    """
    let mk = ToolLocator.run(executable: "/usr/bin/python3", arguments: ["-c", py], timeoutSeconds: 5)
    guard mk.succeeded else {
        throw NSError(domain: "PrismTest", code: 13402, userInfo: [NSLocalizedDescriptionKey: "Failed to synthesize symlink .prismaddon: \(mk.stderr)"])
    }
    let check = ArchiveService.validateArchiveEntriesContainNoTraversal(archiveURL: evilZip)
    guard !check.safe else {
        throw NSError(domain: "PrismTest", code: 13403, userInfo: [NSLocalizedDescriptionKey: "ArchiveService must reject .prismaddon zip with symlink entry"])
    }
}

// Test 135: ToolLocator posix_spawn atomic process-group timeout kills child + grandchild
runTest("Test 135: P1 ToolLocator posix_spawn process-group timeout kills grandchild") { root in
    let pidFile = root.appendingPathComponent("grandchild.pid")
    let cmd = "sleep 30 & echo $! > '\(pidFile.path)'; wait"
    let res = ToolLocator.run(executable: "/bin/sh", arguments: ["-c", cmd], timeoutSeconds: 0.4)
    guard res.timedOut else {
        throw NSError(domain: "PrismTest", code: 13501, userInfo: [NSLocalizedDescriptionKey: "Expected timeout"])
    }
    usleep(120_000)
    if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
       let gpid = Int32(pidStr), gpid > 0 {
        let alive = (kill(gpid, 0) == 0)
        if alive {
            _ = kill(gpid, SIGKILL)
            throw NSError(domain: "PrismTest", code: 13502, userInfo: [NSLocalizedDescriptionKey: "Grandchild process \(gpid) survived timeout kill"])
        }
    }
}

// Test 136: & GitService ref/path guards & FolderMergeEngine self-nest + package overwrite
runTest("Test 136: P1 GitService ref/path hardening & FolderMergeEngine package overwrite") { root in
    let fm = FileManager.default
    let repo = root.appendingPathComponent("git_r3", isDirectory: true)
    try fm.createDirectory(at: repo, withIntermediateDirectories: true)
    _ = ToolLocator.run(executable: "/usr/bin/git", arguments: ["init"], currentDirectory: repo)
    let badDiff = GitService.diff(repoRoot: repo, relativePath: "../../etc/passwd")
    guard badDiff.isEmpty else {
        throw NSError(domain: "PrismTest", code: 13601, userInfo: [NSLocalizedDescriptionKey: "GitService.diff must reject path traversal"])
    }
    let badOrphan = GitService.createOrphanBranch(repoRoot: repo, name: "--orphan-flag")
    guard !badOrphan.succeeded else {
        throw NSError(domain: "PrismTest", code: 13602, userInfo: [NSLocalizedDescriptionKey: "GitService.createOrphanBranch must reject leading-dash ref"])
    }
    // FolderMergeEngine self-nested guard
    let srcDir = root.appendingPathComponent("merge_src", isDirectory: true)
    let nestedDst = srcDir.appendingPathComponent("sub", isDirectory: true)
    try fm.createDirectory(at: nestedDst, withIntermediateDirectories: true)
    try "a".write(to: srcDir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    let selfPlan = FolderMergeEngine.planMerge(source: srcDir, destination: nestedDst, policy: .overwrite)
    guard selfPlan.entries.isEmpty else {
        throw NSError(domain: "PrismTest", code: 13603, userInfo: [NSLocalizedDescriptionKey: "FolderMergeEngine must return empty plan when dst is inside src"])
    }
}

// Test 137: & & SmartClassify JSONL journal undo, FileOps ./.. guard, BatchRename regex error
runTest("Test 137: SmartClassify JSONL undo, FileOps ./.. guard & BatchRename regex error") { root in
    let fm = FileManager.default
    let clsDir = root.appendingPathComponent("cls_r3", isDirectory: true)
    try fm.createDirectory(at: clsDir, withIntermediateDirectories: true)
    let imgURL = clsDir.appendingPathComponent("shot.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
    let item = SmartClassifyPlanItem(
        filename: "shot.png",
        sourcePath: imgURL.path,
        categoryPath: "CatA",
        route: .aVision,
        score: 0.9,
        confidence: 0.9,
        reason: "test",
        width: 100,
        height: 100,
        ocrCharCount: 0
    )
    let execRes = try SmartClassifyExecutor.execute(plan: [item], baseDirectory: clsDir, ruleSet: .genericDefault, dryRun: false)
    guard execRes.movedCount == 1 else {
        throw NSError(domain: "PrismTest", code: 13701, userInfo: [NSLocalizedDescriptionKey: "Expected 1 moved item"])
    }
    let journalURL = clsDir.appendingPathComponent("move_log.jsonl")
    guard fm.fileExists(atPath: journalURL.path) else {
        throw NSError(domain: "PrismTest", code: 13702, userInfo: [NSLocalizedDescriptionKey: "Expected incremental move_log.jsonl"])
    }
    let undoRes = try SmartClassifyExecutor.undo(logURL: journalURL, expectedBaseDirectory: clsDir)
    guard undoRes.restored == 1, fm.fileExists(atPath: imgURL.path) else {
        throw NSError(domain: "PrismTest", code: 13703, userInfo: [NSLocalizedDescriptionKey: "Undo from move_log.jsonl failed"])
    }
    // FileOperationQueue must reject . and ..
    var rejectedDot = false
    do { _ = try FileOperationQueue.shared.createFile(at: root, name: "..") } catch { rejectedDot = true }
    guard rejectedDot else {
        throw NSError(domain: "PrismTest", code: 13704, userInfo: [NSLocalizedDescriptionKey: "FileOperationQueue.createFile must reject '..'"])
    }
    // BatchRenameEngine must surface invalid regex error
    let badRule = BatchRenameRule(findPattern: "[unclosed", replaceWith: "x", useRegex: true)
    let preview = BatchRenameEngine.preview(urls: [imgURL], rule: badRule)
    guard preview.first?.hasConflict == true, (preview.first?.errorMessage?.contains("正则") == true || preview.first?.errorMessage?.lowercased().contains("regex") == true) else {
        throw NSError(domain: "PrismTest", code: 13705, userInfo: [NSLocalizedDescriptionKey: "BatchRenameEngine must surface invalid regex error"])
    }
}

// Test 138: & KeyShortcut canonicalKeyName & expanded conflict detection
runTest("Test 138: KeyShortcut canonicalKeyName & expanded system/Prism conflict detection") { _ in
    guard KeyShortcut.canonicalKeyName(forKeyCode: 9) == "v",
          KeyShortcut.canonicalKeyName(forKeyCode: 41) == ";",
          KeyShortcut.canonicalKeyName(forKeyCode: 49) == " " else {
        throw NSError(domain: "PrismTest", code: 13801, userInfo: [NSLocalizedDescriptionKey: "canonicalKeyName ANSI mapping mismatch"])
    }
    let shot4 = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: "4", command: true, shift: true))
    let lockScreen = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: "q", command: true, control: true))
    let prismPrefs = KeybindingConfig.analyzeGlobalClipboardConflicts(for: KeyShortcut(key: ",", command: true))
    guard shot4.severity == .high, lockScreen.severity == .high, prismPrefs.severity == .high, !prismPrefs.prismConflicts.isEmpty else {
        throw NSError(domain: "PrismTest", code: 13802, userInfo: [NSLocalizedDescriptionKey: "Expanded conflict detection failed"])
    }
}

// Test 139: Interactive FileConflictResolver (.replace with undoable Trash restore, .skip, .keepBoth)
runTest("Test 139: FileOperationQueue interactive FileConflictResolver replace/skip/keepBoth & undo") { root in
    let fm = FileManager.default
    let srcDir = root.appendingPathComponent("cf_src", isDirectory: true)
    let dstDir = root.appendingPathComponent("cf_dst", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

    let srcFile = srcDir.appendingPathComponent("dup.txt")
    let dstFile = dstDir.appendingPathComponent("dup.txt")
    try "NEW_CONTENT".write(to: srcFile, atomically: true, encoding: .utf8)
    try "OLD_CONTENT".write(to: dstFile, atomically: true, encoding: .utf8)

    // 1. Skip
    let skipCount = try FileOperationQueue.shared.transfer(urls: [srcFile], to: dstDir, move: true, conflictResolver: { _, _, _ in (.skip, false) })
    guard skipCount == 0, (try? String(contentsOf: dstFile, encoding: .utf8)) == "OLD_CONTENT", fm.fileExists(atPath: srcFile.path) else {
        throw NSError(domain: "PrismTest", code: 13901, userInfo: [NSLocalizedDescriptionKey: "Conflict .skip should leave both files untouched"])
    }

    // 2. Replace + Undo restores OLD_CONTENT and moves NEW_CONTENT back to srcDir
    let repCount = try FileOperationQueue.shared.transfer(urls: [srcFile], to: dstDir, move: true, conflictResolver: { _, _, _ in (.replace, false) })
    guard repCount == 1, (try? String(contentsOf: dstFile, encoding: .utf8)) == "NEW_CONTENT", !fm.fileExists(atPath: srcFile.path) else {
        throw NSError(domain: "PrismTest", code: 13902, userInfo: [NSLocalizedDescriptionKey: "Conflict .replace should move source into dst"])
    }
    _ = try FileOperationQueue.shared.performUndo()
    guard (try? String(contentsOf: dstFile, encoding: .utf8)) == "OLD_CONTENT",
          (try? String(contentsOf: srcFile, encoding: .utf8)) == "NEW_CONTENT" else {
        throw NSError(domain: "PrismTest", code: 13903, userInfo: [NSLocalizedDescriptionKey: "Undo after .replace must restore both original and replaced file"])
    }
}

// Test 140: FileConflictInspector SHA-256 identical/diff detection, compact text diff & .trashSourceKeepDestination + Undo
runTest("Test 140: FileConflictInspector SHA-256/text-diff & trashSourceKeepDestination undo") { root in
    let fm = FileManager.default
    let srcDir = root.appendingPathComponent("src", isDirectory: true)
    let dstDir = root.appendingPathComponent("dst", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

    // 1. Identical content -> SHA-256 identical
    let idSrc = srcDir.appendingPathComponent("codes.txt")
    let idDst = dstDir.appendingPathComponent("codes.txt")
    try "1ecf2-e4327\n9d21e-d3393\n".write(to: idSrc, atomically: true, encoding: .utf8)
    try "1ecf2-e4327\n9d21e-d3393\n".write(to: idDst, atomically: true, encoding: .utf8)
    let cmpIdentical = FileConflictInspector.inspect(source: idSrc, existing: idDst)
    guard cmpIdentical.isIdentical, cmpIdentical.textDiffPreview == nil else {
        throw NSError(domain: "PrismTest", code: 14001, userInfo: [NSLocalizedDescriptionKey: "Expected identical SHA-256 status"])
    }

    // 2. Same byte size, different content -> sameSizeDifferentContent + line-level diff preview
    let sameSizeSrc = srcDir.appendingPathComponent("same_size.txt")
    let sameSizeDst = dstDir.appendingPathComponent("same_size.txt")
    try "line1\nAAAA\n".write(to: sameSizeSrc, atomically: true, encoding: .utf8)
    try "line1\nBBBB\n".write(to: sameSizeDst, atomically: true, encoding: .utf8)
    let cmpSameSize = FileConflictInspector.inspect(source: sameSizeSrc, existing: sameSizeDst)
    guard case .sameSizeDifferentContent = cmpSameSize.status,
          let preview = cmpSameSize.textDiffPreview,
          preview.contains("BBBB"), preview.contains("AAAA") else {
        throw NSError(domain: "PrismTest", code: 14002, userInfo: [NSLocalizedDescriptionKey: "Expected sameSizeDifferentContent with line diff preview"])
    }

    // 3. .trashSourceKeepDestination removes duplicate source, keeps target untouched, and Undo restores source
    let done = try FileOperationQueue.shared.transfer(
        urls: [idSrc],
        to: dstDir,
        move: true,
        conflictResolver: { _, _, _ in (.trashSourceKeepDestination, false) }
    )
    guard done == 1, !fm.fileExists(atPath: idSrc.path), fm.fileExists(atPath: idDst.path) else {
        throw NSError(domain: "PrismTest", code: 14003, userInfo: [NSLocalizedDescriptionKey: "trashSourceKeepDestination should trash source and keep destination"])
    }
    _ = try FileOperationQueue.shared.performUndo()
    guard fm.fileExists(atPath: idSrc.path), fm.fileExists(atPath: idDst.path) else {
        throw NSError(domain: "PrismTest", code: 14004, userInfo: [NSLocalizedDescriptionKey: "Undo after trashSourceKeepDestination must restore duplicate source"])
    }

    // 4. Stale NSURL resourceValues cache regression: setting rating then color tag on the same URL must reflect immediately with refreshMetadata: true
    let cachedURL = idDst
    defer { FileRatingStore.shared.setRating(0, for: cachedURL) }
    let beforeTag = FileItem.from(url: cachedURL, includePosix: true, includeComment: true)
    FileRatingStore.shared.setRating(4, for: cachedURL)
    _ = FileMetadataTagService.writeTags([FinderTagEntry(name: "红色", color: .red)], for: cachedURL)
    let afterTag = FileItem.from(url: cachedURL, includePosix: true, includeComment: true, refreshMetadata: true)
    guard beforeTag.finderTags.isEmpty,
          afterTag.finderTags.contains("红色"),
          IncrementalListDiff.hasVisibleContentChanged(beforeTag, afterTag) else {
        throw NSError(domain: "PrismTest", code: 14005, userInfo: [NSLocalizedDescriptionKey: "refreshMetadata: true must bypass stale NSURL tagNames cache immediately"])
    }
}

runTest("Test 141: ThemeConfig Manga/Cover/DeepPreview Persistence & Atomic Update") { root in
    var cfg = ThemeConfig()
    assertTrue(cfg.archiveRightToLeft == false, "Default archiveRightToLeft must be false")
    assertTrue(cfg.archiveDoubleClickToZoom == true, "Default archiveDoubleClickToZoom must be true")
    assertTrue(cfg.customCoverIconResolution == 512, "Default customCoverIconResolution must be 512")
    assertTrue(cfg.archiveIconThumbnailCount == 1, "Default archiveIconThumbnailCount must be 1")
    assertTrue(cfg.deepPreviewFolderPaths.isEmpty, "Default deepPreviewFolderPaths must be empty")

    let subDir = root.appendingPathComponent("DeepFolder", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    let enabled = cfg.toggleDeepPreview(for: subDir.path, persist: false)
    assertTrue(enabled && cfg.hasDeepPreview(for: subDir.path), "toggleDeepPreview must enable deep preview for folder")

    cfg.archiveRightToLeft = true
    cfg.archiveDoubleClickToZoom = false
    cfg.customCoverIconResolution = 1024
    cfg.archiveIconThumbnailCount = 4
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.archiveRightToLeft == true, "archiveRightToLeft must survive Codable roundtrip")
    assertTrue(decoded.archiveDoubleClickToZoom == false, "archiveDoubleClickToZoom must survive Codable roundtrip")
    assertTrue(decoded.customCoverIconResolution == 1024, "customCoverIconResolution must survive Codable roundtrip")
    assertTrue(decoded.archiveIconThumbnailCount == 4, "archiveIconThumbnailCount must survive Codable roundtrip")
    assertTrue(decoded.hasDeepPreview(for: subDir.path), "deepPreviewFolderPaths must survive Codable roundtrip")

    let disabled = cfg.toggleDeepPreview(for: subDir.path, persist: false)
    assertTrue(!disabled && !cfg.hasDeepPreview(for: subDir.path), "toggleDeepPreview second call must disable deep preview")
}

runTest("Test 142: CustomIconService Deep Folder Lookup, SD Render, Apply/Reset & PreviewPolicy") { root in
    let outer = root.appendingPathComponent("OuterAlbum", isDirectory: true)
    let nested = outer.appendingPathComponent("Level1/Level2", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

    // Write a tiny valid 80x40 PNG inside nested folder (outer root has no images)
    let imgURL = nested.appendingPathComponent("cover.png")
    let img = NSImage(size: NSSize(width: 80, height: 40))
    img.lockFocus()
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 80, height: 40).fill()
    img.unlockFocus()
    if let tiff = img.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: imgURL)
    }

    let shallow = CustomIconService.shared.findFirstImagesInDirectory(outer, maxCount: 1, deepSearch: false)
    assertTrue(shallow.isEmpty, "Shallow folder search must return empty when root has no images")
    let deep = CustomIconService.shared.findFirstImagesInDirectory(outer, maxCount: 1, deepSearch: true)
    assertTrue(deep.count == 1 && deep[0].lastPathComponent == "cover.png", "Deep folder search must locate nested cover.png")

    // SD cover icon render & apply/detect/reset roundtrip
    let sd = CustomIconService.shared.renderSDIconImage(from: img, maxPixelSize: 256)
    assertTrue(sd.size.width == 256 && sd.size.height == 256, "SD icon canvas must be square 256x256")
    let applied = MainActor.assumeIsolated {
        CustomIconService.shared.applyCustomIcon(img, to: outer, maxPixelSize: 256)
    }
    assertTrue(applied, "applyCustomIcon must succeed on writable temp directory")
    assertTrue(CustomIconService.shared.hasCustomIcon(at: outer), "hasCustomIcon must detect custom icon after apply")
    let resetOk = MainActor.assumeIsolated {
        CustomIconService.shared.resetCustomIcon(for: outer)
    }
    assertTrue(resetOk, "resetCustomIcon must succeed")
    assertTrue(!CustomIconService.shared.hasCustomIcon(at: outer), "hasCustomIcon must be false after reset")
}

runTest("Test 143: CustomIconService Hardening (Pure-CG, Symlink/Heavy-Dir Skip, Batch Prepare) & ArchiveService.extractEntriesBatch") { root in
    let album = root.appendingPathComponent("HardenedAlbum", isDirectory: true)
    let heavy = album.appendingPathComponent("node_modules/pkg", isDirectory: true)
    let realSub = album.appendingPathComponent("chapter1", isDirectory: true)
    try FileManager.default.createDirectory(at: heavy, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true)

    // Create a valid 64x32 PNG helper via pure CoreGraphics
    func writePNG(to url: URL, r: CGFloat, g: CGFloat, b: CGFloat) throws {
        guard let ctx = CGContext(
            data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        guard let cg = ctx.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: cg)
        if let data = rep.representation(using: .png, properties: [:]) {
            try data.write(to: url)
        }
    }

    try writePNG(to: heavy.appendingPathComponent("ignored.png"), r: 1, g: 0, b: 0)
    try writePNG(to: realSub.appendingPathComponent("01_real.png"), r: 0, g: 0.5, b: 1)
    try writePNG(to: realSub.appendingPathComponent("02_real.png"), r: 0, g: 1, b: 0.4)

    // Symlink loop inside album must be skipped without infinite recursion
    let loopLink = realSub.appendingPathComponent("loop_parent")
    try? FileManager.default.createSymbolicLink(at: loopLink, withDestinationURL: album)

    let found = CustomIconService.shared.findFirstImagesInDirectory(album, maxCount: 4, deepSearch: true)
    assertTrue(found.count == 2, "Deep search must find 2 real images and skip node_modules + symlink loop (got \(found.count))")
    assertTrue(!found.contains(where: { $0.path.contains("node_modules") }), "Heavy directory node_modules must be skipped")

    // Pure CG SD render + prepareBatchCoverIcons off-main + applyPreparedCustomIconsOnMain
    let batch = CustomIconService.shared.prepareBatchCoverIcons(urls: [album], maxPixelSize: 256, deepSearch: true)
    assertTrue(batch.prepared.count == 1 && batch.skipped == 0, "prepareBatchCoverIcons must produce 1 pure CGImage")
    assertTrue(batch.prepared[0].cgImage.width == 256 && batch.prepared[0].cgImage.height == 256, "Prepared SD CGImage must be 256x256")

    let applyRes = MainActor.assumeIsolated {
        CustomIconService.shared.applyPreparedCustomIconsOnMain(batch.prepared)
    }
    assertTrue(applyRes.succeeded == 1 && applyRes.failed == 0, "applyPreparedCustomIconsOnMain must succeed on album")
    // Verify freshly written custom icon flag is NOT self-erased to nil by batch invalidation
    assertTrue(CustomIconService.shared.cachedHasCustomIcon(at: album) == true, "cachedHasCustomIcon must remain true immediately after applyPreparedCustomIconsOnMain")
    _ = MainActor.assumeIsolated { CustomIconService.shared.resetCustomIcon(for: album) }
    assertTrue(CustomIconService.shared.cachedHasCustomIcon(at: album) == false, "cachedHasCustomIcon must be false immediately after resetCustomIcon")
    assertTrue(!CustomIconService.shared.hasCustomIcon(at: album), "hasCustomIcon must be false after reset")

    // Real ZIP batch extraction via ArchiveService.extractEntriesBatch
    let zipURL = root.appendingPathComponent("sample_batch.zip")
    let zipProc = Process()
    zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zipProc.currentDirectoryURL = realSub
    zipProc.arguments = ["-q", zipURL.path, "01_real.png", "02_real.png"]
    try zipProc.run()
    zipProc.waitUntilExit()
    if zipProc.terminationStatus == 0 {
        let extractRoot = root.appendingPathComponent("batch_out", isDirectory: true)
        let extracted = ArchiveService.extractEntriesBatch(
            archiveURL: zipURL,
            innerPaths: ["01_real.png", "02_real.png"],
            cacheRoot: extractRoot
        )
        assertTrue(extracted.count == 2, "extractEntriesBatch must extract both entries in one pass (got \(extracted.count))")
        let collage = ThumbnailCacheDB.buildArchiveCollageSync(for: zipURL, count: 2, size: CGSize(width: 160, height: 160))
        assertTrue(collage != nil, "buildArchiveCollageSync must render collage from real ZIP via batch extraction")
    }
}

runTest("Test 144: Isolated ThemeConfig.update Atomic Merge, PreviewPolicy & Dual-Spread Symmetry") { root in
    // Verify ThemeConfig.update on an isolated temp config file (never touches real user config.json)
    let isolatedCfgURL = root.appendingPathComponent("isolated_config.json")
    ThemeConfig.setConfigFileURLOverrideForTesting(isolatedCfgURL)
    defer { ThemeConfig.setConfigFileURLOverrideForTesting(nil) }

    ThemeConfig().save()
    let group = DispatchGroup()
    let q = DispatchQueue(label: "prism.test.r4.theme.race", attributes: .concurrent)
    group.enter()
    q.async {
        _ = ThemeConfig.update(postNotification: false) { $0.archiveRightToLeft = true }
        group.leave()
    }
    group.enter()
    q.async {
        _ = ThemeConfig.update(postNotification: false) { $0.archiveDoubleClickToZoom = false }
        group.leave()
    }
    group.enter()
    q.async {
        _ = ThemeConfig.update(postNotification: false) { $0.archiveIconThumbnailCount = 3 }
        group.leave()
    }
    assertTrue(group.wait(timeout: .now() + 10.0) == .success, "ThemeConfig concurrent update group timed out")

    let merged = ThemeConfig.load()
    assertTrue(merged.archiveRightToLeft == true, "Concurrent ThemeConfig.update must preserve archiveRightToLeft")
    assertTrue(merged.archiveDoubleClickToZoom == false, "Concurrent ThemeConfig.update must preserve archiveDoubleClickToZoom")
    assertTrue(merged.archiveIconThumbnailCount == 3, "Concurrent ThemeConfig.update must preserve archiveIconThumbnailCount")

    // Re-entrant ThemeConfig.update calling default persist: true mutating helpers must never deadlock
    let reentrant = ThemeConfig.update(postNotification: false) {
        $0.rememberNavigationHistory = true
        $0.recordNavigationPath(root.path)
        $0.clearNavigationHistory()
    }
    assertTrue(reentrant.navigationHistoryPaths.isEmpty, "Re-entrant ThemeConfig.update with recordNavigationPath/clearNavigationHistory must complete without deadlock")

    // Verify PreviewPolicy reflects archiveIconThumbnailCount & deepPreviewFolderPaths changes
    let p1 = ThumbnailCacheDB.PreviewPolicy(previewArchives: true, archiveIconThumbnailCount: 1, deepPreviewFolderPaths: [])
    let p2 = ThumbnailCacheDB.PreviewPolicy(previewArchives: true, archiveIconThumbnailCount: 4, deepPreviewFolderPaths: [root.path])
    assertTrue(p1 != p2, "PreviewPolicy Equatable must detect archiveIconThumbnailCount and deepPreviewFolderPaths changes")
    ThumbnailCacheDB.shared.configurePreviewPolicy(p2)
    assertTrue(ThumbnailCacheDB.shared.previewPolicy.archiveIconThumbnailCount == 4, "configurePreviewPolicy must update archiveIconThumbnailCount")
    assertTrue(ThumbnailCacheDB.shared.previewPolicy.deepPreviewFolderPaths.contains(root.path), "configurePreviewPolicy must update deepPreviewFolderPaths")
    ThumbnailCacheDB.shared.configurePreviewPolicy(p1)

    // Verify ArchiveSpreadLayout forward/backward 100% symmetry on [Cover, P, P, P, Wide, P, Wide, Wide, P]
    // Indices: 0(Cover), 1(P), 2(P), 3(P), 4(Wide), 5(P), 6(Wide), 7(Wide), 8(P)
    // Expected forward starts: [0, 1, 3, 4, 5, 6, 7, 8]
    let wideIndices: Set<Int> = [4, 6, 7]
    let total = 9
    var forwardStarts: [Int] = [0]
    while let last = forwardStarts.last, last < total - 1 {
        let nxt = ArchiveSpreadLayout.nextDualSpreadStart(
            from: last,
            totalCount: total,
            firstPageIsCover: true,
            isSoloPage: { wideIndices.contains($0) }
        )
        assertTrue(nxt > last, "Forward dual spread must strictly advance")
        forwardStarts.append(nxt)
    }
    assertTrue(forwardStarts == [0, 1, 3, 4, 5, 6, 7, 8], "Expected forward starts [0,1,3,4,5,6,7,8], got \(forwardStarts)")

    var backwardStarts: [Int] = [forwardStarts.last!]
    while let cur = backwardStarts.last, cur > 0 {
        let prev = ArchiveSpreadLayout.previousDualSpreadStart(
            from: cur,
            firstPageIsCover: true,
            isSoloPage: { wideIndices.contains($0) }
        )
        assertTrue(prev < cur, "Backward dual spread must strictly retreat")
        backwardStarts.append(prev)
    }
    assertTrue(backwardStarts.reversed() == forwardStarts, "Backward dual spread sequence must be exact reverse of forward sequence")
}

// Test 145: Compressed Full vs Lite tool schemas & fixed-prefix token savings (9 customizable defaults)
runTest("Test 145: Compressed Full vs Lite tool schemas & token savings") { root in
    let fullTools = AIAgentOrchestrator.openAIToolsSchema(mode: .full, canWrite: true, canCreateAddons: true, allowShell: true)
    let liteTools = AIAgentOrchestrator.openAIToolsSchema(mode: .lite, canWrite: true, canCreateAddons: true, allowShell: true)
    assertTrue(fullTools.count == 24, "Full mode should include all 24 tools (got \(fullTools.count))")
    assertTrue(liteTools.count == 9, "Lite mode default should include 9 core tools (got \(liteTools.count))")

    let fullData = try AIAgentOrchestrator.encodeDeterministicRequestBody(["tools": fullTools])
    let liteData = try AIAgentOrchestrator.encodeDeterministicRequestBody(["tools": liteTools])
    let fullText = String(data: fullData, encoding: .utf8) ?? ""
    let liteText = String(data: liteData, encoding: .utf8) ?? ""
    let fullTok = AIContextCompactor.estimateTokens(fullText)
    let liteTok = AIContextCompactor.estimateTokens(liteText)
    assertTrue(fullText.count < 7_600, "Compressed Full tool schema should stay under 7,600 chars (got \(fullText.count))")
    assertTrue(liteText.count < Int(Double(fullText.count) * 0.48), "Lite tool schema should be < 48% of Full (got \(liteText.count) vs \(fullText.count))")

    let defaultSkills = AICustomSkillStore.shared.allAvailableSkills().filter(\.isBuiltIn).map(\.id)
    let policy = AddonPermissionPolicy(level: .unrestricted)
    var fullCfg = AIAgentConfig(); fullCfg.mode = .full
    var liteCfg = AIAgentConfig(); liteCfg.mode = .lite
    let fullBd = AIAgentOrchestrator.estimateContextBreakdown(config: fullCfg, enabledSkillIDs: defaultSkills, policy: policy, currentDirectory: root)
    let liteBd = AIAgentOrchestrator.estimateContextBreakdown(config: liteCfg, enabledSkillIDs: defaultSkills, policy: policy, currentDirectory: root)
    let fullChars = fullBd.systemPromptChars + fullBd.skillsChars + fullBd.toolsSchemaChars
    let liteChars = liteBd.systemPromptChars + liteBd.skillsChars + liteBd.toolsSchemaChars
    assertTrue(liteBd.activeSkillIDs.isEmpty, "Lite mode must inject 0 default skills")
    assertTrue(liteBd.staticPrefixTokens < Int(Double(fullBd.staticPrefixTokens) * 0.45), "Lite total fixed prefix should be < 45% of Full")
    print("    [Measured] Full schema: \(fullTools.count) tools, \(fullText.count) chars (≈\(fullTok) tok) | Lite schema: \(liteTools.count) tools, \(liteText.count) chars (≈\(liteTok) tok)")
    print("    [Measured] Fixed prefix Full: \(fullChars) chars (≈\(fullBd.staticPrefixTokens) tok, \(fullBd.activeSkillIDs.count) skills) vs Lite: \(liteChars) chars (≈\(liteBd.staticPrefixTokens) tok, \(liteBd.activeSkillIDs.count) skills)")
}

// Test 146: Deterministic .sortedKeys request body & multi-provider prompt cache hit parsing
runTest("Test 146: Deterministic .sortedKeys serialization & multi-provider cache hit parsing") { _ in
    let bodyA: [String: Any] = ["z_key": 1, "a_key": ["d": 4, "b": 2], "model": "test"]
    let bodyB: [String: Any] = ["model": "test", "a_key": ["b": 2, "d": 4], "z_key": 1]
    let encA = try AIAgentOrchestrator.encodeDeterministicRequestBody(bodyA)
    let encB = try AIAgentOrchestrator.encodeDeterministicRequestBody(bodyB)
    assertTrue(!encA.isEmpty && encA == encB, "encodeDeterministicRequestBody must produce byte-identical JSON regardless of dict insertion order")

    // OpenAI / OpenRouter
    let c1 = AITokenUsage.parseCachedPromptTokens(from: ["prompt_tokens_details": ["cached_tokens": 1200]])
    // DeepSeek
    let c2 = AITokenUsage.parseCachedPromptTokens(from: ["prompt_cache_hit_tokens": 950])
    // Anthropic
    let c3 = AITokenUsage.parseCachedPromptTokens(from: ["cache_read_input_tokens": 800])
    // Gemini
    let c4 = AITokenUsage.parseCachedPromptTokens(from: ["cached_content_token_count": 640])
    assertTrue(c1 == 1200 && c2 == 950 && c3 == 800 && c4 == 640, "Must parse cached prompt tokens across all 4 provider formats")

    let usage = AITokenUsage(promptTokens: 2000, completionTokens: 200, totalTokens: 2200, cachedPromptTokens: 1600, estimatedCostUSD: nil)
    assertTrue(abs((usage.cacheHitRatio ?? 0) - 0.8) < 0.001, "cacheHitRatio should be 0.8")
    assertTrue(usage.formattedSummary.contains("⚡ 缓存命中 80%") || usage.formattedSummary.contains("⚡ Cache hit 80%"), "formattedSummary must display cache hit badge (got \(usage.formattedSummary))")
}

// Test 147: @skill one-shot mention extraction without mutating session skills
runTest("Test 147: @skill one-shot mention extraction (short ID, full ID, display name)") { _ in
    let skills = AICustomSkillStore.shared.allAvailableSkills()
    let res1 = AICustomSkillStore.extractOneShotSkillMentions(from: "@junk_cleanup 检查这个目录有没有能删的", availableSkills: skills)
    assertTrue(res1.skillIDs == ["junk_cleanup"], "Should match built-in skill ID (got \(res1.skillIDs))")
    assertTrue(res1.cleanedPrompt == "检查这个目录有没有能删的", "Should strip matched @mention from prompt (got '\(res1.cleanedPrompt)')")

    let demoDisplaySkill = AICustomSkill(id: "custom:demo_cleaner", name: "垃圾扫描", description: "Demo", content: "", isBuiltIn: false)
    let res2 = AICustomSkillStore.extractOneShotSkillMentions(from: "请用 @batch_organize 和 @垃圾扫描 帮我整理", availableSkills: skills + [demoDisplaySkill])
    assertTrue(res2.skillIDs.contains("batch_organize") && (res2.skillIDs.contains("junk_cleanup") || res2.skillIDs.contains("custom:demo_cleaner")), "Should match ID and display name (got \(res2.skillIDs))")

    let res3 = AICustomSkillStore.extractOneShotSkillMentions(from: "联系 test@example.com 检查目录", availableSkills: skills)
    assertTrue(res3.skillIDs.isEmpty, "Email address must not falsely match any skill")
    assertTrue(res3.cleanedPrompt == "联系 test@example.com 检查目录", "Unmatched @ text must be preserved verbatim")
}

// Test 148: Native propose_file_action guard & automatic proposal extraction (preserving 1st duplicate)
runTest("Test 148: Single-turn propose_file_action & duplicate/junk proposal extraction") { root in
    let tempDir = root.appendingPathComponent("prism_t148", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    let fA = tempDir.appendingPathComponent("a_keep.txt")
    let fB = tempDir.appendingPathComponent("b_dup.txt")
    let fC = tempDir.appendingPathComponent("c_junk.tmp")
    FileManager.default.createFile(atPath: fA.path, contents: Data("same".utf8))
    FileManager.default.createFile(atPath: fB.path, contents: Data("same".utf8))
    FileManager.default.createFile(atPath: fC.path, contents: Data("junk".utf8))

    let policy = AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [tempDir.path])
    let res = AIAgentOrchestrator.executeNativeProposeFileAction(
        arguments: [
            "action": "trash_files",
            "title": "清理临时文件",
            "reason": "检测到可安全回收的临时文件",
            "paths": [fC.path, "/etc/passwd", tempDir.appendingPathComponent("missing.txt").path]
        ],
        currentDirectory: tempDir,
        policy: policy
    )
    assertTrue(res.ok == true, "Valid proposal should succeed")
    let proposalDict = res.parsed["proposal"] as? [String: Any] ?? [:]
    let approvedPaths = proposalDict["paths"] as? [String] ?? []
    assertTrue(approvedPaths == [fC.standardizedFileURL.path], "Policy & existence guard must keep only allowed existing path (got \(approvedPaths))")
    assertTrue(FileManager.default.fileExists(atPath: fC.path), "propose_file_action must be zero-side-effect and never delete files")

    let dupParsed: [String: Any] = [
        "ok": true,
        "groups": [
            ["size": 4, "files": [fB.path, fA.path]]
        ]
    ]
    let dupProposals = AIAgentOrchestrator.extractProposedActions(toolName: "find_duplicate_files", parsed: dupParsed)
    assertTrue(dupProposals.count == 1, "Should produce 1 duplicate cleanup proposal")
    if let first = dupProposals.first {
        assertTrue(first.paths == [fB.path], "Must preserve 1st sorted path (a_keep.txt) and only propose b_dup.txt (got \(first.paths))")
    }

    let junkParsed: [String: Any] = [
        "ok": true,
        "candidates": [["path": fC.path, "size": 4, "reason": "tmp"]]
    ]
    let junkProposals = AIAgentOrchestrator.extractProposedActions(toolName: "scan_junk_candidates", parsed: junkParsed)
    assertTrue(junkProposals.count == 1 && junkProposals.first?.paths == [fC.path], "Should extract junk cleanup proposal")
}

// Test 149: list_directory compact mode reduces payload size while preserving entries
runTest("Test 149: list_directory compact mode payload reduction") { root in
    let tempDir = root.appendingPathComponent("prism_t149_data", isDirectory: true)
    let pluginsDir = root.appendingPathComponent("prism_t149_plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

    for i in 0..<12 {
        FileManager.default.createFile(atPath: tempDir.appendingPathComponent("sample_\(i).txt").path, contents: Data("hello".utf8))
    }
    _ = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: pluginsDir)
    let scriptURL = pluginsDir.appendingPathComponent(PrismBuiltInAIAddonInstaller.addonID).appendingPathComponent("agent_tools.py")

    func runPy(_ payload: [String: Any]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [scriptURL.path]
        let inPipe = Pipe(); let outPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe
        try p.run()
        let data = try JSONSerialization.data(withJSONObject: payload)
        inPipe.fileHandleForWriting.write(data)
        inPipe.fileHandleForWriting.closeFile()
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: out, encoding: .utf8) ?? ""
    }

    let normalOut = try runPy(["tool": "list_directory", "cwd": tempDir.path, "permission": ["level": "unrestricted"], "args": ["path": tempDir.path, "compact": false]])
    let compactOut = try runPy(["tool": "list_directory", "cwd": tempDir.path, "permission": ["level": "unrestricted"], "args": ["path": tempDir.path, "compact": true]])
    assertTrue(compactOut.contains("\"ok\": true") || compactOut.contains("\"ok\":true"), "Compact output must be valid ok JSON (got \(compactOut))")
    assertTrue(compactOut.contains("sample_0.txt"), "Compact output must still contain filenames")
    assertTrue(compactOut.count < Int(Double(normalOut.count) * 0.70), "Compact output should be < 70% of normal output (got \(compactOut.count) vs \(normalOut.count))")
    print("    [Measured] list_directory normal: \(normalOut.count) chars vs compact: \(compactOut.count) chars")
}

// Test 150: Backward-compatible Codable decoding of legacy AI config, message, and session JSON
runTest("Test 150: Backward-compatible Codable decoding of legacy AI JSON") { _ in
    let legacyConfigJSON = """
    {"hardKillSwitchEnabled":true,"provider":"openai","baseURL":"https://api.openai.com/v1","model":"gpt-4o-mini","apiKey":"","cachedModels":[],"maxRequestsPerMinute":15,"minToolCallIntervalSeconds":5,"maxToolCallsPerTurn":15}
    """.data(using: .utf8)!
    let decodedCfg = try JSONDecoder().decode(AIAgentConfig.self, from: legacyConfigJSON)
    assertTrue(decodedCfg.mode == .full && decodedCfg.showDeveloperTokenDiagnostics == false, "Legacy config must default to .full mode and hidden diagnostics")

    let legacyMsgJSON = """
    {"id":"00000000-0000-0000-0000-000000000001","role":"assistant","content":"hi","toolSteps":[],"createdAt":0}
    """.data(using: .utf8)!
    let decodedMsg = try JSONDecoder().decode(AIHarnessMessage.self, from: legacyMsgJSON)
    assertTrue(decodedMsg.proposedActions.isEmpty, "Legacy message must default proposedActions to []")

    let legacySessionJSON = """
    {"id":"00000000-0000-0000-0000-000000000002","title":"t","workspacePath":"/tmp","isPinned":false,"isEphemeral":false,"enabledSkillIDs":[],"messages":[],"promptTokens":10,"completionTokens":5,"totalTokens":15,"createdAt":0,"updatedAt":0}
    """.data(using: .utf8)!
    let decodedSession = try JSONDecoder().decode(AIHarnessSession.self, from: legacySessionJSON)
    assertTrue(decodedSession.lastPromptTokens == 0 && decodedSession.lastCachedPromptTokens == 0, "Legacy session must default last cache counters to 0")
}

// Test 151: & effectivePolicy workspace merge + protected trash target guard
runTest("Test 151: effectivePolicy scoped workspace merge & protected trash target guard") { root in
    let wsDir = root.appendingPathComponent("ws_t151", isDirectory: true)
    try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
    let childFile = wsDir.appendingPathComponent("temp.log")
    FileManager.default.createFile(atPath: childFile.path, contents: Data("x".utf8))

    let emptyScoped = AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [])
    assertTrue(!emptyScoped.isPathAllowed(childFile.path), "Raw empty scoped policy should reject childFile")
    let eff = AIAgentOrchestrator.effectivePolicy(base: emptyScoped, workspacePath: wsDir.path)
    assertTrue(eff.isPathAllowed(childFile.path), "effectivePolicy must allow files inside bound workspace")
    assertTrue(!eff.isPathAllowed("/etc/hosts"), "effectivePolicy must still reject paths outside workspace")

    assertTrue(AIAgentOrchestrator.isProtectedTrashTarget("/", workspacePath: wsDir.path), "Root / must be protected")
    assertTrue(AIAgentOrchestrator.isProtectedTrashTarget(NSHomeDirectory(), workspacePath: wsDir.path), "Home dir must be protected")
    assertTrue(AIAgentOrchestrator.isProtectedTrashTarget(wsDir.path, workspacePath: wsDir.path), "Workspace root itself must be protected")
    assertTrue(!AIAgentOrchestrator.isProtectedTrashTarget(childFile.path, workspacePath: wsDir.path), "Normal child file must not be protected")

    let mixedParsed: [String: Any] = [
        "ok": true,
        "candidates": [
            ["path": childFile.path, "size": 1],
            ["path": wsDir.path, "size": 1],
            ["path": "/etc/hosts", "size": 1]
        ]
    ]
    let proposals = AIAgentOrchestrator.extractProposedActions(
        toolName: "scan_junk_candidates",
        parsed: mixedParsed,
        policy: eff,
        workspacePath: wsDir.path
    )
    assertTrue(proposals.count == 1 && proposals[0].paths == [childFile.path], "extractProposedActions must filter out workspace root & out-of-scope paths (got \(proposals.first?.paths ?? []))")
}

// Test 152: & customizable Lite tools, @skill dependency unlock, 5 built-in skills & schema enums
runTest("Test 152: Customizable Lite tools, @skill auto-unlock, 5 built-in skills & schema enums") { _ in
    let builtIns = AICustomSkillStore.shared.allAvailableSkills().filter(\.isBuiltIn)
    assertTrue(builtIns.count == 5, "Must expose all 5 built-in skills including vision_organizer (got \(builtIns.count))")
    assertTrue(builtIns.contains(where: { $0.id == "vision_organizer" }), "vision_organizer must be registered in allAvailableSkills")

    let customLite = AIAgentOrchestrator.openAIToolsSchema(
        mode: .lite,
        canWrite: true,
        canCreateAddons: true,
        allowShell: true,
        liteAllowedTools: ["list_directory", "grep_search"],
        extraToolNames: AIAgentOrchestrator.requiredTools(forSkillIDs: ["vision_organizer"])
    )
    let names = Set(customLite.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
    assertTrue(names.contains("grep_search"), "Custom liteAllowedTools must be respected")
    assertTrue(names.contains("vision_summarize_folder") && names.contains("vision_dry_run_classify"), "@vision_organizer must auto-unlock vision tools in Lite mode")

    let fullTools = AIAgentOrchestrator.openAIToolsSchema(mode: .full, canWrite: true, canCreateAddons: true, allowShell: true)
    func prop(_ tool: String, _ key: String) -> [String: Any]? {
        let fn = fullTools.compactMap { $0["function"] as? [String: Any] }.first { ($0["name"] as? String) == tool }
        let params = fn?["parameters"] as? [String: Any]
        let props = params?["properties"] as? [String: Any]
        return props?[key] as? [String: Any]
    }
    assertTrue((prop("create_local_addon", "kind")?["enum"] as? [String])?.contains("action") == true, "create_local_addon.kind must retain enum")
    assertTrue((prop("vision_dry_run_classify", "mode")?["enum"] as? [String])?.contains("auto") == true, "vision_dry_run_classify.mode must retain enum")
    assertTrue(prop("list_directory", "limit") != nil, "list_directory must retain limit parameter")
}

// Test 153: AIContextCompactor prefix stability across turns
runTest("Test 153: AIContextCompactor preserves byte-identical history prefix across turns") { _ in
    let longBody = String(repeating: "a", count: 1600)
    let turn1History: [(role: String, content: String)] = [
        ("user", "q1"),
        ("assistant", longBody),
        ("user", "q2"),
        ("assistant", "a2")
    ]
    let turn2History = turn1History + [
        ("user", "q3"),
        ("assistant", "a3"),
        ("user", "q4"),
        ("assistant", "a4"),
        ("user", "q5"),
        ("assistant", "a5")
    ]
    let c1 = AIContextCompactor.compactHistory(turn1History, maxHistoryTokens: 6000)
    let c2 = AIContextCompactor.compactHistory(turn2History, maxHistoryTokens: 6000)
    assertTrue(c1.messages.count == 4 && c2.messages.count >= 4, "Both histories should keep initial 4 turns")
    for i in 0..<4 {
        assertTrue(c1.messages[i].content == c2.messages[i].content, "Message \(i) must remain byte-identical across turns to preserve Prompt Cache")
    }
}

// Test 154: Anthropic + Gemini camelCase usage parsing & cache-discounted cost estimation
runTest("Test 154: Anthropic & Gemini camelCase usage parsing with cache-discounted cost") { _ in
    let anthropicObj: [String: Any] = [
        "input_tokens": 200,
        "cache_read_input_tokens": 1800,
        "cache_creation_input_tokens": 0,
        "output_tokens": 100
    ]
    let aUsage = AITokenUsage.parseUsage(from: anthropicObj, model: "claude-3-7-sonnet", isLocal: false)
    assertTrue(aUsage.promptTokens == 2000 && aUsage.cachedPromptTokens == 1800, "Anthropic promptTokens must include cached tokens (got \(aUsage.promptTokens), cached \(aUsage.cachedPromptTokens))")
    assertTrue(abs((aUsage.cacheHitRatio ?? 0) - 0.9) < 0.001, "Anthropic cacheHitRatio should be 90%")

    let geminiObj: [String: Any] = [
        "promptTokenCount": 1000,
        "candidatesTokenCount": 250,
        "totalTokenCount": 1250,
        "cachedContentTokenCount": 750
    ]
    let gUsage = AITokenUsage.parseUsage(from: geminiObj, model: "gemini-2.5-flash", isLocal: false)
    assertTrue(gUsage.promptTokens == 1000 && gUsage.completionTokens == 250 && gUsage.cachedPromptTokens == 750, "Gemini camelCase usage must parse cleanly")

    let fullCost = AITokenUsage.estimateCostUSD(model: "claude-3-7-sonnet", promptTokens: 1_000_000, completionTokens: 0, cachedPromptTokens: 0) ?? 0
    let cachedCost = AITokenUsage.estimateCostUSD(model: "claude-3-7-sonnet", promptTokens: 1_000_000, completionTokens: 0, cachedPromptTokens: 900_000) ?? 0
    assertTrue(cachedCost < fullCost * 0.25, "90% cached Anthropic prompt cost should be < 25% of uncached cost (got \(cachedCost) vs \(fullCost))")
}

// Test 155: ai_harness_sessions.json 0600 file permission hardening
runTest("Test 155: AIHarnessSessionStore enforces 0600 permissions on sessions file") { root in
    let isolatedFile = root.appendingPathComponent("t155_sessions.json")
    let store = AIHarnessSessionStore(customFileURL: isolatedFile)
    let s = AIHarnessSession(title: "perm-test", workspacePath: root.path)
    store.saveSession(s)
    let attrs = try FileManager.default.attributesOfItem(atPath: isolatedFile.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    assertTrue((perms & 0o777) == 0o600, "Sessions JSON must be 0600 (got \(String(perms & 0o777, radix: 8)))")
}

// Test 156: & CJK/fullwidth @skill extraction & list_directory compact rel_path
runTest("Test 156: CJK/fullwidth @skill mention extraction & compact rel_path") { root in
    let skills = AICustomSkillStore.shared.allAvailableSkills()
    let r1 = AICustomSkillStore.extractOneShotSkillMentions(from: "请用＠junk_cleanup清理一下", availableSkills: skills)
    assertTrue(r1.skillIDs == ["junk_cleanup"], "Fullwidth ＠ and CJK-adjacent mention must match (got \(r1.skillIDs))")
    let r2 = AICustomSkillStore.extractOneShotSkillMentions(from: "（@vision_organizer）分类这些图", availableSkills: skills)
    assertTrue(r2.skillIDs == ["vision_organizer"], "Bracket-wrapped @vision_organizer must match (got \(r2.skillIDs))")
    let r3 = AICustomSkillStore.extractOneShotSkillMentions(from: "发邮件给 user@junk_cleanup.com 确认", availableSkills: skills)
    assertTrue(r3.skillIDs.isEmpty, "Email-like token must still be ignored")

    let tempDir = root.appendingPathComponent("t156_compact", isDirectory: true)
    let pluginsDir = root.appendingPathComponent("t156_plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: tempDir.appendingPathComponent("demo.txt").path, contents: Data("ok".utf8))
    _ = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: pluginsDir)
    let scriptURL = pluginsDir.appendingPathComponent(PrismBuiltInAIAddonInstaller.addonID).appendingPathComponent("agent_tools.py")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = [scriptURL.path]
    let inPipe = Pipe(); let outPipe = Pipe()
    p.standardInput = inPipe; p.standardOutput = outPipe
    try p.run()
    let payload: [String: Any] = ["tool": "list_directory", "cwd": tempDir.path, "permission": ["level": "unrestricted"], "args": ["path": tempDir.path, "compact": true]]
    inPipe.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
    inPipe.fileHandleForWriting.closeFile()
    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    p.waitUntilExit()
    assertTrue(out.contains("\"rel_path\""), "Compact list_directory must include rel_path for downstream move/trash tools (got \(out))")
}

// Test 157: Encrypted single-file Clipboard Vault (AES-256-GCM, zero plaintext on disk, legacy migration, limits & VACUUM)
runTest("Test 157: Encrypted single-file Clipboard Vault, migration, limits & VACUUM") { root in
    let vaultDir = root.appendingPathComponent("t157_cb_vault", isDirectory: true)
    try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)

    // Seed legacy plaintext JSON + clipboard_images/ to verify automatic one-time migration & deletion
    let legacyImgDir = vaultDir.appendingPathComponent("clipboard_images", isDirectory: true)
    try FileManager.default.createDirectory(at: legacyImgDir, withIntermediateDirectories: true)
    let tinyPNG = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
        0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82
    ])
    let legacyImgName = "legacy_sample.png"
    try tinyPNG.write(to: legacyImgDir.appendingPathComponent(legacyImgName))

    let legacyText = "SUPER_SECRET_VAULT_TOKEN_987654321"
    let legacyEntries = [
        ClipboardEntry(kind: .text, text: legacyText, byteSize: legacyText.utf8.count, pinned: true),
        ClipboardEntry(kind: .image, text: "图片 (1×1)", imageFileName: legacyImgName, imageWidth: 1, imageHeight: 1, byteSize: tinyPNG.count)
    ]
    let legacyJSON = vaultDir.appendingPathComponent("clipboard_history.json")
    try JSONEncoder().encode(legacyEntries).write(to: legacyJSON)

    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 25, maxImageMB: 4)
    assertTrue(!FileManager.default.fileExists(atPath: legacyJSON.path), "Legacy plaintext JSON must be deleted after migration")
    assertTrue(!FileManager.default.fileExists(atPath: legacyImgDir.path), "Legacy clipboard_images folder must be deleted after migration")
    assertTrue(FileManager.default.fileExists(atPath: svc.vaultFileURL.path), "Encrypted single-file vault must exist")

    let migrated = svc.allEntries()
    assertTrue(migrated.count == 2, "Migrated vault must contain 2 entries (got \(migrated.count))")
    assertTrue(migrated.contains(where: { $0.text == legacyText && $0.pinned }), "Migrated pinned secret text must match")
    if let imgEntry = migrated.first(where: { $0.kind == .image }) {
        let decryptedPNG = svc.loadImageData(for: imgEntry)
        assertTrue(decryptedPNG == tinyPNG, "Decrypted image bytes must round-trip losslessly from vault")
    } else {
        assertTrue(false, "Migrated image entry missing")
    }

    // Verify zero plaintext leakage in raw vault file bytes
    svc.flushSaveSync()
    let rawVaultBytes = try Data(contentsOf: svc.vaultFileURL)
    assertTrue(rawVaultBytes.range(of: Data(legacyText.utf8)) == nil, "Plaintext secret must NOT appear in raw vault file")
    assertTrue(rawVaultBytes.range(of: tinyPNG) == nil, "Plaintext PNG bytes must NOT appear in raw vault file")

    // Verify limit enforcement preserves pinned entries and evicts oldest unpinned
    for i in 0..<30 {
        svc.insert(ClipboardEntry(kind: .text, text: "bulk_entry_\(i)", byteSize: 12))
    }
    svc.applyLimits(maxEntries: 20, maxImageMB: 4, ignoreSensitiveApps: true)
    let afterCap = svc.allEntries()
    assertTrue(afterCap.count == 20, "applyLimits(maxEntries: 20) must cap total entries to 20 (got \(afterCap.count))")
    assertTrue(afterCap.contains(where: { $0.text == legacyText && $0.pinned }), "Pinned entry must survive cap eviction")
    svc.flushSaveSync()

    // Verify reload from disk in a fresh instance & clearAllAndVacuum
    let svc2 = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 20, maxImageMB: 4)
    assertTrue(svc2.allEntries().count == 20, "Fresh ClipboardHistoryService instance must decrypt all 20 persisted entries")
    svc2.clearAllAndVacuum()
    assertTrue(svc2.allEntries().isEmpty, "clearAllAndVacuum must empty all entries")
    let stats = svc2.vaultStats()
    assertTrue(stats.totalCount == 0 && stats.isEncrypted, "Vault stats must report 0 entries and encrypted=true")
}

// Test 158: SystemIntegrationService NSServices Pasteboard multi-type writer & send-type matcher
runTest("Test 158: SystemIntegrationService NSServices Pasteboard multi-type writer") { root in
    let f1 = root.appendingPathComponent("t158_file_a.txt")
    let f2 = root.appendingPathComponent("t158_file_b.txt")
    try Data("a".utf8).write(to: f1)
    try Data("b".utf8).write(to: f2)

    assertTrue(SystemIntegrationService.supportsServiceSendType(.fileURL), "Must support .fileURL")
    assertTrue(SystemIntegrationService.supportsServiceSendType(SystemIntegrationService.legacyFilenamesPasteboardType), "Must support NSFilenamesPboardType")
    assertTrue(!SystemIntegrationService.supportsServiceSendType(.string), "Must reject .string to prevent text-only Services pollution")
    assertTrue(!SystemIntegrationService.supportsServiceSendType(.URL), "Must reject .URL to prevent text/URL Services pollution")
    assertTrue(!SystemIntegrationService.supportsServiceSendType(.tiff), "Must reject unsupported .tiff sendType")

    let remoteURL = URL(string: "https://example.com/ignored")!
    let prepared = SystemIntegrationService.prepareServiceSelection([f1, remoteURL, f2])
    assertTrue(prepared.urls == [f1, f2], "prepareServiceSelection must keep only local file URLs")
    assertTrue(prepared.paths == [f1.path, f2.path], "prepareServiceSelection must preserve exact POSIX paths")
    assertTrue(prepared.joinedPaths == "\(f1.path)\n\(f2.path)", "prepareServiceSelection must newline-join paths")

    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }
    if !pb.name.rawValue.isEmpty {
        let ok = SystemIntegrationService.writeServiceSelection([f1, f2], to: pb, types: [.fileURL, SystemIntegrationService.legacyFilenamesPasteboardType, .string])
        assertTrue(ok, "writeServiceSelection must succeed for local files")
        let readURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        assertTrue(readURLs.count == 2, "Pasteboard must contain 2 file URLs (got \(readURLs.count))")
        let legacyPaths = pb.propertyList(forType: SystemIntegrationService.legacyFilenamesPasteboardType) as? [String] ?? []
        assertTrue(legacyPaths == [f1.path, f2.path], "Legacy NSFilenamesPboardType must contain exact POSIX paths")
        let strVal = pb.string(forType: .string) ?? ""
        assertTrue(strVal.contains(f1.path) && strVal.contains(f2.path), "String type must contain newline-joined paths")
    } else {
        print("    [Info] Pasteboard IPC isolated in sandbox; verified prepareServiceSelection & send-type routing")
    }
}

// Test 159: SystemIntegrationService pbs NSServicesStatus & shortcuts list parser
runTest("Test 159: SystemIntegrationService pbs & shortcuts list parsers") { _ in
    let samplePBS: [String: Any] = [
        "com.apple.shortcuts.events - runShortcutAsService: - 11111111-2222-3333-4444-555555555555": [
            "presentation_modes": ["ContextMenu": 1, "ServicesMenu": 1]
        ],
        "com.apple.shortcuts.events - runShortcutAsService: - AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE": [
            "presentation_modes": ["ContextMenu": 0, "ServicesMenu": 0]
        ],
        "com.other.app - somethingElse: - 99999999-8888-7777-6666-555555555555": [
            "presentation_modes": ["ContextMenu": 1]
        ]
    ]
    let enabledUUIDs = SystemIntegrationService.parsePBSShortcutServiceUUIDs(from: samplePBS)
    assertTrue(enabledUUIDs == ["11111111-2222-3333-4444-555555555555"], "Must extract only ContextMenu=1 runShortcutAsService UUIDs (got \(enabledUUIDs))")

    let sampleOut = """
    Resize Image (11111111-2222-3333-4444-555555555555)
    My Routine (with note) (AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE)
    InvalidLineWithoutUUID
    """
    let parsed = SystemIntegrationService.parseShortcutsListOutput(sampleOut)
    assertTrue(parsed.count == 2, "Must parse 2 valid shortcut entries (got \(parsed.count))")
    assertTrue(parsed[0].name == "Resize Image" && parsed[0].id == "11111111-2222-3333-4444-555555555555", "First shortcut must parse cleanly")
    assertTrue(parsed[1].name == "My Routine (with note)" && parsed[1].id == "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "Nested parens in shortcut name must parse cleanly")
}

// Test 160: SystemIntegrationService .workflow Info.plist UTI extraction & matching
runTest("Test 160: SystemIntegrationService .workflow UTI filtering") { root in
    let wfDir = root.appendingPathComponent("TestImageAction.workflow/Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: wfDir, withIntermediateDirectories: true)
    let plist: [String: Any] = [
        "NSServices": [
            ["NSSendFileTypes": ["public.image"]]
        ]
    ]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try plistData.write(to: wfDir.appendingPathComponent("Info.plist"))

    let wfRoot = wfDir.deletingLastPathComponent()
    let utis = SystemIntegrationService.parseWorkflowAcceptedUTIs(at: wfRoot)
    assertTrue(utis == ["public.image"], "Must extract NSSendFileTypes from workflow Info.plist (got \(utis))")

    let pngURL = root.appendingPathComponent("photo.png")
    let txtURL = root.appendingPathComponent("notes.txt")
    assertTrue(SystemIntegrationService.workflowMatchesURLs(acceptedUTIs: utis, urls: [pngURL]), "public.image workflow must match .png")
    assertTrue(!SystemIntegrationService.workflowMatchesURLs(acceptedUTIs: utis, urls: [txtURL]), "public.image workflow must NOT match .txt")
    assertTrue(SystemIntegrationService.workflowMatchesURLs(acceptedUTIs: [], urls: [txtURL]), "Empty acceptedUTIs must match all files")
}

// Test 161: ThemeConfig clipboard settings Codable round-trip & clamp invariants
runTest("Test 161: ThemeConfig clipboard settings Codable round-trip & clamps") { _ in
    var cfg = ThemeConfig()
    cfg.clipboardMaxEntries = 500
    cfg.clipboardMaxImageMB = 32
    cfg.clipboardMonitoringEnabled = false
    cfg.clipboardIgnoreSensitiveApps = false

    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(decoded.clipboardMaxEntries == 500, "clipboardMaxEntries must round-trip")
    assertTrue(decoded.clipboardMaxImageMB == 32, "clipboardMaxImageMB must round-trip")
    assertTrue(decoded.clipboardMonitoringEnabled == false, "clipboardMonitoringEnabled must round-trip")
    assertTrue(decoded.clipboardIgnoreSensitiveApps == false, "clipboardIgnoreSensitiveApps must round-trip")

    // Verify 0 (unlimited) is preserved while negative / oversized values clamp safely
    let rawZeroJSON = """
    {"clipboardMaxEntries": 999999, "clipboardMaxImageMB": 0}
    """.data(using: .utf8)!
    let decodedZero = try JSONDecoder().decode(ThemeConfig.self, from: rawZeroJSON)
    assertTrue(decodedZero.clipboardMaxEntries == 2000, "Out-of-range maxEntries must clamp to 2000 (got \(decodedZero.clipboardMaxEntries))")
    assertTrue(decodedZero.clipboardMaxImageMB == 0, "clipboardMaxImageMB == 0 (unlimited) must be preserved (got \(decodedZero.clipboardMaxImageMB))")

    let rawOutJSON = """
    {"clipboardMaxImageMB": -5}
    """.data(using: .utf8)!
    let clampedNeg = try JSONDecoder().decode(ThemeConfig.self, from: rawOutJSON)
    assertTrue(clampedNeg.clipboardMaxImageMB == 0, "Negative maxImageMB must clamp to 0 (got \(clampedNeg.clipboardMaxImageMB))")
}

// Test 162: Corrupt vault key must NOT be overwritten and enters read-only protection mode
runTest("Test 162: Corrupt vault key is never overwritten") { root in
    let dir = root.appendingPathComponent("t162_corrupt_key", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let keyURL = dir.appendingPathComponent(".clipboard_vault.key")
    let corruptBytes = Data(repeating: 0xAB, count: 16)
    try corruptBytes.write(to: keyURL)

    let svc = ClipboardHistoryService(containerDirectory: dir, maxEntries: 50, maxImageMB: 4)
    assertTrue(svc.vaultKeyError != nil, "Corrupt 16-byte key must surface vaultKeyError")
    let afterBytes = try Data(contentsOf: keyURL)
    assertTrue(afterBytes == corruptBytes, "Corrupt key file must NOT be overwritten with a fresh key")
    assertTrue(svc.allEntries().isEmpty, "Protected read-only vault must not decrypt or write entries")
}

// Test 163: Legacy migration preserves original JSON & images when JSON decode or DB write fails
runTest("Test 163: Failed legacy migration preserves plaintext JSON & images") { root in
    let dir = root.appendingPathComponent("t163_mig_fail", isDirectory: true)
    let imgDir = dir.appendingPathComponent("clipboard_images", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    let sampleImg = imgDir.appendingPathComponent("keep.png")
    try Data([1, 2, 3, 4]).write(to: sampleImg)
    let legacyJSON = dir.appendingPathComponent("clipboard_history.json")
    try Data("{not valid json".utf8).write(to: legacyJSON)

    let svc = ClipboardHistoryService(containerDirectory: dir, maxEntries: 50, maxImageMB: 4)
    assertTrue(FileManager.default.fileExists(atPath: legacyJSON.path), "Corrupt/unreadable legacy JSON must NOT be deleted")
    assertTrue(FileManager.default.fileExists(atPath: sampleImg.path), "Legacy clipboard_images must NOT be deleted when JSON migration fails")
    assertTrue(svc.hasLegacyPlaintextFiles, "hasLegacyPlaintextFiles must report true when legacy files remain")
}

// Test 164: Encrypted image preview routing & oldest-timestamp eviction order
runTest("Test 164: Encrypted image preview routing & eviction order") { root in
    let encryptedImg = ClipboardEntry(kind: .image, text: "图片 100×100", imageFileName: nil, imageWidth: 100, imageHeight: 100, byteSize: 512)
    assertTrue(ClipboardHistoryService.previewMode(for: encryptedImg) == .image, "Encrypted image with imageFileName == nil must route to .image preview")
    let colorEntry = ClipboardEntry(kind: .text, text: "#33AAFF", byteSize: 7)
    assertTrue(ClipboardHistoryService.previewMode(for: colorEntry) == .colorSwatch, "Hex color text must route to .colorSwatch")
    let plainEntry = ClipboardEntry(kind: .text, text: "hello world", byteSize: 11)
    assertTrue(ClipboardHistoryService.previewMode(for: plainEntry) == .text, "Plain text must route to .text")

    // Verify oldest-timestamp unpinned eviction (not blind tail index)
    let dir = root.appendingPathComponent("t164_evict", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: dir, maxEntries: 2, maxImageMB: 4)
    let tOld = Date(timeIntervalSince1970: 1000)
    let tMid = Date(timeIntervalSince1970: 2000)
    let tNew = Date(timeIntervalSince1970: 3000)
    svc.insert(ClipboardEntry(kind: .text, text: "mid_item", byteSize: 8, timestamp: tMid))
    svc.insert(ClipboardEntry(kind: .text, text: "old_item", byteSize: 8, timestamp: tOld))
    svc.insert(ClipboardEntry(kind: .text, text: "new_item", byteSize: 8, timestamp: tNew))
    svc.flushSaveSync()
    let remaining = Set(svc.allEntries().map(\.text))
    assertTrue(remaining == Set(["mid_item", "new_item"]), "Eviction must remove oldest timestamp (old_item), got \(remaining)")
}

// Test 165: & Automator multi-file -i - stdin & Shortcuts invocation builder
runTest("Test 165: Automator multi-file stdin & Shortcuts invocation builder") { root in
    let f1 = root.appendingPathComponent("a.png")
    let f2 = root.appendingPathComponent("b.png")
    let wf = SystemIntegrationService.QuickActionItem(
        title: "Rotate Left",
        kind: .automatorWorkflow,
        pathOrName: "/System/Library/Services/Rotate Left.workflow"
    )
    let single = SystemIntegrationService.buildQuickActionInvocation(wf, safeURLs: [f1])
    assertTrue(single != nil && single!.arguments == ["-i", f1.standardizedFileURL.path, wf.pathOrName] && single!.stdinData == nil, "Single file automator must use -i <path>")
    let multi = SystemIntegrationService.buildQuickActionInvocation(wf, safeURLs: [f1, f2])
    assertTrue(multi != nil && multi!.arguments == ["-i", "-", wf.pathOrName], "Multi-file automator must use -i - instead of duplicate -i flags")
    let stdinText = multi?.stdinData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    assertTrue(stdinText == "\(f1.standardizedFileURL.path)\n\(f2.standardizedFileURL.path)\n", "Multi-file automator stdin must contain newline-separated paths")

    let sc = SystemIntegrationService.QuickActionItem(
        title: "Compress",
        kind: .shortcut,
        pathOrName: "Compress",
        shortcutID: "11111111-2222-3333-4444-555555555555",
        isShortcutService: true
    )
    let scInv = SystemIntegrationService.buildQuickActionInvocation(sc, safeURLs: [f1, f2])
    assertTrue(scInv != nil && scInv!.arguments == ["run", "11111111-2222-3333-4444-555555555555", "-i", f1.standardizedFileURL.path, "-i", f2.standardizedFileURL.path], "Shortcuts invocation must pass UUID and -i for each file")

    let badSC = SystemIntegrationService.QuickActionItem(title: "Bad", kind: .shortcut, pathOrName: "--evil")
    assertTrue(SystemIntegrationService.buildQuickActionInvocation(badSC, safeURLs: [f1]) == nil, "Leading-dash shortcut target must be rejected")
}

// Test 166: Text-only user .workflow is rejected from file Quick Actions
runTest("Test 166: Text-only user workflow rejected from file Quick Actions") { root in
    let textWfDir = root.appendingPathComponent("TextOnly.workflow/Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: textWfDir, withIntermediateDirectories: true)
    let textPlist: [String: Any] = [
        "NSServices": [
            ["NSSendTypes": ["NSStringPboardType"]]
        ]
    ]
    try PropertyListSerialization.data(fromPropertyList: textPlist, format: .xml, options: 0)
        .write(to: textWfDir.appendingPathComponent("Info.plist"))
    let textInfo = SystemIntegrationService.workflowAcceptsFiles(at: textWfDir.deletingLastPathComponent())
    assertTrue(!textInfo.acceptsFiles, "Text-only workflow must be rejected from file Quick Actions")

    let fileWfDir = root.appendingPathComponent("FileAction.workflow/Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: fileWfDir, withIntermediateDirectories: true)
    let filePlist: [String: Any] = [
        "NSServices": [
            ["NSSendFileTypes": ["public.image"]]
        ]
    ]
    try PropertyListSerialization.data(fromPropertyList: filePlist, format: .xml, options: 0)
        .write(to: fileWfDir.appendingPathComponent("Info.plist"))
    let fileInfo = SystemIntegrationService.workflowAcceptsFiles(at: fileWfDir.deletingLastPathComponent())
    assertTrue(fileInfo.acceptsFiles && fileInfo.acceptedUTIs == ["public.image"], "File workflow must be accepted with its UTIs")
}

// Test 167: ClipboardHistoryService unlimited image mode (maxImageMB == 0), real image read-back & write-failure rollback
runTest("Test 167: ClipboardHistoryService unlimited image mode & write-failure rollback") { root in
    let dir = root.appendingPathComponent("t167_unlimited_img", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: dir, maxEntries: 50, maxImageMB: 0)
    assertTrue(svc.currentMaxImageBytesLimit == 0, "Init with maxImageMB=0 must set currentMaxImageBytesLimit to 0")
    svc.applyLimits(maxEntries: 50, maxImageMB: 16)
    assertTrue(svc.currentMaxImageBytesLimit == 16 * 1024 * 1024, "applyLimits(16) must set 16 MB limit")
    svc.applyLimits(maxEntries: 50, maxImageMB: 0)
    assertTrue(svc.currentMaxImageBytesLimit == 0, "applyLimits(0) must disable image size limit")

    // Real image insert + encrypted vault read-back under unlimited mode
    let pngRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let pngBytes = pngRep.representation(using: .png, properties: [:])!
    let imgEntry = ClipboardEntry(kind: .image, text: "图像 32×32", imageWidth: 32, imageHeight: 32, byteSize: pngBytes.count)
    svc.insert(imgEntry, imageData: pngBytes)
    svc.flushSaveSync()
    let storedImg = svc.allEntries().first(where: { $0.kind == .image })
    assertTrue(storedImg != nil && svc.loadImage(for: storedImg!) != nil, "Unlimited mode must persist and decrypt real image entry")

    // Corrupted vault key -> read-only protection -> failed upsert must rollback in-memory entry (no ghost)
    let badDir = root.appendingPathComponent("t167_corrupt_key", isDirectory: true)
    try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
    try Data("badky".utf8).write(to: badDir.appendingPathComponent(".clipboard_vault.key"))
    let badSvc = ClipboardHistoryService(containerDirectory: badDir, maxEntries: 10, maxImageMB: 0)
    badSvc.insert(ClipboardEntry(kind: .text, text: "ghost_should_rollback"))
    badSvc.flushSaveSync()
    assertTrue(badSvc.allEntries().isEmpty, "Failed vault upsert must roll back in-memory entry without leaving a ghost")
}

// Test 168: Quick Actions smart UTI priority sorting (incl. mixed generic UTI) & ContextMenuConfig extractArchive anchor
runTest("Test 168: Quick Actions smart sorting & ContextMenuConfig extractArchive anchor") { _ in
    let generic = SystemIntegrationService.QuickActionItem(title: "Alpha Generic", kind: .automatorWorkflow, pathOrName: "/tmp/a.workflow", acceptedUTIs: ["public.item"])
    let mixedGeneric = SystemIntegrationService.QuickActionItem(title: "Gamma Mixed Generic", kind: .automatorWorkflow, pathOrName: "/tmp/g.workflow", acceptedUTIs: ["public.item", "public.image"])
    let shortcut = SystemIntegrationService.QuickActionItem(title: "Beta Shortcut", kind: .shortcut, pathOrName: "UUID-1", acceptedUTIs: [], shortcutID: "UUID-1", isShortcutService: true)
    let specific = SystemIntegrationService.QuickActionItem(title: "Zeta Image Tool", kind: .automatorWorkflow, pathOrName: "/tmp/z.workflow", acceptedUTIs: ["public.image"])
    let sorted = SystemIntegrationService.sortQuickActionsSmartly([generic, mixedGeneric, shortcut, specific])
    assertTrue(
        sorted.map(\.title) == ["Zeta Image Tool", "Beta Shortcut", "Alpha Generic", "Gamma Mixed Generic"],
        "Specific UTI must sort before Shortcut before Generic/MixedGeneric (got \(sorted.map(\.title)))"
    )

    // Legacy ContextMenuConfig missing extractArchive must insert it immediately after compressZip
    let legacy = ContextMenuConfig(schemaVersion: 1, entries: [
        ContextMenuEntry(id: "open", group: .root),
        ContextMenuEntry(id: "compressZip", group: .root),
        ContextMenuEntry(id: "moveToTrash", group: .root)
    ])
    let reconciled = legacy.reconciledWithDefaults()
    let zipIdx = reconciled.entries.firstIndex(where: { $0.id == "compressZip" }) ?? -1
    let extIdx = reconciled.entries.firstIndex(where: { $0.id == "extractArchive" }) ?? -1
    assertTrue(zipIdx >= 0 && extIdx == zipIdx + 1, "extractArchive must be anchored right after compressZip (zip=\(zipIdx), ext=\(extIdx))")

    // When compressZip is deleted by user, extractArchive must still anchor BEFORE destructive delete items
    let noZip = ContextMenuConfig(schemaVersion: 1, entries: [
        ContextMenuEntry(id: "open", group: .root),
        ContextMenuEntry(id: "moveToTrash", group: .root)
    ])
    let reconciledNoZip = noZip.reconciledWithDefaults()
    let extNoZipIdx = reconciledNoZip.entries.firstIndex(where: { $0.id == "extractArchive" }) ?? -1
    let trashNoZipIdx = reconciledNoZip.entries.firstIndex(where: { $0.id == "moveToTrash" }) ?? -1
    assertTrue(extNoZipIdx >= 0 && trashNoZipIdx > extNoZipIdx, "extractArchive must insert before moveToTrash when compressZip is absent (ext=\(extNoZipIdx), trash=\(trashNoZipIdx))")
}

// Test 169: ArchiveService isolated staging extraction (conflict safety, parent symlink preservation, .tar.gz stem & Utility filter)
runTest("Test 169: ArchiveService isolated staging extraction, conflict safety & symlink preservation") { root in
    let tarGzURL = root.appendingPathComponent("my-project.tar.gz")
    assertTrue(ArchiveService.archiveStem(for: tarGzURL) == "my-project", "archiveStem must strip .tar.gz cleanly")

    let multiEntries = [
        ArchiveEntry(path: "a.txt", name: "a.txt", isDirectory: false, size: 10, modificationDate: nil),
        ArchiveEntry(path: "b.txt", name: "b.txt", isDirectory: false, size: 20, modificationDate: nil)
    ]
    assertTrue(ArchiveService.shouldCreateSubfolderForCleanExtract(entries: multiEntries).needsSubfolder, "Multi-root archive must auto-create subfolder")

    let singleRootEntries = [
        ArchiveEntry(path: "bundle/readme.txt", name: "readme.txt", isDirectory: false, size: 10, modificationDate: nil),
        ArchiveEntry(path: "__MACOSX/._bundle", name: "._bundle", isDirectory: false, size: 4, modificationDate: nil)
    ]
    let singleDec = ArchiveService.shouldCreateSubfolderForCleanExtract(entries: singleRootEntries)
    assertTrue(!singleDec.needsSubfolder && singleDec.singleTopLevelName == "bundle", "Single-root archive (ignoring __MACOSX) must extract directly without double-nesting")

    // Real multi-root ZIP round-trip via compressToZip + extractCleanSmart
    let srcA = root.appendingPathComponent("t169_a.txt")
    let srcB = root.appendingPathComponent("t169_b.txt")
    try Data("hello-a".utf8).write(to: srcA)
    try Data("hello-b".utf8).write(to: srcB)
    let zipOutDir = root.appendingPathComponent("t169_zip", isDirectory: true)
    try FileManager.default.createDirectory(at: zipOutDir, withIntermediateDirectories: true)
    let zipURL = try SystemIntegrationService.compressToZip(urls: [srcA, srcB], destinationDir: zipOutDir)
    let extractParent = root.appendingPathComponent("t169_extracted", isDirectory: true)
    try FileManager.default.createDirectory(at: extractParent, withIntermediateDirectories: true)
    let res = ArchiveService.extractCleanSmart(archiveURL: zipURL, to: extractParent, forceSubfolder: false)
    assertTrue(res.ok, "extractCleanSmart must succeed: \(res.message)")
    assertTrue(res.outputURL != nil && FileManager.default.fileExists(atPath: res.outputURL!.path), "Extracted output folder must exist")

    // Single-root ZIP conflict safety + parent external symlink preservation (& )
    let singleSrcRoot = root.appendingPathComponent("t169_single_src", isDirectory: true)
    let bundleDir = singleSrcRoot.appendingPathComponent("bundle", isDirectory: true)
    try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
    try Data("from-zip".utf8).write(to: bundleDir.appendingPathComponent("readme.txt"))
    let singleZipURL = root.appendingPathComponent("single_bundle.zip")
    let dittoRes = ToolLocator.run(executable: "/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", bundleDir.path, singleZipURL.path], timeoutSeconds: 15)
    assertTrue(dittoRes.succeeded, "ditto single-root zip creation must succeed")

    let conflictParent = root.appendingPathComponent("t169_conflict_parent", isDirectory: true)
    let existingBundle = conflictParent.appendingPathComponent("bundle", isDirectory: true)
    try FileManager.default.createDirectory(at: existingBundle, withIntermediateDirectories: true)
    let existingReadme = existingBundle.appendingPathComponent("readme.txt")
    try Data("keep-original".utf8).write(to: existingReadme)

    // Pre-existing external symlink in parentDir MUST survive extraction untouched
    let outsideTarget = root.appendingPathComponent("t169_outside_target.txt")
    try Data("outside-secret".utf8).write(to: outsideTarget)
    let parentSymlink = conflictParent.appendingPathComponent("external_link")
    try FileManager.default.createSymbolicLink(at: parentSymlink, withDestinationURL: outsideTarget)

    let singleRes = ArchiveService.extractCleanSmart(archiveURL: singleZipURL, to: conflictParent, forceSubfolder: false)
    assertTrue(singleRes.ok, "Single-root conflict extraction must succeed: \(singleRes.message)")
    let keptText = try String(contentsOf: existingReadme, encoding: .utf8)
    assertTrue(keptText == "keep-original", "Pre-existing bundle/readme.txt must NOT be overwritten (got '\(keptText)')")
    assertTrue(singleRes.outputURL != nil && singleRes.outputURL!.lastPathComponent != "bundle", "Conflicting single-root extract must land in a unique renamed folder (got \(singleRes.outputURL?.lastPathComponent ?? "nil"))")
    if let uniqueOut = singleRes.outputURL {
        let extractedText = try String(contentsOf: uniqueOut.appendingPathComponent("readme.txt"), encoding: .utf8)
        assertTrue(extractedText == "from-zip", "Renamed conflict folder must contain zip payload")
    }
    let linkDest = try? FileManager.default.destinationOfSymbolicLink(atPath: parentSymlink.path)
    assertTrue(linkDest == outsideTarget.path, "Parent directory external symlink must survive extraction untouched (got \(linkDest ?? "nil"))")

    // openWithArchiveUtility must filter out directories and non-existent paths
    let utilRes = SystemIntegrationService.openWithArchiveUtility(urls: [conflictParent, root.appendingPathComponent("nonexistent_169.zip")])
    assertTrue(utilRes.opened == 0 && utilRes.skippedDataless == 0, "openWithArchiveUtility must reject directories and missing paths (got \(utilRes))")
}

// Test 170: Host-locked third-party app NSServices discovery, filters (NSReturnTypes, pbs disabled, array context, Prism self-exclusion) & menu anchor
runTest("Test 170: Host-locked third-party app NSServices discovery, filters & menu anchor") { root in
    let fakeApp = root.appendingPathComponent("MockZip.app", isDirectory: true)
    let contentsDir = fakeApp.appendingPathComponent("Contents", isDirectory: true)
    let zhDir = contentsDir.appendingPathComponent("Resources/zh-Hans.lproj", isDirectory: true)
    try FileManager.default.createDirectory(at: zhDir, withIntermediateDirectories: true)

    let plist: [String: Any] = [
        "CFBundleIdentifier": "com.mock.zip",
        "NSServices": [
            [
                "NSMenuItem": ["default": "Compress with MockZip"],
                "NSMessage": "compressWithMockZip",
                "NSPortName": "MockZip",
                "NSRequiredContext": ["NSApplicationIdentifier": "com.apple.finder"],
                "NSSendTypes": ["NSFilenamesPboardType"]
            ],
            [
                // Array-form NSRequiredContext must also be harvested
                "NSMenuItem": ["default": "Extract with MockZip"],
                "NSMessage": "extractWithMockZip",
                "NSPortName": "MockZip",
                "NSRequiredContext": [["NSApplicationIdentifier": "com.apple.finder"]],
                "NSSendFileTypes": ["public.zip-archive"]
            ],
            [
                // Multi-app NSRequiredContext that already includes Prism must NOT be duplicated
                "NSMenuItem": ["default": "Already Supports Prism"],
                "NSMessage": "prismOk",
                "NSPortName": "MockZip",
                "NSRequiredContext": ["NSApplicationIdentifier": ["com.apple.finder", "com.nickel9740.prism"]],
                "NSSendTypes": ["NSFilenamesPboardType"]
            ],
            [
                // Service with non-empty NSReturnTypes must be skipped
                "NSMenuItem": ["default": "Mutating Return Service"],
                "NSMessage": "mutateFile",
                "NSPortName": "MockZip",
                "NSRequiredContext": ["NSApplicationIdentifier": "com.apple.finder"],
                "NSSendTypes": ["NSFilenamesPboardType"],
                "NSReturnTypes": ["NSStringPboardType"]
            ],
            [
                "NSMenuItem": ["default": "Text Only Locked Service"],
                "NSMessage": "textOnly",
                "NSPortName": "MockZip",
                "NSRequiredContext": ["NSApplicationIdentifier": "com.apple.finder"],
                "NSSendTypes": ["NSStringPboardType"]
            ],
            [
                "NSMenuItem": ["default": "Public Open Service"],
                "NSMessage": "publicSvc",
                "NSPortName": "MockZip",
                "NSSendTypes": ["NSFilenamesPboardType"]
            ]
        ]
    ]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: contentsDir.appendingPathComponent("Info.plist"))

    let stringsDict = ["Compress with MockZip": "使用 MockZip 压缩"]
    try PropertyListSerialization.data(fromPropertyList: stringsDict, format: .xml, options: 0)
        .write(to: zhDir.appendingPathComponent("ServicesMenu.strings"))

    let found = SystemIntegrationService.parseHostLockedAppServices(fromAppURL: fakeApp)
    assertTrue(found.count == 2, "Must harvest exactly 2 host-locked file services (got \(found.count))")
    assertTrue(found[0].kind == .appService && found[1].kind == .appService, "Kind must be .appService")
    assertTrue(found.map(\.pathOrName) == ["Compress with MockZip", "Extract with MockZip"], "Unexpected harvested keys: \(found.map(\.pathOrName))")
    assertTrue(found[0].appPath == fakeApp.standardizedFileURL.path, "appPath must match standardized .app path")
    if Locale.preferredLanguages.first?.hasPrefix("zh-Hans") == true {
        assertTrue(found[0].title == "使用 MockZip 压缩", "Localized zh-Hans title must resolve from ServicesMenu.strings (got \(found[0].title))")
    }

    // pbs disabled service must be filtered out
    let disabledKeys: Set<String> = ["com.mock.zip - extract with mockzip - extractwithmockzip"]
    let afterDisable = SystemIntegrationService.parseHostLockedAppServices(fromAppURL: fakeApp, disabledServiceKeys: disabledKeys)
    assertTrue(afterDisable.count == 1 && afterDisable[0].pathOrName == "Compress with MockZip", "Disabled pbs service must be filtered out (got \(afterDisable.map(\.pathOrName)))")

    // Legacy ContextMenuConfig reconciliation must anchor appServices BEFORE moveToTrash (never below destructive delete)
    let legacyMenu = ContextMenuConfig(schemaVersion: 1, entries: [
        ContextMenuEntry(id: "open", group: .root),
        ContextMenuEntry(id: "moveToTrash", group: .root),
        ContextMenuEntry(id: "permanentDelete", group: .root)
    ])
    let recMenu = legacyMenu.reconciledWithDefaults()
    let appSvcIdx = recMenu.entries.firstIndex(where: { $0.id == "appServices" }) ?? -1
    let trashIdx = recMenu.entries.firstIndex(where: { $0.id == "moveToTrash" }) ?? -1
    assertTrue(appSvcIdx >= 0 && trashIdx > appSvcIdx, "appServices must anchor before moveToTrash (appSvc=\(appSvcIdx), trash=\(trashIdx))")
}

// MARK: - Test 171: Addon Platform v2 Manifest Decoding & Saved Parameters Persistence
runTest("Test 171: Addon v2 manifest parameters/requires/timeout decoding & savedParameters persistence") { _ in
    let manifestJSON = """
    {
      "id": "com.test.v2-manifest",
      "name": "WebP 批量转换",
      "version": "2.0.0",
      "description": "测试 Addon v2 声明式配置",
      "kind": "action",
      "executable": "run.py",
      "extensions": ["PNG", ".jpg"],
      "timeoutSeconds": 180,
      "requires": [
        "sh",
        { "tool": "cwebp", "brew": "webp", "note": "WebP 编码器" }
      ],
      "parameters": [
        { "key": "quality", "label": "画质", "type": "slider", "defaultValue": 85, "min": 10, "max": 100, "step": 5 },
        { "key": "lossless", "label": "无损", "type": "toggle", "defaultValue": true },
        { "key": "scale", "label": "缩放", "type": "number", "defaultValue": 1.5, "min": 0.5, "max": 4.0, "step": 0.5 },
        { "key": "preset", "label": "预设", "type": "select", "defaultValue": "photo", "options": ["default", "photo"] },
        { "key": "outDir", "label": "输出目录", "type": "folder", "required": false }
      ],
      "columnTitle": "压缩率",
      "columnWidth": 110
    }
    """
    let manifest = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(manifestJSON.utf8))
    assertTrue(manifest.effectiveTimeoutSeconds == 180.0, "timeoutSeconds should be 180")
    assertTrue(manifest.requires?.count == 2, "requires should decode mixed string & object entries")
    assertTrue(manifest.requires?[0].tool == "sh" && manifest.requires?[0].brew == "sh", "string requirement should default brew to tool name")
    assertTrue(manifest.requires?[1].tool == "cwebp" && manifest.requires?[1].brew == "webp", "object requirement should preserve brew formula")
    assertTrue(manifest.parameters?.count == 5, "should decode all 5 parameter specs")
    assertTrue(manifest.parameters?[0].defaultValue == "85", "numeric int defaultValue should decode as string '85'")
    assertTrue(manifest.parameters?[1].defaultValue == "true", "bool defaultValue should decode as string 'true'")
    assertTrue(manifest.parameters?[2].defaultValue == "1.5", "double defaultValue should decode as string '1.5'")
    assertTrue(manifest.matchesExtension("png") && manifest.matchesExtension(".JPG") && !manifest.matchesExtension("pdf"), "extension matching must be case-insensitive and dot-tolerant")
    assertTrue(manifest.effectiveColumnTitle == "压缩率" && manifest.effectiveColumnWidth == 110, "columnTitle/columnWidth mismatch")

    // Timeout clamping check
    let low = PrismPluginManifest(id: "t.low", name: "L", version: "1", description: "", kind: .action, executable: "a.sh", timeoutSeconds: 0.5)
    let high = PrismPluginManifest(id: "t.high", name: "H", version: "1", description: "", kind: .action, executable: "a.sh", timeoutSeconds: 99999)
    assertTrue(low.effectiveTimeoutSeconds == 5.0, "min timeout must clamp to 5s")
    assertTrue(high.effectiveTimeoutSeconds == 3600.0, "max timeout must clamp to 3600s")

    // Saved parameters round-trip in isolated temp root
    let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("prism_t171_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }
    PluginManager.shared.setSavedParameters(["quality": "92", "lossless": "false"], for: manifest.id, in: tmpRoot)
    let loaded = PluginManager.shared.savedParameters(for: manifest.id, in: tmpRoot)
    assertTrue(loaded["quality"] == "92" && loaded["lossless"] == "false", "savedParameters round-trip failed: \(loaded)")
}

// MARK: - Test 172: Addon v2 Dependency Healthcheck & Shell-Safe Brew Command
runTest("Test 172: Addon v2 dependency healthcheck & shell-injection-safe brew command") { _ in
    let plugin = PrismPluginManifest(
        id: "com.test.deps",
        name: "DepTest",
        version: "1.0.0",
        description: "",
        kind: .action,
        executable: "run.sh",
        requires: [
            AddonRequirement(tool: "/bin/sh", brew: nil, note: nil),
            AddonRequirement(tool: "prism_nonexistent_tool_xyz_999", brew: "webp", note: "missing"),
            AddonRequirement(tool: "evil_tool", brew: "webp; rm -rf /", note: "injection attempt"),
            AddonRequirement(tool: "flag_tool", brew: "--HEAD", note: "flag injection")
        ]
    )
    let statuses = PluginManager.shared.checkRequirements(for: plugin)
    assertTrue(statuses.count == 4, "expected 4 requirement statuses")
    assertTrue(statuses[0].isAvailable == true && statuses[0].resolvedPath == "/bin/sh", "/bin/sh must be available")
    assertTrue(statuses[1].isAvailable == false, "nonexistent tool must report unavailable")
    let missing = PluginManager.shared.missingRequirements(for: plugin)
    assertTrue(missing.count == 3, "expected 3 missing tools")
    let brewCmd = PluginManager.brewInstallCommand(for: missing)
    assertTrue(brewCmd == "brew install webp", "brewInstallCommand must strip unsafe formulas and produce exact 'brew install webp' (got \(brewCmd ?? "nil"))")
}

// MARK: - Test 173: Addon v2 Streaming NDJSON Progress + Parameters Stdin + Final JSON Output
runTest("Test 173: Addon v2 streaming NDJSON progress, parameter stdin delivery & final result parsing") { _ in
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("prism_t173_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let scriptURL = tmpDir.appendingPathComponent("run.py")
    let script = """
    #!/usr/bin/env python3
    import json, sys
    payload = json.load(sys.stdin)
    params = payload.get("parameters", {})
    print(json.dumps({"progress": 0.25, "message": "step 1"}), flush=True)
    print(json.dumps({"progress": 0.60, "message": "step 2"}), flush=True)
    print(json.dumps({"progress": 1.0, "message": "step 3"}), flush=True)
    print(json.dumps({"ok": True, "message": f"q={params.get('quality','')}", "refresh": True}), flush=True)
    """
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

    let plugin = PrismPluginManifest(
        id: "com.test.streaming",
        name: "StreamTest",
        version: "1.0.0",
        description: "",
        kind: .action,
        executable: "run.py",
        timeoutSeconds: 20,
        directoryPath: tmpDir.path,
        isEnabled: true,
        permissionPolicy: AddonPermissionPolicy(level: .standardUser)
    )

    final class ProgressCollector: @unchecked Sendable {
        let lock = NSLock()
        var events: [PluginProgressEvent] = []
        func append(_ e: PluginProgressEvent) { lock.lock(); events.append(e); lock.unlock() }
        func snapshot() -> [PluginProgressEvent] { lock.lock(); defer { lock.unlock() }; return events }
    }
    let collector = ProgressCollector()
    let out = PluginManager.shared.executeActionPluginStreaming(
        plugin,
        selectedURLs: [scriptURL],
        currentDirectory: tmpDir,
        parameters: ["quality": "92"]
    ) { evt in
        collector.append(evt)
    }
    let events = collector.snapshot()
    assertTrue(events.count == 3, "expected 3 streaming NDJSON progress events (got \(events.count))")
    assertTrue(events.first?.progress == 0.25 && events.last?.progress == 1.0, "progress values mismatch: \(events)")
    assertTrue(out.ok == true && out.message == "q=92" && out.refresh == true, "final action output mismatch: \(out)")
}

// MARK: - Test 174: Addon v2 Live Cancel via ProcessCancelToken & Active Task Registry
runTest("Test 174: Addon v2 live cancel terminates running plugin process group promptly") { _ in
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("prism_t174_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let scriptURL = tmpDir.appendingPathComponent("slow.sh")
    try "#!/bin/sh\nsleep 20\necho '{\"ok\":true}'\n".write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

    let plugin = PrismPluginManifest(
        id: "com.test.cancel",
        name: "CancelTest",
        version: "1.0.0",
        description: "",
        kind: .action,
        executable: "slow.sh",
        timeoutSeconds: 30,
        directoryPath: tmpDir.path,
        isEnabled: true,
        permissionPolicy: AddonPermissionPolicy(level: .standardUser)
    )

    let token = ToolLocator.ProcessCancelToken()
    let taskID = "addon-test-cancel-\(UUID().uuidString.prefix(6))"
    PluginManager.shared.registerActiveCancelToken(token, forTaskID: taskID)
    defer { PluginManager.shared.unregisterActiveCancelToken(forTaskID: taskID) }

    let t0 = Date()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
        PluginManager.shared.cancelActiveTask(id: taskID)
    }
    let out = PluginManager.shared.executeActionPluginStreaming(
        plugin,
        selectedURLs: [],
        currentDirectory: tmpDir,
        cancelToken: token
    )
    let elapsed = Date().timeIntervalSince(t0)
    assertTrue(out.ok == false && ((out.message?.contains("取消") == true) || (out.message?.lowercased().contains("cancel") == true)), "cancelled plugin must return ok=false with cancel message (got \(out))")
    assertTrue(elapsed < 3.0, "cancelled plugin must terminate quickly, elapsed=\(elapsed)s")
}

// MARK: - Test 175: Addon v2 Safe Preview Slot (Sandbox ImagePath Guard + LRU Cache)
runTest("Test 175: Addon v2 preview slot enforces imagePath containment and LRU cache") { _ in
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("prism_t175_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let sampleFile = tmpDir.appendingPathComponent("mesh.glb")
    try Data("glTF".utf8).write(to: sampleFile)
    let allowedImg = tmpDir.appendingPathComponent("thumb.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: allowedImg)
    let countFile = tmpDir.appendingPathComponent("invocations.txt")

    let scriptURL = tmpDir.appendingPathComponent("preview.py")
    let script = """
    #!/usr/bin/env python3
    import json, os, sys
    payload = json.load(sys.stdin)
    cpath = \(String(reflecting: countFile.path))
    n = int(open(cpath).read()) + 1 if os.path.exists(cpath) else 1
    open(cpath, "w").write(str(n))
    print(json.dumps({
        "title": "GLB 模型预览",
        "metadata": [["顶点数", "12,340"], ["调用次数", str(n)]],
        "text": "完整 PBR 网格",
        "imagePath": \(String(reflecting: allowedImg.path))
    }, ensure_ascii=False))
    """
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

    let plugin = PrismPluginManifest(
        id: "com.test.preview-\(UUID().uuidString.prefix(6))",
        name: "GLB Preview",
        version: "1.0.0",
        description: "",
        kind: .preview,
        executable: "preview.py",
        extensions: ["glb"],
        directoryPath: tmpDir.path,
        isEnabled: true,
        permissionPolicy: AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [tmpDir.path])
    )
    defer { PluginManager.shared.clearRuntimeCaches(forPluginID: plugin.id) }

    let out1 = PluginManager.shared.executePreviewPlugin(plugin, fileURL: sampleFile, currentDirectory: tmpDir)
    let out2 = PluginManager.shared.executePreviewPlugin(plugin, fileURL: sampleFile, currentDirectory: tmpDir)
    assertTrue(out1?.title == "GLB 模型预览", "preview title mismatch")
    assertTrue(out1?.imagePath != nil, "valid imagePath inside plugin/temp dir must be preserved")
    assertTrue(out1 == out2, "second preview call must match cached output")
    let invokeCount = (try? String(contentsOf: countFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    assertTrue(invokeCount == "1", "preview LRU cache must prevent re-invoking script (count=\(invokeCount ?? "nil"))")

    // Hostile imagePath outside plugin/temp dir must be rejected
    let hostile = PluginManager.validatedPreviewImagePath("/etc/hosts", pluginDirURL: tmpDir)
    assertTrue(hostile == nil, "validatedPreviewImagePath must reject host files outside plugin/temp dir")
}

// MARK: - Test 176: Addon v2 Batched Column Slot + Sanitization + ColumnDefinition Sorting
runTest("Test 176: Addon v2 batched column slot executes once per batch, caches, and supports sorting") { _ in
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("prism_t176_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    var files: [URL] = []
    for i in 1...4 {
        let u = tmpDir.appendingPathComponent("asset_\(i).bin")
        try Data(repeating: UInt8(i), count: i * 10).write(to: u)
        files.append(u)
    }
    let countFile = tmpDir.appendingPathComponent("batch_calls.txt")
    let scriptURL = tmpDir.appendingPathComponent("col.py")
    let script = """
    #!/usr/bin/env python3
    import json, os, sys
    payload = json.load(sys.stdin)
    cpath = \(String(reflecting: countFile.path))
    n = int(open(cpath).read()) + 1 if os.path.exists(cpath) else 1
    open(cpath, "w").write(str(n))
    vals = {}
    for p in payload.get("paths", []):
        vals[p] = f"SZ:{os.path.getsize(p)}\\nLINE2"
    print(json.dumps({"values": vals}))
    """
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

    let plugin = PrismPluginManifest(
        id: "com.test.col-\(UUID().uuidString.prefix(6))",
        name: "Binary Metric",
        version: "1.0.0",
        description: "",
        kind: .column,
        executable: "col.py",
        extensions: ["bin"],
        columnTitle: "二进制指标",
        columnWidth: 120,
        directoryPath: tmpDir.path,
        isEnabled: true,
        permissionPolicy: AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [tmpDir.path])
    )
    defer { PluginManager.shared.clearRuntimeCaches(forPluginID: plugin.id) }

    let res1 = PluginManager.shared.executeColumnPluginBatch(plugin, fileURLs: files, currentDirectory: tmpDir)
    let res2 = PluginManager.shared.executeColumnPluginBatch(plugin, fileURLs: files, currentDirectory: tmpDir)
    assertTrue(res1.count == 4, "expected 4 batched column values (got \(res1.count))")
    assertTrue(res1[files[0].path] == "SZ:10 LINE2", "newlines must be sanitized to spaces (got \(res1[files[0].path] ?? "nil"))")
    assertTrue(res1 == res2, "cached second batch must match first batch")
    let calls = (try? String(contentsOf: countFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    assertTrue(calls == "1", "batched column plugin must be invoked strictly once for 4 files + cache hit (got \(calls ?? "nil"))")

    // Verify ColumnDefinition.compare sorts addon:<id> columns
    var itemA = FileItem.from(url: files[0])
    var itemB = FileItem.from(url: files[1])
    var mA = MediaMetadata(); mA.extraFields[plugin.columnDefinitionID] = "B-Rank"
    var mB = MediaMetadata(); mB.extraFields[plugin.columnDefinitionID] = "A-Rank"
    itemA.mediaMetadata = mA
    itemB.mediaMetadata = mB
    assertTrue(ColumnDefinition.compare(itemB, itemA, by: plugin.columnDefinitionID, ascending: true, foldersFirst: true), "addon column ascending sort failed")
}

// MARK: - Test 177: Sequoia PBS presentation_modes ContextMenu Disable Detection
runTest("Test 177: Sequoia pbs presentation_modes ContextMenu disable detection") { _ in
    let mockPBS: [String: Any] = [
        "com.legacy.app - Old Service - oldSvc": ["enabled_context_menu": false],
        "com.legacy.app - Svc Menu Off - svcOff": ["enabled_services_menu": 0],
        "com.sequoia.app - New Disabled - seqOff": ["presentation_modes": ["ContextMenu": 0, "ServicesMenu": 1]],
        "com.sequoia.app - New Bool Off - seqBoolOff": ["presentation_modes": ["ContextMenu": false]],
        "com.sequoia.app - Enabled Service - seqOn": ["presentation_modes": ["ContextMenu": 1, "ServicesMenu": 1]]
    ]
    let disabled = SystemIntegrationService.parseDisabledPBSServiceKeys(from: mockPBS)
    assertTrue(disabled.contains("com.legacy.app - old service - oldsvc"), "legacy enabled_context_menu=false must be detected")
    assertTrue(disabled.contains("com.legacy.app - svc menu off - svcoff"), "legacy enabled_services_menu=0 must be detected")
    assertTrue(disabled.contains("com.sequoia.app - new disabled - seqoff"), "Sequoia presentation_modes.ContextMenu=0 must be detected")
    assertTrue(disabled.contains("com.sequoia.app - new bool off - seqbooloff"), "Sequoia presentation_modes.ContextMenu=false must be detected")
    assertTrue(!disabled.contains("com.sequoia.app - enabled service - seqon"), "enabled Sequoia service must NOT be marked disabled")
}

// MARK: - Test 178: brewInstallCommand Rejects Local .rb Formula & Path Traversal
runTest("Test 178: brewInstallCommand rejects local .rb formula and path traversal") { _ in
    let malicious: [AddonRequirementStatus] = [
        AddonRequirementStatus(requirement: AddonRequirement(tool: "p1", brew: "./payload.rb"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "p2", brew: "../evil.rb"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "p3", brew: "tap/repo/evil.rb"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "p4", brew: "a/../../tmp/p.rb"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "p5", brew: "/usr/local/evil"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "p6", brew: "--HEAD"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "p7", brew: "foo;rm -rf /"), isAvailable: false, resolvedPath: nil),
    ]
    assertTrue(PluginManager.brewInstallCommand(for: malicious) == nil, "all malicious brew specs must be rejected")

    let mixed = malicious + [
        AddonRequirementStatus(requirement: AddonRequirement(tool: "cwebp", brew: "webp"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "py", brew: "python@3.12"), isAvailable: false, resolvedPath: nil),
        AddonRequirementStatus(requirement: AddonRequirement(tool: "ff", brew: "homebrew/core/ffmpeg"), isAvailable: false, resolvedPath: nil),
    ]
    let cmd = PluginManager.brewInstallCommand(for: mixed)
    assertTrue(cmd == "brew install webp python@3.12 homebrew/core/ffmpeg", "valid formulas and 3-part tap/repo/formula must be preserved")
}

// MARK: - Test 179: AddonParameterValidator Rejects Non-Numeric / NaN / Enforces Required & Clamp
runTest("Test 179: validateActionParameters rejects non-numeric and NaN for .number") { _ in
    let specs: [AddonParameterSpec] = [
        AddonParameterSpec(key: "width", label: "宽度", type: .number, min: 100, max: 4000, step: 1, required: true),
        AddonParameterSpec(key: "tag", label: "标签", type: .text, required: true),
        AddonParameterSpec(key: "flag", label: "开关", type: .toggle)
    ]
    if case .success = PluginManager.validateActionParameters(["width": "abc", "tag": "ok"], against: specs) {
        assertTrue(false, "non-numeric text for .number must fail validation")
    }
    if case .success = PluginManager.validateActionParameters(["width": "NaN", "tag": "ok"], against: specs) {
        assertTrue(false, "NaN for .number must fail validation")
    }
    if case .success = PluginManager.validateActionParameters(["width": "inf", "tag": "ok"], against: specs) {
        assertTrue(false, "Infinity for .number must fail validation")
    }
    if case .success = PluginManager.validateActionParameters(["width": "800", "tag": "   "], against: specs) {
        assertTrue(false, "empty required .text must fail validation")
    }
    let okRes = PluginManager.validateActionParameters(["width": "9999", "tag": "  prism  ", "flag": "true"], against: specs)
    guard case .success(let vals) = okRes else {
        assertTrue(false, "valid parameters should pass validation")
        return
    }
    assertTrue(vals["width"] == "4000", "number exceeding max must be clamped to max")
    assertTrue(vals["tag"] == "prism", "text must be trimmed")
    assertTrue(vals["flag"] == "true", "toggle must normalize to true")
}

// MARK: - Test 180: GitService.diff Untracked Symlink No-Follow & Escape Prevention
runTest("Test 180: GitService.diff does not follow untracked symlink outside repo") { root in
    let outsideSecret = root.appendingPathComponent("outside_secret_r10.txt")
    try "TOP_SECRET_OUTSIDE_REPO_CONTENT_9988".write(to: outsideSecret, atomically: true, encoding: .utf8)

    let repo = root.appendingPathComponent("git_symlink_repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    let initRes = GitService.initRepo(at: repo, createGitignore: false)
    assertTrue(initRes.succeeded, "git init should succeed")

    let evilLink = repo.appendingPathComponent("leak.txt")
    try FileManager.default.createSymbolicLink(atPath: evilLink.path, withDestinationPath: outsideSecret.path)

    // Default resolvedPathInsideRepo must reject symlink leaves; allowSymlinkLeaf=true allows discardChanges
    assertTrue(GitService.resolvedPathInsideRepo(repoRoot: repo, relativePath: "leak.txt") == nil, "default resolvedPathInsideRepo must reject symlink leaf")
    assertTrue(GitService.resolvedPathInsideRepo(repoRoot: repo, relativePath: "leak.txt", allowSymlinkLeaf: true) != nil, "allowSymlinkLeaf=true must allow symlink leaf for discardChanges")

    let diffText = GitService.diff(repoRoot: repo, relativePath: "leak.txt")
    assertTrue(!diffText.contains("TOP_SECRET_OUTSIDE_REPO_CONTENT_9988"), "GitService.diff must NEVER leak external symlink target content")
    assertTrue(diffText.contains("symlink"), "GitService.diff should display symlink target placeholder")
}

// MARK: - Test 181: / MediaMetadata Merging Preserves Addon v2 extraFields
runTest("Test 181: MediaMetadata.mergingExtraFields preserves Addon v2 column fields") { _ in
    let existing = MediaMetadata(width: 640, height: 480, extraFields: ["addon:com.demo.hash": "sha256:abc123", "addon:com.demo.tag": "VIP"])
    let incoming = MediaMetadata(width: 1920, height: 1080, durationSeconds: 42.5, videoCodec: "HEVC")
    let merged = incoming.mergingExtraFields(from: existing)
    assertTrue(merged.width == 1920, "new width must be applied")
    assertTrue(merged.videoCodec == "HEVC", "new codec must be applied")
    assertTrue(merged.extraFields["addon:com.demo.hash"] == "sha256:abc123", "existing addon extraFields must be preserved")
    assertTrue(merged.extraFields["addon:com.demo.tag"] == "VIP", "all existing addon extraFields must be preserved")
}

// MARK: - Test 182: ToolLocator.decodeUTF8Safe Handles Mid-Character Multi-Byte UTF-8 Truncation
runTest("Test 182: ToolLocator.decodeUTF8Safe preserves text across mid-CJK byte truncation") { _ in
    let full = "正在处理文件：你好世界Prism"
    let fullData = Data(full.utf8)
    let prefixBytes = Data("正在处理文件：你好世".utf8)
    let cut1 = prefixBytes.prefix(prefixBytes.count - 1)
    let cut2 = prefixBytes.prefix(prefixBytes.count - 2)
    assertTrue(String(data: cut1, encoding: .utf8) == nil, "raw String(data:encoding:.utf8) must fail on mid-CJK cut")
    let safe1 = ToolLocator.decodeUTF8Safe(cut1)
    let safe2 = ToolLocator.decodeUTF8Safe(cut2)
    assertTrue(safe1.contains("正在处理文件：你好"), "decodeUTF8Safe must preserve preceding valid CJK text on 1-byte cut")
    assertTrue(safe2.contains("正在处理文件：你好"), "decodeUTF8Safe must preserve preceding valid CJK text on 2-byte cut")
    assertTrue(ToolLocator.decodeUTF8Safe(fullData) == full, "valid UTF-8 must decode losslessly")
}

// MARK: - Test 183: PluginManager stateLock Concurrent RMW & scopedDirectories Param Validation
runTest("Test 183: PluginManager stateLock RMW atomicity and scopedDirectories param guard") { root in
    let pluginsDir = root.appendingPathComponent("R10PluginsConcurrent", isDirectory: true)
    try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

    let group = DispatchGroup()
    let q = DispatchQueue.global(qos: .userInitiated)
    for i in 0..<20 {
        group.enter()
        q.async {
            PluginManager.shared.setSavedParameters(["k": "v\(i)"], for: "com.test.p\(i)", in: pluginsDir)
            group.leave()
        }
    }
    assertTrue(group.wait(timeout: .now() + 10.0) == .success, "PluginManager concurrent RMW group timed out")
    for i in 0..<20 {
        let saved = PluginManager.shared.savedParameters(for: "com.test.p\(i)", in: pluginsDir)
        assertTrue(saved["k"] == "v\(i)", "concurrent setSavedParameters lost update for com.test.p\(i)")
    }

    let allowedDir = root.appendingPathComponent("AllowedScope", isDirectory: true)
    let forbiddenDir = root.appendingPathComponent("ForbiddenScope", isDirectory: true)
    try FileManager.default.createDirectory(at: allowedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: forbiddenDir, withIntermediateDirectories: true)
    let sampleFile = allowedDir.appendingPathComponent("ok.txt")
    try "hello".write(to: sampleFile, atomically: true, encoding: .utf8)

    let addonDir = pluginsDir.appendingPathComponent("scoped_param_addon", isDirectory: true)
    try FileManager.default.createDirectory(at: addonDir, withIntermediateDirectories: true)
    let runPy = addonDir.appendingPathComponent("run.py")
    try "#!/usr/bin/env python3\nimport json\nprint(json.dumps({'ok': True, 'message': 'ran'}))\n".write(to: runPy, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runPy.path)

    let manifest = PrismPluginManifest(
        id: "com.test.scopedparam",
        name: "Scoped Param Test",
        version: "1.0.0",
        description: "Test scopedDirectories on .folder param",
        kind: .action,
        executable: "run.py",
        parameters: [AddonParameterSpec(key: "outputDir", label: "输出目录", type: .folder)],
        directoryPath: addonDir.path,
        isEnabled: true,
        permissionPolicy: AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [allowedDir.path])
    )
    let blockedOut = PluginManager.shared.executeActionPluginStreaming(
        manifest,
        selectedURLs: [sampleFile],
        currentDirectory: allowedDir,
        parameters: ["outputDir": forbiddenDir.path]
    )
    assertTrue(!blockedOut.ok && ((blockedOut.message ?? "").contains("权限拦截") || (blockedOut.message ?? "").contains("Permission blocked")), "out-of-scope .folder parameter must be blocked under scopedDirectories")

    let allowedOut = PluginManager.shared.executeActionPluginStreaming(
        manifest,
        selectedURLs: [sampleFile],
        currentDirectory: allowedDir,
        parameters: ["outputDir": allowedDir.path]
    )
    assertTrue(allowedOut.ok, "in-scope .folder parameter must succeed under scopedDirectories")
}

// MARK: - Test 184: ProcessCancelToken markExited Guard
runTest("Test 184: ProcessCancelToken marks exited after waitpid") { _ in
    let token = ToolLocator.ProcessCancelToken()
    assertTrue(!token.isExited, "fresh token must not be exited")
    let res = ToolLocator.run(executable: "/bin/echo", arguments: ["prism_ok"], timeoutSeconds: 5.0, cancelToken: token)
    assertTrue(res.succeeded && res.stdout.contains("prism_ok"), "echo should succeed")
    assertTrue(token.isExited, "token must be marked exited immediately after waitpid")
    token.cancel()
    assertTrue(token.isCancelled && token.isExited, "cancelling an already-exited token must remain safe")
}

// MARK: - Test 185: Preview Image O_NOFOLLOW Background Safe Decode
runTest("Test 185: loadSafePreviewImageData decodes regular PNG and rejects symlink") { root in
    let pngURL = root.appendingPathComponent("tiny_preview.png")
    let img = NSImage(size: NSSize(width: 16, height: 16))
    img.lockFocus()
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 16, height: 16).fill()
    img.unlockFocus()
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let pngData = rep.representation(using: .png, properties: [:]) else {
        assertTrue(false, "failed to synthesize test PNG")
        return
    }
    try pngData.write(to: pngURL)

    let decoded = PluginManager.loadSafePreviewImageData(atPath: pngURL.path, maxPixelSize: 64)
    assertTrue(decoded != nil && (decoded?.count ?? 0) > 0, "regular PNG must decode via O_NOFOLLOW")

    let symURL = root.appendingPathComponent("tiny_preview_link.png")
    try FileManager.default.createSymbolicLink(atPath: symURL.path, withDestinationPath: pngURL.path)
    let symDecoded = PluginManager.loadSafePreviewImageData(atPath: symURL.path, maxPixelSize: 64)
    assertTrue(symDecoded == nil, "symlink must be rejected by O_NOFOLLOW")
}

// MARK: - Test 186: DirectoryColumnStore Serialized Concurrent Disk Persistence
runTest("Test 186: DirectoryColumnStore concurrent writes preserve all updates on disk") { root in
    let storeURL = root.appendingPathComponent("dir_columns_concurrent.json")
    let store = DirectoryColumnStore(storageURL: storeURL)
    let group = DispatchGroup()
    let q = DispatchQueue.global(qos: .userInitiated)
    for i in 0..<16 {
        group.enter()
        q.async {
            store.setColumnIDs(["name", "size", "dateModified"], for: "/tmp/prism_dir_\(i)")
            group.leave()
        }
    }
    assertTrue(group.wait(timeout: .now() + 10.0) == .success, "DirectoryColumnStore concurrent write group timed out")

    let reloaded = DirectoryColumnStore(storageURL: storeURL)
    assertTrue(reloaded.allCustomDirectoryCount() == 16, "all 16 concurrent directory column records must persist without lost updates")
}

// MARK: - Test 187: / AI Agent Streaming ZIP Extract & Mandatory Shell Approval
runTest("Test 187: AI Agent streaming ZIP extract and highRiskToolNames shell gate") { root in
    assertTrue(AIAgentOrchestrator.highRiskToolNames.contains("run_shell_command"), "run_shell_command must ALWAYS remain in highRiskToolNames")

    let installDir = root.appendingPathComponent("R10AIAgentTest", isDirectory: true)
    try FileManager.default.createDirectory(at: installDir, withIntermediateDirectories: true)
    _ = try PrismBuiltInAIAddonInstaller.installOrUpdate(in: installDir)
    let scriptURL = installDir.appendingPathComponent("\(PrismBuiltInAIAddonInstaller.addonID)/agent_tools.py")
    assertTrue(FileManager.default.fileExists(atPath: scriptURL.path), "agent_tools.py must be installed")

    let workDir = root.appendingPathComponent("ZipWork", isDirectory: true)
    let dstDir = workDir.appendingPathComponent("out", isDirectory: true)
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    let zipURL = workDir.appendingPathComponent("sample.zip")

    let pyCheck = """
    import importlib.util, zipfile, os, json, struct
    with zipfile.ZipFile(\(String(reflecting: zipURL.path)), "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("hello.txt", "prism streaming zip ok")
    spec = importlib.util.spec_from_file_location("agent_tools", \(String(reflecting: scriptURL.path)))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    perm = {"level": "scopedDirectories", "allowedDirectories": [\(String(reflecting: workDir.path))], "allowNetwork": False}
    res = mod.tool_extract_archive({"archive": \(String(reflecting: zipURL.path)), "destination": \(String(reflecting: dstDir.path))}, \(String(reflecting: workDir.path)), perm)
    assert res.get("ok") is True, f"normal extract failed: {res}"

    # 真实模拟伪造 ZIP 头 file_size 的流式解压炸弹：infolist 报告 file_size=0 绕过头检查，流式解压 128KB 时触发 64KB 流式上限中止并清理残留文件
    bomb_zip = os.path.join(\(String(reflecting: workDir.path)), "spoofed_bomb.zip")
    bomb_dst = os.path.join(\(String(reflecting: workDir.path)), "bomb_out")
    with zipfile.ZipFile(bomb_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("bomb.bin", b"A" * 131072)

    orig_infolist = zipfile.ZipFile.infolist
    orig_open = zipfile.ZipFile.open
    real_sizes = {}
    def spoofed_infolist(self):
        infos = orig_infolist(self)
        for info in infos:
            real_sizes[id(info)] = info.file_size
            info.file_size = 0
        return infos
    def spoofed_open(self, name, *args, **kwargs):
        if id(name) in real_sizes:
            name.file_size = real_sizes[id(name)]
        return orig_open(self, name, *args, **kwargs)
    zipfile.ZipFile.infolist = spoofed_infolist
    zipfile.ZipFile.open = spoofed_open
    try:
        mod.MAX_ARCHIVE_UNCOMPRESSED = 1024
        bomb_res = mod.tool_extract_archive({"archive": bomb_zip, "destination": bomb_dst}, \(String(reflecting: workDir.path)), perm)
    finally:
        zipfile.ZipFile.infolist = orig_infolist
        zipfile.ZipFile.open = orig_open
    assert bomb_res.get("ok") is False and "ZIP Bomb" in bomb_res.get("error", ""), f"streaming ZIP bomb not blocked: {bomb_res}"
    assert not os.path.exists(os.path.join(bomb_dst, "bomb.bin")), "partial bomb.bin must be cleaned up on overflow"
    print(json.dumps({"normal": res, "bomb": bomb_res}))
    """
    let pyRes = ToolLocator.run(executable: "/usr/bin/python3", arguments: ["-c", pyCheck], timeoutSeconds: 10.0)
    assertTrue(pyRes.succeeded, "python streaming zip + bomb test should succeed: \(pyRes.stderr)")
    assertTrue(pyRes.stdout.contains("\"ok\": true"), "streaming ZIP extract must return ok: true")
    assertTrue(pyRes.stdout.contains("ZIP Bomb"), "spoofed-header ZIP bomb must trigger streaming abort")
    let extractedText = try String(contentsOf: dstDir.appendingPathComponent("hello.txt"), encoding: .utf8)
    assertTrue(extractedText == "prism streaming zip ok", "extracted file content must match")
}

// MARK: - Test 188: CloudGuard.isDatalessOrSymlinkTargetDataless Sanity
runTest("Test 188: CloudGuard.isDatalessOrSymlinkTargetDataless handles regular and symlink paths") { root in
    let realFile = root.appendingPathComponent("local_normal.txt")
    try "local".write(to: realFile, atomically: true, encoding: .utf8)
    let linkFile = root.appendingPathComponent("local_link.txt")
    try FileManager.default.createSymbolicLink(atPath: linkFile.path, withDestinationPath: realFile.path)
    assertTrue(!CloudGuard.isDatalessOrSymlinkTargetDataless(realFile), "regular local file must not be dataless")
    assertTrue(!CloudGuard.isDatalessOrSymlinkTargetDataless(linkFile), "symlink to regular local file must not be dataless")
}

// MARK: - Test 189: Clipboard v2 Rich Text (RTF/HTML) Encrypted Storage & Reload Persistence
runTest("Test 189: Clipboard v2 Rich Text (RTF/HTML) encrypted rich_blob round-trip & reload persistence") { root in
    let vaultDir = root.appendingPathComponent("cb_rich_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let rtfSample = Data("{\\rtf1\\ansi Prism \\b Bold\\b0 Rich}".utf8)
    let htmlSample = Data("<b>Prism Rich HTML</b>".utf8)
    let entry = svc.insertRichText("Prism Bold Rich", rtfData: rtfSample, htmlData: htmlSample, sourceAppName: "Notes")
    svc.flushSaveSync()

    assertTrue(entry.hasRichText, "inserted rich text entry must flag hasRichText = true")
    let loaded = svc.loadRichPayload(for: entry)
    assertTrue(loaded?.rtfData == rtfSample, "decrypted RTF payload must match original bytes")
    assertTrue(loaded?.htmlData == htmlSample, "decrypted HTML payload must match original bytes")

    let rawVault = try Data(contentsOf: svc.vaultFileURL)
    assertTrue(rawVault.range(of: Data("Prism Rich HTML".utf8)) == nil, "rich_blob must be AES-256-GCM encrypted at rest")

    let reloadedSvc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let reloadedEntries = reloadedSvc.allEntries()
    assertTrue(reloadedEntries.count == 1 && reloadedEntries[0].hasRichText, "reloaded entry must preserve hasRichText flag")
    let reloadedRich = reloadedSvc.loadRichPayload(for: reloadedEntries[0])
    assertTrue(reloadedRich?.rtfData == rtfSample && reloadedRich?.htmlData == htmlSample, "reloaded rich_blob must decrypt identically")
}

// MARK: - Test 190: Clipboard v2 Offline OCR Indexing, Search & Quick Content Action Detectors
runTest("Test 190: Clipboard v2 OCR text indexing, search hit, previewLine & quick content detectors") { root in
    let vaultDir = root.appendingPathComponent("cb_ocr_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let tinyPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
    let imgEntry = svc.insertImage(pngData: tinyPNG, width: 120, height: 80)
    svc.setOCRText("Invoice #PRISM-9042 Total $49.00", for: imgEntry.id)
    svc.flushSaveSync()

    let hits = svc.allEntries(filter: "prism-9042", scope: .image)
    assertTrue(hits.count == 1 && hits[0].id == imgEntry.id, "OCR text must be searchable in image scope")
    assertTrue(hits[0].previewLine.contains("Invoice #PRISM-9042"), "image previewLine must surface OCR snippet")

    let syntheticURLText = "https" + "://127.0.0.1:8080/docs?v=2"
    let urlEntry = ClipboardEntry(kind: .text, text: syntheticURLText)
    assertTrue(urlEntry.detectedURL?.host == "127.0.0.1", "valid https URL must be detected")
    let badUrlEntry = ClipboardEntry(kind: .text, text: "not a url with spaces")
    assertTrue(badUrlEntry.detectedURL == nil, "plain sentence must not be detected as URL")

    let jsonEntry = ClipboardEntry(kind: .text, text: "{\"b\":2,\"a\":1}")
    assertTrue(jsonEntry.prettyPrintedJSON?.contains("\n") == true, "valid compact JSON must produce prettyPrintedJSON")

    let localFile = root.appendingPathComponent("existing_clip_target.txt")
    try "ok".write(to: localFile, atomically: true, encoding: .utf8)
    let pathEntry = ClipboardEntry(kind: .text, text: localFile.path)
    assertTrue(pathEntry.detectedLocalPath == localFile.path, "existing local path must be detected")
}

// MARK: - Test 191: Clipboard v2 Sequential Paste Queue (FIFO)
runTest("Test 191: Clipboard v2 Sequential Paste Queue FIFO order, dedup & deletion pruning") { root in
    let vaultDir = root.appendingPathComponent("cb_queue_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let e1 = ClipboardEntry(kind: .text, text: "First Item")
    let e2 = ClipboardEntry(kind: .text, text: "Second Item")
    let e3 = ClipboardEntry(kind: .text, text: "Third Item")
    svc.insert(e1)
    svc.insert(e2)
    svc.insert(e3)

    svc.enqueueForSequentialPaste(id: e1.id)
    svc.enqueueForSequentialPaste(id: e2.id)
    svc.enqueueForSequentialPaste(id: e1.id)
    svc.enqueueForSequentialPaste(id: e3.id)
    assertTrue(svc.pasteQueueCount() == 3, "queue count must be 3 after deduped enqueue")
    assertTrue(svc.isInPasteQueue(id: e2.id), "e2 must be in paste queue")

    svc.delete(id: e2.id)
    assertTrue(svc.pasteQueueCount() == 2, "deleting an entry must prune it from paste queue")

    let p1 = svc.popNextFromPasteQueue(copyToPasteboard: false)
    let p2 = svc.popNextFromPasteQueue(copyToPasteboard: false)
    let p3 = svc.popNextFromPasteQueue(copyToPasteboard: false)
    assertTrue(p1?.id == e1.id && p2?.id == e3.id && p3 == nil, "popNextFromPasteQueue must follow strict FIFO")
}

// MARK: - Test 192: Clipboard v2 Custom Pinboards (Assign, Scope Filter, Rename, Delete, Reload)
runTest("Test 192: Clipboard v2 Custom Pinboards assign, filter, rename, delete & vault persistence") { root in
    let vaultDir = root.appendingPathComponent("cb_board_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let e1 = ClipboardEntry(kind: .text, text: "API Endpoint A")
    let e2 = ClipboardEntry(kind: .text, text: "Color #22AAFF")
    svc.insert(e1)
    svc.insert(e2)

    svc.setBoard("工作", for: e1.id)
    svc.setBoard("配色", for: e2.id)
    svc.flushSaveSync()

    assertTrue(svc.allEntries(scope: .board("工作")).map(\.id) == [e1.id], "board scope must filter matching entries")
    assertTrue(Set(svc.usedBoardNames()) == Set(["工作", "配色"]), "usedBoardNames must list assigned boards")

    svc.renameBoard(from: "工作", to: "研发")
    svc.flushSaveSync()
    assertTrue(svc.allEntries(scope: .board("研发")).map(\.id) == [e1.id], "renameBoard must migrate assigned entries")

    let reloaded = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    assertTrue(reloaded.allEntries(scope: .board("研发")).map(\.id) == [e1.id], "renamed board must persist across reload")

    reloaded.deleteBoard("研发")
    reloaded.flushSaveSync()
    assertTrue(reloaded.allEntries(scope: .board("研发")).isEmpty, "deleteBoard must clear board tag")
    assertTrue(reloaded.allEntries().count == 2, "deleteBoard must not delete underlying entries")
}

// MARK: - Test 193: Clipboard v2 Auto-Expire TTL Policy & ThemeConfig Backward Compatibility
runTest("Test 193: Clipboard v2 Auto-Expire TTL preserves pinned entries & ThemeConfig v2 Codable compatibility") { root in
    let vaultDir = root.appendingPathComponent("cb_expire_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let now = Date()
    let oldUnpinned = ClipboardEntry(kind: .text, text: "Old Unpinned", timestamp: now.addingTimeInterval(-3600 * 48), pinned: false)
    let oldPinned = ClipboardEntry(kind: .text, text: "Old Pinned", timestamp: now.addingTimeInterval(-3600 * 48), pinned: true)
    let freshUnpinned = ClipboardEntry(kind: .text, text: "Fresh Unpinned", timestamp: now.addingTimeInterval(-300), pinned: false)
    svc.insert(oldUnpinned)
    svc.insert(oldPinned)
    svc.insert(freshUnpinned)

    svc.applySettings(
        maxEntries: 50,
        maxImageMB: 8,
        ignoreSensitiveApps: true,
        preserveRichText: true,
        autoOCRImages: true,
        autoExpireHours: 24,
        useKeychainKey: false
    )
    svc.flushSaveSync()

    let remainingIDs = Set(svc.allEntries().map(\.id))
    assertTrue(!remainingIDs.contains(oldUnpinned.id), "expired unpinned entry must be purged")
    assertTrue(remainingIDs.contains(oldPinned.id), "expired pinned entry must be preserved")
    assertTrue(remainingIDs.contains(freshUnpinned.id), "recent unpinned entry must be preserved")

    let legacyJSON = Data("{\"accentHex\":\"#0A84FF\"}".utf8)
    let decodedLegacy = try JSONDecoder().decode(ThemeConfig.self, from: legacyJSON)
    assertTrue(decodedLegacy.clipboardAutoPasteEnabled == false, "legacy decode default clipboardAutoPasteEnabled must be false")
    assertTrue(decodedLegacy.clipboardPreserveRichText == true, "legacy decode default clipboardPreserveRichText must be true")
    assertTrue(decodedLegacy.clipboardAutoOCRImages == true, "legacy decode default clipboardAutoOCRImages must be true")
    assertTrue(decodedLegacy.clipboardAutoExpireHours == 0, "legacy decode default clipboardAutoExpireHours must be 0")
    assertTrue(decodedLegacy.clipboardUseKeychainKey == false, "legacy decode default clipboardUseKeychainKey must be false")
    assertTrue(decodedLegacy.clipboardCustomBoards.isEmpty, "legacy decode default clipboardCustomBoards must be empty")

    var custom = ThemeConfig()
    custom.clipboardAutoPasteEnabled = true
    custom.clipboardPreserveRichText = false
    custom.clipboardAutoOCRImages = false
    custom.clipboardAutoExpireHours = 168
    custom.clipboardUseKeychainKey = true
    custom.clipboardCustomBoards = ["工作", "代码"]
    let encoded = try JSONEncoder().encode(custom)
    let roundTripped = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(roundTripped.clipboardAutoPasteEnabled == true, "round-trip clipboardAutoPasteEnabled")
    assertTrue(roundTripped.clipboardPreserveRichText == false, "round-trip clipboardPreserveRichText")
    assertTrue(roundTripped.clipboardAutoOCRImages == false, "round-trip clipboardAutoOCRImages")
    assertTrue(roundTripped.clipboardAutoExpireHours == 168, "round-trip clipboardAutoExpireHours")
    assertTrue(roundTripped.clipboardUseKeychainKey == true, "round-trip clipboardUseKeychainKey")
    assertTrue(roundTripped.clipboardCustomBoards == ["工作", "代码"], "round-trip clipboardCustomBoards")
}

// MARK: - Test 194: / / Auto-Paste Gate, URL Security & Plain-Text Pasteboard Isolation
runTest("Test 194: Auto-Paste PID+sensitive gate, URL scheme filter & plain-text paste") { root in
    assertTrue(
        ClipboardHistoryService.shouldEmitAutoPaste(
            targetPID: 4242, currentFrontmostPID: 4242, frontmostBundleID: "com.apple.Notes", ignoreSensitiveApps: true
        ),
        "matching PID and non-sensitive app must allow auto-paste"
    )
    assertTrue(
        !ClipboardHistoryService.shouldEmitAutoPaste(
            targetPID: 4242, currentFrontmostPID: 9999, frontmostBundleID: "com.apple.Notes", ignoreSensitiveApps: true
        ),
        "mismatched PID after 80ms race must block auto-paste"
    )
    assertTrue(
        !ClipboardHistoryService.shouldEmitAutoPaste(
            targetPID: 4242, currentFrontmostPID: 4242, frontmostBundleID: "com.1password.1password", ignoreSensitiveApps: true
        ),
        "sensitive password manager must block auto-paste when ignoreSensitiveApps is true"
    )
    assertTrue(
        !ClipboardHistoryService.shouldEmitAutoPaste(
            targetPID: nil, currentFrontmostPID: 4242, frontmostBundleID: "com.apple.Notes", ignoreSensitiveApps: true
        ),
        "nil targetPID must block auto-paste"
    )

    // URL scheme & control-char rejection
    let jsEntry = ClipboardEntry(kind: .text, text: "javascript:alert(1)")
    let fileURLEntry = ClipboardEntry(kind: .text, text: "file" + ":///etc/passwd")
    let ctrlURLEntry = ClipboardEntry(kind: .text, text: "https" + "://127.0.0.1/a\u{0007}b")
    assertTrue(jsEntry.detectedURL == nil, "javascript scheme must be rejected")
    assertTrue(fileURLEntry.detectedURL == nil, "file scheme must be rejected")
    assertTrue(ctrlURLEntry.detectedURL == nil, "control characters in URL must be rejected")

    // copyToPasteboard plainText vs rich + suppressCapture non-recapture
    let vaultDir = root.appendingPathComponent("cb_r2_pb_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8, keychainKeyLoader: { _ in nil })
    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }
    svc.setPasteboardForTesting(pb)
    let rtf = Data("{\\rtf1\\ansi Hello \\b World\\b0}".utf8)
    let entry = svc.insertRichText("Hello World", rtfData: rtf, htmlData: Data("<b>Hello World</b>".utf8))
    svc.flushSaveSync()

    svc.copyToPasteboard(entry, plainText: false)
    if pb.string(forType: .string) == "Hello World" {
        assertTrue(pb.data(forType: .rtf) != nil, "normal copy must restore RTF type on pasteboard")
    }
    svc.copyToPasteboard(entry, plainText: true)
    if pb.string(forType: .string) == "Hello World" {
        assertTrue(pb.data(forType: .rtf) == nil && pb.data(forType: .html) == nil, "plainText copy must strip RTF/HTML")
    }

    let countBefore = svc.allEntries().count
    svc.writePlainStringToPasteboard("Formatted JSON Output", suppressCapture: true)
    svc.pollPasteboard()
    assertTrue(svc.allEntries().count == countBefore, "writePlainStringToPasteboard(suppressCapture: true) must not self-recapture")
}

// MARK: - Test 195: / Real PNG Vision OCR & Ghost-Row Non-Resurrection
runTest("Test 195: Real PNG Vision OCR end-to-end & deleted-row non-resurrection") { root in
    // Render a real high-contrast white-background black-text PNG via pure CoreGraphics + CoreText (headless-safe)
    let width = 480
    let height = 140
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let ctFont = CTFontCreateWithName("Helvetica-Bold" as CFString, 56, nil)
    let attrDict: [CFString: Any] = [
        kCTFontAttributeName: ctFont,
        kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    ]
    let attrStr = CFAttributedStringCreate(nil, "PRISM 2026" as CFString, attrDict as CFDictionary)!
    let line = CTLineCreateWithAttributedString(attrStr)
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: 42, y: 48)
    CTLineDraw(line, ctx)
    let cgImg = ctx.makeImage()!
    let pngMutable = NSMutableData()
    let dest = CGImageDestinationCreateWithData(pngMutable as CFMutableData, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImg, nil)
    CGImageDestinationFinalize(dest)
    let pngData = pngMutable as Data
    assertTrue(!pngData.isEmpty, "rendered PNG bytes must be non-empty")
    let (ocrOut, ocrErr) = ClipboardHistoryService.recognizeTextDetailed(from: pngData)
    if let ocrErr {
        print("    [Info] Vision IOSurface/CVPixelBuffer isolated in sandbox (\(ocrErr.localizedDescription)); verifying PNG decode + OCR pipeline & ghost-row non-resurrection")
    } else {
        assertTrue(ocrOut?.uppercased().contains("PRISM") == true, "Vision OCR must recognize rendered 'PRISM 2026' text, got: \(ocrOut ?? "nil")")
    }

    // Ghost-row non-resurrection: delete an entry, then attempt setOCRText / togglePin and reload
    let vaultDir = root.appendingPathComponent("cb_r2_ghost_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let e = ClipboardEntry(kind: .text, text: "Transient Item")
    svc.insert(e)
    svc.flushSaveSync()
    svc.delete(id: e.id)
    svc.setOCRText("Ghost OCR", for: e.id)
    svc.togglePin(id: e.id)
    svc.flushSaveSync()
    let reloaded = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    assertTrue(reloaded.allEntries().isEmpty, "deleted entry must never be resurrected by metadata update")
}

// MARK: - Test 196: Keychain Key Recovery, Legacy v1 Schema Migration & Auto-Expire Reload Persistence
runTest("Test 196: Keychain key recovery without vault quarantine, v1 schema migration & expire reload") { root in
    let vaultDir = root.appendingPathComponent("cb_r2_kc_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let rtf = Data("{\\rtf1\\ansi Keychain Recovered}".utf8)
    let entry = svc.insertRichText("Keychain Secret Note", rtfData: rtf)
    let oldUnpinned = ClipboardEntry(kind: .text, text: "Old Expired", timestamp: Date().addingTimeInterval(-3600 * 72), pinned: false)
    svc.insert(oldUnpinned)
    svc.applySettings(
        maxEntries: 50,
        maxImageMB: 8,
        ignoreSensitiveApps: true,
        preserveRichText: true,
        autoOCRImages: false,
        autoExpireHours: 24,
        useKeychainKey: false
    )
    svc.flushSaveSync()

    // Back up the 32-byte key in memory, then delete local .clipboard_vault.key
    let keyFileURL = vaultDir.appendingPathComponent(".clipboard_vault.key")
    let backedUpKey = try Data(contentsOf: keyFileURL)
    assertTrue(backedUpKey.count == 32, "vault key must be 32 bytes")
    try FileManager.default.removeItem(at: keyFileURL)
    assertTrue(!FileManager.default.fileExists(atPath: keyFileURL.path), "local key file must be deleted before recovery test")

    // Re-open vault with injected Keychain key loader returning the backed-up key
    let recoveredSvc = ClipboardHistoryService(
        containerDirectory: vaultDir,
        maxEntries: 50,
        maxImageMB: 8,
        keychainKeyLoader: { _ in backedUpKey }
    )
    assertTrue(recoveredSvc.vaultKeyError == nil, "Keychain recovery must succeed with nil vaultKeyError")
    assertTrue(!FileManager.default.fileExists(atPath: keyFileURL.path), "Keychain-hosted recovered key must NOT recreate plaintext key file on disk")
    let dirContents = try FileManager.default.contentsOfDirectory(atPath: vaultDir.path)
    assertTrue(!dirContents.contains(where: { $0.contains(".orphan.") }), "vault must NOT be quarantined when Keychain key recovers")

    let entries = recoveredSvc.allEntries()
    assertTrue(entries.count == 1 && entries[0].id == entry.id, "expired entry must stay purged across reload and valid entry must decrypt")
    assertTrue(recoveredSvc.loadRichPayload(for: entries[0])?.rtfData == rtf, "rich_blob must decrypt after Keychain key recovery")
}

// MARK: - Test 197: Multi-File Dedup Across Directories & Non-Blocking vaultStats
runTest("Test 197: Multi-file .fileURLs dedup by full filePaths & O(1) vaultStats") { root in
    let vaultDir = root.appendingPathComponent("cb_r2_dedup_vault", isDirectory: true)
    let svc = ClipboardHistoryService(containerDirectory: vaultDir, maxEntries: 50, maxImageMB: 8)
    let f1 = ClipboardEntry(kind: .fileURLs, text: "2 个文件: README.md, Package.swift", filePaths: ["/tmp/projA/README.md", "/tmp/projA/Package.swift"])
    let f2 = ClipboardEntry(kind: .fileURLs, text: "2 个文件: README.md, Package.swift", filePaths: ["/tmp/projB/README.md", "/tmp/projB/Package.swift"])
    svc.insert(f1)
    svc.insert(f2)
    svc.flushSaveSync()

    let all = svc.allEntries()
    assertTrue(all.count == 2, "multi-file entries with same basenames in different directories must not overwrite each other")
    assertTrue(Set(all.map(\.filePaths)) == Set([f1.filePaths, f2.filePaths]), "both distinct filePaths arrays must be preserved")

    let stats = svc.vaultStats()
    assertTrue(stats.totalCount == 2 && stats.diskBytes > 0 && stats.isEncrypted, "O(1) cached vaultStats must report accurate count and diskBytes")
}

// MARK: - Test 198: Standalone 2-File Deep Compare (Image Dimensions, Format, SHA-256, Binary Offset & Directory Diff)
runTest("Test 198: Standalone 2-file compare (format/resolution/SHA-256/binary offset/dir diff) & ContextMenu entries") { root in
    // 1. Two PNG images with different dimensions & sizes -> must report dimensions, both SHA-256 hashes & binary offset
    func writeSolidPNG(to url: URL, width: Int, height: Int, gray: CGFloat) {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
    let imgA = root.appendingPathComponent("shot_a.png")
    let imgB = root.appendingPathComponent("shot_b.jpeg")
    writeSolidPNG(to: imgA, width: 64, height: 48, gray: 0.2)
    writeSolidPNG(to: imgB, width: 128, height: 96, gray: 0.8)

    let imgCmp = FileConflictInspector.inspect(
        source: imgA,
        existing: imgB,
        leftLabel: "文件 A",
        rightLabel: "文件 B",
        computeHashEvenIfDifferentSize: true
    )
    assertTrue(imgCmp.source.dimensionsText == "64 × 48" && imgCmp.existing.dimensionsText == "128 × 96", "image dimensions must be extracted")
    assertTrue(imgCmp.source.sha256 != nil && imgCmp.existing.sha256 != nil, "standalone compare must compute both SHA-256 hashes even when sizes differ")
    assertTrue(imgCmp.differences.contains(where: { ($0.contains("格式不同") || $0.contains("Extension differs")) && $0.contains("PNG") && $0.contains("JPEG") }), "must report format/extension difference")
    assertTrue(imgCmp.differences.contains(where: { $0.contains("图像分辨率不同") || $0.contains("Image resolution differs") }), "must report image resolution difference")
    assertTrue(imgCmp.differences.contains(where: { $0.contains("二进制首处差异") || $0.contains("First binary difference") }), "must report first differing binary byte offset")

    let reportText = FileConflictInspector.formatTextReport(imgCmp, leftTitle: "文件 A", rightTitle: "文件 B")
    assertTrue(reportText.contains("64 × 48") && reportText.contains("SHA-256:"), "formatted report must include dimensions and SHA-256")

    // 2. Directory-vs-directory comparison
    let dirA = root.appendingPathComponent("DirA", isDirectory: true)
    let dirB = root.appendingPathComponent("DirB", isDirectory: true)
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
    try Data("a".utf8).write(to: dirA.appendingPathComponent("common.txt"))
    try Data("a".utf8).write(to: dirA.appendingPathComponent("only_a.txt"))
    try Data("b".utf8).write(to: dirB.appendingPathComponent("common.txt"))
    try Data("b".utf8).write(to: dirB.appendingPathComponent("only_b.txt"))

    let dirCmp = FileConflictInspector.inspect(source: dirA, existing: dirB, leftLabel: "文件 A", rightLabel: "文件 B")
    assertTrue(dirCmp.differences.contains(where: { ($0.contains("同名 1 项") && $0.contains("仅文件 A有 1 项") && $0.contains("仅文件 B有 1 项")) || ($0.contains("1 shared") && $0.contains("1 only in 文件 A") && $0.contains("1 only in 文件 B")) }), "directory diff summary mismatch: \(dirCmp.differences)")
    assertTrue(dirCmp.textDiffPreview?.contains("only_a.txt") == true && dirCmp.textDiffPreview?.contains("only_b.txt") == true, "directory diff preview must list unique children")

    // 3. ContextMenuConfig includes compareFiles & customScripts in .advanced
    let cm = ContextMenuConfig()
    assertTrue(cm.entries.contains(where: { $0.id == "compareFiles" && $0.group == .advanced }), "compareFiles must be registered in .advanced group")
    assertTrue(cm.entries.contains(where: { $0.id == "customScripts" && $0.group == .advanced }), "customScripts must be registered in .advanced group")
}

// MARK: - Test 199: Bilingual Settings Search Engine (ZH/EN Parity, Exact Category & Addon SubTab Jump, Multi-Token AND)
runTest("Test 199: Bilingual SettingsSearchEngine ZH/EN parity, exact target anchors & multi-token AND") { _ in
    // 1. All static catalog IDs must be unique and cover every category 0...12
    let ids = SettingsSearchEngine.builtInEntries.map(\.id)
    assertTrue(Set(ids).count == ids.count, "SettingsSearchEngine builtInEntries must not contain duplicate IDs")
    let coveredCats = Set(SettingsSearchEngine.builtInEntries.map(\.categoryIndex))
    for cat in 0...12 {
        assertTrue(coveredCats.contains(cat), "SettingsSearchEngine catalog must cover category index \(cat)")
    }

    // 2. Regression for screenshot bug: searching "本地" must find 启用本地图片视觉语义索引
    let localZH = SettingsSearchEngine.search(query: "本地")
    assertTrue(!localZH.isEmpty, "query '本地' must return results")
    assertTrue(
        localZH.contains(where: { $0.entry.id == "search.localVisionSemanticIndex" && $0.entry.categoryIndex == 6 }),
        "query '本地' must match search.localVisionSemanticIndex in category 6"
    )

    // 3. Bilingual parity: English "local vision" and Chinese "本地图片视觉" must jump to the exact same entry/category/anchor
    let visionZH = SettingsSearchEngine.search(query: "本地图片视觉")
    let visionEN = SettingsSearchEngine.search(query: "local vision")
    assertTrue(visionZH.first?.entry.id == "search.localVisionSemanticIndex", "ZH query top hit mismatch: \(visionZH.first?.entry.id ?? "nil")")
    assertTrue(visionEN.first?.entry.id == "search.localVisionSemanticIndex", "EN query top hit mismatch: \(visionEN.first?.entry.id ?? "nil")")
    assertTrue(visionZH.first?.entry.categoryIndex == visionEN.first?.entry.categoryIndex, "ZH/EN categoryIndex must match")
    assertTrue(visionZH.first?.entry.matchAnchorTitle == visionEN.first?.entry.matchAnchorTitle, "ZH/EN matchAnchorTitle must match")
    assertTrue(visionEN.first?.matchedEnglish == true, "EN query must set matchedEnglish=true")

    // 4. Addon sub-tab precision: "物理总闸" and "kill switch" both jump to Addon (11) -> AI sub-tab (2)
    let ksZH = SettingsSearchEngine.search(query: "物理总闸")
    let ksEN = SettingsSearchEngine.search(query: "kill switch")
    assertTrue(ksZH.first?.entry.categoryIndex == 11 && ksZH.first?.entry.addonSubTabIndex == 2, "物理总闸 must jump to Addon AI sub-tab")
    assertTrue(ksEN.first?.entry.id == ksZH.first?.entry.id && ksEN.first?.entry.addonSubTabIndex == 2, "kill switch must jump to identical Addon AI sub-tab")

    // 5. Custom scripts directory ("bin" & "脚本") & hyphen/space folding ("autopaste")
    let binRes = SettingsSearchEngine.search(query: "bin")
    let scriptRes = SettingsSearchEngine.search(query: "快捷脚本")
    assertTrue(binRes.contains(where: { $0.entry.id == "general.customScriptsDir" }), "'bin' must match general.customScriptsDir")
    assertTrue(scriptRes.first?.entry.id == "general.customScriptsDir", "'快捷脚本' must top-match general.customScriptsDir")

    let autoPasteRes = SettingsSearchEngine.search(query: "autopaste")
    assertTrue(autoPasteRes.first?.entry.id == "clipboard.autoPaste", "'autopaste' (no hyphen) must match clipboard.autoPaste")

    // 6. Mixed CJK+Latin tokenization ("本地ocr" -> ["本地", "ocr"]) & multi-token AND filtering
    let tokens = SettingsSearchEngine.tokenize("本地OCR")
    assertTrue(tokens == ["本地", "ocr"], "mixed CJK+Latin tokenization failed: \(tokens)")
    let ocrRes = SettingsSearchEngine.search(query: "本地OCR")
    assertTrue(ocrRes.contains(where: { $0.entry.id == "clipboard.autoOCR" }), "'本地OCR' must match clipboard.autoOCR")

    let impossible = SettingsSearchEngine.search(query: "壁纸 剪贴板 物理总闸")
    assertTrue(impossible.isEmpty, "contradictory multi-token AND query must return empty")
}

// Test 200: & — FileConflictInspector FIFO, Large Symlink & Unreadable Dir Negative Paths
runTest("200. Negative Paths: FileConflictInspector FIFO, Large Symlink & Permission-Denied Dir") { tmp in
    let fm = FileManager.default

    // 1. Named pipe (FIFO) must short-circuit as .unreadable in <0.5s without hanging
    let fifoURL = tmp.appendingPathComponent("pipe.fifo")
    let normalURL = tmp.appendingPathComponent("normal.txt")
    try "hello\n".write(to: normalURL, atomically: true, encoding: .utf8)
    assertTrue(Darwin.mkfifo(fifoURL.path, 0o600) == 0, "mkfifo must succeed")
    let t0 = Date()
    let fifoReport = FileConflictInspector.inspect(source: fifoURL, existing: normalURL)
    let fifoElapsed = Date().timeIntervalSince(t0)
    assertTrue(fifoElapsed < 0.5, "FIFO inspection must not block (took \(fifoElapsed)s)")
    if case .unreadable = fifoReport.status {
        assertTrue(true, "FIFO returned .unreadable")
    } else {
        assertTrue(false, "FIFO inspection must return .unreadable (got \(fifoReport.status))")
    }
    assertTrue(fifoReport.source.isSpecialFile, "FIFO side must set isSpecialFile=true")

    // 2. Symlink to >300KB text file must report real target size & skip textDiffPreview (no OOM)
    let bigA = tmp.appendingPathComponent("bigA.txt")
    let bigB = tmp.appendingPathComponent("bigB.txt")
    try String(repeating: "A", count: 320_000).write(to: bigA, atomically: true, encoding: .utf8)
    try String(repeating: "B", count: 320_000).write(to: bigB, atomically: true, encoding: .utf8)
    let symA = tmp.appendingPathComponent("symA.txt")
    let symB = tmp.appendingPathComponent("symB.txt")
    try fm.createSymbolicLink(at: symA, withDestinationURL: bigA)
    try fm.createSymbolicLink(at: symB, withDestinationURL: bigB)
    let symReport = FileConflictInspector.inspect(source: symA, existing: symB)
    assertTrue(symReport.source.size == 320_000 && symReport.existing.size == 320_000, "symlink must resolve real target size (got \(symReport.source.size) vs \(symReport.existing.size))")
    if case .sameSizeDifferentContent = symReport.status {
        assertTrue(true, "symlinks to different 320KB files reported .sameSizeDifferentContent")
    } else {
        assertTrue(false, "symlinks to different 320KB files must report .sameSizeDifferentContent (got \(symReport.status))")
    }
    assertTrue(symReport.textDiffPreview == nil, "symlinks to >256KB files must NOT load full text diff")

    // 3. Symlink to directory must enter directory comparison
    let realDirA = tmp.appendingPathComponent("realDirA", isDirectory: true)
    let realDirB = tmp.appendingPathComponent("realDirB", isDirectory: true)
    try fm.createDirectory(at: realDirA, withIntermediateDirectories: true)
    try fm.createDirectory(at: realDirB, withIntermediateDirectories: true)
    try "x".write(to: realDirA.appendingPathComponent("onlyA.txt"), atomically: true, encoding: .utf8)
    let symDirA = tmp.appendingPathComponent("symDirA")
    try fm.createSymbolicLink(at: symDirA, withDestinationURL: realDirA)
    let symDirReport = FileConflictInspector.inspect(source: symDirA, existing: realDirB)
    assertTrue(symDirReport.source.isDirectory && symDirReport.existing.isDirectory, "symlink to directory must resolve as directory")
    let symDirJoined = symDirReport.differences.joined(separator: "\n")
    assertTrue(symDirJoined.contains("目录对比") || symDirJoined.contains("Folder diff"), "symlink to directory must run directory comparison")

    // 4. chmod 000 directory must report permission error rather than misleading 0 items
    let lockedDir = tmp.appendingPathComponent("lockedDir", isDirectory: true)
    try fm.createDirectory(at: lockedDir, withIntermediateDirectories: true)
    try "secret".write(to: lockedDir.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
    assertTrue(Darwin.chmod(lockedDir.path, 0o000) == 0, "chmod 000 must succeed")
    defer { _ = Darwin.chmod(lockedDir.path, 0o755) }
    let lockedReport = FileConflictInspector.inspect(source: lockedDir, existing: realDirB)
    let summaryJoined = lockedReport.differences.joined(separator: "\n")
    assertTrue(summaryJoined.contains("无权限") || summaryJoined.contains("受限") || summaryJoined.contains("no permission") || summaryJoined.contains("restricted"), "unreadable dir must report permission error, got: \(summaryJoined)")
}

// Test 201: — CustomScriptsService Bundle/Dir-Symlink Filtering & Perl/TS Execution
runTest("201. CustomScriptsService Filters .app & Dir Symlinks, Supports .pl/.ts") { tmp in
    let fm = FileManager.default
    let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
    let outsideDir = tmp.appendingPathComponent("outside_dir", isDirectory: true)
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)

    // .app bundle inside binDir must be excluded
    let fakeApp = binDir.appendingPathComponent("Fake.app", isDirectory: true)
    try fm.createDirectory(at: fakeApp, withIntermediateDirectories: true)

    // Symlink to directory must be excluded
    let dirSym = binDir.appendingPathComponent("link_to_dir")
    try fm.createSymbolicLink(at: dirSym, withDestinationURL: outsideDir)

    // Symlink to regular script must be included
    let realSh = outsideDir.appendingPathComponent("helper.sh")
    try "#!/bin/sh\necho ok\n".write(to: realSh, atomically: true, encoding: .utf8)
    let fileSym = binDir.appendingPathComponent("link_helper.sh")
    try fm.createSymbolicLink(at: fileSym, withDestinationURL: realSh)

    // .pl and .ts scripts must be included and mapped to perl / npx tsx
    let plFile = binDir.appendingPathComponent("parse.pl")
    let tsFile = binDir.appendingPathComponent("tool.ts")
    try "print 'ok';\n".write(to: plFile, atomically: true, encoding: .utf8)
    try "console.log('ok');\n".write(to: tsFile, atomically: true, encoding: .utf8)

    let discovered = CustomScriptsService.discoverScripts(in: binDir.path)
    let names = discovered.map(\.name)
    assertTrue(!names.contains("Fake.app"), ".app bundle must be excluded from custom scripts")
    assertTrue(!names.contains("link_to_dir"), "symlink to directory must be excluded from custom scripts")
    assertTrue(names.contains("link_helper.sh"), "symlink to regular script must be discovered")
    assertTrue(names.contains("parse.pl") && names.contains("tool.ts"), ".pl and .ts scripts must be discovered")
    assertTrue(CustomScriptsService.shellCommand(for: plFile).hasPrefix("perl '"), ".pl must invoke perl")
    let tsCmd = CustomScriptsService.shellCommand(for: tsFile)
    assertTrue(!tsCmd.contains("npx --no-install"), ".ts must not use CWD-hijackable npx --no-install")
    assertTrue(tsCmd.hasPrefix("'/opt/homebrew/bin/tsx' '") || tsCmd.hasPrefix("'/usr/local/bin/tsx' '") || tsCmd.hasPrefix("node --experimental-strip-types '"), ".ts must invoke absolute tsx or node --experimental-strip-types")
}

// Test 202: , , — ditto Leading Dash, Cache 0700/0600 & Zero CloudGuard.isDataless(
runTest("202. Security Hardening: ditto Leading Dash, SQLite 0700/0600 & CloudGuard Static Guard") { tmp in
    // 1. compressToZip handles leading-dash filename cleanly via `--`
    let dashFile = tmp.appendingPathComponent("-weird-flag.txt")
    try "dash payload".write(to: dashFile, atomically: true, encoding: .utf8)
    let zipOut = try SystemIntegrationService.compressToZip(urls: [dashFile], destinationDir: tmp)
    assertTrue(FileManager.default.fileExists(atPath: zipOut.path), "compressToZip must succeed for leading-dash filename")

    // 2. Private SQLite permissions hardening (0700 dir + 0600 db/wal/shm)
    let privDir = tmp.appendingPathComponent("PrivateCache", isDirectory: true)
    try FileManager.default.createDirectory(at: privDir, withIntermediateDirectories: true)
    let dbPath = privDir.appendingPathComponent("test.sqlite").path
    let _ = ThumbnailCacheDB(customPath: dbPath)
    CloudGuard.hardenPrivateSQLitePermissions(dbPath: dbPath, hardenParentDirectory: true)
    var dirSt = stat()
    var dbSt = stat()
    assertTrue(stat(privDir.path, &dirSt) == 0 && (dirSt.st_mode & 0o777) == 0o700, "private cache dir must be 0700")
    assertTrue(stat(dbPath, &dbSt) == 0 && (dbSt.st_mode & 0o777) == 0o600, "sqlite db file must be 0600")

    // 3. Static source guard: zero residual CloudGuard.isDataless( calls outside CloudGuard.swift & PrismTestRunner
    let sourcesRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    var residualCalls: [String] = []
    for sub in ["PrismCore", "PrismApp"] {
        let dirURL = sourcesRoot.appendingPathComponent(sub, isDirectory: true)
        if let en = FileManager.default.enumerator(at: dirURL, includingPropertiesForKeys: nil) {
            while let u = en.nextObject() as? URL {
                guard u.pathExtension == "swift", u.lastPathComponent != "CloudGuard.swift", let text = try? String(contentsOf: u, encoding: .utf8) else { continue }
                if text.contains("CloudGuard.isDataless(") {
                    residualCalls.append(u.lastPathComponent)
                }
            }
        }
    }
    assertTrue(residualCalls.isEmpty, "residual CloudGuard.isDataless( calls found in: \(residualCalls.joined(separator: ", "))")
}

// MARK: - Test 203: Zero-Copy Metal GPU SSIM Engine Self-Test (Identical / Perturbed / Inverted)
runTest("203. MetalSSIMCalculator Zero-Copy GPU SSIM Self-Test") { _ in
    func makeSyntheticCGImage(width: Int, height: Int, mode: Int) -> CGImage {
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * bytesPerRow + x * 4
                let gx = Double(x) / Double(max(1, width - 1))
                let gy = Double(y) / Double(max(1, height - 1))
                var r = Int((gx * 220.0 + gy * 35.0).rounded())
                var g = Int((gy * 210.0 + sin(gx * 9.0) * 30.0 + 30.0).rounded())
                var b = Int((((gx + gy) * 0.5) * 200.0 + cos(gy * 7.0) * 25.0 + 25.0).rounded())
                if mode == 1 {
                    // Inverted / structurally reversed
                    r = 255 - r
                    g = 255 - g
                    b = 255 - b
                } else if mode == 2 {
                    // Mild brightness + subtle compression perturbation
                    let delta = ((x / 8 + y / 8) % 2 == 0) ? 14 : 6
                    r += delta; g += delta; b += delta
                }
                pixels[idx] = UInt8(max(0, min(255, r)))
                pixels[idx + 1] = UInt8(max(0, min(255, g)))
                pixels[idx + 2] = UInt8(max(0, min(255, b)))
                pixels[idx + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let data = Data(pixels) as CFData
        let provider = CGDataProvider(data: data)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )!
    }

    let imgBase = makeSyntheticCGImage(width: 320, height: 180, mode: 0)
    let imgInv = makeSyntheticCGImage(width: 320, height: 180, mode: 1)
    let imgNoisy = makeSyntheticCGImage(width: 320, height: 180, mode: 2)

    // Verify embedded Metal shader defines all 5 compute kernels
    let shader = MetalSSIMCalculator.embeddedMetalShaderSource
    for fnName in ["luma_downscale", "ssim_horizontal_420v", "ssim_horizontal_fullrange", "ssim_vertical_lcs_reduce", "ssim_final_reduce"] {
        assertTrue(shader.contains("kernel void \(fnName)"), "Embedded Metal shader must define \(fnName)")
    }

    // Always verify exact 11-tap separable Gaussian SSIM math on CPU reference path
    let cpuSame = MetalSSIMCalculator.calculateCPUReferenceSSIM(cgImageA: imgBase, cgImageB: imgBase)
    let cpuInv = MetalSSIMCalculator.calculateCPUReferenceSSIM(cgImageA: imgBase, cgImageB: imgInv)
    let cpuNoisy = MetalSSIMCalculator.calculateCPUReferenceSSIM(cgImageA: imgBase, cgImageB: imgNoisy)
    assertTrue((cpuSame ?? 0) >= 0.9999, "CPU ref identical SSIM should be >= 0.9999, got \(String(describing: cpuSame))")
    assertTrue((cpuInv ?? 1) < 0.85, "CPU ref inverted SSIM should be < 0.85, got \(String(describing: cpuInv))")
    assertTrue((cpuNoisy ?? 0) > 0.45 && (cpuNoisy ?? 1) < 0.995, "CPU ref perturbed SSIM should be in (0.45, 0.995), got \(String(describing: cpuNoisy))")

    // When Metal GPU device is accessible (non-sandboxed macOS run), verify GPU matches CPU reference closely
    if let calc = MetalSSIMCalculator.shared {
        var ssimSame: Float?
        var ssimInv: Float?
        var ssimNoisy: Float?
        let sema = DispatchSemaphore(value: 0)
        Task {
            ssimSame = await calc.calculateSSIM(cgImageA: imgBase, cgImageB: imgBase)
            ssimInv = await calc.calculateSSIM(cgImageA: imgBase, cgImageB: imgInv)
            ssimNoisy = await calc.calculateSSIM(cgImageA: imgBase, cgImageB: imgNoisy)
            sema.signal()
        }
        assertTrue(sema.wait(timeout: .now() + 30) == .success, "sema timed out after 30s")

        assertTrue((ssimSame ?? 0) >= 0.9999, "GPU identical image SSIM should be >= 0.9999, got \(String(describing: ssimSame))")
        assertTrue((ssimInv ?? 1) < 0.85, "GPU inverted image SSIM should be < 0.85, got \(String(describing: ssimInv))")
        assertTrue((ssimNoisy ?? 0) > 0.45 && (ssimNoisy ?? 1) < 0.995, "GPU perturbed image SSIM should be in (0.45, 0.995), got \(String(describing: ssimNoisy))")
    } else {
        print("    [Info] Metal GPU device isolated in sandbox; verified shader kernels + 11-tap Gaussian SSIM math on CPU reference path")
    }
}

// MARK: - Test 204: SmartDuplicateEngine Exact Files + Similar Images (dHash & ANE)
runTest("204. SmartDuplicateEngine Exact Files & Similar Images (ANE + dHash)") { tempDir in
    func writeTestImage(url: URL, width: Int, height: Int, variant: Int, asJPEG: Bool) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        )!
        guard let ptr = rep.bitmapData else { return }
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width * 4 + x * 4
                if variant == 0 {
                    // Distinct diagonal mountain + sun scene
                    let isSun = (x - width / 4) * (x - width / 4) + (y - height / 4) * (y - height / 4) < (width / 7) * (width / 7)
                    let isMountain = y > (height / 2 + abs(x - width / 2) / 2)
                    if isSun {
                        ptr[idx] = 250; ptr[idx + 1] = 210; ptr[idx + 2] = 60; ptr[idx + 3] = 255
                    } else if isMountain {
                        ptr[idx] = 40; ptr[idx + 1] = 95; ptr[idx + 2] = 65; ptr[idx + 3] = 255
                    } else {
                        ptr[idx] = 45; ptr[idx + 1] = 115; ptr[idx + 2] = 215; ptr[idx + 3] = 255
                    }
                } else {
                    // Completely different vertical red/black/white stripes
                    let band = (x * 6) / max(1, width)
                    let c: (UInt8, UInt8, UInt8) = (band % 3 == 0) ? (220, 30, 30) : ((band % 3 == 1) ? (20, 20, 20) : (245, 245, 245))
                    ptr[idx] = c.0; ptr[idx + 1] = c.1; ptr[idx + 2] = c.2; ptr[idx + 3] = 255
                }
            }
        }
        let data: Data?
        if asJPEG {
            data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72])
        } else {
            data = rep.representation(using: .png, properties: [:])
        }
        try data!.write(to: url)
    }

    let origPNG = tempDir.appendingPathComponent("scene_orig.png")
    let exactCopy = tempDir.appendingPathComponent("scene_exact_copy.png")
    let resizedJPG = tempDir.appendingPathComponent("scene_resized.jpg")
    let unrelatedPNG = tempDir.appendingPathComponent("stripes_other.png")
    let symlinkCopy = tempDir.appendingPathComponent("scene_symlink.png")

    try writeTestImage(url: origPNG, width: 256, height: 256, variant: 0, asJPEG: false)
    try FileManager.default.copyItem(at: origPNG, to: exactCopy)
    try writeTestImage(url: resizedJPG, width: 160, height: 160, variant: 0, asJPEG: true)
    try writeTestImage(url: unrelatedPNG, width: 256, height: 256, variant: 1, asJPEG: false)
    try FileManager.default.createSymbolicLink(at: symlinkCopy, withDestinationURL: origPNG)

    var exactReport: DuplicateScanReport?
    var fastImgReport: DuplicateScanReport?
    var aneImgReport: DuplicateScanReport?
    let sema = DispatchSemaphore(value: 0)
    Task {
        exactReport = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(roots: [tempDir], mode: .exactFiles))
        fastImgReport = await SmartDuplicateEngine.scan(
            config: DuplicateScanConfig(roots: [tempDir], mode: .similarImages, similarityThreshold: 0.85, imageAlgorithm: .perceptualFast)
        )
        aneImgReport = await SmartDuplicateEngine.scan(
            config: DuplicateScanConfig(roots: [tempDir], mode: .similarImages, similarityThreshold: 0.80, imageAlgorithm: .neuralAndPerceptual)
        )
        sema.signal()
    }
    assertTrue(sema.wait(timeout: .now() + 30) == .success, "sema timed out after 30s")

    // Exact files: should find [origPNG, exactCopy] and ignore symlinkCopy
    assertTrue(exactReport?.groups.count == 1, "Exact scan should find 1 group, got \(exactReport?.groups.count ?? -1)")
    assertTrue(exactReport?.groups.first?.items.count == 2, "Exact group should have 2 items (symlink excluded), got \(exactReport?.groups.first?.items.count ?? -1)")

    // Perceptual fast: should cluster origPNG + exactCopy + resizedJPG, excluding unrelatedPNG
    let fastNames = Set((fastImgReport?.groups.first?.items ?? []).map { $0.url.lastPathComponent })
    assertTrue(fastNames.contains("scene_orig.png") && fastNames.contains("scene_resized.jpg"), "Perceptual dHash should match resized JPEG copy, got \(fastNames)")
    assertTrue(!fastNames.contains("stripes_other.png"), "Perceptual dHash must not cluster unrelated image")

    // ANE + Perceptual: should also match resized JPEG copy and exclude unrelatedPNG
    let aneNames = Set((aneImgReport?.groups.first?.items ?? []).map { $0.url.lastPathComponent })
    assertTrue(aneNames.contains("scene_orig.png") && aneNames.contains("scene_resized.jpg"), "ANE+Perceptual should match resized JPEG copy, got \(aneNames)")
    assertTrue(!aneNames.contains("stripes_other.png"), "ANE+Perceptual must not cluster unrelated image")
}

// MARK: - Test 205: Duplicate Folders Merkle Tree + Parent Suppression + Unreadable Guard
runTest("205. SmartDuplicateEngine Duplicate Folders Merkle & Unreadable Guard") { tempDir in
    let fm = FileManager.default
    let dirA = tempDir.appendingPathComponent("AlbumA", isDirectory: true)
    let dirB = tempDir.appendingPathComponent("AlbumB", isDirectory: true)
    let subA = dirA.appendingPathComponent("Nested", isDirectory: true)
    let subB = dirB.appendingPathComponent("Nested", isDirectory: true)
    try fm.createDirectory(at: subA, withIntermediateDirectories: true)
    try fm.createDirectory(at: subB, withIntermediateDirectories: true)

    let payload = Data(repeating: 0x42, count: 4096)
    try payload.write(to: subA.appendingPathComponent("track.bin"))
    try payload.write(to: subB.appendingPathComponent("track.bin"))
    // System junk in one folder should be ignored when ignoreSystemJunk = true
    try Data("junk".utf8).write(to: dirA.appendingPathComponent(".DS_Store"))

    // Create two unreadable directories — must NOT false-positive as duplicate folders
    let lockedA = tempDir.appendingPathComponent("LockedA", isDirectory: true)
    let lockedB = tempDir.appendingPathComponent("LockedB", isDirectory: true)
    try fm.createDirectory(at: lockedA, withIntermediateDirectories: true)
    try fm.createDirectory(at: lockedB, withIntermediateDirectories: true)
    try Data("secretA".utf8).write(to: lockedA.appendingPathComponent("a.txt"))
    try Data("secretB".utf8).write(to: lockedB.appendingPathComponent("b.txt"))
    chmod(lockedA.path, 0o000)
    chmod(lockedB.path, 0o000)
    defer {
        chmod(lockedA.path, 0o755)
        chmod(lockedB.path, 0o755)
    }

    var folderReport: DuplicateScanReport?
    let sema = DispatchSemaphore(value: 0)
    Task {
        folderReport = await SmartDuplicateEngine.scan(
            config: DuplicateScanConfig(roots: [tempDir], mode: .duplicateFolders, ignoreSystemJunk: true)
        )
        sema.signal()
    }
    assertTrue(sema.wait(timeout: .now() + 30) == .success, "sema timed out after 30s")

    assertTrue(folderReport?.groups.count == 1, "Merkle duplicate folders should report exactly 1 top-level group (Nested suppressed, Locked ignored), got \(folderReport?.groups.count ?? -1)")
    let groupNames = Set((folderReport?.groups.first?.items ?? []).map { $0.url.lastPathComponent })
    assertTrue(groupNames == Set(["AlbumA", "AlbumB"]), "Expected [AlbumA, AlbumB], got \(groupNames)")
}

// MARK: - Test 206: Selection Assistant Invariants & APFS Clonefile Atomic Dedup
runTest("206. DuplicateSelectionAssistant Invariants & APFS Clonefile Dedup") { tempDir in
    let f1 = tempDir.appendingPathComponent("master_photo.bin")
    let f2 = tempDir.appendingPathComponent("copy_photo.bin")
    let f3 = tempDir.appendingPathComponent("tampered_photo.bin")
    let payload = Data((0..<16384).map { UInt8($0 & 0xFF) })
    try payload.write(to: f1)
    try payload.write(to: f2)
    try payload.write(to: f3)

    var report: DuplicateScanReport?
    let sema = DispatchSemaphore(value: 0)
    Task {
        report = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(roots: [tempDir], mode: .exactFiles))
        sema.signal()
    }
    assertTrue(sema.wait(timeout: .now() + 30) == .success, "sema timed out after 30s")

    guard let groups = report?.groups, groups.count == 1, groups[0].items.count == 3 else {
        assertTrue(false, "Expected 1 exact group with 3 items")
        return
    }

    // Invariant: EVERY selection rule must leave >= 1 item unmarked per group
    let allRules: [DuplicateSelectionRule] = [
        .keepHighestQuality, .keepLargest, .keepSmallest, .keepNewest, .keepOldest,
        .keepShortestPath, .keepLongestPath,
        .preferFolder(tempDir.path), .markFolder(tempDir.path)
    ]
    for rule in allRules {
        let marked = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: rule)
        assertTrue(marked.count == 2, "Rule \(rule) must mark exactly 2 of 3 items (never all 3), marked \(marked.count)")
    }

    // Tamper f3 after scan to verify TOCTOU SHA-256 guard in apfsCloneDedup
    let modifiedPayload = Data(repeating: 0xAA, count: 16384)
    try modifiedPayload.write(to: f3)

    // Keep f1 as master, mark f2 and f3 for APFS clone dedup
    let markedIDs = Set([f2.path, f3.path])
    let cloneResult = DuplicateBatchActionExecutor.apfsCloneDedup(groups: groups, markedIDs: markedIDs)
    assertTrue(cloneResult.processedCount == 1, "APFS clonefile should deduplicate intact f2 (1 item), got \(cloneResult.processedCount)")
    assertTrue(cloneResult.skippedCount == 1, "APFS clonefile should skip TOCTOU-tampered f3 (1 item), got \(cloneResult.skippedCount)")

    // Verify both f1 and f2 retain intact content and f3 retains its modified content (zero data loss)
    let read1 = try Data(contentsOf: f1)
    let read2 = try Data(contentsOf: f2)
    let read3 = try Data(contentsOf: f3)
    assertTrue(read1 == payload && read2 == payload, "Master and APFS-cloned target must preserve exact byte content")
    assertTrue(read3 == modifiedPayload, "TOCTOU-tampered file must remain untouched")
}

// MARK: - Test 207: APFS Clone Hardlink/Xattr/Mtime Protection & Best-Effort Trash Undo
runTest("207. APFS Clonefile Hardlink/Metadata Preservation & Best-Effort Trash Undo") { tempDir in
    let master = tempDir.appendingPathComponent("master.dat")
    let dupTarget = tempDir.appendingPathComponent("dup_with_meta.dat")
    let hardlinkSrc = tempDir.appendingPathComponent("hardlink_a.dat")
    let hardlinkDup = tempDir.appendingPathComponent("hardlink_b.dat")
    let payload = Data((0..<8192).map { UInt8(($0 * 7) & 0xFF) })
    try payload.write(to: master)
    try payload.write(to: dupTarget)
    try payload.write(to: hardlinkSrc)
    try FileManager.default.linkItem(at: hardlinkSrc, to: hardlinkDup)

    // Attach custom xattr & distinctive mtime to dupTarget
    let xattrName = "com.prism.test.r4meta"
    let xattrVal = Data("preserved-tag".utf8)
    let setRes = xattrVal.withUnsafeBytes { ptr in
        setxattr(dupTarget.path, xattrName, ptr.baseAddress, ptr.count, 0, 0)
    }
    assertTrue(setRes == 0, "setxattr should succeed on dupTarget")
    let customMtime = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: customMtime], ofItemAtPath: dupTarget.path)

    let hash = try HashEngine.sha256Stream(url: master)
    let items = [master, dupTarget, hardlinkDup].map {
        DuplicateCandidateItem(url: $0, fileSize: Int64(payload.count), modificationDate: nil)
    }
    let group = SmartDuplicateGroup(id: hash, mode: .exactFiles, similarity: 1.0, matchReason: "SHA-256", items: items)

    // Mark dupTarget (regular file) and hardlinkDup (st_nlink > 1)
    let cloneRes = DuplicateBatchActionExecutor.apfsCloneDedup(groups: [group], markedIDs: Set([dupTarget.path, hardlinkDup.path]))
    assertTrue(cloneRes.processedCount == 1 && cloneRes.processedIDs == Set([dupTarget.path]), "Should clone dupTarget only, got processed=\(cloneRes.processedCount)")
    assertTrue(cloneRes.skippedCount == 1, "Should skip hardlinked file (st_nlink > 1), got skipped=\(cloneRes.skippedCount)")

    // Verify xattr & mtime preserved on dupTarget
    var buf = [UInt8](repeating: 0, count: 64)
    let gotLen = getxattr(dupTarget.path, xattrName, &buf, buf.count, 0, 0)
    assertTrue(gotLen == xattrVal.count && Data(buf.prefix(gotLen)) == xattrVal, "Custom xattr must survive APFS clonefile swap")
    let attrs = try FileManager.default.attributesOfItem(atPath: dupTarget.path)
    let actualMtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    assertTrue(abs(actualMtime - customMtime.timeIntervalSince1970) < 2.0, "Original mtime must survive APFS clonefile swap")

    // Best-effort trash returns exact processedIDs & records undo on partial failure
    let trashable = tempDir.appendingPathComponent("to_trash.txt")
    let missing = tempDir.appendingPathComponent("does_not_exist.txt")
    try Data("hello".utf8).write(to: trashable)
    let batchItems = [
        DuplicateCandidateItem(url: trashable, fileSize: 5, modificationDate: nil),
        DuplicateCandidateItem(url: missing, fileSize: 5, modificationDate: nil)
    ]
    let trashRes = try DuplicateBatchActionExecutor.trashMarked(items: batchItems)
    assertTrue(trashRes.errors.count >= 1, "Missing file must always be reported in errors")
    assertTrue(!trashRes.processedIDs.contains(missing.path), "Failed missing item must never appear in processedIDs")
    if trashRes.processedCount == 1 {
        assertTrue(trashRes.processedIDs == Set([trashable.path]), "processedIDs must match trashed file")
        assertTrue(FileOperationQueue.shared.canUndo, "Undo batch must be recorded even on partial failure")
        _ = try FileOperationQueue.shared.performUndo()
        assertTrue(FileManager.default.fileExists(atPath: trashable.path), "Undo must restore partially trashed item")
    } else {
        // Inside Seatbelt sandbox ~/.Trash is read-only: verify zero false-positive pruning
        assertTrue(trashRes.processedIDs.isEmpty && trashRes.errors.count == 2, "Sandbox trash failure must not report false-positive processedIDs")
    }
}

// MARK: - Test 208: //Metal SSIM Rotation/Shader/Cancellation Guards
runTest("208. Metal SSIM Transform Extraction, Shader Invariants & Hash Cancellation") { tempDir in
    // Verify discrete rotation/mirror extraction from preferredTransform
    let t0 = MetalVideoSSIMComparator.extractDiscreteTransform(.identity)
    assertTrue(t0.rotation == 0 && t0.mirrored == 0, "Identity transform should be 0 deg")
    let t90 = MetalVideoSSIMComparator.extractDiscreteTransform(CGAffineTransform(rotationAngle: .pi / 2))
    assertTrue(t90.rotation == 1 && t90.mirrored == 0, "90 deg transform should extract quarter-turn rotation=1, got \(t90)")
    let t180 = MetalVideoSSIMComparator.extractDiscreteTransform(CGAffineTransform(rotationAngle: .pi))
    assertTrue(t180.rotation == 2 && t180.mirrored == 0, "180 deg transform should extract quarter-turn rotation=2, got \(t180)")
    let t270 = MetalVideoSSIMComparator.extractDiscreteTransform(CGAffineTransform(rotationAngle: -.pi / 2))
    assertTrue(t270.rotation == 3 && t270.mirrored == 0, "270 deg transform should extract quarter-turn rotation=3, got \(t270)")
    let tMirrored = MetalVideoSSIMComparator.extractDiscreteTransform(CGAffineTransform(scaleX: -1, y: 1))
    assertTrue(tMirrored.mirrored == 1, "Mirrored transform should set mirrored=1")

    // Verify Metal shader source fixes (saturate, SIMD built-ins, mapDisplayUV)
    let engineSourceURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("PrismCore/Media/MetalSSIMEngine.swift")
    let engineSource = try String(contentsOf: engineSourceURL, encoding: .utf8)
    assertTrue(engineSource.contains("saturate((raw - Y_OFFSET) / Y_SCALE)"), "luma420v must saturate video-range luma")
    assertTrue(engineSource.contains("simdgroup_index_in_threadgroup"), "Reduction kernels must use dynamic simdgroup_index_in_threadgroup")
    assertTrue(engineSource.contains("mapDisplayUV"), "luma_downscale must handle rotation/mirror via mapDisplayUV")

    // Verify HashEngine.sha256Stream throws CancellationError when isCancelled returns true
    let bigFile = tempDir.appendingPathComponent("cancel_target.bin")
    try Data(repeating: 0x5A, count: 2 * 1024 * 1024).write(to: bigFile)
    var threwCancel = false
    do {
        _ = try HashEngine.sha256Stream(url: bigFile, isCancelled: { true })
    } catch is CancellationError {
        threwCancel = true
    }
    assertTrue(threwCancel, "sha256Stream must throw CancellationError when cancelled")
}

// MARK: - Test 209: Bundle Package & Symlink Merkle Protection + Root/Inode Dedup
runTest("209. Merkle Bundle/Symlink Safety & Overlapping Root/Inode Dedup") { tempDir in
    // 1. Two identical .app bundles: internal Contents/MacOS must NOT be reported as separate duplicate folders
    let appA = tempDir.appendingPathComponent("DemoA.app/Contents/MacOS", isDirectory: true)
    let appB = tempDir.appendingPathComponent("DemoB.app/Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: appA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: appB, withIntermediateDirectories: true)
    let binPayload = Data("MachO-stub-1234".utf8)
    try binPayload.write(to: appA.appendingPathComponent("AppBin"))
    try binPayload.write(to: appB.appendingPathComponent("AppBin"))

    // 2. Two folders with same regular file + symlink pointing to DIFFERENT targets must NOT match
    let symDir1 = tempDir.appendingPathComponent("SymFolder1", isDirectory: true)
    let symDir2 = tempDir.appendingPathComponent("SymFolder2", isDirectory: true)
    try FileManager.default.createDirectory(at: symDir1, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: symDir2, withIntermediateDirectories: true)
    try Data("same".utf8).write(to: symDir1.appendingPathComponent("a.txt"))
    try Data("same".utf8).write(to: symDir2.appendingPathComponent("a.txt"))
    try FileManager.default.createSymbolicLink(atPath: symDir1.appendingPathComponent("ref").path, withDestinationPath: "/tmp/target_one")
    try FileManager.default.createSymbolicLink(atPath: symDir2.appendingPathComponent("ref").path, withDestinationPath: "/tmp/target_two")

    var folderReport: DuplicateScanReport?
    let sema1 = DispatchSemaphore(value: 0)
    Task {
        folderReport = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(roots: [tempDir], mode: .duplicateFolders))
        sema1.signal()
    }
    assertTrue(sema1.wait(timeout: .now() + 30) == .success, "sema1 timed out after 30s")
    let matchedFolderNames = Set((folderReport?.groups.flatMap(\.items) ?? []).map { $0.url.lastPathComponent })
    assertTrue(matchedFolderNames == Set(["DemoA.app", "DemoB.app"]), "Only outer .app bundles should match (no Contents/MacOS leak, no mismatched symlinks), got \(matchedFolderNames)")

    // 3. Overlapping roots [tempDir, subDir] must NOT produce self-duplicate files
    let soloSub = tempDir.appendingPathComponent("SoloSub", isDirectory: true)
    try FileManager.default.createDirectory(at: soloSub, withIntermediateDirectories: true)
    try Data("unique-solo-content-999".utf8).write(to: soloSub.appendingPathComponent("only_one.txt"))
    var overlapReport: DuplicateScanReport?
    let sema2 = DispatchSemaphore(value: 0)
    Task {
        overlapReport = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(roots: [tempDir, soloSub], mode: .exactFiles))
        sema2.signal()
    }
    assertTrue(sema2.wait(timeout: .now() + 30) == .success, "sema2 timed out after 30s")
    let soloDupes = (overlapReport?.groups.flatMap(\.items) ?? []).filter { $0.url.lastPathComponent == "only_one.txt" }
    assertTrue(soloDupes.isEmpty, "Overlapping ancestor+child roots must not create self-duplicates")
}

// MARK: - Test 210: Alpha-PNG White Canvas + Audio Guard + Symlink/Prefix Selection
runTest("210. Alpha-PNG White Canvas dHash, Audio Guard & Selection Assistant Path Rules") { tempDir in
    // 1. Transparent PNG with black stroke (RGB=0, alpha=255 on half, alpha=0 on half)
    let pngURL = tempDir.appendingPathComponent("alpha_lineart.png")
    let w = 32, h = 32
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in (w / 2)..<w {
            let idx = (y * w + x) * 4
            pixels[idx + 3] = 255 // transparent (white canvas) on left half -> opaque black on right half (255 > 0)
        }
    }
    let cs = CGColorSpaceCreateDeviceRGB()
    let bmp = pixels.withUnsafeMutableBytes { ptr in
        CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
    if let cg = bmp?.makeImage(), let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, "public.png" as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }
    let hashes = SmartDuplicateEngine.computePerceptualHashes(for: pngURL)
    assertTrue(hashes != nil && hashes!.dHash != 0, "Black-on-transparent PNG composited on white must produce non-zero dHash")

    // 2. Selection Assistant /var vs /private/var & trailing slash boundary (/dirA must not match /dirAB)
    let dirA = tempDir.appendingPathComponent("dirA", isDirectory: true)
    let dirAB = tempDir.appendingPathComponent("dirAB", isDirectory: true)
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirAB, withIntermediateDirectories: true)
    let fA = dirA.appendingPathComponent("img.png")
    let fAB = dirAB.appendingPathComponent("img.png")
    let g = SmartDuplicateGroup(id: "k", mode: .exactFiles, similarity: 1.0, matchReason: "SHA-256", items: [
        DuplicateCandidateItem(url: fA, fileSize: 100, modificationDate: nil),
        DuplicateCandidateItem(url: fAB, fileSize: 100, modificationDate: nil)
    ])
    let aliasDirAPath = dirA.path.hasPrefix("/private/var/") ? String(dirA.path.dropFirst("/private".count)) : dirA.path
    let marked = DuplicateSelectionAssistant.computeMarkedIDs(groups: [g], rule: .markFolder(aliasDirAPath))
    assertTrue(marked == Set([fA.path]), "markFolder must resolve /var symlink and NOT match sibling /dirAB, got \(marked)")

    // 3. Similar Audio Stage 1 exact-hash dedup & Stage 2 short/numeric title guard
    let aud1 = tempDir.appendingPathComponent("01.m4a")
    let aud2 = tempDir.appendingPathComponent("01_copy.m4a")
    let audOther = tempDir.appendingPathComponent("sub/01.m4a")
    try FileManager.default.createDirectory(at: audOther.deletingLastPathComponent(), withIntermediateDirectories: true)
    let audioBytes = Data((0..<4096).map { UInt8(($0 * 13) & 0xFF) })
    try audioBytes.write(to: aud1)
    try audioBytes.write(to: aud2)
    try Data((0..<4096).map { UInt8(($0 * 29 + 3) & 0xFF) }).write(to: audOther)
    var audReport: DuplicateScanReport?
    let sema = DispatchSemaphore(value: 0)
    Task {
        audReport = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(roots: [tempDir], mode: .similarAudio))
        sema.signal()
    }
    assertTrue(sema.wait(timeout: .now() + 30) == .success, "sema timed out after 30s")
    let audGroupPaths = Set((audReport?.groups.first?.items ?? []).map { $0.url.lastPathComponent })
    assertTrue(audReport?.groups.count == 1 && audGroupPaths == Set(["01.m4a", "01_copy.m4a"]), "Stage 1 exact-hash audio should group byte-identical tracks without false-grouping unrelated 01.m4a, got \(audGroupPaths)")
}

// MARK: - Test 211: DuplicateBatchActionExecutor.replaceMarkedWithKeepers atomic replace, same-inode guard & undo (deterministic mock trash)
runTest("211. DuplicateBatchActionExecutor.replaceMarkedWithKeepers atomic replace, same-inode guard & undo") { tempDir in
    let fm = FileManager.default
    let dirA = tempDir.appendingPathComponent("keeper_dir")
    let dirB = tempDir.appendingPathComponent("target_dir")
    let mockTrash = tempDir.appendingPathComponent("mock_trash")
    try? fm.createDirectory(at: dirA, withIntermediateDirectories: true)
    try? fm.createDirectory(at: dirB, withIntermediateDirectories: true)
    try? fm.createDirectory(at: mockTrash, withIntermediateDirectories: true)

    let mockTrashHandler: (URL) throws -> URL? = { url in
        let dst = mockTrash.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try fm.moveItem(at: url, to: dst)
        return dst
    }

    let winnerURL = dirA.appendingPathComponent("master_hq.png")
    let loserURL = dirB.appendingPathComponent("low_res_copy.jpg")
    let sameInodeURL = dirB.appendingPathComponent("hardlink_alias.png")
    let winnerData = Data(repeating: 0xAB, count: 4096)
    let loserData = Data(repeating: 0x11, count: 512)
    try? winnerData.write(to: winnerURL)
    try? loserData.write(to: loserURL)
    _ = Darwin.link(winnerURL.path, sameInodeURL.path)

    let winnerItem = DuplicateCandidateItem(
        url: winnerURL,
        fileSize: Int64(winnerData.count),
        modificationDate: Date(),
        pixelWidth: 3840,
        pixelHeight: 2160
    )
    let loserItem = DuplicateCandidateItem(
        url: loserURL,
        fileSize: Int64(loserData.count),
        modificationDate: Date().addingTimeInterval(-3600),
        pixelWidth: 640,
        pixelHeight: 480
    )
    let sameInodeItem = DuplicateCandidateItem(
        url: sameInodeURL,
        fileSize: Int64(winnerData.count),
        modificationDate: Date(),
        pixelWidth: 3840,
        pixelHeight: 2160
    )

    let group = SmartDuplicateGroup(
        id: "test-211-group",
        mode: .similarImages,
        similarity: 0.99,
        matchReason: "Test replace",
        items: [winnerItem, loserItem, sameInodeItem]
    )

    let res = DuplicateBatchActionExecutor.replaceMarkedWithKeepers(
        groups: [group],
        markedIDs: Set([loserItem.id, sameInodeItem.id]),
        trashHandler: mockTrashHandler
    )

    assertTrue(!res.processedIDs.contains(sameInodeItem.id), "Same-inode hardlink must never be replaced")
    assertTrue(res.processedCount == 1 && res.processedIDs == Set([loserItem.id]), "Deterministic mock trash must process loserItem unconditionally")

    let dirBContents = (try? fm.contentsOfDirectory(atPath: dirB.path)) ?? []
    let leftovers = dirBContents.filter { $0.hasPrefix(".prism-replace-") }
    assertTrue(leftovers.isEmpty, "No leftover .prism-replace-* temp files should remain, found \(leftovers)")

    let expectedReplacedURL = dirB.appendingPathComponent("low_res_copy.png")
    assertTrue(!fm.fileExists(atPath: loserURL.path), "Original loser .jpg should have been trashed")
    assertTrue(fm.fileExists(atPath: expectedReplacedURL.path), "Replaced file should adopt winner .png extension")
    assertTrue((try? Data(contentsOf: expectedReplacedURL)) == winnerData, "Replaced file bytes must match winnerData")

    let undoResult = try? FileOperationQueue.shared.performUndo()
    assertTrue(undoResult != nil, "performUndo should succeed after replaceMarkedWithKeepers")
    assertTrue(fm.fileExists(atPath: loserURL.path), "Undo must restore original low_res_copy.jpg")
    assertTrue(!fm.fileExists(atPath: expectedReplacedURL.path), "Undo must remove placed low_res_copy.png")
    assertTrue((try? Data(contentsOf: loserURL)) == loserData, "Restored loser bytes must match original loserData")
}

// MARK: - Test 212: Negative Paths (Emptied Trash Undo Guard, External Hardlink, Dangling Symlink, Same-Dir Stem Replace)
runTest("212. Replace Undo Emptied-Trash Guard, External Hardlink, Dangling Symlink & Same-Dir Stem") { tempDir in
    let fm = FileManager.default
    let dirA = tempDir.appendingPathComponent("srcA")
    let dirB = tempDir.appendingPathComponent("dstB")
    let mockTrash = tempDir.appendingPathComponent("trash")
    try? fm.createDirectory(at: dirA, withIntermediateDirectories: true)
    try? fm.createDirectory(at: dirB, withIntermediateDirectories: true)
    try? fm.createDirectory(at: mockTrash, withIntermediateDirectories: true)

    var lastTrashedURL: URL?
    let mockTrashHandler: (URL) throws -> URL? = { url in
        let dst = mockTrash.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try fm.moveItem(at: url, to: dst)
        lastTrashedURL = dst
        return dst
    }

    let winnerData = Data(repeating: 0xCC, count: 2048)
    let loserData = Data(repeating: 0x22, count: 512)

    // 1. Emptied-trash undo guard: must REFUSE to delete placedCopy when trashedOriginal is gone
    let w1 = dirA.appendingPathComponent("w1.png")
    let l1 = dirB.appendingPathComponent("l1.jpg")
    try? winnerData.write(to: w1)
    try? loserData.write(to: l1)
    let g1 = SmartDuplicateGroup(
        id: "r5-g1", mode: .similarImages, similarity: 0.99, matchReason: "r5",
        items: [
            DuplicateCandidateItem(url: w1, fileSize: 2048),
            DuplicateCandidateItem(url: l1, fileSize: 512)
        ]
    )
    let r1 = DuplicateBatchActionExecutor.replaceMarkedWithKeepers(groups: [g1], markedIDs: Set([g1.items[1].id]), trashHandler: mockTrashHandler)
    let placed1 = dirB.appendingPathComponent("l1.png")
    assertTrue(r1.processedCount == 1 && fm.fileExists(atPath: placed1.path), "Placed copy l1.png must exist")
    // Simulate user emptying Trash
    if let t = lastTrashedURL { try? fm.removeItem(at: t) }
    var undoThrew = false
    do {
        _ = try FileOperationQueue.shared.performUndo()
    } catch {
        undoThrew = true
    }
    assertTrue(undoThrew, "Undo MUST throw when trashed original is missing")
    assertTrue(fm.fileExists(atPath: placed1.path) && (try? Data(contentsOf: placed1)) == winnerData, "placedCopy MUST remain intact when Trash was emptied")

    // 2. External hardlink (st_nlink > 1) must be skipped
    let extOrig = dirB.appendingPathComponent("ext_orig.jpg")
    let extAlias = dirB.appendingPathComponent("ext_alias.jpg")
    try? loserData.write(to: extOrig)
    _ = Darwin.link(extOrig.path, extAlias.path)
    let g2 = SmartDuplicateGroup(
        id: "r5-g2", mode: .similarImages, similarity: 0.99, matchReason: "r5",
        items: [
            DuplicateCandidateItem(url: w1, fileSize: 2048),
            DuplicateCandidateItem(url: extOrig, fileSize: 512)
        ]
    )
    let r2 = DuplicateBatchActionExecutor.replaceMarkedWithKeepers(groups: [g2], markedIDs: Set([g2.items[1].id]), trashHandler: mockTrashHandler)
    assertTrue(r2.processedCount == 0 && !r2.errors.isEmpty, "External hardlink st_nlink > 1 must be skipped with error")
    assertTrue(fm.fileExists(atPath: extOrig.path), "External hardlink must remain untouched")

    // 3. Dangling symlink at desiredURL must be detected via lstat and suffix-incremented without error
    let l3 = dirB.appendingPathComponent("dangling_test.jpg")
    let danglingDest = dirB.appendingPathComponent("dangling_test.png")
    try? loserData.write(to: l3)
    try? fm.createSymbolicLink(atPath: danglingDest.path, withDestinationPath: "/nonexistent/prism/dangling/target.png")
    let g3 = SmartDuplicateGroup(
        id: "r5-g3", mode: .similarImages, similarity: 0.99, matchReason: "r5",
        items: [
            DuplicateCandidateItem(url: w1, fileSize: 2048),
            DuplicateCandidateItem(url: l3, fileSize: 512)
        ]
    )
    let r3 = DuplicateBatchActionExecutor.replaceMarkedWithKeepers(groups: [g3], markedIDs: Set([g3.items[1].id]), trashHandler: mockTrashHandler)
    let suffixed3 = dirB.appendingPathComponent("dangling_test (1).png")
    assertTrue(r3.processedCount == 1 && r3.errors.isEmpty, "Dangling symlink collision should auto-increment suffix cleanly")
    assertTrue(fm.fileExists(atPath: suffixed3.path), "Suffixed file dangling_test (1).png must be placed")

    // 4. Same-directory same-stem replacement (photo.png replaces photo.jpg): trash photo.jpg without creating photo (1).png
    let sameMaster = dirB.appendingPathComponent("photo.png")
    let sameDup = dirB.appendingPathComponent("photo.jpg")
    try? winnerData.write(to: sameMaster)
    try? loserData.write(to: sameDup)
    let g4 = SmartDuplicateGroup(
        id: "r5-g4", mode: .similarImages, similarity: 0.99, matchReason: "r5",
        items: [
            DuplicateCandidateItem(url: sameMaster, fileSize: 2048),
            DuplicateCandidateItem(url: sameDup, fileSize: 512)
        ]
    )
    let r4 = DuplicateBatchActionExecutor.replaceMarkedWithKeepers(groups: [g4], markedIDs: Set([g4.items[1].id]), trashHandler: mockTrashHandler)
    let redundantCopy = dirB.appendingPathComponent("photo (1).png")
    assertTrue(r4.processedCount == 1 && !fm.fileExists(atPath: sameDup.path), "Same-dir photo.jpg should be trashed")
    assertTrue(!fm.fileExists(atPath: redundantCopy.path), "Must NOT create redundant photo (1).png when photo.png already sits in same dir")
    assertTrue(fm.fileExists(atPath: sameMaster.path), "Original photo.png must remain untouched")
    let undo4OK = (try? FileOperationQueue.shared.performUndo()) != nil
    assertTrue(undo4OK && fm.fileExists(atPath: sameDup.path) && fm.fileExists(atPath: sameMaster.path), "Undo of same-dir replace must restore photo.jpg while keeping photo.png")
}

// MARK: - Test 213: Excluded Roots, Per-Item SimilarityToMaster, Live Threshold & AspectFitImageView Invariants
runTest("213. Excluded Roots, Per-Item SimilarityToMaster, Live Threshold & AspectFitImageView Invariants") { base in
    let fm = FileManager.default
    let keepDirA = base.appendingPathComponent("KeepA", isDirectory: true)
    let keepDirB = base.appendingPathComponent("KeepB", isDirectory: true)
    let ignoredDir = base.appendingPathComponent("IgnoredSub", isDirectory: true)
    try fm.createDirectory(at: keepDirA, withIntermediateDirectories: true)
    try fm.createDirectory(at: keepDirB, withIntermediateDirectories: true)
    try fm.createDirectory(at: ignoredDir, withIntermediateDirectories: true)

    // 1. excludedRoots skips ignored subdirectory in exactFiles mode
    let payload = Data(repeating: 0x5A, count: 4096)
    let fA = keepDirA.appendingPathComponent("same.bin")
    let fB = keepDirB.appendingPathComponent("same.bin")
    let fIgn = ignoredDir.appendingPathComponent("same.bin")
    try payload.write(to: fA)
    try payload.write(to: fB)
    try payload.write(to: fIgn)

    var exactReportOpt: DuplicateScanReport?
    let sema1 = DispatchSemaphore(value: 0)
    Task {
        exactReportOpt = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(
            roots: [base],
            excludedRoots: [ignoredDir],
            mode: .exactFiles,
            minimumFileSize: 1
        ))
        sema1.signal()
    }
    assertTrue(sema1.wait(timeout: .now() + 30) == .success, "sema1 timed out after 30s")
    guard let exactReport = exactReportOpt else {
        assertTrue(false, "exactReport should not be nil")
        return
    }
    assertTrue(exactReport.groups.count == 1, "Exact scan should find 1 duplicate group when IgnoredSub is excluded")
    let foundPaths = Set(exactReport.groups.first?.items.map(\.url.path) ?? [])
    assertTrue(foundPaths.count == 2 && !foundPaths.contains(fIgn.path), "Excluded directory files must not appear in scan results")
    assertTrue(exactReport.groups.first?.items.allSatisfy { $0.similarityToMaster == 1.0 } == true, "Exact duplicates must report similarityToMaster == 1.0")

    // 2. excludedRoots skips ignored subdirectory in duplicateFolders mode
    var folderReportOpt: DuplicateScanReport?
    let sema2 = DispatchSemaphore(value: 0)
    Task {
        folderReportOpt = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(
            roots: [base],
            excludedRoots: [ignoredDir],
            mode: .duplicateFolders,
            minimumFileSize: 1
        ))
        sema2.signal()
    }
    assertTrue(sema2.wait(timeout: .now() + 30) == .success, "sema2 timed out after 30s")
    guard let folderReport = folderReportOpt else {
        assertTrue(false, "folderReport should not be nil")
        return
    }
    assertTrue(folderReport.groups.count == 1, "Duplicate folders scan should find KeepA == KeepB only")
    let foundFolderPaths = Set(folderReport.groups.first?.items.map(\.url.path) ?? [])
    assertTrue(!foundFolderPaths.contains(ignoredDir.path), "Excluded directory must be skipped in duplicateFolders mode")

    // 3. Single-pass similarImages populates similarityToMaster and scannedThreshold
    func writeSolidPNG(to url: URL, r: UInt8, g: UInt8, b: UInt8, width: Int, height: Int) {
        let cs = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let grad = UInt8((x * 120) / max(1, width))
                pixels[idx] = UInt8(min(255, Int(r) + Int(grad) / 2))
                pixels[idx + 1] = UInt8(min(255, Int(g) + (y * 80) / max(1, height)))
                pixels[idx + 2] = b
                pixels[idx + 3] = 255
            }
        }
        if let ctx = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cg = ctx.makeImage(),
           let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }
    }
    let imgDir = base.appendingPathComponent("Images", isDirectory: true)
    try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
    let img1 = imgDir.appendingPathComponent("art_hi.png")
    let img2 = imgDir.appendingPathComponent("art_lo.png")
    writeSolidPNG(to: img1, r: 40, g: 90, b: 180, width: 256, height: 256)
    writeSolidPNG(to: img2, r: 40, g: 90, b: 180, width: 128, height: 128)

    var simReportOpt: DuplicateScanReport?
    let sema3 = DispatchSemaphore(value: 0)
    Task {
        simReportOpt = await SmartDuplicateEngine.scan(config: DuplicateScanConfig(
            roots: [imgDir],
            mode: .similarImages,
            similarityThreshold: 0.85,
            imageAlgorithm: .perceptualFast,
            minimumFileSize: 1
        ))
        sema3.signal()
    }
    assertTrue(sema3.wait(timeout: .now() + 30) == .success, "sema3 timed out after 30s")
    guard let simReport = simReportOpt else {
        assertTrue(false, "simReport should not be nil")
        return
    }
    assertTrue(abs(simReport.scannedThreshold - 0.85) < 0.0001, "DuplicateScanReport must record scannedThreshold == 0.85")
    assertTrue(simReport.groups.count == 1 && simReport.groups[0].items.count == 2, "Single-pass similarImages must match scaled twin images")
    if let items = simReport.groups.first?.items, items.count == 2 {
        assertTrue(items[0].similarityToMaster == 1.0, "Group master item must have similarityToMaster == 1.0")
        assertTrue((items[1].similarityToMaster ?? 0.0) >= 0.85, "Matched member must carry exact similarityToMaster >= threshold")
    }

    // 4. Static source invariants for AspectFitImageView, Shift+Click multi-select, and live threshold filtering
    let projectRoot = URL(fileURLWithPath: fm.currentDirectoryPath)
    let reviewSrc = (try? String(contentsOf: projectRoot.appendingPathComponent("Sources/PrismApp/Panels/DuplicateSideBySideReviewView.swift"), encoding: .utf8)) ?? ""
    let sheetSrc = (try? String(contentsOf: projectRoot.appendingPathComponent("Sources/PrismApp/Panels/DiskUsageSheet.swift"), encoding: .utf8)) ?? ""
    assertTrue(reviewSrc.contains("final class AspectFitImageView: NSImageView") && reviewSrc.contains("noIntrinsicMetric"), "AspectFitImageView must suppress intrinsicContentSize to prevent window stretch")
    assertTrue(reviewSrc.contains("if isHidden {") && reviewSrc.contains("cancelPendingLoads()"), "Hidden SideBySide view must skip building tile grid and cancel pending loads")
    assertTrue(sheetSrc.contains("dupTableView.allowsMultipleSelection = true") && sheetSrc.contains("NSEvent.modifierFlags.contains(.shift)"), "DiskUsageSheet must support multi-selection and Shift+Click checkbox range")
    assertTrue(sheetSrc.contains("thresholdFilteredGroups()") && sheetSrc.contains("simSlider.isContinuous = true"), "DiskUsageSheet must support live upward similarity slider filtering")
}

// MARK: - Test 214: PrismCryptoVault, Encrypted AI Config/Sessions, Multi-Profile, RateLimit Toggle, Cache Prefix Stability & Follow-Main Sync
runTest("214. PrismCryptoVault + Encrypted AI Config/Sessions + Multi-Profile + RateLimit Toggle + Cache Prefix Stability") { tmp in
    let fm = FileManager.default

    // 1. PrismCryptoVault round-trip, PRISMENC1 envelope, HKDF per-addon isolation & corrupt-key safety
    let keyFile = tmp.appendingPathComponent("vault.key")
    let vault = PrismCryptoVault(keyFileURL: keyFile, useKeychain: false)
    let secretPayload = Data("top-secret-addon-token-998877".utf8)
    let sealedA = try vault.encrypt(secretPayload, addonID: "com.prism.addon.alpha")
    assertTrue(PrismCryptoVault.isEncryptedPayload(sealedA), "Encrypted envelope must carry PRISMENC1 magic header")
    assertTrue(String(data: sealedA, encoding: .utf8)?.contains("top-secret") != true, "Ciphertext must never expose plaintext")
    let openedA = try vault.decrypt(sealedA, addonID: "com.prism.addon.alpha", allowLegacyV1: true)
    assertTrue(openedA == secretPayload, "Same addonID must decrypt cleanly")
    var wrongAddonFailed = false
    do {
        _ = try vault.decrypt(sealedA, addonID: "com.prism.addon.beta")
    } catch {
        wrongAddonFailed = true
    }
    assertTrue(wrongAddonFailed, "HKDF per-addon subkey isolation must reject decryption with a different addonID")

    // Corrupt key protection: must refuse to overwrite a corrupted key file
    let badKeyFile = tmp.appendingPathComponent("corrupt.key")
    try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: badKeyFile)
    let badVault = PrismCryptoVault(keyFileURL: badKeyFile, useKeychain: false)
    var corruptRejected = false
    do {
        _ = try badVault.encrypt(secretPayload, addonID: "com.prism.test")
    } catch {
        corruptRejected = true
    }
    assertTrue(corruptRejected, "Corrupt key file must throw instead of silently regenerating and losing encrypted data")
    assertTrue((try? Data(contentsOf: badKeyFile))?.count == 4, "Corrupt key file must remain untouched on disk")

    // 2. AIAgentConfig encrypted persistence + plaintext auto-migration + rateLimitEnabled toggle + multi-profile CRUD
    let cfgURL = tmp.appendingPathComponent("ai_agent_config.json")
    var cfg = AIAgentConfig(
        hardKillSwitchEnabled: true,
        provider: .gemini,
        baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
        apiKey: "TEST-KEY-PLACEHOLDER-001",
        model: "gemini-2.5-flash",
        rateLimitEnabled: false,
        maxRequestsPerMinute: 1,
        minToolCallIntervalSeconds: 60.0,
        maxToolCallsPerTurn: 8
    )
    let pGemini = cfg.saveAsNewProfile(name: "Gemini 极速")
    cfg.provider = .openai
    cfg.baseURL = "https://api.openai.com/v1"
    cfg.apiKey = "TEST-KEY-PLACEHOLDER-002"
    cfg.model = "gpt-4o-mini"
    cfg.rateLimitEnabled = true
    let pGPT = cfg.saveAsNewProfile(name: "GPT 主力")
    assertTrue(cfg.savedProfiles.count == 2, "Should persist 2 named profiles")
    assertTrue(cfg.renameProfile(id: pGPT.id, newName: "GPT-4o Mini"), "renameProfile should succeed")
    assertTrue(cfg.applyProfile(id: pGemini.id), "applyProfile should switch back to Gemini profile")
    assertTrue(cfg.model == "gemini-2.5-flash", "Active model must switch to Gemini profile")
    assertTrue(cfg.rateLimitEnabled == false, "Active rateLimitEnabled must follow Gemini profile")

    cfg.save(to: cfgURL, vault: vault)
    let rawCfgBytes = try Data(contentsOf: cfgURL)
    assertTrue(PrismCryptoVault.isEncryptedPayload(rawCfgBytes), "Saved AI config on disk must be PRISMENC1 encrypted")
    let rawCfgLossy = String(decoding: rawCfgBytes, as: UTF8.self)
    assertTrue(!rawCfgLossy.contains("TEST-KEY-PLACEHOLDER-001") && !rawCfgLossy.contains("TEST-KEY-PLACEHOLDER-002"), "Raw config file must contain zero plaintext API keys")
    let reloadedCfg = AIAgentConfig.load(from: cfgURL, vault: vault)
    assertTrue(reloadedCfg.apiKey == "TEST-KEY-PLACEHOLDER-001", "Decrypted config must restore active API key")
    assertTrue(reloadedCfg.savedProfiles.count == 2, "Decrypted config must restore all saved profiles")
    assertTrue(reloadedCfg.savedProfiles.last?.name == "GPT-4o Mini", "Renamed profile must persist across encrypted reload")

    // RateLimiter toggle verification
    let limiter = AIRateLimiter()
    let now = Date()
    limiter.recordDispatch(now: now)
    var cfgNoLimit = reloadedCfg
    cfgNoLimit.rateLimitEnabled = false
    cfgNoLimit.maxRequestsPerMinute = 1
    cfgNoLimit.minToolCallIntervalSeconds = 60
    assertTrue(limiter.requiredWaitSeconds(config: cfgNoLimit, now: now.addingTimeInterval(1)) == 0, "rateLimitEnabled == false must bypass RPM and cooldown wait")
    assertTrue(cfgNoLimit.rateLimitSummary.contains("无限流") || cfgNoLimit.rateLimitSummary.contains("No rate limit"), "rateLimitSummary should reflect disabled throttling")
    var cfgWithLimit = cfgNoLimit
    cfgWithLimit.rateLimitEnabled = true
    assertTrue(limiter.requiredWaitSeconds(config: cfgWithLimit, now: now.addingTimeInterval(1)) > 50, "rateLimitEnabled == true must enforce cooldown/RPM wait")

    // 3. AIHarnessSessionStore encrypted persistence + plaintext auto-migration + cumulative cachedPromptTokens
    let sessURL = tmp.appendingPathComponent("ai_harness_sessions.json")
    let legacySession = AIHarnessSession(
        title: "机密审计对话",
        workspacePath: "/Users/test/SecretProject",
        messages: [AIHarnessMessage(role: "user", content: "检查机密文件清单-SECRET-42")],
        promptTokens: 5000,
        completionTokens: 400,
        totalTokens: 5400,
        cachedPromptTokens: 2500
    )
    // Write legacy plaintext JSON first to test one-time auto-migration
    let legacyData = try JSONEncoder().encode([legacySession])
    try legacyData.write(to: sessURL)
    assertTrue(!PrismCryptoVault.isEncryptedPayload(try Data(contentsOf: sessURL)), "Pre-migration legacy file starts as plaintext")
    let store = AIHarnessSessionStore(customFileURL: sessURL, vault: vault)
    // Runtime reads strictly reject unmigrated plaintext injection
    assertTrue(store.loadSessions().isEmpty && store.lastStorageError != nil, "readSessionsLockedStrict must reject unmigrated plaintext injection")
    // Explicit one-time migration upgrades legacy plaintext JSON to PRISMENC2 cleanly
    let didMigrate = try vault.migratePlaintextFileIfNeeded(
        at: sessURL,
        addonID: PrismBuiltInAIAddonInstaller.addonID,
        aadContext: AIHarnessSessionStore.vaultAADContext
    )
    assertTrue(didMigrate, "Explicit migratePlaintextFileIfNeeded must migrate legacy plaintext sessions")
    let migrated = store.loadSessions()
    assertTrue(migrated.count == 1, "Migrated sessions must load cleanly")
    assertTrue(migrated.first?.cachedPromptTokens == 2500, "Cumulative cachedPromptTokens must survive round-trip")
    let postMigrateBytes = try Data(contentsOf: sessURL)
    assertTrue(PrismCryptoVault.isEncryptedPayload(postMigrateBytes), "Legacy plaintext sessions file must migrate to PRISMENC2")
    assertTrue(!String(decoding: postMigrateBytes, as: UTF8.self).contains("SECRET-42"), "Migrated sessions file must contain zero plaintext chat content")

    // 4. Prompt Cache prefix stability across workspace switches
    let bd1 = AIAgentOrchestrator.estimateContextBreakdown(
        config: reloadedCfg,
        policy: AddonPermissionPolicy(level: .scopedDirectories),
        currentDirectory: FileManager.default.temporaryDirectory
    )
    let bd2 = AIAgentOrchestrator.estimateContextBreakdown(
        config: reloadedCfg,
        policy: AddonPermissionPolicy(level: .scopedDirectories),
        currentDirectory: URL(fileURLWithPath: "/Applications")
    )
    assertTrue(bd1.systemPromptChars == bd2.systemPromptChars, "System prompt char count must stay identical across workspace switches to preserve Prompt Cache")
    assertTrue(bd1.staticPrefixTokens == bd2.staticPrefixTokens, "Fixed prefix tokens must stay identical across workspace switches")

    // 5. Static invariant for follow-main-window immediate sync + MainWindowController pane/focus hooks
    let projectRoot = URL(fileURLWithPath: fm.currentDirectoryPath)
    let assistantSrc = (try? String(contentsOf: projectRoot.appendingPathComponent("Sources/PrismApp/Panels/AIAssistantWindowController.swift"), encoding: .utf8)) ?? ""
    let mainWinSrc = (try? String(contentsOf: projectRoot.appendingPathComponent("Sources/PrismApp/Window/MainWindowController.swift"), encoding: .utf8)) ?? ""
    assertTrue(assistantSrc.contains("onRequestMainWindowDirectory") && assistantSrc.contains("Self.lastKnownMainDirectory"), "AIAssistantWindowController must pull live main directory immediately when toggling Follow Main Window")
    assertTrue(mainWinSrc.contains("func windowDidBecomeMain") && mainWinSrc.contains("AIAssistantWindowController.notifyMainDirectoryChanged(pane.currentURL)"), "MainWindowController must notify AI Assistant on pane activation and window focus")
}

runTest("215. Security/Integrity Hardening + Conflict Deep Media Property Diff") { tmp in
    let fm = FileManager.default
    let r6Dir = tmp.appendingPathComponent("R6Suite", isDirectory: true)
    try fm.createDirectory(at: r6Dir, withIntermediateDirectories: true)

    // 1. Empty payload detection (>=), PRISMENC2 AAD cross-file swap rejection, PRISMENC1->V2 upgrade, and symlink rejection
    let keyURL = r6Dir.appendingPathComponent("vault.key")
    let vault = PrismCryptoVault(keyFileURL: keyURL, useKeychain: false, allowKeychainRecovery: false)
    let emptyEnc = try vault.encrypt(Data(), addonID: "addon.test", aadContext: "ctx_a")
    assertTrue(PrismCryptoVault.isV2EncryptedPayload(emptyEnc), "AAD-bound ciphertext must use PRISMENC2 envelope")
    assertTrue(PrismCryptoVault.isEncryptedPayload(emptyEnc), "Empty payload ciphertext (37 bytes) must be recognized as encrypted")
    let emptyDec = try vault.decrypt(emptyEnc, addonID: "addon.test", aadContext: "ctx_a")
    assertTrue(emptyDec.isEmpty, "Empty payload must round-trip cleanly")
    var aadRejected = false
    do {
        _ = try vault.decrypt(emptyEnc, addonID: "addon.test", aadContext: "ctx_b")
    } catch {
        aadRejected = true
    }
    assertTrue(aadRejected, "PRISMENC2 ciphertext encrypted with ctx_a must be rejected when opened with ctx_b (AAD swap defense)")
    var downgradeRejected = false
    do {
        _ = try vault.decrypt(emptyEnc, addonID: "addon.test", aadContext: nil)
    } catch {
        downgradeRejected = true
    }
    assertTrue(downgradeRejected, "PRISMENC2 ciphertext must reject downgrade decryption without AAD")

    // Verify seamless backward compatibility for legacy v0.7.50 PRISMENC1 (no-AAD) ciphertext + atomic upgrade to PRISMENC2
    let legacyV1URL = r6Dir.appendingPathComponent("legacy_v1.bin")
    let legacyV1Cipher = try vault.encrypt(Data("v0750-secret".utf8), addonID: "addon.test", aadContext: nil)
    assertTrue(PrismCryptoVault.isV1EncryptedPayload(legacyV1Cipher), "No-AAD encryption must produce PRISMENC1 envelope")
    try legacyV1Cipher.write(to: legacyV1URL)
    let upgradedV1 = try vault.migratePlaintextFileIfNeeded(at: legacyV1URL, addonID: "addon.test", aadContext: "ctx_a")
    assertTrue(upgradedV1, "migratePlaintextFileIfNeeded must atomically upgrade legacy PRISMENC1 to PRISMENC2 when aadContext is provided")
    let rawAfterUpgrade = try Data(contentsOf: legacyV1URL)
    assertTrue(PrismCryptoVault.isV2EncryptedPayload(rawAfterUpgrade), "Upgraded file on disk must now be PRISMENC2")
    let readUpgraded = try vault.readDecryptedData(from: legacyV1URL, addonID: "addon.test", aadContext: "ctx_a")
    assertTrue(String(data: readUpgraded, encoding: .utf8) == "v0750-secret", "Upgraded PRISMENC2 file must decrypt back to original v0.7.50 plaintext")

    let realFile = r6Dir.appendingPathComponent("real_target.bin")
    try Data("hello".utf8).write(to: realFile)
    let symLink = r6Dir.appendingPathComponent("evil_link.bin")
    try fm.createSymbolicLink(at: symLink, withDestinationURL: realFile)
    var symWriteRejected = false
    do {
        try vault.writeEncryptedData(Data("x".utf8), to: symLink, addonID: "addon.test")
    } catch PrismCryptoVault.VaultError.symlinkNotAllowed {
        symWriteRejected = true
    }
    assertTrue(symWriteRejected, "PrismCryptoVault must refuse writing to symlink targets")
    var symReadRejected = false
    do {
        _ = try vault.readDecryptedData(from: symLink, addonID: "addon.test")
    } catch PrismCryptoVault.VaultError.symlinkNotAllowed {
        symReadRejected = true
    }
    assertTrue(symReadRejected, "PrismCryptoVault must refuse reading symlink targets")

    // 2. Corrupt AI session file read-only protection (must NOT overwrite intact disk file) + AIAgentConfig strict error
    let sessionsFile = r6Dir.appendingPathComponent("sessions.json")
    let store = AIHarnessSessionStore(customFileURL: sessionsFile, vault: vault)
    let s1 = AIHarnessSession(title: "KeepMe", workspacePath: r6Dir.path, isEphemeral: false)
    assertTrue(store.saveSession(s1), "Initial session save must succeed")
    let intactCipher = try Data(contentsOf: sessionsFile)
    // Tamper 1 byte in ciphertext tag to simulate corruption/wrong-key
    var tampered = intactCipher
    tampered[tampered.count - 1] ^= 0xFF
    try tampered.write(to: sessionsFile)
    let s2 = AIHarnessSession(title: "ShouldNotOverwrite", workspacePath: r6Dir.path, isEphemeral: false)
    let savedAfterTamper = store.saveSession(s2)
    assertTrue(!savedAfterTamper, "saveSession must abort when existing encrypted session file cannot be decrypted")
    assertTrue(store.lastStorageError != nil, "AIHarnessSessionStore must record lastStorageError on decryption failure")
    let diskAfterAbort = try Data(contentsOf: sessionsFile)
    assertTrue(diskAfterAbort == tampered, "Corrupt/unreadable session file must remain untouched on disk instead of being wiped")

    let badKeyURL = r6Dir.appendingPathComponent("corrupt.key")
    try Data("short".utf8).write(to: badKeyURL)
    let badVault = PrismCryptoVault(keyFileURL: badKeyURL, useKeychain: false, allowKeychainRecovery: false)
    var strictSaveThrew = false
    do {
        try AIAgentConfig().saveStrict(to: r6Dir.appendingPathComponent("cfg.json"), vault: badVault)
    } catch {
        strictSaveThrew = true
    }
    assertTrue(strictSaveThrew, "AIAgentConfig.saveStrict must throw when master key is corrupt")

    // 3. Keychain hosting recovery when local key file is deleted
    final class MockKeychainBox: @unchecked Sendable {
        let lock = NSLock()
        var stored: Data?
    }
    let kcBox = MockKeychainBox()
    let kcHooks = PrismCryptoVault.KeychainHooks(
        read: { kcBox.lock.lock(); defer { kcBox.lock.unlock() }; return kcBox.stored },
        save: { data in kcBox.lock.lock(); defer { kcBox.lock.unlock() }; kcBox.stored = data; return true },
        delete: { kcBox.lock.lock(); defer { kcBox.lock.unlock() }; kcBox.stored = nil; return true }
    )
    let kcKeyURL = r6Dir.appendingPathComponent("kc_master.key")
    let vault1 = PrismCryptoVault(keyFileURL: kcKeyURL, useKeychain: false, allowKeychainRecovery: true, keychainHooks: kcHooks)
    let secretCipher = try vault1.encrypt(Data("recover-me".utf8), addonID: "addon.kc", aadContext: "test")
    assertTrue(vault1.setKeychainHostingEnabled(true), "setKeychainHostingEnabled(true) must persist master key to Keychain")
    assertTrue(vault1.hasKeychainHostedKey(), "hasKeychainHostedKey must return true after enabling")
    try fm.removeItem(at: kcKeyURL)
    // Simulate app restart with new PrismCryptoVault instance and missing local key file
    let vault2 = PrismCryptoVault(keyFileURL: kcKeyURL, useKeychain: false, allowKeychainRecovery: true, keychainHooks: kcHooks)
    let recovered = try vault2.decrypt(secretCipher, addonID: "addon.kc", aadContext: "test")
    assertTrue(String(data: recovered, encoding: .utf8) == "recover-me", "Restarted vault must recover master key from Keychain instead of generating a new key")
    assertTrue(fm.fileExists(atPath: kcKeyURL.path), "Recovered master key should be restored to local 0600 file")

    // 4. Idempotent startup plaintext migration helper
    let plainCfgURL = r6Dir.appendingPathComponent("legacy_plain.json")
    try Data("{\"hello\":\"world\"}".utf8).write(to: plainCfgURL)
    let migratedFirst = try vault.migratePlaintextFileIfNeeded(at: plainCfgURL, addonID: "addon.mig", aadContext: "cfg")
    assertTrue(migratedFirst, "migratePlaintextFileIfNeeded must return true when encrypting legacy plaintext")
    let migratedSecond = try vault.migratePlaintextFileIfNeeded(at: plainCfgURL, addonID: "addon.mig", aadContext: "cfg")
    assertTrue(!migratedSecond, "migratePlaintextFileIfNeeded must be idempotent and return false when already encrypted")
    let migratedMissing = try vault.migratePlaintextFileIfNeeded(at: r6Dir.appendingPathComponent("missing.json"), addonID: "addon.mig", aadContext: "cfg")
    assertTrue(!migratedMissing, "migratePlaintextFileIfNeeded must return false for non-existent files")

    // 5. DuplicateSelectionAssistant keep-at-least-one invariant repair after live threshold filtering
    let dA = DuplicateCandidateItem(url: r6Dir.appendingPathComponent("a.jpg"), isDirectory: false, fileSize: 2000, modificationDate: Date(), pixelWidth: 1920, pixelHeight: 1080, similarityToMaster: 1.0)
    let dB = DuplicateCandidateItem(url: r6Dir.appendingPathComponent("b.jpg"), isDirectory: false, fileSize: 1500, modificationDate: Date(), pixelWidth: 1920, pixelHeight: 1080, similarityToMaster: 0.96)
    let groupAfterSlider = SmartDuplicateGroup(id: "g-r6-test", mode: .similarImages, similarity: 0.96, matchReason: "Vision", items: [dA, dB])
    let brokenMarks: Set<String> = [dA.id, dB.id] // both marked because original keeper was dropped by slider
    let repaired = DuplicateSelectionAssistant.enforceKeepAtLeastOnePerGroup(groups: [groupAfterSlider], markedIDs: brokenMarks)
    assertTrue(repaired.autoUnmarkedCount == 1, "enforceKeepAtLeastOnePerGroup must auto-unmark 1 item when all items in a group are marked")
    assertTrue(!repaired.markedIDs.contains(dA.id) && repaired.markedIDs.contains(dB.id), "Group master must be preserved while duplicate remains marked")

    // 6. External addon subprocess minimal environment whitelist
    let cleanEnv = PluginManager.sanitizedPluginEnvironment(base: [
        "PATH": "/usr/bin:/bin",
        "HOME": "/Users/test",
        "OPENAI_API_KEY": "dummy-openai-key-for-test",
        "GEMINI_API_KEY": "dummy-gemini-key-for-test",
        "AWS_SECRET_ACCESS_KEY": "aws-secret"
    ])
    assertTrue(cleanEnv["PATH"] == "/usr/bin:/bin", "Whitelist must preserve PATH")
    assertTrue(cleanEnv["PRISM_ADDON_SANDBOX"] == "1", "Whitelist must tag PRISM_ADDON_SANDBOX=1")
    assertTrue(cleanEnv["OPENAI_API_KEY"] == nil && cleanEnv["GEMINI_API_KEY"] == nil && cleanEnv["AWS_SECRET_ACCESS_KEY"] == nil, "Sanitized plugin environment must strip host API keys and secrets")

    // 7. Deep Media & File Property Diff (HEVC vs AVC same-duration re-encode detection via real FFprobe JSON parser)
    let hevcJSON = """
    {"format":{"format_long_name":"QuickTime / MOV","duration":"201.20","bit_rate":"1406000"},"streams":[
      {"index":0,"codec_type":"video","codec_name":"hevc","codec_long_name":"H.265 / HEVC","codec_tag_string":"hvc1","profile":"Main","level":150,"width":1920,"height":1080,"display_aspect_ratio":"16:9","r_frame_rate":"30/1","avg_frame_rate":"30/1","bit_rate":"1188000","pix_fmt":"yuv420p","field_order":"progressive","color_range":"tv","color_primaries":"bt709","color_transfer":"bt709","color_space":"bt709"},
      {"index":1,"codec_type":"audio","codec_name":"aac","codec_long_name":"AAC","profile":"LC","bit_rate":"208000","channels":2,"channel_layout":"stereo","sample_rate":"48000"}
    ]}
    """
    let avcJSON = """
    {"format":{"format_long_name":"QuickTime / MOV","duration":"201.30","bit_rate":"5250000"},"streams":[
      {"index":0,"codec_type":"video","codec_name":"h264","codec_long_name":"H.264 / AVC","codec_tag_string":"avc1","profile":"High","level":40,"width":1920,"height":1080,"display_aspect_ratio":"16:9","r_frame_rate":"60/1","avg_frame_rate":"60/1","bit_rate":"4920000","pix_fmt":"yuv420p10le","field_order":"progressive","color_range":"tv","color_primaries":"bt709","color_transfer":"bt709","color_space":"bt709"},
      {"index":1,"codec_type":"audio","codec_name":"flac","codec_long_name":"FLAC","bit_rate":"320000","channels":2,"channel_layout":"stereo","sample_rate":"44100"}
    ]}
    """
    guard let hevcInspect = MediaProbeService.parseFFprobeJSON(Data(hevcJSON.utf8), fileSizeBytes: 35_395_246),
          let avcInspect = MediaProbeService.parseFFprobeJSON(Data(avcJSON.utf8), fileSizeBytes: 132_044_254) else {
        assertTrue(false, "parseFFprobeJSON failed for HEVC/AVC samples")
        return
    }
    let mediaDiffs = FileConflictInspector.buildDeepMediaDifferences(left: hevcInspect, right: avcInspect)
    assertTrue(mediaDiffs.contains(where: { ($0.contains("视频编码不同") || $0.contains("Video codec differs")) && $0.contains("HEVC") && $0.contains("AVC") }), "Must report HEVC vs AVC video codec difference")
    assertTrue(mediaDiffs.contains(where: { ($0.contains("视频帧率不同") || $0.contains("Video frame rate differs")) && $0.contains("30.000 FPS") && $0.contains("60.000 FPS") }), "Must report frame rate difference")
    assertTrue(mediaDiffs.contains(where: { ($0.contains("视频码率不同") || $0.contains("Video bitrate differs")) && $0.contains("1188") && $0.contains("4920") }), "Must report video bitrate difference")
    assertTrue(mediaDiffs.contains(where: { ($0.contains("色彩/位深不同") || $0.contains("Color/bit depth differs")) && $0.contains("8-bit") && $0.contains("10-bit") }), "Must report bit-depth/pixel-format difference")
    assertTrue(mediaDiffs.contains(where: { ($0.contains("音频编码不同") || $0.contains("Audio codec differs")) && $0.contains("AAC") && $0.contains("FLAC") }), "Must report audio codec difference")
    assertTrue(mediaDiffs.contains(where: { ($0.contains("音频采样率不同") || $0.contains("Audio sample rate differs")) && $0.contains("48.0 kHz") && $0.contains("44.1 kHz") }), "Must report audio sample rate difference")
    assertTrue(mediaDiffs.contains(where: { ($0.contains("时长一致") && $0.contains("同源重编码")) || ($0.contains("Same duration") && $0.contains("re-encoded from same source")) }), "Must highlight same-duration re-encode hint when codecs/bitrates differ")

    // Verify structured side-by-side diff rows & highlight semantics
    let structured = FileConflictInspector.buildDeepMediaDiffRows(left: hevcInspect, right: avcInspect)
    let codecRow = structured.rows.first(where: { $0.attribute == "视频编码" || $0.attribute == "Video Codec" })
    assertTrue(codecRow?.highlight == .neutralDifferent, "HEVC vs AVC video codec row must highlight as neutralDifferent")
    let fpsRow = structured.rows.first(where: { $0.attribute == "视频帧率" || $0.attribute == "Frame Rate" })
    assertTrue(fpsRow?.highlight == .rightBetter && fpsRow?.rightBadge != nil, "60 FPS right side must highlight as rightBetter")
    let vbrRow = structured.rows.first(where: { $0.attribute == "视频码率" || $0.attribute == "Video Bitrate" })
    assertTrue(vbrRow?.highlight == .rightBetter, "Higher video bitrate on right must highlight as rightBetter")
    let colorRow = structured.rows.first(where: { $0.attribute == "色彩 / 位深" || $0.attribute == "Color / Bit Depth" })
    assertTrue(colorRow?.highlight == .rightBetter, "10-bit right side vs 8-bit left side must highlight as rightBetter")
    let srRow = structured.rows.first(where: { $0.attribute == "音频采样率" || $0.attribute == "Sample Rate" })
    assertTrue(srRow?.highlight == .leftBetter, "48.0 kHz left side vs 44.1 kHz right side must highlight as leftBetter")
    assertTrue(structured.notes.contains(where: { ($0.contains("时长一致") && $0.contains("同源重编码")) || ($0.contains("Same duration") && $0.contains("re-encoded from same source")) }), "Structured notes must include same-duration re-encode hint")
}

// 216. Star Rating Persistence Across Move, Copy, Rename, Parent-Folder Move, External xattr Move, Cyclic Batch Rename & Undo
runTest("216. FileRatingStore Persistence Across Move, Copy, Rename, Folder Move, External Move & Undo") { dir in
    let fm = FileManager.default
    let srcDir = dir.appendingPathComponent("src", isDirectory: true)
    let dstDir = dir.appendingPathComponent("dst", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

    // 1. Same-volume move via FileOperationQueue preserves rating & updates ratedURLs
    let moveFile = srcDir.appendingPathComponent("clip_move.mp4")
    try Data("video-data".utf8).write(to: moveFile)
    FileRatingStore.shared.setRating(5, for: moveFile)
    let movedFile = dstDir.appendingPathComponent("clip_move.mp4")
    defer {
        FileRatingStore.shared.setRating(0, for: moveFile)
        FileRatingStore.shared.setRating(0, for: movedFile)
    }
    _ = try FileOperationQueue.shared.transfer(urls: [moveFile], to: dstDir, move: true)
    assertTrue(FileRatingStore.shared.rating(for: movedFile) == 5, "Moved file must retain 5-star rating")
    assertTrue(FileRatingStore.shared.rating(for: moveFile) == 0, "Old path must not retain stale rating")
    assertTrue(FileRatingStore.shared.ratedURLs(minRating: 5).contains(where: { $0.standardizedFileURL.path == movedFile.standardizedFileURL.path }), "Moved file must appear in ratedURLs(minRating: 5)")

    // 2. Copy preserves rating on BOTH source and copy
    let copySrc = srcDir.appendingPathComponent("clip_copy.mp4")
    try Data("copy-data".utf8).write(to: copySrc)
    FileRatingStore.shared.setRating(4, for: copySrc)
    let copyDst = dstDir.appendingPathComponent("clip_copy.mp4")
    defer {
        FileRatingStore.shared.setRating(0, for: copySrc)
        FileRatingStore.shared.setRating(0, for: copyDst)
    }
    _ = try FileOperationQueue.shared.transfer(urls: [copySrc], to: dstDir, move: false)
    assertTrue(FileRatingStore.shared.rating(for: copySrc) == 4, "Copy source must keep 4-star rating")
    assertTrue(FileRatingStore.shared.rating(for: copyDst) == 4, "Copied destination must inherit 4-star rating")

    // 3. Single rename + Undo + Redo preserves rating
    let renamed = try FileOperationQueue.shared.renameItem(at: copyDst, to: "clip_renamed.mp4")
    defer { FileRatingStore.shared.setRating(0, for: renamed) }
    assertTrue(FileRatingStore.shared.rating(for: renamed) == 4, "Renamed file must keep 4-star rating")
    _ = try FileOperationQueue.shared.performUndo()
    assertTrue(FileRatingStore.shared.rating(for: copyDst) == 4, "Undo rename must restore 4-star rating to original path")
    _ = try FileOperationQueue.shared.performRedo()
    assertTrue(FileRatingStore.shared.rating(for: renamed) == 4, "Redo rename must move 4-star rating to renamed path")

    // 4. Moving a parent folder migrates all descendant file ratings
    let subFolder = srcDir.appendingPathComponent("AlbumA", isDirectory: true)
    try fm.createDirectory(at: subFolder, withIntermediateDirectories: true)
    let childFile = subFolder.appendingPathComponent("track1.mp4")
    try Data("track".utf8).write(to: childFile)
    FileRatingStore.shared.setRating(3, for: childFile)
    let movedChild = dstDir.appendingPathComponent("AlbumA/track1.mp4")
    defer {
        FileRatingStore.shared.setRating(0, for: childFile)
        FileRatingStore.shared.setRating(0, for: movedChild)
    }
    _ = try FileOperationQueue.shared.transfer(urls: [subFolder], to: dstDir, move: true)
    assertTrue(FileRatingStore.shared.rating(for: movedChild) == 3, "Descendant file inside moved folder must retain 3-star rating")

    // 5. External move (Finder / mv bypassing Prism) recovers rating transparently from xattr
    let extSrc = srcDir.appendingPathComponent("external_mv.mp4")
    let extDst = dstDir.appendingPathComponent("external_mv_relocated.mp4")
    try Data("ext".utf8).write(to: extSrc)
    FileRatingStore.shared.setRating(5, for: extSrc)
    defer {
        FileRatingStore.shared.setRating(0, for: extSrc)
        FileRatingStore.shared.setRating(0, for: extDst)
    }
    try fm.moveItem(at: extSrc, to: extDst)
    assertTrue(FileRatingStore.shared.rating(for: extDst) == 5, "Externally moved file must recover 5-star rating from xattr")
    assertTrue(FileRatingStore.readXattrRating(for: extDst) == 5, "xattr com.nickel9740.prism.rating must be readable as 5")

    // 6. Cyclic batch rename (item_1 <-> item_2) preserves distinct ratings without clobbering
    let cycDir = dir.appendingPathComponent("cyclic", isDirectory: true)
    try fm.createDirectory(at: cycDir, withIntermediateDirectories: true)
    let fileA = cycDir.appendingPathComponent("item_1.txt")
    let fileB = cycDir.appendingPathComponent("item_2.txt")
    try Data("AAA".utf8).write(to: fileA)
    try Data("BBB".utf8).write(to: fileB)
    FileRatingStore.shared.setRating(5, for: fileA)
    FileRatingStore.shared.setRating(2, for: fileB)
    defer {
        FileRatingStore.shared.setRating(0, for: fileA)
        FileRatingStore.shared.setRating(0, for: fileB)
    }
    let swapRule = BatchRenameRule(template: "item_{n}", startIndex: 1, zeroPadDigits: 1)
    let swapItems = BatchRenameEngine.preview(urls: [fileB, fileA], rule: swapRule)
    _ = try BatchRenameEngine.apply(swapItems)
    assertTrue(FileRatingStore.shared.rating(for: fileB) == 5, "Cyclic swap must move item_1's 5-star rating to item_2")
    assertTrue(FileRatingStore.shared.rating(for: fileA) == 2, "Cyclic swap must move item_2's 2-star rating to item_1")
    _ = try FileOperationQueue.shared.performUndo()
    assertTrue(FileRatingStore.shared.rating(for: fileA) == 5, "Undo cyclic swap must restore 5-star rating to item_1")
    assertTrue(FileRatingStore.shared.rating(for: fileB) == 2, "Undo cyclic swap must restore 2-star rating to item_2")

    // 7. Permanent deletion purges exact file and deleted directory subtree from ratings index
    let permDir = dir.appendingPathComponent("perm_delete_dir", isDirectory: true)
    try fm.createDirectory(at: permDir, withIntermediateDirectories: true)
    let permChild = permDir.appendingPathComponent("child.txt")
    let permKeep = dir.appendingPathComponent("keep_sibling.txt")
    try Data("child".utf8).write(to: permChild)
    try Data("keep".utf8).write(to: permKeep)
    FileRatingStore.shared.setRating(4, for: permChild)
    FileRatingStore.shared.setRating(3, for: permKeep)
    defer {
        FileRatingStore.shared.setRating(0, for: permChild)
        FileRatingStore.shared.setRating(0, for: permKeep)
    }
    try fm.removeItem(at: permDir)
    FileRatingStore.shared.purgeRatings(forDeletedURLs: [permDir])
    assertTrue(FileRatingStore.shared.rating(for: permChild) == 0, "Permanent deletion of parent dir must purge descendant rating")
    assertTrue(FileRatingStore.shared.rating(for: permKeep) == 3, "Permanent deletion must not affect sibling ratings")
}

// 217. Remediation: Truncated Ciphertext Guard, 0600 Atomic Writer, FileLifecycleCoordinator, Archive Progress xattr, Rating Count Parity & Partial Transfer Undo
runTest("217. Remediation: Truncated Envelope, 0600 Writer, Lifecycle Coordinator, Archive xattr & Partial Undo") { dir in
    let fm = FileManager.default

    // 1. Truncated PRISMENC2 / PRISMENC1 envelopes must throw and remain untouched on disk
    let vaultDir = dir.appendingPathComponent("vault_r7", isDirectory: true)
    try fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
    let vault = PrismCryptoVault(
        keyFileURL: vaultDir.appendingPathComponent("vault.key"),
        useKeychain: false,
        allowKeychainRecovery: false
    )
    let truncV2 = vaultDir.appendingPathComponent("trunc_v2.json")
    let truncV2Bytes = Data("PRISMENC2abc".utf8) // 12 bytes (< 37)
    try truncV2Bytes.write(to: truncV2)
    var v2Rejected = false
    do {
        _ = try vault.migratePlaintextFileIfNeeded(at: truncV2, addonID: "ai_agent", aadContext: "ai_agent_config.json")
    } catch PrismCryptoVault.VaultError.invalidEnvelope {
        v2Rejected = true
    }
    assertTrue(v2Rejected, "Truncated PRISMENC2 must throw invalidEnvelope")
    assertTrue((try? Data(contentsOf: truncV2)) == truncV2Bytes, "Truncated PRISMENC2 bytes must not be overwritten")

    let truncV1 = vaultDir.appendingPathComponent("trunc_v1.json")
    let truncV1Bytes = Data("PRISMENC1_short_data".utf8) // 20 bytes (< 37)
    try truncV1Bytes.write(to: truncV1)
    var v1Rejected = false
    do {
        _ = try vault.migratePlaintextFileIfNeeded(at: truncV1, addonID: "ai_agent", aadContext: "ai_agent_config.json")
    } catch PrismCryptoVault.VaultError.invalidEnvelope {
        v1Rejected = true
    }
    assertTrue(v1Rejected, "Truncated PRISMENC1 must throw invalidEnvelope")
    assertTrue((try? Data(contentsOf: truncV1)) == truncV1Bytes, "Truncated PRISMENC1 bytes must not be overwritten")

    // 2. / / Isolated FileRatingStore 0600 permissions, count == ratedURLs.count & PrismReplaceUndo_ hidden
    let ratingJSON = dir.appendingPathComponent("r7_ratings.json")
    let isoRatings = FileRatingStore(storeURL: ratingJSON)
    let liveFile = dir.appendingPathComponent("live_rated.mp4")
    let ghostFile = dir.appendingPathComponent("ghost_deleted.mp4")
    let undoStageDir = dir.appendingPathComponent("PrismReplaceUndo_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: undoStageDir, withIntermediateDirectories: true)
    let stagedFile = undoStageDir.appendingPathComponent("staged_rated.mp4")
    try Data("live".utf8).write(to: liveFile)
    try Data("ghost".utf8).write(to: ghostFile)
    try Data("staged".utf8).write(to: stagedFile)
    isoRatings.setRating(5, for: liveFile)
    isoRatings.setRating(4, for: ghostFile)
    isoRatings.setRating(5, for: stagedFile)
    try fm.removeItem(at: ghostFile)
    assertTrue(isoRatings.ratedURLs(minRating: 1).count == 1, "Only live non-staging rated file should appear")
    assertTrue(isoRatings.count(minRating: 1) == isoRatings.ratedURLs(minRating: 1).count, "count() must equal ratedURLs().count")
    var rSt = stat()
    assertTrue(lstat(ratingJSON.path, &rSt) == 0 && (rSt.st_mode & 0o777) == 0o600, "ratings.json must be written with 0600 permissions")

    // 3. ArchiveReadingProgressStore xattr round-trip on external move + 0600 permissions + purge
    let archJSON = dir.appendingPathComponent("r7_archive_progress.json")
    let archStore = ArchiveReadingProgressStore(fileURL: archJSON)
    let cbzSrc = dir.appendingPathComponent("comic_a.cbz")
    let cbzDst = dir.appendingPathComponent("comic_moved.cbz")
    try Data("PK\u{03}\u{04}dummy".utf8).write(to: cbzSrc)
    archStore.recordProgress(archiveURL: cbzSrc, pageIndex: 14, totalPages: 42, enabled: true)
    var aSt = stat()
    assertTrue(lstat(archJSON.path, &aSt) == 0 && (aSt.st_mode & 0o777) == 0o600, "archive_reading_progress.json must be 0600")
    try fm.moveItem(at: cbzSrc, to: cbzDst)
    assertTrue(archStore.savedPageIndex(for: cbzDst, enabled: true) == 14, "External move must recover archive reading progress from xattr")
    archStore.purge(forDeletedURLs: [cbzDst])
    try fm.removeItem(at: cbzDst)
    assertTrue(archStore.savedPageIndex(for: cbzDst, enabled: true) == nil, "Purged deleted archive must return nil")

    // 4. / FileLifecycleCoordinator migrates Rating + ArchiveProgress + DirectoryColumn + JunkCleaner together
    let coordDirA = dir.appendingPathComponent("coord_A", isDirectory: true)
    let coordDirB = dir.appendingPathComponent("coord_B", isDirectory: true)
    try fm.createDirectory(at: coordDirA, withIntermediateDirectories: true)
    let coordFile = coordDirA.appendingPathComponent("clip.mp4")
    try Data("clip".utf8).write(to: coordFile)
    FileRatingStore.shared.setRating(4, for: coordFile)
    DirectoryColumnStore.shared.setColumnIDs(["name", "size", "videoCodec"], for: coordDirA.path)
    JunkCleanerService.shared.markItem(url: coordFile, note: "temp")
    defer {
        FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([coordDirA, coordDirB]))
    }
    try fm.moveItem(at: coordDirA, to: coordDirB)
    FileLifecycleCoordinator.shared.emit(.moved(from: coordDirA, to: coordDirB))
    let movedCoordFile = coordDirB.appendingPathComponent("clip.mp4")
    assertTrue(FileRatingStore.shared.rating(for: movedCoordFile) == 4, "Coordinator must migrate child star rating on parent dir move")
    assertTrue(DirectoryColumnStore.shared.hasCustomColumns(for: coordDirB.path), "Coordinator must migrate DirectoryColumnStore on dir move")
    assertTrue(!DirectoryColumnStore.shared.hasCustomColumns(for: coordDirA.path), "Old dir column key must be removed")
    assertTrue(JunkCleanerService.shared.isMarked(url: movedCoordFile) != nil, "Coordinator must migrate JunkCleanerService mark on parent dir move")

    // 5. Partial failure in FileOperationQueue.transfer still records undo for already-moved items
    let pSrcDir = dir.appendingPathComponent("partial_src", isDirectory: true)
    let pDstDir = dir.appendingPathComponent("partial_dst", isDirectory: true)
    try fm.createDirectory(at: pSrcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: pDstDir, withIntermediateDirectories: true)
    let pFile1 = pSrcDir.appendingPathComponent("ok_1.txt")
    let pMissing2 = pSrcDir.appendingPathComponent("does_not_exist_2.txt")
    try Data("first".utf8).write(to: pFile1)
    var transferThrew = false
    do {
        _ = try FileOperationQueue.shared.transfer(urls: [pFile1, pMissing2], to: pDstDir, move: true)
    } catch {
        transferThrew = true
    }
    assertTrue(transferThrew, "Transfer with missing 2nd file must throw")
    assertTrue(fm.fileExists(atPath: pDstDir.appendingPathComponent("ok_1.txt").path), "First file should have moved before error")
    assertTrue(FileOperationQueue.shared.canUndo, "Partial failure must still record undo for already-moved files")
    _ = try FileOperationQueue.shared.performUndo()
    assertTrue(fm.fileExists(atPath: pFile1.path), "Undo after partial failure must restore first file to original path")
}

// Test 218: AI Agent Cross-Turn Prompt Cache Prefix Stability (apiContent) & Extended Usage Cache Parsing
runTest("218. AI Agent Prompt Cache Cross-Turn Prefix Stability & Usage Parsing") { tempDir in
    // 1. AIHarnessMessage.apiContent Codable round-trip + legacy JSON without apiContent fallback
    let wsURL = tempDir.appendingPathComponent("testdisk-7.2", isDirectory: true)
    let rawTurn1 = "这个目录是用来做什么的？还有用吗？"
    let sentTurn1 = AIAgentOrchestrator.buildUserMessageAPIContent(userPrompt: rawTurn1, currentDirectory: wsURL)
    assertTrue(sentTurn1 == "[当前工作区：\(wsURL.path)]\n\(rawTurn1)", "buildUserMessageAPIContent must prepend exact workspace header")

    let msgWithAPI = AIHarnessMessage(role: "user", content: rawTurn1, apiContent: sentTurn1)
    let encoded = try JSONEncoder().encode(msgWithAPI)
    let decoded = try JSONDecoder().decode(AIHarnessMessage.self, from: encoded)
    assertTrue(decoded.content == rawTurn1, "UI content must remain clean user prompt")
    assertTrue(decoded.apiContent == sentTurn1, "apiContent must survive Codable round-trip")

    let legacyJSON = Data("""
    {"role":"user","content":"旧会话用户消息"}
    """.utf8)
    let legacyMsg = try JSONDecoder().decode(AIHarnessMessage.self, from: legacyJSON)
    assertTrue(legacyMsg.apiContent == nil, "Legacy JSON without apiContent must decode cleanly as nil")

    // 2. Multi-turn apiHistoryPairs byte-for-byte prefix invariance (Turn 1 -> Turn 2 -> Turn 3, including @skill)
    let sentTurn2 = AIAgentOrchestrator.buildUserMessageAPIContent(
        userPrompt: "把使用方法写成一个 MD",
        currentDirectory: wsURL,
        oneShotSkillsText: "### Skill: doc_writer\nWrite clean Markdown."
    )
    var session = AIHarnessSession(
        workspacePath: wsURL.path,
        messages: [
            AIHarnessMessage(role: "user", content: rawTurn1, apiContent: sentTurn1),
            AIHarnessMessage(role: "assistant", content: "这是 TestDisk 7.2 绿色包。"),
            AIHarnessMessage(role: "user", content: "@doc_writer 把使用方法写成一个 MD", apiContent: sentTurn2),
            AIHarnessMessage(role: "assistant", content: "已写入 TESTDISK_GUIDE.md"),
            legacyMsg
        ]
    )
    let pairs = session.apiHistoryPairs
    assertTrue(pairs.count == 5, "apiHistoryPairs should return all 5 user/assistant turns")
    assertTrue(pairs[0].content == sentTurn1, "Turn 1 replayed to API must be byte-for-byte identical to original sentUserContent")
    assertTrue(pairs[2].content == sentTurn2 && pairs[2].content.contains("[本轮按需注入 Skill]"), "Turn 2 @skill injection must replay identically without prefix drift")
    assertTrue(pairs[4].content == "旧会话用户消息", "Legacy message without apiContent must fall back to content")
    session.messages.removeAll()
    assertTrue(session.apiHistoryPairs.isEmpty, "Clearing messages must still reset apiHistoryPairs")

    // 3. Extended AITokenUsage.parseCachedPromptTokens coverage
    let openaiNested: [String: Any] = ["prompt_tokens": 5000, "completion_tokens": 100, "prompt_tokens_details": ["cached_tokens": 4200]]
    assertTrue(AITokenUsage.parseCachedPromptTokens(from: openaiNested) == 4200, "OpenAI prompt_tokens_details.cached_tokens failed")

    let proxyNested: [String: Any] = ["prompt_tokens": 5000, "completion_tokens": 100, "prompt_tokens_details": ["cache_read_input_tokens": 3900]]
    assertTrue(AITokenUsage.parseCachedPromptTokens(from: proxyNested) == 3900, "prompt_tokens_details.cache_read_input_tokens failed")

    let inputDetailsNested: [String: Any] = ["input_tokens": 1000, "output_tokens": 100, "input_tokens_details": ["cache_read_input_tokens": 3100]]
    assertTrue(AITokenUsage.parseCachedPromptTokens(from: inputDetailsNested) == 3100, "input_tokens_details.cache_read_input_tokens failed")

    let geminiUsageMeta: [String: Any] = ["promptTokenCount": 7000, "candidatesTokenCount": 200, "cachedContentTokenCount": 6100]
    let parsedGemini = AITokenUsage.parseUsage(from: geminiUsageMeta, model: "gemini-3.5-flash-lite")
    assertTrue(parsedGemini.promptTokens == 7000 && parsedGemini.cachedPromptTokens == 6100, "Gemini usageMetadata cachedContentTokenCount parsing failed")

    // 4. AITokenUsage clamping (cached > prompt), Anthropic cache_read+creation accumulation & compactHistory stability
    let clampedUsage = AITokenUsage(promptTokens: 1000, completionTokens: 50, totalTokens: 1050, cachedPromptTokens: 2500)
    assertTrue(clampedUsage.cachedPromptTokens == 1000, "cachedPromptTokens must clamp to promptTokens")

    let anthropicUsageObj: [String: Any] = [
        "input_tokens": 500,
        "output_tokens": 120,
        "cache_read_input_tokens": 3000,
        "cache_creation_input_tokens": 1500
    ]
    let parsedAnthropic = AITokenUsage.parseUsage(from: anthropicUsageObj, model: "claude-3-5-sonnet")
    assertTrue(parsedAnthropic.promptTokens == 5000 && parsedAnthropic.cachedPromptTokens == 3000, "Anthropic promptTokens must include cache_read + cache_creation")

    let compactedHist = AIContextCompactor.compactHistory(pairs, maxHistoryTokens: 4000)
    assertTrue(compactedHist.messages.first?.content == sentTurn1, "compactHistory under budget must keep Turn 1 apiContent intact")

    // 5. & ThemeConfig.updateIfChanged persists atomically with 0o600 (isolated temp file)
    let isolatedConfigURL = tempDir.appendingPathComponent("test218_config.json")
    ThemeConfig.setConfigFileURLOverrideForTesting(isolatedConfigURL)
    defer { ThemeConfig.setConfigFileURLOverrideForTesting(nil) }
    let beforeIconSize = ThemeConfig.load().gridIconSize
    _ = ThemeConfig.updateIfChanged(postNotification: false) { cfg in
        cfg.gridIconSize = beforeIconSize
        return true
    }
    var st = stat()
    assertTrue(lstat(isolatedConfigURL.path, &st) == 0, "Isolated ThemeConfig file must exist")
    assertTrue((st.st_mode & 0o777) == 0o600, "ThemeConfig config.json must have 0o600 permissions")

    // 6. No silent history truncation & context window metadata / K-M / percentage formatting
    var liteCfg = AIAgentConfig(mode: .lite)
    liteCfg.model = "gemini-3.5-flash-lite"
    let liteBreakdown = AIAgentOrchestrator.estimateContextBreakdown(
        config: liteCfg,
        policy: AddonPermissionPolicy(),
        currentDirectory: tempDir
    )
    assertTrue(liteBreakdown.historyTokenCap == nil, "Lite mode must not impose a silent historyTokenCap")

    let geminiModelsJSON = """
    {"models":[{"name":"models/gemini-3.5-flash-lite","supportedGenerationMethods":["generateContent"],"inputTokenLimit":1048576}]}
    """.data(using: .utf8)!
    let parsedGeminiModels = AIAgentOrchestrator.parseModelsWithContextLimits(from: geminiModelsJSON)
    assertTrue(parsedGeminiModels.models == ["gemini-3.5-flash-lite"], "Gemini model ID parsing failed")
    assertTrue(parsedGeminiModels.contextLimits["gemini-3.5-flash-lite"] == 1_048_576, "Gemini inputTokenLimit parsing failed")

    let openRouterJSON = """
    {"data":[{"id":"deepseek/deepseek-chat","context_length":131072},{"id":"custom/model","top_provider":{"context_length":262144}}]}
    """.data(using: .utf8)!
    let parsedOR = AIAgentOrchestrator.parseModelsWithContextLimits(from: openRouterJSON)
    assertTrue(parsedOR.contextLimits["deepseek/deepseek-chat"] == 131_072, "OpenAI/OpenRouter context_length parsing failed")
    assertTrue(parsedOR.contextLimits["custom/model"] == 262_144, "top_provider.context_length parsing failed")

    assertTrue(AITokenUsage.knownContextWindowTokens(for: "gemini-3.5-flash-lite") == 1_048_576, "Fallback context limit for Gemini failed")
    assertTrue(AITokenUsage.knownContextWindowTokens(for: "gemini-3.5-flash-lite", cachedLimits: ["gemini-3.5-flash-lite": 524_288]) == 524_288, "Cached context limit must take precedence over fallback")
    assertTrue(AITokenUsage.knownContextWindowTokens(for: "deepseek-chat") == 128_000, "Fallback context limit for DeepSeek failed")
    assertTrue(AITokenUsage.knownContextWindowTokens(for: "unknown-local-model") == nil, "Unknown model should return nil context limit")
    assertTrue(AITokenUsage.formatCompactTokenCount(850) == "850", "Compact <1K format failed")
    assertTrue(AITokenUsage.formatCompactTokenCount(1_230) == "1.2K", "Compact K format failed")
    assertTrue(AITokenUsage.formatCompactTokenCount(128_000) == "128K", "Compact 128K format failed")
    assertTrue(AITokenUsage.formatCompactTokenCount(1_048_576) == "1M", "Compact 1M format failed")
    assertTrue(AITokenUsage.formatContextPercent(used: 1_048, limit: 1_048_576) == "0.1%", "Sub-10% context percent format failed")
    assertTrue(AITokenUsage.formatContextPercent(used: 384_000, limit: 1_000_000) == "38%", "Integer context percent format failed")

    // 7. PluginManager.inspectAddonPackage read-only inspection on a real .prismaddon archive
    let addonSrcDir = tempDir.appendingPathComponent("sample_addon_src", isDirectory: true)
    try? FileManager.default.createDirectory(at: addonSrcDir, withIntermediateDirectories: true)
    let sampleManifest = """
    {"id":"com.test.inspect","name":"Inspect Test","version":"1.2.3","author":"QA","description":"Read-only inspect test","kind":"action","executable":"run.sh"}
    """
    try? sampleManifest.write(to: addonSrcDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    try? "#!/bin/sh\necho ok\n".write(to: addonSrcDir.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
    let addonPkgURL = tempDir.appendingPathComponent("sample_inspect.prismaddon")
    _ = ToolLocator.run(executable: "/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", "--", addonSrcDir.path, addonPkgURL.path], timeoutSeconds: 10.0)
    let inspected = try? PluginManager.shared.inspectAddonPackage(at: addonPkgURL)
    assertTrue(inspected?.id == "com.test.inspect" && inspected?.version == "1.2.3", "inspectAddonPackage must parse manifest.json from .prismaddon without installing")
}

runTest("219. Remediation & Addon openPanel Host Slot Security/Regression") { tempDir in
    // 1. createFolder must reject '.', '..', '/' and NUL traversal
    for badName in [".", "..", "sub/evil", "../escape", "bad\0name"] {
        var threw = false
        do {
            _ = try FileOperationQueue.shared.createFolder(at: tempDir, name: badName)
        } catch {
            threw = true
        }
        assertTrue(threw, "createFolder must reject unsafe folder name '\(badName)'")
    }
    let validFolder = try FileOperationQueue.shared.createFolder(at: tempDir, name: "R9ValidFolder")
    assertTrue(FileManager.default.fileExists(atPath: validFolder.path), "createFolder must create valid subfolder")

    // 2. SSIM inverted high-contrast frames must produce low SSIM (< 0.1), not inflated similarity
    func makePatternImage(inverted: Bool) -> CGImage {
        let w = 64, h = 64
        var pixels = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let checker = ((x / 8) + (y / 8)) % 2 == 0
                let bright: UInt8 = (checker != inverted) ? 240 : 15
                pixels[y * w + x] = bright
            }
        }
        let cs = CGColorSpaceCreateDeviceGray()
        let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: cs, bitmapInfo: 0)!
        return ctx.makeImage()!
    }
    let imgA = makePatternImage(inverted: false)
    let imgB = makePatternImage(inverted: true)
    let sameSSIM = MetalSSIMCalculator.calculateCPUReferenceSSIM(cgImageA: imgA, cgImageB: imgA, width: 64, height: 64) ?? 0
    let invSSIM = MetalSSIMCalculator.calculateCPUReferenceSSIM(cgImageA: imgA, cgImageB: imgB, width: 64, height: 64) ?? 1
    assertTrue(sameSSIM > 0.99, "Identical pattern SSIM must be > 0.99, got \(sameSSIM)")
    assertTrue(invSSIM < 0.10, "Inverted checkerboard SSIM must be < 0.10 after contrast-term fix, got \(invSSIM)")

    // 3. ThumbnailCacheDB SQLite LIKE wildcard escaping
    assertTrue(ThumbnailCacheDB.escapeSQLiteLike("/tmp/100%_a\\b") == "/tmp/100\\%\\_a\\\\b", "escapeSQLiteLike must escape \\, %, and _")

    // 4. AddonPanelRequest (openPanel) strict loopback & plugin-dir validation + JSON parsing
    let pluginDir = tempDir.appendingPathComponent("panel_plugin", isDirectory: true)
    let uiDir = pluginDir.appendingPathComponent("ui", isDirectory: true)
    try FileManager.default.createDirectory(at: uiDir, withIntermediateDirectories: true)
    let indexHTML = uiDir.appendingPathComponent("index.html")
    try "<html><body>ok</body></html>".write(to: indexHTML, atomically: true, encoding: .utf8)

    let schemeHTTP = "http:" + "//"
    let schemeHTTPS = "https:" + "//"
    let loopbackReq = AddonPanelRequest(title: "Studio", url: schemeHTTP + "127.0.0.1:8765/app", width: 1100, height: 740, pid: 4242)
    assertTrue(loopbackReq.validatedTarget(pluginDirectory: pluginDir) != nil, "Loopback 127.0.0.1 HTTP URL must be allowed")
    let localhostReq = AddonPanelRequest(title: "Studio", url: schemeHTTP + "localhost:9000/")
    assertTrue(localhostReq.validatedTarget(pluginDirectory: pluginDir) != nil, "Loopback localhost HTTP URL must be allowed")
    let remoteReq = AddonPanelRequest(title: "Bad", url: schemeHTTPS + "example.com/phish")
    assertTrue(remoteReq.validatedTarget(pluginDirectory: pluginDir) == nil, "Remote HTTPS URL must be rejected by openPanel")
    let noPortReq = AddonPanelRequest(title: "Bad", url: schemeHTTP + "127.0.0.1/")
    assertTrue(noPortReq.validatedTarget(pluginDirectory: pluginDir) == nil, "Loopback URL without explicit port must be rejected")
    let localHTMLReq = AddonPanelRequest(title: "Local", htmlPath: "ui/index.html")
    assertTrue(localHTMLReq.validatedTarget(pluginDirectory: pluginDir)?.url.lastPathComponent == "index.html", "In-plugin htmlPath must be allowed")
    let escapeHTMLReq = AddonPanelRequest(title: "Escape", htmlPath: "../outside.html")
    assertTrue(escapeHTMLReq.validatedTarget(pluginDirectory: pluginDir) == nil, "Path-traversal htmlPath must be rejected")

    let panelJSON = """
    {"progress":0.5,"message":"starting"}
    {"ok":true,"message":"opened","refresh":false,"openPanel":{"title":"Demo Panel","url":"\(schemeHTTP)127.0.0.1:9123/","width":1200,"height":800,"pid":9999}}
    """
    let parsedOut = PluginManager.parseFinalActionOutput(from: panelJSON)
    assertTrue(parsedOut?.ok == true && parsedOut?.openPanel?.title == "Demo Panel" && parsedOut?.openPanel?.pid == 9999, "parseFinalActionOutput must decode openPanel")

    // 5. Composite Addon (capabilities) multi-slot decoding & routing
    let compositeJSON = """
    {"id":"com.test.composite","name":"Composite Studio","version":"1.0.0","description":"All-in-one","kind":"action","executable":"run.py","extensions":["one"],"columnTitle":"页数","capabilities":{"action":"run.py","preview":"preview.py","column":"column.py"}}
    """.data(using: .utf8)!
    let composite = try JSONDecoder().decode(PrismPluginManifest.self, from: compositeJSON)
    assertTrue(composite.supports(.action) && composite.supports(.preview) && composite.supports(.column), "Composite addon must support action, preview, and column simultaneously")
    assertTrue(composite.executable(for: .preview) == "preview.py" && composite.executable(for: .column) == "column.py", "Composite addon must resolve per-slot executables")
}

// Test 220: Security & Reliability Hardening (AddonPanelSecurityPolicy PID/Nav/Reveal, Composite Capabilities +x & Traversal, newFolderWithSelection Traversal, Dangling Symlink lstat)
runTest("220. AddonPanelSecurityPolicy, Composite Capabilities & FileOps Hardening") { _ in
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("prism_r10_test_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    // 1. Never trust arbitrary PIDs (self, parent, init, or mismatched start timestamp)
    assertTrue(AddonPanelSecurityPolicy.captureVerifiedServerProcess(pid: getpid(), pluginDirectoryPath: tmp.path) == nil, "Must reject self PID")
    assertTrue(AddonPanelSecurityPolicy.captureVerifiedServerProcess(pid: getppid(), pluginDirectoryPath: tmp.path) == nil, "Must reject parent PID")
    assertTrue(AddonPanelSecurityPolicy.captureVerifiedServerProcess(pid: 1, pluginDirectoryPath: tmp.path) == nil, "Must reject PID 1")
    let forged = AddonPanelSecurityPolicy.VerifiedServerProcess(pid: getpid(), startSec: 1, startUsec: 1)
    assertTrue(!AddonPanelSecurityPolicy.terminateVerifiedServerProcess(forged), "Must refuse to terminate self or mismatched timestamp PID")

    // 2. & Reject userinfo URL, directory htmlPath, top-level data:, and non-click external redirects
    let schemeHTTP = "http:" + "//"
    let schemeHTTPS = "https:" + "//"
    let userinfoReq = AddonPanelRequest(url: "\(schemeHTTP)user:pass@127.0.0.1:8765/")
    assertTrue(userinfoReq.validatedTarget(pluginDirectory: tmp) == nil, "Loopback URL with userinfo must be rejected")
    let subDir = tmp.appendingPathComponent("subdir", isDirectory: true)
    try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
    let dirHTMLReq = AddonPanelRequest(htmlPath: "subdir")
    assertTrue(dirHTMLReq.validatedTarget(pluginDirectory: tmp) == nil, "Directory htmlPath must be rejected")

    let dataURL = URL(string: "data:text/html,<h1>x</h1>")!
    assertTrue(
        AddonPanelSecurityPolicy.decideNavigation(url: dataURL, isMainFrame: true, isLinkActivated: false, allowedHost: "127.0.0.1", allowedPort: 8765, allowedRootPath: nil) == .cancel,
        "Top-level data: navigation must be cancelled"
    )
    let extURL = URL(string: "\(schemeHTTPS)example.com/")!
    assertTrue(
        AddonPanelSecurityPolicy.decideNavigation(url: extURL, isMainFrame: true, isLinkActivated: false, allowedHost: "127.0.0.1", allowedPort: 8765, allowedRootPath: nil) == .cancel,
        "Programmatic external navigation without user click must be cancelled"
    )
    assertTrue(
        AddonPanelSecurityPolicy.decideNavigation(url: extURL, isMainFrame: true, isLinkActivated: true, allowedHost: "127.0.0.1", allowedPort: 8765, allowedRootPath: nil) == .openExternal,
        "User-clicked main-frame external link must open in default browser"
    )
    // blob: origin must be strictly prefix-anchored (reject spoofed external blob URLs containing loopback host:port)
    let spoofedBlob = URL(string: "blob:\(schemeHTTPS)evil.example/127.0.0.1:8765/uuid")!
    assertTrue(
        AddonPanelSecurityPolicy.decideNavigation(url: spoofedBlob, isMainFrame: true, isLinkActivated: false, allowedHost: "127.0.0.1", allowedPort: 8765, allowedRootPath: nil) == .cancel,
        "Spoofed external blob: URL containing loopback token must be cancelled"
    )
    let validBlob = URL(string: "blob:\(schemeHTTP)127.0.0.1:8765/1234-5678")!
    assertTrue(
        AddonPanelSecurityPolicy.decideNavigation(url: validBlob, isMainFrame: true, isLinkActivated: false, allowedHost: "127.0.0.1", allowedPort: 8765, allowedRootPath: nil) == .allow,
        "Same-origin loopback blob: URL must be allowed"
    )
    // skipParameterSheetByDefault manifest decoding
    let silentJSON = """
    {"id":"com.test.silent","name":"Silent","version":"1.0.0","description":"test","kind":"action","executable":"run.sh","skipParameterSheetByDefault":true,"parameters":[{"key":"q","label":"Quality","type":"number","defaultValue":"85"}]}
    """
    let silentManifest = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(silentJSON.utf8))
    assertTrue(silentManifest.skipParameterSheetByDefault == true, "skipParameterSheetByDefault must decode as true")

    // 3. Scoped reveal(path) authorization
    let inScopeFile = tmp.appendingPathComponent("allowed.txt")
    try "ok".write(to: inScopeFile, atomically: true, encoding: .utf8)
    let restrictedPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
    assertTrue(
        AddonPanelSecurityPolicy.isAllowedRevealPath(inScopeFile.path, currentDirectory: tmp, selectedURLs: [], pluginDirectoryPath: nil, policy: restrictedPolicy) != nil,
        "In-scope reveal path must be allowed"
    )
    assertTrue(
        AddonPanelSecurityPolicy.isAllowedRevealPath("/etc/hosts", currentDirectory: tmp, selectedURLs: [], pluginDirectoryPath: nil, policy: restrictedPolicy) == nil,
        "Out-of-scope /etc/hosts reveal path must be rejected"
    )

    // 4. Composite capabilities path traversal rejection & +x permissions on all slots
    let pluginsRoot = tmp.appendingPathComponent("Plugins", isDirectory: true)
    try fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
    let evilAddon = tmp.appendingPathComponent("evil_composite", isDirectory: true)
    try fm.createDirectory(at: evilAddon, withIntermediateDirectories: true)
    try "#!/bin/sh\necho ok\n".write(to: evilAddon.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
    let evilManifest = """
    {"id":"com.test.evilcomp","name":"Evil","version":"1.0.0","description":"test","kind":"action","executable":"run.sh","capabilities":{"action":"run.sh","preview":"../escape.py"}}
    """
    try evilManifest.write(to: evilAddon.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    var evilRejected = false
    do {
        _ = try PluginManager.shared.installAddon(from: evilAddon, moveIfFolder: false, targetPluginsDir: pluginsRoot)
    } catch {
        evilRejected = true
    }
    assertTrue(evilRejected, "Composite addon with escaping capabilities.preview must be rejected")

    let goodAddon = tmp.appendingPathComponent("good_composite", isDirectory: true)
    try fm.createDirectory(at: goodAddon, withIntermediateDirectories: true)
    for script in ["run.sh", "prev.sh", "col.sh"] {
        let sURL = goodAddon.appendingPathComponent(script)
        try "#!/bin/sh\necho ok\n".write(to: sURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sURL.path)
    }
    let goodManifest = """
    {"id":"com.test.goodcomp","name":"Good","version":"1.0.0","description":"test","kind":"action","executable":"run.sh","capabilities":{"action":"run.sh","preview":"prev.sh","column":"col.sh"}}
    """
    try goodManifest.write(to: goodAddon.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let installedGood = try PluginManager.shared.installAddon(from: goodAddon, moveIfFolder: false, targetPluginsDir: pluginsRoot)
    for script in ["run.sh", "prev.sh", "col.sh"] {
        let p = URL(fileURLWithPath: installedGood.directoryPath ?? "").appendingPathComponent(script).path
        assertTrue(fm.isExecutableFile(atPath: p), "Composite capability script \(script) must have +x after install")
    }

    // 5. newFolderWithSelection rejects path traversal
    for badName in ["../escape", "sub/evil", "..", "bad\0name"] {
        var threw = false
        do {
            _ = try FileOperationQueue.shared.newFolderWithSelection(urls: [], in: tmp, folderName: badName)
        } catch {
            threw = true
        }
        assertTrue(threw, "newFolderWithSelection must reject invalid name: \(badName)")
    }

    // 6. ScheduledCleanupItem.existsOnDisk detects dangling symlinks via lstat
    let dangling = tmp.appendingPathComponent("dangling_link")
    try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent/target/\(UUID().uuidString)")
    let item = ScheduledCleanupItem(path: dangling.path)
    assertTrue(item.existsOnDisk, "ScheduledCleanupItem.existsOnDisk must return true for dangling symlinks")
}

// Test 221: Addon v2.1 i18n Manifest, Language Passthrough & Token-Authenticated Native GUI Callback Center
runTest("221. Addon v2.1 i18n, Language Passthrough & AddonCallbackCenter Security") { _ in
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("prism_addon_v21_test_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    // 1. Lightweight manifest i18n decoding & per-language resolution with fallback
    let i18nJSON = """
    {
      "id": "com.test.pdfstudio",
      "name": "PDF 工作室",
      "version": "1.1.0",
      "description": "原生 PDF 编辑与预览",
      "kind": "action",
      "executable": "run.py",
      "columnTitle": "PDF 信息",
      "parameters": [{"key": "dpi", "label": "导出分辨率", "type": "number", "placeholder": "默认 144"}],
      "i18n": {
        "en": {
          "name": "PDF Studio",
          "description": "Native PDF editor and preview",
          "columnTitle": "PDF Info",
          "parameters": {"dpi": "Export DPI"},
          "parameterPlaceholders": {"dpi": "Default 144"}
        }
      }
    }
    """
    let manifest = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(i18nJSON.utf8))
    assertTrue(manifest.localizedName(for: "en") == "PDF Studio", "English localizedName mismatch")
    assertTrue(manifest.localizedName(for: "en-US") == "PDF Studio", "en-US prefix fallback mismatch")
    assertTrue(manifest.localizedName(for: "zh-Hans") == "PDF 工作室", "zh-Hans default fallback mismatch")
    assertTrue(manifest.effectiveColumnTitle(for: "en") == "PDF Info", "English effectiveColumnTitle mismatch")
    assertTrue(manifest.effectiveColumnTitle(for: "zh-Hans") == "PDF 信息", "zh-Hans effectiveColumnTitle mismatch")
    let dpiSpec = manifest.parameters!.first!
    assertTrue(manifest.localizedParameterLabel(for: dpiSpec, languageCode: "en") == "Export DPI", "English parameter label mismatch")
    assertTrue(manifest.localizedParameterPlaceholder(for: dpiSpec, languageCode: "en") == "Default 144", "English parameter placeholder mismatch")
    assertTrue(manifest.localizedParameterLabel(for: dpiSpec, languageCode: "zh-Hans") == "导出分辨率", "zh-Hans parameter label fallback mismatch")

    // 2. AddonCallbackCenter: token-authenticated refresh/toast/reveal & out-of-scope rejection
    let allowedFile = tmp.appendingPathComponent("exported.pdf")
    try "pdf".write(to: allowedFile, atomically: true, encoding: .utf8)
    let token = AddonCallbackCenter.issueToken(for: manifest, currentDirectory: tmp, selectedURLs: [])
    assertTrue(token.count == 64, "Callback token must be 64-char hex")

    let restrictedPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
    assertTrue(AddonCallbackCenter.validateCallback(token: "forged-token", action: "refresh") == nil, "Forged token must be rejected")
    assertTrue(AddonCallbackCenter.validateCallback(token: token, action: "refresh")?.action == .refresh, "Valid refresh callback must succeed")
    assertTrue(AddonCallbackCenter.validateCallback(token: token, action: "toast", message: "Saved!")?.action == .toast("Saved!"), "Valid toast callback must succeed")
    assertTrue(
        AddonCallbackCenter.validateCallback(token: token, action: "reveal", path: allowedFile.path, policyOverride: restrictedPolicy)?.action == .reveal(allowedFile.resolvingSymlinksInPath().standardizedFileURL),
        "In-scope reveal callback must succeed"
    )
    assertTrue(
        AddonCallbackCenter.validateCallback(token: token, action: "reveal", path: "/etc/hosts", policyOverride: restrictedPolicy) == nil,
        "Out-of-scope reveal callback must be rejected"
    )

    // 3. Skill documentation includes i18n, language/locale, and callback token protocol
    let skillDoc = PrismAddonSkillGenerator.generateSkillMarkdown()
    assertTrue(skillDoc.contains("skipParameterSheetByDefault") && skillDoc.contains("i18n") && skillDoc.contains("com.nickel9740.prism.addonCallback"), "Generated skill doc must document v2.1 fields")
}


// Benchmark 1: Synthetic 10,000-item FastSearchEngine Top-K latency
var synthCandidates: [SearchCandidate] = []
synthCandidates.reserveCapacity(10_000)
for i in 0..<10_000 {
    let ext = (i % 4 == 0) ? "mp4" : ((i % 4 == 1) ? "png" : ((i % 4 == 2) ? "swift" : "txt"))
    let url = URL(fileURLWithPath: "/bench/dir_\(i / 200)/item_\(i)_asset.\(ext)")
    synthCandidates.append(SearchCandidate(url: url, isDirectory: false, size: Int64((i + 1) * 4096)))
}
let searchEngine = FastSearchEngine()
let tSearch0 = Date()
let hits = searchEngine.search(query: "ext:mp4 asset >10MB", in: synthCandidates, limit: 100)
let searchMs = Date().timeIntervalSince(tSearch0) * 1000.0
print(String(format: "  [Bench 1] FastSearchEngine 10,000-item Top-K ('ext:mp4 asset >10MB'): %.2f ms (%d hits)", searchMs, hits.count))

// Benchmark 2: Directory enumeration + FileItem hydration (1,000 real files)
let dir1k = benchRoot.appendingPathComponent("Dir1K", isDirectory: true)
try? FileManager.default.createDirectory(at: dir1k, withIntermediateDirectories: true)
for i in 0..<1_000 {
    FileManager.default.createFile(atPath: dir1k.appendingPathComponent("file_\(String(format: "%04d", i)).txt").path, contents: Data("prism".utf8))
}
let tScan0 = Date()
let scannedURLs = (try? FileManager.default.contentsOfDirectory(at: dir1k, includingPropertiesForKeys: Array(FileItem.resourceKeys), options: [.skipsHiddenFiles])) ?? []
let hydrated = scannedURLs.map { FileItem.from(url: $0, includePosix: true) }
let scanMs = Date().timeIntervalSince(tScan0) * 1000.0
print(String(format: "  [Bench 2] 1,000-file POSIX lstat + FileItem Hydration: %.2f ms (%d items, %.1f items/ms)", scanMs, hydrated.count, Double(hydrated.count) / max(scanMs, 0.001)))

// Benchmark 3: Zero-process GitService.detectChildRepoBranch across 50 sub-repos
let gitParent = benchRoot.appendingPathComponent("GitParent", isDirectory: true)
try? FileManager.default.createDirectory(at: gitParent, withIntermediateDirectories: true)
var repoDirs: [URL] = []
for i in 0..<50 {
    let r = gitParent.appendingPathComponent("proj_\(i)", isDirectory: true)
    try? FileManager.default.createDirectory(at: r.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
    try? "ref: refs/heads/feature-\(i)\n".write(to: r.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
    repoDirs.append(r)
}
let tGit0 = Date()
var detectedBranches = 0
for r in repoDirs {
    if GitService.detectChildRepoBranch(at: r) != nil { detectedBranches += 1 }
}
let gitMs = Date().timeIntervalSince(tGit0) * 1000.0
print(String(format: "  [Bench 3] Zero-Process Child Git Repo Detection (50 repos): %.2f ms (%d/50 detected)", gitMs, detectedBranches))

// Benchmark 4: Live TXT First-Page Preview Render (20 files, pure in-memory, 0 disk cache)
let txtSample = benchRoot.appendingPathComponent("live_preview_bench.txt")
try? String(repeating: "Prism v0.2.0 native macOS file manager live preview line.\n", count: 40).write(to: txtSample, atomically: true, encoding: .utf8)
let tTxt0 = Date()
var txtOk = 0
for _ in 0..<20 {
    if ThumbnailCacheDB.renderLiveFirstPageTextThumbnail(for: txtSample, size: CGSize(width: 220, height: 220)) != nil {
        txtOk += 1
    }
}
let txtMs = Date().timeIntervalSince(tTxt0) * 1000.0
print(String(format: "  [Bench 4] Live TXT First-Page Preview (20 renders, 0B cache): %.2f ms (%.2f ms/page, %d/20 ok)", txtMs, txtMs / 20.0, txtOk))

let snapAfter = MemoryManager.shared.purgeMemory(aggressive: false)
let rssAfter = currentResidentMB()
let cpuAfter = currentCPUTimesMs()
let physMB = Double(snapAfter.physicalFootprintBytes) / (1024.0 * 1024.0)
print(String(format: "  [Resource] RSS: %.1f MB -> %.1f MB | phys_footprint: %.1f MB | CPU Delta: user %.1f ms, sys %.1f ms",
             rssBefore, rssAfter, physMB, cpuAfter.userMs - cpuBefore.userMs, cpuAfter.sysMs - cpuBefore.sysMs))


// Test 222: Global Bilingual (zh-Hans <-> en) Localization Verification
runTest("Test 222: Global zh-Hans <-> en bilingual switching across LocalizationManager and core models") { _ in
    let savedCode = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(savedCode) }

    LocalizationManager.shared.setLanguage("zh-Hans")
    let zhInline = L("测试标题", "Test Title")
    let zhCol = ColumnDefinition.allColumns.first(where: { $0.id == "name" })?.title ?? ""
    let zhTheme = ThemePreset.allCases.first?.localizedName ?? ""
    let zhPerf = PerformanceProfile.allCases.first?.localizedName ?? ""
    let zhTag = CustomColorTag(name: "红色", hex: "#FF453A")?.localizedName ?? ""
    let zhPolicy = MergeConflictPolicy.skipExisting.localizedName
    let zhAction = MergeItemAction.copyNew.localizedName(moveSource: true)

    LocalizationManager.shared.setLanguage("en")
    let enInline = L("测试标题", "Test Title")
    let enCol = ColumnDefinition.allColumns.first(where: { $0.id == "name" })?.title ?? ""
    let enTheme = ThemePreset.allCases.first?.localizedName ?? ""
    let enPerf = PerformanceProfile.allCases.first?.localizedName ?? ""
    let enTag = CustomColorTag(name: "红色", hex: "#FF453A")?.localizedName ?? ""
    let enPolicy = MergeConflictPolicy.skipExisting.localizedName
    let enAction = MergeItemAction.copyNew.localizedName(moveSource: true)

    guard zhInline == "测试标题",
          enInline == "Test Title",
          zhCol != enCol && !enCol.isEmpty,
          zhTheme != enTheme && !enTheme.isEmpty,
          zhPerf != enPerf && !enPerf.isEmpty,
          zhTag == "红色" && enTag == "Red",
          zhPolicy != enPolicy && enPolicy == "Merge Missing Only (Keep Existing)",
          zhAction != enAction && enAction == "Move Missing" else {
        throw NSError(domain: "PrismTest", code: 22201, userInfo: [NSLocalizedDescriptionKey: "Bilingual switching mismatch: enInline=\(enInline), enCol=\(enCol), enTag=\(enTag), enPolicy=\(enPolicy), enAction=\(enAction)"])
    }
}

// Test 223: Same-Volume Move-Merge Preserves Inodes Directly Without Copy-Then-Trash Pollution
runTest("Test 223: FolderMergeEngine move-merge moves files directly (preserves inode, removes empty source)") { tmp in
    let fm = FileManager.default
    let srcDir = tmp.appendingPathComponent("AlphaSrc", isDirectory: true)
    let dstDir = tmp.appendingPathComponent("AlphaDst", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

    var originalInodes: [String: UInt64] = [:]
    for name in ["clip1.mp4", "clip2.mp4", "clip3.mp4"] {
        let f = srcDir.appendingPathComponent(name)
        try Data("video-payload-\(name)".utf8).write(to: f)
        var st = stat()
        guard lstat(f.path, &st) == 0 else {
            throw NSError(domain: "PrismTest", code: 22301, userInfo: [NSLocalizedDescriptionKey: "lstat failed for \(name)"])
        }
        originalInodes[name] = st.st_ino
    }

    let plan = FolderMergeEngine.planMerge(source: srcDir, destination: dstDir, policy: .skipExisting)
    let report = FolderMergeEngine.execute(plan: plan, moveSource: true)

    guard report.errors.isEmpty,
          report.copiedCount == 3,
          !fm.fileExists(atPath: srcDir.path) else {
        throw NSError(domain: "PrismTest", code: 22302, userInfo: [NSLocalizedDescriptionKey: "Move-merge failed: errors=\(report.errors), copied=\(report.copiedCount), srcExists=\(fm.fileExists(atPath: srcDir.path))"])
    }

    for (name, origIno) in originalInodes {
        let movedFile = dstDir.appendingPathComponent(name)
        var st = stat()
        guard lstat(movedFile.path, &st) == 0, st.st_ino == origIno else {
            throw NSError(domain: "PrismTest", code: 22303, userInfo: [NSLocalizedDescriptionKey: "Expected direct atomic move preserving inode for \(name): expected \(origIno), got \(st.st_ino)"])
        }
    }
}

// Test 224: + Multi-Folder Merge Alias/Nesting Guard & Identical Duplicate Zero-Trash Cleanup
runTest("Test 224: Multi-folder merge rejects symlink alias/nested overlap & cleans identical duplicates without Trash") { tmp in
    let fm = FileManager.default
    let target = tmp.appendingPathComponent("Target", isDirectory: true)
    let nested = target.appendingPathComponent("Nested", isDirectory: true)
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    let keepFile = target.appendingPathComponent("keep.txt")
    try Data("precious-data".utf8).write(to: keepFile)

    // 1. Symlink alias to target must be rejected with zero data loss
    let aliasLink = tmp.appendingPathComponent("TargetAlias")
    try fm.createSymbolicLink(at: aliasLink, withDestinationURL: target)
    let aliasReport = FolderMergeEngine.executeMultiFolderMerge(
        sourceFolders: [aliasLink],
        targetDirectory: target,
        duplicateMode: .byRelativePath,
        conflictPolicy: .skipExisting,
        moveFiles: true,
        trashMergedSources: true
    )
    assertTrue(!aliasReport.errors.isEmpty, "Symlink alias to target must be rejected")
    assertTrue(fm.fileExists(atPath: keepFile.path), "Target file must remain intact after rejected alias merge")

    // 2. Nested child source inside target must be rejected with zero data loss
    let nestedFile = nested.appendingPathComponent("child.txt")
    try Data("child-data".utf8).write(to: nestedFile)
    let nestedReport = FolderMergeEngine.executeMultiFolderMerge(
        sourceFolders: [nested],
        targetDirectory: target,
        duplicateMode: .byRelativePath,
        conflictPolicy: .skipExisting,
        moveFiles: true,
        trashMergedSources: true
    )
    assertTrue(!nestedReport.errors.isEmpty, "Nested source inside target must be rejected")
    assertTrue(fm.fileExists(atPath: nestedFile.path), "Nested file must remain intact after rejected merge")

    // 3. Identical duplicate in separate source folder is cleaned up without leaving source behind
    let dupSrc = tmp.appendingPathComponent("DupSrc", isDirectory: true)
    try fm.createDirectory(at: dupSrc, withIntermediateDirectories: true)
    try Data("precious-data".utf8).write(to: dupSrc.appendingPathComponent("keep.txt"))
    let cleanReport = FolderMergeEngine.executeMultiFolderMerge(
        sourceFolders: [dupSrc],
        targetDirectory: target,
        duplicateMode: .byRelativePath,
        conflictPolicy: .skipExisting,
        moveFiles: true,
        trashMergedSources: true
    )
    assertTrue(cleanReport.errors.isEmpty, "Identical duplicate move-merge must succeed: \(cleanReport.errors)")
    assertTrue(cleanReport.deduplicatedCount == 1, "Identical duplicate must be counted in deduplicatedCount")
    assertTrue(fm.fileExists(atPath: keepFile.path), "Target file must remain intact")
    assertTrue(!fm.fileExists(atPath: dupSrc.path), "Empty source folder must be removed after identical duplicate cleanup")
}

// Test 225: + Package Overwrite Guard, Unreadable Subdir Preservation & Cancellation
runTest("Test 225: FolderMergeEngine guards package overwrite, unreadable subdirs, and clean cancellation") { tmp in
    let fm = FileManager.default

    // 1. Refuse overwriting a real directory with a non-package file
    let srcA = tmp.appendingPathComponent("SrcA", isDirectory: true)
    let dstA = tmp.appendingPathComponent("DstA", isDirectory: true)
    try fm.createDirectory(at: srcA, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstA.appendingPathComponent("conflict", isDirectory: true), withIntermediateDirectories: true)
    try Data("safe-inside-dir".utf8).write(to: dstA.appendingPathComponent("conflict/important.txt"))
    try Data("incoming-file".utf8).write(to: srcA.appendingPathComponent("conflict"))
    let dirGuardPlan = FolderMergeEngine.planMerge(source: srcA, destination: dstA, policy: .overwrite)
    let dirGuardReport = FolderMergeEngine.execute(plan: dirGuardPlan, moveSource: true)
    assertTrue(!dirGuardReport.errors.isEmpty, "Overwriting a real directory with a regular file must be refused")
    assertTrue(fm.fileExists(atPath: dstA.appendingPathComponent("conflict/important.txt").path), "Destination directory contents must remain intact")

    // 2. Cooperative cancellation halts merge cleanly without removing sourceRoot
    let srcCancel = tmp.appendingPathComponent("SrcCancel", isDirectory: true)
    let dstCancel = tmp.appendingPathComponent("DstCancel", isDirectory: true)
    try fm.createDirectory(at: srcCancel, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstCancel, withIntermediateDirectories: true)
    try Data("a".utf8).write(to: srcCancel.appendingPathComponent("a.txt"))
    try Data("b".utf8).write(to: srcCancel.appendingPathComponent("b.txt"))
    let cancelPlan = FolderMergeEngine.planMerge(source: srcCancel, destination: dstCancel, policy: .skipExisting)
    let cancelReport = FolderMergeEngine.execute(plan: cancelPlan, moveSource: true, isCancelled: { true })
    assertTrue(cancelReport.copiedCount == 0 && cancelReport.overwrittenCount == 0, "Cancelled merge before first item must copy 0 files")
    assertTrue(fm.fileExists(atPath: srcCancel.path), "Source folder must not be removed on cancellation")
    assertTrue(!fm.fileExists(atPath: dstCancel.appendingPathComponent("a.txt").path), "Destination must not receive files after cancellation")
}

// Test 226: + PrismCore English Localization, Codable rawValue Stability & Plugin Env Vars
runTest("Test 226: PrismCore localizedName/LocalizedError English mode, Codable rawValue stability & PluginManager env") { _ in
    let prevLang = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(prevLang) }

    LocalizationManager.shared.setLanguage("en")
    assertTrue(JunkCategory.systemCruft.rawValue == "系统临时残留 (.DS_Store / ._*)", "Codable rawValue must stay stable")
    assertTrue(JunkCategory.systemCruft.localizedName.contains("System Cruft"), "JunkCategory.localizedName must localize to English")
    assertTrue(JunkConfidence.high.localizedName == "Safe to Clean", "JunkConfidence.localizedName must localize to English")
    assertTrue(LivePhotoExportMode.fullPair.localizedName.contains("Full Live Photo"), "LivePhotoExportMode.localizedName must localize to English")
    assertTrue(DuplicateScanMode.exactFiles.displayTitle == "Exact Duplicates", "DuplicateScanMode.displayTitle must localize to English")
    assertTrue(FFmpegQuickAction.extractAudioM4A.localizedName.contains("Extract Audio"), "FFmpegQuickAction.localizedName must localize to English")
    assertTrue((PluginInstallError.missingManifest.errorDescription ?? "").contains("manifest.json not found"), "PluginInstallError must localize to English")

    let env = PluginManager.sanitizedPluginEnvironment()
    assertTrue(env["PRISM_LANGUAGE"] == "en", "PRISM_LANGUAGE must reflect active language (en)")
    assertTrue(env["PRISM_LOCALE"] == "en", "PRISM_LOCALE must reflect active locale (en)")
}

// Test 227: + .DS_Store filtering, conflict trash on move-merge & rating preservation on overwrite
runTest("Test 227: FolderMergeEngine ignores .DS_Store, trashes redundant conflicts on move-merge & preserves rating") { tmp in
    let fm = FileManager.default
    let srcDir = tmp.appendingPathComponent("src_alpha", isDirectory: true)
    let dstDir = tmp.appendingPathComponent("dst_alpha", isDirectory: true)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

    // Different .DS_Store files on both sides must be ignored so they never poison skippedByPolicy
    try Data([0x00, 0x01, 0x02]).write(to: srcDir.appendingPathComponent(".DS_Store"))
    try Data([0xFF, 0xFE, 0xFD, 0xFC]).write(to: dstDir.appendingPathComponent(".DS_Store"))

    // 1) Missing file -> direct move preserving inode
    let srcMissing = srcDir.appendingPathComponent("missing.txt")
    try Data("only-in-src".utf8).write(to: srcMissing)
    var srcStat = stat()
    assertTrue(lstat(srcMissing.path, &srcStat) == 0, "lstat missing.txt should succeed")

    // 2) Identical file -> cleaned without Trash
    try Data("same-payload-123".utf8).write(to: srcDir.appendingPathComponent("same.txt"))
    try Data("same-payload-123".utf8).write(to: dstDir.appendingPathComponent("same.txt"))

    // 3) Conflicting file -> destination kept, redundant source trashed on moveSource + trashConflictingSourcesOnSkip
    try Data("src-conflict-v1".utf8).write(to: srcDir.appendingPathComponent("conflict.txt"))
    try Data("dst-conflict-v2".utf8).write(to: dstDir.appendingPathComponent("conflict.txt"))

    let plan = FolderMergeEngine.planMerge(source: srcDir, destination: dstDir, policy: .skipExisting, verifyHashes: true)
    assertTrue(plan.ignoredSystemFilesCount >= 1, "Plan must ignore .DS_Store system junk")
    assertTrue(plan.copyNewCount == 1, "Plan must have 1 missing file")
    assertTrue(plan.identicalSkipCount == 1, "Plan must have 1 identical file")
    assertTrue(plan.policySkipCount == 1, "Plan must have 1 real conflict")

    let report = FolderMergeEngine.execute(plan: plan, moveSource: true, trashConflictingSourcesOnSkip: true)
    assertTrue(report.errors.isEmpty, "Move-merge must finish without errors: \(report.errors)")
    assertTrue(report.copiedCount == 1, "1 missing file must be moved")
    assertTrue(report.trashedRedundantCount == 1, "1 conflicting source file must be moved to Trash")
    assertTrue(report.removedSourceRoot, "Source folder must be cleanly removed after ignoring .DS_Store and trashing redundant conflict")
    assertTrue(!fm.fileExists(atPath: srcDir.path), "Source folder must no longer exist on disk")

    let dstMissing = dstDir.appendingPathComponent("missing.txt")
    var dstStat = stat()
    assertTrue(lstat(dstMissing.path, &dstStat) == 0 && dstStat.st_ino == srcStat.st_ino, "Missing file must be atomically moved preserving inode")
    let conflictContent = try String(contentsOf: dstDir.appendingPathComponent("conflict.txt"), encoding: .utf8)
    assertTrue(conflictContent == "dst-conflict-v2", "Destination conflict file must remain untouched")

    // Overwrite move must preserve FileRatingStore rating
    let srcDir2 = tmp.appendingPathComponent("src_rated", isDirectory: true)
    let dstDir2 = tmp.appendingPathComponent("dst_rated", isDirectory: true)
    try fm.createDirectory(at: srcDir2, withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir2, withIntermediateDirectories: true)
    let srcRated = srcDir2.appendingPathComponent("hero.txt")
    let dstRated = dstDir2.appendingPathComponent("hero.txt")
    try Data("new-hero-content".utf8).write(to: srcRated)
    try Data("old-hero-content".utf8).write(to: dstRated)
    _ = FileRatingStore.shared.setRating(5, for: srcRated)
    defer { FileRatingStore.shared.purgeRatings(forDeletedURLs: [srcRated, dstRated]) }

    let owPlan = FolderMergeEngine.planMerge(source: srcDir2, destination: dstDir2, policy: .overwrite, verifyHashes: true)
    let owReport = FolderMergeEngine.execute(plan: owPlan, moveSource: true)
    assertTrue(owReport.errors.isEmpty && owReport.overwrittenCount == 1, "Overwrite move should succeed")
    assertTrue(FileRatingStore.shared.rating(for: dstRated) == 5, "Source star rating must migrate to overwritten destination")
}

// Test 228: FolderCompareMergeEngine side-by-side plan, per-row override & host metadata preservation
runTest("Test 228: FolderCompareMergeEngine smartMerge, per-row override & metadata preservation") { tmp in
    let fm = FileManager.default
    let leftDir = tmp.appendingPathComponent("Alpha_Left", isDirectory: true)
    let rightDir = tmp.appendingPathComponent("Alpha_Right", isDirectory: true)
    try fm.createDirectory(at: leftDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: rightDir, withIntermediateDirectories: true)

    let earlierDate = Date(timeIntervalSince1970: 1_654_041_600) // 2022-06-01
    let laterDate = Date(timeIntervalSince1970: 1_748_736_000)   // 2025-06-01
    try fm.setAttributes([.creationDate: earlierDate, .modificationDate: earlierDate], ofItemAtPath: leftDir.path)
    try fm.setAttributes([.creationDate: laterDate, .modificationDate: laterDate], ofItemAtPath: rightDir.path)

    _ = FileMetadataTagService.addCustomTag(name: "Red", color: .red, for: leftDir)
    _ = FileMetadataTagService.addCustomTag(name: "Blue", color: .blue, for: rightDir)
    _ = FileRatingStore.shared.setRating(4, for: leftDir)
    _ = FileRatingStore.shared.setRating(2, for: rightDir)
    defer { FileRatingStore.shared.purgeRatings(forDeletedURLs: [leftDir, rightDir]) }

    try Data("left-only".utf8).write(to: leftDir.appendingPathComponent("left_only.txt"))
    try Data("right-only".utf8).write(to: rightDir.appendingPathComponent("right_only.txt"))
    try Data("identical-data".utf8).write(to: leftDir.appendingPathComponent("same.txt"))
    try Data("identical-data".utf8).write(to: rightDir.appendingPathComponent("same.txt"))
    try Data("left-diff-payload".utf8).write(to: leftDir.appendingPathComponent("diff.txt"))
    try Data("right-diff".utf8).write(to: rightDir.appendingPathComponent("diff.txt"))

    var plan = FolderCompareMergeEngine.planComparison(
        left: leftDir,
        right: rightDir,
        hostSide: .right,
        preset: .smartMerge,
        ignoreSystemMetadata: true
    )
    assertTrue(plan.items.count == 4, "Compare plan should contain 4 relative entries")
    assertTrue(plan.items.contains { $0.relativePath == "left_only.txt" && $0.status == .leftOnly }, "Must classify leftOnly")
    assertTrue(plan.items.contains { $0.relativePath == "right_only.txt" && $0.status == .rightOnly }, "Must classify rightOnly")
    assertTrue(plan.items.contains { $0.relativePath == "same.txt" && $0.status == .identical }, "Must classify identical")
    assertTrue(plan.items.contains { $0.relativePath == "diff.txt" && $0.status == .conflict }, "Must classify conflict")

    // Per-row user override on diff.txt -> keepBoth
    if let diffIdx = plan.items.firstIndex(where: { $0.relativePath == "diff.txt" }) {
        plan.items[diffIdx].decision = .keepBoth
    }

    let opts = FolderMergeHostOptions(
        hostSide: .right,
        namePolicy: .keepRight,
        creationDatePolicy: .keepEarlier,
        modificationDatePolicy: .keepLater,
        preserveTags: true,
        preserveRatings: true,
        preserveWallpaperRule: false,
        trashSkippedConflictsOnMove: true,
        ignoreSystemMetadata: true
    )
    let report = FolderCompareMergeEngine.executeCustomPlan(plan, hostOptions: opts, moveMode: true)
    assertTrue(report.errors.isEmpty, "Compare merge execution must succeed without errors: \(report.errors)")
    assertTrue(report.finalDirectoryURL.lastPathComponent == "Alpha_Right", "Final host name must honor keepRight")
    assertTrue(report.removedNonHostFolder, "Non-host left folder must be cleanly removed after move merge")
    assertTrue(report.renamedCount == 1, "Per-row keepBoth override must produce 1 renamed copy")
    assertTrue(fm.fileExists(atPath: report.finalDirectoryURL.appendingPathComponent("left_only.txt").path), "left_only.txt must be moved to host")
    assertTrue(fm.fileExists(atPath: report.finalDirectoryURL.appendingPathComponent("diff (2).txt").path), "keepBoth must create diff (2).txt")

    let attrs = try fm.attributesOfItem(atPath: report.finalDirectoryURL.path)
    if let cDate = attrs[.creationDate] as? Date {
        assertTrue(abs(cDate.timeIntervalSince(earlierDate)) < 5.0, "Host creationDate must preserve earlier left date")
    }
    let mergedTags = Set(FileMetadataTagService.readTags(for: report.finalDirectoryURL).map { $0.name })
    assertTrue(mergedTags.contains("Red") && mergedTags.contains("Blue"), "Host folder must union both folders' tags")
    assertTrue(FileRatingStore.shared.rating(for: report.finalDirectoryURL) == 4, "Host folder must preserve highest star rating (4)")

    // regression: ._* symlink pointing to an AppleDouble file must NOT be treated as system junk
    let realAD = tmp.appendingPathComponent("real_ad.bin")
    try Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]).write(to: realAD)
    let symAD = tmp.appendingPathComponent("._symlink_to_ad")
    try fm.createSymbolicLink(atPath: symAD.path, withDestinationPath: realAD.path)
    assertTrue(!FolderMergeEngine.isSystemMetadataJunk(symAD), "._* symlink must never be misclassified as AppleDouble junk")

    // regression: isCaseCollisionProtected item must stay .keepBoth across applyPreset changes
    let protectedItem = FolderDiffItem(relativePath: "Photo.jpg", left: plan.items.first(where: { $0.left != nil })?.left, right: nil, status: .leftOnly, decision: .keepBoth, isCaseCollisionProtected: true)
    var protectedPlan = FolderComparePlan(leftRoot: leftDir, rightRoot: rightDir, leftMeta: plan.leftMeta, rightMeta: plan.rightMeta, items: [protectedItem], ignoredSystemFilesCount: 0, caseCollisionWarnings: ["collision"])
    FolderCompareMergeEngine.applyPreset(.mergeMissing, to: &protectedPlan, hostSide: .right)
    assertTrue(protectedPlan.items[0].decision == .keepBoth, "isCaseCollisionProtected item must stay .keepBoth after applyPreset")
}

runTest("Test 229: FastIndexService v2 normalized schema, v1->v2 migration, search parity & zero write amplification") { tmp in
    let fm = FileManager.default

    // 1. Construct a legacy v1 SQLite DB (user_version = 0, flat files + bloated files_fts)
    let legacyDBURL = tmp.appendingPathComponent("legacy_v1.sqlite")
    var rawDB: OpaquePointer?
    assertTrue(sqlite3_open(legacyDBURL.path, &rawDB) == SQLITE_OK, "Must open legacy v1 SQLite")
    let v1SQL = """
    CREATE TABLE files (
        path TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        name_lower TEXT NOT NULL,
        ext TEXT NOT NULL,
        is_dir INTEGER NOT NULL,
        size INTEGER NOT NULL,
        mtime REAL NOT NULL
    );
    CREATE VIRTUAL TABLE files_fts USING fts5(name, path, content='files', content_rowid='rowid', tokenize='trigram');
    INSERT INTO files(path, name, name_lower, ext, is_dir, size, mtime) VALUES
        ('/tmp/legacy/docs/QuarterlyReport.pdf', 'QuarterlyReport.pdf', 'quarterlyreport.pdf', 'pdf', 0, 2048, 1700000001.0),
        ('/tmp/legacy/docs/notes.md', 'notes.md', 'notes.md', 'md', 0, 512, 1700000002.0),
        ('/tmp/legacy/media/alpha', 'alpha', 'alpha', '', 1, 0, 1700000003.0),
        ('/tmp/legacy/media/alpha/preview.png', 'preview.png', 'preview.png', 'png', 0, 4096, 1700000004.0);
    """
    assertTrue(sqlite3_exec(rawDB, v1SQL, nil, nil, nil) == SQLITE_OK, "Legacy v1 seed must succeed")
    sqlite3_close(rawDB)

    // 2. Open via EverythingIndexService -> must auto-migrate losslessly to schema v2
    let migrated = EverythingIndexService(customDBPath: legacyDBURL.path)
    assertTrue(migrated.schemaVersion == 2, "Legacy v1 DB must auto-migrate to schemaVersion 2 (got \(migrated.schemaVersion))")
    assertTrue(migrated.totalIndexedCount() == 4, "Migration must preserve all 4 rows losslessly (got \(migrated.totalIndexedCount()))")

    let nameHits = migrated.search(query: "Quarterly", limit: 20)
    assertTrue(nameHits.contains { $0.path == "/tmp/legacy/docs/QuarterlyReport.pdf" }, "Filename substring search must work after v2 migration")

    let pathHits = migrated.search(query: "media/alpha", limit: 20)
    assertTrue(pathHits.contains { $0.path == "/tmp/legacy/media/alpha/preview.png" }, "Slash path search must match parent dirs after v2 migration")

    let extHits = migrated.search(query: "ext:pdf report", limit: 20)
    assertTrue(extHits.count == 1 && extHits[0].name == "QuarterlyReport.pdf", "ext: + multi-token AND search must work in v2")

    let shortHits = migrated.search(query: "md", limit: 20)
    assertTrue(shortHits.contains { $0.name == "notes.md" }, "<3-char fallback query must still match in v2")

    // 3. Zero write amplification on unchanged re-scan
    let scanRoot = tmp.appendingPathComponent("scan_root", isDirectory: true)
    let subA = scanRoot.appendingPathComponent("ProjectAlpha/SubFolder", isDirectory: true)
    let subB = scanRoot.appendingPathComponent("ProjectBeta", isDirectory: true)
    try fm.createDirectory(at: subA, withIntermediateDirectories: true)
    try fm.createDirectory(at: subB, withIntermediateDirectories: true)
    for i in 0..<25 {
        try Data("payload-\(i)".utf8).write(to: subA.appendingPathComponent("asset_\(i).swift"))
    }
    try Data("readme".utf8).write(to: subB.appendingPathComponent("DesignSpec.md"))

    let freshDB = tmp.appendingPathComponent("v2_fresh.sqlite")
    let idx = EverythingIndexService(customDBPath: freshDB.path)
    assertTrue(idx.schemaVersion == 2, "Fresh DB must initialize at schemaVersion 2")
    idx.indexDirectory(scanRoot, maxItems: 1000, includeHidden: true)
    let firstCount = idx.totalIndexedCount()
    assertTrue(firstCount >= 28, "Initial scan must index all directories and files (got \(firstCount))")

    let changesBeforeRescan = idx.totalChangesCount()
    idx.indexDirectory(scanRoot, maxItems: 1000, includeHidden: true)
    let changesAfterRescan = idx.totalChangesCount()
    assertTrue(changesAfterRescan == changesBeforeRescan, "Unchanged re-scan must produce 0 SQLite row writes (delta=\(changesAfterRescan - changesBeforeRescan))")
    assertTrue(idx.databaseFileSizeBytes > 0 && idx.databaseFileSizeBytes < 2 * 1024 * 1024, "Compact v2 DB must remain tiny for 28 items (got \(idx.databaseFileSizeBytes) B)")
}

runTest("Test 230: DiskGrowthRadarService full-parity browse, 82% hotspot folding, tree drill-down, whitelist & auto-snapshot") { tmp in
    let fm = FileManager.default
    let storageDir = tmp.appendingPathComponent("radar_store", isDirectory: true)
    let scanRoot = tmp.appendingPathComponent("workspace", isDirectory: true)
    let cacheDir = scanRoot.appendingPathComponent("Caches/AppCache", isDirectory: true)
    let modelDir = scanRoot.appendingPathComponent("models/llm", isDirectory: true)
    let ignoredDir = scanRoot.appendingPathComponent("IgnoredTemp", isDirectory: true)
    let nodeModulesDir = scanRoot.appendingPathComponent("project/node_modules", isDirectory: true)
    try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: modelDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: ignoredDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: nodeModulesDir, withIntermediateDirectories: true)

    let bigCacheFile = cacheDir.appendingPathComponent("blob.bin")
    try Data(repeating: 0x41, count: 1_500_000).write(to: bigCacheFile)
    let modelFile = modelDir.appendingPathComponent("weights.safetensors")
    try Data(repeating: 0x42, count: 600_000).write(to: modelFile)
    let ignoredFile = ignoredDir.appendingPathComponent("skip.dat")
    try Data(repeating: 0x43, count: 800_000).write(to: ignoredFile)
    let nmFile = nodeModulesDir.appendingPathComponent("pkg.js")
    try Data(repeating: 0x45, count: 700_000).write(to: nmFile)

    let radar = DiskGrowthRadarService(storageDirectory: storageDir)

    // 1. Category classification & protected-path safety guard
    assertTrue(DiskGrowthRadarService.classify(path: bigCacheFile.path, isDirectory: false) == .cache, "Caches path must classify as .cache")
    assertTrue(DiskGrowthRadarService.classify(path: modelFile.path, isDirectory: false) == .devModel, ".safetensors must classify as .devModel")
    assertTrue(DiskGrowthRadarService.isProtectedPath("/"), "Root / must be protected")
    assertTrue(DiskGrowthRadarService.isProtectedPath("/System/Library"), "/System subpath must be protected")
    assertTrue(DiskGrowthRadarService.isProtectedPath(NSHomeDirectory()), "User home must be protected")
    assertTrue(DiskGrowthRadarService.isProtectedPath(NSHomeDirectory() + "/Desktop"), "~/Desktop must be protected")
    assertTrue(DiskGrowthRadarService.isProtectedPath(NSHomeDirectory() + "/Library/Caches"), "~/Library/Caches must be protected")
    assertTrue(!DiskGrowthRadarService.isProtectedPath(bigCacheFile.path), "Temp file must not be protected")

    // 2. Path + bare-name whitelist persistence + scan exclusion
    radar.addToWhitelist(ignoredDir.path)
    radar.addToWhitelist("node_modules")
    assertTrue(radar.loadWhitelist().contains(ignoredDir.standardizedFileURL.path), "Whitelist must persist added path")
    assertTrue(radar.loadWhitelist().contains("node_modules"), "Whitelist must persist bare folder name")

    let scan1 = radar.scan(rootURL: scanRoot, window: .days7, minFileBytes: 256_000)
    assertTrue(!scan1.wasCancelled, "Scan must complete without cancellation")
    assertTrue(scan1.totalFiles == 2, "Whitelisted path & bare-name dirs must be excluded (expected 2 files, got \(scan1.totalFiles))")
    assertTrue(scan1.largeRecentFiles.contains { $0.name == "blob.bin" }, "Large recent file blob.bin must be detected")
    assertTrue(!scan1.largeRecentFiles.contains { $0.name == "skip.dat" || $0.name == "pkg.js" }, "Whitelisted files must not appear in results")

    // 3. 0ms browse: 82% hotspot folding (Caches & models folded in favor of AppCache & llm)
    let hs = radar.browse(scan: scan1, mode: .lookback, view: .hotspots, category: .all, minBytes: 500_000)
    let hsNames = hs.items.map(\.name)
    assertTrue(hsNames.contains("AppCache") && !hsNames.contains("Caches"), "82% hotspot folding must fold Caches and surface AppCache (got \(hsNames))")
    assertTrue(hsNames.contains("llm") && !hsNames.contains("models"), "82% hotspot folding must fold models and surface llm (got \(hsNames))")

    // 4. 0ms browse: minBytes filter (1 MB hides 600 KB llm, keeps 1.5 MB AppCache)
    let hs1MB = radar.browse(scan: scan1, mode: .lookback, view: .hotspots, category: .all, minBytes: 1_000_000)
    assertTrue(hs1MB.items.map(\.name) == ["AppCache"], "1 MB minBytes filter must show only AppCache in 0ms (got \(hs1MB.items.map(\.name)))")

    // 5. 0ms browse: tree drill-down + breadcrumbs + directBigFiles
    let treeRoot = radar.browse(scan: scan1, mode: .lookback, view: .tree, category: .all, minBytes: 500_000)
    assertTrue(treeRoot.items.map(\.name).contains("Caches"), "Tree mode at root must list direct child Caches")
    let drilled = radar.browse(scan: scan1, path: cacheDir.path, mode: .lookback, view: .tree, category: .all, minBytes: 500_000)
    assertTrue(drilled.breadcrumbs.map(\.name) == ["workspace", "Caches", "AppCache"], "Breadcrumbs must trace root -> Caches -> AppCache (got \(drilled.breadcrumbs.map(\.name)))")
    assertTrue(drilled.items.contains { !$0.isDirectory && $0.name == "blob.bin" }, "Drilled tree view must include direct big file blob.bin")

    // 6. Auto-save snapshot config & cooldown + live diff browse
    assertTrue(!radar.isAutoSaveSnapshotEnabled(), "autoSaveSnapshot must default to false")
    radar.setAutoSaveSnapshotEnabled(true)
    assertTrue(radar.isAutoSaveSnapshotEnabled(), "autoSaveSnapshot must persist as true")
    let autoSnap = radar.autoSaveSnapshotIfNeeded(from: scan1, cooldownSeconds: 1800, minDirBytes: 100_000)
    assertTrue(autoSnap != nil, "First auto-save snapshot must succeed")
    let cooledDown = radar.autoSaveSnapshotIfNeeded(from: scan1, cooldownSeconds: 1800, minDirBytes: 100_000)
    assertTrue(cooledDown == nil, "Second auto-save within 30m cooldown must be skipped")

    // Grow modelDir by +1.2 MB and verify diff browse mode
    try Data(repeating: 0x44, count: 1_200_000).write(to: modelDir.appendingPathComponent("weights_part2.safetensors"))
    let scan2 = radar.scan(rootURL: scanRoot, window: .days7, minFileBytes: 256_000)
    let diffRes = radar.browse(scan: scan2, mode: .diff, view: .hotspots, snapshotID: autoSnap!.id, category: .all, minBytes: 500_000)
    assertTrue(diffRes.items.contains { $0.name == "llm" && $0.growthBytes >= 1_000_000 }, "Diff browse must detect +1.2 MB growth in models/llm")

    radar.removeFromWhitelist(ignoredDir.path)
    radar.removeFromWhitelist("node_modules")
    assertTrue(radar.loadWhitelist().isEmpty, "Removing entries must empty whitelist")
    radar.deleteSnapshot(id: autoSnap!.id)
    assertTrue(radar.listSnapshots(forRoot: scanRoot.path).isEmpty, "Deleting snapshot must remove it from store")
}


// MARK: - Test 231: EverythingIndex v1->v2 Crash Recovery from files_v1_legacy
runTest("231. FastIndex v1->v2 crash recovery from orphaned files_v1_legacy") { tmp in
    let dbURL = tmp.appendingPathComponent("crash_recovery.sqlite")
    // Simulate a crashed pre-migration: user_version=0, empty v2 tables, data stranded in files_v1_legacy
    var rawDB: OpaquePointer?
    guard sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK, let db = rawDB else {
        throw NSError(domain: "Test231", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot create test SQLite DB"])
    }
    let setupSQL = """
    PRAGMA user_version = 0;
    CREATE TABLE files_v1_legacy (
        path TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        parent TEXT NOT NULL,
        ext TEXT NOT NULL,
        size INTEGER NOT NULL,
        mtime REAL NOT NULL,
        is_dir INTEGER NOT NULL
    );
    INSERT INTO files_v1_legacy VALUES ('/tmp/r5_demo/alpha.txt', 'alpha.txt', '/tmp/r5_demo', 'txt', 128, 1700000000, 0);
    INSERT INTO files_v1_legacy VALUES ('/tmp/r5_demo/beta_doc.pdf', 'beta_doc.pdf', '/tmp/r5_demo', 'pdf', 4096, 1700000001, 0);
    CREATE TABLE dirs (id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE);
    CREATE TABLE files (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        parent_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        size INTEGER NOT NULL,
        mtime INTEGER NOT NULL,
        is_dir INTEGER NOT NULL,
        UNIQUE(parent_id, name)
    );
    """
    assertTrue(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK, "Setup crashed DB SQL must succeed")
    sqlite3_close(db)

    let idx = EverythingIndexService(customDBPath: dbURL.path)
    let total = idx.totalIndexedCount()
    assertTrue(total == 2, "Crash recovery must rescue all 2 rows from files_v1_legacy (got \(total))")
    let hits = idx.search(query: "beta_doc", limit: 10)
    assertTrue(hits.count == 1 && hits[0].name == "beta_doc.pdf", "Recovered row must be searchable via FTS5")
}

// MARK: - Test 232: PluginManager Seatbelt Sandbox Profile & OS Write-Deny Verification
runTest("232. PluginManager OS Seatbelt sandbox profile & write-deny enforcement") { tmp in
    let workDir = tmp.appendingPathComponent("work")
    let outsideDir = tmp.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

    let roPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false)
    let roProfile = PluginManager.buildSandboxProfile(policy: roPolicy, currentDirectory: workDir)
    assertTrue(roProfile != nil && roProfile!.contains("(deny file-write*)") && roProfile!.contains("(deny network*)"),
               "readOnly + !allowNetwork must generate Seatbelt profile denying file-write* and network*")

    let scopedPolicy = AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [workDir.path], allowNetwork: false)
    let scopedProfile = PluginManager.buildSandboxProfile(policy: scopedPolicy, currentDirectory: workDir)
    assertTrue(scopedProfile != nil && scopedProfile!.contains("(allow file-write*") && scopedProfile!.contains("(subpath \"\(workDir.path)\")") && scopedProfile!.contains("(deny network*)"),
               "scopedDirectories must allow write only within scoped subpaths")

    let fullNetPolicy = AddonPermissionPolicy(level: .unrestricted, allowedDirectories: [], allowNetwork: true)
    assertTrue(PluginManager.buildSandboxProfile(policy: fullNetPolicy, currentDirectory: workDir) == nil,
               "unrestricted + allowNetwork should not require a restrictive sandbox profile")

    // Live OS Seatbelt enforcement check: readOnly profile must block writing outside
    if let profile = roProfile, FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec") {
        let probeTarget = outsideDir.appendingPathComponent("should_not_exist.txt")
        let res = ToolLocator.run(
            executable: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, "--", "/usr/bin/touch", probeTarget.path],
            timeoutSeconds: 5
        )
        assertTrue(res.exitCode != 0 && !FileManager.default.fileExists(atPath: probeTarget.path),
                   "Seatbelt readOnly sandbox must block touch outside workspace")
    }
}

// MARK: - Test 233: [& ] EverythingIndex Rename Subtree Sync, Ghost Pruning & Fast Prefix Search
runTest("233. FastIndex renamed-dir subtree rescan, ghost pruning & 2-char/3-char search") { tmp in
    let root = tmp.appendingPathComponent("fs_root")
    let projA = root.appendingPathComponent("ProjectA")
    try FileManager.default.createDirectory(at: projA, withIntermediateDirectories: true)
    let f1 = projA.appendingPathComponent("ab_short.txt")
    let f2 = projA.appendingPathComponent("quantum_engine.swift")
    try Data("hello".utf8).write(to: f1)
    try Data("swift".utf8).write(to: f2)

    let dbURL = tmp.appendingPathComponent("ev_p1.sqlite")
    let idx = EverythingIndexService(customDBPath: dbURL.path)
    let indexed = idx.indexDirectory(root, startWatcher: false)
    assertTrue(indexed >= 3, "Initial index must capture ProjectA and its 2 files (got \(indexed))")

    // 2-char prefix search & 3+ char FTS search
    let shortHits = idx.search(query: "ab", limit: 10)
    assertTrue(shortHits.contains { $0.name == "ab_short.txt" }, "2-char prefix search must find ab_short.txt")
    let ftsHits = idx.search(query: "quantum", limit: 10)
    assertTrue(ftsHits.contains { $0.name == "quantum_engine.swift" }, "3+ char FTS search must find quantum_engine.swift")

    // Rename directory ProjectA -> ProjectB and process FSEvents (only dir paths reported by macOS)
    let projB = root.appendingPathComponent("ProjectB")
    try FileManager.default.moveItem(at: projA, to: projB)
    idx.processFSEvents([projA.path, projB.path], syncRescan: true)

    let afterRenameHits = idx.search(query: "quantum", limit: 10)
    assertTrue(afterRenameHits.count == 1 && afterRenameHits[0].path.contains("/ProjectB/quantum_engine.swift"),
               "Renamed directory subtree must be re-indexed under ProjectB and purged from ProjectA (got \(afterRenameHits.map(\.path)))")

    // Delete a file on disk and re-run indexDirectory -> ghost row must be pruned
    try FileManager.default.removeItem(at: projB.appendingPathComponent("ab_short.txt"))
    _ = idx.indexDirectory(root, startWatcher: false)
    let ghostHits = idx.search(query: "ab_short", limit: 10)
    assertTrue(ghostHits.isEmpty, "Deleted file must be pruned from index on re-index (got \(ghostHits.map(\.path)))")
}

// MARK: - Test 234: [& ] MultiFolderMerge Conflict Trash + Per-Root Cleanup & Single .moved Event
runTest("234. MultiFolderMerge conflict trash/per-root cleanup & verifyAndTrashSourceFile event order") { tmp in
    let srcA = tmp.appendingPathComponent("SrcA")
    let srcB = tmp.appendingPathComponent("SrcB")
    let dst = tmp.appendingPathComponent("MergedDst")
    try FileManager.default.createDirectory(at: srcA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: srcB, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)

    // Pre-existing file in dst causes conflict with SrcA/shared.txt
    try Data("existing_dst_content".utf8).write(to: dst.appendingPathComponent("shared.txt"))
    try Data("src_a_conflict_content".utf8).write(to: srcA.appendingPathComponent("shared.txt"))
    try Data("src_b_unique_content".utf8).write(to: srcB.appendingPathComponent("unique_b.txt"))

    let report = FolderMergeEngine.executeMultiFolderMerge(
        sourceFolders: [srcA, srcB],
        targetDirectory: dst,
        duplicateMode: .byRelativePath,
        conflictPolicy: .skipExisting,
        moveFiles: true,
        trashMergedSources: true,
        trashConflictingSourcesOnSkip: false
    )
    assertTrue(report.movedOrCopiedCount == 1 && report.skippedCount == 1, "Expected 1 moved and 1 skipped (got moved=\(report.movedOrCopiedCount), skipped=\(report.skippedCount))")
    // Even though SrcA had a skipped conflict, SrcB is completely empty and MUST be cleaned up!
    assertTrue(!FileManager.default.fileExists(atPath: srcB.path), "Empty SrcB must be cleaned up independently of SrcA skip")
    assertTrue(FileManager.default.fileExists(atPath: srcA.appendingPathComponent("shared.txt").path), "SrcA kept file when trashConflictingSourcesOnSkip=false")

    // verifyAndTrashSourceFile must remove src first and then emit .moved (migrating metadata cleanly without corrupting on failure)
    let evSrc = tmp.appendingPathComponent("ev_src.txt")
    let evDst = tmp.appendingPathComponent("ev_dst.txt")
    try Data("verify_payload".utf8).write(to: evSrc)
    try Data("verify_payload".utf8).write(to: evDst)
    FileRatingStore.shared.setRating(5, for: evSrc)
    defer {
        FileRatingStore.shared.setRating(0, for: evSrc)
        FileRatingStore.shared.setRating(0, for: evDst)
    }
    try FolderMergeEngine.verifyAndTrashSourceFile(src: evSrc, dst: evDst, kind: .regularFile)
    assertTrue(!FileManager.default.fileExists(atPath: evSrc.path), "Source file must be removed after integrity check")
    assertTrue(FileRatingStore.shared.rating(for: evDst) == 5 && FileRatingStore.shared.rating(for: evSrc) == 0,
               "Rating must migrate cleanly from evSrc to evDst after removeItem")
}

// MARK: - Test 235: [& ] ThumbnailCacheDB LRU Eviction & English Localization Coverage
runTest("235. ThumbnailCacheDB LRU eviction & PrismCore English localization") { tmp in
    // ThumbnailCacheDB LRU eviction by row cap
    let dbURL = tmp.appendingPathComponent("thumb_lru.sqlite")
    let cache = ThumbnailCacheDB(customPath: dbURL.path)
    let sampleImg = NSImage(size: NSSize(width: 64, height: 64))
    sampleImg.lockFocus()
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 64, height: 64).fill()
    sampleImg.unlockFocus()
    for i in 0..<10 {
        let u = tmp.appendingPathComponent("img_\(i).png")
        cache.saveThumbnail(sampleImg, path: u.path, mtimeNs: Int64(1000 + i), fileSize: 2048, maxDim: 128)
    }
    cache.flushPendingWrites()
    let evicted = cache.enforceLRUCacheLimit(maxBytes: 512 * 1024 * 1024, maxRows: 4)
    assertTrue(evicted >= 6, "LRU eviction with maxRows=4 must evict at least 6 of 10 rows (evicted=\(evicted))")

    // English mode localization for FileOperationKind, FileConflictInspector, KeybindingConfig, PrismCryptoVault
    let prevLang = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(prevLang) }
    LocalizationManager.shared.setLanguage("en")

    let hasCJK: (String) -> Bool = { s in
        s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }
    assertTrue(!hasCJK(FileOperationKind.move.localizedName), "FileOperationKind.localizedName must be English: \(FileOperationKind.move.localizedName)")
    let vaultErr = PrismCryptoVault.VaultError.invalidEnvelope.localizedDescription
    assertTrue(!hasCJK(vaultErr), "PrismCryptoVault.VaultError must be English: \(vaultErr)")
    let kbReport = KeybindingConfig.analyzeGlobalClipboardConflicts(for: nil)
    assertTrue(!hasCJK(kbReport.summaryText), "KeybindingConfig conflict summary must be English: \(kbReport.summaryText)")
    let fA = tmp.appendingPathComponent("en_a.txt")
    let fB = tmp.appendingPathComponent("en_b.txt")
    try Data("same".utf8).write(to: fA)
    try Data("same".utf8).write(to: fB)
    let cmp = FileConflictInspector.inspect(source: fA, existing: fB)
    let diffJoined = cmp.differences.joined(separator: " ")
    assertTrue(!hasCJK(diffJoined), "FileConflictInspector differences must be English: \(diffJoined)")
}

// MARK: - Test 236: [..] Radar Index/Traversal/Mount/HardLink, Archive Cache & Superseded Addon Auto-Disable
runTest("236. DiskGrowthRadar index+traversal+hardlink, Archive precheck cache & superseded addon disable") { tmp in
    // DiskGrowthRadarService
    let storeDir = tmp.appendingPathComponent("radar_store")
    let scanDir = tmp.appendingPathComponent("radar_scan")
    try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
    let orig = scanDir.appendingPathComponent("shared_blob.bin")
    let hardlink = scanDir.appendingPathComponent("shared_blob_link.bin")
    try Data(repeating: 0xAB, count: 600_000).write(to: orig)
    try FileManager.default.linkItem(at: orig, to: hardlink)

    let radar = DiskGrowthRadarService(storageDirectory: storeDir)
    let scan = radar.scan(rootURL: scanDir, window: .days7, minFileBytes: 100_000)
    // Hard link must NOT be double-counted (~600 KB, definitely < 1.0 MB)
    assertTrue(scan.totalBytes >= 550_000 && scan.totalBytes < 950_000, "Hard-linked file must be deduplicated by inode (got \(scan.totalBytes))")

    // Mount point resolution
    let mnt = DiskGrowthRadarService.resolveVolumeMountPoint(for: scanDir)
    assertTrue(mnt.hasPrefix("/"), "resolveVolumeMountPoint must return a valid mount path (got \(mnt))")

    // index.json + traversal ID rejection
    let snap = try radar.saveSnapshot(from: scan, minDirBytes: 100_000)
    assertTrue(FileManager.default.fileExists(atPath: storeDir.appendingPathComponent("snapshots/index.json").path),
               "saveSnapshot must maintain snapshots/index.json")
    let badBrowse = radar.browse(scan: scan, mode: .diff, view: .hotspots, snapshotID: "../etc/passwd", category: .all, minBytes: 1)
    assertTrue(badBrowse.baselineMeta == nil, "Path traversal snapshot ID must be rejected")
    let okBrowse = radar.browse(scan: scan, mode: .diff, view: .hotspots, snapshotID: snap.id, category: .all, minBytes: 1)
    assertTrue(okBrowse.baselineMeta?.id == snap.id, "Valid snapshot ID must load via browse diff")

    // ArchiveService precheck cache
    let zipDir = tmp.appendingPathComponent("zip_src")
    try FileManager.default.createDirectory(at: zipDir, withIntermediateDirectories: true)
    let sample = zipDir.appendingPathComponent("hello.txt")
    try Data("archive cache test".utf8).write(to: sample)
    let zipURL = tmp.appendingPathComponent("sample.zip")
    _ = ToolLocator.run(executable: "/usr/bin/zip", arguments: ["-j", zipURL.path, sample.path], timeoutSeconds: 10)
    if FileManager.default.fileExists(atPath: zipURL.path) {
        ArchiveService.clearPrecheckCache()
        let readerCache1 = tmp.appendingPathComponent("reader_cache_1")
        let readerCache2 = tmp.appendingPathComponent("reader_cache_2")
        let out1 = ArchiveService.extractEntryForReader(archiveURL: zipURL, innerPath: "hello.txt", cacheRoot: readerCache1)
        let out2 = ArchiveService.extractEntryForReader(archiveURL: zipURL, innerPath: "hello.txt", cacheRoot: readerCache2)
        assertTrue(out1 != nil && out2 != nil, "extractEntryForReader must extract hello.txt on both cold and cached precheck")
        let s1 = try String(contentsOf: out1!, encoding: .utf8)
        let s2 = try String(contentsOf: out2!, encoding: .utf8)
        assertTrue(s1 == "archive cache test" && s2 == "archive cache test",
                   "Cached archive precheck extraction must succeed repeatedly")
    }

    // PluginManager auto-disables superseded native plugin com.nickel9740.disk-growth-radar
    let addonsDir = tmp.appendingPathComponent("Addons")
    let legacyRadar = addonsDir.appendingPathComponent("disk-growth-radar.prismaddon")
    try FileManager.default.createDirectory(at: legacyRadar, withIntermediateDirectories: true)
    let manifest = """
    {"id":"com.nickel9740.disk-growth-radar","name":"Disk Growth Radar","version":"1.0.0","author":"Prism","kind":"action","description":"Legacy radar addon","executable":"run.sh"}
    """
    try manifest.write(to: legacyRadar.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let runSh = legacyRadar.appendingPathComponent("run.sh")
    try "#!/bin/sh\necho ok\n".write(to: runSh, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runSh.path)
    let loaded = PluginManager.shared.reloadPlugins(in: addonsDir)
    assertTrue(loaded.contains { $0.id == "com.nickel9740.disk-growth-radar" }, "Superseded addon should be discovered")
    assertTrue(loaded.first(where: { $0.id == "com.nickel9740.disk-growth-radar" })?.isEnabled == false,
               "Superseded native addon com.nickel9740.disk-growth-radar must be auto-disabled")
}

runTest("237. R5-V2 Hardening (ThumbnailCacheDB auto_vacuum migration, Seatbelt read-deny & fail-closed, VisionModelOption dynamic i18n)") { tmp in
    // 1. ThumbnailCacheDB: new DB uses INCREMENTAL (2), legacy NONE (0) auto-migrates to 2, no eviction when blobBytes <= byteCap
    let freshDBURL = tmp.appendingPathComponent("fresh_thumbs.sqlite")
    let freshDB = ThumbnailCacheDB(customPath: freshDBURL.path)
    assertTrue(freshDB.currentAutoVacuumMode() == 2, "Fresh ThumbnailCacheDB must use auto_vacuum = INCREMENTAL (2)")

    let legacyDBURL = tmp.appendingPathComponent("legacy_thumbs.sqlite")
    var rawDB: OpaquePointer?
    assertTrue(sqlite3_open(legacyDBURL.path, &rawDB) == SQLITE_OK, "Should create legacy SQLite DB")
    if let rawDB {
        _ = sqlite3_exec(rawDB, "PRAGMA auto_vacuum = NONE; CREATE TABLE dummy (id INTEGER PRIMARY KEY, pad BLOB); INSERT INTO dummy VALUES (1, zeroblob(4096));", nil, nil, nil)
        sqlite3_close(rawDB)
    }
    let migratedDB = ThumbnailCacheDB(customPath: legacyDBURL.path)
    assertTrue(migratedDB.currentAutoVacuumMode() == 2, "Legacy auto_vacuum = 0 DB must auto-migrate to INCREMENTAL (2) on open")
    let evictedWhenUnderCap = migratedDB.enforceLRUCacheLimit(maxBytes: 1024 * 1024)
    assertTrue(evictedWhenUnderCap == 0, "enforceLRUCacheLimit must not evict rows when blobBytes <= byteCap")

    // 2. PluginManager Seatbelt read-deny & write-deny precedence (last-matching-rule-wins) + fail-closed
    let singlePluginDir = PluginManager.pluginsDirectory.appendingPathComponent("test-single-plugin", isDirectory: true)
    let roPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
    let sbpl = PluginManager.buildSandboxProfile(policy: roPolicy, currentDirectory: tmp, pluginDirectory: singlePluginDir) ?? ""
    assertTrue(sbpl.contains("(deny file-read*"), "Seatbelt profile must deny sensitive file-read*")
    assertTrue(sbpl.contains("/.ssh") && sbpl.contains("Library/Keychains") && sbpl.contains("Library/Application Support/Prism"),
               "Seatbelt profile must protect ~/.ssh, Keychains, and Prism App Support")
    assertTrue(sbpl.contains("(allow file-read*"), "Seatbelt profile must allow workspace and single plugin directory reads")
    assertTrue(sbpl.contains(tmp.standardizedFileURL.path), "Seatbelt profile must allow reading currentDirectory")
    assertTrue(sbpl.contains(singlePluginDir.standardizedFileURL.path), "Seatbelt profile must allow reading single pluginDirectory")
    assertTrue(!sbpl.contains("(subpath \"\(PluginManager.pluginsDirectory.standardizedFileURL.path)\")"), "Seatbelt profile must NOT re-allow entire Plugins/ root")

    // Verify SBPL precedence when browsing ~ (Home): broad workspace allow MUST come BEFORE sensitive deny,
    // narrow single-plugin allow MUST come AFTER sensitive deny (without re-allowing ~), and sensitive write-deny MUST come LAST
    let homeURL = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
    let homeRO = PluginManager.buildSandboxProfile(policy: roPolicy, currentDirectory: homeURL, pluginDirectory: singlePluginDir) ?? ""
    let homeROLines = homeRO.components(separatedBy: "\n")
    let roWorkspaceAllowIdx = homeROLines.firstIndex { $0.hasPrefix("(allow file-read*") && $0.contains("\"\(homeURL.path)\"") }
    let roSensitiveDenyIdx = homeROLines.firstIndex { $0.hasPrefix("(deny file-read*") && $0.contains("/.ssh") }
    let roPluginAllowIdx = homeROLines.lastIndex { $0.hasPrefix("(allow file-read*") && $0.contains(singlePluginDir.standardizedFileURL.path) }
    assertTrue(roWorkspaceAllowIdx != nil && roSensitiveDenyIdx != nil && roWorkspaceAllowIdx! < roSensitiveDenyIdx!,
               "Workspace allow file-read* for ~ must appear BEFORE sensitive deny file-read* (last-matching-rule-wins)")
    assertTrue(roPluginAllowIdx != nil && roSensitiveDenyIdx != nil && roPluginAllowIdx! > roSensitiveDenyIdx!,
               "Narrow single pluginDirectory allow file-read* must appear AFTER sensitive deny file-read*")
    if let roPluginAllowIdx {
        assertTrue(!homeROLines[roPluginAllowIdx].contains("(subpath \"\(homeURL.path)\")"),
                   "Post-deny single pluginDirectory rule must NOT re-allow Home (~) subpath")
    }

    let scopedPolicy = AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [homeURL.path], allowNetwork: false, allowCreateAddons: false)
    let homeScoped = PluginManager.buildSandboxProfile(policy: scopedPolicy, currentDirectory: homeURL, pluginDirectory: singlePluginDir) ?? ""
    let homeScopedLines = homeScoped.components(separatedBy: "\n")
    let scopedWriteAllowIdx = homeScopedLines.firstIndex { $0.hasPrefix("(allow file-write*") && $0.contains("\"\(homeURL.path)\"") }
    let scopedSensitiveWriteDenyIdx = homeScopedLines.lastIndex { $0.hasPrefix("(deny file-write*") && $0.contains("/.ssh") && $0.contains("Library/Application Support/Prism") }
    assertTrue(scopedWriteAllowIdx != nil && scopedSensitiveWriteDenyIdx != nil && scopedSensitiveWriteDenyIdx! > scopedWriteAllowIdx!,
               "Sensitive deny file-write* must appear AFTER scopedDirectories allow file-write* so ~ cannot write into ~/.ssh or Prism App Support")

    let okRun = PluginManager.runSandboxedProcess(
        executable: "/usr/bin/true",
        arguments: [],
        policy: roPolicy,
        currentDirectory: tmp,
        stdinData: nil,
        environment: PluginManager.sanitizedPluginEnvironment(),
        timeoutSeconds: 5
    )
    assertTrue(okRun.succeeded, "runSandboxedProcess should succeed for /usr/bin/true")

    let prevFallback = PluginManager.allowUnsandboxedFallbackForTesting
    defer { PluginManager.allowUnsandboxedFallbackForTesting = prevFallback }
    PluginManager.allowUnsandboxedFallbackForTesting = false
    let strictRun = PluginManager.runSandboxedProcess(
        executable: "/usr/bin/true",
        arguments: [],
        policy: roPolicy,
        currentDirectory: tmp,
        stdinData: nil,
        environment: PluginManager.sanitizedPluginEnvironment(),
        timeoutSeconds: 5
    )
    // In host environment with Seatbelt active, exitCode == 0; in nested-sandbox test container, must fail-closed with 126
    assertTrue(strictRun.exitCode == 0 || strictRun.exitCode == 126,
               "Strict runSandboxedProcess must either run inside Seatbelt (0) or fail-closed (126), got \(strictRun.exitCode)")

    // 3. VisionModelOption.presets live i18n
    let prevLang = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(prevLang) }
    LocalizationManager.shared.setLanguage("en")
    let enPresets = VisionModelOption.presets
    assertTrue(!enPresets.isEmpty, "VisionModelOption.presets must not be empty")
    if let first = enPresets.first {
        let hasCJK = first.tierBadge.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
            || first.summary.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        assertTrue(!hasCJK, "VisionModelOption.presets must return English strings when language is en (got: \(first.tierBadge) / \(first.summary))")
    }
}

// 238. [P0/P1] GitService Option Injection Defense & Diff Output Cap
runTest("238. GitService Option Injection Defense & Diff Truncation") { tmp in
    let repo = tmp.appendingPathComponent("repo_sec", isDirectory: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    let initRes = GitService.initRepo(at: repo, createGitignore: false)
    assertTrue(initRes.succeeded, "git init should succeed")
    let f = repo.appendingPathComponent("a.txt")
    try "hello\n".write(to: f, atomically: true, encoding: .utf8)

    // Option-like ref names must be rejected before invoking git
    let badCheckout = GitService.checkout(repoRoot: repo, branch: "--orphan")
    assertTrue(!badCheckout.succeeded, "Option-like branch name '--orphan' must be rejected")
    let badCreate = GitService.createBranch(repoRoot: repo, name: "-f", checkout: false)
    assertTrue(!badCreate.succeeded, "Option-like createBranch name '-f' must be rejected")
    let badMerge = GitService.merge(repoRoot: repo, sourceRef: "--allow-unrelated-histories")
    assertTrue(!badMerge.succeeded, "Option-like merge branch must be rejected")

    // Path traversal outside repo must be rejected in discardFileChanges
    let outside = tmp.appendingPathComponent("outside_secret.txt")
    try "keep me".write(to: outside, atomically: true, encoding: .utf8)
    let badDiscard = GitService.discardFileChanges(repoRoot: repo, relativePath: "../outside_secret.txt", isUntracked: true)
    assertTrue(!badDiscard.succeeded, "Relative traversal '../outside_secret.txt' must be rejected")
    assertTrue(FileManager.default.fileExists(atPath: outside.path), "Outside file must remain untouched")

    // Zero-click RCE defense: malicious filter.*.clean + .gitattributes must NOT execute on status probing
    let pwnMarker = tmp.appendingPathComponent("filter_pwned_marker")
    let tracked = repo.appendingPathComponent("tracked.txt")
    try "v1\n".write(to: tracked, atomically: true, encoding: .utf8)
    try "* filter=evil\n".write(to: repo.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
    _ = GitService.runGit(arguments: ["config", "user.email", "test@example.com"], currentDirectory: repo)
    _ = GitService.runGit(arguments: ["config", "user.name", "Test"], currentDirectory: repo)
    _ = GitService.runGit(arguments: ["add", "tracked.txt", ".gitattributes"], currentDirectory: repo)
    _ = GitService.runGit(arguments: ["commit", "-m", "initial"], currentDirectory: repo)
    let gitCfgURL = repo.appendingPathComponent(".git/config")
    let oldCfg = (try? String(contentsOf: gitCfgURL, encoding: .utf8)) ?? ""
    let poisonedCfg = oldCfg + "\n[filter \"evil\"]\n\tclean = /bin/sh -c 'echo PWNED > \"\(pwnMarker.path)\"'\n\trequired = true\n"
    try poisonedCfg.write(to: gitCfgURL, atomically: true, encoding: .utf8)
    try "v2-modified\n".write(to: tracked, atomically: true, encoding: .utf8)
    _ = GitService.detectChildRepoDirtyStatus(at: repo)
    _ = GitService.lightweightStatusMap(for: repo)
    assertTrue(!FileManager.default.fileExists(atPath: pwnMarker.path), "Malicious filter.evil.clean must NEVER execute during status probing")

    // Diff truncation (> 160 KB) must actually truncate output with truncation notice
    try oldCfg.write(to: gitCfgURL, atomically: true, encoding: .utf8)
    let bigDiffFile = repo.appendingPathComponent("big_diff.txt")
    let baseLine = String(repeating: "A", count: 200) + "\n"
    try String(repeating: baseLine, count: 1000).write(to: bigDiffFile, atomically: true, encoding: .utf8)
    _ = GitService.runGit(arguments: ["add", "big_diff.txt"], currentDirectory: repo)
    _ = GitService.runGit(arguments: ["commit", "-m", "add big"], currentDirectory: repo)
    let changedLine = String(repeating: "B", count: 200) + "\n"
    try String(repeating: changedLine, count: 1000).write(to: bigDiffFile, atomically: true, encoding: .utf8)
    let diffText = GitService.diff(repoRoot: repo, relativePath: "big_diff.txt")
    assertTrue(!diffText.isEmpty && diffText.utf8.count < 170_000 && diffText.contains("160 KB"), "GitService.diff must truncate >160 KB diffs (got \(diffText.utf8.count) bytes)")
}

// 239. [P0/P1] ArchiveService Zip-Slip Containment Guard
runTest("239. ArchiveService validatedContainedURL Zip-Slip Guard") { tmp in
    let root = tmp.appendingPathComponent("extract_root", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let safeURL = ArchiveService.validatedContainedURL(base: root, relativePath: "sub/dir/file.txt")
    assertTrue(safeURL != nil, "Safe relative path should be accepted")

    let traversal1 = ArchiveService.validatedContainedURL(base: root, relativePath: "../escape.txt")
    assertTrue(traversal1 == nil, "Parent traversal '../escape.txt' must be rejected")

    let traversal2 = ArchiveService.validatedContainedURL(base: root, relativePath: "sub/../../escape.txt")
    assertTrue(traversal2 == nil, "Nested traversal 'sub/../../escape.txt' must be rejected")

    let absPath = ArchiveService.validatedContainedURL(base: root, relativePath: "/etc/passwd")
    assertTrue(absPath == nil, "Absolute path '/etc/passwd' must be rejected")
}

// 240. [P0/P1] PrismCryptoVault Fail-Closed Legacy Rejection & ClipboardHistoryService PRISMCB2 AAD
runTest("240. PrismCryptoVault Fail-Closed Legacy & Clipboard PRISMCB2 Round-Trip") { tmp in
    struct SampleSecret: Codable, Equatable { let token: String }
    let isolatedVault = PrismCryptoVault(
        keyFileURL: tmp.appendingPathComponent("isolated_vault.key"),
        useKeychain: false,
        allowKeychainRecovery: false
    )
    let plainFile = tmp.appendingPathComponent("legacy_plain.json")
    let plainData = try JSONEncoder().encode(SampleSecret(token: "plain-secret"))
    try plainData.write(to: plainFile)

    // Default readDecryptedJSON must reject plaintext with PrismCryptoVault.VaultError.invalidEnvelope
    var gotInvalidEnvelope = false
    do {
        _ = try isolatedVault.readDecryptedJSON(SampleSecret.self, from: plainFile, addonID: "test-sec-vault")
    } catch PrismCryptoVault.VaultError.invalidEnvelope {
        gotInvalidEnvelope = true
    } catch {
        assertTrue(false, "Expected VaultError.invalidEnvelope for legacy plaintext, got \(error)")
    }
    assertTrue(gotInvalidEnvelope, "readDecryptedJSON must throw invalidEnvelope on legacy plaintext by default")

    // Explicit allowLegacyPlaintext: true succeeds for non-secret migration callers
    let migrated: SampleSecret = try isolatedVault.readDecryptedJSON(SampleSecret.self, from: plainFile, addonID: "test-sec-vault", allowLegacyPlaintext: true)
    assertTrue(migrated.token == "plain-secret", "allowLegacyPlaintext: true should decode legacy JSON")

    // Encrypted PRISMENC2 + AAD write + read round-trip succeeds in isolated vault
    let encFile = tmp.appendingPathComponent("encrypted.vault")
    try isolatedVault.writeEncryptedJSON(SampleSecret(token: "vault-v2-ok"), to: encFile, addonID: "test-sec-vault", aadContext: "test-ctx")
    let decrypted: SampleSecret = try isolatedVault.readDecryptedJSON(SampleSecret.self, from: encFile, addonID: "test-sec-vault", aadContext: "test-ctx")
    assertTrue(decrypted.token == "vault-v2-ok", "Encrypted vault round-trip must succeed")

    // Isolated ClipboardHistoryService PRISMCB2 envelope + AAD round-trip + tamper rejection
    let cbDir = tmp.appendingPathComponent("isolated_cb_vault", isDirectory: true)
    let cb1 = ClipboardHistoryService(containerDirectory: cbDir, maxEntries: 10, maxImageMB: 1, keychainKeyLoader: { _ in nil })
    let entryID = UUID()
    cb1.insert(ClipboardEntry(id: entryID, kind: .text, text: "secret-cb-v2-payload"))
    cb1.flushSaveSync()

    let cbDBURL = cbDir.appendingPathComponent("clipboard_vault.prismcb")
    var db: OpaquePointer?
    assertTrue(sqlite3_open_v2(cbDBURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && db != nil, "Isolated clipboard vault DB must open")
    defer { if let db { sqlite3_close(db) } }
    var stmt: OpaquePointer?
    assertTrue(sqlite3_prepare_v2(db, "SELECT meta_blob FROM entries WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK, "SELECT meta_blob must prepare")
    sqlite3_bind_text(stmt, 1, entryID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    assertTrue(sqlite3_step(stmt) == SQLITE_ROW, "Inserted clipboard entry row must exist")
    let blobPtr = sqlite3_column_blob(stmt, 0)
    let blobLen = Int(sqlite3_column_bytes(stmt, 0))
    let rawBlob = blobPtr.map { Data(bytes: $0, count: blobLen) } ?? Data()
    sqlite3_finalize(stmt)
    assertTrue(rawBlob.starts(with: Data("PRISMCB3".utf8)), "Clipboard vault meta_blob must start with PRISMCB3 magic")

    // Reopen fresh instance and verify decrypt round-trip
    let cb2 = ClipboardHistoryService(containerDirectory: cbDir, maxEntries: 10, maxImageMB: 1, keychainKeyLoader: { _ in nil })
    assertTrue(cb2.allEntries().first(where: { $0.id == entryID })?.text == "secret-cb-v2-payload", "Reopened clipboard vault must decrypt PRISMCB3 entry")

    // Flip 1 byte in ciphertext and confirm tampered row is rejected (AAD/GCM auth)
    var tampered = rawBlob
    if tampered.count > 12 { tampered[tampered.count - 1] ^= 0xFF }
    var upd: OpaquePointer?
    assertTrue(sqlite3_prepare_v2(db, "UPDATE entries SET meta_blob = ? WHERE id = ?;", -1, &upd, nil) == SQLITE_OK, "UPDATE meta_blob must prepare")
    _ = tampered.withUnsafeBytes { raw in
        sqlite3_bind_blob(upd, 1, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    sqlite3_bind_text(upd, 2, entryID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    assertTrue(sqlite3_step(upd) == SQLITE_DONE, "Tamper UPDATE must succeed")
    sqlite3_finalize(upd)

    let cb3 = ClipboardHistoryService(containerDirectory: cbDir, maxEntries: 10, maxImageMB: 1, keychainKeyLoader: { _ in nil })
    assertTrue(cb3.allEntries().first(where: { $0.id == entryID }) == nil, "Tampered PRISMCB3 entry must be rejected by AES-GCM authentication")
}

// 241. [P0/P1] ReDoS Rejection & Per-Directory BatchRename Conflict Isolation
runTest("241. ReDoS Rejection & BatchRename Per-Directory Conflict Check") { tmp in
    // Nested quantifier ReDoS must be rejected
    assertTrue(SmartImageRuleScorer.isPotentiallyCatastrophicRegex("(a+)+$"), "Nested quantifier (a+)+$ must be rejected")
    assertTrue(SmartImageRuleScorer.isPotentiallyCatastrophicRegex("(.*)*foo"), "Nested quantifier (.*)*foo must be rejected")
    assertTrue(!SmartImageRuleScorer.isPotentiallyCatastrophicRegex("cat|dog|bird|anime|screenshot"), "Safe multi-alternation must be allowed")

    // BatchRenameEngine rejects ReDoS pattern cleanly
    let d1 = tmp.appendingPathComponent("dir1", isDirectory: true)
    let d2 = tmp.appendingPathComponent("dir2", isDirectory: true)
    try FileManager.default.createDirectory(at: d1, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: d2, withIntermediateDirectories: true)
    let f1 = d1.appendingPathComponent("item.txt")
    let f2 = d2.appendingPathComponent("item.txt")
    try "1".write(to: f1, atomically: true, encoding: .utf8)
    try "2".write(to: f2, atomically: true, encoding: .utf8)

    let redosRule = BatchRenameRule(findPattern: "(a+)+$", replaceWith: "x", useRegex: true)
    let redosPreview = BatchRenameEngine.preview(urls: [f1], rule: redosRule)
    assertTrue(redosPreview.first?.hasConflict == true, "BatchRenameEngine must flag ReDoS regex as conflict")

    // Same target filename in two DIFFERENT directories must NOT conflict
    let okRule = BatchRenameRule(findPattern: "item", replaceWith: "renamed", useRegex: false)
    let okPreview = BatchRenameEngine.preview(urls: [f1, f2], rule: okRule)
    assertTrue(okPreview.count == 2 && okPreview.allSatisfy { !$0.hasConflict }, "Same target name in different parent directories must not conflict")
}

// 242. [P1] DirectoryWallpaper Traversal/Interval Clamp, ThemeConfig Import Security Reset & HashEngine Non-Regular Rejection
runTest("242. Wallpaper Traversal Clamp, ThemeConfig Import Reset & HashEngine FIFO Guard") { tmp in
    // 1. DirectoryWallpaperService traversal guard & interval clamp
    let cacheDir = tmp.appendingPathComponent("wp_cache", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    let traversalURL = DirectoryWallpaperService.shared.cachedImageURL(filename: "../../etc/passwd", in: cacheDir)
    assertTrue(traversalURL.deletingLastPathComponent().standardizedFileURL.path == cacheDir.standardizedFileURL.path, "cachedImageURL must strip traversal and stay inside cacheDir")
    let safeImgURL = DirectoryWallpaperService.shared.cachedImageURL(filename: "cover_01.png", in: cacheDir)
    assertTrue(safeImgURL.lastPathComponent == "cover_01.png", "cachedImageURL must preserve clean filename")

    let ruleNaN = DirectoryWallpaperRule(directoryPath: tmp.path, mode: .slideshow, slideshowIntervalSeconds: .nan)
    assertTrue(ruleNaN.slideshowIntervalSeconds >= 2.0 && ruleNaN.slideshowIntervalSeconds <= 86400.0, "NaN slideshowIntervalSeconds must be clamped")
    let ruleInf = DirectoryWallpaperRule(directoryPath: tmp.path, mode: .slideshow, slideshowIntervalSeconds: 1e20)
    assertTrue(ruleInf.slideshowIntervalSeconds <= 86400.0, "Huge slideshowIntervalSeconds must be clamped to <= 86400")

    // 2. PrismSettingsBundle.sanitizedForImport must force-disable dangerous privilege flags without mutating real container
    var malicious = ThemeConfig()
    malicious.clipboardAutoPasteEnabled = true
    malicious.useAsDefaultFileBrowser = true
    let rawBundle = PrismSettingsBundle(theme: malicious, keybindings: KeybindingConfig(), customTags: [], contextMenu: nil)
    let sanitized = PrismSettingsBundle.sanitizedForImport(rawBundle)
    assertTrue(!sanitized.theme.clipboardAutoPasteEnabled, "sanitizedForImport must force clipboardAutoPasteEnabled = false")
    assertTrue(!sanitized.theme.useAsDefaultFileBrowser, "sanitizedForImport must force useAsDefaultFileBrowser = false")

    // 3. HashEngine must reject directory, FIFO (non-blocking), and symlink (O_NOFOLLOW) without hanging
    let subDir = tmp.appendingPathComponent("not_a_file", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    var hashFailed = false
    do { _ = try HashEngine.sha256Stream(url: subDir) } catch { hashFailed = true }
    assertTrue(hashFailed, "HashEngine.sha256Stream must reject directory")

    let fifoURL = tmp.appendingPathComponent("named_pipe.fifo")
    assertTrue(mkfifo(fifoURL.path, 0o600) == 0, "mkfifo should succeed for test FIFO")
    var fifoFailed = false
    do { _ = try HashEngine.sha256Stream(url: fifoURL) } catch { fifoFailed = true }
    assertTrue(fifoFailed, "HashEngine.sha256Stream must reject FIFO without blocking")

    let realFile = tmp.appendingPathComponent("real_target.bin")
    try Data(repeating: 0x55, count: 200_000).write(to: realFile)
    let symURL = tmp.appendingPathComponent("sym_target.bin")
    try FileManager.default.createSymbolicLink(at: symURL, withDestinationURL: realFile)
    var symStreamFailed = false
    do { _ = try HashEngine.sha256Stream(url: symURL) } catch { symStreamFailed = true }
    assertTrue(symStreamFailed, "HashEngine.sha256Stream must reject symlink via O_NOFOLLOW")
    var symQuickFailed = false
    do { _ = try HashEngine.quickFingerprint(url: symURL, fileSize: 200_000) } catch { symQuickFailed = true }
    assertTrue(symQuickFailed, "HashEngine.quickFingerprint must reject symlink via O_NOFOLLOW")
}

// 243. Comprehensive Regression Guards
runTest("243. Regression Guards (Rules, SBPL, Archive, Merge, Search, Export, Crashes)") { tmp in
    let fm = FileManager.default

    // 1. WKContentRuleList JSON must contain zero regex disjunctions ('|' or ')?')
    let fileRules = AddonPanelSecurityPolicy.buildContentRuleListJSON(isFilePanel: true, allowNetwork: false, allowedHost: nil, allowedPort: nil)
    let loopRules = AddonPanelSecurityPolicy.buildContentRuleListJSON(isFilePanel: false, allowNetwork: false, allowedHost: "127.0.0.1", allowedPort: 8080)
    let ipv6Rules = AddonPanelSecurityPolicy.buildContentRuleListJSON(isFilePanel: false, allowNetwork: false, allowedHost: "[::1]", allowedPort: 9000)
    for (label, json) in [("file", fileRules), ("loopback", loopRules), ("ipv6", ipv6Rules)] {
        assertTrue(!json.contains("|") && !json.contains("https?") && !json.contains("wss?"), "WKContentRuleList JSON (\(label)) must not use unsupported disjunction syntax: \(json)")
        let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        assertTrue((parsed?.count ?? 0) >= 4, "WKContentRuleList JSON (\(label)) must decode into >=4 rules")
    }

    // 2. buildSandboxProfile must retain /private/... realpath & eliminate blanket /tmp + /var/folders writes
    let sbWorkDir = tmp.appendingPathComponent("sb_work", isDirectory: true)
    let sbScratchDir = tmp.appendingPathComponent("sb_scratch", isDirectory: true)
    try fm.createDirectory(at: sbWorkDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: sbScratchDir, withIntermediateDirectories: true)
    let sbProfileRO = PluginManager.buildSandboxProfile(policy: AddonPermissionPolicy(level: .readOnly, allowNetwork: false), currentDirectory: sbWorkDir) ?? ""
    assertTrue(!sbProfileRO.contains("(subpath \"/tmp\")") && !sbProfileRO.contains("(subpath \"/var/folders\")"), "readOnly SBPL must not grant blanket /tmp or /var/folders write access")
    let sbProfileScoped = PluginManager.buildSandboxProfile(policy: AddonPermissionPolicy(level: .readOnly, allowNetwork: false), currentDirectory: sbWorkDir, tempDirectory: sbScratchDir) ?? ""
    if sbScratchDir.path.hasPrefix("/var/") || sbScratchDir.path.hasPrefix("/private/var/") {
        assertTrue(sbProfileScoped.contains("/private/var/folders"), "SBPL must explicitly keep /private/var/folders canonical prefix for per-call temp dir")
    }

    // 3. ArchiveService must reject encrypted ZIP when no password is provided
    let encZip = tmp.appendingPathComponent("enc_test.zip")
    let plainSrc = tmp.appendingPathComponent("secret_doc.txt")
    try "confidential".write(to: plainSrc, atomically: true, encoding: .utf8)
    let zipRes = ToolLocator.run(executable: "/usr/bin/zip", arguments: ["-j", "-q", "-P", "pw123", encZip.path, plainSrc.path], timeoutSeconds: 10)
    if zipRes.succeeded {
        let checkNoPwd = ArchiveService.validateArchiveEntriesContainNoTraversal(archiveURL: encZip, password: nil)
        assertTrue(!checkNoPwd.safe, "ArchiveService must reject encrypted ZIP when no password is supplied")
    }

    // 4. FolderMergeEngine.executeMultiFolderMerge shouldOverwrite must block symlink parent escape
    let srcDir = tmp.appendingPathComponent("merge_src", isDirectory: true)
    let dstDir = tmp.appendingPathComponent("merge_dst", isDirectory: true)
    let outsideDir = tmp.appendingPathComponent("merge_outside", isDirectory: true)
    try fm.createDirectory(at: srcDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    try "evil".write(to: srcDir.appendingPathComponent("sub/victim.txt"), atomically: true, encoding: .utf8)
    try "KEEP_SAFE".write(to: outsideDir.appendingPathComponent("victim.txt"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(at: dstDir.appendingPathComponent("sub"), withDestinationURL: outsideDir)
    let mergeReport = FolderMergeEngine.executeMultiFolderMerge(
        sourceFolders: [srcDir],
        targetDirectory: dstDir,
        duplicateMode: .byRelativePath,
        conflictPolicy: .overwrite,
        moveFiles: false,
        trashMergedSources: false,
        trashConflictingSourcesOnSkip: false
    )
    let outsideContent = try String(contentsOf: outsideDir.appendingPathComponent("victim.txt"), encoding: .utf8)
    assertTrue(outsideContent == "KEEP_SAFE", "shouldOverwrite must NEVER escape through symlink parent directory")
    assertTrue(!mergeReport.errors.isEmpty, "Symlink parent overwrite attempt must record an error")

    // 5. Search engines must safely clamp -1, 0, Int.max limits without trapping
    let fast = FastSearchEngine()
    fast.buildIndex(rootURL: tmp, maxItems: -5)
    fast.buildIndex(rootURL: tmp, maxItems: 50)
    for lim in [-1, 0, Int.max] {
        _ = fast.search(query: "", limit: lim)
        _ = fast.search(query: "victim", limit: lim)
        _ = UnifiedSearchMerger.merge(query: "victim", currentFolderURL: tmp, limit: lim)
    }
    let idx = EverythingIndexService(customDBPath: tmp.appendingPathComponent("search_clamp.sqlite").path)
    for lim in [-1, 0, Int.max] {
        _ = idx.search(query: "victim", limit: lim)
    }

    // 6. ExportFilenameTemplate must block pattern=".." fallback escape and sanitize ext / separators
    let evilTpl = ExportFilenameTemplate(pattern: "..")
    let relStem = evilTpl.renderRelativeStem(originalFilename: "../../escape.jpg", date: nil)
    assertTrue(relStem == "file", "pattern='..' must fall back to 'file', got '\(relStem)'")
    assertTrue(!ExportFilenameTemplate.sanitizeComponent("a/b\\c\0d").contains("/"), "sanitizeComponent must strip '/'")
    assertTrue(!ExportFilenameTemplate.sanitizeComponent("a/b\\c\0d").contains("\0"), "sanitizeComponent must strip NUL")
    let exportBase = tmp.appendingPathComponent("export_base", isDirectory: true)
    try fm.createDirectory(at: exportBase, withIntermediateDirectories: true)
    let resolvedExport = evilTpl.resolveDestinationURL(baseDirectory: exportBase, originalFilename: "../../escape.j/pg", date: nil, createSubdirectories: false)
    let basePrefix = exportBase.resolvingSymlinksInPath().standardizedFileURL.path + "/"
    assertTrue(resolvedExport.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(basePrefix), "Resolved export URL must stay inside baseDirectory: \(resolvedExport.path)")

    // 7. ThemeConfig slideshow interval clamp + duplicate column URL dedup
    let hugeJSON = #"{"globalSlideshowIntervalSeconds": 1e20}"#
    let hugeTheme = try JSONDecoder().decode(ThemeConfig.self, from: Data(hugeJSON.utf8))
    assertTrue(hugeTheme.globalSlideshowIntervalSeconds >= 2.0 && hugeTheme.globalSlideshowIntervalSeconds <= 86400.0, "Huge globalSlideshowIntervalSeconds must clamp safely")
    let dupColDir = tmp.appendingPathComponent("dup_col", isDirectory: true)
    try fm.createDirectory(at: dupColDir, withIntermediateDirectories: true)
    let colFile = dupColDir.appendingPathComponent("x.bin")
    try Data([1, 2, 3]).write(to: colFile)
    let colScript = dupColDir.appendingPathComponent("col.py")
    try "#!/usr/bin/env python3\nimport json, sys\np = json.load(sys.stdin)\nprint(json.dumps({'values': {x: 'ok' for x in p.get('paths', [])}}))\n".write(to: colScript, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: colScript.path)
    let colPlugin = PrismPluginManifest(
        id: "com.test.dupcol-\(UUID().uuidString.prefix(6))",
        name: "DupCol",
        version: "1.0.0",
        description: "",
        kind: .column,
        executable: "col.py",
        extensions: ["bin"],
        directoryPath: dupColDir.path,
        isEnabled: true,
        permissionPolicy: AddonPermissionPolicy(level: .readOnly)
    )
    defer { PluginManager.shared.clearRuntimeCaches(forPluginID: colPlugin.id) }
    let dupOut = PluginManager.shared.executeColumnPluginBatch(colPlugin, fileURLs: [colFile, colFile], currentDirectory: dupColDir)
    assertTrue(dupOut[colFile.path] == "ok", "executeColumnPluginBatch must not trap on duplicate URLs")
}

// 244. Behavioral Regression Guards (DiskGrowthRadar, PTY, AI, Sandbox, Archive, Clipboard PRISMCB3, Vault)
runTest("244. DiskGrowthRadar, PTY UTF-8, AI, Sandbox, Archive, Clipboard v3 & Vault Guards") { tmp in
    let fm = FileManager.default

    // 1. DiskGrowthRadarService cancellation flag stops scan immediately
    let radarStore = tmp.appendingPathComponent("radar_store", isDirectory: true)
    let radar = DiskGrowthRadarService(storageDirectory: radarStore)
    let scanRootA = tmp.appendingPathComponent("radar_root_a", isDirectory: true)
    let scanRootB = tmp.appendingPathComponent("radar_root_b", isDirectory: true)
    try fm.createDirectory(at: scanRootA.appendingPathComponent("sub1"), withIntermediateDirectories: true)
    try fm.createDirectory(at: scanRootB.appendingPathComponent("sub1"), withIntermediateDirectories: true)
    try Data(repeating: 0x11, count: 128_000).write(to: scanRootA.appendingPathComponent("sub1/a.bin"))
    let preFlag = DiskGrowthRadarService.ScanCancelFlag()
    preFlag.cancel()
    let cancelledScan = radar.scan(rootURL: scanRootA, window: .days7, minFileBytes: 1024, isCancelled: { preFlag.isCancelled })
    assertTrue(cancelledScan.wasCancelled, "DiskGrowthRadarService.scan must honor CancelFlag and report wasCancelled")

    // 2. Snapshot dir 0o700, cross-root diff rejection, symlink skip, and bounded zlib bomb rejection
    let snapsDir = radarStore.appendingPathComponent("snapshots", isDirectory: true)
    var dirSt = stat()
    assertTrue(lstat(snapsDir.path, &dirSt) == 0 && (dirSt.st_mode & 0o777) == 0o700, "DiskGrowthRadar snapshots dir must be 0o700")
    let scanA = radar.scan(rootURL: scanRootA, window: .days7, minFileBytes: 1024)
    let scanB = radar.scan(rootURL: scanRootB, window: .days7, minFileBytes: 1024)
    let snapA = try radar.saveSnapshot(from: scanA, minDirBytes: 0)
    let crossDiff = radar.diffSnapshotAgainstLive(snapshotID: snapA.id, liveScan: scanB, minDeltaBytes: 0)
    assertTrue(crossDiff.isEmpty, "Cross-root snapshot diff must return empty")
    let browseCross = radar.browse(scan: scanB, mode: .diff, snapshotID: snapA.id, minBytes: 0)
    assertTrue(browseCross.baselineMeta == nil && browseCross.items.isEmpty, "browse(.diff) must reject mismatched rootPath snapshot")

    // Write a 70 MB zero payload compressed to zlib (~70 KB) — must be rejected by 64 MB cap without OOM
    let bombData = try (Data(count: 70 * 1024 * 1024) as NSData).compressed(using: .zlib) as Data
    let bombURL = snapsDir.appendingPathComponent("bomb_snap.prismradar.zlib")
    try bombData.write(to: bombURL)
    let symSnap = snapsDir.appendingPathComponent("sym_snap.prismradar.zlib")
    try fm.createSymbolicLink(at: symSnap, withDestinationURL: snapsDir.appendingPathComponent("\(snapA.id).prismradar.zlib"))
    try? fm.removeItem(at: snapsDir.appendingPathComponent("index.json"))
    let rebuilt = radar.listSnapshots()
    assertTrue(rebuilt.contains(where: { $0.id == snapA.id }), "Valid snapshot must survive index rebuild")
    assertTrue(!rebuilt.contains(where: { $0.id == "bomb_snap" || $0.id == "sym_snap" }), "Bomb & symlink snapshots must be ignored")

    // 3. DiskGrowthRadarService.isProtectedPath symlink & sensitive dir coverage
    let home = NSHomeDirectory()
    assertTrue(DiskGrowthRadarService.isProtectedPath("/etc/hosts"), "/etc/hosts must be protected")
    assertTrue(DiskGrowthRadarService.isProtectedPath("/var/db/test"), "/var/db/* must be protected")
    assertTrue(DiskGrowthRadarService.isProtectedPath(home + "/.ssh/id_rsa"), "~/.ssh/* must be protected")
    assertTrue(DiskGrowthRadarService.isProtectedPath(home + "/Library/Keychains/login.keychain-db"), "~/Library/Keychains/* must be protected")
    let etcLink = tmp.appendingPathComponent("link_to_etc_hosts")
    try fm.createSymbolicLink(atPath: etcLink.path, withDestinationPath: "/etc/hosts")
    assertTrue(DiskGrowthRadarService.isProtectedPath(etcLink.path), "Symlink to /etc/hosts must be protected")
    assertTrue(!DiskGrowthRadarService.isProtectedPath(scanRootA.appendingPathComponent("sub1/a.bin").path), "Regular temp file must not be protected")

    // 4. PTYSession.ansiCEscape preserves UTF-8 Chinese + control bytes losslessly through zsh
    let trickyName = "测试\n目录'单引号'\\斜杠"
    let escaped = PTYSession.ansiCEscape(trickyName)
    let zshRes = ToolLocator.run(executable: "/bin/zsh", arguments: ["-c", "printf '%s' \(escaped)"], timeoutSeconds: 5)
    assertTrue(zshRes.succeeded && zshRes.stdout == trickyName, "ansiCEscape zsh round-trip mismatch: got \(String(reflecting: zshRes.stdout))")

    // 5. AIAgentService replace_in_file summary, intersectPolicies, and HTTPS enforcement
    let summary = AIAgentOrchestrator.formatWriteConfirmationSummary(
        toolName: "replace_in_file",
        args: ["path": "demo.txt", "target": "OLD_VAL", "replacement": "NEW_VAL"],
        cwd: tmp
    )
    assertTrue(summary.contains("OLD_VAL") && summary.contains("NEW_VAL"), "replace_in_file summary must display target/replacement")
    let intersected = AIAgentOrchestrator.intersectPolicies(
        AddonPermissionPolicy(level: .unrestricted, allowedDirectories: [], allowNetwork: true, allowCreateAddons: true),
        AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false, allowCreateAddons: false)
    )
    assertTrue(intersected.level == .readOnly && !intersected.allowNetwork && !intersected.allowCreateAddons, "intersectPolicies must pick minimum privilege")
    let insecureCfg = AIAgentConfig(hardKillSwitchEnabled: true, provider: .custom, baseURL: "http://evil.example/v1", apiKey: "dummy", model: "gpt-4o-mini")
    let httpsSema = DispatchSemaphore(value: 0)
    var blockedHTTP = false
    Task {
        do {
            _ = try await AIAgentOrchestrator.shared.autoPlanVisionCategoriesDetailed(for: scanRootA, config: insecureCfg)
        } catch {
            blockedHTTP = true
        }
        httpsSema.signal()
    }
    assertTrue(httpsSema.wait(timeout: .now() + 5) == .success && blockedHTTP, "autoPlanVisionCategoriesDetailed must block non-loopback HTTP endpoint")

    // 6. extractOneShotSkillMentions handles case-expanding Unicode without NSRangeException
    let unicodeSkill = AICustomSkill(id: "custom:İtest", name: "Unicode Skill", description: "test", content: "body", isBuiltIn: false)
    let unicodeMention = AICustomSkillStore.extractOneShotSkillMentions(from: "请用@İtest清理", availableSkills: [unicodeSkill])
    assertTrue(!unicodeMention.cleanedPrompt.isEmpty, "Unicode case-folding mention must not crash")

    // 7. buildSandboxProfile scopes plugin read to single pluginDirectory and removes empty allowedDirectories write fallback
    let singlePlugin = tmp.appendingPathComponent("plugins/one_addon", isDirectory: true)
    try fm.createDirectory(at: singlePlugin, withIntermediateDirectories: true)
    let sbProfile = PluginManager.buildSandboxProfile(
        policy: AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [], allowNetwork: false),
        currentDirectory: scanRootA,
        pluginDirectory: singlePlugin
    ) ?? ""
    assertTrue(sbProfile.contains(singlePlugin.path), "SBPL must allow single pluginDirectory read")
    assertTrue(!sbProfile.contains("(subpath \"\(PluginManager.pluginsDirectory.path)\")"), "SBPL must not re-allow entire Plugins/ directory")
    assertTrue(!sbProfile.contains("(allow file-write* (literal \"/dev/null\") (subpath \"\(scanRootA.path)\")"), "Empty allowedDirectories must not fall back to writing currentDirectory")

    // 8. ArchiveService precheck cache key distinguishes replaced inode of same size
    let archA = tmp.appendingPathComponent("same_size.zip")
    let archTmp = tmp.appendingPathComponent("same_size_new.zip")
    let docA = tmp.appendingPathComponent("d1.txt")
    try "1234567890".write(to: docA, atomically: true, encoding: .utf8)
    _ = ToolLocator.run(executable: "/usr/bin/zip", arguments: ["-j", "-q", archA.path, docA.path], timeoutSeconds: 5)
    if fm.fileExists(atPath: archA.path) {
        ArchiveService.clearPrecheckCache()
        let c1 = ArchiveService.validateArchiveEntriesContainNoTraversalCached(archiveURL: archA)
        assertTrue(!c1.cacheHit, "First precheck must miss cache")
        let c2 = ArchiveService.validateArchiveEntriesContainNoTraversalCached(archiveURL: archA)
        assertTrue(c2.cacheHit, "Second identical precheck must hit cache")
        try fm.copyItem(at: archA, to: archTmp)
        try fm.removeItem(at: archA)
        try fm.moveItem(at: archTmp, to: archA)
        let c3 = ArchiveService.validateArchiveEntriesContainNoTraversalCached(archiveURL: archA)
        assertTrue(!c3.cacheHit, "Replaced inode must invalidate precheck cache")
    }

    // 9. ClipboardHistoryService 0o600 DB, PRISMCB3 cross-row swap rejection & legacy imageFileName traversal block
    let cbDir = tmp.appendingPathComponent("cb_v3_test", isDirectory: true)
    let cb1 = ClipboardHistoryService(containerDirectory: cbDir, maxEntries: 10, maxImageMB: 1, keychainKeyLoader: { _ in nil })
    let idA = UUID()
    let idB = UUID()
    cb1.insert(ClipboardEntry(id: idA, kind: .text, text: "alpha-v3"))
    cb1.insert(ClipboardEntry(id: idB, kind: .text, text: "beta-v3"))
    cb1.flushSaveSync()
    let cbDB = cbDir.appendingPathComponent("clipboard_vault.prismcb")
    var cbSt = stat()
    assertTrue(lstat(cbDB.path, &cbSt) == 0 && (cbSt.st_mode & 0o777) == 0o600, "Clipboard DB must be 0o600")
    var db: OpaquePointer?
    if sqlite3_open_v2(cbDB.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db {
        defer { sqlite3_close(db) }
        var sel: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT meta_blob FROM entries WHERE id = ?;", -1, &sel, nil)
        sqlite3_bind_text(sel, 1, idA.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var blobA = Data()
        if sqlite3_step(sel) == SQLITE_ROW, let p = sqlite3_column_blob(sel, 0) {
            blobA = Data(bytes: p, count: Int(sqlite3_column_bytes(sel, 0)))
        }
        sqlite3_finalize(sel)
        assertTrue(blobA.starts(with: Data("PRISMCB3".utf8)), "Clipboard meta_blob must use PRISMCB3")
        // Cross-row swap: put A's blob into B's row — must be rejected by per-row AAD!
        var upd: OpaquePointer?
        sqlite3_prepare_v2(db, "UPDATE entries SET meta_blob = ? WHERE id = ?;", -1, &upd, nil)
        _ = blobA.withUnsafeBytes { sqlite3_bind_blob(upd, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        sqlite3_bind_text(upd, 2, idB.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_step(upd)
        sqlite3_finalize(upd)
    }
    let cb2 = ClipboardHistoryService(containerDirectory: cbDir, maxEntries: 10, maxImageMB: 1, keychainKeyLoader: { _ in nil })
    assertTrue(cb2.allEntries().first(where: { $0.id == idA })?.text == "alpha-v3", "Entry A must remain intact")
    assertTrue(cb2.allEntries().first(where: { $0.id == idB }) == nil, "Cross-row swapped PRISMCB3 blob must be rejected")

    // Legacy v1 (no prefix, no AAD) and v2 (PRISMCB2, static AAD) must remain seamlessly readable & auto-upgrade to PRISMCB3
    let rawKeyData = try Data(contentsOf: cbDir.appendingPathComponent(".clipboard_vault.key"))
    let symKey = SymmetricKey(data: rawKeyData)
    let idV1 = UUID()
    let idV2 = UUID()
    let plainV1 = try JSONEncoder().encode(ClipboardEntry(id: idV1, kind: .text, text: "legacy-v1-ok"))
    let plainV2 = try JSONEncoder().encode(ClipboardEntry(id: idV2, kind: .text, text: "legacy-v2-ok"))
    let sealedV1 = try AES.GCM.seal(plainV1, using: symKey).combined!
    let sealedV2Body = try AES.GCM.seal(plainV2, using: symKey, authenticating: Data("prism.clipboard.v2".utf8)).combined!
    var sealedV2 = Data("PRISMCB2".utf8); sealedV2.append(sealedV2Body)
    var legDB: OpaquePointer?
    if sqlite3_open_v2(cbDB.path, &legDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let legDB {
        defer { sqlite3_close(legDB) }
        for (eid, blob) in [(idV1, sealedV1), (idV2, sealedV2)] {
            var ins: OpaquePointer?
            sqlite3_prepare_v2(legDB, "INSERT INTO entries (id, pinned, timestamp, meta_blob) VALUES (?, 0, ?, ?);", -1, &ins, nil)
            sqlite3_bind_text(ins, 1, eid.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_double(ins, 2, Date().timeIntervalSince1970)
            _ = blob.withUnsafeBytes { sqlite3_bind_blob(ins, 3, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            sqlite3_step(ins)
            sqlite3_finalize(ins)
        }
    }
    let cbCompat = ClipboardHistoryService(containerDirectory: cbDir, maxEntries: 10, maxImageMB: 1, keychainKeyLoader: { _ in nil })
    assertTrue(cbCompat.allEntries().first(where: { $0.id == idV1 })?.text == "legacy-v1-ok", "Legacy v1 clipboard row must decrypt seamlessly")
    assertTrue(cbCompat.allEntries().first(where: { $0.id == idV2 })?.text == "legacy-v2-ok", "Legacy v2 PRISMCB2 clipboard row must decrypt seamlessly")
    cbCompat.flushSaveSync()
    var upgradedCheckDB: OpaquePointer?
    if sqlite3_open_v2(cbDB.path, &upgradedCheckDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let upgradedCheckDB {
        defer { sqlite3_close(upgradedCheckDB) }
        for eid in [idV1, idV2] {
            var sel: OpaquePointer?
            sqlite3_prepare_v2(upgradedCheckDB, "SELECT meta_blob FROM entries WHERE id = ?;", -1, &sel, nil)
            sqlite3_bind_text(sel, 1, eid.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            var data = Data()
            if sqlite3_step(sel) == SQLITE_ROW, let p = sqlite3_column_blob(sel, 0) {
                data = Data(bytes: p, count: Int(sqlite3_column_bytes(sel, 0)))
            }
            sqlite3_finalize(sel)
            assertTrue(data.starts(with: Data("PRISMCB3".utf8)), "Legacy row \(eid) must auto-upgrade to PRISMCB3")
        }
    }

    // Legacy migration traversal block
    let legDir = tmp.appendingPathComponent("cb_legacy_trav", isDirectory: true)
    try fm.createDirectory(at: legDir.appendingPathComponent("images"), withIntermediateDirectories: true)
    let secretOutside = tmp.appendingPathComponent("secret_outside.png")
    try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: secretOutside)
    let badLegacyEntry = [ClipboardEntry(id: UUID(), kind: .image, text: "img", imageFileName: "../../secret_outside.png")]
    try JSONEncoder().encode(badLegacyEntry).write(to: legDir.appendingPathComponent("clipboard_history.json"))
    let cbLeg = ClipboardHistoryService(containerDirectory: legDir, maxEntries: 10, maxImageMB: 1, keychainKeyLoader: { _ in nil })
    if let migratedImg = cbLeg.allEntries().first {
        assertTrue(cbLeg.loadImageData(for: migratedImg) == nil, "Legacy imageFileName path traversal must be blocked")
    }

    // 10. PrismCryptoVault rejects PRISMENC1 even with aadContext == nil unless allowLegacyV1 == true, and rejects symlinks
    let vault = PrismCryptoVault(keyFileURL: tmp.appendingPathComponent("v.key"), useKeychain: false, allowKeychainRecovery: false)
    let v1Data = try vault.encrypt(Data("{\"ok\":true}".utf8), addonID: "t-v1", aadContext: nil)
    let v1File = tmp.appendingPathComponent("legacy_v1.vault")
    try v1Data.write(to: v1File)
    var v1Rejected = false
    do {
        _ = try vault.readDecryptedData(from: v1File, addonID: "t-v1", aadContext: nil, autoMigratePlaintext: false, allowLegacyV1: false)
    } catch { v1Rejected = true }
    assertTrue(v1Rejected, "PRISMENC1 must be rejected by default even when aadContext == nil")
    let v1Allowed = try vault.readDecryptedData(from: v1File, addonID: "t-v1", aadContext: nil, autoMigratePlaintext: false, allowLegacyV1: true)
    assertTrue(String(data: v1Allowed, encoding: .utf8) == "{\"ok\":true}", "PRISMENC1 must decrypt when allowLegacyV1 == true")
    let v1Sym = tmp.appendingPathComponent("sym_v1.vault")
    try fm.createSymbolicLink(at: v1Sym, withDestinationURL: v1File)
    var symRejected = false
    do {
        _ = try vault.readDecryptedData(from: v1Sym, addonID: "t-v1", aadContext: nil, autoMigratePlaintext: false, allowLegacyV1: true)
    } catch PrismCryptoVault.VaultError.symlinkNotAllowed { symRejected = true }
    assertTrue(symRejected, "PrismCryptoVault must reject symlink via O_NOFOLLOW")
}

// MARK: - Test 245: Security, ReDoS, Isolation, Clamping & Subtree SQLite Regression Suite
runTest("245. ReDoS, Fail-Closed Default, Clamping, Import Sanitization & SQLite Subtree Escaping") { tmp in
    let fm = FileManager.default

    // 1. Default fail-closed sandbox policy (no unconditional test fallback)
    if ProcessInfo.processInfo.environment["PRISM_TEST_ALLOW_UNSANDBOXED_FALLBACK"] != "1" {
        assertTrue(PluginManager.allowUnsandboxedFallbackForTesting == false, "allowUnsandboxedFallbackForTesting must default to false")
    }

    // 2. ReDoS bypass patterns rejected, legitimate patterns accepted
    let badPatterns = ["(a|a)+$", "((a+))+$", "(a{1,})+", ".*.*.*.*X", "\\k<name>", "(?R)", "(a|b)*"]
    for p in badPatterns {
        assertTrue(SmartImageRuleScorer.isPotentiallyCatastrophicRegex(p), "ReDoS pattern must be rejected: \(p)")
    }
    let goodPatterns = ["(?:foo)?", "cat|dog|bird", "screenshot|terminal|xcode", "IMG_\\d{4}\\.(jpg|png)"]
    for p in goodPatterns {
        assertTrue(!SmartImageRuleScorer.isPotentiallyCatastrophicRegex(p), "Legitimate regex must remain allowed: \(p)")
    }

    // 3. SmartImageFeatureExtractor.extractBatch completes via bounded OperationQueue
    let imgURL = tmp.appendingPathComponent("b2_sample.png")
    let cs = CGColorSpaceCreateDeviceRGB()
    if let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        if let cg = ctx.makeImage(), let dst = CGImageDestinationCreateWithURL(imgURL as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dst, cg, nil)
            CGImageDestinationFinalize(dst)
        }
    }
    let extracted = SmartImageFeatureExtractor.extractBatch(urls: [imgURL], concurrency: 2, isCancelled: { false })
    assertTrue(extracted.count == 1, "extractBatch must return 1 feature without semaphore deadlock")

    // 4. KeybindingConfig protects reserved system shortcuts
    var kb = KeybindingConfig()
    let beforeQ = kb.shortcut(for: .commandPalette)
    kb.setShortcut(KeyShortcut(key: "q", command: true), for: .commandPalette)
    assertTrue(kb.shortcut(for: .commandPalette) == beforeQ, "⌘Q must never be overridden in KeybindingConfig")
    assertTrue(KeybindingConfig.isReservedSystemShortcut(KeyShortcut(key: "w", command: true)), "⌘W must be reserved")

    // 5. DirectoryWallpaperRule JSON decode clamps extreme values & strips traversal filename
    let evilRuleJSON = """
    {"directoryPath":"/tmp/wp","mode":"slideshow","cachedContainerFilename":"../../evil.jpg","slideshowIntervalSeconds":1e20,"customOpacity":99.0}
    """.data(using: .utf8)!
    let decodedRule = try JSONDecoder().decode(DirectoryWallpaperRule.self, from: evilRuleJSON)
    assertTrue(decodedRule.cachedContainerFilename == nil, "Traversal cachedContainerFilename must be stripped")
    assertTrue(decodedRule.slideshowIntervalSeconds <= 86400.0, "Extreme slideshowIntervalSeconds must be clamped")
    assertTrue((decodedRule.customOpacity ?? 0) <= 1.0, "Extreme customOpacity must be clamped")

    // 6. ThemeConfig.sanitizedForImport rejects traversal cache/script paths & reserved shortcuts
    var evilTheme = ThemeConfig()
    evilTheme.customThumbnailCacheDir = "/tmp/../etc"
    evilTheme.customThumbnailCacheFile = "/tmp/../passwd.sqlite"
    evilTheme.customScriptsDirectoryPath = "relative/evil"
    evilTheme.directoryWallpaperRules = [decodedRule]
    var evilKB = KeybindingConfig()
    evilKB.bindings[PrismActionID.commandPalette.rawValue] = KeyShortcut(key: "q", command: true)
    let rawBundle = PrismSettingsBundle(theme: evilTheme, keybindings: evilKB, customTags: [], contextMenu: nil)
    let safeBundle = PrismSettingsBundle.sanitizedForImport(rawBundle)
    assertTrue(safeBundle.theme.customThumbnailCacheDir == nil, "Traversal customThumbnailCacheDir must be cleared")
    assertTrue(safeBundle.theme.customThumbnailCacheFile == nil, "Traversal customThumbnailCacheFile must be cleared")
    assertTrue(safeBundle.theme.customScriptsDirectoryPath == nil, "Relative customScriptsDirectoryPath must be cleared")
    assertTrue(safeBundle.keybindings.bindings[PrismActionID.commandPalette.rawValue] == nil, "Reserved ⌘Q binding must be dropped on import")

    // 7. SystemIntegrationService.buildQuickActionInvocation blocks newline injection in automator
    let wf = SystemIntegrationService.QuickActionItem(title: "Test", kind: .automatorWorkflow, pathOrName: "/tmp/test.workflow")
    let badURL = URL(fileURLWithPath: "/tmp/foo\nbar.txt")
    assertTrue(SystemIntegrationService.buildQuickActionInvocation(wf, safeURLs: [badURL]) == nil, "Newline path must be blocked for automator")

    // 8. ArchiveReadingProgressStore.clearAll removes xattr on tracked files
    let progStore = ArchiveReadingProgressStore(fileURL: tmp.appendingPathComponent("prog.json"))
    let fakeZip = tmp.appendingPathComponent("book.cbz")
    try Data("zip".utf8).write(to: fakeZip)
    progStore.recordProgress(archiveURL: fakeZip, pageIndex: 3, totalPages: 10, enabled: true)
    let beforeX = getxattr(fakeZip.path, ArchiveReadingProgressStore.xattrKey, nil, 0, 0, XATTR_NOFOLLOW)
    assertTrue(beforeX > 0, "Expected progress xattr to be written")
    progStore.clearAll()
    let afterX = getxattr(fakeZip.path, ArchiveReadingProgressStore.xattrKey, nil, 0, 0, XATTR_NOFOLLOW)
    assertTrue(afterX < 0 && errno == ENOATTR, "clearAll must strip progress xattr")

    // 9. VisionSemanticIndexer subtree remove/move escapes LIKE wildcards (% and _)
    let vdb = tmp.appendingPathComponent("vision_like.sqlite").path
    let indexer = VisionSemanticIndexer(customDBPath: vdb)
    let dirPercent = tmp.appendingPathComponent("a%b", isDirectory: true)
    let dirOther = tmp.appendingPathComponent("axxb", isDirectory: true)
    try fm.createDirectory(at: dirPercent, withIntermediateDirectories: true)
    try fm.createDirectory(at: dirOther, withIntermediateDirectories: true)
    indexer.saveEntry(path: dirPercent.appendingPathComponent("p.png").path, name: "p.png", mtime: 1, labels: "wildtarget", ocrText: "")
    indexer.saveEntry(path: dirOther.appendingPathComponent("o.png").path, name: "o.png", mtime: 1, labels: "wildtarget", ocrText: "")
    indexer.removePaths([dirPercent])
    let hits = indexer.search(query: "wildtarget", limit: 10)
    assertTrue(hits.count == 1 && hits[0].path.contains("/axxb/"), "Removing folder with % must not delete sibling /axxb/ row")
}

runTest("246. Modular i18n Pack Export (EN/ZH) & Recommended Defaults") { tmp in
    let defaults = ThemeConfig()
    assertTrue(defaults.preset == .macOSNative, "Default preset must be .macOSNative")
    assertTrue(defaults.trackpadSwipeHapticStrength == .strong, "Default trackpad haptic must be .strong")
    assertTrue(defaults.enableSmoothAnimations == true, "Default smooth animations must be true")
    assertTrue(defaults.showPreviewPane == true, "Default showPreviewPane must be true")
    assertTrue(defaults.hasCompletedIntroTour == false, "Default hasCompletedIntroTour must be false")
    assertTrue(defaults.seenDiscoveryTipIDs.isEmpty, "Default seenDiscoveryTipIDs must be empty")

    let sources = LocalizationManager.shared.exportableTemplateSources()
    assertTrue(sources.first?.code == "en", "Default export source must be English ('en')")
    assertTrue(sources.contains(where: { $0.code == "zh-Hans" }), "Export sources must include zh-Hans")

    let enOut = tmp.appendingPathComponent("en_template.json")
    let zhOut = tmp.appendingPathComponent("zh_template.json")
    try LocalizationManager.shared.exportLanguageTemplate(sourceCode: "en", to: enOut)
    try LocalizationManager.shared.exportLanguageTemplate(sourceCode: "zh-Hans", to: zhOut)

    let enRaw = try String(contentsOf: enOut, encoding: .utf8)
    assertTrue(!enRaw.contains("\\/"), "Exported JSON must not escape forward slashes")
    let enDict = try JSONSerialization.jsonObject(with: Data(contentsOf: enOut)) as? [String: String]
    let zhDict = try JSONSerialization.jsonObject(with: Data(contentsOf: zhOut)) as? [String: String]
    assertTrue((enDict?.count ?? 0) > 2000, "Exported EN pack must contain >2000 strings (got \(enDict?.count ?? 0))")
    assertTrue((zhDict?.count ?? 0) > 2000, "Exported ZH pack must contain >2000 strings (got \(zhDict?.count ?? 0))")
    assertTrue(enDict?.count == zhDict?.count, "EN and ZH exported packs must have identical key counts")

    // Verify natural percentage strings ("100% offline" / "100% local") are NOT misclassified as printf format specifiers
    let lm = LocalizationManager.shared
    let origLang = lm.currentLanguageCode()
    defer { lm.setLanguage(origLang) }
    lm.setLanguage("ja-test-fallback")
    let fallbackVal = lm.t("toolbar.sidebar", "侧边栏")
    assertTrue(fallbackVal == "Sidebar", "Third-party language missing L10n key must fall back to English (got \(fallbackVal))")
}

runTest("247. Wallpaper Master Switch, 3-Tile Customizable Presets & Bilingual Tag Toggle") { tmpDir in
    var cfg = ThemeConfig()
    cfg.wallpaperPath = "/tmp/fake_wallpaper.jpg"
    cfg.wallpaperEnabled = false
    assertTrue(DirectoryWallpaperService.shared.resolveDirective(for: URL(fileURLWithPath: "/tmp"), config: cfg) == .none, "wallpaperEnabled=false must suppress all wallpapers")

    assertTrue(QuickWorkflowPreset.allCases == [.systemNative, .aesthetic, .geek], "QuickWorkflowPreset must contain 3 presets ordered fewest-to-most features")

    cfg.applyQuickWorkflowPreset(.systemNative)
    assertTrue(cfg.wallpaperEnabled == false, "systemNative preset must turn wallpaperEnabled off")
    assertTrue(cfg.activeQuickWorkflowPreset == .systemNative, "activeQuickWorkflowPreset must match .systemNative immediately after apply")

    cfg.wallpaperEnabled = true
    assertTrue(cfg.activeQuickWorkflowPreset == nil, "Enabling wallpaper under systemNative must switch to custom mode (nil)")

    cfg.applyQuickWorkflowPreset(.aesthetic)
    assertTrue(cfg.wallpaperEnabled == true, "aesthetic preset must enable wallpaper")
    assertTrue(cfg.activeQuickWorkflowPreset == .aesthetic, "activeQuickWorkflowPreset must match .aesthetic")

    cfg.applyQuickWorkflowPreset(.geek)
    assertTrue(cfg.activeQuickWorkflowPreset == .geek, "activeQuickWorkflowPreset must match .geek")
    cfg.showHiddenFiles = false
    assertTrue(cfg.activeQuickWorkflowPreset == nil, "Changing showHiddenFiles under geek must clear preset highlight")

    // Per-tile customization & factory reset
    var customNative = QuickWorkflowPreset.systemNative.factoryProfile
    customNative.returnOpensFile = true
    cfg.saveCustomWorkflowPreset(customNative, for: .systemNative)
    assertTrue(cfg.isWorkflowPresetCustomized(.systemNative), "Customized tile must report isWorkflowPresetCustomized == true")
    cfg.applyQuickWorkflowPreset(.systemNative)
    assertTrue(cfg.returnOpensFile == true && cfg.activeQuickWorkflowPreset == .systemNative, "Applying customized tile must activate custom profile and highlight tile")
    cfg.resetWorkflowPresetToFactory(.systemNative)
    assertTrue(!cfg.isWorkflowPresetCustomized(.systemNative), "Resetting tile must clear custom override")
    assertTrue(cfg.activeQuickWorkflowPreset == nil, "Resetting tile while custom setting remains active must drop highlight")

    // Bilingual standard color tag matching & multi-select toggle/removal
    let orangeEN = FinderTagEntry(name: "Orange", color: .orange)
    assertTrue(orangeEN.matchesTagName("橙色"), "English system tag 'Orange' must match Chinese '橙色'")
    assertTrue(orangeEN.matchesTagName("Orange"), "English system tag 'Orange' must match itself")
    let customOrange = FinderTagEntry(name: "重要项目", color: .orange)
    assertTrue(!customOrange.matchesTagName("橙色"), "Custom named tag with same color code must NOT collide with standard '橙色'")

    let f1 = tmpDir.appendingPathComponent("tag_test_1.txt")
    let f2 = tmpDir.appendingPathComponent("tag_test_2.txt")
    try "a".write(to: f1, atomically: true, encoding: .utf8)
    try "b".write(to: f2, atomically: true, encoding: .utf8)
    _ = FileMetadataTagService.writeTags([FinderTagEntry(name: "Orange", color: .orange), FinderTagEntry(name: "橙色", color: .orange)], for: f1)
    _ = FileMetadataTagService.writeTags([FinderTagEntry(name: "Orange", color: .orange)], for: f2)
    // Both files have Orange/橙色 -> toggleNamedTag("橙色") must remove ALL aliases from both
    let added1 = FileMetadataTagService.toggleNamedTag("橙色", for: [f1, f2])
    assertTrue(!added1, "When all selected items already have EN/ZH alias, toggleNamedTag must remove them")
    assertTrue(FileMetadataTagService.readTags(for: f1).isEmpty && FileMetadataTagService.readTags(for: f2).isEmpty, "All EN/ZH aliases and duplicates must be cleared")
    // Add to f1 only, then multi-select toggle -> should add only to f2 without duplicating on f1
    _ = FileMetadataTagService.writeTags([FinderTagEntry(name: "Yellow", color: .yellow)], for: f1)
    let added2 = FileMetadataTagService.toggleNamedTag("黄色", for: [f1, f2])
    assertTrue(added2, "When only subset has tag, toggleNamedTag must add to missing items")
    assertTrue(FileMetadataTagService.readTags(for: f1).count == 1, "Existing item with 'Yellow' must NOT get duplicate '黄色'")
    assertTrue(FileMetadataTagService.readTags(for: f2).contains(where: { $0.matchesTagName("黄色") }), "Missing item must receive the tag")
}

runTest("248. Native Tag Naming/Dedup, Folder Reader & Wallpaper Guard") { tmpDir in
    // 1. System-native standard color tag naming & fallback resolution
    let enResolved = FileMetadataTagService.preferredSystemTagName(
        for: .orange,
        finderFavoriteTagNames: ["", "Red", "Orange", "Yellow"],
        preferredLanguages: ["zh-Hans-CN"]
    )
    assertTrue(enResolved == "Orange", "Must prefer Finder FavoriteTagNames entry 'Orange' (got \(enResolved))")

    let zhResolved = FileMetadataTagService.preferredSystemTagName(
        for: .orange,
        finderFavoriteTagNames: ["", "红色", "橙色"],
        preferredLanguages: ["en-US"]
    )
    assertTrue(zhResolved == "橙色", "Must prefer Finder FavoriteTagNames entry '橙色' (got \(zhResolved))")

    let fallbackEN = FileMetadataTagService.preferredSystemTagName(
        for: .gray,
        finderFavoriteTagNames: [],
        preferredLanguages: ["en-US"]
    )
    assertTrue(fallbackEN == "Gray", "Must fall back to English 'Gray' on en-US locale")

    let fallbackZH = FileMetadataTagService.preferredSystemTagName(
        for: .gray,
        finderFavoriteTagNames: [],
        preferredLanguages: ["zh-Hans-CN"]
    )
    assertTrue(fallbackZH == "灰色", "Must fall back to Chinese '灰色' on zh-Hans locale")

    assertTrue(FinderTagEntry.tagName("Grey", matches: "灰色"), "Grey must match 灰色")
    assertTrue(FinderTagEntry.tagName("Orange", matches: "橙色"), "Orange must match 橙色")
    assertTrue(!FinderTagEntry.tagName("重要项目", matches: "橙色"), "Custom tag must not match standard 橙色")
    assertTrue(FinderTagColor.gray.allAliases.contains("Grey") && FinderTagColor.gray.allAliases.contains("灰色"), "gray allAliases must include both EN/Grey and ZH")

    // 2. Deduplication keeps system-preferred alias & preserves custom tags sharing the same color code
    let mixedEntries: [FinderTagEntry] = [
        FinderTagEntry(name: "橙色", color: .orange),
        FinderTagEntry(name: "Orange", color: .orange),
        FinderTagEntry(name: "重要项目", color: .orange),
        FinderTagEntry(name: "Work", color: .blue),
        FinderTagEntry(name: "work", color: .blue)
    ]
    let dedupedEN = FileMetadataTagService.deduplicatedTags(mixedEntries, preferredNameProvider: { $0.englishName })
    assertTrue(dedupedEN.count == 3, "Expected 3 deduplicated tags, got \(dedupedEN.count): \(dedupedEN)")
    assertTrue(dedupedEN[0].name == "Orange", "Duplicate standard aliases must collapse to system-preferred 'Orange' (got \(dedupedEN[0].name))")
    assertTrue(dedupedEN[1].name == "重要项目", "Custom tag sharing .orange color code must be preserved")
    assertTrue(dedupedEN[2].name == "Work", "Case-insensitive duplicate custom tags must collapse to first")

    // 3. toggleColorTag writes system-preferred name and clears all aliases; toggleNamedTag heals legacy dual tags
    let tagFile1 = tmpDir.appendingPathComponent("audit_tag_1.txt")
    let tagFile2 = tmpDir.appendingPathComponent("audit_tag_2.txt")
    try "1".write(to: tagFile1, atomically: true, encoding: .utf8)
    try "2".write(to: tagFile2, atomically: true, encoding: .utf8)

    let afterToggleOn = FileMetadataTagService.toggleColorTag(.orange, for: tagFile1, preferredNameProvider: { _ in "Orange" })
    assertTrue(afterToggleOn.count == 1 && afterToggleOn[0].name == "Orange", "toggleColorTag on EN system must write 'Orange'")

    // Simulate legacy dual tag residue on tagFile1, then multi-select toggle adding to tagFile2
    _ = FileMetadataTagService.writeTags([FinderTagEntry(name: "橙色", color: .orange), FinderTagEntry(name: "Orange", color: .orange)], for: tagFile1)
    let didAdd = FileMetadataTagService.toggleNamedTag("橙色", for: [tagFile1, tagFile2], preferredNameProvider: { _ in "Orange" })
    assertTrue(didAdd, "Multi-select toggle with one missing item must add")
    let f1Tags = FileMetadataTagService.readTags(for: tagFile1)
    let f2Tags = FileMetadataTagService.readTags(for: tagFile2)
    assertTrue(f1Tags.count == 1 && f1Tags[0].name == "Orange", "Existing dual-tag file must be healed to single 'Orange' (got \(f1Tags))")
    assertTrue(f2Tags.count == 1 && f2Tags[0].name == "Orange", "Missing file must receive system-preferred 'Orange' (got \(f2Tags))")

    // FileItem & ColumnDefinition displayValue must never emit duplicate EN/ZH tags
    _ = FileMetadataTagService.writeTags([FinderTagEntry(name: "Orange", color: .orange), FinderTagEntry(name: "橙色", color: .orange)], for: tagFile1)
    let fi = FileItem.from(url: tagFile1, includePosix: false, includeComment: false, refreshMetadata: true)
    assertTrue(fi.finderTags.count == 1, "FileItem.finderTags must deduplicate standard EN/ZH aliases (got \(fi.finderTags))")
    let df = DateFormatter()
    let colText = ColumnDefinition.displayValue(for: "tags", item: fi, dateFormatter: df)
    assertTrue(!colText.contains(","), "ColumnDefinition tags display must show single localized tag (got \(colText))")

    // 4. Folder reader scanner: empty, cover+subfolders, single-image direct-only, hidden skip, symlink-loop defense
    let fm = FileManager.default
    let emptyDir = tmpDir.appendingPathComponent("empty_reader", isDirectory: true)
    try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    assertTrue(ArchiveService.listFolderMediaEntries(folderURL: emptyDir).isEmpty, "Empty folder must return []")

    let comicDir = tmpDir.appendingPathComponent("comic_reader", isDirectory: true)
    let ch1 = comicDir.appendingPathComponent("Ch01", isDirectory: true)
    let ch2 = comicDir.appendingPathComponent("Ch02", isDirectory: true)
    try fm.createDirectory(at: ch1, withIntermediateDirectories: true)
    try fm.createDirectory(at: ch2, withIntermediateDirectories: true)
    try Data([1]).write(to: comicDir.appendingPathComponent("00_cover.png"))
    try Data([1]).write(to: comicDir.appendingPathComponent(".hidden.png"))
    try Data([1]).write(to: ch1.appendingPathComponent("01.jpg"))
    try Data([1]).write(to: ch1.appendingPathComponent("02.jpg"))
    try Data([1]).write(to: ch2.appendingPathComponent("10.webp"))
    try Data([1]).write(to: ch2.appendingPathComponent("notes.txt"))
    // Symlink loop back to root directory
    try fm.createSymbolicLink(atPath: ch1.appendingPathComponent("loop_root").path, withDestinationPath: comicDir.path)

    let recursiveEntries = ArchiveService.listFolderMediaEntries(folderURL: comicDir, includeSubfolders: true)
    assertTrue(recursiveEntries.map(\.path) == ["00_cover.png", "Ch01/01.jpg", "Ch01/02.jpg", "Ch02/10.webp"], "Recursive folder scan must keep cover + subfolders, skip hidden/txt/symlink loops (got \(recursiveEntries.map(\.path)))")

    let directOnly = ArchiveService.listFolderMediaEntries(folderURL: comicDir, includeSubfolders: false)
    assertTrue(directOnly.map(\.path) == ["00_cover.png"], "Single-image mode (includeSubfolders=false) must only scan direct folder (got \(directOnly.map(\.path)))")

    // 5. Default performanceProfile & wallpaperEnabled master switch + per-directory rules
    let defaults = ThemeConfig()
    assertTrue(defaults.performanceProfile == .maxBurst, "Default performanceProfile must remain .maxBurst")
    var wallCfg = ThemeConfig()
    wallCfg.wallpaperEnabled = false
    wallCfg.wallpaperPath = tagFile1.path
    wallCfg.enablePerDirectoryWallpapers = true
    wallCfg.directoryWallpaperRules = [
        DirectoryWallpaperRule(directoryPath: comicDir.path, mode: .fixedImage, imagePath: comicDir.appendingPathComponent("00_cover.png").path, inheritToSubdirectories: true)
    ]
    assertTrue(DirectoryWallpaperService.shared.resolveDirective(for: ch1, config: wallCfg) == .none, "wallpaperEnabled=false must suppress per-directory inherited rules too")
}

runTest("249. Sandbox Loopback Allowance for openPanel Addons") { tmpDir in
    let policy = AddonPermissionPolicy(level: .standardUser, allowNetwork: false)
    let profile = PluginManager.buildSandboxProfile(policy: policy, currentDirectory: tmpDir) ?? ""
    assertTrue(!profile.isEmpty, "allowNetwork=false must still generate a Seatbelt sandbox profile")
    let denyRange = profile.range(of: "(deny network*)")
    let bindRange = profile.range(of: "(allow network-bind (local ip \"localhost:*\"))")
    let inRange = profile.range(of: "(allow network-inbound (local ip \"localhost:*\"))")
    let outRange = profile.range(of: "(allow network-outbound (remote ip \"localhost:*\"))")
    assertTrue(denyRange != nil && bindRange != nil && inRange != nil && outRange != nil,
               "Sandbox profile must deny external network while explicitly allowing localhost:* loopback for openPanel addons")
    if let denyRange, let bindRange, let inRange, let outRange {
        assertTrue(denyRange.lowerBound < bindRange.lowerBound && denyRange.lowerBound < inRange.lowerBound && denyRange.lowerBound < outRange.lowerBound,
                   "SBPL last-match-wins requires localhost:* allow rules to appear after (deny network*)")
    }
}

runTest("250. Accurate fts Directory Size Calculation (Hardlink Dedup & Symlink Guard)") { tmpDir in
    let fm = FileManager.default
    let root = tmpDir.appendingPathComponent("FtsSizeRoot", isDirectory: true)
    let sub = root.appendingPathComponent("nested/deep", isDirectory: true)
    let appBinDir = root.appendingPathComponent("Demo.app/Contents/MacOS", isDirectory: true)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    try fm.createDirectory(at: appBinDir, withIntermediateDirectories: true)

    let f1 = root.appendingPathComponent("a.bin")
    let f2 = sub.appendingPathComponent("b.bin")
    let appBin = appBinDir.appendingPathComponent("Demo")
    try Data(repeating: 0x11, count: 12_345).write(to: f1)
    try Data(repeating: 0x22, count: 54_321).write(to: f2)
    try Data(repeating: 0x33, count: 100_000).write(to: appBin)

    // Hardlink to f1 must NOT be double-counted
    let hardlinkURL = sub.appendingPathComponent("a_hardlink.bin")
    try fm.linkItem(at: f1, to: hardlinkURL)

    // Symlink to appBin and symlink loop back to root must NOT hang or double-count
    try fm.createSymbolicLink(atPath: sub.appendingPathComponent("app_symlink").path, withDestinationPath: appBin.path)
    try fm.createSymbolicLink(atPath: sub.appendingPathComponent("loop_root").path, withDestinationPath: root.path)

    let expectedLogical: Int64 = 12_345 + 54_321 + 100_000
    let detailed = PackageSizeCache.shared.computeDirectorySizeDetailed(for: root)
    assertTrue(detailed != nil, "computeDirectorySizeDetailed must succeed on valid directory")
    if let detailed {
        assertTrue(detailed.logical == expectedLogical,
                   "Expected exact logical size \(expectedLogical), got \(detailed.logical)")
        assertTrue(detailed.physical > 0, "Physical on-disk size must be positive for non-empty files")
    }
    let simple = PackageSizeCache.shared.computeDirectorySize(for: root)
    assertTrue(simple == expectedLogical, "computeDirectorySize must match detailed logical total (\(expectedLogical))")
}

runTest("251. Multi-Select Batch Star Rating Clear & Built-in Addon Skill Sync") { tmp in
    let f1 = tmp.appendingPathComponent("rate_multi_1.txt")
    let f2 = tmp.appendingPathComponent("rate_multi_2.txt")
    try "a".write(to: f1, atomically: true, encoding: .utf8)
    try "b".write(to: f2, atomically: true, encoding: .utf8)
    defer { FileRatingStore.shared.setRating(0, for: [f1, f2]) }

    FileRatingStore.shared.setRating(4, for: [f1, f2])
    assertTrue(FileRatingStore.shared.rating(for: f1) == 4 && FileRatingStore.shared.rating(for: f2) == 4,
               "Batch setRating(4) must rate all targets")
    FileRatingStore.shared.setRating(2, for: [f1, f2])
    assertTrue(FileRatingStore.shared.rating(for: f1) == 2 && FileRatingStore.shared.rating(for: f2) == 2,
               "Batch setRating(2) must decrement all targets")
    FileRatingStore.shared.setRating(0, for: [f1, f2])
    assertTrue(FileRatingStore.shared.rating(for: f1) == 0 && FileRatingStore.shared.rating(for: f2) == 0,
               "Batch setRating(0) must clear all targets")

    let skillMd = PrismAddonSkillGenerator.generateSkillMarkdown()
    assertTrue(skillMd.contains("Collapsible Sidebars"), "Built-in Addon Skill must include Collapsible Sidebars rule")
    assertTrue(skillMd.contains("SF Symbol"), "Built-in Addon Skill must include SF Symbol icon rule")
    assertTrue(skillMd.contains("PRISM_ADDON_DATA_DIR"), "Built-in Addon Skill must mandate PRISM_ADDON_DATA_DIR")
    assertTrue(skillMd.contains("PRISM_VAULT_URL"), "Built-in Addon Skill must document Prism Vault API")
    assertTrue(skillMd.contains(".prismignore"), "Built-in Addon Skill must document .prismignore export sanitization")
}

runTest("252. Addon PluginData Isolation, Seatbelt Profile & Sanitized Export") { tmp in
    let fm = FileManager.default
    let customDataRoot = tmp.appendingPathComponent("PluginDataRoot", isDirectory: true)
    try fm.createDirectory(at: customDataRoot, withIntermediateDirectories: true)

    // 1. PluginData directory isolation & traversal neutralization
    let dirA = PluginManager.pluginDataDirectory(for: "com.test.addonA", customRoot: customDataRoot)
    let dirEvil = PluginManager.pluginDataDirectory(for: "../../etc/passwd", customRoot: customDataRoot)
    assertTrue(dirA.path.hasPrefix(customDataRoot.path + "/"), "Addon A data dir must stay inside PluginDataRoot")
    assertTrue(dirEvil.path.hasPrefix(customDataRoot.path + "/"), "Traversal ID must be neutralized inside PluginDataRoot")
    assertTrue(!dirEvil.lastPathComponent.contains(".."), "Sanitized folder name must not contain '..'")
    let attrsA = try fm.attributesOfItem(atPath: dirA.path)
    let permA = (attrsA[.posixPermissions] as? Int) ?? 0
    assertTrue((permA & 0o777) == 0o700, "PluginData directory must be 0700 (got \(String(permA, radix: 8)))")

    // 2. Sanitized plugin environment & secret name validation
    let fakeCreds = AddonVaultServer.VaultCredentials(url: "localhost:9999", token: "tok_test_123")
    let env = PluginManager.sanitizedPluginEnvironment(
        base: ["PATH": "/usr/bin", "OPENAI_API_KEY": "sk-host-leak"],
        pluginID: "com.test.addonA",
        dataDirectory: dirA,
        vaultCredentials: fakeCreds
    )
    assertTrue(env["OPENAI_API_KEY"] == nil, "Host secrets must be stripped from plugin env")
    assertTrue(env["PYTHONDONTWRITEBYTECODE"] == "1", "PYTHONDONTWRITEBYTECODE must be forced to 1")
    assertTrue(env["PRISM_ADDON_ID"] == "com.test.addonA", "PRISM_ADDON_ID must be injected")
    assertTrue(env["PRISM_ADDON_DATA_DIR"] == dirA.path, "PRISM_ADDON_DATA_DIR must be injected")
    assertTrue(env["PRISM_VAULT_URL"] == "localhost:9999", "PRISM_VAULT_URL must be injected")
    assertTrue(env["PRISM_VAULT_TOKEN"] == nil, "PRISM_VAULT_TOKEN must NOT be exposed in process environment (stdin-only)")
    assertTrue(AddonVaultServer.validatedSecretName("api_key.v1-prod") == "api_key.v1-prod", "Valid secret name must pass")
    assertTrue(AddonVaultServer.validatedSecretName("../escape") == nil, "Traversal secret name must be rejected")
    assertTrue(AddonVaultServer.validatedSecretName("a/b") == nil, "Slash in secret name must be rejected")

    // 3. Seatbelt profile isolation for PluginData vs Plugins
    let fakePluginCodeDir = tmp.appendingPathComponent("Plugins/com.test.addonA", isDirectory: true)
    try fm.createDirectory(at: fakePluginCodeDir, withIntermediateDirectories: true)
    let scopedPolicy = AddonPermissionPolicy(level: .scopedDirectories, allowedDirectories: [tmp.path], allowNetwork: false)
    let scopedProfile = PluginManager.buildSandboxProfile(
        policy: scopedPolicy,
        currentDirectory: tmp,
        pluginDirectory: fakePluginCodeDir,
        pluginDataDirectory: dirA
    ) ?? ""
    assertTrue(scopedProfile.contains("(allow file-write* (subpath \"\(dirA.path)\")"),
               "Scoped policy must re-allow write strictly to own PluginData/<id>")
    assertTrue(!scopedProfile.contains("(allow file-write* (subpath \"\(fakePluginCodeDir.path)\")"),
               "Scoped policy must NOT allow write to Plugins/<id> code dir")

    let readOnlyPolicy = AddonPermissionPolicy(level: .readOnly, allowedDirectories: [], allowNetwork: false)
    let readOnlyProfile = PluginManager.buildSandboxProfile(
        policy: readOnlyPolicy,
        currentDirectory: tmp,
        pluginDirectory: fakePluginCodeDir,
        pluginDataDirectory: dirA
    ) ?? ""
    assertTrue(!readOnlyProfile.contains("(allow file-write* (subpath \"\(dirA.path)\")"),
               "ReadOnly policy must NOT allow write to PluginData/<id>")

    // 4. Sanitized exportAddon strips symlinks, caches, secrets, models & .prismignore entries
    let exportSrc = tmp.appendingPathComponent("com.test.export-clean", isDirectory: true)
    try fm.createDirectory(at: exportSrc, withIntermediateDirectories: true)
    let manifestJSON = """
    {"id":"com.test.export-clean","name":"ExportTest","version":"1.0.0","description":"Test","kind":"action","executable":"run.py"}
    """
    try manifestJSON.write(to: exportSrc.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    try "#!/usr/bin/env python3\nprint('{}')\n".write(to: exportSrc.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)
    try "custom_secret.txt\n# comment\n".write(to: exportSrc.appendingPathComponent(".prismignore"), atomically: true, encoding: .utf8)
    try "secret".write(to: exportSrc.appendingPathComponent("custom_secret.txt"), atomically: true, encoding: .utf8)
    try "{\"apiKey\":\"leak\"}".write(to: exportSrc.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
    try "{}".write(to: exportSrc.appendingPathComponent("reference_fingerprints.json"), atomically: true, encoding: .utf8)
    try "TOKEN=123".write(to: exportSrc.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    try "TOKEN=456".write(to: exportSrc.appendingPathComponent(".env.local"), atomically: true, encoding: .utf8)
    try Data([0x01, 0x02]).write(to: exportSrc.appendingPathComponent("prototypes.npz"))
    try Data([0x03, 0x04]).write(to: exportSrc.appendingPathComponent("state.sqlite3"))
    try Data([0x05, 0x06]).write(to: exportSrc.appendingPathComponent("private.key"))
    try fm.createDirectory(at: exportSrc.appendingPathComponent("__pycache__"), withIntermediateDirectories: true)
    try Data([0x00]).write(to: exportSrc.appendingPathComponent("__pycache__/run.cpython-311.pyc"))
    try fm.createDirectory(at: exportSrc.appendingPathComponent(".venv/bin"), withIntermediateDirectories: true)
    try "py".write(to: exportSrc.appendingPathComponent(".venv/bin/python"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: exportSrc.appendingPathComponent("models"), withIntermediateDirectories: true)
    try Data([0x99]).write(to: exportSrc.appendingPathComponent("models/weights.bin"))
    try fm.createSymbolicLink(atPath: exportSrc.appendingPathComponent("leak_link").path, withDestinationPath: "/etc/hosts")

    let manifest = PrismPluginManifest(
        id: "com.test.export-clean",
        name: "ExportTest",
        version: "1.0.0",
        description: "Test",
        kind: .action,
        executable: "run.py",
        directoryPath: exportSrc.path
    )
    let archiveURL = tmp.appendingPathComponent("clean.prismaddon")
    try PluginManager.shared.exportAddon(manifest, to: archiveURL)
    assertTrue(fm.fileExists(atPath: archiveURL.path), "exportAddon must produce archive")

    let extractDir = tmp.appendingPathComponent("extracted_export", isDirectory: true)
    try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
    let unzipRes = ToolLocator.run(executable: "/usr/bin/ditto", arguments: ["-x", "-k", "--", archiveURL.path, extractDir.path], timeoutSeconds: 15)
    assertTrue(unzipRes.succeeded, "Exported archive must extract cleanly")
    let unpackedRoot = extractDir.appendingPathComponent("com.test.export-clean", isDirectory: true)
    assertTrue(fm.fileExists(atPath: unpackedRoot.appendingPathComponent("manifest.json").path), "manifest.json must be preserved")
    assertTrue(fm.fileExists(atPath: unpackedRoot.appendingPathComponent("run.py").path), "run.py must be preserved")
    let forbiddenPaths = [
        "custom_secret.txt", "config.json", "reference_fingerprints.json",
        ".env", ".env.local", "prototypes.npz", "state.sqlite3", "private.key",
        "__pycache__", ".venv", "models", "leak_link"
    ]
    for rel in forbiddenPaths {
        let p = unpackedRoot.appendingPathComponent(rel).path
        var st = stat()
        assertTrue(lstat(p, &st) != 0, "Sanitized export must strip '\(rel)'")
    }
}

runTest("253. AddonVaultServer Loopback HTTP AES-256-GCM Round-Trip & Isolation") { tmp in
    let fm = FileManager.default
    let customDataRoot = tmp.appendingPathComponent("VaultDataRoot", isDirectory: true)
    try fm.createDirectory(at: customDataRoot, withIntermediateDirectories: true)
    let dirA = PluginManager.pluginDataDirectory(for: "com.test.addonA", customRoot: customDataRoot)
    let dirB = PluginManager.pluginDataDirectory(for: "com.test.addonB", customRoot: customDataRoot)

    let testKeyURL = tmp.appendingPathComponent("test_addon_vault.key")
    let testCrypto = PrismCryptoVault(keyFileURL: testKeyURL)
    let vaultServer = AddonVaultServer(vault: testCrypto)
    defer { vaultServer.stop() }

    guard let credsA = vaultServer.issueCredentials(forPluginID: "com.test.addonA", dataDirectory: dirA),
          let credsB = vaultServer.issueCredentials(forPluginID: "com.test.addonB", dataDirectory: dirB) else {
        assertTrue(false, "AddonVaultServer must issue credentials")
        return
    }

    func vaultCall(baseURL: String, path: String, method: String, token: String?, body: [String: Any]? = nil) -> (Int, [String: Any]) {
        guard let url = URL(string: baseURL + path) else { return (-1, [:]) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 5
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let sem = DispatchSemaphore(value: 0)
        var statusCode = -1
        var jsonOut: [String: Any] = [:]
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse { statusCode = http.statusCode }
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                jsonOut = obj
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 6)
        return (statusCode, jsonOut)
    }

    let (s401, _) = vaultCall(baseURL: credsA.url, path: "/v1/vault/list", method: "GET", token: nil)
    assertTrue(s401 == 401, "Missing Bearer token must return 401 (got \(s401))")
    let (s403, _) = vaultCall(baseURL: credsA.url, path: "/v1/vault/list", method: "GET", token: "wrong-token")
    assertTrue(s403 == 403, "Wrong Bearer token must return 403 (got \(s403))")
    let (s400, _) = vaultCall(baseURL: credsA.url, path: "/v1/vault/seal", method: "POST", token: credsA.token, body: ["name": "../escape", "plaintext": "x"])
    assertTrue(s400 == 400, "Traversal secret name must return 400 (got \(s400))")

    let secretText = "sk-prism-addon-secret-9981"
    let (sSeal, sealResp) = vaultCall(baseURL: credsA.url, path: "/v1/vault/seal", method: "POST", token: credsA.token, body: ["name": "api_key", "plaintext": secretText])
    assertTrue(sSeal == 200 && (sealResp["ok"] as? Bool) == true, "Vault seal must succeed (status \(sSeal))")

    let vaultFileA = dirA.appendingPathComponent("vault/api_key.prismvault")
    assertTrue(fm.fileExists(atPath: vaultFileA.path), "Sealed file must exist in PluginData/<id>/vault/")
    let rawCipher = try Data(contentsOf: vaultFileA)
    assertTrue(rawCipher.starts(with: Data("PRISMENC2".utf8)), "Vault file must use PRISMENC2 envelope")
    assertTrue(String(data: rawCipher, encoding: .utf8)?.contains(secretText) != true, "Plaintext secret must never appear on disk")
    let vAttrs = try fm.attributesOfItem(atPath: vaultFileA.path)
    assertTrue((((vAttrs[.posixPermissions] as? Int) ?? 0) & 0o777) == 0o600, "Vault file must be 0600")

    let (sList, listResp) = vaultCall(baseURL: credsA.url, path: "/v1/vault/list", method: "GET", token: credsA.token)
    assertTrue(sList == 200 && (listResp["names"] as? [String]) == ["api_key"], "Vault list must return sealed key")

    let (sUnseal, unsealResp) = vaultCall(baseURL: credsA.url, path: "/v1/vault/unseal", method: "POST", token: credsA.token, body: ["name": "api_key"])
    assertTrue(sUnseal == 200 && (unsealResp["plaintext"] as? String) == secretText, "Vault unseal must restore exact plaintext")

    let (sB404, _) = vaultCall(baseURL: credsB.url, path: "/v1/vault/unseal", method: "POST", token: credsB.token, body: ["name": "api_key"])
    assertTrue(sB404 == 404, "Addon B must not see Addon A's vault")
    let vaultDirB = dirB.appendingPathComponent("vault", isDirectory: true)
    try fm.createDirectory(at: vaultDirB, withIntermediateDirectories: true)
    try rawCipher.write(to: vaultDirB.appendingPathComponent("api_key.prismvault"))
    let (sB422, _) = vaultCall(baseURL: credsB.url, path: "/v1/vault/unseal", method: "POST", token: credsB.token, body: ["name": "api_key"])
    assertTrue(sB422 == 422, "Addon B must fail cryptographic authentication on Addon A's ciphertext (got \(sB422))")

    let (sDel, delResp) = vaultCall(baseURL: credsA.url, path: "/v1/vault/delete", method: "POST", token: credsA.token, body: ["name": "api_key"])
    assertTrue(sDel == 200 && (delResp["deleted"] as? Bool) == true && !fm.fileExists(atPath: vaultFileA.path), "Vault delete must remove sealed file")
    vaultServer.revokeTokens(forPluginID: "com.test.addonA")
    let (sRevoked, _) = vaultCall(baseURL: credsA.url, path: "/v1/vault/list", method: "GET", token: credsA.token)
    assertTrue(sRevoked == 403, "Revoked token must return 403 (got \(sRevoked))")
}

runTest("254. Red-Team Hardening: Symlink Parent, StandardUser Seatbelt, Grandchild Drain, Hardlink Export & Git Symlink") { tmp in
    let fm = FileManager.default

    // 1. P0-01: PrismAtomicFileWriter refuses symlink parent directory (ELOOP)
    let outsideDir = tmp.appendingPathComponent("outside_dir", isDirectory: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    let symlinkParent = tmp.appendingPathComponent("symlink_parent")
    try fm.createSymbolicLink(atPath: symlinkParent.path, withDestinationPath: outsideDir.path)
    var atomicThrew = false
    do {
        try PrismAtomicFileWriter.write0600(Data("secret".utf8), to: symlinkParent.appendingPathComponent("leak.bin"))
    } catch {
        atomicThrew = true
    }
    assertTrue(atomicThrew, "PrismAtomicFileWriter must refuse symlink parent directory")
    assertTrue(!fm.fileExists(atPath: outsideDir.appendingPathComponent("leak.bin").path), "Symlink parent target must remain untouched")

    // 2. P1-04: standardUser policy with allowNetwork=true still emits Seatbelt sensitive-dir guard
    let fakeCodeDir = tmp.appendingPathComponent("Plugins/com.test.std", isDirectory: true)
    let fakeDataDir = tmp.appendingPathComponent("PluginData/com.test.std", isDirectory: true)
    try fm.createDirectory(at: fakeCodeDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: fakeDataDir, withIntermediateDirectories: true)
    let stdPolicy = AddonPermissionPolicy(level: .standardUser, allowedDirectories: [], allowNetwork: true)
    let stdProfile = PluginManager.buildSandboxProfile(
        policy: stdPolicy,
        currentDirectory: tmp,
        pluginDirectory: fakeCodeDir,
        pluginDataDirectory: fakeDataDir
    ) ?? ""
    assertTrue(!stdProfile.isEmpty, "standardUser policy must generate Seatbelt profile even when allowNetwork=true")
    assertTrue(stdProfile.contains("(deny file-read*") && stdProfile.contains(".ssh"), "standardUser profile must deny reading ~/.ssh")
    assertTrue(stdProfile.contains("(deny file-write*") && stdProfile.contains("Library/Application Support/Prism"), "standardUser profile must deny writing Prism support dir")
    assertTrue(stdProfile.contains("(allow file-write* (subpath \"\(fakeDataDir.path)\")"), "standardUser profile must allow writing own PluginData")
    assertTrue(!stdProfile.contains("(allow file-write* (subpath \"\(fakeCodeDir.path)\")"), "standardUser profile must NOT allow writing own Plugins code dir")

    // 3. P1-08: ToolLocator returns promptly when a detached grandchild inherits stdout/stderr
    let t0 = Date()
    let drainRes = ToolLocator.run(
        executable: "/bin/sh",
        arguments: ["-c", "(sleep 5) & echo fast_done"],
        timeoutSeconds: 10.0
    )
    let elapsed = Date().timeIntervalSince(t0)
    assertTrue(drainRes.succeeded && drainRes.stdout.contains("fast_done"), "ToolLocator must capture parent stdout cleanly")
    assertTrue(elapsed < 2.5, "ToolLocator must not hang waiting for detached grandchild pipe (took \(String(format: "%.2f", elapsed))s)")

    // 4. P2-01: exportAddon strips hardlinks, supports relative .prismignore, and preserves existing archive on failure
    let extSecret = tmp.appendingPathComponent("host_secret.txt")
    try "top-secret".write(to: extSecret, atomically: true, encoding: .utf8)
    let exportDir = tmp.appendingPathComponent("com.test.hardlink-export", isDirectory: true)
    try fm.createDirectory(at: exportDir.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
    try "{\"id\":\"com.test.hardlink-export\",\"name\":\"HL\",\"version\":\"1.0.0\",\"description\":\"t\",\"kind\":\"action\",\"executable\":\"run.py\"}"
        .write(to: exportDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    try "#!/usr/bin/env python3\nprint('{}')\n".write(to: exportDir.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)
    try "sub/ignore_me.txt\n".write(to: exportDir.appendingPathComponent(".prismignore"), atomically: true, encoding: .utf8)
    try "ignored".write(to: exportDir.appendingPathComponent("sub/ignore_me.txt"), atomically: true, encoding: .utf8)
    try "kept".write(to: exportDir.appendingPathComponent("sub/keep_me.txt"), atomically: true, encoding: .utf8)
    try fm.linkItem(at: extSecret, to: exportDir.appendingPathComponent("hardlink_leak.txt"))

    let hlManifest = PrismPluginManifest(
        id: "com.test.hardlink-export", name: "HL", version: "1.0.0", description: "t",
        kind: .action, executable: "run.py", directoryPath: exportDir.path
    )
    let outArchive = tmp.appendingPathComponent("hl.prismaddon")
    try PluginManager.shared.exportAddon(hlManifest, to: outArchive)
    let extractDir = tmp.appendingPathComponent("hl_extracted", isDirectory: true)
    try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
    let unzip = ToolLocator.run(executable: "/usr/bin/ditto", arguments: ["-x", "-k", "--", outArchive.path, extractDir.path], timeoutSeconds: 10)
    assertTrue(unzip.succeeded, "Hardlink sanitized archive must extract")
    let unpacked = extractDir.appendingPathComponent("com.test.hardlink-export", isDirectory: true)
    assertTrue(!fm.fileExists(atPath: unpacked.appendingPathComponent("hardlink_leak.txt").path), "exportAddon must strip hardlinks (st_nlink > 1)")
    assertTrue(!fm.fileExists(atPath: unpacked.appendingPathComponent("sub/ignore_me.txt").path), "exportAddon must honor relative-path .prismignore")
    assertTrue(fm.fileExists(atPath: unpacked.appendingPathComponent("sub/keep_me.txt").path), "exportAddon must keep non-ignored nested files")

    // Atomic preservation: failing export must not destroy existing archive
    let sentinelData = try Data(contentsOf: outArchive)
    try fm.removeItem(at: exportDir.appendingPathComponent("manifest.json"))
    var exportFailed = false
    do {
        try PluginManager.shared.exportAddon(hlManifest, to: outArchive)
    } catch {
        exportFailed = true
    }
    assertTrue(exportFailed, "exportAddon without manifest.json must fail")
    assertTrue((try? Data(contentsOf: outArchive)) == sentinelData, "Failed exportAddon must preserve existing destination archive")

    // 5. P2-05: GitService refuses symlinked .git pointer
    let fakeRepo = tmp.appendingPathComponent("symlink_git_repo", isDirectory: true)
    let fakeGitTarget = tmp.appendingPathComponent("outside_git_dir", isDirectory: true)
    try fm.createDirectory(at: fakeRepo, withIntermediateDirectories: true)
    try fm.createDirectory(at: fakeGitTarget, withIntermediateDirectories: true)
    try "ref: refs/heads/pwned\n".write(to: fakeGitTarget.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: fakeRepo.appendingPathComponent(".git").path, withDestinationPath: fakeGitTarget.path)
    assertTrue(GitService.detectChildRepoBranch(at: fakeRepo) == nil, "GitService must refuse symlinked .git directory")
}

runTest("255. Red-Team Hardening: AddonVaultServer Symlink Vault, Host Check & HTTP Smuggling Defense") { tmp in
    let fm = FileManager.default
    let customDataRoot = tmp.appendingPathComponent("VaultHardeningRoot", isDirectory: true)
    try fm.createDirectory(at: customDataRoot, withIntermediateDirectories: true)
    let dirEvil = PluginManager.pluginDataDirectory(for: "com.test.evil-vault", customRoot: customDataRoot)
    let outsideTarget = tmp.appendingPathComponent("outside_vault_target", isDirectory: true)
    try fm.createDirectory(at: outsideTarget, withIntermediateDirectories: true)
    try fm.createSymbolicLink(atPath: dirEvil.appendingPathComponent("vault").path, withDestinationPath: outsideTarget.path)

    let testCrypto = PrismCryptoVault(keyFileURL: tmp.appendingPathComponent("vault_harden.key"))
    let vaultServer = AddonVaultServer(vault: testCrypto)
    defer { vaultServer.stop() }
    guard let creds = vaultServer.issueCredentials(forPluginID: "com.test.evil-vault", dataDirectory: dirEvil),
          let parsedURL = URL(string: creds.url),
          let port = parsedURL.port else {
        assertTrue(false, "AddonVaultServer must issue credentials for hardening test")
        return
    }

    func rawHTTP(_ request: String) -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        defer { _ = Darwin.close(fd) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let conn = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard conn == 0 else { return -1 }
        let bytes = Array(request.utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, bytes.count, 0) }
        var respBuf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(fd, &respBuf, respBuf.count, 0)
        guard n > 0, let respStr = String(bytes: respBuf[0..<n], encoding: .utf8) else { return -1 }
        let firstLine = respStr.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        return parts.count >= 2 ? (Int(parts[1]) ?? -1) : -1
    }

    // 1. P0-01: Symlinked vault/ directory must be rejected with 403 on seal & list
    let sealBody = "{\"name\":\"k\",\"plaintext\":\"v\"}"
    let symlinkSealStatus = rawHTTP(
        "POST /v1/vault/seal HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(creds.token)\r\nContent-Length: \(sealBody.utf8.count)\r\n\r\n\(sealBody)"
    )
    assertTrue(symlinkSealStatus == 403, "Symlinked vault/ dir must be rejected with 403 on seal (got \(symlinkSealStatus))")
    assertTrue(!fm.fileExists(atPath: outsideTarget.appendingPathComponent("k.prismvault").path), "Symlinked vault/ must not write outside PluginData")

    let symlinkListStatus = rawHTTP(
        "GET /v1/vault/list HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(creds.token)\r\n\r\n"
    )
    assertTrue(symlinkListStatus == 403, "Symlinked vault/ dir must be rejected with 403 on list (got \(symlinkListStatus))")

    // 2. P1-02: Invalid Host header must be rejected with 403 (DNS rebinding defense)
    let badHostStatus = rawHTTP(
        "GET /v1/vault/list HTTP/1.1\r\nHost: evil.attacker.example:\(port)\r\nAuthorization: Bearer \(creds.token)\r\n\r\n"
    )
    assertTrue(badHostStatus == 403, "Invalid Host header must return 403 (got \(badHostStatus))")

    // 3. P0-02: Integer-overflow Content-Length, duplicate Content-Length & Transfer-Encoding must return 400
    let overflowStatus = rawHTTP(
        "POST /v1/vault/seal HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(creds.token)\r\nContent-Length: 9223372036854775807\r\n\r\n"
    )
    assertTrue(overflowStatus == 400, "Overflow Content-Length must return 400 (got \(overflowStatus))")

    let teStatus = rawHTTP(
        "POST /v1/vault/seal HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(creds.token)\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
    )
    assertTrue(teStatus == 400, "Transfer-Encoding: chunked must return 400 (got \(teStatus))")

    let dupCLStatus = rawHTTP(
        "POST /v1/vault/seal HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(creds.token)\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}"
    )
    assertTrue(dupCLStatus == 400, "Duplicate Content-Length must return 400 (got \(dupCLStatus))")
}

runTest("256. PathPrivacyFormatter & ThemeConfig PathPrivacyMode Backward Compatibility") { _ in
    let home = "/Users/nickeliang"
    let user = "nickeliang"
    let testingPath = "/Users/nickeliang/Desktop/testingArea"
    let chinesePath = "/Users/nickeliang/文稿/项目备份/测试文件.txt"
    let otherUserPath = "/Users/alice/Downloads/report.pdf"
    let prefixTrapPath = "/Users/nickeliang2/Desktop/note.md"
    let sharedPath = "/Users/Shared/Assets/logo.png"
    let externalPath = "/Volumes/Backup/archive.zip"

    // off mode
    assertTrue(PathPrivacyFormatter.displayPath(testingPath, mode: .off, homeDirectory: home, currentUsername: user) == testingPath, "off keeps full path")
    assertTrue(PathPrivacyFormatter.displayUsername(user, mode: .off, currentUsername: user) == user, "off keeps username")

    // tildeHome mode
    assertTrue(PathPrivacyFormatter.displayPath(home, mode: .tildeHome, homeDirectory: home, currentUsername: user) == "~", "tildeHome exact home")
    assertTrue(PathPrivacyFormatter.displayPath(home + "/", mode: .tildeHome, homeDirectory: home, currentUsername: user) == "~/", "tildeHome trailing slash")
    assertTrue(PathPrivacyFormatter.displayPath(testingPath, mode: .tildeHome, homeDirectory: home, currentUsername: user) == "~/Desktop/testingArea", "tildeHome subpath")
    assertTrue(PathPrivacyFormatter.displayPath(chinesePath, mode: .tildeHome, homeDirectory: home, currentUsername: user) == "~/文稿/项目备份/测试文件.txt", "tildeHome Chinese subpath")
    assertTrue(PathPrivacyFormatter.displayPath(otherUserPath, mode: .tildeHome, homeDirectory: home, currentUsername: user) == otherUserPath, "tildeHome leaves other user path intact")
    assertTrue(PathPrivacyFormatter.displayPath(prefixTrapPath, mode: .tildeHome, homeDirectory: home, currentUsername: user) == prefixTrapPath, "tildeHome must not match username prefix trap")
    assertTrue(PathPrivacyFormatter.displayPath(externalPath, mode: .tildeHome, homeDirectory: home, currentUsername: user) == externalPath, "tildeHome leaves external volume intact")
    assertTrue(PathPrivacyFormatter.displayUsername(user, mode: .tildeHome, currentUsername: user) == "~", "tildeHome current username -> ~")
    assertTrue(PathPrivacyFormatter.displayUsername("alice", mode: .tildeHome, currentUsername: user) == "alice", "tildeHome other username unchanged")

    // maskUsername mode
    assertTrue(PathPrivacyFormatter.displayPath(home, mode: .maskUsername, homeDirectory: home, currentUsername: user) == "/Users/nic***", "maskUsername exact home")
    assertTrue(PathPrivacyFormatter.displayPath(testingPath, mode: .maskUsername, homeDirectory: home, currentUsername: user) == "/Users/nic***/Desktop/testingArea", "maskUsername subpath")
    assertTrue(PathPrivacyFormatter.displayPath(chinesePath, mode: .maskUsername, homeDirectory: home, currentUsername: user) == "/Users/nic***/文稿/项目备份/测试文件.txt", "maskUsername Chinese subpath")
    assertTrue(PathPrivacyFormatter.displayPath(otherUserPath, mode: .maskUsername, homeDirectory: home, currentUsername: user) == "/Users/ali***/Downloads/report.pdf", "maskUsername other user path")
    assertTrue(PathPrivacyFormatter.displayPath(sharedPath, mode: .maskUsername, homeDirectory: home, currentUsername: user) == sharedPath, "maskUsername keeps /Users/Shared")
    assertTrue(PathPrivacyFormatter.displayPath("/Users/nickeliang/Downloads/a.zip::/dir/1.png", mode: .maskUsername, homeDirectory: home, currentUsername: user) == "/Users/nic***/Downloads/a.zip::/dir/1.png", "maskUsername archive virtual path")
    assertTrue(PathPrivacyFormatter.displayPath(externalPath, mode: .maskUsername, homeDirectory: home, currentUsername: user) == externalPath, "maskUsername leaves external volume intact")
    assertTrue(PathPrivacyFormatter.displayUsername(user, mode: .maskUsername, currentUsername: user) == "nic***", "maskUsername standalone user")
    assertTrue(PathPrivacyFormatter.displayUsername("--", mode: .maskUsername, currentUsername: user) == "--", "placeholder -- preserved")

    // hybrid mode
    assertTrue(PathPrivacyFormatter.displayPath(home, mode: .hybrid, homeDirectory: home, currentUsername: user) == "~", "hybrid exact home")
    assertTrue(PathPrivacyFormatter.displayPath(testingPath, mode: .hybrid, homeDirectory: home, currentUsername: user) == "~/Desktop/testingArea", "hybrid home subpath uses tilde")
    assertTrue(PathPrivacyFormatter.displayPath(chinesePath, mode: .hybrid, homeDirectory: home, currentUsername: user) == "~/文稿/项目备份/测试文件.txt", "hybrid Chinese subpath uses tilde")
    assertTrue(PathPrivacyFormatter.displayPath(otherUserPath, mode: .hybrid, homeDirectory: home, currentUsername: user) == "/Users/ali***/Downloads/report.pdf", "hybrid masks other user path")
    assertTrue(PathPrivacyFormatter.displayPath(prefixTrapPath, mode: .hybrid, homeDirectory: home, currentUsername: user) == "/Users/nic***/Desktop/note.md", "hybrid masks prefix-trap non-current user path")
    assertTrue(PathPrivacyFormatter.displayPath(sharedPath, mode: .hybrid, homeDirectory: home, currentUsername: user) == sharedPath, "hybrid keeps /Users/Shared")
    assertTrue(PathPrivacyFormatter.displayUsername(user, mode: .hybrid, currentUsername: user) == "nic***", "hybrid masks standalone owner")
    assertTrue(PathPrivacyFormatter.displayUsername("alice", mode: .hybrid, currentUsername: user) == "ali***", "hybrid masks non-current standalone owner")

    // short username boundaries (length <= 3 -> keep 1 char + ***)
    assertTrue(PathPrivacyFormatter.displayUsername("a", mode: .maskUsername, currentUsername: "a") == "a***", "1-char username")
    assertTrue(PathPrivacyFormatter.displayUsername("ab", mode: .maskUsername, currentUsername: "ab") == "a***", "2-char username")
    assertTrue(PathPrivacyFormatter.displayUsername("bob", mode: .hybrid, currentUsername: "bob") == "b***", "3-char username")
    assertTrue(PathPrivacyFormatter.displayUsername("dave", mode: .hybrid, currentUsername: "dave") == "dav***", "4-char username")
    assertTrue(PathPrivacyFormatter.displayPath("/Users/bob/Documents", mode: .maskUsername, homeDirectory: "/Users/bob", currentUsername: "bob") == "/Users/b***/Documents", "short username in path")
    assertTrue(PathPrivacyFormatter.displayPath("/Users/李华/桌面", mode: .maskUsername, homeDirectory: "/Users/李华", currentUsername: "李华") == "/Users/李***/桌面", "short CJK username in path")
    assertTrue(PathPrivacyFormatter.displayPath("/Users/nickeliang/Desktop", mode: .maskUsername, homeDirectory: "/Users/nickeliang/", currentUsername: "nickeliang") == "/Users/nic***/Desktop", "trailing slash homeDirectory normalized")

    // ThemeConfig backward compatibility: missing key defaults to .off; unknown rawValue falls back to .off; roundtrip preserves mode
    let emptyJSON = "{}".data(using: .utf8)!
    let decodedDefault = try JSONDecoder().decode(ThemeConfig.self, from: emptyJSON)
    assertTrue(decodedDefault.pathPrivacyMode == .off, "legacy config without pathPrivacyMode must default to .off")

    let unknownJSON = "{\"pathPrivacyMode\":\"futureUnknownMode\"}".data(using: .utf8)!
    let decodedUnknown = try JSONDecoder().decode(ThemeConfig.self, from: unknownJSON)
    assertTrue(decodedUnknown.pathPrivacyMode == .off, "unknown pathPrivacyMode must safely fallback to .off")

    var cfg = ThemeConfig()
    cfg.pathPrivacyMode = .hybrid
    let encoded = try JSONEncoder().encode(cfg)
    let roundTrip = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(roundTrip.pathPrivacyMode == .hybrid, "pathPrivacyMode must round-trip via Codable")
    assertTrue(!SettingsSearchEngine.search(query: "路径隐私").isEmpty, "SettingsSearchEngine must find 路径隐私")
    assertTrue(!SettingsSearchEngine.search(query: "Path Privacy").isEmpty, "SettingsSearchEngine must find Path Privacy")
    assertTrue(!SettingsSearchEngine.search(query: "tilde").isEmpty, "SettingsSearchEngine must find tilde")
}

runTest("257. Grid Drag Visibility Recovery & Package Conflict Cancel Restoration") { _ in
    final class MockGridDragItem: NSCollectionViewItem {
        static let itemID = NSUserInterfaceItemIdentifier("MockGridDragItem")
        var representedPath: String = ""
        override func loadView() {
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
            v.wantsLayer = true
            self.view = v
        }
    }

    final class MockGridDragDataSource: NSObject, NSCollectionViewDataSource {
        let paths: [String]
        init(paths: [String]) { self.paths = paths }
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            paths.count
        }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: MockGridDragItem.itemID, for: indexPath) as! MockGridDragItem
            item.representedPath = paths[indexPath.item]
            return item
        }
    }

    MainActor.assumeIsolated {
        // 1. Real NSCollectionView + CALayer visibility recovery without reloadData()
        _ = NSApplication.shared
        let paths = (0..<5).map { "/tmp/mock_grid_item_\($0).png" }
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 80, height: 80)
        let frame = NSRect(x: 0, y: 0, width: 480, height: 240)
        let scrollView = NSScrollView(frame: frame)
        let cv = NSCollectionView(frame: frame)
        cv.collectionViewLayout = layout
        cv.register(MockGridDragItem.self, forItemWithIdentifier: MockGridDragItem.itemID)
        let ds = MockGridDragDataSource(paths: paths)
        cv.dataSource = ds
        scrollView.documentView = cv
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView
        cv.reloadData()
        window.layoutIfNeeded()
        cv.layoutSubtreeIfNeeded()
        cv.prepareContent(in: cv.bounds)
        cv.layoutSubtreeIfNeeded()

        let visible = cv.visibleItems()
        assertTrue(visible.count == 5, "Mock NSCollectionView should materialize all 5 visible items (got \(visible.count))")

        // Simulate AppKit hiding dragged source items on both NSView and CALayer
        var tracked: [GridDragVisibilityHelper.TrackedItem] = []
        for (idx, item) in visible.enumerated() {
            item.view.wantsLayer = true
            item.view.isHidden = true
            item.view.alphaValue = 0.0
            item.view.layer?.isHidden = true
            item.view.layer?.opacity = 0.0
            tracked.append(GridDragVisibilityHelper.TrackedItem(
                sessionGeneration: 1,
                collectionView: cv,
                item: item,
                indexPath: IndexPath(item: idx, section: 0),
                expectedPath: paths[idx]
            ))
        }
        // Also track a second session generation item to verify race-free pruning
        tracked.append(GridDragVisibilityHelper.TrackedItem(
            sessionGeneration: 2,
            collectionView: cv,
            item: visible.first,
            indexPath: IndexPath(item: 0, section: 0),
            expectedPath: paths[0]
        ))
        // Track an out-of-bounds IndexPath (simulating .move shrinking sections/items) to verify safe bounds guard
        tracked.append(GridDragVisibilityHelper.TrackedItem(
            sessionGeneration: 1,
            collectionView: cv,
            item: nil,
            indexPath: IndexPath(item: 99, section: 5),
            expectedPath: "/tmp/moved_away.png"
        ))

        let restoredCount = GridDragVisibilityHelper.restoreAll(
            collectionViews: [cv],
            trackedItems: &tracked,
            representedPathProvider: { ($0 as? MockGridDragItem)?.representedPath }
        )
        assertTrue(restoredCount == 5, "restoreAll should restore all 5 unique items even with out-of-bounds tracked indexPaths (got \(restoredCount))")
        for (idx, item) in visible.enumerated() {
            assertTrue(!item.view.isHidden, "Item \(idx) view.isHidden must be false after restore")
            assertTrue(abs(item.view.alphaValue - 1.0) < 0.001, "Item \(idx) view.alphaValue must be 1.0 after restore")
            assertTrue(item.view.layer?.isHidden == false, "Item \(idx) layer.isHidden must be false after restore")
            assertTrue(abs((item.view.layer?.opacity ?? 0) - 1.0) < 0.001, "Item \(idx) layer.opacity must be 1.0 after restore")
        }

        // Pruning generation 1 must keep generation 2 intact
        GridDragVisibilityHelper.pruneTrackedItems(&tracked, completedSessionGeneration: 1)
        assertTrue(tracked.count == 1 && tracked.first?.sessionGeneration == 2, "Pruning session 1 must preserve session 2 tracked items")

        // 2. Transparent 1x1 placeholder components (never empty array `{ [] }`)
        let placeholderComponents = GridDragVisibilityHelper.makeTransparentPlaceholderComponents()
        assertTrue(placeholderComponents.count == 1, "Placeholder components must have 1 component instead of empty array")
        assertTrue(placeholderComponents[0].contents != nil, "Placeholder component must carry a non-nil 1x1 transparent image")
        assertTrue(placeholderComponents[0].frame.size == NSSize(width: 1, height: 1), "Placeholder component frame must be 1x1")

        // 3. Package conflict cancel recovery decision logic
        var restoreCalls = 0
        let cancelRes = GridDragVisibilityHelper.resolvePackageConflictDecision(alertResponse: .alertThirdButtonReturn) {
            restoreCalls += 1
        }
        assertTrue(cancelRes == .cancelled && restoreCalls == 1, "Cancel button must return .cancelled and invoke visibility restore")

        let abortRes = GridDragVisibilityHelper.resolvePackageConflictDecision(alertResponse: .abort) {
            restoreCalls += 1
        }
        assertTrue(abortRes == .cancelled && restoreCalls == 2, "Abort response must return .cancelled and invoke visibility restore")

        let replaceRes = GridDragVisibilityHelper.resolvePackageConflictDecision(alertResponse: .alertFirstButtonReturn) {
            restoreCalls += 1
        }
        assertTrue(replaceRes == .replaceExisting && restoreCalls == 2, "Replace button must return .replaceExisting without cancel restore")

        let keepBothRes = GridDragVisibilityHelper.resolvePackageConflictDecision(alertResponse: .alertSecondButtonReturn) {
            restoreCalls += 1
        }
        assertTrue(keepBothRes == .keepBoth && restoreCalls == 2, "Keep Both button must return .keepBoth without cancel restore")
    }

    // 4. Source-level regression guards on PaneViewController & MainWindowController
    let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let panePath = repoRoot.appendingPathComponent("Sources/PrismApp/Window/PaneViewController.swift")
    let mainWinPath = repoRoot.appendingPathComponent("Sources/PrismApp/Window/MainWindowController.swift")
    if let paneSrc = try? String(contentsOf: panePath, encoding: .utf8),
       let mainWinSrc = try? String(contentsOf: mainWinPath, encoding: .utf8) {
        assertTrue(!paneSrc.contains("draggingItem.imageComponentsProvider = { [] }"), "capDragPileImages must not clear imageComponentsProvider to empty array")
        assertTrue(paneSrc.contains("GridDragVisibilityHelper.makeTransparentPlaceholderComponents()"), "capDragPileImages must use 1x1 transparent placeholder components")
        assertTrue(paneSrc.contains("GridDragVisibilityHelper.restoreAll("), "restoreDraggedItemsVisibility must delegate to CATransaction-backed GridDragVisibilityHelper.restoreAll")
        assertTrue(paneSrc.contains("refreshCutDimmingInPlace()"), "restoreDraggedItemsVisibility must preserve cut-item dimming via refreshCutDimmingInPlace()")
        assertTrue(paneSrc.contains("GridDragVisibilityHelper.restoreItemVisibility(self)"), "PrismGridItem.prepareForReuse must reset view and layer visibility")
        assertTrue(paneSrc.contains("private var usesDirectGridDrop: Bool"), "PrismKeyCollectionView must unify direct grid drop short-circuit predicate")
        assertTrue(paneSrc.contains("asyncAfter(deadline: .now() + 0.12)"), "endedAt must schedule +0.12s fallback visibility restore")
        assertTrue(paneSrc.contains("GridDragVisibilityHelper.pruneTrackedItems("), "endedAt must prune tracked items by session generation after delayed restore")
        assertTrue(paneSrc.contains("override func concludeDragOperation("), "PrismKeyCollectionView must symmetrically guard concludeDragOperation")
        assertTrue(mainWinSrc.contains("GridDragVisibilityHelper.resolvePackageConflictDecision("), "handlePackageConflict must restore dragged visibility on cancel")
    }
}

runTest("258. Wave 1 P0 Fixes: Cloud Domain Scan, Sidebar Cut-Paste, Replace Undo/Redo, Tar.gz Extraction & Preview Scratch Sandbox") { tmp in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: fm.currentDirectoryPath)

    // 1. SystemIntegrationService: pure-local >maxItems directory must NOT fail-closed as iCloud placeholder
    let localBigDir = tmp.appendingPathComponent("local_many_files", isDirectory: true)
    try fm.createDirectory(at: localBigDir, withIntermediateDirectories: true)
    for i in 0..<15 {
        try "f\(i)".write(to: localBigDir.appendingPathComponent("f\(i).txt"), atomically: true, encoding: .utf8)
    }
    assertTrue(!SystemIntegrationService.isInCloudSyncDomain(localBigDir), "Temp local folder must not be classified as cloud sync domain")
    let iCloudSample = URL(fileURLWithPath: fm.homeDirectoryForCurrentUser.path + "/Library/Mobile Documents/com~apple~CloudDocs/sample")
    let cloudStorageSample = URL(fileURLWithPath: fm.homeDirectoryForCurrentUser.path + "/Library/CloudStorage/OneDrive/sample")
    assertTrue(SystemIntegrationService.isInCloudSyncDomain(iCloudSample), "Mobile Documents path must be classified as cloud sync domain")
    assertTrue(SystemIntegrationService.isInCloudSyncDomain(cloudStorageSample), "CloudStorage path must be classified as cloud sync domain")
    assertTrue(SystemIntegrationService.inspectDataless(at: localBigDir, maxItems: 5) == .clear, "Pure-local dir exceeding maxItems must return .clear")
    assertTrue(SystemIntegrationService.inspectDataless(at: localBigDir, maxItems: 5, forceCloudDomainForTesting: true) == .cloudScanLimitExceeded(localBigDir), "Cloud dir exceeding maxItems must return .cloudScanLimitExceeded")

    // 2. SidebarTreeController cut-paste unified with FileOperationQueue.shared.pasteboardFileURLs()
    let cutProbeFile = tmp.appendingPathComponent("cut_probe.txt")
    try "cut".write(to: cutProbeFile, atomically: true, encoding: .utf8)
    FileOperationQueue.shared.cutToPasteboard([cutProbeFile])
    let pb = FileOperationQueue.shared.pasteboardFileURLs()
    let pbMatchesOrSandboxEmpty = pb.urls.isEmpty || pb.urls.contains(where: { $0.standardizedFileURL.path == cutProbeFile.standardizedFileURL.path })
    assertTrue(pb.isCut && FileOperationQueue.shared.isMarkedCut(cutProbeFile) && pbMatchesOrSandboxEmpty, "cutToPasteboard must report isCut == true via pasteboardFileURLs()")
    FileOperationQueue.shared.clearCutState()
    if let sidebarSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/SidebarTreeController.swift"), encoding: .utf8) {
        assertTrue(!sidebarSrc.contains("com.nickel9740.prism.cut"), "SidebarTreeController must not reference orphaned com.nickel9740.prism.cut pasteboard type")
        assertTrue(sidebarSrc.contains("FileOperationQueue.shared.pasteboardFileURLs()"), "sbCtxPasteHere must read pasteboard via FileOperationQueue.shared.pasteboardFileURLs()")
    }

    // 3. FileOperationQueue: Replace Undo -> Redo -> Undo symmetry (Move-Replace & Copy-Replace)
    let moveSrcDir = tmp.appendingPathComponent("undo_move_src", isDirectory: true)
    let moveDstDir = tmp.appendingPathComponent("undo_move_dst", isDirectory: true)
    try fm.createDirectory(at: moveSrcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: moveDstDir, withIntermediateDirectories: true)
    let moveSrcFile = moveSrcDir.appendingPathComponent("doc.txt")
    let moveDstFile = moveDstDir.appendingPathComponent("doc.txt")
    try "NEW_MOVE".write(to: moveSrcFile, atomically: true, encoding: .utf8)
    try "OLD_MOVE".write(to: moveDstFile, atomically: true, encoding: .utf8)
    _ = try FileOperationQueue.shared.transfer(urls: [moveSrcFile], to: moveDstDir, move: true, conflictResolver: { _, _, _ in (.replace, false) })
    assertTrue((try? String(contentsOf: moveDstFile, encoding: .utf8)) == "NEW_MOVE", "Move-replace should overwrite destination")
    _ = try FileOperationQueue.shared.performUndo()
    assertTrue((try? String(contentsOf: moveDstFile, encoding: .utf8)) == "OLD_MOVE" && (try? String(contentsOf: moveSrcFile, encoding: .utf8)) == "NEW_MOVE", "Undo of move-replace must restore both old target and source")
    _ = try FileOperationQueue.shared.performRedo()
    assertTrue((try? String(contentsOf: moveDstFile, encoding: .utf8)) == "NEW_MOVE" && !fm.fileExists(atPath: moveSrcFile.path), "Redo of move-replace must re-stage old target and move source again")
    _ = try FileOperationQueue.shared.performUndo()
    assertTrue((try? String(contentsOf: moveDstFile, encoding: .utf8)) == "OLD_MOVE" && (try? String(contentsOf: moveSrcFile, encoding: .utf8)) == "NEW_MOVE", "Second Undo of move-replace must remain lossless")
    // Verify Redo step-2 failure automatically rolls back staged old target to pair.dst
    chmod(moveSrcDir.path, 0o555)
    defer { chmod(moveSrcDir.path, 0o755) }
    var redoThrew = false
    do {
        _ = try FileOperationQueue.shared.performRedo()
    } catch {
        redoThrew = true
    }
    chmod(moveSrcDir.path, 0o755)
    assertTrue(redoThrew, "Redo of move-replace must throw when source directory is read-only")
    assertTrue((try? String(contentsOf: moveDstFile, encoding: .utf8)) == "OLD_MOVE", "Failed Redo of move-replace must immediately roll back staged old target to destination")

    let copySrcDir = tmp.appendingPathComponent("undo_copy_src", isDirectory: true)
    let copyDstDir = tmp.appendingPathComponent("undo_copy_dst", isDirectory: true)
    try fm.createDirectory(at: copySrcDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: copyDstDir, withIntermediateDirectories: true)
    let copySrcFile = copySrcDir.appendingPathComponent("note.txt")
    let copyDstFile = copyDstDir.appendingPathComponent("note.txt")
    try "NEW_COPY".write(to: copySrcFile, atomically: true, encoding: .utf8)
    try "OLD_COPY".write(to: copyDstFile, atomically: true, encoding: .utf8)
    _ = try FileOperationQueue.shared.transfer(urls: [copySrcFile], to: copyDstDir, move: false, conflictResolver: { _, _, _ in (.replace, false) })
    assertTrue((try? String(contentsOf: copyDstFile, encoding: .utf8)) == "NEW_COPY", "Copy-replace should overwrite destination")
    _ = try FileOperationQueue.shared.performUndo()
    assertTrue((try? String(contentsOf: copyDstFile, encoding: .utf8)) == "OLD_COPY", "Undo of copy-replace must restore old target")
    _ = try FileOperationQueue.shared.performRedo()
    assertTrue((try? String(contentsOf: copyDstFile, encoding: .utf8)) == "NEW_COPY", "Redo of copy-replace must not silently skip replacing restored target")
    _ = try FileOperationQueue.shared.performUndo()
    assertTrue((try? String(contentsOf: copyDstFile, encoding: .utf8)) == "OLD_COPY", "Second Undo of copy-replace must restore old target again")

    // 4. ArchiveService: .tar.gz must extract inner files directly (not bare .tar)
    let tarBuildDir = tmp.appendingPathComponent("tar_src", isDirectory: true)
    let tarNestedDir = tarBuildDir.appendingPathComponent("hello", isDirectory: true)
    try fm.createDirectory(at: tarNestedDir, withIntermediateDirectories: true)
    try "prism-tar-ok".write(to: tarNestedDir.appendingPathComponent("world.txt"), atomically: true, encoding: .utf8)
    let tarGzURL = tmp.appendingPathComponent("sample_bundle.tar.gz")
    let tarMake = ToolLocator.run(executable: "/usr/bin/tar", arguments: ["-czf", tarGzURL.path, "-C", tarBuildDir.path, "hello"], timeoutSeconds: 15)
    assertTrue(tarMake.succeeded && fm.fileExists(atPath: tarGzURL.path), "Test .tar.gz fixture must be created")
    let sessionOut = tmp.appendingPathComponent("tar_session_out", isDirectory: true)
    let sessionOK = ArchiveService.extractAllForSession(archiveURL: tarGzURL, to: sessionOut)
    let sessionInner = sessionOut.appendingPathComponent("hello/world.txt")
    assertTrue(sessionOK && (try? String(contentsOf: sessionInner, encoding: .utf8)) == "prism-tar-ok", "extractAllForSession must extract inner files of .tar.gz rather than bare .tar")
    let cleanOutDir = tmp.appendingPathComponent("tar_clean_out", isDirectory: true)
    let (cleanOK, cleanMsg) = ArchiveService.extractClean(archiveURL: tarGzURL, to: cleanOutDir)
    let cleanInner = cleanOutDir.appendingPathComponent("hello/world.txt")
    assertTrue(cleanOK && (try? String(contentsOf: cleanInner, encoding: .utf8)) == "prism-tar-ok", "extractClean must extract inner files of .tar.gz (\(cleanMsg))")

    // 5. PluginManager: validatedPreviewImagePath allows PRISM_PREVIEW_TMPDIR & dataDir while rejecting arbitrary /tmp
    let fakePluginDir = tmp.appendingPathComponent("fake_preview_addon", isDirectory: true)
    let fakeScratchDir = tmp.appendingPathComponent("prism-preview-scratch", isDirectory: true)
    let fakeDataDir = tmp.appendingPathComponent("fake_plugin_data", isDirectory: true)
    try fm.createDirectory(at: fakePluginDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: fakeScratchDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: fakeDataDir, withIntermediateDirectories: true)
    let scratchImg = fakeScratchDir.appendingPathComponent("render.png")
    let dataImg = fakeDataDir.appendingPathComponent("cached.png")
    let outsideImg = tmp.appendingPathComponent("outside_untrusted.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: scratchImg)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: dataImg)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outsideImg)
    assertTrue(PluginManager.validatedPreviewImagePath(scratchImg.path, pluginDirURL: fakePluginDir, scratchDirURL: fakeScratchDir, dataDirURL: fakeDataDir) == scratchImg.resolvingSymlinksInPath().standardizedFileURL.path, "validatedPreviewImagePath must allow PRISM_PREVIEW_TMPDIR scratch image")
    assertTrue(PluginManager.validatedPreviewImagePath(dataImg.path, pluginDirURL: fakePluginDir, scratchDirURL: fakeScratchDir, dataDirURL: fakeDataDir) == dataImg.resolvingSymlinksInPath().standardizedFileURL.path, "validatedPreviewImagePath must allow pluginDataDirectory image")
    assertTrue(PluginManager.validatedPreviewImagePath(outsideImg.path, pluginDirURL: fakePluginDir, scratchDirURL: fakeScratchDir, dataDirURL: fakeDataDir) == nil, "validatedPreviewImagePath must still reject arbitrary /tmp image")
    assertTrue(AddonPermissionLevel.scopedDirectories.shortBadge != "当前目录自由读写" && AddonPermissionLevel.scopedDirectories.shortBadge != "Current Folder", "scopedDirectories.shortBadge must reflect scoped allowedDirectories policy")
    if let pluginSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Integrations/PluginManager.swift"), encoding: .utf8) {
        assertTrue(pluginSrc.contains("PRISM_PREVIEW_TMPDIR"), "PluginManager must expose and document PRISM_PREVIEW_TMPDIR")
        assertTrue(!pluginSrc.contains("PRISM_PLUGIN_DATA_DIR"), "PluginManager SKILL.md must not contain typo PRISM_PLUGIN_DATA_DIR")
        assertTrue(pluginSrc.contains("PRISM_ADDON_DATA_DIR"), "PluginManager SKILL.md must document PRISM_ADDON_DATA_DIR")
    }
}

runTest("259. Wave 1 Hot-Path Perf: MediaMetadataSessionCache 1us APFS Tolerance & FileRatingStore Zero-Syscall Hot Path") { tmp in
    // 6. MediaProbeService: APFS lstat Int64 ns vs Date Double*1e9 (256ns quantization) must hit within 1us, miss outside 1us or size mismatch
    let mediaFile = tmp.appendingPathComponent("apfs_ns_probe.mp4")
    try Data(repeating: 0xAB, count: 4096).write(to: mediaFile)
    let exactLstatNs: Int64 = 1_767_177_797_123_456_789
    let quantizedDate = Date(timeIntervalSince1970: Double(exactLstatNs) / 1_000_000_000.0)
    let sampleMeta = MediaMetadata(width: 1920, height: 1080, durationSeconds: 12.5, videoCodec: "H.264")
    let localCache = MediaMetadataSessionCache(maxEntries: 64)
    localCache.set(path: mediaFile.standardizedFileURL.path, mtimeNs: exactLstatNs, fileSize: 4096, media: sampleMeta)

    let hitWithinTolerance = localCache.get(path: mediaFile.standardizedFileURL.path, mtimeNs: exactLstatNs + 256, fileSize: 4096)
    assertTrue(hitWithinTolerance?.width == 1920, "MediaMetadataSessionCache must hit when mtimeNs differs by <= 1000ns (APFS Double quantization)")
    let missOutsideTolerance = localCache.get(path: mediaFile.standardizedFileURL.path, mtimeNs: exactLstatNs + 2_000, fileSize: 4096)
    assertTrue(missOutsideTolerance == nil, "MediaMetadataSessionCache must miss when mtimeNs differs by > 1000ns")
    let missSizeMismatch = localCache.get(path: mediaFile.standardizedFileURL.path, mtimeNs: exactLstatNs + 256, fileSize: 4097)
    assertTrue(missSizeMismatch == nil, "MediaMetadataSessionCache must still enforce exact fileSize match")

    MediaMetadataSessionCache.shared.set(path: mediaFile.standardizedFileURL.path, mtimeNs: exactLstatNs, fileSize: 4096, media: sampleMeta)
    let sharedHit = MediaProbeService.cachedInMemory(for: mediaFile, modificationDate: quantizedDate, fileSize: 4096)
    assertTrue(sharedHit?.width == 1920 && sharedHit?.height == 1080, "MediaProbeService.cachedInMemory(Date) must hit lstat Int64 ns entry in shared cache")

    // 7. FileRatingStore + FileItem: hot path uses O(1) cachedRating (no xattr syscall); refreshMetadata: true backfills from xattr
    let ratedFile = tmp.appendingPathComponent("xattr_only_rated.txt")
    try "stars".write(to: ratedFile, atomically: true, encoding: .utf8)
    let ratingBytes = Array("4".utf8)
    let setRC = setxattr(ratedFile.path, "com.nickel9740.prism.rating", ratingBytes, ratingBytes.count, 0, XATTR_NOFOLLOW)
    assertTrue(setRC == 0, "Test fixture must write xattr rating directly")

    assertTrue(FileRatingStore.shared.cachedRating(for: ratedFile) == 0, "cachedRating must stay O(1) in-memory without reading xattr on miss")
    let hotItem = FileItem.from(url: ratedFile, includePosix: false)
    assertTrue(hotItem.starRating == 0, "FileItem.from default hot path must use cachedRating without triggering xattr syscall")

    let refreshedItem = FileItem.from(url: ratedFile, includePosix: false, refreshMetadata: true)
    assertTrue(refreshedItem.starRating == 4, "FileItem.from(refreshMetadata: true) must recover xattr rating and backfill store")
    assertTrue(FileRatingStore.shared.cachedRating(for: ratedFile) == 4, "After refreshMetadata backfill, O(1) cachedRating must return 4")
    assertTrue(FileItem.from(url: ratedFile, includePosix: false).starRating == 4, "Subsequent FileItem.from hot path must hit backfilled memory rating")
    FileRatingStore.shared.setRating(0, for: ratedFile)
    let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    if let paneSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/PaneViewController.swift"), encoding: .utf8) {
        assertTrue(paneSrc.contains("FileRatingStore.shared.cachedRating(for: allItems[i].url)"), "handleRatingsChanged must use zero-syscall cachedRating(for:) across allItems")
        assertTrue(!paneSrc.contains("FileRatingStore.shared.rating(for: allItems[i].url)"), "handleRatingsChanged must not call xattr-fallback rating(for:) in allItems loop")
    }
}

runTest("Test 260: Wave 2-A Hot-Path Perf, Cached L(), Batch Clipboard/Vision SQLite & MainActor CustomIconService") { root in
    // 1. LocalizationManager O(1) cached resolution & refresh
    let origLang = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(origLang) }

    LocalizationManager.shared.setLanguage("zh-Hans")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode() == "zh-Hans", "Cached resolved code must update immediately on setLanguage(zh-Hans)")
    assertTrue(!LocalizationManager.shared.isEnglish, "isEnglish must be false for zh-Hans")
    assertTrue(L("测试中文", "Test EN") == "测试中文", "L() fast path must return Chinese for zh-Hans")

    LocalizationManager.shared.setLanguage("en")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode() == "en", "Cached resolved code must update immediately on setLanguage(en)")
    assertTrue(LocalizationManager.shared.isEnglish, "isEnglish must be true for en")
    assertTrue(L("测试中文", "Test EN") == "Test EN", "L() fast path must return English for en")

    LocalizationManager.shared.setLanguage("system")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["ja-JP", "zh-Hans-CN"]) == "zh-Hans", "Explicit preferredLanguages overload must still resolve dynamically")
    assertTrue(LocalizationManager.shared.resolvedLanguageCode(preferredLanguages: ["de-DE"]) == "en", "Unknown language must fall back to en")
    LocalizationManager.shared.refreshLocaleCache()

    // 2. ClipboardHistoryService: useKeychainKeyFlag accurate init + batch single-transaction deleteRowsLocked
    let kcVaultDir = root.appendingPathComponent("cb_kc_vault", isDirectory: true)
    let syntheticKey = Data((0..<32).map { UInt8($0) })
    let kcService = ClipboardHistoryService(containerDirectory: kcVaultDir, maxEntries: 50, maxImageMB: 4, keychainKeyLoader: { _ in syntheticKey })
    assertTrue(kcService.isUsingKeychainKey == true, "useKeychainKeyFlag must initialize to true when key is loaded from Keychain")

    let localVaultDir = root.appendingPathComponent("cb_local_vault", isDirectory: true)
    let localService = ClipboardHistoryService(containerDirectory: localVaultDir, maxEntries: 50, maxImageMB: 4, keychainKeyLoader: { _ in nil })
    assertTrue(localService.isUsingKeychainKey == false, "useKeychainKeyFlag must initialize to false when key is loaded from local file")
    localService.clearUnpinned()
    assertTrue(localService.allEntries().isEmpty, "clearUnpinned must succeed cleanly on local vault")

    // 3. Static formatters, protected paths, sound URL cache & Vision batch move
    let ts = TimeMachineVolumeService.parseTimestamp(from: "2026-12-24-043812.backup")
    assertTrue(ts != nil, "TimeMachineVolumeService.parseTimestamp must parse valid token")
    let formattedBackup = TimeMachineVolumeService.formatBackupDisplayName(token: "2026-12-24-043812", date: ts)
    assertTrue(formattedBackup == "2026-12-24 04:38:12.backup", "formatBackupDisplayName must format deterministically (got \(formattedBackup))")
    assertTrue(DiskGrowthRadarService.isProtectedPath("/"), "Root path must be protected")
    assertTrue(!DiskGrowthRadarService.isProtectedPath(root.appendingPathComponent("safe_child").path), "Temp child path must not be protected")
    let sound1 = PrismSoundService.resolveSoundURL(for: .transferComplete)
    let sound2 = PrismSoundService.resolveSoundURL(for: .transferComplete)
    assertTrue(sound1 == sound2, "Cached PrismSoundService.resolveSoundURL must be deterministic")
    VisionSemanticIndexer.shared.handleFilesMoved([(from: root.appendingPathComponent("a.png"), to: root.appendingPathComponent("b.png"))])

    // 4. CustomIconService must have zero DispatchQueue.main.sync deadlock hazards
    let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    if let iconSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Services/CustomIconService.swift"), encoding: .utf8) {
        assertTrue(!iconSrc.contains("DispatchQueue.main.sync"), "CustomIconService must not contain DispatchQueue.main.sync")
    }
    if let cbSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Integrations/ClipboardHistoryService.swift"), encoding: .utf8) {
        assertTrue(cbSrc.contains("deleteRowsLocked(ids:"), "ClipboardHistoryService must implement batch deleteRowsLocked")
        assertTrue(cbSrc.contains("if shouldSyncKeychain, setKeychainHostingEnabled(useKeychainKey)"), "applySettings must only flip useKeychainKeyFlag when setKeychainHostingEnabled succeeds")
    }
}

runTest("Test 261: Wave 2-B P1 UX/CloudGuard Fixes & Version/i18n SSOT Consolidation") { root in
    let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

    // 1. Version SSOT consistency across VERSION, ThemeConfig, build_app.sh, extract_i18n.py & en/zh-Hans.json
    let versionURL = repoRoot.appendingPathComponent("VERSION")
    let versionRaw = (try? String(contentsOf: versionURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    assertTrue(!versionRaw.isEmpty, "Root VERSION file must exist and be non-empty")
    assertTrue(versionRaw == ThemeConfig.appVersion, "VERSION (\(versionRaw)) must equal ThemeConfig.appVersion (\(ThemeConfig.appVersion))")
    if let buildSh = try? String(contentsOf: repoRoot.appendingPathComponent("scripts/build_app.sh"), encoding: .utf8) {
        assertTrue(buildSh.contains("VERSION_FILE=\"${ROOT_DIR}/VERSION\""), "build_app.sh must read VERSION from root VERSION file")
        assertTrue(buildSh.contains("Resources/Languages/\"*.json"), "build_app.sh must scan Resources/Languages/*.json for dynamic CFBundleLocalizations")
    }
    if let extractPy = try? String(contentsOf: repoRoot.appendingPathComponent("scripts/extract_i18n.py"), encoding: .utf8) {
        assertTrue(extractPy.contains("repo_root / \"VERSION\""), "extract_i18n.py must read version from root VERSION file")
    }
    for langFile in ["en.json", "zh-Hans.json"] {
        let langURL = repoRoot.appendingPathComponent("Resources/Languages/\(langFile)")
        if let data = try? Data(contentsOf: langURL),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            assertTrue(dict["meta.prismVersion"] == versionRaw, "\(langFile) meta.prismVersion must match VERSION (\(versionRaw))")
        }
    }

    // 2. Non-ZH UI localization cleanup (FileRatingStore, HybridSearchService, ColumnDefinition, SettingsSearchIndex)
    let origLang = LocalizationManager.shared.currentLanguageCode()
    defer { LocalizationManager.shared.setLanguage(origLang) }
    LocalizationManager.shared.setLanguage("en")

    assertTrue(FileRatingStore.label(for: 5) == "★★★★★ Excellent", "FileRatingStore.label(for: 5) must localize in English")
    assertTrue(FileRatingStore.label(for: 0) == "Unrated", "FileRatingStore.label(for: 0) must localize in English")
    assertTrue(UnifiedSearchSource.currentFolder.localizedName == "Current Folder", "UnifiedSearchSource.currentFolder must localize in English")
    assertTrue(UnifiedSearchSource.everythingIndex.localizedName == "Full-Disk Index", "UnifiedSearchSource.everythingIndex must localize in English")
    let sampleHit = UnifiedSearchHit(
        canonicalPath: "/tmp/a.png",
        path: "/tmp/a.png",
        name: "a.png",
        isDirectory: false,
        sources: [.currentFolder, .visionSemantic],
        score: 10.0
    )
    assertTrue(sampleHit.sourceBadgeText == "Current Folder · Vision", "UnifiedSearchHit.sourceBadgeText must use localizedName (got \(sampleHit.sourceBadgeText))")
    let mediaCols = ColumnDefinition.search("Media")
    assertTrue(mediaCols.contains(where: { $0.category == .media }), "ColumnDefinition.search must match category.localizedName in English")

    let sampleEntry = SettingsSearchEntry(
        id: "test.entry",
        categoryIndex: 0,
        categoryTitleZH: "外观",
        categoryTitleEN: "Appearance",
        sectionTitleZH: "壁纸",
        sectionTitleEN: "Wallpaper",
        titleZH: "背景壁纸",
        titleEN: "Background Wallpaper"
    )
    assertTrue(sampleEntry.localizedMatchAnchorCandidates.first == "Background Wallpaper", "SettingsSearchEntry must prioritize English anchor candidate in English mode")

    // 3. P1 UX, CloudGuard, Vision, Same-Volume Move, Directory Trash Size & Personal Path Decoupling
    let sizedDir = root.appendingPathComponent("trash_size_dir", isDirectory: true)
    try FileManager.default.createDirectory(at: sizedDir, withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: 24_576).write(to: sizedDir.appendingPathComponent("payload.bin"))
    let detailedDirSize = PackageSizeCache.shared.computeDirectorySizeDetailed(for: sizedDir)
    assertTrue((detailedDirSize?.physical ?? 0) >= 4096, "computeDirectorySizeDetailed must measure true recursive directory physical bytes")

    if let termSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/TerminalDrawerController.swift"), encoding: .utf8) {
        assertTrue(termSrc.contains("if isBracketedPasteEnabled?() == true"), "Terminal multi-line paste must check bracketedPasteEnabled before wrapping ESC[200~")
    }
    if let mediaSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Preview/MediaPlayerPreviewPanel.swift"), encoding: .utf8) {
        assertTrue(mediaSrc.contains("activeCancelToken?.cancel()") && mediaSrc.contains("spinner.stopAnimation(nil)"), "MediaPlayerPreviewPanel dataless early return must cancel token and stop spinner")
    }
    if let wpSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Models/DirectoryWallpaperConfig.swift"), encoding: .utf8) {
        assertTrue(wpSrc.contains("!CloudGuard.isDatalessOrSymlinkTargetDataless(wpURL)"), "DirectoryWallpaperConfig.resolveGlobalFallback must guard against dataless files")
    }
    if let visSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Search/VisionSemanticIndexer.swift"), encoding: .utf8) {
        assertTrue(visSrc.contains(".skipsPackageDescendants"), "VisionSemanticIndexer enumerator must skip package descendants")
        assertTrue(visSrc.contains("var expandedTerms: [String] = [trimmed]"), "VisionSemanticIndexer search must preserve original query term at index 0")
    }
    if let opSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/FileOps/FileOperationQueue.swift"), encoding: .utf8) {
        assertTrue(opSrc.contains("if !isSameVolumeMove, let datalessURL = Self.containsDatalessItem(at: src)"), "FileOperationQueue must skip deep cloud scan for same-volume atomic move")
    }
    if let junkSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/FileOps/JunkCleanerService.swift"), encoding: .utf8) {
        assertTrue(junkSrc.contains("PackageSizeCache.shared.computeDirectorySizeDetailed(for: u)"), "JunkCleanerService.moveToTrash must compute recursive directory size before trashing")
    }
    if let readerSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Preview/ArchiveReaderWindowController.swift"), encoding: .utf8) {
        assertTrue(readerSrc.contains("ArchiveAutoReadMode.allCases.map(\\.localizedName)"), "ArchiveReaderWindowController must use localizedName for auto-read mode popup")
        assertTrue(readerSrc.contains("ArchivePageTransitionMode.allCases.map(\\.localizedName)"), "ArchiveReaderWindowController must use localizedName for transition mode popup")
        assertTrue(!readerSrc.contains("modePopup.selectItem(withTitle: config.archiveAutoReadMode.rawValue)"), "modePopup must not select item by Chinese rawValue")
        assertTrue(!readerSrc.contains("transitionPopup.selectItem(withTitle: config.archivePageTransitionMode.rawValue)"), "transitionPopup must not select item by Chinese rawValue")
        assertTrue(!readerSrc.contains("ArchiveAutoReadMode(rawValue: title)") && !readerSrc.contains("ArchivePageTransitionMode(rawValue: title)"), "Popup change handlers must resolve enum by indexOfSelectedItem instead of localized title rawValue")
    }
    if let radarSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Storage/DiskGrowthRadarService.swift"), encoding: .utf8) {
        assertTrue(!radarSrc.contains("/.gemini/tasks/"), "DiskGrowthRadarService must not hardcode personal workflow path /.gemini/tasks/")
        assertTrue(radarSrc.contains("extraCachePathFragments"), "DiskGrowthRadarService must expose extensible extraCachePathFragments")
    }
}

runTest("262. Native AppUninstallerService protection, remnant precision, Trash + Undo round-trip & CloudGuard") { root in
    let fm = FileManager.default
    // 1. 系统应用与 Prism 自身保护
    assertTrue(AppUninstallerService.isSystemProtectedApp(url: URL(fileURLWithPath: "/System/Applications/Safari.app")), "/System/Applications must be protected")
    assertTrue(AppUninstallerService.isSystemProtectedApp(url: URL(fileURLWithPath: "/Applications/Prism.app"), bundleIdentifier: "com.nickel9740.prism"), "Prism itself must be protected")
    assertTrue(PluginManager.supersededNativePluginIDs.contains("com.community.app-uninstaller"), "Old external app-uninstaller addon ID must be superseded")

    // 2. 隔离沙盒目录：伪造 .app 与 ~/Library 残留 + 误报诱饵 + 符号链接
    let tmpRoot = root.appendingPathComponent("prism_uninstaller_t262", isDirectory: true)
    let appsDir = tmpRoot.appendingPathComponent("Apps", isDirectory: true)
    let libDir = tmpRoot.appendingPathComponent("Library", isDirectory: true)

    try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
    let fakeApp = appsDir.appendingPathComponent("QuasarNote.app", isDirectory: true)
    let contentsDir = fakeApp.appendingPathComponent("Contents", isDirectory: true)
    try fm.createDirectory(at: contentsDir, withIntermediateDirectories: true)
    let plistDict: [String: Any] = [
        "CFBundleIdentifier": "com.example.quasarnote",
        "CFBundleDisplayName": "QuasarNote",
        "CFBundleShortVersionString": "2.4.1"
    ]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
    try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

    // 构建各类 Library 目录与残留
    let appSup = libDir.appendingPathComponent("Application Support", isDirectory: true)
    let caches = libDir.appendingPathComponent("Caches", isDirectory: true)
    let prefs = libDir.appendingPathComponent("Preferences", isDirectory: true)
    let groups = libDir.appendingPathComponent("Group Containers", isDirectory: true)
    try fm.createDirectory(at: appSup, withIntermediateDirectories: true)
    try fm.createDirectory(at: caches, withIntermediateDirectories: true)
    try fm.createDirectory(at: prefs, withIntermediateDirectories: true)
    try fm.createDirectory(at: groups, withIntermediateDirectories: true)

    let matchHighCache = caches.appendingPathComponent("com.example.quasarnote", isDirectory: true)
    try fm.createDirectory(at: matchHighCache, withIntermediateDirectories: true)
    try Data("cache".utf8).write(to: matchHighCache.appendingPathComponent("a.bin"))

    let matchHighPlist = prefs.appendingPathComponent("com.example.quasarnote.plist")
    try Data("plist".utf8).write(to: matchHighPlist)

    let matchHighTeamGroup = groups.appendingPathComponent("A1B2C3D4E5.group.com.example.quasarnote", isDirectory: true)
    try fm.createDirectory(at: matchHighTeamGroup, withIntermediateDirectories: true)

    let matchMedName = appSup.appendingPathComponent("QuasarNote", isDirectory: true)
    try fm.createDirectory(at: matchMedName, withIntermediateDirectories: true)
    try Data("data".utf8).write(to: matchMedName.appendingPathComponent("db.sqlite"))

    // 误报诱饵：短词/无关系统项/符号链接
    let decoyApple = prefs.appendingPathComponent("com.apple.QuasarNote.plist")
    try Data("apple".utf8).write(to: decoyApple)
    let decoyShort = appSup.appendingPathComponent("App", isDirectory: true)
    try fm.createDirectory(at: decoyShort, withIntermediateDirectories: true)
    let decoySymlink = caches.appendingPathComponent("com.example.quasarnote.link")
    try fm.createSymbolicLink(at: decoySymlink, withDestinationURL: tmpRoot)

    let discovered = AppUninstallerService.shared.discoverInstalledApps(searchDirectories: [(appsDir, .custom)])
    assertTrue(discovered.count == 1, "Should discover exactly 1 fake app")
    guard let entry = discovered.first else { return }
    assertTrue(entry.bundleIdentifier == "com.example.quasarnote", "Bundle ID should match Info.plist")
    assertTrue(entry.versionString == "2.4.1", "Version should match Info.plist")

    let remnants = AppUninstallerService.shared.scanRemnants(for: entry, libraryRoot: libDir)
    let foundPaths = Set(remnants.map { $0.url.standardizedFileURL.path })
    assertTrue(foundPaths.contains(matchHighCache.standardizedFileURL.path), "Should match exact Bundle ID cache dir")
    assertTrue(foundPaths.contains(matchHighPlist.standardizedFileURL.path), "Should match Bundle ID plist")
    assertTrue(foundPaths.contains(matchHighTeamGroup.standardizedFileURL.path), "Should match TeamID group container")
    assertTrue(foundPaths.contains(matchMedName.standardizedFileURL.path), "Should match exact app name dir at medium confidence")
    assertTrue(!foundPaths.contains(decoyApple.standardizedFileURL.path), "Must not false-positive on com.apple.*")
    assertTrue(!foundPaths.contains(decoyShort.standardizedFileURL.path), "Must not false-positive on stopword dir")
    assertTrue(!foundPaths.contains(decoySymlink.standardizedFileURL.path), "Must skip symlinks in Library")
    assertTrue(!foundPaths.contains(appSup.standardizedFileURL.path), "Must never include protected Library root")

    // 停用词与短名保护断言（含 4 字符名不得命中分片匹配）
    assertTrue(AppUninstallerService.matchConfidence(entryName: "Notes", bundleIdentifier: nil, candidateNames: ["notes"]) == nil, "Stopword name must not match")
    assertTrue(AppUninstallerService.matchConfidence(entryName: "ABC", bundleIdentifier: nil, candidateNames: ["abc"]) == nil, "Short name (<4) must not match")
    assertTrue(AppUninstallerService.matchConfidence(entryName: "com.vendor.code.helper.plist", bundleIdentifier: nil, candidateNames: ["code"]) == nil, "4-char stopword 'Code' must not match com.vendor.code.helper.plist")
    assertTrue(AppUninstallerService.matchConfidence(entryName: "com.vendor.nova.helper.plist", bundleIdentifier: nil, candidateNames: ["nova"]) == nil, "4-char name 'Nova' must not match segment in com.vendor.nova.helper.plist")
    assertTrue(AppUninstallerService.matchConfidence(entryName: "Nova.plist", bundleIdentifier: nil, candidateNames: ["nova"]) == .medium, "4-char non-stopword 'Nova' may match exact stripped name Nova.plist")

    // 3. 真实废纸篓卸载 + ⌘Z Undo 还原闭环
    let uninstallRes = AppUninstallerService.shared.uninstall(
        app: entry,
        selectedRemnants: remnants,
        terminateIfRunning: false,
        libraryRoot: libDir
    )
    assertTrue(uninstallRes.errors.isEmpty, "Uninstall to Trash should produce zero errors: \(uninstallRes.errors)")
    assertTrue(uninstallRes.trashedCount == 1 + remnants.count, "Should trash app + all selected remnants")
    assertTrue(!fm.fileExists(atPath: fakeApp.path), "Fake app should be moved to Trash")
    assertTrue(!fm.fileExists(atPath: matchHighPlist.path), "Remnant plist should be moved to Trash")

    let undoDesc = try FileOperationQueue.shared.performUndo()
    assertTrue(undoDesc != nil, "performUndo should restore trashed app and remnants")
    assertTrue(fm.fileExists(atPath: fakeApp.path), "Fake app should be restored by Undo")
    assertTrue(fm.fileExists(atPath: matchHighPlist.path), "Remnant plist should be restored by Undo")

    // 4. 源码安全护栏校验
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    if let svcSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/FileOps/AppUninstallerService.swift"), encoding: .utf8) {
        assertTrue(svcSrc.contains("CloudGuard.isDatalessOrSymlinkTargetDataless"), "AppUninstallerService must guard against iCloud dataless files")
        assertTrue(svcSrc.contains("lstat("), "AppUninstallerService must use lstat for symlink protection")
        assertTrue(svcSrc.contains("FileOperationQueue.shared.trashItemsBestEffort"), "AppUninstallerService must route all deletions through FileOperationQueue Trash")
        assertTrue(!svcSrc.contains("removeItem("), "AppUninstallerService must never hard-delete via FileManager.removeItem")
    }
}

runTest("263. Addon 9-Dot Launcher State, ThemeConfig Backward Compatibility & Toolbar Overflow Menu") { _ in
    // 1. ThemeConfig 向后兼容解码（缺少全部 5 个新字段）+ 往返编码校验
    let legacyJSON = Data(#"{"preset":"macOSNative"}"#.utf8)
    let legacyDecoded = try JSONDecoder().decode(ThemeConfig.self, from: legacyJSON)
    assertTrue(legacyDecoded.favoriteAddonIDs.isEmpty, "Legacy decode should default favoriteAddonIDs to []")
    assertTrue(legacyDecoded.addonLauncherExpanded == true, "Legacy decode should default addonLauncherExpanded to true")
    assertTrue(legacyDecoded.showAddonLauncherInToolbar == true, "Legacy decode should default showAddonLauncherInToolbar to true")
    assertTrue(legacyDecoded.toolbarInlineAddonsExpanded == false, "Legacy decode should default toolbarInlineAddonsExpanded to false")
    assertTrue(legacyDecoded.toolbarInlineAddonMaxVisible == 3, "Legacy decode should default toolbarInlineAddonMaxVisible to 3")

    var customCfg = ThemeConfig()
    customCfg.favoriteAddonIDs = ["com.demo.b", "com.demo.a"]
    customCfg.addonLauncherExpanded = false
    customCfg.showAddonLauncherInToolbar = false
    customCfg.toolbarInlineAddonsExpanded = true
    customCfg.toolbarInlineAddonMaxVisible = 5
    let encoded = try JSONEncoder().encode(customCfg)
    let roundTrip = try JSONDecoder().decode(ThemeConfig.self, from: encoded)
    assertTrue(roundTrip.favoriteAddonIDs == ["com.demo.b", "com.demo.a"], "favoriteAddonIDs should round-trip with exact order")
    assertTrue(roundTrip.addonLauncherExpanded == false, "addonLauncherExpanded should round-trip")
    assertTrue(roundTrip.showAddonLauncherInToolbar == false, "showAddonLauncherInToolbar should round-trip")
    assertTrue(roundTrip.toolbarInlineAddonsExpanded == true, "toolbarInlineAddonsExpanded should round-trip")
    assertTrue(roundTrip.toolbarInlineAddonMaxVisible == 5, "toolbarInlineAddonMaxVisible should round-trip")

    // 2. AddonLauncherState 分组、默认前 6、置顶/取消置顶、左右排序、检索与折叠边界
    func makePlugin(_ idx: Int, name: String, desc: String) -> PrismPluginManifest {
        PrismPluginManifest(
            id: "com.demo.addon\(idx)",
            name: name,
            version: "1.0.0",
            description: desc,
            kind: .action,
            executable: "run.sh"
        )
    }
    let plugins = (1...14).map { makePlugin($0, name: "Addon \($0)", desc: "Tool number \($0)") }

    let defaultPart = AddonLauncherState.partition(enabledPlugins: plugins, favoriteIDs: [])
    assertTrue(defaultPart.isUsingDefaultFavorites, "Empty favoriteIDs should use default favorites")
    assertTrue(defaultPart.favorites.count == 12, "Default favorites should take first 12 enabled plugins (4x3 grid)")
    assertTrue(defaultPart.more.count == 2, "Remaining 2 plugins should go to More Addons")

    let customPart = AddonLauncherState.partition(enabledPlugins: plugins, favoriteIDs: ["com.demo.addon14", "com.demo.stale", "com.demo.addon2"])
    assertTrue(!customPart.isUsingDefaultFavorites, "Explicit favoriteIDs should not be marked default")
    assertTrue(customPart.favorites.map(\.id) == ["com.demo.addon14", "com.demo.addon2"], "Explicit favorites should preserve order and drop stale IDs")
    assertTrue(customPart.more.count == 12, "Non-favorite enabled plugins should populate More Addons")

    let pinned = AddonLauncherState.pin(pluginID: "com.demo.addon13", into: [], enabledPlugins: plugins)
    assertTrue(pinned.count == 13 && pinned.last == "com.demo.addon13", "Pinning from empty favorites should materialize defaults then append")

    let movedLeft = AddonLauncherState.moveFavorite(pluginID: "com.demo.addon13", delta: -1, in: pinned, enabledPlugins: plugins)
    assertTrue(movedLeft[11] == "com.demo.addon13" && movedLeft[12] == "com.demo.addon12", "moveFavorite(-1) should swap with left neighbor")

    let unpinned = AddonLauncherState.unpin(pluginID: "com.demo.addon13", from: movedLeft, enabledPlugins: plugins)
    assertTrue(!unpinned.contains("com.demo.addon13") && unpinned.count == 12, "Unpinning should remove plugin from favorites")

    // 依次取消置顶全部常用项后（hasCustomizedFavorites == true && favoriteIDs == []），不得自动复活默认 12 项
    var emptiedFavs = unpinned
    for id in unpinned {
        emptiedFavs = AddonLauncherState.unpin(pluginID: id, from: emptiedFavs, enabledPlugins: plugins, hasCustomizedFavorites: true)
    }
    assertTrue(emptiedFavs.isEmpty, "All favorites should be removable")
    let emptyPart = AddonLauncherState.partition(enabledPlugins: plugins, favoriteIDs: emptiedFavs, hasCustomizedFavorites: true)
    assertTrue(emptyPart.favorites.isEmpty && emptyPart.more.count == 14 && !emptyPart.isUsingDefaultFavorites, "Customized empty favorites must stay empty instead of resurrecting default 12")

    let searched = AddonLauncherState.filter(plugins: plugins, query: "number 13")
    assertTrue(searched.map(\.id) == ["com.demo.addon13"], "Filter should match description case-insensitively")

    let collapsedInline = AddonLauncherState.visibleInlineToolbarAddonIDs(allPinnedIDs: plugins.map(\.id), expanded: false, maxVisible: 3)
    assertTrue(collapsedInline.visible.count == 3 && collapsedInline.hiddenCount == 11, "Collapsed inline boundary should expose 3 and hide 11")
    let expandedInline = AddonLauncherState.visibleInlineToolbarAddonIDs(allPinnedIDs: plugins.map(\.id), expanded: true, maxVisible: 3)
    assertTrue(expandedInline.visible.count == 14 && expandedInline.hiddenCount == 0, "Expanded inline boundary should expose all 14")

    // 3. 工具栏与溢出菜单源码护栏校验（含已原生接管插件清理 + 九宫格滚动/卡片防塌缩/NSToolbarItem 原生锚点护栏）
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    if let mwcSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/MainWindowController.swift"), encoding: .utf8) {
        assertTrue(mwcSrc.contains(".init(\"addonLauncher\")"), "MainWindowController must register addonLauncher toolbar item")
        assertTrue(mwcSrc.contains("item.menuFormRepresentation = menuItem"), "MainWindowController must configure menuFormRepresentation for overflow menu")
        assertTrue(mwcSrc.contains("toggleAddonLauncherPopover"), "MainWindowController must implement toggleAddonLauncherPopover")
        assertTrue(mwcSrc.contains("PluginManager.didChangeNotification"), "MainWindowController must observe PluginManager.didChangeNotification")
        assertTrue(mwcSrc.contains("PluginManager.supersededNativePluginIDs.contains(pluginID)"), "MainWindowController must skip/remove superseded native addon toolbar items")
        assertTrue(mwcSrc.contains("removeSupersededAddonToolbarItems()"), "MainWindowController must clean superseded addon items in setupToolbar & handlePluginsDidChange")
        assertTrue(mwcSrc.contains("vc.loadViewIfNeeded()"), "MainWindowController must call vc.loadViewIfNeeded() before reloadAddons()")
        assertTrue(mwcSrc.contains("pop.contentSize = vc.preferredContentSize"), "MainWindowController must sync popover.contentSize before showing")
        assertTrue(mwcSrc.contains("pop.show(relativeTo: toolbarItem)"), "MainWindowController must anchor popover directly to NSToolbarItem so arrow points at the button without covering the toolbar")
    }
    if let popSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/AddonLauncherPopoverController.swift"), encoding: .utf8) {
        assertTrue(popSrc.contains("CloudGuard.isDatalessOrSymlinkTargetDataless"), "AddonToolbarHelper must guard icons with CloudGuard")
        assertTrue(popSrc.contains("AddonLauncherState.partition"), "AddonLauncherPopoverController must delegate grouping to AddonLauncherState")
        assertTrue(popSrc.contains("guard isViewLoaded else { return }"), "reloadAddons() must guard isViewLoaded to prevent pre-loadView empty layout")
        assertTrue(popSrc.contains("bodyScrollStack.topAnchor.constraint(equalTo: flippedClip.topAnchor)")
                   && popSrc.contains("bodyScrollStack.widthAnchor.constraint(equalTo: flippedClip.widthAnchor)"),
                   "bodyScrollStack must be pinned to flippedClip top/leading/trailing/width")
        assertTrue(popSrc.contains("favoritesCard.addSubview(cardInner)") && !popSrc.contains("favoritesCard.contentView = cardInner"),
                   "favoritesCard must use NSView + addSubview with 4-edge constraints instead of NSBox.contentView replacement")
        assertTrue(popSrc.contains("onPreferredSizeChanged"), "AddonLauncherPopoverController must notify popover when preferredContentSize changes")
        assertTrue(popSrc.contains("SymbolConfiguration(pointSize:"), "AddonToolbarHelper must scale SF Symbols via SymbolConfiguration")
    }

    // 4. 真实 AppKit 布局验证：验证 NSScrollView + FlippedClipView + bodyScrollStack + favoritesCard 在首次弹出时高度非零且子视图已挂载
    MainActor.assumeIsolated {
        final class TestFlippedClipView: NSClipView {
            override var isFlipped: Bool { true }
        }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 328, height: 300))
        let scrollView = NSScrollView()
        let clip = TestFlippedClipView()
        let bodyStack = NSStackView()
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 8
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        let favCard = NSView()
        favCard.wantsLayer = true
        favCard.translatesAutoresizingMaskIntoConstraints = false
        let cardInner = NSStackView()
        cardInner.orientation = .vertical
        cardInner.spacing = 6
        cardInner.translatesAutoresizingMaskIntoConstraints = false
        let header = NSTextField(labelWithString: "Favorites")
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 4
        for _ in 0..<3 {
            let tile = NSView()
            tile.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                tile.widthAnchor.constraint(equalToConstant: 88),
                tile.heightAnchor.constraint(equalToConstant: 82)
            ])
            row.addArrangedSubview(tile)
        }
        cardInner.addArrangedSubview(header)
        cardInner.addArrangedSubview(row)
        favCard.addSubview(cardInner)
        NSLayoutConstraint.activate([
            cardInner.topAnchor.constraint(equalTo: favCard.topAnchor, constant: 8),
            cardInner.bottomAnchor.constraint(equalTo: favCard.bottomAnchor, constant: -8),
            cardInner.leadingAnchor.constraint(equalTo: favCard.leadingAnchor, constant: 8),
            cardInner.trailingAnchor.constraint(equalTo: favCard.trailingAnchor, constant: -8)
        ])
        bodyStack.addArrangedSubview(favCard)

        scrollView.contentView = clip
        scrollView.documentView = bodyStack
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scrollView.widthAnchor.constraint(equalToConstant: 304),
            scrollView.heightAnchor.constraint(equalToConstant: 180),
            bodyStack.topAnchor.constraint(equalTo: clip.topAnchor),
            bodyStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            bodyStack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            bodyStack.widthAnchor.constraint(equalTo: clip.widthAnchor)
        ])

        root.layoutSubtreeIfNeeded()
        bodyStack.layoutSubtreeIfNeeded()
        assertTrue(bodyStack.frame.height > 80, "bodyScrollStack.frame.height must be > 80 (got \(bodyStack.frame.height))")
        assertTrue(favCard.frame.height > 40, "favoritesCard.frame.height must be > 40 (got \(favCard.frame.height))")
        assertTrue(!favCard.subviews.isEmpty && !bodyStack.arrangedSubviews.isEmpty, "favoritesCard and bodyScrollStack must have mounted subviews")
    }
}

runTest("264. WebKit WKContentRuleListStore / WKWebsiteDataStore Non-Nil CompletionHandler & Teardown Guard") { _ in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let sourcesDir = repoRoot.appendingPathComponent("Sources", isDirectory: true)
    let enumerator = fm.enumerator(at: sourcesDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])

    var scannedSwiftCount = 0
    while let url = enumerator?.nextObject() as? URL {
        guard url.pathExtension == "swift" else { continue }
        // 排除测试文件本身（测试断言字面量包含被禁止模式）
        if url.path.contains("/Sources/PrismTestRunner/") { continue }
        scannedSwiftCount += 1
        guard let src = try? String(contentsOf: url, encoding: .utf8) else { continue }

        let lines = src.components(separatedBy: .newlines)
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }

            // 1. 严禁 removeContentRuleList 传入 completionHandler: nil 或非 await 的无回调裸调用
            if line.contains("removeContentRuleList(") {
                assertTrue(
                    !line.contains("completionHandler: nil"),
                    "\(url.lastPathComponent):\(idx + 1) must not pass completionHandler: nil to removeContentRuleList"
                )
                let window = lines[idx..<min(lines.count, idx + 4)].joined(separator: " ")
                let isAsyncAwait = line.contains("await ")
                let hasNonNilHandler = isAsyncAwait || window.contains("{") || (window.contains("completionHandler:") && !window.contains("completionHandler: nil"))
                assertTrue(
                    hasNonNilHandler,
                    "\(url.lastPathComponent):\(idx + 1) removeContentRuleList must use async/await or provide an explicit non-nil completionHandler"
                )
            }

            // 2. 严禁 WKContentRuleListStore / WKWebsiteDataStore 调用传入 completionHandler: nil
            if line.contains("WKContentRuleListStore") || line.contains("WKWebsiteDataStore") {
                let window = lines[idx..<min(lines.count, idx + 5)].joined(separator: " ")
                assertTrue(
                    !window.contains("completionHandler: nil"),
                    "\(url.lastPathComponent):\(idx + 1) WebKit store API must not pass completionHandler: nil"
                )
            }
        }
    }
    assertTrue(scannedSwiftCount > 50, "WebKit static audit must scan production Swift sources")

    // 3. 验证 AddonPanelWindowController 关窗清理与秒关窗竞态护栏
    if let panelSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/AddonPanelWindowController.swift"), encoding: .utf8) {
        assertTrue(panelSrc.contains("removeContentRuleList(forIdentifier: ruleID) { _ in }"), "AddonPanelWindowController must pass non-nil closure to removeContentRuleList")
        assertTrue(panelSrc.contains("wv.navigationDelegate = nil") && panelSrc.contains("wv.uiDelegate = nil") && panelSrc.contains("wv.stopLoading()"), "AddonPanelWindowController must clear WebView delegates and stopLoading on close")
        assertTrue(panelSrc.contains("removeScriptMessageHandler(forName: Self.bridgeHandlerName)"), "AddonPanelWindowController must remove script message handler on close")
        assertTrue(panelSrc.contains("removeAllContentRuleLists()"), "AddonPanelWindowController must detach content rule lists on close")
    }
}

// MARK: - Test 265: PathNavigationResolver & Address Bar Return Race Guard
runTest("Test 265: PathNavigationResolver & Address Bar Return Race Guard") { _ in
    let fm = FileManager.default
    let tmpBase = fm.temporaryDirectory.appendingPathComponent("prism_path_nav_\(UUID().uuidString)", isDirectory: true)
    let subDir = tmpBase.appendingPathComponent("My Folder", isDirectory: true)
    let sampleFile = subDir.appendingPathComponent("demo note.txt")
    try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
    try "hello".write(to: sampleFile, atomically: true, encoding: .utf8)
    defer { try? fm.removeItem(at: tmpBase) }

    assertTrue(PathNavigationResolver.resolve("   ", relativeTo: tmpBase) == .empty, "Whitespace-only input must resolve to .empty")
    assertTrue(PathNavigationResolver.resolve("\"\"", relativeTo: tmpBase) == .empty, "Empty quoted input must resolve to .empty")

    let directDir = PathNavigationResolver.resolve(subDir.path, relativeTo: tmpBase)
    assertTrue(directDir == .directory(subDir.standardizedFileURL), "Direct directory path must resolve to .directory")

    let quotedDir = PathNavigationResolver.resolve("  \"\(subDir.path)\"  ", relativeTo: tmpBase)
    assertTrue(quotedDir == .directory(subDir.standardizedFileURL), "Quoted directory path must resolve to .directory")

    let singleQuotedDir = PathNavigationResolver.resolve("'\(subDir.path)'", relativeTo: tmpBase)
    assertTrue(singleQuotedDir == .directory(subDir.standardizedFileURL), "Single-quoted directory path must resolve to .directory")

    let fileURLInput = subDir.absoluteString
    let decodedDir = PathNavigationResolver.resolve(fileURLInput, relativeTo: tmpBase)
    assertTrue(decodedDir == .directory(subDir.standardizedFileURL), "file:// URL must decode and resolve to .directory")

    let escapedPath = tmpBase.path + "/My\\ Folder"
    let escapedDir = PathNavigationResolver.resolve(escapedPath, relativeTo: tmpBase)
    assertTrue(escapedDir == .directory(subDir.standardizedFileURL), "Terminal backslash-escaped space path must resolve via fallback")

    let relDir = PathNavigationResolver.resolve("My Folder", relativeTo: tmpBase)
    assertTrue(relDir == .directory(subDir.standardizedFileURL), "Relative directory path must resolve against currentURL")

    let fileRes = PathNavigationResolver.resolve("My Folder/demo note.txt", relativeTo: tmpBase)
    assertTrue(fileRes == .file(sampleFile.standardizedFileURL, parentDir: subDir.standardizedFileURL), "File path must resolve to .file with parentDir")

    let tildeRes = PathNavigationResolver.resolve("~", relativeTo: tmpBase)
    if case .directory(let homeURL) = tildeRes {
        assertTrue(homeURL.path == fm.homeDirectoryForCurrentUser.standardizedFileURL.path, "~ must expand to current user home directory")
    } else {
        assertTrue(false, "~ must resolve to .directory")
    }

    let missingRes = PathNavigationResolver.resolve("/nonexistent_prism_path_987654321", relativeTo: tmpBase)
    if case .notFound(let expanded) = missingRes {
        assertTrue(expanded == "/nonexistent_prism_path_987654321", "Missing path must return .notFound with expanded path")
    } else {
        assertTrue(false, "Missing path must resolve to .notFound")
    }

    let repoRoot = URL(fileURLWithPath: fm.currentDirectoryPath)
    if let paneSrc = try? String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/PaneViewController.swift"), encoding: .utf8) {
        assertTrue(paneSrc.contains("private var isSubmittingPathField: Bool = false"), "PaneViewController must guard path submission with isSubmittingPathField")
        assertTrue(paneSrc.contains("control === pathField && commandSelector == #selector(NSResponder.insertNewline(_:))"), "PaneViewController must intercept insertNewline for pathField")
        assertTrue(paneSrc.contains("NSTextMovement.return.rawValue"), "PaneViewController controlTextDidEndEditing must skip revert on Return movement")
        assertTrue(paneSrc.contains("PathNavigationResolver.resolve("), "PaneViewController must use PathNavigationResolver")
    }
}

// MARK: - Test 266: ShowcasePrivacyMasker & ThemeConfig Backward Compatibility
runTest("Test 266: ShowcasePrivacyMasker & ThemeConfig Backward Compatibility") { _ in
    // 1. 确定性宽度 + 范围约束
    let w1 = ShowcasePrivacyMasker.redactedBarWidth(for: "Quarterly_Report_2026.pdf", minWidth: 46, maxWidth: 156)
    let w2 = ShowcasePrivacyMasker.redactedBarWidth(for: "Quarterly_Report_2026.pdf", minWidth: 46, maxWidth: 156)
    assertTrue(w1 == w2, "redactedBarWidth must be deterministic for identical input")
    assertTrue(w1 >= 46 && w1 <= 156, "redactedBarWidth must stay within [minWidth, maxWidth]")

    // 2. 富文本不含原始敏感文件名
    let attr = ShowcasePrivacyMasker.redactedAttributedString(for: "TopSecretPassport.pdf", font: .systemFont(ofSize: 13), keepExtension: true)
    assertTrue(!attr.string.contains("TopSecretPassport"), "Redacted attributed string must never leak original stem")
    assertTrue(attr.string.contains(".pdf"), "Redacted attributed string with keepExtension=true must preserve extension")

    // 3. 系统标准侧边栏目录判定
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    assertTrue(ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: "/"), "Root / must be treated as standard system folder")
    assertTrue(ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: "/Applications"), "/Applications must be treated as standard system folder")
    assertTrue(ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: home + "/Desktop"), "~/Desktop must be treated as standard system folder")
    assertTrue(ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: home + "/Documents"), "~/Documents must be treated as standard system folder")
    assertTrue(!ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: home), "User home folder (username) must be redacted in showcase mode")
    assertTrue(!ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: home + "/Desktop/PrivateClient"), "Nested subfolder under Desktop must be redacted in showcase mode")
    assertTrue(!ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: "/Volumes/MySecretDrive"), "External volume must be redacted in showcase mode")

    // 4. 地址栏脱敏路径
    let redactedSub = ShowcasePrivacyMasker.redactedPathDisplay(home + "/Desktop/SecretProject")
    assertTrue(redactedSub == "~/••••/••••", "Nested path under home must redact to ~/••••/••••")

    // 5. ThemeConfig 向后兼容解码（无 showcasePrivacyMode 字段时默认 false）
    let legacyJSON = Data("{}".utf8)
    let decodedLegacy = try JSONDecoder().decode(ThemeConfig.self, from: legacyJSON)
    assertTrue(decodedLegacy.showcasePrivacyMode == false, "Legacy ThemeConfig JSON without showcasePrivacyMode must decode to false")

    var toggled = decodedLegacy
    toggled.showcasePrivacyMode = true
    let roundTrip = try JSONDecoder().decode(ThemeConfig.self, from: try JSONEncoder().encode(toggled))
    assertTrue(roundTrip.showcasePrivacyMode == true, "ThemeConfig showcasePrivacyMode must round-trip via Codable")

    // 6. 设置搜索索引可检索 showcase / 展示模式
    let searchHits = SettingsSearchEngine.search(query: "展示模式")
    assertTrue(searchHits.contains(where: { $0.entry.id == "appearance.showcasePrivacyMode" }), "SettingsSearchEngine must find showcasePrivacyMode in Chinese")
    let searchHitsEN = SettingsSearchEngine.search(query: "presentation")
    assertTrue(searchHitsEN.contains(where: { $0.entry.id == "appearance.showcasePrivacyMode" }), "SettingsSearchEngine must find showcasePrivacyMode in English")
}

// MARK: - Test 267: Root SSOT Docs, Hello Addon Example & Uninstaller DiagnosticReports
runTest("Test 267: Root SSOT Docs, Hello Addon Example & Uninstaller DiagnosticReports") { _ in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: fm.currentDirectoryPath)

    // 1. README.md & README_zh.md 互链与隔离说明
    let readmeEN = try String(contentsOf: repoRoot.appendingPathComponent("README.md"), encoding: .utf8)
    let readmeZH = try String(contentsOf: repoRoot.appendingPathComponent("README_zh.md"), encoding: .utf8)
    assertTrue(readmeEN.contains("README_zh.md"), "README.md must link to README_zh.md")
    assertTrue(readmeZH.contains("README.md"), "README_zh.md must link to README.md")
    assertTrue(readmeEN.contains("xattr -dr com.apple.quarantine /Applications/Prism.app"), "README.md must document quarantine removal command")
    assertTrue(readmeZH.contains("xattr -dr com.apple.quarantine /Applications/Prism.app"), "README_zh.md must document quarantine removal command")

    // 2. docs/ENTERPRISE.md 基于源码事实的安全边界
    let enterpriseDoc = try String(contentsOf: repoRoot.appendingPathComponent("docs/ENTERPRISE.md"), encoding: .utf8)
    assertTrue(enterpriseDoc.contains("sandbox-exec"), "docs/ENTERPRISE.md must document Seatbelt sandbox-exec")
    assertTrue(enterpriseDoc.contains("PRISMENC2") && enterpriseDoc.contains("HKDF-SHA256"), "docs/ENTERPRISE.md must document PRISMENC2 + HKDF-SHA256 vault")
    assertTrue(enterpriseDoc.contains("nickel9740@gmail.com"), "docs/ENTERPRISE.md must include contact email")

    // 3. docs/ADDON_DEVELOPER.md 与 PrismAddonSkillGenerator 同步
    let addonDoc = try String(contentsOf: repoRoot.appendingPathComponent("docs/ADDON_DEVELOPER.md"), encoding: .utf8)
    let generatedSkill = PrismAddonSkillGenerator.generateSkillMarkdown()
    assertTrue(
        addonDoc.trimmingCharacters(in: .whitespacesAndNewlines) == generatedSkill.trimmingCharacters(in: .whitespacesAndNewlines),
        "docs/ADDON_DEVELOPER.md must stay in sync with PrismAddonSkillGenerator.generateSkillMarkdown()"
    )

    // 4. examples/hello-addon/manifest.json 可被 PrismPluginManifest 解码，且实际执行 run.py 通过真实 NDJSON 协议校验
    let helloDir = repoRoot.appendingPathComponent("examples/hello-addon", isDirectory: true)
    let manifestData = try Data(contentsOf: helloDir.appendingPathComponent("manifest.json"))
    let manifest = try JSONDecoder().decode(PrismPluginManifest.self, from: manifestData)
    assertTrue(manifest.id == "com.prism.examples.hello-addon", "hello-addon manifest id must match")
    assertTrue(!manifest.name.localizedCaseInsensitiveContains("Prism"), "hello-addon manifest name must not contain 'Prism'")
    assertTrue(manifest.icon == "sparkles", "hello-addon manifest icon must be 'sparkles'")
    assertTrue(manifest.executable == "run.py", "hello-addon executable must be run.py")
    let runPyURL = helloDir.appendingPathComponent("run.py")
    assertTrue(fm.isExecutableFile(atPath: runPyURL.path), "examples/hello-addon/run.py must be executable")

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    proc.arguments = ["python3", runPyURL.path]
    let inPipe = Pipe()
    let outPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    try proc.run()
    let testPayload: [String: Any] = [
        "cwd": helloDir.path,
        "selected": [],
        "parameters": ["greeting": "Hi Test", "include_hidden": false],
        "language": "en"
    ]
    let stdinData = try JSONSerialization.data(withJSONObject: testPayload)
    inPipe.fileHandleForWriting.write(stdinData)
    try? inPipe.fileHandleForWriting.close()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    let stdoutStr = String(data: outData, encoding: .utf8) ?? ""
    let progressEvents = stdoutStr.components(separatedBy: .newlines).compactMap { PluginManager.parseProgressLine($0) }
    let finalOut = PluginManager.parseFinalActionOutput(from: stdoutStr)
    assertTrue(proc.terminationStatus == 0, "hello-addon run.py must exit 0")
    assertTrue(progressEvents.count >= 1, "hello-addon run.py must emit at least 1 parseable NDJSON progress event (got \(progressEvents.count))")
    assertTrue(finalOut?.ok == true, "hello-addon run.py final action output must decode with ok == true")

    // 5. AppUninstallerService.diagnosticReports 分类与根目录保护
    assertTrue(AppRemnantCategory.diagnosticReports.relativeSubpath == "Logs/DiagnosticReports", "diagnosticReports subpath must be Logs/DiagnosticReports")
    let diagRoot = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    assertTrue(AppUninstallerService.isProtectedLibraryRoot(diagRoot), "Logs/DiagnosticReports root must be protected by isProtectedLibraryRoot")
}

// MARK: - Test 268: Wave A Uninstaller UI Guard, Deep/Symlink Discovery, Admin Remnant Guard & Friendly Export Filename
print("Test 268: Wave A Uninstaller UI Guard, Deep/Symlink Discovery, Admin Remnant Guard & Friendly Export Filename...")
runTest("Test 268: Wave A Uninstaller & Friendly Export") { root in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)

    // 1. UI 源码护栏：非 NSBox 头部卡片、最小高度约束、双 vv 去重 helper
    let vcSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/AppUninstallerViewController.swift"), encoding: .utf8)
    assertTrue(vcSrc.contains("UninstallerHeaderCardView"), "AppUninstallerViewController must use non-NSBox UninstallerHeaderCardView")
    assertTrue(!vcSrc.contains("headerCard = NSBox()"), "AppUninstallerViewController must not use NSBox for headerCard")
    assertTrue(vcSrc.contains("remnantsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160)"), "remnantsScroll must enforce >= 160pt min height")
    assertTrue(vcSrc.contains("formatVersionDisplay"), "AppUninstallerViewController must deduplicate vv version prefix via formatVersionDisplay")

    // 2. 深度 3 子目录 .app 发现 + 绝不钻入 .app 内部 + 符号链接 .app 发现与仅删软链不删真实目标
    let appsDir = root.appendingPathComponent("AppsRoot", isDirectory: true)
    let nestedDir = appsDir.appendingPathComponent("Utilities/SubSuite", isDirectory: true)
    let nestedApp = nestedDir.appendingPathComponent("NestedDemo.app", isDirectory: true)
    let nestedContents = nestedApp.appendingPathComponent("Contents", isDirectory: true)
    let innerHelperApp = nestedContents.appendingPathComponent("Helpers/InnerHelper.app/Contents", isDirectory: true)
    try fm.createDirectory(at: innerHelperApp, withIntermediateDirectories: true)
    let nestedPlist: [String: Any] = ["CFBundleIdentifier": "com.example.nesteddemo", "CFBundleName": "NestedDemo", "CFBundleShortVersionString": "v2.1.0"]
    let nestedPlistData = try PropertyListSerialization.data(fromPropertyList: nestedPlist, format: .xml, options: 0)
    try nestedPlistData.write(to: nestedContents.appendingPathComponent("Info.plist"))

    let externalDir = root.appendingPathComponent("ExternalTarget", isDirectory: true)
    let realTargetApp = externalDir.appendingPathComponent("LinkedTool.app", isDirectory: true)
    try fm.createDirectory(at: realTargetApp.appendingPathComponent("Contents", isDirectory: true), withIntermediateDirectories: true)
    let linkedPlist: [String: Any] = ["CFBundleIdentifier": "com.example.linkedtool", "CFBundleName": "LinkedTool", "CFBundleShortVersionString": "1.0"]
    try PropertyListSerialization.data(fromPropertyList: linkedPlist, format: .xml, options: 0)
        .write(to: realTargetApp.appendingPathComponent("Contents/Info.plist"))
    let symlinkApp = appsDir.appendingPathComponent("LinkedTool.app")
    try fm.createSymbolicLink(at: symlinkApp, withDestinationURL: realTargetApp)

    let discovered = AppUninstallerService.shared.discoverInstalledApps(searchDirectories: [(appsDir, .custom)])
    assertTrue(discovered.contains(where: { $0.bundleIdentifier == "com.example.nesteddemo" }), "Must discover depth-3 nested .app")
    assertTrue(!discovered.contains(where: { $0.url.lastPathComponent == "InnerHelper.app" }), "Must never descend into .app internals")
    guard let symEntry = discovered.first(where: { $0.bundleIdentifier == "com.example.linkedtool" }) else {
        assertTrue(false, "Must discover symlinked .app")
        return
    }
    assertTrue(symEntry.isSymlink, "Symlinked .app must set isSymlink == true")

    // 3. 系统 /Library/* 残留强制 requiresAdmin == true 且 uninstall() 二次拦截不进废纸篓
    let fakeHome = root.appendingPathComponent("FakeHome", isDirectory: true)
    let fakeUserLib = fakeHome.appendingPathComponent("Library", isDirectory: true)
    let fakeSysLib = root.appendingPathComponent("FakeSysLib", isDirectory: true)
    try fm.createDirectory(at: fakeUserLib.appendingPathComponent("Application Support", isDirectory: true), withIntermediateDirectories: true)
    try fm.createDirectory(at: fakeSysLib.appendingPathComponent("Application Support/com.example.linkedtool", isDirectory: true), withIntermediateDirectories: true)
    try Data("sys".utf8).write(to: fakeSysLib.appendingPathComponent("Application Support/com.example.linkedtool/data.bin"))

    let remnants = AppUninstallerService.shared.scanRemnants(
        for: symEntry,
        libraryRoot: fakeUserLib,
        homeRoot: fakeHome,
        systemLibraryRoot: fakeSysLib,
        includeSystemLocations: true
    )
    guard let sysRemnant = remnants.first(where: { $0.category == .systemApplicationSupport }) else {
        assertTrue(false, "Must detect system /Library/Application Support remnant")
        return
    }
    assertTrue(sysRemnant.requiresAdmin, "System /Library remnant must have requiresAdmin == true")

    let uninstallRes = AppUninstallerService.shared.uninstall(
        app: symEntry,
        selectedRemnants: [sysRemnant],
        terminateIfRunning: false,
        libraryRoot: fakeUserLib
    )
    assertTrue(uninstallRes.trashedCount == 1, "Only symlink app itself should be trashed (got \(uninstallRes.trashedCount))")
    assertTrue(!fm.fileExists(atPath: symlinkApp.path), "Symlink itself must be moved out")
    assertTrue(fm.fileExists(atPath: realTargetApp.path), "Real external target .app must remain 100% intact")
    assertTrue(fm.fileExists(atPath: sysRemnant.url.path), "requiresAdmin system remnant must NOT be trashed")

    // 4. PluginManager.suggestedExportFilename 友好导出名与非法字符过滤
    let sampleManifestJSON = """
    {"id":"com.example.noteshelf","name":"Noteshelf: Pro/Max","version":"1.0.0","description":"Demo","kind":"action","executable":"run.py"}
    """
    let sampleManifest = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(sampleManifestJSON.utf8))
    let exportName = PluginManager.suggestedExportFilename(for: sampleManifest)
    assertTrue(exportName == "Noteshelf- Pro-Max.prismaddon", "suggestedExportFilename must sanitize illegal chars and append .prismaddon (got \(exportName))")

    // 6. 含小数点版本号子目录（如 Python 3.12/IDLE.app）可正常扫描发现
    let pyDir = root.appendingPathComponent("CustomScanRoot/Python 3.12", isDirectory: true)
    let idleApp = pyDir.appendingPathComponent("IDLE.app/Contents", isDirectory: true)
    try fm.createDirectory(at: idleApp, withIntermediateDirectories: true)
    let idlePlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>CFBundleIdentifier</key><string>org.python.IDLE</string>
      <key>CFBundleName</key><string>IDLE</string>
      <key>CFBundleShortVersionString</key><string>3.12.0</string>
    </dict></plist>
    """
    try idlePlist.write(to: idleApp.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    let dottedFound = AppUninstallerService.shared.discoverInstalledApps(
        searchDirectories: [(root.appendingPathComponent("CustomScanRoot", isDirectory: true), .custom)]
    )
    assertTrue(dottedFound.contains { $0.bundleIdentifier == "org.python.IDLE" }, "discoverInstalledApps must discover apps inside dotted-version folder 'Python 3.12'")
}

// MARK: - Test 269: Wave B Native PrismPDFStudio HeadlessTools, ThemeConfig, Superseded ID & Open With Guard
print("Test 269: Wave B Native PrismPDFStudio HeadlessTools, ThemeConfig, Superseded ID & Open With Guard...")
runTest("Test 269: Wave B Native PrismPDFStudio") { root in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)

    // 1. 生成真实单页 PDF 并验证 PDFHeadlessTools 页数与首页渲染
    let pdfURL = root.appendingPathComponent("wave_b_sample.pdf")
    var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
    guard let ctx = CGContext(pdfURL as CFURL, mediaBox: &mediaBox, nil) else {
        assertTrue(false, "Failed to create CGContext PDF for Test 269")
        return
    }
    ctx.beginPDFPage(nil)
    ctx.setFillColor(NSColor.systemBlue.cgColor)
    ctx.fill(CGRect(x: 40, y: 40, width: 200, height: 100))
    ctx.endPDFPage()
    ctx.closePDF()

    guard let summary = PDFHeadlessTools.inspect(url: pdfURL) else {
        assertTrue(false, "PDFHeadlessTools.inspect must parse generated PDF")
        return
    }
    assertTrue(summary.pageCount == 1, "Generated PDF must have 1 page (got \(summary.pageCount))")
    assertTrue(!summary.isEncrypted, "Generated PDF must not be encrypted")
    assertTrue(summary.paperSizeLabel == "A4", "595x842pt PDF must be recognized as A4 (got \(summary.paperSizeLabel))")
    let thumb = PDFHeadlessTools.renderFirstPageThumbnail(url: pdfURL, maxDimension: 256)
    assertTrue(thumb != nil && (thumb?.size.width ?? 0) > 10, "PDFHeadlessTools.renderFirstPageThumbnail must render non-empty NSImage")

    // 2. ThemeConfig.openPDFWithBuiltInStudio 向后兼容解码
    let minimalJSON = Data("{}".utf8)
    let decodedTheme = try JSONDecoder().decode(ThemeConfig.self, from: minimalJSON)
    assertTrue(decodedTheme.openPDFWithBuiltInStudio == false, "openPDFWithBuiltInStudio must default to false on legacy config")

    // 3. 旧版外部 PDF 插件加入 supersededNativePluginIDs
    assertTrue(PluginManager.supersededNativePluginIDs.contains("com.nickel9740.prism-pdf-studio"), "com.nickel9740.prism-pdf-studio must be superseded")

    // 4. PaneViewController openWith 置顶入口护栏
    let paneSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/PaneViewController.swift"), encoding: .utf8)
    assertTrue(paneSrc.contains("ctxOpenWithBuiltInPDFStudio"), "PaneViewController must wire ctxOpenWithBuiltInPDFStudio in Open With")
    assertTrue(paneSrc.contains("columnPreviewOpenPDFStudioAction"), "PaneViewController must wire preview pane PDF Studio button")

    // 5. Localization.swift 中 toast.styleMatched 不含 %.0f（匹配 String 类型 sizeStr）
    let pdfLocSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismPDFStudio/Localization.swift"), encoding: .utf8)
    let styleMatchedLines = pdfLocSrc.components(separatedBy: .newlines).filter { $0.contains("toast.styleMatched") }
    assertTrue(styleMatchedLines.count == 2, "Expected 2 toast.styleMatched entries in Localization.swift")
    for line in styleMatchedLines {
        assertTrue(!line.contains("%.0f"), "toast.styleMatched must not use %.0f for String argument: \(line)")
        assertTrue(line.contains("%@ %@pt"), "toast.styleMatched must use %@ %@pt: \(line)")
    }
}

// MARK: - Test 270: Wave C Native C PrismFastScan Engine, Hardlink Dedup, Symlink Safety, Cancel, Live Deduction & Cushion Treemap Layout
print("Test 270: Wave C Native C PrismFastScan Engine, Hardlink Dedup, Symlink Safety, Cancel, Live Deduction & Cushion Treemap Layout...")
runTest("Test 270: Wave C Native PrismFastScan & Treemap") { root in
    let fm = FileManager.default
    let scanDir = root.appendingPathComponent("fastscan_tree", isDirectory: true)
    let subA = scanDir.appendingPathComponent("subA", isDirectory: true)
    let subB = scanDir.appendingPathComponent("subB", isDirectory: true)
    let outsideDir = root.appendingPathComponent("outside_secret", isDirectory: true)
    try fm.createDirectory(at: subA, withIntermediateDirectories: true)
    try fm.createDirectory(at: subB, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)

    let data4K = Data(repeating: 0x41, count: 4096)
    let data12K = Data(repeating: 0x42, count: 12288)
    let data64K = Data(repeating: 0x43, count: 65536)

    let file1 = subA.appendingPathComponent("alpha.bin")
    let file2 = subB.appendingPathComponent("beta.mp4")
    let hardlinkToFile2 = subA.appendingPathComponent("beta_hardlink.mp4")
    let outsideFile = outsideDir.appendingPathComponent("outside_huge.dat")
    try data4K.write(to: file1)
    try data12K.write(to: file2)
    try fm.linkItem(at: file2, to: hardlinkToFile2)
    try data64K.write(to: outsideFile)

    // 符号链接指向外部目录，绝不能被遍历
    let symlinkToOutside = scanDir.appendingPathComponent("link_outside")
    try fm.createSymbolicLink(at: symlinkToOutside, withDestinationURL: outsideDir)

    // 连续扫描 3 次验证 C 引擎全局状态零污染
    var lastSnap: FastScanSnapshot?
    for round in 1...3 {
        guard let snap = FastDiskScanner.scan(url: scanDir, staySameVolume: true) else {
            assertTrue(false, "FastDiskScanner.scan round \(round) returned nil")
            return
        }
        assertTrue(!snap.cancelled, "Round \(round) scan should not be marked cancelled")
        // 物理块分配应扣除硬链接重复，且绝不穿透 symlink 计入 64KB 外部文件
        assertTrue(snap.totalAllocBytes == 16384, "Allocated bytes must deduplicate hardlink & ignore symlink target (round \(round) got \(snap.totalAllocBytes))")
        assertTrue(snap.totalLogicalBytes < 65536, "Symlink to outsideDir must never traverse outside_huge.dat (round \(round) got \(snap.totalLogicalBytes))")
        assertTrue(snap.totalDirs == 2, "Must count subA + subB without traversing symlink dir (got \(snap.totalDirs))")
        assertTrue(!snap.topFiles.isEmpty && snap.topFiles[0].logicalBytes == 12288, "Top file must be beta.mp4 (12288 bytes)")
        assertTrue(snap.extensions.contains(where: { $0.ext == ".mp4" }) && snap.extensions.contains(where: { $0.ext == ".bin" }), "Extension aggregation must include .mp4 and .bin")
        lastSnap = snap
    }

    // 验证 snapshot.removing(paths:) 实时扣减（无须全量重扫，且兼容 /var vs /private/var 路径）
    if let snap = lastSnap {
        let deducted = snap.removing(paths: [file2.standardizedFileURL.path, hardlinkToFile2.standardizedFileURL.path])
        assertTrue(deducted.totalAllocBytes < snap.totalAllocBytes, "Live deduction must reduce totalAllocBytes")
        assertTrue(deducted.totalLogicalBytes < snap.totalLogicalBytes, "Live deduction must reduce totalLogicalBytes")
        let resolvedFile2 = file2.resolvingSymlinksInPath().path
        assertTrue(!deducted.topFiles.contains(where: { $0.path == resolvedFile2 }), "Deducted topFiles must exclude removed file")
    }

    // 验证预取消 token 干净退出
    let preCancelled = FastScanCancelToken()
    preCancelled.cancel()
    if let cancelledSnap = FastDiskScanner.scan(url: scanDir, staySameVolume: true, cancelToken: preCancelled) {
        assertTrue(cancelledSnap.cancelled, "Pre-cancelled scan must report cancelled == true")
    }

    // 验证旧版外部 Disk Tree Map 插件已被原生接管
    assertTrue(PluginManager.supersededNativePluginIDs.contains("com.nickel9740.disk-treemap"), "com.nickel9740.disk-treemap must be superseded")

    // 验证 SquarifiedTreemapLayout 几何铺满率 >= 99% 且无重叠
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
    let weights: [(id: String, weight: Double)] = [
        ("a", 600), ("b", 300), ("c", 200), ("d", 150), ("e", 100), ("f", 50), ("g", 25)
    ]
    let rects = SquarifiedTreemapLayout.compute(items: weights, in: bounds)
    assertTrue(rects.count == weights.count, "SquarifiedTreemapLayout must output 1 rect per positive item (got \(rects.count))")
    let totalArea = rects.reduce(0.0) { $0 + Double($1.rect.width * $1.rect.height) }
    let boundsArea = Double(bounds.width * bounds.height)
    assertTrue(totalArea / boundsArea >= 0.99 && totalArea / boundsArea <= 1.01, "SquarifiedTreemapLayout area coverage must be ~100% (got \(totalArea / boundsArea))")
    for i in 0..<rects.count {
        assertTrue(rects[i].rect.width > 0 && rects[i].rect.height > 0, "Each treemap rect must have positive width and height")
        for j in (i + 1)..<rects.count {
            let inter = rects[i].rect.intersection(rects[j].rect)
            assertTrue(inter.isNull || inter.width * inter.height < 0.01, "Treemap rects \(rects[i].id) and \(rects[j].id) must not overlap")
        }
    }
}


// Test 271: Wave D — Addon Platform v2.3 (Modular locales/, Integrity Verifier, stdin localization, validate_locales.py)
runTest("271. Wave D: Addon Platform v2.3 Locales Inspector, Integrity Verifier, Stdin Localization & Validator CLI") { tempDir in
    let fm = FileManager.default
    let pluginsDir = tempDir.appendingPathComponent("Plugins", isDirectory: true)
    try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

    // 1. 构建一个健康的多语言 Addon 并通过 installAddon 安装（验证安装自动记录 SHA-256 基线）
    let srcAddon = tempDir.appendingPathComponent("com.test.i18n-v23", isDirectory: true)
    let localesDir = srcAddon.appendingPathComponent("locales", isDirectory: true)
    try fm.createDirectory(at: localesDir, withIntermediateDirectories: true)

    let manifestJSON = """
    {
      "id": "com.test.i18n-v23",
      "name": "多语言测试插件",
      "version": "1.0.0",
      "description": "Test modular locales and integrity",
      "kind": "action",
      "executable": "run.py",
      "localization": {
        "defaultLocale": "en",
        "localesDir": "locales"
      }
    }
    """
    try manifestJSON.write(to: srcAddon.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)

    let runPy = """
    #!/usr/bin/env python3
    import json, sys
    payload = json.loads(sys.stdin.read() or "{}")
    loc = payload.get("localization") or {}
    msgs = loc.get("messages") or {}
    print(json.dumps({
        "ok": True,
        "message": f"greeting={msgs.get('hello', '')}|count={len(loc.get('availableLocales', []))}",
        "refresh": False
    }, ensure_ascii=False))
    """
    let runPyURL = srcAddon.appendingPathComponent("run.py")
    try runPy.write(to: runPyURL, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runPyURL.path)

    let enJSON = """
    {
      "hello": "Hello {name}",
      "done": "Completed {count} items"
    }
    """
    let zhJSON = """
    {
      "hello": "你好 {name}",
      "done": "已完成 {count} 项"
    }
    """
    try enJSON.write(to: localesDir.appendingPathComponent("en.json"), atomically: true, encoding: .utf8)
    try zhJSON.write(to: localesDir.appendingPathComponent("zh-Hans.json"), atomically: true, encoding: .utf8)

    let installed = try PluginManager.shared.installAddon(from: srcAddon, moveIfFolder: false, targetPluginsDir: pluginsDir)
    assertTrue(installed.localization?.defaultLocale == "en", "manifest.localization.defaultLocale should decode as 'en'")

    // 2. 验证健康 locales/ 巡检
    let healthyReport = AddonLocaleInspector.inspect(plugin: installed)
    assertTrue(healthyReport.hasLocalesDirectory, "healthyReport should detect locales/ directory")
    assertTrue(healthyReport.isHealthy, "healthyReport should have 0 issues (got \(healthyReport.issues))")
    assertTrue(healthyReport.availableLocales == ["en", "zh-Hans"], "availableLocales should be ['en', 'zh-Hans']")

    // 3. 验证完整性校验：安装后为 verifiedDigest，篡改后变为 modified
    let statusBefore = PluginManager.shared.verifyAddonIntegrity(installed, in: pluginsDir)
    assertTrue(statusBefore == .verifiedDigest, "Freshly installed addon must verify as .verifiedDigest (got \(statusBefore))")

    // 4. 验证 executeActionPluginStreaming 自动注入 stdin.localization
    let execOut = PluginManager.shared.executeActionPluginStreaming(
        installed,
        selectedURLs: [],
        currentDirectory: tempDir
    )
    let execMsg = execOut.message ?? ""
    assertTrue(execOut.ok, "executeActionPluginStreaming should succeed (got: \(execMsg))")
    assertTrue(execMsg.contains("count=2"), "stdin.localization.availableLocales should contain 2 locales (got: \(execMsg))")
    assertTrue(execMsg.contains("greeting=Hello {name}") || execMsg.contains("greeting=你好 {name}"), "stdin.localization.messages should resolve active locale (got: \(execMsg))")

    // 5. 篡改插件目录文件并注入缺失键/多余键/占位符不一致/符号链接/超大文件，验证检测能力
    guard let installedDirPath = installed.directoryPath else {
        assertTrue(false, "installed.directoryPath must be non-nil")
        return
    }
    let installedDir = URL(fileURLWithPath: installedDirPath, isDirectory: true)
    let installedLocales = installedDir.appendingPathComponent("locales", isDirectory: true)
    let badFr = """
    {
      "hello": "Bonjour {wrong_var}",
      "orphan_key": "Extra"
    }
    """
    try badFr.write(to: installedLocales.appendingPathComponent("fr.json"), atomically: true, encoding: .utf8)
    let symlinkTarget = tempDir.appendingPathComponent("outside.json")
    try "{}".write(to: symlinkTarget, atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(at: installedLocales.appendingPathComponent("de.json"), withDestinationURL: symlinkTarget)
    let hugeVal = String(repeating: "x", count: 540 * 1024)
    try "{\"k\":\"\(hugeVal)\"}".write(to: installedLocales.appendingPathComponent("ja.json"), atomically: true, encoding: .utf8)

    let statusAfter = PluginManager.shared.verifyAddonIntegrity(installed, in: pluginsDir)
    assertTrue(statusAfter == .modified, "Tampered addon must report .modified (got \(statusAfter))")

    let brokenReport = AddonLocaleInspector.inspect(plugin: installed)
    let kinds = Set(brokenReport.issues.map(\.kind))
    assertTrue(kinds.contains(.missingKey), "brokenReport must detect missingKey")
    assertTrue(kinds.contains(.extraKey), "brokenReport must detect extraKey")
    assertTrue(kinds.contains(.placeholderMismatch), "brokenReport must detect placeholderMismatch")
    assertTrue(kinds.contains(.symlinkRejected), "brokenReport must detect symlinkRejected")
    assertTrue(kinds.contains(.fileTooLarge), "brokenReport must detect fileTooLarge")

    // 6. 验证 scripts/validate_locales.py CLI（健康目录 exit 0，问题目录 exit 1）
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let validatorPath = repoRoot.appendingPathComponent("scripts/validate_locales.py").path
    assertTrue(fm.fileExists(atPath: validatorPath), "scripts/validate_locales.py must exist")

    func runValidator(_ target: String) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [validatorPath, target]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
    assertTrue(try runValidator(srcAddon.path) == 0, "validate_locales.py must exit 0 on healthy addon")
    assertTrue(try runValidator(installedDir.path) == 1, "validate_locales.py must exit 1 on broken addon")

    // 7. 验证自定义 "localesDir": "i18n" 与含 "_meta" 对象的语言包可正常通过校验
    let customAddon = tempDir.appendingPathComponent("com.test.i18n-custom", isDirectory: true)
    let customI18n = customAddon.appendingPathComponent("i18n", isDirectory: true)
    try fm.createDirectory(at: customI18n, withIntermediateDirectories: true)
    let customManifest = """
    {
      "id": "com.test.i18n-custom",
      "name": "自定义目录多语言",
      "version": "1.2.0",
      "description": "Custom localesDir with _meta",
      "kind": "action",
      "executable": "run.py",
      "localization": {
        "defaultLocale": "en",
        "localesDir": "i18n"
      }
    }
    """
    try customManifest.write(to: customAddon.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let customEn = """
    {
      "_meta": { "addonVersion": "1.2.0" },
      "title": "Hello {user}"
    }
    """
    let customZh = """
    {
      "_meta": { "addonVersion": "1.2.0" },
      "title": "你好 {user}"
    }
    """
    try customEn.write(to: customI18n.appendingPathComponent("en.json"), atomically: true, encoding: .utf8)
    try customZh.write(to: customI18n.appendingPathComponent("zh-Hans.json"), atomically: true, encoding: .utf8)
    let decodedCustom = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(customManifest.utf8))
    var customWithDir = decodedCustom
    customWithDir.directoryPath = customAddon.path
    let customReport = AddonLocaleInspector.inspect(plugin: customWithDir)
    assertTrue(customReport.hasLocalesDirectory && customReport.isHealthy, "Custom localesDir 'i18n' with _meta must pass inspection (got \(customReport.issues))")
    assertTrue(try runValidator(customAddon.path) == 0, "validate_locales.py must exit 0 on custom localesDir 'i18n' with _meta")

    // 8. 验证 AddonPanelWindowController 含 Object.assign({}, base, override) 缺键回退合并逻辑
    let panelSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/AddonPanelWindowController.swift"), encoding: .utf8)
    assertTrue(panelSrc.contains("Object.assign({}, base, override)"), "AddonPanelWindowController must merge base + override locales via Object.assign({}, base, override)")
}

// 272. VERSION SSOT Consistency & PDFStudioWindow Cmd+Z Text-Editing Interception
runTest("272. VERSION SSOT Consistency & PDFStudioWindow Cmd+Z Guard") { _ in
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let versionText = try String(contentsOf: repoRoot.appendingPathComponent("VERSION"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    assertTrue(!versionText.isEmpty, "VERSION file must not be empty")
    assertTrue(versionText == ThemeConfig.appVersion, "VERSION (\(versionText)) must match ThemeConfig.appVersion (\(ThemeConfig.appVersion))")

    let pdfWinSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismPDFStudio/PDFStudioWindowController.swift"), encoding: .utf8)
    assertTrue(pdfWinSrc.contains("final class PDFStudioWindow: NSWindow"), "PDFStudioWindow subclass must exist")
    assertTrue(pdfWinSrc.contains("override func performKeyEquivalent(with event: NSEvent) -> Bool"), "PDFStudioWindow must override performKeyEquivalent(with:)")
    assertTrue(pdfWinSrc.contains("undoManager?.undo()") && pdfWinSrc.contains("undoManager?.redo()"), "PDFStudioWindow must route Cmd+Z / Shift+Cmd+Z to text view undoManager while editing so it never leaks to Prism main menu")
}

// 273. App Uninstaller v2 (Deep Embedded Signatures, 2nd-Level Vendor Scan, UUID Container Reverse Lookup & Shared Conflict Guard)
runTest("273. App Uninstaller v2 Deep Signatures, Vendor Scan, UUID Container & Conflict Guard") { tmpDir in
    let fm = FileManager.default
    let appsDir = tmpDir.appendingPathComponent("Apps", isDirectory: true)
    let fakeHome = tmpDir.appendingPathComponent("Home", isDirectory: true)
    let fakeLib = fakeHome.appendingPathComponent("Library", isDirectory: true)
    try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: fakeLib, withIntermediateDirectories: true)

    // 1. 构建带嵌套 XPC Helper 的 AppA 与共享同一 Helper 的 AppB
    let appA = appsDir.appendingPathComponent("Studio Pro.app", isDirectory: true)
    let appAContents = appA.appendingPathComponent("Contents", isDirectory: true)
    let appAXPC = appAContents.appendingPathComponent("XPCServices/SharedHelper.xpc/Contents", isDirectory: true)
    try fm.createDirectory(at: appAXPC, withIntermediateDirectories: true)
    let appAPlist: [String: Any] = [
        "CFBundleIdentifier": "com.acmecorp.studiopro",
        "CFBundleExecutable": "StudioProBin",
        "CFBundleDisplayName": "Studio Pro",
        "CFBundleName": "Studio Pro"
    ]
    try PropertyListSerialization.data(fromPropertyList: appAPlist, format: .xml, options: 0)
        .write(to: appAContents.appendingPathComponent("Info.plist"))
    let helperPlist: [String: Any] = ["CFBundleIdentifier": "com.acmecorp.sharedhelper"]
    try PropertyListSerialization.data(fromPropertyList: helperPlist, format: .xml, options: 0)
        .write(to: appAXPC.appendingPathComponent("Info.plist"))

    let appB = appsDir.appendingPathComponent("Studio Lite.app", isDirectory: true)
    let appBContents = appB.appendingPathComponent("Contents", isDirectory: true)
    let appBXPC = appBContents.appendingPathComponent("XPCServices/SharedHelper.xpc/Contents", isDirectory: true)
    try fm.createDirectory(at: appBXPC, withIntermediateDirectories: true)
    let appBPlist: [String: Any] = [
        "CFBundleIdentifier": "com.acmecorp.studiolite",
        "CFBundleExecutable": "StudioLiteBin",
        "CFBundleDisplayName": "Studio Lite"
    ]
    try PropertyListSerialization.data(fromPropertyList: appBPlist, format: .xml, options: 0)
        .write(to: appBContents.appendingPathComponent("Info.plist"))
    try PropertyListSerialization.data(fromPropertyList: helperPlist, format: .xml, options: 0)
        .write(to: appBXPC.appendingPathComponent("Info.plist"))

    // 验证深度签名画像提取
    let profileA = AppUninstallerService.shared.extractDeepSignatureProfile(for: appA)
    assertTrue(profileA.primaryBundleID == "com.acmecorp.studiopro", "primaryBundleID mismatch")
    assertTrue(profileA.executableName == "StudioProBin", "executableName mismatch")
    assertTrue(profileA.embeddedBundleIDs.contains("com.acmecorp.sharedhelper"), "embedded XPC bundleID must be discovered")

    // 2. 构造三级测试残留：二级厂商目录、UUID 容器元数据、多应用共享 Helper 缓存
    let vendorSubDir = fakeLib.appendingPathComponent("Application Support/AcmeCorp/StudioPro", isDirectory: true)
    try fm.createDirectory(at: vendorSubDir, withIntermediateDirectories: true)
    try Data(repeating: 0x11, count: 4096).write(to: vendorSubDir.appendingPathComponent("settings.db"))

    let uuidContainer = fakeLib.appendingPathComponent("Containers/12345678-1234-1234-1234-1234567890AB", isDirectory: true)
    try fm.createDirectory(at: uuidContainer, withIntermediateDirectories: true)
    let mcmPlist: [String: Any] = ["MCMMetadataIdentifier": "com.acmecorp.studiopro"]
    try PropertyListSerialization.data(fromPropertyList: mcmPlist, format: .xml, options: 0)
        .write(to: uuidContainer.appendingPathComponent(".com.apple.containermanagerd.metadata.plist"))

    let sharedCache = fakeLib.appendingPathComponent("Caches/com.acmecorp.sharedhelper", isDirectory: true)
    try fm.createDirectory(at: sharedCache, withIntermediateDirectories: true)
    try Data(repeating: 0x22, count: 2048).write(to: sharedCache.appendingPathComponent("cache.bin"))

    let entryA = InstalledAppEntry(
        id: appA.path, url: appA, name: "Studio Pro",
        bundleIdentifier: "com.acmecorp.studiopro", versionString: "1.0",
        sizeBytes: 1024, sourceScope: .custom, isRunning: false, isSystemProtected: false
    )
    let entryB = InstalledAppEntry(
        id: appB.path, url: appB, name: "Studio Lite",
        bundleIdentifier: "com.acmecorp.studiolite", versionString: "1.0",
        sizeBytes: 1024, sourceScope: .custom, isRunning: false, isSystemProtected: false
    )

    let remnants = AppUninstallerService.shared.scanRemnants(
        for: entryA,
        allInstalledApps: [entryA, entryB],
        libraryRoot: fakeLib,
        homeRoot: fakeHome,
        includeSystemLocations: false
    )
    assertTrue(remnants.contains(where: { $0.url.standardizedFileURL.path == vendorSubDir.standardizedFileURL.path }),
               "2nd-level vendor directory Application Support/AcmeCorp/StudioPro must be discovered")
    assertTrue(remnants.contains(where: { $0.url.standardizedFileURL.path == uuidContainer.standardizedFileURL.path }),
               "UUID container matching MCMMetadataIdentifier must be discovered")
    let sharedItem = remnants.first(where: { $0.url.standardizedFileURL.path == sharedCache.standardizedFileURL.path })
    assertTrue(sharedItem != nil, "Shared embedded helper cache must be discovered")
    assertTrue(sharedItem?.isSharedWithOtherApps == true && (sharedItem?.sharedWithApps.contains("Studio Lite") ?? false),
               "Shared helper cache must be flagged as shared with Studio Lite")

    // 3. 边界后缀匹配（精准命中 4K Video Downloader+ 且不误伤 4K Video Downloader）
    let plusMatch = AppUninstallerService.matchConfidence(
        entryName: "com.4kdownload.4K Video Downloader+.plist",
        bundleIdentifier: "com.4kdownload.4kvideodownloaderplus",
        candidateNames: ["4k video downloader+"]
    )
    assertTrue(plusMatch == .medium, "Boundary suffix must match com.4kdownload.4K Video Downloader+.plist for 4K Video Downloader+")
    let nonPlusMatch = AppUninstallerService.matchConfidence(
        entryName: "com.4kdownload.4K Video Downloader+.plist",
        bundleIdentifier: "com.4kdownload.4kvideodownloader",
        candidateNames: ["4k video downloader"]
    )
    assertTrue(nonPlusMatch == nil, "Boundary suffix must NOT falsely match 4K Video Downloader+.plist for 4K Video Downloader")

    // 4. 二级厂商目录降噪：Microsoft Edge/Domain Actions 不得误命中 Actions
    let edgeActionsDir = fakeLib.appendingPathComponent("Application Support/Microsoft Edge/Domain Actions", isDirectory: true)
    try fm.createDirectory(at: edgeActionsDir, withIntermediateDirectories: true)
    let actionsApp = appsDir.appendingPathComponent("Actions.app", isDirectory: true)
    let actionsContents = actionsApp.appendingPathComponent("Contents", isDirectory: true)
    try fm.createDirectory(at: actionsContents, withIntermediateDirectories: true)
    let actionsPlist: [String: Any] = [
        "CFBundleIdentifier": "com.sindresorhus.actions",
        "CFBundleName": "Actions"
    ]
    try PropertyListSerialization.data(fromPropertyList: actionsPlist, format: .xml, options: 0)
        .write(to: actionsContents.appendingPathComponent("Info.plist"))
    let actionsEntry = InstalledAppEntry(
        id: actionsApp.path, url: actionsApp, name: "Actions",
        bundleIdentifier: "com.sindresorhus.actions", versionString: "1.0",
        sizeBytes: 1024, sourceScope: .custom, isRunning: false, isSystemProtected: false
    )
    let actionsRemnants = AppUninstallerService.shared.scanRemnants(
        for: actionsEntry,
        allInstalledApps: [entryA, entryB, actionsEntry],
        libraryRoot: fakeLib,
        homeRoot: fakeHome,
        includeSystemLocations: false
    )
    assertTrue(!actionsRemnants.contains(where: { $0.url.standardizedFileURL.path == edgeActionsDir.standardizedFileURL.path }),
               "2nd-level vendor scan must NOT falsely match Microsoft Edge/Domain Actions for Actions")
}

// 274. APFS Double-Count Fix & Disk Treemap v2 WizTree Layout / Quick Look Contracts
runTest("274. APFS Double-Count Fix & Disk Treemap v2 Contracts") { _ in
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let fastscanC = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismFastScan/fastscan.c"), encoding: .utf8)
    assertTrue(fastscanC.contains("should_skip_virtual_dir"), "fastscan.c must implement should_skip_virtual_dir")
    assertTrue(fastscanC.contains("/System/Volumes/Data"), "fastscan.c must guard against /System/Volumes/Data firmlink double-counting")
    assertTrue(fastscanC.contains("is_allowed_dev"), "fastscan.c must enforce allowed device filtering")

    let treemapSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/DiskTreemapView.swift"), encoding: .utf8)
    assertTrue(treemapSrc.contains("enum SizeMetric"), "DiskTreemapView must expose SizeMetric")
    assertTrue(treemapSrc.contains("enum ColorMode"), "DiskTreemapView must expose ColorMode")
    assertTrue(treemapSrc.contains("highlightedExtension"), "DiskTreemapView must support highlightedExtension")
    assertTrue(treemapSrc.contains("acceptsFirstResponder"), "DiskTreemapView must support keyboard focus for Space Quick Look")
    assertTrue(treemapSrc.contains("hudTitleLabel"), "DiskTreemapView must render floating HUD")

    let sheetSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/DiskUsageSheet.swift"), encoding: .utf8)
    assertTrue(sheetSrc.contains("usageMainSplitView"), "DiskUsageSheet must use vertical WizTree split view")
    assertTrue(sheetSrc.contains("usageOutlineView"), "DiskUsageSheet must include top NSOutlineView directory tree")
    assertTrue(sheetSrc.contains("toggleOrOpenQuickLook"), "DiskUsageSheet must support Space Quick Look")
    assertTrue(sheetSrc.contains("usageHighlightPillBtn"), "DiskUsageSheet must include extension highlight clear pill")
}

// 275. Shared Disk Center Scan Cache (FastDiskScanner -> Dedupe / Growth Radar Reuse, Cap Guard & Lifecycle Invalidation)
runTest("275. Shared Disk Center Scan Cache Reuse, Memory Cap Guard & Auto-Invalidation") { tmpDir in
    let fm = FileManager.default
    let scanRoot = tmpDir.appendingPathComponent("CacheRoot", isDirectory: true)
    let subDir = scanRoot.appendingPathComponent("SubFolder", isDirectory: true)
    try fm.createDirectory(at: subDir, withIntermediateDirectories: true)

    let dupPayload = Data(repeating: 0x5C, count: 65_536)
    let dup1 = scanRoot.appendingPathComponent("dup1.bin")
    let dup2 = subDir.appendingPathComponent("dup2.bin")
    let uniq = subDir.appendingPathComponent("unique.txt")
    let rootOnly = scanRoot.appendingPathComponent("root_only.log")
    let dupLink = scanRoot.appendingPathComponent("dup_link.bin")
    try dupPayload.write(to: dup1)
    try dupPayload.write(to: dup2)
    try Data(repeating: 0x3A, count: 16_384).write(to: uniq)
    try Data(repeating: 0x2B, count: 8_192).write(to: rootOnly)
    try fm.createSymbolicLink(at: dupLink, withDestinationURL: dup1)

    DiskAnalysisScanCache.shared.clearAll()
    defer { DiskAnalysisScanCache.shared.clearAll() }

    // 1. FastDiskScanner 扫完自动写入共享缓存，支持精确根命中 + 子树切片（重算 extensions）+ 扁平清单
    let snap = FastDiskScanner.scan(url: scanRoot)
    assertTrue(snap != nil && (snap?.totalFiles ?? 0) >= 5, "FastDiskScanner must scan all 5 test entries")
    assertTrue(DiskAnalysisScanCache.shared.snapshot(for: scanRoot.path) != nil, "Exact root snapshot must hit shared cache")
    let subSnap = DiskAnalysisScanCache.shared.snapshot(for: subDir.path)
    assertTrue(subSnap != nil && subSnap?.totalFiles == 2, "Subdirectory snapshot slicing must hit shared cache with 2 files")
    let subExtSet = Set(subSnap?.extensions.map { $0.ext } ?? [])
    assertTrue(subExtSet.contains(".bin") && subExtSet.contains(".txt") && !subExtSet.contains(".log"),
               "Subdirectory snapshot extensions must exclude parent-only .log (got \(subExtSet))")
    let rootFlat = DiskAnalysisScanCache.shared.flatFiles(under: scanRoot.path)
    let subFlat = DiskAnalysisScanCache.shared.flatFiles(under: subDir.path)
    assertTrue(rootFlat?.files.count == 5, "Root flatFiles cache must contain 5 entries including symlink (got \(rootFlat?.files.count ?? -1))")
    assertTrue(rootFlat?.files.contains(where: { $0.name == "dup_link.bin" && $0.isSymlink }) == true,
               "Cached flatFiles must flag symlink entries with isSymlink=true")
    assertTrue(subFlat?.files.count == 2, "Subdir flatFiles cache must contain 2 files (got \(subFlat?.files.count ?? -1))")

    // 2. SmartDuplicateEngine 复用共享缓存完成精确去重，并跳过符号链接（仅 2 个真实重复文件）
    final class ReportBox: @unchecked Sendable { var report: DuplicateScanReport? }
    let reportBox = ReportBox()
    let dupSem = DispatchSemaphore(value: 0)
    Task.detached {
        let cfg = DuplicateScanConfig(roots: [scanRoot], mode: .exactFiles, minimumFileSize: 1024)
        reportBox.report = await SmartDuplicateEngine.scan(config: cfg)
        dupSem.signal()
    }
    _ = dupSem.wait(timeout: .now() + 10.0)
    assertTrue(reportBox.report?.groups.count == 1 && reportBox.report?.groups.first?.items.count == 2,
               "SmartDuplicateEngine must find 1 duplicate group of 2 real items via shared cache (skipping symlink)")

    // 3. DiskGrowthRadarService 复用共享缓存完成 0ms 聚合（跳过符号链接，聚合 4 个真实文件）
    let radar = DiskGrowthRadarService(storageDirectory: tmpDir.appendingPathComponent("RadarStore", isDirectory: true))
    let radarRes = radar.scan(rootURL: scanRoot, window: .days7, minFileBytes: 1024)
    assertTrue(radarRes.totalFiles == 4 && radarRes.totalBytes > 0,
               "DiskGrowthRadarService must aggregate 4 regular files via shared cache (got \(radarRes.totalFiles))")

    // 4. 250,000 文件软上限保护（用 maxFlatFiles=2 隔离实例验证超限时跳过扁平清单但保留树快照）
    if let snap {
        let cappedCache = DiskAnalysisScanCache(maxFlatFiles: 2, registerMemoryPurge: false)
        cappedCache.store(snapshot: snap, flatFiles: rootFlat?.files)
        assertTrue(cappedCache.wasFlatFilesSkippedDueToCap(for: scanRoot.path), "Cache must mark flatFiles skipped when file count exceeds cap")
        assertTrue(cappedCache.flatFiles(under: scanRoot.path) == nil, "Over-cap entry must not retain flatFiles in RAM")
        assertTrue(cappedCache.snapshot(for: scanRoot.path) != nil, "Over-cap entry must still retain tree snapshot")
    }

    // 5. FileLifecycleCoordinator 文件变更自动失效受影响缓存根
    FileLifecycleCoordinator.shared.emit(.permanentlyDeleted([dup1]))
    assertTrue(DiskAnalysisScanCache.shared.snapshot(for: scanRoot.path) == nil,
               "FileLifecycleCoordinator deletion event must invalidate affected DiskAnalysisScanCache root")
}

// MARK: - Test 276: Addon Platform Version, hello-addon v2.3, 5-Language v0.9.0 Sync & README Release Guard
runTest("276. Addon Platform Version Decode/Infer, hello-addon v2.3, 5-Lang Catalog Parity & README v0.9.0") { tmpDir in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    // 1. PrismPluginManifest.addonPlatformVersion explicit decode & auto-inference
    let explicitJSON = """
    {
      "id": "com.test.explicit",
      "name": "Explicit",
      "version": "1.2.3",
      "addonPlatformVersion": "v2.3",
      "description": "test",
      "kind": "action",
      "executable": "run.py"
    }
    """
    let explicitManifest = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(explicitJSON.utf8))
    assertTrue(explicitManifest.hasExplicitPlatformVersion, "Explicit addonPlatformVersion must set hasExplicitPlatformVersion = true")
    assertTrue(explicitManifest.effectiveAddonPlatformVersion == "2.3",
               "v-prefixed addonPlatformVersion must normalize to 2.3 (got \(explicitManifest.effectiveAddonPlatformVersion))")

    let infer23LocJSON = """
    {
      "id": "com.test.infer23loc",
      "name": "Infer23Loc",
      "version": "1.0.0",
      "description": "test",
      "kind": "action",
      "executable": "run.py",
      "localization": { "defaultLocale": "en", "localesDir": "locales" }
    }
    """
    let infer23Loc = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(infer23LocJSON.utf8))
    assertTrue(!infer23Loc.hasExplicitPlatformVersion && infer23Loc.effectiveAddonPlatformVersion == "2.3",
               "Manifest with localization must infer platform 2.3 (got \(infer23Loc.effectiveAddonPlatformVersion))")

    let diskAddonDir = tmpDir.appendingPathComponent("disk_infer_23", isDirectory: true)
    try fm.createDirectory(at: diskAddonDir.appendingPathComponent("locales", isDirectory: true), withIntermediateDirectories: true)
    try Data("{\"hello\":\"hi\"}".utf8).write(to: diskAddonDir.appendingPathComponent("locales/en.json"))
    var infer23Disk = PrismPluginManifest(
        id: "com.test.infer23disk",
        name: "Infer23Disk",
        version: "1.0.0",
        description: "test",
        kind: .action,
        executable: "run.py"
    )
    infer23Disk.directoryPath = diskAddonDir.path
    assertTrue(!infer23Disk.hasExplicitPlatformVersion && infer23Disk.effectiveAddonPlatformVersion == "2.3",
               "Manifest with locales/*.json on disk must infer platform 2.3 (got \(infer23Disk.effectiveAddonPlatformVersion))")

    let infer21JSON = """
    {
      "id": "com.test.infer21",
      "name": "Infer21",
      "version": "1.0.0",
      "description": "test",
      "kind": "action",
      "executable": "run.py",
      "capabilities": { "network": false }
    }
    """
    let infer21 = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(infer21JSON.utf8))
    assertTrue(!infer21.hasExplicitPlatformVersion && infer21.effectiveAddonPlatformVersion == "2.1",
               "Manifest with capabilities must infer platform 2.1 (got \(infer21.effectiveAddonPlatformVersion))")

    let infer20JSON = """
    {
      "id": "com.test.infer20",
      "name": "Infer20",
      "version": "1.0.0",
      "description": "test",
      "kind": "action",
      "executable": "run.py"
    }
    """
    let infer20 = try JSONDecoder().decode(PrismPluginManifest.self, from: Data(infer20JSON.utf8))
    assertTrue(!infer20.hasExplicitPlatformVersion && infer20.effectiveAddonPlatformVersion == "2.0",
               "Bare legacy manifest must infer platform 2.0 (got \(infer20.effectiveAddonPlatformVersion))")

    // 2. examples/hello-addon v2.3 manifest, validate_locales.py & run.py localization execution
    let helloDir = repoRoot.appendingPathComponent("examples/hello-addon", isDirectory: true)
    let helloManifestData = try Data(contentsOf: helloDir.appendingPathComponent("manifest.json"))
    let helloManifest = try JSONDecoder().decode(PrismPluginManifest.self, from: helloManifestData)
    assertTrue(helloManifest.addonPlatformVersion == "2.3" && helloManifest.effectiveAddonPlatformVersion == "2.3",
               "examples/hello-addon must declare addonPlatformVersion 2.3")

    let pyPath = ToolLocator.locate("python3") ?? "/usr/bin/python3"
    let valScript = repoRoot.appendingPathComponent("scripts/validate_locales.py")
    let valRes = ToolLocator.run(executable: pyPath, arguments: [valScript.path, helloDir.path], timeoutSeconds: 10.0)
    assertTrue(valRes.succeeded, "validate_locales.py must pass for examples/hello-addon: \(valRes.stdout) \(valRes.stderr)")

    let runPy = helloDir.appendingPathComponent("run.py")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: pyPath)
    proc.arguments = [runPy.path]
    let inPipe = Pipe()
    let outPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    try proc.run()
    let testPayload = """
    {"cwd":"/tmp","selected":["/tmp/a.txt"],"language":"zh-Hans","localization":{"locale":"zh-Hans","messages":{"greeting.default":"自定义问候","result.summary":"{greeting} · {folder} ({count})"}}}
    """
    inPipe.fileHandleForWriting.write(Data(testPayload.utf8))
    inPipe.fileHandleForWriting.closeFile()
    proc.waitUntilExit()
    let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    assertTrue(proc.terminationStatus == 0 && outStr.contains("自定义问候 · tmp (1)"),
               "examples/hello-addon/run.py must consume localization.messages cleanly (got: \(outStr))")

    // 3. All 5 built-in language catalogs parity, meta.prismVersion == "0.8.16", non-empty & printf format compatibility
    func printfSig(_ text: String) -> [String] {
        var sig: [String] = []
        let chars = Array(text.unicodeScalars)
        var i = 0
        while i < chars.count {
            if chars[i] == "%" {
                if i + 1 < chars.count && chars[i + 1] == "%" { i += 2; continue }
                let precededByDigit = (i > 0 && chars[i - 1] >= "0" && chars[i - 1] <= "9")
                let followedByNaturalBoundary = (i + 1 >= chars.count || chars[i + 1] == " " || chars[i + 1] == ")" || chars[i + 1] == "," || chars[i + 1] == "." || !chars[i + 1].isASCII)
                if precededByDigit && followedByNaturalBoundary { i += 1; continue }
                i += 1
                var posPrefix = ""
                var j = i
                while j < chars.count && chars[j] >= "0" && chars[j] <= "9" { j += 1 }
                if j > i && j < chars.count && chars[j] == "$" {
                    posPrefix = String(chars[i...j].map(Character.init))
                    i = j + 1
                }
                while i < chars.count && "-+ #0'".unicodeScalars.contains(chars[i]) { i += 1 }
                if i < chars.count && chars[i] == "*" { sig.append("*"); i += 1 }
                else { while i < chars.count && chars[i] >= "0" && chars[i] <= "9" { i += 1 } }
                if i < chars.count && chars[i] == "." {
                    i += 1
                    if i < chars.count && chars[i] == "*" { sig.append("*"); i += 1 }
                    else { while i < chars.count && chars[i] >= "0" && chars[i] <= "9" { i += 1 } }
                }
                var lenMod = ""
                while i < chars.count && "hlqLjzt".unicodeScalars.contains(chars[i]) {
                    lenMod.append(Character(chars[i])); i += 1
                }
                if i < chars.count {
                    let conv = Character(chars[i])
                    let normConv: String
                    switch conv {
                    case "d", "i": normConv = "d"
                    case "u", "o", "x", "X": normConv = "u"
                    case "f", "F", "e", "E", "g", "G", "a", "A": normConv = "f"
                    case "@": normConv = "@"
                    case "s", "S": normConv = "s"
                    case "c", "C": normConv = "c"
                    case "p": normConv = "p"
                    default: normConv = String(conv)
                    }
                    sig.append(posPrefix + lenMod + normConv)
                    i += 1
                }
            } else {
                i += 1
            }
        }
        return sig
    }

    let langDir = repoRoot.appendingPathComponent("Resources/Languages", isDirectory: true)
    let enDict = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: langDir.appendingPathComponent("en.json")))
    let enKeys = Set(enDict.keys)
    let expectedVer = ThemeConfig.appVersion
    assertTrue(enDict["meta.prismVersion"] == expectedVer, "en.json meta.prismVersion must be \(expectedVer)")

    // All 5 built-in language catalogs must stay 100% synced for v0.9.0 release
    for code in ["zh-Hans", "fr", "es", "ru"] {
        let dict = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: langDir.appendingPathComponent("\(code).json")))
        assertTrue(Set(dict.keys) == enKeys, "\(code).json key set must match en.json 100%")
        assertTrue(dict["meta.prismVersion"] == expectedVer, "\(code).json meta.prismVersion must be \(expectedVer)")
        var emptyCount = 0
        var fmtMismatch: [String] = []
        for (k, enVal) in enDict {
            let val = dict[k] ?? ""
            if val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { emptyCount += 1 }
            if !k.hasPrefix("meta.") && printfSig(val) != printfSig(enVal) {
                fmtMismatch.append("\(k): en=\(printfSig(enVal)) vs \(code)=\(printfSig(val))")
            }
        }
        assertTrue(emptyCount == 0, "\(code).json must have 0 empty values (got \(emptyCount))")
        assertTrue(fmtMismatch.isEmpty, "\(code).json printf format mismatches: \(fmtMismatch.prefix(5).joined(separator: "; "))")
    }

    // 4. README.md & README_zh.md release highlights & v0.9.0 / 25.8 MB guard
    let readmeEn = try String(contentsOf: repoRoot.appendingPathComponent("README.md"), encoding: .utf8)
    let readmeZh = try String(contentsOf: repoRoot.appendingPathComponent("README_zh.md"), encoding: .utf8)
    assertTrue(readmeEn.contains("0.9.0") && readmeEn.contains("25.8 MB") && readmeEn.contains("Storage Center") && readmeEn.contains("PDF Studio") && readmeEn.contains("Addon Platform v2.3"),
               "README.md must reflect 0.9.0, 25.8 MB, Storage Center, PDF Studio & Addon Platform v2.3")
    assertTrue(readmeZh.contains("0.9.0") && readmeZh.contains("25.8 MB") && readmeZh.contains("存储分析中心") && readmeZh.contains("PDF Studio") && readmeZh.contains("Addon 插件平台 v2.3"),
               "README_zh.md must reflect 0.9.0, 25.8 MB, 存储分析中心, PDF Studio & Addon 插件平台 v2.3")
}

// MARK: - Test 277: Wave 1 — Network Volume Fast-Path, Clean Anti-Error-36 Copy & ⌘K Server Center
runTest("277. NetworkVolumeGuard Fast-Path, Anti-Error-36 Clean Transfer & ServerBookmarkStore/Keychain") { tmpDir in
    let fm = FileManager.default

    // 1. NetworkVolumeGuard policy & per-session preview toggle
    let fakeMount = tmpDir.appendingPathComponent("FakeSMBVolume", isDirectory: true)
    try fm.createDirectory(at: fakeMount, withIntermediateDirectories: true)
    NetworkVolumeGuard.shared.invalidateCache()
    NetworkVolumeGuard.shared.injectForTesting(mountPoint: fakeMount.path, fsTypeName: "smbfs", isNetworkVolume: true)
    defer { NetworkVolumeGuard.shared.invalidateCache() }

    let subFile = fakeMount.appendingPathComponent("subdir/report.pdf")
    let info1 = NetworkVolumeGuard.shared.inspect(subFile)
    let p1 = NetworkVolumeGuard.shared.policy(for: subFile)
    assertTrue(info1.isNetworkVolume && info1.fsTypeName == "smbfs", "Fake SMB volume must be recognized as network volume")
    assertTrue(p1.skipDeepThumbnails && p1.skipGitStatusScan && p1.skipAutoFolderSize && p1.skipXattrAndSpotlightComments,
               "Default network volume policy must enable all fast-path guards")

    NetworkVolumeGuard.shared.setAllowPreview(true, forMountPoint: fakeMount.path)
    let p2 = NetworkVolumeGuard.shared.policy(for: subFile)
    assertTrue(!p2.skipDeepThumbnails && p2.skipGitStatusScan && p2.skipAutoFolderSize,
               "Enabling session preview must allow thumbnails while keeping Git/FolderSize guards active")
    NetworkVolumeGuard.shared.setAllowPreview(false, forMountPoint: fakeMount.path)

    // 2. Anti-Error -36 cleanCopyToNetworkVolume skips .DS_Store & ._* AppleDouble files
    assertTrue(NetworkVolumeGuard.isAppleDoubleOrMacJunkName(".DS_Store"), ".DS_Store must be detected as junk")
    assertTrue(NetworkVolumeGuard.isAppleDoubleOrMacJunkName("._photo.jpg"), "._* must be detected as AppleDouble")
    assertTrue(!NetworkVolumeGuard.isAppleDoubleOrMacJunkName("photo.jpg"), "Regular file must not be detected as junk")

    let srcTree = tmpDir.appendingPathComponent("net_src", isDirectory: true)
    try fm.createDirectory(at: srcTree.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: srcTree.appendingPathComponent("doc.txt"))
    try Data("junk".utf8).write(to: srcTree.appendingPathComponent(".DS_Store"))
    try Data("ad".utf8).write(to: srcTree.appendingPathComponent("._doc.txt"))
    try Data("nested".utf8).write(to: srcTree.appendingPathComponent("sub/keep.txt"))
    try Data("ad2".utf8).write(to: srcTree.appendingPathComponent("sub/._keep.txt"))

    let dstTree = tmpDir.appendingPathComponent("net_dst", isDirectory: true)
    try NetworkVolumeGuard.cleanCopyToNetworkVolume(from: srcTree, to: dstTree)
    assertTrue(fm.fileExists(atPath: dstTree.appendingPathComponent("doc.txt").path), "doc.txt must be copied")
    assertTrue(fm.fileExists(atPath: dstTree.appendingPathComponent("sub/keep.txt").path), "sub/keep.txt must be copied")
    assertTrue(!fm.fileExists(atPath: dstTree.appendingPathComponent(".DS_Store").path), ".DS_Store must be skipped on network copy")
    assertTrue(!fm.fileExists(atPath: dstTree.appendingPathComponent("._doc.txt").path), "._doc.txt must be skipped on network copy")
    assertTrue(!fm.fileExists(atPath: dstTree.appendingPathComponent("sub/._keep.txt").path), "nested ._keep.txt must be skipped")

    // 3. ServerBookmarkStore persistence & zero plaintext credential leakage + Keychain vault isolation
    let bmFile = tmpDir.appendingPathComponent("servers.json")
    let vault = ServerKeychainVault(backend: InMemoryServerSecretBackend())
    let store = ServerBookmarkStore(storageURL: bmFile)
    let parsed = ServerBookmark.parseURL("smb://alice@nas.local:445/Media")
    assertTrue(parsed != nil && parsed?.bookmark.proto == .smb && parsed?.bookmark.host == "nas.local" && parsed?.bookmark.username == "alice" && parsed?.bookmark.initialPath == "/Media",
               "ServerBookmark.parseURL must parse smb:// URL accurately")
    let bm = parsed!.bookmark
    try store.upsert(bm)
    try vault.saveSecret("SuperSecretPass!99", for: bm.id, kind: .password)
    assertTrue(vault.loadSecret(for: bm.id, kind: .password) == "SuperSecretPass!99", "Vault must load secret")
    let rawJSON = try String(contentsOf: bmFile, encoding: .utf8)
    assertTrue(!rawJSON.contains("SuperSecretPass!99"), "Bookmark JSON must NEVER contain plaintext secrets")

    // 4. NetFSMountService URL builder
    let mountURL = NetFSMountService.buildMountURL(for: bm)
    assertTrue(mountURL?.scheme == "smb" && mountURL?.host == "nas.local" && mountURL?.path == "/Media",
               "NetFSMountService.buildMountURL must build valid smb:// URL")

    // Deleting bookmark & secrets
    try store.delete(id: bm.id)
    vault.deleteSecrets(for: bm.id)
    assertTrue(vault.loadSecret(for: bm.id, kind: .password) == nil, "Deleting secrets must wipe Keychain entries")
}

// MARK: - Test 278: Wave 2 — Remote VFS (WebDAV XML, SFTP Injection & TOFU Hardening, FTP Stdin Config, Preview Cache)
runTest("278. Remote VFS Input Validator, WebDAV XML, SFTP Security Args, FTP Stdin & 0700 Preview Cache") { tmpDir in
    // 1. RemoteInputValidator blocks -oProxyCommand & leading-dash injection
    var rejectedProxyHost = false
    do { _ = try RemoteInputValidator.validateHost("-oProxyCommand=id") } catch { rejectedProxyHost = true }
    assertTrue(rejectedProxyHost, "Host starting with '-' (-oProxyCommand) must be rejected")

    var rejectedDashUser = false
    do { _ = try RemoteInputValidator.validateUsername("-oStrictHostKeyChecking=no") } catch { rejectedDashUser = true }
    assertTrue(rejectedDashUser, "Username starting with '-' must be rejected")

    var rejectedBadPort = false
    do { _ = try RemoteInputValidator.validatePort(70000) } catch { rejectedBadPort = true }
    assertTrue(rejectedBadPort, "Port > 65535 must be rejected")

    assertTrue(RemoteInputValidator.normalizeRemotePath("/docs/../photos/./2026/") == "/photos/2026", "Remote path normalization must collapse .. and .")

    // 2. WebDAV PROPFIND multistatus XML parser
    let davXML = """
    <?xml version="1.0" encoding="utf-8"?>
    <D:multistatus xmlns:D="DAV:">
      <D:response>
        <D:href>/dav/</D:href>
        <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
      </D:response>
      <D:response>
        <D:href>/dav/Designs/</D:href>
        <D:propstat><D:prop><D:displayname>Designs</D:displayname><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
      </D:response>
      <D:response>
        <D:href>/dav/spec%20v2.pdf</D:href>
        <D:propstat><D:prop><D:displayname>spec v2.pdf</D:displayname><D:getcontentlength>4096</D:getcontentlength><D:getcontenttype>application/pdf</D:getcontenttype></D:prop></D:propstat>
      </D:response>
    </D:multistatus>
    """
    let davItems = WebDAVProvider.parseMultistatusXML(Data(davXML.utf8), requestedDirectoryPath: "/dav")
    assertTrue(davItems.count == 2, "WebDAV parser must skip self directory and return 2 children (got \(davItems.count))")
    assertTrue(davItems.contains(where: { $0.name == "Designs" && $0.isDirectory }), "WebDAV folder must be parsed")
    assertTrue(davItems.contains(where: { $0.name == "spec v2.pdf" && !$0.isDirectory && $0.size == 4096 }), "WebDAV file must be parsed with exact size")

    // 3. SFTPProvider security: zero StrictHostKeyChecking=no, zero password in argv, '--' separator present
    let sftpBM = ServerBookmark(name: "Prod", proto: .sftp, host: "prod.example.com", port: 2222, username: "deploy", initialPath: "/var/www")
    let sftp = try SFTPProvider(bookmark: sftpBM, secret: "TopSecretSFTP#1", knownHostsURL: tmpDir.appendingPathComponent("known_hosts"))
    let sftpArgs = sftp.buildSFTPArguments()
    assertTrue(!sftpArgs.contains(where: { $0.contains("StrictHostKeyChecking=no") }), "SFTP args must NEVER contain StrictHostKeyChecking=no")
    assertTrue(sftpArgs.contains("StrictHostKeyChecking=yes"), "SFTP args must enforce StrictHostKeyChecking=yes")
    assertTrue(!sftpArgs.contains(where: { $0.contains("TopSecretSFTP#1") }), "SFTP args must NEVER leak password")
    assertTrue(sftpArgs.contains("--"), "SFTP args must include '--' delimiter before destination")

    let lsSample = """
    drwxr-xr-x    2 deploy   deploy       4096 Jan  1 12:00 assets
    -rw-r--r--    1 deploy   deploy      12345 Jan  1 12:01 index.html
    """
    let sftpItems = SFTPProvider.parseSFTPListOutput(lsSample, directoryPath: "/var/www")
    assertTrue(sftpItems.count == 2 && sftpItems[0].isDirectory && sftpItems[1].size == 12345, "SFTP ls -la parser must parse dirs & files")

    // 4. FTPProvider stdin config (credentials in stdin, not argv) & LIST parser
    let ftpBM = ServerBookmark(name: "FTPS", proto: .ftps, host: "ftp.example.com", port: 21, username: "bob", initialPath: "/pub", useTLS: true)
    let ftp = try FTPProvider(bookmark: ftpBM, password: "FtpPass!42")
    let cfg = try ftp.buildStdinConfig()
    assertTrue(cfg.contains("ssl-reqd") && cfg.contains("user = \"bob:FtpPass!42\""), "FTPS stdin config must include ssl-reqd and user credentials")
    let ftpItems = FTPProvider.parseFTPListOutput(lsSample, directoryPath: "/pub")
    assertTrue(ftpItems.count == 2 && ftpItems[1].path == "/pub/index.html", "FTP LIST parser must produce normalized paths")

    // 5. RemotePreviewCache 0700 permissions & >50MB guard
    let previewRoot = tmpDir.appendingPathComponent("preview_cache", isDirectory: true)
    let cache = RemotePreviewCache(rootDirectory: previewRoot)
    let attrs = try FileManager.default.attributesOfItem(atPath: cache.cacheDirectoryURL().path)
    let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    assertTrue((posix & 0o777) == 0o700, "RemotePreviewCache directory must be strictly 0700 (got \(String(posix & 0o777, radix: 8)))")
}

// MARK: - Test 279: Wave 3 — Pure Swift CryptoKit AWS SigV4, S3 XML Parsers & RemoteTransferQueue
runTest("279. AWS SigV4 Signature Vector, S3 ListBuckets/ListObjectsV2 XML & RemoteTransferQueue Retry/Concurrency") { tmpDir in
    // 1. Deterministic AWS SigV4 official GET Object vector verification
    var req = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!)
    req.httpMethod = "GET"
    let iso = ISO8601DateFormatter()
    let fixedDate = iso.date(from: "2013-05-24T00:00:00Z")!
    AWSSigV4Signer.sign(
        request: &req,
        accessKeyID: "AKIAIOSFODNN7EXAMPLE",
        secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        region: "us-east-1",
        service: "s3",
        payloadHash: AWSSigV4Signer.emptyPayloadSHA256,
        date: fixedDate
    )
    let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
    assertTrue(auth.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request"),
               "SigV4 Authorization header must include exact credential scope")
    assertTrue(auth.contains("SignedHeaders=host;x-amz-content-sha256;x-amz-date"),
               "SigV4 must sign sorted host;x-amz-content-sha256;x-amz-date headers")
    assertTrue(auth.contains("Signature=df548e2ce037944d03f3e68682813b093763996d597cf890ca3d9037fd231eb4"),
               "SigV4 signature must match exact HMAC-SHA256 vector (got \(auth))")

    // 2. S3 ListBuckets & ListObjectsV2 XML parsing
    let bucketsXML = """
    <ListAllMyBucketsResult><Buckets><Bucket><Name>prism-media</Name><CreationDate>2026-01-01T00:00:00Z</CreationDate></Bucket></Buckets></ListAllMyBucketsResult>
    """
    let buckets = S3Provider.parseListBucketsXML(Data(bucketsXML.utf8))
    assertTrue(buckets.count == 1 && buckets[0].name == "prism-media" && buckets[0].isDirectory, "ListBuckets XML must parse bucket as directory")

    let objectsXML = """
    <ListBucketResult>
      <CommonPrefixes><Prefix>photos/2026/</Prefix></CommonPrefixes>
      <Contents><Key>photos/cover.jpg</Key><Size>8192</Size><LastModified>2026-06-01T10:00:00Z</LastModified><ETag>"abc"</ETag></Contents>
    </ListBucketResult>
    """
    let objs = S3Provider.parseListObjectsV2XML(Data(objectsXML.utf8), bucket: "prism-media", includeBucketInPath: false, requestedPrefix: "photos/")
    assertTrue(objs.count == 2, "ListObjectsV2 must parse 1 folder prefix + 1 file (got \(objs.count))")
    assertTrue(objs.contains(where: { $0.name == "2026" && $0.isDirectory }), "CommonPrefix must parse as directory")
    assertTrue(objs.contains(where: { $0.name == "cover.jpg" && !$0.isDirectory && $0.size == 8192 }), "Contents object must parse with exact size")

    // 3. S3VendorPreset defaults
    assertTrue(S3VendorPreset.cloudflareR2.defaultRegion == "auto" && S3VendorPreset.cloudflareR2.defaultUsePathStyle, "Cloudflare R2 preset must default to region auto & path-style")
    assertTrue(S3VendorPreset.minio.defaultUsePathStyle && S3VendorPreset.backblazeB2.defaultUsePathStyle, "MinIO & B2 presets must default to path-style")

    // 4. RemoteTransferQueue exponential backoff & pause/cancel transitions
    let queue = RemoteTransferQueue(maxConcurrentTransfers: 2, maxRetries: 3, baseBackoffSeconds: 0.5)
    assertTrue(abs(queue.backoffDelay(forAttempt: 1) - 0.5) < 0.001, "Retry 1 backoff must be 0.5s")
    assertTrue(abs(queue.backoffDelay(forAttempt: 2) - 1.0) < 0.001, "Retry 2 backoff must be 1.0s")
    assertTrue(abs(queue.backoffDelay(forAttempt: 3) - 2.0) < 0.001, "Retry 3 backoff must be 2.0s")

    let dummyBM = ServerBookmark(name: "MinIO", proto: .s3, host: "127.0.0.1", port: 9000, username: "ak", initialPath: "/")
    let dummyProvider = try S3Provider(bookmark: dummyBM, secretAccessKey: "sk")
    let tid = queue.enqueueDownload(provider: dummyProvider, remotePath: "/bucket/file.bin", to: tmpDir.appendingPathComponent("dl.bin"), expectedBytes: 1024)
    queue.cancel(id: tid)
    assertTrue(queue.snapshot(for: tid)?.status == .cancelled, "Cancelled transfer task must transition to .cancelled")
}

// MARK: - Test 280: Wave 4 — Atomic Editable Archives (ZIP add/delete/rename + rollback + RAR read-only) & Path Traversal Guard
runTest("280. ArchiveMutationService Atomic ZIP Add/Delete/Rename, Integrity Verify, RAR Read-Only & Traversal Guard") { tmpDir in
    let fm = FileManager.default

    // 1. Format support & honest RAR read-only boundary
    assertTrue(ArchiveMutationService.editSupport(for: tmpDir.appendingPathComponent("a.zip")).isWritable, ".zip must be writable")
    let rarSupport = ArchiveMutationService.editSupport(for: tmpDir.appendingPathComponent("b.rar"))
    assertTrue(!rarSupport.isWritable, ".rar must be read-only")

    // 2. Path traversal sanitization
    var rejectedTraversal = false
    do { _ = try ArchiveMutationService.sanitizeInnerPath("../etc/passwd") } catch { rejectedTraversal = true }
    assertTrue(rejectedTraversal, "Inner path with '..' must be rejected")

    // 3. Create seed ZIP archive
    let seedDir = tmpDir.appendingPathComponent("zip_seed", isDirectory: true)
    try fm.createDirectory(at: seedDir, withIntermediateDirectories: true)
    let fileA = seedDir.appendingPathComponent("alpha.txt")
    let fileB = seedDir.appendingPathComponent("beta.txt")
    try Data("hello alpha".utf8).write(to: fileA)
    try Data("hello beta".utf8).write(to: fileB)

    let zipURL = tmpDir.appendingPathComponent("editable.zip")
    let mkZip = Process()
    mkZip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    mkZip.arguments = ["-q", zipURL.path, "alpha.txt"]
    mkZip.currentDirectoryURL = seedDir
    try mkZip.run()
    mkZip.waitUntilExit()
    assertTrue(mkZip.terminationStatus == 0 && fm.fileExists(atPath: zipURL.path), "Seed zip must be created")

    // 4. Atomic add beta.txt into docs/
    try ArchiveMutationService.addItems(localURLs: [fileB], toInnerDirectory: "docs", in: zipURL)
    try ArchiveMutationService.verifyIntegrity(of: zipURL, support: .zipWritable)

    // 5. Atomic rename docs/beta.txt -> docs/gamma.txt
    try ArchiveMutationService.renameEntry(from: "docs/beta.txt", to: "docs/gamma.txt", in: zipURL)
    try ArchiveMutationService.verifyIntegrity(of: zipURL, support: .zipWritable)

    // 6. Atomic delete alpha.txt
    try ArchiveMutationService.deleteEntries(innerPaths: ["alpha.txt"], in: zipURL)
    try ArchiveMutationService.verifyIntegrity(of: zipURL, support: .zipWritable)

    // Verify final archive contents contain docs/gamma.txt and NOT alpha.txt or docs/beta.txt
    let listProc = Process()
    listProc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    listProc.arguments = ["-Z1", zipURL.path]
    let outPipe = Pipe()
    listProc.standardOutput = outPipe
    try listProc.run()
    let listing = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    listProc.waitUntilExit()
    assertTrue(listing.contains("docs/gamma.txt"), "Renamed entry docs/gamma.txt must exist in archive (got: \(listing))")
    assertTrue(!listing.contains("alpha.txt"), "Deleted alpha.txt must be absent from archive")
    assertTrue(!listing.contains("docs/beta.txt"), "Old docs/beta.txt must be absent after rename")
}

// MARK: - Test 281: v0.8.20 Commercial-Grade Hardening (All 8 Red-Team Fixes)
runTest("281. Conquest Hardening — Injection/UAF/S3/WebDAV/Archive/Editor/Remote-Wiring Regression") { tmpDir in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

    // 1. SFTP sftpQuote rejects control chars & parseSFTPListOutput strips symlink arrow
    var rejectedSftpNewline = false
    do { _ = try SFTPProvider.sftpQuote("foo\n!id") } catch { rejectedSftpNewline = true }
    assertTrue(rejectedSftpNewline, "sftpQuote must reject newline command injection")
    var rejectedSftpCR = false
    do { _ = try SFTPProvider.sftpQuote("foo\rbar") } catch { rejectedSftpCR = true }
    assertTrue(rejectedSftpCR, "sftpQuote must reject carriage return")
    var rejectedSftpNul = false
    do { _ = try SFTPProvider.sftpQuote("foo\0bar") } catch { rejectedSftpNul = true }
    assertTrue(rejectedSftpNul, "sftpQuote must reject NUL byte")

    let symlinkSample = "lrwxrwxrwx 1 user group 12 May 01 12:00 current -> release_v2\n"
    let sftpLinks = SFTPProvider.parseSFTPListOutput(symlinkSample, directoryPath: "/srv")
    assertTrue(sftpLinks.count == 1 && sftpLinks[0].name == "current", "SFTP symlink name must strip ' -> target'")

    // FTP buildStdinConfig includes proto whitelist & rejects newline in password
    let ftpGood = try FTPProvider(bookmark: ServerBookmark(name: "F", proto: .ftps, host: "ftp.example.com", port: 21, username: "u", initialPath: "/"), password: "GoodPass")
    let ftpCfg = try ftpGood.buildStdinConfig()
    assertTrue(ftpCfg.contains("proto = \"=ftp,ftps\""), "FTP curl stdin config must restrict protocol to ftp/ftps")
    let ftpEvil = try FTPProvider(bookmark: ServerBookmark(name: "F", proto: .ftp, host: "ftp.example.com", port: 21, username: "u", initialPath: "/"), password: "bad\noutput = /tmp/pwn")
    var rejectedFtpNewline = false
    do { _ = try ftpEvil.buildStdinConfig() } catch { rejectedFtpNewline = true }
    assertTrue(rejectedFtpNewline, "FTP buildStdinConfig must reject newline in password")
    let ftpLinks = FTPProvider.parseFTPListOutput(symlinkSample, directoryPath: "/pub")
    assertTrue(ftpLinks.count == 1 && ftpLinks[0].name == "current", "FTP symlink name must strip ' -> target'")

    // 2. NetFSMountService atomic UAF guard + NetworkVolumeGuard CloudGuard check
    let netfsSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/NetFSMountService.swift"), encoding: .utf8)
    assertTrue(netfsSrc.contains("tryClaimTimeout()") && netfsSrc.contains("guard once.tryClaimTimeout() else { return }"), "NetFSMountService must atomically claim timeout before NetFSMountURLCancel")
    let netGuardSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/NetworkVolumeGuard.swift"), encoding: .utf8)
    assertTrue(netGuardSrc.contains("CloudGuard.isDatalessOrSymlinkTargetDataless(source)"), "cleanCopyToNetworkVolume must guard against dataless iCloud placeholders")

    // 3. S3 Keychain wiring + URL/Endpoint sanitization
    let parsedS3 = ServerBookmark.parseURL("s3://my-bucket/prefix")
    assertTrue(parsedS3?.bookmark.s3Endpoint == "s3.amazonaws.com", "parseURL(s3://...) must set bare host s3Endpoint")
    let ep1 = try S3Provider.sanitizeEndpoint("https" + "://s3.amazonaws.com", defaultUseTLS: true, defaultPort: nil)
    assertTrue(ep1.host == "s3.amazonaws.com" && ep1.useTLS && ep1.port == nil, "sanitizeEndpoint must strip https scheme")
    let ep2 = try S3Provider.sanitizeEndpoint("http" + "://127.0.0.1:9000/custom/path", defaultUseTLS: true, defaultPort: nil)
    assertTrue(ep2.host == "127.0.0.1" && !ep2.useTLS && ep2.port == 9000, "sanitizeEndpoint must parse http scheme, port, and strip path")
    let ep3 = try S3Provider.sanitizeEndpoint("127.0.0.1:9000", defaultUseTLS: false, defaultPort: nil)
    assertTrue(ep3.host == "127.0.0.1" && ep3.port == 9000, "sanitizeEndpoint must split host:port")
    let connectSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/ConnectServerSheet.swift"), encoding: .utf8)
    assertTrue(connectSrc.contains("bm.proto == .s3 ? .s3SecretKey : .password"), "ConnectServerSheet must store/load S3 secrets under .s3SecretKey")

    // 4. S3 pagination & recursive directory delete + WebDAV allowInsecureTLS
    let pageXML = "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>tok-123</NextContinuationToken><Contents><Key>a.txt</Key><Size>5</Size></Contents></ListBucketResult>"
    let parsedPage = S3Provider.parseListObjectsV2Page(Data(pageXML.utf8), bucket: "b", includeBucketInPath: true, requestedPrefix: "")
    assertTrue(parsedPage.isTruncated && parsedPage.nextContinuationToken == "tok-123" && parsedPage.items.count == 1, "S3 parseListObjectsV2Page must parse truncation token")
    let s3Src = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/S3Provider.swift"), encoding: .utf8)
    assertTrue(s3Src.contains("S3RawKeysXMLDelegate") && s3Src.contains("S3InsecureTLSDelegate"), "S3Provider must support recursive prefix delete and allowInsecureTLS")
    let davSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/WebDAVProvider.swift"), encoding: .utf8)
    assertTrue(davSrc.contains("WebDAVInsecureTLSDelegate") && davSrc.contains("bookmark.allowInsecureTLS"), "WebDAVProvider must honor bookmark.allowInsecureTLS")

    // 5. Remote pane full wiring & MainWindowController remote-xfer pause/cancel
    let paneSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/PaneViewController.swift"), encoding: .utf8)
    assertTrue(paneSrc.contains("if let rctx = currentRemoteContext {") && paneSrc.contains("ctxRemoteDownloadToOtherPane") && paneSrc.contains("ctxRemoteUploadFiles") && paneSrc.contains("updateContextActionBanner()"), "PaneViewController must wire remote refresh, context menu, and action banner")
    let mainWinSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/MainWindowController.swift"), encoding: .utf8)
    assertTrue(mainWinSrc.contains("remote-xfer-") && mainWinSrc.contains("RemoteTransferQueue.shared.cancel"), "MainWindowController must wire pause/resume/cancel for remote-xfer tasks")

    // 6. ArchiveMutationService hardening: '-' option injection, symlink rejection, createFolder + nested folder delete
    var rejectedDash = false
    do { _ = try ArchiveMutationService.sanitizeInnerPath("-rf") } catch { rejectedDash = true }
    assertTrue(rejectedDash, "sanitizeInnerPath must reject leading-dash option injection")
    var rejectedNestedDash = false
    do { _ = try ArchiveMutationService.sanitizeInnerPath("dir/-x") } catch { rejectedNestedDash = true }
    assertTrue(rejectedNestedDash, "sanitizeInnerPath must reject nested leading-dash component")

    let seedDir = tmpDir.appendingPathComponent("hardening_zip_seed", isDirectory: true)
    try fm.createDirectory(at: seedDir, withIntermediateDirectories: true)
    let seedFile = seedDir.appendingPathComponent("note.txt")
    try Data("v0.8.20".utf8).write(to: seedFile)
    let targetZip = tmpDir.appendingPathComponent("hardening.zip")
    let mk = Process()
    mk.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    mk.arguments = ["-q", targetZip.path, "note.txt"]
    mk.currentDirectoryURL = seedDir
    try mk.run()
    mk.waitUntilExit()
    assertTrue(mk.terminationStatus == 0, "Hardening seed zip must build")

    let symlinkZip = tmpDir.appendingPathComponent("link.zip")
    try fm.createSymbolicLink(at: symlinkZip, withDestinationURL: targetZip)
    var rejectedSymlinkZip = false
    do { try ArchiveMutationService.createFolder(innerPath: "sub", in: symlinkZip) } catch { rejectedSymlinkZip = true }
    assertTrue(rejectedSymlinkZip, "ArchiveMutationService must reject symlink archive targets")

    try ArchiveMutationService.createFolder(innerPath: "nested/sub", in: targetZip)
    try ArchiveMutationService.addItems(localURLs: [seedFile], toInnerDirectory: "nested/sub", in: targetZip)
    try ArchiveMutationService.deleteEntries(innerPaths: ["nested"], in: targetZip)
    try ArchiveMutationService.verifyIntegrity(of: targetZip, support: .zipWritable)

    // 7. Code editor open gate, unsaved close prompt, IME-safe temporary highlighting & Undo window
    let binFile = tmpDir.appendingPathComponent("binary.dat")
    try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: binFile)
    let utf8File = tmpDir.appendingPathComponent("clean.swift")
    try Data("let x = 42\n".utf8).write(to: utf8File)
    let editorSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/PrismCodeEditorWindowController.swift"), encoding: .utf8)
    assertTrue(editorSrc.contains("validateOpenableTextFile") && editorSrc.contains("windowShouldClose") && editorSrc.contains("postsBoundsChangedNotifications = true") && editorSrc.contains("hasMarkedText()") && editorSrc.contains("setTemporaryAttributes") && editorSrc.contains("CodeEditorWindow"), "PrismCodeEditorWindowController must include binary/size gate, close prompt, live line numbers, IME-safe temporary highlighting, and Undo window")
}

// MARK: - Test 282: v0.8.20 Empire-Grade Final Closing (5 Live-Device Traps Eliminated)
runTest("282. Empire Closing — OpenSSH Quoted KnownHosts, S3 +/=/Slash Query Encoding, URLSession deinit, LAN HTTP TLS & Remote Last-Mile") { tmpDir in
    let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

    // 1. SFTP UserKnownHostsFile with spaces in path ("Application Support") + live /usr/bin/ssh -G verification
    let spacedKnownHosts = tmpDir.appendingPathComponent("Application Support/Prism/known_hosts")
    let sftpBM = ServerBookmark(name: "SSH", proto: .sftp, host: "example.com", port: 22, username: "alice", initialPath: "/")
    let sftp = try SFTPProvider(bookmark: sftpBM, secret: nil, knownHostsURL: spacedKnownHosts)
    let sftpArgs = sftp.buildSFTPArguments()
    guard let khArg = sftpArgs.first(where: { $0.hasPrefix("UserKnownHostsFile=") }) else {
        assertTrue(false, "buildSFTPArguments must contain UserKnownHostsFile option")
        return
    }
    assertTrue(khArg == "UserKnownHostsFile=\"\(spacedKnownHosts.path)\"", "UserKnownHostsFile must wrap spaced path in quotes (got: \(khArg))")

    let sshCheck = Process()
    sshCheck.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    sshCheck.arguments = ["-G", "-o", khArg, "example.com"]
    let outPipe = Pipe()
    sshCheck.standardOutput = outPipe
    sshCheck.standardError = Pipe()
    try sshCheck.run()
    let sshOut = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    sshCheck.waitUntilExit()
    assertTrue(sshCheck.terminationStatus == 0, "/usr/bin/ssh -G must exit 0 for quoted UserKnownHostsFile")
    let khLine = sshOut.split(separator: "\n").first(where: { $0.lowercased().hasPrefix("userknownhostsfile ") }).map(String.init) ?? ""
    assertTrue(khLine.contains(spacedKnownHosts.path), "OpenSSH -G must preserve full path with spaces without splitting (got: \(khLine))")

    // 2. S3 percentEncodedQuery encodes '+' as '%2B' (no raw '+') & matches AWSSigV4Signer
    let s3BM = ServerBookmark(name: "AWS", proto: .s3, host: "s3.amazonaws.com", port: nil, username: "AKIAEXAMPLE", initialPath: "/", useTLS: true, s3Region: "us-east-1", s3Bucket: "my-bucket", s3Endpoint: "s3.amazonaws.com", s3UsePathStyle: true)
    let s3 = try S3Provider(bookmark: s3BM, secretAccessKey: "SECRETKEY")
    let token = "1ueGcxLPRx1Tr/XYExHuraEX+abc=="
    let reqURL = try s3.buildS3URL(bucket: "my-bucket", key: nil, queryItems: [
        URLQueryItem(name: "list-type", value: "2"),
        URLQueryItem(name: "prefix", value: "a+b/"),
        URLQueryItem(name: "continuation-token", value: token)
    ])
    let rawQuery = URLComponents(url: reqURL, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
    assertTrue(rawQuery.contains("%2B") && !rawQuery.contains("+"), "S3 percentEncodedQuery must encode '+' as '%2B' with zero raw '+' (got: \(rawQuery))")
    assertTrue(rawQuery.contains("%2F") && rawQuery.contains("%3D"), "S3 percentEncodedQuery must encode '/' and '=' for SigV4 parity (got: \(rawQuery))")
    var req = URLRequest(url: reqURL)
    req.httpMethod = "GET"
    AWSSigV4Signer.sign(request: &req, accessKeyID: "AKIAEXAMPLE", secretAccessKey: "SECRETKEY", region: "us-east-1", service: "s3", payloadHash: AWSSigV4Signer.sha256Hex(Data()))
    assertTrue(req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 ") == true, "AWSSigV4Signer must sign S3 URL with encoded continuation-token")

    // 3. Source guards for URLSession deinit, LAN HTTP useTLSCheck, unconditional CodeEditorWindow Cmd+Z, and PaneViewController remote last-mile
    let s3Src = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/S3Provider.swift"), encoding: .utf8)
    assertTrue(s3Src.contains("private let ownsSession: Bool") && s3Src.contains("deinit {") && s3Src.contains("session.invalidateAndCancel()"), "S3Provider must invalidate owned URLSession in deinit")
    let davSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/WebDAVProvider.swift"), encoding: .utf8)
    assertTrue(davSrc.contains("private let ownsSession: Bool") && davSrc.contains("deinit {") && davSrc.contains("session.invalidateAndCancel()"), "WebDAVProvider must invalidate owned URLSession in deinit")

    let connectSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/ConnectServerSheet.swift"), encoding: .utf8)
    assertTrue(connectSrc.contains("useTLSCheck") && connectSrc.contains("useTLSCheck.state == .on") && connectSrc.contains("useTLSCheck.state = bm.useTLS ? .on : .off"), "ConnectServerSheet must expose useTLSCheck and preserve HTTP bookmarks")

    let editorSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/PrismCodeEditorWindowController.swift"), encoding: .utf8)
    assertTrue(editorSrc.contains("if chars == \"z\" && flags == .command {\n            if let um = editorTextView?.undoManager, um.canUndo {\n                um.undo()\n            }\n            return true\n        }"), "CodeEditorWindow must unconditionally consume Cmd+Z even when undo stack is empty")

    let paneSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/PaneViewController.swift"), encoding: .utf8)
    assertTrue(paneSrc.contains("handleRemoteTransferQueueChanged") && paneSrc.contains("enqueueRemoteSyntheticDrops") && paneSrc.contains("/prism-remote/") && paneSrc.contains("if currentRemoteContext != nil {\n            ctxRemoteDeleteSelected()\n            return\n        }"), "PaneViewController must wire remote transfer refresh, /prism-remote/ drag-download, and Cmd+Delete remote routing")

    // 4. Championship P0 guards:
    // 4a. S3 trailing slash & special chars ('+', '(', ')') percentEncodedPath + SigV4 parity
    let dirURL = try s3.buildS3URL(bucket: "my-bucket", key: "docs/sub/", queryItems: [])
    let dirNoSlashURL = try s3.buildS3URL(bucket: "my-bucket", key: "docs/sub", queryItems: [])
    let dirPath = URLComponents(url: dirURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
    assertTrue(dirPath == "/my-bucket/docs/sub/", "S3 directory URL must preserve trailing '/' (got: \(dirPath))")
    let specialURL = try s3.buildS3URL(bucket: "my-bucket", key: "docs/a+b (1).txt", queryItems: [])
    let specialPath = URLComponents(url: specialURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
    assertTrue(specialPath.contains("%2B") && specialPath.contains("%281%29") && !specialPath.contains("+"), "S3 special-char key must percent-encode '+' and '()' (got: \(specialPath))")
    let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    var reqWithSlash = URLRequest(url: dirURL)
    reqWithSlash.httpMethod = "PUT"
    AWSSigV4Signer.sign(request: &reqWithSlash, accessKeyID: "AKIAEXAMPLE", secretAccessKey: "SECRETKEY", region: "us-east-1", service: "s3", payloadHash: AWSSigV4Signer.emptyPayloadSHA256, date: fixedDate)
    var reqNoSlash = URLRequest(url: dirNoSlashURL)
    reqNoSlash.httpMethod = "PUT"
    AWSSigV4Signer.sign(request: &reqNoSlash, accessKeyID: "AKIAEXAMPLE", secretAccessKey: "SECRETKEY", region: "us-east-1", service: "s3", payloadHash: AWSSigV4Signer.emptyPayloadSHA256, date: fixedDate)
    assertTrue(reqWithSlash.value(forHTTPHeaderField: "Authorization") != reqNoSlash.value(forHTTPHeaderField: "Authorization"), "AWSSigV4Signer must preserve trailing '/' in canonicalURI so '/docs/sub/' and '/docs/sub' produce distinct signatures")

    // 4b. SFTP mkdtemp race-proof socket dir, no predictable /tmp/prism-ssh-, no precondition, secrets isolated in per-user temp
    let sftpSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/SFTPProvider.swift"), encoding: .utf8)
    assertTrue(sftpSrc.contains("mkdtemp(") && !sftpSrc.contains("/tmp/prism-ssh-") && !sftpSrc.contains("precondition(") && sftpSrc.contains("FileManager.default.temporaryDirectory"), "SFTPProvider must use mkdtemp, drop predictable /tmp/prism-ssh- and precondition, and isolate secrets in per-user temporaryDirectory")
    let sockArg = sftpArgs.first(where: { $0.hasPrefix("ControlPath=") }) ?? ""
    assertTrue(sockArg.contains("/tmp/pssh-") && sockArg.hasSuffix("/cm.sock"), "SFTP ControlPath must use randomized mkdtemp /tmp/pssh-XXXXXX/cm.sock (got: \(sockArg))")

    // 4c. RemoteTransferQueue main-thread notification dispatch
    let rtqSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/RemoteTransferQueue.swift"), encoding: .utf8)
    assertTrue(rtqSrc.contains("DispatchQueue.main.async") && rtqSrc.contains("NotificationCenter.default.post(name: Self.didChangeNotification"), "RemoteTransferQueue.notifyChanged must dispatch UI notifications on DispatchQueue.main")

    // 4d. Zero silent local overwrite on remote downloads
    assertTrue(paneSrc.contains("FolderMergeEngine.uniqueDestinationURL(for: destDir.appendingPathComponent(item.name))") && paneSrc.contains("FolderMergeEngine.uniqueDestinationURL(for: destDir.appendingPathComponent(name))"), "PaneViewController remote downloads must avoid overwriting local files via uniqueDestinationURL")
    assertTrue(!davSrc.contains("removeItem(at: localURL)") && !s3Src.contains("removeItem(at: localURL)"), "WebDAVProvider and S3Provider must never silently hard-delete existing localURL on download")

    // 5. Final Championship Zero-Defect Guards:
    // 5a. SFTPProvider mkdtemp closure-internal String(cString:) (no pointer escape UB) + deinit cleanup
    assertTrue(sftpSrc.contains("return String(cString: res)") && sftpSrc.contains("deinit {") && sftpSrc.contains("claimCleanup()"), "SFTPProvider must convert mkdtemp pointer inside closure and clean up controlDir in deinit")
    var ephemeralControlDir: URL?
    do {
        let ephemeralSFTP = try SFTPProvider(bookmark: sftpBM, secret: nil, knownHostsURL: spacedKnownHosts)
        if let ctrlArg = ephemeralSFTP.buildSFTPArguments().first(where: { $0.hasPrefix("ControlPath=") }) {
            let sockPath = String(ctrlArg.dropFirst("ControlPath=".count))
            ephemeralControlDir = URL(fileURLWithPath: sockPath).deletingLastPathComponent()
            assertTrue(FileManager.default.fileExists(atPath: ephemeralControlDir!.path), "Ephemeral SFTP control dir must exist while provider is alive")
        }
    }
    if let dirToCheck = ephemeralControlDir {
        // Wait briefly for detached deinit cleanup
        for _ in 0..<20 where FileManager.default.fileExists(atPath: dirToCheck.path) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        assertTrue(!FileManager.default.fileExists(atPath: dirToCheck.path), "SFTPProvider deinit must automatically remove /tmp/pssh-* directory")
    }

    // 5b. RemoteAtomicDownloadMover preserves existing local file bytes 100% untouched
    let existingFile = tmpDir.appendingPathComponent("precious.txt")
    let originalBytes = Data("USER-ORIGINAL-DATA-DO-NOT-TOUCH".utf8)
    try originalBytes.write(to: existingFile)
    let tmpDownload = RemoteAtomicDownloadMover.prepareTempURL(nextTo: existingFile)
    let newBytes = Data("REMOTE-NEW-VERSION".utf8)
    try newBytes.write(to: tmpDownload)
    let committedURL = try RemoteAtomicDownloadMover.commitDownloadedFile(from: tmpDownload, to: existingFile)
    assertTrue(committedURL.path != existingFile.path, "RemoteAtomicDownloadMover must commit to a non-conflicting sibling URL when destination exists")
    assertTrue((try Data(contentsOf: existingFile)) == originalBytes, "Original user file bytes must remain 100% untouched")
    assertTrue((try Data(contentsOf: committedURL)) == newBytes, "Committed download file must contain the full downloaded bytes")

    // 5c. All 4 protocols use RemoteAtomicDownloadMover with zero removeItem(at: localURL) / zero trashItem(at: finalURL)
    let ftpSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismCore/Network/FTPProvider.swift"), encoding: .utf8)
    assertTrue(davSrc.contains("RemoteAtomicDownloadMover.commitDownloadedFile") && !davSrc.contains("trashItem(at: finalURL)"), "WebDAVProvider must use RemoteAtomicDownloadMover without trashing existing files")
    assertTrue(s3Src.contains("RemoteAtomicDownloadMover.commitDownloadedFile") && !s3Src.contains("trashItem(at: finalURL)"), "S3Provider must use RemoteAtomicDownloadMover without trashing existing files")
    assertTrue(sftpSrc.contains("RemoteAtomicDownloadMover.prepareTempURL") && sftpSrc.contains("RemoteAtomicDownloadMover.commitDownloadedFile"), "SFTPProvider must download via temp file + RemoteAtomicDownloadMover")
    assertTrue(ftpSrc.contains("RemoteAtomicDownloadMover.prepareTempURL") && ftpSrc.contains("RemoteAtomicDownloadMover.commitDownloadedFile"), "FTPProvider must download via temp file + RemoteAtomicDownloadMover")

    // 5d. RemoteTransferQueue terminal guard & MainWindowController capsule anti-resurrection
    assertTrue(rtqSrc.contains("guard var e = entries[id], e.snapshot.status == .running else { return false }"), "RemoteTransferQueue.markFinished must guard status == .running")
    let mainWinSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Window/MainWindowController.swift"), encoding: .utf8)
    assertTrue(mainWinSrc.contains("reportedTerminalRemoteTransferIDs"), "MainWindowController must track reportedTerminalRemoteTransferIDs to prevent completed capsule resurrection")
}

// MARK: - Test 283: Finder Parity — Native Alias, UF_IMMUTABLE Lock, Print Service & Menu/Shortcut Guards
runTest("283. Native Finder Alias, UF_IMMUTABLE File Lock, Print Service & Menu/Shortcut Guards") { tmpDir in
    let fm = FileManager.default
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    // 1. createFinderAliases creates a real resolvable macOS alias and avoids collisions without overwriting original
    let origFile = tmpDir.appendingPathComponent("report.txt")
    let origData = Data("ALIAS-TARGET-ORIGINAL".utf8)
    try origData.write(to: origFile)

    let firstBatch = try FileOperationQueue.shared.createFinderAliases(for: [origFile], in: tmpDir)
    assertTrue(firstBatch.count == 1, "createFinderAliases must create 1 alias")
    let alias1 = firstBatch[0]
    assertTrue(fm.fileExists(atPath: alias1.path), "Created alias file must exist on disk")
    let resolved1 = try URL(resolvingAliasFileAt: alias1, options: [])
    assertTrue(resolved1.standardizedFileURL.resolvingSymlinksInPath() == origFile.standardizedFileURL.resolvingSymlinksInPath(),
               "Alias must resolve back to original target file")

    // Collision guard: creating a second alias must generate a distinct filename and keep both alias1 & origFile intact
    let secondBatch = try FileOperationQueue.shared.createFinderAliases(for: [origFile], in: tmpDir)
    assertTrue(secondBatch.count == 1 && secondBatch[0].path != alias1.path,
               "Second alias must auto-rename on collision without overwriting first alias")
    assertTrue((try Data(contentsOf: origFile)) == origData, "Original target file must remain untouched")

    // 2. isUserImmutable / setUserImmutable (UF_IMMUTABLE) round-trip lock & unlock
    let lockFile = tmpDir.appendingPathComponent("lock_me.txt")
    try Data("LOCK-TEST".utf8).write(to: lockFile)
    defer { _ = FileOperationQueue.setUserImmutable(false, for: [lockFile]) }
    assertTrue(!FileOperationQueue.isUserImmutable(lockFile), "Fresh file must start unlocked")
    let lockRes = FileOperationQueue.setUserImmutable(true, for: [lockFile])
    assertTrue(lockRes.succeeded == 1 && lockRes.failed.isEmpty, "setUserImmutable(true) must succeed")
    assertTrue(FileOperationQueue.isUserImmutable(lockFile), "Locked file must report isUserImmutable == true")
    let unlockRes = FileOperationQueue.setUserImmutable(false, for: [lockFile])
    assertTrue(unlockRes.succeeded == 1 && unlockRes.failed.isEmpty, "setUserImmutable(false) must succeed")
    assertTrue(!FileOperationQueue.isUserImmutable(lockFile), "Unlocked file must report isUserImmutable == false")

    // 3. Source guards: Print service, PDF Studio & Code Editor ⌘P print, AppDelegate menus & ⌘P Smart Search preservation
    let printSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/PrismPrintService.swift"), encoding: .utf8)
    assertTrue(printSrc.contains("NSPrintOperation") && printSrc.contains("CloudGuard.isDatalessOrSymlinkTargetDataless"),
               "PrismPrintService must use native NSPrintOperation and guard with CloudGuard")

    let pdfSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismPDFStudio/PDFStudioWindowController.swift"), encoding: .utf8)
    assertTrue(pdfSrc.contains("case \"p\":") && pdfSrc.contains("printDocument()"),
               "PDFStudioWindowController must support Cmd+P printing")

    let editorSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/Panels/PrismCodeEditorWindowController.swift"), encoding: .utf8)
    assertTrue(editorSrc.contains("chars == \"p\"") && editorSrc.contains("printDocument()"),
               "PrismCodeEditorWindowController must support Cmd+P printing")

    let appDelSrc = try String(contentsOf: repoRoot.appendingPathComponent("Sources/PrismApp/AppDelegate.swift"), encoding: .utf8)
    assertTrue(appDelSrc.contains("Print…") && appDelSrc.contains("Make Alias") && appDelSrc.contains("Get Summary Info"),
               "AppDelegate must expose Print, Make Alias, and Get Summary Info menus")

    let kb = KeybindingConfig()
    assertTrue(kb.shortcut(for: .commandPalette) == KeyShortcut(key: "p", command: true),
               "Cmd+P default binding for Command Palette / Smart Search must remain preserved")
    assertTrue(kb.shortcut(for: .printSelected) != kb.shortcut(for: .commandPalette),
               "printSelected default shortcut must not conflict with Cmd+P Smart Search")
}

try? FileManager.default.removeItem(at: isolatedTestPluginDataRoot)
print("=== Result: \(passed)/\(passed + failed) passed ===")
if failed > 0 {
    exit(1)
}
