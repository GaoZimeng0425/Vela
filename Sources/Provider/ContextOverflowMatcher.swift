import AgentCore
import Foundation

/// 识别「请求超出上下文窗口」类拒收(ADR-0024 4.8 第 3 条:接口报上下文超长则强制触发压缩)。
/// 认不准的一律不算——误判只会多压一次再重发,漏判就按模型出错收尾,都不丢历史。
///
/// 依据(按端点):
/// - 智谱 GLM:错误体 `{"error":{"code":"1261","message":"Prompt 超长"}}`——错误码 1261 取自智谱开放平台错误码表
///   「Prompt 超长」一行,凭记忆录入、本次未能在线核实文档(实测命中时以实际错误体为准回头校准);
/// - OpenAI 及兼容端点:HTTP 400,`error.code` 为 `context_length_exceeded`;
/// - 其余兼容端点(DeepSeek、vLLM 等)只给文案,常见措辞「maximum context length」「context length」
///   「prompt is too long」「context window」;中文端点「上下文超长」「输入超长」「prompt 超长」「超过最大长度」「上下文长度」。
///   不收单独的「超长」:别的参数超长(如某字段、文件名)也这么说,误判会白压一次。
/// 只认 4xx(400 / 413 / 422 等):5xx 与 429 是另一回事,照旧走重试。
enum ContextOverflowMatcher {
    static let codes: Set<String> = ["1261", "context_length_exceeded"]
    static let phrases = [
        "maximum context length", "context length", "context_length", "context window", "prompt is too long",
        "too many tokens", "上下文超长", "输入超长", "prompt 超长", "超过最大长度", "上下文长度",
    ]

    /// 非 2xx 响应:状态码 + 错误体。
    static func matches(status: Int, body: String) -> Bool {
        guard (400..<500).contains(status), status != 429 else { return false }
        return matches(body: body)
    }

    /// 错误体(或流里端点报的错误文案):先认错误码,再认文案。
    static func matches(body: String) -> Bool {
        if let code = errorCode(in: body), codes.contains(code) { return true }
        let lowered = body.lowercased()
        return phrases.contains { lowered.contains($0) }
    }

    /// 错误码:`{"error":{"code":…}}`(字符串或数字都认);没有的看文字开头的 `[1308][…]`——智谱的 Anthropic 格式接口这样写
    /// (依据 ZCode 的失败分类),流里报的错只剩文字时也靠它
    static func errorCode(in body: String) -> String? {
        let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        switch error?["code"] {
        case let code as String: return code
        case let code as NSNumber where CFGetTypeID(code) != CFBooleanGetTypeID(): return code.stringValue
        default: return ((error?["message"] as? String) ?? body).prefixMatch(of: /\s*\[(\d{4})\]/).map { String($0.1) }
        }
    }
}
