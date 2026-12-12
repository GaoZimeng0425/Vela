import Foundation
import AgentCore

extension AgentFlow {
    // MARK: - Edit 快路径

    /// 有选区时先试改写:改写成功 → type_text 覆盖选区(经门控)并收尾,返回 true;
    /// 无选区/选区过长/模型判定不是改写 → 返回 false,由调用方进 Agent 循环。
    func rewriteSelection(_ transcript: String, executor: GatedExecutor, recorder: AgentRecorder) async throws -> Bool {
        let selection = await selectedText()
        guard !selection.isEmpty, selection.count <= SelectionRewrite.maxSelection else { return false }
        status.show(.thinking(detail: ""))
        let rewriter = SelectionRewrite(model: model)
        guard let text = try await rewriter.rewrite(selection: selection, instruction: transcript, onText: { [weak self] partial in
            await self?.showDraft(partial)
        }) else {
            Self.dbg("Edit 快路径:不是改写指令,转交 Agent")
            await recorder.record(.rewrite(.init(selection: selection, instruction: transcript, output: nil, ok: nil)))
            return false
        }
        try Task.checkCancellation()
        status.show(.executing(label: "改写选中文字", awaitingApproval: false))
        let result = try await executor.execute(ToolCall(id: "edit-selection", name: "type_text", args: ["text": text]))
        await recorder.record(.rewrite(.init(selection: selection, instruction: transcript, output: text, ok: result.ok)))
        if result.ok {
            sound.playSuccess()
            status.show(.speaking(text: "已改写选中文字"))
        } else {
            sound.playError()
            status.show(.error("改写失败:\(result.detail)"))
        }
        status.show(.idle)
        return true
    }

    func showDraft(_ text: String) {
        // 尾部 80 字符的流式思考;被截的前面补省略号,避免读起来像破句
        let tail = text.suffix(80)
        status.show(.thinking(detail: text.count > 80 ? "…\(tail)" : String(tail)))
    }

}
