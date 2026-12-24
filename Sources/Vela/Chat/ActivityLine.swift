import Session
import StatusSurface
import SwiftUI

/// 步骤行、工具行、工具组头的尺寸(DESIGN.md「工具行与工具组」)
enum ActivityMetrics {
    /// 点得到的高度:苹果规范给 macOS 的最小控件是 20pt
    static let minHitHeight: CGFloat = 20
    /// 状态图标占的宽,与它到文字的空
    static let iconWidth: CGFloat = 14
    static let iconGap: CGFloat = 6
}

/// 一步工具写什么:动作名、说明、状态、没成的原因。任务卡的步骤行与对话里的工具行同一套,看的与读屏念的都从这里来
struct ActivityText: Equatable {
    typealias State = ChatFeed.TaskEntry.Step.State

    let action: String
    let detail: String
    let state: State
    let reason: String?

    init(step: ChatFeed.TaskEntry.Step) {
        action = step.action
        detail = step.explanation
        state = step.state
        reason = step.reason
    }

    /// 主 Agent 的工具行;别的行没有
    init?(tool kind: ChatFeed.Kind) {
        guard case .tool(_, let name, let summary, let status) = kind else { return nil }
        let state: State
        let note: String
        switch status {
        case .running: (state, note) = (.running, "")
        case .ok: (state, note) = (.ok, "")
        case .failed(let why): (state, note) = (.failed, why)
        }
        self.init(step: .init(tool: name, note: note, callID: nil, detail: summary, state: state))
    }

    /// 读屏念的一句:动作、说明、状态、没成的原因、展开没有(`expanded` 为 nil 是点不开的行)
    func spoken(expanded: Bool?) -> String {
        let status = switch state {
        case .running: "进行中"
        case .ok: "成功"
        case .failed: "失败"
        }
        return [action, detail, status, reason ?? "", expanded.map { $0 ? "已展开" : "已收起" } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ",")
    }
}

/// 一步一行:状态图标、动作名、说明(放不下截断,悬停看全);没成的在下面写原因。
/// 状态颜色只给图标,字不染色:没成的一行是红叉加主色文字,别的平时用说明文字的灰。
/// 点得开的行(`isActive`)悬停时字亮到主色
struct ActivityLine: View {
    let text: ActivityText
    var isActive = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: ActivityMetrics.iconGap) {
                ActivityIcon(state: text.state).frame(width: ActivityMetrics.iconWidth)
                Text(text.action).fontWeight(.medium).lineLimit(1).fixedSize()
                if !text.detail.isEmpty {
                    Text(text.detail).lineLimit(1).truncationMode(.tail).help(text.detail)
                }
            }
            if let reason = text.reason {
                Text(reason).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, ActivityMetrics.iconWidth + ActivityMetrics.iconGap)
            }
        }
        .font(DesignTokens.Typography.monoCaption)
        .modifier(HoverBrightenedText(rest: rest, hover: isActive ? SurfaceColors.text : rest))
        .frame(maxWidth: .infinity, minHeight: ActivityMetrics.minHitHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var rest: Color { text.state == .failed ? SurfaceColors.text : SurfaceColors.secondaryText }
}

/// 状态图标:在跑转圈(系统开了「减少动态效果」换成静态的省略号),成了绿勾,没成红叉
struct ActivityIcon: View {
    let state: ActivityText.State
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch state {
        case .running:
            if reduceMotion {
                Image(systemName: "ellipsis").font(DesignTokens.Typography.iconXs)
            } else {
                ProgressView().controlSize(.mini)
            }
        case .ok: Image(systemName: "checkmark").foregroundStyle(SurfaceColors.green)
        case .failed: Image(systemName: "xmark").foregroundStyle(SurfaceColors.red)
        }
    }
}
