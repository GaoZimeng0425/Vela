import Foundation

// 抹密钥的正则规则表(ADR-0024 4.9 第 13 条)与对匹配的复核。规则按顺序套用:先带固定前缀的、再键值、最后是泛的长串。
// 写法上都是有界或单向的(不嵌套可变长的重复),单遍扫描,耗时与长度成线性(见 SecretRedactorTimingTests)。
// 置信(ADR-0040 第 3 节第 4 条):固定前缀、键值式、请求头、说出来的键名都是高置信(默认);
// 最后两条裸串(恰好 40 位、32 位以上混合)只看长相、误伤多,是低置信——门 A 只对高置信做引用。
//
// 已知取舍(不抹或误抹,接受):
// - 命令行参数 `--password Hunter22abc`、`-p Hunter22abc` 不抹:键与值之间只有空格,与普通句子分不开;
// - 不带分隔符的英文写法(`password Hunter22abc`)不抹,理由同上(中文键名另有规则);
// - 代码片段会误抹:`password = getPassword()`、`token: config.token` 的右边按值换成占位符;
// - YAML 多行值最多抹 500 行,第 501 行起原样保留(正常的私钥、证书链到不了这个长度);
// - 网址的密码段不收 ? 和 #(那是查询与片段的起头),`postgres://u:pa#ss123@host/db` 不抹——RFC 要求密码里的这两个字符百分号编码;
// - `secret_id` / `SecretId` 按密钥抹,AWS 的 `SecretId: arn:aws:secretsmanager:…` 会被误抹(抹掉的是 ARN 标识,不是密钥)。

extension SecretRedactor {
    /// 「值」的一个字符:可见 ASCII,不含空白、引号、反引号、逗号、分号、冒号、&、=(句子与中文键名后用)
    static let valueCharacter = #"[\x21\x23-\x25\x28-\x2B\x2D-\x39\x3C\x3E-\x5F\x61-\x7E]"#

    /// 键名:前后可带引号,中间必须含一个密钥字样(精确判断在 `isSecretKeyName`)。只有像密钥的键名才匹配——
    /// 不相干的键(user=…)不会吞掉同一行后面的「键=值」
    static let keyPattern = #"(?<![A-Za-z0-9_.\-])["']?((?i:[A-Za-z0-9_.\-]{0,40}?(?:pass|pwd|secret|token|credential|api[_.\-]?key|access[_.\-]?key|private[_.\-]?key|account[_.\-]?key|shared[_.\-]?access)[A-Za-z0-9_.\-]{0,40}))["']?"#

    /// 键与值之间:= : : ＝,前后可有空白;冒号后紧跟 // 的是网址协议头,不算
    static let separatorPattern = #"[ \t]{0,8}[:=：＝](?!//)[ \t]{0,8}"#

    /// 句中不带引号的值的一个字符:可见 ASCII,到空白、引号、逗号、分号、竖线、& 为止(日志行、表格行、命令串里不吞后文)
    static let inlineValueCharacter = #"[\x21\x23-\x25\x28-\x2B\x2D-\x3A\x3C-\x7B\x7D\x7E]"#

    /// YAML 块头:| 或 >,可带缩进指示符与保留指示符(|2、>-、|+1),后面可有空白与 # 注释,到行尾为止
    static let blockIndicatorPattern = #"[|>](?:[1-9][+\-]?|[+\-][1-9]?)?[ \t]*+(?:#[^\r\n]*+)?"#

    /// 行首不带引号的值(.env、YAML 行):可见 ASCII 起头,抹到行尾、行尾注释(空白 + #)或 & 之前;中间的空白后面
    /// 若跟着下一个「键=」「键:」就停(一行里几对键值,不连后面的一起吞)。整段只认 ASCII,夹着中文的不按行首抹(交给句中规则)。
    /// 真正的 YAML 块头(`password: |`、`| # 注释`)由多行值规则管,这里用负向前瞻跳过(免得每个块头都先匹配再被否掉);
    /// `password: |Hunter22abc` 不是块头,照抹
    static let lineValuePattern = #"(?!"# + blockIndicatorPattern + #"\r?$)[\x21\x23-\x25\x28-\x7E](?:[\x21-\x25\x27-\x7E]|[ \t]++(?![A-Za-z0-9_.\-]{1,40}[:=：＝])){0,511}?(?=[ \t]*+(?:$|&)|[ \t]++#)"#

