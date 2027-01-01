import AppKit
import Foundation
import PrismCore

enum LanguageMode: String, CaseIterable {
    case followPrism = "follow"
    case zhHans = "zh"
    case en = "en"
}

enum EffectiveLanguage: String {
    case zhHans = "zh"
    case en = "en"
}

extension Notification.Name {
    static let languageDidChange = Notification.Name("PrismPDFStudioLanguageDidChange")
}

@MainActor
final class LocalizationManager {
    static let shared = LocalizationManager()

    private(set) var mode: LanguageMode = .followPrism
    private(set) var effective: EffectiveLanguage = .zhHans
    private var prismLangObserver: NSObjectProtocol?

    private init() {
        self.mode = .followPrism
        self.effective = computeEffectiveLanguage()
        startWatchingPrismLanguage()
    }

    func refreshIfNeeded(forceNotify: Bool = false) {
        let next = computeEffectiveLanguage()
        if next != effective || forceNotify {
            effective = next
            NotificationCenter.default.post(name: .languageDidChange, object: nil)
        }
    }

    private func startWatchingPrismLanguage() {
        prismLangObserver = NotificationCenter.default.addObserver(
            forName: PrismCore.LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIfNeeded(forceNotify: true)
            }
        }
    }

    private func computeEffectiveLanguage() -> EffectiveLanguage {
        let code = PrismCore.LocalizationManager.shared.resolvedLanguageCode().lowercased()
        if code.hasPrefix("zh") {
            return .zhHans
        }
        return .en
    }

    func t(_ key: String) -> String {
        let table = effective == .zhHans ? Self.zhStrings : Self.enStrings
        return table[key] ?? Self.enStrings[key] ?? key
    }

    func tf(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), arguments: args)
    }

    // MARK: - Simplified Chinese Strings
    private static let zhStrings: [String: String] = [
        "app.title": "PDF 工具",
        "app.untitled": "未命名文档.pdf",
        "app.modified": "已编辑",

        // Menus
        "menu.file": "文件",
        "menu.open": "打开 PDF…",
        "menu.newBlank": "新建空白 PDF",
        "menu.newFromImages": "从图片创建 PDF…",
        "menu.save": "保存",
        "menu.saveAs": "另存为…",
        "menu.flattenSave": "烧录批注并导出…",
        "menu.exportImages": "导出页面为图片…",
        "menu.exportText": "导出纯文本…",
        "menu.print": "打印…",
        "menu.close": "关闭窗口",
        "menu.edit": "编辑",
        "menu.undo": "撤销",
        "menu.redo": "重做",
        "menu.find": "查找…",
        "menu.deleteAnnotation": "删除选中批注",
        "menu.view": "显示",
        "menu.sidebar": "切换侧边栏",
        "menu.inspector": "切换工具面板",
        "menu.zoomIn": "放大",
        "menu.zoomOut": "缩小",
        "menu.zoomFit": "适应宽度",
        "menu.zoomActual": "实际大小 (100%)",
        "menu.displaySingle": "单页连续",
        "menu.displaySinglePage": "单页模式",
        "menu.displayTwoUp": "双页对开",
        "menu.themeLight": "阅读纸色：原色",
        "menu.themeSepia": "阅读纸色：护眼羊皮纸",
        "menu.themeDark": "阅读纸色：夜间护眼",
        "menu.pages": "页面",
        "menu.rotateLeft": "逆时针旋转 90°",
        "menu.rotateRight": "顺时针旋转 90°",
        "menu.insertBlank": "插入空白页",
        "menu.insertPDF": "合并其他 PDF…",
        "menu.insertImages": "插入图片页…",
        "menu.extractPages": "提取当前页…",
        "menu.deletePage": "删除当前页",
        "menu.language": "语言 / Language",
        "menu.langFollow": "跟随 Prism 主程序",
        "menu.langZH": "简体中文",
        "menu.langEN": "English",

        // Tools
        "tool.select": "选择",
        "tool.select.tip": "选择文字或移动、缩放、双击编辑已有批注 (V)",
        "tool.highlight": "高亮",
        "tool.highlight.tip": "拖拽划词高亮文字 (H)",
        "tool.underline": "下划线",
        "tool.underline.tip": "为文字添加下划线 (U)",
        "tool.strikeout": "删除线",
        "tool.strikeout.tip": "为文字添加删除线 (S)",
        "tool.pen": "画笔",
        "tool.pen.tip": "自由手绘曲线与批注 (P)",
        "tool.marker": "荧光笔",
        "tool.marker.tip": "半透明自由荧光笔涂抹 (M)",
        "tool.rect": "矩形",
        "tool.rect.tip": "绘制矩形框 (R)",
        "tool.ellipse": "椭圆",
        "tool.ellipse.tip": "绘制圆形/椭圆 (O)",
        "tool.arrow": "箭头",
        "tool.arrow.tip": "绘制指向箭头 (A)",
        "tool.line": "直线",
        "tool.line.tip": "绘制直线 (L)",
        "tool.text": "文字",
        "tool.text.tip": "点击页面任意位置输入自由文本 (T)",
        "tool.editText": "编辑原文",
        "tool.editText.tip": "点击或框选页面已有文字，自动模仿原字体、字号与颜色直接原地修改 (I)",
        "tool.note": "便签",
        "tool.note.tip": "在页面放置可折叠便签批注 (N)",
        "tool.signature": "签名",
        "tool.signature.tip": "手写或插入已保存的签名 (G)",
        "tool.redact": "涂黑",
        "tool.redact.tip": "框选敏感内容涂黑遮盖，可一键永久脱敏 (X)",
        "tool.eraser": "橡皮",
        "tool.eraser.tip": "点击或划过擦除批注与笔迹 (E)",

        // Toolbar & Style Ribbon
        "tb.sidebar": "侧边栏",
        "tb.inspector": "高级工具",
        "tb.search": "搜索",
        "tb.save": "保存",
        "tb.undo": "撤销",
        "tb.redo": "重做",
        "tb.zoomFit": "适应宽度",
        "tb.readingTint": "纸张护眼",
        "tb.lang": "语言",
        "ribbon.color": "颜色",
        "ribbon.width": "粗细",
        "ribbon.opacity": "不透明度",
        "ribbon.font": "字体",
        "ribbon.fontSize": "字号",
        "ribbon.bgFill": "底色",
        "ribbon.bold": "粗体",
        "ribbon.italic": "斜体",
        "ribbon.fill": "填充",
        "ribbon.applyRedact": "永久应用涂黑",
        "ribbon.openSignPad": "管理 / 新建签名…",
        "ribbon.hint.select": "提示：点击批注可拖动或缩放，双击文本框可编辑，按 Delete 删除",
        "ribbon.hint.editText": "点击或拖选原文即可自动模仿样式原地修改（回车应用，⇧回车换行，Esc 取消）",
        "ribbon.hint.highlight": "提示：在文字上拖拽即可添加高亮",
        "ribbon.hint.eraser": "提示：点击或划过任意批注/笔迹即可擦除",
        "ribbon.hint.signature": "提示：点击页面放置当前签名，或点击右侧按钮新建签名",

        // Sidebar
        "side.thumbnails": "页面",
        "side.outline": "目录",
        "side.annotations": "批注",
        "side.bookmarks": "书签",
        "side.noOutline": "此文档没有内置目录",
        "side.noAnnotations": "暂无批注\n使用顶部工具开始高亮或绘图",
        "side.noBookmarks": "暂无书签\n点击下方按钮收藏当前页",
        "side.addBookmark": "收藏当前页",
        "side.removeBookmark": "取消收藏",
        "side.pageNum": "第 %d 页",
        "side.ctx.rotateRight": "顺时针旋转 90°",
        "side.ctx.rotateLeft": "逆时针旋转 90°",
        "side.ctx.duplicate": "复制此页",
        "side.ctx.insertBlankAfter": "在之后插入空白页",
        "side.ctx.extract": "提取此页为新 PDF…",
        "side.ctx.delete": "删除此页",

        // Search
        "search.placeholder": "在文档中查找文字…",
        "search.noMatch": "无匹配",
        "search.counter": "%d / %d",

        // Inspector
        "insp.title": "文档与高级工具",
        "insp.sec.info": "文档信息与元数据",
        "insp.pages": "页数",
        "insp.fileSize": "文件大小",
        "insp.meta.title": "标题",
        "insp.meta.author": "作者",
        "insp.meta.subject": "主题",
        "insp.meta.save": "更新元数据",

        "insp.sec.pageOps": "页面管理",
        "insp.op.rotateL": "左旋 90°",
        "insp.op.rotateR": "右旋 90°",
        "insp.op.insertBlank": "插入空白页",
        "insp.op.mergePDF": "合并 PDF…",
        "insp.op.splitPDF": "按范围拆分…",
        "insp.op.deletePage": "删除当前页",

        "insp.sec.ocr": "智能 OCR 文字识别 (离线中/英)",
        "insp.ocr.current": "识别当前页文字",
        "insp.ocr.all": "识别全文并导出…",
        "insp.ocr.copy": "复制识别结果",
        "insp.ocr.running": "正在使用 Apple Vision 识别文字…",
        "insp.ocr.empty": "当前页未识别到文字",
        "insp.ocr.done": "已识别 %d 个字符",

        "insp.sec.watermark": "水印与页码",
        "insp.wm.placeholder": "水印文字（如：机密 / 草稿）",
        "insp.wm.apply": "添加全文水印",
        "insp.wm.pageNumbers": "添加底部页码",

        "insp.sec.security": "安全、压缩与导出",
        "insp.sec.encrypt": "设置打开密码并导出…",
        "insp.sec.flatten": "烧录批注并导出…",
        "insp.sec.compress": "压缩优化并导出…",
        "insp.sec.exportImg": "导出页面为 PNG…",

        // Dialogs & Prompts
        "dlg.welcome.title": "欢迎使用 PDF 工具",
        "dlg.welcome.sub": "原生 macOS 高速 PDF 查看、手绘批注、签名、OCR 与页面编辑工作室",
        "dlg.welcome.open": "打开 PDF 文件…",
        "dlg.welcome.blank": "新建空白 PDF",
        "dlg.welcome.fromImages": "从图片创建 PDF…",
        "dlg.note.title": "编辑便签内容",
        "dlg.text.title": "编辑文本批注",
        "dlg.ok": "确定",
        "dlg.cancel": "取消",
        "dlg.clear": "清空",
        "dlg.save": "保存",
        "dlg.sign.title": "手写签名工作室",
        "dlg.sign.hint": "在下方白色区域使用触控板或鼠标签字",
        "dlg.sign.use": "使用此签名",
        "dlg.sign.saved": "已保存的签名",
        "dlg.sign.delete": "删除选中",
        "dlg.split.title": "拆分 PDF 页面",
        "dlg.split.msg": "请输入要提取的页码范围（例如：1-3, 5, 8-10），共 %d 页：",
        "dlg.encrypt.title": "设置 PDF 密码保护",
        "dlg.encrypt.msg": "请输入打开此 PDF 所需的用户密码：",
        "dlg.redact.confirmTitle": "永久应用涂黑脱敏？",
        "dlg.redact.confirmMsg": "此操作会将包含涂黑框的页面永久栅格化，被遮盖的文字将无法被选中或复制。建议先保留原文件副本。",
        "dlg.redact.apply": "永久涂黑",
        "dlg.saveChoice.title": "保存更改",
        "dlg.saveChoice.msg": "您对“%@”进行了修改，希望如何保存？",
        "dlg.saveAsNew": "另存为新文件…",
        "dlg.saveOverwrite": "直接覆盖原文件",
        "dlg.unsaved.title": "文档有未保存的更改",
        "dlg.unsaved.msg": "“%@”有尚未保存的更改，是否要保存？",
        "dlg.unsaved.dontSave": "不保存",
        "dlg.toast.saved": "已保存",
        "dlg.toast.exported": "导出成功：%@",
        "dlg.toast.merged": "已合并 %d 页",
        "dlg.toast.watermarked": "已为全文添加水印",
        "dlg.toast.pageNumbered": "已为全文添加页码",
        "dlg.toast.redacted": "已完成永久涂黑脱敏",
        "dlg.toast.copied": "已复制到剪贴板",
        "dlg.toast.metaUpdated": "元数据已更新",
        "toast.styleMatched": "已匹配原文样式：%@ %@pt",
        "toast.noTextHere": "此处未检测到可选中的原文",
        "dlg.error": "操作失败：%@",
        "dlg.cannotDeleteLast": "无法删除文档的最后一页"
    ]

    // MARK: - English Strings
    private static let enStrings: [String: String] = [
        "app.title": "PDF Tools",
        "app.untitled": "Untitled.pdf",
        "app.modified": "Edited",

        // Menus
        "menu.file": "File",
        "menu.open": "Open PDF…",
        "menu.newBlank": "New Blank PDF",
        "menu.newFromImages": "New PDF from Images…",
        "menu.save": "Save",
        "menu.saveAs": "Save As…",
        "menu.flattenSave": "Flatten Annotations & Export…",
        "menu.exportImages": "Export Pages as Images…",
        "menu.exportText": "Export Plain Text…",
        "menu.print": "Print…",
        "menu.close": "Close Window",
        "menu.edit": "Edit",
        "menu.undo": "Undo",
        "menu.redo": "Redo",
        "menu.find": "Find…",
        "menu.deleteAnnotation": "Delete Selected Annotation",
        "menu.view": "View",
        "menu.sidebar": "Toggle Sidebar",
        "menu.inspector": "Toggle Inspector",
        "menu.zoomIn": "Zoom In",
        "menu.zoomOut": "Zoom Out",
        "menu.zoomFit": "Fit Width",
        "menu.zoomActual": "Actual Size (100%)",
        "menu.displaySingle": "Single Page Continuous",
        "menu.displaySinglePage": "Single Page",
        "menu.displayTwoUp": "Two-Up Facing Pages",
        "menu.themeLight": "Paper Tint: Original",
        "menu.themeSepia": "Paper Tint: Warm Sepia",
        "menu.themeDark": "Paper Tint: Night Mode",
        "menu.pages": "Pages",
        "menu.rotateLeft": "Rotate Left 90°",
        "menu.rotateRight": "Rotate Right 90°",
        "menu.insertBlank": "Insert Blank Page",
        "menu.insertPDF": "Merge Another PDF…",
        "menu.insertImages": "Insert Image Pages…",
        "menu.extractPages": "Extract Current Page…",
        "menu.deletePage": "Delete Current Page",
        "menu.language": "Language / 语言",
        "menu.langFollow": "Follow Prism",
        "menu.langZH": "简体中文",
        "menu.langEN": "English",

        // Tools
        "tool.select": "Select",
        "tool.select.tip": "Select text or move, resize, and double-click annotations (V)",
        "tool.highlight": "Highlight",
        "tool.highlight.tip": "Drag over text to highlight (H)",
        "tool.underline": "Underline",
        "tool.underline.tip": "Underline text (U)",
        "tool.strikeout": "Strike",
        "tool.strikeout.tip": "Strikethrough text (S)",
        "tool.pen": "Pen",
        "tool.pen.tip": "Freehand drawing and ink annotations (P)",
        "tool.marker": "Marker",
        "tool.marker.tip": "Translucent freehand highlighter (M)",
        "tool.rect": "Rect",
        "tool.rect.tip": "Draw rectangle (R)",
        "tool.ellipse": "Ellipse",
        "tool.ellipse.tip": "Draw circle or ellipse (O)",
        "tool.arrow": "Arrow",
        "tool.arrow.tip": "Draw arrow pointer (A)",
        "tool.line": "Line",
        "tool.line.tip": "Draw straight line (L)",
        "tool.text": "Text",
        "tool.text.tip": "Click anywhere to insert editable text box (T)",
        "tool.editText": "Edit Text",
        "tool.editText.tip": "Click or drag existing PDF text to edit in place with matched font, size & color (I)",
        "tool.note": "Note",
        "tool.note.tip": "Place a sticky note comment (N)",
        "tool.signature": "Sign",
        "tool.signature.tip": "Draw or stamp a saved signature (G)",
        "tool.redact": "Redact",
        "tool.redact.tip": "Draw redaction boxes and permanently scrub content (X)",
        "tool.eraser": "Eraser",
        "tool.eraser.tip": "Click or drag across annotations to erase (E)",

        // Toolbar & Style Ribbon
        "tb.sidebar": "Sidebar",
        "tb.inspector": "Tools",
        "tb.search": "Search",
        "tb.save": "Save",
        "tb.undo": "Undo",
        "tb.redo": "Redo",
        "tb.zoomFit": "Fit Width",
        "tb.readingTint": "Paper Tint",
        "tb.lang": "Language",
        "ribbon.color": "Color",
        "ribbon.width": "Stroke",
        "ribbon.opacity": "Opacity",
        "ribbon.font": "Font",
        "ribbon.fontSize": "Size",
        "ribbon.bgFill": "Paper",
        "ribbon.bold": "Bold",
        "ribbon.italic": "Italic",
        "ribbon.fill": "Fill",
        "ribbon.applyRedact": "Apply Redactions",
        "ribbon.openSignPad": "Manage / New Signature…",
        "ribbon.hint.select": "Tip: Click annotations to move/resize, double-click text to edit, press Delete to remove",
        "ribbon.hint.editText": "Click or drag existing text to edit in place with matched style (Return to apply, ⇧Return newline, Esc cancel)",
        "ribbon.hint.highlight": "Tip: Drag across text to apply markup",
        "ribbon.hint.eraser": "Tip: Click or swipe over any annotation or ink stroke to erase",
        "ribbon.hint.signature": "Tip: Click page to place signature, or open Signature Studio on the right",

        // Sidebar
        "side.thumbnails": "Pages",
        "side.outline": "Outline",
        "side.annotations": "Notes",
        "side.bookmarks": "Marks",
        "side.noOutline": "No table of contents in this document",
        "side.noAnnotations": "No annotations yet\nPick a tool above to highlight or draw",
        "side.noBookmarks": "No bookmarks yet\nClick below to bookmark this page",
        "side.addBookmark": "Bookmark Page",
        "side.removeBookmark": "Remove Bookmark",
        "side.pageNum": "Page %d",
        "side.ctx.rotateRight": "Rotate Right 90°",
        "side.ctx.rotateLeft": "Rotate Left 90°",
        "side.ctx.duplicate": "Duplicate Page",
        "side.ctx.insertBlankAfter": "Insert Blank Page After",
        "side.ctx.extract": "Extract Page as PDF…",
        "side.ctx.delete": "Delete Page",

        // Search
        "search.placeholder": "Find in document…",
        "search.noMatch": "No matches",
        "search.counter": "%d / %d",

        // Inspector
        "insp.title": "Document & Power Tools",
        "insp.sec.info": "Document Info & Metadata",
        "insp.pages": "Pages",
        "insp.fileSize": "File Size",
        "insp.meta.title": "Title",
        "insp.meta.author": "Author",
        "insp.meta.subject": "Subject",
        "insp.meta.save": "Update Metadata",

        "insp.sec.pageOps": "Page Organizer",
        "insp.op.rotateL": "Rotate Left",
        "insp.op.rotateR": "Rotate Right",
        "insp.op.insertBlank": "Insert Blank",
        "insp.op.mergePDF": "Merge PDF…",
        "insp.op.splitPDF": "Split Range…",
        "insp.op.deletePage": "Delete Page",

        "insp.sec.ocr": "Offline OCR (Apple Vision ZH/EN)",
        "insp.ocr.current": "OCR Current Page",
        "insp.ocr.all": "OCR Full PDF & Export…",
        "insp.ocr.copy": "Copy OCR Text",
        "insp.ocr.running": "Running Apple Vision OCR…",
        "insp.ocr.empty": "No text detected on this page",
        "insp.ocr.done": "Recognized %d characters",

        "insp.sec.watermark": "Watermark & Page Numbers",
        "insp.wm.placeholder": "Watermark text (e.g. CONFIDENTIAL)",
        "insp.wm.apply": "Add Watermark",
        "insp.wm.pageNumbers": "Add Page Numbers",

        "insp.sec.security": "Security, Optimize & Export",
        "insp.sec.encrypt": "Password Protect & Export…",
        "insp.sec.flatten": "Flatten Annotations & Export…",
        "insp.sec.compress": "Compress & Export…",
        "insp.sec.exportImg": "Export Pages as PNG…",

        // Dialogs & Prompts
        "dlg.welcome.title": "Welcome to PDF Tools",
        "dlg.welcome.sub": "Native macOS PDF viewer, editor, freehand drawing, signing, OCR & page organizer",
        "dlg.welcome.open": "Open PDF File…",
        "dlg.welcome.blank": "New Blank PDF",
        "dlg.welcome.fromImages": "Create PDF from Images…",
        "dlg.note.title": "Edit Sticky Note",
        "dlg.text.title": "Edit Text Annotation",
        "dlg.ok": "OK",
        "dlg.cancel": "Cancel",
        "dlg.clear": "Clear",
        "dlg.save": "Save",
        "dlg.sign.title": "Signature Studio",
        "dlg.sign.hint": "Draw your signature below using trackpad or mouse",
        "dlg.sign.use": "Use Signature",
        "dlg.sign.saved": "Saved Signatures",
        "dlg.sign.delete": "Delete Selected",
        "dlg.split.title": "Split PDF Pages",
        "dlg.split.msg": "Enter page ranges to extract (e.g. 1-3, 5, 8-10), total %d pages:",
        "dlg.encrypt.title": "Password Protect PDF",
        "dlg.encrypt.msg": "Enter user password required to open this PDF:",
        "dlg.redact.confirmTitle": "Permanently Apply Redactions?",
        "dlg.redact.confirmMsg": "Pages with redaction boxes will be permanently rasterized so underlying text cannot be copied or recovered. Keep a backup if needed.",
        "dlg.redact.apply": "Apply Permanently",
        "dlg.saveChoice.title": "Save Changes",
        "dlg.saveChoice.msg": "How would you like to save your changes to \"%@\"?",
        "dlg.saveAsNew": "Save as New File…",
        "dlg.saveOverwrite": "Overwrite Original",
        "dlg.unsaved.title": "Document Has Unsaved Changes",
        "dlg.unsaved.msg": "\"%@\" has unsaved changes. How would you like to proceed?",
        "dlg.unsaved.dontSave": "Don't Save",
        "dlg.toast.saved": "Saved",
        "dlg.toast.exported": "Exported: %@",
        "dlg.toast.merged": "Merged %d pages",
        "dlg.toast.watermarked": "Watermark added to all pages",
        "dlg.toast.pageNumbered": "Page numbers added to all pages",
        "dlg.toast.redacted": "Redactions permanently applied",
        "dlg.toast.copied": "Copied to clipboard",
        "dlg.toast.metaUpdated": "Metadata updated",
        "toast.styleMatched": "Matched style: %@ %@pt",
        "toast.noTextHere": "No selectable PDF text found here",
        "dlg.error": "Error: %@",
        "dlg.cannotDeleteLast": "Cannot delete the last page of a document"
    ]
}
