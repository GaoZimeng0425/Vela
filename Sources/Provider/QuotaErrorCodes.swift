import Foundation

/// 智谱的错误码里「重试多少次都没用」的那一些(错误码表,2026-12-18 查):它们和「调用太快」一样走 HTTP 429,
/// 但要等用户去处理——充值、续套餐、换有权限的模型、等用量上限重置。响应体是 `{"error":{"code":"1308","message":…}}`。
/// 1302(账户达到速率限制)、1305(平台过载)、1313(公平使用限频)照旧值得重试,不在这里
enum QuotaErrorCodes {
    static let terminal: Set<String> = [
        "1113",  // 账户欠费
        "1308", "1310", "1316", "1317", "1318", "1319", "1320", "1321",  // 用量到顶(小时 / 周 / 月上限),到点重置
        "1309", "1314",  // 套餐到期、企业套餐失效
        "1311", "1315",  // 这个套餐没开放这个模型、这把 key 只能在企业套餐场景用
    ]

    /// 响应体里的业务码在不在名单上;认不出业务码(不是 JSON、没有 code)为 false——那种 429 照旧按被限流对待
    static func isTerminal(_ body: String) -> Bool {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return false }
        let code: String?
        if let text = error["code"] as? String {
            code = text
        } else if let number = error["code"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            code = number.stringValue
        } else {
            code = nil
        }
        return code.map(terminal.contains) ?? false
    }
}