    /// 可选的开引号:值的引号没收尾(`password="Hunter22abc`)时,行首、句中两条规则把它算进保留组,值照常抹到行尾或空白
    static let optionalOpenQuote = #"["'“「『]?"#

    /// 引号里的值:到收引号为止,反斜杠转义的字符(`\"`)算值的一部分
    static func quotedValue(close: String) -> String {
        "(?:[^" + close + "\\\\\\r\\n]|\\\\[^\\r\\n]){1,512}"
    }

    /// 多行值(YAML 块)的键后:块头(| 或 >,见 `blockIndicatorPattern`)或什么都没有(可带 # 注释),换行(中间可夹空行)后
    /// 缩进比键深(\2 是键的缩进)。什么都没有时,下一行若是嵌套的映射或列表(「键:」「键 名:」「- 」「{」「[」开头)就不算
    static let blockHeaderPattern = #"[ \t]{0,8}[:：][ \t]{0,8}(?:"# + blockIndicatorPattern
        + #"\r?\n(?:[ \t]*+\r?\n)*+\2[ \t]++|[ \t]*+(?:#[^\r\n]*+)?\r?\n(?:[ \t]*+\r?\n)*+\2[ \t]++"#
        + #"(?![A-Za-z0-9_.\-"' ]{1,40}[ \t]*[:=]|-(?:[ \t]|\r?$)|[{\[]))"#

    /// 多行值的各行:首行抹到行尾或第一个非 ASCII 字符之前;之后各行整行是可见 ASCII(行尾可带空白、制表符),
    /// 出现非 ASCII 的那行不算,到它前一行为止。块里的空行接着算,末尾的空行与末行的行尾空白不算值;最多 500 行
    static let blockValuePattern = #"[\x21-\x7E](?:[\t ]*+[\x21-\x7E])*+(?:[\t ]*+(?:\r?\n[ \t]*+(?=\r?\n))*+\r?\n\2[ \t]++[\x21-\x7E](?:[\t ]*+[\x21-\x7E])*+(?=[\t ]*+\r?$)){0,500}+"#

    /// 成对的引号:值以开引号起头的,抹到配对的收引号为止(值里可以有空格、分号)
    static let quotePairs: [(open: String, close: String)] = [("\"", "\""), ("'", "'"), ("“", "”"), ("「", "」"), ("『", "』")]

    /// 键值规则先看块里有没有这些字样(小写),没有就跳过
    static let keyWords = ["pass", "pwd", "secret", "token", "key", "credential", "shared"]

    /// 中文键名
    static let chineseKeys = ["密码", "口令", "令牌", "密钥", "秘钥", "私钥"]

    static let rules: [Rule] = prefixedRules + headerRules + keyValueRules + sentenceRules + bareRules

