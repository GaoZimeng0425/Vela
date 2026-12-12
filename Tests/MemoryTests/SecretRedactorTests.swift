import Foundation
import Testing
@testable import Memory

/// 写进记忆之前抹密钥(ADR-0024 4.9 第 13 条):像密钥的换成占位符,其余逐字相同。
@Suite("SecretRedactor")
struct SecretRedactorTests {
    private let mark = SecretRedactor.placeholder

    @Test("各家带前缀的令牌换成占位符,前后文字逐字不变", arguments: [
        "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv",
        "sk-proj-abcdefghijklmnop1234",
        "ghp_abcdefghijklmnopqrstuvwxyz0123",
        "github_pat_11ABCDEFG0123456789_abcdef",
        "xoxb-1234567890-abcdefghij",
        "AKIAIOSFODNN7EXAMPLE",
        "AIzaSyA1234567890abcdefghijklmnopqrstu",
        "glpat-abcdefghij0123456789",
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
    ])
    func prefixedTokens(_ secret: String) {
        #expect(SecretRedactor.redact("配置里写着 \(secret) 记得换掉") == "配置里写着 \(mark) 记得换掉")
    }

    @Test("键名后的值只换值,键名与分隔符保留")
    func keyValue() {
        #expect(SecretRedactor.redact("password=hunter2!x") == "password=\(mark)")
        #expect(SecretRedactor.redact("api_key: \"abcd1234\"") == "api_key: \"\(mark)\"")
        #expect(SecretRedactor.redact("我的密码是 Pa55word,别告诉别人") == "我的密码是 \(mark),别告诉别人")
        #expect(SecretRedactor.redact("Authorization: Bearer abcdefghijklmnop123456") == "Authorization: Bearer \(mark)")
    }

    @Test("PEM 私钥块整块抹掉")
    func pem() {
        let text = "钥匙:\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAB3Nza\nC1yc2E=\n-----END OPENSSH PRIVATE KEY-----\n完"
        #expect(SecretRedactor.redact(text) == "钥匙:\n\(mark)\n完")
    }

    @Test("32 位以上大小写数字混合的长串抹掉;短串、纯小写十六进制、任务号与会话记录 id 不动")
    func longMixed() {
        #expect(SecretRedactor.redact("token AbCdEfGh1234567890IjKlMnOp12345678 end") == "token \(mark) end")
        let plain = "任务 t-8f3a12bc34de 会话记录 20261212-140310-a1b2c3,哈希 0123456789abcdef0123456789abcdef01234567"
        #expect(SecretRedactor.redact(plain) == plain)
        #expect(SecretRedactor.redact("扫下载文件夹,列出上个月的安装包和大小;只列不删") == "扫下载文件夹,列出上个月的安装包和大小;只列不删")
    }
}
