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

    /// 一条规则的置信(ADR-0040 第 3 节第 4 条):高 = 认出来的几乎真是密钥——带固定前缀的、
    /// 键值式的、请求头、说出来的键名、私钥块;低 = 只看长相的裸长串(恰好 40 位、32 位以上
    /// 大小写数字混合),误伤多。门 A(存金库、换引用)只对高置信做;落盘抹除全部规则都做
    public enum Confidence: Comparable, Sendable {
        case low
        case high
    }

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

    /// 这次替换里插进文本的引用。后套的规则不再碰以它们起头的值——否则 `password="sk-…"` 先被前缀规则
    /// 换成引用,键值规则会把引用再包一层。只记引用,不记占位符:落盘抹除(`redact(_:)`,全换成占位符)的行为
    /// 要与以前逐字相同,占位符之后怎么处理照旧——有 `accept` 的规则靠 `isSecretValue` 拒收,没有 `accept` 的
    /// 宽值规则(网址密码、`sig=`、`SharedAccessSignature=`)照旧把「占位符 + 后缀」整段再抹一遍。
    /// 只在单次替换的顺序执行里用(规则逐条套、块与块串行),不跨线程
    final class Insertions {
        private var marks: [String] = []

        var count: Int { marks.count }

        /// 空串不记:它会让所有值都算「受保护」;占位符也不记(见上)
        func insert(_ mark: String) {
            // 记过的不再记:同一个密钥重复几千次时,每处都要拿全部记号比一遍,追加下去就成了平方级
            guard !mark.isEmpty, mark != placeholder, !marks.contains(mark) else { return }
            marks.append(mark)
        }

        /// 这个将要被换的值是否以某个插进去的串起头(是就跳过,原样留着)
        /// 文本里本来就有的引用也算(见 `ReferenceShield`)。引用后面还紧贴着字母数字的不算:那是同一个值没换完的
        /// 后半截(网址密码恰好以某家令牌的样子开头),放过去就漏了
        func protects(_ value: String) -> Bool {
            let mark = marks.first(where: value.hasPrefix)
                ?? (value.hasPrefix(ReferenceShield.opening) ? value.prefix { String($0) != ReferenceShield.closing } + ReferenceShield.closing : nil)
            guard let mark else { return false }
            let glued = value.dropFirst(mark.count).prefix { $0.isASCII && !$0.isWhitespace && !",;\"'&|".contains($0) }
            return !hasAlphanumeric(String(glued))
        }
    }

    /// 抹掉密钥后的文本;没有像密钥的就原样返回。等价于「全部规则、全换成占位符」,
    /// 与逐字定制的入口走同一条路(见 `replacingSecrets`)
    public static func redact(_ text: String) -> String {
        replacingSecrets(in: text) { _ in placeholder }
    }

    /// 「认出来」与「换成什么」分开的入口(ADR-0040 批次 1):对每个认出来的密钥值调一次
    /// `replacement`,返回的新串插到值的位置(门 A 用它把密钥存进金库后换成引用);返回 nil =
    /// 这一条不换,原样留着,同一处后面的密钥照常往下找。`minimumConfidence` 圈规则:门 A 只对
    /// 高置信做引用,低置信的裸长串留给落盘时的抹除(`redact(_:)` 即默认值下的占位符版本)。
    /// 换进来的串受保护:后套的规则不再碰以它起头的值;只是夹在值里(不是起头)的不保护,闭包照样拿到
    /// 整段——门 A 会把这种值再存一条,它的真值里带着另一个引用,门 B 取真值时要再解一层(ADR-0040 实施记录)。
    /// 闭包应返回有辨识度的串(引用、占位符),
    /// 返回空串按删掉处理、不受保护
    public static func replacingSecrets(
        in text: String,
        minimumConfidence: Confidence = .low,
        using replacement: (_ secret: String) -> String?
    ) -> String {
        let inserted = Insertions()
        // 引用先换成规则认不出的样子再套规则,给闭包看的值、它给回来的串各换一次,最后整段换回来
        func shielded(_ value: String) -> String? {
            replacement(ReferenceShield.lower(value)).map(ReferenceShield.raise)
        }
        let withoutKeys = redactPrivateKeyBlocks(ReferenceShield.raise(text), using: shielded, tracking: inserted)
        let applicable = rules.filter { $0.confidence >= minimumConfidence }
        return ReferenceShield.lower(chunks(withoutKeys).map { chunk in
            // 预筛查在原块上做:规则按原块的文字决定套不套,换进去的占位符或引用不会让哪条规则因为多出字样而被套上
            let present = presentWords(in: chunk)
            return applicable.reduce(chunk) { current, rule in
                guard rule.applies(present: present) else { return current }
                return apply(rule, to: current, using: shielded, tracking: inserted)
            }
        }.joined())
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

    /// `-----BEGIN <…PRIVATE KEY…>-----` 到配对的 `-----END …-----`;没有 END 的算到文末(半截私钥也是私钥)。
    /// 只认标签里带 PRIVATE KEY 的块,证书、公钥不动。整块交给 `replacement`(闭包拒绝就原样留着)。
    /// 私钥块是高置信,任何置信门槛下都过这一道
    static func redactPrivateKeyBlocks(
        _ text: String,
        using replacement: (String) -> String?,
        tracking inserted: Insertions
    ) -> String {
        let begin = "-----BEGIN "
        var result = ""
        var cursor = text.startIndex
        while let start = text.range(of: begin, range: cursor..<text.endIndex) {
            workload?.record(scanned: text.utf16.distance(from: cursor, to: start.upperBound))
            let labelEnd = text.range(
                of: "-----",
                range: start.upperBound..<(text.index(start.upperBound, offsetBy: 64, limitedBy: text.endIndex) ?? text.endIndex))
            guard let labelEnd, text[start.upperBound..<labelEnd.lowerBound].contains("PRIVATE KEY") else {
                result += text[cursor..<start.upperBound]
                cursor = start.upperBound
                continue
            }
            let label = text[start.upperBound..<labelEnd.lowerBound]
            let blockEnd = privateKeyEnd(in: text, from: labelEnd.upperBound, label: label).map { $0.upperBound } ?? text.endIndex
            let block = text[start.lowerBound..<blockEnd]
            result += text[cursor..<start.lowerBound]
            if let mark = replacement(String(block)) {
                result += mark
                inserted.insert(mark)
            } else {
                result += block
            }
            cursor = blockEnd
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

    /// 一条规则:整段匹配交给替换(占位符或引用);`keep` 不为 nil 时保留这一组(键名、分隔符、网址前段),只换其后;
    /// `accept` 对匹配再核一遍(键名是不是密钥一类、值像不像密钥),不认的原样留着。
    /// 匹配被否掉时(accept 不过、替换闭包拒绝),不让它占住整段:从保留组(键名 + 分隔符)之后接着找,
    /// 值里若还有「键=值」照样抹(`password_hint=dog password=…`);没有保留组的从匹配末尾接着找。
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
        /// 这条规则认得有多准(见 `Confidence`)
        let confidence: Confidence

        /// 这一块值不值得套这条规则
        /// `present`:这一块里出现了的字样(`requires` 按小写比,`alsoRequires` 按原样比,见 `presentWords`)
        func applies(present: Set<String>) -> Bool {
            (requires?.contains(where: present.contains) ?? true) && (alsoRequires?.contains(where: present.contains) ?? true)
        }
    }

    static func rule(_ pattern: String, keep: Int? = nil, requires: [String]? = nil, alsoRequires: [String]? = nil,
                     confidence: Confidence = .high,
                     accept: (@Sendable (NSString, NSTextCheckingResult) -> Bool)? = nil) -> Rule {
        Rule(
            // 规则是写死的常量,编不过是代码错误
            // swiftlint:disable:next force_try
            regex: try! NSRegularExpression(pattern: pattern),
            keep: keep,
            accept: accept,
            requires: requires,
            alsoRequires: alsoRequires,
            confidence: confidence)
    }

    static func hasAlphanumeric(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
    }

    static func isMixed(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        return scalars.contains { ("A"..."Z").contains($0) } && scalars.contains { ("a"..."z").contains($0) }
            && scalars.contains { ("0"..."9").contains($0) }
    }

    /// 逐个找(`firstMatch` 往后推进):接受的交给 `replacement`(闭包拒绝同否掉处理),从匹配末尾接着找;
    /// 否掉的、闭包拒绝的、值以已插进去的串起头的,都从保留组之后(没有保留组从匹配末尾)接着找。
    /// 透明边界、不锚定边界:从中间接着找时,前看后看与 ^ 都按整块文本判,不把起点当成行首或文本开头
    static func apply(
        _ rule: Rule,
        to text: String,
        using replacement: (String) -> String?,
        tracking inserted: Insertions
    ) -> String {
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
                location = advanceAfterRejection(rule, match: match, end: end)
                continue
            }
            // 这次要换成什么:保留组之外的那段(没有保留组就是整段),与原来占位符盖住的范围一致
            let value = rule.keep.map { valueAfterKeep(source, match, keep: $0) } ?? source.substring(with: match.range)
            if inserted.protects(value) {
                location = advanceAfterRejection(rule, match: match, end: end)
                continue
            }
            guard let mark = replacement(value) else {
                location = advanceAfterRejection(rule, match: match, end: end)
                continue
            }
            result += source.substring(with: NSRange(location: copied, length: match.range.location - copied))
            if let keep = rule.keep, match.range(at: keep).location != NSNotFound {
                result += source.substring(with: match.range(at: keep))
            }
            result += mark
            inserted.insert(mark)
            copied = end
            location = max(end, match.range.location + 1)
        }
        // 最后一次没找到:扫到了块尾
        if location < length { workload?.record(scanned: length - location) }
        guard copied > 0 else { return text }
        return result + source.substring(from: copied)
    }

    /// 匹配没被换掉(accept 不过、闭包拒绝、值已被前面的替换保护)之后从哪接着找:
    /// 有保留组就从它之后(值里若还有「键=值」照样找),没有就从匹配末尾
    private static func advanceAfterRejection(_ rule: Rule, match: NSTextCheckingResult, end: Int) -> Int {
        let kept = rule.keep.map { match.range(at: $0) }.flatMap { $0.location == NSNotFound ? nil : $0.location + $0.length }
        return max(kept ?? end, match.range.location + 1)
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
