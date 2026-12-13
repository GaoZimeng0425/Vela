import Foundation

// 抹密钥的正则规则表(ADR-0024 4.9 第 13 条)与对匹配的复核。规则按顺序套用:先带固定前缀的、再键值、最后是泛的长串。
// 写法上都是有界或单向的(不嵌套可变长的重复),单遍扫描,耗时与长度成线性(见 SecretRedactorTimingTests)。

extension SecretRedactor {
    /// 「值」的一个字符:可见 ASCII,不含空白、引号、反引号、逗号、分号、冒号、&、=(句子与中文键名后用)
    static let valueCharacter = #"[\x21\x23-\x25\x28-\x2B\x2D-\x39\x3C\x3E-\x5F\x61-\x7E]"#

    /// 键名:前后可带引号,中间必须含一个密钥字样(精确判断在 `isSecretKeyName`)。只有像密钥的键名才匹配——
    /// 不相干的键(user=…)不会吞掉同一行后面的「键=值」
    static let keyPattern = #"(?<![A-Za-z0-9_.\-])["']?((?i:[A-Za-z0-9_.\-]{0,40}?(?:pass|pwd|secret|token|credential|api[_.\-]?key|access[_.\-]?key|private[_.\-]?key|account[_.\-]?key|shared[_.\-]?access)[A-Za-z0-9_.\-]{0,40}))["']?"#

    /// 键与值之间:= : :,前后可有空白;冒号后紧跟 // 的是网址协议头,不算
    static let separatorPattern = #"[ \t]{0,8}[:=：](?!//)[ \t]{0,8}"#

    /// 成对的引号:值以开引号起头的,抹到配对的收引号为止(值里可以有空格、分号)
    static let quotePairs: [(open: String, close: String)] = [("\"", "\""), ("'", "'"), ("“", "”"), ("「", "」"), ("『", "』")]

    /// 键值规则先看块里有没有这些字样(小写),没有就跳过
    static let keyWords = ["pass", "pwd", "secret", "token", "key", "credential", "shared"]

    /// 中文键名
    static let chineseKeys = ["密码", "口令", "令牌", "密钥", "秘钥", "私钥"]

    static let rules: [Rule] = prefixedRules + headerRules + keyValueRules + sentenceRules + bareRules

