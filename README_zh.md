# Prism

<p align="center">
  <img src="AppIcon.png" width="144" alt="Prism Icon" />
</p>

<p align="center">
  <img src=".github/badges/platform.svg" alt="Platform: macOS 15.0+" />
  <img src=".github/badges/language.svg" alt="Language: Swift 6 / AppKit" />
  <img src=".github/badges/license.svg" alt="License: GPL-3.0" />
  <img src=".github/badges/size.svg" alt="App Size: 25.8 MB" />
  <a href="https://afdian.com/a/NickeL9740"><img src=".github/badges/sponsor.svg" alt="Sponsor: 爱发电 Afdian" /></a>
</p>

<p align="center">
  <a href="README.md">English</a> | <strong>简体中文</strong>
</p>

**Prism**（`com.nickel9740.prism`，**v0.9.0**）是一款纯原生 **Swift 6 / AppKit** 打造的 macOS 15+（Sequoia）高性能文件管理器，坚持 **零第三方 SwiftPM 依赖**、Metal GPU 硬件加速、原生远程虚拟文件系统与云存储直连（SMB/NFS/AFP/SFTP/WebDAV/FTP/FTPS/S3）、可编辑压缩包、内置语法代码编辑器、存储分析中心、PDF Studio、应用卸载器 v2 与零常驻开销 Addon 插件平台 v2.3。

---

## 系统要求与安装

