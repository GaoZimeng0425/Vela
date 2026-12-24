import AgentCore
import AppKit
import Foundation
import Provider
import Testing
@testable import Vela

/// 「编辑供应商」里展开限额的小箭头:读屏有名字、报得出展开没有,点得到的范围够大
@MainActor
@Suite("供应商弹窗的限额箭头", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct ProviderEditorAccessibilityTests {
    @Test("小箭头念得出是什么、展开没有;点得到的范围不小于 20×20,点一下露出两个数")
    func limitsArrow() async throws {
        let keychain = MemoryKeychain()
        let existing = ModelProvider(id: "p", name: "智谱", address: ModelEndpoint.defaultText, models: [
            ModelEntry(id: "mine", seesImages: true, contextWindow: 9_000, maxOutputTokens: 300),
        ], usesOriginKey: true)
        let draft = ProviderDraft(template: try #require(ProviderTemplate.all.first { $0.id == "zhipu" }), existing: existing,
                                  keys: ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: { nil }),
                                  transport: Wire().transport) { _ in throw URLError(.notConnectedToInternet) }
        try await TaskCardAccessibilityTests.withWindow(ModelChoiceRow(draft: draft, entry: existing.models[0]), width: 480) { window in
            let closed = try await TaskCardAccessibilityTests.item(window) { $0 == "上下文窗口与单次输出上限,已收起" }
            #expect(closed.frame.width >= 20 && closed.frame.height >= 20, "\(closed.frame)")
            let corner = CGRect(x: closed.frame.minX + 1, y: closed.frame.minY + 1, width: 0, height: 0)
            ChatWindowApprovalProbe.click(.init(text: "", frame: corner, isEnabled: true), in: window)
            let open = try await TaskCardAccessibilityTests.item(window) { $0 == "上下文窗口与单次输出上限,已展开" }
            #expect(open.frame.minX == closed.frame.minX && open.frame.size == closed.frame.size) // 箭头原地转,格子不变
            _ = try await TaskCardAccessibilityTests.item(window) { $0 == "9000" }
        }
    }
}
