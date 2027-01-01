import AppKit
import WebKit
import PrismCore
import CryptoKit
import Darwin

/// Prism 内置 Addon 原生面板宿主槽（`openPanel`）+ 轻量 `window.prism` JS Bridge
/// 让任意 `kind: "action"` 插件只需输出包含 `openPanel` 的 JSON（本地回环 HTTP 端口或插件目录内静态 HTML），
/// 即可直接弹出原生 macOS Sequoia 独立窗口，无需插件作者自行编译 Swift / AppKit / WKWebView 宿主二进制；
/// 自动注入 `window.prism` (`getContext()`, `refresh()`, `reveal(path)`, `toast(msg)`)，
/// 窗口关闭或应用退出时移除脚本消息桥、彻底释放 WebView 并经 UID + 启动时间戳双验后优雅回收可选回环服务 PID。
@MainActor
public final class AddonPanelWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private static var openPanels: [AddonPanelWindowController] = []
    private static let bridgeHandlerName = "prismBridge"

    private let plugin: PrismPluginManifest
    private let request: AddonPanelRequest
    private let currentDirectory: URL?
    private let selectedURLs: [URL]
    private let allowedHost: String?
    private let allowedPort: Int?
    private let allowedRootPath: String?
    private let onRefreshRequested: (() -> Void)?
    private let onStatusText: ((String) -> Void)?
    private var webView: WKWebView?
    private var verifiedServerProcess: AddonPanelSecurityPolicy.VerifiedServerProcess?
    private var compiledRuleListID: String?
    private var langObserver: NSObjectProtocol?
    private var hasCleanedUp = false
    // JS 桥接调用流控时间戳
    private var lastRefreshTime: CFAbsoluteTime = 0
    private var lastRevealTime: CFAbsoluteTime = 0
    private var lastToastTime: CFAbsoluteTime = 0

    /// 应用退出（⌘Q）时统一关闭并回收全部已打开的插件面板及其本地回环服务
    public static func closeAllPanels() {
        let panels = openPanels
        for panel in panels {
            panel.cleanupAndTerminateServer(synchronous: true)
            panel.window?.close()
        }
        openPanels.removeAll()
    }

    @discardableResult
    public static func open(
        request: AddonPanelRequest,
        plugin: PrismPluginManifest,
        currentDirectory: URL? = nil,
        selectedURLs: [URL] = [],
        onRefreshRequested: (() -> Void)? = nil,
        onStatusText: ((String) -> Void)? = nil
    ) -> AddonPanelWindowController? {
        let pluginDir = plugin.directoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard let target = request.validatedTarget(pluginDirectory: pluginDir) else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("已拦截插件「\(plugin.localizedName)」的面板请求", "Blocked panel request from Addon \"\(plugin.localizedName)\"")
            alert.informativeText = L("面板目标仅允许本地回环地址（127.0.0.1 / localhost 本地端口）或插件目录内的静态 HTML 文件。", "Panel targets must be a local loopback URL (127.0.0.1 / localhost) or a static HTML file inside the Addon directory.")
            alert.addButton(withTitle: L("好", "OK"))
            alert.runModal()
            return nil
        }

        let controller = AddonPanelWindowController(
            request: request,
            plugin: plugin,
            targetURL: target.url,
            readAccessDirectory: target.readAccessDirectory,
            currentDirectory: currentDirectory,
            selectedURLs: selectedURLs,
            onRefreshRequested: onRefreshRequested,
            onStatusText: onStatusText
        )
        openPanels.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return controller
    }

    private init(
        request: AddonPanelRequest,
        plugin: PrismPluginManifest,
        targetURL: URL,
        readAccessDirectory: URL?,
        currentDirectory: URL?,
        selectedURLs: [URL],
        onRefreshRequested: (() -> Void)?,
        onStatusText: ((String) -> Void)?
    ) {
        self.request = request
        self.plugin = plugin
        self.currentDirectory = currentDirectory
        self.selectedURLs = selectedURLs
        self.onRefreshRequested = onRefreshRequested
        self.onStatusText = onStatusText
        if targetURL.isFileURL {
            self.allowedHost = nil
            self.allowedPort = nil
            let root = (readAccessDirectory ?? targetURL.deletingLastPathComponent()).resolvingSymlinksInPath().standardizedFileURL.path
            self.allowedRootPath = root.hasSuffix("/") ? root : (root + "/")
        } else {
            let comps = URLComponents(url: targetURL, resolvingAgainstBaseURL: false)
            self.allowedHost = comps?.host?.lowercased()
            self.allowedPort = comps?.port
            self.allowedRootPath = nil
        }
        // 仅登记经 UID + 插件目录归属 + 启动时间戳快照核验的回环服务 PID，防止误终止宿主进程或其他无关进程
        self.verifiedServerProcess = AddonPanelSecurityPolicy.captureVerifiedServerProcess(
            pid: request.pid,
            pluginDirectoryPath: plugin.directoryPath
        )

        let clampedW = min(max(request.width ?? 1120, 480), 1800)
        let clampedH = min(max(request.height ?? 760, 360), 1200)
        let rect = NSRect(x: 0, y: 0, width: clampedW, height: clampedH)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        let trimmedTitle = request.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        win.title = (trimmedTitle?.isEmpty == false) ? trimmedTitle! : plugin.localizedName
        win.minSize = NSSize(width: 480, height: 360)
        win.center()
        win.isReleasedWhenClosed = false

        super.init(window: win)
        win.delegate = self

        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let activeLang = LocalizationManager.shared.resolvedLanguageCode()
        let ctxDict: [String: Any] = [
            "cwd": currentDirectory?.path ?? "",
            "selected": selectedURLs.map(\.path),
            "theme": isDark ? "dark" : "light",
            "language": activeLang,
            "locale": activeLang,
            "pluginId": plugin.id,
            "pluginName": plugin.localizedName
        ]
        let ctxJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: ctxDict, options: []),
           let str = String(data: data, encoding: .utf8) {
            ctxJSON = str
        } else {
            ctxJSON = "{}"
        }

        // Addon Platform v2.3: pre-load modular locales/*.json once for zero-I/O JS bridge access
        let localeBundle = AddonLocaleInspector.loadAllLocaleMessages(for: plugin)
        let localesJSON: String
        if !localeBundle.messagesByLocale.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: localeBundle.messagesByLocale, options: []),
           let str = String(data: data, encoding: .utf8) {
            localesJSON = str
        } else {
            localesJSON = "{}"
        }
        let defaultLocaleJSON: String
        if let defLoc = localeBundle.defaultLocale,
           let data = try? JSONSerialization.data(withJSONObject: [defLoc], options: []),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.count >= 2 {
            defaultLocaleJSON = String(arrStr.dropFirst().dropLast())
        } else {
            defaultLocaleJSON = "\"\""
        }

        let bridgeJS = """
        (function() {
            let __ctx = Object.assign({}, \(ctxJSON));
            const __localesMap = \(localesJSON);
            const __defaultLocale = \(defaultLocaleJSON);
            const __resolveLocaleMessages = function(requested) {
                const keys = Object.keys(__localesMap);
                if (keys.length === 0) return {};
                const findMatch = function(code) {
                    if (typeof code !== "string" || !code) return null;
                    const norm = code.trim().replace(/_/g, "-").toLowerCase();
                    if (!norm) return null;
                    for (let i = 0; i < keys.length; i++) {
                        if (keys[i].toLowerCase() === norm) return __localesMap[keys[i]];
                    }
                    const parts = norm.split("-");
                    if (parts.length >= 2) {
                        const two = parts[0] + "-" + parts[1];
                        for (let i = 0; i < keys.length; i++) {
                            if (keys[i].toLowerCase() === two) return __localesMap[keys[i]];
                        }
                    }
                    const base = parts[0];
                    for (let i = 0; i < keys.length; i++) {
                        const k = keys[i].toLowerCase();
                        if (k === base || k.indexOf(base + "-") === 0) return __localesMap[keys[i]];
                    }
                    return null;
                };
                const target = (typeof requested === "string" && requested.trim()) ? requested : (__ctx.locale || __ctx.language || "");
                const base = findMatch(__defaultLocale) || findMatch("en") || __localesMap[keys[0]] || {};
                const override = findMatch(target) || {};
                return Object.assign({}, base, override);
            };
            const __langListeners = new Set();
            const __post = (action, payload) => {
                try {
                    window.webkit.messageHandlers.\(Self.bridgeHandlerName).postMessage({ action: action, payload: payload || {} });
                } catch (_) {}
            };
            window.__prismApplyLanguage = function(lang) {
                if (typeof lang !== "string" || !lang) return;
                __ctx = Object.assign({}, __ctx, { language: lang, locale: lang });
                __langListeners.forEach(function(fn) { try { fn({ language: lang, locale: lang }); } catch (_) {} });
                try { window.dispatchEvent(new CustomEvent("prism-language-change", { detail: { language: lang, locale: lang } })); } catch (_) {}
            };
            window.prism = Object.freeze({
                getContext: function() { return Object.assign({}, __ctx); },
                getAvailableLocales: function() { return Object.keys(__localesMap).sort(); },
                getLocaleMessages: function(locale) { return __resolveLocaleMessages(locale); },
                onLanguageChange: function(fn) {
                    if (typeof fn === "function") { __langListeners.add(fn); }
                    return function() { __langListeners.delete(fn); };
                },
                refresh: function() { __post("refresh", {}); },
                reveal: function(path) { if (typeof path === "string" && path.length > 0) { __post("reveal", { path: path }); } },
                toast: function(message) { if (typeof message === "string" && message.length > 0) { __post("toast", { message: message }); } }
            });
        })();
        """

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let ucc = WKUserContentController()
        // 对静态 file:// 面板额外注入严格 CSP，阻断远程出站资源外带
        if targetURL.isFileURL {
            let cspScript = """
            (function(){
                try {
                    var m = document.createElement('meta');
                    m.httpEquiv = 'Content-Security-Policy';
                    m.content = "default-src 'self' 'unsafe-inline' file: data:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none';";
                    (document.head || document.documentElement).prepend(m);
                } catch (_) {}
            })();
            """
            ucc.addUserScript(WKUserScript(source: cspScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        ucc.addUserScript(WKUserScript(source: bridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: Self.bridgeHandlerName)
        config.userContentController = ucc

        let wv = WKWebView(frame: win.contentView?.bounds ?? rect, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.uiDelegate = self
        win.contentView = wv
        self.webView = wv

        // 强制绑定 WKContentRuleList 阻断非授权外网出站子资源，编译完成后再加载目标页（Fail-Closed）
        let policy = PluginManager.shared.permissionPolicy(for: plugin.id)
        let mustBlockOutbound = targetURL.isFileURL || !policy.allowNetwork
        if mustBlockOutbound {
            let ruleJSON = AddonPanelSecurityPolicy.buildContentRuleListJSON(
                isFilePanel: targetURL.isFileURL,
                allowNetwork: policy.allowNetwork,
                allowedHost: self.allowedHost,
                allowedPort: self.allowedPort
            )
            let ruleHash = SHA256.hash(data: Data(ruleJSON.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            let ruleID = "prism-addon-egress-\(ruleHash)"
            self.compiledRuleListID = ruleID
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: ruleID,
                encodedContentRuleList: ruleJSON
            ) { [weak self] ruleList, _ in
                Task { @MainActor [weak self] in
                    // 秒关窗竞态保护：若面板在编译完成前已关闭，立即移除刚写入磁盘的临时规则（使用 async/await 桥接，避免 nil completionHandler 导致 0x10 SIGSEGV）
                    guard let self, !self.hasCleanedUp, let activeWV = self.webView else {
                        try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID)
                        return
                    }
                    guard let ruleList else {
                        self.onStatusText?(L("安全拦截：无法初始化插件面板出站隔离规则，已中止加载", "Security block: Failed to initialize Addon panel egress isolation rules."))
                        return
                    }
                    activeWV.configuration.userContentController.add(ruleList)
                    if targetURL.isFileURL, let accessDir = readAccessDirectory {
                        activeWV.loadFileURL(targetURL, allowingReadAccessTo: accessDir)
                    } else {
                        activeWV.load(URLRequest(url: targetURL))
                    }
                }
            }
        } else {
            if targetURL.isFileURL, let accessDir = readAccessDirectory {
                wv.loadFileURL(targetURL, allowingReadAccessTo: accessDir)
            } else {
                wv.load(URLRequest(url: targetURL))
            }
        }

        self.langObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let wv = self.webView else { return }
                let lang = LocalizationManager.shared.resolvedLanguageCode()
                // 使用 callAsyncJavaScript 参数化传参，彻底杜绝语言码字符串拼接 JS 注入
                wv.callAsyncJavaScript(
                    "if (typeof window.__prismApplyLanguage === 'function') { window.__prismApplyLanguage(lang); }",
                    arguments: ["lang": lang],
                    in: nil,
                    in: .page,
                    completionHandler: nil
                )
                if self.request.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    self.window?.title = self.plugin.localizedName
                }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - WKScriptMessageHandler（安全原生桥接）

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // 仅允许主框架调用 window.prism 桥接，拦截子框架注入调用
        guard message.frameInfo.isMainFrame,
              message.name == Self.bridgeHandlerName,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        let payload = (body["payload"] as? [String: Any]) ?? [:]
        let now = CFAbsoluteTimeGetCurrent()
        switch action {
        case "refresh":
            guard now - lastRefreshTime >= 0.4 else { return }
            lastRefreshTime = now
            onRefreshRequested?()
        case "toast":
            guard now - lastToastTime >= 0.25 else { return }
            lastToastTime = now
            if let msg = payload["message"] as? String {
                let clean = AddonPanelSecurityPolicy.sanitizeDisplayText(msg, maxLength: 240)
                if !clean.isEmpty {
                    onStatusText?("[\(plugin.localizedName)] \(clean)")
                }
            }
        case "reveal":
            guard now - lastRevealTime >= 0.4 else { return }
            lastRevealTime = now
            if let rawPath = payload["path"] as? String {
                let policy = PluginManager.shared.permissionPolicy(for: plugin.id)
                if let allowedURL = AddonPanelSecurityPolicy.isAllowedRevealPath(
                    rawPath,
                    currentDirectory: currentDirectory,
                    selectedURLs: selectedURLs,
                    pluginDirectoryPath: plugin.directoryPath,
                    policy: policy
                ) {
                    NSWorkspace.shared.activateFileViewerSelecting([allowedURL])
                }
            }
        default:
            break
        }
    }

    // MARK: - WKNavigationDelegate（严格限制在本地回环或插件目录内）

    private func confirmAndOpenExternalURL(_ url: URL) {
        let policy = PluginManager.shared.permissionPolicy(for: plugin.id)
        let isRestricted = (allowedRootPath != nil) || !policy.allowNetwork
        guard isRestricted else {
            NSWorkspace.shared.open(url)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L("插件「\(plugin.localizedName)」请求在外部浏览器打开链接", "Addon \"\(plugin.localizedName)\" wants to open an external link")
        alert.informativeText = L("当前插件未授予联网权限，或正处于本地离线面板模式。请确认是否信任并打开：\n\(url.absoluteString)", "This Addon does not have network permission or is running in an offline local panel. Confirm if you trust and want to open:\n\(url.absoluteString)")
        alert.addButton(withTitle: L("打开链接", "Open Link"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        if let win = self.window {
            alert.beginSheetModal(for: win) { response in
                if response == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(url)
                }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(url)
        }
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let isLinkActivated = (navigationAction.navigationType == .linkActivated)
        let decision = AddonPanelSecurityPolicy.decideNavigation(
            url: url,
            isMainFrame: isMainFrame,
            isLinkActivated: isLinkActivated,
            allowedHost: allowedHost,
            allowedPort: allowedPort,
            allowedRootPath: allowedRootPath
        )
        switch decision {
        case .allow:
            decisionHandler(.allow)
        case .openExternal:
            confirmAndOpenExternalURL(url)
            decisionHandler(.cancel)
        case .cancel:
            decisionHandler(.cancel)
        }
    }

    // MARK: - WKUIDelegate（支持 target="_blank" 外链在系统默认浏览器打开）

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
           navigationAction.navigationType == .linkActivated {
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "https" || scheme == "http" {
                confirmAndOpenExternalURL(url)
            }
        }
        return nil
    }

    // MARK: - 零泄漏清理与回环进程回收

    private func cleanupAndTerminateServer(synchronous: Bool = false) {
        guard !hasCleanedUp else { return }
        hasCleanedUp = true
        if let obs = langObserver {
            NotificationCenter.default.removeObserver(obs)
            langObserver = nil
        }

        if let ruleID = compiledRuleListID {
            compiledRuleListID = nil
            // WebKit C++ 封装在部分 macOS 版本中对 nil completionHandler 漏判空会触发 0x10 SIGSEGV，必须显式传入非空闭包
            WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID) { _ in }
        }

        if let wv = webView {
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.stopLoading()
            wv.configuration.userContentController.removeAllContentRuleLists()
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.bridgeHandlerName)
            wv.removeFromSuperview()
            self.webView = nil
        }

        if let verified = verifiedServerProcess {
            verifiedServerProcess = nil
            if synchronous {
                _ = AddonPanelSecurityPolicy.terminateVerifiedServerProcess(verified)
            } else {
                DispatchQueue.global(qos: .utility).async {
                    _ = AddonPanelSecurityPolicy.terminateVerifiedServerProcess(verified)
                }
            }
        }
    }

    public func windowWillClose(_ notification: Notification) {
        cleanupAndTerminateServer()
        Self.openPanels.removeAll { $0 === self }
    }
}
