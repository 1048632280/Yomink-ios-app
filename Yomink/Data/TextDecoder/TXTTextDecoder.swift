import CoreFoundation
import Foundation

struct TXTTextDecoder: Sendable {
    struct DecodedText: Equatable, Sendable {
        let text: String
        let encodingName: String
        let wordCount: Int
        let utf8Data: Data
    }

    enum DecodeError: LocalizedError {
        case unsupportedEncoding
        var errorDescription: String? { NSLocalizedString("import.error.unsupportedEncoding", comment: "") }
    }

    func decode(_ data: Data) throws -> DecodedText {
        try Task.checkCancellation()
        // 常见容器和辅助文件即使扩展名为 TXT，也不能按文本容错导入。
        guard !Self.binarySignatures.contains(where: { data.starts(with: $0) }) else { throw DecodeError.unsupportedEncoding }
        // 先识别四字节声明，避免 UTF-32LE 被 UTF-16LE 的公共前缀截获。
        for candidate in Self.bomEncodings where data.starts(with: candidate.bom) {
            let content = data.dropFirst(candidate.bom.count)
            if let text = String(data: content, encoding: candidate.encoding) {
                // UTF-8 解码本身严格校验，无需再分配一份完整正文回转比较。
                guard candidate.encoding == .utf8 || text.data(using: candidate.encoding) == content else {
                    throw DecodeError.unsupportedEncoding
                }
                return try Self.checked(text, encoding: candidate.name, utf8: candidate.encoding == .utf8 ? content : nil)
            }
            if candidate.encoding == .utf8,
               let decoded = try Self.checkedLossy(String(decoding: content, as: UTF8.self), encoding: candidate.name) {
                return decoded
            }
            throw DecodeError.unsupportedEncoding
        }
        if let text = String(data: data, encoding: .utf8) {
            return try Self.checked(text, encoding: "utf-8", utf8: data)
        }

        // 编码探测只查看小样本，全量正文仍按选定编码严格解码。
        let sample = data.prefix(65_536)
        let detected = Self.detectChineseEncoding(in: sample, allowsLossy: false)
        let candidates = Self.chineseEncodings.sorted {
            $0.encoding.rawValue == detected && $1.encoding.rawValue != detected
        }
        for candidate in candidates {
            try Task.checkCancellation()
            if let text = String(data: data, encoding: candidate.encoding) {
                return try Self.checked(text, encoding: candidate.name)
            }
        }
        try Task.checkCancellation()
        if let decoded = try Self.checkedLossy(String(decoding: data, as: UTF8.self), encoding: "utf-8") {
            return decoded
        }
        // 只为探测到主体为 GB18030 的文件尝试有损转换，不遍历编码强行接受乱码。
        let lossyEncoding = Self.detectChineseEncoding(in: sample, allowsLossy: true)
        if let candidate = Self.chineseEncodings.first, lossyEncoding == candidate.encoding.rawValue,
           let text = try Self.lossyGB18030(data, encoding: candidate.encoding),
           let decoded = try Self.checkedLossy(text, encoding: candidate.name) {
            return decoded
        }
        throw DecodeError.unsupportedEncoding
    }

    private static func detectChineseEncoding(in sample: Data, allowsLossy: Bool) -> UInt {
        var lossy: ObjCBool = false
        return NSString.stringEncoding(for: sample, encodingOptions: [
            .suggestedEncodingsKey: chineseEncodings.map { NSNumber(value: $0.encoding.rawValue) },
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: allowsLossy,
            .likelyLanguageKey: "zh"
        ], convertedString: nil, usedLossyConversion: &lossy)
    }

    private static func lossyGB18030(_ data: Data, encoding: String.Encoding) throws -> String? {
        try data.withUnsafeBytes { raw -> String? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var text = ""
            text.reserveCapacity(data.count)
            var index = 0
            var boundaries = [0]
            var damagedUnits = 0

            // 字符映射仍交给 Foundation；仅在失败片段内二分定位坏编码单元。
            func appendUnits(_ lower: Int, _ upper: Int) {
                guard upper > lower else { return }
                let start = data.startIndex + boundaries[lower]
                let end = data.startIndex + boundaries[upper]
                if let valid = String(data: data[start..<end], encoding: encoding) {
                    text.append(valid)
                } else if upper - lower == 1 {
                    text.append("\u{FFFD}")
                    damagedUnits += 1
                } else {
                    let middle = (lower + upper) / 2
                    appendUnits(lower, middle)
                    appendUnits(middle, upper)
                }
            }

            func flush() {
                appendUnits(0, boundaries.count - 1)
                boundaries = [index]
            }

            while index < bytes.count {
                if boundaries.count == 1 { try Task.checkCancellation() }
                let first = bytes[index]
                var length = first < 0x80 ? 1 : 0
                if (0x81...0xFE).contains(first), index + 1 < bytes.count {
                    let second = bytes[index + 1]
                    if (0x40...0xFE).contains(second), second != 0x7F {
                        length = 2
                    } else if (0x30...0x39).contains(second), index + 3 < bytes.count,
                              (0x81...0xFE).contains(bytes[index + 2]), (0x30...0x39).contains(bytes[index + 3]) {
                        length = 4
                    }
                }
                if length > 0 {
                    index += length
                    boundaries.append(index)
                    if boundaries.count >= 4_096 { flush() }
                } else {
                    flush()
                    text.append("\u{FFFD}")
                    damagedUnits += 1
                    index += 1
                    boundaries = [index]
                }
                // 超过按源字节计算的宽松上界时立即拒绝，最终还会按解码字符数严格检查。
                if damagedUnits > max(data.count / 200, 1) { return nil }
            }
            flush()
            return text
        }
    }

