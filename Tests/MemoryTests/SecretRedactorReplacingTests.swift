import Testing
@testable import Memory

/// 「认出来」与「换成什么」分开的新入口(ADR-0040 批次 1):置信圈规则、闭包给替换、nil 拒绝。
/// `redact(_:)` 走同一条路(全部规则、全换成占位符);它自己的行为由 SecretRedactorTests 里那份没动过的语料钉着。
@Suite("SecretRedactorReplacing", .timeLimit(.minutes(1)))
struct SecretRedactorReplacingTests {
    private static let mark = SecretRedactor.placeholder

    @Test("高置信:前缀令牌与键值的值分别交给闭包,闭包的串插到值的位置;值到哪为止与占位符下一致(`!` 算值的一部分)")
    func highConfidenceReplaced() {
        var values: [String] = []
        var n = 0
        let out = SecretRedactor.replacingSecrets(
            in: "配置里 sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv 与 DB_PASSWORD=Sup3rS3cret!",
            minimumConfidence: .high) { value in
                values.append(value)
                n += 1
                return "⟦secret:\(n)⟧"
            }
        #expect(out == "配置里 ⟦secret:1⟧ 与 DB_PASSWORD=⟦secret:2⟧")
        #expect(values == ["sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv", "Sup3rS3cret!"])
    }

    @Test("私钥块也交给闭包;闭包拒绝就整块原样")
    func privateKeyBlock() {
        let pem = "钥匙:\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAB3Nza\nC1yc2E=\n-----END OPENSSH PRIVATE KEY-----\n完"
        var block = ""
        let out = SecretRedactor.replacingSecrets(in: pem, minimumConfidence: .high) { value in
            block = value
            return "⟦secret:1⟧"
        }
        #expect(out == "钥匙:\n⟦secret:1⟧\n完")
        #expect(block.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----"))
        #expect(block.hasSuffix("-----END OPENSSH PRIVATE KEY-----"))

        let refused = SecretRedactor.replacingSecrets(in: pem, minimumConfidence: .high) { _ in nil }
        #expect(refused == pem)
    }

    @Test("低置信:.high 圈不住裸长串,原样留着;默认(.low)照换")
    func lowConfidenceBareStrings() {
        let mixed32 = "一段 RhK9m2XpQvB7nLw3Jc8TdF5sYhG4uA1z 结束"  // 32 位大小写数字混合,前后没有键名
        let forty = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"      // 恰好 40 位
        for text in [mixed32, forty] {
            let kept = SecretRedactor.replacingSecrets(in: text, minimumConfidence: .high) { _ in "X" }
            #expect(kept == text)
        }
        #expect(SecretRedactor.replacingSecrets(in: mixed32) { _ in "X" } == "一段 X 结束")
        #expect(SecretRedactor.replacingSecrets(in: forty) { _ in "X" } == "X")
        #expect(SecretRedactor.redact(forty) == Self.mark)
    }

    @Test("闭包拒绝(nil)原样留着;拒绝的不占住位置,同一行后面的密钥照样处理")
    func refusal() {
        let out = SecretRedactor.replacingSecrets(in: "password_hint=dog password=Hunter22abc") { value in
            value == "Hunter22abc" ? "⟦secret:1⟧" : nil
        }
        #expect(out == "password_hint=dog password=⟦secret:1⟧")
    }

    @Test("同一串出现两次各换各的:每个出现各调一次闭包")
    func eachOccurrence() {
        var calls: [String] = []
        let out = SecretRedactor.replacingSecrets(in: "token=abc123xyz 前后 token=abc123xyz") { value in
            calls.append(value)
            return "⟦secret:\(calls.count)⟧"
        }
        #expect(out == "token=⟦secret:1⟧ 前后 token=⟦secret:2⟧")
        #expect(calls == ["abc123xyz", "abc123xyz"])
    }

    @Test("换进来的引用受保护:后面的规则不再把它包一层")
    func insertedRefsProtected() {
        let quoted = "password=\"sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv\""
        let out = SecretRedactor.replacingSecrets(in: quoted) { _ in "⟦secret:1⟧" }
        #expect(out == "password=\"⟦secret:1⟧\"")
    }

    @Test("引用只是夹在值里(不是起头)时不保护:闭包照样拿到整段,门 A 再存一条,它的真值里带着另一个引用")
    func insertedRefInsideValue() {
        var values: [String] = []
        let out = SecretRedactor.replacingSecrets(
            in: "PASSPHRASE=\"correct sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv staple\"", minimumConfidence: .high) { value in
                values.append(value)
                return "⟦secret:\(values.count)⟧"
            }
        #expect(values == ["sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv", "correct ⟦secret:1⟧ staple"])
        #expect(out == "PASSPHRASE=\"⟦secret:2⟧\"")
    }

