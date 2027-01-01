import Foundation
import AppKit

/// 轻量级、零依赖 ANSI / VT100 SGR 终端色彩解析器
/// - 支持标准 16 色 (30–37 / 40–47 / 90–97 / 100–107)、256 色 (38;5;n / 48;5;n) 与 24-bit TrueColor RGB (38;2;r;g;b / 48;2;r;g;b)
/// - 支持粗体、暗淡、斜体、下划线与属性复位，并自动过滤 OSC 标题序列与非 SGR 的光标控制序列
public final class ANSITerminalParser: @unchecked Sendable {
    public struct StyleState: Sendable, Equatable {
        public var fgColorHex: UInt32?
        public var bgColorHex: UInt32?
        public var isBold: Bool = false
        public var isDim: Bool = false
        public var isItalic: Bool = false
        public var isUnderline: Bool = false

        public init() {}

        public mutating func reset() {
            fgColorHex = nil
            bgColorHex = nil
            isBold = false
            isDim = false
            isItalic = false
            isUnderline = false
        }
    }

    public struct Segment: Sendable, Equatable {
        public let text: String
        public let style: StyleState
    }

    private let lock = NSLock()
    private var _state = StyleState()
    public var state: StyleState {
        lock.lock(); defer { lock.unlock() }
        return _state
    }

