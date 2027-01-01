import Foundation
import Testing
import TestWaits
@testable import Memory

/// 写进记忆之前抹密钥(ADR-0024 4.9 第 13 条):像密钥的换成占位符,其余逐字相同;中文句子不误抹;任何输入线性耗时。
@Suite("SecretRedactor", .timeLimit(.minutes(5)))
struct SecretRedactorTests {
    private static let mark = SecretRedactor.placeholder

    @Test("各家带前缀的令牌换成占位符,前后文字逐字不变", arguments: [
        "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv",
        "sk-proj-abcdefghijklmnop1234",
        "ghp_abcdefghijklmnopqrstuvwxyz0123",
        "github_pat_11ABCDEFG0123456789_abcdef",
        "xoxb-1234567890-abcdefghij",
        "AKIAIOSFODNN7EXAMPLE",
        "ASIAIOSFODNN7EXAMPLE",
        "AIzaSyA1234567890abcdefghijklmnopqrstu",
        "glpat-abcdefghij0123456789",
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
        "0123456789abcdef0123456789abcdef.AbCdEfGh12345678",
        "wJalrXUtnFEMI+K7MDENGbPxRfiCYEXAMPLEKEY1",
    ])
    func prefixedTokens(_ secret: String) {
        #expect(SecretRedactor.redact("配置里写着 \(secret) 记得换掉") == "配置里写着 \(Self.mark) 记得换掉")
    }

