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

    /// 抹掉密钥后的文本;没有像密钥的就原样返回
    public static func redact(_ text: String) -> String {
        let withoutKeys = redactPrivateKeyBlocks(text)
        return chunks(withoutKeys).map { chunk in
            let lower = chunk.lowercased()
            return rules.reduce(chunk) { current, rule in
                guard rule.requires?.contains(where: lower.contains) ?? true else { return current }
                return apply(rule, to: current)
            }
        }.joined()
    }

    // MARK: - 私钥块(PEM / PGP)

    /// `-----BEGIN <…PRIVATE KEY…>-----` 到配对的 `-----END …-----`;没有 END 的抹到文末(半截私钥也是私钥)。
    /// 只认标签里带 PRIVATE KEY 的块,证书、公钥不动。
    static func redactPrivateKeyBlocks(_ text: String) -> String {
        let begin = "-----BEGIN "
        var result = ""
        var cursor = text.startIndex
        while let start = text.range(of: begin, range: cursor..<text.endIndex) {
            let labelEnd = text.range(of: "-----", range: start.upperBound..<(text.index(start.upperBound, offsetBy: 64, limitedBy: text.endIndex) ?? text.endIndex))
            guard let labelEnd, text[start.upperBound..<labelEnd.lowerBound].contains("PRIVATE KEY") else {
                result += text[cursor..<start.upperBound]
                cursor = start.upperBound
                continue
            }
            let label = text[start.upperBound..<labelEnd.lowerBound]
            result += text[cursor..<start.lowerBound] + placeholder
            if let end = text.range(of: "-----END \(label)-----", range: labelEnd.upperBound..<text.endIndex) {
                cursor = end.upperBound
            } else {
                return result
            }
        }
        return result + text[cursor...]
    }

    // MARK: - 正则

    /// 一条规则:整段匹配换成占位符;`keep` 不为 nil 时保留这一组(键名、分隔符、网址前段),只换其后;
    /// `accept` 对匹配再核一遍(键名是不是密钥一类、值像不像密钥),不认的原样留着。
    /// 一条规则一次扫完(`matches(in:)`),不逐个重起——重起一次的开销是常数,但「键=值」成串时会乘上成千上万次。
    /// 建好后只读(NSRegularExpression 匹配是线程安全的),所以可以跨线程共用。
    private struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        let keep: Int?
        let accept: (@Sendable (NSString, NSTextCheckingResult) -> Bool)?
        /// 块里(小写后)含有其中之一才套这条规则;nil = 总是套。键值规则据此跳过没有密钥字样的块,
        /// 「键=值」成串而键名都不相干的输入不必逐个核对
        let requires: [String]?
    }

    private static func rule(_ pattern: String, keep: Int? = nil, requires: [String]? = nil,
                             accept: (@Sendable (NSString, NSTextCheckingResult) -> Bool)? = nil) -> Rule {
        // 规则是写死的常量,编不过是代码错误
        Rule(regex: try! NSRegularExpression(pattern: pattern), keep: keep, accept: accept, requires: requires)
    }

    /// 密钥一类键名里必有的字样(`isSecretKeyName` 名单的小写片段)
    private static let keyWords = ["pass", "pwd", "secret", "token", "key", "credential"]

    /// 键值里的「值」:可见 ASCII,不含空白、引号、反引号、逗号、分号、冒号、&(网址查询到 & 为止)、=(base64 的尾巴另算)。
    /// 不含分隔符(: =):一个不相干的键吞不掉后面的「键=值」(user=bob&token=… 各是各的);
    /// 代价是 x=password=… 这种连写只认第一个键,里面套着的不认
    private static let value = #"[\x21\x23-\x25\x28-\x2B\x2D-\x39\x3C\x3E-\x5F\x61-\x7E]"#

    private static let rules: [Rule] = [
        // 各家带固定前缀的令牌:OpenAI / Anthropic、GitHub、Slack、AWS(长期 AKIA、临时 ASIA)、Google、GitLab
        rule(#"(?<![A-Za-z0-9])(?:sk-(?:ant-|proj-)?[A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9\-]{10,}|(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{30,}|glpat-[A-Za-z0-9_\-]{20,})"#),
        // Slack 的 webhook 网址:留前段,抹路径
        rule(#"(https://hooks\.slack\.com/services/)[A-Za-z0-9/_\-]{8,}"#, keep: 1),
        // 智谱:32 位十六进制 + . + 16 位
        rule(#"(?<![0-9A-Za-z])[0-9a-f]{32}\.[A-Za-z0-9]{16}(?![A-Za-z0-9])"#),
        // JWT 三段式
        rule(#"(?<![A-Za-z0-9_\-])eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#),
        // 网址里的账号密码(postgres://u:p@、https://u:p@):只换密码
        rule(#"((?<![A-Za-z0-9+.\-])[A-Za-z][A-Za-z0-9+.\-]{1,20}://[^\s:/@]{1,256}:)[^\s/@]{1,256}(?=@)"#, keep: 1),
        // Authorization: Bearer <令牌>
        rule(#"((?i:bearer)[ \t]{1,8})[A-Za-z0-9._~+/\-]{16,}=*"#, keep: 1),
        // 键名 = / : 后的值:.env(DB_PASSWORD=…)、JSON("api_key": "…")、YAML(token: …)、网址查询(?token=…&)。
        // 冒号后紧跟 // 的是网址的协议头,不算键值
        rule(#"((?<![A-Za-z0-9_.\-])["']?([A-Za-z][A-Za-z0-9_.\-]{0,63})["']?[ \t]{0,8}[:=：](?!//)[ \t]{0,8}["']?)("# + value + #"{4,512}={0,3})"#,
             keep: 1, requires: keyWords) { text, match in isSecretKeyName(text.substring(with: match.range(at: 2))) },
        // 带空格的英文键名(API Key: …、Access Key 是 …):要有分隔符
        rule(#"((?i:\b(?:api|access|secret|private)[ _\-]key)[ \t]{0,4}(?:[:=：]|是|为)[ \t]{0,4}["'“]?)("# + value + #"{6,512})"#,
             keep: 1, requires: ["key"]) { text, match in hasAlphanumeric(text.substring(with: match.range(at: 2))) },
        // 中文键名(密码是 xxx、密码 xxx、令牌:xxx):值是 6 位以上、带字母或数字的 ASCII
        rule(#"((?:密码|口令|令牌|密钥|秘钥|私钥)[ \t]{0,4}(?:[:=：]|是|为)?[ \t]{0,4}["'“]?)("# + value + #"{6,512})"#,
             keep: 1) { text, match in hasAlphanumeric(text.substring(with: match.range(at: 2))) },
        // 32 位以上、大小写字母与数字都有的长串(含 AWS secret 里的 +;不含 /,免得抹掉路径)
        rule(#"(?<![A-Za-z0-9_\-+])[A-Za-z0-9_\-+]{32,}={0,2}"#) { text, match in
            isMixed(text.substring(with: match.range))
        },
    ]

    /// 键名是不是密钥一类:按 _ - . 与小写→大写处切段,段或相邻两段拼起来在名单里
    static func isSecretKeyName(_ key: String) -> Bool {
        var segments: [String] = []
        var current = ""
        var previous: Character?
        for character in key {
            if character == "_" || character == "-" || character == "." {
                segments.append(current)
                current = ""
            } else {
                if character.isUppercase, previous?.isLowercase == true {
                    segments.append(current)
                    current = ""
                }
                current.append(character)
            }
            previous = character
        }
        segments.append(current)
        let lower = segments.filter { !$0.isEmpty }.map { $0.lowercased() }
        let single: Set<String> = ["password", "passwd", "pwd", "passcode", "passphrase", "secret", "token", "apikey",
                                   "accesskey", "secretkey", "privatekey", "credential", "credentials"]
        let pairs: Set<String> = ["apikey", "accesskey", "secretkey", "privatekey"]
        return lower.contains(where: single.contains) || zip(lower, lower.dropFirst()).contains { pairs.contains($0 + $1) }
    }

    static func hasAlphanumeric(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
    }

    static func isMixed(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        return scalars.contains { ("A"..."Z").contains($0) } && scalars.contains { ("a"..."z").contains($0) }
            && scalars.contains { ("0"..."9").contains($0) }
    }

    private static func apply(_ rule: Rule, to text: String) -> String {
        let source = text as NSString
        var result = ""
        var copied = 0
        for match in rule.regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            if let accept = rule.accept, !accept(source, match) { continue }
            result += source.substring(with: NSRange(location: copied, length: match.range.location - copied))
            if let keep = rule.keep, match.range(at: keep).location != NSNotFound {
                result += source.substring(with: match.range(at: keep))
            }
            result += placeholder
            copied = match.range.location + match.range.length
        }
        guard copied > 0 else { return text }
        return result + source.substring(from: copied)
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