    public init() {}

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        _state.reset()
    }

    /// 解析一段含 ANSI 转义码的流式文本，返回带样式片段数组
    public func parseSegments(_ input: String) -> [Segment] {
        lock.lock(); defer { lock.unlock() }
        var result: [Segment] = []
        var buffer = ""
        let scalars = Array(input.unicodeScalars)
        var i = 0
        let n = scalars.count

        func flushBuffer() {
            if !buffer.isEmpty {
                result.append(Segment(text: buffer, style: _state))
                buffer.removeAll(keepingCapacity: true)
            }
        }

        while i < n {
            let sc = scalars[i]
            if sc.value == 0x1B { // ESC
                if i + 1 < n {
                    let next = scalars[i + 1]
                    if next == "[" {
                        // CSI sequence: ESC [ <params> <final byte 0x40..0x7E>
                        flushBuffer()
                        var j = i + 2
                        var paramStr = ""
                        while j < n {
                            let c = scalars[j]
                            if c.value >= 0x40 && c.value <= 0x7E {
                                if c == "m" {
                                    applySGR(paramStr)
                                }
                                j += 1
                                break
                            }
                            paramStr.unicodeScalars.append(c)
                            j += 1
                        }
                        i = j
                        continue
                    } else if next == "]" {
                        // OSC sequence: ESC ] ... (BEL or ESC \)
                        flushBuffer()
                        var j = i + 2
                        while j < n {
                            if scalars[j].value == 0x07 {
                                j += 1
                                break
                            }
                            if scalars[j].value == 0x1B && j + 1 < n && scalars[j + 1] == "\\" {
                                j += 2
                                break
                            }
                            j += 1
                        }
                        i = j
                        continue
                    } else {
                        // 2-byte ESC sequence
                        i += 2
                        continue
                    }
                } else {
                    i += 1
                    continue
                }
            } else if sc.value == 0x0D { // CR
                // 忽略 \r\n 中的 \r
                if i + 1 < n && scalars[i + 1].value == 0x0A {
                    i += 1
                    continue
                }
                i += 1
                continue
            } else if sc.value == 0x07 { // BEL
                i += 1
                continue
            } else {
                buffer.unicodeScalars.append(sc)
                i += 1
            }
        }

        flushBuffer()
        return result
    }

    /// 将解析后的片段渲染为可直接追加到 NSTextView 的 NSAttributedString
    @MainActor
    public func parseAttributed(
        _ input: String,
        fontSize: CGFloat = 12,
        defaultForeground: NSColor = NSColor(calibratedRed: 0.86, green: 0.92, blue: 0.89, alpha: 1.0)
    ) -> NSAttributedString {
        let segments = parseSegments(input)
        let output = NSMutableAttributedString()
        let baseFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let boldFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold)

        for seg in segments {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: seg.style.isBold ? boldFont : baseFont
            ]
            if seg.style.isItalic {
                attrs[.obliqueness] = 0.18
            }
            if seg.style.isUnderline {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            var fg = seg.style.fgColorHex.map(Self.nsColor(fromHex:)) ?? defaultForeground
            if seg.style.isDim {
                fg = fg.withAlphaComponent(0.6)
            }
            attrs[.foregroundColor] = fg
            if let bgHex = seg.style.bgColorHex {
                attrs[.backgroundColor] = Self.nsColor(fromHex: bgHex)
            }
            output.append(NSAttributedString(string: seg.text, attributes: attrs))
        }
        return output
    }

    private func applySGR(_ paramStr: String) {
        if paramStr.isEmpty {
            _state.reset()
            return
        }
        let codes = paramStr.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        var idx = 0
        while idx < codes.count {
            let code = codes[idx]
            switch code {
            case 0:
                _state.reset()
            case 1:
                _state.isBold = true
            case 2:
                _state.isDim = true
            case 3:
                _state.isItalic = true
            case 4:
                _state.isUnderline = true
            case 22:
                _state.isBold = false
                _state.isDim = false
            case 23:
                _state.isItalic = false
            case 24:
                _state.isUnderline = false
            case 30...37:
                _state.fgColorHex = Self.ansi16Palette[code - 30]
            case 39:
                _state.fgColorHex = nil
            case 40...47:
                _state.bgColorHex = Self.ansi16Palette[code - 40]
            case 49:
                _state.bgColorHex = nil
            case 90...97:
                _state.fgColorHex = Self.ansi16Palette[code - 90 + 8]
            case 100...107:
                _state.bgColorHex = Self.ansi16Palette[code - 100 + 8]
            case 38, 48:
                let isFg = (code == 38)
                if idx + 1 < codes.count {
                    if codes[idx + 1] == 5, idx + 2 < codes.count {
                        let color = Self.xterm256Hex(codes[idx + 2])
                        if isFg { _state.fgColorHex = color } else { _state.bgColorHex = color }
                        idx += 2
                    } else if codes[idx + 1] == 2, idx + 4 < codes.count {
                        let r = UInt32(max(0, min(255, codes[idx + 2])))
                        let g = UInt32(max(0, min(255, codes[idx + 3])))
                        let b = UInt32(max(0, min(255, codes[idx + 4])))
                        let color = (r << 16) | (g << 8) | b
                        if isFg { _state.fgColorHex = color } else { _state.bgColorHex = color }
                        idx += 4
                    }
                }
            default:
                break
            }
            idx += 1
        }
    }

    private static let ansi16Palette: [UInt32] = [
        0x2E3440, 0xEF5350, 0x66BB6A, 0xFFCA28, 0x42A5F5, 0xAB47BC, 0x26C6DA, 0xD8DEE9,
        0x6C7A89, 0xFF6E6E, 0x81C784, 0xFFD54F, 0x64B5F6, 0xCE93D8, 0x4DD0E1, 0xFFFFFF
    ]

    public static func xterm256Hex(_ index: Int) -> UInt32 {
        let clamped = max(0, min(255, index))
        if clamped < 16 { return ansi16Palette[clamped] }
        if clamped < 232 {
            let v = clamped - 16
            let rIdx = v / 36
            let gIdx = (v % 36) / 6
            let bIdx = v % 6
            let levels: [UInt32] = [0, 95, 135, 175, 215, 255]
            return (levels[rIdx] << 16) | (levels[gIdx] << 8) | levels[bIdx]
        }
        let gray = UInt32(8 + (clamped - 232) * 10)
        return (gray << 16) | (gray << 8) | gray
    }

    private static func nsColor(fromHex hex: UInt32) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}