    /// 插件清单里的 `${user_config.…}` 换成引用后,agent 当成密钥早就存好了,两天没去要(2027-01-01)
    @Test("整个值只是 ${名字} 的是占位文字,不是密钥;带默认值的、后面还接着字的照抹", arguments: [
        (#""GMAIL_CLIENT_SECRET": "${user_config.client_secret}","#, #""GMAIL_CLIENT_SECRET": "${user_config.client_secret}","#),
        ("SLACK_APP_TOKEN=${SLACK_APP_TOKEN}", "SLACK_APP_TOKEN=${SLACK_APP_TOKEN}"),
        (#"{"app_token":"${keychain}"}"#, #"{"app_token":"${keychain}"}"#),
        ("DB_PASSWORD=${DB_PASSWORD:-hunter22abc}", "DB_PASSWORD=\(mark)"),
        ("DB_PASSWORD=${SALT}hunter22abc", "DB_PASSWORD=\(mark)"),
    ])
    func variableReferences(_ text: String, _ expected: String) {
        #expect(SecretRedactor.redact(text) == expected)
    }

    /// 键名、网址、中文说法:只换值,其余照留
    @Test("键值、网址、中文说法只换值", arguments: [
        ("DB_PASSWORD=Sup3rS3cret!", "DB_PASSWORD=\(mark)"),
        ("OPENAI_API_KEY=abcd1234efgh", "OPENAI_API_KEY=\(mark)"),
        ("export GITHUB_TOKEN=abcd1234efgh", "export GITHUB_TOKEN=\(mark)"),
        ("{\"api_key\": \"abcd1234efgh\", \"user\": \"bob\"}", "{\"api_key\": \"\(mark)\", \"user\": \"bob\"}"),
        ("{\"password\":\"hunter22\"}", "{\"password\":\"\(mark)\"}"),
        ("clientSecret: abcd1234efgh", "clientSecret: \(mark)"),
        ("password=hunter2!x", "password=\(mark)"),
        ("aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "aws_secret_access_key = \(mark)"),
        ("user=bob&token=abc123xyz", "user=bob&token=\(mark)"),
        ("打开 https://a.com/cb?token=abc123xyz&page=2 看看", "打开 https://a.com/cb?token=\(mark)&page=2 看看"),
        ("postgres://admin:hunter22@db.local:5432/app", "postgres://admin:\(mark)@db.local:5432/app"),
        ("https://user:p4ss@example.com/x", "https://user:\(mark)@example.com/x"),
        ("推到 https://hooks.slack.com/services/T000/B000/XXXXXXXXXXXX 就行", "推到 https://hooks.slack.com/services/\(mark) 就行"),
        ("Authorization: Bearer abcdefghijklmnop123456", "Authorization: Bearer \(mark)"),
        ("我的密码是 Pa55word,别告诉别人", "我的密码是 \(mark),别告诉别人"),
        ("密码 Pa55word9", "密码 \(mark)"),
        ("令牌:abc123xyz", "令牌:\(mark)"),
        ("API Key 是 abcd1234efgh", "API Key 是 \(mark)"),
        ("Access Key: abcd1234efgh", "Access Key: \(mark)"),
        // 复审补的:裸写的 AWS secret、Azure、引号与行尾、请求头与 Cookie、账号为空的网址、中文无分隔符、句子、中文引号
        ("aws key wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY ok", "aws key \(mark) ok"),
        ("DefaultEndpointsProtocol=https;AccountName=acct;AccountKey=abc123DEF456ghi789==;EndpointSuffix=core.windows.net",
         "DefaultEndpointsProtocol=https;AccountName=acct;AccountKey=\(mark);EndpointSuffix=core.windows.net"),
        ("SharedAccessKey=abcDEF123456", "SharedAccessKey=\(mark)"),
        ("SharedAccessSignature=sv=2020-08-04&ss=b&sig=abc%2Bdef", "SharedAccessSignature=\(mark)"),
        ("PASSPHRASE=\"correct horse battery staple\"", "PASSPHRASE=\"\(mark)\""),
        ("PASSPHRASE=correct horse battery staple", "PASSPHRASE=\(mark)"),
        ("password=a;b:c&d=1", "password=\(mark)&d=1"),
        ("db_password: ab:cd;ef", "db_password: \(mark)"),
        ("token: 'abc def 123'", "token: '\(mark)'"),
        ("Authorization: Basic dXNlcjpwYXNzd29yZA==", "Authorization: Basic \(mark)"),
        ("Authorization: Token abc123def456", "Authorization: Token \(mark)"),
        ("Cookie: sessionid=abcdef123456; theme=dark", "Cookie: sessionid=\(mark); theme=dark"),
        ("Set-Cookie: sid=Zx9abcdEFG12; Path=/", "Set-Cookie: sid=\(mark); Path=/"),
        ("redis://:s3cretpass@cache:6379", "redis://:\(mark)@cache:6379"),
        ("密钥 abcdefghijklmn", "密钥 \(mark)"),
        ("the password is hunter22", "the password is \(mark)"),
        ("密码:「Pa55word9」", "密码:「\(mark)」"),
        ("密码是『Pa55word9』", "密码是『\(mark)』"),
        ("password=12345678", "password=\(mark)"),
        // 第三轮复审:否掉的匹配不占住后面的密钥(N-1)
        ("password_hint=dog password=Hunter22abc", "password_hint=dog password=\(mark)"),
        ("secret_name=prod; db_password=Hunter22abc", "secret_name=prod; db_password=\(mark)"),
        ("user=bob password_hint=dog secret=Zz9shortk", "user=bob password_hint=dog secret=\(mark)"),
        ("Endpoint=sb://x.servicebus.windows.net/;SharedAccessKeyName=RootManageSharedAccessKey;SharedAccessKey=abcDEF123456xyz=",
         "Endpoint=sb://x.servicebus.windows.net/;SharedAccessKeyName=RootManageSharedAccessKey;SharedAccessKey=\(mark)"),
        // 句中的值不吞后文,只有键名在行首才抹到行尾(N-2)
        ("password=xxx123 然后我们讨论一下部署", "password=\(mark) 然后我们讨论一下部署"),
        ("| token: abc123xyz | 已配置 |", "| token: \(mark) | 已配置 |"),
        ("2026-12-14 INFO token=abc123xyz user=bob", "2026-12-14 INFO token=\(mark) user=bob"),
        ("token=abc123xyz user=bob", "token=\(mark) user=bob"),
        ("export API_KEY=abcd1234efgh; npm run deploy", "export API_KEY=\(mark); npm run deploy"),
        ("{\"user\": \"bob\", \"token\": abcd1234efgh, \"retry\": 3}", "{\"user\": \"bob\", \"token\": \(mark), \"retry\": 3}"),
        ("  password: my long pass phrase  # 注释", "  password: \(mark)  # 注释"),
        // 全角等号、中文分隔符叠用(N-4);驼峰的 PassWord(N-5);网址查询里的 sig(N-6)
        ("password＝Hunter22abc", "password＝\(mark)"),
        ("密码＝Pa55word9", "密码＝\(mark)"),
        ("密码是:Pa55word9", "密码是:\(mark)"),
        ("API Key 是:abcd1234efgh", "API Key 是:\(mark)"),
        ("PassWord=Hunter22abc", "PassWord=\(mark)"),
        ("myPassPhrase: abcd1234efgh", "myPassPhrase: \(mark)"),
        ("下载 https://a.blob.core.windows.net/c/f?sv=2020&sig=abc%2Bdef123&se=2026 就好",
         "下载 https://a.blob.core.windows.net/c/f?sv=2020&sig=\(mark)&se=2026 就好"),
        // 句子带冒号、制表符;密码里带 @ 的网址(N-9)
        ("the password is: hunter22", "the password is: \(mark)"),
        ("the password\tis\thunter22", "the password\tis\t\(mark)"),
        ("postgres://u:p@ss@host/db", "postgres://u:\(mark)@host/db"),
        // 第四轮:引号没收尾的值、转义引号
        ("password=\"Hunter22abc", "password=\"\(mark)"),
        ("password='Hunter22abc", "password='\(mark)"),
        ("  password: \"Hunter22abc  # 注释", "  password: \"\(mark)  # 注释"),
        ("说 password=\"Hunter22abc 后面再说", "说 password=\"\(mark) 后面再说"),
        ("password=\"abc\\\"def\"", "password=\"\(mark)\""),
        // 多行 YAML(| > 可带 - +、键后为空)、JSON 值换行
        ("db:\n  password: |\n    line1abc\n    line2def\n  user: bob", "db:\n  password: |\n    \(mark)\n  user: bob"),
        ("password: >-\n  Hunter22abc\n  more1234\nnext: 1", "password: >-\n  \(mark)\nnext: 1"),
        ("private_key: |+\n  MIIEabc\n  xyz123\n", "private_key: |+\n  \(mark)\n"),
        ("password:\n  Hunter22abc\nnext: 1", "password:\n  \(mark)\nnext: 1"),
        ("{\n  \"password\":\n    \"Hunter22abc\"\n}", "{\n  \"password\":\n    \"\(mark)\"\n}"),
        // 「是」「为」接在英文键名后
        ("token 是 abc123xyz", "token 是 \(mark)"),
        ("password 为 Hunter22abc", "password 为 \(mark)"),
        ("password 是:Hunter22abc", "password 是:\(mark)"),
        // 复数键名;secret_id 仍抹
        ("passwords=Hunter22abc", "passwords=\(mark)"),
        ("secret_id=abcd1234efgh", "secret_id=\(mark)"),
        ("SecretId: abcd1234efgh", "SecretId: \(mark)"),
        // 第五轮:块里夹空行接着算、末尾空行不算;行尾空白;夹中文的行到前一行为止、首行到中文之前
        ("password: |\n  line1abc\n\n  line2def\nnext: 1", "password: |\n  \(mark)\nnext: 1"),
        ("password: |\n  line1abc\n  \t\n  line2def\nnext: 1", "password: |\n  \(mark)\nnext: 1"),
        ("password: |\n  Hunter22abc\n\nnext: 1", "password: |\n  \(mark)\n\nnext: 1"),
        ("password: |\n  line1abc\t \n  line2def  \nnext: 1", "password: |\n  \(mark)  \nnext: 1"),
        ("password: |\n  Hunter22abc\n  备注:别外传\nnext: 1", "password: |\n  \(mark)\n  备注:别外传\nnext: 1"),
        ("password:\n  Hunter22abc 别外传\nnext: 1", "password:\n  \(mark) 别外传\nnext: 1"),
        // 块头带缩进指示符、# 注释;键后为空但带注释
        ("password: |2\n  Hunter22abc\nnext: 1", "password: |2\n  \(mark)\nnext: 1"),
        ("password: >-2\n  Hunter22abc\nnext: 1", "password: >-2\n  \(mark)\nnext: 1"),
        ("password: | # note\n  Hunter22abc\nnext: 1", "password: | # note\n  \(mark)\nnext: 1"),
        ("password: # 生产库\n  Hunter22abc\nnext: 1", "password: # 生产库\n  \(mark)\nnext: 1"),
        // | > 打头但不是块头的值照抹
        ("password: |Hunter22abc", "password: \(mark)"),
        ("password=|Hunter22abc", "password=\(mark)"),
        ("password: >Hunter22abc", "password: \(mark)"),
    ])
    func keyValues(_ input: String, _ expected: String) {
        #expect(SecretRedactor.redact(input) == expected)
    }

    @Test("私钥块整块抹掉(PEM、PGP);没有 END 的抹到文末;证书不动")
    func privateKeyBlocks() {
        let pem = "钥匙:\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAB3Nza\nC1yc2E=\n-----END OPENSSH PRIVATE KEY-----\n完"
        #expect(SecretRedactor.redact(pem) == "钥匙:\n\(Self.mark)\n完")
        let pgp = "a\n-----BEGIN PGP PRIVATE KEY BLOCK-----\nlQOYBF\n-----END PGP PRIVATE KEY BLOCK-----\nb"
        #expect(SecretRedactor.redact(pgp) == "a\n\(Self.mark)\nb")
        #expect(SecretRedactor.redact("前\n-----BEGIN RSA PRIVATE KEY-----\nMIIE半截") == "前\n\(Self.mark)")
        let mismatched = "a\n-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY-----\nb"
        #expect(SecretRedactor.redact(mismatched) == "a\n\(Self.mark)\nb")
        // 往前扫到的第一个 END 标签不同也不带 PRIVATE KEY:跳过,接着找能配对的
        let skipped = "a\n-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END CERTIFICATE-----\nx\n-----END RSA PRIVATE KEY-----\nb"
        #expect(SecretRedactor.redact(skipped) == "a\n\(Self.mark)\nb")
        let cert = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----"
        #expect(SecretRedactor.redact(cert) == cert)
    }

    @Test("中文句子、普通字段、路径、任务号不误抹", arguments: [
        "密码是什么?我忘了",
        "我忘了密码,怎么重置",
        "密码是 123",
        "令牌过期了,重新登录一下",
        "token 数量超了",
        "这次用了 32 个 token",
        "设置 password 字段的长度",
        "API Key 在哪里设置",
        "the token expired yesterday",
        "max_tokens=4096",
        "author=Alice",
        "扫下载文件夹,列出上个月的安装包和大小;只列不删",
        "/Users/aa00930/Documents/Learn/macos/Vela/Sources/AgentCore/LedgerRecords.swift",
        "任务 t-8f3a12bc34de 会话记录 20261212-140310-a1b2c3,哈希 0123456789abcdef0123456789abcdef01234567",
        "打开 https://example.com/a?page=2&sort=desc",
        "密码 abcdef",
        "the token is valid",
        "password=true",
        "password=1234",
        "password_length=12",
        "token_type=bearer",
        "api_key_name=prod",
        "enabled: true",
        "user=bob password_hint=dog",
        "Sources/AgentCore/LedgerRecords2.swift",
        "/Users/aa00930/Documents/Learn/macos/Vela/Sources/AgentCore/Xy",
        "session=short",
        // 第三轮复审:句中的状态词不是值(N-8);句中冒号后的中文不抹(N-2)
        "API key: missing",
        "Authorization: required",
        "API Key: required",
        "token: 已过期,需要重新登录",
        "| password | 在设置里改 |",
        // 第四轮:状态词;网址密码段不收 ? #;嵌套映射不是多行值;块里不比键深、夹中文的不抹;「是」后没有像密钥的值
        "password=enabled",
        "token: disabled",
        "secret: off",
        "api_key=on",
        "http://host:8080?mail=a@b.com",
        "http://host:abc#frag@x",
        "credentials:\n  user: bob",
        "password: |\nnext: 1",
        "Token:\n  请在设置里填写",
        "token 是什么",
        "password 是 123",
        "secret_name=prod",
        // 第五轮:键下挂列表、行内映射、行内列表,键名带空格的嵌套映射,都不是多行值
        "credentials:\n  - user: bob\n    role: admin1234",
        "credentials:\n  -\n    user: bob",
        "credentials:\n  {user: bob, role: admin1234}",
        "credentials:\n  [primary1234, backup5678]",
        "secrets:\n  prod db: Hunter22abc",
        "password: | # 生产库\nnext: 1",
        // 已知取舍:命令行参数与不带分隔符的英文写法不抹
        "mysql --password Hunter22abc",
        "the password Hunter22abc",
    ])
    func noFalsePositives(_ text: String) {
        #expect(SecretRedactor.redact(text) == text)
    }

    @Test("长于一块的文本照样抹,块与块之间逐字接上")
    func chunked() {
        let filler = String(repeating: "正常的一行文字\n", count: 5_000)
        let text = filler + "DB_PASSWORD=Sup3rS3cret!\n" + filler
        #expect(text.utf16.count > SecretRedactor.chunkLimit)
        #expect(SecretRedactor.redact(text) == filler + "DB_PASSWORD=\(Self.mark)\n" + filler)
        let long = String(repeating: "长", count: SecretRedactor.chunkLimit * 2 + 7)
        #expect(SecretRedactor.chunks(long).joined() == long)
        #expect(SecretRedactor.redact(long) == long)
    }
}

/// 一种病态输入:前缀 + 重复单元 + 后缀,按目标长度(UTF-16 单元)现造;参数里只放说明,日志不打出整串
struct PathologicalInput: Sendable, CustomTestStringConvertible {
    let name: String
    let prefix: String
    let unit: String
    let suffix: String
    var testDescription: String { name }

    init(_ name: String, prefix: String = "", unit: String, suffix: String = "") {
        self.name = name
        self.prefix = prefix
        self.unit = unit
        self.suffix = suffix
    }

    func make(_ length: Int) -> String {
        prefix + String(repeating: unit, count: max(1, (length - prefix.utf16.count - suffix.utf16.count) / unit.utf16.count)) + suffix
    }

    static let all: [PathologicalInput] = [
        .init("私钥块没有 END", prefix: "-----BEGIN RSA PRIVATE KEY-----", unit: "A"),
        .init("一串 BEGIN", unit: "-----BEGIN "),
        .init("一串私钥 BEGIN 都没 END", unit: "-----BEGIN X PRIVATE KEY-----"),
        .init("PEM 首尾标签不一致", unit: "-----BEGIN A PRIVATE KEY-----x-----END B PRIVATE KEY-----"),
        .init("sk- 后长串", prefix: "sk-", unit: "a"),
        .init("一串 ghp_", unit: "ghp_"),
        .init("一串 Slack 网址前段", unit: "https://hooks.slack.com/services/"),
        .init("长十六进制", unit: "0"),
        .init("eyJ 后长串", prefix: "eyJ", unit: "a"),
        .init("一串 JWT 段", unit: "eyJaaaaaaaa."),
        .init("网址没有 @", prefix: "a://", unit: "b"),
        .init("一串 a://b:", unit: "a://b:"),
        .init("一串 bearer", unit: "bearer "),
        .init("一串 a=", unit: "a="),
        .init("一串 aaaa=", unit: "aaaa="),
        .init("一串 aaaa= 夹着 token", prefix: "token ", unit: "aaaa="),
        .init("一串 keyboard=", unit: "keyboard="),
        .init("一串 a:", unit: "a:"),
        .init("键名后超长值", prefix: "DB_PASSWORD=", unit: "x"),
        .init("一串 密码", unit: "密码"),
        .init("一串 API Key:", unit: "API Key: "),
        .init("大小写数字混合长串", unit: "Aa1"),
        .init("长字母串", unit: "a"),
        .init("一串被否掉的键值", unit: "password_hint=dog "),
        .init("一串行首键值", unit: "password=a b c d e f\n"),
        .init("一串行首键值带空白", prefix: "password=a", unit: " ", suffix: "\n"),
        .init("一串多行值键头", unit: "password: |\n"),
        .init("多行值后很多缩进行", prefix: "password: |\n", unit: "  ab\n"),
        .init("多行值里一串空行", prefix: "password: |\n  ab\n", unit: "\n"),
        .init("多行值里空行与缩进行交替", prefix: "password: |\n", unit: "  ab\n\n"),
        .init("多行值各行行尾长空白", prefix: "password: |\n", unit: "  ab" + String(repeating: " ", count: 60) + "\n"),
        .init("多行值首行长空白后中文", prefix: "password:\n  a", unit: " ", suffix: "中"),
        .init("一串带注释的块头", unit: "password: |2 # x\n"),
        .init("一串竖线打头的值", unit: "password: |"),
        .init("多行值缩进行夹中文", prefix: "password:\n", unit: "  a中\n"),
        .init("一串转义没收引号", unit: "token=\"\\\\"),
        .init("一串没收尾的引号", unit: "password=\"ab "),
    ]
}

/// 线性的确定性检查(默认测试集):不量墙钟,数 `SecretRedactor.Workload`——每次查找至少扫过的长度与查找次数。
/// 两道:同一种病态输入长度翻 4 倍,两个计数都不超过 5 倍(抓二次方);扫过的长度不超过「规则条数 × 输入长度」
/// (抓线性但倍数大的块内反复重扫:否掉的匹配之后只前进一个字符、同一段一再从头扫,倍数随匹配长度涨)。
/// 上限的系数按实测定:现有 37 种输入最多扫过输入长度的 9 倍(规则 24 条,上限 24 倍);上述变异下最多 2055 倍,
/// 「一串被否掉的键值」在两个尺寸都约 31 倍(翻倍比查不出,只有绝对上限抓得到)。
/// 两个尺寸都跨分块边界(`chunkLimit`):32K 与 128K,跨块切分也在里面。
/// 计数是下界,量不到一次查找里正则引擎的回溯;那部分由下面只在 `VELA_PERF_TESTS=1` 时跑的耗时套件管
@Suite("SecretRedactor 工作量", .timeLimit(.minutes(5)))
struct SecretRedactorWorkloadTests {
    /// 小尺寸:正好两块(分块上限的 2 倍);大尺寸是它的 4 倍(8 块)。
    /// 不取「一块多一点」:首块与其余块每单元的工作量不同(如「sk- 后长串」首块约 2 倍、其余约 3 倍),
    /// 小尺寸里首块占比太大时翻 4 倍的比会被这个差拉过 5(实测 16K+4K 对 64K+16K 是 5.09)
    static let smallSize = SecretRedactor.chunkLimit * 2

    static func workload(_ text: String) -> SecretRedactor.Workload {
        let counter = SecretRedactor.Workload()
        SecretRedactor.$workload.withValue(counter) { _ = SecretRedactor.redact(text) }
        return counter
    }

    @Test("病态输入长度翻 4 倍,扫过的长度与查找次数都不超过 5 倍;扫过的长度不超过规则条数 × 输入长度", arguments: PathologicalInput.all)
    func linearWorkload(_ input: PathologicalInput) {
        let smallText = input.make(Self.smallSize)
        let largeText = input.make(Self.smallSize * 4)
        #expect(smallText.utf16.count > SecretRedactor.chunkLimit)
        let small = Self.workload(smallText)
        let large = Self.workload(largeText)
        #expect(small.calls > 0)
        #expect(large.scanned <= small.scanned * 5, "扫过 小 \(small.scanned),大 \(large.scanned)")
        #expect(large.calls <= small.calls * 5, "查找 小 \(small.calls) 次,大 \(large.calls) 次")
        for (text, work) in [(smallText, small), (largeText, large)] {
            let limit = SecretRedactor.rules.count * text.utf16.count
            #expect(work.scanned <= limit, "\(text.utf16.count) 单元扫过 \(work.scanned),上限 \(limit)")
        }
    }

    @Test("同一个换进去的串只记一次:每换一处追加一次的话,判受保护就成了平方级")
    func insertionsAreDeduplicated() {
        let inserted = SecretRedactor.Insertions()
        for _ in 0..<1000 { inserted.insert("⟦secret:1⟧") }
        inserted.insert("⟦secret:2⟧")
        #expect(inserted.count == 2)
        #expect(inserted.protects("⟦secret:2⟧"))
    }

    @Test("计数器只记在它所在的任务上:没挂计数器时不记")
    func countsOnlyWhenAttached() {
        let counter = Self.workload("password=Hunter22abc")
        #expect(counter.calls > 0 && counter.scanned > 0)
        _ = SecretRedactor.redact("password=Hunter22abc")
        #expect(SecretRedactor.workload == nil)
    }
}

/// 耗时套件:只在 `VELA_PERF_TESTS=1` 时跑(量墙钟,整机忙时会抖,不进默认测试集)。
/// 与同长度的普通文本比,病态输入的耗时不超过它的 `ratioLimit` 倍,且不超过 `absoluteLimit`;
/// 另有长度翻 4 倍的耗时比(`scalesLinearly`),抓工作量计数量不到的引擎内回溯。串行跑,免得用例之间抢 CPU
@Suite("SecretRedactor 耗时", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VELA_PERF_TESTS"] == "1"),
       .timeLimit(.minutes(5)))
struct SecretRedactorTimingTests {
    /// 病态输入耗时 ≤ 同长度普通文本耗时 × 这个倍数
    static let ratioLimit = 20.0
    /// 不论基线多慢,超过这个就算失败
    static let absoluteLimit = Duration.seconds(5)
    /// 普通文本快到这个量级以下时按这个算(倍数的分母不让噪声放大)
    static let baselineFloor = Duration.milliseconds(50)

    /// 与 `length` 个 UTF-16 码元等长的普通文本(中文夹英文与标点的日常句子,不像密钥)
    static func plainText(length: Int) -> String {
        let sentence = "今天下午三点开会,记得带上周报 and the slides. 下载文件夹里有七个安装包。"
        let repeated = String(repeating: sentence, count: length / sentence.utf16.count + 1)
        return String(repeated.utf16.prefix(length))!
    }

    @Test("病态输入长度翻 4 倍,耗时比 < 8", arguments: PathologicalInput.all)
    func scalesLinearly(_ input: PathologicalInput) {
        let small = input.make(64 * 1024)
        let large = input.make(256 * 1024)
        _ = SecretRedactor.redact(small) // 预热(正则编译、缓存)
        let smallTime = max(TestWaits.cpuTime { _ = SecretRedactor.redact(small) }, .milliseconds(5))
        let largeTime = TestWaits.cpuTime { _ = SecretRedactor.redact(large) }
        #expect(largeTime < smallTime * 8, "64KB \(smallTime),256KB \(largeTime)")
    }

    @Test("病态输入线性耗时(1MB 左右)", arguments: PathologicalInput.all)
    func linearTime(_ input: PathologicalInput) {
        let text = input.make(1_000_000)
        let plain = Self.plainText(length: text.utf16.count)
        let baseline = TestWaits.cpuTime { _ = SecretRedactor.redact(plain) }
        let elapsed = TestWaits.cpuTime { _ = SecretRedactor.redact(text) }
        let limit = min(max(baseline, Self.baselineFloor) * Self.ratioLimit, Self.absoluteLimit)
        #expect(elapsed <= limit, "耗时 \(elapsed),同长度普通文本 \(baseline),上限 \(limit)")
    }
}
