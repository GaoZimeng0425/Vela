import AgentCore

/// 屏幕观察在入账之前就把密钥换成引用:打进输入框的密码下一步就显示在观察里,而写盘时的抹除只认规则,
/// 认不出没有键名的值(ADR-0040)
struct MaskingSensor: Sensing {
    let inner: any Sensing
    let masker: SecretMasker

    func observe() async -> Observation {
        await masker.mask(await inner.observe())
    }
}