    /// 只认样子固定的:带固定前缀的令牌、写法固定的串、私钥块;不靠键名与句子判断。
    /// 给发出去的搜索词用(ADR-0048 第 9 条):「密码 SHA256 加盐」这类话不能当成密钥
    public static func containsFixedFormatSecret(_ text: String) -> Bool {
        let inserted = Insertions()
        var found = false
        let replace: (String) -> String? = { _ in
            found = true
            return nil
        }
        _ = redactPrivateKeyBlocks(text, using: replace, tracking: inserted)
        for chunk in chunks(text) {
            let present = presentWords(in: chunk)
            for rule in prefixedRules where rule.applies(present: present) {
                _ = apply(rule, to: chunk, using: replace, tracking: inserted)
            }
        }
        return found
    }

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
        // 网址里的账号密码(postgres://u:p@、redis://:p@,账号可空):只换密码;密码里带 @ 的抹到最后一个 @ 之前
        rule(#"((?<![A-Za-z0-9+.\-])[A-Za-z][A-Za-z0-9+.\-]{1,20}://[^\s:/@]{0,256}:)[^\s/?#]{1,256}(?=@)"#, keep: 1, requires: ["://"]),
        // 网址查询里的签名(?sig=、&sig=,Azure SAS 等):抹到 & 或空白
        rule(#"([?&](?i:sig)=)[^&\s"'#]{1,512}"#, keep: 1, requires: ["sig="]),
    ]

    /// 请求头:Authorization(Bearer / Basic / Token / Digest)、单独的 Bearer、Cookie 里的会话号、Azure 的 SAS
    private static let headerRules: [Rule] = [
        rule(#"((?i:\bauthorization)[ \t]*[:=][ \t]*(?i:(?:bearer|basic|token|digest)[ \t]+)?)[A-Za-z0-9._~+/\-=:]{8,}"#, keep: 1,
             requires: ["authorization"]) { text, match in isSecretValue(valueAfterKeep(text, match, keep: 1)) },
        rule(#"((?i:bearer)[ \t]{1,8})[A-Za-z0-9._~+/\-]{16,}=*"#, keep: 1, requires: ["bearer"]),
        rule(#"((?<![A-Za-z0-9_.\-])(?i:sessionid|session_id|session|sid|phpsessid|jsessionid|connect\.sid)=)[^;\s&"']{8,}"#, keep: 1, requires: ["sid=", "session"]),
        // SAS 本身带 &,整段抹到空白、引号或分号为止
        rule(#"((?<![A-Za-z0-9_.\-])(?i:sharedaccesssignature)[ \t]{0,8}[=:][ \t]{0,8})[^\s"';]+"#, keep: 1,
             requires: ["sharedaccesssignature"]),
    ]

    /// 键名 = / : 后的值:.env、JSON、YAML、网址查询。带引号的抹到配对的收引号;不带引号的,键名在行首(.env、YAML 行)
    /// 抹到行尾(见 `lineValuePattern`),在句中只抹到空白或 , | ; & 为止、只认可见 ASCII
    private static let keyValueRules: [Rule] = quotePairs.map { pair in
        let close = NSRegularExpression.escapedPattern(for: pair.close)
        let open = NSRegularExpression.escapedPattern(for: pair.open)
        return rule("(" + keyPattern + separatorPattern + open + ")(" + quotedValue(close: close) + ")(?=" + close + ")",
                    keep: 1, requires: keyWords, alsoRequires: [pair.open]) { text, match in
            isSecretKeyName(text.substring(with: match.range(at: 2))) && isSecretValue(text.substring(with: match.range(at: 3)))
        }
    } + [
        // JSON 的值换了行:「"password":」下一行「"Hunter22abc"」
        rule("(" + keyPattern + #"[ \t]{0,8}:[ \t]*+\r?\n[ \t]{0,64}""# + ")(" + quotedValue(close: "\"") + #")(?=")"#,
             keep: 1, requires: keyWords, alsoRequires: ["\""]) { text, match in
            isSecretKeyName(text.substring(with: match.range(at: 2))) && isSecretValue(text.substring(with: match.range(at: 3)))
        },
        // YAML 多行值:整段换成一个占位符(组 2 是键的缩进,组 3 是键名)
        rule("(?m)(^([ \\t]{0,16})" + keyPattern + blockHeaderPattern + ")(" + blockValuePattern + ")",
             keep: 1, requires: keyWords) { text, match in
            isSecretKeyName(text.substring(with: match.range(at: 3))) && isSecretValue(text.substring(with: match.range(at: 4)))
        },
        rule("(?m)(^[ \\t]{0,16}" + keyPattern + separatorPattern + optionalOpenQuote + ")(" + lineValuePattern + ")",
             keep: 1, requires: keyWords) { text, match in
            isSecretKeyName(text.substring(with: match.range(at: 2))) && isSecretValue(text.substring(with: match.range(at: 3)))
        },
        rule("(" + keyPattern + separatorPattern + optionalOpenQuote + ")(" + inlineValueCharacter + "{1,512})",
             keep: 1, requires: keyWords) { text, match in
            isSecretKeyName(text.substring(with: match.range(at: 2))) && isSecretValue(text.substring(with: match.range(at: 3)))
        },
    ]

    /// 说出来的写法:带空格的英文键名(API Key: …)、句子(the password is …)、中文键名(密码是 …、密码 …)
    private static let sentenceRules: [Rule] = [
        rule(#"((?i:\b(?:api|access|secret|private|account)[ _\-]key)[ \t]{0,4}(?:(?:是|为)[ \t]{0,4}[:=：＝]?|[:=：＝])[ \t]{0,4}["'“「『]?)("# + valueCharacter + #"{6,512})"#,
             keep: 1, requires: ["key"]) { text, match in
            let value = text.substring(with: match.range(at: 2))
            return hasAlphanumeric(value) && isSecretValue(value)
        },
        // 「the password is hunter22」「the password is: hunter22」(空白可以是制表符)、「token 是 abc123xyz」
        rule(#"((?i:\b(?:password|passphrase|passcode|token|secret|api key))(?:[ \t]+(?i:is|was)(?:[ \t]*[:：])?[ \t]+|[ \t]*(?:是|为)(?:[ \t]*[:：=＝])?[ \t]*)["'“「『]?)("# + valueCharacter + #"{6,128})"#, keep: 1,
             requires: ["password", "passphrase", "passcode", "token", "secret", "api key"]) { text, match in
            looksLikeSecret(text.substring(with: match.range(at: 2)))
        },
        // 中文键名:带分隔符(是、为、冒号、等号,「是:」这样叠用也认)的,值是 6 位以上、带字母或数字的 ASCII;
        // 不带分隔符的,值要像密钥(字母数字混合,或 12 位以上)
        rule(#"((?:密码|口令|令牌|密钥|秘钥|私钥)[ \t]{0,4}((?:(?:是|为)[ \t]{0,4}[:=：＝]?|[:=：＝])?)[ \t]{0,4}["'“「『]?)("# + valueCharacter + #"{6,512})"#,
             keep: 1, requires: chineseKeys) { text, match in
            let value = text.substring(with: match.range(at: 3))
            return match.range(at: 2).length > 0 ? hasAlphanumeric(value) : looksLikeSecret(value)
        },
    ]

    /// 没有键名、只看长相的串(低置信:误伤多,门 A 不做引用,只在落盘抹除时用,ADR-0040 第 3 节第 4 条)
    private static let bareRules: [Rule] = [
        // AWS secret:恰好 40 位、可带 / +,大小写数字俱全;前后不接路径字符,不含 //、不以 / 开头
        rule(#"(?<![A-Za-z0-9/+=._\-])[A-Za-z0-9/+]{40}(?![A-Za-z0-9/+=._\-])"#, confidence: .low) { text, match in
            let token = text.substring(with: match.range)
            return isMixed(token) && !token.hasPrefix("/") && !token.contains("//")
        },
        // 32 位以上、大小写字母与数字都有的长串(含 +;不含 /,免得抹掉路径)
        rule(#"(?<![A-Za-z0-9_\-+])[A-Za-z0-9_\-+]{32,}={0,2}"#, confidence: .low) { text, match in isMixed(text.substring(with: match.range)) },
    ]

    /// 键名末段是这些的不是密钥本身(password_length、token_type、api_key_name、secret_file……)
    static let nonSecretTails: Set<String> = ["count", "length", "len", "min", "max", "required", "enabled", "type", "name",
                                              "file", "path", "hint", "id", "url", "expiry", "expires", "ttl", "policy"]

    /// 键名是不是密钥一类:按 _ - . 与小写→大写处切段;末段是数量、开关、类型这类的不算;
    /// 一段、相邻两段或三段拼起来在名单里才算(DB_PASSWORD、OPENAI_API_KEY、AccountKey、SharedAccessSignature)
    static func isSecretKeyName(_ key: String) -> Bool {
        let parts = segments(key)
        // secret_id / SecretId 单列为例外:末段是 id,但它是密钥对的一半,照抹
        if parts.suffix(2) == ["secret", "id"] { return true }
        guard let last = parts.last, !nonSecretTails.contains(last) else { return false }
        let single: Set<String> = ["password", "passwords", "passwd", "pwd", "passcode", "passphrase", "secret", "token", "apikey",
                                   "accesskey", "secretkey", "privatekey", "accountkey", "credential", "credentials"]
        // 驼峰或分隔切开的组合也认(PassWord、pass_phrase)
        let joined: Set<String> = ["apikey", "accesskey", "secretkey", "privatekey", "accountkey", "sharedaccesskey",
                                   "sharedaccesssignature", "password", "passcode", "passphrase"]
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

    /// 不是值、是在说值的状态的词(API key: missing、Authorization: required)
    static let notValues: Set<String> = ["true", "false", "null", "none", "nil", "undefined", "yes", "no", "missing", "required",
                                         "optional", "invalid", "expired", "empty", "unset", "unknown", "redacted", "hidden",
                                         "enabled", "disabled"]

    /// 键值里的值像不像密钥:至少 4 个字;不是 true/false/null/missing/required 这类;不是不到 8 位的纯数字;不是已经抹过的占位符
    static func isSecretValue(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard value.count >= 4, !value.hasPrefix(placeholder) else { return false }
        guard !notValues.contains(value.lowercased()) else { return false }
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
