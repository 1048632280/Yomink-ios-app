import CoreFoundation
import Foundation

struct TXTTextDecoder: Sendable {
    struct DecodedText: Equatable, Sendable {
        var text: String
        var encodingName: String
    }

    enum DecodeError: LocalizedError {
        case unsupportedEncoding

        var errorDescription: String? {
            switch self {
            case .unsupportedEncoding:
                return NSLocalizedString("import.error.unsupportedEncoding", comment: "")
            }
        }
    }

    func decode(_ data: Data) throws -> DecodedText {
        // BOM 是明确的编码声明，声明损坏时直接报错，不能按另一种编码误读。
        for candidate in Self.bomEncodings where data.starts(with: candidate.bom) {
            let content = Data(data.dropFirst(candidate.bom.count))
            guard let text = String(data: content, encoding: candidate.encoding),
                  text.data(using: candidate.encoding) == content else {
                throw DecodeError.unsupportedEncoding
            }
            return DecodedText(text: text, encodingName: candidate.name)
        }

        if let text = String(data: data, encoding: .utf8) {
            return DecodedText(text: text, encodingName: "utf-8")
        }

        // GB18030 与 Big5 的字节范围重叠，先用 Foundation 的文本检测判断，避免先成功者产生乱码。
        var lossy: ObjCBool = false
        let detected = NSString.stringEncoding(
            for: data,
            encodingOptions: [
                .suggestedEncodingsKey: Self.chineseEncodings.map { NSNumber(value: $0.encoding.rawValue) },
                .useOnlySuggestedEncodingsKey: true,
                .allowLossyKey: false,
                .likelyLanguageKey: "zh"
            ],
            convertedString: nil,
            usedLossyConversion: &lossy
        )
        if !lossy.boolValue,
           let candidate = Self.chineseEncodings.first(where: { $0.encoding.rawValue == detected }),
           let text = String(data: data, encoding: candidate.encoding) {
            return DecodedText(text: text, encodingName: candidate.name)
        }

        // 短文本可能没有足够的检测依据；只接受无损解码，GB18030 已包含 GBK 与 GB2312。
        for candidate in Self.chineseEncodings {
            if let text = String(data: data, encoding: candidate.encoding) {
                return DecodedText(text: text, encodingName: candidate.name)
            }
        }
        throw DecodeError.unsupportedEncoding
    }

    private static let bomEncodings: [(bom: Data, name: String, encoding: String.Encoding)] = [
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
        let nsEncoding = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEncoding))
        return String.Encoding(rawValue: nsEncoding)
    }
}
