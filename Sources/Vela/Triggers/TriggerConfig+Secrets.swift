import Foundation

/// 一个 Webhook 的签名密钥在哪:直接写在 triggers.json 里,还是在钥匙串里(ADR-0040)。
/// 分成两种写法而不是一个字符串:谁要是拿记号 `${keychain}` 当密钥去验签,知道这个记号的人就能伪造签名
enum WebhookKey: Sendable, Equatable {
    case plain(String)
    case keychain

    /// 能不能拿来验签:去掉首尾空白够长,又没夹着记号。文件里读的、表单里填的、钥匙串里取的都过这一关——
    /// 空的或人人知道的密钥等于没有密钥
    static func isUsable(_ secret: String) -> Bool {
        secret.trimmingCharacters(in: .whitespacesAndNewlines).count >= TriggerConfig.minimumSecretLength
            && !secret.contains(ConfigSecrets.mark)
    }
}

extension WebhookTrigger {
    init(name: String, title: String?, instruction: String, secret: String) {
        self.init(name: name, title: title, instruction: instruction, key: .plain(secret))
    }

    var slot: ConfigSecrets.Slot { .webhook(name) }

    func with(key: WebhookKey) -> WebhookTrigger {
        WebhookTrigger(name: name, title: title, instruction: instruction, key: key)
    }
}

extension TriggerConfig {
    /// 还是明文的密钥;`names` 给了就只看这几个 Webhook
    func plaintextSecrets(of names: Set<String>? = nil) -> [ConfigSecrets.Slot: String] {
        webhooks.filter { names?.contains($0.name) ?? true }.reduce(into: [:]) { found, webhook in
            if case .plain(let secret) = webhook.key { found[webhook.slot] = secret }
        }
    }

    var storedSlots: Set<ConfigSecrets.Slot> { Set(webhooks.filter { $0.key == .keychain }.map(\.slot)) }

    /// 把这几格换成记号
    func marking(_ slots: some Collection<ConfigSecrets.Slot>) -> TriggerConfig {
        var config = self
        config.webhooks = webhooks.map { slots.contains($0.slot) ? $0.with(key: .keychain) : $0 }
        return config
    }
}
