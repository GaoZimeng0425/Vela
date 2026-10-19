import Foundation
import AgentCore
import ScreenContext

/// 传感器实现:ScreenContext 采集的上下文包 → 给模型读的观察(每轮重采,ADR-0010)。
/// 渲染策略(给模型看什么、怎么措辞)属于 Agent 编排,所以住在 Session 而不是 ScreenContext。
public struct ContextPackSensor: Sensing {
    private let capture: @Sendable () async -> ContextPack

    public init(capture: @escaping @Sendable () async -> ContextPack) {
        self.capture = capture
    }

    public func observe() async -> Observation {
        let pack = await capture()
        return Observation(text: Self.render(pack), imageJPEG: pack.screenshotJPEG, capturedAt: pack.capturedAt)
    }

    static func render(_ pack: ContextPack) -> String {
        let title = pack.windowTitle.isEmpty ? "(无)" : pack.windowTitle
        return "【当前屏幕】前台应用:\(pack.frontmostApp);窗口:\(title)"
    }
}
