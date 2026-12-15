import Foundation

/// 书名搜索共用中文、全拼和首字母匹配，不读取正文或创建持久化索引。
struct BookTitleSearch: Sendable {
    private let keyword: String
    private let pinyinKeyword: String?

    init(keyword: String) {
        self.keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = Self.fold(self.keyword)
        let compact = folded.filter { !$0.isWhitespace && $0 != "'" }
        pinyinKeyword = !compact.isEmpty && compact.allSatisfy(Self.isASCIIAlphanumeric)
            ? compact : nil
    }

    func matches(_ title: String) -> Bool {
        guard !keyword.isEmpty else { return false }
        // 标点按字面匹配，百分号、下划线等不再经过 SQL 通配符解释。
        if title.range(of: keyword, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return true
        }
        guard let pinyinKeyword else { return false }
        return Self.keys(for: title).contains { $0.contains(pinyinKeyword) }
    }

    private final class CachedKeys {
        let values: [String]
        init(_ values: [String]) { self.values = values }
    }

    // NSCache 可安全跨数据库读队列使用；按书名缓存，改名后自然生成新键，旧键可随时淘汰。
    private static let cache: NSCache<NSString, CachedKeys> = {
        let cache = NSCache<NSString, CachedKeys>()
        cache.countLimit = 1_024
        return cache
    }()

    private static func keys(for title: String) -> [String] {
        if let cached = cache.object(forKey: title as NSString) { return cached.values }
        var corrected = title
        for phrase in phraseReadings {
            for spelling in phrase.spellings {
                corrected = corrected.replacingOccurrences(of: spelling, with: " \(phrase.pinyin) ")
            }
        }
        var variants = [corrected]
        // “朝阳”可指向太阳或地名，保留两种合理读法，不对每个多音字枚举组合。
        for spelling in ["朝阳", "朝陽"] where corrected.contains(spelling) {
            variants = variants.flatMap { text in
                ["zhao yang", "chao yang"].map {
                    text.replacingOccurrences(of: spelling, with: " \($0) ")
                }
            }
        }
        var keys = Set<String>()
        for variant in variants {
            // 整段转换让系统结合上下文判音；词级纠正保留为拉丁音节，不逐字转换中文。
            guard let latin = variant.applyingTransform(.mandarinToLatin, reverse: false) else { continue }
            // 在去声调前保留 ü 的键盘 v 写法，原有 lu/nu 写法继续可用。
            let keyboardLatin = String(latin.map { character in
                "üǖǘǚǜÜǕǗǙǛ".contains(character) ? Character("v") : character
            })
            for spelling in Set([latin, keyboardLatin]) {
                let syllables = fold(spelling).split { !isASCIIAlphanumeric($0) }
                keys.insert(syllables.joined())
                keys.insert(String(syllables.compactMap(\.first)))
            }
        }
        keys.remove("")
        let result = Array(keys)
        cache.setObject(CachedKeys(result), forKey: title as NSString)
        return result
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_Hans"))
            .lowercased()
    }

    private static func isASCIIAlphanumeric(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber)
    }

    // 仅纠正常见且读音明确的词，不把单个多音字固定成一个读音；繁体词采用同样纠正。
    private static let phraseReadings: [(spellings: [String], pinyin: String)] = [
        (["长安", "長安"], "chang an"),
        (["长生", "長生"], "chang sheng"),
        (["长夜", "長夜"], "chang ye"),
        (["长歌", "長歌"], "chang ge"),
        (["长城", "長城"], "chang cheng"),
        (["成长", "成長"], "cheng zhang"),
        (["长大", "長大"], "zhang da"),
        (["重庆", "重慶"], "chong qing"),
        (["重生"], "chong sheng"),
        (["重逢"], "chong feng"),
        (["重返"], "chong fan"),
        (["重回"], "chong hui"),
        (["重新"], "chong xin"),
        (["重复", "重複"], "chong fu"),
        (["重要"], "zhong yao"),
        (["音乐", "音樂"], "yin yue"),
        (["乐章", "樂章"], "yue zhang"),
        (["快乐", "快樂"], "kuai le"),
        (["传记", "傳記"], "zhuan ji"),
        (["列传", "列傳"], "lie zhuan")
    ]
}