- **系统版本**：macOS 15.0（Sequoia）及以上
- **芯片架构**：[PrismFileExplorer](https://github.com/NickeL9740/PrismFileExplorer)（右侧 **Releases** 页面）提供 Apple Silicon（`arm64`）预编译版本；Intel（`x86_64`）Mac 可通过 SwiftPM 从源码一键编译
- **源码编译环境**：Swift 6.0+ / Xcode Command Line Tools（零外部包依赖）

### 首次启动说明（未公证开源构建）

在 Apple Developer 公证年费筹集完成前，社区预编译包采用本地 ad-hoc 签名。将 `Prism.app` 拖入 `/Applications` 后若被 macOS Gatekeeper 拦截，在终端执行一次去隔离命令即可：

```bash
xattr -dr com.apple.quarantine /Applications/Prism.app
```

---

## 能力矩阵（诚实标注现状）

| 模块 | 状态 | 说明 |
| --- | :---: | --- |
| 双栏分屏、多标签页、列表 / 网格 / 分栏 / 画廊四视图 | ✅ | 纯 AppKit + Metal GPU 缩略图管线与顺滑滚动 |
| 智能地址栏（`~`、引号、`file://`、Terminal 反斜杠转义、相对路径） | ✅ | 纯函数 `PathNavigationResolver` + 回车竞态护栏 |
| 一键展示模式（`⌃⌥⌘P` 隐藏文件名）与路径隐私脱敏 | ✅ | 纯视觉层脱敏，零磁盘改动、0ms 秒切、防忘退出胶囊 |
| 存储分析中心（磁盘空间透视 / 智能去重 / 膨胀追踪雷达） | ✅ | 8 线程纯 C `getattrlistbulk` 扫描引擎（`PrismFastScan`，修复 macOS APFS `/System/Volumes/Data` Firmlink 重复统计）、原生 CoreGraphics 缓冲矩形树图（WizTree 上下分栏 + 空格预览 + 扩展名点击高亮）、三 Tab 共享会话扫描缓存（25 万文件软上限） |
| 内置原生 PDF 工具（PDF Studio / `PrismPDFStudio`） | ✅ | 零外部依赖 SwiftPM 模块；原生阅读、批注、手写签名、离线 Vision OCR 与页面管理；置顶于「打开方式」、支持预览窗格快捷打开与可选双击默认打开 |
| 原生安全应用卸载器 v2（100% 废纸篓 + `⌘Z` 撤销） | ✅ | 递归子目录与软链 `.app` 扫描、深度解析嵌套 XPC/PlugIns/Entitlements App Groups、二级厂商目录与 UUID 容器元数据反查、跨应用共享组件保护、`/Library/*` 只读定位、`CloudGuard` 拦截，严禁 `rm -rf` 硬删 |
| iCloud 占位防误触发（`CloudGuard` `SF_DATALESS` 拦截） | ✅ | 浏览、哈希、预览与合并均严格拦截云端占位文件，绝不误触发下载 |
| 完整 iCloud 下载状态与同步进度指示 | 🚧 | 计划增强，当前聚焦于零误下载保护 |
| SMB / NFS / AFP 网络卷快路径与 `⌘K` 服务器中心 | ✅ | `statfs` 零卡死快路径（`NetworkVolumeGuard`）、防 Error -36 洁净传输、`NetFS.framework` 原生异步挂载与 macOS Keychain 凭据隔离 |
| 原生远程虚拟文件系统与云存储（SFTP / WebDAV / FTP·FTPS / S3·R2·B2·MinIO） | ✅ | 远程双栏原生浏览、拖拽与复制粘贴、原子落盘防静默覆盖下载、纯 Swift CryptoKit AWS SigV4、SSH TOFU 指纹校验与断点重试传输队列 |
| Time Machine 只读快照枚举 | ✅ | 支持只读浏览与检视 Time Machine 备份快照 |
| iOS 照片 / 媒体与 Android 文件导出 | ✅ | 按需调用 ImageCaptureCore / `adb` / `idevice*` / `ifuse` |
| iPhone 整机加密备份 / 恢复 | ❌ | 不在定位范围内，请使用 macOS 系统原生整机备份 |
| 可编辑压缩包（ZIP / 7Z）与内置零常驻语法代码编辑器 | ✅ | 临时副本原子更新与出错自动回滚（绝不损毁原包）；IME 友好语法高亮代码编辑器，支持本地与远程文件 `⌘S` 原子回传、二进制拦截与 >2 MB 纯文本降级 |
| 内置 Git 面板、终端抽屉与压缩包阅读器 | ✅ | 按需启动零常驻；外部命令全部显式参数数组防注入 |
| 加密剪贴板保险库（`AES-256-GCM`）与悬浮暂存架 | ✅ | `0600` 原子存储（`PRISMCB3`），可选 macOS Keychain 托管密钥 |
| 零常驻 Addon 插件平台 v2.3 + 4 列 Google 风格九宫格启动器 | ✅ | JSON-over-stdio、Seatbelt `sandbox-exec` 沙盒、作用域 `PRISMENC2` Vault、模块化 `locales/*.json` 多语言与体检、`addonPlatformVersion` 徽标、友好 `.prismaddon` 导出名、SHA-256/代码签名完整性校验 |
| 可选 AI Agent 助手 | ✅ | 默认关闭（零内存/零 CPU 占用），支持物理硬开关与本地加密 API Key |
| 内置 5 种官方语言（`zh-Hans` / `en` / `fr` / `es` / `ru`）+ 外置 JSON 语言包 | ✅ | v0.9.0 五语 100% 全量同步（3,577 条可翻译词条）；自动跟随系统语言，未内置语种回退英语 |
| Apple Developer 官方公证与内置自动更新器 | 🚧 | 当前为手动 `xattr` + **Prism → 检查更新…** 跳转 GitHub Releases |
| Windows / Linux / iOS 移植版 | ❌ | 专注原生 macOS AppKit 体验，不做跨平台套壳 |
| 云端账号、遥测埋点或 SaaS 后端 | ❌ | 100% 本地优先，零遥测、零后台上报 |

---

## 架构边界：原生核心 vs. 零常驻 Addon

- **原生核心（`PrismCore` + `PrismApp` + `PrismFastScan` + `PrismPDFStudio`）**：核心文件操作（全部走 `FileOperationQueue` 废纸篓支持 `⌘Z` 撤销）、iCloud 占位文件防下载守卫（`CloudGuard`）、网络卷零卡死快路径（`NetworkVolumeGuard` + `NetFS`）、零依赖远程虚拟文件系统（SFTP / WebDAV / FTP·FTPS / S3 兼容 SigV4 + 断点重试传输队列）、原子可编辑 ZIP/7Z 压缩包、内置零常驻语法代码编辑器（支持远程 `⌘S` 原子回传）、双栏浏览、8 线程纯 C 存储分析中心（CoreGraphics 矩形树图 + 三 Tab 共享缓存）、内置原生 PDF Studio、原生安全应用卸载器 v2、Git、终端与一键展示模式均为原生 Swift/C/AppKit 实现，零第三方包依赖。
- **零常驻 Addon 插件平台 v2.3（`examples/hello-addon/`、[`docs/ADDON_DEVELOPER.md`](docs/ADDON_DEVELOPER.md)）**：外部 `.prismaddon` 仅在调用时通过 JSON-over-stdio 瞬时拉起（空闲 **0 MB 内存 / 0% CPU**）；除 `.unrestricted` 且允许联网外，`.readOnly` / `.scopedDirectories` / `.standardUser` 均强制运行在 fail-closed macOS Seatbelt（`sandbox-exec`）沙盒内；支持模块化 `locales/*.json` 多语言、`addonPlatformVersion` 平台版本展示与不可变 SHA-256/代码签名完整性校验以消除 TOCTOU 替换攻击。
- **安全与企业评估**：请参阅 [`docs/ENTERPRISE.md`](docs/ENTERPRISE.md) 与 [`SECURITY.md`](SECURITY.md)。

---

## 源码编译、测试与打包

```bash
# 1. 校验中英文 i18n 文案同步（en.json / zh-Hans.json）
python3 scripts/extract_i18n.py --check

# 2. 编译 Debug 并运行完整 PrismTestRunner 测试套件
bash scripts/test_build.sh

# 3. 仅编译并组装 Release .app 到暂存区（不覆盖 /Applications）
bash scripts/build_app.sh --stage-only

# 4. 本地签名并安装到 /Applications/Prism.app
bash scripts/build_app.sh --install-only
```

---

## 路线图

- **v0.9.x**：Apple Developer 官方公证（$99/年）、签名 DMG 分发、扩充 Addon SDK 模板与社区插件目录。
- **v1.x**：企业级托管策略（MDM / Managed Preferences 插件白名单、AI Agent 组织级硬锁与审计日志）。

---

## 开源协议、商业授权与赞助

- **开源协议**：采用 **GPL-3.0-only**（详见 `LICENSE`）。
- **商业授权**：如需闭源商业集成或企业专属授权，请联系 `nickel9740@gmail.com`。
- **赞助支持**：通过 **[爱发电（支持微信 / 支付宝）](https://afdian.com/a/NickeL9740)** 的赞助款项将**优先用于支付 Apple Developer 公证年费（$99/年）**，其次用于长期维护。仓库地址：[github.com/NickeL9740/PrismFileExplorer](https://github.com/NickeL9740/PrismFileExplorer) · 联系邮箱：`nickel9740@gmail.com`。
