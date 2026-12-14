import Foundation
import Testing
@testable import Memory

/// 写进记忆之前抹密钥(ADR-0024 4.9 第 13 条):像密钥的换成占位符,其余逐字相同;中文句子不误抹;任何输入线性耗时。
@Suite("SecretRedactor")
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

/// 病态输入的耗时(一条一条地跑:并行跑时互相抢 CPU,计时不准)。
/// 不卡紧的绝对时长(全量并行时整机忙,会随机超):与同长度的普通文本比,病态输入的耗时不超过它的
/// `ratioLimit` 倍(另给一个很小的分母下限,免得普通文本快到几毫秒时倍数被噪声放大),且不超过宽松的绝对上限 `absoluteLimit`;
/// 另有长度翻 4 倍的耗时比检测(`scalesLinearly`),直接抓二次方。二次方回溯在 1MB 上是几个数量级的差距,
/// 这个比较照样抓得到;两次测量在同一个测试里先后做,机器忙闲对两边的影响相近
@Suite("SecretRedactor 耗时", .serialized)
struct SecretRedactorTimingTests {
    /// 一组病态输入(说明 + 现造的 1MB 左右的串;参数里只放说明,日志不打出整串)
    struct Pathological: Sendable, CustomTestStringConvertible {
        let name: String
        let make: @Sendable () -> String
        var testDescription: String { name }
    }

    static let pathological: [Pathological] = [
        .init(name: "私钥块没有 END") { "-----BEGIN RSA PRIVATE KEY-----" + String(repeating: "A", count: 1_000_000) },
        .init(name: "一串 BEGIN") { String(repeating: "-----BEGIN ", count: 90_000) },
        .init(name: "一串私钥 BEGIN 都没 END") { String(repeating: "-----BEGIN X PRIVATE KEY-----", count: 35_000) },
        .init(name: "sk- 后长串") { "sk-" + String(repeating: "a", count: 1_000_000) },
        .init(name: "一串 ghp_") { String(repeating: "ghp_", count: 250_000) },
        .init(name: "一串 Slack 网址前段") { String(repeating: "https://hooks.slack.com/services/", count: 30_000) },
        .init(name: "长十六进制") { String(repeating: "0", count: 1_000_000) },
        .init(name: "eyJ 后长串") { "eyJ" + String(repeating: "a", count: 1_000_000) },
        .init(name: "一串 JWT 段") { String(repeating: "eyJaaaaaaaa.", count: 85_000) },
        .init(name: "网址没有 @") { "a://" + String(repeating: "b", count: 1_000_000) },
        .init(name: "一串 a://b:") { String(repeating: "a://b:", count: 170_000) },
        .init(name: "一串 bearer") { String(repeating: "bearer ", count: 140_000) },
        .init(name: "一串 a=") { String(repeating: "a=", count: 500_000) },
        .init(name: "一串 aaaa=") { String(repeating: "aaaa=", count: 200_000) },
        .init(name: "一串 aaaa= 夹着 token") { "token " + String(repeating: "aaaa=", count: 200_000) },
        .init(name: "一串 keyboard=") { String(repeating: "keyboard=", count: 110_000) },
        .init(name: "一串 a:") { String(repeating: "a:", count: 500_000) },
        .init(name: "键名后超长值") { "DB_PASSWORD=" + String(repeating: "x", count: 1_000_000) },
        .init(name: "一串 密码") { String(repeating: "密码", count: 500_000) },
        .init(name: "一串 API Key:") { String(repeating: "API Key: ", count: 110_000) },
        .init(name: "大小写数字混合长串") { String(repeating: "Aa1", count: 350_000) },
        .init(name: "长字母串") { String(repeating: "a", count: 1_000_000) },
        .init(name: "PEM 首尾标签不一致") { String(repeating: "-----BEGIN A PRIVATE KEY-----x-----END B PRIVATE KEY-----", count: 18_000) },
        .init(name: "一串被否掉的键值") { String(repeating: "password_hint=dog ", count: 55_000) },
        .init(name: "一串行首键值") { String(repeating: "password=a b c d e f\n", count: 45_000) },
        .init(name: "一串行首键值带空白") { "password=a" + String(repeating: " ", count: 1_000_000) + "\n" },
        .init(name: "一串多行值键头") { String(repeating: "password: |\n", count: 80_000) },
        .init(name: "多行值后很多缩进行") { "password: |\n" + String(repeating: "  ab\n", count: 200_000) },
        .init(name: "多行值里一串空行") { "password: |\n  ab\n" + String(repeating: "\n", count: 1_000_000) },
        .init(name: "多行值首行长空白后中文") { "password:\n  a" + String(repeating: " ", count: 1_000_000) + "中" },
        .init(name: "一串带注释的块头") { String(repeating: "password: |2 # x\n", count: 60_000) },
        .init(name: "一串竖线打头的值") { String(repeating: "password: |", count: 90_000) },
        .init(name: "多行值缩进行夹中文") { "password:\n" + String(repeating: "  a中\n", count: 180_000) },
        .init(name: "一串转义没收引号") { String(repeating: "token=\"\\\\", count: 110_000) },
        .init(name: "一串没收尾的引号") { String(repeating: "password=\"ab ", count: 80_000) },
    ]

