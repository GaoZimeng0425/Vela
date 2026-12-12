import Foundation

/// 写进记忆之前抹掉看着像密钥的字符串(ADR-0024 4.9 第 13 条):换成占位符,其余逐字照存。
/// 三类记忆都过这一道;一行说明取自抹过之后的文本。误抹(一段正常的长字符串长得像密钥)是接受的代价。
public enum SecretRedactor {
    /// 占位符
    public static let placeholder = "〔已抹掉的密钥〕"

    /// 一条规则:整段匹配换成占位符;`keepGroup` 不为 nil 时保留这一组(键名与分隔符),只换后面的值
    private struct Rule {
        let regex: NSRegularExpression
        let keepGroup: Int?
    }

    private static func rule(_ pattern: String, keep: Int? = nil) -> Rule {
        // 规则是写死的常量,编不过是代码错误
        Rule(regex: try! NSRegularExpression(pattern: pattern), keepGroup: keep)
    }

    /// 按顺序套用(先整块、再带前缀的、最后是泛的长串)
    private static let rules: [Rule] = [
        // PEM 私钥块
        rule(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#),
        // 各家带固定前缀的令牌:OpenAI / Anthropic、GitHub、Slack、AWS、Google、GitLab
        rule(#"(?<![A-Za-z0-9])(?:sk-(?:ant-|proj-)?[A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9\-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{30,}|glpat-[A-Za-z0-9_\-]{20,})"#),
        // JWT 三段式
        rule(#"(?<![A-Za-z0-9])eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#),
        // Authorization: Bearer <令牌>
        rule(#"((?i:bearer)\s+)[A-Za-z0-9._~+/\-]{16,}=*"#, keep: 1),
        // 英文键名 = / : 后的值(password=…、api_key: …、token "…")
        rule(#"((?i:\b(?:password|passwd|pwd|passcode|token|access[_-]?token|api[_-]?key|apikey|secret|client[_-]?secret|access[_-]?key)\b)\s*[:=：]\s*["']?)[^\s"',;，。；]{4,}"#, keep: 1),
        // 中文键名后的值(密码是 xxx、令牌:xxx)
        rule(#"((?:密码|口令|令牌|密钥|私钥)\s*(?:[:=：]|是|为)\s*["'“]?)[^\s"'”,;，。；]{4,}"#, keep: 1),
        // 32 位以上、大小写字母与数字都有的长串
        rule(#"(?<![A-Za-z0-9_\-])(?=[A-Za-z0-9_\-]*[A-Z])(?=[A-Za-z0-9_\-]*[a-z])(?=[A-Za-z0-9_\-]*[0-9])[A-Za-z0-9_\-]{32,}(?![A-Za-z0-9_\-])"#),
    ]

    /// 抹掉密钥后的文本;没有像密钥的就原样返回
    public static func redact(_ text: String) -> String {
        rules.reduce(text) { current, rule in apply(rule, to: current) }
    }

    private static func apply(_ rule: Rule, to text: String) -> String {
        let source = text as NSString
        let matches = rule.regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            if let keep = rule.keepGroup, match.range(at: keep).location != NSNotFound {
                result += source.substring(with: match.range(at: keep))
            }
            result += placeholder
            cursor = match.range.location + match.range.length
        }
        return result + source.substring(from: cursor)
    }
}
