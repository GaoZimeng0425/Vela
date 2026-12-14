import Foundation

/// 写进记忆之前抹掉看着像密钥的字符串(ADR-0024 4.9 第 13 条):换成占位符,其余逐字照存。
/// 三类记忆都过这一道(逐字段抹,再拼成 Markdown);一行说明取自抹过之后的文本。
/// 误抹(一段正常的长字符串长得像密钥)是接受的代价;但中文句子不该被抹——值只认可见 ASCII。
///
/// 性能:私钥块按标记成对截取(不用正则);其余正则都是有界或单向的写法,再按行切块(每块不超过 `chunkLimit`)
/// 逐块套用,任何输入的耗时都与长度成线性。
public enum SecretRedactor {
    /// 占位符
    public static let placeholder = "〔已抹掉的密钥〕"

    /// 正则按块套用,一块最多这么多 UTF-16 单元(按行切;单行超长时硬切)
    static let chunkLimit = 16 * 1024

    /// 工作量计数(只给测试看):每次查找记一次调用,并记这次查找至少扫过的 UTF-16 单元数——找到了记到匹配末尾,
    /// 没找到记到查找范围末尾。默认测试集据此确定性地断言「工作量随输入长度线性」,不量墙钟。
    /// 它是下界:量不到正则引擎在一次查找里的回溯(那部分由 `VELA_PERF_TESTS=1` 下的耗时套件管)
    final class Workload: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = (calls: 0, scanned: 0)
        var calls: Int { lock.withLock { counts.calls } }
        var scanned: Int { lock.withLock { counts.scanned } }
        func record(scanned units: Int) {
            lock.withLock {
                counts.calls += 1
                counts.scanned += units
            }
        }
    }

    /// 当前任务上的工作量计数;nil(平时)不记
    @TaskLocal static var workload: Workload?

    /// 抹掉密钥后的文本;没有像密钥的就原样返回
    public static func redact(_ text: String) -> String {
        let withoutKeys = redactPrivateKeyBlocks(text)
        return chunks(withoutKeys).map { chunk in
            // 预筛查在原块上做(规则只往里换占位符,不会添出新的字样);每个字样每块只查一次
            let present = presentWords(in: chunk)
            return rules.reduce(chunk) { current, rule in
                guard rule.applies(present: present) else { return current }
                return apply(rule, to: current)
            }
        }.joined()
    }

    /// 各规则预筛用到的全部字样:小写的按小写块查,原样的按原块查
    private static let screeningWords: (lowercased: [String], verbatim: [String]) = (
        Array(Set(rules.flatMap { $0.requires ?? [] })), Array(Set(rules.flatMap { $0.alsoRequires ?? [] })))

    /// 这一块里出现了哪些预筛字样(先拷成真 NSString,查子串才快)
    static func presentWords(in chunk: String) -> Set<String> {
        let original = NSString(string: chunk)
        let lower = NSString(string: chunk.lowercased())
        // 逐码元比(.literal):不做 Unicode 等价折算,快得多
        let lowered = screeningWords.lowercased.filter { lower.range(of: $0, options: .literal).location != NSNotFound }
        let verbatim = screeningWords.verbatim.filter { original.range(of: $0, options: .literal).location != NSNotFound }
        return Set(lowered + verbatim)
    }

    // MARK: - 私钥块(PEM / PGP)

    /// `-----BEGIN <…PRIVATE KEY…>-----` 到配对的 `-----END …-----`;没有 END 的抹到文末(半截私钥也是私钥)。
    /// 只认标签里带 PRIVATE KEY 的块,证书、公钥不动。
    static func redactPrivateKeyBlocks(_ text: String) -> String {
        let begin = "-----BEGIN "
        var result = ""
        var cursor = text.startIndex
        while let start = text.range(of: begin, range: cursor..<text.endIndex) {
            workload?.record(scanned: text.utf16.distance(from: cursor, to: start.upperBound))
            let labelEnd = text.range(of: "-----", range: start.upperBound..<(text.index(start.upperBound, offsetBy: 64, limitedBy: text.endIndex) ?? text.endIndex))
            guard let labelEnd, text[start.upperBound..<labelEnd.lowerBound].contains("PRIVATE KEY") else {
                result += text[cursor..<start.upperBound]
                cursor = start.upperBound
                continue
            }
            let label = text[start.upperBound..<labelEnd.lowerBound]
            result += text[cursor..<start.lowerBound] + placeholder
            if let end = privateKeyEnd(in: text, from: labelEnd.upperBound, label: label) {
                cursor = end.upperBound
            } else {
                return result
            }
        }
        workload?.record(scanned: text.utf16.distance(from: cursor, to: text.endIndex))
        return result + text[cursor...]
    }

    /// 从 `from` 起往后只扫一遍,取第一个能配对的 -----END …-----:标签与 BEGIN 相同,或标签里带 PRIVATE KEY
    /// (手抄、改过的块首尾标签对不上)。只往前走、不回头重扫,配上之后调用方从它之后接着找——整段文本合起来只扫一遍
    static func privateKeyEnd(in text: String, from: String.Index, label: Substring) -> Range<String.Index>? {
        var cursor = from
        while let start = text.range(of: "-----END ", range: cursor..<text.endIndex) {
            workload?.record(scanned: text.utf16.distance(from: cursor, to: start.upperBound))
            let limit = text.index(start.upperBound, offsetBy: 64, limitedBy: text.endIndex) ?? text.endIndex
            if let close = text.range(of: "-----", range: start.upperBound..<limit) {
                let endLabel = text[start.upperBound..<close.lowerBound]
                if endLabel == label || endLabel.contains("PRIVATE KEY") { return start.lowerBound..<close.upperBound }
            }
            cursor = start.upperBound
        }
        workload?.record(scanned: text.utf16.distance(from: cursor, to: text.endIndex))
        return nil
    }

    // MARK: - 正则

    /// 一条规则:整段匹配换成占位符;`keep` 不为 nil 时保留这一组(键名、分隔符、网址前段),只换其后;
    /// `accept` 对匹配再核一遍(键名是不是密钥一类、值像不像密钥),不认的原样留着。
    /// 匹配被 `accept` 否掉时,不让它占住整段:从保留组(键名 + 分隔符)之后接着找,值里若还有「键=值」照样抹
    /// (`password_hint=dog password=…`);没有保留组的从匹配末尾接着找。
    /// 建好后只读(NSRegularExpression 匹配是线程安全的),所以可以跨线程共用。
    struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        let keep: Int?
        let accept: (@Sendable (NSString, NSTextCheckingResult) -> Bool)?
        /// 块里(小写后)含有其中之一才套这条规则;nil = 总是套。键值规则据此跳过没有密钥字样的块,
        /// 「键=值」成串而键名都不相干的输入不必逐个核对
        let requires: [String]?
        /// 另外还得含有其中之一(大小写照原样比;nil = 不另要求)。带引号的键值规则据此要求块里有那种开引号
        let alsoRequires: [String]?

        /// 这一块值不值得套这条规则
        /// `present`:这一块里出现了的字样(`requires` 按小写比,`alsoRequires` 按原样比,见 `presentWords`)
        func applies(present: Set<String>) -> Bool {
            (requires?.contains(where: present.contains) ?? true) && (alsoRequires?.contains(where: present.contains) ?? true)
        }
    }

    static func rule(_ pattern: String, keep: Int? = nil, requires: [String]? = nil, alsoRequires: [String]? = nil,
                             accept: (@Sendable (NSString, NSTextCheckingResult) -> Bool)? = nil) -> Rule {
        // 规则是写死的常量,编不过是代码错误
        Rule(regex: try! NSRegularExpression(pattern: pattern), keep: keep, accept: accept, requires: requires, alsoRequires: alsoRequires)
    }

    static func hasAlphanumeric(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
    }

    static func isMixed(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        return scalars.contains { ("A"..."Z").contains($0) } && scalars.contains { ("a"..."z").contains($0) }
            && scalars.contains { ("0"..."9").contains($0) }
    }

    /// 逐个找(`firstMatch` 往后推进):接受的换成占位符,从匹配末尾接着找;否掉的从保留组之后(没有保留组从匹配末尾)接着找。
    /// 透明边界、不锚定边界:从中间接着找时,前看后看与 ^ 都按整块文本判,不把起点当成行首或文本开头
    static func apply(_ rule: Rule, to text: String) -> String {
        let source = text as NSString
        let length = source.length
        var result = ""
        var copied = 0
        var location = 0
        while location < length, let match = rule.regex.firstMatch(
            in: text, options: [.withTransparentBounds, .withoutAnchoringBounds],
            range: NSRange(location: location, length: length - location)) {
            let end = match.range.location + match.range.length
            workload?.record(scanned: end - location)
            if let accept = rule.accept, !accept(source, match) {
                let kept = rule.keep.map { match.range(at: $0) }.flatMap { $0.location == NSNotFound ? nil : $0.location + $0.length }
                location = max(kept ?? end, match.range.location + 1)
                continue
            }
            result += source.substring(with: NSRange(location: copied, length: match.range.location - copied))
            if let keep = rule.keep, match.range(at: keep).location != NSNotFound {
                result += source.substring(with: match.range(at: keep))
            }
            result += placeholder
            copied = end
            location = max(end, match.range.location + 1)
        }
        // 最后一次没找到:扫到了块尾
        if location < length { workload?.record(scanned: length - location) }
        guard copied > 0 else { return text }
        return result + source.substring(from: copied)
    }

    /// 保留组之后到匹配末尾的那段(值)
    static func valueAfterKeep(_ text: NSString, _ match: NSTextCheckingResult, keep: Int) -> String {
        let kept = match.range(at: keep)
        let start = kept.location == NSNotFound ? match.range.location : kept.location + kept.length
        return text.substring(with: NSRange(location: start, length: match.range.location + match.range.length - start))
    }

    /// 按行切块,一块不超过 `chunkLimit` 个 UTF-16 单元:窗口里最后一个换行之后切;窗口里没有换行(单行超长)就在
    /// 窗口末尾往回找到字符边界硬切。按 UTF-16 下标走,不逐字符遍历
    static func chunks(_ text: String) -> [String] {
        let units = text.utf16
        guard units.count > chunkLimit else { return [text] }
        var result: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            guard let windowEnd = units.index(start, offsetBy: chunkLimit, limitedBy: text.endIndex), windowEnd < text.endIndex else {
                result.append(String(text[start...]))
                break
            }
            var cut = windowEnd
            if let newline = units[start..<windowEnd].lastIndex(of: 0x0A) { cut = units.index(after: newline) }
            while cut > start, String.Index(cut, within: text) == nil { cut = units.index(before: cut) }
            if cut == start { cut = text.index(after: start) }
            result.append(String(text[start..<cut]))
            start = cut
        }
        return result
    }
}
