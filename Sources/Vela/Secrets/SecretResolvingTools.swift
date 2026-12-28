import AgentCore
import CommonTools
import SecretVault

/// 执行工具之前把参数里的引用换成真值,结果回来先把真值换回引用(ADR-0040 门 B)。
/// 要套在门控里面:放行卡、「始终允许」清单与会话记录看到的都是引用,只有真动手的那一刻是真值。
struct SecretResolvingTools: ToolExecuting {
    let inner: any ToolExecuting
    let masker: SecretMasker
    /// 跑命令的不在这里填:真值写进命令行会被 `ps` 看到,由 `SecretScripts` 放进环境变量
    private static let script = RunScriptTool().name

    /// 参数要发给外面的服务:绝不换成真值,有引用就当场拒绝(ADR-0048 第 9 条)
    private static let outward: Set<String> = ["web_search", "web_fetch"]

    var specs: [ToolSpec] { inner.specs }

    func prepare() async { await inner.prepare() }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard !Self.outward.contains(call.name) else { return try await sendOut(call) }
        guard call.name != Self.script else { return await masker.mask(try await inner.execute(call)) }
        let refs = call.arguments.strings.flatMap(SecretRef.all(in:))
        guard !refs.isEmpty else { return await masker.mask(try await inner.execute(call)) }
        switch await masker.values(of: refs) {
        case .missing(let gone):
            return ToolResult(effect: .rejected, detail: SecretGone(refs: gone).localizedDescription)
        case .found(let values):
            let filled = call.arguments.mappingStrings { SecretRef.replacing(in: $0) { values[$0] } }
            return await masker.mask(try await inner.execute(ToolCall(id: call.id, name: call.name, arguments: filled)))
        }
    }

    /// 发给外面的两个工具:参数里有引用或认得出的真密钥(含百分号编码的)就拒绝;拿回来的是外面的文字,认出的算成批
    private func sendOut(_ call: ToolCall) async throws -> ToolResult {
        let arguments = call.arguments.strings
        guard arguments.flatMap(SecretRef.all(in:)).isEmpty else {
            return ToolResult(effect: .rejected, detail: "参数里有密钥引用,\(call.name) 会把它发给外面的服务,没有执行")
        }
        for argument in arguments {
            for text in Set([argument, argument.removingPercentEncoding ?? argument]) {
                guard await !leaks(text, by: call.name) else {
                    return ToolResult(effect: .rejected, detail: "参数里认出了密钥,\(call.name) 会把它发给外面的服务,没有执行")
                }
            }
        }
        return await masker.mask(try await inner.execute(call), bulk: true)
    }

    /// 搜索词是人话,键名与句子那些规则会错拦;网址照用整套
    private func leaks(_ text: String, by tool: String) async -> Bool {
        guard tool != "web_search" else { return await masker.carriesSecret(text) }
        return await masker.mask(text, bulk: true) != text
    }
}