    /// 各家带固定前缀的令牌与写法固定的串
    private static let prefixedRules: [Rule] = [
        // OpenAI / Anthropic、GitHub、Slack、AWS(长期 AKIA、临时 ASIA)、Google、GitLab
        rule(#"(?<![A-Za-z0-9])(?:sk-(?:ant-|proj-)?[A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9\-]{10,}|(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{30,}|glpat-[A-Za-z0-9_\-]{20,})"#,
             requires: ["sk-", "gh", "xox", "akia", "asia", "aiza", "glpat-"]),
        // Slack 的 webhook 网址:留前段,抹路径
        rule(#"(https://hooks\.slack\.com/services/)[A-Za-z0-9/_\-]{8,}"#, keep: 1, requires: ["hooks.slack.com"]),
        // 智谱:32 位十六进制 + . + 16 位
        rule(#"(?<![0-9A-Za-z])[0-9a-f]{32}\.[A-Za-z0-9]{16}(?![A-Za-z0-9])"#, requires: ["."]),
        // JWT 三段式
        rule(#"(?<![A-Za-z0-9_\-])eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, requires: ["eyj"]),
        // 网址里的账号密码(postgres://u:p@、redis://:p@,账号可空):只换密码
        rule(#"((?<![A-Za-z0-9+.\-])[A-Za-z][A-Za-z0-9+.\-]{1,20}://[^\s:/@]{0,256}:)[^\s/@]{1,256}(?=@)"#, keep: 1, requires: ["://"]),
    ]

    /// 请求头:Authorization(Bearer / Basic / Token / Digest)、单独的 Bearer、Cookie 里的会话号、Azure 的 SAS
    private static let headerRules: [Rule] = [
        rule(#"((?i:\bauthorization)[ \t]*[:=][ \t]*(?i:(?:bearer|basic|token|digest)[ \t]+)?)[A-Za-z0-9._~+/\-=:]{8,}"#, keep: 1, requires: ["authorization"]),
        rule(#"((?i:bearer)[ \t]{1,8})[A-Za-z0-9._~+/\-]{16,}=*"#, keep: 1, requires: ["bearer"]),
        rule(#"((?<![A-Za-z0-9_.\-])(?i:sessionid|session_id|session|sid|phpsessid|jsessionid|connect\.sid)=)[^;\s&"']{8,}"#, keep: 1, requires: ["sid=", "session"]),
        // SAS 本身带 &,整段抹到空白、引号或分号为止
        rule(#"((?<![A-Za-z0-9_.\-])(?i:sharedaccesssignature)[ \t]{0,8}[=:][ \t]{0,8})[^\s"';]+"#, keep: 1,
             requires: ["sharedaccesssignature"]),
    ]

    /// 键名 = / : 后的值:.env、JSON、YAML、网址查询。带引号的抹到配对的收引号;不带引号的抹到行尾或 & 为止
    private static let keyValueRules: [Rule] = quotePairs.map { pair in
        let close = NSRegularExpression.escapedPattern(for: pair.close)
        let open = NSRegularExpression.escapedPattern(for: pair.open)
        return rule("(" + keyPattern + separatorPattern + open + ")([^" + close + "\\r\\n]{1,512})(?=" + close + ")",
                    keep: 1, requires: keyWords, alsoRequires: [pair.open]) { text, match in
            isSecretKeyName(text.substring(with: match.range(at: 2))) && isSecretValue(text.substring(with: match.range(at: 3)))
        }
    } + [
        rule("(" + keyPattern + separatorPattern + #")([^\s"'“「『&][^&\r\n]{0,511})"#, keep: 1, requires: keyWords) { text, match in
            isSecretKeyName(text.substring(with: match.range(at: 2))) && isSecretValue(text.substring(with: match.range(at: 3)))
        },
    ]

    /// 说出来的写法:带空格的英文键名(API Key: …)、句子(the password is …)、中文键名(密码是 …、密码 …)
    private static let sentenceRules: [Rule] = [
        rule(#"((?i:\b(?:api|access|secret|private|account)[ _\-]key)[ \t]{0,4}(?:[:=：]|是|为)[ \t]{0,4}["'“「『]?)("# + valueCharacter + #"{6,512})"#,
             keep: 1, requires: ["key"]) { text, match in hasAlphanumeric(text.substring(with: match.range(at: 2))) },
        rule(#"((?i:\b(?:password|passphrase|passcode|token|secret|api key)[ \t]+(?:is|was)[ \t]+)["'“「『]?)("# + valueCharacter + #"{6,128})"#, keep: 1,
             requires: [" is ", " was "]) { text, match in
            looksLikeSecret(text.substring(with: match.range(at: 2)))
        },
        // 中文键名:带分隔符(是、为、冒号、等号)的,值是 6 位以上、带字母或数字的 ASCII;
        // 不带分隔符的,值要像密钥(字母数字混合,或 12 位以上)
        rule(#"((?:密码|口令|令牌|密钥|秘钥|私钥)[ \t]{0,4}((?:[:=：]|是|为)?)[ \t]{0,4}["'“「『]?)("# + valueCharacter + #"{6,512})"#,
             keep: 1, requires: chineseKeys) { text, match in
            let value = text.substring(with: match.range(at: 3))
            return match.range(at: 2).length > 0 ? hasAlphanumeric(value) : looksLikeSecret(value)
        },
    ]

    /// 没有键名、只看长相的串
    private static let bareRules: [Rule] = [
        // AWS secret:恰好 40 位、可带 / +,大小写数字俱全;前后不接路径字符,不含 //、不以 / 开头
        rule(#"(?<![A-Za-z0-9/+=._\-])[A-Za-z0-9/+]{40}(?![A-Za-z0-9/+=._\-])"#) { text, match in
            let token = text.substring(with: match.range)
            return isMixed(token) && !token.hasPrefix("/") && !token.contains("//")
        },
        // 32 位以上、大小写字母与数字都有的长串(含 +;不含 /,免得抹掉路径)
        rule(#"(?<![A-Za-z0-9_\-+])[A-Za-z0-9_\-+]{32,}={0,2}"#) { text, match in isMixed(text.substring(with: match.range)) },
    ]

    /// 键名末段是这些的不是密钥本身(password_length、token_type、api_key_name、secret_file……)
    static let nonSecretTails: Set<String> = ["count", "length", "len", "min", "max", "required", "enabled", "type", "name",
                                              "file", "path", "hint", "id", "url", "expiry", "expires", "ttl", "policy"]

    /// 键名是不是密钥一类:按 _ - . 与小写→大写处切段;末段是数量、开关、类型这类的不算;
    /// 一段、相邻两段或三段拼起来在名单里才算(DB_PASSWORD、OPENAI_API_KEY、AccountKey、SharedAccessSignature)
    static func isSecretKeyName(_ key: String) -> Bool {
        let parts = segments(key)
        guard let last = parts.last, !nonSecretTails.contains(last) else { return false }
        let single: Set<String> = ["password", "passwd", "pwd", "passcode", "passphrase", "secret", "token", "apikey",
                                   "accesskey", "secretkey", "privatekey", "accountkey", "credential", "credentials"]
        let joined: Set<String> = ["apikey", "accesskey", "secretkey", "privatekey", "accountkey", "sharedaccesskey",
                                   "sharedaccesssignature"]
        if parts.contains(where: single.contains) { return true }
        let pairs = zip(parts, parts.dropFirst()).map { $0 + $1 }
        let triples = zip(pairs, parts.dropFirst(2)).map { $0 + $1 }
        return (pairs + triples).contains(where: joined.contains)
    }

    /// 键名切段(小写)
    static func segments(_ key: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var previous: Character?
        for character in key {
            if character == "_" || character == "-" || character == "." {
                parts.append(current)
                current = ""
            } else {
                if character.isUppercase, previous?.isLowercase == true {
                    parts.append(current)
                    current = ""
                }
                current.append(character)
            }
            previous = character
        }
        parts.append(current)
        return parts.filter { !$0.isEmpty }.map { $0.lowercased() }
    }

    /// 键值里的值像不像密钥:至少 4 个字;不是 true/false/null/none 这类;不是不到 8 位的纯数字;不是已经抹过的占位符
    static func isSecretValue(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard value.count >= 4, !value.hasPrefix(placeholder) else { return false }
        guard !["true", "false", "null", "none", "nil", "undefined", "yes", "no"].contains(value.lowercased()) else { return false }
        return !(value.count < 8 && value.allSatisfy(\.isASCIIDigitCharacter))
    }

    /// 没有分隔符或在句子里时,值要像密钥:字母数字混合,或 12 位以上
    static func looksLikeSecret(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        let letters = scalars.contains { ("A"..."Z").contains($0) || ("a"..."z").contains($0) }
        let digits = scalars.contains { ("0"..."9").contains($0) }
        return (letters && digits) || value.count >= 12
    }
}

extension Character {
    var isASCIIDigitCharacter: Bool { ("0"..."9").contains(self) }
}
