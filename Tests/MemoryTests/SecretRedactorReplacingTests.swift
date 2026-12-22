import Testing
@testable import Memory

/// 「认出来」与「换成什么」分开的新入口(ADR-0040 批次 1):置信圈规则、闭包给替换、nil 拒绝。
/// `redact(_:)` 走同一条路(全部规则、全换成占位符),行为逐字不变——末尾拿代表语料逐字对账兜底。
@Suite("SecretRedactorReplacing", .timeLimit(.minutes(1)))
struct SecretRedactorReplacingTests {
    private static let mark = SecretRedactor.placeholder

    @Test("高置信:前缀令牌与键值的值分别交给闭包,闭包的串插到值的位置")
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
        #expect(out == "配置里 ⟦secret:1⟧ 与 DB_PASSWORD=⟦secret:2⟧!")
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

    /// 现有语料的代表样:键值、网址、请求头、中文说法、多行 YAML、私钥块、误伤豁免、
    /// 文本里本来就有占位符(前缀式与值中段)——`redact(_:)` 走新入口,这些逐字不变
    @Test("占位符下与 redact(_:) 逐字相同", arguments: [
        "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv 记得换掉",
        "DB_PASSWORD=Sup3rS3cret!",
        "{\"api_key\": \"abcd1234efgh\", \"user\": \"bob\"}",
        "postgres://admin:hunter22@db.local:5432/app",
        "Authorization: Bearer abcdefghijklmnop123456",
        "我的密码是 Pa55word,别告诉别人",
        "密码:「Pa55word9」",
        "db:\n  password: |\n    line1abc\n    line2def\n  user: bob",
        "钥匙:\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAB3Nza\nC1yc2E=\n-----END OPENSSH PRIVATE KEY-----\n完",
        "前\n-----BEGIN RSA PRIVATE KEY-----\nMIIE半截",
        "a\n-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY-----\nb",
        "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----",
        "password_length=12",
        "password=〔已抹掉的密钥〕 别再抹",
        "password=\"abc〔已抹掉的密钥〕def\"",
        "password=\"sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv\"",
    ])
    func parityWithRedact(_ text: String) {
        #expect(SecretRedactor.replacingSecrets(in: text) { _ in SecretRedactor.placeholder } == SecretRedactor.redact(text))
    }
}