    private static func checkedLossy(_ text: String, encoding: String) throws -> DecodedText? {
        // 有损路径只扫一次标量，同时核对损坏率、控制字符与字数。
        let totals = try inspect(text, countReplacements: true)
        guard totals.replacements > 0, Double(totals.replacements) / Double(totals.count) < 0.005 else { return nil }
        return try checked(text, encoding: encoding, totals: totals)
    }

    private static func isDiscardedControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0C, 0x0D: return false
        default: return scalar.value < 0x20
        }
    }

    private typealias Totals = (count: Int, controls: Int, wordCount: Int, replacements: Int)

    private static func inspect(_ text: String, countReplacements: Bool) throws -> Totals {
        var totals: Totals = (0, 0, 0, 0)
        for scalar in text.unicodeScalars {
            totals.count += 1
            if totals.count & 65_535 == 0 { try Task.checkCancellation() }
            if countReplacements, scalar.value == 0xFFFD { totals.replacements += 1 }
            if isDiscardedControl(scalar) { totals.controls += 1 }
            else if !scalar.properties.isWhitespace { totals.wordCount += 1 }
        }
        return totals
    }

    private static func checked(_ text: String, encoding: String, utf8: Data? = nil, totals: Totals? = nil) throws -> DecodedText {
        let (count, controls, wordCount, _) = try totals ?? inspect(text, countReplacements: false)
        // 旧 TXT 常夹带空字符等排版残留，少量杂字符清理后仍可阅读；高密度控制数据仍拒绝。
        guard controls <= 2 || Double(controls) / Double(max(count, 1)) <= 0.05 else {
            throw DecodeError.unsupportedEncoding
        }
        // 严格 UTF-8 解码且无需清洗时，原始正文（已排除 BOM）就是最终写入与哈希的字节。
        guard controls > 0 else {
            return DecodedText(text: text, encodingName: encoding, wordCount: wordCount,
                utf8Data: utf8 ?? Data(text.utf8))
        }
        var cleaned = String.UnicodeScalarView()
        cleaned.reserveCapacity(count - controls)
        for (index, scalar) in text.unicodeScalars.enumerated() {
            if index & 65_535 == 0 { try Task.checkCancellation() }
            if !isDiscardedControl(scalar) { cleaned.append(scalar) }
        }
        try Task.checkCancellation()
        let result = String(cleaned)
        return DecodedText(text: result, encodingName: encoding, wordCount: wordCount, utf8Data: Data(result.utf8))
    }

    private static let binarySignatures: [Data] = [
        Data([0x00, 0x05, 0x16, 0x07]), // AppleDouble 辅助数据
        Data([0x50, 0x4B, 0x03, 0x04]), // ZIP 压缩包
        Data([0x25, 0x50, 0x44, 0x46, 0x2D]), // PDF 文档
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), // PNG 图片
        Data([0xFF, 0xD8, 0xFF]) // JPEG 图片
    ]

    private static let bomEncodings: [(bom: Data, name: String, encoding: String.Encoding)] = [
        (Data([0xFF, 0xFE, 0x00, 0x00]), "utf-32le", .utf32LittleEndian),
        (Data([0x00, 0x00, 0xFE, 0xFF]), "utf-32be", .utf32BigEndian),
        (Data([0xEF, 0xBB, 0xBF]), "utf-8", .utf8),
        (Data([0xFF, 0xFE]), "utf-16le", .utf16LittleEndian),
        (Data([0xFE, 0xFF]), "utf-16be", .utf16BigEndian)
    ]

    private static let chineseEncodings: [(name: String, encoding: String.Encoding)] = [
        ("gb18030", stringEncoding(for: 0x0632)),
        ("big5", stringEncoding(for: 0x0A03)),
        ("big5-hkscs", stringEncoding(for: 0x0A06))
    ]

    private static func stringEncoding(for cfEncoding: UInt32) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEncoding)))
    }
}