    /// 病态输入耗时 ≤ 同长度普通文本耗时 × 这个倍数
    static let ratioLimit = 20.0
    /// 不论基线多慢,超过这个就算失败(机器再忙,1MB 线性也到不了;真二次方在 1MB 上远超)
    static let absoluteLimit = Duration.seconds(5)
    /// 普通文本快到这个量级以下时按这个算(倍数的分母不让噪声放大)
    static let baselineFloor = Duration.milliseconds(50)

    /// 与 `length` 个 UTF-16 码元等长的普通文本(中文夹英文与标点的日常句子,不像密钥)
    static func plainText(length: Int) -> String {
        let sentence = "今天下午三点开会,记得带上周报 and the slides. 下载文件夹里有七个安装包。"
        let repeated = String(repeating: sentence, count: length / sentence.utf16.count + 1)
        return String(repeated.utf16.prefix(length))!
    }

    /// 二次方检测:同一种病态输入在 64KB 与 256KB 两个尺寸上的耗时比。线性约 4 倍,二次方约 16 倍,取 < 8 为界
    @Test("病态输入长度翻 4 倍,耗时比 < 8", arguments: SecretRedactorTimingTests.scaling)
    func scalesLinearly(_ input: Scaling) {
        let clock = ContinuousClock()
        let small = input.make(64 * 1024)
        let large = input.make(256 * 1024)
        _ = SecretRedactor.redact(small)  // 预热(正则编译、缓存)
        let smallTime = max(clock.measure { _ = SecretRedactor.redact(small) }, .milliseconds(5))
        let largeTime = clock.measure { _ = SecretRedactor.redact(large) }
        #expect(largeTime < smallTime * 8, "64KB \(smallTime),256KB \(largeTime)")
    }

    /// 按长度现造的病态输入
    struct Scaling: Sendable, CustomTestStringConvertible {
        let name: String
        let make: @Sendable (Int) -> String
        var testDescription: String { name }
    }

    static let scaling: [Scaling] = [
        .init(name: "PEM 首尾标签不一致") { length in
            let unit = "-----BEGIN A PRIVATE KEY-----x-----END B PRIVATE KEY-----"
            return String(repeating: unit, count: length / unit.utf16.count)
        },
        .init(name: "一串被否掉的键值") { length in String(repeating: "password_hint=dog ", count: length / 18) },
        .init(name: "私钥块没有 END") { length in "-----BEGIN RSA PRIVATE KEY-----" + String(repeating: "A", count: length) },
        .init(name: "多行值后很多缩进行") { length in "password: |\n" + String(repeating: "  ab\n", count: length / 5) },
        .init(name: "多行值里空行与缩进行交替") { length in "password: |\n" + String(repeating: "  ab\n\n", count: length / 6) },
        .init(name: "多行值各行行尾长空白") { length in "password: |\n" + String(repeating: "  ab" + String(repeating: " ", count: 60) + "\n", count: length / 65) },
    ]

    /// 每条规则的病态输入:耗时与同长度普通文本同一量级(原先的私钥块正则在没有 END 时二次方回溯)
    @Test("病态输入线性耗时", arguments: SecretRedactorTimingTests.pathological)
    func linearTime(_ input: Pathological) {
        let text = input.make()
        let plain = Self.plainText(length: text.utf16.count)
        let clock = ContinuousClock()
        let baseline = clock.measure { _ = SecretRedactor.redact(plain) }
        let elapsed = clock.measure { _ = SecretRedactor.redact(text) }
        let limit = min(max(baseline, Self.baselineFloor) * Self.ratioLimit, Self.absoluteLimit)
        #expect(elapsed <= limit, "耗时 \(elapsed),同长度普通文本 \(baseline),上限 \(limit)")
    }
}
