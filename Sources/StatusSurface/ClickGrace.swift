import SwiftUI

/// 刚换上来的控件先不接点击:上一张卡上连点的第二下、本来要点输入卡片的那一下,不会落到它上面。
/// `id` 一变就重新算
public struct ClickGrace<ID: Equatable>: ViewModifier {
    let id: ID
    @State private var settled: Bool

    /// settled:一开始就接点击(没有东西刚被换下去)
    public init(id: ID, settled: Bool = false) {
        self.id = id
        _settled = State(initialValue: settled)
    }

    public func body(content: Content) -> some View {
        content
            .disabled(!settled)
            .onChange(of: id) { settled = false }
            .task(id: id) {
                do { try await Task.sleep(for: ApprovalCoverTiming.clickGrace) } catch { return } // 又换了一张,或收走了
                settled = true
            }
    }
}

public enum ApprovalCoverTiming {
    /// 新换上来的卡(与揭开后的输入卡片)多久之后才接点击:比系统默认的双击间隔(500 毫秒)长一点
    public static let clickGrace: Duration = .milliseconds(600)
}
