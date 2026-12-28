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
        guard call.name != Self.script else { return await masker.mask(try await inner.execute(call)) }
        let refs = call.arguments.strings.flatMap(SecretRef.all(in:))
        guard !refs.isEmpty else { return await masker.mask(try await inner.execute(call)) }
        guard !Self.outward.contains(call.name) else {
            return ToolResult(effect: .rejected, detail: "参数里有密钥引用,\(call.name) 会把它发给外面的服务,没有执行")
        }
        switch await masker.values(of: refs) {
        case .missing(let gone):
            return ToolResult(effect: .rejected, detail: SecretGone(refs: gone).localizedDescription)
        case .found(let values):
            let filled = call.arguments.mappingStrings { SecretRef.replacing(in: $0) { values[$0] } }
            return await masker.mask(try await inner.execute(ToolCall(id: call.id, name: call.name, arguments: filled)))
        }
    }
}