    /// 评审用新旧实现的差分找出的角落(2026-12-22):前缀规则先换出的占位符不受保护,后面没有 `accept` 的宽值规则
    /// 照旧把「占位符 + 后缀」整段再抹一遍。期望值是改动之前那个实现的输出;改动前后两个实现各编一份、
    /// 四千多个输入逐条比对,0 处不同
    @Test("占位符不受保护:后缀照旧被宽值规则一起抹掉,与改动之前逐字相同", arguments: [
        ("postgres://u:AKIAIOSFODNN7EXAMPLE!@h", "postgres://u:〔已抹掉的密钥〕@h"),
        ("session=AKIAIOSFODNN7EXAMPLE!x", "session=〔已抹掉的密钥〕"),
        ("x?sig=AKIAIOSFODNN7EXAMPLE!x", "x?sig=〔已抹掉的密钥〕"),
        ("SharedAccessSignature=AKIAIOSFODNN7EXAMPLE!x", "SharedAccessSignature=〔已抹掉的密钥〕"),
    ])
    func placeholderNotProtected(_ input: String, _ expected: String) {
        #expect(SecretRedactor.redact(input) == expected)
    }

    @Test("引用后面还紧贴着字母数字:是同一个值没换完的后半截,不放过")
    func gluedRemainderIsTaken() {
        var values: [String] = []
        let out = SecretRedactor.replacingSecrets(in: "postgres://u:AKIAIOSFODNN7EXAMPLE!Zq9x@h/db", minimumConfidence: .high) {
            values.append($0)
            return "⟦secret:\(values.count)⟧"
        }
        #expect(out == "postgres://u:⟦secret:2⟧@h/db")
        #expect(values == ["AKIAIOSFODNN7EXAMPLE", "⟦secret:1⟧!Zq9x"])
        #expect(!SecretRedactor.redact("postgres://u:⟦secret:1⟧!Zq9x@h/db").contains("Zq9x"))
    }

    @Test("引用受保护时后缀留着:门 B 把引用解回真值,拼起来就是原文")
    func refKeepsSuffix() {
        let out = SecretRedactor.replacingSecrets(in: "postgres://u:AKIAIOSFODNN7EXAMPLE!@h", minimumConfidence: .high) { _ in "⟦secret:1⟧" }
        #expect(out == "postgres://u:⟦secret:1⟧!@h")
    }

    /// 门 A 按高置信门槛跑时,在代表语料上会拿到哪些值(按出现顺序):每一行是「文本 → 交给闭包的值」。
    /// 拿不到的是空表:证书、不是密钥的键名、已经抹过的占位符,以及只看长相的裸长串(低置信,留给落盘抹除)
    private static let gateASamples: [(String, [String])] = [
        ("sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv 记得换掉", ["sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv"]),
        ("DB_PASSWORD=Sup3rS3cret!", ["Sup3rS3cret!"]),
        ("{\"api_key\": \"abcd1234efgh\", \"user\": \"bob\"}", ["abcd1234efgh"]),
        ("postgres://admin:hunter22@db.local:5432/app", ["hunter22"]),
        ("Authorization: Bearer abcdefghijklmnop123456", ["abcdefghijklmnop123456"]),
        ("我的密码是 Pa55word,别告诉别人", ["Pa55word"]),
        ("密码:「Pa55word9」", ["Pa55word9"]),
        ("db:\n  password: |\n    line1abc\n    line2def\n  user: bob", ["line1abc\n    line2def"]),
        ("前\n-----BEGIN RSA PRIVATE KEY-----\nMIIE半截", ["-----BEGIN RSA PRIVATE KEY-----\nMIIE半截"]),
        ("-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----", []),
        ("password_length=12", []),
        ("password=〔已抹掉的密钥〕 别再抹", []),
        ("password=\"sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv\"", ["sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv"]),
        ("aws key wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY ok", []),
    ]

    @Test("高置信门槛下交给闭包的值", arguments: Self.gateASamples)
    func valuesHandedToClosure(_ text: String, _ expected: [String]) {
        var values: [String] = []
        _ = SecretRedactor.replacingSecrets(in: text, minimumConfidence: .high) { value in
            values.append(value)
            return "⟦secret:\(values.count)⟧"
        }
        #expect(values == expected)
    }
}
